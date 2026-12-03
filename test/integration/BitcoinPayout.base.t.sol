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
    PERIOD_START_STAND_IN,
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
    uint32 blockTime;
    BtcTxProof proof;
    uint256 txOutIndex;
    uint256 sats;
    bytes1 addressType;
    bytes20 pubkeyHash;
}

/**
 * @dev The Bitcoin side of an order with nothing mocked: the real light client follows the real mainnet headers
 * 858614 to 858616 and the real oracle verifies real mainnet payments against it. The headers, transactions and
 * Merkle proofs are those of test/oracle/bitcoin/blocksinfo.t.sol.
 *
 * The light client is anchored at block 858614 and has to be given the headers of 858615 and 858616, whose proof of
 * work, parent and difficulty bits it checks. The one constructor argument that is not real is `periodStartTime`,
 * which is only read at a retarget that no test here reaches.
 */
abstract contract BitcoinPayoutFixture is Test {
    bytes30 constant BITCOIN_AS_TOKEN = 0x000000000000000000000000BC0000000000000000000000000000000000;

    uint120 constant ANCHOR_HEIGHT = BLOCK_HEIGHT - 1;
    uint32 constant ANCHOR_TIME = uint32(PREV_BLOCK_TIME);
    /// @dev Timestamp of block 858615, which confirms payments A and B.
    uint32 constant PAYMENT_TIME = uint32(BLOCK_TIME);
    /// @dev Timestamp of block 858616, which confirms payment C.
    uint32 constant NEXT_PAYMENT_TIME = uint32(NEXT_BLOCK_TIME);

    /// @dev Orders are made while 858614 is the tip of the light client, half an hour before its header timestamp.
    uint32 constant OPEN_TIME = ANCHOR_TIME - 30 minutes;
    /// @dev After the timestamp of every block of the fixture.
    uint32 constant FILL_DEADLINE = OPEN_TIME + 3 hours;
    uint32 constant PROOF_WINDOW = 6 hours;
    uint32 constant EXPIRES = FILL_DEADLINE + PROOF_WINDOW;

    /// @dev For how long after the timestamp of its block the oracle accepts the proof of a payment.
    uint32 constant PROOF_VALIDITY = 1 days;
    /// @dev Collateral per sat of a claim on an open output. Outputs that are exclusive to the user have no claim.
    uint64 constant COLLATERAL_MULTIPLIER = 1e12;

    BtcPrism prism;
    BitcoinOracle bitcoinOracle;
    MockERC20 collateral;

    /// @dev Submits headers and proofs and finalises orders. Has no part in any order.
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
            ANCHOR_HEIGHT, _blockHash(PREV_BLOCK_HEADER), ANCHOR_TIME, BLOCK_BITS, PERIOD_START_STAND_IN, false
        );
        collateral = new MockERC20("Collateral", "COL", 18);
        bitcoinOracle = new BitcoinOracle(
            address(prism), makeAddr("disputedOrderFeeDestination"), address(collateral), COLLATERAL_MULTIPLIER
        );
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

    /// @notice Gives the light client the headers up to `height`. No header is submitted before its own timestamp.
    function _mineTo(
        uint256 height
    ) internal {
        for (uint256 next = prism.getLatestBlockHeight() + 1; next <= height; ++next) {
            bool first = next == BLOCK_HEIGHT;
            uint32 time = first ? PAYMENT_TIME : NEXT_PAYMENT_TIME;
            if (vm.getBlockTimestamp() < time) vm.warp(time);
            vm.prank(relayer);
            prism.submit(next, first ? BLOCK_HEADER : NEXT_BLOCK_HEADER);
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

    /// @dev The context of an output that is exclusive to `exclusiveFor` for good: the oracle credits its fill to
    /// `exclusiveFor` without a claim.
    function _context(
        bytes32 exclusiveFor
    ) internal pure returns (bytes memory) {
        return abi.encodePacked(bytes1(0xef), exclusiveFor);
    }

    function _context(
        address exclusiveFor
    ) internal pure returns (bytes memory) {
        return _context(_id(exclusiveFor));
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

    /// @notice Proves `payment` for an output. The fill is timestamped by the block of the payment. No claim is made:
    /// anyone can submit the proof.
    function _prove(
        bytes32 orderId,
        MandateOutput memory output,
        Payment memory payment
    ) internal {
        vm.prank(relayer);
        bitcoinOracle.verify(orderId, output, payment.blockNum, payment.proof, payment.txOutIndex);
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
}

/**
 * @dev Bitcoin to EVM orders end to end on the same-chain route: the BitcoinOracle is the order's input oracle and the
 * output's oracle and settler, on the chain of the input settler. Each test runs against both hookless settlers, which
 * implement the hooks below; what only one of them can do is tested next to its hooks.
 *
 * The actors: the solver is `order.user`. It locks the input and is the owner of the Bitcoin address of the order's
 * output. `user` is the EVM address of the user that pays that Bitcoin address: the output is exclusive to it
 * (0xef | user), so the oracle credits the fill to it and the settler pays it. `relayer` submits every header, proof
 * and finalisation and has no part in any order.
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

    /// @dev The error of a finalise whose attested solver is not an address.
    function _solverNotAnAddressError(
        bytes32 solverId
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

    // --- 1. Open, prove, finalise --- //

    /// @dev Nothing here is mocked: the light client is given the mainnet header of block 858615 and the oracle is
    /// given the mainnet transaction f1051a6d...9cfb with its Merkle proof. Nobody claims the output and no
    /// collateral is posted.
    function test_settle() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order();
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _orderId(order);

        _lock(order);
        assertEq(_locked(), AMOUNT);
        assertEq(_balance(_solver()), 0);

        // The payment is not on the chain the light client follows yet.
        _assertNotFinalisable(order, user, payment.blockTime);

        _mine(payment);
        assertEq(prism.getLatestBlockHeight(), BLOCK_HEIGHT);
        assertEq(prism.getBlockHash(BLOCK_HEIGHT), BLOCK_HASH);

        // Confirmed, but not proven to the oracle.
        _assertNotFinalisable(order, user, payment.blockTime);

        vm.expectEmit();
        emit BitcoinOracle.OutputFilled(orderId, _id(user), payment.blockTime, output, payment.sats);
        vm.expectEmit();
        emit BitcoinOracle.OutputVerified(payment.proof.txId);
        _prove(orderId, output, payment);
        assertTrue(_isAttested(orderId, output, _id(user), payment.blockTime));
        assertEq(collateral.totalSupply(), 0);

        // The fill is attested for the user at the time of the block, and for nothing else: not for another solver,
        // not for whoever finalises and not at another time.
        vm.expectRevert(BaseInputOracle.NotProven.selector);
        _finalise(order, _id(otherUser), payment.blockTime, _id(user));
        _assertNotFinalisable(order, otherUser, payment.blockTime);
        _assertNotFinalisable(order, relayer, payment.blockTime);
        _assertNotFinalisable(order, _solver(), payment.blockTime);
        _assertNotFinalisable(order, user, payment.blockTime - 1);
        _assertNotFinalisable(order, user, ANCHOR_TIME);
        // The input goes to the attested solver and nowhere else.
        vm.expectRevert(_notSolverError(_id(user), _id(relayer)));
        _finalise(order, _id(user), payment.blockTime, _id(relayer));

        vm.expectEmit();
        emit InputSettlerBase.Finalised(orderId, _id(user), _id(user));
        _finalise(order, _id(user), payment.blockTime, _id(user));

        assertEq(_balance(user), AMOUNT);
        assertEq(_balance(_solver()), 0);
        assertEq(_balance(relayer), 0);
        assertEq(_locked(), 0);

        // Finalised once.
        vm.expectRevert(_finalisedError());
        _finalise(order, _id(user), payment.blockTime, _id(user));
        assertEq(_balance(user), AMOUNT);
    }

    /// @dev A payment to a witness program in the next block, and a payment whose transaction carries an OP_RETURN
    /// output. The oracle reads the callback data of an output as the data that OP_RETURN has to hold. The settler
    /// reads neither.
    function test_settle_other_real_payments() external {
        Payment[2] memory payments = [_paymentC(), _paymentB()];
        address[2] memory users = [user, otherUser];

        for (uint256 i; i < payments.length; ++i) {
            Payment memory payment = payments[i];
            MandateOutput memory output = _output(payment, _context(users[i]));
            if (i == 1) output.callbackData = EMBEDDED_DATA_RETURN;
            StandardOrder memory order = _order(output, i);
            bytes32 orderId = _orderId(order);
            _lock(order);

            _mine(payment);
            _prove(orderId, output, payment);

            _finalise(order, _id(users[i]), payment.blockTime, _id(users[i]));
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
        bytes32 orderId = _orderId(order);
        _lock(order);

        _mine(payment);
        vm.expectRevert();
        _prove(orderId, output, payment);
        _assertNotFinalisable(order, user, payment.blockTime);

        _reclaim(order);
        assertEq(_balance(_solver()), AMOUNT);
    }

    /// @dev An output that asks for 2 confirmations can be proven once the light client has the next header.
    function test_settle_after_confirmations() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order(_output(payment, 2, _context(user)), 0);
        bytes32 orderId = _orderId(order);
        _lock(order);

        _mineTo(BLOCK_HEIGHT);
        vm.expectRevert(abi.encodeWithSelector(TooFewConfirmations.selector, 1, 2));
        _prove(orderId, order.outputs[0], payment);
        _assertNotFinalisable(order, user, payment.blockTime);

        _mineTo(NEXT_BLOCK_HEIGHT);
        _prove(orderId, order.outputs[0], payment);
        // The fill keeps the timestamp of the block of the payment.
        _finalise(order, _id(user), payment.blockTime, _id(user));
        assertEq(_balance(user), AMOUNT);
    }

    // --- 2. Never paid --- //

    function test_unpaid_order_returns_to_solver() external {
        MandateOutput memory output = _output(_paymentA(), _context(user));
        output.recipient = bytes32(bytes20(keccak256("a Bitcoin address that is never paid")));
        StandardOrder memory order = _order(output, 0);
        bytes32 orderId = _orderId(order);
        _lock(order);

        // Bitcoin moves on without a payment for the order: no payment of the fixture proves it.
        _mineTo(NEXT_BLOCK_HEIGHT);
        Payment[3] memory payments = [_paymentA(), _paymentB(), _paymentC()];
        for (uint256 i; i < payments.length; ++i) {
            vm.expectPartialRevert(ScriptMismatch.selector);
            _prove(orderId, output, payments[i]);
            _assertNotFinalisable(order, user, payments[i].blockTime);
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
        bytes32 orderId = _orderId(order);
        _lock(order);

        _mine(payment);
        vm.expectRevert(BitcoinOracle.BadAmount.selector);
        _prove(orderId, output, payment);
        _assertNotFinalisable(order, user, payment.blockTime);

        _reclaim(order);
        assertEq(_balance(_solver()), AMOUNT);
        assertEq(_balance(user), 0);
    }

    // --- 3. Late payment and late proof --- //

    /// @dev The payment confirms in a block timestamped after the fill deadline. The oracle attests it and the
    /// settler refuses it. The timestamp of the block before cannot be used for an exclusive output.
    function test_late_payment_is_attested_but_not_finalised() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order();
        order.fillDeadline = payment.blockTime - 1;
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _orderId(order);
        _lock(order);

        _mine(payment);
        _prove(orderId, output, payment);
        assertTrue(_isAttested(orderId, output, _id(user), payment.blockTime));

        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.ExclusiveTo.selector, _id(user)));
        bitcoinOracle.verify(orderId, output, payment.blockNum, payment.proof, payment.txOutIndex, PREV_BLOCK_HEADER);

        vm.expectRevert(
            abi.encodeWithSelector(InputSettlerBase.FilledTooLate.selector, order.fillDeadline, payment.blockTime)
        );
        _finalise(order, _id(user), payment.blockTime, _id(user));
        // A timestamp before the deadline was never attested.
        _assertNotFinalisable(order, user, order.fillDeadline);
        _assertNotFinalisable(order, user, ANCHOR_TIME);

        // The user has paid on Bitcoin and the solver keeps its input.
        _reclaim(order);
        assertEq(_balance(_solver()), AMOUNT);
        assertEq(_balance(user), 0);
    }

    /// @dev The oracle accepts the proof of a payment for 1 day from the timestamp of its block. A payment made in
    /// time that nobody proves within that day can no longer be proven: the order cannot be finalised and its input
    /// goes back to the solver.
    function test_proof_older_than_one_day_is_rejected_and_order_refunds() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order();
        // The order is still open a day after the payment.
        order.expires = payment.blockTime + 2 * PROOF_VALIDITY;
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _orderId(order);
        _lock(order);
        _mine(payment);

        // In the last second of the day the proof is accepted and the order settles.
        vm.warp(uint256(payment.blockTime) + PROOF_VALIDITY);
        uint256 lastSecond = vm.snapshotState();
        _prove(orderId, output, payment);
        _finalise(order, _id(user), payment.blockTime, _id(user));
        assertEq(_balance(user), AMOUNT);
        vm.revertToState(lastSecond);

        vm.warp(uint256(payment.blockTime) + PROOF_VALIDITY + 1);
        vm.expectRevert(BitcoinOracle.TooLate.selector);
        _prove(orderId, output, payment);
        assertFalse(_isAttested(orderId, output, _id(user), payment.blockTime));
        _assertNotFinalisable(order, user, payment.blockTime);
        assertEq(_locked(), AMOUNT);

        // The user has paid on Bitcoin and the solver takes its input back.
        _reclaim(order);
        assertEq(_balance(_solver()), AMOUNT);
        assertEq(_balance(user), 0);
        assertEq(_locked(), 0);
    }

    // --- 4. One payment, two orders --- //

    /// @dev One address, one order: the oracle cannot tell which order a payment was meant for. 2 orders that name
    /// the same script and amount are both proven by a single payment and both settle. The solver that reused its
    /// Bitcoin address releases 2 inputs for 1 payment.
    function test_one_payment_settles_every_order_naming_its_script_and_amount() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order(_output(payment, _context(user)), 0);
        StandardOrder memory lookAlike = _order(_output(payment, _context(otherUser)), 1);
        _lock(order);
        _lock(lookAlike);
        assertEq(_locked(), 2 * AMOUNT);

        _mine(payment);
        _prove(_orderId(order), order.outputs[0], payment);
        _prove(_orderId(lookAlike), lookAlike.outputs[0], payment);

        _finalise(order, _id(user), payment.blockTime, _id(user));
        _finalise(lookAlike, _id(otherUser), payment.blockTime, _id(otherUser));

        assertEq(_balance(user), AMOUNT);
        assertEq(_balance(otherUser), AMOUNT);
        assertEq(_locked(), 0);
    }

    /// @dev The same holds for a payment that was confirmed before the order existed.
    function test_payment_made_before_the_order_settles_it() external {
        Payment memory payment = _paymentA();
        _mine(payment);
        vm.warp(uint256(payment.blockTime) + 1 hours);

        StandardOrder memory order = _order();
        _lock(order);
        _prove(_orderId(order), order.outputs[0], payment);
        _finalise(order, _id(user), payment.blockTime, _id(user));
        assertEq(_balance(user), AMOUNT);
    }

    // --- 5. A proof is for one order --- //

    /// @dev Proving an order attests nothing for another order, whether it differs by its context or only by its
    /// identifier. Each has to be proven itself.
    function test_proof_of_one_order_does_not_settle_another() external {
        Payment memory payment = _paymentA();
        StandardOrder memory proven = _order(_output(payment, _context(user)), 0);
        StandardOrder memory otherContext = _order(_output(payment, _context(otherUser)), 1);
        StandardOrder memory otherId = _order(_output(payment, _context(user)), 2);
        _lock(proven);
        _lock(otherContext);
        _lock(otherId);

        _mine(payment);
        _prove(_orderId(proven), proven.outputs[0], payment);

        _assertNotFinalisable(otherContext, otherUser, payment.blockTime);
        _assertNotFinalisable(otherContext, user, payment.blockTime);
        _assertNotFinalisable(otherId, user, payment.blockTime);

        // A proof of the other order's identifier with the proven order's output attests nothing for it either.
        _prove(_orderId(otherContext), proven.outputs[0], payment);
        _assertNotFinalisable(otherContext, otherUser, payment.blockTime);
        _assertNotFinalisable(otherContext, user, payment.blockTime);

        _finalise(proven, _id(user), payment.blockTime, _id(user));
        assertEq(_balance(user), AMOUNT);
        assertEq(_balance(otherUser), 0);
        assertEq(_locked(), 2 * AMOUNT);
    }

    // --- 6. Orders the settler accepts and the user must not --- //

    /// @dev Who is paid is up to the oracle and the order's output, which the settler does not read. An order whose
    /// output is open instead of exclusive to the user pays whoever claimed the output at the oracle. Here the
    /// solver claims the output of its own order: the user pays the Bitcoin address it was shown and the input goes
    /// to the solver's other address. Whoever shows a user a Bitcoin address has to validate the order first.
    function test_open_output_pays_the_claimed_solver_not_the_user() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order(_output(payment, hex""), 0);
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _orderId(order);
        address solverAccount = makeAddr("another address of the solver");
        _lock(order);

        uint256 collateralAmount = payment.sats * COLLATERAL_MULTIPLIER;
        collateral.mint(_solver(), collateralAmount);
        vm.prank(_solver());
        collateral.approve(address(bitcoinOracle), collateralAmount);
        vm.prank(_solver());
        bitcoinOracle.claim(_id(solverAccount), orderId, output);

        _mine(payment);
        _prove(orderId, output, payment);
        assertTrue(_isAttested(orderId, output, _id(solverAccount), payment.blockTime));
        assertFalse(_isAttested(orderId, output, _id(user), payment.blockTime));
        assertEq(collateral.balanceOf(_solver()), collateralAmount);

        _assertNotFinalisable(order, user, payment.blockTime);
        _finalise(order, _id(solverAccount), payment.blockTime, _id(solverAccount));
        assertEq(_balance(solverAccount), AMOUNT);
        assertEq(_balance(user), 0);
        assertEq(_locked(), 0);
    }

    /// @dev An output that is exclusive to an identifier that is not an address of this chain is proven by the
    /// oracle and cannot be finalised: the settler does not pay the 20 bytes an address would be cut from.
    function test_output_exclusive_to_an_identifier_that_is_not_an_address_returns_to_solver() external {
        Payment memory payment = _paymentA();
        bytes32 notAnAddress = bytes32(uint256(1) << 160 | uint160(user));
        StandardOrder memory order = _order(_output(payment, _context(notAnAddress)), 0);
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _orderId(order);
        _lock(order);

        _mine(payment);
        _prove(orderId, output, payment);
        assertTrue(_isAttested(orderId, output, notAnAddress, payment.blockTime));

        vm.expectRevert(_solverNotAnAddressError(notAnAddress));
        _finalise(order, notAnAddress, payment.blockTime, notAnAddress);
        vm.expectRevert(_notSolverError(notAnAddress, _id(user)));
        _finalise(order, notAnAddress, payment.blockTime, _id(user));
        _assertNotFinalisable(order, user, payment.blockTime);

        _reclaim(order);
        assertEq(_balance(_solver()), AMOUNT);
        assertEq(_balance(user), 0);
    }

    /// @dev The payment is proven to the oracle the output names, which is not the oracle the order asks.
    function test_wrong_input_oracle_cannot_be_finalised() external {
        Payment memory payment = _paymentA();
        BitcoinOracle otherOracle =
            new BitcoinOracle(address(prism), makeAddr("feeDestination"), address(collateral), COLLATERAL_MULTIPLIER);
        StandardOrder memory order = _order();
        order.inputOracle = address(otherOracle);
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _orderId(order);
        _lock(order);

        _mine(payment);
        _prove(orderId, output, payment);
        assertTrue(_isAttested(orderId, output, _id(user), payment.blockTime));

        // The input oracle refuses to prove an output it is not the settler of.
        vm.expectRevert(
            abi.encodeWithSelector(
                OutputVerificationLib.WrongOutputSettler.selector, _id(address(otherOracle)), output.settler
            )
        );
        otherOracle.verify(orderId, output, payment.blockNum, payment.proof, payment.txOutIndex);

        _assertNotFinalisable(order, user, payment.blockTime);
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

        _mine(payment);
        vm.expectRevert(
            abi.encodeWithSelector(
                OutputVerificationLib.WrongOutputSettler.selector, _id(address(bitcoinOracle)), output.settler
            )
        );
        _prove(orderId, output, payment);

        _assertNotFinalisable(order, user, payment.blockTime);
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

        _mine(payment);
        vm.expectRevert(
            abi.encodeWithSelector(OutputVerificationLib.WrongChain.selector, output.chainId, block.chainid)
        );
        _prove(orderId, output, payment);

        _assertNotFinalisable(order, user, payment.blockTime);
        _reclaim(order);
        assertEq(_balance(_solver()), AMOUNT);
    }

    /// @dev On this route `output.oracle` is not checked by anyone: the oracle files the fill under whatever the
    /// output names and, as the input oracle, looks it up under the same value. An order whose output names another
    /// oracle is proven and finalised like any other.
    function test_output_oracle_is_not_checked_on_the_same_chain_route() external {
        Payment memory payment = _paymentA();
        MandateOutput memory output = _output(payment, _context(user));
        output.oracle = _id(makeAddr("notTheOracle"));
        StandardOrder memory order = _order(output, 0);
        bytes32 orderId = _orderId(order);
        _lock(order);

        _mine(payment);
        _prove(orderId, output, payment);
        assertTrue(_isAttested(orderId, output, _id(user), payment.blockTime));

        _finalise(order, _id(user), payment.blockTime, _id(user));
        assertEq(_balance(user), AMOUNT);
        assertEq(_locked(), 0);
    }
}
