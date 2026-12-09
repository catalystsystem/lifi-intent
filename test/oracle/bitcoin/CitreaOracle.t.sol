// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import { BitcoinOracle } from "src/integrations/oracles/bitcoin/BitcoinOracle.sol";
import { CitreaOracle, ICitrea } from "src/integrations/oracles/bitcoin/CitreaOracle.sol";
import { Endian } from "src/integrations/oracles/bitcoin/external/Endian.sol";
import { MandateOutput } from "src/libs/MandateOutputEncodingLib.sol";

import { BitcoinOracleBaseTest } from "./BitcoinOracle.base.t.sol";
import "./blocksinfo.t.sol";

/**
 * @notice Citrea's light client as its mainnet deployment behaves: blockNumber is the height the next block is stored
 * at, hashes are stored as Bitcoin computes them, and no hash is dropped.
 */
contract CitreaMock is ICitrea {
    uint256 public blockNumber;
    mapping(uint256 height => bytes32) public blockHashes;

    /// @param blockHash The hash in the form that is displayed, as the tests and BtcPrism hold it.
    function setBlockInfo(
        uint256 height,
        bytes32 blockHash
    ) external {
        blockHashes[height] = bytes32(Endian.reverse256(uint256(blockHash)));
    }

    function setTip(
        uint256 height
    ) external {
        blockNumber = height + 1;
    }
}

contract CitreaOracleHarness is CitreaOracle {
    constructor(
        address _citrea,
        address collateralToken
    ) CitreaOracle(_citrea, collateralToken) { }

    function getLatestBlockHeight() external view returns (uint256) {
        return _getLatestBlockHeight();
    }

    function getBlockHash(
        uint256 blockNum
    ) external view returns (bytes32) {
        return _getBlockHash(blockNum);
    }
}

/// @notice The behaviour of the oracle over Citrea's light client.
contract CitreaOracleTest is BitcoinOracleBaseTest {
    CitreaMock citrea;

    function _deployOracle(
        address collateralToken
    ) internal override returns (BitcoinOracle) {
        citrea = new CitreaMock();
        return new CitreaOracleHarness(address(citrea), collateralToken);
    }

    function _setTip(
        uint256 height
    ) internal override {
        citrea.setTip(height);
    }

    function _setBlockHash(
        uint256 height,
        bytes32 blockHash
    ) internal override {
        citrea.setBlockInfo(height, blockHash);
    }

    function _keepsEveryHash() internal pure override returns (bool) {
        return true;
    }

    function _name() internal pure override returns (string memory) {
        return "citrea";
    }

    /**
     * @notice Values read from Citrea mainnet (chain 4114, light client 0x3100000000000000000000000000000000000001)
     * while Bitcoin's head was block 979400, against the hashes of Bitcoin itself.
     * @dev How far back hashes are kept cannot be shown by a test. It was read on 2026-12-09 at Citrea block 16354641:
     * blockNumber was 979403, blockHashes(925153) was set, 54249 blocks below the head, and blockHashes(925152) was
     * not. That is an observation of the deployed contract, not a guarantee of it.
     */
    function test_adapter_reads_citrea_as_deployed() external {
        vm.mockCall(address(citrea), abi.encodeCall(ICitrea.blockNumber, ()), abi.encode(979401));
        vm.mockCall(address(citrea), abi.encodeCall(ICitrea.blockHashes, (979401)), abi.encode(bytes32(0)));
        vm.mockCall(
            address(citrea),
            abi.encodeCall(ICitrea.blockHashes, (979400)),
            abi.encode(bytes32(0x903cb7c7a7cd326c9c44c687399d1c455106da8e8d0900000000000000000000))
        );
        vm.mockCall(
            address(citrea),
            abi.encodeCall(ICitrea.blockHashes, (979399)),
            abi.encode(bytes32(0xbb4bfb3f67c3d6c806f367296cd227fa051ebe2202a901000000000000000000))
        );

        CitreaOracleHarness adapter = CitreaOracleHarness(address(oracle));
        assertEq(adapter.getLatestBlockHeight(), 979400);
        assertEq(adapter.getBlockHash(979400), 0x00000000000000000000098d8eda0651451c9d3987c6449c6c32cda7c7b73c90);
        assertEq(adapter.getBlockHash(979399), 0x00000000000000000001a90222be1e05fa27d26c2967f306c8d6c3673ffb4bbb);
    }

    /// @notice A payment in the block at blockNumber - 1 has 1 confirmation, not 2.
    function test_confirmations_are_counted_from_the_head() external {
        MandateOutput memory output = _output(_open(), 2);
        _claim(output);

        _mine(CLAIM_HEIGHT + 1, CLAIM_HEIGHT + 1);
        assertEq(citrea.blockNumber(), CLAIM_HEIGHT + 2);
        vm.expectRevert(abi.encodeWithSignature("TooFewConfirmations(uint256,uint256)", 1, 2));
        _verify(output, CLAIM_HEIGHT + 1);

        _setTip(CLAIM_HEIGHT + 2);
        _verify(output, CLAIM_HEIGHT + 1);
    }
}
