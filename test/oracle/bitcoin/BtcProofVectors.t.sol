// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Test } from "forge-std/Test.sol";

import { BtcTxProof } from "src/integrations/oracles/bitcoin/external/interfaces/BtcStructs.sol";
import {
    BlockHashMismatch,
    InvalidFormat,
    InvalidMerkleNodePair,
    TxIDMismatch,
    TxIndexNot0,
    TxMerkleRootMismatch
} from "src/integrations/oracles/bitcoin/external/library/BtcProof.sol";

import { BtcProofHarness } from "./BtcProofHarness.sol";

/**
 * @notice Golden vectors for BtcProof: Bitcoin mainnet transactions with their blocks, and cases built from them.
 *
 * @dev Every expected value comes from the files in DIR, never from BtcProof. fetch_vectors.py next to this file
 * writes them: it fetches each transaction and block from public explorers and refuses to write a vector unless its
 * own double SHA-256, witness stripping and Merkle tree agree with the block header.
 * - real/: 33 confirmed transactions, among them the 5 of 64 bytes that bitcoin/bips lists for mainnet
 *   (bip-0053/64byte-tx-mainnet.txt).
 * - derived.json: the same data rearranged into attacks and single corruptions of a proof. The error a corrupted
 *   proof has to fail with is stated by hand in fetch_vectors.py.
 * - synthetic.json: constructed cases, and a few real byte strings again. Their expectations follow the rules of
 *   BtcProof as written down in fetch_vectors.py: a second implementation, not chain data.
 * - blocks/: every transaction id of one block.
 *
 * Byte orders in the files are those of BtcTxProof: transaction ids, block hashes and siblings as explorers print
 * them, headers, transactions and scripts as serialized.
 */
contract BtcProofVectorsTest is Test {
    string constant DIR = "test/oracle/bitcoin/vectors/btcproof/";

    /// @dev The number of vectors of each kind, so that a shorter index cannot quietly drop some.
    uint256 constant REAL = 33;
    uint256 constant DERIVED = 17;
    uint256 constant SYNTHETIC = 89;

    BtcProofHarness h;

    function setUp() public {
        h = new BtcProofHarness();
    }

    /**
     * @dev Revert data for a rejection as the vectors name it.
     * - version: the transaction version is not 1 to 3.
     * - length: the transaction is longer or shorter than its inputs, outputs and locktime.
     * - length64: the transaction is 64 bytes. Refused by the proof, not by readOutput.
     * - index: there is no such output. As an array access out of bounds.
     */
    function _rejection(
        string memory reason
    ) internal pure returns (bytes memory) {
        if (_eq(reason, "version") || _eq(reason, "length") || _eq(reason, "length64")) {
            return abi.encodePacked(InvalidFormat.selector);
        }
        if (_eq(reason, "index")) return abi.encodeWithSignature("Panic(uint256)", 0x32);
        revert(string.concat("unknown rejection: ", reason));
    }

    // --- Real vectors --- //

    function test_real_header_hash_and_root() external {
        string[] memory names = _names(".real");
        assertEq(names.length, REAL);
        for (uint256 i; i < names.length; ++i) {
            string memory j = _real(names[i]);
            bytes memory header = vm.parseJsonBytes(j, ".blockHeader");
            assertEq(h.blockHash(header), vm.parseJsonBytes32(j, ".blockHash"), names[i]);
            assertEq(h.blockTxMerkleRoot(header), _rev(vm.parseJsonBytes32(j, ".merkleRoot")), names[i]);
        }
    }

    /// @dev The id is the hash of the transaction without its witness. With it, the hash is another.
    function test_real_txid() external {
        string[] memory names = _names(".real");
        for (uint256 i; i < names.length; ++i) {
            string memory j = _real(names[i]);
            bytes32 id = vm.parseJsonBytes32(j, ".txId");
            assertEq(h.txId(vm.parseJsonBytes(j, ".rawTx")), id, names[i]);
            if (vm.parseJsonBool(j, ".segwit") && vm.parseJsonBool(j, ".hasFullTx")) {
                bytes32 wtxid = h.txId(vm.parseJsonBytes(j, ".fullTx"));
                assertEq(wtxid, vm.parseJsonBytes32(j, ".wtxid"), names[i]);
                assertTrue(wtxid != id, names[i]);
            }
        }
    }

    /// @dev Depths 0, 1 and 10 to 12, first, middle and last positions, and a last node paired with itself.
    function test_real_merkle_root() external {
        string[] memory names = _names(".real");
        for (uint256 i; i < names.length; ++i) {
            string memory j = _real(names[i]);
            bytes32 root = h.txMerkleRoot(
                vm.parseJsonBytes32(j, ".txId"), vm.parseJsonUint(j, ".txIndex"), vm.parseJsonBytes(j, ".txMerkleProof")
            );
            assertEq(root, _rev(vm.parseJsonBytes32(j, ".merkleRoot")), names[i]);
        }
    }

    function test_real_read_output() external {
        string[] memory names = _names(".real");
        for (uint256 i; i < names.length; ++i) {
            _checkReadOutput(_real(names[i]), names[i]);
        }
    }

    function _checkReadOutput(
        string memory j,
        string memory name
    ) internal {
        bytes memory raw = vm.parseJsonBytes(j, ".rawTx");
        uint256[] memory ixs = vm.parseJsonUintArray(j, ".outputIndexes");
        // readOutput has no rule on 64 bytes: such a transaction is read here and refused by the proof.
        if (_rejectedFor(j, "version")) {
            _expectRevert(abi.encodeCall(h.readOutput, (raw, ixs[0])), _rejection("version"), name);
            return;
        }
        uint256 nOutputs = vm.parseJsonUint(j, ".nOutputs");
        for (uint256 k; k < ixs.length; ++k) {
            string memory o = string.concat(".outputs[", vm.toString(k), "]");
            (uint256 sats, bytes memory script, bytes memory next, uint256 n) = h.readOutput(raw, ixs[k]);
            assertEq(sats, vm.parseJsonUint(j, string.concat(o, ".value")), name);
            assertEq(script, vm.parseJsonBytes(j, string.concat(o, ".script")), name);
            assertEq(n, nOutputs, name);
            if (_hasNext(j, o)) {
                assertEq(next, vm.parseJsonBytes(j, string.concat(o, ".nextScript")), name);
            } else {
                assertEq(ixs[k] + 1, nOutputs, name);
                assertEq(next.length, 0, name);
            }
        }
        _expectRevert(abi.encodeCall(h.readOutput, (raw, nOutputs)), _rejection("index"), name);
    }

    /// @dev The whole proof: header, Merkle path, id, format and output. A version outside 1 to 3 and a transaction
    /// of 64 bytes are confirmed transactions with a valid path, and are refused.
    function test_real_validate() external {
        string[] memory names = _names(".real");
        for (uint256 i; i < names.length; ++i) {
            _checkValidate(_real(names[i]), names[i]);
        }
    }

    function _checkValidate(
        string memory j,
        string memory name
    ) internal {
        BtcTxProof memory proof = _proof(j, "");
        bytes32 blockHash = vm.parseJsonBytes32(j, ".blockHash");
        uint256[] memory ixs = vm.parseJsonUintArray(j, ".outputIndexes");
        if (_eq(vm.parseJsonString(j, ".expect"), "reject_format")) {
            bytes memory rejection = _rejection(vm.parseJsonString(j, ".rejectReason"));
            _expectRevert(abi.encodeCall(h.validateTx, (blockHash, proof, ixs[0])), rejection, name);
            _expectRevert(abi.encodeCall(h.validateTxData, (blockHash, proof, ixs[0])), rejection, name);
            return;
        }
        for (uint256 k; k < ixs.length; ++k) {
            string memory o = string.concat(".outputs[", vm.toString(k), "]");
            (uint256 sats, bytes memory script) = h.validateTx(blockHash, proof, ixs[k]);
            assertEq(sats, vm.parseJsonUint(j, string.concat(o, ".value")), name);
            assertEq(script, vm.parseJsonBytes(j, string.concat(o, ".script")), name);
            if (_hasNext(j, o)) {
                _checkValidateData(j, o, blockHash, proof, ixs[k], name);
            } else {
                _expectRevert(abi.encodeCall(h.validateTxData, (blockHash, proof, ixs[k])), _rejection("index"), name);
            }
        }
    }

    /// @dev validateTxData returns the output validateTx returns, and the script of the output after it.
    function _checkValidateData(
        string memory j,
        string memory o,
        bytes32 blockHash,
        BtcTxProof memory proof,
        uint256 ix,
        string memory name
    ) internal {
        (uint256 sats, bytes memory script, bytes memory next) = h.validateTxData(blockHash, proof, ix);
        assertEq(sats, vm.parseJsonUint(j, string.concat(o, ".value")), name);
        assertEq(script, vm.parseJsonBytes(j, string.concat(o, ".script")), name);
        assertEq(next, vm.parseJsonBytes(j, string.concat(o, ".nextScript")), name);
    }

    /// @dev parseBitcoinTx, which the proof of an ordinal still uses, reads the same transactions. It has no rule on
    /// 64 bytes either.
    function test_real_parse() external {
        string[] memory names = _names(".real");
        for (uint256 i; i < names.length; ++i) {
            string memory j = _real(names[i]);
            (bool valid, uint32 version, uint256 nIn, uint256 nOut, uint32 locktime) =
                h.parse(vm.parseJsonBytes(j, ".rawTx"));
            if (_rejectedFor(j, "version")) {
                assertFalse(valid, names[i]);
                continue;
            }
            assertTrue(valid, names[i]);
            assertEq(version, vm.parseJsonUint(j, ".version"), names[i]);
            assertEq(nIn, vm.parseJsonUint(j, ".nInputs"), names[i]);
            assertEq(nOut, vm.parseJsonUint(j, ".nOutputs"), names[i]);
            assertEq(locktime, vm.parseJsonUint(j, ".locktime"), names[i]);
        }
    }

    // --- Derived vectors: real data rearranged into attacks and corrupted proofs --- //

    function test_derived() external {
        string memory d = vm.readFile(string.concat(DIR, "derived.json"));
        string[] memory names = _names(".derived");
        assertEq(names.length, DERIVED);
        assertFalse(_has(d, string.concat(".vectors[", vm.toString(DERIVED), "]")));
        for (uint256 i; i < names.length; ++i) {
            string memory v = string.concat(".vectors[", vm.toString(i), "]");
            assertEq(vm.parseJsonString(d, string.concat(v, ".name")), names[i]);
            _checkDerived(d, v, names[i]);
        }
    }

    function _checkDerived(
        string memory d,
        string memory v,
        string memory name
    ) internal {
        string memory err = _has(d, string.concat(v, ".error")) ? vm.parseJsonString(d, string.concat(v, ".error")) : "";
        BtcTxProof memory proof = _proof(d, v);
        bytes memory root = abi.encodeCall(h.txMerkleRoot, (proof.txId, proof.txIndex, proof.txMerkleProof));

        if (_eq(err, "InvalidMerkleNodePair")) {
            // A confirmed transaction of 64 bytes as 2 nodes: the path reaches the root of the block, 1 level too deep.
            _expectRevert(
                root,
                abi.encodeWithSelector(
                    InvalidMerkleNodePair.selector,
                    vm.parseJsonUint(d, string.concat(v, ".errorArgs[0]")),
                    vm.parseJsonBytes32(d, string.concat(v, ".errorArgs[1]")),
                    vm.parseJsonBytes32(d, string.concat(v, ".errorArgs[2]"))
                ),
                name
            );
        } else if (_eq(vm.parseJsonString(d, string.concat(v, ".expect")), "accept_root")) {
            // The last transaction of an odd level is also proven 1 position further on, where its copy is.
            assertEq(_ok(root), _headerRoot(proof.blockHeader), name);
        } else if (_eq(err, "reader_rejects_64_bytes")) {
            // 2 nodes of the tree as a transaction: the path and the id both hold, 1 level too high. These 64 bytes
            // happen to start with no version that is read, so they would be refused without the rule on 64 bytes
            // too. That rule alone is what refuses the real transactions of 64 bytes in test_real_validate.
            assertEq(_ok(root), _headerRoot(proof.blockHeader), name);
            assertEq(h.txId(proof.rawTx), proof.txId, name);
            _expectRevert(
                abi.encodeCall(h.validateTx, (vm.parseJsonBytes32(d, string.concat(v, ".blockHash")), proof, 0)),
                _rejection("length64"),
                name
            );
        } else {
            uint256 ix = vm.parseJsonUint(d, string.concat(v, ".outputIndex"));
            bytes32 blockHash = vm.parseJsonBytes32(d, string.concat(v, ".blockHash"));
            _expectRevert(
                _has(d, string.concat(v, ".call"))
                    ? abi.encodeCall(h.validateTxData, (blockHash, proof, ix))
                    : abi.encodeCall(h.validateTx, (blockHash, proof, ix)),
                _derivedRevert(d, v, err),
                name
            );
        }
    }

    function _derivedRevert(
        string memory d,
        string memory v,
        string memory err
    ) internal pure returns (bytes memory) {
        if (_eq(err, "TxMerkleRootMismatch")) return abi.encodePacked(TxMerkleRootMismatch.selector);
        if (_eq(err, "BlockHashMismatch")) return abi.encodePacked(BlockHashMismatch.selector);
        if (_eq(err, "TxIDMismatch")) return abi.encodePacked(TxIDMismatch.selector);
        if (_eq(err, "TxIndexNot0")) {
            return abi.encodeWithSelector(TxIndexNot0.selector, vm.parseJsonUint(d, string.concat(v, ".errorArgs[0]")));
        }
        if (_eq(err, "reader_index")) return _rejection("index");
        // Any revert: a header of 79 bytes.
        if (_eq(err, "revert_any")) return "";
        revert(string.concat("unknown error: ", err));
    }

    // --- Synthetic vectors --- //

    /// @dev 64 bytes that are, or just are not, a transaction: as the predicate sees them and as a pair of nodes met
    /// on either side of a path.
    function test_synthetic_pair64() external {
        string memory s = vm.readFile(string.concat(DIR, "synthetic.json"));
        string[] memory names = _names(".synthetic");
        assertEq(names.length, SYNTHETIC);
        assertFalse(_has(s, string.concat(".vectors[", vm.toString(SYNTHETIC), "]")));
        for (uint256 i; i < names.length; ++i) {
            string memory v = string.concat(".vectors[", vm.toString(i), "]");
            assertEq(vm.parseJsonString(s, string.concat(v, ".name")), names[i]);
            string memory group = vm.parseJsonString(s, string.concat(v, ".group"));
            // Every vector is of 1 of the 2 groups: the other is test_synthetic_read_output's.
            if (_eq(group, "pair64")) _checkPair64(s, v, names[i]);
            else assertEq(group, "reader", names[i]);
        }
    }

    function _checkPair64(
        string memory s,
        string memory v,
        string memory name
    ) internal {
        bytes memory pair = vm.parseJsonBytes(s, string.concat(v, ".pair"));
        bool isTransaction = vm.parseJsonBool(s, string.concat(v, ".isTx64"));
        assertEq(h.isTransaction64(pair), isTransaction, name);

        bytes32 left;
        bytes32 right;
        assembly ("memory-safe") {
            left := mload(add(pair, 0x20))
            right := mload(add(pair, 0x40))
        }
        // The proven node on the left, at index 0, and on the right, at index 1.
        bytes memory atLeft = abi.encodeCall(h.txMerkleRoot, (_rev(left), 0, abi.encode(_rev(right))));
        bytes memory atRight = abi.encodeCall(h.txMerkleRoot, (_rev(right), 1, abi.encode(_rev(left))));
        if (isTransaction) {
            _expectRevert(atLeft, abi.encodeWithSelector(InvalidMerkleNodePair.selector, 0, left, right), name);
            _expectRevert(atRight, abi.encodeWithSelector(InvalidMerkleNodePair.selector, 1, right, left), name);
        } else {
            bytes32 root = _rev(vm.parseJsonBytes32(s, string.concat(v, ".rootIfAccepted")));
            assertEq(_ok(atLeft), root, name);
            assertEq(_ok(atRight), root, name);
        }
    }

    function test_synthetic_read_output() external {
        string memory s = vm.readFile(string.concat(DIR, "synthetic.json"));
        string[] memory names = _names(".synthetic");
        for (uint256 i; i < names.length; ++i) {
            string memory v = string.concat(".vectors[", vm.toString(i), "]");
            if (_eq(vm.parseJsonString(s, string.concat(v, ".group")), "reader")) {
                _checkSyntheticOutput(s, v, names[i]);
            }
        }
    }

    function _checkSyntheticOutput(
        string memory s,
        string memory v,
        string memory name
    ) internal {
        string memory expect = vm.parseJsonString(s, string.concat(v, ".expect"));
        bytes memory raw = vm.parseJsonBytes(s, string.concat(v, ".rawTx"));
        uint256 ix = vm.parseJsonUint(s, string.concat(v, ".outputIndex"));
        // "decision": a count that takes more bytes than it needs. It is read as parseBitcoinTx reads it.
        if (_eq(expect, "accept") || _eq(expect, "decision")) {
            (uint256 sats, bytes memory script, bytes memory next,) = h.readOutput(raw, ix);
            assertEq(sats, vm.parseJsonUint(s, string.concat(v, ".value")), name);
            assertEq(script, vm.parseJsonBytes(s, string.concat(v, ".script")), name);
            if (_hasNext(s, v)) assertEq(next, vm.parseJsonBytes(s, string.concat(v, ".nextScript")), name);
            (bool valid,,,,) = h.parse(raw);
            assertTrue(valid, name);
        } else if (_eq(expect, "length64")) {
            // readOutput has no rule on 64 bytes: such a transaction is read here and refused by the proof.
            (,,, uint256 nOutputs) = h.readOutput(raw, ix);
            assertEq(nOutputs, 1, name);
        } else {
            // "reject_any": a transaction with its witness, which is no transaction to the reader. Any revert.
            _expectRevert(
                abi.encodeCall(h.readOutput, (raw, ix)),
                _eq(expect, "reject_any") ? bytes("") : _rejection(expect),
                name
            );
        }
    }

    // --- Whole block: every position of a block of 428 transactions --- //

    /// @dev The tree is built here level by level from the ids of the block, which is not how a path is folded. Its
    /// root is the header's, and the path of every transaction is then handed to the library. 3 of its levels have
    /// an odd number of nodes.
    function test_sweep_block() external {
        string memory index = vm.readFile(string.concat(DIR, "index.json"));
        bytes memory header = vm.parseJsonBytes(index, ".sweep.blockHeader");
        assertEq(h.blockHash(header), vm.parseJsonBytes32(index, ".sweep.blockHash"));

        (bytes32[][] memory levels, uint256 depth) =
            _tree(vm.readFileBinary(string.concat(DIR, vm.parseJsonString(index, ".sweep.file"))));
        uint256 n = levels[0].length;
        assertEq(n, vm.parseJsonUint(index, ".sweep.txCount"));
        bytes32 root = h.blockTxMerkleRoot(header);
        assertEq(levels[depth][0], root);

        for (uint256 i; i < n; ++i) {
            assertEq(h.txMerkleRoot(_rev(levels[0][i]), i, _path(levels, depth, i)), root);
        }
    }

    /// @dev Every level of the Merkle tree over ids of 32 bytes each, as explorers print them.
    function _tree(
        bytes memory ids
    ) internal pure returns (bytes32[][] memory levels, uint256 depth) {
        levels = new bytes32[][](32);
        levels[0] = new bytes32[](ids.length / 32);
        for (uint256 i; i < levels[0].length; ++i) {
            bytes32 id;
            assembly ("memory-safe") {
                id := mload(add(add(ids, 0x20), mul(i, 0x20)))
            }
            levels[0][i] = _rev(id);
        }
        while (levels[depth].length > 1) {
            bytes32[] memory nodes = levels[depth];
            bytes32[] memory parents = new bytes32[]((nodes.length + 1) / 2);
            for (uint256 i; i < parents.length; ++i) {
                // The last node of an odd level is paired with itself.
                bytes32 right = 2 * i + 1 < nodes.length ? nodes[2 * i + 1] : nodes[2 * i];
                parents[i] = sha256(abi.encodePacked(sha256(abi.encodePacked(nodes[2 * i], right))));
            }
            levels[++depth] = parents;
        }
    }

    /// @dev The siblings of leaf `position`, as BtcTxProof takes them.
    function _path(
        bytes32[][] memory levels,
        uint256 depth,
        uint256 position
    ) internal pure returns (bytes memory siblings) {
        for (uint256 level; level < depth; ++level) {
            uint256 sibling = position ^ 1;
            siblings = bytes.concat(
                siblings, _rev(sibling < levels[level].length ? levels[level][sibling] : levels[level][position])
            );
            position >>= 1;
        }
    }

    // --- Helpers --- //

    function _names(
        string memory key
    ) internal view returns (string[] memory) {
        return vm.parseJsonStringArray(vm.readFile(string.concat(DIR, "index.json")), key);
    }

    function _real(
        string memory name
    ) internal view returns (string memory) {
        return vm.readFile(string.concat(DIR, "real/", name, ".json"));
    }

    /// @dev The proof at `key` of a vector file. `key` is empty for a file that is 1 vector.
    function _proof(
        string memory json,
        string memory key
    ) internal view returns (BtcTxProof memory) {
        return BtcTxProof({
            blockHeader: vm.parseJsonBytes(json, string.concat(key, ".blockHeader")),
            txId: vm.parseJsonBytes32(json, string.concat(key, ".txId")),
            txIndex: vm.parseJsonUint(json, string.concat(key, ".txIndex")),
            txMerkleProof: vm.parseJsonBytes(json, string.concat(key, ".txMerkleProof")),
            rawTx: _has(json, string.concat(key, ".rawTx"))
                ? vm.parseJsonBytes(json, string.concat(key, ".rawTx"))
                : bytes("")
        });
    }

    /// @dev Bytes 36 to 67 of a header, read here and not by the library.
    function _headerRoot(
        bytes memory header
    ) internal pure returns (bytes32 root) {
        require(header.length == 80);
        assembly ("memory-safe") {
            root := mload(add(header, 68)) // 32 + 36
        }
    }

    function _rejectedFor(
        string memory j,
        string memory reason
    ) internal view returns (bool) {
        return _has(j, ".rejectReason") && _eq(vm.parseJsonString(j, ".rejectReason"), reason);
    }

    function _hasNext(
        string memory j,
        string memory output
    ) internal view returns (bool) {
        string memory key = string.concat(output, ".hasNext");
        return _has(j, key) && vm.parseJsonBool(j, key);
    }

    /// @dev vm.keyExistsJson, called by its signature: older versions of forge-std do not declare it.
    function _has(
        string memory json,
        string memory key
    ) internal view returns (bool) {
        (bool ok, bytes memory result) =
            address(vm).staticcall(abi.encodeWithSignature("keyExistsJson(string,string)", json, key));
        require(ok, "keyExistsJson");
        return abi.decode(result, (bool));
    }

    /// @dev Calls the harness and requires a revert. `expected` empty: any revert. 4 bytes: that selector. Otherwise
    /// that revert data.
    function _expectRevert(
        bytes memory call,
        bytes memory expected,
        string memory name
    ) internal {
        (bool ok, bytes memory data) = address(h).staticcall(call);
        assertFalse(ok, string.concat(name, ": expected a revert"));
        if (expected.length == 0) return;
        if (expected.length == 4) assertEq(bytes4(data), bytes4(expected), name);
        else assertEq(data, expected, name);
    }

    function _ok(
        bytes memory call
    ) internal returns (bytes32) {
        (bool ok, bytes memory result) = address(h).staticcall(call);
        assertTrue(ok, "unexpected revert");
        return abi.decode(result, (bytes32));
    }

    function _rev(
        bytes32 x
    ) internal pure returns (bytes32 reversed) {
        for (uint256 i; i < 32; ++i) {
            reversed |= bytes32(uint256(uint8(x[i])) << (8 * i));
        }
    }

    function _eq(
        string memory a,
        string memory b
    ) internal pure returns (bool) {
        return keccak256(bytes(a)) == keccak256(bytes(b));
    }
}
