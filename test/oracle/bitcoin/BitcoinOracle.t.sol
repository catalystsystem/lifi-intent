// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Test, stdError } from "forge-std/Test.sol";

import { Endian } from "src/integrations/oracles/bitcoin/external/Endian.sol";
import { NoBlock, TooFewConfirmations } from "src/integrations/oracles/bitcoin/external/interfaces/IBtcTxVerifier.sol";
import { BlockHashMismatch, BtcTxProof } from "src/integrations/oracles/bitcoin/external/library/BtcProof.sol";

import { BitcoinOracle } from "src/integrations/oracles/bitcoin/BitcoinOracle.sol";
import { MandateOutput } from "src/libs/MandateOutputEncodingLib.sol";
import { OutputVerificationLib } from "src/libs/OutputVerificationLib.sol";
import { FulfilmentLib } from "src/output/simple/FulfilmentLib.sol";
import { RefEncodingLib } from "test/util/RefEncodingLib.sol";

contract PrismMock {
    uint256 public getLatestBlockHeight;
    mapping(uint256 => bytes32) public getBlockHash;

    function setTip(
        uint256 height
    ) external {
        getLatestBlockHeight = height;
    }

    function setBlockHash(
        uint256 height,
        bytes32 blockHash
    ) external {
        getBlockHash[height] = blockHash;
    }
}

/**
 * @dev Fills are proven against blocks assembled by the test: a fill tag commits to the oracle address, so no mined
 * transaction can carry one. Each block holds 2 transactions with the fill at index 1, and the light client is told the
 * hash of that block.
 */
abstract contract BitcoinOracleTestBase is Test {
    event OutputFilled(
        bytes32 indexed orderId, bytes32 solver, uint32 timestamp, MandateOutput output, uint256 finalAmount
    );
    event OutputVerified(bytes32 verificationContext);

    uint256 constant BLOCK_HEIGHT = 858615;
    uint32 constant BLOCK_TIME = 1724746618;
    uint32 constant PREV_BLOCK_TIME = BLOCK_TIME - 1272;
    uint64 constant SATS_AMOUNT = 563_119;
    bytes20 constant PHASH = bytes20(0x93AB15e523955F293Df3A68029eC41E6b1ca1790);
    bytes30 constant BITCOIN_AS_TOKEN = 0x000000000000000000000000BC0000000000000000000000000000000000;
    bytes1 constant P2PKH = 0x01;
    bytes1 constant P2WPKH = 0x03;

    bytes32 constant ORDER_ID = keccak256("orderId");
    bytes32 constant SOLVER = keccak256("solver");

    BitcoinOracle bitcoinOracle;

    function _deploy() internal virtual returns (BitcoinOracle);

    function _setTip(
        uint256 height
    ) internal virtual;

    function _setBlockHash(
        uint256 height,
        bytes32 blockHash
    ) internal virtual;

    function _gasSnapshotName() internal pure virtual returns (string memory);

    function setUp() public {
        bitcoinOracle = _deploy();
    }

    // --- Order helpers --- //

    function _output(
        uint8 confirmations,
        bytes memory context
    ) internal view returns (MandateOutput memory) {
        return MandateOutput({
            oracle: bytes32(uint256(uint160(address(this)))),
            settler: bytes32(uint256(uint160(address(bitcoinOracle)))),
            chainId: block.chainid,
            token: bytes32(bytes.concat(BITCOIN_AS_TOKEN, bytes1(confirmations), P2PKH)),
            amount: SATS_AMOUNT,
            recipient: bytes32(PHASH),
            callbackData: hex"",
            context: context
        });
    }

    function _output() internal view returns (MandateOutput memory) {
        return _output(0, hex"");
    }

    function _exclusiveContext(
        bytes32 exclusiveFor,
        uint32 startTime
    ) internal pure returns (bytes memory) {
        return abi.encodePacked(bytes1(0xe0), exclusiveFor, startTime);
    }

    function _isAttested(
        bytes32 solver,
        bytes32 orderId,
        uint32 timestamp,
        MandateOutput memory output
    ) internal view returns (bool) {
        bytes[] memory payloads = new bytes[](1);
        payloads[0] = RefEncodingLib.encodeFillDescriptionMemory(solver, orderId, timestamp, output);
        return bitcoinOracle.hasAttested(payloads);
    }

    // --- Bitcoin helpers --- //

    function _doubleSha(
        bytes memory data
    ) internal pure returns (bytes32) {
        return sha256(bytes.concat(sha256(data)));
    }

    function _reverse(
        bytes32 value
    ) internal pure returns (bytes32) {
        return bytes32(Endian.reverse256(uint256(value)));
    }

    function _p2pkh() internal pure returns (bytes memory) {
        return abi.encodePacked(hex"76a914", PHASH, hex"88ac");
    }

    /// @dev Written independently of BitcoinOracle.fillTag & the production output hash.
    function _tag(
        bytes32 solver,
        bytes32 orderId,
        MandateOutput memory output
    ) internal pure returns (bytes memory) {
        bytes32 outputHash = keccak256(RefEncodingLib.encodeMandateOutputMemory(output));
        return abi.encodePacked(hex"6a4c40", solver, keccak256(abi.encodePacked(orderId, outputHash)));
    }

    function _txOut(
        uint64 sats,
        bytes memory script
    ) internal pure returns (bytes memory) {
        return abi.encodePacked(Endian.reverse64(sats), uint8(script.length), script);
    }

    /// @dev Version 1, 1 input without script, no locktime.
    function _rawTx(
        uint8 numOutputs,
        bytes memory outputs
    ) internal pure returns (bytes memory) {
        return abi.encodePacked(
            hex"01000000",
            hex"01",
            keccak256("prevTx"),
            uint32(0),
            hex"00",
            hex"ffffffff",
            numOutputs,
            outputs,
            uint32(0)
        );
    }

    function _fillTx(
        bytes32 solver,
        bytes32 orderId,
        MandateOutput memory output
    ) internal pure returns (bytes memory) {
        return _rawTx(2, bytes.concat(_txOut(SATS_AMOUNT, _p2pkh()), _txOut(0, _tag(solver, orderId, output))));
    }

    function _header(
        bytes32 previousBlock,
        bytes32 merkleRoot,
        uint32 time
    ) internal pure returns (bytes memory) {
        return abi.encodePacked(
            hex"00000020", previousBlock, merkleRoot, Endian.reverse32(time), hex"763d0317", hex"00000000"
        );
    }

    function _previousHeader() internal pure returns (bytes memory) {
        return _header(keccak256("previousPreviousBlock"), keccak256("previousMerkleRoot"), PREV_BLOCK_TIME);
    }

    /// @notice Includes rawTx in the block at BLOCK_HEIGHT and makes that block the tip of the light client.
    function _include(
        bytes memory rawTx
    ) internal returns (BtcTxProof memory proof) {
        bytes32 leaf = _doubleSha(rawTx);
        bytes32 sibling = keccak256("sibling");
        bytes32 merkleRoot = _doubleSha(abi.encodePacked(_reverse(sibling), leaf));
        bytes memory header = _header(_doubleSha(_previousHeader()), merkleRoot, BLOCK_TIME);

        _setTip(BLOCK_HEIGHT);
        _setBlockHash(BLOCK_HEIGHT, _reverse(_doubleSha(header)));

        return BtcTxProof({
            blockHeader: header,
            txId: _reverse(leaf),
            txIndex: 1,
            txMerkleProof: abi.encodePacked(sibling),
            rawTx: rawTx
        });
    }

    // --- Verify --- //

    /// forge-config: default.isolate = true
    function test_verify_gas() external {
        test_verify(SOLVER, ORDER_ID, makeAddr("caller"));
    }

    function test_verify(
        bytes32 solver,
        bytes32 orderId,
        address caller
    ) public {
        vm.assume(solver != bytes32(0));
        vm.assume(caller != address(this));
        MandateOutput memory output = _output();
        BtcTxProof memory proof = _include(_fillTx(solver, orderId, output));

        assertEq(bitcoinOracle.fillTag(solver, orderId, output), _tag(solver, orderId, output));

        vm.expectEmit();
        emit OutputFilled(orderId, solver, BLOCK_TIME, output, SATS_AMOUNT);
        vm.expectEmit();
        emit OutputVerified(proof.txId);

        // Anyone can submit the proof; the solver is the one named on Bitcoin.
        vm.prank(caller);
        bitcoinOracle.verify(orderId, output, BLOCK_HEIGHT, proof, 0);
        vm.snapshotGasLastCall("oracle", _gasSnapshotName());

        assertTrue(_isAttested(solver, orderId, BLOCK_TIME, output));
        // The attestation belongs to output.oracle, the caller of hasAttested.
        vm.prank(caller);
        assertFalse(_isAttested(solver, orderId, BLOCK_TIME, output));
        assertFalse(_isAttested(bytes32(uint256(solver) ^ 1), orderId, BLOCK_TIME, output));

        // Proving twice is harmless.
        bitcoinOracle.verify(orderId, output, BLOCK_HEIGHT, proof, 0);
        assertTrue(_isAttested(solver, orderId, BLOCK_TIME, output));
    }

    function test_verify_second_fill_of_transaction() external {
        MandateOutput memory output = _output();
        bytes32 otherOrderId = keccak256("otherOrderId");
        bytes memory outputs = bytes.concat(
            _txOut(SATS_AMOUNT, _p2pkh()),
            _txOut(0, _tag(SOLVER, ORDER_ID, output)),
            _txOut(SATS_AMOUNT, _p2pkh()),
            _txOut(0, _tag(SOLVER, otherOrderId, output))
        );
        BtcTxProof memory proof = _include(_rawTx(4, outputs));

        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
        bitcoinOracle.verify(otherOrderId, output, BLOCK_HEIGHT, proof, 2);
        assertTrue(_isAttested(SOLVER, ORDER_ID, BLOCK_TIME, output));
        assertTrue(_isAttested(SOLVER, otherOrderId, BLOCK_TIME, output));

        // Each payment fills the order of its own tag only.
        vm.expectPartialRevert(BitcoinOracle.WrongCommitment.selector);
        bitcoinOracle.verify(otherOrderId, output, BLOCK_HEIGHT, proof, 0);
    }

    function test_verify_with_previous_block_header() external {
        MandateOutput memory output = _output();
        BtcTxProof memory proof = _include(_fillTx(SOLVER, ORDER_ID, output));

        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0, _previousHeader());

        assertTrue(_isAttested(SOLVER, ORDER_ID, PREV_BLOCK_TIME, output));
        assertFalse(_isAttested(SOLVER, ORDER_ID, BLOCK_TIME, output));
    }

    function test_revert_verify_with_broken_previous_block_header() external {
        MandateOutput memory output = _output();
        BtcTxProof memory proof = _include(_fillTx(SOLVER, ORDER_ID, output));
        bytes memory otherHeader = _header(bytes32(0), bytes32(0), PREV_BLOCK_TIME - 1 days);

        vm.expectPartialRevert(BitcoinOracle.BlockhashMismatch.selector);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0, otherHeader);
    }

    function test_verify_after_confirmations() external {
        MandateOutput memory output = _output(3, hex"");
        BtcTxProof memory proof = _include(_fillTx(SOLVER, ORDER_ID, output));

        _setTip(BLOCK_HEIGHT + 1);
        vm.expectRevert(abi.encodeWithSelector(TooFewConfirmations.selector, 2, 3));
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);

        _setTip(BLOCK_HEIGHT + 2);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
        assertTrue(_isAttested(SOLVER, ORDER_ID, BLOCK_TIME, output));
    }

    // --- Fill tag --- //

    /// @dev The same payment cannot be reused for another order.
    function test_revert_wrong_order(
        bytes32 otherOrderId
    ) external {
        vm.assume(otherOrderId != ORDER_ID);
        MandateOutput memory output = _output();
        BtcTxProof memory proof = _include(_fillTx(SOLVER, ORDER_ID, output));

        vm.expectPartialRevert(BitcoinOracle.WrongCommitment.selector);
        bitcoinOracle.verify(otherOrderId, output, BLOCK_HEIGHT, proof, 0);
    }

    /// @dev The same payment cannot be reused for an output that only differs outside of the payment itself.
    function test_revert_wrong_output_oracle() external {
        MandateOutput memory output = _output();
        BtcTxProof memory proof = _include(_fillTx(SOLVER, ORDER_ID, output));

        output.oracle = bytes32(uint256(output.oracle) + 1);
        vm.expectPartialRevert(BitcoinOracle.WrongCommitment.selector);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
    }

    function test_revert_payment_without_tag() external {
        MandateOutput memory output = _output();
        BtcTxProof memory proof = _include(_rawTx(1, _txOut(SATS_AMOUNT, _p2pkh())));

        vm.expectRevert(stdError.indexOOBError);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
    }

    function test_revert_invalid_tag() external {
        MandateOutput memory output = _output();
        bytes memory tag = _tag(SOLVER, ORDER_ID, output);

        // The payment is followed by another payment.
        bytes memory outputs = bytes.concat(_txOut(SATS_AMOUNT, _p2pkh()), _txOut(SATS_AMOUNT, _p2pkh()));
        BtcTxProof memory proof = _include(_rawTx(2, outputs));
        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.InvalidFillTag.selector, _p2pkh()));
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);

        // The tag carries trailing data.
        bytes memory longTag = bytes.concat(tag, hex"00");
        proof = _include(_rawTx(2, bytes.concat(_txOut(SATS_AMOUNT, _p2pkh()), _txOut(0, longTag))));
        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.InvalidFillTag.selector, longTag));
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);

        // The tag is not an OP_RETURN.
        tag[0] = 0x6b;
        proof = _include(_rawTx(2, bytes.concat(_txOut(SATS_AMOUNT, _p2pkh()), _txOut(0, tag))));
        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.InvalidFillTag.selector, tag));
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
    }

    function test_revert_solver_0() external {
        MandateOutput memory output = _output();
        BtcTxProof memory proof = _include(_fillTx(bytes32(0), ORDER_ID, output));

        vm.expectRevert(BitcoinOracle.ZeroValue.selector);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
    }

    // --- Context --- //

    function test_verify_limit_context() external {
        MandateOutput memory output = _output(0, hex"00");
        BtcTxProof memory proof = _include(_fillTx(SOLVER, ORDER_ID, output));

        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
        assertTrue(_isAttested(SOLVER, ORDER_ID, BLOCK_TIME, output));
    }

    function test_verify_exclusive(
        bytes32 otherSolver,
        uint32 startTime
    ) external {
        vm.assume(otherSolver != bytes32(0) && otherSolver != SOLVER);
        MandateOutput memory output = _output(0, _exclusiveContext(SOLVER, startTime));

        // The exclusive solver can always fill.
        BtcTxProof memory proof = _include(_fillTx(SOLVER, ORDER_ID, output));
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
        assertTrue(_isAttested(SOLVER, ORDER_ID, BLOCK_TIME, output));

        // Others only with a fill at or after startTime. The time of the proof is irrelevant.
        proof = _include(_fillTx(otherSolver, ORDER_ID, output));
        vm.warp(type(uint32).max);
        if (startTime > BLOCK_TIME) {
            vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.ExclusiveTo.selector, SOLVER));
        }
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
        assertEq(_isAttested(otherSolver, ORDER_ID, BLOCK_TIME, output), startTime <= BLOCK_TIME);
    }

    function test_revert_unsupported_context() external {
        // Dutch auction.
        MandateOutput memory output = _output(0, abi.encodePacked(bytes1(0x01), uint32(0), uint32(0), uint256(0)));
        BtcTxProof memory proof = _include(_fillTx(SOLVER, ORDER_ID, output));
        vm.expectRevert(BitcoinOracle.NotImplemented.selector);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);

        // Exclusive limit with a missing byte.
        output = _output(0, abi.encodePacked(bytes1(0xe0), SOLVER, bytes3(0)));
        proof = _include(_fillTx(SOLVER, ORDER_ID, output));
        vm.expectRevert(FulfilmentLib.InvalidContextDataLength.selector);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
    }

    function test_revert_callback() external {
        MandateOutput memory output = _output();
        output.callbackData = hex"01";
        BtcTxProof memory proof = _include(_fillTx(SOLVER, ORDER_ID, output));

        vm.expectRevert(BitcoinOracle.CallbackNotSupported.selector);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
    }

    // --- Output --- //

    function test_revert_wrong_chain() external {
        MandateOutput memory output = _output();
        output.chainId = block.chainid + 1;
        BtcTxProof memory proof = _include(_fillTx(SOLVER, ORDER_ID, output));

        vm.expectPartialRevert(OutputVerificationLib.WrongChain.selector);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
    }

    function test_revert_wrong_settler() external {
        MandateOutput memory output = _output();
        output.settler = bytes32(uint256(output.settler) + 1);
        BtcTxProof memory proof = _include(_fillTx(SOLVER, ORDER_ID, output));

        vm.expectPartialRevert(OutputVerificationLib.WrongOutputSettler.selector);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
    }

    function test_revert_bad_amount(
        uint64 amount
    ) external {
        vm.assume(amount != SATS_AMOUNT);
        MandateOutput memory output = _output();
        output.amount = amount;
        BtcTxProof memory proof = _include(_fillTx(SOLVER, ORDER_ID, output));

        vm.expectRevert(BitcoinOracle.BadAmount.selector);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
    }

    function test_revert_bad_token() external {
        MandateOutput memory output = _output();
        output.token = bytes32(uint256(output.token) | (1 << 255));
        BtcTxProof memory proof = _include(_fillTx(SOLVER, ORDER_ID, output));

        vm.expectRevert(BitcoinOracle.BadTokenFormat.selector);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
    }

    /// @dev A script that extends the recipient script (here by OP_0, which makes it unspendable) is not a payment.
    function test_revert_recipient_script_with_trailing_byte() external {
        MandateOutput memory output = _output();
        bytes memory paidScript = bytes.concat(_p2pkh(), hex"00");
        bytes memory outputs =
            bytes.concat(_txOut(SATS_AMOUNT, paidScript), _txOut(0, _tag(SOLVER, ORDER_ID, output)));
        BtcTxProof memory proof = _include(_rawTx(2, outputs));

        vm.expectRevert(abi.encodeWithSignature("ScriptMismatch(bytes,bytes)", _p2pkh(), paidScript));
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
    }

    function test_revert_wrong_recipient_script() external {
        MandateOutput memory output = _output();
        // Same hash, another address type than the P2PKH that was paid.
        output.token = bytes32(bytes.concat(BITCOIN_AS_TOKEN, bytes1(0), P2WPKH));
        BtcTxProof memory proof = _include(_fillTx(SOLVER, ORDER_ID, output));

        vm.expectRevert(
            abi.encodeWithSignature("ScriptMismatch(bytes,bytes)", abi.encodePacked(hex"0014", PHASH), _p2pkh())
        );
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
    }

    // --- Light client --- //

    function test_revert_no_block() external {
        MandateOutput memory output = _output();
        BtcTxProof memory proof = _include(_fillTx(SOLVER, ORDER_ID, output));

        vm.expectRevert(abi.encodeWithSelector(NoBlock.selector, BLOCK_HEIGHT, BLOCK_HEIGHT + 1));
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT + 1, proof, 0);
    }

    function test_revert_block_hash_mismatch() external {
        MandateOutput memory output = _output();
        BtcTxProof memory proof = _include(_fillTx(SOLVER, ORDER_ID, output));
        // The light client follows a chain that does not hold the block.
        _setBlockHash(BLOCK_HEIGHT, keccak256("otherBlock"));

        vm.expectPartialRevert(BlockHashMismatch.selector);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
    }
}

contract BitcoinOracleTest is BitcoinOracleTestBase {
    PrismMock prism;

    function _deploy() internal override returns (BitcoinOracle) {
        prism = new PrismMock();
        return new BitcoinOracle(address(prism));
    }

    function _setTip(
        uint256 height
    ) internal override {
        prism.setTip(height);
    }

    function _setBlockHash(
        uint256 height,
        bytes32 blockHash
    ) internal override {
        prism.setBlockHash(height, blockHash);
    }

    function _gasSnapshotName() internal pure override returns (string memory) {
        return "bitcoinVerify";
    }
}
