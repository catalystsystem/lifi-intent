// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Test, Vm } from "forge-std/Test.sol";

import { BtcPrism } from "src/integrations/oracles/bitcoin/external/BtcPrism.sol";
import {
    BadParent,
    HashAboveTarget,
    InsufficientTotalDifficulty,
    NoBlocksSubmitted,
    PeriodStartTimeMismatch,
    SegmentAboveTip,
    WrongDifficultyBits,
    WrongHeaderLength,
    ZeroPeriodTime
} from "src/integrations/oracles/bitcoin/external/interfaces/IBtcPrism.sol";

/**
 * @dev Lets a test overwrite stored periods and block hashes, standing in for state that cannot be built from real
 * mainnet data (a zero nTime, a competing fork).
 */
contract BtcPrismHarness is BtcPrism {
    constructor(
        uint120 _blockHeight,
        bytes32 _blockHash,
        uint120 _blockTime,
        bytes4 _bits,
        uint32 _periodStartTime,
        bool _isTestnet
    ) BtcPrism(_blockHeight, _blockHash, _blockTime, _bits, _periodStartTime, _isTestnet) { }

    function setPeriod(
        uint256 period,
        bytes4 bits,
        uint32 startTime,
        uint32 endTime
    ) external {
        periods[period] = Period({ bits: bits, startTime: startTime, endTime: endTime });
    }

    function setBlockHash(
        uint256 blockHeight,
        bytes32 blockHash
    ) external {
        blockHashes[blockHeight % 2000] = blockHash;
    }
}

/**
 * @dev Ported from the light client's own repository. All headers are Bitcoin mainnet blocks 717695 to 717697, which
 * span the retarget at 717696 = 356 * 2016. Header fields are little-endian.
 */
contract BtcPrismTest is Test {
    // version, parent hash, tx merkle root, timestamp, difficulty bits, nonce of block 717695.
    bytes constant VERSION_717695 = hex"04002020";
    bytes constant PARENT_717695 = hex"edae5e1bd8a0e007e529fe33d099ebb7a82a06d6d63d0b000000000000000000";
    bytes constant TX_ROOT_717695 = hex"f8aec519bcd878c9713dc8153a72fd62e3667c5ade70d8d0415584b8528d79ca";
    bytes constant NTIME_717695 = hex"0b40d961";
    bytes constant NBITS_717695 = hex"ab980b17";
    bytes constant NONCE_717695 = hex"3dcc4d5a";

    bytes constant HEADER_717695 =
        hex"04002020edae5e1bd8a0e007e529fe33d099ebb7a82a06d6d63d0b000000000000000000f8aec519bcd878c9713dc8153a72fd62e3667c5ade70d8d0415584b8528d79ca0b40d961ab980b173dcc4d5a";
    bytes constant HEADER_717696 =
        hex"000040209acaa5d26d392ace656c2428c991b0a3d3d773845a1300000000000000000000aa8e225b1f3ea6c4b7afd5aa1cecf691a8beaa7fa1e579ce240e4a62b5ac8ecc2141d9618b8c0b170d5c05bb";
    bytes constant HEADER_717697 =
        hex"0400c020bf559a5b0479c2a73627af40cef1835d44de7b32dd3503000000000000000000fe7be65b41f6cf522eac2a63f9dde1f7a6f61eee93c648c74b79cfc242dd1a94f241d9618b8c0b17ac09604c";

    bytes32 constant HASH_717694 = 0x0000000000000000000b3dd6d6062aa8b7eb99d033fe29e507e0a0d81b5eaeed;
    bytes32 constant HASH_717695 = 0x00000000000000000000135a8473d7d3a3b091c928246c65ce2a396dd2a5ca9a;
    bytes32 constant HASH_717696 = 0x0000000000000000000335dd327bde445d83f1ce40af2736a7c279045b9a55bf;
    bytes32 constant HASH_717697 = 0x00000000000000000000794d6f4f6ee1c09e69a81469d7456e67be3d724223fb;

    uint32 constant TIME_715680 = 1640422999; // first block of period 355
    uint32 constant TIME_717694 = 1641627092;
    uint32 constant TIME_717695 = 1641627659; // last block of period 355
    uint32 constant TIME_717696 = 1641627937; // first block of period 356
    uint32 constant TIME_717697 = 1641628146;

    bytes4 constant BITS_355 = hex"ab980b17";
    bytes4 constant BITS_356 = hex"8b8c0b17";

    /// @dev Anchored at 717694, two blocks before the retarget.
    function _prism() internal returns (BtcPrismHarness) {
        return new BtcPrismHarness(717694, HASH_717694, TIME_717694, BITS_355, TIME_715680, false);
    }

    function _assertPeriod(
        BtcPrism prism,
        uint256 period,
        bytes4 bits,
        uint256 startTime,
        uint256 endTime
    ) internal view {
        (bytes4 storedBits, uint32 storedStartTime, uint32 storedEndTime) = prism.periods(period);
        assertEq(storedBits, bits, "bits");
        assertEq(storedStartTime, startTime, "startTime");
        assertEq(storedEndTime, endTime, "endTime");
    }

    // --- Headers and difficulty --- //

    function test_header_constants() external pure {
        assertEq(
            HEADER_717695,
            bytes.concat(VERSION_717695, PARENT_717695, TX_ROOT_717695, NTIME_717695, NBITS_717695, NONCE_717695)
        );
    }

    function test_get_target() external {
        BtcPrism prism = _prism();
        assertEq(
            prism.targetFromBits(hex"8b8c0b17"), 0x0000000000000000000B8C8B0000000000000000000000000000000000000000
        );
        assertEq(
            prism.targetFromBits(hex"cb04041b"), 0x00000000000404CB000000000000000000000000000000000000000000000000
        );
        assertEq(
            prism.targetFromBits(hex"206a0917"), 0x000000000000000000096A200000000000000000000000000000000000000000
        );
    }

    function test_get_next_bits() external {
        BtcPrism prism = _prism();
        // real retarget @717696
        assertEq(prism.computeNextDifficultyBits(hex"ab980b17", 1640422999, 1641627659), bytes4(hex"8b8c0b17"));
        // real first difficulty change @32256
        assertEq(prism.computeNextDifficultyBits(hex"ffff001d", 1261130161, 1262152739), bytes4(hex"6ad8001d"));
        // @2016: capped at powLimit, mantissa sign bit normalised
        assertEq(prism.computeNextDifficultyBits(hex"ffff001d", 1231006505, 1233061996), bytes4(hex"ffff001d"));
        // negative timespan clamps to 2 weeks / 4
        assertEq(prism.computeNextDifficultyBits(hex"ab980b17", 1000, 0), bytes4(hex"2ae60217"));
        // timespan clamps to 2 weeks * 4
        assertEq(prism.computeNextDifficultyBits(hex"ab980b17", 0, 100000000), bytes4(hex"ac622e17"));
    }

    /// @dev Compact nBits as Bitcoin Core writes them (0x1d00ffff) to header byte order (hex"ffff001d").
    function _le(
        uint32 compact
    ) internal pure returns (bytes4) {
        return bytes4(
            (compact >> 24) | ((compact >> 8) & 0xff00) | ((compact << 8) & 0xff0000) | ((compact << 24) & 0xff000000)
        );
    }

    /// @dev Bitcoin Core src/test/pow_tests.cpp: CalculateNextWorkRequired(nBits, nFirstBlockTime, nTime).
    function test_get_next_bits_core_vectors() external {
        BtcPrism prism = _prism();
        // get_next_work: no constraint applies (retarget @32256)
        assertEq(prism.computeNextDifficultyBits(_le(0x1d00ffff), 1261130161, 1262152739), _le(0x1d00d86a));
        // get_next_work_pow_limit: capped at powLimit (retarget @2016)
        assertEq(prism.computeNextDifficultyBits(_le(0x1d00ffff), 1231006505, 1233061996), _le(0x1d00ffff));
        // get_next_work_lower_limit_actual: timespan clamped to 2 weeks / 4 (retarget @68544)
        assertEq(prism.computeNextDifficultyBits(_le(0x1c05a3f4), 1279008237, 1279297671), _le(0x1c0168fd));
        // get_next_work_lower_limit_rounding: mantissa not a multiple of 4, exactly 2 weeks / 4
        assertEq(prism.computeNextDifficultyBits(_le(0x1c05a3f5), 1279297671 - 302400, 1279297671), _le(0x1c0168fd));
        // get_next_work_negative_actual: last block earlier than the first
        assertEq(prism.computeNextDifficultyBits(_le(0x1c05a3f4), 1279297671, 1279008237), _le(0x1c0168fd));
        // get_next_work_upper_limit_actual: timespan clamped to 2 weeks * 4
        assertEq(prism.computeNextDifficultyBits(_le(0x1c387f6f), 1263163443, 1269211443), _le(0x1d00e1fd));
        // get_next_work_first_block_time: 2015 intervals of 600s, measured from the first block's own time
        assertEq(
            prism.computeNextDifficultyBits(_le(0x1c05a3f4), 1269211443 + 2016 * 600, 1269211443 + 4031 * 600),
            _le(0x1c05a33c)
        );
    }

    /**
     * @dev Every bignum_SetCompact vector of Bitcoin Core src/test/arith_uint256_tests.cpp, through DeriveTarget
     * (src/pow.cpp): a negative, zero, overflowing or above-powLimit target is invalid, which targetFromBits reports as
     * 0.
     */
    function test_get_target_core_vectors() external {
        BtcPrism prism = _prism();
        // zero
        assertEq(prism.targetFromBits(_le(0x00000000)), 0);
        assertEq(prism.targetFromBits(_le(0x00123456)), 0);
        assertEq(prism.targetFromBits(_le(0x01003456)), 0);
        assertEq(prism.targetFromBits(_le(0x02000056)), 0);
        assertEq(prism.targetFromBits(_le(0x03000000)), 0);
        assertEq(prism.targetFromBits(_le(0x04000000)), 0);
        assertEq(prism.targetFromBits(_le(0x00923456)), 0);
        assertEq(prism.targetFromBits(_le(0x01803456)), 0);
        assertEq(prism.targetFromBits(_le(0x02800056)), 0);
        assertEq(prism.targetFromBits(_le(0x03800000)), 0);
        assertEq(prism.targetFromBits(_le(0x04800000)), 0);
        // valid, including exponents below 3
        assertEq(prism.targetFromBits(_le(0x01123456)), 0x12);
        assertEq(prism.targetFromBits(_le(0x02123456)), 0x1234);
        assertEq(prism.targetFromBits(_le(0x03123456)), 0x123456);
        assertEq(prism.targetFromBits(_le(0x04123456)), 0x12345600);
        assertEq(prism.targetFromBits(_le(0x05009234)), 0x92340000);
        // negative
        assertEq(prism.targetFromBits(_le(0x01fedcba)), 0);
        assertEq(prism.targetFromBits(_le(0x04923456)), 0);
        // above powLimit (a valid SetCompact value Core still rejects as a target), and overflowing
        assertEq(prism.targetFromBits(_le(0x20123456)), 0);
        assertEq(prism.targetFromBits(_le(0xff123456)), 0);
        // the largest representable target at most powLimit, and the next one up (2^224)
        assertEq(
            prism.targetFromBits(_le(0x1d00ffff)), 0x00000000ffff0000000000000000000000000000000000000000000000000000
        );
        assertEq(prism.targetFromBits(_le(0x1d010000)), 0);
    }

    /// @dev Core's retarget decodes the previous nBits without a range check and caps the result at powLimit.
    function test_get_next_bits_unvalidated_previous_bits() external {
        BtcPrism prism = _prism();
        assertEq(prism.computeNextDifficultyBits(_le(0x1d010000), 0, 1209600), _le(0x1d00ffff));
    }

    /// @dev Bitcoin Core accepts a hash equal to the target, and checks the anchor like any other header.
    function test_revert_constructor_invalid_anchor_target() external {
        // a target the anchor hash does not meet
        vm.expectRevert(abi.encodeWithSelector(HashAboveTarget.selector));
        new BtcPrism(717694, HASH_717694, TIME_717694, _le(0x03000001), TIME_715680, false);
        // negative
        vm.expectRevert(abi.encodeWithSelector(HashAboveTarget.selector));
        new BtcPrism(717694, HASH_717694, TIME_717694, _le(0x1b923456), TIME_715680, false);
        // above powLimit: any hash would meet it
        vm.expectRevert(abi.encodeWithSelector(HashAboveTarget.selector));
        new BtcPrism(717694, HASH_717694, TIME_717694, _le(0x2100ffff), TIME_715680, true);
        // a hash equal to the target is accepted
        new BtcPrism(717694, bytes32(uint256(0x123456) << 192), TIME_717694, _le(0x1b123456), TIME_715680, true);
    }

    /// @dev Testnet skips the difficulty rules, but a header must still carry a target Core accepts.
    function test_revert_submit_testnet_invalid_target() external {
        BtcPrism prism = new BtcPrism(717694, HASH_717694, TIME_717694, BITS_355, TIME_715680, true);
        // Header 717695 with nBits replaced: one above powLimit, one negative. Before Core's range check either
        // decoded to a target every hash meets.
        bytes memory head = bytes.concat(VERSION_717695, PARENT_717695, TX_ROOT_717695, NTIME_717695);
        vm.expectRevert(abi.encodeWithSelector(HashAboveTarget.selector));
        prism.submit(717695, bytes.concat(head, hex"ffff0021", NONCE_717695));
        vm.expectRevert(abi.encodeWithSelector(HashAboveTarget.selector));
        prism.submit(717695, bytes.concat(head, hex"ffffff20", NONCE_717695));
        assertEq(prism.getLatestBlockHeight(), 717694);
    }

    // --- Submitting headers --- //

    function test_submit() external {
        BtcPrism prism = _prism();
        assertEq(prism.getLatestBlockHeight(), 717694);

        vm.expectEmit();
        emit BtcPrism.NewTip(717695, TIME_717695, HASH_717695);
        prism.submit(717695, HEADER_717695);

        assertEq(prism.getLatestBlockHeight(), 717695);
        assertEq(prism.getLatestBlockTime(), TIME_717695);
        assertEq(prism.getBlockHash(717695), HASH_717695);
    }

    /// @dev A single header: the last of its period, the first of the next (a retarget), then one inside a period.
    /// forge-config: default.isolate = true
    function test_submit_gas() external {
        BtcPrism prism = _prism();

        prism.submit(717695, HEADER_717695);
        vm.snapshotGasLastCall("oracle", "btcPrismSubmitPeriodEnd");

        prism.submit(717696, HEADER_717696);
        vm.snapshotGasLastCall("oracle", "btcPrismSubmitRetarget");

        prism.submit(717697, HEADER_717697);
        vm.snapshotGasLastCall("oracle", "btcPrismSubmit");
    }

    function test_revert_submit_invalid_header() external {
        BtcPrism prism = _prism();

        vm.expectRevert(abi.encodeWithSelector(BadParent.selector));
        prism.submit(
            717695,
            bytes.concat(VERSION_717695, TX_ROOT_717695, TX_ROOT_717695, NTIME_717695, NBITS_717695, NONCE_717695)
        );

        vm.expectRevert(abi.encodeWithSelector(WrongHeaderLength.selector));
        prism.submit(717695, bytes.concat(HEADER_717695, hex"00"));

        vm.expectRevert(abi.encodeWithSelector(HashAboveTarget.selector));
        prism.submit(
            717695,
            bytes.concat(VERSION_717695, PARENT_717695, TX_ROOT_717695, NTIME_717695, NBITS_717695, hex"41b360c0")
        );

        assertEq(prism.getLatestBlockHeight(), 717694);
    }

    function test_revert_submit_no_headers() external {
        BtcPrism prism = _prism();
        prism.submit(717695, HEADER_717695);

        vm.expectRevert(abi.encodeWithSelector(NoBlocksSubmitted.selector));
        prism.submit(717696, hex"");
        assertEq(prism.getLatestBlockHeight(), 717695);
    }

    // --- Retarget --- //

    function test_retarget() external {
        BtcPrism prism = _prism();
        prism.submit(717695, HEADER_717695);

        vm.expectEmit();
        // total difficulty = (2^256 - 1) / (new target)
        emit BtcPrism.NewTotalDifficultySinceRetarget(717696, 104678001670374021593451, 386632843);
        vm.expectEmit();
        emit BtcPrism.NewTip(717696, TIME_717696, HASH_717696);
        prism.submit(717696, HEADER_717696);

        assertEq(prism.getLatestBlockHeight(), 717696);
        assertEq(prism.getLatestBlockTime(), TIME_717696);
        assertEq(prism.getBlockHash(717696), HASH_717696);
    }

    function test_retarget_longer() external {
        BtcPrism prism = _prism();
        prism.submit(717695, HEADER_717695);

        vm.expectEmit();
        emit BtcPrism.NewTotalDifficultySinceRetarget(717697, 209356003340748043186902, 386632843);
        vm.expectEmit();
        emit BtcPrism.NewTip(717697, TIME_717697, HASH_717697);
        vm.recordLogs();
        prism.submit(717695, bytes.concat(HEADER_717695, HEADER_717696, HEADER_717697));

        assertEq(prism.getLatestBlockHeight(), 717697);
        assertEq(vm.getRecordedLogs().length, 2);
    }

    function test_revert_retarget_wrong_bits() external {
        // period 355 claimed to start a day later: real header 717696 no longer matches.
        BtcPrism prism = new BtcPrism(717694, HASH_717694, TIME_717694, BITS_355, TIME_715680 + 86400, false);
        prism.submit(717695, HEADER_717695);

        vm.expectRevert(abi.encodeWithSelector(WrongDifficultyBits.selector));
        prism.submit(717696, HEADER_717696);
    }

    // --- Zero period time guard --- //

    function test_revert_constructor_zero_period_start_time() external {
        vm.expectRevert(abi.encodeWithSelector(ZeroPeriodTime.selector));
        new BtcPrism(717694, HASH_717694, TIME_717694, BITS_355, 0, false);

        // also when the anchor is the first or the last block of its period
        vm.expectRevert(abi.encodeWithSelector(ZeroPeriodTime.selector));
        new BtcPrism(717696, HASH_717696, TIME_717696, BITS_356, 0, false);
        vm.expectRevert(abi.encodeWithSelector(ZeroPeriodTime.selector));
        new BtcPrism(717695, HASH_717695, TIME_717695, BITS_355, 0, false);
    }

    function test_revert_constructor_zero_period_end_time() external {
        // 717695 is the last block of period 355: its time is the period's end time.
        vm.expectRevert(abi.encodeWithSelector(ZeroPeriodTime.selector));
        new BtcPrism(717695, HASH_717695, 0, BITS_355, TIME_715680, false);
        // the end time is stored as uint32
        vm.expectRevert(abi.encodeWithSelector(ZeroPeriodTime.selector));
        new BtcPrism(717695, HASH_717695, 1 << 32, BITS_355, TIME_715680, false);
    }

    function test_constructor_zero_block_time_off_period_end() external {
        // anywhere but the last block of a period the anchor's own time is not a retarget input.
        BtcPrism prism = new BtcPrism(717694, HASH_717694, 0, BITS_355, TIME_715680, false);
        prism.submit(717695, bytes.concat(HEADER_717695, HEADER_717696));
        assertEq(prism.getLatestBlockHeight(), 717696);
    }

    function test_testnet_accepts_zero_period_times() external {
        // testnet difficulty is unchecked, so the period times are never used.
        BtcPrism prism = new BtcPrism(717694, HASH_717694, 0, BITS_355, 0, true);
        _assertPeriod(prism, 355, BITS_355, 0, 0);
        prism.submit(717695, bytes.concat(HEADER_717695, HEADER_717696, HEADER_717697));
        assertEq(prism.getLatestBlockHeight(), 717697);
        _assertPeriod(prism, 355, BITS_355, 0, TIME_717695);
        _assertPeriod(prism, 356, BITS_356, TIME_717696, 0);

        prism = new BtcPrism(717695, HASH_717695, 0, BITS_355, 0, true);
        _assertPeriod(prism, 355, BITS_355, 0, 0);
        prism.submit(717696, HEADER_717696);
        assertEq(prism.getLatestBlockHeight(), 717696);
    }

    function test_revert_retarget_zero_start_time() external {
        BtcPrismHarness prism = _prism();
        prism.submit(717695, HEADER_717695);
        prism.setPeriod(355, BITS_355, 0, TIME_717695);

        vm.expectRevert(abi.encodeWithSelector(ZeroPeriodTime.selector));
        prism.submit(717696, HEADER_717696);

        prism.setPeriod(355, BITS_355, TIME_715680, TIME_717695);
        prism.submit(717696, HEADER_717696);
        assertEq(prism.getLatestBlockHeight(), 717696);
    }

    function test_revert_retarget_zero_end_time() external {
        BtcPrismHarness prism = _prism();
        prism.submit(717695, HEADER_717695);
        prism.setPeriod(355, BITS_355, TIME_715680, 0);

        vm.expectRevert(abi.encodeWithSelector(ZeroPeriodTime.selector));
        prism.submit(717696, HEADER_717696);

        // in one segment the end time comes from the segment's own header 717695.
        prism.submit(717695, bytes.concat(HEADER_717695, HEADER_717696));
        assertEq(prism.getLatestBlockHeight(), 717696);
        _assertPeriod(prism, 355, BITS_355, TIME_715680, TIME_717695);
    }

    // --- Period bookkeeping --- //

    function test_anchor_mid_period() external {
        // 717694 is offset 2014 of period 355: the end time is not known yet.
        BtcPrism prism = _prism();
        _assertPeriod(prism, 355, BITS_355, TIME_715680, 0);
        _assertPeriod(prism, 356, 0, 0, 0);

        prism.submit(717695, HEADER_717695);
        _assertPeriod(prism, 355, BITS_355, TIME_715680, TIME_717695);
        _assertPeriod(prism, 356, 0, 0, 0);

        prism.submit(717696, HEADER_717696);
        _assertPeriod(prism, 355, BITS_355, TIME_715680, TIME_717695);
        _assertPeriod(prism, 356, BITS_356, TIME_717696, 0);

        prism.submit(717697, HEADER_717697);
        _assertPeriod(prism, 355, BITS_355, TIME_715680, TIME_717695);
        _assertPeriod(prism, 356, BITS_356, TIME_717696, 0);
    }

    function test_anchor_at_period_start() external {
        // offset 0: the anchor's own time is the period start time.
        BtcPrism prism = new BtcPrism(717696, HASH_717696, TIME_717696, BITS_356, TIME_717696, false);
        _assertPeriod(prism, 356, BITS_356, TIME_717696, 0);
        _assertPeriod(prism, 355, 0, 0, 0);

        prism.submit(717697, HEADER_717697);
        assertEq(prism.getLatestBlockHeight(), 717697);
        assertEq(prism.getBlockHash(717697), HASH_717697);
        _assertPeriod(prism, 356, BITS_356, TIME_717696, 0);
    }

    function test_revert_anchor_at_period_start_time_mismatch() external {
        // offset 0: the two times describe the same block.
        vm.expectRevert(abi.encodeWithSelector(PeriodStartTimeMismatch.selector));
        new BtcPrism(717696, HASH_717696, TIME_717696, BITS_356, TIME_717696 + 1, false);
        vm.expectRevert(abi.encodeWithSelector(PeriodStartTimeMismatch.selector));
        new BtcPrism(717696, HASH_717696, TIME_717696, BITS_356, TIME_715680, false);
        // a zero block time cannot match a nonzero start time either
        vm.expectRevert(abi.encodeWithSelector(PeriodStartTimeMismatch.selector));
        new BtcPrism(717696, HASH_717696, 0, BITS_356, TIME_717696, false);
    }

    function test_anchor_off_period_start_times_unrelated() external {
        // anywhere but the first block of a period the two times are unrelated, and testnet never uses them.
        new BtcPrism(717697, HASH_717697, TIME_717697, BITS_356, TIME_717696, false);
        BtcPrism prism = new BtcPrism(717696, HASH_717696, TIME_717696, BITS_356, TIME_715680, true);
        _assertPeriod(prism, 356, BITS_356, TIME_715680, 0);
    }

    function test_anchor_at_period_end() external {
        // offset 2015: the anchor's own time is the period end time, and the very next header is a retarget computed
        // from the constructor's values.
        BtcPrism prism = new BtcPrism(717695, HASH_717695, TIME_717695, BITS_355, TIME_715680, false);
        _assertPeriod(prism, 355, BITS_355, TIME_715680, TIME_717695);

        prism.submit(717696, bytes.concat(HEADER_717696, HEADER_717697));
        assertEq(prism.getLatestBlockHeight(), 717697);
        _assertPeriod(prism, 355, BITS_355, TIME_715680, TIME_717695);
        _assertPeriod(prism, 356, BITS_356, TIME_717696, 0);
    }

    function test_revert_anchor_at_period_end_wrong_time() external {
        BtcPrism prism = new BtcPrism(717695, HASH_717695, TIME_717695 + 86400, BITS_355, TIME_715680, false);

        vm.expectRevert(abi.encodeWithSelector(WrongDifficultyBits.selector));
        prism.submit(717696, HEADER_717696);
    }

    function test_segment_crossing_retarget() external {
        BtcPrism prism = _prism();
        prism.submit(717695, bytes.concat(HEADER_717695, HEADER_717696, HEADER_717697));

        assertEq(prism.getLatestBlockHeight(), 717697);
        assertEq(prism.getLatestBlockTime(), TIME_717697);
        assertEq(prism.getBlockHash(717695), HASH_717695);
        assertEq(prism.getBlockHash(717696), HASH_717696);
        assertEq(prism.getBlockHash(717697), HASH_717697);
        _assertPeriod(prism, 355, BITS_355, TIME_715680, TIME_717695);
        _assertPeriod(prism, 356, BITS_356, TIME_717696, 0);
    }

    function test_reorg_across_period_boundary() external {
        BtcPrismHarness prism = _prism();
        prism.submit(717695, HEADER_717695);
        prism.submit(717696, HEADER_717696);
        assertEq(prism.getLatestBlockHeight(), 717696);

        // No competing mainnet fork exists in the test data, so the replaced branch is the same two blocks with
        // different boundary times on record.
        prism.setPeriod(355, BITS_355, TIME_715680, TIME_717695 + 86400);
        prism.setPeriod(356, BITS_356, TIME_717696 + 600, 0);

        // equal work in the new period does not replace the tip
        vm.expectRevert(abi.encodeWithSelector(InsufficientTotalDifficulty.selector));
        prism.submit(717695, bytes.concat(HEADER_717695, HEADER_717696));

        // replace 717695 and 717696, one block before and one after the retarget
        prism.submit(717695, bytes.concat(HEADER_717695, HEADER_717696, HEADER_717697));
        assertEq(prism.getLatestBlockHeight(), 717697);
        assertEq(prism.getBlockHash(717695), HASH_717695);
        assertEq(prism.getBlockHash(717696), HASH_717696);
        assertEq(prism.getBlockHash(717697), HASH_717697);
        _assertPeriod(prism, 355, BITS_355, TIME_715680, TIME_717695);
        _assertPeriod(prism, 356, BITS_356, TIME_717696, 0);
    }

    // --- Segment start height --- //

    /// @dev Submits and, when the segment is accepted, checks that it started no higher than the block after the old
    /// tip and that the tip is its last header.
    function _trySubmit(
        BtcPrism prism,
        uint256 blockHeight,
        bytes memory headers
    ) internal returns (bool accepted) {
        uint256 oldTip = prism.getLatestBlockHeight();
        try prism.submit(blockHeight, headers) {
            accepted = true;
        } catch { }
        uint256 newTip = prism.getLatestBlockHeight();
        if (!accepted) {
            assertEq(newTip, oldTip);
            return false;
        }
        uint256 numHeaders = headers.length / 80;
        assertLe(blockHeight, oldTip + 1);
        assertEq(newTip, blockHeight + numHeaders - 1);
        // the tip grows by exactly the accepted headers that lie above the old tip (a shorter, heavier chain lowers
        // it instead)
        if (newTip > oldTip) assertEq(newTip - oldTip, numHeaders - (oldTip + 1 - blockHeight));
    }

    function test_revert_submit_above_tip() external {
        // The tip is the sixth block of a period, and the ring buffer slot of tip + 2000 is the tip's own. (Block
        // 717694 stands in for that tip.)
        uint120 tip = 717696 + 5;
        BtcPrism prism = new BtcPrism(tip, HASH_717694, TIME_717694, BITS_355, TIME_715680, false);

        // its real successor is not accepted 2000 blocks higher...
        vm.expectRevert(abi.encodeWithSelector(SegmentAboveTip.selector));
        prism.submit(tip + 2001, HEADER_717695);
        vm.expectRevert(abi.encodeWithSelector(SegmentAboveTip.selector));
        prism.submit(tip + 2, HEADER_717695);
        assertEq(prism.getLatestBlockHeight(), tip);

        // ...only directly on top of the tip.
        prism.submit(tip + 1, HEADER_717695);
        assertEq(prism.getLatestBlockHeight(), tip + 1);
        assertEq(prism.getBlockHash(tip + 1), HASH_717695);
    }

    function test_revert_submit_above_tip_on_stale_slot() external {
        // After 2000 blocks the slot of tip + 1 still holds block tip - 1999. (Block 717694 stands in for that old
        // block.) Its real successor must not be accepted again at tip + 2.
        uint120 tip = 717680; // offset 2000 of period 355
        // The anchor must meet its own target, so plant the stand-in tip hash afterwards.
        BtcPrismHarness prism = new BtcPrismHarness(tip, HASH_717694, TIME_717694, BITS_355, TIME_715680, false);
        prism.setBlockHash(tip, keccak256("tip"));
        prism.setBlockHash(tip + 1, HASH_717694);

        vm.expectRevert(abi.encodeWithSelector(SegmentAboveTip.selector));
        prism.submit(tip + 2, HEADER_717695);
        assertEq(prism.getLatestBlockHeight(), tip);
    }

    function test_submit_start_height_scan() external {
        uint256 accepted = 0;
        // one call per 400 start heights, to keep the memory of each call small
        for (uint256 d = 0; d < 5200; d += 400) {
            accepted += this.scanFromRealAnchor(717694 - 1100 + d, 400);
            accepted += this.scanFromEarlyTip(717696 + 5 - 1100 + d, 400);
        }
        // one header and three headers on the real anchor, one header on the early tip
        assertEq(accepted, 3);
    }

    /// @dev Real anchor: block 717695 and its successors are accepted at their own height only.
    function scanFromRealAnchor(
        uint256 from,
        uint256 count
    ) external returns (uint256 accepted) {
        bytes memory three = bytes.concat(HEADER_717695, HEADER_717696, HEADER_717697);
        BtcPrism prism = _prism();
        for (uint256 h = from; h < from + count; ++h) {
            if (_trySubmit(prism, h, HEADER_717695)) {
                assertEq(h, 717695);
                ++accepted;
                prism = _prism();
            }
            if (_trySubmit(prism, h, three)) {
                assertEq(h, 717695);
                assertEq(prism.getLatestBlockHeight(), 717697);
                ++accepted;
                prism = _prism();
            }
        }
    }

    /// @dev Tip early in a period, where tip + 2001 is in the same period.
    function scanFromEarlyTip(
        uint256 from,
        uint256 count
    ) external returns (uint256 accepted) {
        uint120 tip = 717696 + 5;
        BtcPrism prism = new BtcPrism(tip, HASH_717694, TIME_717694, BITS_355, TIME_715680, false);
        for (uint256 h = from; h < from + count; ++h) {
            if (_trySubmit(prism, h, HEADER_717695)) {
                assertEq(h, tip + 1);
                ++accepted;
                prism = new BtcPrism(tip, HASH_717694, TIME_717694, BITS_355, TIME_715680, false);
            }
        }
    }

    function test_tip_grows_by_headers_above_old_tip() external {
        BtcPrism prism = _prism();
        // append one, then replay it with one more, then replay two with one more
        assertTrue(_trySubmit(prism, 717695, HEADER_717695));
        assertEq(prism.getLatestBlockHeight(), 717695);
        assertTrue(_trySubmit(prism, 717695, bytes.concat(HEADER_717695, HEADER_717696)));
        assertEq(prism.getLatestBlockHeight(), 717696);
        assertTrue(_trySubmit(prism, 717695, bytes.concat(HEADER_717695, HEADER_717696, HEADER_717697)));
        assertEq(prism.getLatestBlockHeight(), 717697);
        // nothing left that is heavier
        assertFalse(_trySubmit(prism, 717697, HEADER_717697));
        assertFalse(_trySubmit(prism, 717696, bytes.concat(HEADER_717696, HEADER_717697)));
        assertFalse(_trySubmit(prism, 717698, HEADER_717697));
    }

    // --- Reorg event --- //

    function _assertNoReorg(
        Vm.Log[] memory logs
    ) internal pure {
        for (uint256 i = 0; i < logs.length; ++i) {
            assertNotEq(logs[i].topics[0], BtcPrism.Reorg.selector);
        }
    }

    function test_append_emits_no_reorg() external {
        BtcPrism prism = _prism();

        vm.recordLogs();
        prism.submit(717695, HEADER_717695);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1); // NewTip
        _assertNoReorg(logs);

        // across the retarget
        prism.submit(717696, bytes.concat(HEADER_717696, HEADER_717697));
        logs = vm.getRecordedLogs();
        assertEq(logs.length, 2); // NewTotalDifficultySinceRetarget, NewTip
        _assertNoReorg(logs);
    }

    function test_replay_emits_no_reorg() external {
        // resubmitting blocks that are already stored replaces nothing
        BtcPrism prism = _prism();
        prism.submit(717695, bytes.concat(HEADER_717695, HEADER_717696));

        vm.recordLogs();
        prism.submit(717695, bytes.concat(HEADER_717695, HEADER_717696, HEADER_717697));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 2);
        _assertNoReorg(logs);
    }

    function test_reorg_counts_replaced_blocks() external {
        // The test data has no competing mainnet blocks, so the branch being replaced is two planted hashes at 717695
        // and 717696.
        BtcPrismHarness prism = _prism();
        prism.submit(717695, bytes.concat(HEADER_717695, HEADER_717696));
        prism.setBlockHash(717696, keccak256("other 717696"));

        // one block replaced, one appended
        vm.expectEmit();
        emit BtcPrism.Reorg(1, keccak256("other 717696"), HASH_717697);
        prism.submit(717696, bytes.concat(HEADER_717696, HEADER_717697));
        assertEq(prism.getBlockHash(717696), HASH_717696);

        prism = _prism();
        prism.submit(717695, bytes.concat(HEADER_717695, HEADER_717696));
        prism.setBlockHash(717695, keccak256("other 717695"));
        prism.setBlockHash(717696, keccak256("other 717696"));

        // two blocks replaced, one appended
        vm.expectEmit();
        emit BtcPrism.Reorg(2, keccak256("other 717696"), HASH_717697);
        prism.submit(717695, bytes.concat(HEADER_717695, HEADER_717696, HEADER_717697));
        assertEq(prism.getBlockHash(717695), HASH_717695);
        assertEq(prism.getBlockHash(717696), HASH_717696);
    }

    function test_reorg_counts_erased_blocks() external {
        // A planted branch of three easy blocks 717696..717698 in period 356, replaced by the single real block
        // 717696, which carries more work.
        BtcPrismHarness prism = new BtcPrismHarness(717698, HASH_717697, TIME_717697, hex"ffff001d", TIME_717696, false);
        prism.setPeriod(355, BITS_355, TIME_715680, TIME_717695);
        prism.setBlockHash(717698, keccak256("other 717698"));
        prism.setBlockHash(717695, HASH_717695);
        prism.setBlockHash(717696, keccak256("other 717696"));
        prism.setBlockHash(717697, keccak256("other 717697"));

        // one block replaced, two erased
        vm.expectEmit();
        emit BtcPrism.Reorg(3, keccak256("other 717698"), HASH_717696);
        prism.submit(717696, HEADER_717696);

        assertEq(prism.getLatestBlockHeight(), 717696);
        assertEq(prism.getBlockHash(717696), HASH_717696);
        assertEq(prism.blockHashes(717697 % 2000), bytes32(0));
        assertEq(prism.blockHashes(717698 % 2000), bytes32(0));
        _assertPeriod(prism, 356, BITS_356, TIME_717696, 0);
    }
}
