// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Test } from "forge-std/Test.sol";

import { InputSettlerBase } from "../../src/input/InputSettlerBase.sol";
import { MandateOutput } from "../../src/input/types/MandateOutputType.sol";
import { StandardOrder } from "../../src/input/types/StandardOrderType.sol";
import { BitcoinOracle } from "../../src/integrations/oracles/bitcoin/BitcoinOracle.sol";
import { BtcPrism } from "../../src/integrations/oracles/bitcoin/external/BtcPrism.sol";
import { Endian } from "../../src/integrations/oracles/bitcoin/external/Endian.sol";
import { TooFewConfirmations } from "../../src/integrations/oracles/bitcoin/external/interfaces/IBtcTxVerifier.sol";
import { BtcTxProof, ScriptMismatch } from "../../src/integrations/oracles/bitcoin/external/library/BtcProof.sol";
import { OutputVerificationLib } from "../../src/libs/OutputVerificationLib.sol";
import { BaseInputOracle } from "../../src/oracles/BaseInputOracle.sol";

import { MockERC20 } from "../mocks/MockERC20.sol";
import {
    BLOCK_BITS,
    BLOCK_HASH,
    BLOCK_HEADER,
    BLOCK_HEIGHT,
    BLOCK_TIME,
    EMBEDDED_DATA_RETURN,
    EMBED_PHASH,
    EMBED_RAW_TX,
    EMBED_SATS_AMOUNT,
    EMBED_TX_ID,
    EMBED_TX_INDEX,
    EMBED_TX_MERKLE_PROOF,
    EMBED_TX_OUTPUT_INDEX,
    EMBED_UTXO_TYPE,
    NEXT_BLOCK_HEADER,
    NEXT_BLOCK_HEIGHT,
    NEXT_BLOCK_TIME,
    NEXT_PHASH,
    NEXT_RAW_TX,
    NEXT_SATS_AMOUNT,
    NEXT_TX_ID,
    NEXT_TX_INDEX,
    NEXT_TX_MERKLE_PROOF,
    NEXT_TX_OUTPUT_INDEX,
    NEXT_UTXO_TYPE,
    PERIOD_START_TIME,
    PHASH,
    PREV_BLOCK_HEADER,
    PREV_BLOCK_TIME,
    RAW_TX,
    SATS_AMOUNT,
    TX_ID,
    TX_INDEX,
    TX_MERKLE_PROOF,
    TX_OUTPUT_INDEX,
    UTXO_TYPE
} from "../oracle/bitcoin/blocksinfo.t.sol";
import { RefEncodingLib } from "../util/RefEncodingLib.sol";

/// @dev A payment confirmed on Bitcoin mainnet, with everything needed to prove it.
struct Payment {
    uint256 blockNum;
    /// @dev Timestamp of the block of the payment. The oracle does not read it: no fill has this time.
    uint32 blockTime;
    BtcTxProof proof;
    uint256 txOutIndex;
    uint256 sats;
    bytes1 addressType;
    bytes20 pubkeyHash;
}

/**
 * @dev The Bitcoin side of an order with nothing mocked: the real light client follows the real mainnet headers
 * 858614 to 858640 and the real oracle verifies real mainnet payments against it. The headers, transactions and
 * Merkle proofs of 858614 to 858616 are those of test/oracle/bitcoin/blocksinfo.t.sol. The headers of 858617 to 858640
 * hold no payment of the fixture: they move the light client past the window of a claim. They are in
 * test/oracle/bitcoin/headers and were fetched with fetch_headers.py next to it.
 *
 * The light client is anchored at block 858614 and has to be given every later header, whose proof of work, parent
 * and difficulty bits it checks. The one constructor argument that is not real is `periodStartTime`, which is only
 * read at a retarget that no test here reaches.
 *
 * The claims of the fixture are made at CLAIM_TIME, while 858614 is the tip of the light client, and the fill has the
 * time of the claim. An output with a window has one of 2 blocks and is claimed before it is paid: a payment in
 * 858615 or 858616 fills it. The unclosable output of the fixture has no window: a payment in any block fills it.
 */
abstract contract BitcoinPayoutFixture is Test {
    bytes30 constant BITCOIN_AS_TOKEN = 0x000000000000000000000000BC0000000000000000000000000000000000;

    uint120 constant ANCHOR_HEIGHT = BLOCK_HEIGHT - 1;
    uint32 constant ANCHOR_TIME = uint32(PREV_BLOCK_TIME);
    /// @dev Timestamp of block 858615, which confirms payments A and B.
    uint32 constant PAYMENT_TIME = uint32(BLOCK_TIME);
    /// @dev Timestamp of block 858616, which confirms payment C.
    uint32 constant NEXT_PAYMENT_TIME = uint32(NEXT_BLOCK_TIME);

    /// @dev The headers after those of blocksinfo.t.sol: 858617 to 858640.
    string constant LATER_HEADERS = "test/oracle/bitcoin/headers/mainnet-858617-858640.bin";
    bytes32 constant LATER_HEADERS_SHA256 = 0xf68d2b2d61c980bd11ab8812e41b7c8f5b6831c6d32bc84aed0a3e50a0360730;
    uint256 constant FIRST_LATER_HEIGHT = 858617;
    uint256 constant LAST_HEIGHT = 858640;

    /// @dev Orders are made while 858614 is the tip of the light client, half an hour before its header timestamp.
    uint32 constant OPEN_TIME = ANCHOR_TIME - 30 minutes;
    /// @dev Outputs are claimed 10 minutes later, while 858614 is still the tip. It is the time of every fill.
    uint32 constant CLAIM_TIME = OPEN_TIME + 10 minutes;
    /// @dev After the timestamp of block 858620 and before that of 858621.
    uint32 constant FILL_DEADLINE = OPEN_TIME + 3 hours;
    uint32 constant PROOF_WINDOW = 6 hours;
    /// @dev After the timestamp of every block of the fixture.
    uint32 constant EXPIRES = FILL_DEADLINE + PROOF_WINDOW;

    /// @dev Blocks after the height of a claim in which the payment has to be.
    uint8 constant WINDOW = 2;
    /// @dev Last block in which a payment fills a claim made while 858614 is the tip: 858616.
    uint256 constant WINDOW_END = 858616;
    /// @dev Height of the light client from which such a claim, on an output that asks for at most 5 confirmations,
    /// is closed if it is not proven: 8 blocks past its window.
    uint256 constant CLOSE_HEIGHT = 858624;
    /// @dev A start time after the fill deadline of every order of these tests: the output is exclusive for good.
    uint32 constant NEVER = type(uint32).max;
    /// @dev Bond of a claim on an output that has one. The outputs that are exclusive to the user have none unless a
    /// test says so.
    uint96 constant BOND = 563_119e12;

    BtcPrism prism;
    BitcoinOracle bitcoinOracle;
    MockERC20 collateral;

    bytes laterHeaders;

    /// @dev Claims outputs, submits headers and proofs, attests non-fills and finalises orders. Has no part in any
    /// order.
    address relayer = makeAddr("relayer");

    // --- Deployment --- //

    function _blockHash(
        bytes memory header
    ) internal pure returns (bytes32) {
        return bytes32(Endian.reverse256(uint256(sha256(bytes.concat(sha256(header))))));
    }

    /// @dev Deploys the light client, the collateral token and the oracle, and moves to OPEN_TIME.
    function _deployBitcoin() internal {
        vm.warp(OPEN_TIME);
        prism = new BtcPrism(
            ANCHOR_HEIGHT, _blockHash(PREV_BLOCK_HEADER), ANCHOR_TIME, BLOCK_BITS, PERIOD_START_TIME, false
        );
        collateral = new MockERC20("Collateral", "COL", 18);
        bitcoinOracle = new BitcoinOracle(address(prism), address(collateral));

        laterHeaders = vm.readFileBinary(LATER_HEADERS);
        assertEq(sha256(laterHeaders), LATER_HEADERS_SHA256, "fixture");
        assertEq(laterHeaders.length, 80 * (LAST_HEIGHT - FIRST_LATER_HEIGHT + 1), "fixture length");
    }

    // --- Bitcoin --- //

    /// @dev 563,119 sats to a P2PKH script, the only output of a transaction in block 858615.
    function _paymentA() internal pure returns (Payment memory) {
        return Payment({
            blockNum: BLOCK_HEIGHT,
            blockTime: PAYMENT_TIME,
            proof: BtcTxProof({
                blockHeader: BLOCK_HEADER, txId: TX_ID, txIndex: TX_INDEX, txMerkleProof: TX_MERKLE_PROOF, rawTx: RAW_TX
            }),
            txOutIndex: TX_OUTPUT_INDEX,
            sats: SATS_AMOUNT,
            addressType: UTXO_TYPE,
            pubkeyHash: PHASH
        });
    }

    /// @dev 188,950 sats to a P2PKH script, followed by an OP_RETURN output, in block 858615.
    function _paymentB() internal pure returns (Payment memory) {
        return Payment({
            blockNum: BLOCK_HEIGHT,
            blockTime: PAYMENT_TIME,
            proof: BtcTxProof({
                blockHeader: BLOCK_HEADER,
                txId: EMBED_TX_ID,
                txIndex: EMBED_TX_INDEX,
                txMerkleProof: EMBED_TX_MERKLE_PROOF,
                rawTx: EMBED_RAW_TX
            }),
            txOutIndex: EMBED_TX_OUTPUT_INDEX,
            sats: EMBED_SATS_AMOUNT,
            addressType: EMBED_UTXO_TYPE,
            pubkeyHash: EMBED_PHASH
        });
    }

    /// @dev 938,435 sats to a P2WPKH script, the only output of a transaction in block 858616.
    function _paymentC() internal pure returns (Payment memory) {
        return Payment({
            blockNum: NEXT_BLOCK_HEIGHT,
            blockTime: NEXT_PAYMENT_TIME,
            proof: BtcTxProof({
                blockHeader: NEXT_BLOCK_HEADER,
                txId: NEXT_TX_ID,
                txIndex: NEXT_TX_INDEX,
                txMerkleProof: NEXT_TX_MERKLE_PROOF,
                rawTx: NEXT_RAW_TX
            }),
            txOutIndex: NEXT_TX_OUTPUT_INDEX,
            sats: NEXT_SATS_AMOUNT,
            addressType: NEXT_UTXO_TYPE,
            pubkeyHash: NEXT_PHASH
        });
    }

    /// @dev The mainnet header of a block above the anchor.
    function _header(
        uint256 height
    ) internal view returns (bytes memory header) {
        if (height == BLOCK_HEIGHT) return BLOCK_HEADER;
        if (height == NEXT_BLOCK_HEIGHT) return NEXT_BLOCK_HEADER;
        require(height >= FIRST_LATER_HEIGHT && height <= LAST_HEIGHT, "no header in the fixture");

        bytes memory headers = laterHeaders;
        uint256 offset = 80 * (height - FIRST_LATER_HEIGHT);
        header = new bytes(80);
        for (uint256 i; i < 80; ++i) {
            header[i] = headers[offset + i];
        }
    }

    /// @dev The timestamp of a header: 4 little-endian bytes at offset 68.
    function _headerTime(
        bytes memory header
    ) internal pure returns (uint32) {
        return uint32(uint8(header[68])) | uint32(uint8(header[69])) << 8 | uint32(uint8(header[70])) << 16
            | uint32(uint8(header[71])) << 24;
    }

    /// @notice Gives the light client the headers up to `height`. No header is submitted before its own timestamp.
    function _mineTo(
        uint256 height
    ) internal {
        for (uint256 next = prism.getLatestBlockHeight() + 1; next <= height; ++next) {
            bytes memory header = _header(next);
            uint32 time = _headerTime(header);
            if (vm.getBlockTimestamp() < time) vm.warp(time);
            vm.prank(relayer);
            prism.submit(next, header);
        }
    }

    /// @notice Confirms a payment: the light client is given the headers up to its block.
    function _mine(
        Payment memory payment
    ) internal {
        _mineTo(payment.blockNum);
    }

    // --- Outputs --- //

    function _id(
        address account
    ) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(account)));
    }

    /// @dev The context of an output that only `exclusiveFor` can be named the solver of, until `startTime`:
    /// 0xbe | window (1) | bondRecipient (32) | bondAmount (12) | exclusiveFor (32) | startTime (4).
    function _context(
        uint8 window,
        address bondRecipient,
        uint96 bondAmount,
        bytes32 exclusiveFor,
        uint32 startTime
    ) internal pure returns (bytes memory) {
        return abi.encodePacked(bytes1(0xbe), window, _id(bondRecipient), bondAmount, exclusiveFor, startTime);
    }

    /// @dev The context of the fixture, of an output a user pays: only `exclusiveFor` can be named the solver of its
    /// claim, the claim takes no bond and is never closed, and the payment can be in any block.
    /// 0xbf | exclusiveFor (32). The oracle credits the fill to `exclusiveFor` once the output is claimed in its name.
    function _context(
        bytes32 exclusiveFor
    ) internal pure returns (bytes memory) {
        return abi.encodePacked(bytes1(0xbf), exclusiveFor);
    }

    /// @dev An output that is exclusive to `exclusiveFor` for good as well, with a window of `window` blocks and no
    /// bond, whose claim is closed if it is not proven: 0xbe with a start time of 0xffffffff.
    function _closableContext(
        uint8 window,
        address exclusiveFor
    ) internal pure returns (bytes memory) {
        return _context(window, address(0), 0, _id(exclusiveFor), NEVER);
    }

    /// @dev With the window of the fixture, of 2 blocks.
    function _closableContext(
        address exclusiveFor
    ) internal pure returns (bytes memory) {
        return _closableContext(WINDOW, exclusiveFor);
    }

    function _context(
        address exclusiveFor
    ) internal pure returns (bytes memory) {
        return _context(_id(exclusiveFor));
    }

    /// @dev The context of an output anyone can claim for any solver, with a bond:
    /// 0xb0 | window (1) | bondRecipient (32) | bondAmount (12).
    function _openContext(
        address bondRecipient
    ) internal pure returns (bytes memory) {
        return abi.encodePacked(bytes1(0xb0), WINDOW, _id(bondRecipient), BOND);
    }

    /// @notice The output that `payment` pays: its script and its amount, to be proven by the oracle on this chain.
    function _output(
        Payment memory payment,
        uint8 confirmations,
        bytes memory context
    ) internal view returns (MandateOutput memory) {
        return MandateOutput({
            oracle: _id(address(bitcoinOracle)),
            settler: _id(address(bitcoinOracle)),
            chainId: block.chainid,
            token: bytes32(bytes.concat(BITCOIN_AS_TOKEN, bytes1(confirmations), payment.addressType)),
            amount: payment.sats,
            recipient: bytes32(payment.pubkeyHash),
            callbackData: hex"",
            context: context
        });
    }

    function _output(
        Payment memory payment,
        bytes memory context
    ) internal view returns (MandateOutput memory) {
        return _output(payment, 1, context);
    }

    // --- Oracle --- //

    /// @notice Claims an output in the name of `solverId`, as `relayer`. Makes no other call, so that it can follow
    /// vm.expectRevert.
    /// @param fillDeadline The deadline the caller names. The claim reverts after it.
    function _claim(
        bytes32 orderId,
        MandateOutput memory output,
        bytes32 solverId,
        uint32 fillDeadline
    ) internal {
        vm.prank(relayer);
        bitcoinOracle.claim(solverId, orderId, output, fillDeadline);
    }

    /// @notice Proves `payment` for a claimed output. The fill has the time of the claim. Anyone can submit the
    /// proof.
    function _prove(
        bytes32 orderId,
        MandateOutput memory output,
        Payment memory payment
    ) internal {
        vm.prank(relayer);
        bitcoinOracle.verify(orderId, output, payment.blockNum, payment.proof, payment.txOutIndex);
    }

    /// @notice Attests that an output was not filled by `fillDeadline`, as `relayer`.
    function _attestNotFilled(
        bytes32 orderId,
        MandateOutput memory output,
        uint32 fillDeadline
    ) internal {
        vm.prank(relayer);
        bitcoinOracle.attestNotFilled(orderId, output, fillDeadline);
    }

    /// @dev Whether the oracle, read as an input oracle, holds the fill. Written independently of the production
    /// encoding of a fill.
    function _isAttested(
        bytes32 orderId,
        MandateOutput memory output,
        bytes32 solverId,
        uint32 timestamp
    ) internal view returns (bool) {
        bytes memory fill = RefEncodingLib.encodeFillDescriptionMemory(solverId, orderId, timestamp, output);
        return bitcoinOracle.isProven(output.chainId, output.oracle, output.settler, keccak256(fill));
    }

    /// @dev Whether the oracle, read as an input oracle, holds the non-fill of an output for a deadline.
    function _isNotFilledAttested(
        bytes32 orderId,
        MandateOutput memory output,
        uint32 fillDeadline
    ) internal view returns (bool) {
        bytes memory nonFill = RefEncodingLib.encodeNotFilledDescriptionMemory(orderId, fillDeadline, output);
        return bitcoinOracle.isProven(output.chainId, output.oracle, output.settler, keccak256(nonFill));
    }

    /// @dev How the claim of an output ended, as the oracle holds it.
    function _status(
        bytes32 orderId,
        MandateOutput memory output
    ) internal view returns (BitcoinOracle.Status status) {
        (,,,, status) =
            bitcoinOracle._claimedOrder(orderId, keccak256(RefEncodingLib.encodeMandateOutputMemory(output)));
    }
}

/**
 * @dev Bitcoin to EVM orders end to end on the same-chain route: the BitcoinOracle is the order's input oracle and the
 * output's oracle and settler, on the chain of the input settler. Each test runs against both hookless settlers, which
 * implement the hooks below; what only one of them can do is tested next to its hooks.
 *
 * The actors: the solver is `order.user`. It locks the input and is the owner of the Bitcoin address of the order's
 * output. `user` is the EVM address of the user that pays that Bitcoin address: the output is unclosable and exclusive
 * to it (0xbf with exclusiveFor = user), so only a claim in its name is accepted, the claim is never closed, the oracle
 * credits the fill to it and the settler pays it. `relayer` makes every claim and submits every header, proof, non-fill
 * and finalisation, and has no part in any order. The user sends no transaction on this chain.
 */
abstract contract BitcoinPayoutScenarios is BitcoinPayoutFixture {
    uint256 constant AMOUNT = 1000e18;

    address user = makeAddr("user");
    address otherUser = makeAddr("otherUser");

    // --- Settler hooks --- //

    /// @dev The sponsor of every order. Declared by the test base of each settler, as is the input token.
    function _solver() internal view virtual returns (address);

    function _token() internal view virtual returns (MockERC20);

    /// @dev What an order names as its input: the token, or the resource lock of the token.
    function _input() internal view virtual returns (uint256);

    function _orderId(
        StandardOrder memory order
    ) internal view virtual returns (bytes32);

    /// @notice Locks the input of an order: mints it to the solver and escrows it, or deposits it in The Compact.
    function _lock(
        StandardOrder memory order
    ) internal virtual;

    /// @notice The solver's tokens that are locked for its orders.
    function _locked() internal view virtual returns (uint256);

    /// @notice Finalises as `relayer`. Makes no other call, so that it can follow vm.expectRevert.
    function _finalise(
        StandardOrder memory order,
        bytes32 solverId,
        uint32 timestamp,
        bytes32 destination
    ) internal virtual;

    /// @dev The error of a finalise whose destination is not the attested solver.
    function _notSolverError(
        bytes32 solverId,
        bytes32 destination
    ) internal pure virtual returns (bytes memory);

    /// @dev The error of a finalise of an order that has been finalised.
    function _finalisedError() internal pure virtual returns (bytes memory);

    /// @notice Takes the input of an order that was not finalised back to the solver, once the order has expired.
    function _reclaim(
        StandardOrder memory order
    ) internal virtual;

    // --- Helpers --- //

    function _order(
        MandateOutput memory output,
        uint256 nonce
    ) internal view returns (StandardOrder memory order) {
        uint256[2][] memory inputs = new uint256[2][](1);
        inputs[0] = [_input(), AMOUNT];
        MandateOutput[] memory outputs = new MandateOutput[](1);
        outputs[0] = output;

        order = StandardOrder({
            user: _solver(),
            nonce: nonce,
            originChainId: block.chainid,
            expires: EXPIRES,
            fillDeadline: FILL_DEADLINE,
            inputOracle: address(bitcoinOracle),
            inputs: inputs,
            outputs: outputs
        });
    }

    /// @dev An order for payment A whose fill is credited to `user`.
    function _order() internal view returns (StandardOrder memory) {
        return _order(_output(_paymentA(), _context(user)), 0);
    }

    /// @notice Locks the input of an order and, at CLAIM_TIME and while 858614 is the tip of the light client, claims
    /// its output in the name of `solverId`.
    function _lockAndClaim(
        StandardOrder memory order,
        bytes32 solverId
    ) internal returns (bytes32 orderId) {
        orderId = _orderId(order);
        _lock(order);
        vm.warp(CLAIM_TIME);
        assertEq(prism.getLatestBlockHeight(), ANCHOR_HEIGHT, "claim height");
        _claim(orderId, order.outputs[0], solverId, order.fillDeadline);
    }

    function _lockAndClaim(
        StandardOrder memory order,
        address account
    ) internal returns (bytes32 orderId) {
        return _lockAndClaim(order, _id(account));
    }

    function _balance(
        address account
    ) internal view returns (uint256) {
        return _token().balanceOf(account);
    }

    function _assertNotFinalisable(
        StandardOrder memory order,
        address account,
        uint32 timestamp
    ) internal {
        vm.expectRevert(BaseInputOracle.NotProven.selector);
        _finalise(order, _id(account), timestamp, _id(account));
    }

    // --- 1. Open, claim, prove, finalise --- //

    /// @dev Nothing here is mocked: the light client is given the mainnet header of block 858615 and the oracle is
    /// given the mainnet transaction f1051a6d...9cfb with its Merkle proof. The relayer claims the output in the name
    /// of the user before the payment is mined. The output has no bond: no collateral is posted.
    function test_settle() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order();
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _orderId(order);
        assertEq(output.context.length, 33);

        _lock(order);
        assertEq(_locked(), AMOUNT);
        assertEq(_balance(_solver()), 0);

        // The output is exclusive to the user: nobody can be named the solver in its place, by any caller.
        vm.warp(CLAIM_TIME);
        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.ExclusiveTo.selector, _id(user)));
        _claim(orderId, output, _id(relayer), order.fillDeadline);
        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.ExclusiveTo.selector, _id(user)));
        _claim(orderId, output, _id(_solver()), order.fillDeadline);

        vm.expectEmit();
        emit BitcoinOracle.OutputClaimed(
            orderId, keccak256(RefEncodingLib.encodeMandateOutputMemory(output)), _id(user)
        );
        _claim(orderId, output, _id(user), order.fillDeadline);
        assertEq(uint8(_status(orderId, output)), uint8(BitcoinOracle.Status.Claimed));
        // Claimed once.
        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.AlreadyClaimed.selector, _id(user)));
        _claim(orderId, output, _id(user), order.fillDeadline);

        // The payment is not on the chain the light client follows yet.
        _assertNotFinalisable(order, user, CLAIM_TIME);

        _mine(payment);
        assertEq(prism.getLatestBlockHeight(), BLOCK_HEIGHT);
        assertEq(prism.getBlockHash(BLOCK_HEIGHT), BLOCK_HASH);

        // Confirmed, but not proven to the oracle.
        _assertNotFinalisable(order, user, CLAIM_TIME);

        // The fill has the time of the claim, not of the block of the payment or of the proof.
        assertEq(vm.getBlockTimestamp(), payment.blockTime);
        vm.expectEmit();
        emit BitcoinOracle.OutputFilled(orderId, _id(user), CLAIM_TIME, output, payment.sats);
        vm.expectEmit();
        emit BitcoinOracle.OutputVerified(payment.proof.txId);
        _prove(orderId, output, payment);
        assertTrue(_isAttested(orderId, output, _id(user), CLAIM_TIME));
        assertFalse(_isAttested(orderId, output, _id(user), payment.blockTime));
        assertEq(uint8(_status(orderId, output)), uint8(BitcoinOracle.Status.Filled));
        assertEq(collateral.totalSupply(), 0);
        // Proven once.
        vm.expectRevert(BitcoinOracle.AlreadyFilled.selector);
        _prove(orderId, output, payment);

        // The fill is attested for the user at the time of the claim, and for nothing else: not for another solver,
        // not for whoever claimed, proved or finalises and not at another time.
        vm.expectRevert(BaseInputOracle.NotProven.selector);
        _finalise(order, _id(otherUser), CLAIM_TIME, _id(otherUser));
        _assertNotFinalisable(order, otherUser, CLAIM_TIME);
        _assertNotFinalisable(order, relayer, CLAIM_TIME);
        _assertNotFinalisable(order, _solver(), CLAIM_TIME);
        _assertNotFinalisable(order, user, CLAIM_TIME - 1);
        _assertNotFinalisable(order, user, CLAIM_TIME + 1);
        _assertNotFinalisable(order, user, payment.blockTime);
        _assertNotFinalisable(order, user, ANCHOR_TIME);
        // The input goes to the attested solver and nowhere else.
        vm.expectRevert(_notSolverError(_id(user), _id(relayer)));
        _finalise(order, _id(user), CLAIM_TIME, _id(relayer));

        vm.expectEmit();
        emit InputSettlerBase.Finalised(orderId, _id(user), _id(user));
        _finalise(order, _id(user), CLAIM_TIME, _id(user));

        assertEq(_balance(user), AMOUNT);
        assertEq(_balance(_solver()), 0);
        assertEq(_balance(relayer), 0);
        assertEq(_locked(), 0);

        // Finalised once.
        vm.expectRevert(_finalisedError());
        _finalise(order, _id(user), CLAIM_TIME, _id(user));
        assertEq(_balance(user), AMOUNT);
    }

    /// @dev A payment to a witness program, and a payment whose transaction carries an OP_RETURN output. The oracle
    /// reads the callback data of an output as the data that OP_RETURN has to hold. The settler reads neither.
    function test_settle_other_real_payments() external {
        Payment[2] memory payments = [_paymentC(), _paymentB()];
        address[2] memory users = [user, otherUser];
        StandardOrder[2] memory orders;

        // Both outputs are claimed before either payment is mined.
        for (uint256 i; i < payments.length; ++i) {
            MandateOutput memory output = _output(payments[i], _context(users[i]));
            if (i == 1) output.callbackData = EMBEDDED_DATA_RETURN;
            orders[i] = _order(output, i);
            _lockAndClaim(orders[i], users[i]);
        }

        for (uint256 i; i < payments.length; ++i) {
            _mine(payments[i]);
            _prove(_orderId(orders[i]), orders[i].outputs[0], payments[i]);

            _finalise(orders[i], _id(users[i]), CLAIM_TIME, _id(users[i]));
            assertEq(_balance(users[i]), AMOUNT);
        }
        assertEq(_locked(), 0);
    }

    /// @dev The oracle requires the OP_RETURN an output asks for: payment A, which has none, does not prove it.
    function test_payment_without_the_embedded_data_is_not_proven() external {
        Payment memory payment = _paymentA();
        MandateOutput memory output = _output(payment, _context(user));
        output.callbackData = EMBEDDED_DATA_RETURN;
        StandardOrder memory order = _order(output, 0);
        bytes32 orderId = _lockAndClaim(order, user);

        _mine(payment);
        // The payment is the last output of its transaction: there is no output after it to read.
        vm.expectRevert(abi.encodeWithSignature("Panic(uint256)", 0x32));
        _prove(orderId, output, payment);
        // The claim stands: it is the payment that was refused.
        assertEq(uint8(_status(orderId, output)), uint8(BitcoinOracle.Status.Claimed));
        _assertNotFinalisable(order, user, CLAIM_TIME);

        _reclaim(order);
        assertEq(_balance(_solver()), AMOUNT);
    }

    /// @dev An output that asks for 2 confirmations can be proven once the light client has the next header.
    function test_settle_after_confirmations() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order(_output(payment, 2, _context(user)), 0);
        bytes32 orderId = _lockAndClaim(order, user);

        _mineTo(BLOCK_HEIGHT);
        vm.expectRevert(abi.encodeWithSelector(TooFewConfirmations.selector, 1, 2));
        _prove(orderId, order.outputs[0], payment);
        _assertNotFinalisable(order, user, CLAIM_TIME);

        _mineTo(NEXT_BLOCK_HEIGHT);
        _prove(orderId, order.outputs[0], payment);
        // The fill keeps the time of the claim.
        _finalise(order, _id(user), CLAIM_TIME, _id(user));
        assertEq(_balance(user), AMOUNT);
    }

    // --- Unclosable outputs --- //

    /// @dev The user paid after the claim and nobody has proven the payment when the light client reaches
    /// the height at which the claim of a closable output is closed, 858624, nor 16 blocks later. The claim of the
    /// unclosable output the user was shown is not closed: no non-fill is attested, whoever asks, and the payment is
    /// proven and the user paid when the proof comes.
    function test_unclosable_output_paid_and_proven_late_is_not_closed_and_pays_the_user() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order();
        MandateOutput memory output = order.outputs[0];
        assertEq(output.context.length, 33);
        assertEq(bytes1(output.context), bytes1(0xbf));
        bytes32 orderId = _lockAndClaim(order, user);

        uint256[2] memory heights = [CLOSE_HEIGHT, 858640];
        for (uint256 i; i < heights.length; ++i) {
            _mineTo(heights[i]);
            assertGt(vm.getBlockTimestamp(), FILL_DEADLINE);
            vm.expectRevert(BitcoinOracle.NotClosable.selector);
            vm.prank(_solver());
            bitcoinOracle.attestNotFilled(orderId, output, FILL_DEADLINE);
            vm.expectRevert(BitcoinOracle.NotClosable.selector);
            _attestNotFilled(orderId, output, FILL_DEADLINE);
            assertFalse(_isNotFilledAttested(orderId, output, FILL_DEADLINE));
            assertEq(uint8(_status(orderId, output)), uint8(BitcoinOracle.Status.Claimed));
        }

        assertLt(vm.getBlockTimestamp(), EXPIRES);
        _prove(orderId, output, payment);
        assertTrue(_isAttested(orderId, output, _id(user), CLAIM_TIME));
        _finalise(order, _id(user), CLAIM_TIME, _id(user));
        assertEq(_balance(user), AMOUNT);
        assertEq(_balance(_solver()), 0);
        assertEq(_locked(), 0);
    }

    /// @dev The output is claimed in the name of the user, who never pays. The claim is not closed and no non-fill
    /// is attested, so the input stays locked until the order expires and then returns to the solver. An order with
    /// an unclosable output needs an `expires` the solver accepts to wait for.
    function test_unclosable_output_claimed_and_unpaid_returns_to_the_solver_at_expiry_only() external {
        MandateOutput memory output = _output(_paymentA(), _context(user));
        output.recipient = bytes32(bytes20(keccak256("a Bitcoin address that is never paid")));
        StandardOrder memory order = _order(output, 0);
        bytes32 orderId = _lockAndClaim(order, user);

        _mineTo(858640);
        assertGt(vm.getBlockTimestamp(), FILL_DEADLINE);
        vm.expectRevert(BitcoinOracle.NotClosable.selector);
        _attestNotFilled(orderId, output, FILL_DEADLINE);
        assertEq(_locked(), AMOUNT);
        _assertNotFinalisable(order, user, CLAIM_TIME);

        _reclaim(order);
        assertEq(_balance(_solver()), AMOUNT);
        assertEq(_balance(user), 0);
        assertEq(_locked(), 0);
        // Not after the order has expired either.
        vm.expectRevert(BitcoinOracle.NotClosable.selector);
        _attestNotFilled(orderId, output, FILL_DEADLINE);
    }

    /// @dev An unclosable output has no window and the height of its claim is not read. The user pays before anyone
    /// has claimed the output, and the claim is made 2 blocks after the block of the payment, right before the proof:
    /// the payment is proven and the user is paid. The fill has the time of that claim, which is before the fill
    /// deadline of the order.
    function test_unclosable_output_claimed_after_its_payment_pays_the_user() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order();
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _orderId(order);
        _lock(order);

        _mineTo(payment.blockNum + 2);
        vm.expectRevert(BitcoinOracle.NotClaimed.selector);
        _prove(orderId, output, payment);

        uint32 claimTime = uint32(vm.getBlockTimestamp());
        assertGt(claimTime, payment.blockTime);
        assertLt(claimTime, order.fillDeadline);
        assertEq(prism.getLatestBlockHeight(), payment.blockNum + 2);
        _claim(orderId, output, _id(user), order.fillDeadline);
        _prove(orderId, output, payment);

        assertTrue(_isAttested(orderId, output, _id(user), claimTime));
        _finalise(order, _id(user), claimTime, _id(user));
        assertEq(_balance(user), AMOUNT);
        assertEq(_locked(), 0);
    }

    /// @dev The fill deadline bounds the claim also when the claim is left for after the payment. The user paid
    /// before the fill deadline and nobody claimed the output until after it: the non-fill is attested, the claim
    /// that comes then is proven with a time the settler refuses, and the solver keeps its input.
    function test_unclosable_output_paid_in_time_and_claimed_after_the_fill_deadline_is_not_finalised() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order();
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _orderId(order);
        _lock(order);

        _mine(payment);
        assertLt(payment.blockTime, order.fillDeadline);

        uint32 claimTime = order.fillDeadline + 1;
        vm.warp(claimTime);
        _attestNotFilled(orderId, output, order.fillDeadline);
        assertTrue(_isNotFilledAttested(orderId, output, order.fillDeadline));

        vm.expectRevert(BitcoinOracle.FillDeadline.selector);
        _claim(orderId, output, _id(user), order.fillDeadline);
        _claim(orderId, output, _id(user), type(uint32).max);
        _prove(orderId, output, payment);
        assertTrue(_isAttested(orderId, output, _id(user), claimTime));

        vm.expectRevert(abi.encodeWithSelector(InputSettlerBase.FilledTooLate.selector, order.fillDeadline, claimTime));
        _finalise(order, _id(user), claimTime, _id(user));
        _assertNotFinalisable(order, user, order.fillDeadline);

        // The user has paid on Bitcoin and the solver keeps its input.
        _reclaim(order);
        assertEq(_balance(_solver()), AMOUNT);
        assertEq(_balance(user), 0);
    }

    /// @dev Nobody can be named the solver of an unclosable output but the user it is exclusive to, at any time.
    function test_revert_claim_unclosable_output_for_another_account() external {
        StandardOrder memory order = _order();
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _orderId(order);
        _lock(order);

        uint32[2] memory times = [CLAIM_TIME, FILL_DEADLINE];
        address[3] memory others = [otherUser, relayer, _solver()];
        for (uint256 i; i < times.length; ++i) {
            vm.warp(times[i]);
            for (uint256 j; j < others.length; ++j) {
                vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.ExclusiveTo.selector, _id(user)));
                _claim(orderId, output, _id(others[j]), order.fillDeadline);
            }
        }
        _claim(orderId, output, _id(user), order.fillDeadline);
        assertEq(uint8(_status(orderId, output)), uint8(BitcoinOracle.Status.Claimed));
        assertEq(collateral.balanceOf(address(bitcoinOracle)), 0);
    }

    // --- 2. Never paid --- //

    function test_unpaid_order_returns_to_solver() external {
        MandateOutput memory output = _output(_paymentA(), _context(user));
        output.recipient = bytes32(bytes20(keccak256("a Bitcoin address that is never paid")));
        StandardOrder memory order = _order(output, 0);
        bytes32 orderId = _lockAndClaim(order, user);

        // Bitcoin moves on without a payment for the order: no payment of the fixture proves it.
        _mineTo(WINDOW_END);
        Payment[3] memory payments = [_paymentA(), _paymentB(), _paymentC()];
        for (uint256 i; i < payments.length; ++i) {
            vm.expectPartialRevert(ScriptMismatch.selector);
            _prove(orderId, output, payments[i]);
            _assertNotFinalisable(order, user, CLAIM_TIME);
        }

        _reclaim(order);
        assertEq(_balance(_solver()), AMOUNT);
        assertEq(_balance(user), 0);
        assertEq(_locked(), 0);
    }

    /// @dev A payment of another amount to the script of the order proves nothing.
    function test_underpaid_order_returns_to_solver() external {
        Payment memory payment = _paymentA();
        MandateOutput memory output = _output(payment, _context(user));
        output.amount = payment.sats + 1;
        StandardOrder memory order = _order(output, 0);
        bytes32 orderId = _lockAndClaim(order, user);

        _mine(payment);
        vm.expectRevert(BitcoinOracle.BadAmount.selector);
        _prove(orderId, output, payment);
        _assertNotFinalisable(order, user, CLAIM_TIME);

        _reclaim(order);
        assertEq(_balance(_solver()), AMOUNT);
        assertEq(_balance(user), 0);
    }

    // --- 3. The claim decides the time of the fill --- //

    /// @dev An output that is not claimed cannot be proven, however the payment was made.
    function test_revert_prove_unclaimed_output() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order();
        bytes32 orderId = _orderId(order);
        _lock(order);

        _mine(payment);
        vm.expectRevert(BitcoinOracle.NotClaimed.selector);
        _prove(orderId, order.outputs[0], payment);
        _assertNotFinalisable(order, user, CLAIM_TIME);
        _assertNotFinalisable(order, user, payment.blockTime);

        // The user has paid on Bitcoin and the solver keeps its input.
        _reclaim(order);
        assertEq(_balance(_solver()), AMOUNT);
        assertEq(_balance(user), 0);
    }

    /// @dev The fill has the time of the claim. A payment mined in a block timestamped after the fill deadline, and
    /// proven after it, settles an order whose output was claimed before it: no Bitcoin timestamp is read.
    function test_payment_mined_after_the_fill_deadline_settles_on_a_claim_before_it() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order();
        order.fillDeadline = payment.blockTime - 1;
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _lockAndClaim(order, user);
        assertLt(CLAIM_TIME, order.fillDeadline);

        _mine(payment);
        assertGt(vm.getBlockTimestamp(), order.fillDeadline);
        _prove(orderId, output, payment);
        assertTrue(_isAttested(orderId, output, _id(user), CLAIM_TIME));
        assertFalse(_isAttested(orderId, output, _id(user), payment.blockTime));

        // The time of the block of the payment is not the time of the fill, and is after the deadline.
        vm.expectRevert(
            abi.encodeWithSelector(InputSettlerBase.FilledTooLate.selector, order.fillDeadline, payment.blockTime)
        );
        _finalise(order, _id(user), payment.blockTime, _id(user));

        _finalise(order, _id(user), CLAIM_TIME, _id(user));
        assertEq(_balance(user), AMOUNT);
        assertEq(_locked(), 0);
    }

    /// @dev The output is claimed after the fill deadline of the order, by naming a later one: the oracle does not
    /// know the order. The payment is proven, the fill is attested with the time of the claim, and the settler
    /// refuses it.
    function test_claim_after_the_fill_deadline_is_attested_but_not_finalised() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order();
        order.fillDeadline = CLAIM_TIME - 1;
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _orderId(order);
        _lock(order);

        // A caller that names the deadline of the order is protected from claiming late.
        vm.warp(CLAIM_TIME);
        vm.expectRevert(BitcoinOracle.FillDeadline.selector);
        _claim(orderId, output, _id(user), order.fillDeadline);
        _claim(orderId, output, _id(user), type(uint32).max);

        _mine(payment);
        _prove(orderId, output, payment);
        assertTrue(_isAttested(orderId, output, _id(user), CLAIM_TIME));

        vm.expectRevert(abi.encodeWithSelector(InputSettlerBase.FilledTooLate.selector, order.fillDeadline, CLAIM_TIME));
        _finalise(order, _id(user), CLAIM_TIME, _id(user));
        // A time at or before the deadline was never attested.
        _assertNotFinalisable(order, user, order.fillDeadline);
        _assertNotFinalisable(order, user, OPEN_TIME);

        // The user has paid on Bitcoin and the solver keeps its input.
        _reclaim(order);
        assertEq(_balance(_solver()), AMOUNT);
        assertEq(_balance(user), 0);
    }

    // --- 4. The window of the claim --- //
    // The outputs of these orders are closable (0xbe): the unclosable output of the fixture has no window.

    /// @dev A payment in a block the light client already had at the claim can never be proven: the output was
    /// claimed too late for it, and it cannot be claimed again. So is a payment made before its order existed, if
    /// the light client had its block at the claim.
    function test_revert_prove_payment_in_block_at_claim_height() external {
        Payment memory payment = _paymentA();
        _mine(payment);

        StandardOrder memory order = _order(_output(payment, _closableContext(user)), 0);
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _orderId(order);
        _lock(order);
        // The claim is made while 858615, the block of the payment, is the tip, at the time of its header.
        assertEq(prism.getLatestBlockHeight(), 858615);
        assertEq(vm.getBlockTimestamp(), PAYMENT_TIME);
        _claim(orderId, output, _id(user), order.fillDeadline);

        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.OutsideWindow.selector, 858615, 2, 858615));
        _prove(orderId, output, payment);
        // Nor once the window has more blocks.
        _mineTo(858617);
        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.OutsideWindow.selector, 858615, 2, 858615));
        _prove(orderId, output, payment);

        assertFalse(_isAttested(orderId, output, _id(user), PAYMENT_TIME));
        assertFalse(_isAttested(orderId, output, _id(user), CLAIM_TIME));
        _assertNotFinalisable(order, user, PAYMENT_TIME);
        assertEq(_locked(), AMOUNT);

        // The user has paid on Bitcoin and the solver takes its input back.
        _reclaim(order);
        assertEq(_balance(_solver()), AMOUNT);
        assertEq(_balance(user), 0);
        assertEq(_locked(), 0);
    }

    /// @dev Claims made while 858614 is the tip, with a window of 2 blocks: a payment in 858615, the first block of
    /// the window, and a payment in 858616, its last, both settle.
    function test_payment_in_first_and_last_block_of_the_window_settles() external {
        Payment[2] memory payments = [_paymentA(), _paymentC()];
        assertEq(payments[0].blockNum, ANCHOR_HEIGHT + 1);
        assertEq(payments[1].blockNum, ANCHOR_HEIGHT + WINDOW);
        address[2] memory users = [user, otherUser];
        StandardOrder[2] memory orders;

        for (uint256 i; i < payments.length; ++i) {
            orders[i] = _order(_output(payments[i], _closableContext(users[i])), i);
            _lockAndClaim(orders[i], users[i]);
        }

        _mineTo(WINDOW_END);
        for (uint256 i; i < payments.length; ++i) {
            _prove(_orderId(orders[i]), orders[i].outputs[0], payments[i]);
            _finalise(orders[i], _id(users[i]), CLAIM_TIME, _id(users[i]));
            assertEq(_balance(users[i]), AMOUNT);
        }
        assertEq(_locked(), 0);
    }

    /// @dev A claim made while 858614 is the tip, with a window of 1 block: a payment in 858616, 1 block past the
    /// window, can never be proven.
    function test_revert_prove_payment_one_block_past_the_window() external {
        Payment memory payment = _paymentC();
        StandardOrder memory order = _order(_output(payment, _closableContext(1, user)), 0);
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _lockAndClaim(order, user);

        _mine(payment);
        assertEq(payment.blockNum, 858616);
        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.OutsideWindow.selector, 858614, 1, 858616));
        _prove(orderId, output, payment);
        assertFalse(_isAttested(orderId, output, _id(user), CLAIM_TIME));
        _assertNotFinalisable(order, user, CLAIM_TIME);

        // The user has paid on Bitcoin and the solver takes its input back.
        _reclaim(order);
        assertEq(_balance(_solver()), AMOUNT);
        assertEq(_balance(user), 0);
        assertEq(_locked(), 0);
    }

    /// @dev With a window of 1 block, the block after the claim is the first and the last of the window.
    function test_payment_in_the_only_block_of_the_window_settles() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order(_output(payment, _closableContext(1, user)), 0);
        bytes32 orderId = _lockAndClaim(order, user);

        _mine(payment);
        _prove(orderId, order.outputs[0], payment);
        _finalise(order, _id(user), CLAIM_TIME, _id(user));
        assertEq(_balance(user), AMOUNT);
    }

    /// @dev A proof has no time limit of its own. More than a day after the block of the payment, the payment is
    /// proven and the order settles: the claim is not closed and the light client still returns the hash of the
    /// block.
    function test_proof_more_than_one_day_after_the_payment_settles() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order();
        // The order is still open 2 days after the payment.
        order.expires = payment.blockTime + 2 days;
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _lockAndClaim(order, user);
        _mine(payment);

        vm.warp(uint256(payment.blockTime) + 1 days + 1);
        _prove(orderId, output, payment);
        assertTrue(_isAttested(orderId, output, _id(user), CLAIM_TIME));

        _finalise(order, _id(user), CLAIM_TIME, _id(user));
        assertEq(_balance(user), AMOUNT);
        assertEq(_locked(), 0);
    }

    // --- 5. One payment, two orders --- //

    /// @dev Accepted risk. One address, one order: the oracle cannot tell which order a payment was meant for. 2
    /// orders that name the same script and amount are both proven by a single payment and both settle. The solver
    /// that reused its Bitcoin address releases 2 inputs for 1 payment.
    function test_accepted_risk_one_payment_settles_every_claimed_order_naming_its_script_and_amount() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order(_output(payment, _context(user)), 0);
        StandardOrder memory lookAlike = _order(_output(payment, _context(otherUser)), 1);
        _lockAndClaim(order, user);
        _lockAndClaim(lookAlike, otherUser);
        assertEq(_locked(), 2 * AMOUNT);

        _mine(payment);
        _prove(_orderId(order), order.outputs[0], payment);
        _prove(_orderId(lookAlike), lookAlike.outputs[0], payment);

        _finalise(order, _id(user), CLAIM_TIME, _id(user));
        _finalise(lookAlike, _id(otherUser), CLAIM_TIME, _id(otherUser));

        assertEq(_balance(user), AMOUNT);
        assertEq(_balance(otherUser), AMOUNT);
        assertEq(_locked(), 0);
    }

    /// @dev Accepted risk. The outputs are unclosable and have no window: a look-alike order made and claimed after
    /// the first order was paid and finalised, 2 blocks after the block of the payment, is proven by that payment
    /// too. An address that was paid the amount of an unclosable output once, at any time, proves every later order
    /// that names them.
    function test_accepted_risk_one_payment_settles_a_look_alike_unclosable_order_made_after_it() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order(_output(payment, _context(user)), 0);
        _lockAndClaim(order, user);
        _mine(payment);
        _prove(_orderId(order), order.outputs[0], payment);
        _finalise(order, _id(user), CLAIM_TIME, _id(user));
        assertEq(_balance(user), AMOUNT);
        assertEq(_locked(), 0);

        _mineTo(payment.blockNum + 2);
        StandardOrder memory lookAlike = _order(_output(payment, _context(otherUser)), 1);
        bytes32 lookAlikeId = _orderId(lookAlike);
        _lock(lookAlike);
        uint32 claimTime = uint32(vm.getBlockTimestamp());
        _claim(lookAlikeId, lookAlike.outputs[0], _id(otherUser), lookAlike.fillDeadline);
        _prove(lookAlikeId, lookAlike.outputs[0], payment);
        _finalise(lookAlike, _id(otherUser), claimTime, _id(otherUser));

        assertEq(_balance(otherUser), AMOUNT);
        assertEq(_locked(), 0);
    }

    /// @dev For outputs with a window, here closable (0xbe), the windows have to overlap on the block of the payment.
    /// A look-alike order whose output is claimed once that block is the tip is not proven by the payment.
    function test_one_payment_does_not_settle_a_look_alike_order_claimed_after_its_block() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order(_output(payment, _closableContext(user)), 0);
        StandardOrder memory lookAlike = _order(_output(payment, _closableContext(otherUser)), 1);
        bytes32 lookAlikeId = _orderId(lookAlike);
        _lockAndClaim(order, user);
        _lock(lookAlike);

        // The look-alike is claimed at the time of the header of 858615, the block of the payment.
        _mine(payment);
        assertEq(vm.getBlockTimestamp(), PAYMENT_TIME);
        _claim(lookAlikeId, lookAlike.outputs[0], _id(otherUser), lookAlike.fillDeadline);

        _prove(_orderId(order), order.outputs[0], payment);
        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.OutsideWindow.selector, 858615, 2, 858615));
        _prove(lookAlikeId, lookAlike.outputs[0], payment);

        _finalise(order, _id(user), CLAIM_TIME, _id(user));
        _assertNotFinalisable(lookAlike, otherUser, PAYMENT_TIME);
        _assertNotFinalisable(lookAlike, otherUser, CLAIM_TIME);
        assertEq(_balance(user), AMOUNT);
        assertEq(_balance(otherUser), 0);
        assertEq(_locked(), AMOUNT);
    }

    // --- 6. A proof is for one order --- //

    /// @dev Proving an order attests nothing for another order, whether it differs by its context or only by its
    /// identifier. Each has to be claimed and proven itself.
    function test_proof_of_one_order_does_not_settle_another() external {
        Payment memory payment = _paymentA();
        StandardOrder memory proven = _order(_output(payment, _context(user)), 0);
        StandardOrder memory otherContext = _order(_output(payment, _context(otherUser)), 1);
        StandardOrder memory otherId = _order(_output(payment, _context(user)), 2);
        _lockAndClaim(proven, user);
        _lock(otherContext);
        _lock(otherId);
        // The proven order's output is also claimed under the identifier of another order.
        _claim(_orderId(otherContext), proven.outputs[0], _id(user), otherContext.fillDeadline);

        _mine(payment);
        _prove(_orderId(proven), proven.outputs[0], payment);

        _assertNotFinalisable(otherContext, otherUser, CLAIM_TIME);
        _assertNotFinalisable(otherContext, user, CLAIM_TIME);
        _assertNotFinalisable(otherId, user, CLAIM_TIME);

        // The outputs of the other orders are not claimed: they are not proven.
        bytes32 otherContextId = _orderId(otherContext);
        bytes32 otherIdId = _orderId(otherId);
        vm.expectRevert(BitcoinOracle.NotClaimed.selector);
        _prove(otherContextId, otherContext.outputs[0], payment);
        vm.expectRevert(BitcoinOracle.NotClaimed.selector);
        _prove(otherIdId, otherId.outputs[0], payment);

        // A proof of the other order's identifier with the proven order's output attests nothing for it either.
        _prove(otherContextId, proven.outputs[0], payment);
        assertTrue(_isAttested(otherContextId, proven.outputs[0], _id(user), CLAIM_TIME));
        _assertNotFinalisable(otherContext, otherUser, CLAIM_TIME);
        _assertNotFinalisable(otherContext, user, CLAIM_TIME);

        _finalise(proven, _id(user), CLAIM_TIME, _id(user));
        assertEq(_balance(user), AMOUNT);
        assertEq(_balance(otherUser), 0);
        assertEq(_locked(), 2 * AMOUNT);
    }

    // --- 7. Orders the settler accepts and the user must not --- //

    /// @dev Who is paid is up to the oracle and the order's output, which the settler does not read. An order whose
    /// output is open instead of exclusive to the user pays whoever the claim names. Here the solver claims the
    /// output of its own order for another of its addresses: the user pays the Bitcoin address it was shown and the
    /// input goes to the solver. Whoever shows a user a Bitcoin address has to validate the order first.
    function test_open_output_pays_the_claimed_solver_not_the_user() external {
        Payment memory payment = _paymentA();
        address bondRecipient = makeAddr("bondRecipient");
        StandardOrder memory order = _order(_output(payment, _openContext(bondRecipient)), 0);
        MandateOutput memory output = order.outputs[0];
        assertEq(output.context.length, 46);
        bytes32 orderId = _orderId(order);
        address solverAccount = makeAddr("another address of the solver");
        _lock(order);

        uint256 collateralAmount = BOND;
        collateral.mint(_solver(), collateralAmount);
        vm.prank(_solver());
        collateral.approve(address(bitcoinOracle), collateralAmount);
        vm.warp(CLAIM_TIME);
        vm.prank(_solver());
        bitcoinOracle.claim(_id(solverAccount), orderId, output, order.fillDeadline);
        assertEq(collateral.balanceOf(address(bitcoinOracle)), collateralAmount);
        assertEq(collateral.balanceOf(_solver()), 0);

        _mine(payment);
        _prove(orderId, output, payment);
        assertTrue(_isAttested(orderId, output, _id(solverAccount), CLAIM_TIME));
        assertFalse(_isAttested(orderId, output, _id(user), CLAIM_TIME));

        // The proof sent the bond back to whoever claimed.
        assertEq(collateral.balanceOf(_solver()), collateralAmount);
        assertEq(collateral.balanceOf(bondRecipient), 0);
        assertEq(collateral.balanceOf(address(bitcoinOracle)), 0);

        _assertNotFinalisable(order, user, CLAIM_TIME);
        _finalise(order, _id(solverAccount), CLAIM_TIME, _id(solverAccount));
        assertEq(_balance(solverAccount), AMOUNT);
        assertEq(_balance(user), 0);
        assertEq(_locked(), 0);
    }

    /// @dev An output that is exclusive to the user until a start time is open from then on. Once it has come anyone
    /// can claim the output in another name and is credited for the payment of the user. The start time of an order
    /// a user pays has to be after its fill deadline, as 0xffffffff, or the output unclosable, which has no start time.
    function test_exclusive_output_with_a_start_time_pays_whoever_claims_from_then_on() external {
        Payment memory payment = _paymentA();
        uint32 startTime = CLAIM_TIME;
        StandardOrder memory order = _order(_output(payment, _context(WINDOW, address(0), 0, _id(user), startTime)), 0);
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _orderId(order);
        _lock(order);

        vm.warp(startTime - 1);
        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.ExclusiveTo.selector, _id(user)));
        _claim(orderId, output, _id(otherUser), order.fillDeadline);

        vm.warp(startTime);
        _claim(orderId, output, _id(otherUser), order.fillDeadline);

        _mine(payment);
        _prove(orderId, output, payment);
        assertTrue(_isAttested(orderId, output, _id(otherUser), CLAIM_TIME));

        _assertNotFinalisable(order, user, CLAIM_TIME);
        _finalise(order, _id(otherUser), CLAIM_TIME, _id(otherUser));
        assertEq(_balance(otherUser), AMOUNT);
        assertEq(_balance(user), 0);
        assertEq(_locked(), 0);
    }

    /// @dev An output that is exclusive to an identifier with any of its leftmost 12 bytes set is claimed and proven
    /// by the oracle for that identifier. As in InputSettlerEscrow, the settler pays the address in its rightmost 20
    /// bytes.
    function test_output_exclusive_to_a_dirty_identifier_pays_its_rightmost_20_bytes() external virtual {
        Payment memory payment = _paymentA();
        bytes32 dirtyId = bytes32(uint256(1) << 160 | uint160(user));
        StandardOrder memory order = _order(_output(payment, _context(dirtyId)), 0);
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _orderId(order);
        _lock(order);

        // The claim has to name the identifier, not the address in it.
        vm.warp(CLAIM_TIME);
        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.ExclusiveTo.selector, dirtyId));
        _claim(orderId, output, _id(user), order.fillDeadline);
        _claim(orderId, output, dirtyId, order.fillDeadline);

        _mine(payment);
        _prove(orderId, output, payment);
        assertTrue(_isAttested(orderId, output, dirtyId, CLAIM_TIME));

        vm.expectRevert(_notSolverError(dirtyId, _id(user)));
        _finalise(order, dirtyId, CLAIM_TIME, _id(user));
        _assertNotFinalisable(order, user, CLAIM_TIME);

        _finalise(order, dirtyId, CLAIM_TIME, dirtyId);
        assertEq(_balance(user), AMOUNT);
        assertEq(_locked(), 0);
    }

    /// @dev The payment is proven to the oracle the output names, which is not the oracle the order asks.
    function test_wrong_input_oracle_cannot_be_finalised() external {
        Payment memory payment = _paymentA();
        BitcoinOracle otherOracle = new BitcoinOracle(address(prism), address(collateral));
        StandardOrder memory order = _order();
        order.inputOracle = address(otherOracle);
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _lockAndClaim(order, user);

        // The input oracle refuses to take a claim on an output it is not the settler of.
        vm.expectRevert(
            abi.encodeWithSelector(
                OutputVerificationLib.WrongOutputSettler.selector, _id(address(otherOracle)), output.settler
            )
        );
        vm.prank(relayer);
        otherOracle.claim(_id(user), orderId, output, order.fillDeadline);

        _mine(payment);
        _prove(orderId, output, payment);
        assertTrue(_isAttested(orderId, output, _id(user), CLAIM_TIME));

        // Without a claim it proves nothing.
        vm.expectRevert(BitcoinOracle.NotClaimed.selector);
        otherOracle.verify(orderId, output, payment.blockNum, payment.proof, payment.txOutIndex);

        _assertNotFinalisable(order, user, CLAIM_TIME);
        _reclaim(order);
        assertEq(_balance(_solver()), AMOUNT);
    }

    function test_wrong_output_settler_cannot_be_finalised() external {
        Payment memory payment = _paymentA();
        MandateOutput memory output = _output(payment, _context(user));
        output.settler = _id(makeAddr("notTheOracle"));
        StandardOrder memory order = _order(output, 0);
        bytes32 orderId = _orderId(order);
        _lock(order);

        // The oracle takes no claim on the output, so no payment is ever proven for it.
        vm.warp(CLAIM_TIME);
        vm.expectRevert(
            abi.encodeWithSelector(
                OutputVerificationLib.WrongOutputSettler.selector, _id(address(bitcoinOracle)), output.settler
            )
        );
        _claim(orderId, output, _id(user), order.fillDeadline);

        _mine(payment);
        vm.expectRevert(BitcoinOracle.NotClaimed.selector);
        _prove(orderId, output, payment);

        _assertNotFinalisable(order, user, CLAIM_TIME);
        _reclaim(order);
        assertEq(_balance(_solver()), AMOUNT);
    }

    function test_wrong_output_chain_cannot_be_finalised() external {
        Payment memory payment = _paymentA();
        MandateOutput memory output = _output(payment, _context(user));
        output.chainId = block.chainid + 1;
        StandardOrder memory order = _order(output, 0);
        bytes32 orderId = _orderId(order);
        _lock(order);

        // The oracle takes no claim on the output, so no payment is ever proven for it.
        vm.warp(CLAIM_TIME);
        vm.expectRevert(
            abi.encodeWithSelector(OutputVerificationLib.WrongChain.selector, output.chainId, block.chainid)
        );
        _claim(orderId, output, _id(user), order.fillDeadline);

        _mine(payment);
        vm.expectRevert(BitcoinOracle.NotClaimed.selector);
        _prove(orderId, output, payment);

        _assertNotFinalisable(order, user, CLAIM_TIME);
        _reclaim(order);
        assertEq(_balance(_solver()), AMOUNT);
    }

    /// @dev On this route `output.oracle` is not checked by anyone: the oracle files the fill under whatever the
    /// output names and, as the input oracle, looks it up under the same value. An order whose output names another
    /// oracle is claimed, proven and finalised like any other.
    function test_output_oracle_is_not_checked_on_the_same_chain_route() external {
        Payment memory payment = _paymentA();
        MandateOutput memory output = _output(payment, _context(user));
        output.oracle = _id(makeAddr("notTheOracle"));
        StandardOrder memory order = _order(output, 0);
        bytes32 orderId = _lockAndClaim(order, user);

        _mine(payment);
        _prove(orderId, output, payment);
        assertTrue(_isAttested(orderId, output, _id(user), CLAIM_TIME));

        _finalise(order, _id(user), CLAIM_TIME, _id(user));
        assertEq(_balance(user), AMOUNT);
        assertEq(_locked(), 0);
    }
}
