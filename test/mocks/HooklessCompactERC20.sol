// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { MockERC20 } from "./MockERC20.sol";

/// @dev ERC-20 with the behaviours a withdrawal from The Compact can meet: receivers that cannot be paid and an
/// expensive transfer.
contract HooklessCompactERC20 is MockERC20 {
    error Blocked(address to);

    mapping(address => bool) public blocked;
    /// @dev Gas burnt by transfer on top of the transfer itself.
    uint256 public transferGas;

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
}
