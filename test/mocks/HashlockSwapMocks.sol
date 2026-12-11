// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IMulticall3 } from "forge-std/interfaces/IMulticall3.sol";

import { MockERC20 } from "./MockERC20.sol";

/**
 * @dev The `aggregate` and `aggregate3` of Multicall3. `aggregate` makes each call in turn and reverts if any of them
 * fails, so the calls land together or not at all. `aggregate3` reverts only if a call that does not allow failure
 * fails, and returns `(success, returnData)` for each call. Unlike Multicall3 a failure that reverts the batch bubbles
 * up the revert data of the failed call, so that tests can tell which call failed and why.
 */
contract HashlockBatcher {
    /// @dev Called at the start of each batch.
    function _recordSender() internal virtual { }

    function _bubble(
        bytes memory ret
    ) internal pure {
        assembly ("memory-safe") {
            revert(add(ret, 0x20), mload(ret))
        }
    }

    function aggregate(
        IMulticall3.Call[] calldata calls
    ) external payable returns (uint256 blockNumber, bytes[] memory returnData) {
        _recordSender();
        blockNumber = block.number;
        returnData = new bytes[](calls.length);
        for (uint256 i; i < calls.length; ++i) {
            (bool success, bytes memory ret) = calls[i].target.call(calls[i].callData);
            if (!success) _bubble(ret);
            returnData[i] = ret;
        }
    }

    function aggregate3(
        IMulticall3.Call3[] calldata calls
    ) external payable returns (IMulticall3.Result[] memory returnData) {
        _recordSender();
        returnData = new IMulticall3.Result[](calls.length);
        for (uint256 i; i < calls.length; ++i) {
            (bool success, bytes memory ret) = calls[i].target.call(calls[i].callData);
            if (!success && !calls[i].allowFailure) _bubble(ret);
            returnData[i] = IMulticall3.Result({ success: success, returnData: ret });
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

/// @dev A HashlockBatcher that keeps the caller of its last batch, so that tests can check which account sent it. The
/// gas tests use the plain batcher, which writes nothing.
contract HashlockRecordingBatcher is HashlockBatcher {
    address public lastSender;

    function _recordSender() internal override {
        lastSender = msg.sender;
    }
}
