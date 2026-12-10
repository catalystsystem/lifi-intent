// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { MandateOutput, MandateOutputEncodingLib } from "../../../libs/MandateOutputEncodingLib.sol";
import { OutputVerificationLib } from "../../../libs/OutputVerificationLib.sol";

import { BaseInputOracle } from "../../../oracles/BaseInputOracle.sol";

/**
 * @title Hashlock Oracle
 * @notice Attests that an output was filled when the secret behind its hashlock is revealed. It makes an order of an
 * input settler one leg of a hash-time-locked swap: the order pays whoever its output names once the secret is
 * known on this chain. The other leg is an order on another chain with the same hashlock, or a Bitcoin script. No
 * message passes between the chains but the secret.
 *
 * The oracle is the output's `oracle` and `settler` and the order's `inputOracle`, on the chain of the input settler.
 * It holds no funds, calls no contract and has no owner. A swap does not call it when an order is opened, only when
 * an order is settled. It does not know the orders: it accepts a call before an order is opened and after it is
 * settled.
 *
 * An output of this oracle:
 * - `oracle` and `settler` are this contract and `chainId` is this chain.
 * - `context` is 64 bytes: `hashlock (32) | filler (32)`. `hashlock` is the SHA-256 of a 32-byte secret. `filler` is
 * who the fill is credited to: the solver the input settler is given. The settler pays it, or whoever purchased the
 * order from it.
 * - `callbackData` is empty. The oracle calls nobody.
 * - `token`, `amount` and `recipient` are part of what is attested and are not checked. They describe the other leg
 * for the parties of the swap: the oracle does not know whether it was paid.
 *
 * To settle a paid order, call `reveal` and the input settler's finalise with the order's own `fillDeadline` as the
 * time of the fill. To settle an order that was not paid, call `attestNotFilled` and the input settler's refund on
 * non-fill. Either pair can be sent as one transaction: none of its arguments depend on the block it lands in.
 *
 * @dev
 * - The time of a fill is a time by which the secret was revealed and not the time it was revealed at. The caller
 * names it and the oracle only attests it if the secret was revealed by then. `revealedAt` holds the time of the
 * first reveal, and `SecretRevealed` is emitted in that block. An input settler for which the time of a fill decides
 * anything but whether the fill deadline was met, such as the signed order purchase of InputSettlerPurchase, must not
 * use this oracle. A purchase on HooklessInputSettlerEscrow applies whenever the order was filled, so there the time
 * decides nothing else.
 * - `orderId` and `fillDeadline` are named by the caller. An attestation or an event of this oracle does not show
 * that an order exists, that it was paid or that it was refunded: the input settler's events do. An output can have
 * a fill attested for one deadline and a non-fill for an earlier one.
 * - The input settler has to leave time to finalise: an escrow can be refunded after `expires` although the fill is
 * attested. An order with `expires` at `fillDeadline` leaves none.
 * - A secret is public once a transaction that carries it is broadcast, also if that transaction reverts or lands
 * after the deadline. Whoever reveals must first check that the order pays them, and reveal with time to spare.
 * - The oracle does not check that `filler` can be paid. The input settler compares all 32 bytes with the solver it
 * is given and pays the address in the rightmost 20: whoever reveals must first check that this is their address.
 */
contract HashlockOracle is BaseInputOracle {
    /// @dev The context is not `hashlock (32) | filler (32)`.
    error ContextLength(uint256 length);
    /// @dev The output has callback data. The oracle calls nobody.
    error CallbackNotSupported();
    /// @dev The secret is not the preimage of the output's hashlock.
    error WrongSecret();
    /// @dev The secret was not revealed at or before fillDeadline.
    error FillDeadlinePassed();
    /// @dev fillDeadline has not passed: the output can still be filled.
    error FillDeadlineNotPassed();
    /// @dev The secret was revealed at or before fillDeadline.
    error AlreadyFilled();

    /// @dev Same event as the output settlers emit. `timestamp` is the fillDeadline the fill is attested for, and not
    /// the time of the reveal. `finalAmount` is the output's amount. It is emitted once for each deadline a fill is
    /// attested for.
    event OutputFilled(
        bytes32 indexed orderId, bytes32 solver, uint32 timestamp, MandateOutput output, uint256 finalAmount
    );
    /// @dev Same event as the output settlers emit. fillDeadline is named by the caller. It is emitted once for each
    /// deadline a non-fill is attested for.
    event OutputNotFilled(bytes32 indexed orderId, MandateOutput output, uint32 fillDeadline);
    /// @dev Emitted once for an order's output, when its secret is first revealed: in the block of `revealedAt`.
    event SecretRevealed(bytes32 indexed orderId, bytes32 indexed hashlock, bytes32 secret);

    /// @notice The time an output's secret was first revealed, or 0.
    mapping(bytes32 orderId => mapping(bytes32 outputHash => uint32)) public revealedAt;

    /**
     * @notice Validates that an output is an output of this oracle and reads its context.
     */
    function _readOutput(
        MandateOutput calldata output
    ) internal view returns (bytes32 hashlock, bytes32 filler) {
        OutputVerificationLib._isThisChain(output.chainId);
        OutputVerificationLib._isThisOutputSettler(output.settler);
        OutputVerificationLib._isThisOutputOracle(output.oracle);
        if (output.callbackData.length != 0) revert CallbackNotSupported();

        bytes calldata context = output.context;
        if (context.length != 64) revert ContextLength(context.length);
        hashlock = bytes32(context[0:32]);
        filler = bytes32(context[32:64]);
    }

    /**
     * @notice Stores an attestation for an output of this oracle, as the input settler reads it.
     * @return added False if the attestation was already stored.
     */
    function _attest(
        MandateOutput calldata output,
        bytes32 descriptionHash
    ) internal returns (bool added) {
        mapping(bytes32 => bool) storage attested = _attestations[block.chainid][output.oracle][output.settler];
        added = !attested[descriptionHash];
        if (added) attested[descriptionHash] = true;
    }

    /**
     * @notice Reveals the secret of an output and attests that the output was filled by fillDeadline.
     * @dev Anyone can call this function: the fill is credited to the filler in the output's context. The first call
     * for an output records the time of the reveal and has to be made at or before fillDeadline. Later calls attest
     * the fill for any fillDeadline at or after that time, also once it has passed. A call that attests nothing new
     * succeeds and changes nothing. The input settler only accepts a fill for a time at or before the fill deadline
     * of the order.
     * @param orderId Input chain order identifier.
     * @param output The output that is filled. Must target this oracle on this chain.
     * @param secret The preimage of the output's hashlock.
     * @param fillDeadline The time the fill is attested for: the fill deadline of the order.
     */
    function reveal(
        bytes32 orderId,
        MandateOutput calldata output,
        bytes32 secret,
        uint32 fillDeadline
    ) external {
        (bytes32 hashlock, bytes32 filler) = _readOutput(output);
        if (sha256(abi.encodePacked(secret)) != hashlock) revert WrongSecret();

        bytes32 outputHash = MandateOutputEncodingLib.getMandateOutputHash(output);
        uint256 revealTime = revealedAt[orderId][outputHash];
        if (revealTime == 0) {
            // A reveal at time 0 would not be recorded.
            revealTime = block.timestamp;
            if (revealTime == 0 || revealTime > fillDeadline) revert FillDeadlinePassed();
            // revealTime is at most fillDeadline, a uint32.
            revealedAt[orderId][outputHash] = uint32(revealTime);
            emit SecretRevealed(orderId, hashlock, secret);
        } else if (revealTime > fillDeadline) {
            revert FillDeadlinePassed();
        }

        bytes32 fillDescriptionHash =
            MandateOutputEncodingLib.hashFillDescription(filler, orderId, fillDeadline, output);
        if (_attest(output, fillDescriptionHash)) {
            emit OutputFilled(orderId, filler, fillDeadline, output, output.amount);
        }
    }

    /**
     * @notice Attests that an output was not filled by a fill deadline: its secret was not revealed by then.
     * @dev Anyone can call this function. fillDeadline is named by the caller: the input settler rebuilds the
     * attestation from the deadline of the order, so an attestation for another deadline is inert. Nothing is
     * recorded but the attestation: a secret can still be revealed afterwards, for a later deadline.
     * @param orderId Input chain order identifier.
     * @param output The output that was not filled. Must target this oracle on this chain.
     * @param fillDeadline The fill deadline of the order. block.timestamp must exceed it.
     */
    function attestNotFilled(
        bytes32 orderId,
        MandateOutput calldata output,
        uint32 fillDeadline
    ) external {
        _readOutput(output);
        if (block.timestamp <= fillDeadline) revert FillDeadlineNotPassed();

        uint256 revealTime = revealedAt[orderId][MandateOutputEncodingLib.getMandateOutputHash(output)];
        if (revealTime != 0 && revealTime <= fillDeadline) revert AlreadyFilled();

        bytes32 notFilledDescriptionHash =
            MandateOutputEncodingLib.hashNotFilledDescription(orderId, fillDeadline, output);
        if (_attest(output, notFilledDescriptionHash)) emit OutputNotFilled(orderId, output, fillDeadline);
    }
}
