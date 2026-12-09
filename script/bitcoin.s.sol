// SPDX-License-Identifier: LGPL-3.0-only
pragma solidity ^0.8.26;

import { HooklessInputSettlerCompact } from "../src/input/hookless/HooklessInputSettlerCompact.sol";
import { HooklessInputSettlerEscrow } from "../src/input/hookless/HooklessInputSettlerEscrow.sol";
import { BitcoinOracle } from "../src/integrations/oracles/bitcoin/BitcoinOracle.sol";
import { BtcPrism } from "../src/integrations/oracles/bitcoin/external/BtcPrism.sol";

import { multichain } from "./multichain.s.sol";

import { console } from "forge-std/console.sol";

/**
 * @notice Deploys the Bitcoin stack: the BtcPrism light client, the BitcoinOracle on top of it and the hookless input
 * settlers. Every contract is deployed through the CREATE2 factory and skipped if it already exists, so a run can be
 * repeated.
 * - BtcPrism has the same address on every chain: it depends only on its salt and on the checkpoint it starts from,
 *   read from script/bitcoin.json (.lightClient.<network>). Changing the checkpoint changes the address.
 * - BitcoinOracle depends on its light client and on the chain's config (.oracle.<chain>), so it has the same address
 *   only on chains with the same config.
 * - The hookless settlers depend only on initialOwner, the owner of the purchase fee. The Compact settler requires The
 *   Compact: deploy it with script/deploy.s.sol first.
 * BtcPrism starts at its checkpoint: until headers are submitted up to the Bitcoin tip, the oracle cannot prove
 * payments in later blocks. A header relayer has to keep it current.
 *
 * Config of a chain in script/bitcoin.json:
 *   "oracle": { "<chain>": {
 *     "chainId": 8453, "bitcoin": "mainnet", "disputedOrderFeeDestination": "0x..", "collateralToken": "0x..",
 * "collateralMultiplier": 1
 *   } }
 *
 * Usage (RPC_URL_<CHAIN> has to be set for every chain):
 *   forge script script/bitcoin.s.sol:deployBitcoin --sig 'run(string[])' '[base]' --account deployer --broadcast
 *   forge script script/bitcoin.s.sol:deployBitcoin --sig 'runSettlers(string[],address)' '[arbitrum]' <OWNER> ...
 * run deploys all 3 for the direct mode, where the input chain holds the light client. runSettlers deploys only the
 * settlers, for input chains that receive Bitcoin attestations through a messaging oracle.
 */
contract deployBitcoin is multichain {
    error NotExpectedAddress(string name, address expected, address actual);
    error MissingConfig(string key);
    error MissingContract(string name, address expected);
    error WrongChain(string chain, uint256 expected, uint256 actual);
    error InvalidConfig(string key);

    string private constant BITCOIN_CONFIG = "/script/bitcoin.json";

    address constant COMPACT = 0x00000000000000171ede64904551eeDF3C6C9788;

    bytes32 constant LIGHT_CLIENT_SALT = bytes32(0);
    bytes32 constant ORACLE_SALT = bytes32(0);
    bytes32 constant ESCROW_SETTLER_SALT = bytes32(0);
    bytes32 constant COMPACT_SETTLER_SALT = bytes32(0);

    function run(
        string[] calldata chains
    )
        public
        returns (
            BtcPrism lightClient,
            BitcoinOracle oracle,
            HooklessInputSettlerEscrow escrowSettler,
            HooklessInputSettlerCompact compactSettler
        )
    {
        return run(chains, getSender());
    }

    function run(
        string[] calldata chains,
        address initialOwner
    )
        public
        iter_chains(chains)
        broadcast
        returns (
            BtcPrism lightClient,
            BitcoinOracle oracle,
            HooklessInputSettlerEscrow escrowSettler,
            HooklessInputSettlerCompact compactSettler
        )
    {
        string memory config = _readConfig();
        string memory oracleKey = string.concat(".oracle.", getChain());
        if (!vm.keyExistsJson(config, oracleKey)) revert MissingConfig(oracleKey);
        uint256 chainId = vm.parseJsonUint(config, string.concat(oracleKey, ".chainId"));
        if (chainId != block.chainid) revert WrongChain(getChain(), chainId, block.chainid);

        string memory network = vm.parseJsonString(config, string.concat(oracleKey, ".bitcoin"));
        lightClient = deployLightClient(config, network);
        oracle = deployOracle(config, oracleKey, address(lightClient));
        (escrowSettler, compactSettler) = deploySettlers(initialOwner);
    }

    function runSettlers(
        string[] calldata chains,
        address initialOwner
    )
        public
        iter_chains(chains)
        broadcast
        returns (HooklessInputSettlerEscrow escrowSettler, HooklessInputSettlerCompact compactSettler)
    {
        return deploySettlers(initialOwner);
    }

    // --- Deployments --- //

    function deployLightClient(
        string memory config,
        string memory network
    ) internal returns (BtcPrism lightClient) {
        bytes memory initArgs = lightClientInitArgs(config, network);
        address expected = getExpectedCreate2Address(LIGHT_CLIENT_SALT, type(BtcPrism).creationCode, initArgs);
        if (expected.code.length == 0) {
            (
                uint120 blockHeight,
                bytes32 blockHash,
                uint120 blockTime,
                bytes4 bits,
                uint32 periodStartTime,
                bool isTestnet
            ) = abi.decode(initArgs, (uint120, bytes32, uint120, bytes4, uint32, bool));
            lightClient = new BtcPrism{ salt: LIGHT_CLIENT_SALT }(
                blockHeight, blockHash, blockTime, bits, periodStartTime, isTestnet
            );
            if (address(lightClient) != expected) {
                revert NotExpectedAddress("lightClient", expected, address(lightClient));
            }
        }
        lightClient = BtcPrism(expected);
        console.log("BtcPrism", network, expected);
    }

    function deployOracle(
        string memory config,
        string memory oracleKey,
        address lightClient
    ) internal returns (BitcoinOracle oracle) {
        address disputedOrderFeeDestination =
            vm.parseJsonAddress(config, string.concat(oracleKey, ".disputedOrderFeeDestination"));
        address collateralToken = vm.parseJsonAddress(config, string.concat(oracleKey, ".collateralToken"));
        uint256 collateralMultiplier = vm.parseJsonUint(config, string.concat(oracleKey, ".collateralMultiplier"));
        // All 3 are immutable in the oracle.
        if (disputedOrderFeeDestination == address(0)) revert InvalidConfig("disputedOrderFeeDestination");
        if (collateralMultiplier == 0 || collateralMultiplier > type(uint64).max) {
            revert InvalidConfig("collateralMultiplier");
        }
        if (collateralToken.code.length == 0) revert MissingContract("collateralToken", collateralToken);

        address expected = getExpectedCreate2Address(
            ORACLE_SALT,
            type(BitcoinOracle).creationCode,
            abi.encode(lightClient, disputedOrderFeeDestination, collateralToken, uint64(collateralMultiplier))
        );
        if (expected.code.length == 0) {
            oracle = new BitcoinOracle{ salt: ORACLE_SALT }(
                lightClient, disputedOrderFeeDestination, collateralToken, uint64(collateralMultiplier)
            );
            if (address(oracle) != expected) revert NotExpectedAddress("oracle", expected, address(oracle));
        }
        oracle = BitcoinOracle(expected);
        console.log("BitcoinOracle", expected);
    }

    function deploySettlers(
        address initialOwner
    ) internal returns (HooklessInputSettlerEscrow escrowSettler, HooklessInputSettlerCompact compactSettler) {
        if (COMPACT.code.length == 0) revert MissingContract("compact", COMPACT);

        address expected = getExpectedCreate2Address(
            ESCROW_SETTLER_SALT, type(HooklessInputSettlerEscrow).creationCode, abi.encode(initialOwner)
        );
        if (expected.code.length == 0) {
            escrowSettler = new HooklessInputSettlerEscrow{ salt: ESCROW_SETTLER_SALT }(initialOwner);
            if (address(escrowSettler) != expected) {
                revert NotExpectedAddress("escrowSettler", expected, address(escrowSettler));
            }
        }
        escrowSettler = HooklessInputSettlerEscrow(expected);
        console.log("HooklessInputSettlerEscrow", expected);

        expected = getExpectedCreate2Address(
            COMPACT_SETTLER_SALT, type(HooklessInputSettlerCompact).creationCode, abi.encode(COMPACT, initialOwner)
        );
        if (expected.code.length == 0) {
            compactSettler = new HooklessInputSettlerCompact{ salt: COMPACT_SETTLER_SALT }(COMPACT, initialOwner);
            if (address(compactSettler) != expected) {
                revert NotExpectedAddress("compactSettler", expected, address(compactSettler));
            }
        }
        compactSettler = HooklessInputSettlerCompact(expected);
        console.log("HooklessInputSettlerCompact", expected);
    }

    // --- Addresses --- //

    /// @notice The address BtcPrism is deployed to on every chain, for the checkpoint of network in the config.
    function lightClientAddress(
        string calldata network
    ) external view returns (address) {
        return getExpectedCreate2Address(
            LIGHT_CLIENT_SALT, type(BtcPrism).creationCode, lightClientInitArgs(_readConfig(), network)
        );
    }

    function lightClientInitArgs(
        string memory config,
        string memory network
    ) internal view returns (bytes memory) {
        string memory key = string.concat(".lightClient.", network);
        if (!vm.keyExistsJson(config, key)) revert MissingConfig(key);
        return abi.encode(
            uint120(vm.parseJsonUint(config, string.concat(key, ".blockHeight"))),
            vm.parseJsonBytes32(config, string.concat(key, ".blockHash")),
            uint120(vm.parseJsonUint(config, string.concat(key, ".blockTime"))),
            bytes4(vm.parseJsonBytes(config, string.concat(key, ".bits"))),
            uint32(vm.parseJsonUint(config, string.concat(key, ".periodStartTime"))),
            vm.parseJsonBool(config, string.concat(key, ".isTestnet"))
        );
    }

    function _readConfig() internal view returns (string memory) {
        return vm.readFile(string.concat(vm.projectRoot(), BITCOIN_CONFIG));
    }
}
