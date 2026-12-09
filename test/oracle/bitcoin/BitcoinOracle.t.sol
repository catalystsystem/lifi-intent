// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import { Test } from "forge-std/Test.sol";

import { BitcoinOracle } from "src/integrations/oracles/bitcoin/BitcoinOracle.sol";
import { BtcPrism } from "src/integrations/oracles/bitcoin/external/BtcPrism.sol";
import { Endian } from "src/integrations/oracles/bitcoin/external/Endian.sol";
import { BlockTimeTooNew } from "src/integrations/oracles/bitcoin/external/interfaces/IBtcPrism.sol";
import { BlockHashMismatch, BtcTxProof } from "src/integrations/oracles/bitcoin/external/library/BtcProof.sol";
import { MandateOutput } from "src/libs/MandateOutputEncodingLib.sol";

import { RefEncodingLib } from "test/util/RefEncodingLib.sol";

import { MockBtcLightClient } from "../../mocks/MockBtcLightClient.sol";
import { MockERC20 } from "../../mocks/MockERC20.sol";
import { BitcoinOracleBaseTest } from "./BitcoinOracle.base.t.sol";
import "./blocksinfo.t.sol";

/// @notice The behaviour of the oracle over a light client that keeps hashes as BtcPrism does.
contract BitcoinOracleTest is BitcoinOracleBaseTest {
    MockBtcLightClient lightClient;

    function _deployOracle(
        address collateralToken
    ) internal override returns (BitcoinOracle) {
        lightClient = new MockBtcLightClient();
        return new BitcoinOracle(address(lightClient), collateralToken);
    }

    function _setTip(
        uint256 height
    ) internal override {
        lightClient.setTip(height);
    }

    function _setBlockHash(
        uint256 height,
        bytes32 blockHash
    ) internal override {
        lightClient.setBlockHash(height, blockHash);
    }

    function _keepsEveryHash() internal pure override returns (bool) {
        return false;
    }

    function _name() internal pure override returns (string memory) {
        return "bitcoin";
    }
}

/**
 * @notice The oracle over BtcPrism itself, given mainnet headers.
 * The light client starts at block 858614. Blocks 858615 and 858616 hold the payments of blocksinfo.t.sol.
 */
contract BitcoinOraclePrismTest is Test {
    bytes30 constant BITCOIN_AS_TOKEN = 0x000000000000000000000000BC0000000000000000000000000000000000;

    uint256 constant ANCHOR_HEIGHT = BLOCK_HEIGHT - 1;
    uint8 constant WINDOW = 1;
    uint64 constant MULTIPLIER = 1e10;

    /// @dev Later than the timestamp of every header of the fixture.
    uint32 constant CLAIM_TIME = uint32(NEXT_BLOCK_TIME) + 1 days;

    MockERC20 token;
    BtcPrism prism;
    BitcoinOracle oracle;

    address claimant = makeAddr("claimant");
    address user = makeAddr("user");
    bytes32 solver = keccak256("solver");
    bytes32 orderId = keccak256("orderId");

    function setUp() public {
        token = new MockERC20("Mock ERC20", "MOCK", 18);
        prism = new BtcPrism(
            uint120(ANCHOR_HEIGHT), _hash(PREV_BLOCK_HEADER), PREV_BLOCK_TIME, BLOCK_BITS, PERIOD_START_TIME, false
        );
        oracle = new BitcoinOracle(address(prism), address(token));

        vm.warp(CLAIM_TIME);
        token.mint(claimant, type(uint128).max);
        vm.prank(claimant);
        token.approve(address(oracle), type(uint256).max);
    }

    function _hash(
        bytes memory header
    ) internal pure returns (bytes32) {
        return bytes32(Endian.reverse256(uint256(sha256(bytes.concat(sha256(header))))));
    }

    function _id(
        address account
    ) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(account)));
    }

    /// @notice The output paid by TX_ID of block 858615.
    function _output() internal view returns (MandateOutput memory) {
        return MandateOutput({
            oracle: _id(address(this)),
            settler: _id(address(oracle)),
            chainId: block.chainid,
            token: bytes32(bytes.concat(BITCOIN_AS_TOKEN, bytes1(0x01), UTXO_TYPE)),
            amount: SATS_AMOUNT,
            recipient: bytes32(PHASH),
            callbackData: hex"",
            context: abi.encodePacked(bytes1(0xB0), WINDOW, _id(user), MULTIPLIER)
        });
    }

    /// @notice The output paid by NEXT_TX_ID of block 858616.
    function _nextOutput() internal view returns (MandateOutput memory output) {
        output = _output();
        output.token = bytes32(bytes.concat(BITCOIN_AS_TOKEN, bytes1(0x01), NEXT_UTXO_TYPE));
        output.amount = NEXT_SATS_AMOUNT;
        output.recipient = bytes32(NEXT_PHASH);
    }

    function _proof() internal pure returns (BtcTxProof memory) {
        return BtcTxProof({
            blockHeader: BLOCK_HEADER, txId: TX_ID, txIndex: TX_INDEX, txMerkleProof: TX_MERKLE_PROOF, rawTx: RAW_TX
        });
    }

    function _nextProof() internal pure returns (BtcTxProof memory) {
        return BtcTxProof({
            blockHeader: NEXT_BLOCK_HEADER,
            txId: NEXT_TX_ID,
            txIndex: NEXT_TX_INDEX,
            txMerkleProof: NEXT_TX_MERKLE_PROOF,
            rawTx: NEXT_RAW_TX
        });
    }

    function _claim(
        MandateOutput memory output
    ) internal {
        vm.prank(claimant);
        oracle.claim(solver, orderId, output, type(uint32).max);
    }

    function _fillAttested(
        MandateOutput memory output,
        uint32 timestamp
    ) internal view returns (bool) {
        return oracle.isProven(
            block.chainid,
            output.oracle,
            _id(address(oracle)),
            keccak256(RefEncodingLib.encodeFillDescriptionMemory(solver, orderId, timestamp, output))
        );
    }

    /// @notice Claim, then the header of the payment's block reaches the light client, then the proof. The oracle
    /// only knows the height of the light client: the block counts whether Bitcoin mined it before or after the claim.
    function test_claim_submit_verify() external {
        MandateOutput memory output = _output();
        _claim(output);
        (,,, uint32 claimHeight,) = oracle._claimedOrder(orderId, oracle.outputIdentifier(output));
        assertEq(claimHeight, ANCHOR_HEIGHT);

        prism.submit(BLOCK_HEIGHT, BLOCK_HEADER);
        oracle.verify(orderId, output, BLOCK_HEIGHT, _proof(), TX_OUTPUT_INDEX);

        assertTrue(_fillAttested(output, CLAIM_TIME));
        // The bond is back with the claimant.
        assertEq(token.balanceOf(claimant), type(uint128).max);
        assertEq(token.balanceOf(address(oracle)), 0);
    }

    /// @notice A payment in a block the light client already has when the output is claimed does not count.
    function test_revert_verify_payment_in_a_block_known_at_the_claim() external {
        MandateOutput memory output = _output();
        prism.submit(BLOCK_HEIGHT, BLOCK_HEADER);
        _claim(output);

        vm.expectRevert(
            abi.encodeWithSelector(BitcoinOracle.OutsideWindow.selector, BLOCK_HEIGHT, WINDOW, BLOCK_HEIGHT)
        );
        oracle.verify(orderId, output, BLOCK_HEIGHT, _proof(), TX_OUTPUT_INDEX);
    }

    function test_verify_in_the_block_after_the_claim() external {
        MandateOutput memory output = _nextOutput();
        prism.submit(BLOCK_HEIGHT, BLOCK_HEADER);
        _claim(output);

        prism.submit(NEXT_BLOCK_HEIGHT, NEXT_BLOCK_HEADER);
        oracle.verify(orderId, output, NEXT_BLOCK_HEIGHT, _nextProof(), NEXT_TX_OUTPUT_INDEX);
        assertTrue(_fillAttested(output, CLAIM_TIME));
    }

    /// @notice A window of 1 block ends with the block after the claim.
    function test_revert_verify_one_block_after_the_window() external {
        MandateOutput memory output = _nextOutput();
        _claim(output);
        prism.submit(BLOCK_HEIGHT, bytes.concat(BLOCK_HEADER, NEXT_BLOCK_HEADER));

        vm.expectRevert(
            abi.encodeWithSelector(BitcoinOracle.OutsideWindow.selector, ANCHOR_HEIGHT, WINDOW, NEXT_BLOCK_HEIGHT)
        );
        oracle.verify(orderId, output, NEXT_BLOCK_HEIGHT, _nextProof(), NEXT_TX_OUTPUT_INDEX);
    }

    /// @notice A proof with the right transaction and the header of another block.
    function test_revert_verify_header_of_another_block() external {
        MandateOutput memory output = _output();
        _claim(output);
        prism.submit(BLOCK_HEIGHT, BLOCK_HEADER);

        BtcTxProof memory proof = _proof();
        proof.blockHeader = NEXT_BLOCK_HEADER;
        vm.expectRevert(abi.encodeWithSelector(BlockHashMismatch.selector, _hash(NEXT_BLOCK_HEADER), BLOCK_HASH));
        oracle.verify(orderId, output, BLOCK_HEIGHT, proof, TX_OUTPUT_INDEX);
    }

    /**
     * @notice The oracle reads no block timestamp. A block stamped 2 hours ahead of this chain, the most the light
     * client accepts, fills an output claimed before it, and the fill has the time of the claim.
     */
    function test_verify_block_stamped_two_hours_ahead() external {
        uint32 claimTime = uint32(BLOCK_TIME) - 2 hours;
        vm.warp(claimTime);
        MandateOutput memory output = _output();
        vm.prank(claimant);
        oracle.claim(solver, orderId, output, claimTime);

        vm.warp(claimTime - 1);
        vm.expectRevert(BlockTimeTooNew.selector);
        prism.submit(BLOCK_HEIGHT, BLOCK_HEADER);

        vm.warp(claimTime);
        prism.submit(BLOCK_HEIGHT, BLOCK_HEADER);
        oracle.verify(orderId, output, BLOCK_HEIGHT, _proof(), TX_OUTPUT_INDEX);

        assertTrue(_fillAttested(output, claimTime));
        assertFalse(_fillAttested(output, uint32(BLOCK_TIME)));
    }
}

/**
 * @notice The timeout of a claim over BtcPrism, replaying mainnet headers 957600 to 977760. No payment is proven: the
 * timeout reads the height of the light client only.
 */
contract BitcoinOraclePrismTimeoutTest is Test {
    bytes30 constant BITCOIN_AS_TOKEN = 0x000000000000000000000000BC0000000000000000000000000000000000;

    uint256 constant ANCHOR_HEIGHT = 957600;
    bytes32 constant ANCHOR_HASH = 0x00000000000000000000c1294b131fbf6d489c74e52c13e905f003ad9ccb9ba2;
    /// @dev Less than a period, so a chunk crosses at most one retarget, as submit requires.
    uint256 constant CHUNK = 144;

    uint256 constant CLAIM_HEIGHT = ANCHOR_HEIGHT + 10;
    uint8 constant WINDOW = 6;
    uint256 constant WINDOW_END = CLAIM_HEIGHT + WINDOW;
    uint64 constant MULTIPLIER = 1e10;
    uint256 constant AMOUNT = 100_000;
    uint256 constant BOND = AMOUNT * MULTIPLIER;

    /// @dev A clock later than every fixture header: submit rejects a header timestamped more than two hours ahead.
    uint32 constant CLAIM_TIME = 1_800_000_000;
    uint32 constant FILL_DEADLINE = CLAIM_TIME + 10 minutes;

    MockERC20 token;
    BtcPrism prism;
    BitcoinOracle oracle;

    address claimant = makeAddr("claimant");
    address user = makeAddr("user");
    bytes32 solver = keccak256("solver");
    bytes32 orderId = keccak256("orderId");

    /// @dev Deploys the light client at block 957600 and the oracle over it, and returns the headers from there.
    function _deploy() internal returns (bytes memory headers) {
        vm.warp(CLAIM_TIME);
        headers = vm.readFileBinary("test/oracle/bitcoin/headers/mainnet-957600-977760.bin");

        bytes memory anchor = _slice(headers, 0, 1);
        assertEq(_hash(anchor), ANCHOR_HASH);
        prism = new BtcPrism(uint120(ANCHOR_HEIGHT), ANCHOR_HASH, _time(anchor), _bits(anchor), _time(anchor), false);

        token = new MockERC20("Mock ERC20", "MOCK", 18);
        oracle = new BitcoinOracle(address(prism), address(token));
        token.mint(claimant, BOND);
        vm.prank(claimant);
        token.approve(address(oracle), BOND);

        _advance(headers, CLAIM_HEIGHT);
    }

    function _slice(
        bytes memory headers,
        uint256 index,
        uint256 n
    ) internal pure returns (bytes memory out) {
        require((index + n) * 80 <= headers.length, "out of range");
        out = new bytes(n * 80);
        assembly ("memory-safe") {
            mcopy(add(out, 0x20), add(add(headers, 0x20), mul(index, 80)), mul(n, 80))
        }
    }

    function _hash(
        bytes memory header
    ) internal pure returns (bytes32) {
        return bytes32(Endian.reverse256(uint256(sha256(bytes.concat(sha256(header))))));
    }

    function _time(
        bytes memory header
    ) internal pure returns (uint32 t) {
        assembly ("memory-safe") {
            t := shr(224, mload(add(header, 100))) // 32 + 68
        }
        t = Endian.reverse32(t);
    }

    /// @dev nBits in header byte order.
    function _bits(
        bytes memory header
    ) internal pure returns (bytes4 b) {
        assembly ("memory-safe") {
            b := and(mload(add(header, 104)), shl(224, 0xffffffff)) // 32 + 72
        }
    }

    /// @dev Submits the headers after the current tip up to `to`, a chunk at a time.
    function _advance(
        bytes memory headers,
        uint256 to
    ) internal {
        for (uint256 from = prism.getLatestBlockHeight() + 1; from <= to; from += CHUNK) {
            uint256 tip = from + CHUNK - 1 < to ? from + CHUNK - 1 : to;
            prism.submit(from, _slice(headers, from - ANCHOR_HEIGHT, tip - from + 1));
        }
        assertEq(prism.getLatestBlockHeight(), to);
    }

    function _output(
        uint8 confirmations
    ) internal view returns (MandateOutput memory) {
        return MandateOutput({
            oracle: bytes32(uint256(uint160(address(this)))),
            settler: bytes32(uint256(uint160(address(oracle)))),
            chainId: block.chainid,
            token: bytes32(bytes.concat(BITCOIN_AS_TOKEN, bytes1(confirmations), bytes1(0x01))),
            amount: AMOUNT,
            recipient: keccak256("recipient"),
            callbackData: hex"",
            context: abi.encodePacked(bytes1(0xB0), WINDOW, bytes32(uint256(uint160(user))), MULTIPLIER)
        });
    }

    function _claimAndPassTheDeadline(
        MandateOutput memory output
    ) internal {
        vm.prank(claimant);
        oracle.claim(solver, orderId, output, FILL_DEADLINE);
        vm.warp(FILL_DEADLINE + 1);
    }

    function _status(
        MandateOutput memory output
    ) internal view returns (BitcoinOracle.Status status) {
        (,,,, status) = oracle._claimedOrder(orderId, oracle.outputIdentifier(output));
    }

    /// @notice 8 blocks past the window for 1 confirmation, 9 for 6.
    function test_timeout_height() external {
        uint8[2] memory confirmations = [1, 6];
        uint8[2] memory margins = [8, 9];
        bytes memory headers = _deploy();

        for (uint256 i; i < confirmations.length; ++i) {
            uint256 snapshot = vm.snapshotState();
            MandateOutput memory output = _output(confirmations[i]);
            _claimAndPassTheDeadline(output);

            _advance(headers, WINDOW_END + margins[i] - 1);
            vm.expectRevert(BitcoinOracle.TooEarly.selector);
            oracle.attestNotFilled(orderId, output, FILL_DEADLINE);

            _advance(headers, WINDOW_END + margins[i]);
            oracle.attestNotFilled(orderId, output, FILL_DEADLINE);
            assertEq(uint8(_status(output)), uint8(BitcoinOracle.Status.Closed));
            assertEq(token.balanceOf(user), BOND);

            vm.revertToState(snapshot);
        }
    }

    /// @notice BtcPrism returns the hash of the last block of the window until its head is 2016 blocks above it. The
    /// bond is forfeited to the bond recipient on both sides of that height.
    function test_bond_destination_at_the_depth_the_light_client_serves() external {
        bytes memory headers = _deploy();
        MandateOutput memory output = _output(1);
        _claimAndPassTheDeadline(output);

        _advance(headers, WINDOW_END + 2016);
        assertEq(prism.getBlockHash(WINDOW_END), _hash(_slice(headers, WINDOW_END - ANCHOR_HEIGHT, 1)));

        uint256 snapshot = vm.snapshotState();
        oracle.attestNotFilled(orderId, output, FILL_DEADLINE);
        assertEq(token.balanceOf(user), BOND);
        assertEq(token.balanceOf(claimant), 0);
        vm.revertToState(snapshot);

        _advance(headers, WINDOW_END + 2017);
        assertEq(prism.getBlockHash(WINDOW_END), bytes32(0));
        oracle.attestNotFilled(orderId, output, FILL_DEADLINE);
        assertEq(token.balanceOf(user), BOND);
        assertEq(token.balanceOf(claimant), 0);
    }
}
