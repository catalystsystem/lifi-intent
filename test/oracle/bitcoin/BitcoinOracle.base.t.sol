// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import { Test } from "forge-std/Test.sol";

import { BitcoinOracle } from "src/integrations/oracles/bitcoin/BitcoinOracle.sol";
import { NoBlock, TooFewConfirmations } from "src/integrations/oracles/bitcoin/external/interfaces/IBtcTxVerifier.sol";
import { BlockHashMismatch, BtcTxProof } from "src/integrations/oracles/bitcoin/external/library/BtcProof.sol";
import { LibAddress } from "src/libs/LibAddress.sol";
import { MandateOutput } from "src/libs/MandateOutputEncodingLib.sol";
import { OutputVerificationLib } from "src/libs/OutputVerificationLib.sol";

import { IERC20 } from "openzeppelin/token/ERC20/IERC20.sol";
import { SafeCast } from "openzeppelin/utils/math/SafeCast.sol";

import { RefEncodingLib } from "test/util/RefEncodingLib.sol";

import { MockERC20 } from "../../mocks/MockERC20.sol";
import "./blocksinfo.t.sol";

/**
 * @notice Behaviour of BitcoinOracle over a light client whose head and hashes the test sets. The payments are the
 * mainnet transactions of blocksinfo.t.sol: the block that holds them is placed at the height a case needs.
 */
abstract contract BitcoinOracleBaseTest is Test {
    event OutputClaimed(bytes32 indexed orderId, bytes32 outputId, bytes32 solver);
    event OutputFilled(
        bytes32 indexed orderId, bytes32 solver, uint32 timestamp, MandateOutput output, uint256 finalAmount
    );
    event OutputVerified(bytes32 verificationContext);
    event OutputNotFilled(bytes32 indexed orderId, MandateOutput output, uint32 fillDeadline);
    /// @dev Of the collateral token.
    event Transfer(address indexed from, address indexed to, uint256 value);

    bytes30 constant BITCOIN_AS_TOKEN = 0x000000000000000000000000BC0000000000000000000000000000000000;

    /// @dev Head of the light client when the output is claimed.
    uint256 constant CLAIM_HEIGHT = 900_000;
    uint8 constant WINDOW = 6;
    uint256 constant WINDOW_END = CLAIM_HEIGHT + WINDOW;
    uint96 constant BOND = uint96(SATS_AMOUNT * 1e10);

    /// @dev Unrelated to the timestamps of the Bitcoin blocks: the oracle reads none.
    uint32 constant CLAIM_TIME = 1_800_000_000;
    uint32 constant FILL_DEADLINE = CLAIM_TIME + 10 minutes;

    MockERC20 token;
    BitcoinOracle oracle;

    address claimant = makeAddr("claimant");
    address user = makeAddr("user");
    address anyone = makeAddr("anyone");
    bytes32 solver = keccak256("solver");
    bytes32 orderId = keccak256("orderId");

    // --- Light client --- //

    function _deployOracle(
        address collateralToken
    ) internal virtual returns (BitcoinOracle);

    function _setTip(
        uint256 height
    ) internal virtual;

    function _setBlockHash(
        uint256 height,
        bytes32 blockHash
    ) internal virtual;

    /// @dev Whether the light client returns the hash of a block however far below its head.
    function _keepsEveryHash() internal pure virtual returns (bool);

    /// @dev Prefix of the gas snapshots.
    function _name() internal pure virtual returns (string memory);

    function setUp() public virtual {
        token = new MockERC20("Mock ERC20", "MOCK", 18);
        oracle = _deployOracle(address(token));

        vm.warp(CLAIM_TIME);
        _setTip(CLAIM_HEIGHT);

        token.mint(claimant, BOND);
        vm.prank(claimant);
        token.approve(address(oracle), type(uint256).max);
    }

    // --- Helpers --- //

    function _id(
        address account
    ) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(account)));
    }

    function _open(
        uint8 window,
        bytes32 bondRecipient,
        uint96 bondAmount
    ) internal pure returns (bytes memory) {
        return abi.encodePacked(bytes1(0xB0), window, bondRecipient, bondAmount);
    }

    function _open() internal view returns (bytes memory) {
        return _open(WINDOW, _id(user), BOND);
    }

    function _exclusive(
        bytes32 exclusiveFor,
        uint32 startTime
    ) internal view returns (bytes memory) {
        return abi.encodePacked(bytes1(0xBE), WINDOW, _id(user), BOND, exclusiveFor, startTime);
    }

    /// @notice An unclosable output has no window and no bond: 0xBF | exclusiveFor (32).
    function _unclosable(
        bytes32 exclusiveFor
    ) internal pure returns (bytes memory) {
        return abi.encodePacked(bytes1(0xBF), exclusiveFor);
    }

    /// @notice An unclosable output for `solver`, the solver the helpers claim for.
    function _unclosable() internal view returns (bytes memory) {
        return _unclosable(solver);
    }

    /// @notice The output paid by TX_ID of block 858615. The test contract is its oracle, so that it can ask the
    /// Bitcoin oracle what it attested as a messaging oracle would.
    function _output(
        bytes memory context,
        uint8 confirmations
    ) internal view returns (MandateOutput memory) {
        return MandateOutput({
            oracle: _id(address(this)),
            settler: _id(address(oracle)),
            chainId: block.chainid,
            token: bytes32(bytes.concat(BITCOIN_AS_TOKEN, bytes1(confirmations), UTXO_TYPE)),
            amount: SATS_AMOUNT,
            recipient: bytes32(PHASH),
            callbackData: hex"",
            context: context
        });
    }

    function _output(
        bytes memory context
    ) internal view returns (MandateOutput memory) {
        return _output(context, 1);
    }

    function _output() internal view returns (MandateOutput memory) {
        return _output(_open(), 1);
    }

    /// @notice The output paid by EMBED_TX_ID of block 858615, which is followed by a data output.
    function _embedOutput(
        bytes memory callbackData
    ) internal view returns (MandateOutput memory) {
        return MandateOutput({
            oracle: _id(address(this)),
            settler: _id(address(oracle)),
            chainId: block.chainid,
            token: bytes32(bytes.concat(BITCOIN_AS_TOKEN, bytes1(0x01), EMBED_UTXO_TYPE)),
            amount: EMBED_SATS_AMOUNT,
            recipient: bytes32(EMBED_PHASH),
            callbackData: callbackData,
            context: _open(WINDOW, bytes32(0), 0)
        });
    }

    function _proof() internal pure returns (BtcTxProof memory) {
        return BtcTxProof({
            blockHeader: BLOCK_HEADER, txId: TX_ID, txIndex: TX_INDEX, txMerkleProof: TX_MERKLE_PROOF, rawTx: RAW_TX
        });
    }

    function _embedProof() internal pure returns (BtcTxProof memory) {
        return BtcTxProof({
            blockHeader: BLOCK_HEADER,
            txId: EMBED_TX_ID,
            txIndex: EMBED_TX_INDEX,
            txMerkleProof: EMBED_TX_MERKLE_PROOF,
            rawTx: EMBED_RAW_TX
        });
    }

    function _claim(
        MandateOutput memory output
    ) internal {
        vm.prank(claimant);
        oracle.claim(solver, orderId, output, FILL_DEADLINE);
    }

    /// @notice Places the block of the payments at `height` and moves the head of the light client to `tip`.
    function _mine(
        uint256 height,
        uint256 tip
    ) internal {
        _setTip(tip);
        _setBlockHash(height, BLOCK_HASH);
    }

    function _verify(
        MandateOutput memory output,
        uint256 height
    ) internal {
        vm.prank(anyone);
        oracle.verify(orderId, output, height, _proof(), TX_OUTPUT_INDEX);
    }

    function _attestNotFilled(
        MandateOutput memory output,
        uint32 fillDeadline
    ) internal {
        vm.prank(anyone);
        oracle.attestNotFilled(orderId, output, fillDeadline);
    }

    function _fillAttested(
        MandateOutput memory output,
        bytes32 solver_,
        uint32 timestamp
    ) internal view returns (bool) {
        return oracle.isProven(
            block.chainid,
            output.oracle,
            _id(address(oracle)),
            keccak256(RefEncodingLib.encodeFillDescriptionMemory(solver_, orderId, timestamp, output))
        );
    }

    function _nonFillAttested(
        MandateOutput memory output,
        uint32 fillDeadline
    ) internal view returns (bool) {
        return oracle.isProven(
            block.chainid,
            output.oracle,
            _id(address(oracle)),
            keccak256(RefEncodingLib.encodeNotFilledDescriptionMemory(orderId, fillDeadline, output))
        );
    }

    function _status(
        MandateOutput memory output
    ) internal view returns (BitcoinOracle.Status status) {
        (,,,, status) = oracle._claimedOrder(orderId, oracle.outputIdentifier(output));
    }

    /// @dev Blocks past the window after which a claim on an output asking for `confirmations` can be closed.
    function _margin(
        uint8 confirmations
    ) internal pure returns (uint256) {
        uint256 margin = uint256(confirmations == 0 ? 1 : confirmations) + 3;
        return margin < 8 ? 8 : margin;
    }

    // --- Contexts --- //

    function test_revert_context_wrong_length() external {
        bytes memory open = _open();
        bytes memory exclusive = _exclusive(solver, CLAIM_TIME + 1);

        bytes[6] memory contexts = [
            abi.encodePacked(open, bytes1(0)),
            abi.encodePacked(bytes1(0xB0), WINDOW, _id(user), bytes11(uint88(BOND))),
            abi.encodePacked(exclusive, bytes1(0)),
            abi.encodePacked(bytes1(0xBE), WINDOW, _id(user), BOND, solver, bytes3(0)),
            // With a window, as an output of another type has one.
            abi.encodePacked(bytes1(0xBF), WINDOW, solver),
            abi.encodePacked(bytes1(0xBF), bytes31(solver))
        ];
        assertEq(contexts[0].length, 47);
        assertEq(contexts[1].length, 45);
        assertEq(contexts[2].length, 83);
        assertEq(contexts[3].length, 81);
        assertEq(contexts[4].length, 34);
        assertEq(contexts[5].length, 32);

        for (uint256 i; i < contexts.length; ++i) {
            MandateOutput memory output = _output(contexts[i]);
            vm.expectRevert(BitcoinOracle.UnsupportedContext.selector);
            _claim(output);
        }
    }

    /// @notice The empty context and the contexts of the output settlers and of earlier versions are not accepted.
    function test_revert_context_of_other_settlers() external {
        bytes[8] memory contexts = [
            bytes(hex""),
            hex"00",
            abi.encodePacked(bytes1(0xB0), uint64(1e10)),
            // The contexts that had a multiplier of 8 bytes where the bond amount is.
            abi.encodePacked(bytes1(0xB0), WINDOW, _id(user), uint64(1e10)),
            abi.encodePacked(bytes1(0xBE), WINDOW, _id(user), uint64(1e10), solver, CLAIM_TIME),
            abi.encodePacked(bytes1(0xe0), solver, CLAIM_TIME),
            abi.encodePacked(bytes1(0xef), solver),
            abi.encodePacked(bytes1(0x01), uint32(1), uint32(2), uint256(3), uint256(4))
        ];
        for (uint256 i; i < contexts.length; ++i) {
            MandateOutput memory output = _output(contexts[i]);
            vm.expectRevert(BitcoinOracle.UnsupportedContext.selector);
            _claim(output);
        }
    }

    function test_revert_context_unknown_type(
        bytes1 outputType,
        bool long
    ) external {
        vm.assume(outputType != 0xB0 && outputType != 0xBE);
        bytes memory context = long
            ? abi.encodePacked(outputType, WINDOW, _id(user), BOND, solver, CLAIM_TIME)
            : abi.encodePacked(outputType, WINDOW, _id(user), BOND);

        MandateOutput memory output = _output(context);
        vm.expectRevert(BitcoinOracle.UnsupportedContext.selector);
        _claim(output);
    }

    function test_revert_context_window_zero() external {
        MandateOutput memory output = _output(_open(0, _id(user), BOND));
        vm.expectRevert(BitcoinOracle.ZeroValue.selector);
        _claim(output);
    }

    function test_revert_context_bond_without_recipient() external {
        MandateOutput memory output = _output(_open(WINDOW, bytes32(0), BOND));
        vm.expectRevert(BitcoinOracle.ZeroValue.selector);
        _claim(output);
    }

    function test_revert_context_bond_recipient_not_an_address() external {
        MandateOutput memory output = _output(_open(WINDOW, bytes32(uint256(1) << 160), 0));
        vm.expectRevert(LibAddress.HasDirtyBits.selector);
        _claim(output);
    }

    function test_revert_context_exclusive_for_nobody() external {
        MandateOutput memory output = _output(_exclusive(bytes32(0), CLAIM_TIME + 1));
        vm.expectRevert(BitcoinOracle.ZeroValue.selector);
        _claim(output);
    }

    function test_revert_context_unclosable_for_nobody() external {
        MandateOutput memory output = _output(_unclosable(bytes32(0)));
        vm.expectRevert(BitcoinOracle.ZeroValue.selector);
        _claim(output);
    }

    /// @notice A non-fill is not attested for an output no claim could be made on.
    function test_revert_attest_not_filled_unsupported_context() external {
        MandateOutput memory output = _output(hex"");
        vm.warp(FILL_DEADLINE + 1);
        vm.expectRevert(BitcoinOracle.UnsupportedContext.selector);
        _attestNotFilled(output, FILL_DEADLINE);
    }

    // --- Claim --- //

    function test_claim() external {
        MandateOutput memory output = _output();
        bytes32 outputId = oracle.outputIdentifier(output);

        vm.expectEmit();
        emit OutputClaimed(orderId, outputId, solver);
        _claim(output);
        vm.snapshotGasLastCall("oracle", string.concat(_name(), "OutputClaim"));

        (bytes32 solver_, address claimant_, uint32 claimTimestamp, uint32 claimHeight, BitcoinOracle.Status status) =
            oracle._claimedOrder(orderId, outputId);
        assertEq(solver_, solver);
        assertEq(claimant_, claimant);
        assertEq(claimTimestamp, CLAIM_TIME);
        assertEq(claimHeight, CLAIM_HEIGHT);
        assertEq(uint8(status), uint8(BitcoinOracle.Status.Claimed));

        assertEq(token.balanceOf(address(oracle)), BOND);
        assertEq(token.balanceOf(claimant), 0);
    }

    function test_claim_without_bond() external {
        MandateOutput memory output = _output(_open(WINDOW, bytes32(0), 0));

        // The token is not called, not even for 0.
        vm.expectCall(address(token), abi.encodeWithSelector(IERC20.transferFrom.selector), 0);
        vm.prank(anyone);
        oracle.claim(solver, orderId, output, FILL_DEADLINE);

        assertEq(uint8(_status(output)), uint8(BitcoinOracle.Status.Claimed));
        assertEq(token.balanceOf(address(oracle)), 0);
    }

    /// @notice The bond is the amount of the context and not a multiple of the amount of the output: all 12 bytes of
    /// it are taken by the claim and sent back by the proof.
    function test_claim_and_verify_bond_is_the_amount_of_the_context(
        uint96 bondAmount
    ) external {
        bondAmount = uint96(bound(bondAmount, uint256(type(uint64).max) + 1, type(uint96).max));
        MandateOutput memory output = _output(_open(WINDOW, _id(user), bondAmount));
        token.mint(claimant, bondAmount);

        _claim(output);
        assertEq(token.balanceOf(address(oracle)), bondAmount);
        assertEq(token.balanceOf(claimant), BOND);

        _mine(WINDOW_END, WINDOW_END);
        _verify(output, WINDOW_END);
        assertEq(token.balanceOf(address(oracle)), 0);
        assertEq(token.balanceOf(claimant), uint256(BOND) + bondAmount);
    }

    function test_claim_at_the_deadline() external {
        vm.warp(FILL_DEADLINE);
        _claim(_output());
    }

    function test_revert_claim_after_the_deadline() external {
        MandateOutput memory output = _output();
        vm.warp(FILL_DEADLINE + 1);
        vm.expectRevert(BitcoinOracle.FillDeadline.selector);
        _claim(output);
    }

    function test_revert_claim_twice(
        bytes32 otherSolver
    ) external {
        vm.assume(otherSolver != bytes32(0));
        MandateOutput memory output = _output();
        _claim(output);

        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.AlreadyClaimed.selector, solver));
        vm.prank(anyone);
        oracle.claim(otherSolver, orderId, output, FILL_DEADLINE);
    }

    function test_revert_claim_a_filled_output() external {
        MandateOutput memory output = _output();
        _claim(output);
        _mine(CLAIM_HEIGHT + 1, CLAIM_HEIGHT + 1);
        _verify(output, CLAIM_HEIGHT + 1);

        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.AlreadyClaimed.selector, solver));
        _claim(output);
    }

    function test_revert_claim_a_closed_output() external {
        MandateOutput memory output = _output();
        _claim(output);
        _setTip(WINDOW_END + 8);
        vm.warp(FILL_DEADLINE + 1);
        _attestNotFilled(output, FILL_DEADLINE);

        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.AlreadyClaimed.selector, solver));
        vm.prank(claimant);
        oracle.claim(solver, orderId, output, type(uint32).max);
    }

    function test_revert_claim_solver_0() external {
        MandateOutput memory output = _output();
        vm.expectRevert(BitcoinOracle.ZeroValue.selector);
        vm.prank(claimant);
        oracle.claim(bytes32(0), orderId, output, FILL_DEADLINE);
    }

    function test_revert_claim_order_id_0() external {
        MandateOutput memory output = _output();
        vm.expectRevert(BitcoinOracle.ZeroValue.selector);
        vm.prank(claimant);
        oracle.claim(solver, bytes32(0), output, FILL_DEADLINE);
    }

    function test_revert_claim_wrong_chain(
        uint256 chainId
    ) external {
        vm.assume(chainId != block.chainid);
        MandateOutput memory output = _output();
        output.chainId = chainId;
        vm.expectRevert(abi.encodeWithSelector(OutputVerificationLib.WrongChain.selector, chainId, block.chainid));
        _claim(output);
    }

    function test_revert_claim_wrong_settler(
        bytes32 settler
    ) external {
        vm.assume(settler != _id(address(oracle)));
        MandateOutput memory output = _output();
        output.settler = settler;
        vm.expectRevert(
            abi.encodeWithSelector(OutputVerificationLib.WrongOutputSettler.selector, _id(address(oracle)), settler)
        );
        _claim(output);
    }

    function test_revert_claim_height_above_uint32() external {
        MandateOutput memory output = _output();
        uint256 height = uint256(type(uint32).max) + 1;
        _setTip(height);
        vm.expectRevert(abi.encodeWithSelector(SafeCast.SafeCastOverflowedUintDowncast.selector, 32, height));
        _claim(output);
    }

    // --- Claim of exclusive outputs --- //

    function test_revert_claim_exclusive_for_another_solver_before_start(
        bytes32 otherSolver
    ) external {
        bytes32 exclusiveFor = keccak256("exclusiveFor");
        vm.assume(otherSolver != bytes32(0) && otherSolver != exclusiveFor);
        MandateOutput memory output = _output(_exclusive(exclusiveFor, CLAIM_TIME + 1));

        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.ExclusiveTo.selector, exclusiveFor));
        vm.prank(claimant);
        oracle.claim(otherSolver, orderId, output, FILL_DEADLINE);
    }

    /// @notice An exclusive output claimed before its start time is proven as an open one: the fill is attested for
    /// exclusiveFor and the bond is sent to whoever claimed.
    function test_exclusive_claim_verify() external {
        bytes32 exclusiveFor = keccak256("exclusiveFor");
        MandateOutput memory output = _output(_exclusive(exclusiveFor, type(uint32).max));

        vm.prank(claimant);
        oracle.claim(exclusiveFor, orderId, output, FILL_DEADLINE);
        assertEq(token.balanceOf(address(oracle)), BOND);

        vm.warp(FILL_DEADLINE + 1 hours);
        _mine(WINDOW_END, WINDOW_END);
        _verify(output, WINDOW_END);

        assertTrue(_fillAttested(output, exclusiveFor, CLAIM_TIME));
        assertFalse(_fillAttested(output, solver, CLAIM_TIME));
        assertEq(token.balanceOf(claimant), BOND);
        assertEq(token.balanceOf(user), 0);

        vm.expectRevert(BitcoinOracle.AlreadyFilled.selector);
        _attestNotFilled(output, FILL_DEADLINE);
    }

    /// @notice Anyone can claim for exclusiveFor: the solver named may not be able to call this chain.
    function test_claim_exclusive_for_its_solver_from_any_caller() external {
        bytes32 exclusiveFor = keccak256("exclusiveFor");
        MandateOutput memory output = _output(_exclusive(exclusiveFor, CLAIM_TIME + 1));

        vm.prank(claimant);
        oracle.claim(exclusiveFor, orderId, output, FILL_DEADLINE);

        (bytes32 solver_, address claimant_,,,) = oracle._claimedOrder(orderId, oracle.outputIdentifier(output));
        assertEq(solver_, exclusiveFor);
        assertEq(claimant_, claimant);
    }

    function test_claim_exclusive_from_start(
        bytes32 otherSolver
    ) external {
        vm.assume(otherSolver != bytes32(0));
        MandateOutput memory output = _output(_exclusive(keccak256("exclusiveFor"), CLAIM_TIME));

        vm.prank(claimant);
        oracle.claim(otherSolver, orderId, output, FILL_DEADLINE);

        (bytes32 solver_,,,,) = oracle._claimedOrder(orderId, oracle.outputIdentifier(output));
        assertEq(solver_, otherSolver);
    }

    /// @notice A start time of 0xffffffff is a start time as any other: the output is exclusive until that second and
    /// open from it.
    function test_claim_exclusive_with_the_largest_start_time() external {
        bytes32 exclusiveFor = keccak256("exclusiveFor");
        MandateOutput memory output = _output(_exclusive(exclusiveFor, type(uint32).max));

        vm.warp(uint256(type(uint32).max) - 1);
        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.ExclusiveTo.selector, exclusiveFor));
        vm.prank(claimant);
        oracle.claim(solver, orderId, output, type(uint32).max);

        vm.warp(type(uint32).max);
        vm.prank(claimant);
        oracle.claim(solver, orderId, output, type(uint32).max);

        (bytes32 solver_,,,,) = oracle._claimedOrder(orderId, oracle.outputIdentifier(output));
        assertEq(solver_, solver);
    }

    // --- Proof --- //

    function test_verify() external {
        MandateOutput memory output = _output();
        _claim(output);

        // The payment is mined and proven later than the claim, and after the deadline.
        _mine(CLAIM_HEIGHT + 1, CLAIM_HEIGHT + 1);
        vm.warp(FILL_DEADLINE + 1 days);

        vm.expectEmit();
        emit OutputFilled(orderId, solver, CLAIM_TIME, output, output.amount);
        vm.expectEmit();
        emit OutputVerified(TX_ID);
        // The bond is sent last, by the proof itself.
        vm.expectEmit(address(token));
        emit Transfer(address(oracle), claimant, BOND);
        _verify(output, CLAIM_HEIGHT + 1);
        vm.snapshotGasLastCall("oracle", string.concat(_name(), "Verify"));

        // The fill is attested with the time of the claim, for the solver of the claim.
        assertTrue(_fillAttested(output, solver, CLAIM_TIME));
        assertFalse(_fillAttested(output, solver, uint32(block.timestamp)));
        assertFalse(_fillAttested(output, solver, uint32(BLOCK_TIME)));
        assertEq(uint8(_status(output)), uint8(BitcoinOracle.Status.Filled));

        // As a messaging oracle reads it.
        bytes[] memory payloads = new bytes[](1);
        payloads[0] = RefEncodingLib.encodeFillDescriptionMemory(solver, orderId, CLAIM_TIME, output);
        assertTrue(oracle.hasAttested(payloads));
        vm.prank(anyone);
        assertFalse(oracle.hasAttested(payloads));

        // The bond is sent to whoever claimed.
        assertEq(token.balanceOf(claimant), BOND);
        assertEq(token.balanceOf(address(oracle)), 0);
    }

    function test_verify_in_the_last_block_of_the_window() external {
        MandateOutput memory output = _output();
        _claim(output);
        _mine(WINDOW_END, WINDOW_END);
        _verify(output, WINDOW_END);
        assertTrue(_fillAttested(output, solver, CLAIM_TIME));
    }

    function test_revert_verify_at_the_height_of_the_claim() external {
        MandateOutput memory output = _output();
        _claim(output);
        _mine(CLAIM_HEIGHT, CLAIM_HEIGHT + 1);

        vm.expectRevert(
            abi.encodeWithSelector(BitcoinOracle.OutsideWindow.selector, CLAIM_HEIGHT, WINDOW, CLAIM_HEIGHT)
        );
        _verify(output, CLAIM_HEIGHT);
    }

    function test_revert_verify_below_the_height_of_the_claim(
        uint256 height
    ) external {
        height = bound(height, 0, CLAIM_HEIGHT - 1);
        MandateOutput memory output = _output();
        _claim(output);
        _mine(height, CLAIM_HEIGHT + 1);

        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.OutsideWindow.selector, CLAIM_HEIGHT, WINDOW, height));
        _verify(output, height);
    }

    function test_revert_verify_after_the_window(
        uint256 height
    ) external {
        height = bound(height, WINDOW_END + 1, WINDOW_END + 1000);
        MandateOutput memory output = _output();
        _claim(output);
        _mine(height, height);

        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.OutsideWindow.selector, CLAIM_HEIGHT, WINDOW, height));
        _verify(output, height);
    }

    function test_revert_verify_not_claimed() external {
        MandateOutput memory output = _output();
        _mine(CLAIM_HEIGHT + 1, CLAIM_HEIGHT + 1);
        vm.expectRevert(BitcoinOracle.NotClaimed.selector);
        _verify(output, CLAIM_HEIGHT + 1);
    }

    function test_revert_verify_twice() external {
        MandateOutput memory output = _output();
        _claim(output);
        _mine(CLAIM_HEIGHT + 1, CLAIM_HEIGHT + 1);
        _verify(output, CLAIM_HEIGHT + 1);

        vm.expectRevert(BitcoinOracle.AlreadyFilled.selector);
        _verify(output, CLAIM_HEIGHT + 1);
        assertEq(token.balanceOf(claimant), BOND);
    }

    function test_revert_verify_not_enough_confirmations() external {
        MandateOutput memory output = _output(_open(), 3);
        _claim(output);

        _mine(CLAIM_HEIGHT + 1, CLAIM_HEIGHT + 2);
        vm.expectRevert(abi.encodeWithSelector(TooFewConfirmations.selector, 2, 3));
        _verify(output, CLAIM_HEIGHT + 1);

        _setTip(CLAIM_HEIGHT + 3);
        _verify(output, CLAIM_HEIGHT + 1);
    }

    function test_revert_verify_no_block() external {
        MandateOutput memory output = _output();
        _claim(output);
        vm.expectRevert(abi.encodeWithSelector(NoBlock.selector, CLAIM_HEIGHT, CLAIM_HEIGHT + 1));
        _verify(output, CLAIM_HEIGHT + 1);
    }

    function test_revert_verify_bad_amount() external {
        MandateOutput memory output = _output();
        output.amount = SATS_AMOUNT - 1;
        _claim(output);
        _mine(CLAIM_HEIGHT + 1, CLAIM_HEIGHT + 1);
        vm.expectRevert(BitcoinOracle.BadAmount.selector);
        _verify(output, CLAIM_HEIGHT + 1);
    }

    function test_revert_verify_wrong_recipient() external {
        MandateOutput memory output = _output();
        output.recipient = bytes32(NEXT_PHASH);
        _claim(output);
        _mine(CLAIM_HEIGHT + 1, CLAIM_HEIGHT + 1);
        vm.expectPartialRevert(bytes4(keccak256("ScriptMismatch(bytes,bytes)")));
        _verify(output, CLAIM_HEIGHT + 1);
    }

    function test_revert_verify_bad_token() external {
        MandateOutput memory output = _output();
        output.token = bytes32(bytes.concat(bytes30(uint240(1)), bytes1(0x01), UTXO_TYPE));
        _claim(output);
        _mine(CLAIM_HEIGHT + 1, CLAIM_HEIGHT + 1);
        vm.expectRevert(BitcoinOracle.BadTokenFormat.selector);
        _verify(output, CLAIM_HEIGHT + 1);
    }

    function test_revert_verify_another_block_at_the_height() external {
        MandateOutput memory output = _output();
        _claim(output);
        bytes32 otherHash = keccak256("otherBlock");
        _setTip(CLAIM_HEIGHT + 1);
        _setBlockHash(CLAIM_HEIGHT + 1, otherHash);

        vm.expectRevert(abi.encodeWithSelector(BlockHashMismatch.selector, BLOCK_HASH, otherHash));
        _verify(output, CLAIM_HEIGHT + 1);
    }

    /// @notice Once the light client no longer returns the hash of the payment's block, the payment cannot be proven.
    function test_revert_verify_block_too_far_below_the_head() external {
        if (_keepsEveryHash()) return;
        MandateOutput memory output = _output();
        _claim(output);

        _mine(WINDOW_END, WINDOW_END + 2016);
        uint256 snapshot = vm.snapshotState();
        _verify(output, WINDOW_END);
        vm.revertToState(snapshot);

        _setTip(WINDOW_END + 2017);
        vm.expectRevert(abi.encodeWithSelector(BlockHashMismatch.selector, BLOCK_HASH, bytes32(0)));
        _verify(output, WINDOW_END);
    }

    function test_verify_with_data_output() external {
        MandateOutput memory output = _embedOutput(EMBEDDED_DATA_RETURN);
        _claim(output);
        _mine(CLAIM_HEIGHT + 1, CLAIM_HEIGHT + 1);

        vm.prank(anyone);
        oracle.verify(orderId, output, CLAIM_HEIGHT + 1, _embedProof(), EMBED_TX_OUTPUT_INDEX);
        vm.snapshotGasLastCall("oracle", string.concat(_name(), "VerifyWithEmbed"));

        assertTrue(_fillAttested(output, solver, CLAIM_TIME));
        // There was no bond: nothing was taken from whoever claimed and nothing is held.
        assertEq(token.balanceOf(claimant), BOND);
        assertEq(token.balanceOf(address(oracle)), 0);
    }

    /// @notice An output that asks for no data output is filled by a payment that has one.
    function test_verify_payment_with_data_output_for_an_output_without() external {
        MandateOutput memory output = _embedOutput(hex"");
        _claim(output);
        _mine(CLAIM_HEIGHT + 1, CLAIM_HEIGHT + 1);

        vm.prank(anyone);
        oracle.verify(orderId, output, CLAIM_HEIGHT + 1, _embedProof(), EMBED_TX_OUTPUT_INDEX);
        assertTrue(_fillAttested(output, solver, CLAIM_TIME));
    }

    function test_revert_verify_wrong_data_output() external {
        MandateOutput memory output = _embedOutput(abi.encodePacked(keccak256("otherData")));
        _claim(output);
        _mine(CLAIM_HEIGHT + 1, CLAIM_HEIGHT + 1);

        vm.expectPartialRevert(bytes4(keccak256("ScriptMismatch(bytes,bytes)")));
        vm.prank(anyone);
        oracle.verify(orderId, output, CLAIM_HEIGHT + 1, _embedProof(), EMBED_TX_OUTPUT_INDEX);
    }

    /// @notice The data output is as asked for and the payment is to another script.
    function test_revert_verify_wrong_script_with_data_output() external {
        MandateOutput memory output = _embedOutput(EMBEDDED_DATA_RETURN);
        output.recipient = keccak256("otherRecipient");
        _claim(output);
        _mine(CLAIM_HEIGHT + 1, CLAIM_HEIGHT + 1);

        vm.expectPartialRevert(bytes4(keccak256("ScriptMismatch(bytes,bytes)")));
        vm.prank(anyone);
        oracle.verify(orderId, output, CLAIM_HEIGHT + 1, _embedProof(), EMBED_TX_OUTPUT_INDEX);
    }

    /// @notice The payment that fills an output without a data output does not fill one that asks for it.
    function test_revert_verify_missing_data_output() external {
        MandateOutput memory output = _output(_open(WINDOW, bytes32(0), 0));
        output.callbackData = EMBEDDED_DATA_RETURN;
        _claim(output);
        _mine(CLAIM_HEIGHT + 1, CLAIM_HEIGHT + 1);

        // The payment is the last output of its transaction: there is no output after it to read.
        vm.expectRevert(abi.encodeWithSignature("Panic(uint256)", 0x32));
        _verify(output, CLAIM_HEIGHT + 1);
    }

    // --- Unclosable outputs --- //

    /// @notice An unclosable output is claimed for the solver it names, by any caller, and takes no bond.
    function test_claim_unclosable(
        address caller
    ) external {
        vm.assume(caller != address(oracle));
        MandateOutput memory output = _output(_unclosable());
        assertEq(output.context.length, 33);
        uint256 callerBalance = token.balanceOf(caller);

        // The token is not called: any call to it reverts during the claim.
        bytes32 outputId = oracle.outputIdentifier(output);
        vm.mockCallRevert(address(token), bytes(""), "token called");
        vm.expectEmit();
        emit OutputClaimed(orderId, outputId, solver);
        vm.prank(caller);
        oracle.claim(solver, orderId, output, FILL_DEADLINE);
        vm.clearMockedCalls();

        assertEq(uint8(_status(output)), uint8(BitcoinOracle.Status.Claimed));
        assertEq(token.balanceOf(caller), callerBalance);
        assertEq(token.balanceOf(address(oracle)), 0);
    }

    /// @notice No other solver can be named, at any time.
    function test_revert_claim_unclosable_for_another_solver(
        bytes32 other,
        uint32 time
    ) external {
        vm.assume(other != solver && other != bytes32(0));
        time = uint32(bound(time, CLAIM_TIME, type(uint32).max));
        MandateOutput memory output = _output(_unclosable());

        vm.warp(time);
        vm.expectRevert(abi.encodeWithSelector(BitcoinOracle.ExclusiveTo.selector, solver));
        vm.prank(claimant);
        oracle.claim(other, orderId, output, type(uint32).max);
    }

    /// @notice A payment is proven for the named solver with the time of the claim, also long after the height at
    /// which the claim of an output with a window of WINDOW blocks could have been closed. Nothing is sent.
    function test_verify_unclosable_long_after_the_claim() external {
        MandateOutput memory output = _output(_unclosable());
        _claim(output);
        _mine(WINDOW_END, WINDOW_END + 500);
        vm.warp(FILL_DEADLINE + 3 days);

        // The token is not called: any call to it reverts during the proof.
        vm.mockCallRevert(address(token), bytes(""), "token called");
        _verify(output, WINDOW_END);
        vm.clearMockedCalls();

        assertEq(uint8(_status(output)), uint8(BitcoinOracle.Status.Filled));
        assertTrue(_fillAttested(output, solver, CLAIM_TIME));
        // Nothing was taken at the claim and nothing is held.
        assertEq(token.balanceOf(claimant), BOND);
        assertEq(token.balanceOf(address(oracle)), 0);
    }

    /// @notice An unclosable output has no window and the height of its claim is not read: a payment in any block is
    /// proven, with the time of the claim. A block below the height of the claim, the block at it, the block after
    /// it and blocks far above it.
    function test_verify_unclosable_payment_in_any_block() external {
        MandateOutput memory output = _output(_unclosable());
        uint256[6] memory heights = [
            CLAIM_HEIGHT - 1000, CLAIM_HEIGHT - 1, CLAIM_HEIGHT, CLAIM_HEIGHT + 1, CLAIM_HEIGHT + 256, WINDOW_END + 1000
        ];

        for (uint256 i; i < heights.length; ++i) {
            uint256 snapshot = vm.snapshotState();
            // The light client is at the height of the claim, or at the block of the payment if that is above it.
            _claim(output);
            _mine(heights[i], heights[i] > CLAIM_HEIGHT ? heights[i] : CLAIM_HEIGHT);
            _verify(output, heights[i]);

            assertEq(uint8(_status(output)), uint8(BitcoinOracle.Status.Filled));
            assertTrue(_fillAttested(output, solver, CLAIM_TIME));
            vm.revertToState(snapshot);
        }
    }

    /// @notice The claim of an unclosable output can be made after its payment has its confirmations, right before
    /// the proof. The fill has the time of that claim.
    function test_verify_unclosable_claimed_after_the_payment() external {
        MandateOutput memory output = _output(_unclosable(), 3);
        // The payment is 10 blocks below the head of the light client when the output is claimed.
        _mine(CLAIM_HEIGHT - 10, CLAIM_HEIGHT);

        vm.expectRevert(BitcoinOracle.NotClaimed.selector);
        _verify(output, CLAIM_HEIGHT - 10);

        vm.warp(FILL_DEADLINE);
        _claim(output);
        _verify(output, CLAIM_HEIGHT - 10);

        assertEq(uint8(_status(output)), uint8(BitcoinOracle.Status.Filled));
        assertTrue(_fillAttested(output, solver, FILL_DEADLINE));
        assertFalse(_fillAttested(output, solver, CLAIM_TIME));
    }

    /// @notice The outputs that have a window keep it: the same payments are not proven for an output that is
    /// exclusive for good and closable.
    function test_revert_verify_exclusive_outside_the_window_where_unclosable_is_proven() external {
        MandateOutput memory output = _output(_exclusive(solver, type(uint32).max));
        _claim(output);

        uint256[3] memory heights = [CLAIM_HEIGHT - 1, CLAIM_HEIGHT, WINDOW_END + 1];
        for (uint256 i; i < heights.length; ++i) {
            _mine(heights[i], WINDOW_END + 1);
            vm.expectRevert(
                abi.encodeWithSelector(BitcoinOracle.OutsideWindow.selector, CLAIM_HEIGHT, WINDOW, heights[i])
            );
            _verify(output, heights[i]);
        }
    }

    /// @notice The confirmations an unclosable output asks for are still checked.
    function test_revert_verify_unclosable_too_few_confirmations() external {
        MandateOutput memory output = _output(_unclosable(), 3);
        _claim(output);

        _mine(CLAIM_HEIGHT - 1, CLAIM_HEIGHT);
        vm.expectRevert(abi.encodeWithSelector(TooFewConfirmations.selector, 2, 3));
        _verify(output, CLAIM_HEIGHT - 1);

        _mine(CLAIM_HEIGHT - 1, CLAIM_HEIGHT + 1);
        _verify(output, CLAIM_HEIGHT - 1);
        assertTrue(_fillAttested(output, solver, CLAIM_TIME));
    }

    /// @notice The claim of an unclosable output is not closed, however far the light client is past the claim: no
    /// non-fill is attested and the payment can still be proven.
    function test_revert_attest_not_filled_unclosable_claimed() external {
        MandateOutput memory output = _output(_unclosable());
        _claim(output);
        vm.warp(FILL_DEADLINE + 1);

        uint256[4] memory tips = [WINDOW_END + 8, WINDOW_END + 2016, WINDOW_END + 2017, WINDOW_END + 100_000];
        for (uint256 i; i < tips.length; ++i) {
            _setTip(tips[i]);
            vm.expectRevert(BitcoinOracle.NotClosable.selector);
            _attestNotFilled(output, FILL_DEADLINE);
            assertEq(uint8(_status(output)), uint8(BitcoinOracle.Status.Claimed));
            assertFalse(_nonFillAttested(output, FILL_DEADLINE));
        }

        _mine(CLAIM_HEIGHT + 1, WINDOW_END + 8);
        _verify(output, CLAIM_HEIGHT + 1);
        assertTrue(_fillAttested(output, solver, CLAIM_TIME));

        vm.expectRevert(BitcoinOracle.AlreadyFilled.selector);
        _attestNotFilled(output, FILL_DEADLINE);
    }

    /// @notice Once the light client no longer returns the hash of the block of the payment, the payment of an
    /// unclosable output cannot be proven and its claim is still not closed: the output stays claimed for good, and
    /// whoever relies on its non-fill waits for the order to expire.
    function test_unclosable_stays_claimed_once_the_payment_is_too_old_to_prove() external {
        if (_keepsEveryHash()) return;
        MandateOutput memory output = _output(_unclosable());
        _claim(output);
        _mine(WINDOW_END, WINDOW_END + 2016);
        vm.warp(FILL_DEADLINE + 1);

        _setTip(WINDOW_END + 2017);
        vm.expectRevert(abi.encodeWithSelector(BlockHashMismatch.selector, BLOCK_HASH, bytes32(0)));
        _verify(output, WINDOW_END);
        vm.expectRevert(BitcoinOracle.NotClosable.selector);
        _attestNotFilled(output, FILL_DEADLINE);
        assertEq(uint8(_status(output)), uint8(BitcoinOracle.Status.Claimed));
        assertFalse(_nonFillAttested(output, FILL_DEADLINE));
    }

    /// @notice An unclosable output that nobody claimed is attested as not filled once the deadline has passed.
    function test_attest_not_filled_unclosable_without_claim() external {
        MandateOutput memory output = _output(_unclosable());

        vm.warp(FILL_DEADLINE);
        vm.expectRevert(BitcoinOracle.FillDeadlineNotPassed.selector);
        _attestNotFilled(output, FILL_DEADLINE);

        vm.warp(FILL_DEADLINE + 1);
        _attestNotFilled(output, FILL_DEADLINE);
        assertTrue(_nonFillAttested(output, FILL_DEADLINE));
        assertEq(uint8(_status(output)), uint8(BitcoinOracle.Status.None));
    }

    /// @notice A claim made after a deadline does not stand in the way of the non-fill for that deadline, and is not
    /// closed by it.
    function test_attest_not_filled_unclosable_claimed_after_the_deadline() external {
        MandateOutput memory output = _output(_unclosable());
        vm.warp(FILL_DEADLINE + 1);
        vm.prank(claimant);
        oracle.claim(solver, orderId, output, type(uint32).max);

        _attestNotFilled(output, FILL_DEADLINE);
        assertTrue(_nonFillAttested(output, FILL_DEADLINE));
        assertEq(uint8(_status(output)), uint8(BitcoinOracle.Status.Claimed));

        // For a deadline the claim is in time for, it is not closable.
        vm.warp(FILL_DEADLINE + 3);
        _setTip(WINDOW_END + 8);
        vm.expectRevert(BitcoinOracle.NotClosable.selector);
        _attestNotFilled(output, FILL_DEADLINE + 2);
    }

    // --- Collateral --- //

    /// @notice The proof sends the bond back to whoever claimed, and to nobody else.
    function test_verify_sends_the_bond_to_the_claimant() external {
        MandateOutput memory output = _output();
        _claim(output);
        assertEq(token.balanceOf(claimant), 0);
        assertEq(token.balanceOf(address(oracle)), BOND);
        _mine(CLAIM_HEIGHT + 1, CLAIM_HEIGHT + 1);

        _verify(output, CLAIM_HEIGHT + 1);

        assertEq(token.balanceOf(claimant), BOND);
        assertEq(token.balanceOf(address(oracle)), 0);
        assertEq(token.balanceOf(user), 0);
        assertEq(token.balanceOf(anyone), 0);
    }

    function test_verify_without_bond_sends_nothing() external {
        MandateOutput memory output = _output(_open(WINDOW, bytes32(0), 0));
        _claim(output);
        _mine(CLAIM_HEIGHT + 1, CLAIM_HEIGHT + 1);

        // The token is not called, not even for 0.
        vm.expectCall(address(token), abi.encodeWithSelector(IERC20.transfer.selector), 0);
        _verify(output, CLAIM_HEIGHT + 1);

        assertEq(uint8(_status(output)), uint8(BitcoinOracle.Status.Filled));
        assertTrue(_fillAttested(output, solver, CLAIM_TIME));
    }

    /**
     * @notice Accepted risk. The bond is sent by the proof: while the token refuses to pay whoever claimed, the fill
     * cannot be proven. The claim can still be closed, which forfeits the bond.
     */
    function test_revert_verify_while_the_token_refuses_the_claimant() external {
        MandateOutput memory output = _output();
        _claim(output);
        _mine(CLAIM_HEIGHT + 1, CLAIM_HEIGHT + 1);

        bytes memory transferToClaimant = abi.encodeWithSelector(IERC20.transfer.selector, claimant);
        vm.mockCallRevert(address(token), transferToClaimant, "refused");

        vm.expectRevert();
        _verify(output, CLAIM_HEIGHT + 1);
        // Nothing of the proof stands.
        assertEq(uint8(_status(output)), uint8(BitcoinOracle.Status.Claimed));
        assertFalse(_fillAttested(output, solver, CLAIM_TIME));
        assertEq(token.balanceOf(address(oracle)), BOND);

        // The claim is closed in spite of the payment, as the bond recipient can be paid.
        _setTip(WINDOW_END + 8);
        vm.warp(FILL_DEADLINE + 1);
        _attestNotFilled(output, FILL_DEADLINE);
        assertEq(uint8(_status(output)), uint8(BitcoinOracle.Status.Closed));
        assertEq(token.balanceOf(user), BOND);
        assertEq(token.balanceOf(claimant), 0);
    }

    /// @notice The same proof passes once the token pays whoever claimed again.
    function test_verify_after_the_token_refused_the_claimant() external {
        MandateOutput memory output = _output();
        _claim(output);
        _mine(CLAIM_HEIGHT + 1, CLAIM_HEIGHT + 1);

        vm.mockCallRevert(address(token), abi.encodeWithSelector(IERC20.transfer.selector, claimant), "refused");
        vm.expectRevert();
        _verify(output, CLAIM_HEIGHT + 1);

        vm.clearMockedCalls();
        _mine(CLAIM_HEIGHT + 1, CLAIM_HEIGHT + 1);
        _verify(output, CLAIM_HEIGHT + 1);
        assertEq(uint8(_status(output)), uint8(BitcoinOracle.Status.Filled));
        assertTrue(_fillAttested(output, solver, CLAIM_TIME));
        assertEq(token.balanceOf(claimant), BOND);
    }

    /**
     * @notice Accepted risk. The bond is sent by the close: while the token refuses to pay the bond recipient, the
     * claim cannot be closed and no non-fill is attested. It is closed once the token pays again.
     */
    function test_revert_attest_not_filled_while_the_token_refuses_the_bond_recipient() external {
        MandateOutput memory output = _output();
        _claim(output);
        _setTip(WINDOW_END + 8);
        vm.warp(FILL_DEADLINE + 1);

        vm.mockCallRevert(address(token), abi.encodeWithSelector(IERC20.transfer.selector, user), "refused");

        vm.expectRevert();
        _attestNotFilled(output, FILL_DEADLINE);
        assertEq(uint8(_status(output)), uint8(BitcoinOracle.Status.Claimed));
        assertFalse(_nonFillAttested(output, FILL_DEADLINE));
        assertEq(token.balanceOf(address(oracle)), BOND);

        vm.clearMockedCalls();
        _setTip(WINDOW_END + 8);
        _attestNotFilled(output, FILL_DEADLINE);
        assertEq(uint8(_status(output)), uint8(BitcoinOracle.Status.Closed));
        assertTrue(_nonFillAttested(output, FILL_DEADLINE));
        assertEq(token.balanceOf(user), BOND);
        assertEq(token.balanceOf(address(oracle)), 0);

        // A repeated call attests again and sends nothing.
        vm.expectCall(address(token), abi.encodeWithSelector(IERC20.transfer.selector), 0);
        _attestNotFilled(output, FILL_DEADLINE);
        assertEq(token.balanceOf(user), BOND);
    }

    // --- Non-fill of an output without a claim --- //

    function test_attest_not_filled_without_claim() external {
        MandateOutput memory output = _output();
        vm.warp(FILL_DEADLINE + 1);

        vm.expectEmit();
        emit OutputNotFilled(orderId, output, FILL_DEADLINE);
        _attestNotFilled(output, FILL_DEADLINE);
        vm.snapshotGasLastCall("oracle", string.concat(_name(), "AttestNotFilled"));

        assertTrue(_nonFillAttested(output, FILL_DEADLINE));
        assertFalse(_nonFillAttested(output, FILL_DEADLINE + 1));
        assertEq(uint8(_status(output)), uint8(BitcoinOracle.Status.None));

        // As a messaging oracle reads it.
        bytes[] memory payloads = new bytes[](1);
        payloads[0] = RefEncodingLib.encodeNotFilledDescriptionMemory(orderId, FILL_DEADLINE, output);
        assertTrue(oracle.hasAttested(payloads));
    }

    function test_revert_attest_not_filled_at_the_deadline() external {
        MandateOutput memory output = _output();
        vm.warp(FILL_DEADLINE);
        vm.expectRevert(BitcoinOracle.FillDeadlineNotPassed.selector);
        _attestNotFilled(output, FILL_DEADLINE);
    }

    function test_revert_attest_not_filled_wrong_chain(
        uint256 chainId
    ) external {
        vm.assume(chainId != block.chainid);
        MandateOutput memory output = _output();
        output.chainId = chainId;
        vm.warp(FILL_DEADLINE + 1);
        vm.expectRevert(abi.encodeWithSelector(OutputVerificationLib.WrongChain.selector, chainId, block.chainid));
        _attestNotFilled(output, FILL_DEADLINE);
    }

    /// @notice The non-fill does not include the settler: without this check, a copy of a filled output that names
    /// another settler would have no claim and be attested as not filled.
    function test_revert_attest_not_filled_wrong_settler(
        bytes32 settler
    ) external {
        vm.assume(settler != _id(address(oracle)));
        MandateOutput memory output = _output();
        output.settler = settler;
        vm.warp(FILL_DEADLINE + 1);
        vm.expectRevert(
            abi.encodeWithSelector(OutputVerificationLib.WrongOutputSettler.selector, _id(address(oracle)), settler)
        );
        _attestNotFilled(output, FILL_DEADLINE);
    }

    /// @notice The non-fill does not include the oracle either. A copy of a filled output that names another oracle
    /// is attested as not filled, in the name of that oracle only: whoever reads the attestations of the oracle of
    /// the order does not see it.
    function test_attest_not_filled_for_another_oracle_is_kept_apart() external {
        MandateOutput memory output = _output();
        _claim(output);
        _mine(CLAIM_HEIGHT + 1, CLAIM_HEIGHT + 1);
        _verify(output, CLAIM_HEIGHT + 1);
        vm.warp(FILL_DEADLINE + 1);

        MandateOutput memory copy = _output();
        copy.oracle = _id(anyone);
        _attestNotFilled(copy, FILL_DEADLINE);

        // The 2 outputs have the same non-fill payload.
        bytes memory payload = RefEncodingLib.encodeNotFilledDescriptionMemory(orderId, FILL_DEADLINE, output);
        assertEq(payload, RefEncodingLib.encodeNotFilledDescriptionMemory(orderId, FILL_DEADLINE, copy));

        assertTrue(_nonFillAttested(copy, FILL_DEADLINE));
        assertFalse(_nonFillAttested(output, FILL_DEADLINE));
        bytes[] memory payloads = new bytes[](1);
        payloads[0] = payload;
        assertFalse(oracle.hasAttested(payloads));
        vm.prank(anyone);
        assertTrue(oracle.hasAttested(payloads));
    }

    // --- Non-fill of a claimed output --- //

    /// @notice A claim is closed once the light client is max(8, confirmations + 3) blocks past the window.
    function test_attest_not_filled_closes_the_claim() external {
        uint8[9] memory confirmations = [0, 1, 2, 3, 4, 5, 6, 7, 255];
        uint16[9] memory margins = [8, 8, 8, 8, 8, 8, 9, 10, 258];

        for (uint256 i; i < confirmations.length; ++i) {
            uint256 snapshot = vm.snapshotState();

            assertEq(_margin(confirmations[i]), margins[i]);
            MandateOutput memory output = _output(_open(), confirmations[i]);
            _claim(output);
            vm.warp(FILL_DEADLINE + 1);

            _setTip(WINDOW_END + margins[i] - 1);
            vm.expectRevert(BitcoinOracle.TooEarly.selector);
            _attestNotFilled(output, FILL_DEADLINE);
            assertFalse(_nonFillAttested(output, FILL_DEADLINE));

            _setTip(WINDOW_END + margins[i]);
            vm.expectEmit();
            emit OutputNotFilled(orderId, output, FILL_DEADLINE);
            // The bond is sent last, by the close itself.
            vm.expectEmit(address(token));
            emit Transfer(address(oracle), user, BOND);
            _attestNotFilled(output, FILL_DEADLINE);
            if (confirmations[i] == 1) {
                vm.snapshotGasLastCall("oracle", string.concat(_name(), "AttestNotFilledTimeout"));
            }

            assertTrue(_nonFillAttested(output, FILL_DEADLINE));
            assertEq(uint8(_status(output)), uint8(BitcoinOracle.Status.Closed));
            // The bond is forfeited to the recipient the output names.
            assertEq(token.balanceOf(user), BOND);
            assertEq(token.balanceOf(claimant), 0);

            vm.revertToState(snapshot);
        }
    }

    function test_revert_attest_not_filled_before_the_timeout(
        uint256 tip
    ) external {
        tip = bound(tip, CLAIM_HEIGHT, WINDOW_END + 7);
        MandateOutput memory output = _output();
        _claim(output);
        vm.warp(FILL_DEADLINE + 1);
        _setTip(tip);

        vm.expectRevert(BitcoinOracle.TooEarly.selector);
        _attestNotFilled(output, FILL_DEADLINE);
    }

    /// @notice The height is read when the call is made: a head that has moved back down has to rise again.
    function test_revert_attest_not_filled_after_the_head_was_lowered() external {
        MandateOutput memory output = _output();
        _claim(output);
        vm.warp(FILL_DEADLINE + 1);

        _setTip(WINDOW_END + 8);
        _setTip(WINDOW_END + 7);
        vm.expectRevert(BitcoinOracle.TooEarly.selector);
        _attestNotFilled(output, FILL_DEADLINE);
    }

    function test_revert_attest_not_filled_filled() external {
        MandateOutput memory output = _output();
        _claim(output);
        _mine(CLAIM_HEIGHT + 1, WINDOW_END + 8);
        _verify(output, CLAIM_HEIGHT + 1);
        vm.warp(FILL_DEADLINE + 1);

        vm.expectRevert(BitcoinOracle.AlreadyFilled.selector);
        _attestNotFilled(output, FILL_DEADLINE);
        assertFalse(_nonFillAttested(output, FILL_DEADLINE));
    }

    /// @notice At a height where the output can both be proven and closed, the first of the 2 calls decides.
    function test_proof_and_non_fill_at_the_same_height() external {
        MandateOutput memory output = _output();
        _claim(output);
        _mine(WINDOW_END, WINDOW_END + 8);
        vm.warp(FILL_DEADLINE + 1);

        uint256 snapshot = vm.snapshotState();

        _verify(output, WINDOW_END);
        vm.expectRevert(BitcoinOracle.AlreadyFilled.selector);
        _attestNotFilled(output, FILL_DEADLINE);
        assertTrue(_fillAttested(output, solver, CLAIM_TIME));
        assertFalse(_nonFillAttested(output, FILL_DEADLINE));
        assertEq(token.balanceOf(claimant), BOND);
        assertEq(token.balanceOf(user), 0);

        vm.revertToState(snapshot);

        _attestNotFilled(output, FILL_DEADLINE);
        vm.expectRevert(BitcoinOracle.OutputClosed.selector);
        _verify(output, WINDOW_END);
        assertFalse(_fillAttested(output, solver, CLAIM_TIME));
        assertTrue(_nonFillAttested(output, FILL_DEADLINE));
        assertEq(token.balanceOf(claimant), 0);
        assertEq(token.balanceOf(user), BOND);
    }

    /// @notice A closed output is attested again, for any deadline that has passed, and nothing more is sent.
    function test_attest_not_filled_closed_again() external {
        MandateOutput memory output = _output();
        _claim(output);
        vm.warp(FILL_DEADLINE + 1);
        _setTip(WINDOW_END + 8);
        _attestNotFilled(output, FILL_DEADLINE);

        // The head no longer matters.
        _setTip(CLAIM_HEIGHT);
        _attestNotFilled(output, FILL_DEADLINE);
        _attestNotFilled(output, CLAIM_TIME);
        _attestNotFilled(output, CLAIM_TIME - 1);

        assertTrue(_nonFillAttested(output, CLAIM_TIME));
        assertTrue(_nonFillAttested(output, CLAIM_TIME - 1));
        // The bond was sent once, by the call that closed the claim.
        assertEq(token.balanceOf(user), BOND);
        assertEq(token.balanceOf(address(oracle)), 0);
    }

    function test_attest_not_filled_without_bond_sends_nothing() external {
        MandateOutput memory output = _output(_open(WINDOW, bytes32(0), 0));
        _claim(output);
        vm.warp(FILL_DEADLINE + 1);
        _setTip(WINDOW_END + 8);

        // The token is not called, not even for 0.
        vm.expectCall(address(token), abi.encodeWithSelector(IERC20.transfer.selector), 0);
        _attestNotFilled(output, FILL_DEADLINE);
        assertEq(uint8(_status(output)), uint8(BitcoinOracle.Status.Closed));
        // There was no bond: nothing was taken from whoever claimed and nothing is held.
        assertEq(token.balanceOf(address(0)), 0);
        assertEq(token.balanceOf(claimant), BOND);
        assertEq(token.balanceOf(address(oracle)), 0);
    }

    /// @notice The bond of a claim that is not proven goes to the bond recipient however late the claim is closed, also
    /// once the light client no longer returns the hash of any block of the window.
    function test_attest_not_filled_bond_to_the_recipient_at_any_age() external {
        MandateOutput memory output = _output();
        _claim(output);
        vm.warp(FILL_DEADLINE + 1);

        uint256[3] memory tips = [WINDOW_END + 2016, WINDOW_END + 2017, WINDOW_END + 100_000];
        for (uint256 i; i < tips.length; ++i) {
            uint256 snapshot = vm.snapshotState();
            _setTip(tips[i]);
            _attestNotFilled(output, FILL_DEADLINE);
            assertEq(uint8(_status(output)), uint8(BitcoinOracle.Status.Closed));
            assertTrue(_nonFillAttested(output, FILL_DEADLINE));
            assertEq(token.balanceOf(user), BOND);
            assertEq(token.balanceOf(claimant), 0);
            assertEq(token.balanceOf(address(oracle)), 0);
            vm.revertToState(snapshot);
        }
    }

    // --- The deadline named against the time of the claim --- //

    /// @notice A deadline at the time of the claim: the claim was in time and has to be closed first.
    function test_revert_attest_not_filled_deadline_at_the_claim() external {
        MandateOutput memory output = _output();
        _claim(output);
        vm.warp(CLAIM_TIME + 1);

        vm.expectRevert(BitcoinOracle.TooEarly.selector);
        _attestNotFilled(output, CLAIM_TIME);
    }

    /// @notice A deadline before the time of the claim: the output was not filled by it, whatever happens to the
    /// claim. The claim and its bond are left as they are, and its fill is attested with a time after the deadline.
    function test_attest_not_filled_deadline_before_the_claim() external {
        MandateOutput memory output = _output();
        _claim(output);
        vm.warp(CLAIM_TIME + 1);

        _attestNotFilled(output, CLAIM_TIME - 1);
        assertTrue(_nonFillAttested(output, CLAIM_TIME - 1));
        assertEq(uint8(_status(output)), uint8(BitcoinOracle.Status.Claimed));
        assertEq(token.balanceOf(user), 0);

        _mine(CLAIM_HEIGHT + 1, CLAIM_HEIGHT + 1);
        _verify(output, CLAIM_HEIGHT + 1);
        assertTrue(_fillAttested(output, solver, CLAIM_TIME));
        assertEq(token.balanceOf(claimant), BOND);

        // Also once it is filled.
        _attestNotFilled(output, CLAIM_TIME - 2);
        assertTrue(_nonFillAttested(output, CLAIM_TIME - 2));
        vm.expectRevert(BitcoinOracle.AlreadyFilled.selector);
        _attestNotFilled(output, CLAIM_TIME);
    }

    /// @notice A claim made after a deadline does not stand in the way of the non-fill for that deadline. Its bond
    /// stays locked until a call that names a deadline at or after the claim closes it.
    function test_claim_after_the_deadline_is_closed_by_a_later_deadline() external {
        MandateOutput memory output = _output();
        vm.warp(FILL_DEADLINE + 1);
        _attestNotFilled(output, FILL_DEADLINE);

        // The claim names a later deadline than the order has.
        uint32 lateClaim = FILL_DEADLINE + 2;
        vm.warp(lateClaim);
        vm.prank(claimant);
        oracle.claim(solver, orderId, output, type(uint32).max);

        _setTip(WINDOW_END + 8);
        vm.warp(lateClaim + 1);
        _attestNotFilled(output, FILL_DEADLINE);
        assertEq(uint8(_status(output)), uint8(BitcoinOracle.Status.Claimed));
        assertEq(token.balanceOf(user), 0);

        _attestNotFilled(output, lateClaim);
        assertEq(uint8(_status(output)), uint8(BitcoinOracle.Status.Closed));
        assertEq(token.balanceOf(user), BOND);
    }

    /// @notice The deadline is not known to the oracle: once the timeout height is reached, any deadline that has
    /// passed and is not before the claim closes the claim, also one earlier than the deadline of the order. The
    /// attestation it leaves matches no order.
    function test_attest_not_filled_closes_before_the_deadline_of_the_order() external {
        MandateOutput memory output = _output();
        _claim(output);
        _setTip(WINDOW_END + 8);
        vm.warp(CLAIM_TIME + 1);
        assertLt(block.timestamp, FILL_DEADLINE);

        _attestNotFilled(output, CLAIM_TIME);
        assertEq(uint8(_status(output)), uint8(BitcoinOracle.Status.Closed));
        assertEq(token.balanceOf(user), BOND);
        assertTrue(_nonFillAttested(output, CLAIM_TIME));
        assertFalse(_nonFillAttested(output, FILL_DEADLINE));

        // The non-fill for the deadline of the order follows once it has passed.
        vm.warp(FILL_DEADLINE + 1);
        _attestNotFilled(output, FILL_DEADLINE);
        assertTrue(_nonFillAttested(output, FILL_DEADLINE));
    }
}
