// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IERC20 } from "openzeppelin/token/ERC20/IERC20.sol";
import { SafeERC20 } from "openzeppelin/token/ERC20/utils/SafeERC20.sol";
import { Address } from "openzeppelin/utils/Address.sol";
import { ReentrancyGuardTransient } from "openzeppelin/utils/ReentrancyGuardTransient.sol";
import { EIP712 } from "openzeppelin/utils/cryptography/EIP712.sol";
import { ISignatureTransfer } from "permit2/src/interfaces/ISignatureTransfer.sol";

import { IERC3009 } from "../../interfaces/IERC3009.sol";
import { IHooklessInputSettlerEscrow } from "../../interfaces/IHooklessInputSettlerEscrow.sol";

import { BytesLib } from "../../libs/BytesLib.sol";
import { LibAddress } from "../../libs/LibAddress.sol";

import { StandardOrder, StandardOrderType } from "../types/StandardOrderType.sol";

import { InputSettlerBase } from "../InputSettlerBase.sol";
import { Permit2WitnessType } from "../escrow/Permit2WitnessType.sol";

/**
 * @title Hookless Input Settler using an explicit escrow.
 * @notice Escrows the inputs of an order and pays them to whoever the order's input oracle credited for the fill of
 * the order's first output. Anyone can finalise a proven order: settling it needs no action from the party that is
 * paid. This is the difference to InputSettlerEscrow, where the solver that filled the output has to finalise or
 * sign, and decides where the inputs go. It fits orders whose output is filled by a party that cannot, or should not
 * have to, sign or send a transaction on this chain, such as a user paying a Bitcoin address.
 *
 * The settler does not check what the order's outputs ask for, only that their fills are proven. Whoever shows a user
 * an address to pay against an order has to validate the order first: that its outputs ask for that payment, that the
 * fill of its first output is credited to the user, and that its inputs, input oracle and deadlines are as agreed. The
 * inputs are collected when the order is opened: wait for the opening to be final before paying.
 *
 * Differences to InputSettlerEscrow:
 * - `finalise` is open to anyone and pays `solveParams[0].solver`. `destination` has to be that solver. As in
 * InputSettlerEscrow, the address in its rightmost 20 bytes is paid and has to be non-zero.
 * - No `finaliseWithSignature`, `purchaseOrder`, `refundOnNonFill` or callback. `finalise` with a `call` argument
 * reverts unless `call` is empty.
 * - Every ERC-20 collection, not only ERC-3009, has to raise the escrow's balance by exactly the input amount.
 * - `expires - fillDeadline` has to be at least MIN_PROOF_WINDOW, set at construction.
 * - `open`, `openFor`, `finalise` and `refund` share a transient reentrancy guard.
 * - EIP-712 domain "OIFHooklessEscrow" and interface IHooklessInputSettlerEscrow.
 * Everything else is as in InputSettlerEscrow: the order identifier, any number of inputs and outputs, native inputs
 * funded by msg.value, collection through Permit2, ERC-3009 or the sponsor, `refund` by anyone after expiry, and no
 * fee or owner.
 *
 * @dev
 * - The solver of the first output is paid all inputs, whoever filled the other outputs, as in InputSettlerEscrow.
 * - As in InputSettlerEscrow, a proof names an output by its contents, not its index: one fill proves every identical
 * output of an order.
 * - If the input oracle attests more than one fill of an output, the caller of `finalise` chooses which is used.
 * - The solver is paid at a time it does not choose. The settler makes no callback, but native inputs are paid with a
 * call to the recipient, which can run its code or revert.
 * - A solver whose rightmost 20 bytes are 0, or that refuses an input, cannot be finalised to. Unless the oracle
 * attests another fill, the order can then only be refunded after expiry, although its outputs were filled. An
 * `order.user` that refuses an input blocks the refund. Inputs paid or refunded to the settler itself are lost.
 * - After `order.expires`, `refund` and `finalise` race and the first wins. MIN_PROOF_WINDOW is the least time an order
 * leaves between its fill deadline and that race.
 * - Tokens that rebase, or that charge the sender on top of the amount, must not be escrowed: the escrow holds one
 * balance per token and other orders would pay the difference. The reentrancy guard keeps the balance comparison
 * sound: a nested collection would be counted for both orders.
 */
contract HooklessInputSettlerEscrow is InputSettlerBase, ReentrancyGuardTransient, IHooklessInputSettlerEscrow {
    using StandardOrderType for StandardOrder;
    using LibAddress for uint256;

    /// @dev `finalise` was given a call. Finalisation has no callback.
    error CallNotSupported();
    /// @dev `destination` is not the solver attested for the fill. The input can only be paid to that solver.
    error DestinationNotSolver(bytes32 solver, bytes32 destination);
    /// @dev A collection did not increase the escrow's balance by exactly the input amount.
    error InvalidBalanceDelta(uint256 expectedBalance, uint256 actualBalance);
    /// @dev msg.value is not exactly the sum of the order's native inputs.
    error InvalidNativeValue(uint256 expected, uint256 actual);
    error InvalidOrderStatus();
    /// @dev A native input cannot be collected through a signature.
    error NativeTokenNotSupported();
    /// @dev `expires - fillDeadline` is less than MIN_PROOF_WINDOW.
    error ProofWindowTooShort(uint32 minProofWindow, uint32 proofWindow);
    error SignatureAndInputsNotEqual();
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
        uint32 minProofWindow
    ) EIP712("OIFHooklessEscrow", "1") {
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

    /**
     * @notice Computes the order identifier of an order. It is bound to this settler and its chain.
     * @param order StandardOrder representing the order.
     * @return bytes32 Identifier of the order.
     */
    function orderIdentifier(
        StandardOrder calldata order
    ) external view returns (bytes32) {
        return order.orderIdentifier();
    }

    // --- Open --- //

    /**
     * @notice Opens an order for `order.user`. The inputs are collected from msg.sender.
     * @dev Native inputs are paid with msg.value, which has to be exactly their sum.
     * @param order StandardOrder representing the order.
     */
    function open(
        StandardOrder calldata order
    ) external payable nonReentrant {
        bytes32 orderId = _beforeCollect(order);
        _collectFromSender(order.inputs);
        emit Open(orderId, order);
    }

    /**
     * @notice Opens an order for `order.user`. The inputs are collected from `sponsor` through transferFrom, Permit2
     * or ERC-3009.
     * @dev Native inputs can only be collected from a sponsor that is the caller, through msg.value.
     * @param order StandardOrder representing the order.
     * @param sponsor Address to collect the inputs from.
     * @param signature Allowance signature from sponsor with a signature type encoded as:
     * - SIGNATURE_TYPE_PERMIT2:  b1:0x00 | bytes:signature
     * - SIGNATURE_TYPE_3009:     b1:0x01 | bytes:signature OR abi.encode(bytes[]:signatures)
     * If the sponsor is the caller, an empty signature collects the inputs through transferFrom and msg.value.
     */
    function openFor(
        StandardOrder calldata order,
        address sponsor,
        bytes calldata signature
    ) external payable nonReentrant {
        bytes32 orderId = _beforeCollect(order);

        // Check the first byte of the signature for signature type then collect the inputs.
        bytes1 signatureType = signature.length > 0 ? signature[0] : SIGNATURE_TYPE_SELF;
        if (msg.sender == sponsor && signatureType == SIGNATURE_TYPE_SELF) {
            _collectFromSender(order.inputs);
        } else if (msg.value != 0) {
            // Only the sponsor itself pays with msg.value. Value sent with a signature would be stranded.
            revert InvalidNativeValue(0, msg.value);
        } else if (signatureType == SIGNATURE_TYPE_PERMIT2) {
            _collectWithPermit2(order, sponsor, signature[1:]);
        } else if (signatureType == SIGNATURE_TYPE_3009) {
            _collectWithAuthorization(order.inputs, order.fillDeadline, sponsor, signature[1:], orderId);
        } else {
            revert SignatureNotSupported(signatureType);
        }

        emit Open(orderId, order);
    }

    /**
     * @notice Validates an order and marks it as Deposited ahead of its collection.
     */
    function _beforeCollect(
        StandardOrder calldata order
    ) internal returns (bytes32 orderId) {
        _validateInputChain(order.originChainId);
        _validateTimestampHasNotPassed(order.fillDeadline);
        _validateTimestampHasNotPassed(order.expires);
        _validateFillDeadlineBeforeExpiry(order.fillDeadline, order.expires);
        uint32 proofWindow = order.expires - order.fillDeadline;
        if (proofWindow < MIN_PROOF_WINDOW) revert ProofWindowTooShort(MIN_PROOF_WINDOW, proofWindow);
        _validateUser(order.user);

        orderId = order.orderIdentifier();

        if (orderStatus[orderId] != OrderStatus.None) revert InvalidOrderStatus();
        // Mark order as deposited. If we can't make the deposit, we will revert and it will unmark it.
        orderStatus[orderId] = OrderStatus.Deposited;
    }

    /**
     * @notice Collects the inputs of an order from msg.sender: ERC-20 inputs through transferFrom and native inputs
     * from msg.value, which has to be exactly their sum.
     * @dev Native inputs are never measured against the escrow's balance, which anyone can raise by forcing value in.
     */
    function _collectFromSender(
        uint256[2][] calldata inputs
    ) internal {
        uint256 nativeAmount;
        uint256 numInputs = inputs.length;
        for (uint256 i; i < numInputs; ++i) {
            uint256[2] calldata input = inputs[i];
            // Dirty bits are part of the order identifier. Rejecting them ensures an order has exactly 1 identifier.
            address token = input[0].validatedCleanAddress();
            uint256 amount = input[1];
            if (token == address(0)) {
                nativeAmount += amount;
            } else {
                // Reading the balance also ensures the token has code.
                uint256 balanceBefore = IERC20(token).balanceOf(address(this));
                SafeERC20.safeTransferFrom(IERC20(token), msg.sender, address(this), amount);
                _validateBalanceIncrease(token, balanceBefore, amount);
            }
        }
        if (msg.value != nativeAmount) revert InvalidNativeValue(nativeAmount, msg.value);
    }

    /**
     * @notice Collects the inputs through Permit2, using the batch permit and witness of the standard escrow settler.
     * @dev The balance of each input's token is compared once all inputs are collected, against the sum of the
     * inputs of that token.
     * @param signer Provider of the Permit2 funds and signer of the order.
     * @param signature Permit2 signature with Permit2Witness representing `order` signed by `signer`.
     */
    function _collectWithPermit2(
        StandardOrder calldata order,
        address signer,
        bytes calldata signature
    ) internal {
        uint256[2][] calldata inputs = order.inputs;
        uint256 numInputs = inputs.length;
        ISignatureTransfer.TokenPermissions[] memory permitted = new ISignatureTransfer.TokenPermissions[](numInputs);
        ISignatureTransfer.SignatureTransferDetails[] memory transferDetails =
            new ISignatureTransfer.SignatureTransferDetails[](numInputs);
        uint256[] memory balancesBefore = new uint256[](numInputs);
        for (uint256 i; i < numInputs; ++i) {
            // Dirty bits are part of the order identifier but not of what a sponsor signs for Permit2. Rejecting them
            // ensures a signed order has exactly 1 order identifier.
            address token = inputs[i][0].validatedCleanAddress();
            // Native value cannot be pulled by a Permit2 signature.
            if (token == address(0)) revert NativeTokenNotSupported();
            uint256 amount = inputs[i][1];
            permitted[i] = ISignatureTransfer.TokenPermissions({ token: token, amount: amount });
            transferDetails[i] =
                ISignatureTransfer.SignatureTransferDetails({ to: address(this), requestedAmount: amount });
            // Reading the balance also ensures the token has code.
            balancesBefore[i] = IERC20(token).balanceOf(address(this));
        }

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

        for (uint256 i; i < numInputs; ++i) {
            address token = permitted[i].token;
            uint256 amount;
            for (uint256 j; j < numInputs; ++j) {
                if (permitted[j].token == token) amount += permitted[j].amount;
            }
            _validateBalanceIncrease(token, balancesBefore[i], amount);
        }
    }

    /**
     * @notice Collects the inputs through ERC-3009, as InputSettlerEscrow does: with a single input, the signature is
     * first used as is. Otherwise it has to be an abi-encoded bytes[] with one signature per input.
     * @dev The nonce of each authorization is the order identifier, which selects the order it is for.
     */
    function _collectWithAuthorization(
        uint256[2][] calldata inputs,
        uint32 fillDeadline,
        address signer,
        bytes calldata signature,
        bytes32 orderId
    ) internal {
        uint256 numInputs = inputs.length;
        if (numInputs == 1) {
            uint256[2] calldata input = inputs[0];
            address token = input[0].validatedCleanAddress();
            // Native value cannot be pulled by an ERC-3009 authorization.
            if (token == address(0)) revert NativeTokenNotSupported();
            // Reading the balance also ensures the token has code.
            uint256 balanceBefore = IERC20(token).balanceOf(address(this));
            (bool success,) = token.call(
                abi.encodeCall(
                    IERC3009.receiveWithAuthorization,
                    (signer, address(this), input[1], 0, fillDeadline, orderId, signature)
                )
            );
            if (success) {
                _validateBalanceIncrease(token, balanceBefore, input[1]);
                return;
            }
            // The signature may be abi-encoded as bytes[]: try it as one below.
        }
        if (numInputs != BytesLib.getLengthOfBytesArray(signature)) revert SignatureAndInputsNotEqual();
        for (uint256 i; i < numInputs; ++i) {
            uint256[2] calldata input = inputs[i];
            address token = input[0].validatedCleanAddress();
            // Native value cannot be pulled by an ERC-3009 authorization.
            if (token == address(0)) revert NativeTokenNotSupported();
            uint256 balanceBefore = IERC20(token).balanceOf(address(this));
            // forgefmt: disable-next-line
            IERC3009(token).receiveWithAuthorization({
                from: signer,
                to: address(this),
                value: input[1],
                validAfter: 0,
                validBefore: fillDeadline,
                nonce: orderId,
                signature: BytesLib.getBytesOfArray(signature, i)
            });
            _validateBalanceIncrease(token, balanceBefore, input[1]);
        }
    }

    /**
     * @notice Validates that the escrow's balance of `token` is exactly `amount` above `balanceBefore`.
     */
    function _validateBalanceIncrease(
        address token,
        uint256 balanceBefore,
        uint256 amount
    ) internal view {
        uint256 expectedBalance = balanceBefore + amount;
        uint256 actualBalance = IERC20(token).balanceOf(address(this));
        if (actualBalance != expectedBalance) revert InvalidBalanceDelta(expectedBalance, actualBalance);
    }

    // --- Refund --- //

    /**
     * @notice Refunds an order that has not been finalised before it expired. Anyone can call this function.
     * @param order StandardOrder description of the order.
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
     * @notice Finalises a proven order, paying its inputs to the solver the input oracle attested for the fill of its
     * first output. Anyone can call this function.
     * @dev Finalise is not blocked after the expiry of orders.
     * @param order StandardOrder description of the order.
     * @param solveParams Timestamps and attested solvers of the fills of the order's outputs, in order.
     * @param destination Has to be the attested solver, `solveParams[0].solver`.
     */
    function finalise(
        StandardOrder calldata order,
        SolveParams[] calldata solveParams,
        bytes32 destination
    ) external nonReentrant {
        _finalise(order, solveParams, destination);
    }

    /**
     * @notice Finalises a proven order through the signature of the standard settler's `finalise`. Anyone can call
     * this function.
     * @dev It is the function above for callers that pass a `call` argument. There is no callback.
     * @param order StandardOrder description of the order.
     * @param solveParams Timestamps and attested solvers of the fills of the order's outputs, in order.
     * @param destination Has to be the attested solver, `solveParams[0].solver`.
     * @param call Has to be empty.
     */
    function finalise(
        StandardOrder calldata order,
        SolveParams[] calldata solveParams,
        bytes32 destination,
        bytes calldata call
    ) external nonReentrant {
        if (call.length != 0) revert CallNotSupported();
        _finalise(order, solveParams, destination);
    }

    /**
     * @notice Validates that an order is Deposited and that the input oracle attests the fills of all its outputs,
     * then pays the inputs to the solver of the first, `solveParams[0].solver`.
     * @dev The fill is validated before the order is resolved. Nothing is called in between but the input oracle,
     * through a static call.
     * @param order StandardOrder description of the order.
     * @param solveParams Timestamps and attested solvers of the fills of the order's outputs, in order.
     * @param destination Has to be the attested solver, `solveParams[0].solver`.
     */
    function _finalise(
        StandardOrder calldata order,
        SolveParams[] calldata solveParams,
        bytes32 destination
    ) internal {
        _validateInputChain(order.originChainId);

        bytes32 orderId = order.orderIdentifier();
        if (orderStatus[orderId] != OrderStatus.Deposited) revert InvalidOrderStatus();

        _validateFills(order.fillDeadline, order.inputOracle, order.outputs, orderId, solveParams);

        bytes32 solver = solveParams[0].solver;
        if (destination != solver) revert DestinationNotSolver(solver, destination);
        // As in InputSettlerEscrow, the solver is paid the address in its rightmost 20 bytes, which cannot be 0.
        _validateDestination(solver);

        _resolveLock(orderId, order.inputs, uint256(solver).fromIdentifier(), OrderStatus.Claimed);
        emit Finalised(orderId, solver, destination);
    }

    // --- Escrow --- //

    /**
     * @dev Resolves a Deposited order exactly once: the status is checked and updated before any input is paid.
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

        // Only orders whose input tokens are clean are ever Deposited.
        uint256 numInputs = inputs.length;
        for (uint256 i; i < numInputs; ++i) {
            uint256[2] calldata input = inputs[i];
            address token = input[0].fromIdentifier();
            if (token == address(0)) {
                // forge-lint: disable-next-line(arbitrary-send-eth)
                if (input[1] > 0) Address.sendValue(payable(destination), input[1]);
            } else {
                SafeERC20.safeTransfer(IERC20(token), destination, input[1]);
            }
        }
    }
}
