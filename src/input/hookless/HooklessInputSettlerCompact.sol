// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { TheCompact } from "the-compact/src/TheCompact.sol";
import { BatchClaim } from "the-compact/src/types/BatchClaims.sol";
import { BatchClaimComponent, Component } from "the-compact/src/types/Components.sol";

import { EIP712 } from "openzeppelin/utils/cryptography/EIP712.sol";

import { IHooklessInputSettlerCompact } from "../../interfaces/IHooklessInputSettlerCompact.sol";

import { BytesLib } from "../../libs/BytesLib.sol";
import { LibAddress } from "../../libs/LibAddress.sol";

import { StandardOrder, StandardOrderType } from "../types/StandardOrderType.sol";

import { InputSettlerBase } from "../InputSettlerBase.sol";

/**
 * @title Hookless Input Settler supporting `The Compact`
 * @notice Claims the single resource lock of an order for whoever the order's input oracle credited for the fill of
 * the order's output. Anyone can finalise a proven order: settling it needs no action from the party that is paid.
 * This is the difference to InputSettlerCompact, where the solver that filled the output has to finalise or sign, and
 * decides where the input goes.
 *
 * It fits orders whose output is filled by a party that cannot, or should not have to, sign or send a transaction on
 * this chain. `order.user` is the sponsor of the lock. An order that is not finalised before it expires is never
 * claimed, so there is nothing to refund.
 * @dev Accepts only orders with exactly one ERC-20 input and exactly one output. The settler does not read the
 * output: who is credited for a fill is up to the input oracle and the order's output. There is no finalisation
 * signed by the solver and no governance fee. No address has a privileged role. The claim still needs the sponsor's
 * and the allocator's authorisation.
 *
 * Hookless: the settler has no callbacks. A finalisation carries no call. The only contracts the settler calls are
 * The Compact and the input oracle.
 *
 * Before relying on it, note that:
 * - Nothing in the settler checks the order's output: not its oracle, settler, chain, token, amount or recipient, and
 * not its context or callback data. Nor is an order opened: nothing is checked before it is finalised. Whoever shows
 * a user a Bitcoin address, or anything else to pay against an order, has to validate the order first: that its
 * output asks for the payment the user is about to make, that the fill of that output will be credited to the user,
 * that its input, input oracle and deadlines are as agreed, and that The Compact will honour the claim, which
 * depends on the lock, its allocator and the sponsor's authorisation. An order whose output can never be proven, or
 * whose claim The Compact refuses, is never finalised.
 * - The settler pays on the word of `order.inputOracle`: the solver it attests for the fill is paid, whoever calls
 * `finalise`. What counts as a fill and who is credited for it is up to that oracle. If the oracle attests more than
 * one fill of an order, the caller of `finalise` chooses which of the attested solvers is paid.
 * - The attested solver is paid as an address of this chain: the underlying token of the lock is withdrawn to it. A
 * solver identifier that is not an address, because any of its leftmost 12 bytes is set or because it is 0, cannot
 * be finalised to, although the output was filled. The leftmost 12 bytes are not read as a lock tag. The settler
 * does not refuse a solver that is the settler itself: the input paid to it is lost.
 * - The solver is paid in a transaction and at a time it does not choose. Do not rely on a call to the solver to
 * account for the payment. `finalise` with a `call` argument exists only for callers of the standard settler
 * interface and reverts unless `call` is empty.
 * - Do not rely on The Compact's withdrawal fallback. The Compact does not revert if the withdrawal to the solver
 * fails, be it because the token refuses the solver or because the caller supplied too little gas: it transfers the
 * resource lock to the solver instead. Only the solver can finalise an order that way, for anyone else the
 * finalisation reverts. A solver that cannot receive the token therefore has to finalise the order itself.
 * - A proven order has to be finalised before `order.expires`: The Compact rejects the claim from then on. The
 * settler enforces no time between an order's fill deadline and its expiry, so an order can leave too little to
 * prove and finalise it.
 */
contract HooklessInputSettlerCompact is InputSettlerBase, IHooklessInputSettlerCompact {
    using LibAddress for uint256;

    /// @dev The order has already been claimed.
    error AlreadyClaimed();
    /// @dev `finalise` was given a call. Finalisation has no callback.
    error CallNotSupported();
    /// @dev `destination` is not the solver attested for the fill. The input can only be paid to that solver.
    error DestinationNotSolver(bytes32 solver, bytes32 destination);
    /// @dev Native token is not supported.
    error NativeTokenNotSupported();
    /// @dev The order does not have exactly one input.
    error NotSingleInput(uint256 numInputs);
    /// @dev The order does not have exactly one output.
    error NotSingleOutput(uint256 numOutputs);
    /// @dev The solver attested for the fill is not an address: any of its leftmost 12 bytes is set, or it is 0.
    error SolverNotAnAddress(bytes32 solver);
    /// @dev The user cannot be the settler.
    error UserCannotBeSettler();
    /// @dev The token could not be withdrawn to the solver. Only the solver can accept the resource lock instead.
    error WithdrawalFailed();

    mapping(bytes32 orderId => OrderStatus) public orderStatus;

    TheCompact public immutable COMPACT;

    constructor(
        address compact
    ) EIP712("OIFHooklessCompact", "1") {
        COMPACT = TheCompact(compact);
    }

    // --- Order --- //

    /**
     * @notice Computes the order identifier for a Standard Order.
     * @param order The Standard Order.
     * @return The order identifier.
     */
    function orderIdentifier(
        StandardOrder calldata order
    ) external view returns (bytes32) {
        return StandardOrderType.orderIdentifier(order);
    }

    /**
     * @notice Validates that an order is one this settler can claim: exactly one ERC-20 input, exactly one output and
     * a sponsor that is not the settler.
     * @dev The output is counted and not read.
     * @param order The Standard Order.
     */
    function _validateOrder(
        StandardOrder calldata order
    ) internal view {
        if (order.inputs.length != 1) revert NotSingleInput(order.inputs.length);
        if (order.outputs.length != 1) revert NotSingleOutput(order.outputs.length);
        if (order.inputs[0][0].fromIdentifier() == address(0)) revert NativeTokenNotSupported();
        // The Compact skips signature checks for msg.sender. Ensure no accidental intents are issued.
        if (order.user == address(this)) revert UserCannotBeSettler();
    }

    // --- Finalise Orders --- //

    /**
     * @notice Finalises a proven order, claiming its resource lock for the solver the input oracle attested for the
     * fill of its output. Anyone can call this function.
     * @dev The Compact rejects the claim once the order has expired. If The Compact transfers the solver the resource
     * lock because the token could not be withdrawn, the call reverts unless the caller is the solver.
     * @param order StandardOrder signed in conjunction with a Compact to form an order.
     * @param signatures A signature for the sponsor and the allocator. abi.encode(bytes(sponsorSignature),
     * bytes(allocatorData))
     * @param solveParams Timestamp and attested solver of the fill of the order's output.
     * @param destination Has to be the attested solver, `solveParams[0].solver`.
     */
    function finalise(
        StandardOrder calldata order,
        bytes calldata signatures,
        SolveParams[] calldata solveParams,
        bytes32 destination
    ) external {
        _finalise(order, signatures, solveParams, destination);
    }

    /**
     * @notice Finalises a proven order through the signature of the standard settler's `finalise`. Anyone can call
     * this function.
     * @dev It is the function above for callers that pass a `call` argument. There is no callback.
     * @param order StandardOrder signed in conjunction with a Compact to form an order.
     * @param signatures A signature for the sponsor and the allocator. abi.encode(bytes(sponsorSignature),
     * bytes(allocatorData))
     * @param solveParams Timestamp and attested solver of the fill of the order's output.
     * @param destination Has to be the attested solver, `solveParams[0].solver`.
     * @param call Has to be empty.
     */
    function finalise(
        StandardOrder calldata order,
        bytes calldata signatures,
        SolveParams[] calldata solveParams,
        bytes32 destination,
        bytes calldata call
    ) external {
        if (call.length != 0) revert CallNotSupported();
        _finalise(order, signatures, solveParams, destination);
    }

    /**
     * @notice Validates that the input oracle attests the fill of an order's output by `solveParams[0].solver`,
     * marks the order claimed and claims its resource lock for that solver.
     * @param order StandardOrder signed in conjunction with a Compact to form an order.
     * @param signatures A signature for the sponsor and the allocator. abi.encode(bytes(sponsorSignature),
     * bytes(allocatorData))
     * @param solveParams Timestamp and attested solver of the fill of the order's output.
     * @param destination Has to be the attested solver, `solveParams[0].solver`.
     */
    function _finalise(
        StandardOrder calldata order,
        bytes calldata signatures,
        SolveParams[] calldata solveParams,
        bytes32 destination
    ) internal {
        _validateInputChain(order.originChainId);
        _validateOrder(order);

        bytes32 orderId = StandardOrderType.orderIdentifier(order);
        // The order has exactly one output, so exactly one solve parameter passes.
        _validateFills(order.fillDeadline, order.inputOracle, order.outputs, orderId, solveParams);

        bytes32 solver = solveParams[0].solver;
        if (destination != solver) revert DestinationNotSolver(solver, destination);
        // The solver is paid as an address. An identifier that is not one is neither truncated into one nor read as
        // an address with a lock tag.
        if (uint256(solver) >> 160 != 0 || solver == bytes32(0)) revert SolverNotAnAddress(solver);

        // The order is marked before The Compact is called: the allocator and the token are called during the claim
        // and cannot claim the order again.
        if (orderStatus[orderId] != OrderStatus.None) revert AlreadyClaimed();
        orderStatus[orderId] = OrderStatus.Claimed;

        _claimToSolver(order, signatures, uint256(solver).fromIdentifier());

        emit Finalised(orderId, solver, destination);
    }

    /**
     * @notice Claims the resource lock of an order for the attested solver, as a withdrawal of the underlying token.
     * Only the solver can accept the resource lock in place of the withdrawal.
     * @param order The Standard Order.
     * @param signatures A signature for the sponsor and the allocator. abi.encode(bytes(sponsorSignature),
     * bytes(allocatorData))
     * @param solver Address the token is withdrawn to.
     */
    function _claimToSolver(
        StandardOrder calldata order,
        bytes calldata signatures,
        address solver
    ) internal {
        bool withdrawalRequired = msg.sender != solver;
        uint256 lockId = order.inputs[0][0];
        uint256 lockBalance = withdrawalRequired ? COMPACT.balanceOf(solver, lockId) : 0;

        // A claimant without a lock tag asks The Compact for a withdrawal.
        _claim(order, BytesLib.toBytes(signatures, 0x00), BytesLib.toBytes(signatures, 0x20), uint256(uint160(solver)));

        // A resource lock transferred to the solver raises its balance. For a solver that is the sponsor it leaves
        // the balance unchanged, where a withdrawal lowers it.
        if (withdrawalRequired) {
            uint256 newLockBalance = COMPACT.balanceOf(solver, lockId);
            if (solver == order.user ? newLockBalance >= lockBalance : newLockBalance > lockBalance) {
                revert WithdrawalFailed();
            }
        }
    }

    /**
     * @notice Claims the resource lock of an order to a single claimant.
     * @param order The Standard Order.
     * @param sponsorSignature The sponsor's signature for the Compact Claim. Is not used for a registered compact.
     * @param allocatorData The allocator's authorisation of the Compact Claim.
     * @param claimant Claimant as The Compact reads it: a lock tag in the leftmost 12 bytes and the receiver. A lock
     * tag of 0 withdraws the token.
     */
    function _claim(
        StandardOrder calldata order,
        bytes calldata sponsorSignature,
        bytes calldata allocatorData,
        uint256 claimant
    ) internal {
        uint256[2] calldata input = order.inputs[0];
        uint256 amount = input[1];

        Component[] memory components = new Component[](1);
        components[0] = Component({ claimant: claimant, amount: amount });
        BatchClaimComponent[] memory batchClaimComponents = new BatchClaimComponent[](1);
        batchClaimComponents[0] = BatchClaimComponent({ id: input[0], allocatedAmount: amount, portions: components });

        require(
            COMPACT.batchClaim(
                BatchClaim({
                    allocatorData: allocatorData,
                    sponsorSignature: sponsorSignature,
                    sponsor: order.user,
                    nonce: order.nonce,
                    expires: order.expires,
                    witness: StandardOrderType.witnessHash(order),
                    witnessTypestring: string(StandardOrderType.BATCH_COMPACT_SUB_TYPES),
                    claims: batchClaimComponents
                })
            ) != bytes32(0)
        );
    }
}
