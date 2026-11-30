// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { HooklessInputSettlerCompact } from "../../../src/input/hookless/HooklessInputSettlerCompact.sol";
import { StandardOrder } from "../../../src/input/types/StandardOrderType.sol";
import { IHooklessInputSettlerCompact } from "../../../src/interfaces/IHooklessInputSettlerCompact.sol";

import { HooklessCompactERC20 } from "../../mocks/HooklessCompactERC20.sol";
import { HooklessInputSettlerCompactTestBase } from "./HooklessInputSettlerCompact.base.t.sol";

/**
 * @notice An owner without a lock tag is paid the underlying token. If the token cannot be withdrawn The Compact
 * transfers the resource lock instead, which only the owner can accept.
 * @dev The Compact attempts the ERC-20 transfer with half of the remaining gas. If the transfer fails it does not
 * revert: it transfers the resource lock (ERC-6909) to the claimant, as long as the gas that is left exceeds its
 * benchmarked stipend. The transfer fails for a claimant the token refuses, and for a caller that supplies a gas limit
 * under which the transfer runs out of gas while the rest of the claim does not.
 */
contract HooklessInputSettlerCompactWithdrawalTest is HooklessInputSettlerCompactTestBase {
    HooklessCompactERC20 payToken;

    function setUp() public override {
        super.setUp();
        payToken = new HooklessCompactERC20();

        // Set the stipend The Compact requires for the fallback, as on a live deployment.
        vm.roll(block.number + 1);
        vm.deal(address(this), 2);
        theCompact.__benchmark{ value: 2 }(keccak256("benchmark"));
    }

    function _payTokenOrder(
        bool purchasable
    ) internal returns (StandardOrder memory order) {
        order = _order(
            _deposit(solver, address(payToken), alwaysOkAllocatorLockTag, AMOUNT), AMOUNT, _context(purchasable ? 1 : 0)
        );
    }

    function _purchasePayToken(
        StandardOrder memory order,
        address account,
        bytes32 purchaser
    ) internal {
        payToken.mint(account, PAID);
        bytes memory sponsorSignature = _sign(order);
        vm.startPrank(account);
        payToken.approve(address(hookless), PAID);
        hookless.purchaseOrder(order, sponsorSignature, purchaser, 0);
        vm.stopPrank();
    }

    function _finaliseAs(
        address account,
        StandardOrder memory order,
        bytes32 destination
    ) internal {
        bytes memory signatures = _signatures(order);
        vm.prank(account);
        hookless.finalise(order, signatures, _solveParams(NOW), destination, hex"");
    }

    function _assertStatus(
        StandardOrder memory order,
        IHooklessInputSettlerCompact.OrderStatus status
    ) internal view {
        assertEq(uint8(hookless.orderStatus(hookless.orderIdentifier(order))), uint8(status));
    }

    // --- Payout recipient --- //

    /// @dev Nobody but the payout recipient can finalise an order whose token the recipient cannot be paid. The
    /// recipient receives the resource lock, under the allocator and reset period the solver chose, and leaves it
    /// through the allocator or a forced withdrawal.
    function test_recipient_cannot_receive_token() external {
        StandardOrder memory order = _payTokenOrder(false);
        uint256 tokenId = order.inputs[0][0];
        payToken.setBlocked(recipient, true);

        vm.expectRevert(HooklessInputSettlerCompact.WithdrawalFailed.selector);
        _finalise(order, recipientId);
        vm.expectRevert(HooklessInputSettlerCompact.WithdrawalFailed.selector);
        _finaliseAs(solver, order, recipientId);
        _assertStatus(order, IHooklessInputSettlerCompact.OrderStatus.None);
        assertEq(theCompact.balanceOf(solver, tokenId), AMOUNT);

        _finaliseAs(recipient, order, recipientId);

        assertEq(payToken.balanceOf(recipient), 0);
        assertEq(payToken.balanceOf(address(theCompact)), AMOUNT);
        assertEq(theCompact.balanceOf(recipient, tokenId), AMOUNT);
        assertEq(theCompact.balanceOf(solver, tokenId), 0);
        _assertStatus(order, IHooklessInputSettlerCompact.OrderStatus.Claimed);

        // The recipient withdraws to an address that can be paid once the reset period of the lock has passed.
        address other = makeAddr("other");
        vm.prank(recipient);
        uint256 withdrawableAt = theCompact.enableForcedWithdrawal(tokenId);
        vm.warp(withdrawableAt);
        vm.prank(recipient);
        theCompact.forcedWithdrawal(tokenId, other, AMOUNT);

        assertEq(payToken.balanceOf(other), AMOUNT);
        assertEq(theCompact.balanceOf(recipient, tokenId), 0);
    }

    /// @dev Once the token can be paid again anyone can finalise.
    function test_recipient_can_receive_token_again() external {
        StandardOrder memory order = _payTokenOrder(false);
        payToken.setBlocked(recipient, true);

        vm.expectRevert(HooklessInputSettlerCompact.WithdrawalFailed.selector);
        _finalise(order, recipientId);

        payToken.setBlocked(recipient, false);
        _finalise(order, recipientId);
        assertEq(payToken.balanceOf(recipient), AMOUNT);
    }

    /// @dev A caller cannot starve the withdrawal of gas to have the recipient paid the resource lock. It takes a
    /// token whose transfer is more expensive than a plain ERC-20, here by 30k gas. The order stays finalisable.
    function test_low_gas_cannot_force_resource_lock() external {
        payToken.setTransferGas(30_000);
        StandardOrder memory order = _payTokenOrder(false);
        uint256 tokenId = order.inputs[0][0];
        bytes memory signatures = _signatures(order);

        // The lowest gas limit under which The Compact falls back to the resource lock.
        uint256 starvingGas;
        for (uint256 gasLimit = 100_000; gasLimit < 400_000; gasLimit += 2000) {
            vm.prank(caller);
            try hookless.finalise{ gas: gasLimit }(order, signatures, _solveParams(NOW), recipientId, hex"") {
                break;
            } catch (bytes memory err) {
                if (bytes4(err) == HooklessInputSettlerCompact.WithdrawalFailed.selector) {
                    starvingGas = gasLimit;
                    break;
                }
            }
        }
        assertNotEq(starvingGas, 0, "no gas limit starves the withdrawal");

        // Nothing happened.
        _assertStatus(order, IHooklessInputSettlerCompact.OrderStatus.None);
        assertEq(theCompact.balanceOf(solver, tokenId), AMOUNT);
        assertEq(theCompact.balanceOf(recipient, tokenId), 0);

        // The recipient itself can finalise with as little gas and is then paid the resource lock.
        uint256 snapshot = vm.snapshotState();
        bool finalised;
        for (uint256 gasLimit = starvingGas - 20_000; gasLimit <= starvingGas && !finalised; gasLimit += 2000) {
            vm.prank(recipient);
            try hookless.finalise{ gas: gasLimit }(order, signatures, _solveParams(NOW), recipientId, hex"") {
                finalised = true;
            } catch { }
        }
        assertTrue(finalised, "the recipient cannot finalise with low gas");
        assertEq(payToken.balanceOf(recipient), 0);
        assertEq(theCompact.balanceOf(recipient, tokenId), AMOUNT);
        _assertStatus(order, IHooklessInputSettlerCompact.OrderStatus.Claimed);
        vm.revertToState(snapshot);

        // With enough gas anyone finalises and the recipient is paid the token.
        _finalise(order, recipientId);
        assertEq(payToken.balanceOf(recipient), AMOUNT);
        assertEq(theCompact.balanceOf(recipient, tokenId), 0);
        _assertStatus(order, IHooklessInputSettlerCompact.OrderStatus.Claimed);
    }

    /// @dev A recipient that already holds the resource lock is finalised like any other: only a change counts.
    function test_recipient_holding_the_lock_is_paid_token() external {
        StandardOrder memory order = _payTokenOrder(false);
        uint256 tokenId = order.inputs[0][0];
        assertEq(_deposit(recipient, address(payToken), alwaysOkAllocatorLockTag, 7), tokenId);

        _finalise(order, recipientId);

        assertEq(payToken.balanceOf(recipient), AMOUNT);
        assertEq(theCompact.balanceOf(recipient, tokenId), 7);
    }

    // --- Purchaser --- //

    /// @dev A purchaser without a lock tag asked for the token and is protected like the payout recipient.
    function test_purchaser_cannot_receive_token() external {
        StandardOrder memory order = _payTokenOrder(true);
        uint256 tokenId = order.inputs[0][0];
        _purchasePayToken(order, buyer, buyerId);
        payToken.setBlocked(buyer, true);

        vm.expectRevert(HooklessInputSettlerCompact.WithdrawalFailed.selector);
        _finalise(order, buyerId);
        // The payout recipient is no longer the owner.
        vm.expectRevert(HooklessInputSettlerCompact.WithdrawalFailed.selector);
        _finaliseAs(recipient, order, buyerId);
        _assertStatus(order, IHooklessInputSettlerCompact.OrderStatus.None);

        _finaliseAs(buyer, order, buyerId);

        assertEq(payToken.balanceOf(buyer), 0);
        assertEq(payToken.balanceOf(recipient), PAID);
        assertEq(theCompact.balanceOf(buyer, tokenId), AMOUNT);
        _assertStatus(order, IHooklessInputSettlerCompact.OrderStatus.Claimed);
    }

    /// @dev A purchaser with a lock tag asked for a resource lock. Anyone finalises, whether or not it can be paid
    /// the token.
    function test_purchaser_with_lock_tag_is_unaffected() external {
        StandardOrder memory order = _payTokenOrder(true);
        uint256 tokenId = order.inputs[0][0];
        bytes32 purchaser = _withLockTag(alwaysOkAllocatorLockTag, buyer);
        _purchasePayToken(order, buyer, purchaser);
        payToken.setBlocked(buyer, true);

        _finalise(order, purchaser);

        assertEq(theCompact.balanceOf(buyer, tokenId), AMOUNT);
        _assertStatus(order, IHooklessInputSettlerCompact.OrderStatus.Claimed);
    }

    function test_purchaser_with_other_lock_tag_is_unaffected() external {
        StandardOrder memory order = _payTokenOrder(true);
        uint256 tokenId = order.inputs[0][0];
        bytes32 purchaser = _withLockTag(signAllocatorLockTag, buyer);
        _purchasePayToken(order, buyer, purchaser);
        payToken.setBlocked(buyer, true);

        _finalise(order, purchaser);

        assertEq(theCompact.balanceOf(buyer, _withLockTag(signAllocatorLockTag, tokenId)), AMOUNT);
    }

    // --- Sponsor as owner --- //

    /// @dev A sponsor that buys its own order is paid from its own lock. A withdrawal lowers its balance of the lock,
    /// the fallback transfers the lock to itself and leaves the balance unchanged.
    function test_sponsor_as_purchaser() external {
        StandardOrder memory order = _payTokenOrder(true);
        uint256 tokenId = order.inputs[0][0];
        bytes32 solverId = bytes32(uint256(uint160(solver)));
        _purchasePayToken(order, solver, solverId);
        uint256 snapshot = vm.snapshotState();

        _finalise(order, solverId);
        assertEq(payToken.balanceOf(solver), AMOUNT);
        assertEq(theCompact.balanceOf(solver, tokenId), 0);

        vm.revertToState(snapshot);
        payToken.setBlocked(solver, true);
        vm.expectRevert(HooklessInputSettlerCompact.WithdrawalFailed.selector);
        _finalise(order, solverId);

        _finaliseAs(solver, order, solverId);
        assertEq(payToken.balanceOf(solver), 0);
        assertEq(theCompact.balanceOf(solver, tokenId), AMOUNT);
        _assertStatus(order, IHooklessInputSettlerCompact.OrderStatus.Claimed);
    }
}
