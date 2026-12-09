// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { BitcoinOracle } from "./BitcoinOracle.sol";
import { Endian } from "./external/Endian.sol";

interface ICitrea {
    function blockNumber() external view returns (uint256);
    function blockHashes(
        uint256
    ) external view returns (bytes32);
}

/**
 * @dev Bitcoin oracle using the Citrea ABI.
 *
 * Citrea's light client differs from Prism in 3 ways, read from its mainnet deployment:
 * - blockNumber is the height the next block will be stored at. The head is 1 below it.
 * - blockHashes holds hashes as Bitcoin computes them. Prism and the proofs use the reversed form that is displayed.
 * - Hashes are kept from the first block the light client was given: none was seen dropped, tens of thousands of
 *   blocks below the head. The bond of a claim that is not proven is therefore never returned for age. If Citrea
 *   starts to drop hashes, a claim whose window has been dropped still forfeits its bond.
 * Only Citrea itself writes to the light client: nobody else can provide a header that is missing.
 */
contract CitreaOracle is BitcoinOracle {
    constructor(
        address _citrea,
        address collateralToken
    ) payable BitcoinOracle(_citrea, collateralToken) { }

    function _getLatestBlockHeight() internal view override returns (uint256 currentHeight) {
        return currentHeight = ICitrea(LIGHT_CLIENT).blockNumber() - 1;
    }

    function _getBlockHash(
        uint256 blockNum
    ) internal view override returns (bytes32 blockHash) {
        return blockHash = bytes32(Endian.reverse256(uint256(ICitrea(LIGHT_CLIENT).blockHashes(blockNum))));
    }

    /// @dev No block of a window is ever too old to prove.
    function _provableDepth() internal pure override returns (uint256) {
        return type(uint256).max;
    }
}
