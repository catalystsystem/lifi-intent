// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

import { Endian } from "./Endian.sol";
import "./interfaces/IBtcPrism.sol";

// Vendored from https://github.com/catalystsystem/bitcoinprism-evm: src/BtcPrism.sol at
// 32d4459624486fe453d32facd61d126baf4a4049, formatted with this repository's forge fmt. Change it there first, then
// vendor the new revision.

// BtcPrism lets you prove that a Bitcoin transaction executed, on Ethereum. It
// does this by running an on-chain light client.
//
// Anyone can submit block headers to BtcPrism. The contract verifies
// proof-of-work, keeping only the longest chain it has seen. As long as 50% of
// Bitcoin hash power is honest and at least one person is running the submitter
// script, the BtcPrism contract always reports the current canonical Bitcoin
// chain.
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
     * @notice Whether we're tracking testnet or mainnet Bitcoin.
     */
    bool public immutable isTestnet;

    /**
     * @notice Store the last 2n blocks. Reorgs deeper than n are unsupported.
     * (For comparison, the deepest Bitcoin reorg so far was 53 blocks in Aug
     * 2010, and anything over 5 blocks would be considered catastrophic today.)
     * Storing only the last n blocks saves ~17,000 gas per block.
     */
    // 1000 blocks is: 10000 minutes = 166 hours = 6.9 days.
    uint256 constant MAX_ALLOWED_REORG = 1000;
    uint256 constant NUM_BLOCKS = 2000;
    bytes32[NUM_BLOCKS] public blockHashes;

    struct Period {
        bytes4 bits; // nBits shared by every block of the period, header (little-endian) byte order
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
     *  @param _bits nBits of the anchor block itself, header byte order. On mainnet this is also
     *         its period's. Must be a valid target the anchor hash meets, as Bitcoin Core requires
     *         of every header.
     *  @param _periodStartTime timestamp of the first block of the anchor block's period.
     *         Must be nonzero on mainnet, as must _blockTime when the anchor is the last
     *         block of its period (height % 2016 == 2015). Must equal _blockTime on mainnet
     *         when the anchor is the first block of its period (height % 2016 == 0).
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

        {
            uint256 target = targetFromBits(_bits);
            if (target == 0 || uint256(_blockHash) > target) revert HashAboveTarget();
        }

        uint256 offset = _blockHeight % 2016;
        uint32 periodEndTime = offset == 2015 ? uint32(_blockTime) : 0;
        if (!_isTestnet) {
            // Mainnet computes the next retarget from these timestamps. A wrong one would
            // make every honest retarget header fail, with no way to repair the anchor.
            if (_periodStartTime == 0 || (offset == 2015 && periodEndTime == 0)) revert ZeroPeriodTime();
            // The first block of a period is its own period start.
            if (offset == 0 && _periodStartTime != uint32(_blockTime)) revert PeriodStartTimeMismatch();
        }

        blockHashes[_blockHeight % NUM_BLOCKS] = _blockHash;
        latestBlockHeight = _blockHeight;
        latestBlockTime = _blockTime;
        periods[_blockHeight / 2016] = Period({ bits: _bits, startTime: _periodStartTime, endTime: periodEndTime });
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

            require(blockHeight > 2016); // Is needed for unchecked math.

            uint256 numHeaders = blockHeaders.length / 80;
            if (numHeaders * 80 != blockHeaders.length) revert WrongHeaderLength();
            if (numHeaders == 0) revert NoBlocksSubmitted();
            if (blockHeight <= latestBlockHeight - MAX_ALLOWED_REORG) revert TooDeepReorg();
            // The parent must be a block we store at its own height. Above the tip, the ring
            // buffer slot of height h still holds the hash of block h - NUM_BLOCKS.
            if (blockHeight > latestBlockHeight + 1) revert SegmentAboveTip();

            // sanity check: the new chain must not end in a past difficulty period
            uint256 oldPeriod = latestBlockHeight / 2016;
            uint256 newHeight = blockHeight + numHeaders - 1; // unchecked: numHeaders is at least 1 and 1-1 = 0.
            uint256 newPeriod = newHeight / 2016;
            if (newPeriod < oldPeriod) revert OldDifficultyPeriod();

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
                    oldWork = _workInPeriodUpTo(oldPeriod, latestBlockHeight);
                } else {
                    // the old canonical chain is before the retarget
                    require(oldPeriod == parentPeriod);
                }
            }

            // verify and store each block
            bytes32 oldTip = getBlockHash(latestBlockHeight);
            // number of stored blocks that are replaced by a different block or erased
            uint256 nReorg = 0;
            for (uint256 i = 0; i < numHeaders; ++i) {
                // unchecked: This might overflow if numheaders = type(uint256).max - type(uint256).max/2016. But that
                // is such a massive number that it is not going to overflow.
                uint256 blockNum = blockHeight + i;
                bool changed = _verifyAndStoreHeader(blockNum, blockHeaders[80 * i:80 * (i + 1)]); // unchecked:
                // Overflows if
                // blockHeaders.length == type(uint256).max.
                if (changed && blockNum <= latestBlockHeight) ++nReorg;
            }

            // check that we have a new heaviest chain
            if (newPeriod > parentPeriod) {
                // the submitted chain segment crosses into a new difficulty
                // period. this is happens once every ~2 weeks. check total work
                bytes calldata lastHeader = blockHeaders[80 * (numHeaders - 1):]; // unchecked: won't overflow since
                // numHeaders*80 is bounded by type(uint256).max
                uint32 newDifficultyBits = Endian.reverse32(uint32(bytes4(lastHeader[72:76])));

                uint256 newWork = _workInPeriodUpTo(newPeriod, newHeight);
                if (newWork <= oldWork) revert InsufficientTotalDifficulty();

                // erase any block hashes above newHeight, now invalidated.
                // (in case we just accepted a shorter, heavier chain.)
                for (uint256 i = newHeight + 1; i <= latestBlockHeight; ++i) {
                    blockHashes[i % NUM_BLOCKS] = 0;
                    ++nReorg;
                }

                emit NewTotalDifficultySinceRetarget(newHeight, newWork, newDifficultyBits);
            } else {
                // here we know what newPeriod == oldPeriod == parentPeriod
                // with identical per-block difficulty. just keep the longest chain.
                require(newPeriod == oldPeriod);
                require(newPeriod == parentPeriod);
                if (newHeight <= latestBlockHeight) revert InsufficientChainLength();
            }

            // record the new tip height and timestamp
            latestBlockHeight = uint120(newHeight);
            latestBlockTime = _headerTime(blockHeaders[blockHeaders.length - 80:]); // blockHeaders.length is at least
            // 80.

            // finally, log the new tip
            bytes32 newTip = getBlockHash(newHeight);
            emit NewTip(newHeight, latestBlockTime, newTip);
            if (nReorg > 0) emit Reorg(nReorg, oldTip, newTip);
        }
    }

    function _workInPeriodUpTo(
        uint256 period,
        uint256 height
    ) private view returns (uint256) {
        unchecked {

            uint256 target = targetFromBits(periods[period].bits);
            // unchecked: The maximum target is around 2^224 < 2**256
            // ~target / (target + 1) is type(uint256).max if target == 0
            // but target > 1 => ~target / (target + 1) < type(uint256).max
            // => ~target / (target + 1) + 1 <= type(uint256).max
            // Target >= 1 is checked on the bitcoin level.
            uint256 workPerBlock = ~target / (target + 1) + 1;

            // unchecked: period is not raw from input but parsed as newHeight/2016.
            // as such, we can multiply it by 2016.
            uint256 numBlocks = height - (period * 2016) + 1;
            require(numBlocks >= 1 && numBlocks <= 2016);

            return numBlocks * workPerBlock;
        }
    }

    /**
     * @return changed whether the hash stored in the block's slot changed.
     */
    function _verifyAndStoreHeader(
        uint256 blockHeight,
        bytes calldata blockHeader
    ) private returns (bool changed) {
        unchecked {

            require(blockHeight > 2016);

            // compute the block hash
            require(blockHeader.length == 80);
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
            // Bitcoin Core's CheckProofOfWork. targetFromBits is 0 for nBits Core rejects.
            uint256 target = targetFromBits(bits);
            if (target == 0 || blockHashNum > target) revert HashAboveTarget();

            uint256 period = blockHeight / 2016;
            uint256 offset = blockHeight % 2016;
            if (offset == 0) {
                // Bitcoin testnet has min-difficulty exceptions; its difficulty stays unchecked.
                // https://blog.lopp.net/the-block-storms-of-bitcoins-testnet/
                if (!isTestnet) {
                    Period memory last = periods[period - 1]; // blockHeight > 2016 => period >= 1
                    // computeNextDifficultyBits clamps, so it would turn a missing (zero) timestamp into plausible
                    // bits.
                    if (last.startTime == 0 || last.endTime == 0) revert ZeroPeriodTime();
                    if (bits != computeNextDifficultyBits(last.bits, last.startTime, last.endTime)) {
                        revert WrongDifficultyBits();
                    }
                }
                periods[period] = Period({ bits: bits, startTime: _headerTime(blockHeader), endTime: 0 });
            } else {
                if (!isTestnet && bits != periods[period].bits) revert WrongDifficultyBits();
                if (offset == 2015) periods[period].endTime = _headerTime(blockHeader);
            }
        }
    }

    function _headerTime(
        bytes calldata header
    ) private pure returns (uint32) {
        return Endian.reverse32(uint32(bytes4(header[68:72])));
    }

    /**
     * @notice Bitcoin's CalculateNextWorkRequired: nBits (header byte order) of the period
     *          following one with the given nBits and first/last block timestamps.
     */
    function computeNextDifficultyBits(
        bytes4 currentDifficultyBits,
        uint256 startTime,
        uint256 endTime
    ) public pure returns (bytes4) {
        uint256 timespan = endTime > startTime ? endTime - startTime : 0; // Core uses int64; negative clamps to the
        // minimum
        if (timespan < 302400) timespan = 302400; // 2 weeks / 4
        if (timespan > 4838400) timespan = 4838400; // 2 weeks * 4
        // Core decodes the previous nBits without a range check and multiplies in wrapping 256-bit arithmetic.
        uint256 target;
        unchecked {
            target = _decodeCompact(currentDifficultyBits) * timespan / 1209600;
        }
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

    /**
     * @notice Bitcoin Core's DeriveTarget: decodes nBits (header byte order) as arith_uint256::SetCompact
     *          does and returns 0 for a target Core rejects: negative, zero, overflowing or above powLimit.
     */
    function targetFromBits(
        bytes32 bits
    ) public pure returns (uint256 target) {
        target = _decodeCompact(bits);
        // Negative or above powLimit. A shift that overflowed leaves 0 or a value above powLimit, so it is caught too.
        if (bits[2] & 0x80 != 0 || target > POW_LIMIT) return 0;
    }

    /**
     * @dev arith_uint256::SetCompact's value of nBits (header byte order): the sign bit is dropped and
     *       bits shifted past 256 are lost.
     */
    function _decodeCompact(
        bytes32 bits
    ) private pure returns (uint256) {
        uint256 compact = Endian.reverse32(uint32(bytes4(bits)));
        uint256 size = compact >> 24;
        uint256 word = compact & 0x007fffff;
        return size <= 3 ? word >> (8 * (3 - size)) : word << (8 * (size - 3));
    }
}
