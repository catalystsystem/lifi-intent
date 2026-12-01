// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Math } from "openzeppelin/utils/math/Math.sol";

import { InputSettlerBase } from "../../../src/input/InputSettlerBase.sol";
import { HooklessInputSettlerCompact } from "../../../src/input/hookless/HooklessInputSettlerCompact.sol";
import { UnsignedPurchase } from "../../../src/input/hookless/UnsignedPurchase.sol";
import { MandateOutput } from "../../../src/input/types/MandateOutputType.sol";
import { StandardOrder } from "../../../src/input/types/StandardOrderType.sol";
import { IHooklessInputSettlerCompact } from "../../../src/interfaces/IHooklessInputSettlerCompact.sol";
import { PayoutContextLib } from "../../../src/libs/PayoutContextLib.sol";

import { RefEncodingLib } from "test/util/RefEncodingLib.sol";

import { HooklessCompactERC1271Wallet } from "../../mocks/HooklessCompactERC1271Wallet.sol";
import { HooklessCompactERC20 } from "../../mocks/HooklessCompactERC20.sol";
import { HooklessCompactEmissary } from "../../mocks/HooklessCompactEmissary.sol";
import { HooklessCompactOracle } from "../../mocks/HooklessCompactOracle.sol";
import { HooklessCompactReentrantAllocator } from "../../mocks/HooklessCompactReentrantAllocator.sol";
import { HooklessInputSettlerCompactTestBase } from "./HooklessInputSettlerCompact.base.t.sol";

/// @dev `finalise` without a call. It shares its name with the overload that takes one, so it needs an interface that
/// declares only it to be named.
interface IFinalise {
    function finalise(
        StandardOrder calldata order,
        bytes calldata signatures,
        InputSettlerBase.SolveParams[] calldata solveParams,
        bytes32 destination
    ) external;
}

contract HooklessInputSettlerCompactTest is HooklessInputSettlerCompactTestBase {
    function test_constructor() external view {
        assertEq(address(hookless.COMPACT()), address(theCompact));
        assertEq(hookless.owner(), admin);
        assertEq(hookless.purchaseFee(), FEE);

        (, string memory name, string memory version,, address verifyingContract,,) = hookless.eip712Domain();
        assertEq(name, "OIFHooklessCompact");
        assertEq(version, "1");
        assertEq(verifyingContract, address(hookless));
    }

    function test_constructor_revert_fee_above_max() external {
        vm.expectRevert(UnsignedPurchase.PurchaseFeeTooHigh.selector);
        new HooklessInputSettlerCompact(address(theCompact), admin, 0.05e18 + 1);
    }

    // --- Finalise --- //

    /// @dev Anyone finalises a proven order. The payout recipient is paid the underlying token.
    function test_finalise() external {
        StandardOrder memory order = _order(false);
        uint256 tokenId = order.inputs[0][0];
        bytes32 orderId = hookless.orderIdentifier(order);
        assertEq(theCompact.balanceOf(solver, tokenId), AMOUNT);
        assertEq(uint8(hookless.orderStatus(orderId)), uint8(IHooklessInputSettlerCompact.OrderStatus.None));

        vm.expectEmit(address(hookless));
        emit Finalised(orderId, recipientId, recipientId);
        _finalise(order, recipientId);

        assertEq(token.balanceOf(recipient), AMOUNT);
        assertEq(token.balanceOf(address(theCompact)), 0);
        assertEq(token.balanceOf(address(hookless)), 0);
        assertEq(theCompact.balanceOf(solver, tokenId), 0);
        assertEq(theCompact.balanceOf(recipient, tokenId), 0);
        assertEq(uint8(hookless.orderStatus(orderId)), uint8(IHooklessInputSettlerCompact.OrderStatus.Claimed));
    }

    function test_finalise_amounts(
        uint128 amount
    ) external {
        vm.assume(amount != 0);
        StandardOrder memory order = _order(_deposit(amount), amount, _context(0));

        _finalise(order, recipientId);

        assertEq(token.balanceOf(recipient), amount);
        assertEq(theCompact.balanceOf(solver, order.inputs[0][0]), 0);
    }

    /// @dev A purchasable order that nobody bought is paid to the payout recipient.
    function test_finalise_purchasable_not_purchased() external {
        StandardOrder memory order = _order(true);

        _finalise(order, recipientId);

        assertEq(token.balanceOf(recipient), AMOUNT);
    }

    function test_finalise_bonded_context() external {
        bytes memory context =
            PayoutContextLib.encode(recipientId, 5e18, 1, bytes32(uint256(uint160(makeAddr("beneficiary")))), NOW);
        StandardOrder memory order = _order(_deposit(AMOUNT), AMOUNT, context);

        _finalise(order, recipientId);

        assertEq(token.balanceOf(recipient), AMOUNT);
    }

    /// @dev The settler asks the order's input oracle for the fill of the single output, as the standard settlers do.
    function test_finalise_validates_fill() external {
        HooklessCompactOracle oracle = new HooklessCompactOracle();
        StandardOrder memory order = _order(false);
        order.inputOracle = address(oracle);
        bytes32 orderId = hookless.orderIdentifier(order);
        MandateOutput memory output = order.outputs[0];

        vm.expectRevert(HooklessCompactOracle.NotProven.selector);
        _finalise(order, recipientId);

        oracle.prove(
            output.chainId,
            output.oracle,
            output.settler,
            keccak256(RefEncodingLib.encodeFillDescriptionMemory(recipientId, orderId, NOW, output))
        );

        // The attestation is for one solver and one timestamp.
        bytes memory signatures = _signatures(order);
        InputSettlerBase.SolveParams[] memory solveParams = _solveParams(NOW + 1);
        vm.expectRevert(HooklessCompactOracle.NotProven.selector);
        hookless.finalise(order, signatures, solveParams, recipientId);

        solveParams = _solveParams(NOW);
        solveParams[0].solver = buyerId;
        vm.expectRevert(HooklessCompactOracle.NotProven.selector);
        hookless.finalise(order, signatures, solveParams, recipientId);

        _finalise(order, recipientId);
        assertEq(token.balanceOf(recipient), AMOUNT);
    }

    function test_finalise_revert_wrong_destination(
        bytes32 destination
    ) external {
        vm.assume(destination != recipientId);
        StandardOrder memory order = _order(false);
        bytes memory signatures = _signatures(order);

        vm.expectRevert(
            abi.encodeWithSelector(
                HooklessInputSettlerCompact.DestinationNotOrderOwner.selector, recipientId, destination
            )
        );
        hookless.finalise(order, signatures, _solveParams(NOW), destination);
    }

    /// @dev Without a purchase a lock tag cannot be added to the payout recipient: it is always paid the token.
    function test_finalise_revert_destination_with_lock_tag() external {
        StandardOrder memory order = _order(false);
        bytes memory signatures = _signatures(order);

        vm.expectRevert(
            abi.encodeWithSelector(
                HooklessInputSettlerCompact.DestinationNotOrderOwner.selector,
                recipientId,
                _withLockTag(alwaysOkAllocatorLockTag, recipient)
            )
        );
        hookless.finalise(order, signatures, _solveParams(NOW), _withLockTag(alwaysOkAllocatorLockTag, recipient));
    }

    /// @dev The overload with the standard settler's signature finalises like the one without a call.
    function test_finalise_with_empty_call() external {
        StandardOrder memory order = _order(false);
        bytes memory signatures = _signatures(order);

        vm.expectEmit(address(hookless));
        emit Finalised(hookless.orderIdentifier(order), recipientId, recipientId);
        vm.prank(caller);
        hookless.finalise(order, signatures, _solveParams(NOW), recipientId, hex"");

        assertEq(token.balanceOf(recipient), AMOUNT);
    }

    function test_finalise_revert_call(
        bytes calldata call
    ) external {
        vm.assume(call.length != 0);
        StandardOrder memory order = _order(false);
        bytes memory signatures = _signatures(order);

        vm.expectRevert(HooklessInputSettlerCompact.CallNotSupported.selector);
        hookless.finalise(order, signatures, _solveParams(NOW), recipientId, call);
        assertEq(token.balanceOf(recipient), 0);
    }

    function test_finalise_revert_filled_too_late(
        uint32 filledAt
    ) external {
        filledAt = uint32(bound(filledAt, FILL_DEADLINE + 1, type(uint32).max));
        StandardOrder memory order = _order(false);
        bytes memory signatures = _signatures(order);

        vm.expectRevert(abi.encodeWithSelector(InputSettlerBase.FilledTooLate.selector, FILL_DEADLINE, filledAt));
        hookless.finalise(order, signatures, _solveParams(filledAt), recipientId);

        // A fill at the deadline is in time.
        hookless.finalise(order, signatures, _solveParams(FILL_DEADLINE), recipientId);
    }

    function test_finalise_revert_solve_params_length() external {
        StandardOrder memory order = _order(false);
        bytes memory signatures = _signatures(order);

        vm.expectRevert(InputSettlerBase.InvalidTimestampLength.selector);
        hookless.finalise(order, signatures, new InputSettlerBase.SolveParams[](0), recipientId);

        vm.expectRevert(InputSettlerBase.InvalidTimestampLength.selector);
        hookless.finalise(order, signatures, new InputSettlerBase.SolveParams[](2), recipientId);
    }

    function test_finalise_revert_twice() external {
        StandardOrder memory order = _order(false);
        _finalise(order, recipientId);

        vm.expectRevert(HooklessInputSettlerCompact.AlreadyClaimed.selector);
        _finalise(order, recipientId);
    }

    function test_finalise_revert_wrong_chain(
        uint256 originChainId
    ) external {
        vm.assume(originChainId != block.chainid);
        StandardOrder memory order = _order(false);
        order.originChainId = originChainId;

        vm.expectRevert(abi.encodeWithSelector(InputSettlerBase.WrongChain.selector, originChainId, block.chainid));
        _finalise(order, recipientId);
    }

    function test_finalise_revert_bad_sponsor_signature() external {
        StandardOrder memory order = _order(false);
        (, uint256 strangerKey) = makeAddrAndKey("stranger");
        bytes memory signatures = abi.encode(_sign(order, strangerKey, address(hookless)), hex"");

        vm.expectRevert(abi.encodeWithSignature("InvalidSignature()"));
        hookless.finalise(order, signatures, _solveParams(NOW), recipientId);
    }

    /// @dev A compact signed for the standard settler cannot be claimed through the hookless settler.
    function test_finalise_revert_signature_for_other_arbiter() external {
        StandardOrder memory order = _order(false);
        bytes memory signatures = abi.encode(_sign(order, solverPrivateKey, inputSettlerCompact), hex"");

        vm.expectRevert(abi.encodeWithSignature("InvalidSignature()"));
        hookless.finalise(order, signatures, _solveParams(NOW), recipientId);
    }

    function test_finalise_revert_lock_underfunded() external {
        StandardOrder memory order = _order(_deposit(AMOUNT - 1), AMOUNT, _context(0));

        vm.expectRevert(abi.encodeWithSignature("InsufficientBalance()"));
        _finalise(order, recipientId);
    }

    /// @dev allocatorData is forwarded to the allocator of the lock.
    function test_finalise_allocator_signature() external {
        StandardOrder memory order = _order(_deposit(solver, address(token), signAllocatorLockTag, AMOUNT), AMOUNT, "");
        order.outputs[0].context = _context(0);
        bytes memory sponsorSignature = _sign(order);

        bytes32 digest = keccak256(abi.encodePacked(hex"1901", DOMAIN_SEPARATOR, _claimHash(order, address(hookless))));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(allocatorPrivateKey, digest);
        bytes memory allocatorData = abi.encodePacked(r, s, v);

        vm.expectRevert("Invalid Sig");
        hookless.finalise(order, abi.encode(sponsorSignature, hex""), _solveParams(NOW), recipientId);

        hookless.finalise(order, abi.encode(sponsorSignature, allocatorData), _solveParams(NOW), recipientId);
        assertEq(token.balanceOf(recipient), AMOUNT);
    }

    /// @dev The Compact accepts a claim while block.timestamp < expires.
    function test_finalise_expiry_boundary() external {
        StandardOrder memory order = _order(false);
        bytes memory signatures = _signatures(order);
        uint256 beforeExpiry = vm.snapshotState();

        vm.warp(EXPIRES);
        vm.expectRevert(abi.encodeWithSignature("Expired(uint256)", EXPIRES));
        hookless.finalise(order, signatures, _solveParams(NOW), recipientId);
        assertEq(theCompact.balanceOf(solver, order.inputs[0][0]), AMOUNT);

        vm.revertToState(beforeExpiry);
        vm.warp(EXPIRES - 1);
        hookless.finalise(order, signatures, _solveParams(NOW), recipientId);
        assertEq(token.balanceOf(recipient), AMOUNT);
    }

    // --- Order shape --- //

    function _expectShapeRevert(
        StandardOrder memory order,
        bytes memory err
    ) internal {
        vm.expectRevert(err);
        hookless.finalise(order, abi.encode(hex"", hex""), _solveParams(NOW), recipientId);

        vm.expectRevert(err);
        hookless.purchaseOrder(order, hex"", buyerId, 0);
    }

    function test_revert_not_single_input() external {
        StandardOrder memory order = _order(true);
        uint256[2] memory input = order.inputs[0];

        order.inputs = new uint256[2][](0);
        _expectShapeRevert(order, abi.encodeWithSelector(HooklessInputSettlerCompact.NotSingleInput.selector, 0));

        order.inputs = new uint256[2][](2);
        order.inputs[0] = input;
        order.inputs[1] = input;
        _expectShapeRevert(order, abi.encodeWithSelector(HooklessInputSettlerCompact.NotSingleInput.selector, 2));
    }

    function test_revert_callback_data(
        bytes calldata callbackData
    ) external {
        vm.assume(callbackData.length != 0);
        StandardOrder memory order = _order(true);
        order.outputs[0].callbackData = callbackData;
        _expectShapeRevert(order, abi.encodeWithSelector(HooklessInputSettlerCompact.CallbackNotSupported.selector));
    }

    function test_revert_not_single_output() external {
        StandardOrder memory order = _order(true);
        MandateOutput memory output = order.outputs[0];

        order.outputs = new MandateOutput[](0);
        _expectShapeRevert(order, abi.encodeWithSelector(HooklessInputSettlerCompact.NotSingleOutput.selector, 0));

        order.outputs = new MandateOutput[](2);
        order.outputs[0] = output;
        order.outputs[1] = output;
        _expectShapeRevert(order, abi.encodeWithSelector(HooklessInputSettlerCompact.NotSingleOutput.selector, 2));
    }

    function test_revert_native_token(
        bytes12 lockTag
    ) external {
        StandardOrder memory order = _order(uint256(bytes32(lockTag)), AMOUNT, _context(1));
        _expectShapeRevert(order, abi.encodeWithSelector(HooklessInputSettlerCompact.NativeTokenNotSupported.selector));
    }

    function test_revert_user_is_settler() external {
        StandardOrder memory order = _order(true);
        order.user = address(hookless);
        _expectShapeRevert(order, abi.encodeWithSelector(HooklessInputSettlerCompact.UserCannotBeSettler.selector));
    }

    function test_revert_malformed_context() external {
        StandardOrder memory order = _order(true);
        bytes32 dirty = bytes32(uint256(uint160(recipient)) | (1 << 160));
        bytes32 beneficiary = bytes32(uint256(uint160(makeAddr("beneficiary"))));
        bytes memory notPayout = abi.encodeWithSelector(PayoutContextLib.NotPayoutContext.selector);
        bytes memory badTerms = abi.encodeWithSelector(PayoutContextLib.InvalidBondTerms.selector);

        // Not a payout context: empty, a limit order, wrong length, wrong type.
        order.outputs[0].context = hex"";
        _expectShapeRevert(order, notPayout);
        order.outputs[0].context = hex"00";
        _expectShapeRevert(order, notPayout);
        order.outputs[0].context = abi.encodePacked(bytes1(0xb1), recipientId, uint128(0), uint8(1), bytes32(0));
        _expectShapeRevert(order, notPayout);
        order.outputs[0].context = bytes.concat(_context(1), hex"00");
        _expectShapeRevert(order, notPayout);
        order.outputs[0].context = abi.encodePacked(bytes1(0xe0), recipientId, uint128(0), uint8(1), bytes32(0), NOW);
        _expectShapeRevert(order, notPayout);

        // Payout recipient.
        order.outputs[0].context = PayoutContextLib.encode(bytes32(0), 0, 1, bytes32(0), 0);
        _expectShapeRevert(order, abi.encodeWithSelector(PayoutContextLib.InvalidPayoutAddress.selector, bytes32(0)));
        order.outputs[0].context = PayoutContextLib.encode(dirty, 0, 1, bytes32(0), 0);
        _expectShapeRevert(order, abi.encodeWithSelector(PayoutContextLib.InvalidPayoutAddress.selector, dirty));

        // Flags.
        order.outputs[0].context = _context(2);
        _expectShapeRevert(order, abi.encodeWithSelector(PayoutContextLib.UnknownPayoutFlags.selector, 2));
        order.outputs[0].context = _context(0x81);
        _expectShapeRevert(order, abi.encodeWithSelector(PayoutContextLib.UnknownPayoutFlags.selector, 0x81));

        // Bond terms.
        order.outputs[0].context = PayoutContextLib.encode(recipientId, 0, 1, beneficiary, 0);
        _expectShapeRevert(order, badTerms);
        order.outputs[0].context = PayoutContextLib.encode(recipientId, 0, 1, bytes32(0), NOW);
        _expectShapeRevert(order, badTerms);
        order.outputs[0].context = PayoutContextLib.encode(recipientId, 1, 1, beneficiary, 0);
        _expectShapeRevert(order, badTerms);
        order.outputs[0].context = PayoutContextLib.encode(recipientId, 1, 1, bytes32(0), NOW);
        _expectShapeRevert(order, abi.encodeWithSelector(PayoutContextLib.InvalidPayoutAddress.selector, bytes32(0)));
        order.outputs[0].context = PayoutContextLib.encode(recipientId, 1, 1, dirty, NOW);
        _expectShapeRevert(order, abi.encodeWithSelector(PayoutContextLib.InvalidPayoutAddress.selector, dirty));
    }

    // --- Purchase --- //

    /// @dev The buyer pays the recipient at purchase and is paid the underlying token at finalisation.
    function test_purchase_then_finalise() external {
        StandardOrder memory order = _order(true);
        bytes32 orderId = hookless.orderIdentifier(order);
        bytes memory sponsorSignature = _sign(order);
        token.mint(buyer, PAID);

        vm.expectEmit(address(hookless));
        emit OrderPurchased(orderId, buyerId, PAID);
        vm.prank(buyer);
        hookless.purchaseOrder(order, sponsorSignature, buyerId, FEE);

        assertEq(token.balanceOf(recipient), PAID);
        assertEq(token.balanceOf(buyer), 0);
        assertEq(hookless.purchasers(orderId), buyerId);
        assertEq(theCompact.balanceOf(solver, order.inputs[0][0]), AMOUNT);
        assertEq(uint8(hookless.orderStatus(orderId)), uint8(IHooklessInputSettlerCompact.OrderStatus.None));

        // The recipient no longer owns the order.
        vm.expectRevert(
            abi.encodeWithSelector(HooklessInputSettlerCompact.DestinationNotOrderOwner.selector, buyerId, recipientId)
        );
        _finalise(order, recipientId);

        vm.expectEmit(address(hookless));
        emit Finalised(orderId, recipientId, buyerId);
        _finalise(order, buyerId);

        assertEq(token.balanceOf(buyer), AMOUNT);
        assertEq(token.balanceOf(recipient), PAID);
        assertEq(token.balanceOf(address(theCompact)), 0);
        assertEq(token.balanceOf(address(hookless)), 0);
        assertEq(theCompact.balanceOf(solver, order.inputs[0][0]), 0);
    }

    /// @dev A purchaser with the lock tag of the input is paid the resource lock itself.
    function test_purchase_same_lock_tag_then_finalise() external {
        StandardOrder memory order = _order(true);
        uint256 tokenId = order.inputs[0][0];
        bytes32 purchaser = _withLockTag(alwaysOkAllocatorLockTag, buyer);
        _purchase(order, purchaser);

        // The destination is the purchaser including its lock tag.
        vm.expectRevert(
            abi.encodeWithSelector(HooklessInputSettlerCompact.DestinationNotOrderOwner.selector, purchaser, buyerId)
        );
        _finalise(order, buyerId);

        _finalise(order, purchaser);

        assertEq(theCompact.balanceOf(buyer, tokenId), AMOUNT);
        assertEq(theCompact.balanceOf(solver, tokenId), 0);
        assertEq(token.balanceOf(buyer), AMOUNT - PAID);
        assertEq(token.balanceOf(address(theCompact)), AMOUNT);
    }

    /// @dev A purchaser with another lock tag is paid a resource lock of the same token under that tag.
    function test_purchase_other_lock_tag_then_finalise() external {
        StandardOrder memory order = _order(true);
        uint256 tokenId = order.inputs[0][0];
        bytes32 purchaser = _withLockTag(signAllocatorLockTag, buyer);
        _purchase(order, purchaser);

        _finalise(order, purchaser);

        assertEq(theCompact.balanceOf(buyer, _withLockTag(signAllocatorLockTag, tokenId)), AMOUNT);
        assertEq(theCompact.balanceOf(buyer, tokenId), 0);
        assertEq(theCompact.balanceOf(solver, tokenId), 0);
        assertEq(token.balanceOf(address(theCompact)), AMOUNT);
    }

    /// @dev The lock tag of a purchaser is not validated: a tag without an allocator makes the order unclaimable.
    function test_purchase_unregistered_lock_tag_cannot_finalise() external {
        StandardOrder memory order = _order(true);
        bytes12 lockTag = bytes12(uint96(0xdead));
        bytes32 purchaser = _withLockTag(lockTag, buyer);
        _purchase(order, purchaser);

        vm.expectRevert(abi.encodeWithSignature("NoAllocatorRegistered(uint96)", uint96(0xdead)));
        _finalise(order, purchaser);
    }

    function test_purchase_revert_not_purchasable() external {
        StandardOrder memory order = _order(false);

        _purchase(order, buyerId, abi.encodeWithSelector(UnsignedPurchase.NotPurchasable.selector));
    }

    function test_purchase_revert_after_claim() external {
        StandardOrder memory order = _order(true);
        _finalise(order, recipientId);

        _purchase(order, buyerId, abi.encodeWithSelector(HooklessInputSettlerCompact.AlreadyClaimed.selector));
    }

    function test_purchase_expiry_boundary(
        uint32 time
    ) external {
        time = uint32(bound(time, EXPIRES, type(uint32).max));
        StandardOrder memory order = _order(true);

        vm.warp(time);
        _purchase(order, buyerId, abi.encodeWithSelector(InputSettlerBase.TimestampPassed.selector));

        vm.warp(EXPIRES - 1);
        _purchase(order, buyerId);
        assertEq(token.balanceOf(recipient), PAID);
    }

    function test_purchase_revert_twice() external {
        StandardOrder memory order = _order(true);
        _purchase(order, buyerId);

        _purchase(
            order, bytes32(uint256(uint160(caller))), abi.encodeWithSelector(UnsignedPurchase.AlreadyPurchased.selector)
        );
    }

    function test_purchase_revert_fee_below_minimum() external {
        StandardOrder memory order = _order(true);
        bytes memory sponsorSignature = _sign(order);
        token.mint(buyer, AMOUNT);

        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(UnsignedPurchase.PurchaseFeeBelowMinimum.selector, FEE, FEE + 1));
        hookless.purchaseOrder(order, sponsorSignature, buyerId, FEE + 1);
    }

    function test_purchase_revert_zero_purchaser(
        bytes12 lockTag
    ) external {
        StandardOrder memory order = _order(true);

        _purchase(
            order, _withLockTag(lockTag, address(0)), abi.encodeWithSelector(UnsignedPurchase.InvalidPurchaser.selector)
        );
    }

    function test_purchase_revert_wrong_chain(
        uint256 originChainId
    ) external {
        vm.assume(originChainId != block.chainid);
        StandardOrder memory order = _order(true);
        order.originChainId = originChainId;

        _purchase(
            order, buyerId, abi.encodeWithSelector(InputSettlerBase.WrongChain.selector, originChainId, block.chainid)
        );
    }

    function test_purchase_revert_bad_sponsor_signature() external {
        StandardOrder memory order = _order(true);
        (, uint256 strangerKey) = makeAddrAndKey("stranger");
        token.mint(buyer, AMOUNT);
        vm.startPrank(buyer);

        // Signed by someone else.
        bytes memory signature = _sign(order, strangerKey, address(hookless));
        vm.expectRevert(InputSettlerBase.InvalidSigner.selector);
        hookless.purchaseOrder(order, signature, buyerId, 0);

        // Signed for another arbiter.
        signature = _sign(order, solverPrivateKey, inputSettlerCompact);
        vm.expectRevert(InputSettlerBase.InvalidSigner.selector);
        hookless.purchaseOrder(order, signature, buyerId, 0);

        // No signature and no registration.
        vm.expectRevert(InputSettlerBase.InvalidSigner.selector);
        hookless.purchaseOrder(order, hex"", buyerId, 0);

        // The sponsor itself is not exempt.
        vm.stopPrank();
        vm.prank(solver);
        vm.expectRevert(InputSettlerBase.InvalidSigner.selector);
        hookless.purchaseOrder(order, hex"", buyerId, 0);
    }

    /// @dev Every field of the order is covered by the sponsor's signature.
    function test_purchase_revert_signature_for_different_order() external {
        StandardOrder memory signed = _order(true);
        bytes memory signature = _sign(signed);
        token.mint(buyer, 2 * AMOUNT);
        vm.startPrank(buyer);

        StandardOrder memory order = _order(signed.inputs[0][0], AMOUNT, _context(1));
        order.nonce = 1;
        vm.expectRevert(InputSettlerBase.InvalidSigner.selector);
        hookless.purchaseOrder(order, signature, buyerId, 0);

        order = _order(signed.inputs[0][0], AMOUNT, _context(1));
        order.expires = EXPIRES + 1;
        vm.expectRevert(InputSettlerBase.InvalidSigner.selector);
        hookless.purchaseOrder(order, signature, buyerId, 0);

        order = _order(signed.inputs[0][0], AMOUNT + 1, _context(1));
        vm.expectRevert(InputSettlerBase.InvalidSigner.selector);
        hookless.purchaseOrder(order, signature, buyerId, 0);

        order = _order(_withLockTag(signAllocatorLockTag, signed.inputs[0][0]), AMOUNT, _context(1));
        vm.expectRevert(InputSettlerBase.InvalidSigner.selector);
        hookless.purchaseOrder(order, signature, buyerId, 0);

        order = _order(signed.inputs[0][0], AMOUNT, _context(1));
        order.fillDeadline = FILL_DEADLINE + 1;
        vm.expectRevert(InputSettlerBase.InvalidSigner.selector);
        hookless.purchaseOrder(order, signature, buyerId, 0);

        order = _order(signed.inputs[0][0], AMOUNT, _context(1));
        order.inputOracle = address(this);
        vm.expectRevert(InputSettlerBase.InvalidSigner.selector);
        hookless.purchaseOrder(order, signature, buyerId, 0);

        // Another payout recipient.
        order = _order(signed.inputs[0][0], AMOUNT, PayoutContextLib.encode(buyerId, 0, 1, bytes32(0), 0));
        vm.expectRevert(InputSettlerBase.InvalidSigner.selector);
        hookless.purchaseOrder(order, signature, buyerId, 0);

        order = _order(signed.inputs[0][0], AMOUNT, _context(1));
        order.outputs[0].amount += 1;
        vm.expectRevert(InputSettlerBase.InvalidSigner.selector);
        hookless.purchaseOrder(order, signature, buyerId, 0);

        hookless.purchaseOrder(signed, signature, buyerId, 0);
    }

    /// @dev A compact registered in The Compact needs no signature, neither to be purchased nor to be claimed.
    function test_purchase_registered_compact() external {
        StandardOrder memory order = _order(true);
        bytes32 orderId = hookless.orderIdentifier(order);
        bytes32 claimHash = _claimHash(order, address(hookless));
        token.mint(buyer, AMOUNT);

        // A registration for another arbiter is not an authorisation.
        vm.prank(solver);
        theCompact.register(_claimHash(order, inputSettlerCompact), BATCH_COMPACT_MANDATE_TYPEHASH);
        vm.prank(buyer);
        vm.expectRevert(InputSettlerBase.InvalidSigner.selector);
        hookless.purchaseOrder(order, hex"", buyerId, 0);

        vm.prank(solver);
        theCompact.register(claimHash, BATCH_COMPACT_MANDATE_TYPEHASH);
        vm.prank(buyer);
        hookless.purchaseOrder(order, hex"", buyerId, 0);
        assertEq(hookless.purchasers(orderId), buyerId);
        assertEq(token.balanceOf(recipient), PAID);

        vm.prank(caller);
        hookless.finalise(order, abi.encode(hex"", hex""), _solveParams(NOW), buyerId);
        assertEq(token.balanceOf(buyer), 2 * AMOUNT - PAID);
        assertFalse(theCompact.isRegistered(solver, claimHash, BATCH_COMPACT_MANDATE_TYPEHASH));
    }

    /// @dev A sponsor that is a contract authorises through ERC-1271.
    function test_purchase_erc1271_sponsor() external {
        address wallet = address(new HooklessCompactERC1271Wallet(solver));
        StandardOrder memory order =
            _order(_deposit(wallet, address(token), alwaysOkAllocatorLockTag, AMOUNT), AMOUNT, _context(1));
        order.user = wallet;
        (, uint256 strangerKey) = makeAddrAndKey("stranger");
        token.mint(buyer, AMOUNT);

        bytes memory signature = _sign(order, strangerKey, address(hookless));
        vm.prank(buyer);
        vm.expectRevert(InputSettlerBase.InvalidSigner.selector);
        hookless.purchaseOrder(order, signature, buyerId, 0);

        signature = _sign(order, solverPrivateKey, address(hookless));
        vm.prank(buyer);
        hookless.purchaseOrder(order, signature, buyerId, 0);
        assertEq(token.balanceOf(recipient), PAID);

        vm.prank(caller);
        hookless.finalise(order, abi.encode(signature, hex""), _solveParams(NOW), buyerId);
        assertEq(token.balanceOf(buyer), 2 * AMOUNT - PAID);
    }

    /// @dev The Compact also lets an emissary of the sponsor verify a claim. The purchase does not: such an order can
    /// be finalised, but only purchased once the sponsor has signed or registered it.
    function test_purchase_revert_emissary_authorisation() external {
        StandardOrder memory order = _order(true);
        address emissary = address(new HooklessCompactEmissary());
        vm.prank(solver);
        theCompact.assignEmissary(alwaysOkAllocatorLockTag, emissary);
        token.mint(buyer, AMOUNT);

        vm.prank(buyer);
        vm.expectRevert(InputSettlerBase.InvalidSigner.selector);
        hookless.purchaseOrder(order, hex"", buyerId, 0);

        vm.prank(caller);
        hookless.finalise(order, abi.encode(hex"", hex""), _solveParams(NOW), recipientId);
        assertEq(token.balanceOf(recipient), AMOUNT);
    }

    /// @dev The purchase fee of the settler is the one scheduled by its owner.
    function test_purchase_after_fee_change() external {
        vm.prank(admin);
        hookless.setPurchaseFee(0.05e18);
        skip(7 days);
        hookless.applyPurchaseFee();

        StandardOrder memory order = _order(true);
        order.expires = uint32(vm.getBlockTimestamp() + 1 days);
        bytes memory sponsorSignature = _sign(order);
        token.mint(buyer, AMOUNT);

        vm.prank(buyer);
        hookless.purchaseOrder(order, sponsorSignature, buyerId, 0.05e18);
        assertEq(token.balanceOf(recipient), 950e18);
    }

    /// @dev The purchase checks the sponsor's authorisation only. A lock that was never funded can be purchased, and
    /// the purchaser is then never paid.
    function test_purchase_does_not_check_lock_balance() external {
        uint256 tokenId = toTokenIdOf(address(token), alwaysOkAllocatorLockTag);
        StandardOrder memory order = _order(tokenId, AMOUNT, _context(1));
        _purchase(order, buyerId);
        assertEq(token.balanceOf(recipient), PAID);

        vm.expectRevert(abi.encodeWithSignature("InsufficientBalance()"));
        _finalise(order, buyerId);
    }

    /// @dev Nor does it check the nonce: an order whose nonce the allocator has consumed can be purchased.
    function test_purchase_does_not_check_consumed_nonce() external {
        StandardOrder memory order = _order(true);
        uint256[] memory nonces = new uint256[](1);
        nonces[0] = order.nonce;
        vm.prank(alwaysOKAllocator);
        theCompact.consume(nonces);

        _purchase(order, buyerId);
        assertEq(token.balanceOf(recipient), PAID);

        vm.expectRevert(abi.encodeWithSignature("InvalidNonce(address,uint256)", alwaysOKAllocator, order.nonce));
        _finalise(order, buyerId);
    }

    function toTokenIdOf(
        address tkn,
        bytes12 lockTag
    ) internal pure returns (uint256) {
        return uint256(bytes32(lockTag)) | uint256(uint160(tkn));
    }

    // --- Reentrancy --- //

    function _reentrantOrder(
        HooklessCompactReentrantAllocator reentrant
    ) internal returns (StandardOrder memory order) {
        bytes12 lockTag = bytes12(theCompact.__registerAllocator(address(reentrant), ""));
        order = _order(_deposit(solver, address(token), lockTag, AMOUNT), AMOUNT, _context(1));
    }

    /// @dev The allocator is called while the order is being claimed. It cannot sell the order it is paying out.
    function test_allocator_cannot_purchase_during_claim() external {
        HooklessCompactReentrantAllocator reentrant = new HooklessCompactReentrantAllocator();
        StandardOrder memory order = _reentrantOrder(reentrant);
        token.mint(address(reentrant), AMOUNT);
        vm.prank(address(reentrant));
        token.approve(address(hookless), AMOUNT);
        reentrant.setCall(address(hookless), abi.encodeCall(hookless.purchaseOrder, (order, _sign(order), buyerId, 0)));

        _finalise(order, recipientId);

        assertTrue(reentrant.called());
        assertFalse(reentrant.success());
        assertEq(bytes4(reentrant.returnData()), HooklessInputSettlerCompact.AlreadyClaimed.selector);
        assertEq(hookless.purchasers(hookless.orderIdentifier(order)), bytes32(0));
        assertEq(token.balanceOf(recipient), AMOUNT);
        assertEq(token.balanceOf(address(reentrant)), AMOUNT);
    }

    function test_allocator_cannot_finalise_during_claim() external {
        HooklessCompactReentrantAllocator reentrant = new HooklessCompactReentrantAllocator();
        StandardOrder memory order = _reentrantOrder(reentrant);
        reentrant.setCall(
            address(hookless),
            abi.encodeCall(IFinalise.finalise, (order, _signatures(order), _solveParams(NOW), recipientId))
        );

        _finalise(order, recipientId);

        assertTrue(reentrant.called());
        assertFalse(reentrant.success());
        assertEq(bytes4(reentrant.returnData()), HooklessInputSettlerCompact.AlreadyClaimed.selector);
        assertEq(token.balanceOf(recipient), AMOUNT);
    }

    function _hookOrder(
        HooklessCompactERC20 hookToken
    ) internal returns (StandardOrder memory order) {
        order = _order(_deposit(solver, address(hookToken), alwaysOkAllocatorLockTag, AMOUNT), AMOUNT, _context(1));
        hookToken.mint(buyer, PAID);
        vm.prank(buyer);
        hookToken.approve(address(hookless), PAID);
    }

    /// @dev The purchase is registered before the token is called. An order finalised from inside the payment is
    /// paid to the purchaser.
    function test_finalise_during_purchase_pays_purchaser() external {
        HooklessCompactERC20 hookToken = new HooklessCompactERC20();
        StandardOrder memory order = _hookOrder(hookToken);
        hookToken.setHook(
            address(hookless),
            abi.encodeCall(IFinalise.finalise, (order, _signatures(order), _solveParams(NOW), buyerId))
        );

        bytes memory sponsorSignature = _sign(order);
        vm.prank(buyer);
        hookless.purchaseOrder(order, sponsorSignature, buyerId, 0);

        assertTrue(hookToken.hookCalled());
        assertTrue(hookToken.hookSuccess());
        assertEq(hookToken.balanceOf(buyer), AMOUNT);
        assertEq(hookToken.balanceOf(recipient), PAID);
        assertEq(hookToken.balanceOf(address(theCompact)), 0);
    }

    /// @dev From inside the payment the order can no longer be finalised to the payout recipient.
    function test_finalise_to_recipient_during_purchase_reverts() external {
        HooklessCompactERC20 hookToken = new HooklessCompactERC20();
        StandardOrder memory order = _hookOrder(hookToken);
        hookToken.setHook(
            address(hookless),
            abi.encodeCall(IFinalise.finalise, (order, _signatures(order), _solveParams(NOW), recipientId))
        );

        bytes memory sponsorSignature = _sign(order);
        vm.prank(buyer);
        hookless.purchaseOrder(order, sponsorSignature, buyerId, 0);

        assertTrue(hookToken.hookCalled());
        assertFalse(hookToken.hookSuccess());
        assertEq(
            hookToken.hookReturnData(),
            abi.encodeWithSelector(HooklessInputSettlerCompact.DestinationNotOrderOwner.selector, buyerId, recipientId)
        );
        assertEq(hookToken.balanceOf(recipient), PAID);
        assertEq(theCompact.balanceOf(solver, order.inputs[0][0]), AMOUNT);

        _finalise(order, buyerId);
        assertEq(hookToken.balanceOf(buyer), AMOUNT);
    }

    function test_purchase_during_purchase_reverts() external {
        HooklessCompactERC20 hookToken = new HooklessCompactERC20();
        StandardOrder memory order = _hookOrder(hookToken);
        bytes memory sponsorSignature = _sign(order);
        hookToken.setHook(
            address(hookless), abi.encodeCall(hookless.purchaseOrder, (order, sponsorSignature, recipientId, 0))
        );

        vm.prank(buyer);
        hookless.purchaseOrder(order, sponsorSignature, buyerId, 0);

        assertTrue(hookToken.hookCalled());
        assertFalse(hookToken.hookSuccess());
        assertEq(bytes4(hookToken.hookReturnData()), UnsignedPurchase.AlreadyPurchased.selector);
        assertEq(hookless.purchasers(hookless.orderIdentifier(order)), buyerId);
    }

    // --- Conservation --- //

    /// @dev Every unit of the input ends with the purchaser, every unit the purchaser paid ends with the payout
    /// recipient, and nothing stays in the settler.
    function test_fuzz_purchase_finalise_conservation(
        uint128 amount,
        uint64 fee,
        uint8 payout
    ) external {
        vm.assume(amount != 0);
        fee = uint64(bound(fee, 0, hookless.MAX_PURCHASE_FEE()));
        payout = uint8(bound(payout, 0, 2));
        hookless = new HooklessInputSettlerCompact(address(theCompact), admin, fee);
        vm.prank(buyer);
        token.approve(address(hookless), type(uint256).max);

        StandardOrder memory order = _order(_deposit(amount), amount, _context(1));
        uint256 tokenId = order.inputs[0][0];
        bytes12 lockTag = payout == 0 ? bytes12(0) : payout == 1 ? alwaysOkAllocatorLockTag : signAllocatorLockTag;
        bytes32 purchaser = _withLockTag(lockTag, buyer);
        uint256 paid = amount - Math.mulDiv(amount, fee, 1e18);

        _purchase(order, purchaser);
        assertEq(token.balanceOf(recipient), paid);
        assertEq(token.balanceOf(buyer), amount - paid);

        _finalise(order, purchaser);
        assertEq(token.balanceOf(recipient), paid);
        assertEq(token.balanceOf(address(hookless)), 0);
        assertEq(theCompact.balanceOf(solver, tokenId), 0);
        if (payout == 0) {
            assertEq(token.balanceOf(buyer), uint256(amount) - paid + amount);
            assertEq(token.balanceOf(address(theCompact)), 0);
        } else {
            assertEq(token.balanceOf(buyer), amount - paid);
            assertEq(token.balanceOf(address(theCompact)), amount);
            assertEq(theCompact.balanceOf(buyer, _withLockTag(lockTag, tokenId)), amount);
        }
        assertEq(token.totalSupply(), 2 * uint256(amount));
    }

    // --- Gas --- //

    /// @dev Anyone finalises: the token is withdrawn to the payout recipient and the fallback is checked for.
    /// forge-config: default.isolate = true
    function test_finalise_gas() external {
        StandardOrder memory order = _order(false);
        bytes memory signatures = _signatures(order);

        vm.prank(caller);
        hookless.finalise(order, signatures, _solveParams(NOW), recipientId);
        vm.snapshotGasLastCall("inputSettler", "hooklessCompactFinalise");
    }

    /// @dev The owner finalises: the fallback is the owner's to accept, so it is not checked for.
    /// forge-config: default.isolate = true
    function test_finalise_by_owner_gas() external {
        StandardOrder memory order = _order(false);
        bytes memory signatures = _signatures(order);

        vm.prank(recipient);
        hookless.finalise(order, signatures, _solveParams(NOW), recipientId);
        vm.snapshotGasLastCall("inputSettler", "hooklessCompactFinaliseByOwner");
    }

    /// forge-config: default.isolate = true
    function test_purchase_finalise_gas() external {
        StandardOrder memory order = _order(true);
        bytes memory sponsorSignature = _sign(order);
        token.mint(buyer, AMOUNT);

        vm.prank(buyer);
        hookless.purchaseOrder(order, sponsorSignature, buyerId, FEE);
        vm.snapshotGasLastCall("inputSettler", "hooklessCompactPurchaseOrder");

        bytes memory signatures = _signatures(order);
        vm.prank(caller);
        hookless.finalise(order, signatures, _solveParams(NOW), buyerId);
        vm.snapshotGasLastCall("inputSettler", "hooklessCompactFinalisePurchased");
    }
}
