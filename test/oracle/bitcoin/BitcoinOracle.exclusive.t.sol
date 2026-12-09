// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Test, Vm } from "forge-std/Test.sol";

import { BitcoinOracle } from "src/integrations/oracles/bitcoin/BitcoinOracle.sol";
import { BtcPrism } from "src/integrations/oracles/bitcoin/external/BtcPrism.sol";
import { BtcTxProof } from "src/integrations/oracles/bitcoin/external/library/BtcProof.sol";

import { MandateOutput } from "src/libs/MandateOutputEncodingLib.sol";
import { RefEncodingLib } from "test/util/RefEncodingLib.sol";

import { MockERC20 } from "../../mocks/MockERC20.sol";
import "./blocksinfo.t.sol";

/**
 * @notice Tests of the contexts of the Bitcoin oracle: which contexts are accepted and who a proven payment is
 * credited to for exclusive outputs (0xef and 0xe0).
 * @dev Every proof is of the payment of blocksinfo.t.sol, which is in a block timestamped BLOCK_TIME.
 */
contract BitcoinOracleExclusiveTest is Test {
    event OutputFilled(
        bytes32 indexed orderId, bytes32 solver, uint32 timestamp, MandateOutput output, uint256 finalAmount
    );
    event OutputClaimed(bytes32 indexed orderId, bytes32 outputId, bytes32 solver);

    uint32 constant DISPUTE_PERIOD = 131 minutes;

    MockERC20 token;
    BtcPrism btcPrism;
    BitcoinOracle bitcoinOracle;

    address disputedOrderFeeDestination = makeAddr("DISPUTED_ORDER_FEE_DESTINATION");
    uint256 multiplier = 1e10 * 100;

    function setUp() public {
        token = new MockERC20("Mock ERC20", "MOCK", 18);
        btcPrism = new BtcPrism(BLOCK_HEIGHT, BLOCK_HASH, BLOCK_TIME, BLOCK_BITS, PERIOD_START_TIME, false);
        bitcoinOracle =
            new BitcoinOracle(address(btcPrism), disputedOrderFeeDestination, address(token), uint64(multiplier));
        vm.warp(BLOCK_TIME);
    }

    // --- Helpers --- //

    function _fullyExclusive(
        bytes32 exclusiveFor
    ) internal pure returns (bytes memory) {
        return abi.encodePacked(bytes1(0xef), exclusiveFor);
    }

    function _exclusiveUntil(
        bytes32 exclusiveFor,
        uint32 startTime
    ) internal pure returns (bytes memory) {
        return abi.encodePacked(bytes1(0xe0), exclusiveFor, startTime);
    }

    function _output(
        bytes memory context
    ) internal view returns (MandateOutput memory) {
        return MandateOutput({
            oracle: bytes32(uint256(uint160(address(this)))),
            settler: bytes32(uint256(uint160(address(bitcoinOracle)))),
            token: bytes32(
                bytes.concat(hex"000000000000000000000000BC000000000000000000000000000000000000", UTXO_TYPE)
            ),
            recipient: bytes32(PHASH),
            amount: SATS_AMOUNT,
            chainId: block.chainid,
            callbackData: hex"",
            context: context
        });
    }

    function _proof() internal pure returns (BtcTxProof memory) {
        return BtcTxProof({
            blockHeader: BLOCK_HEADER, txId: TX_ID, txIndex: TX_INDEX, txMerkleProof: TX_MERKLE_PROOF, rawTx: RAW_TX
        });
    }

    function _verify(
        bytes32 orderId,
        MandateOutput memory output
    ) internal {
        bitcoinOracle.verify(orderId, output, BLOCK_HEIGHT, _proof(), TX_OUTPUT_INDEX);
    }

    function _attested(
        bytes32 solver,
        bytes32 orderId,
        uint32 timestamp,
        MandateOutput memory output
    ) internal view returns (bool) {
        bytes[] memory payloads = new bytes[](1);
        payloads[0] = RefEncodingLib.encodeFillDescriptionMemory(solver, orderId, timestamp, output);
        return bitcoinOracle.hasAttested(payloads);
    }

    function _claim(
        address claimant,
        bytes32 solver,
        bytes32 orderId,
        MandateOutput memory output
    ) internal returns (uint256 collateralAmount) {
        collateralAmount = output.amount * multiplier;
        token.mint(claimant, collateralAmount);
        vm.prank(claimant);
        token.approve(address(bitcoinOracle), collateralAmount);
        vm.prank(claimant);
        bitcoinOracle.claim(solver, orderId, output);
    }

    function _assertNoOutputClaimed() internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != OutputClaimed.selector, "unexpected OutputClaimed");
        }
    }

    // --- Fully exclusive (0xef) --- //

    /// forge-config: default.isolate = true
    function test_verify_fully_exclusive_gas() external {
        test_verify_fully_exclusive(keccak256("exclusiveFor"), keccak256("orderId"), makeAddr("caller"));
    }

    function test_verify_fully_exclusive(
        bytes32 exclusiveFor,
        bytes32 orderId,
        address caller
    ) public {
        vm.assume(exclusiveFor != bytes32(0));
        vm.assume(orderId != bytes32(0));

        MandateOutput memory output = _output(_fullyExclusive(exclusiveFor));

        vm.expectEmit();
        emit OutputFilled(orderId, exclusiveFor, uint32(BLOCK_TIME), output, output.amount);

        // Nobody has claimed and no collateral is posted. Anyone may submit the proof.
        vm.prank(caller);
        bitcoinOracle.verify(orderId, output, BLOCK_HEIGHT, _proof(), TX_OUTPUT_INDEX);
        vm.snapshotGasLastCall("oracle", "bitcoinVerifyExclusive");

        assertTrue(_attested(exclusiveFor, orderId, uint32(BLOCK_TIME), output));
        assertEq(token.balanceOf(address(bitcoinOracle)), 0);
    }

    function test_verify_fully_exclusive_does_not_credit_the_caller(
        bytes32 exclusiveFor,
        bytes32 orderId,
        address caller
    ) external {
        vm.assume(exclusiveFor != bytes32(0));
        vm.assume(orderId != bytes32(0));
        bytes32 callerIdentifier = bytes32(uint256(uint160(caller)));
        vm.assume(callerIdentifier != exclusiveFor);

        MandateOutput memory output = _output(_fullyExclusive(exclusiveFor));
        vm.prank(caller);
        bitcoinOracle.verify(orderId, output, BLOCK_HEIGHT, _proof(), TX_OUTPUT_INDEX);

        assertFalse(_attested(callerIdentifier, orderId, uint32(BLOCK_TIME), output));
    }

    function test_verify_fully_exclusive_twice(
        bytes32 exclusiveFor,
        bytes32 orderId
    ) external {
        vm.assume(exclusiveFor != bytes32(0));
        vm.assume(orderId != bytes32(0));

        MandateOutput memory output = _output(_fullyExclusive(exclusiveFor));
        _verify(orderId, output);
        _verify(orderId, output);

        assertTrue(_attested(exclusiveFor, orderId, uint32(BLOCK_TIME), output));
    }

    function test_verify_fully_exclusive_with_embedded_data(
        bytes32 exclusiveFor,
        bytes32 orderId
    ) external {
        vm.assume(exclusiveFor != bytes32(0));
        vm.assume(orderId != bytes32(0));

        MandateOutput memory output = _output(_fullyExclusive(exclusiveFor));
        output.token =
            bytes32(bytes.concat(hex"000000000000000000000000BC000000000000000000000000000000000000", EMBED_UTXO_TYPE));
        output.recipient = bytes32(EMBED_PHASH);
        output.amount = EMBED_SATS_AMOUNT;
        output.callbackData = EMBEDDED_DATA_RETURN;

        BtcTxProof memory inclusionProof = BtcTxProof({
            blockHeader: BLOCK_HEADER,
            txId: EMBED_TX_ID,
            txIndex: EMBED_TX_INDEX,
            txMerkleProof: EMBED_TX_MERKLE_PROOF,
            rawTx: EMBED_RAW_TX
        });
        bitcoinOracle.verify(orderId, output, BLOCK_HEIGHT, inclusionProof, EMBED_TX_OUTPUT_INDEX);

        assertTrue(_attested(exclusiveFor, orderId, uint32(BLOCK_TIME), output));
    }

    function test_revert_claim_fully_exclusive(
        bytes32 exclusiveFor,
        bytes32 solver,
        bytes32 orderId,
        uint32 time
    ) external {
        vm.assume(exclusiveFor != bytes32(0));
        vm.assume(solver != bytes32(0));
        vm.assume(orderId != bytes32(0));

        // The output never opens: it cannot be claimed at any time, not even by exclusiveFor.
        vm.warp(time);
        MandateOutput memory output = _output(_fullyExclusive(exclusiveFor));

        vm.expectRevert(abi.encodeWithSignature("ExclusiveTo(bytes32)", exclusiveFor));
        bitcoinOracle.claim(solver, orderId, output);

        vm.expectRevert(abi.encodeWithSignature("ExclusiveTo(bytes32)", exclusiveFor));
        bitcoinOracle.claim(exclusiveFor, orderId, output);
    }

    function test_revert_optimistically_verify_fully_exclusive(
        bytes32 exclusiveFor,
        bytes32 orderId,
        uint32 time
    ) external {
        vm.assume(exclusiveFor != bytes32(0));
        vm.warp(time);

        // Without a claim there is nothing to verify optimistically or to dispute.
        MandateOutput memory output = _output(_fullyExclusive(exclusiveFor));
        vm.expectRevert(abi.encodeWithSignature("NotClaimed()"));
        bitcoinOracle.optimisticallyVerify(orderId, output);
        vm.expectRevert(abi.encodeWithSignature("NotClaimed()"));
        bitcoinOracle.dispute(orderId, output);
    }

    function test_revert_verify_fully_exclusive_with_previous_block_header(
        bytes32 exclusiveFor,
        bytes32 orderId
    ) external {
        vm.assume(exclusiveFor != bytes32(0));
        vm.assume(orderId != bytes32(0));

        MandateOutput memory output = _output(_fullyExclusive(exclusiveFor));
        vm.expectRevert(abi.encodeWithSignature("ExclusiveTo(bytes32)", exclusiveFor));
        bitcoinOracle.verify(orderId, output, BLOCK_HEIGHT, _proof(), TX_OUTPUT_INDEX, PREV_BLOCK_HEADER);
    }

    function test_revert_fully_exclusive_for_nobody(
        bytes32 solver,
        bytes32 orderId
    ) external {
        vm.assume(solver != bytes32(0));
        vm.assume(orderId != bytes32(0));

        MandateOutput memory output = _output(_fullyExclusive(bytes32(0)));

        vm.expectRevert(abi.encodeWithSignature("ZeroValue()"));
        _verify(orderId, output);
        vm.expectRevert(abi.encodeWithSignature("ZeroValue()"));
        bitcoinOracle.claim(solver, orderId, output);
    }

    function test_revert_verify_fully_exclusive_order_id_0(
        bytes32 exclusiveFor
    ) external {
        vm.assume(exclusiveFor != bytes32(0));

        MandateOutput memory output = _output(_fullyExclusive(exclusiveFor));
        vm.expectRevert(abi.encodeWithSignature("ZeroValue()"));
        _verify(bytes32(0), output);
    }

    function test_revert_verify_fully_exclusive_wrong_chain(
        bytes32 exclusiveFor,
        bytes32 orderId,
        uint256 chainId
    ) external {
        vm.assume(exclusiveFor != bytes32(0));
        vm.assume(orderId != bytes32(0));
        vm.assume(chainId != block.chainid);

        // A claim checks the chain and the settler of an open output. Nothing is claimed here.
        MandateOutput memory output = _output(_fullyExclusive(exclusiveFor));
        output.chainId = chainId;
        vm.expectRevert(abi.encodeWithSignature("WrongChain(uint256,uint256)", chainId, block.chainid));
        _verify(orderId, output);
    }

    function test_revert_verify_fully_exclusive_wrong_settler(
        bytes32 exclusiveFor,
        bytes32 orderId,
        bytes32 settler
    ) external {
        vm.assume(exclusiveFor != bytes32(0));
        vm.assume(orderId != bytes32(0));
        bytes32 oracleIdentifier = bytes32(uint256(uint160(address(bitcoinOracle))));
        vm.assume(settler != oracleIdentifier);

        MandateOutput memory output = _output(_fullyExclusive(exclusiveFor));
        output.settler = settler;
        vm.expectRevert(abi.encodeWithSignature("WrongOutputSettler(bytes32,bytes32)", oracleIdentifier, settler));
        _verify(orderId, output);
    }

    function test_revert_verify_fully_exclusive_too_old(
        bytes32 exclusiveFor,
        bytes32 orderId,
        uint32 late
    ) external {
        vm.assume(exclusiveFor != bytes32(0));
        vm.assume(orderId != bytes32(0));

        MandateOutput memory output = _output(_fullyExclusive(exclusiveFor));

        // The last moment a proof is accepted.
        vm.warp(BLOCK_TIME + 1 days);
        uint256 snapshot = vm.snapshotState();
        _verify(orderId, output);
        vm.revertToState(snapshot);

        vm.warp(bound(late, BLOCK_TIME + 1 days + 1, type(uint32).max));
        vm.expectRevert(abi.encodeWithSignature("TooLate()"));
        _verify(orderId, output);
    }

    function test_revert_verify_fully_exclusive_bad_amount(
        bytes32 exclusiveFor,
        bytes32 orderId,
        uint256 amount
    ) external {
        vm.assume(exclusiveFor != bytes32(0));
        vm.assume(orderId != bytes32(0));
        vm.assume(amount != SATS_AMOUNT);

        MandateOutput memory output = _output(_fullyExclusive(exclusiveFor));
        output.amount = amount;
        vm.expectRevert(abi.encodeWithSignature("BadAmount()"));
        _verify(orderId, output);
    }

    // --- Exclusive until a start time (0xe0) --- //

    function test_verify_exclusive_before_start(
        bytes32 exclusiveFor,
        bytes32 orderId,
        uint32 startTime
    ) external {
        vm.assume(exclusiveFor != bytes32(0));
        vm.assume(orderId != bytes32(0));
        startTime = uint32(bound(startTime, BLOCK_TIME + 1, type(uint32).max));

        MandateOutput memory output = _output(_exclusiveUntil(exclusiveFor, startTime));

        vm.expectEmit();
        emit OutputFilled(orderId, exclusiveFor, uint32(BLOCK_TIME), output, output.amount);
        _verify(orderId, output);

        assertTrue(_attested(exclusiveFor, orderId, uint32(BLOCK_TIME), output));
        assertEq(token.balanceOf(address(bitcoinOracle)), 0);
    }

    function test_verify_exclusive_before_start_proven_after_start(
        bytes32 exclusiveFor,
        bytes32 orderId
    ) external {
        vm.assume(exclusiveFor != bytes32(0));
        vm.assume(orderId != bytes32(0));

        // Only the timestamp of the payment's block decides, not when the proof is submitted.
        uint32 startTime = uint32(BLOCK_TIME + 1);
        MandateOutput memory output = _output(_exclusiveUntil(exclusiveFor, startTime));

        vm.warp(BLOCK_TIME + 1 days);
        _verify(orderId, output);

        assertTrue(_attested(exclusiveFor, orderId, uint32(BLOCK_TIME), output));
    }

    function test_revert_verify_exclusive_at_start_without_claim(
        bytes32 exclusiveFor,
        bytes32 orderId,
        uint32 startTime
    ) external {
        vm.assume(exclusiveFor != bytes32(0));
        vm.assume(orderId != bytes32(0));
        // A fill timestamped exactly startTime is not exclusive anymore.
        startTime = uint32(bound(startTime, 0, BLOCK_TIME));

        MandateOutput memory output = _output(_exclusiveUntil(exclusiveFor, startTime));
        vm.expectRevert(abi.encodeWithSignature("NotClaimed()"));
        _verify(orderId, output);
    }

    function test_revert_claim_exclusive_before_start(
        bytes32 exclusiveFor,
        bytes32 solver,
        bytes32 orderId,
        uint32 startTime,
        uint32 time
    ) external {
        vm.assume(exclusiveFor != bytes32(0));
        vm.assume(solver != bytes32(0));
        vm.assume(orderId != bytes32(0));
        startTime = uint32(bound(startTime, 1, type(uint32).max));
        vm.warp(bound(time, 0, startTime - 1));

        MandateOutput memory output = _output(_exclusiveUntil(exclusiveFor, startTime));

        vm.expectRevert(abi.encodeWithSignature("ExclusiveTo(bytes32)", exclusiveFor));
        bitcoinOracle.claim(solver, orderId, output);

        // exclusiveFor needs no claim and cannot make one.
        vm.expectRevert(abi.encodeWithSignature("ExclusiveTo(bytes32)", exclusiveFor));
        bitcoinOracle.claim(exclusiveFor, orderId, output);
    }

    function test_claim_exclusive_from_start(
        bytes32 exclusiveFor,
        bytes32 solver,
        bytes32 orderId,
        uint32 startTime,
        uint32 time,
        address claimant
    ) external {
        vm.assume(exclusiveFor != bytes32(0));
        vm.assume(solver != bytes32(0));
        vm.assume(orderId != bytes32(0));
        vm.assume(claimant != address(0) && claimant != address(bitcoinOracle));
        vm.warp(bound(time, startTime, type(uint32).max));

        MandateOutput memory output = _output(_exclusiveUntil(exclusiveFor, startTime));

        uint256 collateralAmount = _claim(claimant, solver, orderId, output);

        // The collateral of the open period is set by the default multiplier.
        assertEq(token.balanceOf(address(bitcoinOracle)), collateralAmount);
        (bytes32 claimedSolver,,, address claimedBy,,) =
            bitcoinOracle._claimedOrder(orderId, bitcoinOracle.outputIdentifier(output));
        assertEq(claimedSolver, solver);
        assertEq(claimedBy, claimant);
    }

    function test_verify_exclusive_after_start_credits_the_claim(
        bytes32 exclusiveFor,
        bytes32 solver,
        bytes32 orderId,
        uint32 startTime,
        address claimant
    ) external {
        vm.assume(exclusiveFor != bytes32(0));
        vm.assume(solver != bytes32(0) && solver != exclusiveFor);
        vm.assume(orderId != bytes32(0));
        vm.assume(claimant != address(0) && claimant != address(bitcoinOracle));
        startTime = uint32(bound(startTime, 0, BLOCK_TIME));

        MandateOutput memory output = _output(_exclusiveUntil(exclusiveFor, startTime));
        uint256 collateralAmount = _claim(claimant, solver, orderId, output);

        vm.expectEmit();
        emit OutputFilled(orderId, solver, uint32(BLOCK_TIME), output, output.amount);
        _verify(orderId, output);

        assertTrue(_attested(solver, orderId, uint32(BLOCK_TIME), output));
        assertFalse(_attested(exclusiveFor, orderId, uint32(BLOCK_TIME), output));
        assertEq(token.balanceOf(claimant), collateralAmount);
        assertEq(token.balanceOf(address(bitcoinOracle)), 0);
    }

    function test_verify_exclusive_after_start_claimed_by_exclusive_for(
        bytes32 exclusiveFor,
        bytes32 orderId,
        address claimant
    ) external {
        vm.assume(exclusiveFor != bytes32(0));
        vm.assume(orderId != bytes32(0));
        vm.assume(claimant != address(0) && claimant != address(bitcoinOracle));

        // After startTime exclusiveFor is an ordinary solver: it is credited through a claim.
        MandateOutput memory output = _output(_exclusiveUntil(exclusiveFor, uint32(BLOCK_TIME)));
        _claim(claimant, exclusiveFor, orderId, output);
        _verify(orderId, output);

        assertTrue(_attested(exclusiveFor, orderId, uint32(BLOCK_TIME), output));
    }

    function test_verify_exclusive_fill_keeps_a_later_claim(
        bytes32 exclusiveFor,
        bytes32 solver,
        bytes32 orderId,
        address claimant
    ) external {
        vm.assume(exclusiveFor != bytes32(0));
        vm.assume(solver != bytes32(0) && solver != exclusiveFor);
        vm.assume(orderId != bytes32(0));
        vm.assume(claimant != address(0) && claimant != address(bitcoinOracle));

        // The payment is in a block timestamped before startTime. The output is claimed once it has opened and the
        // payment is proven afterwards.
        uint32 startTime = uint32(BLOCK_TIME + 10 minutes);
        MandateOutput memory output = _output(_exclusiveUntil(exclusiveFor, startTime));

        vm.warp(startTime);
        uint256 collateralAmount = _claim(claimant, solver, orderId, output);

        vm.recordLogs();
        _verify(orderId, output);
        _assertNoOutputClaimed();

        // The payment is credited to exclusiveFor. The claim is neither credited nor resolved.
        assertTrue(_attested(exclusiveFor, orderId, uint32(BLOCK_TIME), output));
        assertFalse(_attested(solver, orderId, uint32(BLOCK_TIME), output));
        assertEq(token.balanceOf(address(bitcoinOracle)), collateralAmount);
        (bytes32 claimedSolver,,, address claimedBy,,) =
            bitcoinOracle._claimedOrder(orderId, bitcoinOracle.outputIdentifier(output));
        assertEq(claimedSolver, solver);
        assertEq(claimedBy, claimant);

        // The claim was made before the fill was proven and stands. Left undisputed it is attested as well: whoever
        // settles on the attestations is given 2 fills of the output.
        vm.warp(uint256(startTime) + DISPUTE_PERIOD + 1);
        bitcoinOracle.optimisticallyVerify(orderId, output);
        assertTrue(_attested(solver, orderId, startTime, output));
        assertEq(token.balanceOf(claimant), collateralAmount);
    }

    function test_exclusive_fill_and_disputed_later_claim(
        bytes32 exclusiveFor,
        bytes32 solver,
        bytes32 orderId,
        address claimant,
        address disputer
    ) external {
        vm.assume(exclusiveFor != bytes32(0));
        vm.assume(solver != bytes32(0) && solver != exclusiveFor);
        vm.assume(orderId != bytes32(0));
        vm.assume(claimant != address(0) && claimant != address(bitcoinOracle));
        vm.assume(disputer != address(0) && disputer != address(bitcoinOracle) && disputer != claimant);
        vm.assume(disputer != disputedOrderFeeDestination && claimant != disputedOrderFeeDestination);

        uint32 startTime = uint32(BLOCK_TIME + 10 minutes);
        MandateOutput memory output = _output(_exclusiveUntil(exclusiveFor, startTime));

        vm.warp(startTime);
        uint256 collateralAmount = _claim(claimant, solver, orderId, output);

        token.mint(disputer, collateralAmount * 2);
        vm.prank(disputer);
        token.approve(address(bitcoinOracle), collateralAmount * 2);
        vm.prank(disputer);
        bitcoinOracle.dispute(orderId, output);

        // The exclusive fill is proven while the claim is disputed. It does not defend the claim.
        _verify(orderId, output);
        assertTrue(_attested(exclusiveFor, orderId, uint32(BLOCK_TIME), output));
        assertEq(token.balanceOf(address(bitcoinOracle)), collateralAmount * 3);

        // 1 confirmation: 69 minutes + 7 minutes of lead time after the time the dispute allows for inclusion.
        vm.warp(uint256(startTime) + 93 minutes + 76 minutes + 1);
        bitcoinOracle.finaliseDispute(orderId, output);

        uint256 disputeCost = collateralAmount - collateralAmount / 3;
        assertEq(token.balanceOf(disputer), collateralAmount * 3 - disputeCost);
        assertEq(token.balanceOf(disputedOrderFeeDestination), disputeCost);
        assertEq(token.balanceOf(claimant), 0);
        assertFalse(_attested(solver, orderId, startTime, output));
    }

    function test_exclusive_fill_takes_a_free_claim(
        bytes32 exclusiveFor,
        bytes32 solver,
        bytes32 orderId,
        uint32 time
    ) external {
        vm.assume(exclusiveFor != bytes32(0));
        vm.assume(solver != bytes32(0));
        vm.assume(orderId != bytes32(0));

        uint32 startTime = uint32(BLOCK_TIME + 10 minutes);
        MandateOutput memory output = _output(_exclusiveUntil(exclusiveFor, startTime));

        vm.expectEmit(address(bitcoinOracle));
        emit OutputClaimed(orderId, bitcoinOracle.outputIdentifier(output), exclusiveFor);
        _verify(orderId, output);

        (bytes32 claimedSolver,,, address claimedBy,,) =
            bitcoinOracle._claimedOrder(orderId, bitcoinOracle.outputIdentifier(output));
        assertEq(claimedSolver, exclusiveFor);
        assertEq(claimedBy, address(0));

        // Once the output has opened it cannot be claimed: it is proven filled. Nothing can be verified
        // optimistically or disputed either, since nobody posted collateral.
        vm.warp(bound(time, startTime, type(uint32).max));
        vm.expectRevert(abi.encodeWithSignature("AlreadyClaimed(bytes32)", exclusiveFor));
        bitcoinOracle.claim(solver, orderId, output);
        vm.expectRevert(abi.encodeWithSignature("NotClaimed()"));
        bitcoinOracle.optimisticallyVerify(orderId, output);
        vm.expectRevert(abi.encodeWithSignature("NotClaimed()"));
        bitcoinOracle.dispute(orderId, output);
        vm.expectRevert(abi.encodeWithSignature("NotDisputed()"));
        bitcoinOracle.finaliseDispute(orderId, output);
    }

    function test_exclusive_fill_proven_twice_keeps_the_claim(
        bytes32 exclusiveFor,
        bytes32 orderId
    ) external {
        vm.assume(exclusiveFor != bytes32(0));
        vm.assume(orderId != bytes32(0));

        MandateOutput memory output = _output(_exclusiveUntil(exclusiveFor, uint32(BLOCK_TIME + 10 minutes)));
        _verify(orderId, output);

        // The second proof finds the claim taken: it emits no OutputClaimed.
        vm.recordLogs();
        _verify(orderId, output);
        _assertNoOutputClaimed();

        (bytes32 claimedSolver,,, address claimedBy,,) =
            bitcoinOracle._claimedOrder(orderId, bitcoinOracle.outputIdentifier(output));
        assertEq(claimedSolver, exclusiveFor);
        assertEq(claimedBy, address(0));
        assertEq(token.balanceOf(address(bitcoinOracle)), 0);
    }

    function test_fully_exclusive_fill_takes_no_claim(
        bytes32 exclusiveFor,
        bytes32 orderId
    ) external {
        vm.assume(exclusiveFor != bytes32(0));
        vm.assume(orderId != bytes32(0));

        // The output can never be claimed, so there is nothing to take.
        MandateOutput memory output = _output(_fullyExclusive(exclusiveFor));
        vm.recordLogs();
        _verify(orderId, output);
        _assertNoOutputClaimed();

        (bytes32 claimedSolver,,,,,) = bitcoinOracle._claimedOrder(orderId, bitcoinOracle.outputIdentifier(output));
        assertEq(claimedSolver, bytes32(0));
    }

    function test_verify_exclusive_with_previous_block_header_after_start(
        bytes32 exclusiveFor,
        bytes32 solver,
        bytes32 orderId,
        uint32 startTime,
        address claimant
    ) external {
        vm.assume(exclusiveFor != bytes32(0));
        vm.assume(solver != bytes32(0) && solver != exclusiveFor);
        vm.assume(orderId != bytes32(0));
        vm.assume(claimant != address(0) && claimant != address(bitcoinOracle));
        // Both blocks are timestamped after startTime: either timestamp credits the claimed solver.
        startTime = uint32(bound(startTime, 0, PREV_BLOCK_TIME));

        MandateOutput memory output = _output(_exclusiveUntil(exclusiveFor, startTime));
        uint256 collateralAmount = _claim(claimant, solver, orderId, output);

        bitcoinOracle.verify(orderId, output, BLOCK_HEIGHT, _proof(), TX_OUTPUT_INDEX, PREV_BLOCK_HEADER);

        assertTrue(_attested(solver, orderId, uint32(PREV_BLOCK_TIME), output));
        assertFalse(_attested(exclusiveFor, orderId, uint32(PREV_BLOCK_TIME), output));
        assertEq(token.balanceOf(claimant), collateralAmount);
    }

    function test_revert_verify_exclusive_before_start_with_previous_block_header(
        bytes32 exclusiveFor,
        bytes32 orderId,
        uint32 startTime
    ) external {
        vm.assume(exclusiveFor != bytes32(0));
        vm.assume(orderId != bytes32(0));
        startTime = uint32(bound(startTime, BLOCK_TIME + 1, type(uint32).max));

        MandateOutput memory output = _output(_exclusiveUntil(exclusiveFor, startTime));
        vm.expectRevert(abi.encodeWithSignature("ExclusiveTo(bytes32)", exclusiveFor));
        bitcoinOracle.verify(orderId, output, BLOCK_HEIGHT, _proof(), TX_OUTPUT_INDEX, PREV_BLOCK_HEADER);
    }

    function test_optimistically_verify_exclusive_after_start(
        bytes32 exclusiveFor,
        bytes32 solver,
        bytes32 orderId,
        address claimant
    ) external {
        vm.assume(exclusiveFor != bytes32(0));
        vm.assume(solver != bytes32(0));
        vm.assume(orderId != bytes32(0));
        vm.assume(claimant != address(0) && claimant != address(bitcoinOracle));

        uint32 startTime = uint32(BLOCK_TIME + 10 minutes);
        MandateOutput memory output = _output(_exclusiveUntil(exclusiveFor, startTime));

        vm.warp(startTime);
        uint256 collateralAmount = _claim(claimant, solver, orderId, output);

        vm.warp(uint256(startTime) + DISPUTE_PERIOD + 1);
        bitcoinOracle.optimisticallyVerify(orderId, output);

        // The optimistic fill is timestamped by the claim, which cannot be before startTime.
        assertTrue(_attested(solver, orderId, startTime, output));
        assertEq(token.balanceOf(claimant), collateralAmount);
    }

    function test_revert_verify_exclusive_with_previous_block_header(
        bytes32 exclusiveFor,
        bytes32 solver,
        bytes32 orderId,
        uint32 startTime,
        address claimant
    ) external {
        vm.assume(exclusiveFor != bytes32(0));
        vm.assume(solver != bytes32(0));
        vm.assume(orderId != bytes32(0));
        vm.assume(claimant != address(0) && claimant != address(bitcoinOracle));
        // The previous block is timestamped before startTime and the payment's block is not. With the previous
        // block's timestamp the claimed solver's payment would be credited to exclusiveFor.
        startTime = uint32(bound(startTime, PREV_BLOCK_TIME + 1, BLOCK_TIME));

        MandateOutput memory output = _output(_exclusiveUntil(exclusiveFor, startTime));
        _claim(claimant, solver, orderId, output);

        vm.expectRevert(abi.encodeWithSignature("ExclusiveTo(bytes32)", exclusiveFor));
        bitcoinOracle.verify(orderId, output, BLOCK_HEIGHT, _proof(), TX_OUTPUT_INDEX, PREV_BLOCK_HEADER);
    }

    function test_revert_exclusive_for_nobody(
        bytes32 solver,
        bytes32 orderId,
        uint32 startTime
    ) external {
        vm.assume(solver != bytes32(0));
        vm.assume(orderId != bytes32(0));

        MandateOutput memory output = _output(_exclusiveUntil(bytes32(0), startTime));

        vm.expectRevert(abi.encodeWithSignature("ZeroValue()"));
        _verify(orderId, output);
        vm.expectRevert(abi.encodeWithSignature("ZeroValue()"));
        bitcoinOracle.claim(solver, orderId, output);
    }

    // --- Context validation --- //

    function test_claim_limit_order_context(
        bytes32 solver,
        bytes32 orderId,
        address claimant
    ) external {
        vm.assume(solver != bytes32(0));
        vm.assume(orderId != bytes32(0));
        vm.assume(claimant != address(0) && claimant != address(bitcoinOracle));

        // 0x00 is an open output, as the empty context is.
        MandateOutput memory output = _output(hex"00");
        uint256 collateralAmount = _claim(claimant, solver, orderId, output);
        _verify(orderId, output);

        assertTrue(_attested(solver, orderId, uint32(BLOCK_TIME), output));
        assertEq(token.balanceOf(claimant), collateralAmount);
    }

    function test_claim_zero_multiplier_is_default_multiplier(
        bytes32 solver,
        bytes32 orderId,
        address claimant
    ) external {
        vm.assume(solver != bytes32(0));
        vm.assume(orderId != bytes32(0));
        vm.assume(claimant != address(0) && claimant != address(bitcoinOracle));

        MandateOutput memory output = _output(abi.encodePacked(bytes1(0xB0), uint64(0)));
        uint256 collateralAmount = _claim(claimant, solver, orderId, output);

        assertEq(token.balanceOf(address(bitcoinOracle)), collateralAmount);
        assertEq(token.balanceOf(claimant), 0);
    }

    function test_revert_unknown_context(
        bytes32 solver,
        bytes32 orderId,
        bytes1 orderType,
        bytes calldata data
    ) external {
        vm.assume(solver != bytes32(0));
        vm.assume(orderId != bytes32(0));
        vm.assume(orderType != 0x00 && orderType != 0xB0 && orderType != 0xe0 && orderType != 0xef);

        MandateOutput memory output = _output(bytes.concat(orderType, data));

        vm.expectRevert(abi.encodeWithSignature("NotImplemented()"));
        bitcoinOracle.claim(solver, orderId, output);
        vm.expectRevert(abi.encodeWithSignature("NotImplemented()"));
        _verify(orderId, output);
    }

    function test_revert_auction_contexts(
        bytes32 solver,
        bytes32 orderId
    ) external {
        vm.assume(solver != bytes32(0));
        vm.assume(orderId != bytes32(0));

        // The Dutch auction (0x01) and exclusive Dutch auction (0xe1) contexts of FulfilmentLib.
        bytes memory dutchAuction = abi.encodePacked(bytes1(0x01), uint32(1), uint32(2), uint256(3));
        bytes memory exclusiveDutchAuction =
            abi.encodePacked(bytes1(0xe1), bytes32(uint256(1)), uint32(1), uint32(2), uint256(3));

        vm.expectRevert(abi.encodeWithSignature("NotImplemented()"));
        bitcoinOracle.claim(solver, orderId, _output(dutchAuction));
        vm.expectRevert(abi.encodeWithSignature("NotImplemented()"));
        bitcoinOracle.claim(solver, orderId, _output(exclusiveDutchAuction));
    }

    function test_revert_context_length(
        bytes32 solver,
        bytes32 orderId,
        uint8 typeIndex,
        bytes calldata data
    ) external {
        vm.assume(solver != bytes32(0));
        vm.assume(orderId != bytes32(0));

        bytes1[4] memory orderTypes = [bytes1(0x00), bytes1(0xB0), bytes1(0xe0), bytes1(0xef)];
        uint8[4] memory lengths = [1, 9, 37, 33];
        typeIndex = uint8(bound(typeIndex, 0, 3));
        vm.assume(data.length + 1 != lengths[typeIndex]);

        MandateOutput memory output = _output(bytes.concat(orderTypes[typeIndex], data));

        vm.expectRevert(abi.encodeWithSignature("InvalidContextDataLength()"));
        bitcoinOracle.claim(solver, orderId, output);
        vm.expectRevert(abi.encodeWithSignature("InvalidContextDataLength()"));
        _verify(orderId, output);
    }
}
