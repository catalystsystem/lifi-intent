// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { BitcoinOracle } from "src/integrations/oracles/bitcoin/BitcoinOracle.sol";
import { CitreaOracle, ICitrea } from "src/integrations/oracles/bitcoin/CitreaOracle.sol";

import { BitcoinOracleTestBase } from "./BitcoinOracle.t.sol";

contract CitreaMock is ICitrea {
    uint256 public blockNumber;
    mapping(uint256 => bytes32) public blockHashes;

    function setTip(
        uint256 height
    ) external {
        blockNumber = height;
    }

    function setBlockHash(
        uint256 height,
        bytes32 blockHash
    ) external {
        blockHashes[height] = blockHash;
    }
}

contract CitreaOracleTest is BitcoinOracleTestBase {
    CitreaMock citrea;

    function _deploy(
        address collateralToken
    ) internal override returns (BitcoinOracle) {
        citrea = new CitreaMock();
        return new CitreaOracle(address(citrea), collateralToken);
    }

    function _setTip(
        uint256 height
    ) internal override {
        citrea.setTip(height);
    }

    function _setBlockHash(
        uint256 height,
        bytes32 blockHash
    ) internal override {
        citrea.setBlockHash(height, blockHash);
    }

    function _gasSnapshotName() internal pure override returns (string memory) {
        return "citreaVerify";
    }
}
