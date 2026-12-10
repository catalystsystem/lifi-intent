// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { InputSettlerBase } from "../../../src/input/InputSettlerBase.sol";
import { InputSettlerCompact } from "../../../src/input/compact/InputSettlerCompact.sol";
import { HooklessInputSettlerCompact } from "../../../src/input/hookless/HooklessInputSettlerCompact.sol";
import { MandateOutput } from "../../../src/input/types/MandateOutputType.sol";
import { StandardOrder } from "../../../src/input/types/StandardOrderType.sol";

import { RefEncodingLib } from "test/util/RefEncodingLib.sol";

import { HooklessCompactERC1271Wallet } from "../../mocks/HooklessCompactERC1271Wallet.sol";
import { HooklessCompactOracle } from "../../mocks/HooklessCompactOracle.sol";
import { HooklessFinaliseReceiver } from "../../mocks/HooklessFinaliseReceiver.sol";
import { HooklessInputSettlerCompactTestBase } from "./HooklessInputSettlerCompact.base.t.sol";

/**
 * @notice `finaliseWithSignature` is inherited from InputSettlerCompact unchanged. The order owner signs a destination
 * and a call, and anyone submits the signature.
 * @dev What The Compact does when it cannot withdraw to the signed destination is in
 * HooklessInputSettlerCompact.withdrawal.t.sol.
 */
contract HooklessInputSettlerCompactSignatureTest is HooklessInputSettlerCompactTestBase {
    function _domainSeparator(
        string memory name,
        uint256 chainId,
        address verifyingContract
    ) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes(name)),
                keccak256("1"),
                chainId,
                verifyingContract
            )
        );
    }

    function _assertInvalidSigner(
        StandardOrder memory order,
        bytes32 destinationId,
        bytes memory call,
        bytes memory ownerSignature
    ) internal {
        vm.expectRevert(InputSettlerBase.InvalidSigner.selector);
        _finaliseWithSignature(caller, order, recipientId, destinationId, call, ownerSignature);
    }

    function _assertStatus(
        StandardOrder memory order,
        InputSettlerCompact.OrderStatus status
    ) internal view {
        assertEq(uint8(hookless.orderStatus(hookless.orderIdentifier(order))), uint8(status));
    }

    /// @dev `purchaser` buys `order` from `solverId`, paying AMOUNT of `token`.
    function _purchase(
        StandardOrder memory order,
        bytes32 solverId
    ) internal {
        token.mint(purchaser, AMOUNT);
        vm.prank(purchaser);
        token.approve(address(hookless), type(uint256).max);
        vm.prank(purchaser);
        hookless.purchaseOrder(order, solverId, purchaser, type(uint256).max);
    }

    /// @dev An order that is finalised only with what `oracle` was told to attest.
    function _strictOrder() internal returns (StandardOrder memory order, HooklessCompactOracle oracle) {
        oracle = new HooklessCompactOracle();
        order = _order();
        order.inputOracle = address(oracle);
    }

    function _prove(
        HooklessCompactOracle oracle,
        StandardOrder memory order,
        bytes32 solverId
    ) internal {
        MandateOutput memory output = order.outputs[0];
        oracle.prove(
            output.chainId,
            output.oracle,
            output.settler,
            keccak256(
                RefEncodingLib.encodeFillDescriptionMemory(solverId, hookless.orderIdentifier(order), NOW, output)
            )
        );
    }

    /// @dev With a signature of the order owner anyone finalises to the destination the owner signed. The owner and
    /// the caller are paid nothing.
    function test_finalise_with_signature() external {
        StandardOrder memory order = _order();
        uint256 tokenId = order.inputs[0][0];
        bytes32 orderId = hookless.orderIdentifier(order);
        bytes memory ownerSignature = _allowOpen(order, targetId, hex"");

        vm.expectEmit(address(hookless));
        emit Finalised(orderId, recipientId, targetId);
        _finaliseWithSignature(caller, order, targetId, ownerSignature);

        assertEq(token.balanceOf(target), AMOUNT);
        assertEq(token.balanceOf(recipient), 0);
        assertEq(token.balanceOf(caller), 0);
        assertEq(token.balanceOf(address(theCompact)), 0);
        assertEq(token.balanceOf(address(hookless)), 0);
        assertEq(theCompact.balanceOf(solver, tokenId), 0);
        assertEq(theCompact.balanceOf(target, tokenId), 0);
        assertEq(theCompact.balanceOf(recipient, tokenId), 0);
        _assertStatus(order, InputSettlerCompact.OrderStatus.Claimed);
    }

    /// @dev A signed call is delivered to the destination with the order's inputs, once it has been paid. Without a
    /// call the destination is not called.
    function test_finalise_with_signature_calls_destination() external {
        HooklessFinaliseReceiver receiver = new HooklessFinaliseReceiver(address(token));
        bytes32 receiverId = bytes32(uint256(uint160(address(receiver))));
        StandardOrder memory order = _order();
        uint256 snapshot = vm.snapshotState();

        bytes memory ownerSignature = _allowOpen(order, receiverId, hex"");
        _finaliseWithSignature(caller, order, receiverId, ownerSignature);
        assertEq(token.balanceOf(address(receiver)), AMOUNT);
        assertEq(receiver.calls(), 0);

        vm.revertToState(snapshot);
        bytes memory call = hex"c0ffee";
        ownerSignature = _allowOpen(order, receiverId, call);
        _finaliseWithSignature(caller, order, recipientId, receiverId, call, ownerSignature);

        assertEq(receiver.calls(), 1);
        assertEq(receiver.caller(), address(hookless));
        assertEq(receiver.inputsHash(), keccak256(abi.encode(order.inputs)));
        assertEq(receiver.executionData(), call);
        assertEq(receiver.balanceAtCall(), AMOUNT);
        assertEq(token.balanceOf(address(receiver)), AMOUNT);
        _assertStatus(order, InputSettlerCompact.OrderStatus.Claimed);
    }

    /// @dev A destination that rejects the call undoes the whole finalisation, the claim of the lock included. The
    /// same signature finalises the order once the destination accepts the call.
    function test_finalise_with_signature_revert_destination_rejects_call() external {
        HooklessFinaliseReceiver receiver = new HooklessFinaliseReceiver(address(token));
        bytes32 receiverId = bytes32(uint256(uint160(address(receiver))));
        StandardOrder memory order = _order();
        uint256 tokenId = order.inputs[0][0];
        bytes memory call = hex"c0ffee";
        bytes memory ownerSignature = _allowOpen(order, receiverId, call);
        receiver.setReject(true);

        vm.expectRevert(HooklessFinaliseReceiver.Rejected.selector);
        _finaliseWithSignature(caller, order, recipientId, receiverId, call, ownerSignature);
        assertEq(token.balanceOf(address(receiver)), 0);
        assertEq(theCompact.balanceOf(solver, tokenId), AMOUNT);
        _assertStatus(order, InputSettlerCompact.OrderStatus.None);

        receiver.setReject(false);
        _finaliseWithSignature(caller, order, recipientId, receiverId, call, ownerSignature);
        assertEq(token.balanceOf(address(receiver)), AMOUNT);
        assertEq(receiver.calls(), 1);
    }

    /// @dev The signature has to be the order owner's, for this order, destination and call, under the domain of this
    /// settler on this chain.
    function test_finalise_with_signature_revert_invalid_signer() external {
        StandardOrder memory order = _order();
        uint256 tokenId = order.inputs[0][0];
        bytes32 orderId = hookless.orderIdentifier(order);
        StandardOrder memory otherOrder = _order(tokenId, AMOUNT, _context());
        otherOrder.nonce = 1;
        bytes32 separator = hookless.DOMAIN_SEPARATOR();
        assertEq(separator, _domainSeparator("OIFHooklessCompact", block.chainid, address(hookless)));
        (, uint256 callerKey) = makeAddrAndKey("caller");

        // Not the order owner: the caller, the sponsor, nobody.
        _assertInvalidSigner(order, targetId, hex"", _allowOpen(callerKey, separator, orderId, targetId, hex""));
        _assertInvalidSigner(order, targetId, hex"", _allowOpen(solverPrivateKey, separator, orderId, targetId, hex""));
        _assertInvalidSigner(order, targetId, hex"", hex"");

        // The order owner, for another destination, call or order.
        _assertInvalidSigner(order, targetId, hex"", _allowOpen(order, otherId, hex""));
        _assertInvalidSigner(
            order, targetId, hex"", _allowOpen(order, _withLockTag(alwaysOkAllocatorLockTag, target), hex"")
        );
        _assertInvalidSigner(order, targetId, hex"", _allowOpen(order, targetId, hex"01"));
        _assertInvalidSigner(order, targetId, hex"01", _allowOpen(order, targetId, hex""));
        _assertInvalidSigner(order, targetId, hex"", _allowOpen(otherOrder, targetId, hex""));

        // The order owner, under another domain: the standard settler, the name of the hookless escrow settler,
        // another deployment of this settler, another chain.
        bytes32[4] memory separators = [
            InputSettlerBase(inputSettlerCompact).DOMAIN_SEPARATOR(),
            _domainSeparator("OIFHooklessEscrow", block.chainid, address(hookless)),
            new HooklessInputSettlerCompact(address(theCompact), feeOwner).DOMAIN_SEPARATOR(),
            _domainSeparator("OIFHooklessCompact", block.chainid + 1, address(hookless))
        ];
        for (uint256 i; i < separators.length; ++i) {
            assertNotEq(separators[i], separator);
            _assertInvalidSigner(
                order, targetId, hex"", _allowOpen(recipientKey, separators[i], orderId, targetId, hex"")
            );
        }

        assertEq(theCompact.balanceOf(solver, tokenId), AMOUNT);
        _assertStatus(order, InputSettlerCompact.OrderStatus.None);

        _finaliseWithSignature(caller, order, targetId, _allowOpen(order, targetId, hex""));
        assertEq(token.balanceOf(target), AMOUNT);
    }

    function test_finalise_with_signature_revert_no_destination() external {
        StandardOrder memory order = _order();
        bytes32 noAddress = _withLockTag(alwaysOkAllocatorLockTag, address(0));
        bytes memory ownerSignature = _allowOpen(order, bytes32(0), hex"");

        vm.expectRevert(InputSettlerBase.NoDestination.selector);
        _finaliseWithSignature(caller, order, bytes32(0), ownerSignature);

        ownerSignature = _allowOpen(order, noAddress, hex"");
        vm.expectRevert(InputSettlerBase.NoDestination.selector);
        _finaliseWithSignature(caller, order, noAddress, ownerSignature);
    }

    /// @dev The signature is checked against the solver the caller names, and that solver against the oracle. A caller
    /// that names itself and signs for itself is not attested.
    function test_finalise_with_signature_revert_signer_not_attested() external {
        (StandardOrder memory order, HooklessCompactOracle oracle) = _strictOrder();
        _prove(oracle, order, recipientId);
        (, uint256 otherKey) = makeAddrAndKey("other");
        bytes memory ownerSignature =
            _allowOpen(otherKey, hookless.DOMAIN_SEPARATOR(), hookless.orderIdentifier(order), otherId, hex"");

        vm.expectRevert(HooklessCompactOracle.NotProven.selector);
        _finaliseWithSignature(other, order, otherId, otherId, hex"", ownerSignature);

        assertEq(theCompact.balanceOf(solver, order.inputs[0][0]), AMOUNT);
        _assertStatus(order, InputSettlerCompact.OrderStatus.None);
    }

    /// @dev A signature does not replace the proof of the fill. Submitted too early it reverts and is not used up.
    function test_finalise_with_signature_revert_not_proven_then_proven() external {
        (StandardOrder memory order, HooklessCompactOracle oracle) = _strictOrder();
        bytes memory ownerSignature = _allowOpen(order, targetId, hex"");

        vm.expectRevert(HooklessCompactOracle.NotProven.selector);
        _finaliseWithSignature(caller, order, targetId, ownerSignature);
        _assertStatus(order, InputSettlerCompact.OrderStatus.None);

        _prove(oracle, order, recipientId);
        _finaliseWithSignature(caller, order, targetId, ownerSignature);
        assertEq(token.balanceOf(target), AMOUNT);
    }

    /// @dev A signature lifts none of the checks on the order: that its fill was in time, that The Compact accepts the
    /// claim and that this is its chain.
    function test_finalise_with_signature_revert_order_checks() external {
        StandardOrder memory order = _order();
        uint256 tokenId = order.inputs[0][0];
        bytes memory ownerSignature = _allowOpen(order, targetId, hex"");

        bytes memory signatures = _signatures(order);
        vm.expectRevert(
            abi.encodeWithSelector(InputSettlerBase.FilledTooLate.selector, FILL_DEADLINE, FILL_DEADLINE + 1)
        );
        hookless.finaliseWithSignature(
            order, signatures, _solveParams(FILL_DEADLINE + 1), targetId, hex"", ownerSignature
        );

        // The sponsor's authorisation of the claim is still needed.
        (, uint256 strangerKey) = makeAddrAndKey("stranger");
        signatures = abi.encode(_sign(order, strangerKey, address(hookless)), hex"");
        vm.expectRevert(abi.encodeWithSignature("InvalidSignature()"));
        hookless.finaliseWithSignature(order, signatures, _solveParams(NOW), targetId, hex"", ownerSignature);

        StandardOrder memory elsewhere = _order(tokenId, AMOUNT, _context());
        elsewhere.originChainId = block.chainid + 1;
        ownerSignature = _allowOpen(elsewhere, targetId, hex"");
        vm.expectRevert(abi.encodeWithSelector(InputSettlerBase.WrongChain.selector, block.chainid + 1, block.chainid));
        _finaliseWithSignature(caller, elsewhere, targetId, ownerSignature);

        assertEq(theCompact.balanceOf(solver, tokenId), AMOUNT);
        _assertStatus(order, InputSettlerCompact.OrderStatus.None);
    }

    /// @dev A purchase makes the purchaser the order owner. The solver's signature stops working and the purchaser's
    /// is the one that counts.
    function test_finalise_with_signature_purchased() external {
        StandardOrder memory order = _order();
        bytes32 orderId = hookless.orderIdentifier(order);
        bytes memory solverSignature = _allowOpen(order, targetId, hex"");
        _purchase(order, recipientId);

        _assertInvalidSigner(order, targetId, hex"", solverSignature);
        _assertStatus(order, InputSettlerCompact.OrderStatus.None);

        bytes memory purchaserSignature =
            _allowOpen(purchaserPrivateKey, hookless.DOMAIN_SEPARATOR(), orderId, targetId, hex"");
        vm.expectEmit(address(hookless));
        emit Finalised(orderId, recipientId, targetId);
        _finaliseWithSignature(caller, order, targetId, purchaserSignature);

        assertEq(token.balanceOf(target), AMOUNT);
        assertEq(token.balanceOf(purchaser), 0);
        // What the purchaser paid it.
        assertEq(token.balanceOf(recipient), AMOUNT);
        assertEq(theCompact.balanceOf(solver, order.inputs[0][0]), 0);
    }

    /// @dev A purchase from a solver the fill is not credited to leaves the order owner as it was.
    function test_finalise_with_signature_purchased_from_another_solver() external {
        StandardOrder memory order = _order();
        bytes memory ownerSignature = _allowOpen(order, targetId, hex"");
        _purchase(order, otherId);
        assertEq(token.balanceOf(other), AMOUNT);

        _finaliseWithSignature(caller, order, targetId, ownerSignature);
        assertEq(token.balanceOf(target), AMOUNT);
        assertEq(token.balanceOf(purchaser), 0);
    }

    /// @dev An order is finalised once, whichever way.
    function test_finalise_with_signature_revert_twice() external {
        StandardOrder memory order = _order();
        bytes memory signatures = _signatures(order);
        bytes memory ownerSignature = _allowOpen(order, targetId, hex"");

        _finaliseWithSignature(caller, order, targetId, ownerSignature);

        vm.expectRevert(InputSettlerCompact.AlreadyClaimed.selector);
        _finaliseWithSignature(caller, order, targetId, ownerSignature);
        vm.expectRevert(InputSettlerCompact.AlreadyClaimed.selector);
        _finalise(order, recipientId);
        vm.expectRevert(InputSettlerCompact.AlreadyClaimed.selector);
        hookless.finalise(order, signatures, _solveParams(NOW));

        assertEq(token.balanceOf(target), AMOUNT);
        assertEq(token.balanceOf(recipient), 0);
    }

    /// @dev Anyone can finalise to the order owner before its signature is submitted. The signature is then void.
    function test_finalise_then_with_signature_reverts() external {
        StandardOrder memory order = _order();
        bytes memory ownerSignature = _allowOpen(order, targetId, hex"");

        _finalise(order, recipientId);

        vm.expectRevert(InputSettlerCompact.AlreadyClaimed.selector);
        _finaliseWithSignature(caller, order, targetId, ownerSignature);

        assertEq(token.balanceOf(recipient), AMOUNT);
        assertEq(token.balanceOf(target), 0);
    }

    /// @dev An order owner that is a contract signs through ERC-1271.
    function test_finalise_with_signature_erc1271_owner() external {
        (address signer, uint256 signerKey) = makeAddrAndKey("signer");
        (, uint256 callerKey) = makeAddrAndKey("caller");
        bytes32 walletId = bytes32(uint256(uint160(address(new HooklessCompactERC1271Wallet(signer)))));
        (StandardOrder memory order, HooklessCompactOracle oracle) = _strictOrder();
        _prove(oracle, order, walletId);
        bytes32 orderId = hookless.orderIdentifier(order);
        bytes32 separator = hookless.DOMAIN_SEPARATOR();

        bytes memory ownerSignature = _allowOpen(callerKey, separator, orderId, targetId, hex"");
        vm.expectRevert(InputSettlerBase.InvalidSigner.selector);
        _finaliseWithSignature(caller, order, walletId, targetId, hex"", ownerSignature);

        ownerSignature = _allowOpen(signerKey, separator, orderId, targetId, hex"");
        _finaliseWithSignature(caller, order, walletId, targetId, hex"", ownerSignature);
        assertEq(token.balanceOf(target), AMOUNT);
    }

    /// @dev A lock of the native token is withdrawn to the signed destination as native value.
    function test_finalise_with_signature_native_lock() external {
        vm.deal(solver, AMOUNT);
        vm.prank(solver);
        uint256 tokenId = theCompact.depositNative{ value: AMOUNT }(alwaysOkAllocatorLockTag, solver);
        StandardOrder memory order = _order(tokenId, AMOUNT, _context());
        bytes memory ownerSignature = _allowOpen(order, targetId, hex"");

        _finaliseWithSignature(caller, order, targetId, ownerSignature);
        assertEq(target.balance, AMOUNT);
        assertEq(recipient.balance, 0);
        assertEq(theCompact.balanceOf(solver, tokenId), 0);
    }

    /// @dev A signature does not outlast the order: The Compact accepts a claim while block.timestamp < expires.
    function test_finalise_with_signature_expiry_boundary() external {
        StandardOrder memory order = _order();
        bytes memory ownerSignature = _allowOpen(order, targetId, hex"");
        uint256 beforeExpiry = vm.snapshotState();

        vm.warp(EXPIRES);
        vm.expectRevert(abi.encodeWithSignature("Expired(uint256)", EXPIRES));
        _finaliseWithSignature(caller, order, targetId, ownerSignature);
        assertEq(theCompact.balanceOf(solver, order.inputs[0][0]), AMOUNT);

        vm.revertToState(beforeExpiry);
        vm.warp(EXPIRES - 1);
        _finaliseWithSignature(caller, order, targetId, ownerSignature);
        assertEq(token.balanceOf(target), AMOUNT);
    }
}
