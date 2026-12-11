// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { InputSettlerBase } from "../../../src/input/InputSettlerBase.sol";
import { InputSettlerPurchase } from "../../../src/input/InputSettlerPurchase.sol";
import { InputSettlerEscrow } from "../../../src/input/escrow/InputSettlerEscrow.sol";
import { HooklessInputSettlerEscrow } from "../../../src/input/hookless/HooklessInputSettlerEscrow.sol";
import { PurchaseFee } from "../../../src/input/hookless/PurchaseFee.sol";
import { MandateOutput } from "../../../src/input/types/MandateOutputType.sol";
import { OrderPurchase } from "../../../src/input/types/OrderPurchaseType.sol";
import { StandardOrder } from "../../../src/input/types/StandardOrderType.sol";
import { IInputSettlerEscrow } from "../../../src/interfaces/IInputSettlerEscrow.sol";
import { LibAddress } from "../../../src/libs/LibAddress.sol";
import { MandateOutputEncodingLib } from "../../../src/libs/MandateOutputEncodingLib.sol";

import { HooklessCompactERC1271Wallet } from "../../mocks/HooklessCompactERC1271Wallet.sol";
import { HooklessCompactERC20 } from "../../mocks/HooklessCompactERC20.sol";
import {
    HooklessFeeOnTransferERC20,
    HooklessHookERC20,
    HooklessNoNativeReceiver
} from "../../mocks/HooklessEscrowMocks.sol";
import { HooklessFinaliseReceiver } from "../../mocks/HooklessFinaliseReceiver.sol";
import { MockERC20 } from "../../mocks/MockERC20.sol";
import { InputSettlerEscrowTestBase } from "../escrow/InputSettlerEscrow.base.t.sol";
import { Errors } from "openzeppelin/utils/Errors.sol";
import { Ownable } from "solady/auth/Ownable.sol";

/// @dev Exposes the Permit2 address the settler collects through.
contract HooklessInputSettlerEscrowExposed is HooklessInputSettlerEscrow {
    constructor() HooklessInputSettlerEscrow(address(0)) { }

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

    uint32 constant PROOF_WINDOW = 6 hours;
    uint256 constant AMOUNT = 1e18;

    bytes32 constant BITCOIN_ORACLE = bytes32(uint256(uint160(0x00000000000000000000000000000000000B17C0)));
    /// @dev 0xBC in the 20th byte from the right of the first 30 bytes, then 1 confirmation and the address type.
    bytes32 constant BITCOIN_TOKEN = 0x000000000000000000000000BC00000000000000000000000000000000000103;

    HooklessInputSettlerEscrow settler;

    address recipient = makeAddr("recipient");
    address anyone = makeAddr("anyone");
    address feeOwner = makeAddr("feeOwner");
    bytes32 recipientId;
    uint256 recipientKey;

    uint32 fillDeadline;
    uint32 expires;

    function setUp() public override {
        super.setUp();
        settler = new HooklessInputSettlerEscrow(feeOwner);
        recipientId = recipient.toIdentifier();
        (, recipientKey) = makeAddrAndKey("recipient");

        fillDeadline = uint32(vm.getBlockTimestamp()) + 1 hours;
        expires = fillDeadline + PROOF_WINDOW;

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
    ) internal view returns (InputSettlerEscrow.OrderStatus) {
        return settler.orderStatus(settler.orderIdentifier(order));
    }

    function _assertStatus(
        StandardOrder memory order,
        InputSettlerEscrow.OrderStatus status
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
        _assertStatus(order, InputSettlerEscrow.OrderStatus.None);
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
        emit InputSettlerEscrow.Open(orderId, order);
        vm.prank(solver);
        settler.open(order);

        assertEq(token.balanceOf(solver), 0);
        assertEq(token.balanceOf(address(settler)), amount);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Deposited);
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
        emit InputSettlerEscrow.Open(settler.orderIdentifier(order), order);
        vm.prank(solver);
        settler.openFor(order, solver, hex"");

        assertEq(token.balanceOf(solver), 0);
        assertEq(token.balanceOf(address(settler)), amount);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Deposited);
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
        emit InputSettlerEscrow.Open(settler.orderIdentifier(order), order);
        vm.prank(anyone);
        settler.openFor(order, solver, signature);

        assertEq(token.balanceOf(solver), 0);
        assertEq(token.balanceOf(address(settler)), amount);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Deposited);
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
        _assertStatus(order, InputSettlerEscrow.OrderStatus.None);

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
        emit InputSettlerEscrow.Open(settler.orderIdentifier(order), order);
        vm.prank(anyone);
        settler.openFor(order, solver, signature);

        assertEq(token.balanceOf(solver), 0);
        assertEq(token.balanceOf(address(settler)), amount);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Deposited);
    }

    /// @dev The authorization names the receiver and, as its nonce, the order identifier.
    function test_open_for_3009_revert_signed_for_standard_settler() external {
        StandardOrder memory order = _order(AMOUNT);
        token.mint(solver, AMOUNT);
        bytes memory signature = _3009Signature(inputSettlerEscrow, order);

        vm.prank(anyone);
        // The token rejects the signature, which is then read as bytes[] and does not hold one per input.
        vm.expectRevert(InputSettlerEscrow.SignatureAndInputsNotEqual.selector);
        settler.openFor(order, solver, signature);
        assertEq(token.balanceOf(solver), AMOUNT);
    }

    /// @dev As in InputSettlerEscrow, a single input's signature may also be abi-encoded as bytes[].
    function test_open_for_3009_array_encoded() external {
        StandardOrder memory order = _order(AMOUNT);
        token.mint(solver, AMOUNT);
        bytes[] memory signatures = new bytes[](1);
        signatures[0] = get3009Signature(solverPrivateKey, address(settler), 0, order);

        vm.prank(anyone);
        settler.openFor(order, solver, abi.encodePacked(bytes1(0x01), abi.encode(signatures)));
        assertEq(token.balanceOf(address(settler)), AMOUNT);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Deposited);
    }

    function test_open_for_revert_signature_not_supported() external {
        StandardOrder memory order = _order(AMOUNT);
        _fund(token, solver, AMOUNT);

        // Only the sponsor opens without a signature.
        vm.prank(anyone);
        vm.expectRevert(abi.encodeWithSelector(InputSettlerEscrow.SignatureNotSupported.selector, bytes1(0xff)));
        settler.openFor(order, solver, hex"");

        vm.prank(solver);
        vm.expectRevert(abi.encodeWithSelector(InputSettlerEscrow.SignatureNotSupported.selector, bytes1(0x02)));
        settler.openFor(order, solver, hex"02");
    }

    function test_open_revert_already_opened() external {
        StandardOrder memory order = _order(AMOUNT);
        _open(order);
        token.mint(solver, AMOUNT);
        bytes memory permit2Signature = _permit2Signature(address(settler), order);

        vm.startPrank(solver);
        vm.expectRevert(InputSettlerEscrow.InvalidOrderStatus.selector);
        settler.open(order);
        vm.expectRevert(InputSettlerEscrow.InvalidOrderStatus.selector);
        settler.openFor(order, solver, hex"");
        vm.expectRevert(InputSettlerEscrow.InvalidOrderStatus.selector);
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
        emit InputSettlerEscrow.Open(orderId, order);
        vm.prank(solver);
        settler.open(order);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Deposited);

        _attest(order, recipientId, fillDeadline);
        vm.prank(anyone);
        settler.finalise(order, _solveParams(), recipientId, hex"");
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
            _assertStatus(order, InputSettlerEscrow.OrderStatus.Deposited);

            order.nonce = 4 * i + 1;
            vm.prank(solver);
            settler.openFor(order, solver, hex"");
            _assertStatus(order, InputSettlerEscrow.OrderStatus.Deposited);

            order.nonce = 4 * i + 2;
            bytes memory signature = _permit2Signature(address(settler), order);
            vm.prank(anyone);
            settler.openFor(order, solver, signature);
            _assertStatus(order, InputSettlerEscrow.OrderStatus.Deposited);

            order.nonce = 4 * i + 3;
            signature = _3009Signature(address(settler), order);
            vm.prank(anyone);
            settler.openFor(order, solver, signature);
            _assertStatus(order, InputSettlerEscrow.OrderStatus.Deposited);
        }
        assertEq(token.balanceOf(address(settler)), 4 * contexts.length * AMOUNT);
        assertEq(token.balanceOf(solver), 0);
    }

    /// @dev An order with two ERC-20 inputs and two outputs is paid in full to the solver of its first output, once
    /// both fills are proven.
    function test_two_inputs_and_outputs_pay_the_solver_of_the_first_output() external {
        // The test contract is the input oracle: only the fills it attests are proven.
        StandardOrder memory order = _order(address(token), AMOUNT, address(this));
        uint256[2][] memory inputs = new uint256[2][](2);
        inputs[0] = [uint256(uint160(address(token))), AMOUNT];
        inputs[1] = [uint256(uint160(address(anotherToken))), AMOUNT / 2];
        order.inputs = inputs;
        MandateOutput[] memory outputs = new MandateOutput[](2);
        outputs[0] = order.outputs[0];
        outputs[1] = MandateOutput({
            oracle: outputs[0].oracle,
            settler: outputs[0].settler,
            chainId: outputs[0].chainId,
            token: outputs[0].token,
            amount: outputs[0].amount + 1,
            recipient: outputs[0].recipient,
            callbackData: hex"",
            context: _context(anyone)
        });
        order.outputs = outputs;
        _fund(token, solver, AMOUNT);
        _fund(anotherToken, solver, AMOUNT / 2);
        uint256 anotherBefore = anotherToken.balanceOf(recipient);

        vm.prank(solver);
        settler.open(order);
        assertEq(token.balanceOf(address(settler)), AMOUNT);
        assertEq(anotherToken.balanceOf(address(settler)), AMOUNT / 2);

        bytes32 orderId = settler.orderIdentifier(order);
        bytes32 anyoneId = anyone.toIdentifier();
        InputSettlerBase.SolveParams[] memory solveParams = new InputSettlerBase.SolveParams[](2);
        solveParams[0] = InputSettlerBase.SolveParams({ timestamp: fillDeadline, solver: recipientId });
        solveParams[1] = InputSettlerBase.SolveParams({ timestamp: fillDeadline, solver: anyoneId });

        // Every output needs a fill.
        vm.expectRevert(InputSettlerBase.InvalidTimestampLength.selector);
        settler.finalise(order, _solveParams(), recipientId, hex"");

        // The oracle attests both fills together: the first by recipient, the second by anyone.
        _validProofSeries[
            bytes.concat(_proofSeries(outputs[0], orderId, recipientId), _proofSeries(outputs[1], orderId, anyoneId))
        ] = true;
        // The fill of the second output is checked too: it was not by recipient.
        InputSettlerBase.SolveParams[] memory wrongSecond = new InputSettlerBase.SolveParams[](2);
        wrongSecond[0] = solveParams[0];
        wrongSecond[1] = InputSettlerBase.SolveParams({ timestamp: fillDeadline, solver: recipientId });
        vm.expectRevert(InvalidProofSeries.selector);
        settler.finalise(order, wrongSecond, recipientId, hex"");
        // Only the solver of the first output is paid.
        vm.expectRevert(
            abi.encodeWithSelector(HooklessInputSettlerEscrow.DestinationNotOrderOwner.selector, recipientId, anyoneId)
        );
        settler.finalise(order, solveParams, anyoneId, hex"");

        vm.prank(anyone);
        settler.finalise(order, solveParams, recipientId, hex"");
        assertEq(token.balanceOf(recipient), AMOUNT);
        assertEq(anotherToken.balanceOf(recipient) - anotherBefore, AMOUNT / 2);
        assertEq(token.balanceOf(anyone), 0);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Claimed);
    }

    function _proofSeries(
        MandateOutput memory output,
        bytes32 orderId,
        bytes32 solverId
    ) internal view returns (bytes memory) {
        bytes32 payloadHash =
            MandateOutputEncodingLib.hashFillDescriptionMemory(solverId, orderId, fillDeadline, output);
        return abi.encodePacked(output.chainId, output.oracle, output.settler, payloadHash);
    }

    /// @dev Permit2 collects several inputs, two of them of the same token, in one batch.
    function test_open_for_permit2_two_inputs_of_one_token() external {
        StandardOrder memory order = _order(AMOUNT);
        uint256[2][] memory inputs = new uint256[2][](3);
        inputs[0] = [uint256(uint160(address(token))), AMOUNT];
        inputs[1] = [uint256(uint160(address(anotherToken))), AMOUNT / 2];
        inputs[2] = [uint256(uint160(address(token))), AMOUNT / 4];
        order.inputs = inputs;
        token.mint(solver, AMOUNT + AMOUNT / 4);
        anotherToken.mint(solver, AMOUNT / 2);
        vm.prank(solver);
        anotherToken.approve(permit2, type(uint256).max);
        bytes memory signature = _permit2Signature(address(settler), order);

        vm.prank(anyone);
        settler.openFor(order, solver, signature);
        assertEq(token.balanceOf(address(settler)), AMOUNT + AMOUNT / 4);
        assertEq(anotherToken.balanceOf(address(settler)), AMOUNT / 2);
    }

    /// @dev ERC-3009 collects several inputs from a bytes[] of one signature per input.
    function test_open_for_3009_two_inputs() external {
        StandardOrder memory order = _order(AMOUNT);
        uint256[2][] memory inputs = new uint256[2][](2);
        inputs[0] = [uint256(uint160(address(token))), AMOUNT];
        inputs[1] = [uint256(uint160(address(anotherToken))), AMOUNT / 2];
        order.inputs = inputs;
        token.mint(solver, AMOUNT);
        anotherToken.mint(solver, AMOUNT / 2);
        bytes[] memory signatures = new bytes[](2);
        signatures[0] = get3009Signature(solverPrivateKey, address(settler), 0, order);
        signatures[1] = get3009Signature(solverPrivateKey, address(settler), 1, order);

        vm.prank(anyone);
        vm.expectRevert(InputSettlerEscrow.SignatureAndInputsNotEqual.selector);
        settler.openFor(order, solver, abi.encodePacked(bytes1(0x01), abi.encode(new bytes[](1))));

        vm.prank(anyone);
        settler.openFor(order, solver, abi.encodePacked(bytes1(0x01), abi.encode(signatures)));
        assertEq(token.balanceOf(address(settler)), AMOUNT);
        assertEq(anotherToken.balanceOf(address(settler)), AMOUNT / 2);
    }

    /// @dev An order without outputs can be opened, as in InputSettlerEscrow, but never finalised: it is refunded.
    function test_no_outputs_is_refunded() external {
        StandardOrder memory order = _order(AMOUNT);
        order.outputs = new MandateOutput[](0);
        _open(order);

        vm.expectRevert();
        settler.finalise(order, new InputSettlerBase.SolveParams[](0), recipientId, hex"");

        vm.warp(uint256(expires) + 1);
        settler.refund(order);
        assertEq(token.balanceOf(solver), AMOUNT);
    }

    // --- Native inputs --- //

    /// @dev A native and an ERC-20 input, opened by the sponsor with exactly the native amount, are paid out.
    function test_native_and_erc20_inputs_open_and_finalise() external {
        StandardOrder memory order = _order(AMOUNT);
        uint256[2][] memory inputs = new uint256[2][](2);
        inputs[0] = [uint256(0), AMOUNT / 2];
        inputs[1] = [uint256(uint160(address(token))), AMOUNT];
        order.inputs = inputs;
        _fund(token, solver, AMOUNT);
        vm.deal(solver, AMOUNT / 2);

        vm.prank(solver);
        settler.openFor{ value: AMOUNT / 2 }(order, solver, hex"");
        assertEq(address(settler).balance, AMOUNT / 2);
        assertEq(token.balanceOf(address(settler)), AMOUNT);

        vm.prank(anyone);
        settler.finalise(order, _solveParams(), recipientId, hex"");
        assertEq(recipient.balance, AMOUNT / 2);
        assertEq(token.balanceOf(recipient), AMOUNT);
        assertEq(address(settler).balance, 0);
    }

    /// @dev msg.value has to be exactly the sum of the native inputs, on both paths that take it.
    function test_open_revert_native_value_not_exact(
        uint256 value
    ) external {
        vm.assume(value != AMOUNT && value <= 10 * AMOUNT);
        StandardOrder memory order = _order(address(0), AMOUNT, alwaysYesOracle);
        vm.deal(solver, 2 * value);

        vm.startPrank(solver);
        vm.expectRevert(abi.encodeWithSelector(InputSettlerEscrow.InvalidNativeValue.selector, AMOUNT, value));
        settler.open{ value: value }(order);
        vm.expectRevert(abi.encodeWithSelector(InputSettlerEscrow.InvalidNativeValue.selector, AMOUNT, value));
        settler.openFor{ value: value }(order, solver, hex"");
        vm.stopPrank();
        assertEq(address(settler).balance, 0);
    }

    /// @dev An ERC-20 order takes no value either.
    function test_open_revert_value_without_native_input() external {
        StandardOrder memory order = _order(AMOUNT);
        _fund(token, solver, AMOUNT);
        vm.deal(solver, 1);

        vm.prank(solver);
        vm.expectRevert(abi.encodeWithSelector(InputSettlerEscrow.InvalidNativeValue.selector, 0, 1));
        settler.open{ value: 1 }(order);
    }

    /// @dev Native value is never pulled by a signature, and value sent with a signature is rejected.
    function test_open_for_signature_revert_native() external {
        StandardOrder memory order = _order(address(0), AMOUNT, alwaysYesOracle);
        vm.deal(anyone, 1);

        vm.startPrank(anyone);
        vm.expectRevert(InputSettlerEscrow.NativeTokenNotSupported.selector);
        settler.openFor(order, solver, abi.encodePacked(bytes1(0x00), new bytes(65)));
        vm.expectRevert(InputSettlerEscrow.NativeTokenNotSupported.selector);
        settler.openFor(order, solver, abi.encodePacked(bytes1(0x01), new bytes(65)));
        vm.expectRevert(abi.encodeWithSelector(InputSettlerEscrow.InvalidNativeValue.selector, 0, 1));
        settler.openFor{ value: 1 }(order, solver, abi.encodePacked(bytes1(0x00), new bytes(65)));
        vm.stopPrank();
    }

    /// @dev Force-fed value is not counted for an order: msg.value alone funds native inputs.
    function test_open_native_ignores_forced_balance() external {
        StandardOrder memory order = _order(address(0), AMOUNT, alwaysYesOracle);
        vm.deal(address(settler), 7);
        vm.deal(solver, AMOUNT);

        vm.prank(solver);
        settler.open{ value: AMOUNT }(order);
        assertEq(address(settler).balance, AMOUNT + 7);

        vm.warp(uint256(expires) + 1);
        settler.refund(order);
        assertEq(solver.balance, AMOUNT);
        assertEq(address(settler).balance, 7);
    }

    /// @dev A solver that cannot receive native value cannot be finalised to. The order is refunded at expiry.
    function test_finalise_revert_solver_rejects_native() external {
        address rejecting = address(new HooklessNoNativeReceiver());
        bytes32 rejectingId = rejecting.toIdentifier();
        StandardOrder memory order = _order(address(0), AMOUNT, alwaysYesOracle);
        vm.deal(solver, AMOUNT);
        vm.prank(solver);
        settler.open{ value: AMOUNT }(order);

        vm.expectRevert();
        settler.finalise(order, _solveParams(rejectingId, fillDeadline), rejectingId, hex"");
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Deposited);

        vm.warp(uint256(expires) + 1);
        settler.refund(order);
        assertEq(solver.balance, AMOUNT);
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

    /// @dev As in InputSettlerEscrow, only ERC-3009 collection checks the escrow's balance.
    function test_open_for_3009_revert_fee_on_transfer() external {
        HooklessFeeOnTransferERC20 feeToken = new HooklessFeeOnTransferERC20();
        StandardOrder memory order = _order(address(feeToken), AMOUNT, alwaysYesOracle);
        _fund(feeToken, solver, AMOUNT);

        bytes memory signature = _3009Signature(address(settler), order);
        vm.prank(anyone);
        vm.expectRevert(
            abi.encodeWithSelector(InputSettlerEscrow.InvalidBalanceDelta.selector, AMOUNT, AMOUNT - AMOUNT / 100)
        );
        settler.openFor(order, solver, signature);

        assertEq(feeToken.balanceOf(solver), AMOUNT);
        assertEq(feeToken.balanceOf(address(settler)), 0);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.None);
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
        settler.finalise(order, _solveParams(recipientId, fillTime), recipientId, hex"");

        assertEq(token.balanceOf(recipient), amount);
        assertEq(token.balanceOf(caller), callerBalance);
        assertEq(token.balanceOf(address(settler)), 0);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Claimed);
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
            settler.finalise(order, _solveParams(), recipientId, hex"");
        }

        vm.expectEmit();
        emit InputSettlerBase.Finalised(orderId, attestedId, attestedId);
        vm.prank(caller);
        settler.finalise(order, _solveParams(attestedId, fillDeadline), attestedId, hex"");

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
        settler.finalise(order, _solveParams(anyoneId, fillDeadline - 1), anyoneId, hex"");
        assertEq(token.balanceOf(anyone), AMOUNT);

        vm.expectRevert(InputSettlerEscrow.InvalidOrderStatus.selector);
        settler.finalise(order, _solveParams(), recipientId, hex"");
        assertEq(token.balanceOf(recipient), 0);
        assertEq(token.balanceOf(address(settler)), AMOUNT);
    }

    /// @dev As in InputSettlerEscrow, a solver identifier is paid to the address in its rightmost 20 bytes. Its
    /// leftmost 12 bytes still count for the proof and for `destination`, which has to be the attested identifier.
    function test_finalise_pays_rightmost_20_bytes_of_solver(
        uint96 dirt,
        address account,
        address caller
    ) external {
        vm.assume(dirt != 0);
        vm.assume(account != address(0) && account != address(settler));
        bytes32 dirtyId = bytes32(uint256(dirt) << 160 | uint160(account));
        bytes32 truncatedId = account.toIdentifier();
        StandardOrder memory order = _order(address(token), AMOUNT, address(this));
        _open(order);
        _attest(order, dirtyId, fillDeadline);

        vm.startPrank(caller);
        vm.expectRevert(
            abi.encodeWithSelector(HooklessInputSettlerEscrow.DestinationNotOrderOwner.selector, dirtyId, truncatedId)
        );
        settler.finalise(order, _solveParams(dirtyId, fillDeadline), truncatedId, hex"");
        // The oracle attested the dirty identifier, not the address it is cut to.
        vm.expectRevert(InvalidProofSeries.selector);
        settler.finalise(order, _solveParams(truncatedId, fillDeadline), truncatedId, hex"");

        uint256 balanceBefore = token.balanceOf(account);
        settler.finalise(order, _solveParams(dirtyId, fillDeadline), dirtyId, hex"");
        vm.stopPrank();

        assertEq(token.balanceOf(account) - balanceBefore, AMOUNT);
        assertEq(token.balanceOf(address(settler)), 0);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Claimed);
    }

    /// @dev A solver identifier whose rightmost 20 bytes are 0 cannot be finalised to, whatever its leftmost 12 bytes.
    /// The order's input is refunded once it expires.
    function test_finalise_revert_solver_address_zero(
        uint96 dirt,
        address caller
    ) external {
        bytes32 zeroAddressId = bytes32(uint256(dirt) << 160);
        StandardOrder memory order = _order(address(token), AMOUNT, address(this));
        _open(order);
        _attest(order, zeroAddressId, fillDeadline);

        vm.startPrank(caller);
        vm.expectRevert(InputSettlerBase.NoDestination.selector);
        settler.finalise(order, _solveParams(zeroAddressId, fillDeadline), zeroAddressId, hex"");
        vm.expectRevert(InputSettlerBase.NoDestination.selector);
        settler.finalise(order, _solveParams(zeroAddressId, fillDeadline), zeroAddressId, hex"");
        vm.stopPrank();
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Deposited);

        vm.warp(uint256(expires) + 1);
        vm.expectRevert(InputSettlerBase.NoDestination.selector);
        settler.finalise(order, _solveParams(zeroAddressId, fillDeadline), zeroAddressId, hex"");

        vm.prank(caller);
        settler.refund(order);
        assertEq(token.balanceOf(solver), AMOUNT);
        assertEq(token.balanceOf(address(settler)), 0);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Refunded);
    }

    function test_finalise_revert_destination_not_solver(
        bytes32 destination
    ) external {
        vm.assume(destination != recipientId);
        // As in InputSettlerEscrow, a destination without an address is rejected first.
        vm.assume(uint160(uint256(destination)) != 0);
        StandardOrder memory order = _order(AMOUNT);
        _open(order);

        vm.expectRevert(
            abi.encodeWithSelector(
                HooklessInputSettlerEscrow.DestinationNotOrderOwner.selector, recipientId, destination
            )
        );
        settler.finalise(order, _solveParams(), destination, hex"");
    }

    /// @dev Neither `order.user` nor a dirty encoding of the attested solver is a destination.
    function test_finalise_revert_destination_user_or_dirty() external {
        StandardOrder memory order = _order(AMOUNT);
        _open(order);
        bytes32 solverId = solver.toIdentifier();
        bytes32 dirtyId = bytes32(uint256(1) << 160 | uint160(recipient));

        vm.prank(solver);
        vm.expectRevert(
            abi.encodeWithSelector(HooklessInputSettlerEscrow.DestinationNotOrderOwner.selector, recipientId, solverId)
        );
        settler.finalise(order, _solveParams(), solverId, hex"");

        vm.expectRevert(
            abi.encodeWithSelector(HooklessInputSettlerEscrow.DestinationNotOrderOwner.selector, recipientId, dirtyId)
        );
        settler.finalise(order, _solveParams(), dirtyId, hex"");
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
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Claimed);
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
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Deposited);
    }

    function test_finalise_revert_filled_too_late() external {
        StandardOrder memory order = _order(AMOUNT);
        _open(order);

        vm.expectRevert(abi.encodeWithSelector(InputSettlerBase.FilledTooLate.selector, fillDeadline, fillDeadline + 1));
        settler.finalise(order, _solveParams(recipientId, fillDeadline + 1), recipientId, hex"");
    }

    function test_finalise_revert_not_attested() external {
        StandardOrder memory order = _order(address(token), AMOUNT, address(this));
        _open(order);

        vm.expectRevert(InvalidProofSeries.selector);
        settler.finalise(order, _solveParams(), recipientId, hex"");

        // An attestation is for one solver at one time.
        _attest(order, recipientId, fillDeadline);
        vm.expectRevert(InvalidProofSeries.selector);
        settler.finalise(order, _solveParams(recipientId, fillDeadline - 1), recipientId, hex"");
        vm.expectRevert(InvalidProofSeries.selector);
        settler.finalise(order, _solveParams(solver.toIdentifier(), fillDeadline), solver.toIdentifier(), hex"");
        // Naming oneself as the solver pays nobody the oracle has not attested.
        vm.prank(anyone);
        vm.expectRevert(InvalidProofSeries.selector);
        settler.finalise(order, _solveParams(anyone.toIdentifier(), fillDeadline), anyone.toIdentifier(), hex"");

        assertEq(token.balanceOf(address(settler)), AMOUNT);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Deposited);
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
        settler.finalise(order, _solveParams(), recipientId, hex"");
    }

    function test_finalise_revert_solve_params_length() external {
        StandardOrder memory order = _order(AMOUNT);
        _open(order);

        // As in InputSettlerEscrow, the order owner is read from the first solve parameter before the fills are
        // checked.
        vm.expectRevert();
        settler.finalise(order, new InputSettlerBase.SolveParams[](0), recipientId, hex"");
        InputSettlerBase.SolveParams[] memory solveParams = new InputSettlerBase.SolveParams[](2);
        solveParams[0] = _solveParams()[0];
        solveParams[1] = solveParams[0];
        vm.expectRevert(InputSettlerBase.InvalidTimestampLength.selector);
        settler.finalise(order, solveParams, recipientId, hex"");
    }

    function test_finalise_revert_twice() external {
        StandardOrder memory order = _order(AMOUNT);
        _open(order);
        // A second order keeps the escrow funded: only the status stops a second payment.
        StandardOrder memory other = _order(AMOUNT);
        other.nonce = 1;
        _open(other);

        settler.finalise(order, _solveParams(), recipientId, hex"");
        vm.expectRevert(InputSettlerEscrow.InvalidOrderStatus.selector);
        settler.finalise(order, _solveParams(), recipientId, hex"");

        assertEq(token.balanceOf(recipient), AMOUNT);
        assertEq(token.balanceOf(address(settler)), AMOUNT);
    }

    // --- Finalise to the order owner --- //

    /// @dev Anyone finalises without naming a destination. The solver the input oracle attested is paid.
    function test_finalise_to_owner(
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
        settler.finalise(order, _solveParams(recipientId, fillTime));

        assertEq(token.balanceOf(recipient), amount);
        assertEq(token.balanceOf(caller), callerBalance);
        assertEq(token.balanceOf(address(settler)), 0);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Claimed);
    }

    /// @dev A dirty solver identifier is the destination: its rightmost 20 bytes are paid.
    function test_finalise_to_owner_pays_rightmost_20_bytes_of_solver(
        uint96 dirt,
        address account
    ) external {
        vm.assume(account != address(0) && account != address(settler));
        bytes32 dirtyId = bytes32(uint256(dirt) << 160 | uint160(account));
        StandardOrder memory order = _order(address(token), AMOUNT, address(this));
        bytes32 orderId = _open(order);
        _attest(order, dirtyId, fillDeadline);
        uint256 balanceBefore = token.balanceOf(account);

        vm.expectEmit();
        emit InputSettlerBase.Finalised(orderId, dirtyId, dirtyId);
        vm.prank(anyone);
        settler.finalise(order, _solveParams(dirtyId, fillDeadline));

        assertEq(token.balanceOf(account) - balanceBefore, AMOUNT);
        assertEq(token.balanceOf(address(settler)), 0);
    }

    function test_finalise_to_owner_revert_solver_address_zero(
        uint96 dirt
    ) external {
        bytes32 zeroAddressId = bytes32(uint256(dirt) << 160);
        StandardOrder memory order = _order(address(token), AMOUNT, address(this));
        _open(order);
        _attest(order, zeroAddressId, fillDeadline);

        vm.expectRevert(InputSettlerBase.NoDestination.selector);
        settler.finalise(order, _solveParams(zeroAddressId, fillDeadline));
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Deposited);
    }

    /// @dev A purchased order is finalised to the purchaser.
    function test_finalise_to_owner_pays_purchaser() external {
        StandardOrder memory order = _order(address(token), AMOUNT, alwaysYesOracle);
        bytes32 orderId = _open(order);
        _purchase(order, recipientId);

        vm.expectEmit();
        emit InputSettlerBase.Finalised(orderId, recipientId, purchaser.toIdentifier());
        vm.prank(anyone);
        settler.finalise(order, _solveParams());

        assertEq(token.balanceOf(purchaser), AMOUNT);
        assertEq(token.balanceOf(recipient), AMOUNT);
        assertEq(token.balanceOf(address(settler)), 0);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Claimed);
    }

    function test_finalise_to_owner_revert_not_attested_or_twice() external {
        StandardOrder memory order = _order(address(token), AMOUNT, address(this));
        _open(order);
        // A second order keeps the escrow funded: only the status stops a second payment.
        StandardOrder memory other = _order(AMOUNT);
        other.nonce = 1;
        _open(other);

        vm.expectRevert(InvalidProofSeries.selector);
        settler.finalise(order, _solveParams());

        _attest(order, recipientId, fillDeadline);
        settler.finalise(order, _solveParams());
        vm.expectRevert(InputSettlerEscrow.InvalidOrderStatus.selector);
        settler.finalise(order, _solveParams());
        vm.expectRevert(InputSettlerEscrow.InvalidOrderStatus.selector);
        settler.finalise(order, _solveParams(), recipientId, hex"");

        assertEq(token.balanceOf(recipient), AMOUNT);
        assertEq(token.balanceOf(address(settler)), AMOUNT);
    }

    function test_finalise_revert_not_opened() external {
        StandardOrder memory order = _order(AMOUNT);
        // The escrow holds the input of another order.
        StandardOrder memory other = _order(AMOUNT);
        other.nonce = 1;
        _open(other);

        vm.expectRevert(InputSettlerEscrow.InvalidOrderStatus.selector);
        settler.finalise(order, _solveParams(), recipientId, hex"");
    }

    function test_finalise_revert_wrong_chain() external {
        StandardOrder memory order = _order(AMOUNT);
        _open(order);

        uint256 originChainId = order.originChainId;
        vm.chainId(originChainId + 1);
        vm.expectRevert(abi.encodeWithSelector(InputSettlerBase.WrongChain.selector, originChainId, originChainId + 1));
        settler.finalise(order, _solveParams(), recipientId, hex"");
    }

    // --- Expiry: finalise and refund --- //

    function test_finalise_after_expiry_then_refund_reverts() external {
        StandardOrder memory order = _order(address(token), AMOUNT, address(this));
        _open(order);
        _attest(order, recipientId, fillDeadline);

        vm.warp(uint256(expires) + 1 days);
        vm.prank(anyone);
        settler.finalise(order, _solveParams(), recipientId, hex"");
        assertEq(token.balanceOf(recipient), AMOUNT);

        vm.expectRevert(InputSettlerEscrow.InvalidOrderStatus.selector);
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
        emit InputSettlerEscrow.Refunded(orderId);
        vm.prank(caller);
        settler.refund(order);

        assertEq(token.balanceOf(solver), amount);
        assertEq(token.balanceOf(address(settler)), 0);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Refunded);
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

        vm.expectRevert(InputSettlerEscrow.InvalidOrderStatus.selector);
        settler.finalise(order, _solveParams(), recipientId, hex"");
        vm.expectRevert(InputSettlerEscrow.InvalidOrderStatus.selector);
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
        vm.expectRevert(InputSettlerEscrow.InvalidOrderStatus.selector);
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

    // --- Purchase --- //

    uint64 constant MAX_FEE = 10 ** 16;

    /// @dev Sets the purchase fee through its delay, then moves the order deadlines to the new time.
    function _setPurchaseFee(
        uint64 fee
    ) internal {
        vm.prank(feeOwner);
        settler.setPurchaseFee(fee);
        vm.warp(block.timestamp + 7 days);
        settler.applyPurchaseFee();
        fillDeadline = uint32(block.timestamp) + 1 hours;
        expires = fillDeadline + PROOF_WINDOW;
    }

    function _fee(
        uint256 amount,
        uint64 fee
    ) internal pure returns (uint256) {
        return amount * fee / 10 ** 18;
    }

    /// @dev `purchaser` buys `order` from `solverId` with ERC-20 `token` inputs.
    function _purchase(
        StandardOrder memory order,
        bytes32 solverId
    ) internal {
        token.mint(purchaser, AMOUNT);
        vm.prank(purchaser);
        token.approve(address(settler), type(uint256).max);
        vm.prank(purchaser);
        settler.purchaseOrder(order, solverId, purchaser, type(uint256).max);
    }

    /// @dev The purchaser pays the input: the solver less the fee, the owner the fee. Anyone then finalises the order
    /// to the purchaser.
    function test_purchase(
        uint64 fee,
        uint128 amount
    ) external {
        fee = uint64(bound(fee, 0, MAX_FEE));
        _setPurchaseFee(fee);
        StandardOrder memory order = _order(address(token), amount, alwaysYesOracle);
        bytes32 orderId = _open(order);
        token.mint(purchaser, amount);
        vm.prank(purchaser);
        token.approve(address(settler), amount);

        vm.expectEmit();
        emit InputSettlerPurchase.OrderPurchased(orderId, recipientId, purchaser.toIdentifier());
        vm.prank(purchaser);
        settler.purchaseOrder(order, recipientId, purchaser, type(uint256).max);
        assertEq(token.balanceOf(recipient), amount - _fee(amount, fee));
        assertEq(token.balanceOf(feeOwner), _fee(amount, fee));
        assertEq(token.balanceOf(purchaser), 0);

        vm.prank(anyone);
        vm.expectRevert(
            abi.encodeWithSelector(
                HooklessInputSettlerEscrow.DestinationNotOrderOwner.selector, purchaser.toIdentifier(), recipientId
            )
        );
        settler.finalise(order, _solveParams(), recipientId, hex"");

        vm.prank(anyone);
        settler.finalise(order, _solveParams(), purchaser.toIdentifier(), hex"");
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Claimed);
        assertEq(token.balanceOf(purchaser), amount);
        assertEq(token.balanceOf(recipient), amount - _fee(amount, fee));
        assertEq(token.balanceOf(feeOwner), _fee(amount, fee));
        assertEq(token.balanceOf(address(settler)), 0);
    }

    /// @dev Native inputs are paid with msg.value, which has to be exactly their sum.
    function test_purchase_native_and_erc20_inputs() external {
        _setPurchaseFee(MAX_FEE);
        StandardOrder memory order = _order(AMOUNT);
        uint256[2][] memory inputs = new uint256[2][](3);
        inputs[0] = [uint256(0), AMOUNT / 2];
        inputs[1] = [uint256(uint160(address(token))), AMOUNT];
        inputs[2] = [uint256(0), 1];
        order.inputs = inputs;
        _fund(token, solver, AMOUNT);
        vm.deal(solver, AMOUNT / 2 + 1);
        vm.prank(solver);
        settler.open{ value: AMOUNT / 2 + 1 }(order);
        // Native value the escrow holds for other orders is not spent on a purchase.
        vm.deal(address(settler), address(settler).balance + AMOUNT);

        uint256 nativePrice = AMOUNT / 2 + 1;
        token.mint(purchaser, AMOUNT);
        vm.deal(purchaser, nativePrice + 1);
        vm.startPrank(purchaser);
        token.approve(address(settler), AMOUNT);
        vm.expectRevert(
            abi.encodeWithSelector(InputSettlerEscrow.InvalidNativeValue.selector, nativePrice, nativePrice - 1)
        );
        settler.purchaseOrder{ value: nativePrice - 1 }(order, recipientId, purchaser, type(uint256).max);
        vm.expectRevert(
            abi.encodeWithSelector(InputSettlerEscrow.InvalidNativeValue.selector, nativePrice, nativePrice + 1)
        );
        settler.purchaseOrder{ value: nativePrice + 1 }(order, recipientId, purchaser, type(uint256).max);
        settler.purchaseOrder{ value: nativePrice }(order, recipientId, purchaser, type(uint256).max);
        vm.stopPrank();
        // The fee on 1 wei rounds down to 0.
        assertEq(recipient.balance, nativePrice - _fee(AMOUNT / 2, MAX_FEE));
        assertEq(feeOwner.balance, _fee(AMOUNT / 2, MAX_FEE));
        assertEq(token.balanceOf(recipient), AMOUNT - _fee(AMOUNT, MAX_FEE));
        assertEq(token.balanceOf(feeOwner), _fee(AMOUNT, MAX_FEE));
        assertEq(address(settler).balance, AMOUNT / 2 + 1 + AMOUNT);

        vm.prank(anyone);
        settler.finalise(order, _solveParams(), purchaser.toIdentifier(), hex"");
        assertEq(purchaser.balance, 1 + AMOUNT / 2 + 1);
        assertEq(address(settler).balance, AMOUNT);
    }

    /// @dev Once the owner is renounced, purchases take no fee.
    function test_purchase_without_owner_takes_no_fee() external {
        _setPurchaseFee(MAX_FEE);
        vm.prank(feeOwner);
        settler.renounceOwnership();
        StandardOrder memory order = _order(AMOUNT);
        _open(order);
        _purchase(order, recipientId);
        assertEq(token.balanceOf(recipient), AMOUNT);
    }

    /// @dev A purchase from another solver than the one credited for the fill does not change the order owner.
    function test_purchase_from_another_solver_is_skipped() external {
        StandardOrder memory order = _order(AMOUNT);
        _open(order);
        _purchase(order, anyone.toIdentifier());
        assertEq(token.balanceOf(anyone), AMOUNT);

        vm.prank(anyone);
        settler.finalise(order, _solveParams(), recipientId, hex"");
        assertEq(token.balanceOf(recipient), AMOUNT);
        assertEq(token.balanceOf(purchaser), 0);
    }

    function test_purchase_revert_already_purchased() external {
        StandardOrder memory order = _order(AMOUNT);
        _open(order);
        _purchase(order, recipientId);

        token.mint(purchaser, AMOUNT);
        vm.prank(purchaser);
        vm.expectRevert(InputSettlerPurchase.AlreadyPurchased.selector);
        settler.purchaseOrder(order, recipientId, purchaser, type(uint256).max);
        // Another encoding of the same solver is the same purchase.
        vm.prank(purchaser);
        vm.expectRevert(InputSettlerPurchase.AlreadyPurchased.selector);
        settler.purchaseOrder(order, bytes32(uint256(1) << 160) | recipientId, purchaser, type(uint256).max);
    }

    function test_purchase_revert_invalid() external {
        StandardOrder memory order = _order(AMOUNT);
        token.mint(purchaser, AMOUNT);
        vm.prank(purchaser);
        token.approve(address(settler), AMOUNT);

        vm.startPrank(purchaser);
        // Not opened.
        vm.expectRevert(InputSettlerEscrow.InvalidOrderStatus.selector);
        settler.purchaseOrder(order, recipientId, purchaser, type(uint256).max);
        vm.stopPrank();
        _open(order);
        vm.startPrank(purchaser);
        vm.expectRevert(InputSettlerPurchase.InvalidPurchaser.selector);
        settler.purchaseOrder(order, recipientId, address(0), type(uint256).max);
        vm.expectRevert(InputSettlerBase.NoDestination.selector);
        settler.purchaseOrder(order, bytes32(uint256(1) << 160), purchaser, type(uint256).max);
        vm.expectRevert(InputSettlerPurchase.Expired.selector);
        settler.purchaseOrder(order, recipientId, purchaser, block.timestamp - 1);
        vm.stopPrank();

        vm.warp(expires);
        vm.prank(purchaser);
        vm.expectRevert(InputSettlerBase.TimestampPassed.selector);
        settler.purchaseOrder(order, recipientId, purchaser, type(uint256).max);
    }

    function test_purchase_revert_finalised() external {
        StandardOrder memory order = _order(AMOUNT);
        _open(order);
        settler.finalise(order, _solveParams(), recipientId, hex"");

        vm.prank(purchaser);
        vm.expectRevert(InputSettlerEscrow.InvalidOrderStatus.selector);
        settler.purchaseOrder(order, recipientId, purchaser, type(uint256).max);
    }

    function test_signed_purchase_reverts() external {
        StandardOrder memory order = _order(AMOUNT);
        bytes32 orderId = _open(order);
        OrderPurchase memory orderPurchase =
            OrderPurchase({ orderId: orderId, destination: recipient, callData: hex"", discount: 0, timeToBuy: 0 });

        vm.prank(purchaser);
        vm.expectRevert(HooklessInputSettlerEscrow.SignedPurchaseNotSupported.selector);
        InputSettlerEscrow(address(settler))
            .purchaseOrder(orderPurchase, order, recipientId, purchaser.toIdentifier(), type(uint256).max, hex"");
    }

    // --- Purchase fee --- //

    function test_purchase_fee_only_owner_with_delay_and_bound() external {
        vm.prank(anyone);
        vm.expectRevert(Ownable.Unauthorized.selector);
        settler.setPurchaseFee(1);

        vm.prank(feeOwner);
        vm.expectRevert(PurchaseFee.PurchaseFeeTooHigh.selector);
        settler.setPurchaseFee(MAX_FEE + 1);

        vm.prank(feeOwner);
        settler.setPurchaseFee(MAX_FEE);
        vm.warp(block.timestamp + 7 days - 1);
        vm.expectRevert(PurchaseFee.PurchaseFeeChangeNotReady.selector);
        settler.applyPurchaseFee();
        assertEq(settler.purchaseFee(), 0);

        vm.warp(block.timestamp + 1);
        vm.prank(anyone);
        settler.applyPurchaseFee();
        assertEq(settler.purchaseFee(), MAX_FEE);
    }

    /// @dev Settling the order from within the payment of its purchase fails the purchase.
    /// forge-config: default.fuzz.runs = 32
    function test_purchase_revert_settled_during_payment(
        bool beforeTransfer
    ) external {
        (HooklessHookERC20 hookToken, StandardOrder memory order) = _hookOrder();
        _open(order);
        hookToken.mint(purchaser, AMOUNT);
        vm.prank(purchaser);
        hookToken.approve(address(settler), AMOUNT);
        hookToken.setHook(
            address(settler),
            abi.encodeCall(IInputSettlerEscrow.finalise, (order, _solveParams(), purchaser.toIdentifier(), hex"")),
            beforeTransfer
        );

        // The purchase is recorded before the payment, so the nested finalise pays the purchaser.
        vm.prank(purchaser);
        vm.expectRevert(InputSettlerEscrow.ReentrancyDetected.selector);
        settler.purchaseOrder(order, recipientId, purchaser, type(uint256).max);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Deposited);
        assertEq(hookToken.balanceOf(purchaser), AMOUNT);
    }

    // --- Finalise with signature --- //

    // `finaliseWithSignature` is inherited from InputSettlerEscrow unchanged. The order owner signs a destination and a
    // call, and anyone submits the signature.

    bytes32 constant ALLOW_OPEN_TYPEHASH = keccak256("AllowOpen(bytes32 orderId,bytes32 destination,bytes call)");

    /// @dev Where `recipient` signs an order to be finalised to.
    address target = makeAddr("target");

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

    /// @dev Signature of `privateKey` that allows `orderId` to be finalised to `targetId` with `call`, under
    /// `domainSeparator`.
    function _allowOpen(
        uint256 privateKey,
        bytes32 domainSeparator,
        bytes32 orderId,
        bytes32 targetId,
        bytes memory call
    ) internal pure returns (bytes memory) {
        bytes32 structHash = keccak256(abi.encode(ALLOW_OPEN_TYPEHASH, orderId, targetId, keccak256(call)));
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(privateKey, keccak256(abi.encodePacked("\x19\x01", domainSeparator, structHash)));
        return bytes.concat(r, s, bytes1(v));
    }

    /// @dev Signature of `recipient` for this settler.
    function _allowOpen(
        bytes32 orderId,
        bytes32 targetId,
        bytes memory call
    ) internal view returns (bytes memory) {
        return _allowOpen(recipientKey, settler.DOMAIN_SEPARATOR(), orderId, targetId, call);
    }

    /// @dev `anyone` submits `signature` for an order whose fill is attested with `recipient` as its solver.
    function _finaliseWithSignature(
        StandardOrder memory order,
        bytes32 targetId,
        bytes memory call,
        bytes memory signature
    ) internal {
        vm.prank(anyone);
        settler.finaliseWithSignature(order, _solveParams(), targetId, call, signature);
    }

    function _assertInvalidSigner(
        StandardOrder memory order,
        bytes32 targetId,
        bytes memory call,
        bytes memory signature
    ) internal {
        vm.expectRevert(InputSettlerBase.InvalidSigner.selector);
        _finaliseWithSignature(order, targetId, call, signature);
    }

    /// @dev With a signature of the order owner anyone finalises to the destination the owner signed. The owner and
    /// the caller are paid nothing.
    function test_finalise_with_signature(
        uint128 amount,
        address caller
    ) external {
        vm.assume(caller != target && caller != address(settler));
        StandardOrder memory order = _order(address(token), amount, address(this));
        bytes32 orderId = _open(order);
        _attest(order, recipientId, fillDeadline);
        bytes32 targetId = target.toIdentifier();
        bytes memory signature = _allowOpen(orderId, targetId, hex"");
        uint256 callerBalance = token.balanceOf(caller);
        uint256 recipientBalance = token.balanceOf(recipient);

        vm.expectEmit();
        emit InputSettlerBase.Finalised(orderId, recipientId, targetId);
        vm.prank(caller);
        settler.finaliseWithSignature(order, _solveParams(), targetId, hex"", signature);

        assertEq(token.balanceOf(target), amount);
        assertEq(token.balanceOf(recipient), recipientBalance);
        assertEq(token.balanceOf(caller), callerBalance);
        assertEq(token.balanceOf(address(settler)), 0);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Claimed);
    }

    /// @dev A signed call is delivered to the destination with the order's inputs, once it has been paid. Without a
    /// call the destination is not called.
    function test_finalise_with_signature_calls_destination() external {
        HooklessFinaliseReceiver receiver = new HooklessFinaliseReceiver(address(token));
        bytes32 receiverId = address(receiver).toIdentifier();
        StandardOrder memory order = _order(AMOUNT);
        bytes32 orderId = _open(order);
        uint256 snapshot = vm.snapshotState();

        _finaliseWithSignature(order, receiverId, hex"", _allowOpen(orderId, receiverId, hex""));
        assertEq(token.balanceOf(address(receiver)), AMOUNT);
        assertEq(receiver.calls(), 0);

        vm.revertToState(snapshot);
        bytes memory call = hex"c0ffee";
        _finaliseWithSignature(order, receiverId, call, _allowOpen(orderId, receiverId, call));

        assertEq(receiver.calls(), 1);
        assertEq(receiver.caller(), address(settler));
        assertEq(receiver.inputsHash(), keccak256(abi.encode(order.inputs)));
        assertEq(receiver.executionData(), call);
        assertEq(receiver.balanceAtCall(), AMOUNT);
        assertEq(token.balanceOf(address(receiver)), AMOUNT);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Claimed);
    }

    /// @dev A destination that rejects the call undoes the whole finalisation. The order stays open and the same
    /// signature finalises it once the destination accepts the call.
    function test_finalise_with_signature_revert_destination_rejects_call() external {
        HooklessFinaliseReceiver receiver = new HooklessFinaliseReceiver(address(token));
        bytes32 receiverId = address(receiver).toIdentifier();
        StandardOrder memory order = _order(AMOUNT);
        bytes32 orderId = _open(order);
        bytes memory call = hex"c0ffee";
        bytes memory signature = _allowOpen(orderId, receiverId, call);
        receiver.setReject(true);

        vm.expectRevert(HooklessFinaliseReceiver.Rejected.selector);
        _finaliseWithSignature(order, receiverId, call, signature);
        assertEq(token.balanceOf(address(receiver)), 0);
        assertEq(token.balanceOf(address(settler)), AMOUNT);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Deposited);

        receiver.setReject(false);
        _finaliseWithSignature(order, receiverId, call, signature);
        assertEq(token.balanceOf(address(receiver)), AMOUNT);
        assertEq(receiver.calls(), 1);
    }

    /// @dev The signature has to be the order owner's, for this order, destination and call, under the domain of this
    /// settler on this chain.
    function test_finalise_with_signature_revert_invalid_signer() external {
        StandardOrder memory order = _order(AMOUNT);
        bytes32 orderId = _open(order);
        StandardOrder memory other = _order(AMOUNT);
        other.nonce = 1;
        bytes32 otherOrderId = _open(other);
        bytes32 targetId = target.toIdentifier();
        bytes32 separator = settler.DOMAIN_SEPARATOR();
        assertEq(separator, _domainSeparator("OIFHooklessEscrow", block.chainid, address(settler)));
        (, uint256 anyoneKey) = makeAddrAndKey("anyone");

        // Not the order owner: the caller, the sponsor, nobody.
        _assertInvalidSigner(order, targetId, hex"", _allowOpen(anyoneKey, separator, orderId, targetId, hex""));
        _assertInvalidSigner(order, targetId, hex"", _allowOpen(solverPrivateKey, separator, orderId, targetId, hex""));
        _assertInvalidSigner(order, targetId, hex"", hex"");

        // The order owner, for another destination, call or order.
        _assertInvalidSigner(order, targetId, hex"", _allowOpen(orderId, anyone.toIdentifier(), hex""));
        _assertInvalidSigner(order, targetId, hex"", _allowOpen(orderId, targetId, hex"01"));
        _assertInvalidSigner(order, targetId, hex"01", _allowOpen(orderId, targetId, hex""));
        _assertInvalidSigner(order, targetId, hex"", _allowOpen(otherOrderId, targetId, hex""));

        // The order owner, under another domain: the standard settler, the name of the hookless Compact settler,
        // another deployment of this settler, another chain.
        bytes32[4] memory separators = [
            InputSettlerEscrow(inputSettlerEscrow).DOMAIN_SEPARATOR(),
            _domainSeparator("OIFHooklessCompact", block.chainid, address(settler)),
            new HooklessInputSettlerEscrow(feeOwner).DOMAIN_SEPARATOR(),
            _domainSeparator("OIFHooklessEscrow", block.chainid + 1, address(settler))
        ];
        for (uint256 i; i < separators.length; ++i) {
            assertNotEq(separators[i], separator);
            _assertInvalidSigner(
                order, targetId, hex"", _allowOpen(recipientKey, separators[i], orderId, targetId, hex"")
            );
        }

        assertEq(token.balanceOf(address(settler)), 2 * AMOUNT);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Deposited);

        _finaliseWithSignature(order, targetId, hex"", _allowOpen(orderId, targetId, hex""));
        assertEq(token.balanceOf(target), AMOUNT);
        _assertStatus(other, InputSettlerEscrow.OrderStatus.Deposited);
    }

    function test_finalise_with_signature_revert_no_destination() external {
        StandardOrder memory order = _order(AMOUNT);
        bytes memory signature = _allowOpen(_open(order), bytes32(0), hex"");

        vm.expectRevert(InputSettlerBase.NoDestination.selector);
        _finaliseWithSignature(order, bytes32(0), hex"", signature);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Deposited);
    }

    /// @dev The signature is checked against the solver the caller names, and that solver against the oracle. A caller
    /// that names itself and signs for itself is not attested.
    function test_finalise_with_signature_revert_signer_not_attested() external {
        StandardOrder memory order = _order(address(token), AMOUNT, address(this));
        bytes32 orderId = _open(order);
        _attest(order, recipientId, fillDeadline);
        (, uint256 anyoneKey) = makeAddrAndKey("anyone");
        bytes32 anyoneId = anyone.toIdentifier();
        bytes memory signature = _allowOpen(anyoneKey, settler.DOMAIN_SEPARATOR(), orderId, anyoneId, hex"");

        vm.prank(anyone);
        vm.expectRevert(InvalidProofSeries.selector);
        settler.finaliseWithSignature(order, _solveParams(anyoneId, fillDeadline), anyoneId, hex"", signature);

        assertEq(token.balanceOf(address(settler)), AMOUNT);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Deposited);
    }

    /// @dev A signature does not replace the proof of the fill. Submitted too early it reverts and is not used up.
    function test_finalise_with_signature_revert_not_attested_then_attested() external {
        StandardOrder memory order = _order(address(token), AMOUNT, address(this));
        bytes32 orderId = _open(order);
        bytes32 targetId = target.toIdentifier();
        bytes memory signature = _allowOpen(orderId, targetId, hex"");

        vm.expectRevert(InvalidProofSeries.selector);
        _finaliseWithSignature(order, targetId, hex"", signature);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Deposited);

        _attest(order, recipientId, fillDeadline);
        _finaliseWithSignature(order, targetId, hex"", signature);
        assertEq(token.balanceOf(target), AMOUNT);
    }

    /// @dev With several outputs the order owner is the solver of the first. The solver of another output cannot sign
    /// the inputs away, whichever order it names the solvers in.
    function test_finalise_with_signature_two_outputs_solver_of_the_first_signs() external {
        StandardOrder memory order = _order(address(token), AMOUNT, address(this));
        MandateOutput[] memory outputs = new MandateOutput[](2);
        outputs[0] = order.outputs[0];
        outputs[1] = MandateOutput({
            oracle: outputs[0].oracle,
            settler: outputs[0].settler,
            chainId: outputs[0].chainId,
            token: outputs[0].token,
            amount: outputs[0].amount + 1,
            recipient: outputs[0].recipient,
            callbackData: hex"",
            context: _context(anyone)
        });
        order.outputs = outputs;
        bytes32 orderId = _open(order);
        bytes32 anyoneId = anyone.toIdentifier();
        bytes32 targetId = target.toIdentifier();
        // The oracle attests both fills together: the first by recipient, the second by anyone.
        _validProofSeries[
            bytes.concat(_proofSeries(outputs[0], orderId, recipientId), _proofSeries(outputs[1], orderId, anyoneId))
        ] = true;
        InputSettlerBase.SolveParams[] memory solveParams = new InputSettlerBase.SolveParams[](2);
        solveParams[0] = InputSettlerBase.SolveParams({ timestamp: fillDeadline, solver: recipientId });
        solveParams[1] = InputSettlerBase.SolveParams({ timestamp: fillDeadline, solver: anyoneId });
        InputSettlerBase.SolveParams[] memory swapped = new InputSettlerBase.SolveParams[](2);
        swapped[0] = solveParams[1];
        swapped[1] = solveParams[0];
        (, uint256 anyoneKey) = makeAddrAndKey("anyone");
        bytes memory signature = _allowOpen(anyoneKey, settler.DOMAIN_SEPARATOR(), orderId, targetId, hex"");

        vm.expectRevert(InputSettlerBase.InvalidSigner.selector);
        settler.finaliseWithSignature(order, solveParams, targetId, hex"", signature);
        vm.expectRevert(InvalidProofSeries.selector);
        settler.finaliseWithSignature(order, swapped, targetId, hex"", signature);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Deposited);

        signature = _allowOpen(orderId, targetId, hex"");
        vm.prank(anyone);
        settler.finaliseWithSignature(order, solveParams, targetId, hex"", signature);
        assertEq(token.balanceOf(target), AMOUNT);
        assertEq(token.balanceOf(anyone), 0);
    }

    /// @dev A signature lifts none of the checks on the order: that it was opened, that its fill was in time and that
    /// this is its chain.
    function test_finalise_with_signature_revert_order_checks() external {
        StandardOrder memory order = _order(AMOUNT);
        // The escrow holds the input of another order.
        StandardOrder memory other = _order(AMOUNT);
        other.nonce = 1;
        _open(other);
        bytes32 targetId = target.toIdentifier();
        bytes memory signature = _allowOpen(settler.orderIdentifier(order), targetId, hex"");

        vm.expectRevert(InputSettlerEscrow.InvalidOrderStatus.selector);
        _finaliseWithSignature(order, targetId, hex"", signature);

        _open(order);
        vm.expectRevert(abi.encodeWithSelector(InputSettlerBase.FilledTooLate.selector, fillDeadline, fillDeadline + 1));
        settler.finaliseWithSignature(order, _solveParams(recipientId, fillDeadline + 1), targetId, hex"", signature);

        uint256 originChainId = order.originChainId;
        vm.chainId(originChainId + 1);
        signature = _allowOpen(settler.orderIdentifier(order), targetId, hex"");
        vm.expectRevert(abi.encodeWithSelector(InputSettlerBase.WrongChain.selector, originChainId, originChainId + 1));
        _finaliseWithSignature(order, targetId, hex"", signature);
    }

    /// @dev A purchase makes the purchaser the order owner. The solver's signature stops working and the purchaser's
    /// is the one that counts.
    function test_finalise_with_signature_purchased() external {
        StandardOrder memory order = _order(AMOUNT);
        bytes32 orderId = _open(order);
        bytes32 targetId = target.toIdentifier();
        bytes memory solverSignature = _allowOpen(orderId, targetId, hex"");
        _purchase(order, recipientId);

        _assertInvalidSigner(order, targetId, hex"", solverSignature);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Deposited);

        bytes memory purchaserSignature =
            _allowOpen(purchaserPrivateKey, settler.DOMAIN_SEPARATOR(), orderId, targetId, hex"");
        vm.expectEmit();
        emit InputSettlerBase.Finalised(orderId, recipientId, targetId);
        _finaliseWithSignature(order, targetId, hex"", purchaserSignature);

        assertEq(token.balanceOf(target), AMOUNT);
        assertEq(token.balanceOf(purchaser), 0);
        // What the purchaser paid it.
        assertEq(token.balanceOf(recipient), AMOUNT);
        assertEq(token.balanceOf(address(settler)), 0);
    }

    /// @dev A purchase from a solver the fill is not credited to leaves the order owner as it was.
    function test_finalise_with_signature_purchased_from_another_solver() external {
        StandardOrder memory order = _order(AMOUNT);
        bytes32 orderId = _open(order);
        bytes32 targetId = target.toIdentifier();
        _purchase(order, anyone.toIdentifier());
        assertEq(token.balanceOf(anyone), AMOUNT);

        _finaliseWithSignature(order, targetId, hex"", _allowOpen(orderId, targetId, hex""));
        assertEq(token.balanceOf(target), AMOUNT);
        assertEq(token.balanceOf(purchaser), 0);
    }

    /// @dev An order is finalised once, whichever way.
    function test_finalise_with_signature_revert_twice() external {
        StandardOrder memory order = _order(AMOUNT);
        bytes32 orderId = _open(order);
        // A second order keeps the escrow funded: only the status stops a second payment.
        StandardOrder memory other = _order(AMOUNT);
        other.nonce = 1;
        _open(other);
        bytes32 targetId = target.toIdentifier();
        bytes memory signature = _allowOpen(orderId, targetId, hex"");

        _finaliseWithSignature(order, targetId, hex"", signature);

        vm.expectRevert(InputSettlerEscrow.InvalidOrderStatus.selector);
        _finaliseWithSignature(order, targetId, hex"", signature);
        vm.expectRevert(InputSettlerEscrow.InvalidOrderStatus.selector);
        settler.finalise(order, _solveParams(), recipientId, hex"");
        vm.expectRevert(InputSettlerEscrow.InvalidOrderStatus.selector);
        settler.finalise(order, _solveParams());

        assertEq(token.balanceOf(target), AMOUNT);
        assertEq(token.balanceOf(recipient), 0);
        assertEq(token.balanceOf(address(settler)), AMOUNT);
    }

    /// @dev Anyone can finalise to the order owner before its signature is submitted. The signature is then void.
    function test_finalise_then_with_signature_reverts() external {
        StandardOrder memory order = _order(AMOUNT);
        bytes32 orderId = _open(order);
        StandardOrder memory other = _order(AMOUNT);
        other.nonce = 1;
        _open(other);
        bytes32 targetId = target.toIdentifier();
        bytes memory signature = _allowOpen(orderId, targetId, hex"");

        vm.prank(anyone);
        settler.finalise(order, _solveParams());

        vm.expectRevert(InputSettlerEscrow.InvalidOrderStatus.selector);
        _finaliseWithSignature(order, targetId, hex"", signature);

        assertEq(token.balanceOf(recipient), AMOUNT);
        assertEq(token.balanceOf(target), 0);
        assertEq(token.balanceOf(address(settler)), AMOUNT);
    }

    /// @dev An order owner that is a contract signs through ERC-1271.
    function test_finalise_with_signature_erc1271_owner() external {
        (address signer, uint256 signerKey) = makeAddrAndKey("signer");
        (, uint256 anyoneKey) = makeAddrAndKey("anyone");
        bytes32 walletId = address(new HooklessCompactERC1271Wallet(signer)).toIdentifier();
        StandardOrder memory order = _order(address(token), AMOUNT, address(this));
        bytes32 orderId = _open(order);
        _attest(order, walletId, fillDeadline);
        bytes32 targetId = target.toIdentifier();
        bytes32 separator = settler.DOMAIN_SEPARATOR();

        bytes memory signature = _allowOpen(anyoneKey, separator, orderId, targetId, hex"");
        vm.expectRevert(InputSettlerBase.InvalidSigner.selector);
        settler.finaliseWithSignature(order, _solveParams(walletId, fillDeadline), targetId, hex"", signature);

        signature = _allowOpen(signerKey, separator, orderId, targetId, hex"");
        vm.prank(anyone);
        settler.finaliseWithSignature(order, _solveParams(walletId, fillDeadline), targetId, hex"", signature);
        assertEq(token.balanceOf(target), AMOUNT);
    }

    /// @dev An order owner that the input token refuses to pay cannot be finalised to. With its signature the order
    /// is finalised to an address that can be paid.
    function test_finalise_with_signature_owner_cannot_receive_token() external {
        HooklessCompactERC20 payToken = new HooklessCompactERC20();
        StandardOrder memory order = _order(address(payToken), AMOUNT, alwaysYesOracle);
        bytes32 orderId = _open(order);
        bytes32 targetId = target.toIdentifier();
        bytes memory toItself = _allowOpen(orderId, recipientId, hex"");
        payToken.setBlocked(recipient, true);

        vm.expectRevert(abi.encodeWithSelector(HooklessCompactERC20.Blocked.selector, recipient));
        settler.finalise(order, _solveParams(), recipientId, hex"");
        vm.expectRevert(abi.encodeWithSelector(HooklessCompactERC20.Blocked.selector, recipient));
        settler.finalise(order, _solveParams());
        vm.expectRevert(abi.encodeWithSelector(HooklessCompactERC20.Blocked.selector, recipient));
        _finaliseWithSignature(order, recipientId, hex"", toItself);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Deposited);

        _finaliseWithSignature(order, targetId, hex"", _allowOpen(orderId, targetId, hex""));
        assertEq(payToken.balanceOf(target), AMOUNT);
        assertEq(payToken.balanceOf(address(settler)), 0);
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Claimed);
    }

    /// @dev A native input is paid to the signed destination.
    function test_finalise_with_signature_native_input() external {
        StandardOrder memory order = _order(address(0), AMOUNT, alwaysYesOracle);
        vm.deal(solver, AMOUNT);
        vm.prank(solver);
        settler.open{ value: AMOUNT }(order);
        bytes32 orderId = settler.orderIdentifier(order);
        bytes32 targetId = target.toIdentifier();

        _finaliseWithSignature(order, targetId, hex"", _allowOpen(orderId, targetId, hex""));
        assertEq(target.balance, AMOUNT);
        assertEq(recipient.balance, 0);
        assertEq(address(settler).balance, 0);
    }

    /// @dev An order owner that is a contract and cannot receive native value has the order finalised elsewhere.
    function test_finalise_with_signature_owner_rejects_native() external {
        (address signer, uint256 signerKey) = makeAddrAndKey("signer");
        address wallet = address(new HooklessCompactERC1271Wallet(signer));
        bytes32 walletId = wallet.toIdentifier();
        StandardOrder memory order = _order(address(0), AMOUNT, alwaysYesOracle);
        vm.deal(solver, AMOUNT);
        vm.prank(solver);
        settler.open{ value: AMOUNT }(order);
        bytes32 orderId = settler.orderIdentifier(order);
        bytes32 targetId = target.toIdentifier();

        vm.expectRevert(Errors.FailedCall.selector);
        settler.finalise(order, _solveParams(walletId, fillDeadline), walletId, hex"");
        _assertStatus(order, InputSettlerEscrow.OrderStatus.Deposited);

        bytes memory signature = _allowOpen(signerKey, settler.DOMAIN_SEPARATOR(), orderId, targetId, hex"");
        vm.prank(anyone);
        settler.finaliseWithSignature(order, _solveParams(walletId, fillDeadline), targetId, hex"", signature);
        assertEq(target.balance, AMOUNT);
        assertEq(wallet.balance, 0);
    }

    /// @dev Like `finalise`, it is not blocked after the expiry of the order. Whichever of it and `refund` comes first
    /// settles the order.
    function test_finalise_with_signature_after_expiry_then_refund_reverts() external {
        StandardOrder memory order = _order(address(token), AMOUNT, address(this));
        bytes32 orderId = _open(order);
        _attest(order, recipientId, fillDeadline);
        bytes32 targetId = target.toIdentifier();
        bytes memory signature = _allowOpen(orderId, targetId, hex"");

        vm.warp(uint256(expires) + 1 days);
        _finaliseWithSignature(order, targetId, hex"", signature);
        assertEq(token.balanceOf(target), AMOUNT);

        vm.expectRevert(InputSettlerEscrow.InvalidOrderStatus.selector);
        settler.refund(order);
        assertEq(token.balanceOf(solver), 0);
    }

    function test_refund_then_finalise_with_signature_reverts() external {
        StandardOrder memory order = _order(address(token), AMOUNT, address(this));
        bytes32 orderId = _open(order);
        _attest(order, recipientId, fillDeadline);
        // A second order keeps the escrow funded: only the status stops a second payment.
        StandardOrder memory other = _order(AMOUNT);
        other.nonce = 1;
        _open(other);
        bytes32 targetId = target.toIdentifier();
        bytes memory signature = _allowOpen(orderId, targetId, hex"");

        vm.warp(uint256(expires) + 1);
        settler.refund(order);

        vm.expectRevert(InputSettlerEscrow.InvalidOrderStatus.selector);
        _finaliseWithSignature(order, targetId, hex"", signature);
        assertEq(token.balanceOf(solver), AMOUNT);
        assertEq(token.balanceOf(target), 0);
        assertEq(token.balanceOf(address(settler)), AMOUNT);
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

    /// @dev The calls a token could make back into the settler to settle `order` a second time.
    function _settleAgain(
        StandardOrder memory order
    ) internal view returns (bytes[3] memory) {
        return [
            abi.encodeCall(IInputSettlerEscrow.finalise, (order, _solveParams(), recipientId, hex"")),
            abi.encodeCall(IInputSettlerEscrow.finalise, (order, _solveParams(), recipientId, hex"")),
            abi.encodeCall(settler.refund, (order))
        ];
    }

    /// @dev Opens another order from within a transfer of `outer`, as InputSettlerEscrow allows.
    function _assertNestedOpenSucceeds(
        HooklessHookERC20 hookToken,
        address caller,
        bytes memory outer,
        bool beforeTransfer
    ) internal returns (StandardOrder memory other) {
        other = _order(address(hookToken), AMOUNT / 2, alwaysYesOracle);
        other.nonce = 2;
        _fund(hookToken, address(hookToken), AMOUNT / 2);
        hookToken.setHook(address(settler), abi.encodeCall(settler.open, (other)), beforeTransfer);

        vm.prank(caller);
        (bool success,) = address(settler).call(outer);
        assertTrue(success);
        assertTrue(hookToken.hookSuccess());
        _assertStatus(other, InputSettlerEscrow.OrderStatus.Deposited);
    }

    /// @dev Settling an order from within the collection of its own inputs fails the opening, as in
    /// InputSettlerEscrow: the order was not Deposited when its collection ended.
    /// forge-config: default.fuzz.runs = 32
    function test_reentrancy_open_revert_settled_during_collection(
        bool beforeTransfer,
        uint8 openWith
    ) external {
        (HooklessHookERC20 hookToken, StandardOrder memory order) = _hookOrder();
        _fund(hookToken, solver, AMOUNT);
        vm.prank(solver);
        hookToken.approve(permit2, type(uint256).max);
        openWith = openWith % 3;
        bytes memory outer = openWith == 0
            ? abi.encodeCall(settler.open, (order))
            : abi.encodeCall(
                settler.openFor,
                (order, solver, openWith == 1 ? bytes(hex"") : _permit2Signature(address(settler), order))
            );

        // Refund cannot be reached before expiry, which opening requires to be ahead.
        bytes[3] memory nested = _settleAgain(order);
        for (uint256 i; i < 2; ++i) {
            hookToken.setHook(address(settler), nested[i], beforeTransfer);
            vm.prank(solver);
            vm.expectRevert(InputSettlerEscrow.ReentrancyDetected.selector);
            (bool success,) = address(settler).call(outer);
            success;
        }

        _assertStatus(order, InputSettlerEscrow.OrderStatus.None);
        assertEq(hookToken.balanceOf(address(settler)), AMOUNT);
        assertEq(hookToken.balanceOf(solver), AMOUNT);
        assertEq(hookToken.balanceOf(recipient), 0);
    }

    /// forge-config: default.fuzz.runs = 32
    function test_reentrancy_open_another_order_during_open(
        bool beforeTransfer
    ) external {
        (HooklessHookERC20 hookToken, StandardOrder memory order) = _hookOrder();
        _fund(hookToken, solver, AMOUNT);

        _assertNestedOpenSucceeds(hookToken, solver, abi.encodeCall(settler.open, (order)), beforeTransfer);

        _assertStatus(order, InputSettlerEscrow.OrderStatus.Deposited);
        assertEq(hookToken.balanceOf(address(settler)), 2 * AMOUNT + AMOUNT / 2);
    }

    /// @dev Finalise and refund resolve the order before paying: it cannot be settled again from within the payment.
    /// forge-config: default.fuzz.runs = 32
    function test_reentrancy_during_finalise(
        bool beforeTransfer
    ) external {
        (HooklessHookERC20 hookToken, StandardOrder memory order) = _hookOrder();
        _open(order);
        bytes[3] memory nested = _settleAgain(order);

        uint256 snapshot = vm.snapshotState();
        for (uint256 i; i < nested.length; ++i) {
            if (i == 2) vm.warp(uint256(expires) + 1);
            hookToken.setHook(address(settler), nested[i], beforeTransfer);
            vm.prank(anyone);
            settler.finalise(order, _solveParams(), recipientId, hex"");
            assertTrue(hookToken.hookCalled());
            assertEq(bytes4(hookToken.hookReturnData()), InputSettlerEscrow.InvalidOrderStatus.selector);

            _assertStatus(order, InputSettlerEscrow.OrderStatus.Claimed);
            assertEq(hookToken.balanceOf(recipient), AMOUNT);
            assertEq(hookToken.balanceOf(solver), 0);
            assertEq(hookToken.balanceOf(address(settler)), AMOUNT);
            vm.revertToState(snapshot);
        }
    }

    /// forge-config: default.fuzz.runs = 32
    function test_reentrancy_during_refund(
        bool beforeTransfer
    ) external {
        (HooklessHookERC20 hookToken, StandardOrder memory order) = _hookOrder();
        _open(order);
        vm.warp(uint256(expires) + 1);
        bytes[3] memory nested = _settleAgain(order);

        uint256 snapshot = vm.snapshotState();
        for (uint256 i; i < nested.length; ++i) {
            hookToken.setHook(address(settler), nested[i], beforeTransfer);
            vm.prank(anyone);
            settler.refund(order);
            assertTrue(hookToken.hookCalled());
            assertEq(bytes4(hookToken.hookReturnData()), InputSettlerEscrow.InvalidOrderStatus.selector);

            _assertStatus(order, InputSettlerEscrow.OrderStatus.Refunded);
            assertEq(hookToken.balanceOf(solver), AMOUNT);
            assertEq(hookToken.balanceOf(recipient), 0);
            assertEq(hookToken.balanceOf(address(settler)), AMOUNT);
            vm.revertToState(snapshot);
        }
    }

    /// forge-config: default.fuzz.runs = 32
    function test_reentrancy_open_another_order_during_finalise(
        bool beforeTransfer
    ) external {
        (HooklessHookERC20 hookToken, StandardOrder memory order) = _hookOrder();
        _open(order);

        _assertNestedOpenSucceeds(
            hookToken,
            anyone,
            abi.encodeCall(IInputSettlerEscrow.finalise, (order, _solveParams(), recipientId, hex"")),
            beforeTransfer
        );

        _assertStatus(order, InputSettlerEscrow.OrderStatus.Claimed);
        assertEq(hookToken.balanceOf(recipient), AMOUNT);
        assertEq(hookToken.balanceOf(address(settler)), AMOUNT + AMOUNT / 2);
    }

    /// @dev Finalise and refund take no native value.
    function test_finalise_and_refund_are_not_payable() external {
        StandardOrder memory order = _order(AMOUNT);
        _open(order);
        vm.deal(solver, 3);

        bytes[3] memory calls = [
            abi.encodeCall(IInputSettlerEscrow.finalise, (order, _solveParams(), recipientId, hex"")),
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
        settler.finalise(order, _solveParams(), recipientId, hex"");
        vm.snapshotGasLastCall("inputSettler", "hooklessEscrowFinalise");

        order.nonce = 1;
        _open(order);
        vm.warp(uint256(expires) + 1);
        vm.prank(anyone);
        settler.refund(order);
        vm.snapshotGasLastCall("inputSettler", "hooklessEscrowRefund");
    }

    /// forge-config: default.isolate = true
    function test_finalise_to_owner_gas() external {
        StandardOrder memory order = _order(address(token), AMOUNT, address(this));
        _open(order);

        _attest(order, recipientId, fillDeadline);
        vm.prank(anyone);
        settler.finalise(order, _solveParams());
        vm.snapshotGasLastCall("inputSettler", "hooklessEscrowFinaliseToOwner");
    }
}
