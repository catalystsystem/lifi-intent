// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IMulticall3 } from "forge-std/interfaces/IMulticall3.sol";

import { MockERC20 } from "./MockERC20.sol";

/**
 * @dev The `aggregate` of Multicall3: makes each call in turn and reverts if any of them fails, so the calls land
 * together or not at all. Unlike Multicall3 it bubbles up the revert data of the failed call, so that tests can tell
 * which call failed and why.
 */
contract HashlockBatcher {
    function aggregate(
        IMulticall3.Call[] calldata calls
    ) external payable returns (uint256 blockNumber, bytes[] memory returnData) {
        blockNumber = block.number;
        returnData = new bytes[](calls.length);
        for (uint256 i; i < calls.length; ++i) {
            (bool success, bytes memory ret) = calls[i].target.call(calls[i].callData);
            if (!success) {
                assembly ("memory-safe") {
                    revert(add(ret, 0x20), mload(ret))
                }
            }
            returnData[i] = ret;
        }
    }
}

/// @dev Reverts every transfer to `rejected`, as a token with a blocklist does.
contract HashlockRejectingERC20 is MockERC20 {
    error Rejected(address to);

    address public rejected;

    constructor() MockERC20("Rejecting", "REJ", 18) { }

    function setRejected(
        address account
    ) external {
        rejected = account;
    }

    function _update(
        address from,
        address to,
        uint256 value
    ) internal override {
        if (to == rejected && to != address(0)) revert Rejected(to);
        super._update(from, to, value);
    }
}
