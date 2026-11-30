// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { MockERC20 } from "./MockERC20.sol";

/// @dev ERC-20 with the behaviours a payout order can meet: receivers that cannot be paid, an expensive transfer and
/// a transferFrom that calls out before it moves the tokens.
contract HooklessCompactERC20 is MockERC20 {
    error Blocked(address to);

    mapping(address => bool) public blocked;
    /// @dev Gas burnt by transfer on top of the transfer itself.
    uint256 public transferGas;

    address public hookTarget;
    bytes public hookData;
    bool public hookCalled;
    bool public hookSuccess;
    bytes public hookReturnData;

    constructor() MockERC20("Hookless Compact Mock", "HCM", 18) { }

    function setBlocked(
        address to,
        bool isBlocked
    ) external {
        blocked[to] = isBlocked;
    }

    function setTransferGas(
        uint256 gas_
    ) external {
        transferGas = gas_;
    }

    /// @dev The next transferFrom makes this call first.
    function setHook(
        address target,
        bytes calldata data
    ) external {
        hookTarget = target;
        hookData = data;
    }

    function transfer(
        address to,
        uint256 amount
    ) public override returns (bool) {
        if (blocked[to]) revert Blocked(to);
        uint256 burn = transferGas;
        if (burn != 0) {
            uint256 start = gasleft();
            while (start - gasleft() < burn) { }
        }
        return super.transfer(to, amount);
    }

    function transferFrom(
        address from,
        address to,
        uint256 amount
    ) public override returns (bool) {
        address target = hookTarget;
        if (target != address(0)) {
            hookTarget = address(0);
            hookCalled = true;
            (hookSuccess, hookReturnData) = target.call(hookData);
        }
        return super.transferFrom(from, to, amount);
    }
}
