// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

import { Endian } from "./Endian.sol";
import "./interfaces/IBtcPrism.sol";

// Vendored from https://github.com/catalystsystem/bitcoinprism-evm: src/BtcPrism.sol at
// 3b713dc54c99b9cfc86b16e1d676c04dac1a77d2, formatted with this repository's forge fmt. Change it there first, then
// vendor the new revision.

// BtcPrism lets you prove that a Bitcoin transaction executed, on Ethereum. It
// does this by running an on-chain light client.
//
// Anyone can submit block headers to BtcPrism. The contract verifies
// proof-of-work, keeping only the heaviest chain it has seen. It checks headers
// only, so the chain it reports is the canonical Bitcoin chain under these
// assumptions:
// - A majority of Bitcoin hash power is honest.
// - At least one person is running the submitter script. Until the canonical
//   branch is submitted, the contract reports the best branch it was given.
// - Consumers wait for the number of confirmations their value at risk needs.
// - No fork is deeper than MAX_ALLOWED_REORG blocks.
contract BtcPrism is IBtcPrism {
    /**
     * @notice Emitted whenever the contract accepts a new heaviest chain.
     */
    event NewTip(uint256 blockHeight, uint256 blockTime, bytes32 blockHash);

    /**
     * @notice Emitted only after a difficulty retarget, when the contract
     *         accepts a new heaviest chain with updated difficulty.
     */
    event NewTotalDifficultySinceRetarget(uint256 blockHeight, uint256 totalDifficulty, uint32 newDifficultyBits);

    /**
     * @notice Emitted when we reorg out a portion of the chain.
     */
    event Reorg(uint256 count, bytes32 oldTip, bytes32 newTip);

    uint120 private latestBlockTime;

    uint120 private latestBlockHeight;

    /**
     * @notice Whether we're tracking testnet or mainnet Bitcoin. Testnet mode enforces no
     *          difficulty rule: any header that meets its own nBits is accepted, and every block
     *          of a period is weighed at the nBits stored for the period. It is for functional
     *          testing and must never secure value.
     */
    bool public immutable isTestnet;

    /**
     * @notice Ring buffer of 2n block hashes. getBlockHash serves the tip and the n
     * blocks below it. Reorgs deeper than n are unsupported.
     * (For comparison, the deepest Bitcoin reorg so far was 53 blocks in Aug
     * 2010, and anything over 5 blocks would be considered catastrophic today.)
     * Storing only the last n blocks saves ~17,000 gas per block.
     */
    // 2016 blocks is one retargeting period: 20160 minutes = 14 days. submit cannot weigh a
    // deeper reorg: a tip two periods above the segment's parent would count as no work.
    //
    // Known limits of the reorg depth:
    // - A segment may cross one retarget and must win when it is submitted, so a fork that
    //   wins only after a second retarget cannot be submitted. Two cases need this:
    //   - A fork at the first block of a period against a tip at its last block. On mainnet
    //     both branches carry the same bits, the full period ties, and the next block would
    //     be a second retarget.
    //   - Branches whose difficulties after a common retarget differ by more than 2.018x.
    //     That takes a timestamp Bitcoin Core rejects, or a majority reorg across a retarget.
    // - Replacing d stored blocks with a branch at the same difficulty takes d + 1 headers in
    //   one transaction. Measured, 2017 headers cost 17.39M gas, so under a 16,777,216
    //   per-transaction gas cap the deepest such replacement is 1944 blocks. Measure it
    //   again for a chain with another cap or gas schedule.
    uint256 constant MAX_ALLOWED_REORG = 2016;
    uint256 constant NUM_BLOCKS = 4032;
    bytes32[NUM_BLOCKS] public blockHashes;

    struct Period {
        // nBits of the period, header (little-endian) byte order. Only on mainnet must every block carry them.
        bytes4 bits;
        uint32 startTime; // timestamp of the period's first block (height % 2016 == 0)
        uint32 endTime; // timestamp of the period's last block (height % 2016 == 2015), 0 until stored
    }
    /**
     * @notice Difficulty bits and boundary timestamps of each retargeting period.
     */
    mapping(uint256 => Period) public periods;

    uint256 constant POW_LIMIT = (1 << 224) - 1;

    /**
     * @notice Tracks Bitcoin starting from a given block. The isTestnet
     *          argument is necessary because the Bitcoin testnet does not
     *          respect the difficulty rules, so we disable block difficulty
     *          checks in order to track it.
     *  @param _bits nBits of the anchor block, header byte order. On mainnet this is also
     *         its period's.
     *  @param _periodStartTime timestamp of the first block of the anchor block's period.
     *         Ignored when the anchor is that block (height % 2016 == 0): its own time is used.
     *         Must otherwise be nonzero on mainnet, as must _blockTime when the anchor is the
     *         last block of its period (height % 2016 == 2015).
     */
    constructor(
        uint120 _blockHeight,
        bytes32 _blockHash,
        uint120 _blockTime,
        bytes4 _bits,
        uint32 _periodStartTime,
        bool _isTestnet
    ) {
        require(_blockHeight > 2016); // Is needed for unchecked math.

        uint256 offset = _blockHeight % 2016;
        // The first block of a period is its own period start.
        uint32 periodStartTime = offset == 0 ? uint32(_blockTime) : _periodStartTime;
        uint32 periodEndTime = offset == 2015 ? uint32(_blockTime) : 0;
        // Mainnet computes the next retarget from these timestamps, and nothing can
        // repair an anchor that lacks one.
        if (!_isTestnet && (periodStartTime == 0 || (offset == 2015 && periodEndTime == 0))) revert ZeroPeriodTime();

        blockHashes[_blockHeight % NUM_BLOCKS] = _blockHash;
        latestBlockHeight = _blockHeight;
        latestBlockTime = _blockTime;
        periods[_blockHeight / 2016] = Period({ bits: _bits, startTime: periodStartTime, endTime: periodEndTime });
        isTestnet = _isTestnet;
    }

    /**
     * @notice Returns the Bitcoin block hash at a specific height.
     * The block number must not be higher than getLatestBlockHeight().
     * Returns 0 if the block is too old, and we no longer store its hash.
     */
    function getBlockHash(
        uint256 blockNum
    ) public view returns (bytes32) {
        require(blockNum <= latestBlockHeight, "Block not yet submitted");
        if (blockNum < latestBlockHeight - MAX_ALLOWED_REORG) return 0;
        return blockHashes[blockNum % NUM_BLOCKS];
    }

    /**
     * @notice Returns the height of the current chain tip.
     */
    function getLatestBlockHeight() public view returns (uint256) {
        return latestBlockHeight;
    }

    /**
     * @notice Returns the timestamp of the current chain tip.
     */
    function getLatestBlockTime() public view returns (uint256) {
        return latestBlockTime;
    }

    /**
     * Submits a new Bitcoin chain segment. Must be heavier (not necessarily
     * longer) than the chain rooted at getBlockHash(getLatestBlockHeight()).
     */
    function submit(
        uint256 blockHeight,
        bytes calldata blockHeaders
    ) public {
        unchecked {
            uint256 numHeaders = blockHeaders.length / 80;
            if (numHeaders * 80 != blockHeaders.length) revert WrongHeaderLength();
            if (numHeaders == 0) revert NoBlocksSubmitted();
            if (blockHeight <= latestBlockHeight - MAX_ALLOWED_REORG) revert TooDeepReorg();
            // The parent must be a block we store at its own height. Above the tip, the ring
            // buffer slot of height h still holds the hash of block h - NUM_BLOCKS.
            if (blockHeight > latestBlockHeight + 1) revert SegmentAboveTip();

            uint256 oldPeriod = latestBlockHeight / 2016;
            uint256 newHeight = blockHeight + numHeaders - 1; // unchecked: numHeaders is at least 1 and 1-1 = 0.
            uint256 newPeriod = newHeight / 2016;

            // if we crossed a retarget, do extra math to compare chain weight
            uint256 parentPeriod = (blockHeight - 1) / 2016; // unchecked: blockHeight is at least 1.
            uint256 oldWork = 0;
            if (newPeriod > parentPeriod) {
                require(newPeriod == parentPeriod + 1); // unchecked: parentPeriod is max uint256/2016 <
                // type(uint256).max
                // the submitted chain segment contains a difficulty retarget.
                if (newPeriod == oldPeriod) {
                    // the old canonical chain is past the retarget
                    // we cannot compare length, we must compare total work
                    oldWork = getWorkInPeriod(oldPeriod, latestBlockHeight);
                }
            }

            // verify and store each block
            bytes32 oldTip = getBlockHash(latestBlockHeight);
            // number of stored blocks that are replaced by a different block or erased
            uint256 nReorg = 0;
            for (uint256 i = 0; i < numHeaders; ++i) {
                // unchecked: This might overflow if numheaders = type(uint256).max - type(uint256).max/2016. But that
                // is such a massive number
                // that it is not going to overflow.
                uint256 blockNum = blockHeight + i;
                // unchecked: Overflows if blockHeaders.length == type(uint256).max.
                bool changed = submitBlock(blockNum, blockHeaders[80 * i:80 * (i + 1)]);
                if (changed && blockNum <= latestBlockHeight) ++nReorg;
            }

            // check that we have a new heaviest chain
            if (newPeriod > parentPeriod) {
                // the submitted chain segment crosses into a new difficulty
                // period. this is happens once every ~2 weeks. check total work
                bytes calldata lastHeader = blockHeaders[80 * (numHeaders - 1):]; // unchecked: won't overflow since
                // numHeaders*80 is bounded by type(uint256).max
                uint32 newDifficultyBits = Endian.reverse32(uint32(bytes4(lastHeader[72:76])));

                uint256 newWork = getWorkInPeriod(newPeriod, newHeight);
                if (newWork <= oldWork) revert InsufficientTotalDifficulty();

                // erase any block hashes above newHeight, now invalidated.
                // (in case we just accepted a shorter, heavier chain.)
                for (uint256 i = newHeight + 1; i <= latestBlockHeight; ++i) {
                    blockHashes[i % NUM_BLOCKS] = 0;
                    ++nReorg;
                }

                emit NewTotalDifficultySinceRetarget(newHeight, newWork, newDifficultyBits);
            } else {
                // the segment stays inside one period, with identical per-block difficulty.
                // just keep the longest chain. (a segment in a period before the tip's ends below the tip.)
                if (newHeight <= latestBlockHeight) revert InsufficientChainLength();
            }

            // record the new tip height and timestamp
            latestBlockHeight = uint120(newHeight);
            uint256 ixT = blockHeaders.length - 12; // blockHeaders.length is at least 80.
            uint32 time = uint32(bytes4(blockHeaders[ixT:ixT + 4])); // max ixT = type(uint256).max - 12 => max ixT +4
            // => type(uint256).max - 12 + 4
            latestBlockTime = Endian.reverse32(time);

            // finally, log the new tip
            bytes32 newTip = getBlockHash(newHeight);
            emit NewTip(newHeight, latestBlockTime, newTip);
            if (nReorg > 0) emit Reorg(nReorg, oldTip, newTip);
        }
    }

    function getWorkInPeriod(
        uint256 period,
        uint256 height
    ) private view returns (uint256) {
        unchecked {
            uint256 target = getTarget(periods[period].bits);
            // unchecked: The maximum target is around 2^224 < 2**256
            // ~target / (target + 1) is type(uint256).max if target == 0
            // but target >= 1 => ~target / (target + 1) < type(uint256).max
            // => ~target / (target + 1) + 1 <= type(uint256).max
            // Target >= 1 is checked on the bitcoin level.
            uint256 workPerBlock = ~target / (target + 1) + 1;

            // unchecked: period is not raw from input but parsed as newHeight/2016.
            // as such, we can multiply it by 2016.
            uint256 numBlocks = height - (period * 2016) + 1;

            return numBlocks * workPerBlock;
        }
    }

    /**
     * @return changed whether the hash stored in the block's slot changed.
     */
    function submitBlock(
        uint256 blockHeight,
        bytes calldata blockHeader
    ) private returns (bool changed) {
        unchecked {
            // compute the block hash
            uint256 blockHashNum = Endian.reverse256(uint256(sha256(bytes.concat(sha256(blockHeader)))));

            // optimistically save the block hash
            // we'll revert if the header turns out to be invalid.
            // this is the most expensive line. 20,000 gas to use a new storage slot
            changed = blockHashes[blockHeight % NUM_BLOCKS] != bytes32(blockHashNum);
            blockHashes[blockHeight % NUM_BLOCKS] = bytes32(blockHashNum);

            // verify previous hash
            bytes32 prevHash = bytes32(Endian.reverse256(uint256(bytes32(blockHeader[4:36]))));
            // Add NUM_BLOCKS so we roll over then subtract one so we go down.
            if (prevHash != blockHashes[(blockHeight + NUM_BLOCKS - 1) % NUM_BLOCKS]) revert BadParent(); // unchecked:
            // blockHeight >= 1
            if (prevHash == bytes32(0)) revert NoParent();

            // verify proof-of-work
            bytes4 bits = bytes4(blockHeader[72:76]);
            // getTarget is 0 for nBits Bitcoin Core rejects. Only a hash of zero would meet it.
            uint256 target = getTarget(bits);
            if (blockHashNum > target) revert HashAboveTarget();

            // Bitcoin Core rejects a block timestamped more than two hours ahead of its clock.
            uint32 time = Endian.reverse32(uint32(bytes4(blockHeader[68:72])));
            if (time > block.timestamp + 2 hours) revert BlockTimeTooNew();

            // support once-every-2016-blocks retargeting
            uint256 period = blockHeight / 2016;
            if (blockHeight % 2016 == 0) {
                // ignore difficulty update rules on testnet.
                // Bitcoin testnet has some clown hacks regarding difficulty, see
                // https://blog.lopp.net/the-block-storms-of-bitcoins-testnet/
                if (!isTestnet) {
                    // the parent is stored, so blockHeight is above the anchor: period >= 1.
                    Period memory last = periods[period - 1];
                    if (bits != computeNextDifficultyBits(last.bits, last.startTime, last.endTime)) {
                        revert WrongDifficultyBits();
                    }
                }
                periods[period] = Period({ bits: bits, startTime: time, endTime: 0 });
            } else {
                // verify difficulty
                if (!isTestnet && bits != periods[period].bits) revert WrongDifficultyBits();
                if (blockHeight % 2016 == 2015) periods[period].endTime = time;
            }
        }
    }

    /**
     * @notice Bitcoin's CalculateNextWorkRequired: nBits (header byte order) of the period
     *          following one with the given nBits and first/last block timestamps. nBits Core
     *          rejects count as a target of zero.
     */
    function computeNextDifficultyBits(
        bytes4 currentDifficultyBits,
        uint256 startTime,
        uint256 endTime
    ) public pure returns (bytes4) {
        // Core uses int64: a negative timespan clamps to the minimum.
        uint256 timespan = endTime > startTime ? endTime - startTime : 0;
        if (timespan < 302400) timespan = 302400; // 2 weeks / 4
        if (timespan > 4838400) timespan = 4838400; // 2 weeks * 4
        // getTarget is at most POW_LIMIT: the product stays below 2**247.
        uint256 target = getTarget(currentDifficultyBits) * timespan / 1209600;
        if (target > POW_LIMIT) target = POW_LIMIT;

        // arith_uint256::GetCompact
        uint256 size = 0;
        for (uint256 t = target; t != 0; t >>= 8) {
            ++size;
        }
        uint256 mantissa = size <= 3 ? target << (8 * (3 - size)) : target >> (8 * (size - 3));
        if (mantissa & 0x00800000 != 0) {
            mantissa >>= 8;
            ++size;
        }
        return bytes4(Endian.reverse32(uint32(mantissa | (size << 24))));
    }

    function getTarget(
        bytes32 bits
    ) public pure returns (uint256) {
        // Bitcoin represents difficulty using a custom floating-point big int
        // representation. the "difficulty bits" consist of an 8-bit exponent
        // and a 24-bit mantissa, which combine to generate a u256 target. the
        // block hash must not exceed the target.
        uint256 exp = uint8(bits[3]);
        uint256 mantissa = uint8(bits[2]);
        mantissa = (mantissa << 8) | uint8(bits[1]);
        mantissa = (mantissa << 8) | uint8(bits[0]);
        // Bitcoin Core's DeriveTarget: 0 for a target Core rejects (negative, zero, overflowing or above powLimit).
        if (mantissa & 0x800000 != 0) return 0;
        uint256 target = exp <= 3 ? mantissa >> (8 * (3 - exp)) : mantissa << (8 * (exp - 3));
        return target > POW_LIMIT ? 0 : target;
    }
}
