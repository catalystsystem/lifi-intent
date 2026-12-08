// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { MockERC20 } from "./MockERC20.sol";

/// @dev Takes 1% of every transfer, whichever function moves the tokens.
contract HooklessFeeOnTransferERC20 is MockERC20 {
    constructor() MockERC20("Fee", "FEE", 18) { }

    function _update(
        address from,
        address to,
        uint256 value
    ) internal override {
        super._update(from, to, value);
        if (from != address(0) && to != address(0)) super._update(to, address(0), value / 100);
    }
}

/// @dev Makes one call in the middle of its next transfer, as a token with transfer hooks lets its holders do. That
/// transfer can be made to move less than it was asked to.
contract HooklessHookERC20 is MockERC20 {
    address internal _hookTarget;
    bytes internal _hookData;
    bool internal _hookBeforeTransfer;
    uint256 internal _hookShortfall;

    bool public hookCalled;
    bool public hookSuccess;
    bytes public hookReturnData;

    constructor() MockERC20("Hook", "HOOK", 18) { }

    function setHook(
        address target,
        bytes calldata data,
        bool beforeTransfer
    ) external {
        _hookTarget = target;
        _hookData = data;
        _hookBeforeTransfer = beforeTransfer;
        hookCalled = false;
    }

    function setHookShortfall(
        uint256 shortfall
    ) external {
        _hookShortfall = shortfall;
    }

    function _update(
        address from,
        address to,
        uint256 value
    ) internal override {
        bool hooked = _hookTarget != address(0) && from != address(0) && to != address(0);
        bool beforeTransfer = _hookBeforeTransfer;
        if (hooked) {
            value -= _hookShortfall;
            delete _hookShortfall;
        }
        if (hooked && beforeTransfer) _hook();
        super._update(from, to, value);
        if (hooked && !beforeTransfer) _hook();
    }

    function _hook() internal {
        address target = _hookTarget;
        delete _hookTarget;
        hookCalled = true;
        (hookSuccess, hookReturnData) = target.call(_hookData);
    }
}

/// @dev Has no code to receive native value: every native payment to it reverts.
contract HooklessNoNativeReceiver { }
