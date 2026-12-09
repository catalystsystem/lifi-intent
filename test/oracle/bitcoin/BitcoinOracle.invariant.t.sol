// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import { Test } from "forge-std/Test.sol";

import { BitcoinOracle } from "src/integrations/oracles/bitcoin/BitcoinOracle.sol";
import { BtcTxProof } from "src/integrations/oracles/bitcoin/external/library/BtcProof.sol";
import { MandateOutput } from "src/libs/MandateOutputEncodingLib.sol";

import { RefEncodingLib } from "test/util/RefEncodingLib.sol";

import { MockBtcLightClient } from "../../mocks/MockBtcLightClient.sol";
import { MockERC20 } from "../../mocks/MockERC20.sol";
import "./blocksinfo.t.sol";

/**
 * @notice Claims, proves, attests non-fills and withdraws for a fixed set of outputs, in any order, while the light
 * client and the clock of this chain move. Every output is paid by TX_ID of block 858615: the handler places that
 * block at heights of its choice. Calls the oracle rejects are caught: the oracle decides what is allowed.
 */
contract BitcoinOracleHandler is Test {
    bytes30 constant BITCOIN_AS_TOKEN = 0x000000000000000000000000BC0000000000000000000000000000000000;

    uint256 public constant NUM_ORDERS = 8;
    uint256 constant NUM_ACTORS = 3;
    uint64 constant MULTIPLIER = 1e10;
    uint256 constant BOND = SATS_AMOUNT * MULTIPLIER;
    uint32 public constant START_TIME = 1_800_000_000;
    uint256 constant START_HEIGHT = 900_000;

    BitcoinOracle public oracle;
    MockBtcLightClient public lightClient;
    MockERC20 public token;

    /// @dev The oracle the outputs name: the attestations are stored in its name.
    bytes32 public immutable OUTPUT_ORACLE = keccak256("outputOracle");
    address public immutable BOND_RECIPIENT = makeAddr("bondRecipient");
    address[NUM_ACTORS] public actors;

    /// @dev Heights at which the handler placed the block of the payment.
    uint256[] public paymentHeights;
    /// @dev Deadlines for which a non-fill was attested, by order.
    mapping(uint256 order => uint32[]) internal _deadlines;

    uint256 public donated;
    uint256 public fills;
    uint256 public closes;
    uint256 public nonFills;
    uint256 public withdrawn;

    constructor() {
        token = new MockERC20("Mock ERC20", "MOCK", 18);
        lightClient = new MockBtcLightClient();
        oracle = new BitcoinOracle(address(lightClient), address(token));

        vm.warp(START_TIME);
        lightClient.setTip(START_HEIGHT);

        for (uint256 i; i < NUM_ACTORS; ++i) {
            actors[i] = makeAddr(string.concat("actor", vm.toString(i)));
            token.mint(actors[i], NUM_ORDERS * BOND);
            vm.prank(actors[i]);
            token.approve(address(oracle), type(uint256).max);
        }
    }

    // --- Orders --- //

    function orderId(
        uint256 order
    ) public pure returns (bytes32) {
        return keccak256(abi.encode("order", order));
    }

    function solverOf(
        uint256 order
    ) public pure returns (bytes32) {
        return keccak256(abi.encode("solver", order));
    }

    /// @notice Whether the output of `order` has a bond.
    function bondOf(
        uint256 order
    ) public pure returns (uint256) {
        return order % 2 == 0 ? BOND : 0;
    }

    /// @notice The outputs differ in their window (1 to 4 blocks), their confirmations (1 to 3) and whether they
    /// have a bond.
    function output(
        uint256 order
    ) public view returns (MandateOutput memory) {
        uint8 window = uint8(1 + order % 4);
        uint8 confirmations = uint8(1 + order % 3);
        bytes memory context = order % 2 == 0
            ? abi.encodePacked(bytes1(0xB0), window, bytes32(uint256(uint160(BOND_RECIPIENT))), MULTIPLIER)
            : abi.encodePacked(bytes1(0xB0), window, bytes32(0), uint64(0));
        return MandateOutput({
            oracle: OUTPUT_ORACLE,
            settler: bytes32(uint256(uint160(address(oracle)))),
            chainId: block.chainid,
            token: bytes32(bytes.concat(BITCOIN_AS_TOKEN, bytes1(confirmations), UTXO_TYPE)),
            amount: SATS_AMOUNT,
            recipient: bytes32(PHASH),
            callbackData: hex"",
            context: context
        });
    }

    function deadlines(
        uint256 order
    ) external view returns (uint32[] memory) {
        return _deadlines[order];
    }

    function status(
        uint256 order
    ) public view returns (BitcoinOracle.Status s) {
        (,,,, s) = oracle._claimedOrder(orderId(order), oracle.outputIdentifier(output(order)));
    }

    // --- Actions --- //

    function claim(
        uint256 order,
        uint256 actor,
        uint32 margin
    ) external {
        order = bound(order, 0, NUM_ORDERS - 1);
        address claimant = actors[bound(actor, 0, NUM_ACTORS - 1)];
        // A deadline at or after the claim: an earlier one is refused.
        uint32 fillDeadline = uint32(block.timestamp) + uint32(bound(margin, 0, 1 hours));

        vm.prank(claimant);
        try oracle.claim(solverOf(order), orderId(order), output(order), fillDeadline) { } catch { }
    }

    function verify(
        uint256 order,
        uint256 height
    ) external {
        order = bound(order, 0, NUM_ORDERS - 1);
        if (paymentHeights.length == 0) return;
        height = paymentHeights[bound(height, 0, paymentHeights.length - 1)];

        BtcTxProof memory proof = BtcTxProof({
            blockHeader: BLOCK_HEADER, txId: TX_ID, txIndex: TX_INDEX, txMerkleProof: TX_MERKLE_PROOF, rawTx: RAW_TX
        });
        try oracle.verify(orderId(order), output(order), height, proof, TX_OUTPUT_INDEX) {
            ++fills;
        } catch { }
    }

    function attestNotFilled(
        uint256 order,
        uint32 age
    ) external {
        order = bound(order, 0, NUM_ORDERS - 1);
        // A deadline that has passed, up to 2 hours ago.
        uint32 fillDeadline = uint32(block.timestamp) - 1 - uint32(bound(age, 0, 2 hours));

        BitcoinOracle.Status before = status(order);
        try oracle.attestNotFilled(orderId(order), output(order), fillDeadline) {
            ++nonFills;
            _deadlines[order].push(fillDeadline);
            if (before == BitcoinOracle.Status.Claimed && status(order) == BitcoinOracle.Status.Closed) ++closes;
        } catch { }
    }

    function withdraw(
        uint256 actor
    ) external {
        actor = bound(actor, 0, NUM_ACTORS);
        address account = actor == NUM_ACTORS ? BOND_RECIPIENT : actors[actor];
        uint256 balance = token.balanceOf(account);
        vm.prank(account);
        oracle.withdraw();
        withdrawn += token.balanceOf(account) - balance;
    }

    /// @notice Bitcoin produces blocks. The last of them may hold the payment.
    function mine(
        uint256 blocks,
        bool withPayment
    ) external {
        uint256 tip = lightClient.getLatestBlockHeight() + bound(blocks, 1, 12);
        lightClient.setTip(tip);
        if (withPayment) {
            lightClient.setBlockHash(tip, BLOCK_HASH);
            paymentHeights.push(tip);
        }
    }

    /// @notice The head of the light client moves down, as after a heavier and shorter branch.
    function lowerTip(
        uint256 blocks
    ) external {
        uint256 tip = lightClient.getLatestBlockHeight();
        blocks = bound(blocks, 1, 3);
        if (tip < START_HEIGHT + blocks) return;
        lightClient.setTip(tip - blocks);
    }

    /// @notice Time passes on this chain. It only moves forward.
    function warp(
        uint256 time
    ) external {
        vm.warp(block.timestamp + bound(time, 1, 20 minutes));
    }

    /// @notice Anyone can send the collateral token to the oracle.
    function donate(
        uint256 amount
    ) external {
        amount = bound(amount, 1, 1e18);
        token.mint(address(oracle), amount);
        donated += amount;
    }
}

contract BitcoinOracleInvariantTest is Test {
    BitcoinOracleHandler handler;
    BitcoinOracle oracle;
    MockERC20 token;

    function setUp() public {
        handler = new BitcoinOracleHandler();
        oracle = handler.oracle();
        token = handler.token();

        bytes4[] memory selectors = new bytes4[](8);
        selectors[0] = BitcoinOracleHandler.claim.selector;
        selectors[1] = BitcoinOracleHandler.verify.selector;
        selectors[2] = BitcoinOracleHandler.attestNotFilled.selector;
        selectors[3] = BitcoinOracleHandler.withdraw.selector;
        selectors[4] = BitcoinOracleHandler.mine.selector;
        selectors[5] = BitcoinOracleHandler.lowerTip.selector;
        selectors[6] = BitcoinOracleHandler.warp.selector;
        selectors[7] = BitcoinOracleHandler.donate.selector;
        targetContract(address(handler));
        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
    }

    function _isProven(
        MandateOutput memory output,
        bytes memory payload
    ) internal view returns (bool) {
        return
            oracle.isProven(
                block.chainid, output.oracle, bytes32(uint256(uint160(address(oracle)))), keccak256(payload)
            );
    }

    /**
     * @notice The collateral the oracle holds is the bonds of the outputs that are claimed and neither filled nor
     * closed, the collateral credited and not yet withdrawn, and what was sent to it unasked.
     */
    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 256
    function invariant_collateral_held_is_locked_bonds_and_credited_balances() external view {
        uint256 locked;
        for (uint256 order; order < handler.NUM_ORDERS(); ++order) {
            if (handler.status(order) == BitcoinOracle.Status.Claimed) locked += handler.bondOf(order);
        }
        uint256 credited = oracle.collateralOf(handler.BOND_RECIPIENT());
        for (uint256 i; i < 3; ++i) {
            credited += oracle.collateralOf(handler.actors(i));
        }
        assertEq(token.balanceOf(address(oracle)), locked + credited + handler.donated());
    }

    /**
     * @notice In the name of 1 oracle and for 1 deadline, a fill at or before the deadline and a non-fill are never
     * both attested. A fill is attested exactly for the outputs that are filled, with the time of their claim.
     */
    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 256
    function invariant_no_fill_in_time_and_non_fill_for_one_deadline() external view {
        for (uint256 order; order < handler.NUM_ORDERS(); ++order) {
            MandateOutput memory output = handler.output(order);
            bytes32 orderId = handler.orderId(order);
            (bytes32 solver,, uint32 claimTimestamp,, BitcoinOracle.Status status) =
                oracle._claimedOrder(orderId, oracle.outputIdentifier(output));

            bool filled = _isProven(
                output,
                RefEncodingLib.encodeFillDescriptionMemory(handler.solverOf(order), orderId, claimTimestamp, output)
            );
            assertEq(filled, status == BitcoinOracle.Status.Filled);
            if (status != BitcoinOracle.Status.None) assertEq(solver, handler.solverOf(order));

            uint32[] memory deadlines = handler.deadlines(order);
            for (uint256 i; i < deadlines.length; ++i) {
                assertTrue(
                    _isProven(output, RefEncodingLib.encodeNotFilledDescriptionMemory(orderId, deadlines[i], output))
                );
                if (filled) assertGt(claimTimestamp, deadlines[i]);
            }
        }
    }

    /// @notice The handler reaches each way an output ends, so the invariants are not held by nothing happening.
    function test_handler_reaches_every_ending() external {
        // Order 0 has a window of 1 block, 1 confirmation and a bond. It is claimed, paid and proven.
        handler.claim(0, 0, 0);
        assertEq(uint8(handler.status(0)), uint8(BitcoinOracle.Status.Claimed));
        handler.mine(1, true);
        handler.verify(0, 0);
        assertEq(uint8(handler.status(0)), uint8(BitcoinOracle.Status.Filled));
        assertEq(handler.fills(), 1);

        // Order 2 has a window of 3 blocks, 3 confirmations and a bond. It is claimed and left.
        handler.claim(2, 1, 0);
        handler.warp(1);
        handler.mine(11, false);
        handler.attestNotFilled(2, 0);
        assertEq(uint8(handler.status(2)), uint8(BitcoinOracle.Status.Closed));
        assertEq(handler.closes(), 1);

        // Order 1 is never claimed.
        handler.attestNotFilled(1, 0);
        assertEq(uint8(handler.status(1)), uint8(BitcoinOracle.Status.None));
        assertEq(handler.nonFills(), 2);

        handler.withdraw(0);
        handler.withdraw(3);
        assertEq(handler.withdrawn(), 2 * handler.bondOf(0));
        assertEq(token.balanceOf(address(oracle)), 0);
    }
}
