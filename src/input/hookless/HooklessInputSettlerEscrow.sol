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

import { StandardOrder, StandardOrderType } from "../types/StandardOrderType.sol";

import { InputSettlerBase } from "../InputSettlerBase.sol";
import { Permit2WitnessType } from "../escrow/Permit2WitnessType.sol";

/**
 * @title Hookless Input Settler using an explicit escrow.
 * @notice Escrows the single ERC-20 input of an order and pays it to whoever the order's input oracle credited for
 * the fill of the order's output. Anyone can finalise a proven order: settling it needs no action from the party that
 * is paid. This is the difference to InputSettlerEscrow, where the solver that filled the output has to finalise or
 * sign, and decides where the input goes.
 *
 * It fits orders whose output is filled by a party that cannot, or should not have to, sign or send a transaction on
 * this chain. The input is refunded to `order.user` if the order expires without being finalised.
 * @dev Accepts only orders with exactly one ERC-20 input and exactly one output. The settler does not read the
 * output: who is credited for a fill is up to the input oracle and the order's output. There is no finalisation
 * signed by the solver, no refund before expiry, no fee on the input and no native input. No address has a
 * privileged role.
 *
 * Hookless: the settler has no callbacks. A finalisation carries no call and the settler calls neither the party it
 * pays nor the party it refunds. The only contracts the settler calls are the input token, Permit2 and the input
 * oracle.
 *
 * Before relying on it, note that:
 * - Nothing in the settler checks the order's output: not its oracle, settler, chain, token, amount or recipient, and
 * not its context or callback data. An order is whatever its opener made it. Whoever shows a user a Bitcoin address,
 * or anything else to pay against an order, has to validate the order first: that its output asks for the payment
 * the user is about to make, that the fill of that output will be credited to the user, and that its input, input
 * oracle and deadlines are as agreed. An order whose output can never be proven is opened like any other and is
 * refunded once it expires.
 * - The settler pays on the word of `order.inputOracle`: the solver it attests for the fill is paid, whoever calls
 * `finalise`. What counts as a fill and who is credited for it is up to that oracle. If the oracle attests more than
 * one fill of an order, the caller of `finalise` chooses which of the attested solvers is paid.
 * - The attested solver is paid as an address of this chain. A solver identifier that is not one, because any of its
 * leftmost 12 bytes is set or because it is 0, cannot be finalised to. Unless the oracle also attests a fill by an
 * address, the order is then refunded once it expires, although its output was filled.
 * - The solver is paid by a plain token transfer, in a transaction and at a time it does not choose. Do not rely on a
 * call to the solver to account for the payment. `finalise` with a `call` argument exists only for callers of the
 * standard settler interface and reverts unless `call` is empty.
 * - A solver the token refuses to pay cannot be finalised to. The order is then refunded once it expires, although
 * its output was filled. The settler does not refuse a solver, or an `order.user`, that is the settler itself: the
 * input paid or refunded to it is lost.
 * - If an order has not been finalised before `order.expires`, anyone may call `::refund` to return the input to
 * `order.user`. Finalise is not blocked after expiry: the first of the two wins. MIN_PROOF_WINDOW is the least time
 * an order leaves between its fill deadline and that race.
 *
 * Every collection has to raise the escrow's balance by exactly the input amount, which rejects tokens that take a fee
 * from the amount transferred. Tokens that rebase, or that charge the sender on top of the amount, must not be
 * escrowed: the escrow holds one balance per token and other orders would pay the difference.
 *
 * No function that moves tokens can be entered from within another. Balances are compared across calls to tokens, which
 * is only sound if such calls do not nest: a nested collection would be counted for both orders.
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
    error InvalidOrderStatus();
    error NativeTokenNotSupported();
    error NotSingleInput(uint256 numInputs);
    error NotSingleOutput(uint256 numOutputs);
    /// @dev `expires - fillDeadline` is less than MIN_PROOF_WINDOW.
    error ProofWindowTooShort(uint32 minProofWindow, uint32 proofWindow);
    error SignatureNotSupported(bytes1);
    /// @dev The solver attested for the fill is not an address: any of its leftmost 12 bytes is set, or it is 0.
    error SolverNotAnAddress(bytes32 solver);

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
     * @notice Opens an order for `order.user`. The input is collected from msg.sender.
     * @param order StandardOrder representing the order.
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
     * @param order StandardOrder representing the order.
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
     * @notice Validates the shape of an order: exactly one ERC-20 input and exactly one output.
     * @dev Only orders of this shape are ever Deposited, which the other entrypoints rely on. The output is counted
     * and not read.
     * @return token Token of the order's input.
     * @return amount Amount of the order's input.
     */
    function _validateShape(
        StandardOrder calldata order
    ) internal pure returns (address token, uint256 amount) {
        uint256[2][] calldata inputs = order.inputs;
        if (inputs.length != 1) revert NotSingleInput(inputs.length);
        uint256 numOutputs = order.outputs.length;
        if (numOutputs != 1) revert NotSingleOutput(numOutputs);

        // Dirty bits are part of the order identifier but not of what a sponsor signs for Permit2. Rejecting them
        // ensures a signed order has exactly 1 order identifier.
        token = inputs[0][0].validatedCleanAddress();
        if (token == address(0)) revert NativeTokenNotSupported();
        amount = inputs[0][1];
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
     * @notice Finalises a proven order, paying its input to the solver the input oracle attested for the fill of its
     * output. Anyone can call this function.
     * @dev Finalise is not blocked after the expiry of orders.
     * @param order StandardOrder description of the order.
     * @param solveParams Timestamp and attested solver of the fill of the order's output.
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
     * @param solveParams Timestamp and attested solver of the fill of the order's output.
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
     * @notice Validates that an order is Deposited and that the input oracle attests the fill of its output by
     * `solveParams[0].solver`, then pays the input to that solver.
     * @dev The fill is validated before the order is resolved. Nothing is called in between but the input oracle,
     * through a static call.
     * @param order StandardOrder description of the order.
     * @param solveParams Timestamp and attested solver of the fill of the order's output.
     * @param destination Has to be the attested solver, `solveParams[0].solver`.
     */
    function _finalise(
        StandardOrder calldata order,
        SolveParams[] calldata solveParams,
        bytes32 destination
    ) internal {
        _validateInputChain(order.originChainId);

        bytes32 orderId = order.orderIdentifier();
        // Only orders of valid shape are ever Deposited.
        if (orderStatus[orderId] != OrderStatus.Deposited) revert InvalidOrderStatus();

        // The order has exactly one output, so exactly one solve parameter passes.
        _validateFills(order.fillDeadline, order.inputOracle, order.outputs, orderId, solveParams);

        bytes32 solver = solveParams[0].solver;
        if (destination != solver) revert DestinationNotSolver(solver, destination);
        // The solver is paid as an address. An identifier that is not one is never truncated into one.
        if (uint256(solver) >> 160 != 0 || solver == bytes32(0)) revert SolverNotAnAddress(solver);

        _resolveLock(orderId, order.inputs, uint256(solver).fromIdentifier(), OrderStatus.Claimed);
        emit Finalised(orderId, solver, destination);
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
