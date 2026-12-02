// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

import { Endian } from "../Endian.sol";
import { BitcoinTx, BitcoinTxIn, BitcoinTxOut, BtcTxProof } from "../interfaces/BtcStructs.sol";

// Vendored from https://github.com/catalystsystem/bitcoinprism-evm: src/library/BtcProof.sol at
// ae79b558a7801235dfcef91db431082f67073ca5, formatted with this repository's forge fmt. Change it there first, then
// vendor the new revision.

error TxMerkleRootMismatch(bytes32 blockTxRoot, bytes32 txRoot);
error ScriptMismatch(bytes expected, bytes actual);
error AmountMismatch(uint256 txoSats, uint256 expected);
error TxIDMismatch(bytes32 rawTxId, bytes32 txProofId);
error BlockHashMismatch(bytes32 blockHeader, bytes32 givenBlockHash);

error InvalidTxInHash(uint256 expected, uint256 actual);
error InvalidTxInIndex(uint32 expected, uint32 actual);

error TxIndexNot0(uint256 index);
error InvalidFormat();

error InvalidMerkleNodePair(uint256, bytes32, bytes32);

// BtcProof provides functions to prove things about Bitcoin transactions.
// Verifies merkle inclusion proofs, transaction IDs, and payment details.
library BtcProof {
    /// @dev The most a transaction output can hold: 21 million BTC, in sats.
    uint256 private constant MAX_MONEY = 21_000_000 * 100_000_000;

    /**
     * @dev Validates that a given transaction appears under a given block hash.
     *
     * This verifies all of the following:
     * 2. Raw transaction hashes to the given transaction ID.
     * 3. Transaction ID appears under transaction root (Merkle proof).
     * 4. Transaction root is part of the block header.
     * 5. Block header hashes to a given block hash.
     *
     * The caller must separately verify that the block hash is in the chain, and read the raw transaction.
     *
     * Reverts with a descriptive reason unless all hold.
     */
    function subValidate(
        bytes32 blockHash,
        BtcTxProof calldata txProof
    ) internal view {
        // 5. Block header to block hash

        bytes calldata proofBlockHeader = txProof.blockHeader;
        bytes32 blockHeaderBlockHash = getBlockHash(proofBlockHeader);
        if (blockHeaderBlockHash != blockHash) revert BlockHashMismatch(blockHeaderBlockHash, blockHash);

        // 4. and 3. Transaction ID included in block
        bytes32 txRoot = getTxMerkleRoot(txProof.txId, txProof.txIndex, txProof.txMerkleProof);
        bytes32 blockTxRoot = getBlockTxMerkleRoot(proofBlockHeader);
        if (blockTxRoot != txRoot) revert TxMerkleRootMismatch(blockTxRoot, txRoot);

        bytes calldata rawTx = txProof.rawTx;
        // 2. Raw transaction to TxID
        bytes32 rawTxId = getTxID(rawTx);
        if (rawTxId != txProof.txId) revert TxIDMismatch(rawTxId, txProof.txId);

        // A node of the tree hashes 64 bytes as a transaction ID does: 64 bytes that hash to the ID may be 2 nodes
        // from higher up the tree rather than a transaction. What is given up is a transaction whose output script
        // is at most 4 bytes, pay-to-anchor for one: it can not be proven.
        if (rawTx.length == 64) revert InvalidFormat();
    }

    /**
     * @dev Validates that a given payment appears under a given block hash.
     *
     * This verifies all of the following:
     * 1. Raw transaction contains an output to txOutIx.
     *
     * The caller must separately verify that the block hash is in the chain.
     *
     * Reverts with a descriptive reason unless all hold.
     * @return sats Value of the output.
     * @return outputScript Script of the output: a slice of txProof.rawTx.
     */
    function validateTx(
        bytes32 blockHash,
        BtcTxProof calldata txProof,
        uint256 txOutIx
    ) internal view returns (uint256 sats, bytes calldata outputScript) {
        subValidate(blockHash, txProof);
        // 1. Finally, validate raw transaction and get relevant values.
        (sats, outputScript,,) = readOutput(txProof.rawTx, txOutIx);
    }

    /**
     * @dev Fork of validateTx that also returns the output script of the next output.
     * Will revert if no output exists after the specific output (for sats / output script).
     * @return sats Value of the output.
     * @return outputScript Script of the output: a slice of txProof.rawTx.
     * @return returnScript Script of the next output: a slice of txProof.rawTx. Note that this may not actually be
     * a return script. Please validate that the structure is correct.
     */
    function validateTxData(
        bytes32 blockHash,
        BtcTxProof calldata txProof,
        uint256 txOutIx
    ) internal view returns (uint256 sats, bytes calldata outputScript, bytes calldata returnScript) {
        subValidate(blockHash, txProof);
        // 1. Finally, validate raw transaction and get relevant values.
        uint256 nOutputs;
        (sats, outputScript, returnScript, nOutputs) = readOutput(txProof.rawTx, txOutIx);
        unchecked {
            // readOutput has checked that txOutIx is less than nOutputs. If there is no next output, this fails.
            if (txOutIx + 1 == nOutputs) _outOfBounds();
        }
    }

    /**
     * @dev Validates that a given transfer of ordinal(s) appears under a given block hash.
     *
     * This verifies all of the following:
     * 1. Raw transaction contains a specific input (at index 0) that pays more than X to specific output (at index 0).
     *
     * The caller must separately verify that the block hash is in the chain.
     *
     * Always returns true or reverts with a descriptive reason.
     */
    function validateOrdinalTransfer(
        bytes32 blockHash,
        BtcTxProof calldata txProof,
        uint256 txInId,
        uint32 txInPrevTxIndex,
        bytes calldata outputScript,
        uint256 satoshisExpected
    ) internal view returns (bool) {
        subValidate(blockHash, txProof);
        // 1. Finally, validate raw transaction correctly transfers the ordinal(s).
        // Parse transaction
        BitcoinTx memory parsedTx = parseBitcoinTx(txProof.rawTx);
        // Check if format is valid
        if (!parsedTx.validFormat) revert InvalidFormat();
        BitcoinTxIn memory txInput = parsedTx.inputs[0];
        // Check if correct input transaction is used.
        if (txInId != txInput.prevTxID) revert InvalidTxInHash(txInId, txInput.prevTxID);
        // Check if correct index of that transaction is used.
        if (txInPrevTxIndex != txInput.prevTxIndex) revert InvalidTxInIndex(txInPrevTxIndex, txInput.prevTxIndex);

        BitcoinTxOut memory txo = parsedTx.outputs[0];
        // if the length are less than 32, then use bytes32 to compare.
        if (!compareScriptsCM(outputScript, txo.script)) revert ScriptMismatch(outputScript, txo.script);

        // We allow for sending more because of the dust limit which may cause problems.
        if (txo.valueSats < satoshisExpected) revert AmountMismatch(txo.valueSats, satoshisExpected);

        // We've verified that blockHash contains a transaction with correct script
        // that sends at least satoshisExpected to the given hash.
        return true;
    }

    /**
     * @dev Compare 2 scripts. Lengths must match: bytes32 casts zero-pad, so a script with trailing zero bytes would
     * otherwise equal its prefix. Scripts of at most 32 bytes are compared directly, longer ones by hash.
     */
    function compareScriptsCC(
        bytes calldata a,
        bytes calldata b
    ) internal pure returns (bool) {
        if (a.length != b.length) return false;
        if (a.length <= 32) return bytes32(a) == bytes32(b);
        return keccak256(a) == keccak256(b);
    }

    /**
     * @dev Memory variant of {compareScriptsCC}.
     */
    function compareScripts(
        bytes memory a,
        bytes memory b
    ) internal pure returns (bool) {
        if (a.length != b.length) return false;
        if (a.length <= 32) return bytes32(a) == bytes32(b);
        return keccak256(a) == keccak256(b);
    }

    /**
     * @dev Calldata/memory variant of {compareScriptsCC}.
     */
    function compareScriptsCM(
        bytes calldata a,
        bytes memory b
    ) internal pure returns (bool) {
        if (a.length != b.length) return false;
        if (a.length <= 32) return bytes32(a) == bytes32(b);
        return keccak256(a) == keccak256(b);
    }

    /**
     * @dev Compute a block hash given a block header.
     */
    function getBlockHash(
        bytes calldata blockHeader
    ) internal pure returns (bytes32) {
        require(blockHeader.length == 80);
        bytes32 ret = sha256(bytes.concat(sha256(blockHeader)));
        return bytes32(Endian.reverse256(uint256(ret)));
    }

    /**
     * @dev Get the transactions merkle root given a block header.
     */
    function getBlockTxMerkleRoot(
        bytes calldata blockHeader
    ) internal pure returns (bytes32 merkleroot) {
        require(blockHeader.length == 80);
        assembly ("memory-safe") {
            // merkleroot = bytes32(blockHeader[36:68]);
            merkleroot := calldataload(add(blockHeader.offset, 36))
        }
    }

    /**
     * @dev Recomputes the transactions root given a merkle proof.
     *
     * A node of the tree is the hash of 64 bytes, and so is the id of a transaction of 64 bytes. Whoever gets such a
     * transaction into a block can present its second half as the id of a transaction that was never made, one level
     * below the real tree: this function does not know the depth of the tree. No pair of nodes on the path may
     * therefore read as a transaction of 64 bytes, see {isTransaction64}.
     */
    function getTxMerkleRoot(
        bytes32 txId,
        uint256 txIndex,
        bytes calldata siblings
    ) internal view returns (bytes32 ret) {
        unchecked {

            ret = bytes32(Endian.reverse256(uint256(txId)));
            // A sibling is 32 bytes.
            uint256 end = siblings.length & ~uint256(31);

            for (uint256 i = 0; i < end; i += 32) {
                bytes32 s;
                assembly ("memory-safe") {
                    s := calldataload(add(siblings.offset, i))
                }
                s = bytes32(Endian.reverse256(uint256(s)));

                // The first condition of isTransaction64 turns away 255 of 256 pairs: only the rest is checked in full.
                bool suspect;
                bytes32 parent;
                assembly ("memory-safe") {
                    // The pair goes to scratch space. At an odd index ret is the right node.
                    let odd := and(txIndex, 1)
                    mstore(shl(5, odd), ret)
                    mstore(shl(5, xor(odd, 1)), s)
                    suspect := eq(byte(4, mload(0x00)), 1)
                    // sha256(sha256(left | right)), through the precompile at address 2. An address without code
                    // answers a call with nothing, which must not leave half of the pair standing as its hash.
                    if iszero(and(eq(returndatasize(), 0x20), staticcall(gas(), 2, 0x00, 0x40, 0x00, 0x20))) {
                        revert(0, 0)
                    }
                    if iszero(and(eq(returndatasize(), 0x20), staticcall(gas(), 2, 0x00, 0x20, 0x00, 0x20))) {
                        revert(0, 0)
                    }
                    parent := mload(0x00)
                }
                if (suspect) {
                    (bytes32 left, bytes32 right) = txIndex & 1 == 0 ? (ret, s) : (s, ret);
                    if (isTransaction64(left, right)) revert InvalidMerkleNodePair(txIndex, ret, s);
                }
                ret = parent;
                txIndex = txIndex >> 1;
            }
            if (txIndex != 0) revert TxIndexNot0(txIndex);
        }
    }

    /**
     * @notice Whether 2 nodes of the tree, taken together, read as a transaction of 64 bytes.
     * @dev A transaction that is 64 bytes without its witness and that consensus accepts has exactly 1 input and 1
     * output: none of either is invalid and 2 of either do not fit. Its signature script of k bytes and its output
     * script then add up to 4 bytes:
     *
     * version (4) | 01 | previous output (36) | k | signature script (k) | sequence (4) | 01 | value (8) | 4 - k |
     * output script (4 - k) | locktime (4)
     *
     * The version is not looked at: consensus accepts any. The value is, an output above 21 million BTC being
     * invalid. 2 honest nodes read as such a transaction once in about 7.5 * 10^12 pairs (5 * 2^-32 for the 4 count
     * and length bytes, 2^-13 for the value). The transactions under them can then not be proven.
     * @param left The left node, in the byte order it is hashed in: bytes 0 to 31.
     * @param right The right node, in the byte order it is hashed in: bytes 32 to 63.
     */
    function isTransaction64(
        bytes32 left,
        bytes32 right
    ) internal pure returns (bool) {
        // Byte 4: number of inputs.
        if (left[4] != 0x01) return false;
        // Byte 41: length of the signature script.
        uint256 k = uint8(right[9]);
        if (k > 4) return false;
        unchecked {
            // Byte 46 + k: number of outputs.
            if (right[14 + k] != 0x01) return false;
            // Byte 55 + k: length of the output script.
            if (uint8(right[23 + k]) != 4 - k) return false;
            // Bytes 47 + k to 54 + k: value of the output, little-endian.
            return Endian.reverse64(uint64(uint256(right) >> (8 * (9 - k)))) <= MAX_MONEY;
        }
    }

    /**
     * @dev Computes the ubiquitous Bitcoin SHA256(SHA256(x))
     */
    function doubleSha(
        bytes memory buf
    ) internal pure returns (bytes32) {
        return sha256(bytes.concat(sha256(buf)));
    }

    /**
     * @dev Recomputes the transaction ID for a raw transaction.
     */
    function getTxID(
        bytes calldata rawTransaction
    ) internal pure returns (bytes32) {
        bytes32 ret = doubleSha(rawTransaction);
        return bytes32(Endian.reverse256(uint256(ret)));
    }

    /**
     * @dev Parses a HASH-SERIALIZED Bitcoin transaction.
     *      This means no flags and no segwit witnesses.
     *
     *      Should only be done on verified transactions as the unchecked block allows
     *      for user controlled overflow but only if bad data is provided. A valid Bitcoin
     *      transaction will never behave like that.
     */
    function parseBitcoinTx(
        bytes calldata rawTx
    ) internal pure returns (BitcoinTx memory ret) {
        // This unchecked block is safe because the offset is measured in the size of rawTx.
        // as such, it will be lower than type(uint256).max
        // Some people may try to make the varint fail but that isn't a valid Bitcoin transaction.
        // as such, it is already invalid.
        unchecked {

            ret.version = Endian.reverse32(uint32(bytes4(rawTx[0:4])));
            // Versions 1 to 3 are the ones Bitcoin Core relays. 3 is TRUC (BIP 431), serialized like 1 and 2.
            if (ret.version < 1 || ret.version > 3) return ret; // invalid version

            // Read transaction inputs
            uint256 offset = 4;
            uint256 nInputs;
            (nInputs, offset) = readVarInt(rawTx, offset);
            ret.inputs = new BitcoinTxIn[](nInputs);
            for (uint256 i = 0; i < nInputs; ++i) {
                BitcoinTxIn memory txIn;
                txIn.prevTxID = Endian.reverse256(uint256(bytes32(rawTx[offset:offset += 32])));
                txIn.prevTxIndex = Endian.reverse32(uint32(bytes4(rawTx[offset:offset += 4])));
                uint256 nInScriptBytes;
                (nInScriptBytes, offset) = readVarInt(rawTx, offset);
                txIn.script = rawTx[offset:offset += nInScriptBytes];
                txIn.seqNo = Endian.reverse32(uint32(bytes4(rawTx[offset:offset += 4])));
                ret.inputs[i] = txIn;
            }

            // Read transaction outputs
            uint256 nOutputs;
            (nOutputs, offset) = readVarInt(rawTx, offset);
            ret.outputs = new BitcoinTxOut[](nOutputs);
            for (uint256 i = 0; i < nOutputs; ++i) {
                BitcoinTxOut memory txOut;
                txOut.valueSats = Endian.reverse64(uint64(bytes8(rawTx[offset:offset += 8])));
                uint256 nOutScriptBytes;
                (nOutScriptBytes, offset) = readVarInt(rawTx, offset);
                txOut.script = rawTx[offset:offset += nOutScriptBytes];
                ret.outputs[i] = txOut;
            }

            // Finally, read locktime, the last four bytes in the tx.
            ret.locktime = Endian.reverse32(uint32(bytes4(rawTx[offset:offset += 4])));
            if (offset != rawTx.length) return ret; // Extra data at end of transaction.

            // Parsing complete, sanity checks passed, return success.
            ret.validFormat = true;
            return ret;
        }
    }

    /**
     * @dev Reads 1 output of a HASH-SERIALIZED Bitcoin transaction, and the script of the output after it, without
     *      building the transaction in memory as parseBitcoinTx does.
     *
     *      The format is checked as parseBitcoinTx checks it: the version is 1 to 3 and the inputs, the outputs
     *      and the locktime are all there is. The inputs are skipped and every output is walked. As there, this
     *      should only be done on verified transactions: other bytes revert, not always with InvalidFormat.
     *
     *      Reverts as an array access out of bounds does if there is no output at txOutIx.
     * @param rawTx Transaction, serialized without flags and witnesses.
     * @param txOutIx Index of the output to read.
     * @return sats Value of the output.
     * @return script Script of the output: a slice of rawTx.
     * @return nextScript Script of the output at txOutIx + 1: a slice of rawTx. Empty if that is not less than
     *         nOutputs.
     * @return nOutputs Number of outputs of the transaction.
     */
    function readOutput(
        bytes calldata rawTx,
        uint256 txOutIx
    ) internal pure returns (uint256 sats, bytes calldata script, bytes calldata nextScript, uint256 nOutputs) {
        // The offset only grows by what is read from rawTx, at most 2^64 a time: it does not overflow, and what it
        // runs past the end by is caught by the next read or by the final check.
        unchecked {

            uint32 version = Endian.reverse32(uint32(bytes4(rawTx[0:4])));
            if (version < 1 || version > 3) revert InvalidFormat();

            // Skip the transaction inputs
            uint256 offset = 4;
            uint256 nInputs;
            uint256 nScriptBytes;
            (nInputs, offset) = readVarInt(rawTx, offset);
            for (uint256 i = 0; i < nInputs; ++i) {
                // 32 bytes of previous transaction ID and 4 of its output index, then the script.
                (nScriptBytes, offset) = readVarInt(rawTx, offset + 36);
                // The script and 4 bytes of sequence number.
                offset += nScriptBytes + 4;
            }

            // Walk the transaction outputs
            script = rawTx[0:0];
            nextScript = rawTx[0:0];
            (nOutputs, offset) = readVarInt(rawTx, offset);
            for (uint256 i = 0; i < nOutputs; ++i) {
                // 8 bytes of value, then the script.
                uint256 valueOffset = offset;
                (nScriptBytes, offset) = readVarInt(rawTx, offset + 8);
                if (i == txOutIx) {
                    sats = Endian.reverse64(uint64(bytes8(rawTx[valueOffset:valueOffset + 8])));
                    script = rawTx[offset:offset + nScriptBytes];
                } else if (i != 0 && i - 1 == txOutIx) {
                    nextScript = rawTx[offset:offset + nScriptBytes];
                }
                offset += nScriptBytes;
            }

            // Finally the locktime, the last four bytes in the tx.
            if (offset + 4 != rawTx.length) revert InvalidFormat();

            if (txOutIx >= nOutputs) _outOfBounds();
        }
    }

    /**
     * @dev Reverts as an array access out of bounds does: Panic(0x32).
     */
    function _outOfBounds() private pure {
        assembly ("memory-safe") {
            mstore(0x00, 0x4e487b71) // Panic(uint256)
            mstore(0x20, 0x32)
            revert(0x1c, 0x24)
        }
    }

    /**
     * Reads a Bitcoin-serialized varint = a u256 serialized in 1-9 bytes.
     */
    function readVarInt(
        bytes calldata buf,
        uint256 offset
    ) internal pure returns (uint256 val, uint256 newOffset) {
        // The offset is bounded in size.
        unchecked {

            uint8 pivot = uint8(buf[offset]);
            if (pivot < 0xfd) {
                val = pivot;
                return (val, newOffset = offset + 1);
            }
            if (pivot == 0xfd) {
                bytes2 val2;
                assembly ("memory-safe") {
                    // val16 = uint16(bytes2(buf[offset + 1:offset+3]));
                    val2 := calldataload(add(buf.offset, add(offset, 1)))
                }
                val = Endian.reverse16(uint16(val2));
                return (val, newOffset = offset + 3);
            }
            if (pivot == 0xfe) {
                bytes4 val4;
                assembly ("memory-safe") {
                    // val32 = uint32(bytes4(buf[offset + 1:offset+5]));
                    val4 := calldataload(add(buf.offset, add(offset, 1)))
                }
                val = Endian.reverse32(uint32(val4));
                return (val, newOffset = offset + 5);
            }
            // pivot == 0xff
            bytes8 val8;
            assembly ("memory-safe") {
                // val64 = uint64(bytes8(buf[offset + 1:offset+9]));
                val8 := calldataload(add(buf.offset, add(offset, 1)))
            }
            val = Endian.reverse64(uint64(val8));
            return (val, newOffset = offset + 9);
        }
    }
}
