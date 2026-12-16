// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { LibAddress } from "../../libs/LibAddress.sol";

import { OrderPurchase } from "../types/OrderPurchaseType.sol";
import { StandardOrder } from "../types/StandardOrderType.sol";

import { InputSettlerCompact } from "../compact/InputSettlerCompact.sol";
import { PurchaseFee } from "./PurchaseFee.sol";

/**
 * @title Hookless Input Settler supporting `The Compact`.
 * @notice InputSettlerCompact where anyone can finalise a proven order to its owner: the solver of its first output,
 * or the purchaser if the order was bought in time. Settling an order needs no action from the party that is paid. It
 * fits orders whose output is filled by a party that cannot, or should not have to, send a transaction on this chain,
 * such as a user paying a Bitcoin address.
 *
 * The settler does not check what the order's outputs ask for, only that their fills are proven. Whoever shows a user
 * an address to pay against an order has to validate the order first: that its outputs ask for that payment, that the
 * fill of its first output is credited to the user, and that its inputs, input oracle and deadlines are as agreed. The
 * Compact has to honour the claim: check the lock, its allocator and the sponsor's authorisation before paying.
 *
 * Differences to InputSettlerCompact:
 * - `finalise` is open to anyone. `destination` has to be the order owner and `call` has to be empty. An overload
 * without `destination` and `call` finalises to the order owner.
 * - If The Compact cannot withdraw an input to an owner without a lock tag, it transfers the resource lock instead.
 * Only the owner can finalise an order that way: for anyone else it reverts.
 * - Anyone can purchase an order without a signature. The purchaser pays the inputs: the solver is paid them less the
 * purchase fee, which goes to the owner. The fee is set by the owner and bounded by MAX_PURCHASE_FEE. The signed
 * `purchaseOrder` of InputSettlerCompact reverts.
 * - `finaliseWithSignature` is not overridden: with a signature of the order owner anyone can finalise to the
 * destination the owner signed, with a callback. If The Compact transfers the resource lock to a destination without
 * a lock tag, it reverts unless the caller is that destination.
 * - EIP-712 domain "OIFHooklessCompact".
 *
 * @dev
 * - As anyone can finalise an order, its inputs may be paid out unexpectedly, at any time before it expires and by
 * anyone.
 * - Fee-on-transfer tokens are not supported.
 * - A purchase pays the solver the purchaser names before anything is proven. The purchaser carries the risk: if the
 * fill is credited to another solver, or the order is never filled or proven, or it expires first, the purchaser is
 * not paid.
 * - The purchase fee is set by `owner()`. The name comes from the Ownable pattern, not from owning anything: the
 * owner holds no part of the contract, its orders or their funds. It can only schedule the fee, bounded by
 * MAX_PURCHASE_FEE and applied after a delay, and is paid it. Without an owner, purchases take no fee.
 * - There is no `refundOnNonFill`: this contract does not read the proof of a non-fill and returns nothing on it.
 * The allocator decides whether and when it observes that proof: it can then let the sponsor withdraw or reuse the
 * locked tokens before the order expires, and refuse to authorise a later claim.
 * - An oracle that attests a non-fill may refuse the proof of a fill of that output from then on. An order that was
 * filled and not proven before that can then never be finalised, whatever the allocator does. A fill has to be
 * proven before the oracle gives it up.
 */
contract HooklessInputSettlerCompact is InputSettlerCompact, PurchaseFee {
    using LibAddress for address;
    using LibAddress for bytes32;

    /// @dev `finalise` was given a call. Anyone can finalise, so finalisation has no callback.
    error CallNotSupported();
    /// @dev `destination` is not the order owner. Anyone can finalise, so the inputs can only be paid to the owner.
    error DestinationNotOrderOwner(bytes32 orderOwner, bytes32 destination);
    /// @dev Orders are purchased without a signature, through the other `purchaseOrder`.
    error SignedPurchaseNotSupported();
    /// @dev A token could not be withdrawn to the address that is paid. Only that address, as the caller, can accept
    /// the resource lock instead.
    error WithdrawalFailed();

    constructor(
        address compact,
        address initialOwner
    ) InputSettlerCompact(compact) {
        _initializeOwner(initialOwner);
    }

    function _domainName() internal view virtual override returns (string memory) {
        return "OIFHooklessCompact";
    }

    /**
     * @notice Finalises a proven order, paying its inputs to the order owner. Anyone can call this function.
     * @param order StandardOrder signed in conjunction with a Compact to form an order
     * @param signatures A signature for the sponsor and the allocator. abi.encode(bytes(sponsorSignature),
     * bytes(allocatorData))
     * @param solveParams List of solve parameters for when the outputs were filled
     * @param destination Has to be the order owner: the purchaser if the order was bought in time, otherwise
     * `solveParams[0].solver`.
     * @param call Has to be empty.
     */
    function finalise(
        StandardOrder calldata order,
        bytes calldata signatures,
        SolveParams[] calldata solveParams,
        bytes32 destination,
        bytes calldata call
    ) external virtual override {
        if (call.length != 0) revert CallNotSupported();
        _validateDestination(destination);
        _validateInputChain(order.originChainId);

        bytes32 orderId = _orderIdentifier(order);
        bytes32 orderOwner = _purchaseGetOrderOwner(orderId, solveParams);
        if (destination != orderOwner) revert DestinationNotOrderOwner(orderOwner, destination);

        _validateFills(order.fillDeadline, order.inputOracle, order.outputs, orderId, solveParams);

        _finalise(order, signatures, orderId, solveParams[0].solver, destination);
    }

    /**
     * @notice Finalises a proven order, paying its inputs to the order owner. Anyone can call this function.
     * @param order StandardOrder signed in conjunction with a Compact to form an order
     * @param signatures A signature for the sponsor and the allocator. abi.encode(bytes(sponsorSignature),
     * bytes(allocatorData))
     * @param solveParams List of solve parameters for when the outputs were filled
     */
    function finalise(
        StandardOrder calldata order,
        bytes calldata signatures,
        SolveParams[] calldata solveParams
    ) external virtual {
        _validateInputChain(order.originChainId);

        bytes32 orderId = _orderIdentifier(order);
        bytes32 orderOwner = _purchaseGetOrderOwner(orderId, solveParams);
        _validateDestination(orderOwner);

        _validateFills(order.fillDeadline, order.inputOracle, order.outputs, orderId, solveParams);

        _finalise(order, signatures, orderId, solveParams[0].solver, orderOwner);
    }

    // `finaliseWithSignature` of InputSettlerCompact is inherited and not overridden. With a signature of the order
    // owner anyone finalises the order to the destination the owner signed, which need not be the owner, and
    // `orderFinalised` is called on that destination if the owner signed a call. The fills have to be proven and The
    // Compact has to accept the claim as for `finalise`. The signature covers the order id, the destination and the
    // call under this settler's EIP-712 domain. It carries no expiry and no nonce: it can be used until the order is
    // finalised or expires, or is purchased from its signer, which makes the purchaser the order owner. An owner that
    // is a contract is asked through ERC-1271 when the signature is submitted.
    // The check of `_finalise` below is keyed to the address that is paid: on this path the signed destination, not
    // the order owner. If The Compact transfers the resource lock to a destination without a lock tag, the call
    // reverts unless the caller is that destination. Being the order owner does not exempt a caller.

    /**
     * @notice Claims the order to `destination` as InputSettlerCompact does. If The Compact pays any input as the
     * resource lock where a withdrawal was asked for, reverts unless the caller is the address that is paid: the order
     * owner in `finalise`, the signed destination in `finaliseWithSignature`.
     * @dev A withdrawal leaves the payee's balance of a lock unchanged, or lowers it by the claimed amount for a payee
     * that is the sponsor. The fallback transfers the lock to the payee and leaves it higher than that.
     */
    function _finalise(
        StandardOrder calldata order,
        bytes calldata signatures,
        bytes32 orderId,
        bytes32 solver,
        bytes32 destination
    ) internal virtual override {
        address payee = destination.fromIdentifier();
        // A destination with a lock tag asks for the resource lock, not for a withdrawal.
        if (msg.sender == payee || uint256(destination) >> 160 != 0) {
            return super._finalise(order, signatures, orderId, solver, destination);
        }

        uint256[2][] calldata inputs = order.inputs;
        uint256 numInputs = inputs.length;
        uint256[] memory balances = new uint256[](numInputs);
        for (uint256 i; i < numInputs; ++i) {
            balances[i] = COMPACT.balanceOf(payee, inputs[i][0]);
        }

        super._finalise(order, signatures, orderId, solver, destination);

        bool payeeIsSponsor = payee == order.user;
        for (uint256 i; i < numInputs; ++i) {
            uint256 tokenId = inputs[i][0];
            uint256 balance = COMPACT.balanceOf(payee, tokenId);
            if (payeeIsSponsor) {
                // Inputs may repeat a lock: each one withdrawn lowers the sponsor's balance of it.
                for (uint256 j; j < numInputs; ++j) {
                    if (inputs[j][0] == tokenId) balance += inputs[j][1];
                }
            }
            if (balance > balances[i]) revert WithdrawalFailed();
        }
    }

    // --- Purchase Order --- //

    /**
     * @notice Buys an order from its solver. Anyone can call this function and no signature is needed.
     * @dev The purchaser pays each input in its underlying token: `orderSolvedByIdentifier` is paid it less the
     * purchase fee, which goes to the owner. The purchaser becomes the order owner for that solver: if the fill of the
     * order's first output is credited to it, the order is finalised to the purchaser.
     * @param order Order to purchase.
     * @param orderSolvedByIdentifier Solver to buy the order from: the address in its rightmost 20 bytes, not 0. It is
     * not compared with a fill: it is paid at once, and if the fill is credited to another solver the purchaser is
     * not paid.
     * @param purchaser The new order owner.
     * @param expiryTimestamp Reverts if the purchase is executed after this time.
     */
    function purchaseOrder(
        StandardOrder calldata order,
        bytes32 orderSolvedByIdentifier,
        address purchaser,
        uint256 expiryTimestamp
    ) external virtual {
        _validateInputChain(order.originChainId);
        _validateTimestampHasNotPassed(order.expires);
        if (expiryTimestamp < block.timestamp) revert Expired();
        if (purchaser == address(0)) revert InvalidPurchaser();
        _validateDestination(orderSolvedByIdentifier);

        bytes32 orderId = _orderIdentifier(order);
        if (orderStatus[orderId] != OrderStatus.None) revert AlreadyClaimed();

        address feeRecipient = owner();
        uint64 fee = feeRecipient != address(0) ? purchaseFee : 0;

        // Canonicalize so any bytes32 encoding sharing the lower 160 bits maps to the same slot.
        address solver = orderSolvedByIdentifier.fromIdentifier();
        bytes32 cleanSolver = solver.toIdentifier();
        Purchased storage purchased = purchasedOrders[cleanSolver][orderId];
        if (purchased.purchaser != bytes32(0)) revert AlreadyPurchased();
        // lastOrderTimestamp stays 0: the purchase applies whenever the order was filled.
        purchased.purchaser = purchaser.toIdentifier();

        uint256[2][] calldata inputs = order.inputs;
        uint256 numInputs = inputs.length;
        for (uint256 i; i < numInputs; ++i) {
            uint256[2] calldata input = inputs[i];
            // The fee is rounded down: the solver is never paid less than its exact share.
            uint256 feeAmount = _calcFee(input[1], fee);
            _transferFromSender(input[0], solver, input[1] - feeAmount);
            if (feeAmount > 0) _transferFromSender(input[0], feeRecipient, feeAmount);
        }

        // Validate that the order was not claimed while the inputs were paid.
        if (orderStatus[orderId] != OrderStatus.None) revert AlreadyClaimed();

        emit OrderPurchased(orderId, cleanSolver, purchaser.toIdentifier());
    }

    /**
     * @notice Orders are purchased without a signature, through the other `purchaseOrder`.
     */
    function purchaseOrder(
        OrderPurchase calldata,
        StandardOrder calldata,
        bytes32,
        bytes32,
        uint256,
        bytes calldata
    ) external virtual override {
        revert SignedPurchaseNotSupported();
    }
}
