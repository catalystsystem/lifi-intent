// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { BitcoinTx, BtcTxProof } from "src/integrations/oracles/bitcoin/external/interfaces/BtcStructs.sol";
import { BtcProof } from "src/integrations/oracles/bitcoin/external/library/BtcProof.sol";

/**
 * @notice Forwards the surface the golden vectors exercise to BtcProof, so that the library is handed calldata as in
 * production.
 * @dev Byte orders: txId, block hashes and siblings are display order, as explorers print them. blockTxMerkleRoot and
 * txMerkleRoot return the root in the order it has in the header.
 */
contract BtcProofHarness {
    function blockHash(
        bytes calldata header
    ) external pure returns (bytes32) {
        return BtcProof.getBlockHash(header);
    }

    function blockTxMerkleRoot(
        bytes calldata header
    ) external pure returns (bytes32) {
        return BtcProof.getBlockTxMerkleRoot(header);
    }

    function txId(
        bytes calldata rawTx
    ) external pure returns (bytes32) {
        return BtcProof.getTxID(rawTx);
    }

    function txMerkleRoot(
        bytes32 id,
        uint256 txIndex,
        bytes calldata siblings
    ) external view returns (bytes32) {
        return BtcProof.getTxMerkleRoot(id, txIndex, siblings);
    }

    /// @dev BtcProof.isTransaction64 on the 2 halves of exactly 64 bytes.
    function isTransaction64(
        bytes calldata pair
    ) external pure returns (bool) {
        require(pair.length == 64);
        return BtcProof.isTransaction64(bytes32(pair[0:32]), bytes32(pair[32:64]));
    }

    function readOutput(
        bytes calldata rawTx,
        uint256 ix
    ) external pure returns (uint256, bytes memory, bytes memory, uint256) {
        return BtcProof.readOutput(rawTx, ix);
    }

    function validateTx(
        bytes32 blockHash_,
        BtcTxProof calldata proof,
        uint256 txOutIx
    ) external view returns (uint256, bytes memory) {
        return BtcProof.validateTx(blockHash_, proof, txOutIx);
    }

    function validateTxData(
        bytes32 blockHash_,
        BtcTxProof calldata proof,
        uint256 txOutIx
    ) external view returns (uint256, bytes memory, bytes memory) {
        return BtcProof.validateTxData(blockHash_, proof, txOutIx);
    }

    /// @dev BtcProof.parseBitcoinTx, flattened.
    function parse(
        bytes calldata rawTx
    ) external pure returns (bool validFormat, uint32 version, uint256 nInputs, uint256 nOutputs, uint32 locktime) {
        BitcoinTx memory t = BtcProof.parseBitcoinTx(rawTx);
        return (t.validFormat, t.version, t.inputs.length, t.outputs.length, t.locktime);
    }
}
