// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Endian } from "./external/Endian.sol";
import { IBtcPrism } from "./external/interfaces/IBtcPrism.sol";
import { NoBlock, TooFewConfirmations } from "./external/interfaces/IBtcTxVerifier.sol";
import { BtcProof, BtcTxProof, ScriptMismatch } from "./external/library/BtcProof.sol";
import { AddressType, BtcScript } from "./external/library/BtcScript.sol";

import { IERC20 } from "openzeppelin/token/ERC20/IERC20.sol";
import { SafeERC20 } from "openzeppelin/token/ERC20/utils/SafeERC20.sol";

import { AssemblyLib } from "../../../libs/AssemblyLib.sol";
import { LibAddress } from "../../../libs/LibAddress.sol";
import { MandateOutput, MandateOutputEncodingLib } from "../../../libs/MandateOutputEncodingLib.sol";
import { OutputVerificationLib } from "../../../libs/OutputVerificationLib.sol";
import { PayoutContextLib } from "../../../libs/PayoutContextLib.sol";

import { BaseInputOracle } from "../../../oracles/BaseInputOracle.sol";
import { FulfilmentLib } from "../../../output/simple/FulfilmentLib.sol";

/**
 * @notice Attests to fills made on Bitcoin. The Bitcoin transaction is the only registration of a fill: it names the
 * solver and commits to the order and output, so anyone can submit the proof. The oracle has no owner and the only
 * funds it holds are the bonds posted for payout outputs.
 *
 * @dev A fill is 2 consecutive transaction outputs:
 * 1. The payment: exactly output.amount sats to the script described by output.token & output.recipient.
 * 2. The fill tag: OP_RETURN | OP_PUSHDATA1 | 0x40 | solver (32 bytes) | keccak256(orderId | outputHash) (32 bytes),
 *    where outputHash is MandateOutputEncodingLib.getMandateOutputHash(output).
 *
 * The solver is read from the tag, so a proof can only ever credit the party the payer named. The commitment covers the
 * order and every field of the output (including this oracle as settler and its chain), so a payment fills 1 output of
 * 1 order and neither an unrelated nor an earlier payment to the same recipient can be proven as a fill. Outputs of an
 * order that are equal in every field share a commitment and an attestation: 1 payment proves all of them, so an order
 * must not repeat an output.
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
 * Supported contexts are empty, limit (0x00) and exclusive limit (0xe0), as described by FulfilmentLib, and payout
 * (0xb1), as described by PayoutContextLib. Outputs with callback data cannot be filled: nothing can be called on
 * Bitcoin.
 *
 * Payout outputs are paid by wallets that cannot add a fill tag. Their fill is the payment alone and the solver is the
 * payoutRecipient of the context. Without a commitment the oracle cannot tell which order a payment was meant for: any
 * payment of the amount to the script proves every payout output that names them, whenever it was made. Their Bitcoin
 * address has to be used for 1 order only. No record of used payments is kept: whoever proved a look-alike order first
 * could otherwise block the real one.
 *
 * A payout output may be backed by a bond of COLLATERAL_TOKEN, which has to transfer exact amounts and must not
 * rebase. Bonds are keyed by fillCommitment(orderId, output):
 * - None    -> Bonded:  bond(), before slashTime.
 * - None    -> Proven:  proof at or before slashTime. No bond can be posted afterwards.
 * - Bonded  -> Proven:  proof at or before slashTime. The poster is credited.
 * - Bonded  -> Slashed: proof or slash() after slashTime. The beneficiary is credited.
 * A proof attests in every state. Credits are pulled with withdraw(): no token is moved by a proof or a slash.
 * Nothing forces a bond to be posted, whoever relies on one has to see it Bonded first.
 *
 * 0xB17C012
 */
contract BitcoinOracle is BaseInputOracle {
    using LibAddress for address;
    using LibAddress for bytes32;

    error BadAmount();
    error BadTokenFormat();
    error BlockhashMismatch(bytes32 actual, bytes32 proposed);
    error CallbackNotSupported();
    error ExclusiveTo(bytes32 solver);
    error InvalidBondPayment(uint256 expectedBalance, uint256 actualBalance);
    error InvalidBondState(BondState state);
    error InvalidFillTag(bytes script);
    error NoCollateralToken();
    error NoCredit();
    error NotImplemented();
    error NotSlashable(uint32 slashTime);
    error SlashTimePassed(uint32 slashTime);
    error WrongCommitment(bytes32 actual, bytes32 expected);
    error ZeroBond();
    error ZeroValue();

    event BondPosted(bytes32 indexed orderId, bytes32 commitment, address poster, uint256 amount);
    event BondReleased(bytes32 indexed orderId, bytes32 commitment, address poster, uint256 amount);
    event BondSlashed(bytes32 indexed orderId, bytes32 commitment, address beneficiary, uint256 amount);
    event CreditWithdrawn(address indexed account, uint256 amount);
    event OutputFilled(
        bytes32 indexed orderId, bytes32 solver, uint32 timestamp, MandateOutput output, uint256 finalAmount
    );
    event OutputVerified(bytes32 verificationContext);

    enum BondState {
        None,
        Bonded,
        Proven,
        Slashed
    }

    struct Bond {
        address poster;
        BondState state;
    }

    /// @notice The Bitcoin Identifier (0xBC) is set in the 20'th byte (from right). This ensures
    /// implementations that are only reading the last 20 bytes, still notice this is a Bitcoin address.
    /// This also standardizes support for other light clients coins (Lightcoin 0x1C?)
    bytes30 constant BITCOIN_AS_TOKEN = 0x000000000000000000000000BC0000000000000000000000000000000000;

    /// @dev OP_RETURN | OP_PUSHDATA1 | 64. The canonical push of the 64 bytes of a fill tag.
    bytes3 constant FILL_TAG_PREFIX = 0x6a4c40;
    uint256 constant FILL_TAG_LENGTH = 3 + 32 + 32;

    address public immutable LIGHT_CLIENT;
    /// @notice Token of every bond. Has to transfer exact amounts and must not rebase. No bond can be posted if 0.
    address public immutable COLLATERAL_TOKEN;

    /// @notice Bond of a payout output, by fillCommitment(orderId, output).
    mapping(bytes32 commitment => Bond) public bonds;
    /// @notice Collateral owed to an account: released and slashed bonds that have not been withdrawn.
    mapping(address account => uint256 amount) public credits;

    constructor(
        address _lightClient,
        address _collateralToken
    ) payable {
        LIGHT_CLIENT = _lightClient;
        COLLATERAL_TOKEN = _collateralToken;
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
     * @notice The commitment a fill tag must carry for an output of an order. Is also the key of the output's bond.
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
        bytes calldata script
    ) internal pure returns (bytes32 solver, bytes32 commitment) {
        if (script.length != FILL_TAG_LENGTH || bytes3(script) != FILL_TAG_PREFIX) revert InvalidFillTag(script);
        assembly ("memory-safe") {
            solver := calldataload(add(script.offset, 0x03))
            commitment := calldataload(add(script.offset, 0x23))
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
     * @notice Validates that an output is to be filled on Bitcoin through this oracle.
     * @param output Output to validate.
     */
    function _validateOutput(
        MandateOutput calldata output
    ) internal view {
        OutputVerificationLib._isThisChain(output.chainId);
        OutputVerificationLib._isThisOutputSettler(output.settler);
        if (output.callbackData.length != 0) revert CallbackNotSupported();
    }

    /**
     * @notice Loads the hash of a Bitcoin block that has sufficient confirmations.
     * @param minConfirmations Number of confirmations before a transaction is considered valid.
     * @param blockNum Bitcoin block number.
     * @return blockHash Hash of the block according to the light client.
     */
    function _getConfirmedBlockHash(
        uint256 minConfirmations,
        uint256 blockNum
    ) internal view returns (bytes32 blockHash) {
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
        return _getBlockHash(blockNum);
    }

    /**
     * @notice Validates that a transaction output pays an output.
     * @param output Output to prove has been filled.
     * @param sats Value of the transaction output.
     * @param paymentScript Output script of the transaction output.
     */
    function _validatePayment(
        MandateOutput calldata output,
        uint256 sats,
        bytes calldata paymentScript
    ) internal pure {
        bytes memory outputScript = _bitcoinScript(output.token, output.recipient);
        if (!BtcProof.compareScriptsCM(paymentScript, outputScript)) {
            revert ScriptMismatch(outputScript, paymentScript);
        }
        // The exact amount is required: a payment is bound to this output, not to a minimum.
        if (sats != output.amount) revert BadAmount();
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
     * @notice Verifies the payment and the fill tag of a fill.
     * @param orderId Input chain order identifier.
     * @param output Output to prove has been filled.
     * @param blockNum Bitcoin block number of block that included the transaction that fills the output.
     * @param inclusionProof Proof for transaction & transaction data.
     * @param txOutIndex Output index of the payment. The fill tag is read from txOutIndex + 1.
     * @param timestamp Timestamp of fill.
     * @return solver Solver named by the fill tag.
     */
    function _verifyTaggedFill(
        bytes32 orderId,
        MandateOutput calldata output,
        uint256 blockNum,
        BtcTxProof calldata inclusionProof,
        uint256 txOutIndex,
        uint32 timestamp
    ) internal view returns (bytes32 solver) {
        bytes32 blockHash = _getConfirmedBlockHash(_getNumConfirmations(output.token), blockNum);
        // This function validates that blockHash == hash(inclusionProof.blockHeader);
        // Fails if txOutIndex + 1 does not exist.
        (uint256 sats, bytes calldata paymentScript, bytes calldata tagScript) =
            BtcProof.validateTxData(blockHash, inclusionProof, txOutIndex);
        _validatePayment(output, sats, paymentScript);

        bytes32 commitment;
        (solver, commitment) = _readFillTag(tagScript);
        if (solver == bytes32(0)) revert ZeroValue();
        bytes32 expectedCommitment = fillCommitment(orderId, output);
        if (commitment != expectedCommitment) revert WrongCommitment(commitment, expectedCommitment);

        _validateContext(output.context, solver, timestamp);
    }

    /**
     * @notice Verifies the payment of a payout output and settles its bond.
     * @dev No fill tag is read: the payment may be the last output of its transaction.
     * @param orderId Input chain order identifier.
     * @param output Output to prove has been filled. Its context is a payout context.
     * @param blockNum Bitcoin block number of block that included the transaction that fills the output.
     * @param inclusionProof Proof for transaction & transaction data.
     * @param txOutIndex Output index of the payment.
     * @return solver payoutRecipient of the payout context.
     */
    function _verifyPayout(
        bytes32 orderId,
        MandateOutput calldata output,
        uint256 blockNum,
        BtcTxProof calldata inclusionProof,
        uint256 txOutIndex
    ) internal returns (bytes32 solver) {
        uint128 amount;
        bytes32 beneficiary;
        uint32 slashTime;
        (solver, amount,, beneficiary, slashTime) = PayoutContextLib.decode(output.context);

        bytes32 blockHash = _getConfirmedBlockHash(_getNumConfirmations(output.token), blockNum);
        // This function validates that blockHash == hash(inclusionProof.blockHeader);
        (uint256 sats, bytes calldata paymentScript) = BtcProof.validateTx(blockHash, inclusionProof, txOutIndex);
        _validatePayment(output, sats, paymentScript);

        if (amount != 0) _settleBond(orderId, output, amount, beneficiary, slashTime);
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
        _validateOutput(output);

        bytes32 solver = PayoutContextLib.isPayoutContext(output.context)
            ? _verifyPayout(orderId, output, blockNum, inclusionProof, txOutIndex)
            : _verifyTaggedFill(orderId, output, blockNum, inclusionProof, txOutIndex, timestamp);

        bytes32 fillDescriptionHash = MandateOutputEncodingLib.hashFillDescription(solver, orderId, timestamp, output);
        _attestations[block.chainid][output.oracle][address(this).toIdentifier()][fillDescriptionHash] = true;

        emit OutputFilled(orderId, solver, timestamp, output, output.amount);
        emit OutputVerified(inclusionProof.txId);
    }

    /**
     * @notice Validate an output has been included in a block with appropriate confirmation.
     * @dev Permissionless and repeatable: the solver is read from the Bitcoin transaction, or from the context of a
     * payout output.
     * @param orderId Input chain order identifier.
     * @param output Output to prove has been filled.
     * @param blockNum Bitcoin block number of block that included the transaction that fills the output.
     * @param inclusionProof Context required to validate an output has been filled.
     * @param txOutIndex Index of the payment in the transaction being proved. The fill tag is the next output, which
     * is not read for a payout output.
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
     * @param txOutIndex Index of the payment in the transaction being proved. The fill tag is the next output, which
     * is not read for a payout output.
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

    // --- Bonds --- //

    /**
     * @notice Posts the bond of a payout output. The caller is the poster: it is credited the bond if the output is
     * proven at or before slashTime, otherwise the bond goes to the beneficiary of the output.
     * @dev The bond is registered before the token is called and only stands if the oracle then holds exactly the bond
     * more: a token that takes a fee on transfer cannot be used as collateral, and nothing can be withdrawn from
     * inside the transfer.
     *
     * The output passes the chain, settler, callback, script and context checks of verify: no bond can be posted for
     * an output whose Bitcoin script cannot be built, which no payment could ever prove.
     * @param orderId Input chain order identifier.
     * @param output Payout output to back. Has to set a bond and a slashTime that has not been reached.
     */
    function bond(
        bytes32 orderId,
        MandateOutput calldata output
    ) external {
        address token = COLLATERAL_TOKEN;
        if (token == address(0)) revert NoCollateralToken();
        _validateOutput(output);
        _bitcoinScript(output.token, output.recipient);
        (, uint128 amount,,, uint32 slashTime) = PayoutContextLib.decode(output.context);
        if (amount == 0) revert ZeroBond();
        if (block.timestamp >= slashTime) revert SlashTimePassed(slashTime);

        bytes32 commitment = fillCommitment(orderId, output);
        BondState state = bonds[commitment].state;
        if (state != BondState.None) revert InvalidBondState(state);
        bonds[commitment] = Bond({ poster: msg.sender, state: BondState.Bonded });
        emit BondPosted(orderId, commitment, msg.sender, amount);

        uint256 expectedBalance = IERC20(token).balanceOf(address(this)) + amount;
        SafeERC20.safeTransferFrom(IERC20(token), msg.sender, address(this), amount);
        uint256 actualBalance = IERC20(token).balanceOf(address(this));
        if (actualBalance != expectedBalance) revert InvalidBondPayment(expectedBalance, actualBalance);
    }

    /**
     * @notice Slashes the bond of a payout output that was not proven by its slashTime. Anyone can call this function.
     * @dev The output is not validated beyond its context: only an output that passed bond() can be Bonded.
     * @param orderId Input chain order identifier.
     * @param output Payout output whose bond was posted.
     */
    function slash(
        bytes32 orderId,
        MandateOutput calldata output
    ) external {
        (, uint128 amount,, bytes32 beneficiary, uint32 slashTime) = PayoutContextLib.decode(output.context);
        if (block.timestamp <= slashTime) revert NotSlashable(slashTime);

        bytes32 commitment = fillCommitment(orderId, output);
        BondState state = bonds[commitment].state;
        if (state != BondState.Bonded) revert InvalidBondState(state);
        _slash(orderId, commitment, amount, beneficiary);
    }

    /**
     * @notice Pays the caller the collateral it has been credited.
     */
    function withdraw() external {
        uint256 amount = credits[msg.sender];
        if (amount == 0) revert NoCredit();
        credits[msg.sender] = 0;

        SafeERC20.safeTransfer(IERC20(COLLATERAL_TOKEN), msg.sender, amount);

        emit CreditWithdrawn(msg.sender, amount);
    }

    /**
     * @notice Settles the bond of a payout output that has been proven, by the time of the proof alone.
     * @dev Only None and Bonded are left: each bond is credited once and a proof can be repeated freely. A proof at or
     * before slashTime closes an output without a bond, so that none can be posted for an order that is complete.
     * @param orderId Input chain order identifier.
     * @param output Proven payout output.
     * @param amount Bond of the output. Not 0.
     * @param beneficiary Identifier of the address that receives a slashed bond.
     * @param slashTime Timestamp after which the bond can be slashed.
     */
    function _settleBond(
        bytes32 orderId,
        MandateOutput calldata output,
        uint128 amount,
        bytes32 beneficiary,
        uint32 slashTime
    ) internal {
        bytes32 commitment = fillCommitment(orderId, output);
        Bond storage proven = bonds[commitment];
        BondState state = proven.state;
        if (state > BondState.Bonded) return;

        if (block.timestamp <= slashTime) {
            proven.state = BondState.Proven;
            if (state == BondState.Bonded) {
                address poster = proven.poster;
                credits[poster] += amount;
                emit BondReleased(orderId, commitment, poster, amount);
            }
        } else if (state == BondState.Bonded) {
            _slash(orderId, commitment, amount, beneficiary);
        }
    }

    /**
     * @notice Moves a Bonded bond to Slashed and credits its beneficiary.
     * @param orderId Input chain order identifier.
     * @param commitment Key of the bond. Has to be Bonded.
     * @param amount Bond of the output.
     * @param beneficiary Identifier of the address that receives the bond.
     */
    function _slash(
        bytes32 orderId,
        bytes32 commitment,
        uint128 amount,
        bytes32 beneficiary
    ) internal {
        bonds[commitment].state = BondState.Slashed;
        address account = beneficiary.fromIdentifier();
        credits[account] += amount;

        emit BondSlashed(orderId, commitment, account, amount);
    }
}
