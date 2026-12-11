// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { IMulticall3 } from "forge-std/interfaces/IMulticall3.sol";

import { InputSettlerBase } from "../../src/input/InputSettlerBase.sol";
import { InputSettlerEscrow } from "../../src/input/escrow/InputSettlerEscrow.sol";
import { HooklessInputSettlerEscrow } from "../../src/input/hookless/HooklessInputSettlerEscrow.sol";
import { AllowOpenType } from "../../src/input/types/AllowOpenType.sol";
import { MandateOutput } from "../../src/input/types/MandateOutputType.sol";
import { StandardOrder } from "../../src/input/types/StandardOrderType.sol";
import { HashlockOracle } from "../../src/integrations/oracles/hashlock/HashlockOracle.sol";
import { OutputVerificationLib } from "../../src/libs/OutputVerificationLib.sol";
import { BaseInputOracle } from "../../src/oracles/BaseInputOracle.sol";
import { Errors } from "openzeppelin/utils/Errors.sol";

import { HashlockBatcher, HashlockRecordingBatcher, HashlockRejectingERC20 } from "../mocks/HashlockSwapMocks.sol";
import { HooklessNoNativeReceiver } from "../mocks/HooklessEscrowMocks.sol";
import { MockERC20 } from "../mocks/MockERC20.sol";
import { RefEncodingLib } from "../util/RefEncodingLib.sol";

/// @dev The finalise of HooklessInputSettlerEscrow without `destination` and `call`, for abi.encodeCall: the escrow
/// overloads `finalise`.
interface IHooklessFinalise {
    function finalise(
        StandardOrder calldata order,
        InputSettlerBase.SolveParams[] calldata solveParams
    ) external;
}

/**
 * @dev Hash-time-locked swap legs: ordinary orders of HooklessInputSettlerEscrow whose input oracle is the
 * HashlockOracle, with exactly one output on that oracle, `hashlock | filler` as its context.
 *
 * Phase 1 is only `open`: no call reaches the oracle. Phase 2 settles a leg in one transaction through a batcher with
 * calldata fixed before inclusion: reveal and finalise when it was paid, attest the non-fill and refund when it was
 * not. `refund` after `expires` is the backstop.
 *
 * Roles: `user` opens the leg and is refunded, `solver` is the filler the output credits, `relayer` sends the batches
 * and is never paid, `stranger` is anyone else.
 */
contract HashlockSwapEscrowTest is Test {
    uint256 constant AMOUNT = 1e18;
    uint32 constant START = 1_750_000_000;
    uint32 constant FILL_WINDOW = 1 hours;
    uint32 constant EXPIRY_DELAY = 6 hours;
    uint64 constant MAX_FEE = 10 ** 16;

    bytes32 constant SECRET = keccak256("hashlock swap secret");
    /// @dev What the output asks for on the other leg. The oracle does not read it.
    bytes32 constant COUNTER_TOKEN = keccak256("counter-leg token");
    uint256 constant COUNTER_AMOUNT = 2e18;

    bytes30 constant BITCOIN_AS_TOKEN = 0x000000000000000000000000BC0000000000000000000000000000000000;
    bytes1 constant P2WSH = 0x04;

    HooklessInputSettlerEscrow escrow;
    HashlockOracle oracle;
    MockERC20 token;
    HashlockRecordingBatcher batcher;

    address user = makeAddr("user");
    address solver;
    uint256 solverKey;
    address relayer = makeAddr("relayer");
    address stranger = makeAddr("stranger");
    address purchaser = makeAddr("purchaser");

    uint32 fillDeadline;
    uint32 expires;

    function setUp() public {
        vm.warp(START);
        (solver, solverKey) = makeAddrAndKey("solver");
        escrow = new HooklessInputSettlerEscrow(address(0));
        oracle = new HashlockOracle();
        token = new MockERC20("Mock ERC20", "MOCK", 18);
        batcher = new HashlockRecordingBatcher();

        fillDeadline = START + FILL_WINDOW;
        expires = fillDeadline + EXPIRY_DELAY;
    }

    // --- Helpers --- //

    function _id(
        address account
    ) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(account)));
    }

    function _hashlock(
        bytes32 secret
    ) internal pure returns (bytes32) {
        return sha256(abi.encodePacked(secret));
    }

    /// @dev An output of `o` on this chain whose fill is credited to `filler` once the preimage of `hashlock` is known.
    function _output(
        HashlockOracle o,
        bytes32 hashlock,
        address filler
    ) internal view returns (MandateOutput memory) {
        return MandateOutput({
            oracle: _id(address(o)),
            settler: _id(address(o)),
            chainId: block.chainid,
            token: COUNTER_TOKEN,
            amount: COUNTER_AMOUNT,
            recipient: _id(user),
            callbackData: hex"",
            context: abi.encodePacked(hashlock, _id(filler))
        });
    }

    function _order(
        address orderUser,
        uint256 inputToken,
        uint256 amount,
        address inputOracle,
        MandateOutput[] memory outputs
    ) internal view returns (StandardOrder memory) {
        uint256[2][] memory inputs = new uint256[2][](1);
        inputs[0] = [inputToken, amount];
        return StandardOrder({
            user: orderUser,
            nonce: 0,
            originChainId: block.chainid,
            expires: expires,
            fillDeadline: fillDeadline,
            inputOracle: inputOracle,
            inputs: inputs,
            outputs: outputs
        });
    }

    function _order(
        MandateOutput memory output
    ) internal view returns (StandardOrder memory) {
        MandateOutput[] memory outputs = new MandateOutput[](1);
        outputs[0] = output;
        return _order(user, uint256(uint160(address(token))), AMOUNT, address(oracle), outputs);
    }

    /// @dev The leg of the swap: `user` locks AMOUNT of `token` for `solver`, against the hashlock of SECRET.
    function _order() internal view returns (StandardOrder memory) {
        return _order(_output(oracle, _hashlock(SECRET), solver));
    }

    /// @dev Phase 1: `order.user` opens the order on `e` with ERC20 or native inputs.
    function _open(
        HooklessInputSettlerEscrow e,
        StandardOrder memory order
    ) internal returns (bytes32 orderId) {
        uint256 tokenId = order.inputs[0][0];
        uint256 amount = order.inputs[0][1];
        if (tokenId == 0) {
            vm.deal(order.user, amount);
            vm.prank(order.user);
            e.open{ value: amount }(order);
        } else {
            MockERC20 inputToken = MockERC20(address(uint160(tokenId)));
            inputToken.mint(order.user, amount);
            vm.startPrank(order.user);
            inputToken.approve(address(e), amount);
            e.open(order);
            vm.stopPrank();
        }
        orderId = e.orderIdentifier(order);
        assertEq(uint8(e.orderStatus(orderId)), uint8(InputSettlerEscrow.OrderStatus.Deposited), "opened");
    }

    function _open(
        StandardOrder memory order
    ) internal returns (bytes32) {
        return _open(escrow, order);
    }

    /// @dev Opens the order and shows that opening it reaches no oracle: no call to it and no storage of it is
    /// touched.
    function _openWithoutOracle(
        StandardOrder memory order
    ) internal returns (bytes32 orderId) {
        vm.startStateDiffRecording();
        orderId = _open(order);
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        for (uint256 i; i < accesses.length; ++i) {
            assertTrue(accesses[i].account != address(oracle), "open touched the oracle");
            for (uint256 j; j < accesses[i].storageAccesses.length; ++j) {
                assertTrue(accesses[i].storageAccesses[j].account != address(oracle), "open touched oracle storage");
            }
        }
        assertEq(oracle.revealedAt(orderId, _outputHash(order.outputs[0])), 0, "revealed at open");
        assertFalse(_isFillAttested(oracle, order, 0, solver, order.fillDeadline), "attested at open");
    }

    function _solveParams(
        uint32 timestamp,
        address filler
    ) internal pure returns (InputSettlerBase.SolveParams[] memory solveParams) {
        solveParams = new InputSettlerBase.SolveParams[](1);
        solveParams[0] = InputSettlerBase.SolveParams({ timestamp: timestamp, solver: _id(filler) });
    }

    /// @dev Expected hashes are computed with RefEncodingLib, independently of the encoding library the oracle and
    /// the escrow use.
    function _outputHash(
        MandateOutput memory output
    ) internal pure returns (bytes32) {
        return keccak256(RefEncodingLib.encodeMandateOutput(output));
    }

    function _fillHash(
        address filler,
        bytes32 orderId,
        uint32 timestamp,
        MandateOutput memory output
    ) internal pure returns (bytes32) {
        return keccak256(RefEncodingLib.encodeFillDescription(_id(filler), orderId, timestamp, output));
    }

    function _isFillAttested(
        HashlockOracle o,
        StandardOrder memory order,
        uint256 index,
        address filler,
        uint32 timestamp
    ) internal view returns (bool) {
        MandateOutput memory output = order.outputs[index];
        bytes32 orderId = _orderIdOn(order);
        return o.isProven(block.chainid, output.oracle, output.settler, _fillHash(filler, orderId, timestamp, output));
    }

    /// @dev The order id an escrow of this suite gives `order`: the escrow is part of it.
    function _orderIdOn(
        StandardOrder memory order
    ) internal view returns (bytes32) {
        return escrow.orderIdentifier(order);
    }

    function _revealCall(
        HashlockOracle o,
        bytes32 orderId,
        MandateOutput memory output,
        bytes32 secret,
        uint32 deadline
    ) internal pure returns (IMulticall3.Call memory) {
        return IMulticall3.Call({
            target: address(o), callData: abi.encodeCall(HashlockOracle.reveal, (orderId, output, secret, deadline))
        });
    }

    function _finaliseCall(
        HooklessInputSettlerEscrow e,
        StandardOrder memory order,
        address filler
    ) internal pure returns (IMulticall3.Call memory) {
        return IMulticall3.Call({
            target: address(e),
            callData: abi.encodeCall(IHooklessFinalise.finalise, (order, _solveParams(order.fillDeadline, filler)))
        });
    }

    /// @dev Phase 2 of a paid leg: reveal for the order's own fill deadline, then finalise with it as the time of the
    /// fill. Nothing in it depends on the block it lands in.
    function _paidBatch(
        HooklessInputSettlerEscrow e,
        HashlockOracle o,
        StandardOrder memory order,
        bytes32 secret,
        address filler
    ) internal view returns (IMulticall3.Call[] memory calls) {
        calls = new IMulticall3.Call[](2);
        calls[0] = _revealCall(o, e.orderIdentifier(order), order.outputs[0], secret, order.fillDeadline);
        calls[1] = _finaliseCall(e, order, filler);
    }

    function _paidBatch(
        StandardOrder memory order
    ) internal view returns (IMulticall3.Call[] memory) {
        return _paidBatch(escrow, oracle, order, SECRET, solver);
    }

    /// @dev Phase 2 of a leg that was not paid: attest the non-fill of output `index` for the order's own fill
    /// deadline, then refund on it.
    function _nonFillBatch(
        HooklessInputSettlerEscrow e,
        HashlockOracle o,
        StandardOrder memory order,
        uint256 index
    ) internal view returns (IMulticall3.Call[] memory calls) {
        calls = new IMulticall3.Call[](2);
        calls[0] = IMulticall3.Call({
            target: address(o),
            callData: abi.encodeCall(
                HashlockOracle.attestNotFilled, (e.orderIdentifier(order), order.outputs[index], order.fillDeadline)
            )
        });
        calls[1] = IMulticall3.Call({
            target: address(e), callData: abi.encodeCall(InputSettlerEscrow.refundOnNonFill, (order, index))
        });
    }

    function _nonFillBatch(
        StandardOrder memory order
    ) internal view returns (IMulticall3.Call[] memory) {
        return _nonFillBatch(escrow, oracle, order, 0);
    }

    /// @dev The relayer sends one transaction. The calls are built by the caller, before the prank: building them
    /// calls the escrow for the order id, which would spend the prank. The batcher records who called it.
    function _send(
        IMulticall3.Call[] memory calls
    ) internal {
        vm.prank(relayer);
        batcher.aggregate(calls);
        assertEq(batcher.lastSender(), relayer, "sender");
    }

    /// @dev The relayer tries one transaction. Returns whether it landed.
    function _trySend(
        IMulticall3.Call[] memory calls
    ) internal returns (bool landed) {
        vm.prank(relayer);
        try batcher.aggregate(calls) {
            landed = true;
            assertEq(batcher.lastSender(), relayer, "sender");
        } catch { }
    }

    /// @dev The relayer sends one transaction through aggregate3 and gets the result of each call.
    function _send3(
        IMulticall3.Call3[] memory calls
    ) internal returns (IMulticall3.Result[] memory results) {
        vm.prank(relayer);
        results = batcher.aggregate3(calls);
        assertEq(batcher.lastSender(), relayer, "sender");
    }

    /// @dev The relayer's transaction reverts with `err`. The calls are built before the revert is expected: building
    /// them calls the escrow for the order id.
    function _sendReverts(
        IMulticall3.Call[] memory calls,
        bytes memory err
    ) internal {
        vm.expectRevert(err);
        vm.prank(relayer);
        batcher.aggregate(calls);
    }

    function _sendReverts(
        IMulticall3.Call[] memory calls,
        bytes4 err
    ) internal {
        _sendReverts(calls, abi.encodeWithSelector(err));
    }

    function _assertStatus(
        HooklessInputSettlerEscrow e,
        StandardOrder memory order,
        InputSettlerEscrow.OrderStatus status
    ) internal view {
        assertEq(uint8(e.orderStatus(e.orderIdentifier(order))), uint8(status), "status");
    }

    function _assertStatus(
        StandardOrder memory order,
        InputSettlerEscrow.OrderStatus status
    ) internal view {
        _assertStatus(escrow, order, status);
    }

    /// @dev The filler was paid the inputs, the user nothing back, the relayer nothing, and the escrow is empty.
    function _assertPaidToSolver(
        StandardOrder memory order
    ) internal view {
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Claimed);
        assertEq(token.balanceOf(solver), AMOUNT, "solver");
        assertEq(token.balanceOf(user), 0, "user");
        assertEq(token.balanceOf(relayer), 0, "relayer");
        assertEq(token.balanceOf(address(escrow)), 0, "escrow");
    }

    function _assertRefundedToUser(
        StandardOrder memory order
    ) internal view {
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Refunded);
        assertEq(token.balanceOf(user), AMOUNT, "user");
        assertEq(token.balanceOf(solver), 0, "solver");
        assertEq(token.balanceOf(relayer), 0, "relayer");
        assertEq(token.balanceOf(address(escrow)), 0, "escrow");
    }

    function _expectFinalised(
        bytes32 orderId,
        address paidTo
    ) internal {
        vm.expectEmit(true, false, false, true, address(escrow));
        emit InputSettlerBase.Finalised(orderId, _id(solver), _id(paidTo));
    }

    // --- 1. A paid leg settles in one transaction --- //

    function test_paid_leg_settles_in_one_batch_transaction() external {
        StandardOrder memory order = _order();
        bytes32 orderId = _openWithoutOracle(order);
        assertEq(token.balanceOf(address(escrow)), AMOUNT);

        // The batch is built before it is sent and does not depend on the block it lands in.
        IMulticall3.Call[] memory calls = _paidBatch(order);
        vm.warp(START + 10 minutes);

        vm.expectEmit(true, true, false, true, address(oracle));
        emit HashlockOracle.SecretRevealed(orderId, _hashlock(SECRET), SECRET);
        _expectFinalised(orderId, solver);
        _send(calls);

        _assertPaidToSolver(order);
        assertEq(oracle.revealedAt(orderId, _outputHash(order.outputs[0])), START + 10 minutes);
        assertTrue(_isFillAttested(oracle, order, 0, solver, fillDeadline));
    }

    /// @dev The same two calls as separate transactions by two parties that are neither the user nor the filler.
    function test_paid_leg_settles_in_two_transactions_by_two_strangers() external {
        StandardOrder memory order = _order();
        bytes32 orderId = _openWithoutOracle(order);

        vm.warp(START + 10 minutes);
        vm.prank(stranger);
        oracle.reveal(orderId, order.outputs[0], SECRET, fillDeadline);

        vm.warp(START + 20 minutes);
        _expectFinalised(orderId, solver);
        vm.prank(makeAddr("another stranger"));
        escrow.finalise(order, _solveParams(fillDeadline, solver));

        _assertPaidToSolver(order);
        assertEq(token.balanceOf(stranger), 0);
    }

    // --- 2. A copied reveal lands first --- //

    /// @dev A stranger copies the secret from the relayer's pending batch and sends the reveal alone, landing a block
    /// earlier. The unchanged batch reveals nothing new, succeeds and pays the same filler.
    function test_copied_reveal_for_the_same_deadline_lands_first_and_the_batch_still_pays_the_filler() external {
        StandardOrder memory order = _order();
        bytes32 orderId = _open(order);
        IMulticall3.Call[] memory calls = _paidBatch(order);

        vm.warp(START + 10 minutes);
        vm.roll(block.number + 1);
        vm.prank(stranger);
        oracle.reveal(orderId, order.outputs[0], SECRET, fillDeadline);

        vm.warp(START + 10 minutes + 12);
        vm.roll(block.number + 1);
        // The reveal in the batch attests nothing new: no oracle event.
        vm.recordLogs();
        _send(calls);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].emitter != address(oracle), "oracle emitted");
        }

        _assertPaidToSolver(order);
        assertEq(oracle.revealedAt(orderId, _outputHash(order.outputs[0])), START + 10 minutes);
    }

    /// @dev The copied reveal names another deadline, the time it lands at or the latest there is. It records the
    /// time of the reveal, which is in time for the order's deadline, so the batch still attests and pays.
    function test_copied_reveal_for_another_deadline_lands_first_and_the_batch_still_pays_the_filler() external {
        StandardOrder memory order = _order();
        bytes32 orderId = _open(order);
        IMulticall3.Call[] memory calls = _paidBatch(order);
        uint32[2] memory deadlines = [START + 10 minutes, type(uint32).max];

        for (uint256 i; i < deadlines.length; ++i) {
            uint256 snapshot = vm.snapshotState();
            vm.warp(START + 10 minutes);
            vm.prank(stranger);
            oracle.reveal(orderId, order.outputs[0], SECRET, deadlines[i]);
            assertFalse(_isFillAttested(oracle, order, 0, solver, fillDeadline));

            vm.warp(START + 20 minutes);
            _send(calls);
            _assertPaidToSolver(order);
            vm.revertToState(snapshot);
        }
    }

    // --- 3. Never revealed: the early refund --- //

    function test_unrevealed_leg_is_refunded_in_one_batch_after_the_fill_deadline() external {
        StandardOrder memory order = _order();
        bytes32 orderId = _openWithoutOracle(order);
        IMulticall3.Call[] memory calls = _nonFillBatch(order);

        // At the fill deadline the secret can still be revealed: the non-fill is not attested.
        vm.warp(fillDeadline);
        _sendReverts(calls, HashlockOracle.FillDeadlineNotPassed.selector);

        vm.warp(uint256(fillDeadline) + 1);
        vm.expectEmit(true, false, false, true, address(escrow));
        emit InputSettlerEscrow.Refunded(orderId);
        _send(calls);
        _assertRefundedToUser(order);
        assertLt(vm.getBlockTimestamp(), expires, "refunded long before expiry");

        // The order cannot be finalised any more, with or without the secret.
        _sendReverts(_paidBatch(order), HashlockOracle.FillDeadlinePassed.selector);
        vm.expectRevert(BaseInputOracle.NotProven.selector);
        escrow.finalise(order, _solveParams(fillDeadline, solver));
        _assertRefundedToUser(order);
    }

    /// @dev The refund on non-fill alone, without the attestation, cannot refund.
    function test_revert_refund_on_non_fill_without_the_attestation() external {
        StandardOrder memory order = _order();
        _open(order);
        vm.warp(uint256(fillDeadline) + 1);
        vm.expectRevert(BaseInputOracle.NotProven.selector);
        escrow.refundOnNonFill(order, 0);
    }

    // --- 4. A late reveal --- //

    /// @dev The first reveal after the fill deadline is refused by the oracle. A reveal for a later, fabricated
    /// deadline is accepted by the oracle, and the escrow refuses it either way: the fill time is after the order's
    /// deadline, or no fill is attested for that deadline. The early refund still works.
    function test_revert_late_reveal_cannot_finalise_and_the_leg_is_still_refunded_early() external {
        StandardOrder memory order = _order();
        bytes32 orderId = _open(order);

        vm.warp(uint256(fillDeadline) + 1);
        vm.expectRevert(HashlockOracle.FillDeadlinePassed.selector);
        oracle.reveal(orderId, order.outputs[0], SECRET, fillDeadline);
        _sendReverts(_paidBatch(order), HashlockOracle.FillDeadlinePassed.selector);

        uint32 fabricated = fillDeadline + 1 days;
        vm.prank(stranger);
        oracle.reveal(orderId, order.outputs[0], SECRET, fabricated);
        assertEq(oracle.revealedAt(orderId, _outputHash(order.outputs[0])), uint256(fillDeadline) + 1);
        assertTrue(_isFillAttested(oracle, order, 0, solver, fabricated));

        vm.expectRevert(abi.encodeWithSelector(InputSettlerBase.FilledTooLate.selector, fillDeadline, fabricated));
        escrow.finalise(order, _solveParams(fabricated, solver));
        vm.expectRevert(BaseInputOracle.NotProven.selector);
        escrow.finalise(order, _solveParams(fillDeadline, solver));
        // The late reveal is recorded: the order's own deadline still cannot be attested.
        vm.expectRevert(HashlockOracle.FillDeadlinePassed.selector);
        oracle.reveal(orderId, order.outputs[0], SECRET, fillDeadline);

        _send(_nonFillBatch(order));
        _assertRefundedToUser(order);
    }

    // --- 5. A timely reveal blocks the early refund --- //

    function test_timely_reveal_blocks_the_early_refund_and_finalise_works_after_the_deadline_and_expiry() external {
        StandardOrder memory order = _order();
        bytes32 orderId = _open(order);

        vm.warp(fillDeadline);
        vm.prank(stranger);
        oracle.reveal(orderId, order.outputs[0], SECRET, fillDeadline);

        vm.warp(uint256(fillDeadline) + 1);
        vm.expectRevert(HashlockOracle.AlreadyFilled.selector);
        oracle.attestNotFilled(orderId, order.outputs[0], fillDeadline);
        _sendReverts(_nonFillBatch(order), HashlockOracle.AlreadyFilled.selector);
        vm.expectRevert(BaseInputOracle.NotProven.selector);
        escrow.refundOnNonFill(order, 0);
        // The refund backstop is not open before expiry.
        vm.expectRevert(InputSettlerBase.TimestampNotPassed.selector);
        escrow.refund(order);

        uint256 afterDeadline = vm.snapshotState();
        // After the deadline the batch still finalises: its reveal attests nothing new.
        _send(_paidBatch(order));
        _assertPaidToSolver(order);

        // Also after expiry, as long as nobody refunds first: see the known race below.
        vm.revertToState(afterDeadline);
        vm.warp(uint256(expires) + 1 days);
        _send(_paidBatch(order));
        _assertPaidToSolver(order);
    }

    // --- 6. After expiry: the escrow's race between refund and finalise --- //

    /**
     * @dev Known race, the escrow's behaviour and not the oracle's: HooklessInputSettlerEscrow lets anyone `refund` an
     * order after `expires` and lets anyone `finalise` a proven order with no expiry check. A leg whose secret was
     * revealed in time but that was not finalised is settled after `expires` by whichever call lands first. If the
     * refund lands first, the filler is not paid although the secret it paid for is public: it already gave the
     * counter leg. Revealing and finalising in one transaction, before `fillDeadline`, leaves no reveal without a
     * finalise, so the race is only reached when that transaction was not sent in time; `expires - fillDeadline` is
     * the budget for retrying it.
     */
    function test_known_race_after_expiry_refund_first_strands_a_timely_reveal() external {
        StandardOrder memory order = _order();
        bytes32 orderId = _open(order);
        vm.warp(START + 10 minutes);
        oracle.reveal(orderId, order.outputs[0], SECRET, fillDeadline);

        vm.warp(uint256(expires) + 1);
        vm.prank(stranger);
        escrow.refund(order);
        _assertRefundedToUser(order);

        _sendReverts(_paidBatch(order), InputSettlerEscrow.InvalidOrderStatus.selector);
        _assertRefundedToUser(order);
    }

    /// @dev Known race, see above: the finalise lands first and the refund is refused.
    function test_known_race_after_expiry_finalise_first_blocks_the_refund() external {
        StandardOrder memory order = _order();
        bytes32 orderId = _open(order);
        vm.warp(START + 10 minutes);
        oracle.reveal(orderId, order.outputs[0], SECRET, fillDeadline);

        vm.warp(uint256(expires) + 1);
        _send(_paidBatch(order));
        _assertPaidToSolver(order);

        vm.expectRevert(InputSettlerEscrow.InvalidOrderStatus.selector);
        escrow.refund(order);
        _assertPaidToSolver(order);
    }

    /// @dev Known race, see above. An order with `expires` at `fillDeadline` leaves no time at all: one second after
    /// the deadline a timely reveal that was not finalised can be refunded.
    function test_known_race_order_with_expires_at_the_fill_deadline_is_refundable_a_second_after_it() external {
        expires = fillDeadline;
        StandardOrder memory order = _order();
        bytes32 orderId = _open(order);
        vm.warp(fillDeadline);
        oracle.reveal(orderId, order.outputs[0], SECRET, fillDeadline);

        vm.warp(uint256(fillDeadline) + 1);
        uint256 afterDeadline = vm.snapshotState();
        vm.prank(stranger);
        escrow.refund(order);
        _assertRefundedToUser(order);
        vm.expectRevert(InputSettlerEscrow.InvalidOrderStatus.selector);
        escrow.finalise(order, _solveParams(fillDeadline, solver));

        vm.revertToState(afterDeadline);
        escrow.finalise(order, _solveParams(fillDeadline, solver));
        _assertPaidToSolver(order);
        vm.expectRevert(InputSettlerEscrow.InvalidOrderStatus.selector);
        escrow.refund(order);
    }

    // --- 7. Reveal before open, and outputs of another oracle or chain --- //

    /// @dev The order id is known before the order is opened, so its secret can be revealed first. The attestation
    /// survives the opening and the order is finalised to the filler. The depositor ends exactly as with a reveal after
    /// opening: the filler is paid the inputs once, and no early refund is possible either way.
    function test_reveal_before_open_survives_and_the_order_is_finalised_to_the_filler() external {
        StandardOrder memory order = _order();
        bytes32 orderId = escrow.orderIdentifier(order);
        uint256 start = vm.snapshotState();

        // Revealed after opening.
        _open(order);
        vm.warp(START + 10 minutes);
        oracle.reveal(orderId, order.outputs[0], SECRET, fillDeadline);
        vm.warp(uint256(fillDeadline) + 1);
        _sendReverts(_nonFillBatch(order), HashlockOracle.AlreadyFilled.selector);
        escrow.finalise(order, _solveParams(fillDeadline, solver));
        _assertPaidToSolver(order);
        uint256[3] memory revealedAfter =
            [token.balanceOf(user), token.balanceOf(solver), token.balanceOf(address(escrow))];

        // Revealed before opening.
        vm.revertToState(start);
        vm.prank(stranger);
        oracle.reveal(orderId, order.outputs[0], SECRET, fillDeadline);
        assertTrue(_isFillAttested(oracle, order, 0, solver, fillDeadline));
        vm.warp(START + 10 minutes);
        _open(order);
        vm.warp(uint256(fillDeadline) + 1);
        _sendReverts(_nonFillBatch(order), HashlockOracle.AlreadyFilled.selector);
        escrow.finalise(order, _solveParams(fillDeadline, solver));
        _assertPaidToSolver(order);

        assertEq(token.balanceOf(user), revealedAfter[0], "user");
        assertEq(token.balanceOf(solver), revealedAfter[1], "solver");
        assertEq(token.balanceOf(address(escrow)), revealedAfter[2], "escrow");
    }

    /// @dev This oracle refuses an output that names another oracle or another chain, and an attestation of another
    /// oracle, or of this oracle for another order, does not finalise the order.
    function test_revert_finalise_order_whose_output_names_another_oracle_or_chain() external {
        HashlockOracle otherOracle = new HashlockOracle();
        StandardOrder memory order = _order();
        bytes32 orderId = _open(order);
        oracle.reveal(orderId, order.outputs[0], SECRET, fillDeadline);

        // The output names another oracle, and the order reads this one.
        StandardOrder memory otherOracleOrder = _order(_output(otherOracle, _hashlock(SECRET), solver));
        bytes32 otherOracleOrderId = _open(otherOracleOrder);
        vm.expectRevert(
            abi.encodeWithSelector(
                OutputVerificationLib.WrongOutputSettler.selector, _id(address(oracle)), _id(address(otherOracle))
            )
        );
        oracle.reveal(otherOracleOrderId, otherOracleOrder.outputs[0], SECRET, fillDeadline);
        otherOracle.reveal(otherOracleOrderId, otherOracleOrder.outputs[0], SECRET, fillDeadline);
        vm.expectRevert(BaseInputOracle.NotProven.selector);
        escrow.finalise(otherOracleOrder, _solveParams(fillDeadline, solver));

        // The output names another chain.
        MandateOutput memory otherChainOutput = _output(oracle, _hashlock(SECRET), solver);
        otherChainOutput.chainId = 137;
        StandardOrder memory otherChainOrder = _order(otherChainOutput);
        bytes32 otherChainOrderId = _open(otherChainOrder);
        vm.expectRevert(abi.encodeWithSelector(OutputVerificationLib.WrongChain.selector, 137, block.chainid));
        oracle.reveal(otherChainOrderId, otherChainOutput, SECRET, fillDeadline);
        vm.expectRevert(BaseInputOracle.NotProven.selector);
        escrow.finalise(otherChainOrder, _solveParams(fillDeadline, solver));

        // Both are refunded once they expire; the order on this oracle is finalised.
        escrow.finalise(order, _solveParams(fillDeadline, solver));
        vm.warp(uint256(expires) + 1);
        escrow.refund(otherOracleOrder);
        escrow.refund(otherChainOrder);
        assertEq(token.balanceOf(solver), AMOUNT);
        assertEq(token.balanceOf(user), 2 * AMOUNT);
    }

    // --- 8. Purchases --- //

    function _purchase(
        HooklessInputSettlerEscrow e,
        StandardOrder memory order,
        address buyer,
        address newOwner
    ) internal {
        token.mint(buyer, order.inputs[0][1]);
        vm.startPrank(buyer);
        token.approve(address(e), order.inputs[0][1]);
        e.purchaseOrder(order, _id(solver), newOwner, vm.getBlockTimestamp());
        vm.stopPrank();
    }

    /// @dev Bought before the reveal: the filler is paid at once by the purchaser and the batch pays the purchaser.
    function test_order_purchased_before_the_reveal_is_finalised_to_the_purchaser() external {
        StandardOrder memory order = _order();
        bytes32 orderId = _open(order);
        vm.warp(START + 5 minutes);
        _purchase(escrow, order, purchaser, purchaser);
        assertEq(token.balanceOf(solver), AMOUNT, "solver paid by the purchaser");
        assertEq(token.balanceOf(purchaser), 0);

        vm.warp(START + 10 minutes);
        _expectFinalised(orderId, purchaser);
        _send(_paidBatch(order));

        _assertStatus(order, InputSettlerEscrow.OrderStatus.Claimed);
        assertEq(token.balanceOf(purchaser), AMOUNT, "purchaser");
        assertEq(token.balanceOf(solver), AMOUNT, "solver");
        assertEq(token.balanceOf(user), 0);
        assertEq(token.balanceOf(address(escrow)), 0);
    }

    /// @dev Bought between the reveal and the finalise. The purchase has no time limit on this escrow.
    function test_order_purchased_between_reveal_and_finalise_is_finalised_to_the_purchaser() external {
        StandardOrder memory order = _order();
        bytes32 orderId = _open(order);
        vm.warp(START + 10 minutes);
        vm.prank(stranger);
        oracle.reveal(orderId, order.outputs[0], SECRET, fillDeadline);

        vm.warp(uint256(fillDeadline) + 1);
        _purchase(escrow, order, purchaser, purchaser);
        _expectFinalised(orderId, purchaser);
        vm.prank(relayer);
        escrow.finalise(order, _solveParams(fillDeadline, solver));

        assertEq(token.balanceOf(purchaser), AMOUNT, "purchaser");
        assertEq(token.balanceOf(solver), AMOUNT, "solver");
        assertEq(token.balanceOf(address(escrow)), 0);
    }

    /// @dev A purchaser that cannot receive the token blocks the finalise; the timely reveal blocks the early refund;
    /// the order is refunded to the user after expiry. The filler keeps what the purchaser paid it, and the purchaser
    /// loses it.
    function test_purchaser_that_rejects_the_token_blocks_finalise_until_refund() external {
        HashlockRejectingERC20 rejecting = new HashlockRejectingERC20();
        token = rejecting;
        MandateOutput[] memory outputs = new MandateOutput[](1);
        outputs[0] = _output(oracle, _hashlock(SECRET), solver);
        StandardOrder memory order =
            _order(user, uint256(uint160(address(rejecting))), AMOUNT, address(oracle), outputs);
        bytes32 orderId = _open(order);

        _purchase(escrow, order, purchaser, purchaser);
        rejecting.setRejected(purchaser);

        vm.warp(START + 10 minutes);
        _sendReverts(_paidBatch(order), abi.encodeWithSelector(HashlockRejectingERC20.Rejected.selector, purchaser));
        // The reveal alone lands, and the finalise keeps failing.
        oracle.reveal(orderId, order.outputs[0], SECRET, fillDeadline);
        vm.expectRevert(abi.encodeWithSelector(HashlockRejectingERC20.Rejected.selector, purchaser));
        escrow.finalise(order, _solveParams(fillDeadline, solver));

        vm.warp(uint256(fillDeadline) + 1);
        _sendReverts(_nonFillBatch(order), HashlockOracle.AlreadyFilled.selector);

        vm.warp(uint256(expires) + 1);
        vm.prank(stranger);
        escrow.refund(order);

        _assertStatus(order, InputSettlerEscrow.OrderStatus.Refunded);
        assertEq(rejecting.balanceOf(user), AMOUNT, "user refunded");
        assertEq(rejecting.balanceOf(solver), AMOUNT, "solver paid by the purchaser");
        assertEq(rejecting.balanceOf(purchaser), 0, "purchaser");
        assertEq(rejecting.balanceOf(address(escrow)), 0, "escrow");
        assertEq(rejecting.totalSupply(), 2 * AMOUNT);
    }

    /// @dev The same with a native input and a purchaser that cannot receive native value.
    function test_purchaser_that_rejects_native_value_blocks_finalise_until_refund() external {
        address noReceiver = address(new HooklessNoNativeReceiver());
        MandateOutput[] memory outputs = new MandateOutput[](1);
        outputs[0] = _output(oracle, _hashlock(SECRET), solver);
        StandardOrder memory order = _order(user, 0, AMOUNT, address(oracle), outputs);
        bytes32 orderId = _open(order);
        assertEq(address(escrow).balance, AMOUNT);

        vm.deal(stranger, AMOUNT);
        uint256 purchaseExpiry = vm.getBlockTimestamp();
        vm.prank(stranger);
        escrow.purchaseOrder{ value: AMOUNT }(order, _id(solver), noReceiver, purchaseExpiry);
        assertEq(solver.balance, AMOUNT);

        vm.warp(START + 10 minutes);
        _sendReverts(_paidBatch(order), Errors.FailedCall.selector);
        oracle.reveal(orderId, order.outputs[0], SECRET, fillDeadline);
        vm.expectRevert(Errors.FailedCall.selector);
        escrow.finalise(order, _solveParams(fillDeadline, solver));

        vm.warp(uint256(expires) + 1);
        escrow.refund(order);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Refunded);
        assertEq(user.balance, AMOUNT, "user refunded");
        assertEq(solver.balance, AMOUNT, "solver paid by the buyer");
        assertEq(stranger.balance, 0, "buyer");
        assertEq(noReceiver.balance, 0, "purchaser");
        assertEq(address(escrow).balance, 0, "escrow");
    }

    /// @dev The batch the spec recommends: the reveal must succeed and the finalise may fail, as Multicall3's
    /// aggregate3 with `allowFailure` on the finalise only. A late reveal still reverts the whole transaction.
    function _revealThenTryFinalise(
        StandardOrder memory order
    ) internal view returns (IMulticall3.Call3[] memory calls) {
        IMulticall3.Call[] memory paid = _paidBatch(order);
        calls = new IMulticall3.Call3[](2);
        calls[0] = IMulticall3.Call3({ target: paid[0].target, allowFailure: false, callData: paid[0].callData });
        calls[1] = IMulticall3.Call3({ target: paid[1].target, allowFailure: true, callData: paid[1].callData });
    }

    /// @dev The reveal lands and the finalise fails in the same successful transaction: a purchaser that rejects the
    /// token cannot be paid. The receipt succeeds, so a client has to read the finalise result or the order status.
    /// The reveal is recorded, the order stays Deposited and cannot be refunded early. Once the purchaser can receive
    /// the token again, anyone finalises it.
    function test_reveal_must_succeed_batch_records_the_reveal_when_finalise_fails_and_settles_later() external {
        HashlockRejectingERC20 rejecting = new HashlockRejectingERC20();
        token = rejecting;
        StandardOrder memory order = _order(_output(oracle, _hashlock(SECRET), solver));
        order.inputs[0][0] = uint256(uint160(address(rejecting)));
        bytes32 orderId = _open(order);
        _purchase(escrow, order, purchaser, purchaser);
        rejecting.setRejected(purchaser);

        vm.warp(START + 10 minutes);
        IMulticall3.Result[] memory results = _send3(_revealThenTryFinalise(order));
        assertEq(results.length, 2);
        assertTrue(results[0].success, "reveal");
        assertEq(results[0].returnData.length, 0);
        assertFalse(results[1].success, "finalise");
        assertEq(results[1].returnData, abi.encodeWithSelector(HashlockRejectingERC20.Rejected.selector, purchaser));
        assertEq(oracle.revealedAt(orderId, _outputHash(order.outputs[0])), START + 10 minutes);
        assertTrue(_isFillAttested(oracle, order, 0, solver, fillDeadline));
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Deposited);
        assertEq(rejecting.balanceOf(address(escrow)), AMOUNT);

        vm.warp(uint256(fillDeadline) + 1);
        _sendReverts(_nonFillBatch(order), HashlockOracle.AlreadyFilled.selector);
        vm.expectRevert(BaseInputOracle.NotProven.selector);
        escrow.refundOnNonFill(order, 0);

        rejecting.setRejected(address(0));
        vm.prank(stranger);
        escrow.finalise(order, _solveParams(fillDeadline, solver));

        _assertStatus(order, InputSettlerEscrow.OrderStatus.Claimed);
        assertEq(rejecting.balanceOf(purchaser), AMOUNT, "purchaser");
        assertEq(rejecting.balanceOf(solver), AMOUNT, "solver paid by the purchaser");
        assertEq(rejecting.balanceOf(user), 0, "user");
        assertEq(rejecting.balanceOf(relayer), 0, "relayer");
        assertEq(rejecting.balanceOf(stranger), 0, "stranger");
        assertEq(rejecting.balanceOf(address(escrow)), 0, "escrow");
        assertEq(rejecting.totalSupply(), 2 * AMOUNT);
    }

    /// @dev The same batch with a purchaser that can never receive native value: the reveal is recorded, the early
    /// refund is blocked, and the order is refunded to the user after expiry.
    function test_reveal_must_succeed_batch_with_a_purchaser_that_never_receives_is_refunded_after_expiry() external {
        address noReceiver = address(new HooklessNoNativeReceiver());
        StandardOrder memory order = _order(_output(oracle, _hashlock(SECRET), solver));
        order.inputs[0][0] = 0;
        bytes32 orderId = _open(order);
        vm.deal(stranger, AMOUNT);
        uint256 purchaseExpiry = vm.getBlockTimestamp();
        vm.prank(stranger);
        escrow.purchaseOrder{ value: AMOUNT }(order, _id(solver), noReceiver, purchaseExpiry);

        // A batch whose reveal is late reverts as a whole, whatever the finalise does.
        uint256 beforeReveal = vm.snapshotState();
        vm.warp(uint256(fillDeadline) + 1);
        IMulticall3.Call3[] memory late = _revealThenTryFinalise(order);
        vm.expectRevert(HashlockOracle.FillDeadlinePassed.selector);
        vm.prank(relayer);
        batcher.aggregate3(late);
        vm.revertToState(beforeReveal);

        vm.warp(START + 10 minutes);
        IMulticall3.Result[] memory results = _send3(_revealThenTryFinalise(order));
        assertTrue(results[0].success, "reveal");
        assertFalse(results[1].success, "finalise");
        assertEq(results[1].returnData, abi.encodeWithSelector(Errors.FailedCall.selector));
        assertEq(oracle.revealedAt(orderId, _outputHash(order.outputs[0])), START + 10 minutes);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Deposited);

        vm.warp(uint256(fillDeadline) + 1);
        _sendReverts(_nonFillBatch(order), HashlockOracle.AlreadyFilled.selector);
        vm.expectRevert(Errors.FailedCall.selector);
        escrow.finalise(order, _solveParams(fillDeadline, solver));

        vm.warp(uint256(expires) + 1);
        vm.prank(stranger);
        escrow.refund(order);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Refunded);
        assertEq(user.balance, AMOUNT, "user refunded");
        assertEq(solver.balance, AMOUNT, "solver paid by the buyer");
        assertEq(stranger.balance, 0, "buyer");
        assertEq(noReceiver.balance, 0, "purchaser");
        assertEq(relayer.balance, 0, "relayer");
        assertEq(address(escrow).balance, 0, "escrow");
    }

    /// @dev An escrow with an owner and the maximum purchase fee: the filler is paid the inputs less the fee, the
    /// owner the fee, and the purchaser the whole inputs at finalisation.
    function test_purchase_fee_on_an_escrow_with_an_owner() external {
        address feeOwner = makeAddr("feeOwner");
        escrow = new HooklessInputSettlerEscrow(feeOwner);
        vm.prank(feeOwner);
        escrow.setPurchaseFee(MAX_FEE);
        vm.warp(uint256(START) + 7 days);
        escrow.applyPurchaseFee();
        fillDeadline = uint32(vm.getBlockTimestamp()) + FILL_WINDOW;
        expires = fillDeadline + EXPIRY_DELAY;

        StandardOrder memory order = _order();
        bytes32 orderId = _open(order);
        _purchase(escrow, order, purchaser, purchaser);
        uint256 fee = AMOUNT * MAX_FEE / 10 ** 18;
        assertEq(fee, AMOUNT / 100);
        assertEq(token.balanceOf(solver), AMOUNT - fee, "solver");
        assertEq(token.balanceOf(feeOwner), fee, "fee");

        _expectFinalised(orderId, purchaser);
        _send(_paidBatch(order));
        assertEq(token.balanceOf(purchaser), AMOUNT, "purchaser");
        assertEq(token.balanceOf(solver), AMOUNT - fee, "solver");
        assertEq(token.balanceOf(feeOwner), fee, "fee");
        assertEq(token.balanceOf(address(escrow)), 0, "escrow");
        assertEq(token.totalSupply(), 2 * AMOUNT);
    }

    // --- 9. finaliseWithSignature --- //

    /// @dev The filler signs that its inputs go to another address of its own. A relayer reveals and finalises to it
    /// in one transaction.
    function test_finalise_with_signature_of_the_filler_to_another_destination() external {
        address destination = makeAddr("destination");
        StandardOrder memory order = _order();
        bytes32 orderId = _open(order);

        bytes32 digest = keccak256(
            abi.encodePacked(
                "\x19\x01",
                escrow.DOMAIN_SEPARATOR(),
                keccak256(abi.encode(AllowOpenType.ALLOW_OPEN_TYPE_HASH, orderId, _id(destination), keccak256("")))
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(solverKey, digest);

        IMulticall3.Call[] memory calls = new IMulticall3.Call[](2);
        calls[0] = _revealCall(oracle, orderId, order.outputs[0], SECRET, fillDeadline);
        calls[1] = IMulticall3.Call({
            target: address(escrow),
            callData: abi.encodeCall(
                InputSettlerEscrow.finaliseWithSignature,
                (order, _solveParams(fillDeadline, solver), _id(destination), hex"", bytes.concat(r, s, bytes1(v)))
            )
        });

        vm.warp(START + 10 minutes);
        _expectFinalised(orderId, destination);
        _send(calls);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Claimed);
        assertEq(token.balanceOf(destination), AMOUNT);
        assertEq(token.balanceOf(solver), 0);
        assertEq(token.balanceOf(address(escrow)), 0);
    }

    // --- 10. An order with two outputs --- //

    /// @dev Both outputs are on the hashlock oracle with their own hashlock. The first is revealed in time, so the
    /// counter leg it stands for was claimed with that secret; the second never is. The order is refunded on the
    /// non-fill of its second output, and the filler is not paid although the secret of its first output is public.
    /// That is why clients must only accept an order with exactly one output.
    function test_two_output_order_is_refunded_on_its_unrevealed_second_output_so_clients_require_exactly_one_output()
        external
    {
        bytes32 secondSecret = keccak256("second secret");
        MandateOutput[] memory outputs = new MandateOutput[](2);
        outputs[0] = _output(oracle, _hashlock(SECRET), solver);
        outputs[1] = _output(oracle, _hashlock(secondSecret), solver);
        StandardOrder memory order = _order(user, uint256(uint160(address(token))), AMOUNT, address(oracle), outputs);
        bytes32 orderId = _open(order);

        vm.warp(START + 10 minutes);
        oracle.reveal(orderId, outputs[0], SECRET, fillDeadline);
        InputSettlerBase.SolveParams[] memory solveParams = new InputSettlerBase.SolveParams[](2);
        solveParams[0] = InputSettlerBase.SolveParams({ timestamp: fillDeadline, solver: _id(solver) });
        solveParams[1] = solveParams[0];
        vm.expectRevert(BaseInputOracle.NotProven.selector);
        escrow.finalise(order, solveParams);

        vm.warp(uint256(fillDeadline) + 1);
        _sendReverts(_nonFillBatch(escrow, oracle, order, 0), HashlockOracle.AlreadyFilled.selector);
        _send(_nonFillBatch(escrow, oracle, order, 1));
        _assertRefundedToUser(order);
    }

    // --- 11. Two orders sharing one hashlock --- //

    /// @dev Two orders with the same hashlock. Once one is settled its secret is public, and a stranger settles the
    /// other with it: every swap needs a fresh secret.
    function test_one_reveal_settles_every_order_that_shares_its_hashlock_so_each_swap_needs_a_fresh_secret() external {
        address otherFiller = makeAddr("other filler");
        StandardOrder memory order = _order();
        StandardOrder memory otherOrder = _order(_output(oracle, _hashlock(SECRET), otherFiller));
        otherOrder.nonce = 1;
        _open(order);
        bytes32 otherOrderId = _open(otherOrder);

        vm.warp(START + 10 minutes);
        vm.recordLogs();
        _send(_paidBatch(order));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 published;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(oracle) && logs[i].topics[0] == HashlockOracle.SecretRevealed.selector) {
                published = abi.decode(logs[i].data, (bytes32));
            }
        }

        IMulticall3.Call[] memory calls = _paidBatch(escrow, oracle, otherOrder, published, otherFiller);
        vm.prank(stranger);
        batcher.aggregate(calls);
        assertEq(batcher.lastSender(), stranger, "sender");
        assertEq(oracle.revealedAt(otherOrderId, _outputHash(otherOrder.outputs[0])), START + 10 minutes);
        assertEq(token.balanceOf(solver), AMOUNT);
        assertEq(token.balanceOf(otherFiller), AMOUNT);
        assertEq(token.balanceOf(user), 0);
        assertEq(token.balanceOf(address(escrow)), 0);
    }

    // --- 12. A VM <-> VM swap with one secret --- //

    uint256 constant CHAIN_A = 1;
    uint256 constant CHAIN_B = 137;
    uint256 constant AMOUNT_A = 3e18;
    uint256 constant AMOUNT_B = 5e18;

    /// @dev One escrow, one oracle and one token on a chain. Contracts read `block.chainid` when they are called, so
    /// every call is made with the chain id of the contracts it calls.
    struct SwapChain {
        uint256 chainId;
        HooklessInputSettlerEscrow escrow;
        HashlockOracle oracle;
        MockERC20 token;
    }

    struct Swap {
        SwapChain a;
        SwapChain b;
        StandardOrder orderA;
        StandardOrder orderB;
    }

    function _chain(
        uint256 chainId,
        string memory name
    ) internal returns (SwapChain memory chain) {
        vm.chainId(chainId);
        chain = SwapChain({
            chainId: chainId,
            escrow: new HooklessInputSettlerEscrow(address(0)),
            oracle: new HashlockOracle(),
            token: new MockERC20(name, name, 18)
        });
    }

    function _swapOrder(
        SwapChain memory chain,
        address orderUser,
        uint256 amount,
        uint32 orderFillDeadline,
        uint32 orderExpires,
        SwapChain memory counterChain,
        uint256 counterAmount,
        address filler
    ) internal pure returns (StandardOrder memory order) {
        MandateOutput[] memory outputs = new MandateOutput[](1);
        outputs[0] = MandateOutput({
            oracle: _id(address(chain.oracle)),
            settler: _id(address(chain.oracle)),
            chainId: chain.chainId,
            token: _id(address(counterChain.token)),
            amount: counterAmount,
            recipient: _id(orderUser),
            callbackData: hex"",
            context: abi.encodePacked(sha256(abi.encodePacked(SECRET)), _id(filler))
        });
        uint256[2][] memory inputs = new uint256[2][](1);
        inputs[0] = [uint256(uint160(address(chain.token))), amount];
        order = StandardOrder({
            user: orderUser,
            nonce: 0,
            originChainId: chain.chainId,
            expires: orderExpires,
            fillDeadline: orderFillDeadline,
            inputOracle: address(chain.oracle),
            inputs: inputs,
            outputs: outputs
        });
    }

    /// @dev Chain A at chain id 1 and chain B at 137. The user locks AMOUNT_A on A for the solver with the long
    /// deadline; the solver locks AMOUNT_B on B for the user with the short one. Neither is opened here.
    function _swap() internal returns (Swap memory swap) {
        swap.a = _chain(CHAIN_A, "A");
        swap.b = _chain(CHAIN_B, "B");
        swap.orderA = _swapOrder(swap.a, user, AMOUNT_A, START + 4 hours, START + 10 hours, swap.b, AMOUNT_B, solver);
        swap.orderB = _swapOrder(swap.b, solver, AMOUNT_B, START + 2 hours, START + 8 hours, swap.a, AMOUNT_A, user);
    }

    function _openOn(
        SwapChain memory chain,
        StandardOrder memory order
    ) internal returns (bytes32) {
        vm.chainId(chain.chainId);
        return _open(chain.escrow, order);
    }

    /// @dev The paid batch of `order` on `chain`, built and sent with the chain id of that chain: the order id has it.
    function _settlePaidOn(
        SwapChain memory chain,
        StandardOrder memory order,
        bytes32 secret,
        address filler
    ) internal {
        vm.chainId(chain.chainId);
        _send(_paidBatch(chain.escrow, chain.oracle, order, secret, filler));
    }

    function _settleNonFillOn(
        SwapChain memory chain,
        StandardOrder memory order
    ) internal {
        vm.chainId(chain.chainId);
        _send(_nonFillBatch(chain.escrow, chain.oracle, order, 0));
    }

    function _status(
        SwapChain memory chain,
        StandardOrder memory order
    ) internal returns (InputSettlerEscrow.OrderStatus) {
        vm.chainId(chain.chainId);
        return chain.escrow.orderStatus(chain.escrow.orderIdentifier(order));
    }

    /// @dev The secret, as the solver reads it from the oracle's logs of chain B.
    function _secretFromLogs(
        Vm.Log[] memory logs,
        address emitter,
        bytes32 orderId
    ) internal pure returns (bytes32 secret) {
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory log = logs[i];
            if (log.emitter != emitter || log.topics[0] != HashlockOracle.SecretRevealed.selector) continue;
            if (log.topics[1] != orderId) continue;
            secret = abi.decode(log.data, (bytes32));
            found = true;
        }
        assertTrue(found, "no SecretRevealed");
    }

    /// @dev The whole swap: both locks, then each leg settled in one transaction. The only value that crosses
    /// between the chains is the secret, which the solver reads from chain B's logs.
    function test_vm_to_vm_swap_with_one_secret_across_two_chains() external {
        Swap memory swap = _swap();
        bytes32 orderIdA = _openOn(swap.a, swap.orderA);
        bytes32 orderIdB = _openOn(swap.b, swap.orderB);
        assertTrue(orderIdA != orderIdB);

        // The user's relayer settles B, which pays the user.
        vm.warp(START + 30 minutes);
        vm.recordLogs();
        _settlePaidOn(swap.b, swap.orderB, SECRET, user);
        bytes32 secret = _secretFromLogs(vm.getRecordedLogs(), address(swap.b.oracle), orderIdB);

        // The solver settles A with the secret it read.
        vm.warp(START + 1 hours);
        _settlePaidOn(swap.a, swap.orderA, secret, solver);

        assertEq(uint8(_status(swap.a, swap.orderA)), uint8(InputSettlerEscrow.OrderStatus.Claimed));
        assertEq(uint8(_status(swap.b, swap.orderB)), uint8(InputSettlerEscrow.OrderStatus.Claimed));
        assertEq(swap.b.token.balanceOf(user), AMOUNT_B, "user got B");
        assertEq(swap.a.token.balanceOf(user), 0, "user gave A");
        assertEq(swap.a.token.balanceOf(solver), AMOUNT_A, "solver got A");
        assertEq(swap.b.token.balanceOf(solver), 0, "solver gave B");
        assertEq(swap.a.token.balanceOf(address(swap.a.escrow)), 0);
        assertEq(swap.b.token.balanceOf(address(swap.b.escrow)), 0);
        assertEq(swap.a.token.balanceOf(relayer) + swap.b.token.balanceOf(relayer), 0);
    }

    /// @dev The solver never locks B: the user does not reveal and refunds A once its fill deadline has passed.
    function test_vm_to_vm_swap_solver_never_locks_and_the_user_refunds() external {
        Swap memory swap = _swap();
        _openOn(swap.a, swap.orderA);

        vm.warp(uint256(swap.orderA.fillDeadline) + 1);
        _settleNonFillOn(swap.a, swap.orderA);
        assertEq(uint8(_status(swap.a, swap.orderA)), uint8(InputSettlerEscrow.OrderStatus.Refunded));
        assertEq(swap.a.token.balanceOf(user), AMOUNT_A);
        assertLt(vm.getBlockTimestamp(), swap.orderA.expires);
    }

    /// @dev The user never reveals: each party refunds its own lock after its fill deadline.
    function test_vm_to_vm_swap_user_never_reveals_and_both_refund() external {
        Swap memory swap = _swap();
        _openOn(swap.a, swap.orderA);
        _openOn(swap.b, swap.orderB);

        vm.warp(uint256(swap.orderB.fillDeadline) + 1);
        _settleNonFillOn(swap.b, swap.orderB);
        // A's deadline has not passed: the user could still reveal there.
        vm.chainId(CHAIN_A);
        _sendReverts(
            _nonFillBatch(swap.a.escrow, swap.a.oracle, swap.orderA, 0), HashlockOracle.FillDeadlineNotPassed.selector
        );

        vm.warp(uint256(swap.orderA.fillDeadline) + 1);
        _settleNonFillOn(swap.a, swap.orderA);

        assertEq(swap.a.token.balanceOf(user), AMOUNT_A, "user refunded");
        assertEq(swap.b.token.balanceOf(solver), AMOUNT_B, "solver refunded");
        assertEq(swap.b.token.balanceOf(user), 0);
        assertEq(swap.a.token.balanceOf(solver), 0);
    }

    /// @dev A reveal on B attests nothing on A: the order ids, chain ids and oracles differ. It publishes the secret,
    /// and the secret is what settles A: that is the mechanism.
    function test_vm_to_vm_swap_a_reveal_on_one_chain_is_no_attestation_on_the_other_but_its_secret_is() external {
        Swap memory swap = _swap();
        bytes32 orderIdA = _openOn(swap.a, swap.orderA);
        bytes32 orderIdB = _openOn(swap.b, swap.orderB);

        vm.warp(START + 30 minutes);
        _settlePaidOn(swap.b, swap.orderB, SECRET, user);

        vm.chainId(CHAIN_A);
        assertEq(swap.a.oracle.revealedAt(orderIdA, _outputHash(swap.orderA.outputs[0])), 0);
        assertEq(swap.a.oracle.revealedAt(orderIdB, _outputHash(swap.orderB.outputs[0])), 0);
        vm.expectRevert(BaseInputOracle.NotProven.selector);
        swap.a.escrow.finalise(swap.orderA, _solveParams(swap.orderA.fillDeadline, solver));
        // B's oracle refuses A's output, and A's oracle B's output.
        vm.expectRevert(
            abi.encodeWithSelector(
                OutputVerificationLib.WrongOutputSettler.selector,
                _id(address(swap.b.oracle)),
                _id(address(swap.a.oracle))
            )
        );
        swap.b.oracle.reveal(orderIdA, swap.orderA.outputs[0], SECRET, swap.orderA.fillDeadline);
        vm.expectRevert(abi.encodeWithSelector(OutputVerificationLib.WrongChain.selector, CHAIN_B, CHAIN_A));
        swap.a.oracle.reveal(orderIdB, swap.orderB.outputs[0], SECRET, swap.orderB.fillDeadline);

        // The secret itself settles A.
        _send(_paidBatch(swap.a.escrow, swap.a.oracle, swap.orderA, SECRET, solver));
        assertEq(swap.a.token.balanceOf(solver), AMOUNT_A);
    }

    // --- 13. A Bitcoin leg --- //

    /// @dev An output that describes a P2WSH payment of 50_000 sats with 1 confirmation, the Bitcoin leg of the swap.
    function _bitcoinOutput() internal view returns (MandateOutput memory output) {
        output = _output(oracle, _hashlock(SECRET), solver);
        output.token = bytes32(bytes.concat(BITCOIN_AS_TOKEN, bytes1(0x01), P2WSH));
        output.amount = 50_000;
        output.recipient = sha256("htlc witness script");
    }

    /// @dev The escrow leg of a VM to Bitcoin swap: the output describes the P2WSH payment of the Bitcoin leg, which
    /// the user claims with the secret. The oracle does not check `token`, `amount` or `recipient`, but they are part
    /// of the order id and of the attestation: changing any of them gives another order that this reveal does not
    /// prove.
    function test_bitcoin_leg_output_fields_are_not_checked_but_are_bound_into_the_attestation() external {
        MandateOutput memory output = _bitcoinOutput();
        StandardOrder memory order = _order(output);
        bytes32 orderId = _openWithoutOracle(order);

        vm.warp(START + 10 minutes);
        vm.prank(relayer);
        oracle.reveal(orderId, output, SECRET, fillDeadline);

        // Structs in memory are references: each mutation starts from a fresh copy.
        MandateOutput[3] memory mutated = [_bitcoinOutput(), _bitcoinOutput(), _bitcoinOutput()];
        mutated[0].token = bytes32(bytes.concat(BITCOIN_AS_TOKEN, bytes1(0x01), bytes1(0x03)));
        mutated[1].amount = 50_001;
        mutated[2].recipient = sha256("another witness script");
        for (uint256 i; i < mutated.length; ++i) {
            StandardOrder memory mutatedOrder = _order(mutated[i]);
            bytes32 mutatedId = escrow.orderIdentifier(mutatedOrder);
            assertTrue(mutatedId != orderId, "order id");
            assertTrue(_outputHash(mutated[i]) != _outputHash(output), "output hash");
            assertEq(oracle.revealedAt(orderId, _outputHash(mutated[i])), 0);
            // Neither the mutated output under the real order id nor the mutated order is proven.
            assertFalse(
                oracle.isProven(
                    block.chainid, output.oracle, output.settler, _fillHash(solver, orderId, fillDeadline, mutated[i])
                )
            );
            assertFalse(_isFillAttested(oracle, mutatedOrder, 0, solver, fillDeadline));
            _open(mutatedOrder);
            vm.expectRevert(BaseInputOracle.NotProven.selector);
            escrow.finalise(mutatedOrder, _solveParams(fillDeadline, solver));
        }

        escrow.finalise(order, _solveParams(fillDeadline, solver));
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Claimed);
        assertEq(token.balanceOf(solver), AMOUNT);
    }

    // --- 14. Fuzz: one outcome per leg --- //

    /**
     * @dev For any inputs, deadlines, time of an early reveal or none, and time of settlement: the paid batch
     * finalises to the filler iff the first reveal is at or before the fill deadline; the non-fill batch refunds the
     * user early iff the fill deadline has passed with no reveal by it. The expectation is computed before any
     * settlement call. Each batch is tried from the same state: exactly one of them lands, and once one has landed the
     * other cannot.
     */
    /// forge-config: default.fuzz.runs = 1000
    function test_a_leg_has_exactly_one_outcome_decided_by_the_time_of_the_first_reveal(
        uint256 amount,
        uint32 fillWindow,
        uint32 expiryDelay,
        bool revealEarly,
        uint32 revealDelay,
        uint32 settleDelay
    ) external {
        amount = bound(amount, 1, 1e36);
        fillDeadline = START + uint32(bound(fillWindow, 1, 30 days));
        expires = fillDeadline + uint32(bound(expiryDelay, 0, 30 days));
        StandardOrder memory order = _fuzzOrder(amount);
        _open(order);

        bool timelyReveal = revealEarly && _revealAt(order, START + bound(revealDelay, 0, 60 days));
        vm.warp(vm.getBlockTimestamp() + bound(settleDelay, 0, 60 days));

        // The model, before any settlement call.
        bool expectPaid = timelyReveal || vm.getBlockTimestamp() <= fillDeadline;
        bool expectRefund = vm.getBlockTimestamp() > fillDeadline && !timelyReveal;

        uint256 snapshot = vm.snapshotState();
        bool paid = _tryPaidThenNonFill(order, amount);
        vm.revertToState(snapshot);
        bool refunded = _tryNonFillThenPaid(order, amount);

        assertEq(paid, expectPaid, "paid");
        assertEq(refunded, expectRefund, "refunded");
        assertTrue(paid != refunded, "exactly one outcome landed");
    }

    function _fuzzOrder(
        uint256 amount
    ) internal view returns (StandardOrder memory) {
        MandateOutput[] memory outputs = new MandateOutput[](1);
        outputs[0] = _output(oracle, _hashlock(SECRET), solver);
        return _order(user, uint256(uint160(address(token))), amount, address(oracle), outputs);
    }

    /// @dev A stranger reveals at `time` for the order's deadline. Returns whether the reveal landed, which it must
    /// iff it is in time.
    function _revealAt(
        StandardOrder memory order,
        uint256 time
    ) internal returns (bool landed) {
        vm.warp(time);
        bytes32 orderId = escrow.orderIdentifier(order);
        MandateOutput memory output = order.outputs[0];
        vm.prank(stranger);
        try oracle.reveal(orderId, output, SECRET, fillDeadline) {
            landed = true;
        } catch { }
        assertEq(landed, time <= fillDeadline, "early reveal");
    }

    /// @dev Tries the paid batch; if it lands, the filler holds the inputs and neither refund can follow.
    function _tryPaidThenNonFill(
        StandardOrder memory order,
        uint256 amount
    ) internal returns (bool paid) {
        paid = _trySend(_paidBatch(order));
        if (!paid) return paid;
        assertEq(token.balanceOf(solver), amount, "solver");
        assertEq(token.balanceOf(address(escrow)), 0, "escrow");
        assertFalse(_trySend(_nonFillBatch(order)), "refunded after paid");
        if (vm.getBlockTimestamp() > expires) {
            vm.expectRevert(InputSettlerEscrow.InvalidOrderStatus.selector);
            escrow.refund(order);
        }
        assertEq(token.balanceOf(relayer), 0, "relayer");
    }

    /// @dev Tries the non-fill batch; if it lands, the user holds the inputs and the paid batch cannot follow.
    function _tryNonFillThenPaid(
        StandardOrder memory order,
        uint256 amount
    ) internal returns (bool refunded) {
        refunded = _trySend(_nonFillBatch(order));
        if (!refunded) return refunded;
        assertEq(token.balanceOf(user), amount, "user");
        assertEq(token.balanceOf(address(escrow)), 0, "escrow");
        assertFalse(_trySend(_paidBatch(order)), "paid after refunded");
        assertEq(token.balanceOf(relayer), 0, "relayer");
    }

    // --- 15. Gas --- //

    /// forge-config: default.isolate = true
    function test_gas_reveal_and_finalise_batch() external {
        StandardOrder memory order = _order();
        _open(order);
        IMulticall3.Call[] memory calls = _paidBatch(order);
        vm.warp(START + 10 minutes);
        // The plain batcher, which records nothing, as Multicall3.
        HashlockBatcher plain = new HashlockBatcher();
        vm.prank(relayer);
        plain.aggregate(calls);
        vm.snapshotGasLastCall("oracle", "hashlockRevealAndFinaliseBatch");
    }

    /// forge-config: default.isolate = true
    function test_gas_non_fill_and_refund_batch() external {
        StandardOrder memory order = _order();
        _open(order);
        IMulticall3.Call[] memory calls = _nonFillBatch(order);
        vm.warp(uint256(fillDeadline) + 1);
        // The plain batcher, which records nothing, as Multicall3.
        HashlockBatcher plain = new HashlockBatcher();
        vm.prank(relayer);
        plain.aggregate(calls);
        vm.snapshotGasLastCall("oracle", "hashlockNonFillAndRefundBatch");
    }
}
