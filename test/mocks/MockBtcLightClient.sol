// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

/**
 * @notice The 2 calls BitcoinOracle makes to BtcPrism, with a head and hashes that a test sets. As BtcPrism, it returns
 * the hash of the head and of the 2016 blocks below it, and 0 for a block further down.
 */
contract MockBtcLightClient {
    uint256 constant KEPT_BLOCKS = 2016;

    uint256 internal _tip;
    mapping(uint256 height => bytes32) internal _hashes;

    function setTip(
        uint256 tip
    ) external {
        _tip = tip;
    }

    function setBlockHash(
        uint256 height,
        bytes32 blockHash
    ) external {
        _hashes[height] = blockHash;
    }

    function getLatestBlockHeight() external view returns (uint256) {
        return _tip;
    }

    function getBlockHash(
        uint256 height
    ) external view returns (bytes32) {
        require(height <= _tip, "Block not yet submitted");
        if (_tip > KEPT_BLOCKS && height < _tip - KEPT_BLOCKS) return 0;
        return _hashes[height];
    }
}
