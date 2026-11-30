// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { ReentrancyGuardTransient } from "openzeppelin/utils/ReentrancyGuardTransient.sol";
import { Ownable } from "solady/auth/Ownable.sol";

import { InputSettlerBase } from "../../../src/input/InputSettlerBase.sol";
import { HooklessInputSettlerEscrow } from "../../../src/input/hookless/HooklessInputSettlerEscrow.sol";
import { UnsignedPurchase } from "../../../src/input/hookless/UnsignedPurchase.sol";
import { MandateOutput } from "../../../src/input/types/MandateOutputType.sol";
import { StandardOrder } from "../../../src/input/types/StandardOrderType.sol";
import { IHooklessInputSettlerEscrow } from "../../../src/interfaces/IHooklessInputSettlerEscrow.sol";
import { IInputSettlerEscrow } from "../../../src/interfaces/IInputSettlerEscrow.sol";
import { LibAddress } from "../../../src/libs/LibAddress.sol";
import { MandateOutputEncodingLib } from "../../../src/libs/MandateOutputEncodingLib.sol";
import { PayoutContextLib } from "../../../src/libs/PayoutContextLib.sol";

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
    constructor() HooklessInputSettlerEscrow(0, address(0), 0) { }

    function exposedPermit2() external pure returns (address) {
        return address(_PERMIT2());
    }
}

/**
 * @dev The solver is `order.user`: it escrows the input. `recipient` is the payout recipient of the order's context.
 * `purchaser` pays for purchases and `newOwner` is the purchaser it names. The test contract is an input oracle that
 * attests only what `_attest` registered.
 */
contract HooklessInputSettlerEscrowTest is InputSettlerEscrowTestBase {
    using LibAddress for address;

    uint32 constant MIN_PROOF_WINDOW = 6 hours;
    uint64 constant FEE = 0.001e18; // 0.1%
    uint64 constant MAX_FEE = 0.05e18;
    uint8 constant PURCHASABLE = 0x01;
    uint256 constant AMOUNT = 1e18;

    bytes32 constant BITCOIN_ORACLE = bytes32(uint256(uint160(0x00000000000000000000000000000000000B17C0)));
    /// @dev 0xBC in the 20th byte from the right of the first 30 bytes, then 1 confirmation and the address type.
    bytes32 constant BITCOIN_TOKEN = 0x000000000000000000000000BC00000000000000000000000000000000000103;

    HooklessInputSettlerEscrow settler;

    address admin = makeAddr("admin");
    address recipient = makeAddr("recipient");
    address newOwner = makeAddr("newOwner");
    address anyone = makeAddr("anyone");
    bytes32 recipientId;
    bytes32 newOwnerId;

    uint32 fillDeadline;
    uint32 expires;

    function setUp() public override {
        super.setUp();
        settler = new HooklessInputSettlerEscrow(MIN_PROOF_WINDOW, admin, FEE);
        recipientId = recipient.toIdentifier();
        newOwnerId = newOwner.toIdentifier();

        fillDeadline = uint32(vm.getBlockTimestamp()) + 1 hours;
        expires = fillDeadline + MIN_PROOF_WINDOW;

        vm.prank(solver);
        token.approve(permit2, type(uint256).max);
    }

    // --- Helpers --- //

    function _context(
        uint8 flags
    ) internal view returns (bytes memory) {
        return PayoutContextLib.encode(recipientId, 0, flags, bytes32(0), 0);
    }

    function _order(
        address inputToken,
        uint256 amount,
        uint8 flags,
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
            context: _context(flags)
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
        uint256 amount,
        uint8 flags
    ) internal view returns (StandardOrder memory) {
        return _order(address(token), amount, flags, alwaysYesOracle);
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

    /// @dev A payout fill is attested with the payout recipient as its solver.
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

    function _paid(
        uint256 amount,
        uint256 fee
    ) internal pure returns (uint256) {
        return amount - amount * fee / 1e18;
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
        assertEq(settler.owner(), admin);
        assertEq(settler.purchaseFee(), FEE);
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

        vm.expectRevert(UnsignedPurchase.PurchaseFeeTooHigh.selector);
        new HooklessInputSettlerEscrow(MIN_PROOF_WINDOW, admin, MAX_FEE + 1);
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
        StandardOrder memory order = _order(AMOUNT, 0);
        assertNotEq(settler.orderIdentifier(order), IInputSettlerEscrow(inputSettlerEscrow).orderIdentifier(order));
    }

    // --- Open --- //

    function test_open(
        uint128 amount
    ) external {
        StandardOrder memory order = _order(amount, 0);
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
        StandardOrder memory order = _order(AMOUNT, 0);
        _fund(token, anyone, AMOUNT);

        vm.prank(anyone);
        settler.open(order);
        assertEq(token.balanceOf(anyone), 0);

        vm.warp(uint256(expires) + 1);
        settler.refund(order);
        assertEq(token.balanceOf(solver), AMOUNT);
    }

    function test_open_with_bonded_context() external {
        StandardOrder memory order = _order(AMOUNT, PURCHASABLE);
        order.outputs[0].context =
            PayoutContextLib.encode(recipientId, 1e6, PURCHASABLE, anyone.toIdentifier(), fillDeadline);
        _open(order);
        _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Deposited);
    }

    function test_open_for_sponsor(
        uint128 amount
    ) external {
        StandardOrder memory order = _order(amount, 0);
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
        StandardOrder memory order = _order(amount, 0);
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
        StandardOrder memory order = _order(AMOUNT, 0);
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

    /// @dev The signature covers the order: it does not open an order with another payout recipient.
    function test_open_for_permit2_revert_other_order() external {
        StandardOrder memory order = _order(AMOUNT, 0);
        token.mint(solver, AMOUNT);
        bytes memory signature = _permit2Signature(address(settler), order);

        order.outputs[0].context = PayoutContextLib.encode(anyone.toIdentifier(), 0, 0, bytes32(0), 0);
        vm.prank(anyone);
        vm.expectRevert(InputSettlerBase.InvalidSigner.selector);
        settler.openFor(order, solver, signature);
    }

    /// forge-config: default.fuzz.runs = 1000
    function test_open_for_3009(
        uint128 amount,
        uint256 nonce
    ) external {
        StandardOrder memory order = _order(amount, 0);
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
        StandardOrder memory order = _order(AMOUNT, 0);
        token.mint(solver, AMOUNT);
        bytes memory signature = _3009Signature(inputSettlerEscrow, order);

        vm.prank(anyone);
        vm.expectRevert("Signature invalid");
        settler.openFor(order, solver, signature);
        assertEq(token.balanceOf(solver), AMOUNT);
    }

    /// @dev With a single input there is a single signature: the standard settler's array encoding is not read.
    function test_open_for_3009_revert_array_encoded() external {
        StandardOrder memory order = _order(AMOUNT, 0);
        token.mint(solver, AMOUNT);
        bytes[] memory signatures = new bytes[](1);
        signatures[0] = get3009Signature(solverPrivateKey, address(settler), 0, order);

        vm.prank(anyone);
        vm.expectRevert("Signature invalid");
        settler.openFor(order, solver, abi.encodePacked(bytes1(0x01), abi.encode(signatures)));
    }

    function test_open_for_revert_signature_not_supported() external {
        StandardOrder memory order = _order(AMOUNT, 0);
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
        StandardOrder memory order = _order(AMOUNT, 0);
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

    function test_open_revert_callback_data(
        bytes calldata callbackData
    ) external {
        vm.assume(callbackData.length != 0);
        StandardOrder memory order = _order(AMOUNT, 0);
        order.outputs[0].callbackData = callbackData;
        _assertOpenReverts(order, abi.encodeWithSelector(HooklessInputSettlerEscrow.CallbackNotSupported.selector));
    }

    function test_open_revert_two_outputs() external {
        StandardOrder memory order = _order(AMOUNT, 0);
        MandateOutput[] memory outputs = new MandateOutput[](2);
        outputs[0] = order.outputs[0];
        outputs[1] = order.outputs[0];
        order.outputs = outputs;
        _assertOpenReverts(order, abi.encodeWithSelector(HooklessInputSettlerEscrow.NotSingleOutput.selector, 2));
    }

    function test_open_revert_no_outputs() external {
        StandardOrder memory order = _order(AMOUNT, 0);
        order.outputs = new MandateOutput[](0);
        _assertOpenReverts(order, abi.encodeWithSelector(HooklessInputSettlerEscrow.NotSingleOutput.selector, 0));
    }

    function test_open_revert_two_inputs() external {
        StandardOrder memory order = _order(AMOUNT, 0);
        uint256[2][] memory inputs = new uint256[2][](2);
        inputs[0] = [uint256(uint160(address(token))), AMOUNT / 2];
        inputs[1] = [uint256(uint160(address(anotherToken))), AMOUNT / 2];
        order.inputs = inputs;
        _assertOpenReverts(order, abi.encodeWithSelector(HooklessInputSettlerEscrow.NotSingleInput.selector, 2));
    }

    function test_open_revert_no_inputs() external {
        StandardOrder memory order = _order(AMOUNT, 0);
        order.inputs = new uint256[2][](0);
        _assertOpenReverts(order, abi.encodeWithSelector(HooklessInputSettlerEscrow.NotSingleInput.selector, 0));
    }

    function test_open_revert_native_input() external {
        StandardOrder memory order = _order(address(0), AMOUNT, 0, alwaysYesOracle);
        _assertOpenReverts(order, abi.encodeWithSelector(HooklessInputSettlerEscrow.NativeTokenNotSupported.selector));
    }

    function test_open_revert_dirty_token(
        uint96 dirt
    ) external {
        vm.assume(dirt != 0);
        StandardOrder memory order = _order(AMOUNT, 0);
        order.inputs[0][0] = uint256(dirt) << 160 | uint160(address(token));
        _assertOpenReverts(order, abi.encodeWithSelector(LibAddress.HasDirtyBits.selector));
    }

    function test_open_revert_token_without_code() external {
        StandardOrder memory order = _order(makeAddr("not a token"), AMOUNT, 0, alwaysYesOracle);
        _assertOpenReverts(order, hex"");
    }

    function test_open_revert_malformed_context() external {
        bytes32 dirtyId = bytes32(uint256(1) << 160 | uint160(recipient));
        bytes32 beneficiaryId = anyone.toIdentifier();
        bytes memory notPayoutContext = abi.encodeWithSelector(PayoutContextLib.NotPayoutContext.selector);
        bytes memory invalidBondTerms = abi.encodeWithSelector(PayoutContextLib.InvalidBondTerms.selector);
        bytes memory valid = _context(0);

        bytes[2][] memory cases = new bytes[2][](14);
        // Not a payout context.
        cases[0] = [bytes(hex""), notPayoutContext];
        cases[1] = [abi.encodePacked(bytes1(0x00)), notPayoutContext];
        cases[2] = [abi.encodePacked(bytes1(0xe0), bytes32(0), uint32(0)), notPayoutContext];
        cases[3] = [
            abi.encodePacked(bytes1(0xb0), recipientId, uint128(0), uint8(0), bytes32(0), uint32(0)), notPayoutContext
        ];
        cases[4] = [abi.encodePacked(valid, bytes1(0x00)), notPayoutContext];
        cases[5] = [
            abi.encodePacked(bytes1(0xb1), recipientId, uint128(0), uint8(0), bytes32(0), uint24(0)), notPayoutContext
        ];
        // Payout recipient.
        cases[6] = [
            PayoutContextLib.encode(bytes32(0), 0, 0, bytes32(0), 0),
            abi.encodeWithSelector(PayoutContextLib.InvalidPayoutAddress.selector, bytes32(0))
        ];
        cases[7] = [
            PayoutContextLib.encode(dirtyId, 0, 0, bytes32(0), 0),
            abi.encodeWithSelector(PayoutContextLib.InvalidPayoutAddress.selector, dirtyId)
        ];
        // Flags.
        cases[8] = [
            PayoutContextLib.encode(recipientId, 0, 0x02, bytes32(0), 0),
            abi.encodeWithSelector(PayoutContextLib.UnknownPayoutFlags.selector, 0x02)
        ];
        // Bond terms.
        cases[9] = [PayoutContextLib.encode(recipientId, 0, 0, beneficiaryId, 0), invalidBondTerms];
        cases[10] = [PayoutContextLib.encode(recipientId, 0, 0, bytes32(0), 1), invalidBondTerms];
        cases[11] = [PayoutContextLib.encode(recipientId, 1, 0, beneficiaryId, 0), invalidBondTerms];
        cases[12] = [
            PayoutContextLib.encode(recipientId, 1, 0, bytes32(0), 1),
            abi.encodeWithSelector(PayoutContextLib.InvalidPayoutAddress.selector, bytes32(0))
        ];
        cases[13] = [
            PayoutContextLib.encode(recipientId, 1, 0, dirtyId, 1),
            abi.encodeWithSelector(PayoutContextLib.InvalidPayoutAddress.selector, dirtyId)
        ];

        StandardOrder memory order = _order(AMOUNT, 0);
        for (uint256 i; i < cases.length; ++i) {
            order.outputs[0].context = cases[i][0];
            _assertOpenReverts(order, cases[i][1]);
        }
    }

    function test_open_proof_window() external {
        StandardOrder memory order = _order(AMOUNT, 0);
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
        StandardOrder memory order = _order(AMOUNT, 0);
        order.expires = fillDeadline - 1;
        _assertOpenReverts(
            order,
            abi.encodeWithSelector(InputSettlerBase.FillDeadlineAfterExpiry.selector, fillDeadline, fillDeadline - 1)
        );
    }

    function test_open_revert_fill_deadline_passed() external {
        StandardOrder memory order = _order(AMOUNT, 0);
        vm.warp(fillDeadline);
        _assertOpenReverts(order, abi.encodeWithSelector(InputSettlerBase.TimestampPassed.selector));
    }

    function test_open_revert_wrong_chain() external {
        StandardOrder memory order = _order(AMOUNT, 0);
        order.originChainId = block.chainid + 1;
        _assertOpenReverts(
            order, abi.encodeWithSelector(InputSettlerBase.WrongChain.selector, block.chainid + 1, block.chainid)
        );
    }

    function test_open_revert_user_is_zero() external {
        StandardOrder memory order = _order(AMOUNT, 0);
        order.user = address(0);
        _assertOpenReverts(order, abi.encodeWithSelector(InputSettlerBase.UserIsZero.selector));
    }

    // --- Open: balance check --- //

    function test_open_revert_fee_on_transfer() external {
        HooklessFeeOnTransferERC20 feeToken = new HooklessFeeOnTransferERC20();
        StandardOrder memory order = _order(address(feeToken), AMOUNT, 0, alwaysYesOracle);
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

    function test_finalise(
        uint128 amount,
        address caller,
        uint32 fillTime
    ) external {
        fillTime = uint32(bound(fillTime, 0, fillDeadline));
        StandardOrder memory order = _order(address(token), amount, 0, address(this));
        bytes32 orderId = _open(order);
        _attest(order, recipientId, fillTime);

        vm.expectEmit();
        emit InputSettlerBase.Finalised(orderId, recipientId, recipientId);
        vm.prank(caller);
        settler.finalise(order, _solveParams(recipientId, fillTime), recipientId);

        assertEq(token.balanceOf(recipient), amount);
        assertEq(token.balanceOf(address(settler)), 0);
        _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Claimed);
    }

    function test_finalise_revert_destination_not_order_owner(
        bytes32 destination
    ) external {
        vm.assume(destination != recipientId);
        StandardOrder memory order = _order(AMOUNT, 0);
        _open(order);

        vm.expectRevert(
            abi.encodeWithSelector(
                HooklessInputSettlerEscrow.DestinationNotOrderOwner.selector, recipientId, destination
            )
        );
        settler.finalise(order, _solveParams(), destination);
    }

    /// @dev Neither the solver nor a dirty encoding of the payout recipient is a destination.
    function test_finalise_revert_destination_solver_or_dirty() external {
        StandardOrder memory order = _order(AMOUNT, 0);
        _open(order);
        bytes32 solverId = solver.toIdentifier();
        bytes32 dirtyId = bytes32(uint256(1) << 160 | uint160(recipient));

        vm.prank(solver);
        vm.expectRevert(
            abi.encodeWithSelector(HooklessInputSettlerEscrow.DestinationNotOrderOwner.selector, recipientId, solverId)
        );
        settler.finalise(order, _solveParams(), solverId);

        vm.expectRevert(
            abi.encodeWithSelector(HooklessInputSettlerEscrow.DestinationNotOrderOwner.selector, recipientId, dirtyId)
        );
        settler.finalise(order, _solveParams(), dirtyId);
    }

    /// @dev The overload with the standard settler's signature finalises like the one without a call.
    function test_finalise_with_empty_call(
        address caller
    ) external {
        StandardOrder memory order = _order(AMOUNT, 0);
        bytes32 orderId = _open(order);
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
        StandardOrder memory order = _order(AMOUNT, 0);
        _open(order);
        _attest(order, recipientId, fillDeadline);

        vm.expectRevert(HooklessInputSettlerEscrow.CallNotSupported.selector);
        settler.finalise(order, _solveParams(), recipientId, call);
        _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Deposited);
    }

    function test_finalise_revert_filled_too_late() external {
        StandardOrder memory order = _order(AMOUNT, 0);
        _open(order);

        vm.expectRevert(abi.encodeWithSelector(InputSettlerBase.FilledTooLate.selector, fillDeadline, fillDeadline + 1));
        settler.finalise(order, _solveParams(recipientId, fillDeadline + 1), recipientId);
    }

    function test_finalise_revert_not_attested() external {
        StandardOrder memory order = _order(address(token), AMOUNT, 0, address(this));
        _open(order);

        vm.expectRevert(InvalidProofSeries.selector);
        settler.finalise(order, _solveParams(), recipientId);

        // An attestation is for one solver at one time.
        _attest(order, recipientId, fillDeadline);
        vm.expectRevert(InvalidProofSeries.selector);
        settler.finalise(order, _solveParams(recipientId, fillDeadline - 1), recipientId);
        vm.expectRevert(InvalidProofSeries.selector);
        settler.finalise(order, _solveParams(solver.toIdentifier(), fillDeadline), recipientId);

        assertEq(token.balanceOf(address(settler)), AMOUNT);
        _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Deposited);
    }

    /// @dev An attestation for an order of the standard settler does not finalise the same order here.
    function test_finalise_revert_attested_for_other_settler() external {
        StandardOrder memory order = _order(address(token), AMOUNT, 0, address(this));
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
        StandardOrder memory order = _order(AMOUNT, 0);
        _open(order);

        vm.expectRevert(InputSettlerBase.InvalidTimestampLength.selector);
        settler.finalise(order, new InputSettlerBase.SolveParams[](0), recipientId);
        vm.expectRevert(InputSettlerBase.InvalidTimestampLength.selector);
        settler.finalise(order, new InputSettlerBase.SolveParams[](2), recipientId);
    }

    function test_finalise_revert_twice() external {
        StandardOrder memory order = _order(AMOUNT, 0);
        _open(order);
        // A second order keeps the escrow funded: only the status stops a second payout.
        StandardOrder memory other = _order(AMOUNT, 0);
        other.nonce = 1;
        _open(other);

        settler.finalise(order, _solveParams(), recipientId);
        vm.expectRevert(HooklessInputSettlerEscrow.InvalidOrderStatus.selector);
        settler.finalise(order, _solveParams(), recipientId);

        assertEq(token.balanceOf(recipient), AMOUNT);
        assertEq(token.balanceOf(address(settler)), AMOUNT);
    }

    function test_finalise_revert_not_opened() external {
        StandardOrder memory order = _order(AMOUNT, 0);
        // The escrow holds the input of another order.
        StandardOrder memory other = _order(AMOUNT, 0);
        other.nonce = 1;
        _open(other);

        vm.expectRevert(HooklessInputSettlerEscrow.InvalidOrderStatus.selector);
        settler.finalise(order, _solveParams(), recipientId);
    }

    function test_finalise_revert_wrong_chain() external {
        StandardOrder memory order = _order(AMOUNT, 0);
        _open(order);

        uint256 originChainId = order.originChainId;
        vm.chainId(originChainId + 1);
        vm.expectRevert(abi.encodeWithSelector(InputSettlerBase.WrongChain.selector, originChainId, originChainId + 1));
        settler.finalise(order, _solveParams(), recipientId);
    }

    // --- Expiry: finalise and refund --- //

    function test_finalise_after_expiry_then_refund_reverts() external {
        StandardOrder memory order = _order(address(token), AMOUNT, 0, address(this));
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
        StandardOrder memory order = _order(amount, 0);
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
        StandardOrder memory order = _order(AMOUNT, 0);
        _open(order);
        // A second order keeps the escrow funded: only the status stops a second payout.
        StandardOrder memory other = _order(AMOUNT, 0);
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
        StandardOrder memory order = _order(AMOUNT, 0);
        StandardOrder memory other = _order(AMOUNT, 0);
        other.nonce = 1;
        _open(other);

        vm.warp(uint256(expires) + 1);
        vm.expectRevert(HooklessInputSettlerEscrow.InvalidOrderStatus.selector);
        settler.refund(order);
    }

    function test_refund_revert_wrong_chain() external {
        StandardOrder memory order = _order(AMOUNT, 0);
        _open(order);
        vm.warp(uint256(expires) + 1);

        uint256 originChainId = order.originChainId;
        vm.chainId(originChainId + 1);
        vm.expectRevert(abi.encodeWithSelector(InputSettlerBase.WrongChain.selector, originChainId, originChainId + 1));
        settler.refund(order);
    }

    // --- Purchase --- //

    function test_purchase_then_finalise() external {
        StandardOrder memory order = _order(address(token), AMOUNT, PURCHASABLE, address(this));
        bytes32 orderId = _open(order);
        uint256 paid = _paid(AMOUNT, FEE);
        assertEq(paid, 0.999e18);
        _fund(token, purchaser, paid);

        vm.expectEmit();
        emit UnsignedPurchase.OrderPurchased(orderId, newOwnerId, paid);
        vm.prank(purchaser);
        settler.purchaseOrder(order, newOwnerId, FEE);

        assertEq(settler.purchasers(orderId), newOwnerId);
        assertEq(token.balanceOf(recipient), paid);
        assertEq(token.balanceOf(purchaser), 0);
        assertEq(token.balanceOf(address(settler)), AMOUNT);
        _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Deposited);

        // The payout recipient is no longer the owner. The fill is still attested with it as the solver.
        _attest(order, recipientId, fillDeadline);
        vm.expectRevert(
            abi.encodeWithSelector(
                HooklessInputSettlerEscrow.DestinationNotOrderOwner.selector, newOwnerId, recipientId
            )
        );
        settler.finalise(order, _solveParams(), recipientId);

        vm.expectEmit();
        emit InputSettlerBase.Finalised(orderId, recipientId, newOwnerId);
        vm.prank(anyone);
        settler.finalise(order, _solveParams(), newOwnerId);

        assertEq(token.balanceOf(newOwner), AMOUNT);
        assertEq(token.balanceOf(recipient), paid);
        assertEq(token.balanceOf(address(settler)), 0);
    }

    function test_purchase_revert_not_purchasable() external {
        StandardOrder memory order = _order(AMOUNT, 0);
        _open(order);
        _fund(token, purchaser, AMOUNT);

        vm.prank(purchaser);
        vm.expectRevert(UnsignedPurchase.NotPurchasable.selector);
        settler.purchaseOrder(order, newOwnerId, 0);
    }

    function test_purchase_revert_not_opened() external {
        StandardOrder memory order = _order(AMOUNT, PURCHASABLE);
        _fund(token, purchaser, AMOUNT);

        vm.prank(purchaser);
        vm.expectRevert(HooklessInputSettlerEscrow.InvalidOrderStatus.selector);
        settler.purchaseOrder(order, newOwnerId, 0);
    }

    function test_purchase_revert_finalised() external {
        StandardOrder memory order = _order(AMOUNT, PURCHASABLE);
        _open(order);
        settler.finalise(order, _solveParams(), recipientId);
        _fund(token, purchaser, AMOUNT);

        vm.prank(purchaser);
        vm.expectRevert(HooklessInputSettlerEscrow.InvalidOrderStatus.selector);
        settler.purchaseOrder(order, newOwnerId, 0);
        assertEq(token.balanceOf(purchaser), AMOUNT);
    }

    /// @dev A refunded order has expired, which is checked first.
    function test_purchase_revert_refunded() external {
        StandardOrder memory order = _order(AMOUNT, PURCHASABLE);
        _open(order);
        vm.warp(uint256(expires) + 1);
        settler.refund(order);
        _fund(token, purchaser, AMOUNT);

        vm.prank(purchaser);
        vm.expectRevert(InputSettlerBase.TimestampPassed.selector);
        settler.purchaseOrder(order, newOwnerId, 0);
        assertEq(token.balanceOf(purchaser), AMOUNT);
    }

    function test_purchase_expiry() external {
        StandardOrder memory order = _order(AMOUNT, PURCHASABLE);
        _open(order);
        _fund(token, purchaser, AMOUNT);
        uint256 snapshot = vm.snapshotState();

        vm.warp(expires);
        vm.prank(purchaser);
        vm.expectRevert(InputSettlerBase.TimestampPassed.selector);
        settler.purchaseOrder(order, newOwnerId, 0);

        vm.warp(uint256(expires) + 1);
        vm.prank(purchaser);
        vm.expectRevert(InputSettlerBase.TimestampPassed.selector);
        settler.purchaseOrder(order, newOwnerId, 0);

        vm.revertToState(snapshot);
        vm.warp(uint256(expires) - 1);
        vm.prank(purchaser);
        settler.purchaseOrder(order, newOwnerId, 0);
        assertEq(token.balanceOf(recipient), _paid(AMOUNT, FEE));
    }

    function test_purchase_revert_twice() external {
        StandardOrder memory order = _order(AMOUNT, PURCHASABLE);
        _open(order);
        _fund(token, purchaser, 2 * AMOUNT);

        vm.prank(purchaser);
        settler.purchaseOrder(order, newOwnerId, 0);
        vm.prank(purchaser);
        vm.expectRevert(UnsignedPurchase.AlreadyPurchased.selector);
        settler.purchaseOrder(order, purchaser.toIdentifier(), 0);

        assertEq(settler.purchasers(settler.orderIdentifier(order)), newOwnerId);
        assertEq(token.balanceOf(recipient), _paid(AMOUNT, FEE));
    }

    function test_purchase_revert_min_fee() external {
        StandardOrder memory order = _order(AMOUNT, PURCHASABLE);
        _open(order);
        _fund(token, purchaser, AMOUNT);

        vm.prank(purchaser);
        vm.expectRevert(abi.encodeWithSelector(UnsignedPurchase.PurchaseFeeBelowMinimum.selector, FEE, FEE + 1));
        settler.purchaseOrder(order, newOwnerId, FEE + 1);
    }

    function test_purchase_revert_invalid_purchaser(
        uint96 dirt
    ) external {
        vm.assume(dirt != 0);
        StandardOrder memory order = _order(AMOUNT, PURCHASABLE);
        _open(order);
        _fund(token, purchaser, AMOUNT);

        vm.startPrank(purchaser);
        vm.expectRevert(UnsignedPurchase.InvalidPurchaser.selector);
        settler.purchaseOrder(order, bytes32(0), 0);
        // The leftmost 12 bytes are a lock tag only for The Compact.
        vm.expectRevert(UnsignedPurchase.InvalidPurchaser.selector);
        settler.purchaseOrder(order, bytes32(uint256(dirt) << 160 | uint160(newOwner)), 0);
        vm.expectRevert(UnsignedPurchase.InvalidPurchaser.selector);
        settler.purchaseOrder(order, bytes32(uint256(dirt) << 160), 0);
        vm.stopPrank();

        assertEq(token.balanceOf(purchaser), AMOUNT);
    }

    function test_purchase_revert_wrong_chain() external {
        StandardOrder memory order = _order(AMOUNT, PURCHASABLE);
        _open(order);
        _fund(token, purchaser, AMOUNT);

        uint256 originChainId = order.originChainId;
        vm.chainId(originChainId + 1);
        vm.prank(purchaser);
        vm.expectRevert(abi.encodeWithSelector(InputSettlerBase.WrongChain.selector, originChainId, originChainId + 1));
        settler.purchaseOrder(order, newOwnerId, 0);
    }

    /// @dev The purchaser carries the risk that the order is never proven.
    function test_purchase_never_proven() external {
        StandardOrder memory order = _order(address(token), AMOUNT, PURCHASABLE, address(this));
        _open(order);
        uint256 paid = _paid(AMOUNT, FEE);
        _fund(token, purchaser, paid);
        vm.prank(purchaser);
        settler.purchaseOrder(order, newOwnerId, 0);

        vm.warp(uint256(expires) + 1);
        vm.expectRevert(InvalidProofSeries.selector);
        settler.finalise(order, _solveParams(), newOwnerId);

        vm.prank(solver);
        settler.refund(order);

        assertEq(token.balanceOf(solver), AMOUNT);
        assertEq(token.balanceOf(recipient), paid);
        assertEq(token.balanceOf(purchaser), 0);
        assertEq(token.balanceOf(newOwner), 0);
        assertEq(token.balanceOf(address(settler)), 0);
    }

    /// @dev A purchase is priced with the fee in force: a scheduled fee is not, an applied one is.
    function test_purchase_after_fee_change() external {
        StandardOrder memory order = _order(AMOUNT, PURCHASABLE);
        _open(order);
        _fund(token, purchaser, 2 * AMOUNT);

        vm.prank(admin);
        settler.setPurchaseFee(MAX_FEE);
        vm.prank(purchaser);
        settler.purchaseOrder(order, newOwnerId, FEE);
        assertEq(token.balanceOf(recipient), _paid(AMOUNT, FEE));

        skip(7 days);
        settler.applyPurchaseFee();
        fillDeadline = uint32(vm.getBlockTimestamp()) + 1 hours;
        expires = fillDeadline + MIN_PROOF_WINDOW;
        order = _order(AMOUNT, PURCHASABLE);
        _open(order);

        vm.prank(purchaser);
        vm.expectRevert(abi.encodeWithSelector(UnsignedPurchase.PurchaseFeeBelowMinimum.selector, MAX_FEE, MAX_FEE + 1));
        settler.purchaseOrder(order, newOwnerId, MAX_FEE + 1);
        vm.prank(purchaser);
        settler.purchaseOrder(order, newOwnerId, MAX_FEE);
        assertEq(token.balanceOf(recipient), _paid(AMOUNT, FEE) + 0.95e18);
    }

    /// forge-config: default.fuzz.runs = 1000
    function test_purchase_then_finalise_conserves(
        uint128 amount,
        uint64 fee,
        uint128 restingAmount
    ) external {
        fee = uint64(bound(fee, 0, MAX_FEE));
        settler = new HooklessInputSettlerEscrow(MIN_PROOF_WINDOW, admin, fee);

        // The input of another order rests in the escrow throughout.
        StandardOrder memory resting = _order(restingAmount, PURCHASABLE);
        resting.nonce = 1;
        _open(resting);

        StandardOrder memory order = _order(amount, PURCHASABLE);
        _open(order);
        uint256 paid = _paid(amount, fee);
        _fund(token, purchaser, paid);
        uint256 supply = token.totalSupply();
        // Everything that was put in: both inputs and the payment for the purchase.
        uint256 total = uint256(restingAmount) + amount + paid;

        vm.prank(purchaser);
        settler.purchaseOrder(order, newOwnerId, fee);
        settler.finalise(order, _solveParams(), newOwnerId);

        assertEq(
            token.balanceOf(address(settler)) + token.balanceOf(recipient) + token.balanceOf(newOwner)
                + token.balanceOf(solver) + token.balanceOf(purchaser),
            total
        );
        assertEq(token.balanceOf(address(settler)), restingAmount);
        assertEq(token.balanceOf(recipient), paid);
        assertEq(token.balanceOf(newOwner), amount);
        assertEq(token.balanceOf(solver), 0);
        assertEq(token.balanceOf(purchaser), 0);
        // The fee is the only thing that changes hands beyond the input, and it is at most 5%.
        assertLe(uint256(amount) - paid, uint256(amount) / 20);
        assertEq(token.totalSupply(), supply);
    }

    /// forge-config: default.fuzz.runs = 1000
    function test_purchase_then_refund_conserves(
        uint128 amount,
        uint64 fee
    ) external {
        fee = uint64(bound(fee, 0, MAX_FEE));
        settler = new HooklessInputSettlerEscrow(MIN_PROOF_WINDOW, admin, fee);

        StandardOrder memory order = _order(amount, PURCHASABLE);
        _open(order);
        uint256 paid = _paid(amount, fee);
        _fund(token, purchaser, paid);

        vm.prank(purchaser);
        settler.purchaseOrder(order, newOwnerId, fee);
        vm.warp(uint256(expires) + 1);
        settler.refund(order);

        assertEq(token.balanceOf(address(settler)), 0);
        assertEq(token.balanceOf(recipient), paid);
        assertEq(token.balanceOf(solver), amount);
        assertEq(token.balanceOf(newOwner), 0);
        assertEq(token.balanceOf(purchaser), 0);
    }

    // --- Reentrancy --- //

    function _hookOrder(
        uint8 flags
    ) internal returns (HooklessHookERC20 hookToken, StandardOrder memory order) {
        hookToken = new HooklessHookERC20();
        order = _order(address(hookToken), AMOUNT, flags, alwaysYesOracle);
        // The input of another order rests in the escrow: a second payout would not fail for lack of funds.
        StandardOrder memory resting = _order(address(hookToken), AMOUNT, flags, alwaysYesOracle);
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
        StandardOrder memory other = _order(address(hookToken), AMOUNT / 2, PURCHASABLE, alwaysYesOracle);
        other.nonce = 2;
        // The token can pay for whatever it calls.
        _fund(hookToken, address(hookToken), 2 * AMOUNT);
        bytes[6] memory nested = [
            abi.encodeCall(settler.open, (other)),
            abi.encodeCall(settler.openFor, (other, address(hookToken), hex"")),
            abi.encodeCall(settler.purchaseOrder, (order, address(hookToken).toIdentifier(), 0)),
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
        (HooklessHookERC20 hookToken, StandardOrder memory order) = _hookOrder(PURCHASABLE);
        _fund(hookToken, solver, AMOUNT);

        _assertNotReentered(hookToken, order, solver, abi.encodeCall(settler.open, (order)), beforeTransfer);

        _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Deposited);
        assertEq(settler.purchasers(settler.orderIdentifier(order)), bytes32(0));
        assertEq(hookToken.balanceOf(address(settler)), 2 * AMOUNT);
        assertEq(hookToken.balanceOf(recipient), 0);
    }

    /// forge-config: default.fuzz.runs = 32
    function test_reentrancy_during_open_for(
        bool beforeTransfer,
        bool withPermit2
    ) external {
        (HooklessHookERC20 hookToken, StandardOrder memory order) = _hookOrder(PURCHASABLE);
        _fund(hookToken, solver, AMOUNT);
        vm.prank(solver);
        hookToken.approve(permit2, type(uint256).max);
        bytes memory signature = withPermit2 ? _permit2Signature(address(settler), order) : bytes(hex"");

        _assertNotReentered(
            hookToken, order, solver, abi.encodeCall(settler.openFor, (order, solver, signature)), beforeTransfer
        );

        _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Deposited);
        assertEq(settler.purchasers(settler.orderIdentifier(order)), bytes32(0));
        assertEq(hookToken.balanceOf(address(settler)), 2 * AMOUNT);
        assertEq(hookToken.balanceOf(recipient), 0);
    }

    /// @dev A collection nested in another would be counted for both orders. A token that calls out from a transfer
    /// that moves less than it was asked to could otherwise open two orders with the input of one.
    /// forge-config: default.fuzz.runs = 32
    function test_reentrancy_nested_collection_does_not_cover_a_short_one(
        bool beforeTransfer
    ) external {
        (HooklessHookERC20 hookToken, StandardOrder memory order) = _hookOrder(0);
        _fund(hookToken, solver, AMOUNT);
        StandardOrder memory nested = _order(address(hookToken), AMOUNT / 4, 0, alwaysYesOracle);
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
    function test_reentrancy_during_purchase(
        bool beforeTransfer
    ) external {
        (HooklessHookERC20 hookToken, StandardOrder memory order) = _hookOrder(PURCHASABLE);
        _open(order);
        uint256 paid = _paid(AMOUNT, FEE);
        _fund(hookToken, purchaser, paid);

        _assertNotReentered(
            hookToken, order, purchaser, abi.encodeCall(settler.purchaseOrder, (order, newOwnerId, 0)), beforeTransfer
        );

        _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Deposited);
        assertEq(settler.purchasers(settler.orderIdentifier(order)), newOwnerId);
        assertEq(hookToken.balanceOf(recipient), paid);
        assertEq(hookToken.balanceOf(purchaser), 0);
        assertEq(hookToken.balanceOf(address(settler)), 2 * AMOUNT);
    }

    /// forge-config: default.fuzz.runs = 32
    function test_reentrancy_during_finalise(
        bool beforeTransfer
    ) external {
        (HooklessHookERC20 hookToken, StandardOrder memory order) = _hookOrder(PURCHASABLE);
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
        (HooklessHookERC20 hookToken, StandardOrder memory order) = _hookOrder(PURCHASABLE);
        _open(order);
        vm.warp(uint256(expires) + 1);

        _assertNotReentered(hookToken, order, anyone, abi.encodeCall(settler.refund, (order)), beforeTransfer);

        _assertStatus(order, IHooklessInputSettlerEscrow.OrderStatus.Refunded);
        assertEq(hookToken.balanceOf(solver), AMOUNT);
        assertEq(hookToken.balanceOf(recipient), 0);
        assertEq(hookToken.balanceOf(address(settler)), AMOUNT);
    }

    // --- Authority --- //

    /// @dev Every external function of the settler.
    function _selectors() internal view returns (bytes4[] memory selectors) {
        selectors = new bytes4[](26);
        selectors[0] = settler.DOMAIN_SEPARATOR.selector;
        selectors[1] = settler.MAX_PURCHASE_FEE.selector;
        selectors[2] = settler.MIN_PROOF_WINDOW.selector;
        selectors[3] = settler.PURCHASE_FEE_CHANGE_DELAY.selector;
        selectors[4] = settler.applyPurchaseFee.selector;
        selectors[5] = settler.cancelOwnershipHandover.selector;
        selectors[6] = settler.completeOwnershipHandover.selector;
        selectors[7] = settler.eip712Domain.selector;
        selectors[8] = IFinalise.finalise.selector;
        selectors[25] = IInputSettlerEscrow.finalise.selector;
        selectors[9] = settler.nextPurchaseFee.selector;
        selectors[10] = settler.nextPurchaseFeeTime.selector;
        selectors[11] = settler.open.selector;
        selectors[12] = settler.openFor.selector;
        selectors[13] = settler.orderIdentifier.selector;
        selectors[14] = settler.orderStatus.selector;
        selectors[15] = settler.owner.selector;
        selectors[16] = settler.ownershipHandoverExpiresAt.selector;
        selectors[17] = settler.purchaseFee.selector;
        selectors[18] = settler.purchaseOrder.selector;
        selectors[19] = settler.purchasers.selector;
        selectors[20] = settler.refund.selector;
        selectors[21] = settler.renounceOwnership.selector;
        selectors[22] = settler.requestOwnershipHandover.selector;
        selectors[23] = settler.setPurchaseFee.selector;
        selectors[24] = settler.transferOwnership.selector;
    }

    /// @dev Selectors the runtime code dispatches on: every `PUSH4 selector` that is compared for equality.
    function _dispatchedSelectors() internal view returns (bytes4[] memory selectors, uint256 count) {
        bytes memory code = address(settler).code;
        selectors = new bytes4[](64);
        for (uint256 i; i + 6 < code.length;) {
            uint8 op = uint8(code[i]);
            // PUSH4 selector (DUP2)? EQ
            if (op == 0x63 && (code[i + 5] == 0x14 || (code[i + 5] == 0x81 && code[i + 6] == 0x14))) {
                selectors[count++] = bytes4(code[i + 1]) | bytes4(code[i + 2]) >> 8 | bytes4(code[i + 3]) >> 16
                    | bytes4(code[i + 4]) >> 24;
            }
            // Skip the immediate of a PUSH1..PUSH32.
            i += op >= 0x60 && op <= 0x7f ? op - 0x5e : 1;
        }
    }

    /// @dev `_selectors` is the whole external interface: it matches what the deployed code dispatches on.
    function test_selectors_are_complete() external view {
        bytes4[] memory expected = _selectors();
        (bytes4[] memory dispatched, uint256 count) = _dispatchedSelectors();
        assertEq(count, expected.length);
        for (uint256 i; i < count; ++i) {
            bool found;
            for (uint256 j; j < expected.length; ++j) {
                if (dispatched[i] == expected[j]) found = true;
            }
            assertTrue(found);
        }
    }

    /// @dev The owner schedules the purchase fee and manages its own role. Nothing else is restricted to it.
    function test_owner_only_guards_the_purchase_fee_and_ownership() external {
        bytes4[] memory selectors = _selectors();
        uint256 gated;
        for (uint256 i; i < selectors.length; ++i) {
            bytes4 selector = selectors[i];
            vm.prank(anyone);
            (bool success, bytes memory returnData) = address(settler).call(abi.encodePacked(selector, new bytes(512)));
            bool ownerGated =
                !success && keccak256(returnData) == keccak256(abi.encodePacked(Ownable.Unauthorized.selector));
            assertEq(
                ownerGated,
                selector == settler.setPurchaseFee.selector || selector == settler.transferOwnership.selector
                    || selector == settler.renounceOwnership.selector
                    || selector == settler.completeOwnershipHandover.selector
            );
            if (ownerGated) ++gated;
        }
        assertEq(gated, 4);
    }

    /// @dev The owner is like anyone else to an order.
    function test_owner_has_no_power_over_orders() external {
        StandardOrder memory order = _order(address(token), AMOUNT, 0, address(this));
        _open(order);
        bytes32 adminId = admin.toIdentifier();

        vm.startPrank(admin);
        vm.expectRevert(
            abi.encodeWithSelector(HooklessInputSettlerEscrow.DestinationNotOrderOwner.selector, recipientId, adminId)
        );
        settler.finalise(order, _solveParams(), adminId);
        vm.expectRevert(InvalidProofSeries.selector);
        settler.finalise(order, _solveParams(), recipientId);
        vm.expectRevert(InputSettlerBase.TimestampNotPassed.selector);
        settler.refund(order);
        vm.expectRevert(UnsignedPurchase.NotPurchasable.selector);
        settler.purchaseOrder(order, adminId, 0);
        vm.stopPrank();

        assertEq(token.balanceOf(address(settler)), AMOUNT);
    }

    /// @dev No order function takes native value.
    function test_order_functions_are_not_payable() external {
        StandardOrder memory order = _order(AMOUNT, PURCHASABLE);
        _fund(token, solver, AMOUNT);
        vm.deal(solver, 5);

        bytes[5] memory calls = [
            abi.encodeCall(settler.open, (order)),
            abi.encodeCall(settler.openFor, (order, solver, hex"")),
            abi.encodeCall(settler.purchaseOrder, (order, newOwnerId, 0)),
            abi.encodeCall(IFinalise.finalise, (order, _solveParams(), recipientId)),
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
}
