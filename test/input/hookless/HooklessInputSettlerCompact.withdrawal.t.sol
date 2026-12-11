// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { InputSettlerCompact } from "../../../src/input/compact/InputSettlerCompact.sol";
import { HooklessInputSettlerCompact } from "../../../src/input/hookless/HooklessInputSettlerCompact.sol";
import { StandardOrder } from "../../../src/input/types/StandardOrderType.sol";

import { HooklessCompactERC20 } from "../../mocks/HooklessCompactERC20.sol";
import { HooklessInputSettlerCompactTestBase } from "./HooklessInputSettlerCompact.base.t.sol";

/**
 * @notice The order owner is paid the underlying token. If the token cannot be withdrawn The Compact transfers the
 * resource lock instead, which only the order owner can accept.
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

    function _payTokenOrder() internal returns (StandardOrder memory order) {
        order = _order(_deposit(solver, address(payToken), alwaysOkAllocatorLockTag, AMOUNT), AMOUNT, _context());
    }

    /// @dev Finalises as `account` to `solverId` as the solver of the fill.
    function _finaliseAs(
        address account,
        StandardOrder memory order,
        bytes32 solverId
    ) internal {
        bytes memory signatures = _signatures(order);
        vm.prank(account);
        hookless.finalise(order, signatures, _solveParams(solverId, NOW), solverId, hex"");
    }

    function _assertStatus(
        StandardOrder memory order,
        InputSettlerCompact.OrderStatus status
    ) internal view {
        assertEq(uint8(hookless.orderStatus(hookless.orderIdentifier(order))), uint8(status));
    }

    // --- Order owner --- //

    /// @dev Nobody but the order owner can finalise an order whose token it cannot be paid. It receives the
    /// resource lock, under the allocator and reset period the sponsor chose, and leaves it through the allocator or
    /// a forced withdrawal.
    function test_recipient_cannot_receive_token() external {
        StandardOrder memory order = _payTokenOrder();
        uint256 tokenId = order.inputs[0][0];
        payToken.setBlocked(recipient, true);

        vm.expectRevert(HooklessInputSettlerCompact.WithdrawalFailed.selector);
        _finalise(order, recipientId);
        vm.expectRevert(HooklessInputSettlerCompact.WithdrawalFailed.selector);
        _finaliseAs(solver, order, recipientId);
        _assertStatus(order, InputSettlerCompact.OrderStatus.None);
        assertEq(theCompact.balanceOf(solver, tokenId), AMOUNT);

        _finaliseAs(recipient, order, recipientId);

        assertEq(payToken.balanceOf(recipient), 0);
        assertEq(payToken.balanceOf(address(theCompact)), AMOUNT);
        assertEq(theCompact.balanceOf(recipient, tokenId), AMOUNT);
        assertEq(theCompact.balanceOf(solver, tokenId), 0);
        _assertStatus(order, InputSettlerCompact.OrderStatus.Claimed);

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

    /// @dev Finalising without naming a destination is held to the same check: only the order owner can be left with
    /// the resource lock.
    function test_finalise_to_owner_recipient_cannot_receive_token() external {
        StandardOrder memory order = _payTokenOrder();
        uint256 tokenId = order.inputs[0][0];
        bytes memory signatures = _signatures(order);
        payToken.setBlocked(recipient, true);

        vm.prank(caller);
        vm.expectRevert(HooklessInputSettlerCompact.WithdrawalFailed.selector);
        hookless.finalise(order, signatures, _solveParams(NOW));
        _assertStatus(order, InputSettlerCompact.OrderStatus.None);

        vm.prank(recipient);
        hookless.finalise(order, signatures, _solveParams(NOW));
        assertEq(theCompact.balanceOf(recipient, tokenId), AMOUNT);
        assertEq(theCompact.balanceOf(solver, tokenId), 0);
        _assertStatus(order, InputSettlerCompact.OrderStatus.Claimed);
    }

    /// @dev Once the token can be paid again anyone can finalise.
    function test_recipient_can_receive_token_again() external {
        StandardOrder memory order = _payTokenOrder();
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
        StandardOrder memory order = _payTokenOrder();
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
        _assertStatus(order, InputSettlerCompact.OrderStatus.None);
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
        _assertStatus(order, InputSettlerCompact.OrderStatus.Claimed);
        vm.revertToState(snapshot);

        // With enough gas anyone finalises and the recipient is paid the token.
        _finalise(order, recipientId);
        assertEq(payToken.balanceOf(recipient), AMOUNT);
        assertEq(theCompact.balanceOf(recipient, tokenId), 0);
        _assertStatus(order, InputSettlerCompact.OrderStatus.Claimed);
    }

    /// @dev A recipient that already holds the resource lock is finalised like any other: only a change counts.
    function test_recipient_holding_the_lock_is_paid_token() external {
        StandardOrder memory order = _payTokenOrder();
        uint256 tokenId = order.inputs[0][0];
        assertEq(_deposit(recipient, address(payToken), alwaysOkAllocatorLockTag, 7), tokenId);

        _finalise(order, recipientId);

        assertEq(payToken.balanceOf(recipient), AMOUNT);
        assertEq(theCompact.balanceOf(recipient, tokenId), 7);
    }

    // --- Sponsor as order owner --- //

    /// @dev A sponsor that the oracle attests as the solver of its own order is paid from its own lock. A withdrawal
    /// lowers its balance of the lock, the fallback transfers the lock to itself and leaves the balance unchanged.
    function test_sponsor_as_solver() external {
        StandardOrder memory order = _payTokenOrder();
        uint256 tokenId = order.inputs[0][0];
        bytes32 solverId = bytes32(uint256(uint160(solver)));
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
        _assertStatus(order, InputSettlerCompact.OrderStatus.Claimed);
    }

    /// @dev Inputs that repeat the sponsor's lock are each withdrawn: the sponsor's balance falls by their sum.
    function test_sponsor_as_solver_with_repeated_lock() external {
        StandardOrder memory order =
            _order(_deposit(solver, address(payToken), alwaysOkAllocatorLockTag, AMOUNT + 3), AMOUNT, _context());
        uint256 tokenId = order.inputs[0][0];
        uint256[2][] memory inputs = new uint256[2][](2);
        inputs[0] = [tokenId, AMOUNT];
        inputs[1] = [tokenId, 2];
        order.inputs = inputs;
        bytes32 solverId = bytes32(uint256(uint160(solver)));

        _finalise(order, solverId);
        assertEq(payToken.balanceOf(solver), AMOUNT + 2);
        assertEq(theCompact.balanceOf(solver, tokenId), 1);
    }

    /// @dev Inputs that repeat the sponsor's lock and fall back to it fail the finalisation, however much of the lock
    /// the sponsor holds.
    function test_sponsor_as_solver_with_repeated_lock_cannot_receive_token() external {
        StandardOrder memory order =
            _order(_deposit(solver, address(payToken), alwaysOkAllocatorLockTag, 10), 6, _context());
        uint256 tokenId = order.inputs[0][0];
        uint256[2][] memory inputs = new uint256[2][](2);
        inputs[0] = [tokenId, 6];
        inputs[1] = [tokenId, 6];
        order.inputs = inputs;
        payToken.setBlocked(solver, true);

        vm.expectRevert(HooklessInputSettlerCompact.WithdrawalFailed.selector);
        _finalise(order, bytes32(uint256(uint160(solver))));
        assertEq(theCompact.balanceOf(solver, tokenId), 10);
    }

    // --- Signed destination --- //

    // In `finaliseWithSignature` the address that is paid is the destination the order owner signed. The check is
    // keyed to it: the caller that may be left with the resource lock is that destination, not the order owner.

    /// @dev Anyone submits the order owner's signature and the destination is paid the token.
    function test_signed_destination_is_paid_token() external {
        StandardOrder memory order = _payTokenOrder();
        uint256 tokenId = order.inputs[0][0];
        bytes memory ownerSignature = _allowOpen(order, targetId, hex"");

        _finaliseWithSignature(caller, order, targetId, ownerSignature);

        assertEq(payToken.balanceOf(target), AMOUNT);
        assertEq(payToken.balanceOf(recipient), 0);
        assertEq(theCompact.balanceOf(target, tokenId), 0);
        assertEq(theCompact.balanceOf(solver, tokenId), 0);
        _assertStatus(order, InputSettlerCompact.OrderStatus.Claimed);
    }

    /// @dev Nobody but the signed destination can finalise an order whose token it cannot be paid: not a third party,
    /// not the sponsor, and not the order owner that signed. The destination submits the signature itself and
    /// receives the resource lock.
    function test_signed_destination_cannot_receive_token() external {
        StandardOrder memory order = _payTokenOrder();
        uint256 tokenId = order.inputs[0][0];
        bytes memory ownerSignature = _allowOpen(order, targetId, hex"");
        payToken.setBlocked(target, true);

        vm.expectRevert(HooklessInputSettlerCompact.WithdrawalFailed.selector);
        _finaliseWithSignature(caller, order, targetId, ownerSignature);
        vm.expectRevert(HooklessInputSettlerCompact.WithdrawalFailed.selector);
        _finaliseWithSignature(solver, order, targetId, ownerSignature);
        vm.expectRevert(HooklessInputSettlerCompact.WithdrawalFailed.selector);
        _finaliseWithSignature(recipient, order, targetId, ownerSignature);
        _assertStatus(order, InputSettlerCompact.OrderStatus.None);
        assertEq(theCompact.balanceOf(solver, tokenId), AMOUNT);
        assertEq(theCompact.balanceOf(target, tokenId), 0);

        _finaliseWithSignature(target, order, targetId, ownerSignature);

        assertEq(payToken.balanceOf(target), 0);
        assertEq(payToken.balanceOf(address(theCompact)), AMOUNT);
        assertEq(theCompact.balanceOf(target, tokenId), AMOUNT);
        assertEq(theCompact.balanceOf(recipient, tokenId), 0);
        assertEq(theCompact.balanceOf(solver, tokenId), 0);
        _assertStatus(order, InputSettlerCompact.OrderStatus.Claimed);
    }

    /// @dev An order owner that cannot be paid the token signs for an address that can, and anyone finalises there.
    function test_signed_destination_when_owner_cannot_receive_token() external {
        StandardOrder memory order = _payTokenOrder();
        bytes memory ownerSignature = _allowOpen(order, targetId, hex"");
        payToken.setBlocked(recipient, true);

        vm.expectRevert(HooklessInputSettlerCompact.WithdrawalFailed.selector);
        _finalise(order, recipientId);

        _finaliseWithSignature(caller, order, targetId, ownerSignature);
        assertEq(payToken.balanceOf(target), AMOUNT);
        assertEq(theCompact.balanceOf(recipient, order.inputs[0][0]), 0);
        _assertStatus(order, InputSettlerCompact.OrderStatus.Claimed);
    }

    /// @dev A signed destination with a lock tag asks for the resource lock. Anyone finalises to it.
    function test_signed_destination_with_lock_tag_is_paid_the_resource_lock() external {
        StandardOrder memory order = _payTokenOrder();
        uint256 tokenId = order.inputs[0][0];
        bytes32 tagged = _withLockTag(alwaysOkAllocatorLockTag, target);
        bytes memory ownerSignature = _allowOpen(order, tagged, hex"");

        _finaliseWithSignature(caller, order, tagged, ownerSignature);

        assertEq(payToken.balanceOf(target), 0);
        assertEq(theCompact.balanceOf(target, tokenId), AMOUNT);
        assertEq(theCompact.balanceOf(solver, tokenId), 0);
        _assertStatus(order, InputSettlerCompact.OrderStatus.Claimed);
    }

    /// @dev A signed destination that already holds the resource lock is finalised like any other.
    function test_signed_destination_holding_the_lock_is_paid_token() external {
        StandardOrder memory order = _payTokenOrder();
        uint256 tokenId = order.inputs[0][0];
        assertEq(_deposit(target, address(payToken), alwaysOkAllocatorLockTag, 7), tokenId);
        bytes memory ownerSignature = _allowOpen(order, targetId, hex"");

        _finaliseWithSignature(caller, order, targetId, ownerSignature);

        assertEq(payToken.balanceOf(target), AMOUNT);
        assertEq(theCompact.balanceOf(target, tokenId), 7);
    }

    /// @dev The order owner signs the sponsor as destination: it is paid from its own lock. A withdrawal lowers its
    /// balance of the lock, the fallback leaves it unchanged and is accepted only from the sponsor.
    function test_signed_destination_is_sponsor() external {
        StandardOrder memory order = _payTokenOrder();
        uint256 tokenId = order.inputs[0][0];
        bytes32 solverId = bytes32(uint256(uint160(solver)));
        bytes memory ownerSignature = _allowOpen(order, solverId, hex"");
        uint256 snapshot = vm.snapshotState();

        _finaliseWithSignature(caller, order, solverId, ownerSignature);
        assertEq(payToken.balanceOf(solver), AMOUNT);
        assertEq(payToken.balanceOf(recipient), 0);
        assertEq(theCompact.balanceOf(solver, tokenId), 0);

        vm.revertToState(snapshot);
        payToken.setBlocked(solver, true);
        vm.expectRevert(HooklessInputSettlerCompact.WithdrawalFailed.selector);
        _finaliseWithSignature(caller, order, solverId, ownerSignature);
        vm.expectRevert(HooklessInputSettlerCompact.WithdrawalFailed.selector);
        _finaliseWithSignature(recipient, order, solverId, ownerSignature);
        _assertStatus(order, InputSettlerCompact.OrderStatus.None);

        _finaliseWithSignature(solver, order, solverId, ownerSignature);
        assertEq(payToken.balanceOf(solver), 0);
        assertEq(theCompact.balanceOf(solver, tokenId), AMOUNT);
        _assertStatus(order, InputSettlerCompact.OrderStatus.Claimed);
    }
}
