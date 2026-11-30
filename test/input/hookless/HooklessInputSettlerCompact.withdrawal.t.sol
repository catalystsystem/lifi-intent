// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { HooklessInputSettlerCompact } from "../../../src/input/hookless/HooklessInputSettlerCompact.sol";
import { StandardOrder } from "../../../src/input/types/StandardOrderType.sol";
import { IHooklessInputSettlerCompact } from "../../../src/interfaces/IHooklessInputSettlerCompact.sol";

import { HooklessCompactERC20 } from "../../mocks/HooklessCompactERC20.sol";
import { HooklessInputSettlerCompactTestBase } from "./HooklessInputSettlerCompact.base.t.sol";

/**
 * @notice Documents what The Compact does when the token of a claim cannot be withdrawn to the claimant. The settler
 * has no code for it.
 * @dev The Compact attempts the ERC-20 transfer with half of the remaining gas. If the transfer fails it does not
 * revert: it transfers the resource lock (ERC-6909) to the claimant instead, as long as the gas that is left exceeds
 * its benchmarked stipend. The order is claimed either way.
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
        order = _order(_deposit(solver, address(payToken), alwaysOkAllocatorLockTag, AMOUNT), AMOUNT, _context(0));
    }

    /// @dev A payout recipient the token refuses to pay receives the resource lock, under the allocator and reset
    /// period the solver chose. It leaves the lock through the allocator or a forced withdrawal.
    function test_finalise_recipient_cannot_receive_token() external {
        StandardOrder memory order = _payTokenOrder();
        uint256 tokenId = order.inputs[0][0];
        payToken.setBlocked(recipient, true);

        _finalise(order, recipientId);

        assertEq(payToken.balanceOf(recipient), 0);
        assertEq(payToken.balanceOf(address(theCompact)), AMOUNT);
        assertEq(theCompact.balanceOf(recipient, tokenId), AMOUNT);
        assertEq(theCompact.balanceOf(solver, tokenId), 0);
        assertEq(
            uint8(hookless.orderStatus(hookless.orderIdentifier(order))),
            uint8(IHooklessInputSettlerCompact.OrderStatus.Claimed)
        );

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

    /// @dev The same fallback is reached by anyone who finalises with a gas limit under which the transfer runs out
    /// of gas while the rest of the claim does not. It takes a token whose transfer is more expensive than a plain
    /// ERC-20, here by 30k gas. The recipient is paid the resource lock instead of the token and the order cannot be
    /// finalised again.
    function test_finalise_low_gas_pays_resource_lock() external {
        payToken.setTransferGas(30_000);
        StandardOrder memory order = _payTokenOrder();
        uint256 tokenId = order.inputs[0][0];
        bytes memory signatures = _signatures(order);

        uint256 starvingGas;
        for (uint256 gasLimit = 100_000; gasLimit < 400_000; gasLimit += 2000) {
            uint256 snapshot = vm.snapshotState();
            vm.prank(caller);
            try hookless.finalise{ gas: gasLimit }(order, signatures, _solveParams(NOW), recipientId, hex"") {
                if (theCompact.balanceOf(recipient, tokenId) == AMOUNT) starvingGas = gasLimit;
            } catch { }
            vm.revertToState(snapshot);
            if (starvingGas != 0) break;
        }
        assertNotEq(starvingGas, 0, "no gas limit starves the withdrawal");

        vm.prank(caller);
        hookless.finalise{ gas: starvingGas }(order, signatures, _solveParams(NOW), recipientId, hex"");

        assertEq(payToken.balanceOf(recipient), 0);
        assertEq(theCompact.balanceOf(recipient, tokenId), AMOUNT);
        assertEq(theCompact.balanceOf(solver, tokenId), 0);

        vm.expectRevert(HooklessInputSettlerCompact.AlreadyClaimed.selector);
        _finalise(order, recipientId);
    }

    /// @dev With enough gas the same order pays the token.
    function test_finalise_expensive_token() external {
        payToken.setTransferGas(30_000);
        StandardOrder memory order = _payTokenOrder();

        _finalise(order, recipientId);

        assertEq(payToken.balanceOf(recipient), AMOUNT);
        assertEq(theCompact.balanceOf(recipient, order.inputs[0][0]), 0);
    }

    /// @dev A purchaser that asked for the token and cannot receive it is paid the resource lock as well.
    function test_finalise_purchaser_cannot_receive_token() external {
        StandardOrder memory order =
            _order(_deposit(solver, address(payToken), alwaysOkAllocatorLockTag, AMOUNT), AMOUNT, _context(1));
        payToken.mint(buyer, PAID);
        bytes memory sponsorSignature = _sign(order);
        vm.startPrank(buyer);
        payToken.approve(address(hookless), PAID);
        hookless.purchaseOrder(order, sponsorSignature, buyerId, 0);
        vm.stopPrank();
        payToken.setBlocked(buyer, true);

        _finalise(order, buyerId);

        assertEq(payToken.balanceOf(buyer), 0);
        assertEq(payToken.balanceOf(recipient), PAID);
        assertEq(theCompact.balanceOf(buyer, order.inputs[0][0]), AMOUNT);
    }
}
