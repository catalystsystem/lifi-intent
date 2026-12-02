// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IInputOracle } from "../../src/interfaces/IInputOracle.sol";

/// @dev Oracle that only attests what it has been told to.
contract HooklessCompactOracle is IInputOracle {
    error NotProven();

    mapping(bytes32 proofSeriesHash => bool) public proven;

    function prove(
        uint256 remoteChainId,
        bytes32 remoteOracle,
        bytes32 application,
        bytes32 dataHash
    ) external {
        proven[keccak256(abi.encodePacked(remoteChainId, remoteOracle, application, dataHash))] = true;
    }

    function isProven(
        uint256 remoteChainId,
        bytes32 remoteOracle,
        bytes32 application,
        bytes32 dataHash
    ) external view returns (bool) {
        return proven[keccak256(abi.encodePacked(remoteChainId, remoteOracle, application, dataHash))];
    }

    function efficientRequireProven(
        bytes calldata proofSeries
    ) external view {
        if (!proven[keccak256(proofSeries)]) revert NotProven();
    }
}
