// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Test } from "forge-std/Test.sol";

import { HashlockOracle } from "src/integrations/oracles/hashlock/HashlockOracle.sol";
import { MandateOutput, MandateOutputEncodingLib } from "src/libs/MandateOutputEncodingLib.sol";

import { RefEncodingLib } from "../../util/RefEncodingLib.sol";
import { HtlcScript } from "./HtlcScript.sol";

/// @dev The encoding library takes calldata.
contract MandateOutputEncodingHarness {
    function outputHash(
        MandateOutput calldata output
    ) external pure returns (bytes32) {
        return MandateOutputEncodingLib.getMandateOutputHash(output);
    }

    function fillDescriptionHash(
        bytes32 solver,
        bytes32 orderId,
        uint32 timestamp,
        MandateOutput calldata output
    ) external pure returns (bytes32) {
        return MandateOutputEncodingLib.hashFillDescription(solver, orderId, timestamp, output);
    }

    function notFilledDescriptionHash(
        bytes32 orderId,
        uint32 fillDeadline,
        MandateOutput calldata output
    ) external pure returns (bytes32) {
        return MandateOutputEncodingLib.hashNotFilledDescription(orderId, fillDeadline, output);
    }
}

/**
 * @notice Vectors for the Bitcoin leg of a HashlockOracle swap, and for the outputs of the oracle.
 *
 * @dev Every expected value comes from vectors/, written by vectors/make_vectors.mjs, which shares no code with the
 * contracts here. See vectors/README.md.
 * - htlc.json: P2WSH hash-time-locks, with a claim and a refund of each, and spends that must fail. The generator
 *   verified the spends with bcoin and bitcore-lib before writing them. Here they are not executed: this test checks
 *   that HtlcScript builds the same script, and that the secret a claim reveals on Bitcoin opens the oracle.
 * - oif.json: outputs of the oracle with their output, fill and not-filled hashes, encoded by the generator without
 *   the repository's libraries, with the keccak-256 of the noble-hashes package.
 */
contract HtlcVectorsTest is Test {
    string constant DIR = "test/oracle/hashlock/vectors/";

    /// @dev The number of vectors of each kind, so that a shorter file cannot quietly drop some.
    uint256 constant HTLC_CASES = 13;
    uint256 constant NEGATIVE_CASES = 11;
    uint256 constant OIF_CASES = 4;

    uint32 constant CLAIM_SEQUENCE = 0xfffffffd;

    string htlc;
    string oif;

    HashlockOracle oracle;
    MandateOutputEncodingHarness encoding;

    function setUp() public {
        htlc = vm.readFile(string.concat(DIR, "htlc.json"));
        oif = vm.readFile(string.concat(DIR, "oif.json"));
        oracle = new HashlockOracle();
        encoding = new MandateOutputEncodingHarness();
        vm.warp(1_700_000_000);
    }

    // --- Helpers --- //

    function _key(
        string memory list,
        uint256 i,
        string memory field
    ) internal pure returns (string memory) {
        return string.concat(list, "[", vm.toString(i), "].", field);
    }

    function _case(
        uint256 i,
        string memory field
    ) internal pure returns (string memory) {
        return _key(".cases", i, field);
    }

    function _count(
        string memory json,
        string memory list,
        uint256 n
    ) internal view {
        assertTrue(vm.keyExistsJson(json, string.concat(list, "[", vm.toString(n - 1), "]")), list);
        assertFalse(vm.keyExistsJson(json, string.concat(list, "[", vm.toString(n), "]")), list);
    }

    /// @dev An output of `oracle` on this chain, as a solver would open it for the hashlock.
    function _output(
        bytes32 hashlock,
        bytes32 filler
    ) internal view returns (MandateOutput memory) {
        bytes32 self = bytes32(uint256(uint160(address(oracle))));
        return MandateOutput({
            oracle: self,
            settler: self,
            chainId: block.chainid,
            token: bytes32(0),
            amount: 1e8,
            recipient: bytes32(uint256(0xb7c)),
            callbackData: hex"",
            context: abi.encodePacked(hashlock, filler)
        });
    }

    function _proven(
        MandateOutput memory output,
        bytes32 hash
    ) internal view returns (bool) {
        return HashlockOracle(address(uint160(uint256(output.oracle))))
            .isProven(output.chainId, output.oracle, output.settler, hash);
    }

    // --- Bitcoin transaction reading --- //

    struct Spend {
        /// @dev As explorers print it.
        bytes32 prevTxid;
        uint32 vout;
        uint32 sequence;
        uint32 locktime;
        bytes[] witness;
        /// @dev As explorers print it.
        bytes32 txid;
        /// @dev The double SHA-256 of the whole transaction, witness included, as explorers print it. It covers the
        /// signatures, which the txid does not.
        bytes32 wtxid;
    }

    function _le(
        bytes memory b,
        uint256 at,
        uint256 len
    ) internal pure returns (uint256 v) {
        for (uint256 i; i < len; ++i) {
            v |= uint256(uint8(b[at + i])) << (8 * i);
        }
    }

    function _varint(
        bytes memory b,
        uint256 at
    ) internal pure returns (uint256 value, uint256 next) {
        uint8 first = uint8(b[at]);
        if (first < 0xfd) return (first, at + 1);
        require(first == 0xfd, "varint too large for the vectors");
        return (_le(b, at + 1, 2), at + 3);
    }

    function _slice(
        bytes memory b,
        uint256 at,
        uint256 len
    ) internal pure returns (bytes memory out) {
        out = new bytes(len);
        for (uint256 i; i < len; ++i) {
            out[i] = b[at + i];
        }
    }

    function _reverse(
        bytes32 x
    ) internal pure returns (bytes32 y) {
        for (uint256 i; i < 32; ++i) {
            y |= bytes32(uint256(uint8(x[i])) << (8 * i));
        }
    }

    /// @dev Reads a segwit transaction with one input. Its txid is the double SHA-256 of it without marker, flag and
    /// witness.
    function _readSpend(
        bytes memory raw
    ) internal pure returns (Spend memory s) {
        require(raw[4] == 0x00 && raw[5] == 0x01, "not a segwit transaction");
        (uint256 inputs, uint256 at) = _varint(raw, 6);
        require(inputs == 1, "one input");
        bytes32 prev;
        assembly ("memory-safe") {
            prev := mload(add(add(raw, 0x20), at))
        }
        s.prevTxid = _reverse(prev);
        s.vout = uint32(_le(raw, at + 32, 4));
        uint256 len;
        (len, at) = _varint(raw, at + 36);
        require(len == 0, "a witness spend has an empty scriptSig");
        s.sequence = uint32(_le(raw, at, 4));
        uint256 outputs;
        (outputs, at) = _varint(raw, at + 4);
        for (uint256 i; i < outputs; ++i) {
            (len, at) = _varint(raw, at + 8);
            at += len;
        }
        uint256 endOfOutputs = at;
        uint256 items;
        (items, at) = _varint(raw, at);
        s.witness = new bytes[](items);
        for (uint256 i; i < items; ++i) {
            (len, at) = _varint(raw, at);
            s.witness[i] = _slice(raw, at, len);
            at += len;
        }
        assertEq(at + 4, raw.length, "transaction length");
        s.locktime = uint32(_le(raw, at, 4));
        bytes memory stripped = bytes.concat(_slice(raw, 0, 4), _slice(raw, 6, endOfOutputs - 6), _slice(raw, at, 4));
        s.txid = _reverse(sha256(abi.encodePacked(sha256(stripped))));
        s.wtxid = _reverse(sha256(abi.encodePacked(sha256(raw))));
    }

    /// @dev Expected proof key, from the reference encoding and not from the library the oracle uses.
    function _fillHash(
        bytes32 filler,
        bytes32 orderId,
        uint32 fillDeadline,
        MandateOutput memory output
    ) internal pure returns (bytes32) {
        return keccak256(RefEncodingLib.encodeFillDescription(filler, orderId, fillDeadline, output));
    }

    // --- htlc.json --- //

    function test_htlc_vector_counts() external view {
        _count(htlc, ".cases", HTLC_CASES);
        _count(htlc, ".negative", NEGATIVE_CASES);
        _count(oif, ".cases", OIF_CASES);
    }

    function test_hashlock_is_the_sha256_of_the_secret() external view {
        for (uint256 i; i < HTLC_CASES; ++i) {
            bytes32 secret = vm.parseJsonBytes32(htlc, _case(i, "secret"));
            assertEq(sha256(abi.encodePacked(secret)), vm.parseJsonBytes32(htlc, _case(i, "hashlock")), vm.toString(i));
        }
    }

    function test_htlc_script_rebuilds_the_witness_script_and_its_program() external view {
        string memory j = htlc;
        for (uint256 i; i < HTLC_CASES; ++i) {
            string memory label = vm.parseJsonString(j, _case(i, "name"));
            uint256 height = vm.parseJsonUint(j, _case(i, "height"));
            bytes memory script = HtlcScript.witnessScript(
                vm.parseJsonBytes32(j, _case(i, "hashlock")),
                vm.parseJsonBytes(j, _case(i, "claimKey")),
                vm.parseJsonBytes(j, _case(i, "refundKey")),
                height
            );
            assertEq(HtlcScript.heightPush(height), vm.parseJsonBytes(j, _case(i, "heightPush")), label);
            assertEq(script, vm.parseJsonBytes(j, _case(i, "witnessScript")), label);
            assertEq(HtlcScript.witnessProgram(script), vm.parseJsonBytes32(j, _case(i, "witnessProgram")), label);
            assertEq(HtlcScript.scriptPubKey(script), vm.parseJsonBytes(j, _case(i, "scriptPubKey")), label);
        }
    }

    /// @dev The negative spends use scripts of the same shape. The 31 and 33-byte ones lock to the hash of a value of
    /// that length, so that only OP_SIZE stops them.
    function test_htlc_script_rebuilds_the_witness_scripts_of_the_negative_spends() external view {
        string memory j = htlc;
        for (uint256 i; i < NEGATIVE_CASES; ++i) {
            string memory label = vm.parseJsonString(j, _key(".negative", i, "name"));
            bytes32 hashlock = vm.parseJsonBytes32(j, _key(".negative", i, "hashlock"));
            assertEq(sha256(vm.parseJsonBytes(j, _key(".negative", i, "preimage"))), hashlock, label);
            bytes memory script = HtlcScript.witnessScript(
                hashlock,
                vm.parseJsonBytes(j, _key(".negative", i, "claimKey")),
                vm.parseJsonBytes(j, _key(".negative", i, "refundKey")),
                vm.parseJsonUint(j, _key(".negative", i, "height"))
            );
            assertEq(script, vm.parseJsonBytes(j, _key(".negative", i, "witnessScript")), label);
            assertEq(HtlcScript.scriptPubKey(script), vm.parseJsonBytes(j, _key(".negative", i, "scriptPubKey")), label);
        }
    }

    /// @dev The wtxid pins every byte of the signed negative spends, so that one cannot turn into another failure.
    function test_negative_spends_match_their_txid_and_wtxid() external view {
        for (uint256 i; i < NEGATIVE_CASES; ++i) {
            string memory label = vm.parseJsonString(htlc, _key(".negative", i, "name"));
            Spend memory s = _readSpend(vm.parseJsonBytes(htlc, _key(".negative", i, "tx")));
            assertEq(s.txid, vm.parseJsonBytes32(htlc, _key(".negative", i, "txid")), label);
            assertEq(s.wtxid, vm.parseJsonBytes32(htlc, _key(".negative", i, "wtxid")), label);
            assertEq(s.prevTxid, vm.parseJsonBytes32(htlc, _key(".negative", i, "fundingTxid")), label);
            assertEq(s.vout, vm.parseJsonUint(htlc, _key(".negative", i, "vout")), label);
            assertEq(
                s.witness[s.witness.length - 1], vm.parseJsonBytes(htlc, _key(".negative", i, "witnessScript")), label
            );
        }
    }

    function test_height_push_is_minimal_at_the_byte_boundaries() external pure {
        assertEq(HtlcScript.heightPush(1), hex"51");
        assertEq(HtlcScript.heightPush(16), hex"60");
        assertEq(HtlcScript.heightPush(17), hex"0111");
        assertEq(HtlcScript.heightPush(127), hex"017f");
        assertEq(HtlcScript.heightPush(128), hex"028000");
        assertEq(HtlcScript.heightPush(32_767), hex"02ff7f");
        assertEq(HtlcScript.heightPush(32_768), hex"03008000");
        assertEq(HtlcScript.heightPush(499_999_999), hex"04ff64cd1d");
    }

    function test_height_push_rejects_zero_and_times() external {
        vm.expectRevert(HtlcScript.HeightOutOfRange.selector);
        this.heightPush(0);
        vm.expectRevert(HtlcScript.HeightOutOfRange.selector);
        this.heightPush(500_000_000);
    }

    function heightPush(
        uint256 height
    ) external pure returns (bytes memory) {
        return HtlcScript.heightPush(height);
    }

    function test_reveal_accepts_the_secret_of_the_case_and_rejects_another() external {
        for (uint256 i; i < HTLC_CASES; ++i) {
            bytes32 hashlock = vm.parseJsonBytes32(htlc, _case(i, "hashlock"));
            // The next case with another secret.
            uint256 other = (i + 1) % HTLC_CASES;
            while (vm.parseJsonBytes32(htlc, _case(other, "hashlock")) == hashlock) other = (other + 1) % HTLC_CASES;
            bytes32 filler = bytes32(uint256(uint160(makeAddr(string.concat("filler", vm.toString(i))))));
            MandateOutput memory output = _output(hashlock, filler);
            bytes32 orderId = keccak256(abi.encode("htlc order", i));
            uint32 fillDeadline = uint32(vm.getBlockTimestamp() + 1 hours);

            vm.expectRevert(HashlockOracle.WrongSecret.selector);
            oracle.reveal(orderId, output, vm.parseJsonBytes32(htlc, _case(other, "secret")), fillDeadline);

            oracle.reveal(orderId, output, vm.parseJsonBytes32(htlc, _case(i, "secret")), fillDeadline);
            assertTrue(_proven(output, _fillHash(filler, orderId, fillDeadline, output)), vm.toString(i));
        }
    }

    /// @dev The solver of a swap from an order on this chain to Bitcoin learns the secret from the user's claim on
    /// Bitcoin: the second item of its witness.
    function test_secret_lifted_from_a_bitcoin_claim_opens_the_oracle() external {
        for (uint256 i; i < HTLC_CASES; ++i) {
            string memory label = vm.parseJsonString(htlc, _case(i, "name"));
            bytes memory script = vm.parseJsonBytes(htlc, _case(i, "witnessScript"));
            Spend memory claim = _readSpend(vm.parseJsonBytes(htlc, _case(i, "claimTx")));

            assertEq(claim.txid, vm.parseJsonBytes32(htlc, _case(i, "claimTxid")), label);
            assertEq(claim.wtxid, vm.parseJsonBytes32(htlc, _case(i, "claimWtxid")), label);
            assertEq(claim.prevTxid, vm.parseJsonBytes32(htlc, _case(i, "fundingTxid")), label);
            assertEq(claim.vout, vm.parseJsonUint(htlc, _case(i, "vout")), label);
            assertEq(claim.sequence, CLAIM_SEQUENCE, label);
            assertEq(claim.locktime, 0, label);
            assertEq(claim.witness.length, 4, label);
            assertEq(claim.witness[2], hex"01", label);
            assertEq(claim.witness[3], script, label);
            assertEq(claim.witness[1].length, 32, label);
            bytes32 secret = bytes32(claim.witness[1]);

            bytes32 hashlock = vm.parseJsonBytes32(htlc, _case(i, "hashlock"));
            bytes32 filler = bytes32(uint256(uint160(makeAddr("solver"))));
            MandateOutput memory output = _output(hashlock, filler);
            bytes32 orderId = keccak256(abi.encode("btc claim", i));
            uint32 fillDeadline = uint32(vm.getBlockTimestamp() + 1 hours);
            oracle.reveal(orderId, output, secret, fillDeadline);
            assertTrue(_proven(output, _fillHash(filler, orderId, fillDeadline, output)), label);
            assertEq(
                oracle.revealedAt(orderId, keccak256(RefEncodingLib.encodeMandateOutput(output))),
                vm.getBlockTimestamp(),
                label
            );
        }
    }

    function test_bitcoin_refunds_lock_to_the_height_with_an_empty_selector() external view {
        for (uint256 i; i < HTLC_CASES; ++i) {
            string memory label = vm.parseJsonString(htlc, _case(i, "name"));
            Spend memory refund = _readSpend(vm.parseJsonBytes(htlc, _case(i, "refundTx")));
            uint256 height = vm.parseJsonUint(htlc, _case(i, "height"));
            assertEq(refund.txid, vm.parseJsonBytes32(htlc, _case(i, "refundTxid")), label);
            assertEq(refund.wtxid, vm.parseJsonBytes32(htlc, _case(i, "refundWtxid")), label);
            assertEq(refund.prevTxid, vm.parseJsonBytes32(htlc, _case(i, "fundingTxid")), label);
            assertEq(refund.vout, vm.parseJsonUint(htlc, _case(i, "vout")), label);
            assertEq(refund.sequence, CLAIM_SEQUENCE, label);
            assertEq(refund.locktime, height, label);
            assertEq(vm.parseJsonUint(htlc, _case(i, "refundFirstBlock")), height + 1, label);
            assertEq(refund.witness.length, 3, label);
            assertEq(refund.witness[1].length, 0, label);
            assertEq(refund.witness[2], vm.parseJsonBytes(htlc, _case(i, "witnessScript")), label);
        }
    }

    /// @dev The 32-byte value of the negative "wrong secret" claim is no secret to the oracle either.
    function test_wrong_secret_of_a_failing_bitcoin_claim_is_rejected() external {
        uint256 i = 2;
        assertEq(vm.parseJsonString(htlc, _key(".negative", i, "name")), "wrong secret");
        Spend memory claim = _readSpend(vm.parseJsonBytes(htlc, _key(".negative", i, "tx")));
        assertEq(claim.witness[1].length, 32);
        MandateOutput memory output =
            _output(vm.parseJsonBytes32(htlc, _key(".negative", i, "hashlock")), bytes32(uint256(1)));
        vm.expectRevert(HashlockOracle.WrongSecret.selector);
        oracle.reveal(bytes32(uint256(1)), output, bytes32(claim.witness[1]), uint32(vm.getBlockTimestamp()));
    }

    // --- oif.json --- //

    function _oifOutput(
        uint256 i
    ) internal view returns (MandateOutput memory output) {
        string memory j = oif;
        output = MandateOutput({
            oracle: vm.parseJsonBytes32(j, _case(i, "oracle")),
            settler: vm.parseJsonBytes32(j, _case(i, "settler")),
            chainId: vm.parseJsonUint(j, _case(i, "chainId")),
            token: vm.parseJsonBytes32(j, _case(i, "token")),
            amount: vm.parseJsonUint(j, _case(i, "amount")),
            recipient: vm.parseJsonBytes32(j, _case(i, "recipient")),
            callbackData: vm.parseJsonBytes(j, _case(i, "callbackData")),
            context: abi.encodePacked(
                vm.parseJsonBytes32(j, _case(i, "hashlock")), vm.parseJsonBytes32(j, _case(i, "filler"))
            )
        });
    }

    function test_oif_magics_are_those_of_the_encoding_library() external view {
        assertEq(bytes4(vm.parseJsonBytes(oif, ".fillMagic")), MandateOutputEncodingLib.FILL_MAGIC);
        assertEq(bytes4(vm.parseJsonBytes(oif, ".notFilledMagic")), MandateOutputEncodingLib.NOT_FILLED_MAGIC);
    }

    function test_encoding_library_reproduces_the_oif_hashes() external view {
        for (uint256 i; i < OIF_CASES; ++i) {
            MandateOutput memory output = _oifOutput(i);
            bytes32 orderId = vm.parseJsonBytes32(oif, _case(i, "orderId"));
            uint32 fillDeadline = uint32(vm.parseJsonUint(oif, _case(i, "fillDeadline")));
            bytes32 filler = vm.parseJsonBytes32(oif, _case(i, "filler"));
            string memory label = vm.toString(i);

            assertEq(output.context, vm.parseJsonBytes(oif, _case(i, "context")), label);
            assertEq(output.callbackData.length, 0, label);
            assertEq(
                sha256(abi.encodePacked(vm.parseJsonBytes32(oif, _case(i, "secret")))),
                vm.parseJsonBytes32(oif, _case(i, "hashlock")),
                label
            );
            assertEq(encoding.outputHash(output), vm.parseJsonBytes32(oif, _case(i, "outputHash")), label);
            assertEq(
                encoding.fillDescriptionHash(filler, orderId, fillDeadline, output),
                vm.parseJsonBytes32(oif, _case(i, "fillDescriptionHash")),
                label
            );
            assertEq(
                encoding.notFilledDescriptionHash(orderId, fillDeadline, output),
                vm.parseJsonBytes32(oif, _case(i, "notFilledDescriptionHash")),
                label
            );
        }
    }

    /// @dev Deploys the oracle at the vector's address on the vector's chain.
    function _oifSetUp(
        uint256 i
    ) internal returns (MandateOutput memory output, bytes32 orderId, uint32 fillDeadline) {
        output = _oifOutput(i);
        orderId = vm.parseJsonBytes32(oif, _case(i, "orderId"));
        fillDeadline = uint32(vm.parseJsonUint(oif, _case(i, "fillDeadline")));
        vm.chainId(output.chainId);
        deployCodeTo("HashlockOracle.sol:HashlockOracle", address(uint160(uint256(output.oracle))));
    }

    function test_oif_reveal_proves_exactly_the_fill_description() external {
        for (uint256 i; i < OIF_CASES; ++i) {
            uint256 snapshot = vm.snapshotState();
            (MandateOutput memory output, bytes32 orderId, uint32 fillDeadline) = _oifSetUp(i);
            HashlockOracle at = HashlockOracle(address(uint160(uint256(output.oracle))));
            vm.warp(fillDeadline);

            at.reveal(orderId, output, vm.parseJsonBytes32(oif, _case(i, "secret")), fillDeadline);

            string memory label = vm.toString(i);
            assertTrue(_proven(output, vm.parseJsonBytes32(oif, _case(i, "fillDescriptionHash"))), label);
            assertFalse(_proven(output, vm.parseJsonBytes32(oif, _case(i, "notFilledDescriptionHash"))), label);
            assertFalse(_proven(output, vm.parseJsonBytes32(oif, _case(i, "outputHash"))), label);
            assertEq(
                at.revealedAt(orderId, vm.parseJsonBytes32(oif, _case(i, "outputHash"))), vm.getBlockTimestamp(), label
            );
            vm.revertToState(snapshot);
        }
    }

    function test_oif_attest_not_filled_proves_exactly_the_not_filled_description() external {
        for (uint256 i; i < OIF_CASES; ++i) {
            uint256 snapshot = vm.snapshotState();
            (MandateOutput memory output, bytes32 orderId, uint32 fillDeadline) = _oifSetUp(i);
            HashlockOracle at = HashlockOracle(address(uint160(uint256(output.oracle))));
            vm.warp(uint256(fillDeadline) + 1);

            at.attestNotFilled(orderId, output, fillDeadline);

            string memory label = vm.toString(i);
            assertTrue(_proven(output, vm.parseJsonBytes32(oif, _case(i, "notFilledDescriptionHash"))), label);
            assertFalse(_proven(output, vm.parseJsonBytes32(oif, _case(i, "fillDescriptionHash"))), label);
            assertFalse(_proven(output, vm.parseJsonBytes32(oif, _case(i, "outputHash"))), label);
            vm.revertToState(snapshot);
        }
    }
}
