// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import { BitcoinOracle } from "src/integrations/oracles/bitcoin/BitcoinOracle.sol";
import { CitreaOracle, ICitrea } from "src/integrations/oracles/bitcoin/CitreaOracle.sol";

import { BitcoinOracleBaseTest } from "./BitcoinOracle.base.t.sol";
import "./blocksinfo.t.sol";

/// @notice A light client with the Citrea ABI whose head and hashes the test sets.
contract CitreaMock is ICitrea {
    uint256 public blockNumber;
    mapping(uint256 height => bytes32) public blockHashes;

    function setBlockInfo(
        uint256 height,
        bytes32 blockHash
    ) external {
        blockHashes[height] = blockHash;
    }

    function setTip(
        uint256 height
    ) external {
        blockNumber = height;
    }
}

/// @notice The behaviour of the oracle over Citrea's light client.
contract CitreaOracleTest is BitcoinOracleBaseTest {
    CitreaMock citrea;

    function _deployOracle(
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
        citrea.setBlockInfo(height, blockHash);
    }

    function _keepsEveryHash() internal pure override returns (bool) {
        return true;
    }

    function _name() internal pure override returns (string memory) {
        return "citrea";
    }
}
