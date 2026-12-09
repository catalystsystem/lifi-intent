// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { InputSettlerBase } from "../../src/input/InputSettlerBase.sol";
import { InputSettlerEscrow } from "../../src/input/escrow/InputSettlerEscrow.sol";
import { HooklessInputSettlerEscrow } from "../../src/input/hookless/HooklessInputSettlerEscrow.sol";
import { MandateOutput } from "../../src/input/types/MandateOutputType.sol";
import { StandardOrder } from "../../src/input/types/StandardOrderType.sol";
import { BitcoinOracle } from "../../src/integrations/oracles/bitcoin/BitcoinOracle.sol";
import { ScriptMismatch } from "../../src/integrations/oracles/bitcoin/external/library/BtcProof.sol";
import { BaseInputOracle } from "../../src/oracles/BaseInputOracle.sol";
import { IERC20 } from "openzeppelin/token/ERC20/IERC20.sol";

import { InputSettlerEscrowTestBase } from "../input/escrow/InputSettlerEscrow.base.t.sol";
import { MockERC20 } from "../mocks/MockERC20.sol";
import { BitcoinPayoutScenarios, Payment } from "./BitcoinPayout.base.t.sol";

/**
 * @dev Bitcoin to EVM orders on the escrow settler, settled by the real Bitcoin oracle and light client. The scenarios
 * are in BitcoinPayoutScenarios; every order there is opened by `relayer` with a Permit2 signature of the solver.
 *
 * The escrow settler refunds an order to `order.user`, the solver, once the oracle attests that its output was not
 * filled by its fill deadline, without waiting for `expires`. Those tests are at the end.
 */
contract BitcoinPayoutEscrowTest is InputSettlerEscrowTestBase, BitcoinPayoutScenarios {
    HooklessInputSettlerEscrow escrow;

    function setUp() public override {
        super.setUp();
        _deployBitcoin();

        escrow = new HooklessInputSettlerEscrow(address(0));
        // The spender of the Permit2 signatures made by the test base.
        inputSettlerEscrow = address(escrow);

        vm.prank(solver);
        token.approve(permit2, type(uint256).max);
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
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Deposited);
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

    function _reclaim(
        StandardOrder memory order
    ) internal override {
        vm.warp(order.expires);
        vm.expectRevert(InputSettlerBase.TimestampNotPassed.selector);
        escrow.refund(order);

        vm.warp(uint256(order.expires) + 1);
        vm.prank(relayer);
        escrow.refund(order);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Refunded);
    }

    function _notSolverError(
        bytes32 solverId,
        bytes32 destination
    ) internal pure override returns (bytes memory) {
        return
            abi.encodeWithSelector(HooklessInputSettlerEscrow.DestinationNotOrderOwner.selector, solverId, destination);
    }

    function _finalisedError() internal pure override returns (bytes memory) {
        return abi.encodeWithSelector(InputSettlerEscrow.InvalidOrderStatus.selector);
    }

    function _assertStatus(
        StandardOrder memory order,
        InputSettlerEscrow.OrderStatus status
    ) internal view {
        assertEq(uint8(escrow.orderStatus(escrow.orderIdentifier(order))), uint8(status), "status");
    }

    // --- Open --- //

    /// @dev The other ways to escrow an order: by the solver itself, through open and openFor, and with an ERC-3009
    /// authorisation of the solver. All 3 orders name the script and amount of the same payment.
    function test_settle_orders_opened_by_the_solver_and_with_erc3009() external {
        Payment memory payment = _paymentA();
        MandateOutput memory output = _output(payment, _context(user));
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

        // The output is claimed once for each order, in windows that all hold the block of the payment.
        vm.warp(CLAIM_TIME);
        for (uint256 i; i < orders.length; ++i) {
            _claim(_orderId(orders[i]), output, _id(user), orders[i].fillDeadline);
        }

        _mine(payment);
        for (uint256 i; i < orders.length; ++i) {
            _prove(_orderId(orders[i]), output, payment);
            _finalise(orders[i], _id(user), CLAIM_TIME, _id(user));
            _assertStatus(orders[i], InputSettlerEscrow.OrderStatus.Claimed);
        }
        assertEq(token.balanceOf(user), 3 * AMOUNT);
        assertEq(_locked(), 0);
    }

    // --- Expiry --- //

    /// @dev Finalise has no expiry check: after `expires` the first of finalise and refund wins, also for an order
    /// that was paid and proven in time.
    function test_proven_order_after_expiry_first_of_finalise_and_refund_wins() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order();
        _lockAndClaim(order, user);
        _mine(payment);
        _prove(_orderId(order), order.outputs[0], payment);

        vm.warp(uint256(EXPIRES) + 1);
        uint256 afterExpiry = vm.snapshotState();

        _finalise(order, _id(user), CLAIM_TIME, _id(user));
        assertEq(token.balanceOf(user), AMOUNT);
        vm.expectRevert(InputSettlerEscrow.InvalidOrderStatus.selector);
        escrow.refund(order);

        // The user has paid on Bitcoin, the payment is proven and the solver takes its input back.
        vm.revertToState(afterExpiry);
        vm.prank(relayer);
        escrow.refund(order);
        assertEq(token.balanceOf(solver), AMOUNT);
        vm.expectRevert(InputSettlerEscrow.InvalidOrderStatus.selector);
        _finalise(order, _id(user), CLAIM_TIME, _id(user));
        assertEq(token.balanceOf(user), 0);
    }

    /// @dev A proven order cannot be refunded up to and including `expires`.
    function test_revert_refund_proven_order_before_expiry() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order();
        _lockAndClaim(order, user);
        _mine(payment);
        _prove(_orderId(order), order.outputs[0], payment);

        vm.warp(EXPIRES);
        vm.expectRevert(InputSettlerBase.TimestampNotPassed.selector);
        escrow.refund(order);

        _finalise(order, _id(user), CLAIM_TIME, _id(user));
        assertEq(token.balanceOf(user), AMOUNT);
    }

    // --- Non-fill: refund before expiry --- //

    /// @notice Refunds on the non-fill of the only output, as `relayer`. Makes no other call, so that it can follow
    /// vm.expectRevert.
    function _refundOnNonFill(
        StandardOrder memory order
    ) internal {
        vm.prank(relayer);
        escrow.refundOnNonFill(order, 0);
    }

    /// @dev The order was refunded to the solver before it expired, and can no longer be refunded.
    function _assertRefundedBeforeExpiry(
        StandardOrder memory order
    ) internal {
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Refunded);
        assertLt(vm.getBlockTimestamp(), order.expires);
        assertEq(token.balanceOf(solver), AMOUNT);
        assertEq(token.balanceOf(user), 0);
        assertEq(token.balanceOf(relayer), 0);
        assertEq(_locked(), 0);

        vm.expectRevert(InputSettlerEscrow.InvalidOrderStatus.selector);
        _refundOnNonFill(order);
        vm.warp(uint256(order.expires) + 1);
        vm.expectRevert(InputSettlerEscrow.InvalidOrderStatus.selector);
        escrow.refund(order);
        assertEq(token.balanceOf(solver), AMOUNT);
    }

    /// @dev Nobody claims the output: no user was ever shown the address. Once the fill deadline has passed the
    /// oracle attests the non-fill at once and the escrow returns the input to the solver, without waiting for
    /// `expires`. Up to and including the deadline neither is possible.
    function test_unclaimed_order_is_refunded_on_non_fill_after_the_fill_deadline() external {
        StandardOrder memory order = _order();
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _orderId(order);
        _lock(order);

        vm.warp(FILL_DEADLINE);
        vm.expectRevert(BitcoinOracle.FillDeadlineNotPassed.selector);
        _attestNotFilled(orderId, output, FILL_DEADLINE);
        vm.expectRevert(InputSettlerBase.TimestampNotPassed.selector);
        _refundOnNonFill(order);
        // The non-fill by an earlier deadline, which the caller is free to name, is attested and refunds nothing.
        _attestNotFilled(orderId, output, FILL_DEADLINE - 1);
        assertTrue(_isNotFilledAttested(orderId, output, FILL_DEADLINE - 1));
        assertFalse(_isNotFilledAttested(orderId, output, FILL_DEADLINE));

        vm.warp(FILL_DEADLINE + 1);
        vm.expectRevert(BaseInputOracle.NotProven.selector);
        _refundOnNonFill(order);
        assertEq(_locked(), AMOUNT);

        vm.expectEmit();
        emit BitcoinOracle.OutputNotFilled(orderId, output, FILL_DEADLINE);
        _attestNotFilled(orderId, output, FILL_DEADLINE);
        assertTrue(_isNotFilledAttested(orderId, output, FILL_DEADLINE));

        vm.expectEmit();
        emit InputSettlerEscrow.Refunded(orderId);
        _refundOnNonFill(order);
        assertEq(vm.getBlockTimestamp(), FILL_DEADLINE + 1);
        _assertRefundedBeforeExpiry(order);
        _assertNotFinalisable(order, user, CLAIM_TIME);
    }

    /**
     * @dev A closable output (0xbe) is claimed in the name of the user, who never pays. The claim is made while 858614
     * is the tip, with a window of 2 blocks: its last block is 858616. The claim can be closed once the light client is
     * max(8, confirmations + 3) blocks past the window, at `closeHeight`. Until then the non-fill reverts although the
     * fill deadline has passed. Then it closes the claim: the bond is sent to the solver by that call, the output can
     * no longer be proven or claimed and the order is refunded.
     */
    function _claimedUnpaidOrderIsRefundedOnceClosed(
        uint8 confirmations,
        uint256 closeHeight
    ) internal {
        // The relayer posts a bond with its claim, which the solver receives if the claim is not proven.
        MandateOutput memory output =
            _output(_paymentA(), confirmations, _context(WINDOW, solver, COLLATERAL_MULTIPLIER, _id(user), NEVER));
        output.recipient = bytes32(bytes20(keccak256("a Bitcoin address that is never paid")));
        StandardOrder memory order = _order(output, 0);
        // 563,119 sats at 1e12 per sat.
        uint256 bond = 563_119e12;
        collateral.mint(relayer, bond);
        vm.prank(relayer);
        collateral.approve(address(bitcoinOracle), bond);
        bytes32 orderId = _lockAndClaim(order, user);
        assertEq(collateral.balanceOf(address(bitcoinOracle)), bond);

        // 1 block before the claim can be closed. The fill deadline has passed.
        _mineTo(closeHeight - 1);
        assertGt(vm.getBlockTimestamp(), FILL_DEADLINE);
        vm.expectRevert(BitcoinOracle.TooEarly.selector);
        _attestNotFilled(orderId, output, FILL_DEADLINE);
        vm.expectRevert(BaseInputOracle.NotProven.selector);
        _refundOnNonFill(order);
        assertEq(uint8(_status(orderId, output)), uint8(BitcoinOracle.Status.Claimed));
        // No payment of the fixture pays the address.
        vm.expectPartialRevert(ScriptMismatch.selector);
        _prove(orderId, output, _paymentA());

        _mineTo(closeHeight);
        vm.expectEmit();
        emit BitcoinOracle.OutputNotFilled(orderId, output, FILL_DEADLINE);
        vm.expectEmit(address(collateral));
        emit IERC20.Transfer(address(bitcoinOracle), solver, bond);
        _attestNotFilled(orderId, output, FILL_DEADLINE);
        assertTrue(_isNotFilledAttested(orderId, output, FILL_DEADLINE));
        assertEq(uint8(_status(orderId, output)), uint8(BitcoinOracle.Status.Closed));
        // The solver was left unpaid and has the bond of the claim.
        assertEq(collateral.balanceOf(solver), bond);
        assertEq(collateral.balanceOf(relayer), 0);
        assertEq(collateral.balanceOf(address(bitcoinOracle)), 0);

        // Closed for good: no proof and no other claim.
        vm.expectRevert(BitcoinOracle.OutputClosed.selector);
        _prove(orderId, output, _paymentA());
        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.AlreadyClaimed.selector, _id(user)));
        _claim(orderId, output, _id(user), type(uint32).max);
        _assertNotFinalisable(order, user, CLAIM_TIME);

        _refundOnNonFill(order);
        _assertRefundedBeforeExpiry(order);
    }

    /// @dev 1 confirmation: 8 blocks past the window. 858616 + 8 = 858624.
    function test_claimed_unpaid_order_is_refunded_once_the_claim_is_closed_8_blocks_past_the_window() external {
        assertEq(CLOSE_HEIGHT, 858624);
        _claimedUnpaidOrderIsRefundedOnceClosed(1, 858624);
    }

    /// @dev 6 confirmations: confirmations + 3 = 9 blocks past the window. 858616 + 9 = 858625.
    function test_claimed_unpaid_order_with_6_confirmations_is_refunded_once_closed_9_blocks_past_the_window()
        external
    {
        _claimedUnpaidOrderIsRefundedOnceClosed(6, 858625);
    }

    /// @dev The fill is proven: no non-fill is attested for the deadline of the order, whenever it is asked for, and
    /// the order cannot be refunded on a non-fill. It is finalised to the user.
    function test_proven_order_cannot_be_refunded_on_non_fill() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order();
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _lockAndClaim(order, user);
        _mine(payment);
        _prove(orderId, output, payment);

        vm.warp(FILL_DEADLINE + 1);
        vm.expectRevert(BitcoinOracle.AlreadyFilled.selector);
        _attestNotFilled(orderId, output, FILL_DEADLINE);
        vm.expectRevert(BaseInputOracle.NotProven.selector);
        _refundOnNonFill(order);

        // Nor once the light client is where a claim that is not proven is closed.
        _mineTo(CLOSE_HEIGHT);
        vm.expectRevert(BitcoinOracle.AlreadyFilled.selector);
        _attestNotFilled(orderId, output, FILL_DEADLINE);
        // The output was not filled by a deadline before its claim. That non-fill is attested and refunds nothing.
        _attestNotFilled(orderId, output, CLAIM_TIME - 1);
        assertTrue(_isNotFilledAttested(orderId, output, CLAIM_TIME - 1));
        assertFalse(_isNotFilledAttested(orderId, output, FILL_DEADLINE));
        vm.expectRevert(BaseInputOracle.NotProven.selector);
        _refundOnNonFill(order);
        assertEq(_locked(), AMOUNT);

        _finalise(order, _id(user), CLAIM_TIME, _id(user));
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Claimed);
        assertEq(token.balanceOf(user), AMOUNT);
        assertEq(token.balanceOf(solver), 0);
        assertEq(_locked(), 0);
    }

    /// @dev The output is claimed after the fill deadline of the order. Its payment is proven and the fill, which
    /// has the time of the claim, is refused by the escrow. The oracle attests the non-fill by the deadline of the
    /// order at once, although the output is proven, and the order is refunded: the user has paid and the solver
    /// keeps its input.
    function test_order_claimed_after_the_fill_deadline_is_refunded_on_non_fill_although_proven() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order();
        order.fillDeadline = CLAIM_TIME - 1;
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _orderId(order);
        _lock(order);

        vm.warp(CLAIM_TIME);
        _claim(orderId, output, _id(user), type(uint32).max);
        _mine(payment);
        _prove(orderId, output, payment);
        assertTrue(_isAttested(orderId, output, _id(user), CLAIM_TIME));
        vm.expectRevert(abi.encodeWithSelector(InputSettlerBase.FilledTooLate.selector, order.fillDeadline, CLAIM_TIME));
        _finalise(order, _id(user), CLAIM_TIME, _id(user));

        _attestNotFilled(orderId, output, order.fillDeadline);
        assertTrue(_isNotFilledAttested(orderId, output, order.fillDeadline));
        _refundOnNonFill(order);
        _assertRefundedBeforeExpiry(order);
    }

    // --- Non-fill: the race at the height of the timeout, on a closable output --- //

    /// @dev The output is closable (0xbe), which an order a user pays should not be. The payment was made in the
    /// window of the claim and nobody has proven it when the light client reaches the height from which the claim can
    /// be closed: 858624.
    function _paidAndUnprovenAtTimeoutHeight() internal returns (StandardOrder memory order, bytes32 orderId) {
        order = _order(_output(_paymentA(), _closableContext(user)), 0);
        assertEq(order.outputs[0].context.length, 78);
        orderId = _lockAndClaim(order, user);
        // Payment A is in 858615, the first block of the window.
        _mineTo(858624);
        assertGt(vm.getBlockTimestamp(), FILL_DEADLINE);
        assertLt(vm.getBlockTimestamp(), EXPIRES);
        assertEq(uint8(_status(orderId, order.outputs[0])), uint8(BitcoinOracle.Status.Claimed));
    }

    /// @dev Known behaviour of a closable output. From the height of the timeout the proof of a payment made in the
    /// window and the non-fill race, and the first to land wins. Here the proof lands first: the non-fill reverts from
    /// then on, the order cannot be refunded on it and the user is paid.
    function test_known_race_at_timeout_height_proof_first_pays_the_user() external {
        Payment memory payment = _paymentA();
        (StandardOrder memory order, bytes32 orderId) = _paidAndUnprovenAtTimeoutHeight();
        MandateOutput memory output = order.outputs[0];

        _prove(orderId, output, payment);
        assertTrue(_isAttested(orderId, output, _id(user), CLAIM_TIME));

        vm.expectRevert(BitcoinOracle.AlreadyFilled.selector);
        _attestNotFilled(orderId, output, FILL_DEADLINE);
        assertFalse(_isNotFilledAttested(orderId, output, FILL_DEADLINE));
        vm.expectRevert(BaseInputOracle.NotProven.selector);
        _refundOnNonFill(order);

        _finalise(order, _id(user), CLAIM_TIME, _id(user));
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Claimed);
        assertEq(token.balanceOf(user), AMOUNT);
        assertEq(token.balanceOf(solver), 0);
        assertEq(_locked(), 0);
    }

    /// @dev Known behaviour of a closable output. The same race, and the non-fill lands first: it closes the claim,
    /// the payment can no longer be proven and the order is refunded. The payer has paid on Bitcoin, in the window,
    /// and the solver takes its input back. Whoever proves payments has to do so before the height of the timeout.
    /// The output of an order a user pays is unclosable for this reason: see
    /// test_unclosable_output_paid_and_proven_late_is_not_closed_and_pays_the_user.
    function test_known_race_at_timeout_height_non_fill_first_refunds_the_solver_although_the_user_paid() external {
        Payment memory payment = _paymentA();
        (StandardOrder memory order, bytes32 orderId) = _paidAndUnprovenAtTimeoutHeight();
        MandateOutput memory output = order.outputs[0];

        _attestNotFilled(orderId, output, FILL_DEADLINE);
        assertTrue(_isNotFilledAttested(orderId, output, FILL_DEADLINE));
        assertEq(uint8(_status(orderId, output)), uint8(BitcoinOracle.Status.Closed));

        vm.expectRevert(BitcoinOracle.OutputClosed.selector);
        _prove(orderId, output, payment);
        assertFalse(_isAttested(orderId, output, _id(user), CLAIM_TIME));
        _assertNotFinalisable(order, user, CLAIM_TIME);

        _refundOnNonFill(order);
        _assertRefundedBeforeExpiry(order);
    }

    /// @dev 1 block before the height of the timeout there is no race on a closable output: only the proof can land.
    function test_one_block_before_timeout_height_only_the_proof_lands() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order(_output(payment, _closableContext(user)), 0);
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _lockAndClaim(order, user);
        _mineTo(858623);
        assertGt(vm.getBlockTimestamp(), FILL_DEADLINE);

        vm.expectRevert(BitcoinOracle.TooEarly.selector);
        _attestNotFilled(orderId, output, FILL_DEADLINE);

        _prove(orderId, output, payment);
        _finalise(order, _id(user), CLAIM_TIME, _id(user));
        assertEq(token.balanceOf(user), AMOUNT);
    }
}
