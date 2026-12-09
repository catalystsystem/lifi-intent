// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { InputSettlerBase } from "../../../src/input/InputSettlerBase.sol";
import { InputSettlerPurchase } from "../../../src/input/InputSettlerPurchase.sol";
import { InputSettlerCompact } from "../../../src/input/compact/InputSettlerCompact.sol";
import { HooklessInputSettlerCompact } from "../../../src/input/hookless/HooklessInputSettlerCompact.sol";
import { PurchaseFee } from "../../../src/input/hookless/PurchaseFee.sol";
import { MandateOutput } from "../../../src/input/types/MandateOutputType.sol";
import { OrderPurchase } from "../../../src/input/types/OrderPurchaseType.sol";
import { StandardOrder } from "../../../src/input/types/StandardOrderType.sol";
import { IInputSettlerCompact } from "../../../src/interfaces/IInputSettlerCompact.sol";
import { LibAddress } from "../../../src/libs/LibAddress.sol";
import { MockERC20 } from "../../mocks/MockERC20.sol";
import { Ownable } from "solady/auth/Ownable.sol";

import { RefEncodingLib } from "test/util/RefEncodingLib.sol";

import { HooklessCompactERC1271Wallet } from "../../mocks/HooklessCompactERC1271Wallet.sol";
import { HooklessCompactEmissary } from "../../mocks/HooklessCompactEmissary.sol";
import { HooklessCompactOracle } from "../../mocks/HooklessCompactOracle.sol";
import { HooklessCompactReentrantAllocator } from "../../mocks/HooklessCompactReentrantAllocator.sol";
import { HooklessHookERC20 } from "../../mocks/HooklessEscrowMocks.sol";
import { HooklessInputSettlerCompactTestBase } from "./HooklessInputSettlerCompact.base.t.sol";

contract HooklessInputSettlerCompactTest is HooklessInputSettlerCompactTestBase {
    using LibAddress for address;

    function test_constructor() external view {
        assertEq(address(hookless.COMPACT()), address(theCompact));
        assertEq(hookless.owner(), feeOwner);
        assertEq(hookless.purchaseFee(), 0);

        (, string memory name, string memory version,, address verifyingContract,,) = hookless.eip712Domain();
        assertEq(name, "OIFHooklessCompact");
        assertEq(version, "1");
        assertEq(verifyingContract, address(hookless));
    }

    // --- Finalise --- //

    /// @dev Anyone finalises a proven order. The attested solver is paid the underlying token in full.
    function test_finalise() external {
        StandardOrder memory order = _order();
        uint256 tokenId = order.inputs[0][0];
        bytes32 orderId = hookless.orderIdentifier(order);
        assertEq(theCompact.balanceOf(solver, tokenId), AMOUNT);
        assertEq(uint8(hookless.orderStatus(orderId)), uint8(InputSettlerCompact.OrderStatus.None));

        vm.expectEmit(address(hookless));
        emit Finalised(orderId, recipientId, recipientId);
        _finalise(order, recipientId);

        assertEq(token.balanceOf(recipient), AMOUNT);
        assertEq(token.balanceOf(caller), 0);
        assertEq(token.balanceOf(address(theCompact)), 0);
        assertEq(token.balanceOf(address(hookless)), 0);
        assertEq(theCompact.balanceOf(solver, tokenId), 0);
        assertEq(theCompact.balanceOf(recipient, tokenId), 0);
        assertEq(uint8(hookless.orderStatus(orderId)), uint8(InputSettlerCompact.OrderStatus.Claimed));
    }

    function test_finalise_amounts(
        uint128 amount
    ) external {
        vm.assume(amount != 0);
        StandardOrder memory order = _order(_deposit(amount), amount, _context());

        _finalise(order, recipientId);

        assertEq(token.balanceOf(recipient), amount);
        assertEq(theCompact.balanceOf(solver, order.inputs[0][0]), 0);
    }

    /// @dev The settler counts the outputs of an order and does not read them: whatever the output, its context and
    /// its callback data, the order is finalised to whoever the input oracle credits.
    /// forge-config: default.fuzz.runs = 1000
    function test_finalise_does_not_read_the_output(
        MandateOutput memory output
    ) external {
        HooklessCompactOracle oracle = new HooklessCompactOracle();
        StandardOrder memory order = _order();
        order.inputOracle = address(oracle);
        order.outputs[0] = output;
        oracle.prove(
            output.chainId,
            output.oracle,
            output.settler,
            keccak256(
                RefEncodingLib.encodeFillDescriptionMemory(recipientId, hookless.orderIdentifier(order), NOW, output)
            )
        );

        _finalise(order, recipientId);

        assertEq(token.balanceOf(recipient), AMOUNT);
    }

    /// @dev Contexts no oracle of this repository would accept, and callback data.
    function test_finalise_with_arbitrary_context_and_callback_data() external {
        bytes[5] memory contexts = [
            bytes(hex""),
            hex"00",
            hex"b1",
            abi.encodePacked(bytes1(0xef), bytes32(0)),
            abi.encodePacked(keccak256("not a context"), keccak256("of any oracle"))
        ];
        uint256 tokenId = _deposit(contexts.length * AMOUNT);

        for (uint256 i; i < contexts.length; ++i) {
            StandardOrder memory order = _order(tokenId, AMOUNT, contexts[i]);
            order.nonce = i;
            order.outputs[0].callbackData = abi.encodePacked("callback data the settler never sends", i);

            _finalise(order, recipientId);
            assertEq(token.balanceOf(recipient), (i + 1) * AMOUNT);
        }
        assertEq(theCompact.balanceOf(solver, tokenId), 0);
    }

    /// @dev Who is paid is whoever the oracle attested, not anyone the order's output names.
    function test_finalise_pays_the_attested_solver(
        address attested,
        address finaliser
    ) external {
        vm.assume(attested != address(0) && attested != solver && attested != address(theCompact));
        bytes32 attestedId = bytes32(uint256(uint160(attested)));
        HooklessCompactOracle oracle = new HooklessCompactOracle();
        // The context of the output names `recipient`.
        StandardOrder memory order = _order();
        order.inputOracle = address(oracle);
        bytes32 orderId = hookless.orderIdentifier(order);
        MandateOutput memory output = order.outputs[0];
        oracle.prove(
            output.chainId,
            output.oracle,
            output.settler,
            keccak256(RefEncodingLib.encodeFillDescriptionMemory(attestedId, orderId, NOW, output))
        );
        bytes memory signatures = _signatures(order);
        uint256 balance = token.balanceOf(attested);

        if (attested != recipient) {
            vm.expectRevert(HooklessCompactOracle.NotProven.selector);
            hookless.finalise(order, signatures, _solveParams(NOW), recipientId, hex"");
        }

        vm.expectEmit(address(hookless));
        emit Finalised(orderId, attestedId, attestedId);
        vm.prank(finaliser);
        hookless.finalise(order, signatures, _solveParams(attestedId, NOW), attestedId, hex"");

        assertEq(token.balanceOf(attested), balance + AMOUNT);
        assertEq(theCompact.balanceOf(solver, order.inputs[0][0]), 0);
    }

    /// @dev As in InputSettlerCompact, the claimant is the destination as The Compact reads it: a lock tag in the
    /// leftmost 12 bytes and the receiver. A solver whose identifier carries the lock tag of the order's lock is paid
    /// the resource lock rather than the token.
    function test_finalise_solver_with_lock_tag_is_paid_the_resource_lock() external {
        StandardOrder memory order = _order();
        uint256 tokenId = order.inputs[0][0];
        bytes32 tagged = _withLockTag(alwaysOkAllocatorLockTag, recipient);

        _finalise(order, tagged);
        assertEq(token.balanceOf(recipient), 0);
        assertEq(theCompact.balanceOf(recipient, tokenId), AMOUNT);
        assertEq(theCompact.balanceOf(solver, tokenId), 0);
    }

    /// @dev A solver identifier whose leftmost 12 bytes are no lock tag The Compact knows cannot be claimed to, and one
    /// whose rightmost 20 bytes are 0 is no destination. The lock stays with its sponsor.
    function test_finalise_revert_solver_not_an_address(
        address account
    ) external {
        vm.assume(account != address(0));
        StandardOrder memory order = _order();
        uint256 tokenId = order.inputs[0][0];
        bytes32 dirtyId = bytes32(uint256(1) << 160 | uint160(account));

        vm.expectRevert();
        _finalise(order, dirtyId);
        vm.expectRevert(InputSettlerBase.NoDestination.selector);
        _finalise(order, bytes32(uint256(1) << 160));

        assertEq(theCompact.balanceOf(solver, tokenId), AMOUNT);
        assertEq(
            uint8(hookless.orderStatus(hookless.orderIdentifier(order))), uint8(InputSettlerCompact.OrderStatus.None)
        );
    }

    /// @dev The settler asks the order's input oracle for the fill of the single output, as the standard settlers do.
    function test_finalise_validates_fill() external {
        HooklessCompactOracle oracle = new HooklessCompactOracle();
        StandardOrder memory order = _order();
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
        hookless.finalise(order, signatures, solveParams, recipientId, hex"");

        solveParams = _solveParams(otherId, NOW);
        vm.expectRevert(
            abi.encodeWithSelector(HooklessInputSettlerCompact.DestinationNotOrderOwner.selector, otherId, recipientId)
        );
        hookless.finalise(order, signatures, solveParams, recipientId, hex"");
        // Naming oneself as the solver pays nobody the oracle has not attested.
        vm.prank(other);
        vm.expectRevert(HooklessCompactOracle.NotProven.selector);
        hookless.finalise(order, signatures, solveParams, otherId, hex"");

        _finalise(order, recipientId);
        assertEq(token.balanceOf(recipient), AMOUNT);
    }

    function test_finalise_revert_wrong_destination(
        bytes32 destination
    ) external {
        vm.assume(destination != recipientId && uint160(uint256(destination)) != 0);
        StandardOrder memory order = _order();
        bytes memory signatures = _signatures(order);

        vm.expectRevert(
            abi.encodeWithSelector(
                HooklessInputSettlerCompact.DestinationNotOrderOwner.selector, recipientId, destination
            )
        );
        hookless.finalise(order, signatures, _solveParams(NOW), destination, hex"");
    }

    /// @dev A lock tag cannot be added to the order owner.
    function test_finalise_revert_destination_with_lock_tag() external {
        StandardOrder memory order = _order();
        bytes memory signatures = _signatures(order);
        bytes32 tagged = _withLockTag(alwaysOkAllocatorLockTag, recipient);

        vm.expectRevert(
            abi.encodeWithSelector(HooklessInputSettlerCompact.DestinationNotOrderOwner.selector, recipientId, tagged)
        );
        hookless.finalise(order, signatures, _solveParams(NOW), tagged, hex"");
    }

    function test_finalise_revert_call(
        bytes calldata call
    ) external {
        vm.assume(call.length != 0);
        StandardOrder memory order = _order();
        bytes memory signatures = _signatures(order);

        vm.expectRevert(HooklessInputSettlerCompact.CallNotSupported.selector);
        hookless.finalise(order, signatures, _solveParams(NOW), recipientId, call);
        assertEq(token.balanceOf(recipient), 0);
    }

    function test_finalise_revert_filled_too_late(
        uint32 filledAt
    ) external {
        filledAt = uint32(bound(filledAt, FILL_DEADLINE + 1, type(uint32).max));
        StandardOrder memory order = _order();
        bytes memory signatures = _signatures(order);

        vm.expectRevert(abi.encodeWithSelector(InputSettlerBase.FilledTooLate.selector, FILL_DEADLINE, filledAt));
        hookless.finalise(order, signatures, _solveParams(filledAt), recipientId, hex"");

        // A fill at the deadline is in time.
        hookless.finalise(order, signatures, _solveParams(FILL_DEADLINE), recipientId, hex"");
    }

    function test_finalise_revert_solve_params_length() external {
        StandardOrder memory order = _order();
        bytes memory signatures = _signatures(order);

        // The order owner is read from the first solve parameter.
        vm.expectRevert();
        hookless.finalise(order, signatures, new InputSettlerBase.SolveParams[](0), recipientId, hex"");

        InputSettlerBase.SolveParams[] memory solveParams = new InputSettlerBase.SolveParams[](2);
        solveParams[0] = _solveParams(NOW)[0];
        solveParams[1] = solveParams[0];
        vm.expectRevert(InputSettlerBase.InvalidTimestampLength.selector);
        hookless.finalise(order, signatures, solveParams, recipientId, hex"");
    }

    function test_finalise_revert_twice() external {
        StandardOrder memory order = _order();
        _finalise(order, recipientId);

        vm.expectRevert(InputSettlerCompact.AlreadyClaimed.selector);
        _finalise(order, recipientId);
    }

    function test_finalise_revert_wrong_chain(
        uint256 originChainId
    ) external {
        vm.assume(originChainId != block.chainid);
        StandardOrder memory order = _order();
        order.originChainId = originChainId;

        vm.expectRevert(abi.encodeWithSelector(InputSettlerBase.WrongChain.selector, originChainId, block.chainid));
        _finalise(order, recipientId);
    }

    function test_finalise_revert_bad_sponsor_signature() external {
        StandardOrder memory order = _order();
        (, uint256 strangerKey) = makeAddrAndKey("stranger");
        bytes memory signatures = abi.encode(_sign(order, strangerKey, address(hookless)), hex"");

        vm.expectRevert(abi.encodeWithSignature("InvalidSignature()"));
        hookless.finalise(order, signatures, _solveParams(NOW), recipientId, hex"");
    }

    /// @dev A compact signed for the standard settler cannot be claimed through the hookless settler.
    function test_finalise_revert_signature_for_other_arbiter() external {
        StandardOrder memory order = _order();
        bytes memory signatures = abi.encode(_sign(order, solverPrivateKey, inputSettlerCompact), hex"");

        vm.expectRevert(abi.encodeWithSignature("InvalidSignature()"));
        hookless.finalise(order, signatures, _solveParams(NOW), recipientId, hex"");
    }

    function test_finalise_revert_lock_underfunded() external {
        StandardOrder memory order = _order(_deposit(AMOUNT - 1), AMOUNT, _context());

        vm.expectRevert(abi.encodeWithSignature("InsufficientBalance()"));
        _finalise(order, recipientId);
    }

    /// @dev allocatorData is forwarded to the allocator of the lock.
    function test_finalise_allocator_signature() external {
        StandardOrder memory order = _order(_deposit(solver, address(token), signAllocatorLockTag, AMOUNT), AMOUNT, "");
        order.outputs[0].context = _context();
        bytes memory sponsorSignature = _sign(order);

        bytes32 digest = keccak256(abi.encodePacked(hex"1901", DOMAIN_SEPARATOR, _claimHash(order, address(hookless))));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(allocatorPrivateKey, digest);
        bytes memory allocatorData = abi.encodePacked(r, s, v);

        vm.expectRevert("Invalid Sig");
        hookless.finalise(order, abi.encode(sponsorSignature, hex""), _solveParams(NOW), recipientId, hex"");

        hookless.finalise(order, abi.encode(sponsorSignature, allocatorData), _solveParams(NOW), recipientId, hex"");
        assertEq(token.balanceOf(recipient), AMOUNT);
    }

    /// @dev The Compact accepts a claim while block.timestamp < expires.
    function test_finalise_expiry_boundary() external {
        StandardOrder memory order = _order();
        bytes memory signatures = _signatures(order);
        uint256 beforeExpiry = vm.snapshotState();

        vm.warp(EXPIRES);
        vm.expectRevert(abi.encodeWithSignature("Expired(uint256)", EXPIRES));
        hookless.finalise(order, signatures, _solveParams(NOW), recipientId, hex"");
        assertEq(theCompact.balanceOf(solver, order.inputs[0][0]), AMOUNT);

        vm.revertToState(beforeExpiry);
        vm.warp(EXPIRES - 1);
        hookless.finalise(order, signatures, _solveParams(NOW), recipientId, hex"");
        assertEq(token.balanceOf(recipient), AMOUNT);
    }

    // --- Finalise to the order owner --- //

    /// @dev Anyone finalises without naming a destination. The attested solver is paid the underlying token.
    function test_finalise_to_owner() external {
        StandardOrder memory order = _order();
        uint256 tokenId = order.inputs[0][0];
        bytes32 orderId = hookless.orderIdentifier(order);
        bytes memory signatures = _signatures(order);

        vm.expectEmit(address(hookless));
        emit Finalised(orderId, recipientId, recipientId);
        vm.prank(caller);
        hookless.finalise(order, signatures, _solveParams(NOW));

        assertEq(token.balanceOf(recipient), AMOUNT);
        assertEq(token.balanceOf(caller), 0);
        assertEq(theCompact.balanceOf(solver, tokenId), 0);
        assertEq(theCompact.balanceOf(recipient, tokenId), 0);
        assertEq(uint8(hookless.orderStatus(orderId)), uint8(InputSettlerCompact.OrderStatus.Claimed));
    }

    /// @dev A solver identifier with the lock tag of the order's lock is the destination: it is paid the resource lock.
    function test_finalise_to_owner_solver_with_lock_tag_is_paid_the_resource_lock() external {
        StandardOrder memory order = _order();
        uint256 tokenId = order.inputs[0][0];
        bytes32 tagged = _withLockTag(alwaysOkAllocatorLockTag, recipient);
        bytes memory signatures = _signatures(order);

        vm.prank(caller);
        hookless.finalise(order, signatures, _solveParams(tagged, NOW));
        assertEq(token.balanceOf(recipient), 0);
        assertEq(theCompact.balanceOf(recipient, tokenId), AMOUNT);
        assertEq(theCompact.balanceOf(solver, tokenId), 0);
    }

    function test_finalise_to_owner_revert_solver_address_zero() external {
        StandardOrder memory order = _order();
        bytes memory signatures = _signatures(order);

        vm.expectRevert(InputSettlerBase.NoDestination.selector);
        hookless.finalise(order, signatures, _solveParams(bytes32(uint256(1) << 160), NOW));
        assertEq(theCompact.balanceOf(solver, order.inputs[0][0]), AMOUNT);
    }

    function test_finalise_to_owner_revert_twice() external {
        StandardOrder memory order = _order();
        bytes memory signatures = _signatures(order);
        hookless.finalise(order, signatures, _solveParams(NOW));

        vm.expectRevert(InputSettlerCompact.AlreadyClaimed.selector);
        hookless.finalise(order, signatures, _solveParams(NOW));
        vm.expectRevert(InputSettlerCompact.AlreadyClaimed.selector);
        _finalise(order, recipientId);
    }

    // --- Order shape --- //

    /// @dev Any number of inputs and outputs, as in InputSettlerCompact. Every input is paid to the order owner.
    function test_finalise_multiple_inputs_and_outputs() external {
        StandardOrder memory order = _order();
        MockERC20 other20 = new MockERC20("Other", "OTH", 18);
        uint256 otherId20 = _deposit(solver, address(other20), alwaysOkAllocatorLockTag, AMOUNT / 2);
        uint256[2][] memory inputs = new uint256[2][](2);
        inputs[0] = order.inputs[0];
        inputs[1] = [otherId20, AMOUNT / 2];
        order.inputs = inputs;
        MandateOutput[] memory outputs = new MandateOutput[](2);
        outputs[0] = order.outputs[0];
        // A copy: the second output differs from the first.
        outputs[1] = abi.decode(abi.encode(order.outputs[0]), (MandateOutput));
        outputs[1].amount += 1;
        order.outputs = outputs;
        assertNotEq(order.outputs[0].amount, order.outputs[1].amount);

        InputSettlerBase.SolveParams[] memory solveParams = new InputSettlerBase.SolveParams[](2);
        solveParams[0] = _solveParams(NOW)[0];
        // Only the solver of the first output owns the order.
        solveParams[1] = _solveParams(otherId, NOW)[0];
        bytes memory signatures = _signatures(order);
        vm.prank(caller);
        hookless.finalise(order, signatures, solveParams, recipientId, hex"");

        assertEq(token.balanceOf(recipient), AMOUNT);
        assertEq(other20.balanceOf(recipient), AMOUNT / 2);
        assertEq(other20.balanceOf(other), 0);
    }

    /// @dev A lock of the native token is withdrawn to the order owner as native value.
    function test_finalise_native_lock() external {
        vm.deal(solver, AMOUNT);
        vm.prank(solver);
        uint256 tokenId = theCompact.depositNative{ value: AMOUNT }(alwaysOkAllocatorLockTag, solver);
        StandardOrder memory order = _order(tokenId, AMOUNT, _context());

        _finalise(order, recipientId);
        assertEq(recipient.balance, AMOUNT);
        assertEq(theCompact.balanceOf(solver, tokenId), 0);
    }

    function test_finalise_revert_user_is_settler() external {
        StandardOrder memory order = _order();
        order.user = address(hookless);

        vm.expectRevert(InputSettlerCompact.UserCannotBeSettler.selector);
        hookless.finalise(order, abi.encode(hex"", hex""), _solveParams(NOW), recipientId, hex"");
    }

    // --- Authorisation of the claim --- //

    /// @dev A compact registered in The Compact needs no signature to be claimed.
    function test_finalise_registered_compact() external {
        StandardOrder memory order = _order();
        bytes32 claimHash = _claimHash(order, address(hookless));

        // A registration for another arbiter is not an authorisation.
        vm.prank(solver);
        theCompact.register(_claimHash(order, inputSettlerCompact), BATCH_COMPACT_MANDATE_TYPEHASH);
        vm.prank(caller);
        vm.expectRevert(abi.encodeWithSignature("InvalidSignature()"));
        hookless.finalise(order, abi.encode(hex"", hex""), _solveParams(NOW), recipientId, hex"");

        vm.prank(solver);
        theCompact.register(claimHash, BATCH_COMPACT_MANDATE_TYPEHASH);
        vm.prank(caller);
        hookless.finalise(order, abi.encode(hex"", hex""), _solveParams(NOW), recipientId, hex"");
        assertEq(token.balanceOf(recipient), AMOUNT);
        assertFalse(theCompact.isRegistered(solver, claimHash, BATCH_COMPACT_MANDATE_TYPEHASH));
    }

    /// @dev A sponsor that is a contract authorises through ERC-1271.
    function test_finalise_erc1271_sponsor() external {
        address wallet = address(new HooklessCompactERC1271Wallet(solver));
        StandardOrder memory order =
            _order(_deposit(wallet, address(token), alwaysOkAllocatorLockTag, AMOUNT), AMOUNT, _context());
        order.user = wallet;
        (, uint256 strangerKey) = makeAddrAndKey("stranger");

        bytes memory signature = _sign(order, strangerKey, address(hookless));
        vm.prank(caller);
        vm.expectRevert(abi.encodeWithSignature("InvalidSignature()"));
        hookless.finalise(order, abi.encode(signature, hex""), _solveParams(NOW), recipientId, hex"");

        signature = _sign(order, solverPrivateKey, address(hookless));
        vm.prank(caller);
        hookless.finalise(order, abi.encode(signature, hex""), _solveParams(NOW), recipientId, hex"");
        assertEq(token.balanceOf(recipient), AMOUNT);
    }

    /// @dev The Compact also lets an emissary of the sponsor verify a claim.
    function test_finalise_emissary_authorisation() external {
        StandardOrder memory order = _order();
        address emissary = address(new HooklessCompactEmissary());
        vm.prank(solver);
        theCompact.assignEmissary(alwaysOkAllocatorLockTag, emissary);

        vm.prank(caller);
        hookless.finalise(order, abi.encode(hex"", hex""), _solveParams(NOW), recipientId, hex"");
        assertEq(token.balanceOf(recipient), AMOUNT);
    }

    /// @dev Nothing is checked before an order is finalised: a lock that was never funded and a nonce the allocator
    /// has consumed only show when The Compact refuses the claim.
    function test_finalise_revert_lock_never_funded_or_nonce_consumed() external {
        uint256 tokenId = toTokenIdOf(address(token), alwaysOkAllocatorLockTag);
        StandardOrder memory unfunded = _order(tokenId, AMOUNT, _context());
        vm.expectRevert(abi.encodeWithSignature("InsufficientBalance()"));
        _finalise(unfunded, recipientId);

        StandardOrder memory order = _order();
        order.nonce = 1;
        uint256[] memory nonces = new uint256[](1);
        nonces[0] = order.nonce;
        vm.prank(alwaysOKAllocator);
        theCompact.consume(nonces);

        vm.expectRevert(abi.encodeWithSignature("InvalidNonce(address,uint256)", alwaysOKAllocator, order.nonce));
        _finalise(order, recipientId);
        assertEq(token.balanceOf(recipient), 0);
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
        order = _order(_deposit(solver, address(token), lockTag, AMOUNT), AMOUNT, _context());
    }

    /// @dev The allocator is called while the order is being claimed. It cannot claim the order it is paying out
    /// again, for the same solver or for another the oracle attests.
    function test_allocator_cannot_finalise_during_claim(
        bool sameSolver
    ) external {
        HooklessCompactReentrantAllocator reentrant = new HooklessCompactReentrantAllocator();
        StandardOrder memory order = _reentrantOrder(reentrant);
        bytes32 nestedSolverId = sameSolver ? recipientId : otherId;
        reentrant.setCall(
            address(hookless),
            abi.encodeCall(
                IInputSettlerCompact.finalise,
                (order, _signatures(order), _solveParams(nestedSolverId, NOW), nestedSolverId, hex"")
            )
        );

        _finalise(order, recipientId);

        assertTrue(reentrant.called());
        assertFalse(reentrant.success());
        assertEq(bytes4(reentrant.returnData()), InputSettlerCompact.AlreadyClaimed.selector);
        assertEq(token.balanceOf(recipient), AMOUNT);
        assertEq(token.balanceOf(other), 0);
    }

    // --- Purchase --- //

    uint64 constant MAX_FEE = 10 ** 16;

    /// @dev Sets the purchase fee through its delay, then returns to NOW.
    function _setPurchaseFee(
        uint64 fee
    ) internal {
        vm.prank(feeOwner);
        hookless.setPurchaseFee(fee);
        vm.warp(block.timestamp + 7 days);
        hookless.applyPurchaseFee();
        vm.warp(NOW);
    }

    function _fee(
        uint256 amount,
        uint64 fee
    ) internal pure returns (uint256) {
        return amount * fee / 10 ** 18;
    }

    /// @dev `purchaser` buys `order` from `solverId`, paying `amount` of `token`.
    function _purchase(
        StandardOrder memory order,
        bytes32 solverId,
        uint256 amount
    ) internal {
        token.mint(purchaser, amount);
        vm.prank(purchaser);
        token.approve(address(hookless), type(uint256).max);
        vm.prank(purchaser);
        hookless.purchaseOrder(order, solverId, purchaser, type(uint256).max);
    }

    /// @dev The purchaser pays the underlying token: the solver less the fee, the owner the fee. Anyone then finalises
    /// the order to the purchaser.
    function test_purchase(
        uint64 fee,
        uint128 amount
    ) external {
        vm.assume(amount != 0);
        fee = uint64(bound(fee, 0, MAX_FEE));
        _setPurchaseFee(fee);
        StandardOrder memory order = _order(_deposit(amount), amount, _context());
        bytes32 orderId = hookless.orderIdentifier(order);
        token.mint(purchaser, amount);
        vm.prank(purchaser);
        token.approve(address(hookless), amount);

        vm.expectEmit(address(hookless));
        emit InputSettlerPurchase.OrderPurchased(orderId, recipientId, purchaser.toIdentifier());
        vm.prank(purchaser);
        hookless.purchaseOrder(order, recipientId, purchaser, type(uint256).max);
        assertEq(token.balanceOf(recipient), uint256(amount) - _fee(amount, fee));
        assertEq(token.balanceOf(feeOwner), _fee(amount, fee));
        assertEq(token.balanceOf(purchaser), 0);

        bytes memory signatures = _signatures(order);
        vm.prank(caller);
        vm.expectRevert(
            abi.encodeWithSelector(
                HooklessInputSettlerCompact.DestinationNotOrderOwner.selector, purchaser.toIdentifier(), recipientId
            )
        );
        hookless.finalise(order, signatures, _solveParams(NOW), recipientId, hex"");

        vm.prank(caller);
        hookless.finalise(order, signatures, _solveParams(NOW), purchaser.toIdentifier(), hex"");
        assertEq(token.balanceOf(purchaser), amount);
        assertEq(token.balanceOf(recipient), uint256(amount) - _fee(amount, fee));
        assertEq(token.balanceOf(feeOwner), _fee(amount, fee));
        assertEq(theCompact.balanceOf(solver, order.inputs[0][0]), 0);
    }

    /// @dev Once the owner is renounced, purchases take no fee.
    function test_purchase_without_owner_takes_no_fee() external {
        _setPurchaseFee(MAX_FEE);
        vm.prank(feeOwner);
        hookless.renounceOwnership();
        StandardOrder memory order = _order();
        _purchase(order, recipientId, AMOUNT);
        assertEq(token.balanceOf(recipient), AMOUNT);
    }

    /// @dev A purchase from another solver than the one credited for the fill does not change the order owner.
    function test_purchase_from_another_solver_is_skipped() external {
        StandardOrder memory order = _order();
        _purchase(order, otherId, AMOUNT);
        assertEq(token.balanceOf(other), AMOUNT);

        _finalise(order, recipientId);
        assertEq(token.balanceOf(recipient), AMOUNT);
        assertEq(token.balanceOf(purchaser), 0);
    }

    function test_purchase_revert_already_purchased() external {
        StandardOrder memory order = _order();
        _purchase(order, recipientId, AMOUNT);

        token.mint(purchaser, AMOUNT);
        vm.prank(purchaser);
        vm.expectRevert(InputSettlerPurchase.AlreadyPurchased.selector);
        hookless.purchaseOrder(order, recipientId, purchaser, type(uint256).max);
        // Another encoding of the same solver is the same purchase.
        vm.prank(purchaser);
        vm.expectRevert(InputSettlerPurchase.AlreadyPurchased.selector);
        hookless.purchaseOrder(order, bytes32(uint256(1) << 160) | recipientId, purchaser, type(uint256).max);
    }

    function test_purchase_revert_invalid() external {
        StandardOrder memory order = _order();
        token.mint(purchaser, AMOUNT);

        vm.startPrank(purchaser);
        token.approve(address(hookless), AMOUNT);
        vm.expectRevert(InputSettlerPurchase.InvalidPurchaser.selector);
        hookless.purchaseOrder(order, recipientId, address(0), type(uint256).max);
        vm.expectRevert(InputSettlerBase.NoDestination.selector);
        hookless.purchaseOrder(order, bytes32(uint256(1) << 160), purchaser, type(uint256).max);
        vm.expectRevert(InputSettlerPurchase.Expired.selector);
        hookless.purchaseOrder(order, recipientId, purchaser, block.timestamp - 1);
        vm.stopPrank();

        // A native lock cannot be bought.
        StandardOrder memory native = _order(uint256(bytes32(alwaysOkAllocatorLockTag)), AMOUNT, _context());
        vm.prank(purchaser);
        vm.expectRevert(InputSettlerCompact.NativeTokenNotSupported.selector);
        hookless.purchaseOrder(native, recipientId, purchaser, type(uint256).max);

        vm.warp(EXPIRES);
        vm.prank(purchaser);
        vm.expectRevert(InputSettlerBase.TimestampPassed.selector);
        hookless.purchaseOrder(order, recipientId, purchaser, type(uint256).max);
    }

    function test_purchase_revert_finalised() external {
        StandardOrder memory order = _order();
        _finalise(order, recipientId);

        vm.prank(purchaser);
        vm.expectRevert(InputSettlerCompact.AlreadyClaimed.selector);
        hookless.purchaseOrder(order, recipientId, purchaser, type(uint256).max);
    }

    function test_signed_purchase_reverts() external {
        StandardOrder memory order = _order();
        OrderPurchase memory orderPurchase = OrderPurchase({
            orderId: hookless.orderIdentifier(order), destination: recipient, callData: hex"", discount: 0, timeToBuy: 0
        });

        vm.prank(purchaser);
        vm.expectRevert(HooklessInputSettlerCompact.SignedPurchaseNotSupported.selector);
        InputSettlerCompact(address(hookless))
            .purchaseOrder(orderPurchase, order, recipientId, purchaser.toIdentifier(), type(uint256).max, hex"");
    }

    /// @dev A purchased order is finalised to the purchaser.
    function test_finalise_to_owner_pays_purchaser() external {
        StandardOrder memory order = _order();
        bytes32 orderId = hookless.orderIdentifier(order);
        _purchase(order, recipientId, AMOUNT);
        bytes memory signatures = _signatures(order);

        vm.expectEmit(address(hookless));
        emit Finalised(orderId, recipientId, purchaser.toIdentifier());
        vm.prank(caller);
        hookless.finalise(order, signatures, _solveParams(NOW));

        assertEq(token.balanceOf(purchaser), AMOUNT);
        assertEq(token.balanceOf(recipient), AMOUNT);
        assertEq(theCompact.balanceOf(solver, order.inputs[0][0]), 0);
    }

    // --- Purchase fee --- //

    function test_purchase_fee_only_owner_with_delay_and_bound() external {
        vm.prank(caller);
        vm.expectRevert(Ownable.Unauthorized.selector);
        hookless.setPurchaseFee(1);

        vm.prank(feeOwner);
        vm.expectRevert(PurchaseFee.PurchaseFeeTooHigh.selector);
        hookless.setPurchaseFee(MAX_FEE + 1);

        vm.prank(feeOwner);
        hookless.setPurchaseFee(MAX_FEE);
        vm.warp(block.timestamp + 7 days - 1);
        vm.expectRevert(PurchaseFee.PurchaseFeeChangeNotReady.selector);
        hookless.applyPurchaseFee();
        assertEq(hookless.purchaseFee(), 0);

        vm.warp(block.timestamp + 1);
        vm.prank(caller);
        hookless.applyPurchaseFee();
        assertEq(hookless.purchaseFee(), MAX_FEE);
    }

    /// @dev Claiming the order from within the payment of its purchase fails the purchase.
    /// forge-config: default.fuzz.runs = 32
    function test_purchase_revert_claimed_during_payment(
        bool beforeTransfer
    ) external {
        HooklessHookERC20 hookToken = new HooklessHookERC20();
        StandardOrder memory order =
            _order(_deposit(solver, address(hookToken), alwaysOkAllocatorLockTag, AMOUNT), AMOUNT, _context());
        hookToken.mint(purchaser, AMOUNT);
        vm.prank(purchaser);
        hookToken.approve(address(hookless), AMOUNT);
        hookToken.setHook(
            address(hookless),
            abi.encodeCall(
                IInputSettlerCompact.finalise,
                (order, _signatures(order), _solveParams(NOW), purchaser.toIdentifier(), hex"")
            ),
            beforeTransfer
        );

        // The purchase is recorded before the payment, so the nested finalise pays the purchaser.
        vm.prank(purchaser);
        vm.expectRevert(InputSettlerCompact.AlreadyClaimed.selector);
        hookless.purchaseOrder(order, recipientId, purchaser, type(uint256).max);
        assertEq(
            uint8(hookless.orderStatus(hookless.orderIdentifier(order))), uint8(InputSettlerCompact.OrderStatus.None)
        );
        assertEq(hookToken.balanceOf(purchaser), AMOUNT);
        assertEq(theCompact.balanceOf(solver, order.inputs[0][0]), AMOUNT);
    }

    // --- Gas --- //

    /// forge-config: default.isolate = true
    function test_finalise_gas() external {
        StandardOrder memory order = _order();
        bytes memory signatures = _signatures(order);

        vm.prank(caller);
        hookless.finalise(order, signatures, _solveParams(NOW), recipientId, hex"");
        vm.snapshotGasLastCall("inputSettler", "hooklessCompactFinalise");
    }

    /// forge-config: default.isolate = true
    function test_finalise_to_owner_gas() external {
        StandardOrder memory order = _order();
        bytes memory signatures = _signatures(order);

        vm.prank(caller);
        hookless.finalise(order, signatures, _solveParams(NOW));
        vm.snapshotGasLastCall("inputSettler", "hooklessCompactFinaliseToOwner");
    }
}
