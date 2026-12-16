// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Test } from "forge-std/Test.sol";

import { BtcPrism } from "src/integrations/oracles/bitcoin/external/BtcPrism.sol";
import { Endian } from "src/integrations/oracles/bitcoin/external/Endian.sol";
import {
    InsufficientChainLength,
    InsufficientTotalDifficulty,
    TooDeepReorg
} from "src/integrations/oracles/bitcoin/external/interfaces/IBtcPrism.sol";

/**
 * @notice Bitcoin mainnet golden vectors for the light client the Bitcoin oracle trusts.
 *
 * @dev Files in ./headers hold back-to-back raw 80-byte headers; `mainnet-<from>-<to>.bin` holds heights from..to.
 * Regenerate them with fetch_headers.py and make_retarget_vectors.py next to this file. Each replay pins its anchor's
 * block hash; the light client then verifies every later header itself. Stale headers come from
 * https://github.com/bitcoin-data/stale-blocks.
 */
contract BtcPrismMainnetTest is Test {
    uint256 constant PERIOD = 2016;
    /// @dev Less than a period, so a chunk crosses at most one retarget, as submit requires.
    uint256 constant CHUNK = 144;

    bytes32 constant HASH_957600 = 0x00000000000000000000c1294b131fbf6d489c74e52c13e905f003ad9ccb9ba2;

    /// @dev A clock later than every fixture header: submit rejects a header timestamped more than two hours ahead.
    function setUp() external {
        vm.warp(1800000000);
    }

    /**
     * @dev The first and last header of every period up to the retarget at 977760. Proof of work shows each header's
     * nBits are mainnet's, each period's first header links to the last of the period before, and
     * computeNextDifficultyBits must reproduce every one of the 485 retargets. This includes the only clamped one
     * (68544), every compact exponent change, and the powLimit cap of the early periods.
     */
    function test_every_mainnet_retarget() external {
        bytes memory headers = vm.readFileBinary("test/oracle/bitcoin/headers/mainnet-retargets.bin");
        assertEq(sha256(headers), 0x6b26321ebb7a94a18bc0eca1c219ddf347babaac9e0f6870be62a6cfe8e51086, "fixture");
        uint256 retargets = headers.length / 160;
        assertEq(retargets, 485);

        BtcPrism prism = new BtcPrism(2017, bytes32(uint256(1)), 1, hex"ffff001d", 1, true);
        for (uint256 i = 0; i < 2 * retargets + 1; ++i) {
            bytes memory header = _header(headers, i);
            assertLe(uint256(_hash(header)), prism.getTarget(_bits(header)), "proof of work");
            if (i % 2 == 1) assertEq(_bits(header), _bits(_header(headers, i - 1)), "one nBits per period");
            if (i % 2 == 0 && i > 0) {
                bytes memory first = _header(headers, i - 2);
                bytes memory last = _header(headers, i - 1);
                assertEq(_parent(header), _hash(last), "parent");
                assertEq(
                    prism.computeNextDifficultyBits(_bits(first), _time(first), _time(last)), _bits(header), "retarget"
                );
            }
        }
    }

    /// @dev The 10 most recent retargets: 957600 to 977760.
    function test_replay_last_10_retargets() external {
        bytes memory headers = vm.readFileBinary("test/oracle/bitcoin/headers/mainnet-957600-977760.bin");
        BtcPrism prism = _deploy(headers, 957600, HASH_957600);
        _advance(prism, headers, 957600, 977760);
        assertEq(prism.getBlockHash(977760), 0x0000000000000000000141189eb49e8b217f8e8dc9871358c4661d9f13f345cc);
    }

    /// @dev The deepest replay submit accepts starts 2015 blocks below the tip, and getBlockHash serves 2016 below it.
    function test_reorg_depth_and_block_hash_window() external {
        bytes memory headers = vm.readFileBinary("test/oracle/bitcoin/headers/mainnet-957600-977760.bin");
        BtcPrism prism = _deploy(headers, 957600, HASH_957600);
        uint256 tip = 957600 + 2100;
        _advance(prism, headers, 957600, tip);

        vm.expectRevert(TooDeepReorg.selector);
        prism.submit(tip - 2016, _slice(headers, tip - 2016 - 957600, 2018));
        prism.submit(tip - 2015, _slice(headers, tip - 2015 - 957600, 2017));
        tip += 1;
        assertEq(prism.getLatestBlockHeight(), tip);

        assertEq(prism.getBlockHash(tip - 2016), _hash(_header(headers, tip - 2016 - 957600)));
        // The ring buffer still holds the block below, but it is no longer served.
        assertEq(prism.blockHashes((tip - 2017) % 4032), _hash(_header(headers, tip - 2017 - 957600)));
        assertEq(prism.getBlockHash(tip - 2017), bytes32(0));
        vm.expectRevert("Block not yet submitted");
        prism.getBlockHash(tip + 1);
    }

    /**
     * @dev MAX_ALLOWED_REORG is one period, and no more. Fork choice weighs the stored chain only inside the period
     * the segment ends in, so a tip in the period after that one would count as no work. A real stale block at the
     * first height of period 477 is outweighed while the tip is in period 477, and too deep once it is in 478.
     */
    function test_reorg_depth_stops_where_the_tip_is_two_periods_above_the_parent() external {
        bytes memory headers = vm.readFileBinary("test/oracle/bitcoin/headers/mainnet-957600-977760.bin");
        bytes memory stale =
            hex"1000d6278ace279314a28a2fbb9ed7260491672a4417c99d7f80000000000000000000009b527fba6703332cdb7ba0e442dc6c77cc197ecf5378a49812651f3d900140d49c8d776a3d350217d28d6bbf";
        BtcPrism prism = _deploy(headers, 957600, HASH_957600);

        // The last block of period 477: the stale block is 2016 deep.
        _advance(prism, headers, 957600, 963647);
        vm.expectRevert(InsufficientTotalDifficulty.selector);
        prism.submit(961632, stale);

        // The first block of period 478.
        _advance(prism, headers, 957600, 963648);
        vm.expectRevert(TooDeepReorg.selector);
        prism.submit(961632, stale);
        assertEq(prism.getBlockHash(961632), _hash(_header(headers, 961632 - 957600)));
    }

    // --- Reorgs onto the main chain from real stale blocks next to a retarget --- //

    /// @dev A 2-block stale fork starting at the first block of period 477.
    function test_reorg_stale_fork_at_retarget_961632() external {
        _reorg(
            "mainnet-957600-977760.bin",
            957600,
            HASH_957600,
            961632,
            bytes.concat(
                hex"1000d6278ace279314a28a2fbb9ed7260491672a4417c99d7f80000000000000000000009b527fba6703332cdb7ba0e442dc6c77cc197ecf5378a49812651f3d900140d49c8d776a3d350217d28d6bbf",
                hex"10e00b2016bc8dc7e713db0c18627baf43f3dad0db1d816feb6901000000000000000000d3493b0dde87e1ce2e9212a97624cd855fe47f36a82c9793aa26701fe9f39d8f66a4776a3d35021701c486da"
            ),
            InsufficientTotalDifficulty.selector
        );
    }

    /// @dev A stale first block of period 90, timestamped 19 days after the main chain's.
    function test_reorg_stale_period_start_181440() external {
        _reorg(
            "mainnet-179424-183456.bin",
            179424,
            0x0000000000000780e8d7d382e048c522bd4882664addfd5e66c27d6d1377b83f,
            181440,
            hex"01000000b807c2dec8b735f71bba13196f69dc26d2c75ea831862bd7b4040000000000003bf1ef287d5eec3252474139deb0935864ed6194e5d74a3e08b1c42df653d0d35712d84f5f8b0a1a020bbb45",
            InsufficientTotalDifficulty.selector
        );
    }

    /// @dev A stale last block of period 96, timestamped 109 seconds before the main chain's.
    function test_reorg_stale_period_end_195551() external {
        _reorg(
            "mainnet-193536-195552.bin",
            193536,
            0x00000000000001ec364644aa29dd604ad833b08ead382ed09ec12427c1f26086,
            195551,
            hex"010000003abcd992fba5b7459562801d8ceccf32436677ab0857b1e0e10300000000000074116b45ebaedca0ceaf982e004cfef88f61f62b46b769e66d21471a211ac981fd2b38505ea8071a41668ae6",
            InsufficientChainLength.selector
        );
    }

    /// @dev A stale last block of period 141, timestamped 68 seconds before the main chain's.
    function test_reorg_stale_period_end_286271() external {
        _reorg(
            "mainnet-284256-286272.bin",
            284256,
            0x0000000000000001541d6853bfdfc9ec2ce46499c8469b338ade9818715fe1a0,
            286271,
            hex"02000000cbde02fab92e358d181b90ca7097f6e797e4c9d8b7fcba79000000000000000065e968dfedac768408e3cd32e9106d686211c7c82e8652e2f76ff3643c1042cb4b5a01536ea30119a6899266",
            InsufficientChainLength.selector
        );
    }

    // --- Helpers --- //

    /**
     * @dev Replays up to the stale branch's parent and submits the branch, which becomes the tip and writes its period
     * timestamps. The main branch must not displace it with equal work but must with one more block, and the main chain
     * must then pass the next retarget. The stale timestamps would compute other nBits there, so passing it shows the
     * reorg replaced them.
     */
    function _reorg(
        string memory file,
        uint256 anchorHeight,
        bytes32 anchorHash,
        uint256 staleHeight,
        bytes memory stale,
        bytes4 equalWorkError
    ) internal {
        bytes memory headers = vm.readFileBinary(string.concat("test/oracle/bitcoin/headers/", file));
        BtcPrism prism = _deploy(headers, anchorHeight, anchorHash);
        _advance(prism, headers, anchorHeight, staleHeight - 1);

        uint256 n = stale.length / 80;
        bytes32 staleTip = _hash(_header(stale, n - 1));
        prism.submit(staleHeight, stale);
        assertEq(prism.getBlockHash(staleHeight + n - 1), staleTip, "stale tip");

        uint256 nextRetarget = (staleHeight / PERIOD + 1) * PERIOD;
        _assertStaleBitsDiffer(prism, headers, anchorHeight, nextRetarget);

        // The main branch, as an index into headers.
        uint256 main = staleHeight - anchorHeight;
        vm.expectRevert(equalWorkError);
        prism.submit(staleHeight, _slice(headers, main, n));

        vm.expectEmit(address(prism));
        emit BtcPrism.Reorg(n, staleTip, _hash(_header(headers, main + n)));
        prism.submit(staleHeight, _slice(headers, main, n + 1));

        _advance(prism, headers, anchorHeight, nextRetarget);
    }

    /**
     * @dev Guard: the period timestamps the light client holds lead to other nBits at nextRetarget than the main
     * chain's. A period end that is not stored yet is the main chain's.
     */
    function _assertStaleBitsDiffer(
        BtcPrism prism,
        bytes memory headers,
        uint256 anchorHeight,
        uint256 nextRetarget
    ) internal view {
        (bytes4 bits, uint32 start, uint32 end) = prism.periods(nextRetarget / PERIOD - 1);
        if (end == 0) end = _time(_header(headers, nextRetarget - 1 - anchorHeight));
        bytes memory nextFirst = _header(headers, nextRetarget - anchorHeight);
        assertNotEq(prism.computeNextDifficultyBits(bits, start, end), _bits(nextFirst), "stale nBits differ");
    }

    function _deploy(
        bytes memory headers,
        uint256 anchorHeight,
        bytes32 anchorHash
    ) internal returns (BtcPrism) {
        bytes memory anchor = _header(headers, 0);
        assertEq(_hash(anchor), anchorHash, "anchor");
        assertEq(anchorHeight % PERIOD, 0, "anchor starts a period");
        return new BtcPrism(uint120(anchorHeight), anchorHash, _time(anchor), _bits(anchor), _time(anchor), false);
    }

    /// @dev Submits the headers after the current tip up to `to`, a chunk at a time, checking the tip after each.
    function _advance(
        BtcPrism prism,
        bytes memory headers,
        uint256 anchorHeight,
        uint256 to
    ) internal {
        for (uint256 from = prism.getLatestBlockHeight() + 1; from <= to; from += CHUNK) {
            uint256 tip = from + CHUNK - 1 < to ? from + CHUNK - 1 : to;
            prism.submit(from, _slice(headers, from - anchorHeight, tip - from + 1));
            assertEq(prism.getLatestBlockHeight(), tip, "tip height");
            assertEq(prism.getBlockHash(tip), _hash(_header(headers, tip - anchorHeight)), "tip hash");
        }
    }

    function _header(
        bytes memory headers,
        uint256 index
    ) internal pure returns (bytes memory) {
        return _slice(headers, index, 1);
    }

    function _slice(
        bytes memory headers,
        uint256 index,
        uint256 n
    ) internal pure returns (bytes memory out) {
        require((index + n) * 80 <= headers.length, "out of range");
        out = new bytes(n * 80);
        assembly ("memory-safe") {
            mcopy(add(out, 0x20), add(add(headers, 0x20), mul(index, 80)), mul(n, 80))
        }
    }

    function _hash(
        bytes memory header
    ) internal pure returns (bytes32) {
        return bytes32(Endian.reverse256(uint256(sha256(bytes.concat(sha256(header))))));
    }

    /// @dev The parent's block hash.
    function _parent(
        bytes memory header
    ) internal pure returns (bytes32 parent) {
        assembly ("memory-safe") {
            parent := mload(add(header, 36)) // 32 + 4
        }
        parent = bytes32(Endian.reverse256(uint256(parent)));
    }

    function _time(
        bytes memory header
    ) internal pure returns (uint32 t) {
        assembly ("memory-safe") {
            t := shr(224, mload(add(header, 100))) // 32 + 68
        }
        t = Endian.reverse32(t);
    }

    /// @dev nBits in header byte order.
    function _bits(
        bytes memory header
    ) internal pure returns (bytes4 b) {
        assembly ("memory-safe") {
            b := and(mload(add(header, 104)), shl(224, 0xffffffff)) // 32 + 72
        }
    }
}
