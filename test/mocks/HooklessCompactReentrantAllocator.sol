// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IAllocator } from "the-compact/src/interfaces/IAllocator.sol";

/// @dev Allocator that authorises every claim and makes a call of its choice while The Compact is processing it.
contract HooklessCompactReentrantAllocator is IAllocator {
    address public target;
    bytes public data;
    bool public called;
    bool public success;
    bytes public returnData;

    function setCall(
        address target_,
        bytes calldata data_
    ) external {
        target = target_;
        data = data_;
    }

    function attest(
        address,
        address,
        address,
        uint256,
        uint256
    ) external pure returns (bytes4) {
        return IAllocator.attest.selector;
    }

    function authorizeClaim(
        bytes32,
        address,
        address,
        uint256,
        uint256,
        uint256[2][] calldata,
        bytes calldata
    ) external returns (bytes4) {
        if (target != address(0)) {
            called = true;
            (success, returnData) = target.call(data);
        }
        return IAllocator.authorizeClaim.selector;
    }

    function isClaimAuthorized(
        bytes32,
        address,
        address,
        uint256,
        uint256,
        uint256[2][] calldata,
        bytes calldata
    ) external pure returns (bool) {
        return true;
    }
}
