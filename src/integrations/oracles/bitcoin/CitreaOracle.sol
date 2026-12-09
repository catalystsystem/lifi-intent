// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { BitcoinOracle } from "./BitcoinOracle.sol";

interface ICitrea {
    function blockNumber() external view returns (uint256);
    function blockHashes(
        uint256
    ) external view returns (bytes32);
}

/**
 * @dev Bitcoin oracle using the Citrea ABI.
 */
contract CitreaOracle is BitcoinOracle {
    constructor(
        address _citrea,
        address collateralToken
    ) payable BitcoinOracle(_citrea, collateralToken) { }

    function _getLatestBlockHeight() internal view override returns (uint256 currentHeight) {
        return currentHeight = ICitrea(LIGHT_CLIENT).blockNumber();
    }

    function _getBlockHash(
        uint256 blockNum
    ) internal view override returns (bytes32 blockHash) {
        return blockHash = ICitrea(LIGHT_CLIENT).blockHashes(blockNum);
    }

    /// @dev Citrea's light client has no depth below which it stops returning hashes.
    function _provableDepth() internal pure override returns (uint256) {
        return type(uint256).max;
    }
}
