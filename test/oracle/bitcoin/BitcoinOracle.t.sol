// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Test, stdError } from "forge-std/Test.sol";

import { Endian } from "src/integrations/oracles/bitcoin/external/Endian.sol";
import { NoBlock, TooFewConfirmations } from "src/integrations/oracles/bitcoin/external/interfaces/IBtcTxVerifier.sol";
import {
    BlockHashMismatch,
    BtcTxProof,
    InvalidFormat,
    InvalidMerkleNodePair,
    TxIDMismatch,
    TxMerkleRootMismatch
} from "src/integrations/oracles/bitcoin/external/library/BtcProof.sol";

import { BtcScript } from "src/integrations/oracles/bitcoin/external/library/BtcScript.sol";

import { BitcoinOracle } from "src/integrations/oracles/bitcoin/BitcoinOracle.sol";
import { MandateOutput } from "src/libs/MandateOutputEncodingLib.sol";
import { OutputVerificationLib } from "src/libs/OutputVerificationLib.sol";
import { PayoutContextLib } from "src/libs/PayoutContextLib.sol";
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
 * @dev Minimal ERC20 that can misbehave: burn a fee out of what the recipient receives, refuse to move, or call out
 * while it moves.
 */
contract CollateralMock {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    uint256 public fee;
    bool public frozen;

    address hookTarget;
    bytes hookData;
    uint256 public hookRuns;
    uint256 public hookSuccesses;
    uint256 public hookFailures;

    function mint(
        address to,
        uint256 amount
    ) external {
        balanceOf[to] += amount;
    }

    function setFee(
        uint256 fee_
    ) external {
        fee = fee_;
    }

    function setFrozen(
        bool frozen_
    ) external {
        frozen = frozen_;
    }

    /// @notice Makes the token call target with data after each of its next runs movements.
    function setHook(
        address target,
        bytes calldata data,
        uint256 runs
    ) external {
        hookTarget = target;
        hookData = data;
        hookRuns = runs;
    }

    function approve(
        address spender,
        uint256 amount
    ) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(
        address to,
        uint256 amount
    ) external returns (bool) {
        _move(msg.sender, to, amount);
        return true;
    }

    function transferFrom(
        address from,
        address to,
        uint256 amount
    ) external returns (bool) {
        allowance[from][msg.sender] -= amount;
        _move(from, to, amount);
        return true;
    }

    function _move(
        address from,
        address to,
        uint256 amount
    ) internal {
        require(!frozen, "frozen");
        balanceOf[from] -= amount;
        balanceOf[to] += amount - fee;
        if (hookRuns != 0) {
            --hookRuns;
            (bool success,) = hookTarget.call(hookData);
            if (success) ++hookSuccesses;
            else ++hookFailures;
        }
    }
}

/**
 * @dev Fills are proven against blocks assembled by the test: a fill tag commits to the oracle address, so no mined
 * transaction can carry one. Each block holds 2 transactions with the fill at index 1, and the light client is told the
 * hash of that block.
 */
abstract contract BitcoinOracleFixture is Test {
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

    address constant PAYOUT_RECIPIENT = 0x1111111111111111111111111111111111111111;
    address constant BENEFICIARY = 0x2222222222222222222222222222222222222222;
    address constant POSTER = 0x3333333333333333333333333333333333333333;
    uint128 constant BOND = 25e6;
    uint32 constant SLASH_TIME = 1_800_000_000;

    BitcoinOracle bitcoinOracle;
    CollateralMock collateral;

    /// @dev Deploys the oracle together with a new light client.
    function _deploy(
        address collateralToken
    ) internal virtual returns (BitcoinOracle);

    function _setTip(
        uint256 height
    ) internal virtual;

    function _setBlockHash(
        uint256 height,
        bytes32 blockHash
    ) internal virtual;

    function setUp() public virtual {
        collateral = new CollateralMock();
        bitcoinOracle = _deploy(address(collateral));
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

    function _id(
        address account
    ) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(account)));
    }

    /// @dev Written independently of PayoutContextLib.encode.
    function _rawPayoutContext(
        bytes32 payoutRecipient,
        uint128 bondAmount,
        uint8 flags,
        bytes32 beneficiary,
        uint32 slashTime
    ) internal pure returns (bytes memory) {
        return abi.encodePacked(bytes1(0xb1), payoutRecipient, bondAmount, flags, beneficiary, slashTime);
    }

    /// @dev Payout output without a bond.
    function _payoutOutput() internal view returns (MandateOutput memory) {
        return _output(0, _rawPayoutContext(_id(PAYOUT_RECIPIENT), 0, 0, bytes32(0), 0));
    }

    function _bondedOutput(
        uint128 bondAmount,
        uint32 slashTime
    ) internal view returns (MandateOutput memory) {
        return _output(0, _rawPayoutContext(_id(PAYOUT_RECIPIENT), bondAmount, 0, _id(BENEFICIARY), slashTime));
    }

    function _bondedOutput() internal view returns (MandateOutput memory) {
        return _bondedOutput(BOND, SLASH_TIME);
    }

    /// @dev Key of a bond. Written independently of BitcoinOracle.fillCommitment & the production output hash.
    function _commitment(
        bytes32 orderId,
        MandateOutput memory output
    ) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(orderId, keccak256(RefEncodingLib.encodeMandateOutputMemory(output))));
    }

    function _assertBond(
        bytes32 orderId,
        MandateOutput memory output,
        address poster,
        BitcoinOracle.BondState state
    ) internal view {
        (address actualPoster, BitcoinOracle.BondState actualState) = bitcoinOracle.bonds(_commitment(orderId, output));
        assertEq(actualPoster, poster, "poster");
        assertEq(uint8(actualState), uint8(state), "state");
    }

    /// @notice Posts the bond of an output from POSTER.
    function _post(
        bytes32 orderId,
        MandateOutput memory output,
        uint128 bondAmount
    ) internal {
        collateral.mint(POSTER, bondAmount);
        vm.prank(POSTER);
        collateral.approve(address(bitcoinOracle), bondAmount);
        vm.prank(POSTER);
        bitcoinOracle.bond(orderId, output);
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

    /// @dev What a wallet sends: the payment is the only output, there is no fill tag.
    function _paymentTx() internal pure returns (bytes memory) {
        return _rawTx(1, _txOut(SATS_AMOUNT, _p2pkh()));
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
}

abstract contract BitcoinOracleTestBase is BitcoinOracleFixture {
    /// @dev Prefix of the gas snapshots of the oracle under test.
    function _gasSnapshotPrefix() internal pure virtual returns (string memory);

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
        vm.snapshotGasLastCall("oracle", string.concat(_gasSnapshotPrefix(), "Verify"));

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
        bytes memory outputs = bytes.concat(_txOut(SATS_AMOUNT, paidScript), _txOut(0, _tag(SOLVER, ORDER_ID, output)));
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

    // --- Transaction version --- //

    /// @dev Versions 1 to 3 are proven alike, with and without a fill tag. 3 is TRUC (BIP 431).
    function test_verify_transaction_versions() external {
        MandateOutput memory tagged = _output();
        MandateOutput memory payout = _payoutOutput();
        for (uint8 version = 0; version <= 4; ++version) {
            bool supported = version >= 1 && version <= 3;
            // An order per version, so that the fill of one version is not attested by another's.
            bytes32 orderId = bytes32(uint256(version));
            bytes memory fill = _fillTx(SOLVER, orderId, tagged);
            bytes memory payment = _paymentTx();
            fill[0] = payment[0] = bytes1(version);

            BtcTxProof memory proof = _include(fill);
            if (!supported) vm.expectRevert(InvalidFormat.selector);
            bitcoinOracle.verify(orderId, tagged, BLOCK_HEIGHT, proof, 0);
            assertEq(_isAttested(SOLVER, orderId, BLOCK_TIME, tagged), supported);

            proof = _include(payment);
            if (!supported) vm.expectRevert(InvalidFormat.selector);
            bitcoinOracle.verify(orderId, payout, BLOCK_HEIGHT, proof, 0);
            assertEq(_isAttested(_id(PAYOUT_RECIPIENT), orderId, BLOCK_TIME, payout), supported);
        }
    }

    /// @dev 1 input with a signature script of k bytes and 1 output with a script of 4 - k bytes: 64 bytes.
    function _transaction64(
        uint8 version,
        uint8 k
    ) internal pure returns (bytes memory small) {
        small = abi.encodePacked(
            version, hex"000000", hex"01", keccak256("prevTx"), uint32(0), k, new bytes(k), hex"ffffffff"
        );
        small =
            abi.encodePacked(small, hex"01", Endian.reverse64(SATS_AMOUNT), uint8(4 - k), new bytes(4 - k), uint32(0));
        assertEq(small.length, 64);
    }

    /// @dev A 64-byte transaction cannot stand in for a pair of Merkle nodes, whatever its version: its second half
    /// would otherwise pass as the id of a transaction that is not in the block.
    function test_revert_merkle_node_pair_is_transaction() external {
        MandateOutput memory output = _payoutOutput();
        uint8[6] memory versions = [1, 2, 3, 0, 4, 255];
        for (uint256 v; v < versions.length; ++v) {
            for (uint8 k; k <= 4; ++k) {
                bytes memory small = _transaction64(versions[v], k);
                (bytes32 left, bytes32 right) = abi.decode(small, (bytes32, bytes32));
                bytes memory header = _header(_doubleSha(_previousHeader()), _doubleSha(small), BLOCK_TIME);
                _setTip(BLOCK_HEIGHT);
                _setBlockHash(BLOCK_HEIGHT, _reverse(_doubleSha(header)));

                BtcTxProof memory proof = BtcTxProof({
                    blockHeader: header,
                    txId: _reverse(right),
                    txIndex: 1,
                    txMerkleProof: abi.encodePacked(_reverse(left)),
                    rawTx: _paymentTx()
                });
                vm.expectRevert(abi.encodeWithSelector(InvalidMerkleNodePair.selector, 1, right, left));
                bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
            }
        }
    }

    /// @dev 64 bytes that hash to a proven id may be 2 nodes of the tree and not a transaction: they are not read.
    function test_revert_transaction_of_64_bytes() external {
        MandateOutput memory output = _payoutOutput();
        for (uint8 k; k <= 4; ++k) {
            BtcTxProof memory proof = _include(_transaction64(2, k));
            vm.expectRevert(InvalidFormat.selector);
            bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
        }
    }

    // --- Payout --- //

    /// forge-config: default.isolate = true
    function test_verify_payout_gas() external {
        MandateOutput memory output = _payoutOutput();
        BtcTxProof memory proof = _include(_paymentTx());

        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
        vm.snapshotGasLastCall("oracle", string.concat(_gasSnapshotPrefix(), "VerifyPayout"));
    }

    /// @dev A payment that spends 5 inputs, as a wallet that gathers small outputs does.
    /// forge-config: default.isolate = true
    function test_verify_payout_5_inputs_gas() external {
        MandateOutput memory output = _payoutOutput();
        bytes memory inputs;
        for (uint256 i; i < 5; ++i) {
            inputs = abi.encodePacked(inputs, keccak256(abi.encode("prevTx", i)), uint32(0), hex"00", hex"ffffffff");
        }
        BtcTxProof memory proof = _include(
            abi.encodePacked(hex"02000000", hex"05", inputs, hex"01", _txOut(SATS_AMOUNT, _p2pkh()), uint32(0))
        );

        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
        vm.snapshotGasLastCall("oracle", string.concat(_gasSnapshotPrefix(), "VerifyPayout5Inputs"));

        assertTrue(_isAttested(_id(PAYOUT_RECIPIENT), ORDER_ID, BLOCK_TIME, output));
    }

    function test_verify_payout(
        bytes32 orderId,
        address payoutRecipient,
        bool purchasable,
        address caller
    ) external {
        vm.assume(payoutRecipient != address(0));
        vm.assume(caller != address(this));
        bytes32 solver = _id(payoutRecipient);
        MandateOutput memory output = _output(0, _rawPayoutContext(solver, 0, purchasable ? 1 : 0, bytes32(0), 0));
        // The payment is the only and thus last output of the transaction.
        BtcTxProof memory proof = _include(_paymentTx());

        vm.expectEmit();
        emit OutputFilled(orderId, solver, BLOCK_TIME, output, SATS_AMOUNT);
        vm.expectEmit();
        emit OutputVerified(proof.txId);

        // Anyone can submit the proof; the solver is the payout recipient.
        vm.prank(caller);
        bitcoinOracle.verify(orderId, output, BLOCK_HEIGHT, proof, 0);

        assertTrue(_isAttested(solver, orderId, BLOCK_TIME, output));
        // The attestation belongs to output.oracle, the caller of hasAttested.
        vm.prank(caller);
        assertFalse(_isAttested(solver, orderId, BLOCK_TIME, output));
        assertFalse(_isAttested(bytes32(uint256(solver) ^ 1), orderId, BLOCK_TIME, output));

        // Proving twice is harmless.
        bitcoinOracle.verify(orderId, output, BLOCK_HEIGHT, proof, 0);
        assertTrue(_isAttested(solver, orderId, BLOCK_TIME, output));
    }

    function test_verify_payout_with_previous_block_header() external {
        MandateOutput memory output = _payoutOutput();
        BtcTxProof memory proof = _include(_paymentTx());

        vm.expectEmit();
        emit OutputFilled(ORDER_ID, _id(PAYOUT_RECIPIENT), PREV_BLOCK_TIME, output, SATS_AMOUNT);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0, _previousHeader());

        assertTrue(_isAttested(_id(PAYOUT_RECIPIENT), ORDER_ID, PREV_BLOCK_TIME, output));
        assertFalse(_isAttested(_id(PAYOUT_RECIPIENT), ORDER_ID, BLOCK_TIME, output));
    }

    function test_verify_payout_as_last_output() external {
        MandateOutput memory output = _payoutOutput();
        // Change first, payment last.
        bytes memory outputs =
            bytes.concat(_txOut(1, abi.encodePacked(hex"0014", PHASH)), _txOut(SATS_AMOUNT, _p2pkh()));
        BtcTxProof memory proof = _include(_rawTx(2, outputs));

        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 1);
        assertTrue(_isAttested(_id(PAYOUT_RECIPIENT), ORDER_ID, BLOCK_TIME, output));

        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 1, _previousHeader());
        assertTrue(_isAttested(_id(PAYOUT_RECIPIENT), ORDER_ID, PREV_BLOCK_TIME, output));

        // The other output is not the payment and there is no third one.
        vm.expectPartialRevert(bytes4(keccak256("ScriptMismatch(bytes,bytes)")));
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
        vm.expectRevert(stdError.indexOOBError);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 2);
    }

    /// @dev Whatever follows the payment is not read: neither a valid tag for the output nor a malformed one.
    function test_verify_payout_does_not_read_tag() external {
        MandateOutput memory output = _payoutOutput();
        bytes32 solver = _id(PAYOUT_RECIPIENT);

        BtcTxProof memory proof = _include(_fillTx(SOLVER, ORDER_ID, output));
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
        assertTrue(_isAttested(solver, ORDER_ID, BLOCK_TIME, output));
        assertFalse(_isAttested(SOLVER, ORDER_ID, BLOCK_TIME, output));

        bytes32 otherOrderId = keccak256("otherOrderId");
        proof = _include(_rawTx(2, bytes.concat(_txOut(SATS_AMOUNT, _p2pkh()), _txOut(0, hex"6a4c40"))));
        bitcoinOracle.verify(otherOrderId, output, BLOCK_HEIGHT, proof, 0);
        assertTrue(_isAttested(solver, otherOrderId, BLOCK_TIME, output));
    }

    /// @dev The documented limit of a payout output: 1 payment proves every order that names its script and amount.
    /// Nothing records that a payment has been used.
    function test_verify_payout_payment_proves_every_order_naming_it(
        bytes32 otherOrderId,
        address otherRecipient
    ) external {
        vm.assume(otherRecipient != address(0));
        MandateOutput memory output = _payoutOutput();
        MandateOutput memory otherOutput = _output(0, _rawPayoutContext(_id(otherRecipient), 0, 0, bytes32(0), 0));
        BtcTxProof memory proof = _include(_paymentTx());

        bitcoinOracle.verify(otherOrderId, otherOutput, BLOCK_HEIGHT, proof, 0);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);

        assertTrue(_isAttested(_id(otherRecipient), otherOrderId, BLOCK_TIME, otherOutput));
        assertTrue(_isAttested(_id(PAYOUT_RECIPIENT), ORDER_ID, BLOCK_TIME, output));
    }

    /// @dev A payment without a tag only fills payout outputs.
    function test_revert_payment_without_tag_for_other_contexts() external {
        BtcTxProof memory proof = _include(_paymentTx());

        MandateOutput memory output = _output(0, hex"00");
        vm.expectRevert(stdError.indexOOBError);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);

        output = _output(0, _exclusiveContext(_id(PAYOUT_RECIPIENT), 0));
        vm.expectRevert(stdError.indexOOBError);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
    }

    function test_revert_payout_bad_amount(
        uint64 amount
    ) external {
        vm.assume(amount != SATS_AMOUNT);
        MandateOutput memory output = _payoutOutput();
        output.amount = amount;
        BtcTxProof memory proof = _include(_paymentTx());

        vm.expectRevert(BitcoinOracle.BadAmount.selector);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
    }

    function test_revert_payout_amount_off_by_one() external {
        MandateOutput memory output = _payoutOutput();

        BtcTxProof memory proof = _include(_rawTx(1, _txOut(SATS_AMOUNT + 1, _p2pkh())));
        vm.expectRevert(BitcoinOracle.BadAmount.selector);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
        vm.expectRevert(BitcoinOracle.BadAmount.selector);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0, _previousHeader());

        proof = _include(_rawTx(1, _txOut(SATS_AMOUNT - 1, _p2pkh())));
        vm.expectRevert(BitcoinOracle.BadAmount.selector);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
        vm.expectRevert(BitcoinOracle.BadAmount.selector);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0, _previousHeader());

        assertFalse(_isAttested(_id(PAYOUT_RECIPIENT), ORDER_ID, BLOCK_TIME, output));
        assertFalse(_isAttested(_id(PAYOUT_RECIPIENT), ORDER_ID, PREV_BLOCK_TIME, output));
    }

    function test_revert_payout_wrong_script() external {
        MandateOutput memory output = _payoutOutput();

        // A script that extends the recipient script.
        bytes memory paidScript = bytes.concat(_p2pkh(), hex"00");
        BtcTxProof memory proof = _include(_rawTx(1, _txOut(SATS_AMOUNT, paidScript)));
        vm.expectRevert(abi.encodeWithSignature("ScriptMismatch(bytes,bytes)", _p2pkh(), paidScript));
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);

        // Same hash, another address type than the P2PKH that was paid.
        output.token = bytes32(bytes.concat(BITCOIN_AS_TOKEN, bytes1(0), P2WPKH));
        proof = _include(_paymentTx());
        vm.expectRevert(
            abi.encodeWithSignature("ScriptMismatch(bytes,bytes)", abi.encodePacked(hex"0014", PHASH), _p2pkh())
        );
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);

        // Another recipient.
        output = _payoutOutput();
        output.recipient = bytes32(bytes20(uint160(PHASH) + 1));
        vm.expectPartialRevert(bytes4(keccak256("ScriptMismatch(bytes,bytes)")));
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);

        output = _payoutOutput();
        output.token = bytes32(uint256(output.token) | (1 << 255));
        vm.expectRevert(BitcoinOracle.BadTokenFormat.selector);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
    }

    function test_revert_payout_too_few_confirmations() external {
        MandateOutput memory output = _payoutOutput();
        output.token = bytes32(bytes.concat(BITCOIN_AS_TOKEN, bytes1(0x03), P2PKH));
        BtcTxProof memory proof = _include(_paymentTx());

        _setTip(BLOCK_HEIGHT + 1);
        vm.expectRevert(abi.encodeWithSelector(TooFewConfirmations.selector, 2, 3));
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
        vm.expectRevert(abi.encodeWithSelector(TooFewConfirmations.selector, 2, 3));
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0, _previousHeader());

        _setTip(BLOCK_HEIGHT + 2);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
        assertTrue(_isAttested(_id(PAYOUT_RECIPIENT), ORDER_ID, BLOCK_TIME, output));
    }

    function test_revert_payout_light_client() external {
        MandateOutput memory output = _payoutOutput();
        BtcTxProof memory proof = _include(_paymentTx());

        vm.expectRevert(abi.encodeWithSelector(NoBlock.selector, BLOCK_HEIGHT, BLOCK_HEIGHT + 1));
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT + 1, proof, 0);

        // The light client follows a chain that does not hold the block.
        _setBlockHash(BLOCK_HEIGHT, keccak256("otherBlock"));
        vm.expectPartialRevert(BlockHashMismatch.selector);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
    }

    /// @dev The payment has to be the transaction that the block holds. A rejected proof leaves the bond untouched.
    function test_revert_payout_invalid_inclusion() external {
        MandateOutput memory output = _bondedOutput();
        vm.warp(SLASH_TIME - 1 days);
        _post(ORDER_ID, output, BOND);
        // The block holds a transaction that pays somebody else.
        BtcTxProof memory proof = _include(_rawTx(1, _txOut(SATS_AMOUNT, abi.encodePacked(hex"0014", PHASH))));
        bytes memory payment = _paymentTx();

        // The payment under the id of the included transaction.
        proof.rawTx = payment;
        vm.expectPartialRevert(TxIDMismatch.selector);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);

        // The payment under its own id, which the block does not hold.
        proof.txId = _reverse(_doubleSha(payment));
        vm.expectPartialRevert(TxMerkleRootMismatch.selector);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
        vm.expectPartialRevert(TxMerkleRootMismatch.selector);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0, _previousHeader());

        assertFalse(_isAttested(_id(PAYOUT_RECIPIENT), ORDER_ID, BLOCK_TIME, output));
        assertFalse(_isAttested(_id(PAYOUT_RECIPIENT), ORDER_ID, PREV_BLOCK_TIME, output));
        _assertBond(ORDER_ID, output, POSTER, BitcoinOracle.BondState.Bonded);
        assertEq(bitcoinOracle.credits(POSTER), 0);
    }

    function test_revert_payout_wrong_chain() external {
        MandateOutput memory output = _bondedOutput();
        output.chainId = block.chainid + 1;
        BtcTxProof memory proof = _include(_paymentTx());

        vm.expectPartialRevert(OutputVerificationLib.WrongChain.selector);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
        vm.expectPartialRevert(OutputVerificationLib.WrongChain.selector);
        bitcoinOracle.bond(ORDER_ID, output);
    }

    function test_revert_payout_wrong_settler() external {
        MandateOutput memory output = _bondedOutput();
        output.settler = bytes32(uint256(output.settler) + 1);
        BtcTxProof memory proof = _include(_paymentTx());

        vm.expectPartialRevert(OutputVerificationLib.WrongOutputSettler.selector);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
        vm.expectPartialRevert(OutputVerificationLib.WrongOutputSettler.selector);
        bitcoinOracle.bond(ORDER_ID, output);
    }

    function test_revert_payout_callback() external {
        MandateOutput memory output = _bondedOutput();
        output.callbackData = hex"01";
        BtcTxProof memory proof = _include(_paymentTx());

        vm.expectRevert(BitcoinOracle.CallbackNotSupported.selector);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
        vm.expectRevert(BitcoinOracle.CallbackNotSupported.selector);
        bitcoinOracle.bond(ORDER_ID, output);
    }

    /// @dev A context that is not canonical is rejected by both proofs, by bond and by slash.
    function _assertPayoutContextRejected(
        bytes memory context,
        bytes memory revertData
    ) internal {
        MandateOutput memory output = _output(0, context);
        BtcTxProof memory proof = _include(_paymentTx());

        vm.expectRevert(revertData);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
        vm.expectRevert(revertData);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0, _previousHeader());
        vm.expectRevert(revertData);
        bitcoinOracle.bond(ORDER_ID, output);
        vm.expectRevert(revertData);
        bitcoinOracle.slash(ORDER_ID, output);
    }

    function test_revert_payout_context_length() external {
        bytes memory context = _rawPayoutContext(_id(PAYOUT_RECIPIENT), 0, 0, bytes32(0), 0);
        bytes memory notPayoutContext = abi.encodeWithSelector(PayoutContextLib.NotPayoutContext.selector);

        _assertPayoutContextRejected(bytes.concat(context, hex"00"), notPayoutContext);
        _assertPayoutContextRejected(hex"b1", notPayoutContext);
        assembly ("memory-safe") {
            mstore(context, 85)
        }
        _assertPayoutContextRejected(context, notPayoutContext);
    }

    function test_revert_payout_context_recipient(
        uint96 dirt
    ) external {
        vm.assume(dirt != 0);
        _assertPayoutContextRejected(
            _rawPayoutContext(bytes32(0), 0, 0, bytes32(0), 0),
            abi.encodeWithSelector(PayoutContextLib.InvalidPayoutAddress.selector, bytes32(0))
        );
        bytes32 dirty = bytes32((uint256(dirt) << 160) | uint256(_id(PAYOUT_RECIPIENT)));
        _assertPayoutContextRejected(
            _rawPayoutContext(dirty, BOND, 0, _id(BENEFICIARY), SLASH_TIME),
            abi.encodeWithSelector(PayoutContextLib.InvalidPayoutAddress.selector, dirty)
        );
    }

    function test_revert_payout_context_flags(
        uint8 flags
    ) external {
        vm.assume(flags > 1);
        _assertPayoutContextRejected(
            _rawPayoutContext(_id(PAYOUT_RECIPIENT), BOND, flags, _id(BENEFICIARY), SLASH_TIME),
            abi.encodeWithSelector(PayoutContextLib.UnknownPayoutFlags.selector, flags)
        );
    }

    function test_revert_payout_context_bond_terms(
        uint96 dirt
    ) external {
        vm.assume(dirt != 0);
        bytes32 recipient = _id(PAYOUT_RECIPIENT);
        bytes memory invalidBondTerms = abi.encodeWithSelector(PayoutContextLib.InvalidBondTerms.selector);

        // Terms without a bond.
        _assertPayoutContextRejected(_rawPayoutContext(recipient, 0, 0, _id(BENEFICIARY), 0), invalidBondTerms);
        _assertPayoutContextRejected(_rawPayoutContext(recipient, 0, 0, bytes32(0), SLASH_TIME), invalidBondTerms);

        // A bond without terms.
        _assertPayoutContextRejected(_rawPayoutContext(recipient, BOND, 0, _id(BENEFICIARY), 0), invalidBondTerms);
        _assertPayoutContextRejected(
            _rawPayoutContext(recipient, BOND, 0, bytes32(0), SLASH_TIME),
            abi.encodeWithSelector(PayoutContextLib.InvalidPayoutAddress.selector, bytes32(0))
        );
        bytes32 dirty = bytes32((uint256(dirt) << 160) | uint256(_id(BENEFICIARY)));
        _assertPayoutContextRejected(
            _rawPayoutContext(recipient, BOND, 0, dirty, SLASH_TIME),
            abi.encodeWithSelector(PayoutContextLib.InvalidPayoutAddress.selector, dirty)
        );
    }

    // --- Bond --- //

    function test_bond() external {
        MandateOutput memory output = _bondedOutput();
        collateral.mint(POSTER, BOND);
        vm.prank(POSTER);
        collateral.approve(address(bitcoinOracle), BOND);
        _assertBond(ORDER_ID, output, address(0), BitcoinOracle.BondState.None);

        // The last second a bond can be posted.
        vm.warp(SLASH_TIME - 1);
        vm.expectEmit();
        emit BitcoinOracle.BondPosted(ORDER_ID, _commitment(ORDER_ID, output), POSTER, BOND);
        vm.prank(POSTER);
        bitcoinOracle.bond(ORDER_ID, output);

        _assertBond(ORDER_ID, output, POSTER, BitcoinOracle.BondState.Bonded);
        assertEq(bitcoinOracle.fillCommitment(ORDER_ID, output), _commitment(ORDER_ID, output));
        assertEq(collateral.balanceOf(address(bitcoinOracle)), BOND);
        assertEq(collateral.balanceOf(POSTER), 0);
        assertEq(bitcoinOracle.credits(POSTER), 0);
        assertEq(bitcoinOracle.credits(BENEFICIARY), 0);
    }

    /// forge-config: default.isolate = true
    function test_bond_slash_withdraw_gas() external {
        MandateOutput memory output = _bondedOutput();
        collateral.mint(POSTER, BOND);
        vm.prank(POSTER);
        collateral.approve(address(bitcoinOracle), BOND);

        vm.prank(POSTER);
        bitcoinOracle.bond(ORDER_ID, output);
        vm.snapshotGasLastCall("oracle", string.concat(_gasSnapshotPrefix(), "Bond"));

        vm.warp(SLASH_TIME + 1);
        bitcoinOracle.slash(ORDER_ID, output);
        vm.snapshotGasLastCall("oracle", string.concat(_gasSnapshotPrefix(), "Slash"));

        vm.prank(BENEFICIARY);
        bitcoinOracle.withdraw();
        vm.snapshotGasLastCall("oracle", string.concat(_gasSnapshotPrefix(), "Withdraw"));
    }

    function test_bond_proven_in_time() external {
        MandateOutput memory output = _bondedOutput();
        BtcTxProof memory proof = _include(_paymentTx());
        vm.warp(SLASH_TIME - 1 days);
        _post(ORDER_ID, output, BOND);

        // The last second the proof releases the bond.
        vm.warp(SLASH_TIME);
        vm.expectEmit();
        emit BitcoinOracle.BondReleased(ORDER_ID, _commitment(ORDER_ID, output), POSTER, BOND);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);

        assertTrue(_isAttested(_id(PAYOUT_RECIPIENT), ORDER_ID, BLOCK_TIME, output));
        _assertBond(ORDER_ID, output, POSTER, BitcoinOracle.BondState.Proven);
        assertEq(bitcoinOracle.credits(POSTER), BOND);
        assertEq(bitcoinOracle.credits(BENEFICIARY), 0);
        // No token leaves the oracle inside verify.
        assertEq(collateral.balanceOf(address(bitcoinOracle)), BOND);

        // The bond cannot be slashed once proven.
        vm.warp(SLASH_TIME + 1);
        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.InvalidBondState.selector, BitcoinOracle.BondState.Proven));
        bitcoinOracle.slash(ORDER_ID, output);

        vm.expectEmit();
        emit BitcoinOracle.CreditWithdrawn(POSTER, BOND);
        vm.prank(POSTER);
        bitcoinOracle.withdraw();

        assertEq(bitcoinOracle.credits(POSTER), 0);
        assertEq(collateral.balanceOf(POSTER), BOND);
        assertEq(collateral.balanceOf(address(bitcoinOracle)), 0);

        vm.expectRevert(BitcoinOracle.NoCredit.selector);
        vm.prank(POSTER);
        bitcoinOracle.withdraw();
    }

    function test_bond_slash() external {
        MandateOutput memory output = _bondedOutput();
        vm.warp(SLASH_TIME - 1 days);
        _post(ORDER_ID, output, BOND);

        vm.warp(SLASH_TIME);
        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.NotSlashable.selector, SLASH_TIME));
        bitcoinOracle.slash(ORDER_ID, output);

        vm.warp(SLASH_TIME + 1);
        vm.expectEmit();
        emit BitcoinOracle.BondSlashed(ORDER_ID, _commitment(ORDER_ID, output), BENEFICIARY, BOND);
        // Anyone can slash.
        vm.prank(makeAddr("caller"));
        bitcoinOracle.slash(ORDER_ID, output);

        _assertBond(ORDER_ID, output, POSTER, BitcoinOracle.BondState.Slashed);
        assertEq(bitcoinOracle.credits(BENEFICIARY), BOND);
        assertEq(bitcoinOracle.credits(POSTER), 0);
        // No token leaves the oracle inside slash.
        assertEq(collateral.balanceOf(address(bitcoinOracle)), BOND);

        vm.expectRevert(
            abi.encodeWithSelector(BitcoinOracle.InvalidBondState.selector, BitcoinOracle.BondState.Slashed)
        );
        bitcoinOracle.slash(ORDER_ID, output);

        vm.expectRevert(BitcoinOracle.NoCredit.selector);
        vm.prank(POSTER);
        bitcoinOracle.withdraw();

        vm.prank(BENEFICIARY);
        bitcoinOracle.withdraw();
        assertEq(collateral.balanceOf(BENEFICIARY), BOND);
        assertEq(collateral.balanceOf(address(bitcoinOracle)), 0);
    }

    /// @dev A late proof slashes by itself and still attests.
    function test_bond_proven_late_is_slashed() external {
        MandateOutput memory output = _bondedOutput();
        BtcTxProof memory proof = _include(_paymentTx());
        vm.warp(SLASH_TIME - 1 days);
        _post(ORDER_ID, output, BOND);

        vm.warp(SLASH_TIME + 1);
        vm.expectEmit();
        emit BitcoinOracle.BondSlashed(ORDER_ID, _commitment(ORDER_ID, output), BENEFICIARY, BOND);
        vm.expectEmit();
        emit OutputFilled(ORDER_ID, _id(PAYOUT_RECIPIENT), BLOCK_TIME, output, SATS_AMOUNT);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);

        assertTrue(_isAttested(_id(PAYOUT_RECIPIENT), ORDER_ID, BLOCK_TIME, output));
        _assertBond(ORDER_ID, output, POSTER, BitcoinOracle.BondState.Slashed);
        assertEq(bitcoinOracle.credits(BENEFICIARY), BOND);
        assertEq(bitcoinOracle.credits(POSTER), 0);
        assertEq(collateral.balanceOf(address(bitcoinOracle)), BOND);

        vm.expectRevert(
            abi.encodeWithSelector(BitcoinOracle.InvalidBondState.selector, BitcoinOracle.BondState.Slashed)
        );
        bitcoinOracle.slash(ORDER_ID, output);
    }

    function test_bond_slashed_can_still_be_proven() external {
        MandateOutput memory output = _bondedOutput();
        BtcTxProof memory proof = _include(_paymentTx());
        vm.warp(SLASH_TIME - 1 days);
        _post(ORDER_ID, output, BOND);
        vm.warp(SLASH_TIME + 1);
        bitcoinOracle.slash(ORDER_ID, output);

        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0, _previousHeader());

        assertTrue(_isAttested(_id(PAYOUT_RECIPIENT), ORDER_ID, BLOCK_TIME, output));
        assertTrue(_isAttested(_id(PAYOUT_RECIPIENT), ORDER_ID, PREV_BLOCK_TIME, output));
        _assertBond(ORDER_ID, output, POSTER, BitcoinOracle.BondState.Slashed);
        assertEq(bitcoinOracle.credits(BENEFICIARY), BOND);
        assertEq(bitcoinOracle.credits(POSTER), 0);
        assertEq(bitcoinOracle.credits(PAYOUT_RECIPIENT), 0);
    }

    /// @dev Each bond is credited once, however often and through whichever overload the output is proven.
    function test_bond_credited_once() external {
        MandateOutput memory output = _bondedOutput();
        MandateOutput memory lateOutput = _bondedOutput(BOND, SLASH_TIME - 1 hours);
        BtcTxProof memory proof = _include(_paymentTx());
        vm.warp(SLASH_TIME - 1 days);
        _post(ORDER_ID, output, BOND);
        _post(ORDER_ID, lateOutput, BOND);

        for (uint256 time = SLASH_TIME - 1; time <= SLASH_TIME + 1; ++time) {
            vm.warp(time);
            bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
            bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0, _previousHeader());
            bitcoinOracle.verify(ORDER_ID, lateOutput, BLOCK_HEIGHT, proof, 0);
            bitcoinOracle.verify(ORDER_ID, lateOutput, BLOCK_HEIGHT, proof, 0, _previousHeader());
        }

        _assertBond(ORDER_ID, output, POSTER, BitcoinOracle.BondState.Proven);
        _assertBond(ORDER_ID, lateOutput, POSTER, BitcoinOracle.BondState.Slashed);
        assertEq(bitcoinOracle.credits(POSTER), BOND);
        assertEq(bitcoinOracle.credits(BENEFICIARY), BOND);
        assertEq(collateral.balanceOf(address(bitcoinOracle)), 2 * BOND);
    }

    /// @dev Bonds are kept per order and output, also when 1 payment proves several of them.
    function test_bond_is_per_order_and_output() external {
        MandateOutput memory output = _bondedOutput();
        bytes32 otherOrderId = keccak256("otherOrderId");
        BtcTxProof memory proof = _include(_paymentTx());
        vm.warp(SLASH_TIME - 1 days);
        _post(ORDER_ID, output, BOND);

        bitcoinOracle.verify(otherOrderId, output, BLOCK_HEIGHT, proof, 0);

        _assertBond(otherOrderId, output, address(0), BitcoinOracle.BondState.Proven);
        _assertBond(ORDER_ID, output, POSTER, BitcoinOracle.BondState.Bonded);
        assertEq(bitcoinOracle.credits(POSTER), 0);

        vm.warp(SLASH_TIME + 1);
        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.InvalidBondState.selector, BitcoinOracle.BondState.Proven));
        bitcoinOracle.slash(otherOrderId, output);
        bitcoinOracle.slash(ORDER_ID, output);
        assertEq(bitcoinOracle.credits(BENEFICIARY), BOND);
    }

    /// @dev A proof in time closes the output: nobody can be made to bond an order that is complete.
    function test_revert_bond_after_proof() external {
        MandateOutput memory output = _bondedOutput();
        BtcTxProof memory proof = _include(_paymentTx());
        collateral.mint(POSTER, BOND);
        vm.prank(POSTER);
        collateral.approve(address(bitcoinOracle), BOND);

        vm.warp(SLASH_TIME - 1 days);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);

        assertTrue(_isAttested(_id(PAYOUT_RECIPIENT), ORDER_ID, BLOCK_TIME, output));
        _assertBond(ORDER_ID, output, address(0), BitcoinOracle.BondState.Proven);

        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.InvalidBondState.selector, BitcoinOracle.BondState.Proven));
        vm.prank(POSTER);
        bitcoinOracle.bond(ORDER_ID, output);

        assertEq(bitcoinOracle.credits(POSTER), 0);
        assertEq(bitcoinOracle.credits(BENEFICIARY), 0);
        assertEq(bitcoinOracle.credits(address(0)), 0);
        assertEq(collateral.balanceOf(POSTER), BOND);
    }

    /// @dev Without a bond a late proof leaves no state: the time alone stops a bond from being posted.
    function test_revert_bond_after_late_proof() external {
        MandateOutput memory output = _bondedOutput();
        BtcTxProof memory proof = _include(_paymentTx());

        vm.warp(SLASH_TIME + 1);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);

        assertTrue(_isAttested(_id(PAYOUT_RECIPIENT), ORDER_ID, BLOCK_TIME, output));
        _assertBond(ORDER_ID, output, address(0), BitcoinOracle.BondState.None);
        assertEq(bitcoinOracle.credits(BENEFICIARY), 0);

        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.SlashTimePassed.selector, SLASH_TIME));
        bitcoinOracle.bond(ORDER_ID, output);
        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.InvalidBondState.selector, BitcoinOracle.BondState.None));
        bitcoinOracle.slash(ORDER_ID, output);
    }

    function test_revert_bond_twice() external {
        MandateOutput memory output = _bondedOutput();
        vm.warp(SLASH_TIME - 1 days);
        _post(ORDER_ID, output, BOND);

        collateral.mint(address(this), BOND);
        collateral.approve(address(bitcoinOracle), BOND);
        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.InvalidBondState.selector, BitcoinOracle.BondState.Bonded));
        bitcoinOracle.bond(ORDER_ID, output);

        _assertBond(ORDER_ID, output, POSTER, BitcoinOracle.BondState.Bonded);
        assertEq(collateral.balanceOf(address(bitcoinOracle)), BOND);
    }

    function test_revert_bond_at_or_after_slash_time(
        uint32 slashTime,
        uint32 time
    ) external {
        slashTime = uint32(bound(slashTime, 1, type(uint32).max));
        time = uint32(bound(time, slashTime, type(uint32).max));
        MandateOutput memory output = _bondedOutput(BOND, slashTime);
        collateral.mint(POSTER, BOND);
        vm.prank(POSTER);
        collateral.approve(address(bitcoinOracle), BOND);

        vm.warp(time);
        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.SlashTimePassed.selector, slashTime));
        vm.prank(POSTER);
        bitcoinOracle.bond(ORDER_ID, output);

        vm.warp(slashTime - 1);
        vm.prank(POSTER);
        bitcoinOracle.bond(ORDER_ID, output);
        _assertBond(ORDER_ID, output, POSTER, BitcoinOracle.BondState.Bonded);
    }

    /// @dev No bond can be posted for an output whose script cannot be built: no payment could prove it, so the bond
    /// could only ever be slashed.
    function test_revert_bond_unprovable_script() external {
        collateral.mint(POSTER, BOND);
        vm.prank(POSTER);
        collateral.approve(address(bitcoinOracle), BOND);
        vm.warp(SLASH_TIME - 1 days);

        // Not the Bitcoin marker.
        MandateOutput memory output = _bondedOutput();
        output.token = bytes32(uint256(output.token) | (1 << 255));
        vm.expectRevert(BitcoinOracle.BadTokenFormat.selector);
        vm.prank(POSTER);
        bitcoinOracle.bond(ORDER_ID, output);
        _assertBond(ORDER_ID, output, address(0), BitcoinOracle.BondState.None);

        // The unknown address type.
        output.token = bytes32(bytes.concat(BITCOIN_AS_TOKEN, bytes1(0), bytes1(0)));
        vm.expectRevert(BtcScript.NotImplemented.selector);
        vm.prank(POSTER);
        bitcoinOracle.bond(ORDER_ID, output);
        _assertBond(ORDER_ID, output, address(0), BitcoinOracle.BondState.None);

        // An address type that does not exist.
        output.token = bytes32(bytes.concat(BITCOIN_AS_TOKEN, bytes1(0), bytes1(0x06)));
        vm.expectRevert(stdError.enumConversionError);
        vm.prank(POSTER);
        bitcoinOracle.bond(ORDER_ID, output);
        _assertBond(ORDER_ID, output, address(0), BitcoinOracle.BondState.None);

        assertEq(collateral.balanceOf(POSTER), BOND);
        assertEq(collateral.balanceOf(address(bitcoinOracle)), 0);

        // Every address type that verify can prove can be bonded.
        for (uint8 addressType = 1; addressType < 6; ++addressType) {
            output.token = bytes32(bytes.concat(BITCOIN_AS_TOKEN, bytes1(0), bytes1(addressType)));
            _post(ORDER_ID, output, BOND);
            _assertBond(ORDER_ID, output, POSTER, BitcoinOracle.BondState.Bonded);
        }
        assertEq(collateral.balanceOf(address(bitcoinOracle)), 5 * BOND);
    }

    function test_revert_bond_for_other_contexts() external {
        collateral.mint(address(this), BOND);
        collateral.approve(address(bitcoinOracle), BOND);

        MandateOutput memory output = _output();
        vm.expectRevert(PayoutContextLib.NotPayoutContext.selector);
        bitcoinOracle.bond(ORDER_ID, output);
        vm.expectRevert(PayoutContextLib.NotPayoutContext.selector);
        bitcoinOracle.slash(ORDER_ID, output);

        output = _output(0, hex"00");
        vm.expectRevert(PayoutContextLib.NotPayoutContext.selector);
        bitcoinOracle.bond(ORDER_ID, output);

        output = _output(0, _exclusiveContext(SOLVER, SLASH_TIME));
        vm.expectRevert(PayoutContextLib.NotPayoutContext.selector);
        bitcoinOracle.bond(ORDER_ID, output);
    }

    /// @dev An output without a bond cannot be bonded or slashed and its proof touches no bond state: the attestation
    /// is the only slot accessed.
    function test_payout_without_bond_has_no_bond_state() external {
        MandateOutput memory output = _payoutOutput();
        BtcTxProof memory proof = _include(_paymentTx());
        collateral.mint(address(this), BOND);
        collateral.approve(address(bitcoinOracle), BOND);

        vm.expectRevert(BitcoinOracle.ZeroBond.selector);
        bitcoinOracle.bond(ORDER_ID, output);

        vm.record();
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
        (bytes32[] memory reads, bytes32[] memory writes) = vm.accesses(address(bitcoinOracle));
        assertEq(writes.length, 1, "writes");
        for (uint256 i; i < reads.length; ++i) {
            assertEq(reads[i], writes[0], "reads");
        }

        assertTrue(_isAttested(_id(PAYOUT_RECIPIENT), ORDER_ID, BLOCK_TIME, output));
        _assertBond(ORDER_ID, output, address(0), BitcoinOracle.BondState.None);
        assertEq(collateral.balanceOf(address(bitcoinOracle)), 0);

        vm.expectRevert(BitcoinOracle.ZeroBond.selector);
        bitcoinOracle.bond(ORDER_ID, output);
        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.InvalidBondState.selector, BitcoinOracle.BondState.None));
        bitcoinOracle.slash(ORDER_ID, output);
    }

    function test_revert_bond_fee_on_transfer_collateral() external {
        MandateOutput memory output = _bondedOutput();
        collateral.setFee(1);
        collateral.mint(POSTER, BOND);
        vm.prank(POSTER);
        collateral.approve(address(bitcoinOracle), BOND);

        vm.warp(SLASH_TIME - 1 days);
        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.InvalidBondPayment.selector, BOND, BOND - 1));
        vm.prank(POSTER);
        bitcoinOracle.bond(ORDER_ID, output);

        _assertBond(ORDER_ID, output, address(0), BitcoinOracle.BondState.None);
        assertEq(collateral.balanceOf(POSTER), BOND);
    }

    function test_revert_bond_without_allowance_or_balance() external {
        MandateOutput memory output = _bondedOutput();
        vm.warp(SLASH_TIME - 1 days);

        vm.expectRevert(stdError.arithmeticError);
        vm.prank(POSTER);
        bitcoinOracle.bond(ORDER_ID, output);

        vm.prank(POSTER);
        collateral.approve(address(bitcoinOracle), BOND);
        vm.expectRevert(stdError.arithmeticError);
        vm.prank(POSTER);
        bitcoinOracle.bond(ORDER_ID, output);

        _assertBond(ORDER_ID, output, address(0), BitcoinOracle.BondState.None);
    }

    function test_revert_withdraw_without_credit(
        address caller
    ) external {
        MandateOutput memory output = _bondedOutput();
        vm.warp(SLASH_TIME - 1 days);
        _post(ORDER_ID, output, BOND);

        // A posted bond is not a credit.
        vm.expectRevert(BitcoinOracle.NoCredit.selector);
        vm.prank(caller);
        bitcoinOracle.withdraw();
        assertEq(collateral.balanceOf(address(bitcoinOracle)), BOND);
    }

    /// @dev Credits are pulled: a token that cannot be transferred stops neither a proof nor a slash.
    function test_frozen_collateral_does_not_block_verify_or_slash() external {
        MandateOutput memory output = _bondedOutput();
        bytes32 otherOrderId = keccak256("otherOrderId");
        BtcTxProof memory proof = _include(_paymentTx());
        vm.warp(SLASH_TIME - 1 days);
        _post(ORDER_ID, output, BOND);
        _post(otherOrderId, output, BOND);
        collateral.setFrozen(true);

        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
        assertTrue(_isAttested(_id(PAYOUT_RECIPIENT), ORDER_ID, BLOCK_TIME, output));
        _assertBond(ORDER_ID, output, POSTER, BitcoinOracle.BondState.Proven);
        assertEq(bitcoinOracle.credits(POSTER), BOND);

        vm.warp(SLASH_TIME + 1);
        bitcoinOracle.slash(otherOrderId, output);
        _assertBond(otherOrderId, output, POSTER, BitcoinOracle.BondState.Slashed);
        assertEq(bitcoinOracle.credits(BENEFICIARY), BOND);

        // A late proof slashes without a transfer as well.
        bytes32 lateOrderId = keccak256("lateOrderId");
        MandateOutput memory lateOutput = _bondedOutput(BOND, SLASH_TIME + 1 days);
        collateral.setFrozen(false);
        _post(lateOrderId, lateOutput, BOND);
        collateral.setFrozen(true);
        vm.warp(SLASH_TIME + 1 days + 1);
        bitcoinOracle.verify(lateOrderId, lateOutput, BLOCK_HEIGHT, proof, 0);
        assertTrue(_isAttested(_id(PAYOUT_RECIPIENT), lateOrderId, BLOCK_TIME, lateOutput));
        assertEq(bitcoinOracle.credits(BENEFICIARY), 2 * BOND);

        // The credit survives a failed withdrawal.
        vm.expectRevert("frozen");
        vm.prank(POSTER);
        bitcoinOracle.withdraw();
        assertEq(bitcoinOracle.credits(POSTER), BOND);

        collateral.setFrozen(false);
        vm.prank(POSTER);
        bitcoinOracle.withdraw();
        vm.prank(BENEFICIARY);
        bitcoinOracle.withdraw();
        assertEq(collateral.balanceOf(POSTER), BOND);
        assertEq(collateral.balanceOf(BENEFICIARY), 2 * BOND);
        assertEq(collateral.balanceOf(address(bitcoinOracle)), 0);
    }

    /// @dev Without a collateral token no bond can be posted. Outputs that set one are proven as usual.
    function test_no_collateral_token() external {
        bitcoinOracle = _deploy(address(0));
        assertEq(bitcoinOracle.COLLATERAL_TOKEN(), address(0));
        MandateOutput memory output = _bondedOutput();
        BtcTxProof memory proof = _include(_paymentTx());

        vm.warp(SLASH_TIME - 1 days);
        vm.expectRevert(BitcoinOracle.NoCollateralToken.selector);
        vm.prank(POSTER);
        bitcoinOracle.bond(ORDER_ID, output);
        _assertBond(ORDER_ID, output, address(0), BitcoinOracle.BondState.None);

        vm.warp(SLASH_TIME + 1);
        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.InvalidBondState.selector, BitcoinOracle.BondState.None));
        bitcoinOracle.slash(ORDER_ID, output);
        vm.expectRevert(BitcoinOracle.NoCredit.selector);
        bitcoinOracle.withdraw();

        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
        assertTrue(_isAttested(_id(PAYOUT_RECIPIENT), ORDER_ID, BLOCK_TIME, output));
        _assertBond(ORDER_ID, output, address(0), BitcoinOracle.BondState.None);

        MandateOutput memory inTimeOutput = _bondedOutput(BOND, SLASH_TIME + 1);
        bitcoinOracle.verify(ORDER_ID, inTimeOutput, BLOCK_HEIGHT, proof, 0);
        assertTrue(_isAttested(_id(PAYOUT_RECIPIENT), ORDER_ID, BLOCK_TIME, inTimeOutput));
        _assertBond(ORDER_ID, inTimeOutput, address(0), BitcoinOracle.BondState.Proven);
    }

    function test_constructor() external {
        assertEq(bitcoinOracle.COLLATERAL_TOKEN(), address(collateral));
        assertTrue(bitcoinOracle.LIGHT_CLIENT() != address(0));
        assertTrue(bitcoinOracle.LIGHT_CLIENT() != _deploy(address(collateral)).LIGHT_CLIENT());
    }

    /// @dev withdraw debits before it transfers: a credited token that calls back while it is paid is paid once, and
    /// the bond of another order stays in the oracle.
    function test_withdraw_reentrancy() external {
        MandateOutput memory output =
            _output(0, _rawPayoutContext(_id(PAYOUT_RECIPIENT), BOND, 0, _id(address(collateral)), SLASH_TIME));
        vm.warp(SLASH_TIME - 1 days);
        _post(ORDER_ID, output, BOND);
        _post(keccak256("otherOrderId"), output, BOND);
        vm.warp(SLASH_TIME + 1);
        bitcoinOracle.slash(ORDER_ID, output);
        assertEq(bitcoinOracle.credits(address(collateral)), BOND);

        // The token withdraws when it is next moved, and again while the oracle pays it.
        collateral.setHook(address(bitcoinOracle), abi.encodeCall(BitcoinOracle.withdraw, ()), 2);
        collateral.transfer(address(this), 0);

        assertEq(collateral.hookSuccesses(), 1);
        assertEq(collateral.hookFailures(), 1);
        assertEq(bitcoinOracle.credits(address(collateral)), 0);
        assertEq(collateral.balanceOf(address(collateral)), BOND);
        assertEq(collateral.balanceOf(address(bitcoinOracle)), BOND);
    }

    /// @dev A bond only counts if the oracle holds exactly that much more afterwards: collateral cannot be withdrawn
    /// from inside the transfer that posts it.
    function test_revert_bond_reentrancy() external {
        MandateOutput memory output =
            _output(0, _rawPayoutContext(_id(PAYOUT_RECIPIENT), BOND, 0, _id(address(collateral)), SLASH_TIME));
        vm.warp(SLASH_TIME - 1 days);
        _post(ORDER_ID, output, BOND);
        vm.warp(SLASH_TIME + 1);
        bitcoinOracle.slash(ORDER_ID, output);

        bytes32 otherOrderId = keccak256("otherOrderId");
        MandateOutput memory otherOutput = _bondedOutput(BOND, SLASH_TIME + 1 days);
        collateral.mint(POSTER, BOND);
        vm.prank(POSTER);
        collateral.approve(address(bitcoinOracle), BOND);
        collateral.setHook(address(bitcoinOracle), abi.encodeCall(BitcoinOracle.withdraw, ()), 1);

        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.InvalidBondPayment.selector, 2 * BOND, BOND));
        vm.prank(POSTER);
        bitcoinOracle.bond(otherOrderId, otherOutput);

        _assertBond(otherOrderId, otherOutput, address(0), BitcoinOracle.BondState.None);
        assertEq(bitcoinOracle.credits(address(collateral)), BOND);
        assertEq(collateral.balanceOf(address(bitcoinOracle)), BOND);
    }

    /// @dev A token that calls out while the bond is pulled can have the output proven before bond returns. The bond
    /// is released as any other and stays backed by the transfer that completes.
    function test_bond_proven_from_inside_transfer() external {
        MandateOutput memory output = _bondedOutput();
        BtcTxProof memory proof = _include(_paymentTx());
        bytes4 verifySelector = bytes4(
            keccak256(
                "verify(bytes32,(bytes32,bytes32,uint256,bytes32,uint256,bytes32,bytes,bytes),uint256,(bytes,bytes32,uint256,bytes,bytes),uint256)"
            )
        );
        collateral.setHook(
            address(bitcoinOracle),
            abi.encodeWithSelector(verifySelector, ORDER_ID, output, BLOCK_HEIGHT, proof, uint256(0)),
            1
        );
        collateral.mint(POSTER, BOND);
        vm.prank(POSTER);
        collateral.approve(address(bitcoinOracle), BOND);

        vm.warp(SLASH_TIME - 1 days);
        vm.expectEmit();
        emit BitcoinOracle.BondPosted(ORDER_ID, _commitment(ORDER_ID, output), POSTER, BOND);
        vm.expectEmit();
        emit BitcoinOracle.BondReleased(ORDER_ID, _commitment(ORDER_ID, output), POSTER, BOND);
        vm.prank(POSTER);
        bitcoinOracle.bond(ORDER_ID, output);

        assertEq(collateral.hookSuccesses(), 1);
        assertTrue(_isAttested(_id(PAYOUT_RECIPIENT), ORDER_ID, BLOCK_TIME, output));
        _assertBond(ORDER_ID, output, POSTER, BitcoinOracle.BondState.Proven);
        assertEq(bitcoinOracle.credits(POSTER), BOND);
        assertEq(collateral.balanceOf(address(bitcoinOracle)), BOND);
    }

    /// @dev The bond is settled by the time of the proof alone, whether or not it was posted, and later proofs change
    /// nothing.
    function test_bond_settlement_by_time(
        uint128 bondAmount,
        uint32 slashTime,
        int8 offset,
        bool posted
    ) external {
        bondAmount = uint128(bound(bondAmount, 1, type(uint128).max));
        slashTime = uint32(bound(slashTime, 1000, type(uint32).max - 1000));
        uint256 proofTime = uint256(int256(uint256(slashTime)) + offset);
        bool inTime = proofTime <= slashTime;
        MandateOutput memory output = _bondedOutput(bondAmount, slashTime);
        BtcTxProof memory proof = _include(_paymentTx());

        if (posted) {
            vm.warp(inTime ? proofTime - 1 : slashTime - 1);
            _post(ORDER_ID, output, bondAmount);
        }
        vm.warp(proofTime);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);
        vm.warp(proofTime + 300);
        bitcoinOracle.verify(ORDER_ID, output, BLOCK_HEIGHT, proof, 0);

        assertTrue(_isAttested(_id(PAYOUT_RECIPIENT), ORDER_ID, BLOCK_TIME, output));
        _assertBond(
            ORDER_ID,
            output,
            posted ? POSTER : address(0),
            inTime
                ? BitcoinOracle.BondState.Proven
                : posted ? BitcoinOracle.BondState.Slashed : BitcoinOracle.BondState.None
        );
        assertEq(bitcoinOracle.credits(POSTER), posted && inTime ? bondAmount : 0);
        assertEq(bitcoinOracle.credits(BENEFICIARY), posted && !inTime ? bondAmount : 0);
        assertEq(collateral.balanceOf(address(bitcoinOracle)), posted ? bondAmount : 0);

        if (posted) {
            vm.prank(inTime ? POSTER : BENEFICIARY);
            bitcoinOracle.withdraw();
            assertEq(collateral.balanceOf(inTime ? POSTER : BENEFICIARY), bondAmount);
            assertEq(collateral.balanceOf(address(bitcoinOracle)), 0);
        }
    }

    function test_bond_slash_by_time(
        uint128 bondAmount,
        uint32 slashTime,
        int8 offset
    ) external {
        bondAmount = uint128(bound(bondAmount, 1, type(uint128).max));
        slashTime = uint32(bound(slashTime, 1000, type(uint32).max - 1000));
        uint256 time = uint256(int256(uint256(slashTime)) + offset);
        MandateOutput memory output = _bondedOutput(bondAmount, slashTime);

        vm.warp(time < slashTime ? time : slashTime - 1);
        _post(ORDER_ID, output, bondAmount);

        vm.warp(time);
        if (time <= slashTime) vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.NotSlashable.selector, slashTime));
        bitcoinOracle.slash(ORDER_ID, output);

        _assertBond(
            ORDER_ID,
            output,
            POSTER,
            time <= slashTime ? BitcoinOracle.BondState.Bonded : BitcoinOracle.BondState.Slashed
        );
        assertEq(bitcoinOracle.credits(BENEFICIARY), time <= slashTime ? 0 : bondAmount);
        assertEq(bitcoinOracle.credits(POSTER), 0);
        assertEq(collateral.balanceOf(address(bitcoinOracle)), bondAmount);
    }
}

contract BitcoinOracleTest is BitcoinOracleTestBase {
    PrismMock prism;

    function _deploy(
        address collateralToken
    ) internal override returns (BitcoinOracle) {
        prism = new PrismMock();
        return new BitcoinOracle(address(prism), collateralToken);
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

    function _gasSnapshotPrefix() internal pure override returns (string memory) {
        return "bitcoin";
    }
}
