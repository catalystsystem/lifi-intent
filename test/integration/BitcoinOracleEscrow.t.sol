// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import { Test, Vm } from "forge-std/Test.sol";

import { InputSettlerBase } from "src/input/InputSettlerBase.sol";
import { InputSettlerPurchase } from "src/input/InputSettlerPurchase.sol";
import { InputSettlerEscrow } from "src/input/escrow/InputSettlerEscrow.sol";
import { OrderPurchase, OrderPurchaseType } from "src/input/types/OrderPurchaseType.sol";
import { StandardOrder } from "src/input/types/StandardOrderType.sol";
import { BitcoinOracle } from "src/integrations/oracles/bitcoin/BitcoinOracle.sol";
import { BtcTxProof } from "src/integrations/oracles/bitcoin/external/library/BtcProof.sol";
import { PolymerOracle } from "src/integrations/oracles/polymer/PolymerOracle.sol";
import { MandateOutput } from "src/libs/MandateOutputEncodingLib.sol";
import { OutputVerificationLib } from "src/libs/OutputVerificationLib.sol";
import { BaseInputOracle } from "src/oracles/BaseInputOracle.sol";
import { OutputSettlerBase } from "src/output/OutputSettlerBase.sol";

import { MockBtcLightClient } from "../mocks/MockBtcLightClient.sol";
import { MockCrossL2ProverV2 } from "../mocks/MockCrossL2ProverV2.sol";
import { MockERC20 } from "../mocks/MockERC20.sol";
import "../oracle/bitcoin/blocksinfo.t.sol";

interface EIP712 {
    function DOMAIN_SEPARATOR() external view returns (bytes32);
}

/**
 * @notice Orders with a Bitcoin output through InputSettlerEscrow: how each of the 3 ways an output ends settles the
 * order, with the Bitcoin oracle read directly as the input oracle and through PolymerOracle from its events.
 */
contract BitcoinOracleEscrowTest is Test {
    bytes30 constant BITCOIN_AS_TOKEN = 0x000000000000000000000000BC0000000000000000000000000000000000;

    uint256 constant CLAIM_HEIGHT = 900_000;
    uint8 constant WINDOW = 6;
    uint256 constant WINDOW_END = CLAIM_HEIGHT + WINDOW;
    uint64 constant MULTIPLIER = 1e10;
    uint256 constant BOND = SATS_AMOUNT * MULTIPLIER;
    uint256 constant INPUT = 1e18;

    uint32 constant OPEN_TIME = 1_800_000_000;
    uint32 constant FILL_DEADLINE = OPEN_TIME + 10 minutes;
    uint32 constant EXPIRES = FILL_DEADLINE + 48 hours;

    MockERC20 token;
    MockERC20 collateral;
    MockBtcLightClient lightClient;
    BitcoinOracle bitcoinOracle;
    InputSettlerEscrow escrow;
    MockCrossL2ProverV2 prover;
    PolymerOracle polymerOracle;

    address swapper = makeAddr("swapper");
    address solver;
    uint256 solverKey;
    address purchaser = makeAddr("purchaser");
    address anyone = makeAddr("anyone");

    function setUp() public {
        (solver, solverKey) = makeAddrAndKey("solver");

        token = new MockERC20("Mock ERC20", "MOCK", 18);
        collateral = new MockERC20("Collateral", "COL", 18);
        lightClient = new MockBtcLightClient();
        bitcoinOracle = new BitcoinOracle(address(lightClient), address(collateral));
        escrow = new InputSettlerEscrow();
        prover = new MockCrossL2ProverV2("mock-proof", makeAddr("sequencer"), keccak256("peptide"));
        polymerOracle = new PolymerOracle(address(prover));

        vm.warp(OPEN_TIME);
        lightClient.setTip(CLAIM_HEIGHT);

        token.mint(swapper, INPUT);
        vm.prank(swapper);
        token.approve(address(escrow), INPUT);

        collateral.mint(solver, BOND);
        vm.prank(solver);
        collateral.approve(address(bitcoinOracle), BOND);
    }

    // --- Helpers --- //

    function _id(
        address account
    ) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(account)));
    }

    /// @notice An order whose output is paid by TX_ID of block 858615, with a bond that is forfeited to the swapper.
    /// @param inputOracle The Bitcoin oracle itself, or the Polymer oracle that reads its events.
    function _order(
        address inputOracle
    ) internal view returns (StandardOrder memory order) {
        MandateOutput[] memory outputs = new MandateOutput[](1);
        outputs[0] = MandateOutput({
            oracle: _id(inputOracle),
            settler: _id(address(bitcoinOracle)),
            chainId: block.chainid,
            token: bytes32(bytes.concat(BITCOIN_AS_TOKEN, bytes1(0x01), UTXO_TYPE)),
            amount: SATS_AMOUNT,
            recipient: bytes32(PHASH),
            callbackData: hex"",
            context: abi.encodePacked(bytes1(0xB0), WINDOW, _id(swapper), MULTIPLIER)
        });
        uint256[2][] memory inputs = new uint256[2][](1);
        inputs[0] = [uint256(uint160(address(token))), INPUT];

        order = StandardOrder({
            user: swapper,
            nonce: 0,
            originChainId: block.chainid,
            expires: EXPIRES,
            fillDeadline: FILL_DEADLINE,
            inputOracle: inputOracle,
            inputs: inputs,
            outputs: outputs
        });
    }

    function _open(
        StandardOrder memory order
    ) internal returns (bytes32 orderId) {
        vm.prank(swapper);
        escrow.open(order);
        assertEq(token.balanceOf(address(escrow)), INPUT);
        return escrow.orderIdentifier(order);
    }

    function _claim(
        StandardOrder memory order
    ) internal {
        bytes32 orderId = escrow.orderIdentifier(order);
        vm.prank(solver);
        bitcoinOracle.claim(_id(solver), orderId, order.outputs[0], order.fillDeadline);
    }

    /// @notice The payment is mined in the block after the claim and proven.
    function _payAndProve(
        StandardOrder memory order
    ) internal {
        lightClient.setTip(CLAIM_HEIGHT + 1);
        lightClient.setBlockHash(CLAIM_HEIGHT + 1, BLOCK_HASH);
        bytes32 orderId = escrow.orderIdentifier(order);
        vm.prank(anyone);
        bitcoinOracle.verify(
            orderId,
            order.outputs[0],
            CLAIM_HEIGHT + 1,
            BtcTxProof({
                blockHeader: BLOCK_HEADER, txId: TX_ID, txIndex: TX_INDEX, txMerkleProof: TX_MERKLE_PROOF, rawTx: RAW_TX
            }),
            TX_OUTPUT_INDEX
        );
    }

    function _solveParams(
        uint32 timestamp
    ) internal view returns (InputSettlerBase.SolveParams[] memory solveParams) {
        solveParams = new InputSettlerBase.SolveParams[](1);
        solveParams[0] = InputSettlerBase.SolveParams({ solver: _id(solver), timestamp: timestamp });
    }

    function _finalise(
        StandardOrder memory order,
        uint32 timestamp
    ) internal {
        vm.prank(solver);
        escrow.finalise(order, _solveParams(timestamp), _id(solver), hex"");
    }

    /// @notice Gives the Polymer oracle the last event of `signature` that the Bitcoin oracle emitted.
    function _relay(
        Vm.Log[] memory logs,
        bytes32 signature
    ) internal {
        for (uint256 i = logs.length; i > 0; --i) {
            Vm.Log memory log = logs[i - 1];
            if (log.emitter != address(bitcoinOracle) || log.topics[0] != signature) continue;
            bytes memory proof = prover.generateAndEmitProof(uint32(block.chainid), log.emitter, log.topics, log.data);
            polymerOracle.receiveMessage(proof);
            return;
        }
        revert("event not emitted");
    }

    // --- Filled --- //

    /// @notice The solver claims, pays and is paid. The payment is mined and proven after the fill deadline: the fill
    /// has the time of the claim.
    function test_claim_pay_finalise() external {
        StandardOrder memory order = _order(address(bitcoinOracle));
        _open(order);

        vm.warp(OPEN_TIME + 5 minutes);
        _claim(order);
        vm.warp(FILL_DEADLINE + 1 hours);
        _payAndProve(order);

        // No other time finalises.
        vm.expectRevert(BaseInputOracle.NotProven.selector);
        _finalise(order, FILL_DEADLINE);

        _finalise(order, OPEN_TIME + 5 minutes);
        assertEq(token.balanceOf(solver), INPUT);

        // The bond is returned.
        vm.prank(solver);
        bitcoinOracle.withdraw();
        assertEq(collateral.balanceOf(solver), BOND);

        // No non-fill can be attested for the deadline of the order.
        bytes32 orderId = escrow.orderIdentifier(order);
        vm.expectRevert(BitcoinOracle.AlreadyFilled.selector);
        bitcoinOracle.attestNotFilled(orderId, order.outputs[0], FILL_DEADLINE);
    }

    /// @notice A claim after the deadline of the order, made by naming a later one, can be paid and proven. The
    /// escrow does not accept its fill, and the order is refunded on the non-fill.
    function test_revert_finalise_claimed_after_the_deadline() external {
        StandardOrder memory order = _order(address(bitcoinOracle));
        bytes32 orderId = _open(order);

        uint32 claimTime = FILL_DEADLINE + 1;
        vm.warp(claimTime);
        vm.prank(solver);
        vm.expectRevert(BitcoinOracle.FillDeadline.selector);
        bitcoinOracle.claim(_id(solver), orderId, order.outputs[0], FILL_DEADLINE);

        vm.prank(solver);
        bitcoinOracle.claim(_id(solver), orderId, order.outputs[0], type(uint32).max);
        _payAndProve(order);

        vm.expectRevert(abi.encodeWithSelector(InputSettlerBase.FilledTooLate.selector, FILL_DEADLINE, claimTime));
        _finalise(order, claimTime);

        bitcoinOracle.attestNotFilled(orderId, order.outputs[0], FILL_DEADLINE);
        escrow.refundOnNonFill(order, 0);
        assertEq(token.balanceOf(swapper), INPUT);
        assertEq(token.balanceOf(solver), 0);
    }

    // --- Not claimed --- //

    function test_no_claim_refund() external {
        StandardOrder memory order = _order(address(bitcoinOracle));
        bytes32 orderId = _open(order);

        vm.warp(FILL_DEADLINE + 1);
        vm.expectRevert(BaseInputOracle.NotProven.selector);
        escrow.refundOnNonFill(order, 0);

        vm.prank(anyone);
        bitcoinOracle.attestNotFilled(orderId, order.outputs[0], FILL_DEADLINE);
        vm.prank(anyone);
        escrow.refundOnNonFill(order, 0);

        assertLt(block.timestamp, EXPIRES);
        assertEq(token.balanceOf(swapper), INPUT);
    }

    // --- Claimed and not proven --- //

    function test_claim_timeout_refund() external {
        StandardOrder memory order = _order(address(bitcoinOracle));
        bytes32 orderId = _open(order);
        _claim(order);

        vm.warp(FILL_DEADLINE + 1);
        lightClient.setTip(WINDOW_END + 7);
        vm.expectRevert(BitcoinOracle.TooEarly.selector);
        bitcoinOracle.attestNotFilled(orderId, order.outputs[0], FILL_DEADLINE);
        vm.expectRevert(BaseInputOracle.NotProven.selector);
        escrow.refundOnNonFill(order, 0);

        lightClient.setTip(WINDOW_END + 8);
        vm.prank(anyone);
        bitcoinOracle.attestNotFilled(orderId, order.outputs[0], FILL_DEADLINE);
        vm.prank(anyone);
        escrow.refundOnNonFill(order, 0);

        assertLt(block.timestamp, EXPIRES);
        assertEq(token.balanceOf(swapper), INPUT);

        // The swapper also receives the bond.
        vm.prank(swapper);
        bitcoinOracle.withdraw();
        assertEq(collateral.balanceOf(swapper), BOND);
        assertEq(collateral.balanceOf(solver), 0);
    }

    // --- Non-fills the escrow does not accept --- //

    /// @notice A non-fill for another deadline than the order has gives no refund.
    function test_revert_refund_on_non_fill_for_another_deadline() external {
        StandardOrder memory order = _order(address(bitcoinOracle));
        bytes32 orderId = _open(order);

        vm.warp(OPEN_TIME + 5 minutes);
        _claim(order);
        _payAndProve(order);

        // The output was claimed after this deadline, so its non-fill is attested.
        bitcoinOracle.attestNotFilled(orderId, order.outputs[0], OPEN_TIME + 1 minutes);

        vm.warp(FILL_DEADLINE + 1);
        vm.expectRevert(BaseInputOracle.NotProven.selector);
        escrow.refundOnNonFill(order, 0);

        _finalise(order, OPEN_TIME + 5 minutes);
        assertEq(token.balanceOf(solver), INPUT);
    }

    /**
     * @notice The non-fill payload leaves out the oracle of the output. A copy of the filled output of an order that
     * names another oracle has no claim, and its non-fill has the payload the escrow builds for the order. The
     * escrow asks for it in the name of the oracle of the order, where it is not attested.
     */
    function test_revert_refund_on_non_fill_of_a_copy_with_another_oracle() external {
        StandardOrder memory order = _order(address(bitcoinOracle));
        bytes32 orderId = _open(order);
        _claim(order);
        _payAndProve(order);
        vm.warp(FILL_DEADLINE + 1);

        MandateOutput memory copy = _order(address(bitcoinOracle)).outputs[0];
        copy.oracle = _id(anyone);
        vm.prank(anyone);
        bitcoinOracle.attestNotFilled(orderId, copy, FILL_DEADLINE);

        vm.expectRevert(BaseInputOracle.NotProven.selector);
        escrow.refundOnNonFill(order, 0);

        _finalise(order, OPEN_TIME);
        assertEq(token.balanceOf(solver), INPUT);
    }

    // --- Through the events, with PolymerOracle --- //

    function test_polymer_claim_pay_finalise() external {
        StandardOrder memory order = _order(address(polymerOracle));
        _open(order);
        _claim(order);

        vm.recordLogs();
        _payAndProve(order);

        vm.expectRevert(BaseInputOracle.NotProven.selector);
        _finalise(order, OPEN_TIME);

        _relay(vm.getRecordedLogs(), OutputSettlerBase.OutputFilled.selector);
        _finalise(order, OPEN_TIME);
        assertEq(token.balanceOf(solver), INPUT);
    }

    function test_polymer_no_claim_refund() external {
        StandardOrder memory order = _order(address(polymerOracle));
        bytes32 orderId = _open(order);
        vm.warp(FILL_DEADLINE + 1);

        vm.recordLogs();
        bitcoinOracle.attestNotFilled(orderId, order.outputs[0], FILL_DEADLINE);

        vm.expectRevert(BaseInputOracle.NotProven.selector);
        escrow.refundOnNonFill(order, 0);

        _relay(vm.getRecordedLogs(), OutputSettlerBase.OutputNotFilled.selector);
        escrow.refundOnNonFill(order, 0);
        assertEq(token.balanceOf(swapper), INPUT);
    }

    function test_polymer_claim_timeout_refund() external {
        StandardOrder memory order = _order(address(polymerOracle));
        bytes32 orderId = _open(order);
        _claim(order);
        vm.warp(FILL_DEADLINE + 1);
        lightClient.setTip(WINDOW_END + 8);

        vm.recordLogs();
        bitcoinOracle.attestNotFilled(orderId, order.outputs[0], FILL_DEADLINE);
        _relay(vm.getRecordedLogs(), OutputSettlerBase.OutputNotFilled.selector);

        escrow.refundOnNonFill(order, 0);
        assertEq(token.balanceOf(swapper), INPUT);
    }

    /// @notice The event of the non-fill of a copy that names another oracle is not accepted by the Polymer oracle
    /// of the order.
    function test_revert_polymer_non_fill_of_a_copy_with_another_oracle() external {
        StandardOrder memory order = _order(address(polymerOracle));
        bytes32 orderId = _open(order);
        _claim(order);
        _payAndProve(order);
        vm.warp(FILL_DEADLINE + 1);

        MandateOutput memory copy = _order(address(polymerOracle)).outputs[0];
        copy.oracle = _id(anyone);

        vm.recordLogs();
        bitcoinOracle.attestNotFilled(orderId, copy, FILL_DEADLINE);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        Vm.Log memory log = logs[logs.length - 1];
        assertEq(log.topics[0], OutputSettlerBase.OutputNotFilled.selector);

        bytes memory proof = prover.generateAndEmitProof(uint32(block.chainid), log.emitter, log.topics, log.data);
        vm.expectRevert(
            abi.encodeWithSelector(
                OutputVerificationLib.WrongOutputOracle.selector, _id(address(polymerOracle)), _id(anyone)
            )
        );
        polymerOracle.receiveMessage(proof);

        vm.expectRevert(BaseInputOracle.NotProven.selector);
        escrow.refundOnNonFill(order, 0);
    }

    // --- Order purchase --- //

    function _purchaseSignature(
        OrderPurchase memory orderPurchase
    ) internal view returns (bytes memory) {
        bytes32 digest = keccak256(
            abi.encodePacked(
                "\x19\x01", EIP712(address(escrow)).DOMAIN_SEPARATOR(), this.hashOrderPurchase(orderPurchase)
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(solverKey, digest);
        return bytes.concat(r, s, bytes1(v));
    }

    function hashOrderPurchase(
        OrderPurchase calldata orderPurchase
    ) external pure returns (bytes32) {
        return OrderPurchaseType.hashOrderPurchase(orderPurchase);
    }

    /**
     * @notice A purchase stands if the order was filled no earlier than timeToBuy before the purchase. The time of
     * the fill is the time of the claim, not of the payment or the proof: both are later here, and would let a
     * purchase stand that the claim does not.
     */
    function test_purchase_is_measured_from_the_claim() external {
        StandardOrder memory order = _order(address(bitcoinOracle));
        bytes32 orderId = _open(order);

        uint32 claimTime = OPEN_TIME + 1 minutes;
        uint32 purchaseTime = OPEN_TIME + 8 minutes;
        vm.warp(claimTime);
        _claim(order);
        vm.warp(OPEN_TIME + 6 minutes);
        _payAndProve(order);

        token.mint(purchaser, 2 * INPUT);
        vm.prank(purchaser);
        token.approve(address(escrow), 2 * INPUT);

        // timeToBuy reaches back to the claim: the purchaser owns the order.
        uint256 snapshot = vm.snapshotState();
        _purchase(orderId, order, purchaseTime, purchaseTime - claimTime);
        vm.expectRevert(InputSettlerPurchase.NotOrderOwner.selector);
        _finalise(order, claimTime);
        vm.prank(purchaser);
        escrow.finalise(order, _solveParams(claimTime), _id(purchaser), hex"");
        assertEq(token.balanceOf(purchaser), 2 * INPUT);
        vm.revertToState(snapshot);

        // timeToBuy reaches back to the proof and not to the claim: the solver still owns it.
        _purchase(orderId, order, purchaseTime, purchaseTime - claimTime - 1);
        vm.prank(purchaser);
        vm.expectRevert(InputSettlerPurchase.NotOrderOwner.selector);
        escrow.finalise(order, _solveParams(claimTime), _id(purchaser), hex"");
        _finalise(order, claimTime);
        assertEq(token.balanceOf(solver), 2 * INPUT);
    }

    function _purchase(
        bytes32 orderId,
        StandardOrder memory order,
        uint32 purchaseTime,
        uint32 timeToBuy
    ) internal {
        OrderPurchase memory orderPurchase = OrderPurchase({
            orderId: orderId, destination: solver, callData: hex"", discount: 0, timeToBuy: timeToBuy
        });
        bytes memory signature = _purchaseSignature(orderPurchase);

        vm.warp(purchaseTime);
        vm.prank(purchaser);
        escrow.purchaseOrder(orderPurchase, order, _id(solver), _id(purchaser), purchaseTime, signature);
        // The solver has been paid the price.
        assertEq(token.balanceOf(solver), INPUT);
    }
}
