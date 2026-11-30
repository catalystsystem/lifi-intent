// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { InputSettlerBase } from "../../src/input/InputSettlerBase.sol";
import { HooklessInputSettlerEscrow } from "../../src/input/hookless/HooklessInputSettlerEscrow.sol";
import { MandateOutput } from "../../src/input/types/MandateOutputType.sol";
import { StandardOrder } from "../../src/input/types/StandardOrderType.sol";
import { IHooklessInputSettlerEscrow } from "../../src/interfaces/IHooklessInputSettlerEscrow.sol";

import { InputSettlerEscrowTestBase } from "../input/escrow/InputSettlerEscrow.base.t.sol";
import { MockERC20 } from "../mocks/MockERC20.sol";
import { BitcoinPayoutScenarios, Payment } from "./BitcoinPayout.base.t.sol";

/**
 * @dev Payout orders on the escrow settler, settled by the real Bitcoin oracle and light client. The scenarios are in
 * BitcoinPayoutScenarios; every order there is opened by `relayer` with a Permit2 signature of the solver.
 */
contract BitcoinPayoutEscrowTest is InputSettlerEscrowTestBase, BitcoinPayoutScenarios {
    HooklessInputSettlerEscrow escrow;

    function setUp() public override {
        super.setUp();
        _deployBitcoin();

        escrow = new HooklessInputSettlerEscrow(PROOF_WINDOW, feeAdmin, FEE);
        // The spender of the Permit2 signatures made by the test base.
        inputSettlerEscrow = address(escrow);

        vm.prank(solver);
        token.approve(permit2, type(uint256).max);
        vm.prank(buyer);
        token.approve(address(escrow), type(uint256).max);
    }

    // --- Settler hooks --- //

    function _solver() internal view override returns (address) {
        return solver;
    }

    function _token() internal view override returns (MockERC20) {
        return token;
    }

    function _input() internal view override returns (uint256) {
        return uint256(uint160(address(token)));
    }

    function _orderId(
        StandardOrder memory order
    ) internal view override returns (bytes32) {
        return escrow.orderIdentifier(order);
    }

    function _lock(
        StandardOrder memory order
    ) internal override {
        token.mint(solver, order.inputs[0][1]);
        bytes memory signature = abi.encodePacked(bytes1(0x00), getPermit2Signature(solverPrivateKey, order));
        vm.prank(relayer);
        escrow.openFor(order, solver, signature);
        _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Deposited);
    }

    function _locked() internal view override returns (uint256) {
        return token.balanceOf(address(escrow));
    }

    function _finalise(
        StandardOrder memory order,
        bytes32 solverId,
        uint32 timestamp,
        bytes32 destination
    ) internal override {
        InputSettlerBase.SolveParams[] memory solveParams = new InputSettlerBase.SolveParams[](1);
        solveParams[0] = InputSettlerBase.SolveParams({ timestamp: timestamp, solver: solverId });
        vm.prank(relayer);
        escrow.finalise(order, solveParams, destination, hex"");
    }

    function _purchase(
        StandardOrder memory order,
        bytes32 purchaser
    ) internal override {
        vm.prank(buyer);
        escrow.purchaseOrder(order, purchaser, FEE);
    }

    function _reclaim(
        StandardOrder memory order
    ) internal override {
        vm.warp(order.expires);
        vm.expectRevert(InputSettlerBase.TimestampNotPassed.selector);
        escrow.refund(order);

        vm.warp(uint256(order.expires) + 1);
        vm.prank(relayer);
        escrow.refund(order);
        _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Refunded);
    }

    function _notOwnerError(
        bytes32 orderOwner,
        bytes32 destination
    ) internal pure override returns (bytes memory) {
        return
            abi.encodeWithSelector(
                HooklessInputSettlerEscrow.DestinationNotOrderOwner.selector, orderOwner, destination
            );
    }

    function _finalisedError() internal pure override returns (bytes memory) {
        return abi.encodeWithSelector(HooklessInputSettlerEscrow.InvalidOrderStatus.selector);
    }

    function _assertStatus(
        StandardOrder memory order,
        IHooklessInputSettlerEscrow.OrderStatus status
    ) internal view {
        assertEq(uint8(escrow.orderStatus(escrow.orderIdentifier(order))), uint8(status), "status");
    }

    // --- Open --- //

    /// @dev The other ways to escrow an order: by the solver itself, through open and openFor, and with an ERC-3009
    /// authorisation of the solver. All 3 orders name the script and amount of the same payment.
    function test_settle_orders_opened_by_the_solver_and_with_erc3009() external {
        Payment memory payment = _paymentA();
        MandateOutput memory output = _output(payment, _context(payoutRecipient, 0));
        StandardOrder[3] memory orders = [_order(output, 0), _order(output, 1), _order(output, 2)];

        token.mint(solver, 3 * AMOUNT);
        vm.startPrank(solver);
        token.approve(address(escrow), 2 * AMOUNT);
        escrow.open(orders[0]);
        escrow.openFor(orders[1], solver, hex"");
        vm.stopPrank();

        bytes memory signature =
            abi.encodePacked(bytes1(0x01), get3009Signature(solverPrivateKey, address(escrow), 0, orders[2]));
        vm.prank(relayer);
        escrow.openFor(orders[2], solver, signature);
        assertEq(_locked(), 3 * AMOUNT);
        assertEq(token.balanceOf(solver), 0);

        _mine(payment);
        for (uint256 i; i < orders.length; ++i) {
            _prove(_orderId(orders[i]), output, payment);
            _finalise(orders[i], _id(payoutRecipient), payment.blockTime, _id(payoutRecipient));
            _assertStatus(orders[i], IHooklessInputSettlerEscrow.OrderStatus.Claimed);
        }
        assertEq(token.balanceOf(payoutRecipient), 3 * AMOUNT);
        assertEq(_locked(), 0);
    }

    // --- Expiry --- //

    /// @dev Finalise has no expiry check: after `expires` the first of finalise and refund wins, also for an order
    /// that was paid and proven in time.
    function test_proven_order_after_expiry_first_of_finalise_and_refund_wins() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order(0);
        _lock(order);
        _mine(payment);
        _prove(_orderId(order), order.outputs[0], payment);

        vm.warp(uint256(EXPIRES) + 1);
        uint256 afterExpiry = vm.snapshotState();

        _finalise(order, _id(payoutRecipient), payment.blockTime, _id(payoutRecipient));
        assertEq(token.balanceOf(payoutRecipient), AMOUNT);
        vm.expectRevert(HooklessInputSettlerEscrow.InvalidOrderStatus.selector);
        escrow.refund(order);

        // The user has paid on Bitcoin, the payment is proven and the solver takes its input back.
        vm.revertToState(afterExpiry);
        vm.prank(relayer);
        escrow.refund(order);
        assertEq(token.balanceOf(solver), AMOUNT);
        vm.expectRevert(HooklessInputSettlerEscrow.InvalidOrderStatus.selector);
        _finalise(order, _id(payoutRecipient), payment.blockTime, _id(payoutRecipient));
        assertEq(token.balanceOf(payoutRecipient), 0);
    }

    /// @dev A proven order cannot be refunded up to and including `expires`.
    function test_revert_refund_proven_order_before_expiry() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order(0);
        _lock(order);
        _mine(payment);
        _prove(_orderId(order), order.outputs[0], payment);

        vm.warp(EXPIRES);
        vm.expectRevert(InputSettlerBase.TimestampNotPassed.selector);
        escrow.refund(order);

        _finalise(order, _id(payoutRecipient), payment.blockTime, _id(payoutRecipient));
        assertEq(token.balanceOf(payoutRecipient), AMOUNT);
    }
}
