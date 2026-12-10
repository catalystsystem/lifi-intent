// SPDX-License-Identifier: LGPL-3.0-only
pragma solidity ^0.8.26;

import { HashlockOracle } from "../src/integrations/oracles/hashlock/HashlockOracle.sol";

import { multichain } from "./multichain.s.sol";

import { console } from "forge-std/console.sol";

/**
 * @notice Deploys the HashlockOracle through the CREATE2 factory. It is skipped on a chain where it already exists, so
 * a run can be repeated.
 * - The oracle has no constructor arguments, no owner and no settings: its address depends only on its salt and its
 *   creation code. It is the same on every chain where the CREATE2 factory (0x4e59..956C) is deployed, for the
 *   same build. A chain where code already sits at that address is skipped.
 * - A swap also needs an input settler on the chain: HooklessInputSettlerEscrow, deployed by script/bitcoin.s.sol
 *   (runSettlers). This script does not deploy or configure it. For a swap with no admin power, use an escrow deployed
 *   with no owner. See src/integrations/oracles/hashlock/README.md.
 *
 * Usage (RPC_URL_<CHAIN> has to be set for every chain):
 *   forge script script/hashlock.s.sol:deployHashlock --sig 'run(string[])' '[base,arbitrum]' --account deployer \
 *     --broadcast
 *   forge script script/hashlock.s.sol:deployHashlock --sig 'oracleAddress()'
 * Without --broadcast the run is simulated and prints the address.
 */
contract deployHashlock is multichain {
    error NotExpectedAddress(string name, address expected, address actual);

    bytes32 constant ORACLE_SALT = bytes32(0);

    function run(
        string[] calldata chains
    ) public iter_chains(chains) broadcast returns (HashlockOracle oracle) {
        return deployOracle();
    }

    // --- Deployments --- //

    function deployOracle() internal returns (HashlockOracle oracle) {
        address expected = oracleAddress();
        if (expected.code.length == 0) {
            oracle = new HashlockOracle{ salt: ORACLE_SALT }();
            if (address(oracle) != expected) revert NotExpectedAddress("oracle", expected, address(oracle));
        }
        oracle = HashlockOracle(expected);
        console.log("HashlockOracle", getChain(), expected);
    }

    // --- Addresses --- //

    /// @notice The address HashlockOracle is deployed to on every chain.
    function oracleAddress() public pure returns (address) {
        return getExpectedCreate2Address(ORACLE_SALT, type(HashlockOracle).creationCode, hex"");
    }
}
