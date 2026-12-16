// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IInputCallback } from "../../src/interfaces/IInputCallback.sol";

interface IBalanceOf {
    function balanceOf(
        address account
    ) external view returns (uint256);
}

/// @dev Destination of a finalisation. Records the callback it is given and what it held of `TOKEN` at that time,
/// native value if `TOKEN` is 0. Can be set to reject the callback.
contract HooklessFinaliseReceiver is IInputCallback {
    error Rejected();

    address public immutable TOKEN;
    bool public reject;

    uint256 public calls;
    address public caller;
    bytes32 public inputsHash;
    bytes public executionData;
    uint256 public balanceAtCall;

    constructor(
        address token
    ) {
        TOKEN = token;
    }

    receive() external payable { }

    function setReject(
        bool reject_
    ) external {
        reject = reject_;
    }

    function orderFinalised(
        uint256[2][] calldata inputs,
        bytes calldata executionData_
    ) external override {
        if (reject) revert Rejected();
        ++calls;
        caller = msg.sender;
        inputsHash = keccak256(abi.encode(inputs));
        executionData = executionData_;
        balanceAtCall = TOKEN == address(0) ? address(this).balance : IBalanceOf(TOKEN).balanceOf(address(this));
    }
}
