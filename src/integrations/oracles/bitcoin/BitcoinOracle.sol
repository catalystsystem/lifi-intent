// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Endian } from "./external/Endian.sol";
import { IBtcPrism } from "./external/interfaces/IBtcPrism.sol";
import { NoBlock, TooFewConfirmations } from "./external/interfaces/IBtcTxVerifier.sol";
import { BtcProof, BtcTxProof, ScriptMismatch } from "./external/library/BtcProof.sol";
import { AddressType, BtcScript } from "./external/library/BtcScript.sol";

import { AssemblyLib } from "../../../libs/AssemblyLib.sol";
import { LibAddress } from "../../../libs/LibAddress.sol";
import { MandateOutput, MandateOutputEncodingLib } from "../../../libs/MandateOutputEncodingLib.sol";
import { OutputVerificationLib } from "../../../libs/OutputVerificationLib.sol";

import { BaseInputOracle } from "../../../oracles/BaseInputOracle.sol";
import { FulfilmentLib } from "../../../output/simple/FulfilmentLib.sol";

/**
 * @notice Attests to fills made on Bitcoin. The Bitcoin transaction is the only registration of a fill: it names the
 * solver and commits to the order and output, so the oracle holds no per-order state before the proof and anyone can
 * submit the proof.
 *
 * @dev A fill is 2 consecutive transaction outputs:
 * 1. The payment: exactly output.amount sats to the script described by output.token & output.recipient.
 * 2. The fill tag: OP_RETURN | OP_PUSHDATA1 | 0x40 | solver (32 bytes) | keccak256(orderId | outputHash) (32 bytes),
 *    where outputHash is MandateOutputEncodingLib.getMandateOutputHash(output).
 *
 * The solver is read from the tag, so a proof can only ever credit the party the payer named. The commitment covers the
 * order and every field of the output (including this oracle as settler and its chain), so a payment fills exactly 1
 * output of 1 order and neither an unrelated nor an earlier payment to the same recipient can be proven as a fill.
 *
 * Nothing on Bitcoin stops 2 solvers from paying the same output: both payments can be proven and the input settler
 * pays whoever finalises first. Orders that need protection against that name their solver through an exclusive limit
 * context, which this oracle enforces against the timestamp of the fill.
 *
 * The oracle can operate in 2 modes:
 * 1. Directly as an Output Settlement.
 * 2. Indirectly through a bridge oracle.
 * While the former is a simpler deployment, it requires a local light client. Thus it may be favorable to only maintain
 * 1 lightclient and send generated proofs to the input chain.
 *
 * Because of the above operation, the chain of this oracle needs to be encoded into MandateOutput: output.chainId. To
 * indicate the destination is Bitcoin the token is set to: BITCOIN_AS_TOKEN
 * Bitcoin addresses can encoded in at most 33 bytes: 32 bytes of script- or witnesshash or 20 bytes of pubkeyhash +
 * 1 byte of address type identification. Since the recipient is only 32 bytes the remaining byte (address type) will be
 * encoded in the token as the right most byte. Another byte of the token is used to set confirmations as a uint8.
 * The result is the token is: 30B: BITCOIN_AS_TOKEN | 1B: Confirmations | 1B: Address type.
 *
 * Supported contexts are empty, limit (0x00) and exclusive limit (0xe0), as described by FulfilmentLib. Outputs with
 * callback data cannot be filled: nothing can be called on Bitcoin.
 *
 * 0xB17C012
 */
contract BitcoinOracle is BaseInputOracle {
    using LibAddress for address;

    error BadAmount();
    error BadTokenFormat();
    error BlockhashMismatch(bytes32 actual, bytes32 proposed);
    error CallbackNotSupported();
    error ExclusiveTo(bytes32 solver);
    error InvalidFillTag(bytes script);
    error NotImplemented();
    error WrongCommitment(bytes32 actual, bytes32 expected);
    error ZeroValue();

    event OutputFilled(
        bytes32 indexed orderId, bytes32 solver, uint32 timestamp, MandateOutput output, uint256 finalAmount
    );
    event OutputVerified(bytes32 verificationContext);

    /// @notice The Bitcoin Identifier (0xBC) is set in the 20'th byte (from right). This ensures
    /// implementations that are only reading the last 20 bytes, still notice this is a Bitcoin address.
    /// This also standardizes support for other light clients coins (Lightcoin 0x1C?)
    bytes30 constant BITCOIN_AS_TOKEN = 0x000000000000000000000000BC0000000000000000000000000000000000;

    /// @dev OP_RETURN | OP_PUSHDATA1 | 64. The canonical push of the 64 bytes of a fill tag.
    bytes3 constant FILL_TAG_PREFIX = 0x6a4c40;
    uint256 constant FILL_TAG_LENGTH = 3 + 32 + 32;

    address public immutable LIGHT_CLIENT;

    constructor(
        address _lightClient
    ) payable {
        LIGHT_CLIENT = _lightClient;
    }

    //--- Light Client Helpers ---//
    // Helper functions to aid integration of other light clients.
    // These functions are the only external calls needed to prove Bitcoin transactions.
    // If you are adding support for another light client, inherit this contract and
    // overwrite these functions.

    /**
     * @notice Gets the latest block height. Used to validate confirmations
     * @dev Is intended to be overwritten if another SPV client than Prism is used.
     * @return currentHeight Block height of the Bitcoin chain head.
     */
    function _getLatestBlockHeight() internal view virtual returns (uint256 currentHeight) {
        return currentHeight = IBtcPrism(LIGHT_CLIENT).getLatestBlockHeight();
    }

    /**
     * @notice Gets the block hash at a recent block number. Used to check if block headers are valid.
     * @dev Is intended to be overwritten if another SPV client than Prism is used.
     * @param blockNum Bitcoin block height.
     * @param blockHash Hash of Bitcoin block.
     */
    function _getBlockHash(
        uint256 blockNum
    ) internal view virtual returns (bytes32 blockHash) {
        return blockHash = IBtcPrism(LIGHT_CLIENT).getBlockHash(blockNum);
    }

    // --- Fill Tag --- //

    /**
     * @notice The commitment a fill tag must carry for an output of an order.
     * @param orderId Input chain order identifier.
     * @param output Output to fill.
     * @return commitment keccak256(orderId | outputHash).
     */
    function fillCommitment(
        bytes32 orderId,
        MandateOutput calldata output
    ) public pure returns (bytes32 commitment) {
        bytes32 outputHash = MandateOutputEncodingLib.getMandateOutputHash(output);
        assembly ("memory-safe") {
            mstore(0x00, orderId)
            mstore(0x20, outputHash)
            commitment := keccak256(0x00, 0x40)
        }
    }

    /**
     * @notice The script of the transaction output that must follow the payment of a fill.
     * @dev Helper for solvers. 67 bytes, which is a standard OP_RETURN output.
     * @param solver Identifier to credit for the fill.
     * @param orderId Input chain order identifier.
     * @param output Output to fill.
     * @return script OP_RETURN | OP_PUSHDATA1 | 0x40 | solver | fillCommitment(orderId, output).
     */
    function fillTag(
        bytes32 solver,
        bytes32 orderId,
        MandateOutput calldata output
    ) external pure returns (bytes memory script) {
        return bytes.concat(FILL_TAG_PREFIX, solver, fillCommitment(orderId, output));
    }

    /**
     * @notice Reads a fill tag.
     * @param script Output script of the transaction output after the payment.
     * @return solver Identifier named by the payer.
     * @return commitment Commitment to the order and output the payer filled.
     */
    function _readFillTag(
        bytes memory script
    ) internal pure returns (bytes32 solver, bytes32 commitment) {
        if (script.length != FILL_TAG_LENGTH || bytes3(script) != FILL_TAG_PREFIX) revert InvalidFillTag(script);
        assembly ("memory-safe") {
            solver := mload(add(script, 0x23))
            commitment := mload(add(script, 0x43))
        }
    }

    //--- Bitcoin Helpers ---//

    /**
     * @notice Slices the timestamp from a Bitcoin block header.
     * @dev Before calling this function, make sure the header is 80 bytes.
     * @param blockHeader 80 bytes Bitcoin block header.
     * @return timestamp Timestamp contained within the block header. Notice that Bitcoin block headers has fairly loose
     * timestamp rules.
     */
    function _getTimestampOfBlock(
        bytes calldata blockHeader
    ) internal pure returns (uint32 timestamp) {
        return timestamp = Endian.reverse32(uint32(bytes4(blockHeader[68:68 + 4])));
    }

    /**
     * @notice Slices the timestamp from a previous Bitcoin block header and verifies the previous block header hash is
     * contained in the header of the current one.
     * @dev This function does not verify the length of the block headers. It instead relies on previousBlockHeader not
     * hashing to the proper hash if not 80 bytes.
     * @param previousBlockHeader 80 bytes Bitcoin block header.
     * @param currentBlockHeader 80 bytes Bitcoin block header containing the hash of previousBlockHeader.
     * @return timestamp Timestamp contained within the previous block header. Notice that Bitcoin block headers has
     * fairly loose timestamp rules.
     */
    function _getTimestampOfPreviousBlock(
        bytes calldata previousBlockHeader,
        bytes calldata currentBlockHeader
    ) internal pure returns (uint32 timestamp) {
        bytes32 proposedPreviousBlockHash = BtcProof.getBlockHash(previousBlockHeader);
        bytes32 actualPreviousBlockHash = bytes32(Endian.reverse256(uint256(bytes32(currentBlockHeader[4:36]))));
        if (actualPreviousBlockHash != proposedPreviousBlockHash) {
            revert BlockhashMismatch(actualPreviousBlockHash, proposedPreviousBlockHash);
        }
        return _getTimestampOfBlock(previousBlockHeader);
    }

    /**
     * @notice Returns the associated Bitcoin script given an order token (address type) & destination (script hash).
     * @param token Bitcoin signifier and the address version.
     * @param scriptHash Depending on address version is: Public key hash, script hash, or witness hash.
     * @return script Bitcoin output script.
     */
    function _bitcoinScript(
        bytes32 token,
        bytes32 scriptHash
    ) internal pure returns (bytes memory script) {
        if (bytes30(token) != BITCOIN_AS_TOKEN) revert BadTokenFormat();
        AddressType bitcoinAddressType = AddressType(uint8(uint256(token)));
        return BtcScript.getBitcoinScript(bitcoinAddressType, scriptHash);
    }

    /**
     * @notice Loads the number of confirmations from the second last byte of the token.
     * @param token Confirmation encoded in bytes32 as the second right most byte.
     * @return numConfirmations Number of confirmations, 1 if 0 was encoded.
     */
    function _getNumConfirmations(
        bytes32 token
    ) internal pure returns (uint8 numConfirmations) {
        assembly ("memory-safe") {
            // numConfirmations = token [0..., BC, 0..., nc, utxo]
            // numConfirmations = token << 240 [nc, utxo, 0...]
            // numConfirmations = numConfirmations >> 248 [...0, nc]
            numConfirmations := shr(248, shl(240, token))

            // numConfirmations = numConfirmations == 0 ? 1 : numConfirmations
            numConfirmations := add(eq(numConfirmations, 0), numConfirmations)
        }
    }

    // --- Data Validation Function --- //

    /**
     * @notice The Bitcoin Oracle should also work as an output settler if it sits locally on a chain.
     * Instead of storing 2 attestations of proofs (output settler and oracle uses different schemes) the payload
     * attestation is stored instead. That allows settlers to check if outputs has been filled but also if payloads are
     * valid (if accessed through an oracle).
     * @param payload Bytes encoded payload to verify.
     * @return bool Whether the payload has been verified.
     */
    function _isPayloadValid(
        bytes calldata payload
    ) internal view returns (bool) {
        bytes32 payloadHash = keccak256(payload);
        return _attestations[block.chainid][(msg.sender).toIdentifier()][address(this).toIdentifier()][payloadHash];
    }

    /**
     * @dev Allows oracles to verify we have confirmed payloads.
     */
    function hasAttested(
        bytes[] calldata payloads
    ) external view returns (bool accumulator) {
        accumulator = true;
        uint256 numPayloads = payloads.length;
        for (uint256 i; i < numPayloads; ++i) {
            accumulator = AssemblyLib.and(accumulator, _isPayloadValid(payloads[i]));
        }
    }

    // --- Validation --- //

    /**
     * @notice Verifies the existence of a Bitcoin transaction with sufficient confirmations and returns the payment
     * and fill tag of a fill.
     * @param minConfirmations Number of confirmations before transaction is considered valid.
     * @param blockNum Bitcoin block number of block that included the transaction that fills the output.
     * @param inclusionProof Proof for transaction & transaction data.
     * @param txOutIndex Output index of the payment. The fill tag is read from txOutIndex + 1.
     * @return sats Value of the payment.
     * @return paymentScript Output script of the payment.
     * @return tagScript Output script of the output after the payment.
     */
    function _validateUnderlyingPayment(
        uint256 minConfirmations,
        uint256 blockNum,
        BtcTxProof calldata inclusionProof,
        uint256 txOutIndex
    ) internal view returns (uint256 sats, bytes memory paymentScript, bytes memory tagScript) {
        uint256 currentHeight = _getLatestBlockHeight();

        if (currentHeight < blockNum) revert NoBlock(currentHeight, blockNum);

        unchecked {
            // Unchecked: currentHeight >= blockNum => currentHeight - blockNum >= 0
            // Bitcoin block heights are smaller than timestamps :)
            if (currentHeight + 1 - blockNum < minConfirmations) {
                revert TooFewConfirmations(currentHeight + 1 - blockNum, minConfirmations);
            }
        }

        // Load the expected hash for blockNum. This is the "security" call of the light client.
        // If block hash matches the hash of inclusionProof.blockHeader then we know it is a
        // valid block.
        bytes32 blockHash = _getBlockHash(blockNum);

        // This function validates that blockHash == hash(inclusionProof.blockHeader);
        // Fails if txOutIndex + 1 does not exist.
        return BtcProof.validateTxData(blockHash, inclusionProof, txOutIndex);
    }

    /**
     * @notice Validates the solver named by a fill against the context of the output.
     * @dev Exclusivity is measured against the timestamp of the fill, not of the proof: a payment that was not allowed
     * to fill the output when it was made can never be proven. Bitcoin block timestamps are loose (a block may be up to
     * 2 hours ahead), leave a margin on startTime accordingly.
     * @param context Output context: empty, limit or exclusive limit.
     * @param solver Solver named by the fill tag.
     * @param fillTimestamp Timestamp of the fill.
     */
    function _validateContext(
        bytes calldata context,
        bytes32 solver,
        uint32 fillTimestamp
    ) internal pure {
        uint256 contextLength = context.length;
        if (contextLength == 0) return;

        bytes1 orderType = FulfilmentLib.orderType(context);
        if (orderType == FulfilmentLib.LIMIT_ORDER) {
            if (contextLength != 1) revert FulfilmentLib.InvalidContextDataLength();
            return;
        }
        if (orderType == FulfilmentLib.EXCLUSIVE_LIMIT_ORDER) {
            if (contextLength != 37) revert FulfilmentLib.InvalidContextDataLength();
            (bytes32 exclusiveFor, uint32 startTime) = FulfilmentLib.getExclusiveLimitOrderData(context);
            if (startTime > fillTimestamp && exclusiveFor != solver) revert ExclusiveTo(exclusiveFor);
            return;
        }
        revert NotImplemented();
    }

    /**
     * @notice Verifies an output to have been paid on Bitcoin and attests to the fill.
     * @param orderId Input chain order identifier.
     * @param output Output to prove has been filled.
     * @param blockNum Bitcoin block number of block that included the transaction that fills the output.
     * @param inclusionProof Context required to validate an output has been filled.
     * @param txOutIndex Index of the txo that fills the output.
     * @param timestamp Timestamp of fill.
     */
    function _verify(
        bytes32 orderId,
        MandateOutput calldata output,
        uint256 blockNum,
        BtcTxProof calldata inclusionProof,
        uint256 txOutIndex,
        uint32 timestamp
    ) internal {
        OutputVerificationLib._isThisChain(output.chainId);
        OutputVerificationLib._isThisOutputSettler(output.settler);
        if (output.callbackData.length != 0) revert CallbackNotSupported();

        bytes32 token = output.token;
        (uint256 sats, bytes memory paymentScript, bytes memory tagScript) =
            _validateUnderlyingPayment(_getNumConfirmations(token), blockNum, inclusionProof, txOutIndex);

        bytes memory outputScript = _bitcoinScript(token, output.recipient);
        if (!BtcProof.compareScripts(outputScript, paymentScript)) revert ScriptMismatch(outputScript, paymentScript);
        // The exact amount is required: the tag binds the payment to this output, not to a minimum.
        if (sats != output.amount) revert BadAmount();

        (bytes32 solver, bytes32 commitment) = _readFillTag(tagScript);
        if (solver == bytes32(0)) revert ZeroValue();
        bytes32 expectedCommitment = fillCommitment(orderId, output);
        if (commitment != expectedCommitment) revert WrongCommitment(commitment, expectedCommitment);

        _validateContext(output.context, solver, timestamp);

        bytes32 fillDescriptionHash = MandateOutputEncodingLib.hashFillDescription(solver, orderId, timestamp, output);
        _attestations[block.chainid][output.oracle][address(this).toIdentifier()][fillDescriptionHash] = true;

        emit OutputFilled(orderId, solver, timestamp, output, output.amount);
        emit OutputVerified(inclusionProof.txId);
    }

    /**
     * @notice Validate an output has been included in a block with appropriate confirmation.
     * @dev Permissionless and repeatable: the solver is read from the Bitcoin transaction.
     * @param orderId Input chain order identifier.
     * @param output Output to prove has been filled.
     * @param blockNum Bitcoin block number of block that included the transaction that fills the output.
     * @param inclusionProof Context required to validate an output has been filled.
     * @param txOutIndex Index of the payment in the transaction being proved. The fill tag is the next output.
     */
    function verify(
        bytes32 orderId,
        MandateOutput calldata output,
        uint256 blockNum,
        BtcTxProof calldata inclusionProof,
        uint256 txOutIndex
    ) external {
        // The proof validation checks that inclusionProof.blockHeader is 80 bytes.
        uint32 timestamp = _getTimestampOfBlock(inclusionProof.blockHeader);
        _verify(orderId, output, blockNum, inclusionProof, txOutIndex, timestamp);
    }

    /**
     * @notice Validate an output has been included in a block with appropriate confirmation using a timestamp from a
     * older block.
     * @dev The fill is timestamped 1 block (~10 minutes) earlier. The purpose is to protect against slow block
     * mining: a transaction broadcast before the fill deadline has existed since at least the previous block, even if
     * it took long to mine the block that included it.
     * @param orderId Input chain order identifier.
     * @param output Output to prove has been filled.
     * @param blockNum Bitcoin block number of block that included the transaction that fills the output.
     * @param inclusionProof Context required to validate an output has been filled.
     * @param txOutIndex Index of the payment in the transaction being proved. The fill tag is the next output.
     * @param previousBlockHeader Header of the block before blockNum. Timestamp will be collected from this header.
     */
    function verify(
        bytes32 orderId,
        MandateOutput calldata output,
        uint256 blockNum,
        BtcTxProof calldata inclusionProof,
        uint256 txOutIndex,
        bytes calldata previousBlockHeader
    ) external {
        // The proof validation checks that inclusionProof.blockHeader is 80 bytes.
        uint32 timestamp = _getTimestampOfPreviousBlock(previousBlockHeader, inclusionProof.blockHeader);
        _verify(orderId, output, blockNum, inclusionProof, txOutIndex, timestamp);
    }
}
