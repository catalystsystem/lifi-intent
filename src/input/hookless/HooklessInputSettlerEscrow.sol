// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { LibAddress } from "../../libs/LibAddress.sol";

import { OrderPurchase } from "../types/OrderPurchaseType.sol";
import { StandardOrder, StandardOrderType } from "../types/StandardOrderType.sol";

import { InputSettlerEscrow } from "../escrow/InputSettlerEscrow.sol";
import { PurchaseFee } from "./PurchaseFee.sol";

/**
 * @title Hookless Input Settler using an explicit escrow.
 * @notice InputSettlerEscrow where anyone can finalise a proven order to its owner: the solver of its first output,
 * or the purchaser if the order was bought in time. Settling an order needs no action from the party that is paid. It
 * fits orders whose output is filled by a party that cannot, or should not have to, send a transaction on this chain,
 * such as a user paying a Bitcoin address.
 *
 * The settler does not check what the order's outputs ask for, only that their fills are proven. Whoever shows a user
 * an address to pay against an order has to validate the order first: that its outputs ask for that payment, that the
 * fill of its first output is credited to the user, and that its inputs, input oracle and deadlines are as agreed. The
 * inputs are collected when the order is opened: wait for the opening to be final before paying.
 *
 * Differences to InputSettlerEscrow:
 * - `finalise` is open to anyone. `destination` has to be the order owner and `call` has to be empty. An overload
 * without `destination` and `call` finalises to the order owner.
 * - Anyone can purchase an order without a signature. The purchaser pays the inputs: the solver is paid them less the
 * purchase fee, which goes to the owner. The fee is set by the owner and bounded by MAX_PURCHASE_FEE. The signed
 * `purchaseOrder` of InputSettlerEscrow reverts.
 * - `finaliseWithSignature` is not overridden: with a signature of the order owner anyone can finalise to the
 * destination the owner signed, with a callback.
 * - EIP-712 domain "OIFHooklessEscrow".
 *
 * @dev
 * - As anyone can finalise an order, its inputs may be paid out unexpectedly, at any time and by anyone.
 * - Fee-on-transfer tokens are not supported.
 * - A purchase pays the solver the purchaser names before anything is proven. The purchaser carries the risk: if the
 * fill is credited to another solver, or the order is never filled or proven, or it is refunded first, the purchaser
 * is not paid.
 * - The purchase fee is set by `owner()`. The name comes from the Ownable pattern, not from owning anything: the
 * owner holds no part of the contract, its orders or their funds. It can only schedule the fee, bounded by
 * MAX_PURCHASE_FEE and applied after a delay, and is paid it. Without an owner, purchases take no fee.
 */
contract HooklessInputSettlerEscrow is InputSettlerEscrow, PurchaseFee {
    using LibAddress for address;
    using LibAddress for bytes32;
    using StandardOrderType for StandardOrder;

    /// @dev `finalise` was given a call. Anyone can finalise, so finalisation has no callback.
    error CallNotSupported();
    /// @dev `destination` is not the order owner. Anyone can finalise, so the inputs can only be paid to the owner.
    error DestinationNotOrderOwner(bytes32 orderOwner, bytes32 destination);
    /// @dev Orders are purchased without a signature, through the other `purchaseOrder`.
    error SignedPurchaseNotSupported();

    constructor(
        address initialOwner
    ) InputSettlerEscrow() {
        _initializeOwner(initialOwner);
    }

    function _domainName() internal view virtual override returns (string memory) {
        return "OIFHooklessEscrow";
    }

    /**
     * @notice Finalises a proven order, paying its inputs to the order owner. Anyone can call this function.
     * @dev Finalise is not blocked after the expiry of orders.
     * @param order StandardOrder description of the intent.
     * @param solveParams List of solve parameters for when the outputs were filled
     * @param destination Has to be the order owner: the purchaser if the order was bought in time, otherwise
     * `solveParams[0].solver`.
     * @param call Has to be empty.
     */
    function finalise(
        StandardOrder calldata order,
        SolveParams[] calldata solveParams,
        bytes32 destination,
        bytes calldata call
    ) external virtual override {
        if (call.length != 0) revert CallNotSupported();
        _validateDestination(destination);
        _validateInputChain(order.originChainId);

        bytes32 orderId = order.orderIdentifier();
        bytes32 orderOwner = _purchaseGetOrderOwner(orderId, solveParams);
        if (destination != orderOwner) revert DestinationNotOrderOwner(orderOwner, destination);

        _validateFills(order.fillDeadline, order.inputOracle, order.outputs, orderId, solveParams);

        _finalise(order, orderId, solveParams[0].solver, destination);
    }

    /**
     * @notice Finalises a proven order, paying its inputs to the order owner. Anyone can call this function.
     * @dev Finalise is not blocked after the expiry of orders.
     * @param order StandardOrder description of the intent.
     * @param solveParams List of solve parameters for when the outputs were filled
     */
    function finalise(
        StandardOrder calldata order,
        SolveParams[] calldata solveParams
    ) external virtual {
        _validateInputChain(order.originChainId);

        bytes32 orderId = order.orderIdentifier();
        bytes32 orderOwner = _purchaseGetOrderOwner(orderId, solveParams);
        _validateDestination(orderOwner);

        _validateFills(order.fillDeadline, order.inputOracle, order.outputs, orderId, solveParams);

        _finalise(order, orderId, solveParams[0].solver, orderOwner);
    }

    // `finaliseWithSignature` of InputSettlerEscrow is inherited and not overridden. With a signature of the order
    // owner anyone finalises the order to the destination the owner signed, which need not be the owner, and
    // `orderFinalised` is called on that destination if the owner signed a call. The fills have to be proven as for
    // `finalise`. The signature covers the order id, the destination and the call under this settler's EIP-712
    // domain. It carries no expiry and no nonce: it can be used until the order is finalised or refunded, or is
    // purchased from its signer, which makes the purchaser the order owner. An owner that is a contract is asked
    // through ERC-1271 when the signature is submitted.

    // --- Purchase Order --- //

    /**
     * @notice Buys an order from its solver. Anyone can call this function and no signature is needed.
     * @dev The purchaser pays each input: `orderSolvedByIdentifier` is paid it less the purchase fee, which goes to the
     * owner. The purchaser becomes the order owner for that solver: if the fill of the order's first output is credited
     * to it, the order is finalised to the purchaser. Native inputs are paid with msg.value, which has to be exactly
     * their sum.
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
    ) external payable virtual {
        _validateInputChain(order.originChainId);
        _validateTimestampHasNotPassed(order.expires);
        if (expiryTimestamp < block.timestamp) revert Expired();
        if (purchaser == address(0)) revert InvalidPurchaser();
        _validateDestination(orderSolvedByIdentifier);

        bytes32 orderId = order.orderIdentifier();
        if (orderStatus[orderId] != OrderStatus.Deposited) revert InvalidOrderStatus();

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
        uint256 nativeAmount;
        for (uint256 i; i < numInputs; ++i) {
            if (inputs[i][0] == 0) nativeAmount += inputs[i][1];
        }
        if (msg.value != nativeAmount) revert InvalidNativeValue(nativeAmount, msg.value);
        for (uint256 i; i < numInputs; ++i) {
            uint256[2] calldata input = inputs[i];
            // The fee is rounded down: the solver is never paid less than its exact share.
            uint256 feeAmount = _calcFee(input[1], fee);
            _transferFromSender(input[0], solver, input[1] - feeAmount);
            if (feeAmount > 0) _transferFromSender(input[0], feeRecipient, feeAmount);
        }

        // Validate that the order was not settled while the inputs were paid.
        if (orderStatus[orderId] != OrderStatus.Deposited) revert ReentrancyDetected();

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
    ) external payable virtual override {
        revert SignedPurchaseNotSupported();
    }
}
