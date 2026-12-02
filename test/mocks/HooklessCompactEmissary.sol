// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IEmissary } from "the-compact/src/interfaces/IEmissary.sol";

/// @dev Emissary that verifies every claim.
contract HooklessCompactEmissary is IEmissary {
    function verifyClaim(
        address,
        bytes32,
        bytes32,
        bytes calldata,
        bytes12
    ) external pure returns (bytes4) {
        return IEmissary.verifyClaim.selector;
    }
}
