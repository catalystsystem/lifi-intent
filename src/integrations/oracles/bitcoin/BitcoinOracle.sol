// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IBtcPrism } from "./external/interfaces/IBtcPrism.sol";
import { NoBlock, TooFewConfirmations } from "./external/interfaces/IBtcTxVerifier.sol";
import { BtcProof, BtcTxProof, ScriptMismatch } from "./external/library/BtcProof.sol";
import { AddressType, BtcScript } from "./external/library/BtcScript.sol";

import { IERC20 } from "openzeppelin/token/ERC20/IERC20.sol";
import { SafeERC20 } from "openzeppelin/token/ERC20/utils/SafeERC20.sol";
import { SafeCast } from "openzeppelin/utils/math/SafeCast.sol";

import { AssemblyLib } from "../../../libs/AssemblyLib.sol";
import { LibAddress } from "../../../libs/LibAddress.sol";
import { MandateOutput, MandateOutputEncodingLib } from "../../../libs/MandateOutputEncodingLib.sol";
import { OutputVerificationLib } from "../../../libs/OutputVerificationLib.sol";

import { BaseInputOracle } from "../../../oracles/BaseInputOracle.sol";

/**
 * @dev Bitcoin oracle can operate in 2 modes:
 * 1. Directly as an Output Settlement.
 * 2. Indirectly through a bridge oracle.
 * While the former is a simpler deployment, it requires a local light client. Thus it may be favorable to only maintain
 * 1 lightclient and send generated proofs to the input chain.
 *
 * Because of the above operation, the chain of this oracle needs to be encoded into MandateOutput: output.chainId. To
 * indicate the destination is Bitcoin the token is set to: BITCOIN_AS_TOKEN
 * Bitcoin addresses can encoded in at most 33 bytes: 1 byte of address type identification and 32 bytes of script- or
 * witnesshash or 20 bytes of pubkeyhash. Since the recipient is only 32 bytes the remaining byte (address type) will be
 * encoded in the token as the right most byte. Another byte of the token is used to set confirmations as a uint8. The
 * result is the token is: 30B: BITCOIN_AS_TOKEN | 1B: Confirmations | 1B: Address type.
 *
 * A Bitcoin payment does not say who made it or which order it fills. An output therefore has to be claimed before it
 * is paid. The claim records the solver, `block.timestamp`, and the height of the light client. Only a payment in the
 * window of blocks above that height can be proven, also a block that was mined and had not reached the light client
 * at the claim. The proof attests the fill with the time of the claim. An output is claimed once: a claim cannot be
 * given up and the output cannot be claimed again. Output type 0xBF is the exception to the order and to the window:
 * it has to be claimed before it is proven, not before it is paid, and its payment can be in any block.
 *
 * The time of a fill is the time of the claim, and not the time of the payment or of the proof, for these reasons:
 * - The fill deadline of an order can be short, which makes the refund of an order with an output that nobody claims
 *   fast. The deadline only has to cover the claim, not the confirmations of the payment or the proof.
 * - A short fill deadline also shortens the worst case wait of the user. The window of a claim starts at the deadline
 *   at the latest, so an output that is claimed and not paid is closed sooner. Output type 0xBF is the exception:
 *   it waits for the order to expire.
 * - A fill needs a time. It is part of the attestation: the input settler rejects a fill with a time after the fill
 *   deadline of the order, and uses the time to decide whether an order was purchased in time.
 * - The time of a Bitcoin block is not on the clock of this chain. It is set by the miner of the block: above the
 *   median of the 11 blocks before it and at most 2 hours ahead of the clock of the nodes that accept it.
 * - The time of the proof is later than the payment by its confirmations. A payment made in time could be attested as
 *   late.
 * The fill deadline of an order therefore bounds the claim and not the payment: for a claim made at the deadline, a
 * payment in the window of blocks above the height of the claim can still be proven and inputs be paid.
 *
 * The context of an output is one of 3, each of 1 exact length. Integers are big-endian.
 * - Open outputs: 0xB0 | window (1) | bondRecipient (32) | bondAmount (12). Anyone can claim for any solver.
 * - Exclusive outputs: 0xBE | window (1) | bondRecipient (32) | bondAmount (12) | exclusiveFor (32) | startTime (4).
 *   Before startTime only a claim that names exclusiveFor as the solver is accepted, from any caller. No startTime is
 *   special. To make the output exclusive for good, set startTime far enough in the future, for example 0xffffffff.
 *   A startTime after the fill deadline of the order is enough: the input settler does not accept a fill claimed
 *   after that deadline.
 * - Unclosable outputs: 0xBF | exclusiveFor (32). Only a claim that names exclusiveFor as the solver is accepted, at
 *   any time and from any caller. The claim takes no bond and is never closed: the output is proven or stays
 *   claimed, and whoever relies on a non-fill of it waits for the order to expire. It is for an output paid by a
 *   party that cannot prove the payment itself, as a user with a Bitcoin wallet: a proof is not cut off by a
 *   non-fill, and can be given for as long as the light client serves the block of the payment. Anyone can make the
 *   claim for the cost of gas, also if no payment follows. It also serves strictly exclusive orders, as one where the
 *   user is the solver: the user may not be fast, and anyone can make the claim for them.
 *   The output has no window and the height of its claim is not read: a payment in any block proves it, also a
 *   block at or below the height of the claim and a block mined before the order was made. The claim can be made
 *   after the payment, and in the transaction that proves it. The fill still has the time of the claim: a claim
 *   made with the proof has to be at or before the fill deadline of the order, which then has to cover the
 *   confirmations of the payment. A claim made after the payment does not make the payment unprovable.
 * Any other context is rejected, the empty context included. Auction contexts are not supported: a payment has to be
 * of exactly output.amount.
 * - window is the number of Bitcoin blocks after the height of the claim in which the payment has to be. 1 to 255.
 *   An unclosable output has none.
 * - bondAmount of COLLATERAL_TOKEN is the bond the caller of claim provides. It is an amount of the token as it is,
 *   and does not follow output.amount. 0 is no bond: anyone can then claim the output for the cost of gas and leave
 *   it unpaid. Only a payment proven for the solver of that claim fills the output from then on.
 * - bondRecipient receives the bond of a claim that is not proven. It is an address of this chain as an identifier,
 *   and has to be able to receive COLLATERAL_TOKEN. A bond sent to this contract stays here.
 *
 * A claimed output ends in 1 of 2 ways:
 * - Filled: verify proved a payment in the window, or in any block for an unclosable output. The bond is returned
 *   to whoever claimed.
 * - Closed: attestNotFilled found no proof once the light client was TIMEOUT_MIN_BLOCKS, or the confirmations of the
 *   output + TIMEOUT_CONFIRMATION_MARGIN if that is more, past the window. The bond goes to bondRecipient, however
 *   long after the window the claim is closed. A claim on an unclosable output never ends this way.
 *
 * attestNotFilled attests that an output was not filled by a deadline, in the form the output settlers use. The
 * deadline is named by the caller: whoever relies on the attestation has to rebuild it from the deadline of the
 * order. It is attested for an output without a claim, for an output claimed after the deadline and for a closed
 * output. For 1 deadline, a fill at or before it and a non-fill are never both attested.
 *
 * No Bitcoin block timestamp is read. Which payment counts is decided by heights of the light client only, and for
 * an unclosable output not by the height of its claim. The time of a fill is the time of this chain at the claim.
 *
 * Nothing ties a payment to an order: any payment of output.amount to the output's script in the window proves every
 * output that names them and is claimed. A Bitcoin address has to be used for 1 order only. For an unclosable output
 * no window limits this: a payment of output.amount to its script proves it whenever the payment was made, for as
 * long as the light client serves its block. Its address must not have been paid that amount before, by an earlier
 * order or by anyone else.
 *
 * COLLATERAL_TOKEN has to transfer exactly the amount asked for and must not change balances on its own. Neither is
 * checked: with a token that delivers less than a claim asks for, the bonds held do not cover the bonds owed.
 *
 * A bond is sent by the call that settles it: verify sends it to whoever claimed and attestNotFilled sends it when it
 * closes a claim. Nothing is sent, and the token is not called, for a bond of 0. If the token refuses to pay the
 * receiver of a bond that is not 0, as a token that can freeze accounts does, the call reverts: a fill cannot be
 * proven while whoever claimed cannot be paid, and a claim cannot be closed while the receiver of its bond cannot. A
 * solver should pay only for a claim made by an account it trusts to stay payable, as its own.
 *
 * 0xB17C012
 */
contract BitcoinOracle is BaseInputOracle {
    using LibAddress for address;

    error AlreadyClaimed(bytes32 claimer);
    /// @dev The output has been proven filled.
    error AlreadyFilled();
    error BadAmount();
    error BadTokenFormat();
    /// @dev Before its start time an exclusive output can only be claimed for exclusiveFor.
    error ExclusiveTo(bytes32 exclusiveFor);
    /// @dev The fill deadline named by the caller has passed.
    error FillDeadline();
    /// @dev The fill deadline named by the caller has not passed.
    error FillDeadlineNotPassed();
    error NotClaimed();
    /// @dev The output is unclosable: its claim is proven or stays claimed.
    error NotClosable();
    /// @dev The claim of the output was closed without a proof.
    error OutputClosed();
    /// @dev The payment is not in the window blocks after the height of the claim. Not for an unclosable output.
    error OutsideWindow(uint256 claimHeight, uint256 window, uint256 blockNum);
    error TooEarly();
    error UnsupportedContext();
    error ZeroValue();

    event OutputFilled(
        bytes32 indexed orderId, bytes32 solver, uint32 timestamp, MandateOutput output, uint256 finalAmount
    );
    event OutputVerified(bytes32 verificationContext);

    event OutputClaimed(bytes32 indexed orderId, bytes32 outputId, bytes32 solver);
    /// @dev Same event as the output settlers emit, for oracles that read events. fillDeadline is named by the
    /// caller and has to be validated against the order.
    event OutputNotFilled(bytes32 indexed orderId, MandateOutput output, uint32 fillDeadline);

    enum Status {
        None,
        Claimed,
        Filled,
        Closed
    }

    // Is 2 storage slots.
    struct ClaimedOrder {
        bytes32 solver;
        address claimant;
        /// @dev Time of this chain at the claim. Is the time of the fill.
        uint32 claimTimestamp;
        /// @dev Height of the light client at the claim. Only payments above it can be proven. Not read for an
        /// unclosable output.
        uint32 claimHeight;
        Status status;
    }

    mapping(bytes32 orderId => mapping(bytes32 outputId => ClaimedOrder)) public _claimedOrder;

    /// @notice The Bitcoin Identifier (0xBC) is set in the 20'th byte (from right). This ensures
    /// implementations that are only reading the last 20 bytes, still notice this is a Bitcoin address.
    /// Other lightclient coins may replace this identifier (Lightcoin 0x1C?)
    bytes30 constant BITCOIN_AS_TOKEN = 0x000000000000000000000000BC0000000000000000000000000000000000;

    /// @dev Context of an open output: 0xB0 | window (1) | bondRecipient (32) | bondAmount (12).
    bytes1 constant OPEN_OUTPUT = 0xB0;
    uint256 constant OPEN_OUTPUT_LENGTH = 46;
    /// @dev Context of an exclusive output: the open context | exclusiveFor (32) | startTime (4).
    bytes1 constant EXCLUSIVE_OUTPUT = 0xBE;
    uint256 constant EXCLUSIVE_OUTPUT_LENGTH = 82;
    /// @dev Context of an unclosable output: 0xBF | exclusiveFor (32). It has no window and no bond.
    bytes1 constant UNCLOSABLE_OUTPUT = 0xBF;
    uint256 constant UNCLOSABLE_OUTPUT_LENGTH = 33;

    /// @notice A claim can be closed once the light client is this many blocks past the window, or the confirmations
    /// of the output + TIMEOUT_CONFIRMATION_MARGIN if that is more.
    uint256 public constant TIMEOUT_MIN_BLOCKS = 8;
    uint256 public constant TIMEOUT_CONFIRMATION_MARGIN = 3;

    address public immutable LIGHT_CLIENT;
    /// @dev Cannot be a rebalancing or fee charging token.
    IERC20 public immutable COLLATERAL_TOKEN;

    /**
     * @param collateralToken Cannot be a rebalancing or fee charging token.
     */
    constructor(
        address _lightClient,
        address collateralToken
    ) payable {
        LIGHT_CLIENT = _lightClient;
        COLLATERAL_TOKEN = IERC20(collateralToken);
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

    // --- Output Identifiers --- //

    function _outputIdentifier(
        MandateOutput calldata output
    ) internal pure returns (bytes32) {
        return MandateOutputEncodingLib.getMandateOutputHash(output);
    }

    function outputIdentifier(
        MandateOutput calldata output
    ) external pure returns (bytes32) {
        return _outputIdentifier(output);
    }

    /**
     * @notice Decodes the context of an output. Reverts unless the context is one of:
     * - 0xB0 | window (1) | bondRecipient (32) | bondAmount (12): open output.
     * - 0xBE | window (1) | bondRecipient (32) | bondAmount (12) | exclusiveFor (32) | startTime (4): before
     *   startTime the output can only be claimed for exclusiveFor.
     * - 0xBF | exclusiveFor (32): the output can only be claimed for exclusiveFor, has no window and no bond and
     *   its claim is not closed.
     * @param context Output context to be decoded.
     * @return window Number of blocks after the height of the claim in which the payment has to be. 0 for unclosable
     * outputs, which have no window, and for no other.
     * @return bondRecipient Receiver of the bond of a claim that is not proven. Not 0 if bondAmount is not 0.
     * @return bondAmount Amount of the collateral token a claim on the output takes as its bond. 0 is no bond.
     * @return exclusiveFor Only solver a claim can name before exclusiveUntil. 0 for open outputs.
     * @return exclusiveUntil Timestamp from which any solver can be named. 0 for open outputs and type(uint256).max
     * for unclosable outputs.
     */
    function _readContext(
        bytes calldata context
    )
        internal
        pure
        returns (
            uint256 window,
            bytes32 bondRecipient,
            uint256 bondAmount,
            bytes32 exclusiveFor,
            uint256 exclusiveUntil
        )
    {
        uint256 contextLength = context.length;
        if (contextLength == 0) revert UnsupportedContext();

        bytes1 outputType = context[0];
        if (outputType == OPEN_OUTPUT) {
            if (contextLength != OPEN_OUTPUT_LENGTH) revert UnsupportedContext();
        } else if (outputType == EXCLUSIVE_OUTPUT) {
            if (contextLength != EXCLUSIVE_OUTPUT_LENGTH) revert UnsupportedContext();
            exclusiveFor = bytes32(context[46:78]);
            if (exclusiveFor == bytes32(0)) revert ZeroValue();
            exclusiveUntil = uint32(bytes4(context[78:82]));
        } else if (outputType == UNCLOSABLE_OUTPUT) {
            if (contextLength != UNCLOSABLE_OUTPUT_LENGTH) revert UnsupportedContext();
            exclusiveFor = bytes32(context[1:33]);
            if (exclusiveFor == bytes32(0)) revert ZeroValue();
            // An unclosable output has no window and no bond.
            return (0, bytes32(0), 0, exclusiveFor, type(uint256).max);
        } else {
            revert UnsupportedContext();
        }

        window = uint8(context[1]);
        if (window == 0) revert ZeroValue();
        bondRecipient = bytes32(context[2:34]);
        bondAmount = uint96(bytes12(context[34:46]));
        // The bond is sent to an address of this chain.
        LibAddress.validatedCleanAddress(uint256(bondRecipient));
        if (bondAmount != 0 && bondRecipient == bytes32(0)) revert ZeroValue();
    }

    //--- Bitcoin Helpers ---//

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
     * @notice Verifies the existence of a Bitcoin transaction and returns the number of satoshis associated with an
     * output of the transaction.
     * @param minConfirmations Number of confirmations before transaction is considered valid.
     * @param blockNum Bitcoin block number of block that included the transaction that fills the output.
     * @param inclusionProof Proof for transaction & transaction data.
     * @param txOutIndex Output index of the transaction to be examined against for output script and sats.
     * @param outputScript The expected output script.
     * @param embeddedData If provided (!= 0x), the output after txOutIndex is checked to contain the spend script:
     * OP_RETURN | PUSH_(embeddedData.length) | embeddedData. See the Prism library BtcScript for more information.
     * @return sats Value of txOutIx TXO of the transaction.
     */
    function _validateUnderlyingPayment(
        uint256 minConfirmations,
        uint256 blockNum,
        BtcTxProof calldata inclusionProof,
        uint256 txOutIndex,
        bytes memory outputScript,
        bytes calldata embeddedData
    ) internal view virtual returns (uint256 sats) {
        {
            uint256 currentHeight = _getLatestBlockHeight();

            if (currentHeight < blockNum) revert NoBlock(currentHeight, blockNum);

            unchecked {
                // Unchecked: currentHeight >= blockNum => currentHeight - blockNum >= 0
                // Bitcoin block heights are smaller than timestamps :)
                if (currentHeight + 1 - blockNum < minConfirmations) {
                    revert TooFewConfirmations(currentHeight + 1 - blockNum, minConfirmations);
                }
            }
        }

        // Load the expected hash for blockNum. This is the "security" call of the light client.
        // If block hash matches the hash of inclusionProof.blockHeader then we know it is a
        // valid block.
        bytes32 blockHash = _getBlockHash(blockNum);

        bytes calldata txOutScript;
        if (embeddedData.length > 0) {
            // This function validates that blockHash == hash(inclusionProof.blockHeader);
            // Fails if txOutIx + 1 does not exist.
            bytes calldata nextOutputScript;
            (sats, txOutScript, nextOutputScript) = BtcProof.validateTxData(blockHash, inclusionProof, txOutIndex);
            if (!BtcProof.compareScriptsCM(txOutScript, outputScript)) {
                revert ScriptMismatch(outputScript, txOutScript);
            }

            // Get the expected op_return script: OP_RETURN | PUSH_(embeddedData.length) | embeddedData
            bytes memory opReturnData = BtcScript.embedOpReturn(embeddedData);
            if (!BtcProof.compareScriptsCM(nextOutputScript, opReturnData)) {
                revert ScriptMismatch(opReturnData, nextOutputScript);
            }
            return sats;
        }

        // This function validates that blockHash == hash(inclusionProof.blockHeader);
        (sats, txOutScript) = BtcProof.validateTx(blockHash, inclusionProof, txOutIndex);
        if (!BtcProof.compareScriptsCM(txOutScript, outputScript)) revert ScriptMismatch(outputScript, txOutScript);
    }

    /**
     * @notice Verifies that a Bitcoin transaction pays an output: exactly output.amount to its script, with its
     * confirmations and, if it has callbackData, followed by the data output.
     */
    function _validatePayment(
        MandateOutput calldata output,
        uint256 blockNum,
        BtcTxProof calldata inclusionProof,
        uint256 txOutIndex
    ) internal view {
        bytes32 token = output.token;
        uint256 sats = _validateUnderlyingPayment(
            _getNumConfirmations(token),
            blockNum,
            inclusionProof,
            txOutIndex,
            _bitcoinScript(token, output.recipient),
            output.callbackData
        );
        if (sats != output.amount) revert BadAmount(); // Exact amount is checked to protect against "double spends".
    }

    // --- Claim --- //
    // For Bitcoin, it is required that outputs are claimed before they are delivered. An unclosable output only has
    // to be claimed before it is proven.
    // A payment names neither the solver nor the order: the claim says who is credited and, unless the output is
    // unclosable, from which height a payment counts.

    /**
     * @notice Claims an output for a solver. The payment has to be in the window blocks after the current height of
     * the light client. The payment of an unclosable output can be in any block, also one before the claim.
     * @dev Anyone can claim, for any solver. Before the start time of an exclusive output, and at any time for an
     * unclosable output, the solver has to be its exclusiveFor. An output is claimed once.
     * The caller provides the bondAmount of the output in the collateral token. It is returned if the fill is proven.
     * An unclosable output takes none.
     * @param solver Identifier to set as the solver.
     * @param orderId Input chain order identifier.
     * @param output The output to claim.
     * @param fillDeadline The fill deadline of the order. Protects the caller: the claim reverts once it has passed.
     * It is not validated against the order. A fill claimed after the deadline of its order is attested but is not
     * accepted by the input settler.
     */
    function claim(
        bytes32 solver,
        bytes32 orderId,
        MandateOutput calldata output,
        uint32 fillDeadline
    ) external {
        if (solver == bytes32(0)) revert ZeroValue();
        if (orderId == bytes32(0)) revert ZeroValue();
        OutputVerificationLib._isThisChain(output.chainId);
        OutputVerificationLib._isThisOutputSettler(output.settler);
        if (block.timestamp > fillDeadline) revert FillDeadline();

        (,, uint256 bondAmount, bytes32 exclusiveFor, uint256 exclusiveUntil) = _readContext(output.context);
        if (block.timestamp < exclusiveUntil && solver != exclusiveFor) revert ExclusiveTo(exclusiveFor);

        bytes32 outputId = _outputIdentifier(output);
        ClaimedOrder storage claimedOrder = _claimedOrder[orderId][outputId];
        if (claimedOrder.status != Status.None) revert AlreadyClaimed(claimedOrder.solver);

        claimedOrder.solver = solver;
        claimedOrder.claimant = msg.sender;
        // block.timestamp <= fillDeadline <= type(uint32).max
        claimedOrder.claimTimestamp = uint32(block.timestamp);
        claimedOrder.claimHeight = SafeCast.toUint32(_getLatestBlockHeight());
        claimedOrder.status = Status.Claimed;
        // The above lines acts as a local re-entry guard. External calls are now allowed.

        if (bondAmount != 0) SafeERC20.safeTransferFrom(COLLATERAL_TOKEN, msg.sender, address(this), bondAmount);

        emit OutputClaimed(orderId, outputId, solver);
    }

    // --- Fill --- //

    /**
     * @notice Proves that a claimed output has been paid on Bitcoin, in the window blocks after the height of its
     * claim and with the confirmations it asks for. An unclosable output has no window: its payment can be in any
     * block.
     * @dev Attests the fill for the solver of the claim, with the time of the claim as the time of the fill. The
     * bond is sent to the caller of claim: if the token refuses to pay it, the call reverts. An output is proven once.
     * @param orderId Input chain order identifier.
     * @param output Output to prove has been filled.
     * @param blockNum Bitcoin block number of block that included the transaction that fills the output.
     * @param inclusionProof Context required to validate an output has been filled.
     * @param txOutIndex Index of the output in the transaction being proved.
     */
    function verify(
        bytes32 orderId,
        MandateOutput calldata output,
        uint256 blockNum,
        BtcTxProof calldata inclusionProof,
        uint256 txOutIndex
    ) external {
        ClaimedOrder storage claimedOrder = _claimedOrder[orderId][_outputIdentifier(output)];
        {
            Status status = claimedOrder.status;
            if (status != Status.Claimed) {
                if (status == Status.None) revert NotClaimed();
                if (status == Status.Filled) revert AlreadyFilled();
                revert OutputClosed();
            }
        }

        (uint256 window,, uint256 bondAmount,,) = _readContext(output.context);
        // An unclosable output has no window: the height of its claim is not read.
        if (output.context[0] != UNCLOSABLE_OUTPUT) {
            uint256 claimHeight = claimedOrder.claimHeight;
            if (blockNum <= claimHeight || blockNum > claimHeight + window) {
                revert OutsideWindow(claimHeight, window, blockNum);
            }
        }

        _validatePayment(output, blockNum, inclusionProof, txOutIndex);

        claimedOrder.status = Status.Filled;

        bytes32 solver = claimedOrder.solver;
        uint32 claimTimestamp = claimedOrder.claimTimestamp;
        bytes32 fillDescriptionHash =
            MandateOutputEncodingLib.hashFillDescription(solver, orderId, claimTimestamp, output);
        _attestations[block.chainid][output.oracle][address(this).toIdentifier()][fillDescriptionHash] = true;

        emit OutputFilled(orderId, solver, claimTimestamp, output, output.amount);
        emit OutputVerified(inclusionProof.txId);

        // The output is filled and attested. The external call is last.
        _sendCollateral(claimedOrder.claimant, bondAmount);
    }

    // --- Non-Fill --- //

    /**
     * @notice Attests that an output was not filled by a fill deadline.
     * @dev Permissionless. fillDeadline is named by the caller: the input settler rebuilds the attestation from the
     * deadline of the order, so an attestation for another deadline is inert.
     * An output that was claimed at or before fillDeadline is attested once its claim is closed. This call closes a
     * claim that has not been proven once the light client is far enough past the window of the claim, and sends
     * the bond to bondRecipient. If the token refuses to pay it, the call reverts and the claim stays open. The close
     * stands for every deadline. If the output has been proven the call reverts. The claim of an unclosable output is
     * not closed: the call reverts for it at any height.
     * An output that is not claimed, or was claimed after fillDeadline, is attested as it is, also if it has been
     * proven: a fill of such a claim has a time after fillDeadline.
     * @param orderId Input chain order identifier.
     * @param output The output that was not filled. Must target this oracle on this chain.
     * @param fillDeadline The fill deadline of the order. block.timestamp must exceed it.
     */
    function attestNotFilled(
        bytes32 orderId,
        MandateOutput calldata output,
        uint32 fillDeadline
    ) external {
        OutputVerificationLib._isThisChain(output.chainId);
        OutputVerificationLib._isThisOutputSettler(output.settler);
        if (block.timestamp <= fillDeadline) revert FillDeadlineNotPassed();

        (uint256 window, bytes32 bondRecipient, uint256 bondAmount,,) = _readContext(output.context);

        ClaimedOrder storage claimedOrder = _claimedOrder[orderId][_outputIdentifier(output)];
        Status status = claimedOrder.status;
        // Whether this call closes the claim.
        bool closes;
        if (status != Status.None && claimedOrder.claimTimestamp <= fillDeadline) {
            if (status == Status.Filled) revert AlreadyFilled();
            if (status == Status.Claimed) {
                if (output.context[0] == UNCLOSABLE_OUTPUT) revert NotClosable();
                uint256 tip = _getLatestBlockHeight();
                uint256 windowEnd = uint256(claimedOrder.claimHeight) + window;
                uint256 margin = uint256(_getNumConfirmations(output.token)) + TIMEOUT_CONFIRMATION_MARGIN;
                if (margin < TIMEOUT_MIN_BLOCKS) margin = TIMEOUT_MIN_BLOCKS;
                if (tip < windowEnd + margin) revert TooEarly();

                claimedOrder.status = Status.Closed;
                closes = true;
            }
        }

        bytes32 notFilledDescriptionHash =
            MandateOutputEncodingLib.hashNotFilledDescription(orderId, fillDeadline, output);
        _attestations[block.chainid][output.oracle][address(this).toIdentifier()][notFilledDescriptionHash] = true;

        emit OutputNotFilled(orderId, output, fillDeadline);

        // The claim is closed and the non-fill attested. The external call is last.
        if (closes) _sendCollateral(address(uint160(uint256(bondRecipient))), bondAmount);
    }

    // --- Collateral --- //

    /**
     * @notice Sends a bond to its receiver. Nothing is sent, and the token is not called, for 0.
     * @dev Called last by verify and attestNotFilled, after the output is settled. Reverts if the token refuses the
     * transfer, and the settlement with it.
     */
    function _sendCollateral(
        address to,
        uint256 amount
    ) internal {
        if (amount == 0) return;
        SafeERC20.safeTransfer(COLLATERAL_TOKEN, to, amount);
    }
}
