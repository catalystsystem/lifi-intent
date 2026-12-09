// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { InputSettlerBase } from "../../src/input/InputSettlerBase.sol";
import { InputSettlerCompact } from "../../src/input/compact/InputSettlerCompact.sol";
import { InputSettlerEscrow } from "../../src/input/escrow/InputSettlerEscrow.sol";
import { HooklessInputSettlerCompact } from "../../src/input/hookless/HooklessInputSettlerCompact.sol";
import { MandateOutput } from "../../src/input/types/MandateOutputType.sol";
import { StandardOrder } from "../../src/input/types/StandardOrderType.sol";
import { BitcoinOracle } from "../../src/integrations/oracles/bitcoin/BitcoinOracle.sol";

import { InputSettlerCompactTestBase } from "../input/compact/InputSettlerCompact.base.t.sol";
import { MockERC20 } from "../mocks/MockERC20.sol";
import { BitcoinPayoutScenarios, Payment } from "./BitcoinPayout.base.t.sol";

/**
 * @dev Bitcoin to EVM orders on the Compact settler, settled by the real Bitcoin oracle and light client. The
 * scenarios are in BitcoinPayoutScenarios; every order there is a deposit of the solver in the vendored Compact and a
 * signature of the solver as its sponsor. The resource lock has an allocator that authorises every claim and resets
 * after 1 second.
 */
contract BitcoinPayoutCompactTest is InputSettlerCompactTestBase, BitcoinPayoutScenarios {
    HooklessInputSettlerCompact hookless;
    uint256 lockId;

    function setUp() public override {
        super.setUp();
        _deployBitcoin();

        hookless = new HooklessInputSettlerCompact(address(theCompact), address(0));
        lockId = uint256(bytes32(alwaysOkAllocatorLockTag)) | uint256(uint160(address(token)));
    }

    // --- Settler hooks --- //

    function _solver() internal view override returns (address) {
        return solver;
    }

    function _token() internal view override returns (MockERC20) {
        return token;
    }

    function _input() internal view override returns (uint256) {
        return lockId;
    }

    function _orderId(
        StandardOrder memory order
    ) internal view override returns (bytes32) {
        return hookless.orderIdentifier(order);
    }

    function _lock(
        StandardOrder memory order
    ) internal override {
        uint256 amount = order.inputs[0][1];
        token.mint(solver, amount);
        vm.startPrank(solver);
        token.approve(address(theCompact), amount);
        uint256 id = theCompact.depositERC20(address(token), alwaysOkAllocatorLockTag, amount, solver);
        vm.stopPrank();
        assertEq(id, order.inputs[0][0], "lock id");
    }

    function _locked() internal view override returns (uint256) {
        return theCompact.balanceOf(solver, lockId);
    }

    /// @dev Signature of the solver, as sponsor, for a claim by the hookless settler.
    function _sign(
        StandardOrder memory order
    ) internal view returns (bytes memory) {
        return getCompactBatchWitnessSignature(
            solverPrivateKey,
            address(hookless),
            order.user,
            order.nonce,
            order.expires,
            order.inputs,
            witnessHash(order)
        );
    }

    function _finalise(
        StandardOrder memory order,
        bytes32 solverId,
        uint32 timestamp,
        bytes32 destination
    ) internal override {
        InputSettlerBase.SolveParams[] memory solveParams = new InputSettlerBase.SolveParams[](1);
        solveParams[0] = InputSettlerBase.SolveParams({ timestamp: timestamp, solver: solverId });
        bytes memory signatures = abi.encode(_sign(order), hex"");
        vm.prank(relayer);
        hookless.finalise(order, signatures, solveParams, destination, hex"");
    }

    /// @dev There is no refund: the lock never left the solver, which withdraws it from The Compact.
    function _reclaim(
        StandardOrder memory order
    ) internal override {
        uint256 amount = order.inputs[0][1];
        vm.warp(order.expires);
        assertEq(theCompact.balanceOf(solver, lockId), amount);

        vm.startPrank(solver);
        uint256 withdrawableAt = theCompact.enableForcedWithdrawal(lockId);
        vm.warp(withdrawableAt);
        theCompact.forcedWithdrawal(lockId, solver, amount);
        vm.stopPrank();
    }

    function _notSolverError(
        bytes32 solverId,
        bytes32 destination
    ) internal pure override returns (bytes memory) {
        return
            abi.encodeWithSelector(HooklessInputSettlerCompact.DestinationNotOrderOwner.selector, solverId, destination);
    }

    function _finalisedError() internal pure override returns (bytes memory) {
        return abi.encodeWithSelector(InputSettlerCompact.AlreadyClaimed.selector);
    }

    // --- Solver identifier --- //

    /// @dev The Compact reads the leftmost 12 bytes of the claimant as a lock tag, as for InputSettlerCompact. An
    /// output exclusive to an identifier with a lock tag no allocator is registered for cannot be finalised: the lock
    /// stays with the solver, which withdraws it once the order has expired.
    function test_output_exclusive_to_a_dirty_identifier_pays_its_rightmost_20_bytes() external override {
        Payment memory payment = _paymentA();
        bytes32 dirtyId = bytes32(uint256(1) << 160 | uint160(user));
        StandardOrder memory order = _order(_output(payment, _context(dirtyId)), 0);
        bytes32 orderId = _lockAndClaim(order, dirtyId);

        _mine(payment);
        _prove(orderId, order.outputs[0], payment);
        assertTrue(_isAttested(orderId, order.outputs[0], dirtyId, CLAIM_TIME));

        vm.expectRevert(_notSolverError(dirtyId, _id(user)));
        _finalise(order, dirtyId, CLAIM_TIME, _id(user));
        vm.expectRevert(abi.encodeWithSignature("NoAllocatorRegistered(uint96)", uint96(1)));
        _finalise(order, dirtyId, CLAIM_TIME, dirtyId);
        assertEq(_locked(), AMOUNT);

        _reclaim(order);
        assertEq(token.balanceOf(solver), AMOUNT);
        assertEq(token.balanceOf(user), 0);
    }

    // --- Expiry --- //

    /// @dev The Compact accepts a claim while block.timestamp < expires. An order that was paid and proven in time
    /// cannot be finalised from `expires` on: the lock stays with the solver.
    function test_proven_order_cannot_be_finalised_at_expiry() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order();
        bytes32 orderId = _lockAndClaim(order, user);
        _mine(payment);
        _prove(orderId, order.outputs[0], payment);
        uint256 proven = vm.snapshotState();

        vm.warp(EXPIRES);
        vm.expectRevert(abi.encodeWithSignature("Expired(uint256)", EXPIRES));
        _finalise(order, _id(user), CLAIM_TIME, _id(user));
        assertEq(uint8(hookless.orderStatus(orderId)), uint8(InputSettlerCompact.OrderStatus.None));
        assertEq(_locked(), AMOUNT);

        // The user has paid on Bitcoin, the payment is proven and the solver takes its input back.
        _reclaim(order);
        assertEq(token.balanceOf(solver), AMOUNT);
        assertEq(token.balanceOf(user), 0);

        vm.revertToState(proven);
        vm.warp(EXPIRES - 1);
        _finalise(order, _id(user), CLAIM_TIME, _id(user));
        assertEq(token.balanceOf(user), AMOUNT);
        assertEq(uint8(hookless.orderStatus(orderId)), uint8(InputSettlerCompact.OrderStatus.Claimed));
    }

    // --- The window and the close of a claim --- //

    /// @dev The output is closable (0xbe). The payment is mined in the last block of the window of the claim and is
    /// proven 7 blocks later, the last height at which the claim cannot be closed. The order is finalised to the user
    /// before `expires`, and no non-fill is attested for its deadline from then on.
    function test_payment_in_the_window_is_proven_and_finalised_before_expiry() external {
        Payment memory payment = _paymentC();
        assertEq(payment.blockNum, WINDOW_END);
        StandardOrder memory order = _order(_output(payment, _closableContext(user)), 0);
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _lockAndClaim(order, user);

        // 858616 + 8 - 1.
        _mineTo(858623);
        assertGt(vm.getBlockTimestamp(), FILL_DEADLINE);
        vm.expectRevert(BitcoinOracle.TooEarly.selector);
        _attestNotFilled(orderId, output, FILL_DEADLINE);

        _prove(orderId, output, payment);
        assertTrue(_isAttested(orderId, output, _id(user), CLAIM_TIME));

        _mineTo(858624);
        vm.expectRevert(BitcoinOracle.AlreadyFilled.selector);
        _attestNotFilled(orderId, output, FILL_DEADLINE);

        assertLt(vm.getBlockTimestamp(), EXPIRES);
        _finalise(order, _id(user), CLAIM_TIME, _id(user));
        assertEq(uint8(hookless.orderStatus(orderId)), uint8(InputSettlerCompact.OrderStatus.Claimed));
        assertEq(token.balanceOf(user), AMOUNT);
        assertEq(token.balanceOf(solver), 0);
        assertEq(token.balanceOf(relayer), 0);
        assertEq(_locked(), 0);
    }

    /// @dev Accepted behaviour of a closable output (0xbe), which an order a user pays should not have: its output is
    /// unclosable. The payer paid in the window of the claim, and the claim is closed by a non-fill before anyone has
    /// proven the payment. The payment can no longer be proven and the order cannot be finalised,
    /// although `expires` has not come and the resource lock is still in place. The Compact settler has no
    /// refundOnNonFill: the lock stays with the solver until it withdraws it. The user has paid on Bitcoin and is
    /// not paid. Whoever proves payments has to do so before the height of the timeout.
    function test_accepted_claim_closed_before_the_proof_cannot_be_finalised_while_the_lock_is_in_place() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order(_output(payment, _closableContext(user)), 0);
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _lockAndClaim(order, user);

        // Payment A is in 858615, the first block of the window. The claim can be closed from 858616 + 8.
        _mineTo(858624);
        _attestNotFilled(orderId, output, FILL_DEADLINE);
        assertTrue(_isNotFilledAttested(orderId, output, FILL_DEADLINE));
        assertEq(uint8(_status(orderId, output)), uint8(BitcoinOracle.Status.Closed));

        vm.expectRevert(BitcoinOracle.OutputClosed.selector);
        _prove(orderId, output, payment);
        assertFalse(_isAttested(orderId, output, _id(user), CLAIM_TIME));

        // The order has not expired, its lock is in place and its allocator authorises the claim.
        assertLt(vm.getBlockTimestamp(), EXPIRES);
        assertEq(_locked(), AMOUNT);
        _assertNotFinalisable(order, user, CLAIM_TIME);
        assertEq(uint8(hookless.orderStatus(orderId)), uint8(InputSettlerCompact.OrderStatus.None));

        // The settler does not act on the non-fill.
        (bool success,) = address(hookless).call(abi.encodeCall(InputSettlerEscrow.refundOnNonFill, (order, 0)));
        assertFalse(success);
        assertEq(_locked(), AMOUNT);

        _reclaim(order);
        assertEq(token.balanceOf(solver), AMOUNT);
        assertEq(token.balanceOf(user), 0);
        assertEq(_locked(), 0);
    }
}
