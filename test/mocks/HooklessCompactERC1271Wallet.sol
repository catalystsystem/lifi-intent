// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { ECDSA } from "openzeppelin/utils/cryptography/ECDSA.sol";

/// @dev Contract account that accepts the signatures of a single key.
contract HooklessCompactERC1271Wallet {
    address public immutable SIGNER;

    constructor(
        address signer
    ) {
        SIGNER = signer;
    }

    function isValidSignature(
        bytes32 hash,
        bytes calldata signature
    ) external view returns (bytes4) {
        (address recovered,,) = ECDSA.tryRecoverCalldata(hash, signature);
        return recovered == SIGNER ? this.isValidSignature.selector : bytes4(0xffffffff);
    }
}
