// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { InputSettlerBase } from "../../src/input/InputSettlerBase.sol";
import { HooklessInputSettlerCompact } from "../../src/input/hookless/HooklessInputSettlerCompact.sol";
import { StandardOrder } from "../../src/input/types/StandardOrderType.sol";
import { IHooklessInputSettlerCompact } from "../../src/interfaces/IHooklessInputSettlerCompact.sol";

import { InputSettlerCompactTestBase } from "../input/compact/InputSettlerCompact.base.t.sol";
import { MockERC20 } from "../mocks/MockERC20.sol";
import { BitcoinPayoutScenarios, Payment } from "./BitcoinPayout.base.t.sol";

/**
 * @dev Payout orders on the Compact settler, settled by the real Bitcoin oracle and light client. The scenarios are in
 * BitcoinPayoutScenarios; every order there is a deposit of the solver in the vendored Compact and a signature of the
 * solver as its sponsor. The resource lock has an allocator that authorises every claim and resets after 1 second.
 */
contract BitcoinPayoutCompactTest is InputSettlerCompactTestBase, BitcoinPayoutScenarios {
    HooklessInputSettlerCompact hookless;
    uint256 lockId;

    function setUp() public override {
        super.setUp();
        _deployBitcoin();

        hookless = new HooklessInputSettlerCompact(address(theCompact), feeAdmin, FEE);
        lockId = uint256(bytes32(alwaysOkAllocatorLockTag)) | uint256(uint160(address(token)));

        vm.prank(buyer);
        token.approve(address(hookless), type(uint256).max);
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

    function _purchase(
        StandardOrder memory order,
        bytes32 purchaser
    ) internal override {
        bytes memory sponsorSignature = _sign(order);
        vm.prank(buyer);
        hookless.purchaseOrder(order, sponsorSignature, purchaser, FEE);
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

    function _notOwnerError(
        bytes32 orderOwner,
        bytes32 destination
    ) internal pure override returns (bytes memory) {
        return abi.encodeWithSelector(
            HooklessInputSettlerCompact.DestinationNotOrderOwner.selector, orderOwner, destination
        );
    }

    function _finalisedError() internal pure override returns (bytes memory) {
        return abi.encodeWithSelector(HooklessInputSettlerCompact.AlreadyClaimed.selector);
    }

    // --- Expiry --- //

    /// @dev The Compact accepts a claim while block.timestamp < expires. An order that was paid and proven in time
    /// cannot be finalised from `expires` on: the lock stays with the solver.
    function test_proven_order_cannot_be_finalised_at_expiry() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order(0);
        bytes32 orderId = _orderId(order);
        _lock(order);
        _mine(payment);
        _prove(orderId, order.outputs[0], payment);
        uint256 proven = vm.snapshotState();

        vm.warp(EXPIRES);
        vm.expectRevert(abi.encodeWithSignature("Expired(uint256)", EXPIRES));
        _finalise(order, _id(payoutRecipient), payment.blockTime, _id(payoutRecipient));
        assertEq(uint8(hookless.orderStatus(orderId)), uint8(IHooklessInputSettlerCompact.OrderStatus.None));
        assertEq(_locked(), AMOUNT);

        // The user has paid on Bitcoin, the payment is proven and the solver takes its input back.
        _reclaim(order);
        assertEq(token.balanceOf(solver), AMOUNT);
        assertEq(token.balanceOf(payoutRecipient), 0);

        vm.revertToState(proven);
        vm.warp(EXPIRES - 1);
        _finalise(order, _id(payoutRecipient), payment.blockTime, _id(payoutRecipient));
        assertEq(token.balanceOf(payoutRecipient), AMOUNT);
        assertEq(uint8(hookless.orderStatus(orderId)), uint8(IHooklessInputSettlerCompact.OrderStatus.Claimed));
    }

    /// @dev A purchase of an order that can no longer be claimed is refused: the purchaser could never be paid.
    function test_revert_purchase_at_expiry() external {
        StandardOrder memory order = _order(PURCHASABLE);
        _lock(order);
        token.mint(buyer, PAID);

        vm.warp(EXPIRES);
        vm.expectRevert(InputSettlerBase.TimestampPassed.selector);
        _purchase(order, _id(newOwner));
        assertEq(token.balanceOf(buyer), PAID);
    }
}
