// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IERC20 } from "openzeppelin/token/ERC20/IERC20.sol";
import { SafeERC20 } from "openzeppelin/token/ERC20/utils/SafeERC20.sol";
import { ReentrancyGuardTransient } from "openzeppelin/utils/ReentrancyGuardTransient.sol";
import { EIP712 } from "openzeppelin/utils/cryptography/EIP712.sol";
import { ISignatureTransfer } from "permit2/src/interfaces/ISignatureTransfer.sol";

import { IERC3009 } from "../../interfaces/IERC3009.sol";
import { IHooklessInputSettlerEscrow } from "../../interfaces/IHooklessInputSettlerEscrow.sol";

import { LibAddress } from "../../libs/LibAddress.sol";
import { PayoutContextLib } from "../../libs/PayoutContextLib.sol";

import { MandateOutput } from "../types/MandateOutputType.sol";
import { StandardOrder, StandardOrderType } from "../types/StandardOrderType.sol";

import { InputSettlerBase } from "../InputSettlerBase.sol";
import { Permit2WitnessType } from "../escrow/Permit2WitnessType.sol";
import { UnsignedPurchase } from "./UnsignedPurchase.sol";

/**
 * @title Hookless Input Settler using an explicit escrow.
 * @notice Settles Bitcoin payout orders: a solver, as `order.user`, escrows one ERC-20 input for a Bitcoin payment
 * made by a user that has no key on this chain. Once the payment is proven anyone may finalise the order, which pays
 * the input to the order's owner: its purchaser, or else the payout recipient fixed in the output's context.
 * @dev Accepts only orders with exactly one ERC-20 input and one output carrying a valid payout context. There are no
 * callbacks, no signed finalisation, no refund before expiry, no fees on the input and no native inputs.
 *
 * If an order has not been finalised before `order.expires`, anyone may call `::refund` to return the input to
 * `order.user`. Finalise is not blocked after expiry: the first of the two wins. MIN_PROOF_WINDOW is the least time an
 * order leaves between the last valid payment and that race.
 *
 * Every collection has to raise the escrow's balance by exactly the input amount, which rejects tokens that take a fee
 * from the amount transferred. Tokens that rebase, or that charge the sender on top of the amount, must not be
 * escrowed: the escrow holds one balance per token and other orders would pay the difference.
 *
 * No function that moves tokens can be entered from within another. Balances are compared across calls to tokens, which
 * is only sound if such calls do not nest: a nested collection would be counted for both orders.
 */
contract HooklessInputSettlerEscrow is
    InputSettlerBase,
    UnsignedPurchase,
    ReentrancyGuardTransient,
    IHooklessInputSettlerEscrow
{
    using StandardOrderType for StandardOrder;
    using LibAddress for bytes32;
    using LibAddress for uint256;

    error CallNotSupported();
    /// @dev Nothing can be called on Bitcoin: the output cannot carry callback data.
    error CallbackNotSupported();
    error DestinationNotOrderOwner(bytes32 orderOwner, bytes32 destination);
    /// @dev A collection did not increase the escrow's balance by exactly the input amount.
    error InvalidBalanceDelta(uint256 expectedBalance, uint256 actualBalance);
    error InvalidOrderStatus();
    error NativeTokenNotSupported();
    error NotSingleInput(uint256 numInputs);
    error NotSingleOutput(uint256 numOutputs);
    /// @dev `expires - fillDeadline` is less than MIN_PROOF_WINDOW.
    error ProofWindowTooShort(uint32 minProofWindow, uint32 proofWindow);
    error SignatureNotSupported(bytes1);

    event Open(bytes32 indexed orderId, StandardOrder order);
    event Refunded(bytes32 indexed orderId);

    /// Signature types allowed.
    bytes1 internal constant SIGNATURE_TYPE_PERMIT2 = 0x00;
    bytes1 internal constant SIGNATURE_TYPE_3009 = 0x01;
    bytes1 internal constant SIGNATURE_TYPE_SELF = 0xff;

    /// @notice Least time an order has to leave between its fill deadline and its expiry.
    uint32 public immutable MIN_PROOF_WINDOW;

    mapping(bytes32 orderId => OrderStatus) public orderStatus;

    constructor(
        uint32 minProofWindow,
        address initialOwner,
        uint64 initialPurchaseFee
    ) EIP712("OIFHooklessEscrow", "1") UnsignedPurchase(initialOwner, initialPurchaseFee) {
        MIN_PROOF_WINDOW = minProofWindow;
    }

    /**
     * @notice Returns the Permit2 contract used to collect escrowed inputs.
     * @dev Defaults to the canonical cross-chain Permit2 deployment. Override on chains where Permit2 is deployed at a
     * different address.
     */
    function _PERMIT2() internal pure virtual returns (ISignatureTransfer) {
        return ISignatureTransfer(0x000000000022D473030F116dDEE9F6B43aC78BA3);
    }

    function orderIdentifier(
        StandardOrder calldata order
    ) external view returns (bytes32) {
        return order.orderIdentifier();
    }

    // --- Open --- //

    /**
     * @notice Opens an order for `order.user`. The input is collected from msg.sender.
     * @param order StandardOrder representing the payout order.
     */
    function open(
        StandardOrder calldata order
    ) external nonReentrant {
        (bytes32 orderId, address token, uint256 amount, uint256 expectedBalance) = _beforeCollect(order);
        SafeERC20.safeTransferFrom(IERC20(token), msg.sender, address(this), amount);
        _afterCollect(order, orderId, token, expectedBalance);
    }

    /**
     * @notice Opens an order for `order.user`. The input is collected from `sponsor` through transferFrom, Permit2 or
     * ERC-3009.
     * @param order StandardOrder representing the payout order.
     * @param sponsor Address to collect the input from.
     * @param signature Allowance signature from sponsor with a signature type encoded as:
     * - SIGNATURE_TYPE_PERMIT2:  b1:0x00 | bytes:signature
     * - SIGNATURE_TYPE_3009:     b1:0x01 | bytes:signature
     * If the sponsor is the caller, an empty signature collects the input through transferFrom.
     */
    function openFor(
        StandardOrder calldata order,
        address sponsor,
        bytes calldata signature
    ) external nonReentrant {
        (bytes32 orderId, address token, uint256 amount, uint256 expectedBalance) = _beforeCollect(order);

        // Check the first byte of the signature for signature type then collect the input.
        bytes1 signatureType = signature.length > 0 ? signature[0] : SIGNATURE_TYPE_SELF;
        if (msg.sender == sponsor && signatureType == SIGNATURE_TYPE_SELF) {
            SafeERC20.safeTransferFrom(IERC20(token), msg.sender, address(this), amount);
        } else if (signatureType == SIGNATURE_TYPE_PERMIT2) {
            _collectWithPermit2(order, token, amount, sponsor, signature[1:]);
        } else if (signatureType == SIGNATURE_TYPE_3009) {
            // The nonce is the order identifier, which selects the order the authorization is for.
            // forgefmt: disable-next-line
            IERC3009(token).receiveWithAuthorization({
                from: sponsor,
                to: address(this),
                value: amount,
                validAfter: 0,
                validBefore: order.fillDeadline,
                nonce: orderId,
                signature: signature[1:]
            });
        } else {
            revert SignatureNotSupported(signatureType);
        }

        _afterCollect(order, orderId, token, expectedBalance);
    }

    /**
     * @notice Validates the shape of a payout order: exactly one ERC-20 input and one output with a payout context.
     * @dev Only orders of this shape are ever Deposited, which the other entrypoints rely on.
     * @return token Token of the order's input.
     * @return amount Amount of the order's input.
     */
    function _validateShape(
        StandardOrder calldata order
    ) internal pure returns (address token, uint256 amount) {
        uint256[2][] calldata inputs = order.inputs;
        if (inputs.length != 1) revert NotSingleInput(inputs.length);
        MandateOutput[] calldata outputs = order.outputs;
        if (outputs.length != 1) revert NotSingleOutput(outputs.length);
        if (outputs[0].callbackData.length != 0) revert CallbackNotSupported();

        // Dirty bits are part of the order identifier but not of what a sponsor signs for Permit2. Rejecting them
        // ensures a signed order has exactly 1 order identifier.
        token = inputs[0][0].validatedCleanAddress();
        if (token == address(0)) revert NativeTokenNotSupported();
        amount = inputs[0][1];

        PayoutContextLib.decode(outputs[0].context);
    }

    /**
     * @notice Validates an order and marks it as Deposited ahead of its collection.
     * @dev expectedBalance is the balance of the input token the escrow has to hold once the input has been collected.
     * Reading the balance also ensures the token has code.
     */
    function _beforeCollect(
        StandardOrder calldata order
    ) internal returns (bytes32 orderId, address token, uint256 amount, uint256 expectedBalance) {
        _validateInputChain(order.originChainId);
        _validateTimestampHasNotPassed(order.fillDeadline);
        _validateTimestampHasNotPassed(order.expires);
        _validateFillDeadlineBeforeExpiry(order.fillDeadline, order.expires);
        uint32 proofWindow = order.expires - order.fillDeadline;
        if (proofWindow < MIN_PROOF_WINDOW) revert ProofWindowTooShort(MIN_PROOF_WINDOW, proofWindow);
        _validateUser(order.user);
        (token, amount) = _validateShape(order);

        orderId = order.orderIdentifier();

        if (orderStatus[orderId] != OrderStatus.None) revert InvalidOrderStatus();
        // Mark order as deposited. If we can't make the deposit, we will revert and it will unmark it.
        orderStatus[orderId] = OrderStatus.Deposited;

        expectedBalance = IERC20(token).balanceOf(address(this)) + amount;
    }

    /**
     * @notice Validates that the escrow received exactly the input of an order.
     */
    function _afterCollect(
        StandardOrder calldata order,
        bytes32 orderId,
        address token,
        uint256 expectedBalance
    ) internal {
        uint256 actualBalance = IERC20(token).balanceOf(address(this));
        if (actualBalance != expectedBalance) revert InvalidBalanceDelta(expectedBalance, actualBalance);

        emit Open(orderId, order);
    }

    /**
     * @notice Collects the input through Permit2, using the batch permit and witness of the standard escrow settler.
     * @param signer Provider of the Permit2 funds and signer of the order.
     * @param signature Permit2 signature with Permit2Witness representing `order` signed by `signer`.
     */
    function _collectWithPermit2(
        StandardOrder calldata order,
        address token,
        uint256 amount,
        address signer,
        bytes calldata signature
    ) internal {
        ISignatureTransfer.TokenPermissions[] memory permitted = new ISignatureTransfer.TokenPermissions[](1);
        permitted[0] = ISignatureTransfer.TokenPermissions({ token: token, amount: amount });
        ISignatureTransfer.SignatureTransferDetails[] memory transferDetails =
            new ISignatureTransfer.SignatureTransferDetails[](1);
        transferDetails[0] = ISignatureTransfer.SignatureTransferDetails({ to: address(this), requestedAmount: amount });

        _PERMIT2()
            .permitWitnessTransferFrom(
                ISignatureTransfer.PermitBatchTransferFrom({
                    permitted: permitted, nonce: order.nonce, deadline: order.fillDeadline
                }),
                transferDetails,
                signer,
                Permit2WitnessType.Permit2WitnessHash(order),
                Permit2WitnessType.PERMIT2_PERMIT2_TYPESTRING,
                signature
            );
    }

    // --- Refund --- //

    /**
     * @notice Refunds an order that has not been finalised before it expired. Anyone can call this function.
     * @param order StandardOrder description of the payout order.
     */
    function refund(
        StandardOrder calldata order
    ) external nonReentrant {
        _validateInputChain(order.originChainId);
        _validateTimestampHasPassed(order.expires);

        bytes32 orderId = order.orderIdentifier();
        _resolveLock(orderId, order.inputs, order.user, OrderStatus.Refunded);
        emit Refunded(orderId);
    }

    // --- Finalise --- //

    /**
     * @notice Finalises a proven order, paying its input to its owner. Anyone can call this function.
     * @dev Finalise is not blocked after the expiry of orders.
     * @param order StandardOrder description of the payout order.
     * @param solveParams Timestamp and attested solver of the fill of the order's output.
     * @param destination Has to be the order's owner: its purchaser, or else its payout recipient.
     * @param call Has to be empty.
     */
    function finalise(
        StandardOrder calldata order,
        SolveParams[] calldata solveParams,
        bytes32 destination,
        bytes calldata call
    ) external nonReentrant {
        if (call.length != 0) revert CallNotSupported();
        _validateInputChain(order.originChainId);

        bytes32 orderId = order.orderIdentifier();
        // Only orders of valid shape are ever Deposited.
        if (orderStatus[orderId] != OrderStatus.Deposited) revert InvalidOrderStatus();

        (bytes32 payoutRecipient,,,,) = PayoutContextLib.decode(order.outputs[0].context);
        bytes32 orderOwner = _orderOwner(orderId, payoutRecipient);
        if (destination != orderOwner) revert DestinationNotOrderOwner(orderOwner, destination);

        _validateFills(order.fillDeadline, order.inputOracle, order.outputs, orderId, solveParams);

        _resolveLock(orderId, order.inputs, destination.fromIdentifier(), OrderStatus.Claimed);
        emit Finalised(orderId, solveParams[0].solver, destination);
    }

    // --- Purchase --- //

    /**
     * @notice Buys an order that allows it: the caller pays the order's payout recipient its input less the purchase
     * fee, and `purchaser` is paid the input once the order is finalised. Anyone can call this function.
     * @dev A purchase is not tied to the fill. If the order is never proven it is refunded to `order.user` and the
     * purchaser has no claim on anyone.
     * @param order StandardOrder description of the payout order.
     * @param purchaser The new order owner. An address as an identifier: the leftmost 12 bytes have to be 0.
     * @param minFee Reverts if the purchase fee is lower.
     */
    function purchaseOrder(
        StandardOrder calldata order,
        bytes32 purchaser,
        uint64 minFee
    ) external nonReentrant {
        _validateInputChain(order.originChainId);
        _validateTimestampHasNotPassed(order.expires);

        bytes32 orderId = order.orderIdentifier();
        // Only orders of valid shape are ever Deposited.
        if (orderStatus[orderId] != OrderStatus.Deposited) revert InvalidOrderStatus();

        (bytes32 payoutRecipient,, bool purchasable,,) = PayoutContextLib.decode(order.outputs[0].context);
        // The order is released to the purchaser as an address, the leftmost 12 bytes would be dropped.
        if (uint256(purchaser) >> 160 != 0) revert InvalidPurchaser();

        uint256[2] calldata input = order.inputs[0];
        _purchase(orderId, input[0].fromIdentifier(), input[1], payoutRecipient, purchasable, purchaser, minFee);
    }

    // --- Escrow --- //

    /**
     * @dev Resolves a Deposited order exactly once: the status is checked and updated before the token is called.
     * @param newStatus Status to set the order to. Never Deposited.
     */
    function _resolveLock(
        bytes32 orderId,
        uint256[2][] calldata inputs,
        address destination,
        OrderStatus newStatus
    ) internal {
        if (orderStatus[orderId] != OrderStatus.Deposited) revert InvalidOrderStatus();
        orderStatus[orderId] = newStatus;

        // Only orders of valid shape are ever Deposited: there is exactly one input and its token is clean.
        uint256[2] calldata input = inputs[0];
        SafeERC20.safeTransfer(IERC20(input[0].fromIdentifier()), destination, input[1]);
    }
}
