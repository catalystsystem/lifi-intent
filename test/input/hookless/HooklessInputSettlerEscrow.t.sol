// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { ReentrancyGuardTransient } from "openzeppelin/utils/ReentrancyGuardTransient.sol";

import { InputSettlerBase } from "../../../src/input/InputSettlerBase.sol";
import { HooklessInputSettlerEscrow } from "../../../src/input/hookless/HooklessInputSettlerEscrow.sol";
import { MandateOutput } from "../../../src/input/types/MandateOutputType.sol";
import { StandardOrder } from "../../../src/input/types/StandardOrderType.sol";
import { IHooklessInputSettlerEscrow } from "../../../src/interfaces/IHooklessInputSettlerEscrow.sol";
import { IInputSettlerEscrow } from "../../../src/interfaces/IInputSettlerEscrow.sol";
import { LibAddress } from "../../../src/libs/LibAddress.sol";
import { MandateOutputEncodingLib } from "../../../src/libs/MandateOutputEncodingLib.sol";

import { HooklessFeeOnTransferERC20, HooklessHookERC20 } from "../../mocks/HooklessEscrowMocks.sol";
import { MockERC20 } from "../../mocks/MockERC20.sol";
import { InputSettlerEscrowTestBase } from "../escrow/InputSettlerEscrow.base.t.sol";

/// @dev `finalise` without a call. It shares its name with the overload that takes one, which is
/// `IInputSettlerEscrow.finalise`, so each needs an interface that declares only it to be named.
interface IFinalise {
    function finalise(
        StandardOrder calldata order,
        InputSettlerBase.SolveParams[] calldata solveParams,
        bytes32 destination
    ) external;
}

/// @dev Exposes the Permit2 address the settler collects through.
contract HooklessInputSettlerEscrowExposed is HooklessInputSettlerEscrow {
    constructor() HooklessInputSettlerEscrow(0) { }

    function exposedPermit2() external pure returns (address) {
        return address(_PERMIT2());
    }
}

/**
 * @dev `solver` is `order.user`: it escrows the input and is refunded. `recipient` is who the input oracle credits
 * for the fill of the order's output, the solver in the settler's terms, and is paid the input. The test contract is
 * an input oracle that attests only what `_attest` registered. `alwaysYesOracle` attests every fill for every solver.
 */
contract HooklessInputSettlerEscrowTest is InputSettlerEscrowTestBase {
    using LibAddress for address;

    uint32 constant MIN_PROOF_WINDOW = 6 hours;
    uint256 constant AMOUNT = 1e18;

    bytes32 constant BITCOIN_ORACLE = bytes32(uint256(uint160(0x00000000000000000000000000000000000B17C0)));
    /// @dev 0xBC in the 20th byte from the right of the first 30 bytes, then 1 confirmation and the address type.
    bytes32 constant BITCOIN_TOKEN = 0x000000000000000000000000BC00000000000000000000000000000000000103;

    HooklessInputSettlerEscrow settler;

    address recipient = makeAddr("recipient");
    address anyone = makeAddr("anyone");
    bytes32 recipientId;

    uint32 fillDeadline;
    uint32 expires;

    function setUp() public override {
        super.setUp();
        settler = new HooklessInputSettlerEscrow(MIN_PROOF_WINDOW);
        recipientId = recipient.toIdentifier();

        fillDeadline = uint32(vm.getBlockTimestamp()) + 1 hours;
        expires = fillDeadline + MIN_PROOF_WINDOW;

        vm.prank(solver);
        token.approve(permit2, type(uint256).max);
    }

    // --- Helpers --- //

    /// @dev The context of an output of the Bitcoin oracle whose fill is credited to `account`. The settler does not
    /// read it.
    function _context(
        address account
    ) internal pure returns (bytes memory) {
        return abi.encodePacked(bytes1(0xef), account.toIdentifier());
    }

    function _order(
        address inputToken,
        uint256 amount,
        address inputOracle
    ) internal view returns (StandardOrder memory order) {
        MandateOutput[] memory outputs = new MandateOutput[](1);
        outputs[0] = MandateOutput({
            oracle: BITCOIN_ORACLE,
            settler: BITCOIN_ORACLE,
            chainId: 8453,
            token: BITCOIN_TOKEN,
            amount: 50_000,
            recipient: keccak256("bitcoin script"),
            callbackData: hex"",
            context: _context(recipient)
        });
        uint256[2][] memory inputs = new uint256[2][](1);
        inputs[0] = [uint256(uint160(inputToken)), amount];

        order = StandardOrder({
            user: solver,
            nonce: 0,
            originChainId: block.chainid,
            expires: expires,
            fillDeadline: fillDeadline,
            inputOracle: inputOracle,
            inputs: inputs,
            outputs: outputs
        });
    }

    /// @dev An order that every fill is attested for.
    function _order(
        uint256 amount
    ) internal view returns (StandardOrder memory) {
        return _order(address(token), amount, alwaysYesOracle);
    }

    function _fund(
        MockERC20 inputToken,
        address account,
        uint256 amount
    ) internal {
        inputToken.mint(account, amount);
        vm.prank(account);
        inputToken.approve(address(settler), type(uint256).max);
    }

    function _open(
        StandardOrder memory order
    ) internal returns (bytes32 orderId) {
        _fund(MockERC20(address(uint160(order.inputs[0][0]))), solver, order.inputs[0][1]);
        vm.prank(solver);
        settler.open(order);
        orderId = settler.orderIdentifier(order);
    }

    function _solveParams(
        bytes32 solverId,
        uint32 timestamp
    ) internal pure returns (InputSettlerBase.SolveParams[] memory solveParams) {
        solveParams = new InputSettlerBase.SolveParams[](1);
        solveParams[0] = InputSettlerBase.SolveParams({ timestamp: timestamp, solver: solverId });
    }

    /// @dev The fill is attested with `recipient` as its solver.
    function _solveParams() internal view returns (InputSettlerBase.SolveParams[] memory) {
        return _solveParams(recipientId, fillDeadline);
    }

    /// @dev Makes the test contract, as input oracle, attest a fill of the order's output.
    function _attest(
        StandardOrder memory order,
        bytes32 solverId,
        uint32 timestamp
    ) internal {
        MandateOutput memory output = order.outputs[0];
        bytes32 payloadHash = MandateOutputEncodingLib.hashFillDescriptionMemory(
            solverId, settler.orderIdentifier(order), timestamp, output
        );
        _validProofSeries[abi.encodePacked(output.chainId, output.oracle, output.settler, payloadHash)] = true;
    }

    function _permit2Signature(
        address spender,
        StandardOrder memory order
    ) internal returns (bytes memory signature) {
        address standardSettler = inputSettlerEscrow;
        inputSettlerEscrow = spender;
        signature = abi.encodePacked(bytes1(0x00), getPermit2Signature(solverPrivateKey, order));
        inputSettlerEscrow = standardSettler;
    }

    function _3009Signature(
        address receiver,
        StandardOrder memory order
    ) internal view returns (bytes memory) {
        return abi.encodePacked(bytes1(0x01), get3009Signature(solverPrivateKey, receiver, 0, order));
    }

    function _status(
        StandardOrder memory order
    ) internal view returns (IHooklessInputSettlerEscrow.OrderStatus) {
        return settler.orderStatus(settler.orderIdentifier(order));
    }

    function _assertStatus(
        StandardOrder memory order,
        IHooklessInputSettlerEscrow.OrderStatus status
    ) internal view {
        assertEq(uint8(_status(order)), uint8(status));
    }

    /// @dev Every open path reverts with `err` (any revert if empty) and moves no funds.
    function _assertOpenReverts(
        StandardOrder memory order,
        bytes memory err
    ) internal {
        token.mint(solver, AMOUNT);
        vm.startPrank(solver);
        token.approve(address(settler), type(uint256).max);

        _expectRevert(err);
        settler.open(order);
        _expectRevert(err);
        settler.openFor(order, solver, hex"");
        // The order is rejected before a signature is read.
        _expectRevert(err);
        settler.openFor(order, solver, abi.encodePacked(bytes1(0x00), new bytes(65)));
        _expectRevert(err);
        settler.openFor(order, solver, abi.encodePacked(bytes1(0x01), new bytes(65)));
        vm.stopPrank();

        assertEq(token.balanceOf(solver), AMOUNT);
        assertEq(token.balanceOf(address(settler)), 0);
        _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.None);
        token.burn(solver, AMOUNT);
    }

    function _expectRevert(
        bytes memory err
    ) internal {
        if (err.length == 0) vm.expectRevert();
        else vm.expectRevert(err);
    }

    // --- Deployment --- //

    function test_constructor() external {
        assertEq(settler.MIN_PROOF_WINDOW(), MIN_PROOF_WINDOW);
        assertEq(
            settler.DOMAIN_SEPARATOR(),
            keccak256(
                abi.encode(
                    keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                    keccak256("OIFHooklessEscrow"),
                    keccak256("1"),
                    block.chainid,
                    address(settler)
                )
            )
        );
        assertEq(new HooklessInputSettlerEscrowExposed().exposedPermit2(), permit2);
    }

    /// forge-config: default.fuzz.runs = 1000
    function test_order_identifier(
        StandardOrder memory order
    ) external view {
        bytes memory packedInputs;
        for (uint256 i; i < order.inputs.length; ++i) {
            packedInputs = abi.encodePacked(packedInputs, order.inputs[i][0], order.inputs[i][1]);
        }
        assertEq(
            settler.orderIdentifier(order),
            keccak256(
                abi.encodePacked(
                    block.chainid,
                    address(settler),
                    order.user,
                    order.nonce,
                    order.expires,
                    order.fillDeadline,
                    order.inputOracle,
                    keccak256(packedInputs),
                    abi.encode(order.outputs)
                )
            )
        );
    }

    /// @dev Same order, same formula: the identifier differs from the standard settler's only by the settler address.
    function test_order_identifier_is_bound_to_the_settler() external view {
        StandardOrder memory order = _order(AMOUNT);
        assertNotEq(settler.orderIdentifier(order), IInputSettlerEscrow(inputSettlerEscrow).orderIdentifier(order));
    }

    // --- Open --- //

    function test_open(
        uint128 amount
    ) external {
        StandardOrder memory order = _order(amount);
        bytes32 orderId = settler.orderIdentifier(order);
        _fund(token, solver, amount);

        vm.expectEmit();
        emit HooklessInputSettlerEscrow.Open(orderId, order);
        vm.prank(solver);
        settler.open(order);

        assertEq(token.balanceOf(solver), 0);
        assertEq(token.balanceOf(address(settler)), amount);
        _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Deposited);
    }

    /// @dev Anyone may escrow the input of an order. It is still refunded to `order.user`.
    function test_open_by_third_party() external {
        StandardOrder memory order = _order(AMOUNT);
        _fund(token, anyone, AMOUNT);

        vm.prank(anyone);
        settler.open(order);
        assertEq(token.balanceOf(anyone), 0);

        vm.warp(uint256(expires) + 1);
        settler.refund(order);
        assertEq(token.balanceOf(solver), AMOUNT);
    }

    function test_open_for_sponsor(
        uint128 amount
    ) external {
        StandardOrder memory order = _order(amount);
        _fund(token, solver, amount);

        vm.expectEmit();
        emit HooklessInputSettlerEscrow.Open(settler.orderIdentifier(order), order);
        vm.prank(solver);
        settler.openFor(order, solver, hex"");

        assertEq(token.balanceOf(solver), 0);
        assertEq(token.balanceOf(address(settler)), amount);
        _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Deposited);
    }

    /// forge-config: default.fuzz.runs = 1000
    function test_open_for_permit2(
        uint128 amount,
        uint256 nonce
    ) external {
        StandardOrder memory order = _order(amount);
        order.nonce = nonce;
        token.mint(solver, amount);
        bytes memory signature = _permit2Signature(address(settler), order);

        vm.expectEmit();
        emit HooklessInputSettlerEscrow.Open(settler.orderIdentifier(order), order);
        vm.prank(anyone);
        settler.openFor(order, solver, signature);

        assertEq(token.balanceOf(solver), 0);
        assertEq(token.balanceOf(address(settler)), amount);
        _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Deposited);
    }

    /// @dev The settler is the Permit2 spender: a signature made for the standard settler opens there and not here.
    function test_open_for_permit2_revert_signed_for_standard_settler() external {
        StandardOrder memory order = _order(AMOUNT);
        token.mint(solver, AMOUNT);
        bytes memory signature = _permit2Signature(inputSettlerEscrow, order);

        vm.prank(anyone);
        vm.expectRevert(InputSettlerBase.InvalidSigner.selector); // Permit2's error of the same name.
        settler.openFor(order, solver, signature);
        assertEq(token.balanceOf(solver), AMOUNT);
        _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.None);

        vm.prank(anyone);
        IInputSettlerEscrow(inputSettlerEscrow).openFor(order, solver, signature);
        assertEq(token.balanceOf(inputSettlerEscrow), AMOUNT);
    }

    /// @dev The signature covers the order's output: it does not open an order with another context.
    function test_open_for_permit2_revert_other_order() external {
        StandardOrder memory order = _order(AMOUNT);
        token.mint(solver, AMOUNT);
        bytes memory signature = _permit2Signature(address(settler), order);

        order.outputs[0].context = _context(anyone);
        vm.prank(anyone);
        vm.expectRevert(InputSettlerBase.InvalidSigner.selector);
        settler.openFor(order, solver, signature);
    }

    /// forge-config: default.fuzz.runs = 1000
    function test_open_for_3009(
        uint128 amount,
        uint256 nonce
    ) external {
        StandardOrder memory order = _order(amount);
        order.nonce = nonce;
        token.mint(solver, amount);
        bytes memory signature = _3009Signature(address(settler), order);

        vm.expectEmit();
        emit HooklessInputSettlerEscrow.Open(settler.orderIdentifier(order), order);
        vm.prank(anyone);
        settler.openFor(order, solver, signature);

        assertEq(token.balanceOf(solver), 0);
        assertEq(token.balanceOf(address(settler)), amount);
        _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Deposited);
    }

    /// @dev The authorization names the receiver and, as its nonce, the order identifier.
    function test_open_for_3009_revert_signed_for_standard_settler() external {
        StandardOrder memory order = _order(AMOUNT);
        token.mint(solver, AMOUNT);
        bytes memory signature = _3009Signature(inputSettlerEscrow, order);

        vm.prank(anyone);
        vm.expectRevert("Signature invalid");
        settler.openFor(order, solver, signature);
        assertEq(token.balanceOf(solver), AMOUNT);
    }

    /// @dev With a single input there is a single signature: the standard settler's array encoding is not read.
    function test_open_for_3009_revert_array_encoded() external {
        StandardOrder memory order = _order(AMOUNT);
        token.mint(solver, AMOUNT);
        bytes[] memory signatures = new bytes[](1);
        signatures[0] = get3009Signature(solverPrivateKey, address(settler), 0, order);

        vm.prank(anyone);
        vm.expectRevert("Signature invalid");
        settler.openFor(order, solver, abi.encodePacked(bytes1(0x01), abi.encode(signatures)));
    }

    function test_open_for_revert_signature_not_supported() external {
        StandardOrder memory order = _order(AMOUNT);
        _fund(token, solver, AMOUNT);

        // Only the sponsor opens without a signature.
        vm.prank(anyone);
        vm.expectRevert(abi.encodeWithSelector(HooklessInputSettlerEscrow.SignatureNotSupported.selector, bytes1(0xff)));
        settler.openFor(order, solver, hex"");

        vm.prank(solver);
        vm.expectRevert(abi.encodeWithSelector(HooklessInputSettlerEscrow.SignatureNotSupported.selector, bytes1(0x02)));
        settler.openFor(order, solver, hex"02");
    }

    function test_open_revert_already_opened() external {
        StandardOrder memory order = _order(AMOUNT);
        _open(order);
        token.mint(solver, AMOUNT);
        bytes memory permit2Signature = _permit2Signature(address(settler), order);

        vm.startPrank(solver);
        vm.expectRevert(HooklessInputSettlerEscrow.InvalidOrderStatus.selector);
        settler.open(order);
        vm.expectRevert(HooklessInputSettlerEscrow.InvalidOrderStatus.selector);
        settler.openFor(order, solver, hex"");
        vm.expectRevert(HooklessInputSettlerEscrow.InvalidOrderStatus.selector);
        settler.openFor(order, solver, permit2Signature);
        vm.stopPrank();
        assertEq(token.balanceOf(address(settler)), AMOUNT);
    }

    // --- Open: order validation --- //

    /// @dev The settler counts the outputs of an order and does not read them: whatever the output's context and
    /// callback data, the order is opened, and it is finalised to whoever the input oracle credits.
    /// forge-config: default.fuzz.runs = 1000
    function test_open_does_not_read_the_output(
        MandateOutput memory output
    ) external {
        StandardOrder memory order = _order(address(token), AMOUNT, address(this));
        order.outputs[0] = output;
        bytes32 orderId = settler.orderIdentifier(order);
        _fund(token, solver, AMOUNT);

        vm.expectEmit();
        emit HooklessInputSettlerEscrow.Open(orderId, order);
        vm.prank(solver);
        settler.open(order);
        _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Deposited);

        _attest(order, recipientId, fillDeadline);
        vm.prank(anyone);
        settler.finalise(order, _solveParams(), recipientId);
        assertEq(token.balanceOf(recipient), AMOUNT);
    }

    /// @dev Contexts no oracle of this repository would accept, and callback data, through every way to open.
    function test_open_with_arbitrary_context_and_callback_data() external {
        bytes[5] memory contexts = [
            bytes(hex""),
            hex"00",
            hex"b1",
            abi.encodePacked(bytes1(0xef), bytes32(0)),
            abi.encodePacked(keccak256("not a context"), keccak256("of any oracle"))
        ];
        token.mint(solver, 4 * contexts.length * AMOUNT);
        vm.prank(solver);
        token.approve(address(settler), type(uint256).max);

        for (uint256 i; i < contexts.length; ++i) {
            StandardOrder memory order = _order(AMOUNT);
            order.outputs[0].context = contexts[i];
            order.outputs[0].callbackData = abi.encodePacked("callback data the settler never sends", i);

            order.nonce = 4 * i;
            vm.prank(solver);
            settler.open(order);
            _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Deposited);

            order.nonce = 4 * i + 1;
            vm.prank(solver);
            settler.openFor(order, solver, hex"");
            _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Deposited);

            order.nonce = 4 * i + 2;
            bytes memory signature = _permit2Signature(address(settler), order);
            vm.prank(anyone);
            settler.openFor(order, solver, signature);
            _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Deposited);

            order.nonce = 4 * i + 3;
            signature = _3009Signature(address(settler), order);
            vm.prank(anyone);
            settler.openFor(order, solver, signature);
            _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Deposited);
        }
        assertEq(token.balanceOf(address(settler)), 4 * contexts.length * AMOUNT);
        assertEq(token.balanceOf(solver), 0);
    }

    function test_open_revert_two_outputs() external {
        StandardOrder memory order = _order(AMOUNT);
        MandateOutput[] memory outputs = new MandateOutput[](2);
        outputs[0] = order.outputs[0];
        outputs[1] = order.outputs[0];
        order.outputs = outputs;
        _assertOpenReverts(order, abi.encodeWithSelector(HooklessInputSettlerEscrow.NotSingleOutput.selector, 2));
    }

    function test_open_revert_no_outputs() external {
        StandardOrder memory order = _order(AMOUNT);
        order.outputs = new MandateOutput[](0);
        _assertOpenReverts(order, abi.encodeWithSelector(HooklessInputSettlerEscrow.NotSingleOutput.selector, 0));
    }

    function test_open_revert_two_inputs() external {
        StandardOrder memory order = _order(AMOUNT);
        uint256[2][] memory inputs = new uint256[2][](2);
        inputs[0] = [uint256(uint160(address(token))), AMOUNT / 2];
        inputs[1] = [uint256(uint160(address(anotherToken))), AMOUNT / 2];
        order.inputs = inputs;
        _assertOpenReverts(order, abi.encodeWithSelector(HooklessInputSettlerEscrow.NotSingleInput.selector, 2));
    }

    function test_open_revert_no_inputs() external {
        StandardOrder memory order = _order(AMOUNT);
        order.inputs = new uint256[2][](0);
        _assertOpenReverts(order, abi.encodeWithSelector(HooklessInputSettlerEscrow.NotSingleInput.selector, 0));
    }

    function test_open_revert_native_input() external {
        StandardOrder memory order = _order(address(0), AMOUNT, alwaysYesOracle);
        _assertOpenReverts(order, abi.encodeWithSelector(HooklessInputSettlerEscrow.NativeTokenNotSupported.selector));
    }

    function test_open_revert_dirty_token(
        uint96 dirt
    ) external {
        vm.assume(dirt != 0);
        StandardOrder memory order = _order(AMOUNT);
        order.inputs[0][0] = uint256(dirt) << 160 | uint160(address(token));
        _assertOpenReverts(order, abi.encodeWithSelector(LibAddress.HasDirtyBits.selector));
    }

    function test_open_revert_token_without_code() external {
        StandardOrder memory order = _order(makeAddr("not a token"), AMOUNT, alwaysYesOracle);
        _assertOpenReverts(order, hex"");
    }

    function test_open_proof_window() external {
        StandardOrder memory order = _order(AMOUNT);
        order.expires = fillDeadline + MIN_PROOF_WINDOW - 1;
        _assertOpenReverts(
            order,
            abi.encodeWithSelector(
                HooklessInputSettlerEscrow.ProofWindowTooShort.selector, MIN_PROOF_WINDOW, MIN_PROOF_WINDOW - 1
            )
        );

        order.expires = fillDeadline + MIN_PROOF_WINDOW;
        _open(order);
        _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Deposited);
    }

    function test_open_revert_fill_deadline_after_expiry() external {
        StandardOrder memory order = _order(AMOUNT);
        order.expires = fillDeadline - 1;
        _assertOpenReverts(
            order,
            abi.encodeWithSelector(InputSettlerBase.FillDeadlineAfterExpiry.selector, fillDeadline, fillDeadline - 1)
        );
    }

    function test_open_revert_fill_deadline_passed() external {
        StandardOrder memory order = _order(AMOUNT);
        vm.warp(fillDeadline);
        _assertOpenReverts(order, abi.encodeWithSelector(InputSettlerBase.TimestampPassed.selector));
    }

    function test_open_revert_wrong_chain() external {
        StandardOrder memory order = _order(AMOUNT);
        order.originChainId = block.chainid + 1;
        _assertOpenReverts(
            order, abi.encodeWithSelector(InputSettlerBase.WrongChain.selector, block.chainid + 1, block.chainid)
        );
    }

    function test_open_revert_user_is_zero() external {
        StandardOrder memory order = _order(AMOUNT);
        order.user = address(0);
        _assertOpenReverts(order, abi.encodeWithSelector(InputSettlerBase.UserIsZero.selector));
    }

    // --- Open: balance check --- //

    function test_open_revert_fee_on_transfer() external {
        HooklessFeeOnTransferERC20 feeToken = new HooklessFeeOnTransferERC20();
        StandardOrder memory order = _order(address(feeToken), AMOUNT, alwaysYesOracle);
        _fund(feeToken, solver, AMOUNT);
        vm.prank(solver);
        feeToken.approve(permit2, type(uint256).max);
        bytes memory balanceDelta = abi.encodeWithSelector(
            HooklessInputSettlerEscrow.InvalidBalanceDelta.selector, AMOUNT, AMOUNT - AMOUNT / 100
        );

        vm.prank(solver);
        vm.expectRevert(balanceDelta);
        settler.open(order);

        vm.prank(solver);
        vm.expectRevert(balanceDelta);
        settler.openFor(order, solver, hex"");

        bytes memory signature = _permit2Signature(address(settler), order);
        vm.prank(anyone);
        vm.expectRevert(balanceDelta);
        settler.openFor(order, solver, signature);

        signature = _3009Signature(address(settler), order);
        vm.prank(anyone);
        vm.expectRevert(balanceDelta);
        settler.openFor(order, solver, signature);

        assertEq(feeToken.balanceOf(solver), AMOUNT);
        assertEq(feeToken.balanceOf(address(settler)), 0);
        _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.None);
    }

    // --- Finalise --- //

    /// @dev Anyone finalises. The solver the input oracle attested is paid the whole input, whoever calls.
    function test_finalise(
        uint128 amount,
        address caller,
        uint32 fillTime
    ) external {
        vm.assume(caller != recipient && caller != address(settler));
        fillTime = uint32(bound(fillTime, 0, fillDeadline));
        StandardOrder memory order = _order(address(token), amount, address(this));
        bytes32 orderId = _open(order);
        _attest(order, recipientId, fillTime);
        uint256 callerBalance = token.balanceOf(caller);

        vm.expectEmit();
        emit InputSettlerBase.Finalised(orderId, recipientId, recipientId);
        vm.prank(caller);
        settler.finalise(order, _solveParams(recipientId, fillTime), recipientId);

        assertEq(token.balanceOf(recipient), amount);
        assertEq(token.balanceOf(caller), callerBalance);
        assertEq(token.balanceOf(address(settler)), 0);
        _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Claimed);
    }

    /// @dev Who is paid is whoever the oracle attested, not anyone the order's output names: the settler does not
    /// read the output.
    function test_finalise_pays_the_attested_solver(
        address attested,
        address caller
    ) external {
        vm.assume(attested != address(0) && attested != address(settler) && attested != solver);
        bytes32 attestedId = attested.toIdentifier();
        // The context of the output names `recipient`.
        StandardOrder memory order = _order(address(token), AMOUNT, address(this));
        bytes32 orderId = _open(order);
        _attest(order, attestedId, fillDeadline);
        uint256 balance = token.balanceOf(attested);

        if (attested != recipient) {
            vm.expectRevert(InvalidProofSeries.selector);
            settler.finalise(order, _solveParams(), recipientId);
        }

        vm.expectEmit();
        emit InputSettlerBase.Finalised(orderId, attestedId, attestedId);
        vm.prank(caller);
        settler.finalise(order, _solveParams(attestedId, fillDeadline), attestedId);

        assertEq(token.balanceOf(attested), balance + AMOUNT);
        assertEq(token.balanceOf(address(settler)), 0);
    }

    /// @dev An oracle that attests 2 solvers for an order leaves the choice between them to the caller of finalise.
    /// The order is paid once.
    function test_finalise_one_of_two_attested_solvers() external {
        StandardOrder memory order = _order(address(token), AMOUNT, address(this));
        _open(order);
        // The input of another order rests in the escrow: a second payment would not fail for lack of funds.
        StandardOrder memory resting = _order(AMOUNT);
        resting.nonce = 1;
        _open(resting);
        bytes32 anyoneId = anyone.toIdentifier();
        _attest(order, recipientId, fillDeadline);
        _attest(order, anyoneId, fillDeadline - 1);

        vm.prank(anyone);
        settler.finalise(order, _solveParams(anyoneId, fillDeadline - 1), anyoneId);
        assertEq(token.balanceOf(anyone), AMOUNT);

        vm.expectRevert(HooklessInputSettlerEscrow.InvalidOrderStatus.selector);
        settler.finalise(order, _solveParams(), recipientId);
        assertEq(token.balanceOf(recipient), 0);
        assertEq(token.balanceOf(address(settler)), AMOUNT);
    }

    /// @dev A solver identifier that is not an address is never truncated into one. The order cannot be finalised and
    /// its input is refunded once it expires.
    function test_finalise_revert_solver_not_an_address(
        uint96 dirt,
        address account,
        address caller
    ) external {
        vm.assume(dirt != 0);
        bytes32 dirtyId = bytes32(uint256(dirt) << 160 | uint160(account));
        StandardOrder memory order = _order(address(token), AMOUNT, address(this));
        _open(order);
        _attest(order, dirtyId, fillDeadline);
        _attest(order, bytes32(0), fillDeadline);

        vm.startPrank(caller);
        vm.expectRevert(abi.encodeWithSelector(HooklessInputSettlerEscrow.SolverNotAnAddress.selector, dirtyId));
        settler.finalise(order, _solveParams(dirtyId, fillDeadline), dirtyId);
        vm.expectRevert(abi.encodeWithSelector(HooklessInputSettlerEscrow.SolverNotAnAddress.selector, dirtyId));
        settler.finalise(order, _solveParams(dirtyId, fillDeadline), dirtyId, hex"");
        vm.expectRevert(abi.encodeWithSelector(HooklessInputSettlerEscrow.SolverNotAnAddress.selector, bytes32(0)));
        settler.finalise(order, _solveParams(bytes32(0), fillDeadline), bytes32(0));

        // The address in the rightmost 20 bytes is not a destination either.
        bytes32 truncatedId = account.toIdentifier();
        vm.expectRevert(
            abi.encodeWithSelector(HooklessInputSettlerEscrow.DestinationNotSolver.selector, dirtyId, truncatedId)
        );
        settler.finalise(order, _solveParams(dirtyId, fillDeadline), truncatedId);
        // The oracle attested the identifier of no address but the zero address.
        if (account != address(0)) {
            vm.expectRevert(InvalidProofSeries.selector);
            settler.finalise(order, _solveParams(truncatedId, fillDeadline), truncatedId);
        }
        vm.stopPrank();

        assertEq(token.balanceOf(address(settler)), AMOUNT);
        _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Deposited);

        vm.warp(uint256(expires) + 1);
        vm.expectRevert(abi.encodeWithSelector(HooklessInputSettlerEscrow.SolverNotAnAddress.selector, dirtyId));
        settler.finalise(order, _solveParams(dirtyId, fillDeadline), dirtyId);

        vm.prank(caller);
        settler.refund(order);
        assertEq(token.balanceOf(solver), AMOUNT);
        assertEq(token.balanceOf(address(settler)), 0);
        _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Refunded);
    }

    function test_finalise_revert_destination_not_solver(
        bytes32 destination
    ) external {
        vm.assume(destination != recipientId);
        StandardOrder memory order = _order(AMOUNT);
        _open(order);

        vm.expectRevert(
            abi.encodeWithSelector(HooklessInputSettlerEscrow.DestinationNotSolver.selector, recipientId, destination)
        );
        settler.finalise(order, _solveParams(), destination);
    }

    /// @dev Neither `order.user` nor a dirty encoding of the attested solver is a destination.
    function test_finalise_revert_destination_user_or_dirty() external {
        StandardOrder memory order = _order(AMOUNT);
        _open(order);
        bytes32 solverId = solver.toIdentifier();
        bytes32 dirtyId = bytes32(uint256(1) << 160 | uint160(recipient));

        vm.prank(solver);
        vm.expectRevert(
            abi.encodeWithSelector(HooklessInputSettlerEscrow.DestinationNotSolver.selector, recipientId, solverId)
        );
        settler.finalise(order, _solveParams(), solverId);

        vm.expectRevert(
            abi.encodeWithSelector(HooklessInputSettlerEscrow.DestinationNotSolver.selector, recipientId, dirtyId)
        );
        settler.finalise(order, _solveParams(), dirtyId);
    }

    /// @dev The overload with the standard settler's signature finalises like the one without a call.
    function test_finalise_with_empty_call(
        address caller
    ) external {
        vm.assume(caller != recipient && caller != address(settler));
        StandardOrder memory order = _order(address(token), AMOUNT, address(this));
        bytes32 orderId = _open(order);

        vm.prank(caller);
        vm.expectRevert(InvalidProofSeries.selector);
        settler.finalise(order, _solveParams(), recipientId, hex"");

        _attest(order, recipientId, fillDeadline);
        vm.expectEmit();
        emit InputSettlerBase.Finalised(orderId, recipientId, recipientId);
        vm.prank(caller);
        settler.finalise(order, _solveParams(), recipientId, hex"");

        assertEq(token.balanceOf(recipient), AMOUNT);
        _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Claimed);
    }

    function test_finalise_revert_call_not_supported(
        bytes calldata call
    ) external {
        vm.assume(call.length != 0);
        StandardOrder memory order = _order(AMOUNT);
        _open(order);
        _attest(order, recipientId, fillDeadline);

        vm.expectRevert(HooklessInputSettlerEscrow.CallNotSupported.selector);
        settler.finalise(order, _solveParams(), recipientId, call);
        _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Deposited);
    }

    function test_finalise_revert_filled_too_late() external {
        StandardOrder memory order = _order(AMOUNT);
        _open(order);

        vm.expectRevert(abi.encodeWithSelector(InputSettlerBase.FilledTooLate.selector, fillDeadline, fillDeadline + 1));
        settler.finalise(order, _solveParams(recipientId, fillDeadline + 1), recipientId);
    }

    function test_finalise_revert_not_attested() external {
        StandardOrder memory order = _order(address(token), AMOUNT, address(this));
        _open(order);

        vm.expectRevert(InvalidProofSeries.selector);
        settler.finalise(order, _solveParams(), recipientId);

        // An attestation is for one solver at one time.
        _attest(order, recipientId, fillDeadline);
        vm.expectRevert(InvalidProofSeries.selector);
        settler.finalise(order, _solveParams(recipientId, fillDeadline - 1), recipientId);
        vm.expectRevert(InvalidProofSeries.selector);
        settler.finalise(order, _solveParams(solver.toIdentifier(), fillDeadline), recipientId);
        // Naming oneself as the solver pays nobody the oracle has not attested.
        vm.prank(anyone);
        vm.expectRevert(InvalidProofSeries.selector);
        settler.finalise(order, _solveParams(anyone.toIdentifier(), fillDeadline), anyone.toIdentifier());

        assertEq(token.balanceOf(address(settler)), AMOUNT);
        _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Deposited);
    }

    /// @dev An attestation for an order of the standard settler does not finalise the same order here.
    function test_finalise_revert_attested_for_other_settler() external {
        StandardOrder memory order = _order(address(token), AMOUNT, address(this));
        _open(order);

        MandateOutput memory output = order.outputs[0];
        bytes32 payloadHash = MandateOutputEncodingLib.hashFillDescriptionMemory(
            recipientId, IInputSettlerEscrow(inputSettlerEscrow).orderIdentifier(order), fillDeadline, output
        );
        _validProofSeries[abi.encodePacked(output.chainId, output.oracle, output.settler, payloadHash)] = true;

        vm.expectRevert(InvalidProofSeries.selector);
        settler.finalise(order, _solveParams(), recipientId);
    }

    function test_finalise_revert_solve_params_length() external {
        StandardOrder memory order = _order(AMOUNT);
        _open(order);

        vm.expectRevert(InputSettlerBase.InvalidTimestampLength.selector);
        settler.finalise(order, new InputSettlerBase.SolveParams[](0), recipientId);
        vm.expectRevert(InputSettlerBase.InvalidTimestampLength.selector);
        settler.finalise(order, new InputSettlerBase.SolveParams[](2), recipientId);
    }

    function test_finalise_revert_twice() external {
        StandardOrder memory order = _order(AMOUNT);
        _open(order);
        // A second order keeps the escrow funded: only the status stops a second payment.
        StandardOrder memory other = _order(AMOUNT);
        other.nonce = 1;
        _open(other);

        settler.finalise(order, _solveParams(), recipientId);
        vm.expectRevert(HooklessInputSettlerEscrow.InvalidOrderStatus.selector);
        settler.finalise(order, _solveParams(), recipientId);

        assertEq(token.balanceOf(recipient), AMOUNT);
        assertEq(token.balanceOf(address(settler)), AMOUNT);
    }

    function test_finalise_revert_not_opened() external {
        StandardOrder memory order = _order(AMOUNT);
        // The escrow holds the input of another order.
        StandardOrder memory other = _order(AMOUNT);
        other.nonce = 1;
        _open(other);

        vm.expectRevert(HooklessInputSettlerEscrow.InvalidOrderStatus.selector);
        settler.finalise(order, _solveParams(), recipientId);
    }

    function test_finalise_revert_wrong_chain() external {
        StandardOrder memory order = _order(AMOUNT);
        _open(order);

        uint256 originChainId = order.originChainId;
        vm.chainId(originChainId + 1);
        vm.expectRevert(abi.encodeWithSelector(InputSettlerBase.WrongChain.selector, originChainId, originChainId + 1));
        settler.finalise(order, _solveParams(), recipientId);
    }

    // --- Expiry: finalise and refund --- //

    function test_finalise_after_expiry_then_refund_reverts() external {
        StandardOrder memory order = _order(address(token), AMOUNT, address(this));
        _open(order);
        _attest(order, recipientId, fillDeadline);

        vm.warp(uint256(expires) + 1 days);
        vm.prank(anyone);
        settler.finalise(order, _solveParams(), recipientId);
        assertEq(token.balanceOf(recipient), AMOUNT);

        vm.expectRevert(HooklessInputSettlerEscrow.InvalidOrderStatus.selector);
        settler.refund(order);
        assertEq(token.balanceOf(solver), 0);
    }

    function test_refund(
        uint128 amount,
        address caller
    ) external {
        StandardOrder memory order = _order(amount);
        bytes32 orderId = _open(order);

        vm.warp(uint256(expires) - 1);
        vm.expectRevert(InputSettlerBase.TimestampNotPassed.selector);
        settler.refund(order);
        vm.warp(expires);
        vm.expectRevert(InputSettlerBase.TimestampNotPassed.selector);
        settler.refund(order);

        vm.warp(uint256(expires) + 1);
        vm.expectEmit();
        emit HooklessInputSettlerEscrow.Refunded(orderId);
        vm.prank(caller);
        settler.refund(order);

        assertEq(token.balanceOf(solver), amount);
        assertEq(token.balanceOf(address(settler)), 0);
        _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Refunded);
    }

    function test_refund_then_finalise_and_refund_revert() external {
        StandardOrder memory order = _order(AMOUNT);
        _open(order);
        // A second order keeps the escrow funded: only the status stops a second payment.
        StandardOrder memory other = _order(AMOUNT);
        other.nonce = 1;
        _open(other);

        vm.warp(uint256(expires) + 1);
        settler.refund(order);

        vm.expectRevert(HooklessInputSettlerEscrow.InvalidOrderStatus.selector);
        settler.finalise(order, _solveParams(), recipientId);
        vm.expectRevert(HooklessInputSettlerEscrow.InvalidOrderStatus.selector);
        settler.refund(order);

        assertEq(token.balanceOf(solver), AMOUNT);
        assertEq(token.balanceOf(recipient), 0);
        assertEq(token.balanceOf(address(settler)), AMOUNT);
    }

    function test_refund_revert_not_opened() external {
        StandardOrder memory order = _order(AMOUNT);
        StandardOrder memory other = _order(AMOUNT);
        other.nonce = 1;
        _open(other);

        vm.warp(uint256(expires) + 1);
        vm.expectRevert(HooklessInputSettlerEscrow.InvalidOrderStatus.selector);
        settler.refund(order);
    }

    function test_refund_revert_wrong_chain() external {
        StandardOrder memory order = _order(AMOUNT);
        _open(order);
        vm.warp(uint256(expires) + 1);

        uint256 originChainId = order.originChainId;
        vm.chainId(originChainId + 1);
        vm.expectRevert(abi.encodeWithSelector(InputSettlerBase.WrongChain.selector, originChainId, originChainId + 1));
        settler.refund(order);
    }

    // --- Reentrancy --- //

    function _hookOrder() internal returns (HooklessHookERC20 hookToken, StandardOrder memory order) {
        hookToken = new HooklessHookERC20();
        order = _order(address(hookToken), AMOUNT, alwaysYesOracle);
        // The input of another order rests in the escrow: a second payment would not fail for lack of funds.
        StandardOrder memory resting = _order(address(hookToken), AMOUNT, alwaysYesOracle);
        resting.nonce = 1;
        _open(resting);
    }

    /**
     * @dev Makes `caller` call the settler with `outer`, once for every order function the token calls back with from
     * the transfer of the outer call. The outer call succeeds and every nested call is rejected without effect.
     */
    function _assertNotReentered(
        HooklessHookERC20 hookToken,
        StandardOrder memory order,
        address caller,
        bytes memory outer,
        bool beforeTransfer
    ) internal {
        StandardOrder memory other = _order(address(hookToken), AMOUNT / 2, alwaysYesOracle);
        other.nonce = 2;
        // The token can pay for whatever it calls.
        _fund(hookToken, address(hookToken), 2 * AMOUNT);
        bytes[5] memory nested = [
            abi.encodeCall(settler.open, (other)),
            abi.encodeCall(settler.openFor, (other, address(hookToken), hex"")),
            abi.encodeCall(IFinalise.finalise, (order, _solveParams(), recipientId)),
            abi.encodeCall(IInputSettlerEscrow.finalise, (order, _solveParams(), recipientId, hex"")),
            abi.encodeCall(settler.refund, (order))
        ];

        uint256 snapshot = vm.snapshotState();
        for (uint256 i; i < nested.length; ++i) {
            hookToken.setHook(address(settler), nested[i], beforeTransfer);
            vm.prank(caller);
            (bool success,) = address(settler).call(outer);
            assertTrue(success);

            assertTrue(hookToken.hookCalled());
            assertFalse(hookToken.hookSuccess());
            assertEq(bytes4(hookToken.hookReturnData()), ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
            assertEq(hookToken.balanceOf(address(hookToken)), 2 * AMOUNT);
            _assertStatus(other, IHooklessInputSettlerEscrow.OrderStatus.None);
            if (i + 1 < nested.length) vm.revertToState(snapshot);
        }
    }

    /// forge-config: default.fuzz.runs = 32
    function test_reentrancy_during_open(
        bool beforeTransfer
    ) external {
        (HooklessHookERC20 hookToken, StandardOrder memory order) = _hookOrder();
        _fund(hookToken, solver, AMOUNT);

        _assertNotReentered(hookToken, order, solver, abi.encodeCall(settler.open, (order)), beforeTransfer);

        _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Deposited);
        assertEq(hookToken.balanceOf(address(settler)), 2 * AMOUNT);
        assertEq(hookToken.balanceOf(recipient), 0);
    }

    /// forge-config: default.fuzz.runs = 32
    function test_reentrancy_during_open_for(
        bool beforeTransfer,
        bool withPermit2
    ) external {
        (HooklessHookERC20 hookToken, StandardOrder memory order) = _hookOrder();
        _fund(hookToken, solver, AMOUNT);
        vm.prank(solver);
        hookToken.approve(permit2, type(uint256).max);
        bytes memory signature = withPermit2 ? _permit2Signature(address(settler), order) : bytes(hex"");

        _assertNotReentered(
            hookToken, order, solver, abi.encodeCall(settler.openFor, (order, solver, signature)), beforeTransfer
        );

        _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Deposited);
        assertEq(hookToken.balanceOf(address(settler)), 2 * AMOUNT);
        assertEq(hookToken.balanceOf(recipient), 0);
    }

    /// @dev A collection nested in another would be counted for both orders. A token that calls out from a transfer
    /// that moves less than it was asked to could otherwise open two orders with the input of one.
    /// forge-config: default.fuzz.runs = 32
    function test_reentrancy_nested_collection_does_not_cover_a_short_one(
        bool beforeTransfer
    ) external {
        (HooklessHookERC20 hookToken, StandardOrder memory order) = _hookOrder();
        _fund(hookToken, solver, AMOUNT);
        StandardOrder memory nested = _order(address(hookToken), AMOUNT / 4, alwaysYesOracle);
        nested.nonce = 2;
        _fund(hookToken, address(hookToken), AMOUNT / 4);
        hookToken.setHook(address(settler), abi.encodeCall(settler.open, (nested)), beforeTransfer);
        hookToken.setHookShortfall(AMOUNT / 4);

        vm.prank(solver);
        vm.expectRevert(
            abi.encodeWithSelector(
                HooklessInputSettlerEscrow.InvalidBalanceDelta.selector, 2 * AMOUNT, 2 * AMOUNT - AMOUNT / 4
            )
        );
        settler.open(order);
    }

    /// forge-config: default.fuzz.runs = 32
    function test_reentrancy_during_finalise(
        bool beforeTransfer
    ) external {
        (HooklessHookERC20 hookToken, StandardOrder memory order) = _hookOrder();
        _open(order);

        _assertNotReentered(
            hookToken,
            order,
            anyone,
            abi.encodeCall(IFinalise.finalise, (order, _solveParams(), recipientId)),
            beforeTransfer
        );

        _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Claimed);
        assertEq(hookToken.balanceOf(recipient), AMOUNT);
        assertEq(hookToken.balanceOf(solver), 0);
        assertEq(hookToken.balanceOf(address(settler)), AMOUNT);
    }

    /// forge-config: default.fuzz.runs = 32
    function test_reentrancy_during_refund(
        bool beforeTransfer
    ) external {
        (HooklessHookERC20 hookToken, StandardOrder memory order) = _hookOrder();
        _open(order);
        vm.warp(uint256(expires) + 1);

        _assertNotReentered(hookToken, order, anyone, abi.encodeCall(settler.refund, (order)), beforeTransfer);

        _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Refunded);
        assertEq(hookToken.balanceOf(solver), AMOUNT);
        assertEq(hookToken.balanceOf(recipient), 0);
        assertEq(hookToken.balanceOf(address(settler)), AMOUNT);
    }

    /// @dev No order function takes native value.
    function test_order_functions_are_not_payable() external {
        StandardOrder memory order = _order(AMOUNT);
        _fund(token, solver, AMOUNT);
        vm.deal(solver, 5);

        bytes[5] memory calls = [
            abi.encodeCall(settler.open, (order)),
            abi.encodeCall(settler.openFor, (order, solver, hex"")),
            abi.encodeCall(IFinalise.finalise, (order, _solveParams(), recipientId)),
            abi.encodeCall(IInputSettlerEscrow.finalise, (order, _solveParams(), recipientId, hex"")),
            abi.encodeCall(settler.refund, (order))
        ];
        vm.startPrank(solver);
        for (uint256 i; i < calls.length; ++i) {
            // Value is rejected before anything else, without an error.
            (bool success, bytes memory returnData) = address(settler).call{ value: 1 }(calls[i]);
            assertFalse(success);
            assertEq(returnData.length, 0);
        }
        // The same call opens the order without value.
        (bool opened,) = address(settler).call(calls[0]);
        assertTrue(opened);
        vm.stopPrank();
        assertEq(address(settler).balance, 0);
    }

    // --- Gas --- //

    /// forge-config: default.isolate = true
    function test_open_gas() external {
        StandardOrder memory order = _order(AMOUNT);
        _fund(token, solver, AMOUNT);

        vm.prank(solver);
        settler.open(order);
        vm.snapshotGasLastCall("inputSettler", "hooklessEscrowOpen");
    }

    /// forge-config: default.isolate = true
    function test_open_for_permit2_gas() external {
        StandardOrder memory order = _order(AMOUNT);
        token.mint(solver, AMOUNT);
        bytes memory signature = _permit2Signature(address(settler), order);

        vm.prank(anyone);
        settler.openFor(order, solver, signature);
        vm.snapshotGasLastCall("inputSettler", "hooklessEscrowOpenForPermit2");
    }

    /// forge-config: default.isolate = true
    function test_open_for_3009_gas() external {
        StandardOrder memory order = _order(AMOUNT);
        token.mint(solver, AMOUNT);
        bytes memory signature = _3009Signature(address(settler), order);

        vm.prank(anyone);
        settler.openFor(order, solver, signature);
        vm.snapshotGasLastCall("inputSettler", "hooklessEscrowOpenFor3009");
    }

    /// forge-config: default.isolate = true
    function test_finalise_refund_gas() external {
        StandardOrder memory order = _order(address(token), AMOUNT, address(this));
        _open(order);

        _attest(order, recipientId, fillDeadline);
        vm.prank(anyone);
        settler.finalise(order, _solveParams(), recipientId);
        vm.snapshotGasLastCall("inputSettler", "hooklessEscrowFinalise");

        order.nonce = 1;
        _open(order);
        vm.warp(uint256(expires) + 1);
        vm.prank(anyone);
        settler.refund(order);
        vm.snapshotGasLastCall("inputSettler", "hooklessEscrowRefund");
    }
}
