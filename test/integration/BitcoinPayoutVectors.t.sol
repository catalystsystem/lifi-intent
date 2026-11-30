// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { MandateOutput } from "../../src/input/types/MandateOutputType.sol";
import { BitcoinOracle } from "../../src/integrations/oracles/bitcoin/BitcoinOracle.sol";
import { BtcPrism } from "../../src/integrations/oracles/bitcoin/external/BtcPrism.sol";
import { Endian } from "../../src/integrations/oracles/bitcoin/external/Endian.sol";
import { BadParent, HashAboveTarget } from "../../src/integrations/oracles/bitcoin/external/interfaces/IBtcPrism.sol";
import { NoBlock } from "../../src/integrations/oracles/bitcoin/external/interfaces/IBtcTxVerifier.sol";
import {
    BlockHashMismatch,
    ScriptMismatch,
    TxMerkleRootMismatch
} from "../../src/integrations/oracles/bitcoin/external/library/BtcProof.sol";

import { BitcoinPayoutFixture, Payment } from "./BitcoinPayout.base.t.sol";
import { BitcoinPayoutVectors as Vectors } from "./BitcoinPayoutVectors.sol";

/**
 * @dev The oracle against the real light client, without a settler: the mainnet vectors are consistent, the light
 * client accepts their headers and nothing else, and the oracle proves each payment against it.
 */
contract BitcoinPayoutVectorsTest is BitcoinPayoutFixture {
    bytes32 constant ORDER_ID = keccak256("orderId");
    address constant PAYOUT_RECIPIENT = 0x1111111111111111111111111111111111111111;

    function setUp() public {
        _deployBitcoin();
    }

    function _payoutOutput(
        Payment memory payment
    ) internal view returns (MandateOutput memory) {
        return _output(payment, _context(PAYOUT_RECIPIENT, 0));
    }

    function _parent(
        bytes memory header
    ) internal pure returns (bytes32 parent) {
        assembly ("memory-safe") {
            parent := mload(add(header, 0x24)) // bytes[4:36]
        }
        return bytes32(Endian.reverse256(uint256(parent)));
    }

    function _time(
        bytes memory header
    ) internal pure returns (uint32) {
        bytes4 time;
        assembly ("memory-safe") {
            time := mload(add(header, 0x64)) // bytes[68:72]
        }
        return Endian.reverse32(uint32(time));
    }

    function _bits(
        bytes memory header
    ) internal pure returns (bytes4 bits) {
        assembly ("memory-safe") {
            bits := mload(add(header, 0x68)) // bytes[72:76]
        }
    }

    // --- Vectors --- //

    /// @dev The 3 headers are consecutive blocks of one retargeting period, none of them at its boundary.
    function test_headers_chain() external pure {
        assertEq(_parent(Vectors.HEADER_858615), _blockHash(Vectors.HEADER_858614));
        assertEq(_parent(Vectors.HEADER_858616), _blockHash(Vectors.HEADER_858615));
        assertEq(_blockHash(Vectors.HEADER_858615), Vectors.HASH_858615);

        assertEq(_time(Vectors.HEADER_858614), Vectors.TIME_858614);
        assertEq(_time(Vectors.HEADER_858615), Vectors.TIME_858615);
        assertEq(_time(Vectors.HEADER_858616), Vectors.TIME_858616);

        assertEq(_bits(Vectors.HEADER_858614), Vectors.BITS);
        assertEq(_bits(Vectors.HEADER_858615), Vectors.BITS);
        assertEq(_bits(Vectors.HEADER_858616), Vectors.BITS);

        assertEq(Vectors.HEIGHT_858614 / 2016, Vectors.HEIGHT_858616 / 2016);
        assertGt(Vectors.HEIGHT_858614 % 2016, 0);
        assertLt(Vectors.HEIGHT_858616 % 2016, 2015);
    }

    // --- Light client --- //

    function test_light_client_follows_the_headers() external {
        assertEq(prism.getLatestBlockHeight(), Vectors.HEIGHT_858614);
        assertEq(prism.getBlockHash(Vectors.HEIGHT_858614), _blockHash(Vectors.HEADER_858614));

        vm.expectEmit();
        emit BtcPrism.NewTip(Vectors.HEIGHT_858615, Vectors.TIME_858615, Vectors.HASH_858615);
        prism.submit(Vectors.HEIGHT_858615, Vectors.HEADER_858615);

        vm.expectEmit();
        emit BtcPrism.NewTip(Vectors.HEIGHT_858616, Vectors.TIME_858616, _blockHash(Vectors.HEADER_858616));
        prism.submit(Vectors.HEIGHT_858616, Vectors.HEADER_858616);

        assertEq(prism.getLatestBlockHeight(), Vectors.HEIGHT_858616);
        assertEq(prism.getLatestBlockTime(), Vectors.TIME_858616);
        assertEq(prism.getBlockHash(Vectors.HEIGHT_858615), Vectors.HASH_858615);
    }

    function test_light_client_follows_the_headers_in_one_segment() external {
        prism.submit(Vectors.HEIGHT_858615, bytes.concat(Vectors.HEADER_858615, Vectors.HEADER_858616));
        assertEq(prism.getLatestBlockHeight(), Vectors.HEIGHT_858616);
        assertEq(prism.getBlockHash(Vectors.HEIGHT_858616), _blockHash(Vectors.HEADER_858616));
    }

    /// @dev The stand-in for the timestamp of block 856800 is never read: the headers are accepted and the payments
    /// proven whatever the light client was told the start of its anchor's period was.
    /// forge-config: default.fuzz.runs = 256
    function test_period_start_time_is_not_read(
        uint32 periodStartTime
    ) external {
        vm.assume(periodStartTime != 0);
        prism = _deployLightClient(periodStartTime);
        bitcoinOracle = new BitcoinOracle(address(prism), address(collateral));

        Payment memory payment = _paymentC();
        _mine(payment);
        assertEq(prism.getBlockHash(Vectors.HEIGHT_858615), Vectors.HASH_858615);
        assertEq(prism.getBlockHash(Vectors.HEIGHT_858616), _blockHash(Vectors.HEADER_858616));

        MandateOutput memory output = _payoutOutput(payment);
        _prove(ORDER_ID, output, payment);
        assertTrue(_isAttested(ORDER_ID, output, _id(PAYOUT_RECIPIENT), payment.blockTime));
    }

    /// @dev Not mainnet data: the header of 858615 with its nonce changed no longer meets its own target.
    function test_revert_light_client_altered_header() external {
        bytes memory header = Vectors.HEADER_858615;
        header[79] = bytes1(uint8(header[79]) ^ 0x01);

        vm.expectRevert(HashAboveTarget.selector);
        prism.submit(Vectors.HEIGHT_858615, header);
    }

    function test_revert_light_client_header_without_its_parent() external {
        vm.expectRevert(BadParent.selector);
        prism.submit(Vectors.HEIGHT_858615, Vectors.HEADER_858616);
    }

    // --- Oracle --- //

    function test_verify_each_payment() external {
        Payment[3] memory payments = [_paymentA(), _paymentB(), _paymentC()];
        _mineTo(Vectors.HEIGHT_858616);

        for (uint256 i; i < payments.length; ++i) {
            Payment memory payment = payments[i];
            MandateOutput memory output = _payoutOutput(payment);

            vm.expectEmit();
            emit BitcoinOracle.OutputFilled(ORDER_ID, _id(PAYOUT_RECIPIENT), payment.blockTime, output, payment.sats);
            vm.expectEmit();
            emit BitcoinOracle.OutputVerified(payment.proof.txId);
            _prove(ORDER_ID, output, payment);
            assertTrue(_isAttested(ORDER_ID, output, _id(PAYOUT_RECIPIENT), payment.blockTime));
            assertFalse(_isAttested(ORDER_ID, output, _id(PAYOUT_RECIPIENT), payment.previousBlockTime));

            _proveWithPreviousBlock(ORDER_ID, output, payment);
            assertTrue(_isAttested(ORDER_ID, output, _id(PAYOUT_RECIPIENT), payment.previousBlockTime));
        }
    }

    /// @dev A payment cannot be proven before the light client has its block.
    function test_revert_verify_before_the_block() external {
        Payment memory payment = _paymentA();
        MandateOutput memory output = _payoutOutput(payment);

        vm.expectRevert(abi.encodeWithSelector(NoBlock.selector, Vectors.HEIGHT_858614, Vectors.HEIGHT_858615));
        _prove(ORDER_ID, output, payment);

        // Nor against the block the light client does have.
        vm.expectRevert(
            abi.encodeWithSelector(BlockHashMismatch.selector, Vectors.HASH_858615, _blockHash(Vectors.HEADER_858614))
        );
        vm.prank(relayer);
        bitcoinOracle.verify(ORDER_ID, output, Vectors.HEIGHT_858614, payment.proof, payment.txOutIndex);
    }

    /// @dev A payment is proven by its own block only.
    function test_revert_verify_against_another_block() external {
        Payment memory payment = _paymentA();
        MandateOutput memory output = _payoutOutput(payment);
        _mineTo(Vectors.HEIGHT_858616);

        // The header of the payment's block, at the height of the next block.
        vm.expectRevert(
            abi.encodeWithSelector(BlockHashMismatch.selector, Vectors.HASH_858615, _blockHash(Vectors.HEADER_858616))
        );
        vm.prank(relayer);
        bitcoinOracle.verify(ORDER_ID, output, Vectors.HEIGHT_858616, payment.proof, payment.txOutIndex);

        // The header of the next block, which does not commit to the payment.
        payment.proof.blockHeader = Vectors.HEADER_858616;
        vm.expectPartialRevert(TxMerkleRootMismatch.selector);
        vm.prank(relayer);
        bitcoinOracle.verify(ORDER_ID, output, Vectors.HEIGHT_858616, payment.proof, payment.txOutIndex);
    }

    /// @dev A payment proves the output that names its script and amount, not the output of another payment.
    function test_revert_verify_payment_of_another_output() external {
        Payment memory paymentA = _paymentA();
        Payment memory paymentB = _paymentB();
        _mine(paymentA);

        vm.expectPartialRevert(ScriptMismatch.selector);
        _prove(ORDER_ID, _payoutOutput(paymentA), paymentB);

        // The second output of the transaction of payment B is an OP_RETURN.
        paymentB.txOutIndex = 1;
        vm.expectPartialRevert(ScriptMismatch.selector);
        _prove(ORDER_ID, _payoutOutput(paymentB), paymentB);
    }
}
