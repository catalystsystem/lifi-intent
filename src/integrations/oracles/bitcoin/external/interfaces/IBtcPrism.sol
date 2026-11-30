// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

error WrongHeaderLength();
error NoBlocksSubmitted();
error BadParent();
error NoParent();
error HashAboveTarget();
error WrongDifficultyBits();
error ZeroPeriodTime(); // retarget from a period whose start or end time is zero
error PeriodStartTimeMismatch(); // anchor is the first block of its period, with another start time
error OldDifficultyPeriod();
error InsufficientTotalDifficulty();
error InsufficientChainLength();
error TooDeepReorg();
error SegmentAboveTip(); // segment starts above the block after the tip

/**
 * @notice Tracks Bitcoin. Provides block hashes.
 */
interface IBtcPrism {
    /**
     * @notice Returns the Bitcoin block hash at a specific height.
     */
    function getBlockHash(
        uint256 number
    ) external view returns (bytes32);

    /**
     * @notice Returns the height of the latest block (tip of the chain).
     */
    function getLatestBlockHeight() external view returns (uint256);

    /**
     * @notice Returns the timestamp of the latest block, as Unix seconds.
     */
    function getLatestBlockTime() external view returns (uint256);

    /**
     * @notice Submits a new Bitcoin chain segment (80-byte headers) s
     */
    function submit(
        uint256 blockHeight,
        bytes calldata blockHeaders
    ) external;
}
