// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { InputSettlerBase } from "../../../src/input/InputSettlerBase.sol";
import { HooklessInputSettlerCompact } from "../../../src/input/hookless/HooklessInputSettlerCompact.sol";
import { MandateOutput } from "../../../src/input/types/MandateOutputType.sol";
import { StandardOrder } from "../../../src/input/types/StandardOrderType.sol";
import { IHooklessInputSettlerCompact } from "../../../src/interfaces/IHooklessInputSettlerCompact.sol";

import { RefEncodingLib } from "test/util/RefEncodingLib.sol";

import { HooklessCompactERC1271Wallet } from "../../mocks/HooklessCompactERC1271Wallet.sol";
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
        assertEq(uint8(hookless.orderStatus(orderId)), uint8(IHooklessInputSettlerCompact.OrderStatus.None));

        vm.expectEmit(address(hookless));
        emit Finalised(orderId, recipientId, recipientId);
        _finalise(order, recipientId);

        assertEq(token.balanceOf(recipient), AMOUNT);
        assertEq(token.balanceOf(caller), 0);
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
            hookless.finalise(order, signatures, _solveParams(NOW), recipientId);
        }

        vm.expectEmit(address(hookless));
        emit Finalised(orderId, attestedId, attestedId);
        vm.prank(finaliser);
        hookless.finalise(order, signatures, _solveParams(attestedId, NOW), attestedId);

        assertEq(token.balanceOf(attested), balance + AMOUNT);
        assertEq(theCompact.balanceOf(solver, order.inputs[0][0]), 0);
    }

    /// @dev A solver identifier that is not an address is neither truncated into one nor read as an address with a
    /// lock tag. The order cannot be finalised and the lock stays with its sponsor.
    function test_finalise_revert_solver_not_an_address(
        uint96 dirt,
        address account,
        address finaliser
    ) external {
        vm.assume(dirt != 0);
        bytes32 dirtyId = bytes32(uint256(dirt) << 160 | uint160(account));
        // Every fill is attested for every solver.
        StandardOrder memory order = _order();
        uint256 tokenId = order.inputs[0][0];
        bytes memory signatures = _signatures(order);

        vm.startPrank(finaliser);
        vm.expectRevert(abi.encodeWithSelector(HooklessInputSettlerCompact.SolverNotAnAddress.selector, dirtyId));
        hookless.finalise(order, signatures, _solveParams(dirtyId, NOW), dirtyId);
        vm.expectRevert(abi.encodeWithSelector(HooklessInputSettlerCompact.SolverNotAnAddress.selector, dirtyId));
        hookless.finalise(order, signatures, _solveParams(dirtyId, NOW), dirtyId, hex"");
        vm.expectRevert(abi.encodeWithSelector(HooklessInputSettlerCompact.SolverNotAnAddress.selector, bytes32(0)));
        hookless.finalise(order, signatures, _solveParams(bytes32(0), NOW), bytes32(0));

        // The address in the rightmost 20 bytes is not a destination either.
        bytes32 truncatedId = bytes32(uint256(uint160(account)));
        vm.expectRevert(
            abi.encodeWithSelector(HooklessInputSettlerCompact.DestinationNotSolver.selector, dirtyId, truncatedId)
        );
        hookless.finalise(order, signatures, _solveParams(dirtyId, NOW), truncatedId);
        vm.stopPrank();

        assertEq(theCompact.balanceOf(solver, tokenId), AMOUNT);
        assertEq(
            uint8(hookless.orderStatus(hookless.orderIdentifier(order))),
            uint8(IHooklessInputSettlerCompact.OrderStatus.None)
        );
    }

    /// @dev A lock tag of a registered allocator in the leftmost 12 bytes is no exception: the solver is not paid
    /// the resource lock under that tag. Once the order has expired the sponsor takes its tokens out of the lock.
    function test_finalise_revert_solver_with_lock_tag() external {
        StandardOrder memory order = _order();
        uint256 tokenId = order.inputs[0][0];
        bytes memory signatures = _signatures(order);
        bytes32 tagged = _withLockTag(alwaysOkAllocatorLockTag, recipient);

        vm.expectRevert(abi.encodeWithSelector(HooklessInputSettlerCompact.SolverNotAnAddress.selector, tagged));
        hookless.finalise(order, signatures, _solveParams(tagged, NOW), tagged);
        vm.prank(recipient);
        vm.expectRevert(abi.encodeWithSelector(HooklessInputSettlerCompact.SolverNotAnAddress.selector, tagged));
        hookless.finalise(order, signatures, _solveParams(tagged, NOW), tagged);
        assertEq(theCompact.balanceOf(recipient, tokenId), 0);

        vm.warp(EXPIRES);
        vm.prank(solver);
        uint256 withdrawableAt = theCompact.enableForcedWithdrawal(tokenId);
        vm.warp(withdrawableAt);
        vm.prank(solver);
        theCompact.forcedWithdrawal(tokenId, solver, AMOUNT);
        assertEq(token.balanceOf(solver), AMOUNT);
        assertEq(token.balanceOf(recipient), 0);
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
        hookless.finalise(order, signatures, solveParams, recipientId);

        solveParams = _solveParams(otherId, NOW);
        vm.expectRevert(HooklessCompactOracle.NotProven.selector);
        hookless.finalise(order, signatures, solveParams, recipientId);
        // Naming oneself as the solver pays nobody the oracle has not attested.
        vm.prank(other);
        vm.expectRevert(HooklessCompactOracle.NotProven.selector);
        hookless.finalise(order, signatures, solveParams, otherId);

        _finalise(order, recipientId);
        assertEq(token.balanceOf(recipient), AMOUNT);
    }

    function test_finalise_revert_wrong_destination(
        bytes32 destination
    ) external {
        vm.assume(destination != recipientId);
        StandardOrder memory order = _order();
        bytes memory signatures = _signatures(order);

        vm.expectRevert(
            abi.encodeWithSelector(HooklessInputSettlerCompact.DestinationNotSolver.selector, recipientId, destination)
        );
        hookless.finalise(order, signatures, _solveParams(NOW), destination);
    }

    /// @dev A lock tag cannot be added to the attested solver: it is always paid the token.
    function test_finalise_revert_destination_with_lock_tag() external {
        StandardOrder memory order = _order();
        bytes memory signatures = _signatures(order);

        vm.expectRevert(
            abi.encodeWithSelector(
                HooklessInputSettlerCompact.DestinationNotSolver.selector,
                recipientId,
                _withLockTag(alwaysOkAllocatorLockTag, recipient)
            )
        );
        hookless.finalise(order, signatures, _solveParams(NOW), _withLockTag(alwaysOkAllocatorLockTag, recipient));
    }

    /// @dev The overload with the standard settler's signature finalises like the one without a call.
    function test_finalise_with_empty_call() external {
        HooklessCompactOracle oracle = new HooklessCompactOracle();
        StandardOrder memory order = _order();
        order.inputOracle = address(oracle);
        bytes32 orderId = hookless.orderIdentifier(order);
        MandateOutput memory output = order.outputs[0];
        bytes memory signatures = _signatures(order);

        vm.prank(caller);
        vm.expectRevert(HooklessCompactOracle.NotProven.selector);
        hookless.finalise(order, signatures, _solveParams(NOW), recipientId, hex"");

        oracle.prove(
            output.chainId,
            output.oracle,
            output.settler,
            keccak256(RefEncodingLib.encodeFillDescriptionMemory(recipientId, orderId, NOW, output))
        );
        vm.expectEmit(address(hookless));
        emit Finalised(orderId, recipientId, recipientId);
        vm.prank(caller);
        hookless.finalise(order, signatures, _solveParams(NOW), recipientId, hex"");

        assertEq(token.balanceOf(recipient), AMOUNT);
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
        hookless.finalise(order, signatures, _solveParams(filledAt), recipientId);

        // A fill at the deadline is in time.
        hookless.finalise(order, signatures, _solveParams(FILL_DEADLINE), recipientId);
    }

    function test_finalise_revert_solve_params_length() external {
        StandardOrder memory order = _order();
        bytes memory signatures = _signatures(order);

        vm.expectRevert(InputSettlerBase.InvalidTimestampLength.selector);
        hookless.finalise(order, signatures, new InputSettlerBase.SolveParams[](0), recipientId);

        vm.expectRevert(InputSettlerBase.InvalidTimestampLength.selector);
        hookless.finalise(order, signatures, new InputSettlerBase.SolveParams[](2), recipientId);
    }

    function test_finalise_revert_twice() external {
        StandardOrder memory order = _order();
        _finalise(order, recipientId);

        vm.expectRevert(HooklessInputSettlerCompact.AlreadyClaimed.selector);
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
        hookless.finalise(order, signatures, _solveParams(NOW), recipientId);
    }

    /// @dev A compact signed for the standard settler cannot be claimed through the hookless settler.
    function test_finalise_revert_signature_for_other_arbiter() external {
        StandardOrder memory order = _order();
        bytes memory signatures = abi.encode(_sign(order, solverPrivateKey, inputSettlerCompact), hex"");

        vm.expectRevert(abi.encodeWithSignature("InvalidSignature()"));
        hookless.finalise(order, signatures, _solveParams(NOW), recipientId);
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
        hookless.finalise(order, abi.encode(sponsorSignature, hex""), _solveParams(NOW), recipientId);

        hookless.finalise(order, abi.encode(sponsorSignature, allocatorData), _solveParams(NOW), recipientId);
        assertEq(token.balanceOf(recipient), AMOUNT);
    }

    /// @dev The Compact accepts a claim while block.timestamp < expires.
    function test_finalise_expiry_boundary() external {
        StandardOrder memory order = _order();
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
        hookless.finalise(order, abi.encode(hex"", hex""), _solveParams(NOW), recipientId, hex"");
    }

    function test_revert_not_single_input() external {
        StandardOrder memory order = _order();
        uint256[2] memory input = order.inputs[0];

        order.inputs = new uint256[2][](0);
        _expectShapeRevert(order, abi.encodeWithSelector(HooklessInputSettlerCompact.NotSingleInput.selector, 0));

        order.inputs = new uint256[2][](2);
        order.inputs[0] = input;
        order.inputs[1] = input;
        _expectShapeRevert(order, abi.encodeWithSelector(HooklessInputSettlerCompact.NotSingleInput.selector, 2));
    }

    function test_revert_not_single_output() external {
        StandardOrder memory order = _order();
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
        StandardOrder memory order = _order(uint256(bytes32(lockTag)), AMOUNT, _context());
        _expectShapeRevert(order, abi.encodeWithSelector(HooklessInputSettlerCompact.NativeTokenNotSupported.selector));
    }

    function test_revert_user_is_settler() external {
        StandardOrder memory order = _order();
        order.user = address(hookless);
        _expectShapeRevert(order, abi.encodeWithSelector(HooklessInputSettlerCompact.UserCannotBeSettler.selector));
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
        hookless.finalise(order, abi.encode(hex"", hex""), _solveParams(NOW), recipientId);

        vm.prank(solver);
        theCompact.register(claimHash, BATCH_COMPACT_MANDATE_TYPEHASH);
        vm.prank(caller);
        hookless.finalise(order, abi.encode(hex"", hex""), _solveParams(NOW), recipientId);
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
        hookless.finalise(order, abi.encode(signature, hex""), _solveParams(NOW), recipientId);

        signature = _sign(order, solverPrivateKey, address(hookless));
        vm.prank(caller);
        hookless.finalise(order, abi.encode(signature, hex""), _solveParams(NOW), recipientId);
        assertEq(token.balanceOf(recipient), AMOUNT);
    }

    /// @dev The Compact also lets an emissary of the sponsor verify a claim.
    function test_finalise_emissary_authorisation() external {
        StandardOrder memory order = _order();
        address emissary = address(new HooklessCompactEmissary());
        vm.prank(solver);
        theCompact.assignEmissary(alwaysOkAllocatorLockTag, emissary);

        vm.prank(caller);
        hookless.finalise(order, abi.encode(hex"", hex""), _solveParams(NOW), recipientId);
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
                IFinalise.finalise, (order, _signatures(order), _solveParams(nestedSolverId, NOW), nestedSolverId)
            )
        );

        _finalise(order, recipientId);

        assertTrue(reentrant.called());
        assertFalse(reentrant.success());
        assertEq(bytes4(reentrant.returnData()), HooklessInputSettlerCompact.AlreadyClaimed.selector);
        assertEq(token.balanceOf(recipient), AMOUNT);
        assertEq(token.balanceOf(other), 0);
    }

    // --- Gas --- //

    /// @dev Anyone finalises: the token is withdrawn to the attested solver and the fallback is checked for.
    /// forge-config: default.isolate = true
    function test_finalise_gas() external {
        StandardOrder memory order = _order();
        bytes memory signatures = _signatures(order);

        vm.prank(caller);
        hookless.finalise(order, signatures, _solveParams(NOW), recipientId);
        vm.snapshotGasLastCall("inputSettler", "hooklessCompactFinalise");
    }

    /// @dev The solver finalises: the fallback is the solver's to accept, so it is not checked for.
    /// forge-config: default.isolate = true
    function test_finalise_by_solver_gas() external {
        StandardOrder memory order = _order();
        bytes memory signatures = _signatures(order);

        vm.prank(recipient);
        hookless.finalise(order, signatures, _solveParams(NOW), recipientId);
        vm.snapshotGasLastCall("inputSettler", "hooklessCompactFinaliseBySolver");
    }
}
