// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Test } from "forge-std/Test.sol";

import { BitcoinOracle } from "src/integrations/oracles/bitcoin/BitcoinOracle.sol";
import { BtcTxProof } from "src/integrations/oracles/bitcoin/external/interfaces/BtcStructs.sol";
import { IBtcPrism } from "src/integrations/oracles/bitcoin/external/interfaces/IBtcPrism.sol";
import { ScriptMismatch } from "src/integrations/oracles/bitcoin/external/library/BtcProof.sol";
import { BtcScript } from "src/integrations/oracles/bitcoin/external/library/BtcScript.sol";

import { BtcProofHarness } from "./BtcProofHarness.sol";

/// @notice Hands BtcScript calldata, as the oracle does.
contract BtcScriptHarness {
    function embedOpReturn(
        bytes calldata data
    ) external pure returns (bytes memory) {
        return BtcScript.embedOpReturn(data);
    }
}

/// @notice Opens the payment check of the oracle: the check that compares the data output.
contract BitcoinOraclePaymentHarness is BitcoinOracle {
    constructor(
        address lightClient
    ) BitcoinOracle(lightClient, address(0)) { }

    function validateUnderlyingPayment(
        uint256 minConfirmations,
        uint256 blockNum,
        BtcTxProof calldata inclusionProof,
        uint256 txOutIndex,
        bytes memory outputScript,
        bytes calldata embeddedData
    ) external view returns (uint256 sats) {
        return _validateUnderlyingPayment(
            minConfirmations, blockNum, inclusionProof, txOutIndex, outputScript, embeddedData
        );
    }
}

/**
 * @notice The data output BtcScript.embedOpReturn expects, against what Bitcoin puts on chain.
 * @dev Bitcoin writes the length after OP_PUSHDATA2 and OP_PUSHDATA4 in little-endian: the lowest byte first.
 */
contract BtcScriptTest is Test {
    string constant PUSHDATA2_VECTOR =
        "/test/oracle/bitcoin/vectors/btcproof/real/outscript_opreturn_pushdata2_813.json";

    BtcScriptHarness h;

    function setUp() external {
        h = new BtcScriptHarness();
    }

    /// @dev Mainnet transaction 7604…279b at height 978350: OP_RETURN OP_PUSHDATA2 with 809 bytes of data.
    function test_embed_op_return_matches_mainnet_pushdata2_output() external view {
        string memory j = vm.readFile(string.concat(vm.projectRoot(), PUSHDATA2_VECTOR));
        bytes memory script = vm.parseJsonBytes(j, ".outputs[0].script");
        assertEq(script.length, 813);

        // OP_RETURN (1) | OP_PUSHDATA2 (1) | length (2) | data
        bytes memory data = new bytes(script.length - 4);
        for (uint256 i; i < data.length; ++i) {
            data[i] = script[i + 4];
        }

        assertEq(h.embedOpReturn(data), script);
    }

    function test_embed_op_return_push_prefixes() external view {
        _assertPrefix(0, hex"6a00");
        _assertPrefix(1, hex"6a01");
        _assertPrefix(75, hex"6a4b");
        _assertPrefix(76, hex"6a4c4c");
        _assertPrefix(255, hex"6a4cff");
        _assertPrefix(256, hex"6a4d0001");
        _assertPrefix(300, hex"6a4d2c01");
        _assertPrefix(65_535, hex"6a4dffff");
        _assertPrefix(65_536, hex"6a4e00000100");
        _assertPrefix(70_000, hex"6a4e70110100");
    }

    /// @dev Reads the script back the way a Bitcoin script interpreter does and compares with what was embedded.
    function test_fuzz_embed_op_return_reads_back(
        uint256 length,
        bytes32 seed
    ) external view {
        length = bound(length, 1, 70_000);
        bytes memory data = _data(length, seed);

        bytes memory script = h.embedOpReturn(data);

        assertEq(uint8(script[0]), 0x6a);
        uint256 opcode = uint8(script[1]);
        uint256 pushed;
        uint256 offset;
        if (opcode <= 75) {
            (pushed, offset) = (opcode, 2);
        } else if (opcode == 0x4c) {
            (pushed, offset) = (uint8(script[2]), 3);
        } else if (opcode == 0x4d) {
            (pushed, offset) = (uint256(uint8(script[2])) | (uint256(uint8(script[3])) << 8), 4);
        } else {
            assertEq(opcode, 0x4e);
            pushed = uint256(uint8(script[2])) | (uint256(uint8(script[3])) << 8) | (uint256(uint8(script[4])) << 16)
                | (uint256(uint8(script[5])) << 24);
            offset = 6;
        }

        assertEq(pushed, length, "pushed length");
        assertEq(script.length, offset + length, "script length");
        // The shortest push that fits has to be used.
        uint256 shortest = length <= 75 ? length : length <= 255 ? 0x4c : length <= 65_535 ? 0x4d : 0x4e;
        assertEq(opcode, shortest, "opcode");

        bytes32 tail;
        assembly ("memory-safe") {
            tail := keccak256(add(add(script, 0x20), offset), length)
        }
        assertEq(tail, keccak256(data), "data");
    }

    // --- Through the oracle --- //

    uint256 constant PAYMENT_HEIGHT = 900_000;
    uint256 constant PAYMENT_SATS = 100_000;
    bytes constant PAYMENT_SCRIPT = hex"00141111111111111111111111111111111111111111";

    /// @dev A payment followed by a data output of 300 bytes, pushed with OP_PUSHDATA2, is proven.
    function test_oracle_accepts_payment_with_pushdata2_data_output() external {
        bytes memory data = _data(300, "pushdata2");
        // OP_RETURN | OP_PUSHDATA2 | 300 as Bitcoin writes it | data
        bytes memory dataScript = bytes.concat(hex"6a4d2c01", data);
        (BitcoinOraclePaymentHarness oracle, BtcTxProof memory proof) = _minePayment(dataScript);

        uint256 sats = oracle.validateUnderlyingPayment(1, PAYMENT_HEIGHT, proof, 0, PAYMENT_SCRIPT, data);

        assertEq(sats, PAYMENT_SATS);
    }

    /// @dev The same payment with the length written highest byte first is not a push of the data: it is refused.
    function test_oracle_rejects_big_endian_pushdata2_length() external {
        bytes memory data = _data(300, "pushdata2");
        bytes memory dataScript = bytes.concat(hex"6a4d012c", data);
        (BitcoinOraclePaymentHarness oracle, BtcTxProof memory proof) = _minePayment(dataScript);

        vm.expectRevert(abi.encodeWithSelector(ScriptMismatch.selector, bytes.concat(hex"6a4d2c01", data), dataScript));
        oracle.validateUnderlyingPayment(1, PAYMENT_HEIGHT, proof, 0, PAYMENT_SCRIPT, data);
    }

    /// @dev A data output of 70,000 bytes, pushed with OP_PUSHDATA4, is proven.
    function test_oracle_accepts_payment_with_pushdata4_data_output() external {
        bytes memory data = _data(70_000, "pushdata4");
        // OP_RETURN | OP_PUSHDATA4 | 70,000 as Bitcoin writes it | data
        bytes memory dataScript = bytes.concat(hex"6a4e70110100", data);
        (BitcoinOraclePaymentHarness oracle, BtcTxProof memory proof) = _minePayment(dataScript);

        uint256 sats = oracle.validateUnderlyingPayment(1, PAYMENT_HEIGHT, proof, 0, PAYMENT_SCRIPT, data);

        assertEq(sats, PAYMENT_SATS);
    }

    /**
     * @dev A block of 1 transaction that pays PAYMENT_SATS to PAYMENT_SCRIPT, followed by an output with dataScript,
     * and an oracle whose light client has that block as its head. The header carries no work: the light client is
     * what checks it, and it is mocked.
     */
    function _minePayment(
        bytes memory dataScript
    ) internal returns (BitcoinOraclePaymentHarness oracle, BtcTxProof memory proof) {
        bytes memory rawTx = bytes.concat(
            hex"02000000", // version
            hex"01", // 1 input
            bytes32(uint256(0xbeef)), // previous transaction
            hex"00000000", // previous output
            hex"00", // no signature script
            hex"fdffffff", // sequence
            hex"02", // 2 outputs
            hex"a086010000000000", // 100,000 sats
            bytes1(uint8(PAYMENT_SCRIPT.length)),
            PAYMENT_SCRIPT,
            hex"0000000000000000", // 0 sats
            _compactSize(dataScript.length),
            dataScript,
            hex"00000000" // locktime
        );

        BtcProofHarness p = new BtcProofHarness();
        bytes32 txId = p.txId(rawTx);
        bytes memory header = bytes.concat(
            hex"00000020", // version
            bytes32(0), // previous block
            p.txMerkleRoot(txId, 0, ""), // the only transaction is the root
            hex"00000000", // time
            hex"ffff001d", // bits
            hex"00000000" // nonce
        );

        address lightClient = makeAddr("lightClient");
        vm.mockCall(lightClient, abi.encodeCall(IBtcPrism.getLatestBlockHeight, ()), abi.encode(PAYMENT_HEIGHT));
        vm.mockCall(
            lightClient, abi.encodeCall(IBtcPrism.getBlockHash, (PAYMENT_HEIGHT)), abi.encode(p.blockHash(header))
        );

        oracle = new BitcoinOraclePaymentHarness(lightClient);
        proof = BtcTxProof({ blockHeader: header, txId: txId, txIndex: 0, txMerkleProof: "", rawTx: rawTx });
    }

    /// @dev Bitcoin's variable length integer, for the length of an output script.
    function _compactSize(
        uint256 length
    ) internal pure returns (bytes memory) {
        if (length < 0xfd) return bytes.concat(bytes1(uint8(length)));
        if (length <= 0xffff) return bytes.concat(hex"fd", bytes1(uint8(length)), bytes1(uint8(length >> 8)));
        return bytes.concat(
            hex"fe",
            bytes1(uint8(length)),
            bytes1(uint8(length >> 8)),
            bytes1(uint8(length >> 16)),
            bytes1(uint8(length >> 24))
        );
    }

    function _assertPrefix(
        uint256 length,
        bytes memory prefix
    ) internal view {
        bytes memory data = _data(length, bytes32(length));
        assertEq(h.embedOpReturn(data), bytes.concat(prefix, data), vm.toString(length));
    }

    /// @dev length bytes that are not all equal.
    function _data(
        uint256 length,
        bytes32 seed
    ) internal pure returns (bytes memory data) {
        data = new bytes(length);
        for (uint256 i; i < length; i += 32) {
            bytes32 word = keccak256(abi.encode(seed, i));
            assembly ("memory-safe") {
                mstore(add(add(data, 0x20), i), word)
            }
        }
    }
}
