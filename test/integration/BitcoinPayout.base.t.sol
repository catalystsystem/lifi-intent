// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Test } from "forge-std/Test.sol";

import { InputSettlerBase } from "../../src/input/InputSettlerBase.sol";
import { UnsignedPurchase } from "../../src/input/hookless/UnsignedPurchase.sol";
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
import { RefEncodingLib } from "../util/RefEncodingLib.sol";
import { BitcoinPayoutVectors as Vectors } from "./BitcoinPayoutVectors.sol";

/// @dev A payment confirmed on Bitcoin mainnet, with everything needed to prove it.
struct Payment {
    uint256 blockNum;
    uint32 blockTime;
    bytes previousBlockHeader;
    uint32 previousBlockTime;
    BtcTxProof proof;
    uint256 txOutIndex;
    uint64 sats;
    bytes1 addressType;
    bytes20 pubkeyHash;
}

/**
 * @dev The Bitcoin side of a payout order with nothing mocked: the real light client follows the real mainnet headers
 * 858614 to 858616 and the real oracle verifies real mainnet payments against it.
 *
 * The light client is anchored at block 858614 and has to be given the headers of 858615 and 858616, whose proof of
 * work, parent and difficulty bits it checks. The one constructor argument that is not real is `periodStartTime`: see
 * PERIOD_START_STAND_IN.
 */
abstract contract BitcoinPayoutFixture is Test {
    bytes30 constant BITCOIN_AS_TOKEN = 0x000000000000000000000000BC0000000000000000000000000000000000;

    /**
     * @dev Stands in for the timestamp of mainnet block 856800, the first block of the retargeting period of the
     * anchor, which is not among the vectors. The light client refuses 0 on mainnet but only reads the value when it
     * is given the first header of the next period (858816), which no test here reaches. It is not Bitcoin data.
     * BitcoinPayoutVectorsTest.test_period_start_time_is_not_read shows that the value does not matter.
     */
    uint32 constant PERIOD_START_STAND_IN = 1;

    /// @dev Orders are made while 858614 is the tip of the light client, half an hour before its header timestamp.
    uint32 constant OPEN_TIME = Vectors.TIME_858614 - 30 minutes;
    /// @dev After the timestamp of every block of the vectors.
    uint32 constant FILL_DEADLINE = OPEN_TIME + 3 hours;
    uint32 constant PROOF_WINDOW = 6 hours;
    uint32 constant EXPIRES = FILL_DEADLINE + PROOF_WINDOW;

    uint128 constant BOND = 25e6;
    /// @dev After the timestamp of every block of the vectors and before FILL_DEADLINE.
    uint32 constant SLASH_TIME = Vectors.TIME_858616 + 10 minutes;

    BtcPrism prism;
    BitcoinOracle bitcoinOracle;
    MockERC20 collateral;

    /// @dev Submits headers and proofs and finalises orders. Has no part in any order.
    address relayer = makeAddr("relayer");
    address bondPoster = makeAddr("bondPoster");

    // --- Deployment --- //

    function _blockHash(
        bytes memory header
    ) internal pure returns (bytes32) {
        return bytes32(Endian.reverse256(uint256(sha256(bytes.concat(sha256(header))))));
    }

    function _deployLightClient(
        uint32 periodStartTime
    ) internal returns (BtcPrism) {
        return new BtcPrism(
            uint120(Vectors.HEIGHT_858614),
            _blockHash(Vectors.HEADER_858614),
            Vectors.TIME_858614,
            Vectors.BITS,
            periodStartTime,
            false
        );
    }

    /// @dev Deploys the light client, the collateral token and the oracle, and moves to OPEN_TIME.
    function _deployBitcoin() internal {
        vm.warp(OPEN_TIME);
        prism = _deployLightClient(PERIOD_START_STAND_IN);
        collateral = new MockERC20("Collateral", "COL", 6);
        bitcoinOracle = new BitcoinOracle(address(prism), address(collateral));
    }

    // --- Bitcoin --- //

    /// @dev 563,119 sats to a P2PKH script, the only output of a transaction in block 858615.
    function _paymentA() internal pure returns (Payment memory) {
        return Payment({
            blockNum: Vectors.HEIGHT_858615,
            blockTime: Vectors.TIME_858615,
            previousBlockHeader: Vectors.HEADER_858614,
            previousBlockTime: Vectors.TIME_858614,
            proof: BtcTxProof({
                blockHeader: Vectors.HEADER_858615,
                txId: Vectors.A_TX_ID,
                txIndex: Vectors.A_TX_INDEX,
                txMerkleProof: Vectors.A_TX_MERKLE_PROOF,
                rawTx: Vectors.A_RAW_TX
            }),
            txOutIndex: 0,
            sats: Vectors.A_SATS,
            addressType: Vectors.P2PKH,
            pubkeyHash: Vectors.A_PUBKEY_HASH
        });
    }

    /// @dev 188,950 sats to a P2PKH script, followed by an OP_RETURN output, in block 858615.
    function _paymentB() internal pure returns (Payment memory) {
        return Payment({
            blockNum: Vectors.HEIGHT_858615,
            blockTime: Vectors.TIME_858615,
            previousBlockHeader: Vectors.HEADER_858614,
            previousBlockTime: Vectors.TIME_858614,
            proof: BtcTxProof({
                blockHeader: Vectors.HEADER_858615,
                txId: Vectors.B_TX_ID,
                txIndex: Vectors.B_TX_INDEX,
                txMerkleProof: Vectors.B_TX_MERKLE_PROOF,
                rawTx: Vectors.B_RAW_TX
            }),
            txOutIndex: 0,
            sats: Vectors.B_SATS,
            addressType: Vectors.P2PKH,
            pubkeyHash: Vectors.B_PUBKEY_HASH
        });
    }

    /// @dev 938,435 sats to a P2WPKH script, the only output of a transaction in block 858616.
    function _paymentC() internal pure returns (Payment memory) {
        return Payment({
            blockNum: Vectors.HEIGHT_858616,
            blockTime: Vectors.TIME_858616,
            previousBlockHeader: Vectors.HEADER_858615,
            previousBlockTime: Vectors.TIME_858615,
            proof: BtcTxProof({
                blockHeader: Vectors.HEADER_858616,
                txId: Vectors.C_TX_ID,
                txIndex: Vectors.C_TX_INDEX,
                txMerkleProof: Vectors.C_TX_MERKLE_PROOF,
                rawTx: Vectors.C_RAW_TX
            }),
            txOutIndex: 0,
            sats: Vectors.C_SATS,
            addressType: Vectors.P2WPKH,
            pubkeyHash: Vectors.C_PUBKEY_HASH
        });
    }

    /// @notice Gives the light client the headers up to `height`. No header is submitted before its own timestamp.
    function _mineTo(
        uint256 height
    ) internal {
        for (uint256 next = prism.getLatestBlockHeight() + 1; next <= height; ++next) {
            bool first = next == Vectors.HEIGHT_858615;
            uint32 time = first ? Vectors.TIME_858615 : Vectors.TIME_858616;
            if (vm.getBlockTimestamp() < time) vm.warp(time);
            vm.prank(relayer);
            prism.submit(next, first ? Vectors.HEADER_858615 : Vectors.HEADER_858616);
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

    /// @dev Written independently of PayoutContextLib.encode.
    function _context(
        address payoutRecipient,
        uint128 bondAmount,
        uint8 flags,
        address beneficiary,
        uint32 slashTime
    ) internal pure returns (bytes memory) {
        return abi.encodePacked(bytes1(0xb1), _id(payoutRecipient), bondAmount, flags, _id(beneficiary), slashTime);
    }

    /// @dev Context without a bond.
    function _context(
        address payoutRecipient,
        uint8 flags
    ) internal pure returns (bytes memory) {
        return _context(payoutRecipient, 0, flags, address(0), 0);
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

    /// @notice Proves `payment` for an output. The fill is timestamped by the block of the payment.
    function _prove(
        bytes32 orderId,
        MandateOutput memory output,
        Payment memory payment
    ) internal {
        vm.prank(relayer);
        bitcoinOracle.verify(orderId, output, payment.blockNum, payment.proof, payment.txOutIndex);
    }

    /// @notice Proves `payment` for an output. The fill is timestamped by the block before the payment's.
    function _proveWithPreviousBlock(
        bytes32 orderId,
        MandateOutput memory output,
        Payment memory payment
    ) internal {
        vm.prank(relayer);
        bitcoinOracle.verify(
            orderId, output, payment.blockNum, payment.proof, payment.txOutIndex, payment.previousBlockHeader
        );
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

    function _postBond(
        bytes32 orderId,
        MandateOutput memory output,
        uint128 amount
    ) internal {
        collateral.mint(bondPoster, amount);
        vm.prank(bondPoster);
        collateral.approve(address(bitcoinOracle), amount);
        vm.prank(bondPoster);
        bitcoinOracle.bond(orderId, output);
    }

    function _bondState(
        bytes32 orderId,
        MandateOutput memory output
    ) internal view returns (BitcoinOracle.BondState state) {
        bytes32 commitment =
            keccak256(abi.encodePacked(orderId, keccak256(RefEncodingLib.encodeMandateOutputMemory(output))));
        (, state) = bitcoinOracle.bonds(commitment);
    }

    function _assertBondState(
        bytes32 orderId,
        MandateOutput memory output,
        BitcoinOracle.BondState state
    ) internal view {
        assertEq(uint8(_bondState(orderId, output)), uint8(state), "bond state");
    }
}

/**
 * @dev Payout orders end to end on the same-chain route: the BitcoinOracle is the order's input oracle and the
 * output's oracle and settler, on the chain of the input settler. Each test runs against both hookless settlers, which
 * implement the hooks below; what only one of them can do is tested next to its hooks.
 *
 * The actors: the solver is `order.user` and locks the input. `payoutRecipient` is the paying user's address on this
 * chain. `buyer` pays for purchases and names `newOwner`. `relayer` relays everything else.
 */
abstract contract BitcoinPayoutScenarios is BitcoinPayoutFixture {
    uint64 constant FEE = 0.001e18; // 0.1%
    uint256 constant AMOUNT = 1000e18;
    uint256 constant PAID = 999e18;
    uint8 constant PURCHASABLE = 0x01;

    address payoutRecipient = makeAddr("payoutRecipient");
    address otherRecipient = makeAddr("otherRecipient");
    address buyer = makeAddr("buyer");
    address newOwner = makeAddr("newOwner");
    address feeAdmin = makeAddr("feeAdmin");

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

    /// @notice Purchases as `buyer`, who has approved the settler. Makes no other call, so that it can follow
    /// vm.expectRevert.
    function _purchase(
        StandardOrder memory order,
        bytes32 purchaser
    ) internal virtual;

    /// @dev The error of a finalise whose destination is not the owner of the order.
    function _notOwnerError(
        bytes32 orderOwner,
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

    /// @dev An order for payment A that pays `payoutRecipient`.
    function _order(
        uint8 flags
    ) internal view returns (StandardOrder memory) {
        return _order(_output(_paymentA(), _context(payoutRecipient, flags)), 0);
    }

    /// @dev An order for payment A that pays `payoutRecipient` and is backed by a bond that goes to the solver if the
    /// payment has not been proven by SLASH_TIME.
    function _bondedOrder() internal view returns (StandardOrder memory) {
        return _order(_output(_paymentA(), _context(payoutRecipient, BOND, 0, _solver(), SLASH_TIME)), 0);
    }

    /// @dev An order for a Bitcoin address that no transaction of the vectors pays.
    function _unpaidOrder(
        bytes memory context
    ) internal view returns (StandardOrder memory) {
        MandateOutput memory output = _output(_paymentA(), context);
        output.recipient = bytes32(bytes20(keccak256("a Bitcoin address that is never paid")));
        return _order(output, 0);
    }

    function _balance(
        address account
    ) internal view returns (uint256) {
        return _token().balanceOf(account);
    }

    function _assertNotFinalisable(
        StandardOrder memory order,
        address recipient,
        uint32 timestamp
    ) internal {
        vm.expectRevert(BaseInputOracle.NotProven.selector);
        _finalise(order, _id(recipient), timestamp, _id(recipient));
    }

    /// @notice Proves payment A for `order` and finalises it to `recipient`, the payout recipient of its context.
    function _settle(
        StandardOrder memory order,
        address recipient
    ) internal {
        Payment memory payment = _paymentA();
        _mine(payment);
        _prove(_orderId(order), order.outputs[0], payment);
        _finalise(order, _id(recipient), payment.blockTime, _id(recipient));
    }

    // --- 1. Open, prove, finalise --- //

    /// @dev Nothing here is mocked: the light client is given the mainnet header of block 858615 and the oracle is
    /// given the mainnet transaction f1051a6d...9cfb with its Merkle proof.
    function test_settle() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order(0);
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _orderId(order);

        _lock(order);
        assertEq(_locked(), AMOUNT);
        assertEq(_balance(_solver()), 0);

        // The payment is not on the chain the light client follows yet.
        _assertNotFinalisable(order, payoutRecipient, payment.blockTime);

        _mine(payment);
        assertEq(prism.getLatestBlockHeight(), Vectors.HEIGHT_858615);
        assertEq(prism.getBlockHash(Vectors.HEIGHT_858615), Vectors.HASH_858615);

        // Confirmed, but not proven to the oracle.
        _assertNotFinalisable(order, payoutRecipient, payment.blockTime);

        vm.expectEmit();
        emit BitcoinOracle.OutputFilled(orderId, _id(payoutRecipient), payment.blockTime, output, payment.sats);
        vm.expectEmit();
        emit BitcoinOracle.OutputVerified(payment.proof.txId);
        _prove(orderId, output, payment);
        assertTrue(_isAttested(orderId, output, _id(payoutRecipient), payment.blockTime));

        // The fill is attested for the payout recipient at the time of the block, and for nothing else.
        vm.expectRevert(BaseInputOracle.NotProven.selector);
        _finalise(order, _id(otherRecipient), payment.blockTime, _id(payoutRecipient));
        _assertNotFinalisable(order, payoutRecipient, payment.blockTime - 1);
        _assertNotFinalisable(order, payoutRecipient, payment.previousBlockTime);

        vm.expectEmit();
        emit InputSettlerBase.Finalised(orderId, _id(payoutRecipient), _id(payoutRecipient));
        _finalise(order, _id(payoutRecipient), payment.blockTime, _id(payoutRecipient));

        assertEq(_balance(payoutRecipient), AMOUNT);
        assertEq(_balance(_solver()), 0);
        assertEq(_balance(relayer), 0);
        assertEq(_locked(), 0);

        // Finalised once.
        vm.expectRevert(_finalisedError());
        _finalise(order, _id(payoutRecipient), payment.blockTime, _id(payoutRecipient));
        assertEq(_balance(payoutRecipient), AMOUNT);
    }

    /// @dev The overload of verify that timestamps the fill by the block before the payment's.
    function test_settle_with_previous_block_timestamp() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order(0);
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _orderId(order);
        _lock(order);
        _mine(payment);

        vm.expectEmit();
        emit BitcoinOracle.OutputFilled(orderId, _id(payoutRecipient), payment.previousBlockTime, output, payment.sats);
        _proveWithPreviousBlock(orderId, output, payment);

        assertTrue(_isAttested(orderId, output, _id(payoutRecipient), payment.previousBlockTime));
        assertFalse(_isAttested(orderId, output, _id(payoutRecipient), payment.blockTime));
        _assertNotFinalisable(order, payoutRecipient, payment.blockTime);

        _finalise(order, _id(payoutRecipient), payment.previousBlockTime, _id(payoutRecipient));
        assertEq(_balance(payoutRecipient), AMOUNT);
        assertEq(_locked(), 0);
    }

    /// @dev A payment whose transaction has a further output, and a payment to a witness program in the next block.
    function test_settle_other_real_payments() external {
        Payment[2] memory payments = [_paymentB(), _paymentC()];
        address[2] memory recipients = [payoutRecipient, otherRecipient];

        for (uint256 i; i < payments.length; ++i) {
            Payment memory payment = payments[i];
            StandardOrder memory order = _order(_output(payment, _context(recipients[i], 0)), i);
            bytes32 orderId = _orderId(order);
            _lock(order);

            _mine(payment);
            if (i == 0) _prove(orderId, order.outputs[0], payment);
            else _proveWithPreviousBlock(orderId, order.outputs[0], payment);
            uint32 timestamp = i == 0 ? payment.blockTime : payment.previousBlockTime;

            _finalise(order, _id(recipients[i]), timestamp, _id(recipients[i]));
            assertEq(_balance(recipients[i]), AMOUNT);
        }
        assertEq(_locked(), 0);
    }

    /// @dev An output that asks for 2 confirmations can be proven once the light client has the next header.
    function test_settle_after_confirmations() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order(_output(payment, 2, _context(payoutRecipient, 0)), 0);
        bytes32 orderId = _orderId(order);
        _lock(order);

        _mineTo(Vectors.HEIGHT_858615);
        vm.expectRevert(abi.encodeWithSelector(TooFewConfirmations.selector, 1, 2));
        _prove(orderId, order.outputs[0], payment);
        _assertNotFinalisable(order, payoutRecipient, payment.blockTime);

        _mineTo(Vectors.HEIGHT_858616);
        _prove(orderId, order.outputs[0], payment);
        // The fill keeps the timestamp of the block of the payment.
        _finalise(order, _id(payoutRecipient), payment.blockTime, _id(payoutRecipient));
        assertEq(_balance(payoutRecipient), AMOUNT);
    }

    // --- 2. & 3. Purchase --- //

    function test_purchase_then_settle() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order(PURCHASABLE);
        bytes32 orderId = _orderId(order);
        _lock(order);

        // The payout recipient is paid before anything is proven.
        _token().mint(buyer, PAID);
        _purchase(order, _id(newOwner));
        assertEq(_balance(payoutRecipient), PAID);
        assertEq(_balance(buyer), 0);
        assertEq(_locked(), AMOUNT);

        _mine(payment);
        _prove(orderId, order.outputs[0], payment);

        // The order is no longer the payout recipient's.
        vm.expectRevert(_notOwnerError(_id(newOwner), _id(payoutRecipient)));
        _finalise(order, _id(payoutRecipient), payment.blockTime, _id(payoutRecipient));

        // The attested solver is still the payout recipient: the purchaser is only the destination.
        _finalise(order, _id(payoutRecipient), payment.blockTime, _id(newOwner));
        assertEq(_balance(newOwner), AMOUNT);
        assertEq(_balance(payoutRecipient), PAID);
        assertEq(_balance(buyer), 0);
        assertEq(_locked(), 0);
    }

    /// @dev A purchase has no timing relation to the fill. Once the payment has been proven in time, the purchaser no
    /// longer carries the risk that it never is: until someone finalises, anyone can pay the payout recipient
    /// `amount - fee` and finalise the whole input to itself in the same block. An order that allows purchases
    /// therefore pays its recipient `amount - fee` whenever a buyer reaches a proven order before finalise does.
    function test_purchase_after_proof_takes_the_fee_from_the_recipient() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order(PURCHASABLE);
        bytes32 orderId = _orderId(order);
        _lock(order);

        _mine(payment);
        _prove(orderId, order.outputs[0], payment);

        _token().mint(buyer, PAID);
        _purchase(order, _id(buyer));
        assertEq(_balance(payoutRecipient), PAID);
        assertEq(_balance(buyer), 0);

        _finalise(order, _id(payoutRecipient), payment.blockTime, _id(buyer));
        assertEq(_balance(buyer), AMOUNT);
        assertEq(_balance(payoutRecipient), PAID);
        assertEq(_locked(), 0);
    }

    /// @dev An order that does not allow purchases pays its recipient in full, proven or not.
    function test_revert_purchase_not_purchasable_after_proof() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order(0);
        _lock(order);
        _mine(payment);
        _prove(_orderId(order), order.outputs[0], payment);

        _token().mint(buyer, PAID);
        vm.expectRevert(UnsignedPurchase.NotPurchasable.selector);
        _purchase(order, _id(buyer));
        assertEq(_balance(buyer), PAID);

        _finalise(order, _id(payoutRecipient), payment.blockTime, _id(payoutRecipient));
        assertEq(_balance(payoutRecipient), AMOUNT);
    }

    // --- 4. Never paid --- //

    function test_unpaid_order_returns_to_solver() external {
        StandardOrder memory order = _unpaidOrder(_context(payoutRecipient, 0));
        bytes32 orderId = _orderId(order);
        _lock(order);

        // Bitcoin moves on without a payment for the order: no payment of the vectors proves it.
        _mineTo(Vectors.HEIGHT_858616);
        Payment[3] memory payments = [_paymentA(), _paymentB(), _paymentC()];
        for (uint256 i; i < payments.length; ++i) {
            vm.expectPartialRevert(ScriptMismatch.selector);
            _prove(orderId, order.outputs[0], payments[i]);
            _assertNotFinalisable(order, payoutRecipient, payments[i].blockTime);
        }

        _reclaim(order);
        assertEq(_balance(_solver()), AMOUNT);
        assertEq(_balance(payoutRecipient), 0);
        assertEq(_locked(), 0);
    }

    /// @dev A payment of another amount to the script of the order proves nothing.
    function test_underpaid_order_returns_to_solver() external {
        Payment memory payment = _paymentA();
        MandateOutput memory output = _output(payment, _context(payoutRecipient, 0));
        output.amount = payment.sats + 1;
        StandardOrder memory order = _order(output, 0);
        bytes32 orderId = _orderId(order);
        _lock(order);

        _mine(payment);
        vm.expectRevert(BitcoinOracle.BadAmount.selector);
        _prove(orderId, output, payment);
        _assertNotFinalisable(order, payoutRecipient, payment.blockTime);

        _reclaim(order);
        assertEq(_balance(_solver()), AMOUNT);
    }

    /// @dev The purchaser of an order that is never paid has no claim on anyone: the payout recipient keeps what it
    /// was paid and the solver keeps its input.
    function test_purchased_unpaid_order_returns_to_solver() external {
        StandardOrder memory order = _unpaidOrder(_context(payoutRecipient, PURCHASABLE));
        _lock(order);
        _token().mint(buyer, PAID);
        _purchase(order, _id(newOwner));

        _reclaim(order);
        assertEq(_balance(_solver()), AMOUNT);
        assertEq(_balance(payoutRecipient), PAID);
        assertEq(_balance(newOwner), 0);
        assertEq(_balance(buyer), 0);
    }

    // --- 5. Late payment --- //

    /// @dev The payment confirms in a block after the fill deadline. The oracle attests it, with either timestamp, and
    /// the settler refuses both.
    function test_late_payment_is_attested_but_not_finalised() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order(0);
        order.fillDeadline = payment.previousBlockTime - 1;
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _orderId(order);
        _lock(order);

        _mine(payment);
        _prove(orderId, output, payment);
        _proveWithPreviousBlock(orderId, output, payment);
        assertTrue(_isAttested(orderId, output, _id(payoutRecipient), payment.blockTime));
        assertTrue(_isAttested(orderId, output, _id(payoutRecipient), payment.previousBlockTime));

        vm.expectRevert(
            abi.encodeWithSelector(InputSettlerBase.FilledTooLate.selector, order.fillDeadline, payment.blockTime)
        );
        _finalise(order, _id(payoutRecipient), payment.blockTime, _id(payoutRecipient));
        vm.expectRevert(
            abi.encodeWithSelector(
                InputSettlerBase.FilledTooLate.selector, order.fillDeadline, payment.previousBlockTime
            )
        );
        _finalise(order, _id(payoutRecipient), payment.previousBlockTime, _id(payoutRecipient));
        // A timestamp before the deadline was never attested.
        _assertNotFinalisable(order, payoutRecipient, order.fillDeadline);

        // The user has paid on Bitcoin and the solver keeps its input.
        _reclaim(order);
        assertEq(_balance(_solver()), AMOUNT);
        assertEq(_balance(payoutRecipient), 0);
    }

    /// @dev The fill deadline falls between the block of the payment and the block before it. The payment is late by
    /// its own block and in time by the previous one, which is what the second overload of verify is for.
    function test_payment_in_block_after_deadline_settles_with_previous_block_timestamp() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order(0);
        order.fillDeadline = payment.blockTime - 1;
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _orderId(order);
        _lock(order);

        _mine(payment);
        _prove(orderId, output, payment);
        vm.expectRevert(
            abi.encodeWithSelector(InputSettlerBase.FilledTooLate.selector, order.fillDeadline, payment.blockTime)
        );
        _finalise(order, _id(payoutRecipient), payment.blockTime, _id(payoutRecipient));

        _proveWithPreviousBlock(orderId, output, payment);
        _finalise(order, _id(payoutRecipient), payment.previousBlockTime, _id(payoutRecipient));
        assertEq(_balance(payoutRecipient), AMOUNT);
    }

    // --- 6. Bonds --- //

    function test_bond_proven_in_time_is_released_and_order_settles() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _bondedOrder();
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _orderId(order);
        _lock(order);

        _postBond(orderId, output, BOND);
        _assertBondState(orderId, output, BitcoinOracle.BondState.Bonded);
        assertEq(collateral.balanceOf(address(bitcoinOracle)), BOND);
        assertEq(collateral.balanceOf(bondPoster), 0);

        _mine(payment);
        _prove(orderId, output, payment);
        _assertBondState(orderId, output, BitcoinOracle.BondState.Proven);

        vm.prank(bondPoster);
        bitcoinOracle.withdraw();
        assertEq(collateral.balanceOf(bondPoster), BOND);
        assertEq(collateral.balanceOf(address(bitcoinOracle)), 0);
        assertEq(bitcoinOracle.credits(_solver()), 0);

        _finalise(order, _id(payoutRecipient), payment.blockTime, _id(payoutRecipient));
        assertEq(_balance(payoutRecipient), AMOUNT);
        assertEq(_locked(), 0);
    }

    function test_bond_of_unpaid_order_is_slashed_and_input_returns_to_solver() external {
        StandardOrder memory order = _unpaidOrder(_context(payoutRecipient, BOND, 0, _solver(), SLASH_TIME));
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _orderId(order);
        _lock(order);
        _postBond(orderId, output, BOND);

        vm.warp(SLASH_TIME);
        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.NotSlashable.selector, SLASH_TIME));
        bitcoinOracle.slash(orderId, output);

        vm.warp(uint256(SLASH_TIME) + 1);
        vm.prank(relayer);
        bitcoinOracle.slash(orderId, output);
        _assertBondState(orderId, output, BitcoinOracle.BondState.Slashed);

        vm.prank(bondPoster);
        vm.expectRevert(BitcoinOracle.NoCredit.selector);
        bitcoinOracle.withdraw();

        // The solver is the beneficiary of the bond: it is paid for the time its input was locked.
        vm.prank(_solver());
        bitcoinOracle.withdraw();
        assertEq(collateral.balanceOf(_solver()), BOND);
        assertEq(collateral.balanceOf(address(bitcoinOracle)), 0);

        _reclaim(order);
        assertEq(_balance(_solver()), AMOUNT);
        assertEq(_balance(payoutRecipient), 0);
    }

    /// @dev The payment was made in time but its proof reaches the oracle after the bond was slashed. The bond stays
    /// with the beneficiary and the order still settles: the bond follows the time of the proof, the order the time of
    /// the payment.
    function test_bond_slashed_then_proven_still_settles() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _bondedOrder();
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _orderId(order);
        _lock(order);
        _postBond(orderId, output, BOND);

        // The block of the payment is mined in time. Nobody proves the payment.
        _mine(payment);
        vm.warp(uint256(SLASH_TIME) + 1);
        bitcoinOracle.slash(orderId, output);

        _prove(orderId, output, payment);
        _assertBondState(orderId, output, BitcoinOracle.BondState.Slashed);
        assertEq(bitcoinOracle.credits(bondPoster), 0);
        assertEq(bitcoinOracle.credits(_solver()), BOND);

        _finalise(order, _id(payoutRecipient), payment.blockTime, _id(payoutRecipient));
        assertEq(_balance(payoutRecipient), AMOUNT);

        vm.prank(_solver());
        bitcoinOracle.withdraw();
        assertEq(collateral.balanceOf(_solver()), BOND);
        assertEq(collateral.balanceOf(address(bitcoinOracle)), 0);
    }

    /// @dev Without a call to slash, the late proof itself slashes the bond and attests the fill.
    function test_bond_proven_late_is_slashed_and_order_settles() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _bondedOrder();
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _orderId(order);
        _lock(order);
        _postBond(orderId, output, BOND);

        _mine(payment);
        vm.warp(uint256(SLASH_TIME) + 1);
        _prove(orderId, output, payment);
        _assertBondState(orderId, output, BitcoinOracle.BondState.Slashed);
        assertEq(bitcoinOracle.credits(_solver()), BOND);

        _finalise(order, _id(payoutRecipient), payment.blockTime, _id(payoutRecipient));
        assertEq(_balance(payoutRecipient), AMOUNT);
    }

    /// @dev Nothing ties an order to its bond: an order whose bond was never posted settles like any other, and its
    /// proof closes the bond.
    function test_bond_never_posted_order_settles() external {
        StandardOrder memory order = _bondedOrder();
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _orderId(order);
        _lock(order);

        _settle(order, payoutRecipient);
        assertEq(_balance(payoutRecipient), AMOUNT);
        _assertBondState(orderId, output, BitcoinOracle.BondState.Proven);

        collateral.mint(bondPoster, BOND);
        vm.startPrank(bondPoster);
        collateral.approve(address(bitcoinOracle), BOND);
        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.InvalidBondState.selector, BitcoinOracle.BondState.Proven));
        bitcoinOracle.bond(orderId, output);
        vm.stopPrank();
    }

    // --- 7. One payment, two orders --- //

    /// @dev One address, one order: the oracle cannot tell which order a payment was meant for. 2 orders that name
    /// the same script and amount are both proven by a single payment and both settle. The solver that reused its
    /// Bitcoin address releases 2 inputs for 1 payment.
    function test_one_payment_settles_every_order_naming_its_script_and_amount() external {
        Payment memory payment = _paymentA();
        StandardOrder memory order = _order(_output(payment, _context(payoutRecipient, 0)), 0);
        StandardOrder memory lookAlike = _order(_output(payment, _context(otherRecipient, 0)), 1);
        _lock(order);
        _lock(lookAlike);
        assertEq(_locked(), 2 * AMOUNT);

        _mine(payment);
        _prove(_orderId(order), order.outputs[0], payment);
        _prove(_orderId(lookAlike), lookAlike.outputs[0], payment);

        _finalise(order, _id(payoutRecipient), payment.blockTime, _id(payoutRecipient));
        _finalise(lookAlike, _id(otherRecipient), payment.blockTime, _id(otherRecipient));

        assertEq(_balance(payoutRecipient), AMOUNT);
        assertEq(_balance(otherRecipient), AMOUNT);
        assertEq(_locked(), 0);
    }

    /// @dev The same holds for a payment that was confirmed before the order existed.
    function test_payment_made_before_the_order_settles_it() external {
        Payment memory payment = _paymentA();
        _mine(payment);
        vm.warp(uint256(payment.blockTime) + 1 hours);

        StandardOrder memory order = _order(0);
        _lock(order);
        _prove(_orderId(order), order.outputs[0], payment);
        _finalise(order, _id(payoutRecipient), payment.blockTime, _id(payoutRecipient));
        assertEq(_balance(payoutRecipient), AMOUNT);
    }

    // --- 8. A proof is for one order --- //

    /// @dev Proving an order attests nothing for another order, whether it differs by its context or only by its
    /// identifier. Each has to be proven itself.
    function test_proof_of_one_order_does_not_settle_another() external {
        Payment memory payment = _paymentA();
        StandardOrder memory proven = _order(_output(payment, _context(payoutRecipient, 0)), 0);
        StandardOrder memory otherContext = _order(_output(payment, _context(otherRecipient, 0)), 1);
        StandardOrder memory otherId = _order(_output(payment, _context(payoutRecipient, 0)), 2);
        _lock(proven);
        _lock(otherContext);
        _lock(otherId);

        _mine(payment);
        _prove(_orderId(proven), proven.outputs[0], payment);

        _assertNotFinalisable(otherContext, otherRecipient, payment.blockTime);
        _assertNotFinalisable(otherId, payoutRecipient, payment.blockTime);
        // Nor with the solver the proven order was attested for.
        vm.expectRevert(_notOwnerError(_id(otherRecipient), _id(payoutRecipient)));
        _finalise(otherContext, _id(payoutRecipient), payment.blockTime, _id(payoutRecipient));
        vm.expectRevert(BaseInputOracle.NotProven.selector);
        _finalise(otherContext, _id(payoutRecipient), payment.blockTime, _id(otherRecipient));

        // A proof of the other order's identifier with the proven order's output attests nothing for it either.
        _prove(_orderId(otherContext), proven.outputs[0], payment);
        _assertNotFinalisable(otherContext, otherRecipient, payment.blockTime);
        vm.expectRevert(BaseInputOracle.NotProven.selector);
        _finalise(otherContext, _id(payoutRecipient), payment.blockTime, _id(otherRecipient));

        _finalise(proven, _id(payoutRecipient), payment.blockTime, _id(payoutRecipient));
        assertEq(_balance(payoutRecipient), AMOUNT);
        assertEq(_balance(otherRecipient), 0);
        assertEq(_locked(), 2 * AMOUNT);
    }

    // --- 9. Orders that do not name the oracle --- //

    /// @dev The payment is proven to the oracle the output names, which is not the oracle the order asks.
    function test_wrong_input_oracle_cannot_be_finalised() external {
        Payment memory payment = _paymentA();
        BitcoinOracle otherOracle = new BitcoinOracle(address(prism), address(collateral));
        StandardOrder memory order = _order(0);
        order.inputOracle = address(otherOracle);
        MandateOutput memory output = order.outputs[0];
        bytes32 orderId = _orderId(order);
        _lock(order);

        _mine(payment);
        _prove(orderId, output, payment);
        assertTrue(_isAttested(orderId, output, _id(payoutRecipient), payment.blockTime));

        // The input oracle refuses to prove an output it is not the settler of.
        vm.expectRevert(
            abi.encodeWithSelector(
                OutputVerificationLib.WrongOutputSettler.selector, _id(address(otherOracle)), output.settler
            )
        );
        otherOracle.verify(orderId, output, payment.blockNum, payment.proof, payment.txOutIndex);

        _assertNotFinalisable(order, payoutRecipient, payment.blockTime);
        _reclaim(order);
        assertEq(_balance(_solver()), AMOUNT);
    }

    function test_wrong_output_settler_cannot_be_finalised() external {
        Payment memory payment = _paymentA();
        MandateOutput memory output = _output(payment, _context(payoutRecipient, 0));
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

        _assertNotFinalisable(order, payoutRecipient, payment.blockTime);
        _reclaim(order);
        assertEq(_balance(_solver()), AMOUNT);
    }

    function test_wrong_output_chain_cannot_be_finalised() external {
        Payment memory payment = _paymentA();
        MandateOutput memory output = _output(payment, _context(payoutRecipient, 0));
        output.chainId = block.chainid + 1;
        StandardOrder memory order = _order(output, 0);
        bytes32 orderId = _orderId(order);
        _lock(order);

        _mine(payment);
        vm.expectRevert(
            abi.encodeWithSelector(OutputVerificationLib.WrongChain.selector, output.chainId, block.chainid)
        );
        _prove(orderId, output, payment);

        _assertNotFinalisable(order, payoutRecipient, payment.blockTime);
        _reclaim(order);
        assertEq(_balance(_solver()), AMOUNT);
    }

    /// @dev On this route `output.oracle` is not checked by anyone: the oracle files the fill under whatever the
    /// output names and, as the input oracle, looks it up under the same value. An order whose output names another
    /// oracle is proven and finalised like any other.
    function test_output_oracle_is_not_checked_on_the_same_chain_route() external {
        Payment memory payment = _paymentA();
        MandateOutput memory output = _output(payment, _context(payoutRecipient, 0));
        output.oracle = _id(makeAddr("notTheOracle"));
        StandardOrder memory order = _order(output, 0);
        bytes32 orderId = _orderId(order);
        _lock(order);

        _mine(payment);
        _prove(orderId, output, payment);
        assertTrue(_isAttested(orderId, output, _id(payoutRecipient), payment.blockTime));

        _finalise(order, _id(payoutRecipient), payment.blockTime, _id(payoutRecipient));
        assertEq(_balance(payoutRecipient), AMOUNT);
        assertEq(_locked(), 0);
    }
}
