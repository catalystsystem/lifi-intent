// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { CommonBase } from "forge-std/Base.sol";

import { BitcoinOracle } from "src/integrations/oracles/bitcoin/BitcoinOracle.sol";
import { BtcTxProof } from "src/integrations/oracles/bitcoin/external/library/BtcProof.sol";
import { MandateOutput } from "src/libs/MandateOutputEncodingLib.sol";

import { BitcoinOracleFixture, CollateralMock, PrismMock } from "./BitcoinOracle.t.sol";

/**
 * @dev Drives the bonds of a set of payout outputs that are all paid by the same Bitcoin payment and keeps a model of
 * the state machine of STRUCTURE.md next to it. Every call is compared against the model: whether it succeeded here,
 * the resulting bonds and credits in the invariant.
 */
contract BondHandler is CommonBase {
    struct Order {
        bytes32 orderId;
        MandateOutput output;
        uint128 amount;
        address beneficiary;
        uint32 slashTime;
        // Model.
        BitcoinOracle.BondState state;
        address poster;
        bool proven;
        bool provenWithPreviousHeader;
    }

    BitcoinOracle immutable ORACLE;
    CollateralMock immutable COLLATERAL;
    uint256 immutable BLOCK_HEIGHT;

    BtcTxProof proof;
    bytes previousHeader;
    Order[] orders;
    address[] public actors;

    /// @dev Time of the next call. Kept here since the block is reset between the calls of a run.
    uint256 public time;
    mapping(address => uint256) public credit;
    /// @dev A call succeeded where the model reverts or reverted where the model succeeds.
    bool public mismatch;
    mapping(BitcoinOracle.BondState => uint256) public reached;

    constructor(
        BitcoinOracle oracle,
        CollateralMock collateral,
        BtcTxProof memory proof_,
        uint256 blockHeight,
        bytes memory previousHeader_,
        uint256 startTime
    ) {
        ORACLE = oracle;
        COLLATERAL = collateral;
        BLOCK_HEIGHT = blockHeight;
        proof = proof_;
        previousHeader = previousHeader_;
        time = startTime;
    }

    function addActor(
        address actor
    ) external {
        actors.push(actor);
    }

    function addOrder(
        bytes32 orderId,
        MandateOutput memory output,
        uint128 amount,
        address beneficiary,
        uint32 slashTime
    ) external {
        Order storage order = orders.push();
        order.orderId = orderId;
        order.output = output;
        order.amount = amount;
        order.beneficiary = beneficiary;
        order.slashTime = slashTime;
    }

    function numOrders() external view returns (uint256) {
        return orders.length;
    }

    function numActors() external view returns (uint256) {
        return actors.length;
    }

    function getOrder(
        uint256 index
    ) external view returns (Order memory) {
        return orders[index];
    }

    // --- Actions --- //

    function warp(
        uint16 duration
    ) external {
        time += duration % 30 minutes;
    }

    function post(
        uint256 orderSeed,
        uint256 actorSeed
    ) external {
        vm.warp(time);
        Order storage order = orders[orderSeed % orders.length];
        address actor = actors[actorSeed % actors.length];
        bool expected = order.amount != 0 && time < order.slashTime && order.state == BitcoinOracle.BondState.None;

        COLLATERAL.mint(actor, order.amount);
        vm.startPrank(actor);
        COLLATERAL.approve(address(ORACLE), order.amount);
        try ORACLE.bond(order.orderId, order.output) {
            if (!expected) mismatch = true;
            order.state = BitcoinOracle.BondState.Bonded;
            order.poster = actor;
            ++reached[BitcoinOracle.BondState.Bonded];
        } catch {
            if (expected) mismatch = true;
        }
        vm.stopPrank();
    }

    /// @dev A proof always attests. It settles a bond that is None or Bonded by the time alone.
    function prove(
        uint256 orderSeed,
        bool withPreviousHeader
    ) external {
        vm.warp(time);
        Order storage order = orders[orderSeed % orders.length];

        if (withPreviousHeader) {
            try ORACLE.verify(order.orderId, order.output, BLOCK_HEIGHT, proof, 0, previousHeader) {
                order.provenWithPreviousHeader = true;
            } catch {
                mismatch = true;
            }
        } else {
            try ORACLE.verify(order.orderId, order.output, BLOCK_HEIGHT, proof, 0) {
                order.proven = true;
            } catch {
                mismatch = true;
            }
        }

        if (order.amount == 0 || order.state > BitcoinOracle.BondState.Bonded) return;
        if (time <= order.slashTime) {
            if (order.state == BitcoinOracle.BondState.Bonded) credit[order.poster] += order.amount;
            order.state = BitcoinOracle.BondState.Proven;
            ++reached[BitcoinOracle.BondState.Proven];
        } else if (order.state == BitcoinOracle.BondState.Bonded) {
            credit[order.beneficiary] += order.amount;
            order.state = BitcoinOracle.BondState.Slashed;
            ++reached[BitcoinOracle.BondState.Slashed];
        }
    }

    function slash(
        uint256 orderSeed
    ) external {
        vm.warp(time);
        Order storage order = orders[orderSeed % orders.length];
        bool expected = order.state == BitcoinOracle.BondState.Bonded && time > order.slashTime;

        try ORACLE.slash(order.orderId, order.output) {
            if (!expected) mismatch = true;
            credit[order.beneficiary] += order.amount;
            order.state = BitcoinOracle.BondState.Slashed;
            ++reached[BitcoinOracle.BondState.Slashed];
        } catch {
            if (expected) mismatch = true;
        }
    }

    function withdraw(
        uint256 actorSeed
    ) external {
        vm.warp(time);
        address actor = actors[actorSeed % actors.length];
        uint256 owed = credit[actor];
        uint256 balance = COLLATERAL.balanceOf(actor);

        vm.prank(actor);
        try ORACLE.withdraw() {
            if (owed == 0) mismatch = true;
            credit[actor] = 0;
        } catch {
            if (owed != 0) mismatch = true;
            owed = 0;
        }
        if (COLLATERAL.balanceOf(actor) != balance + owed) mismatch = true;
    }
}

contract BitcoinOracleBondInvariantTest is BitcoinOracleFixture {
    uint32 constant START_TIME = SLASH_TIME - 2 hours;

    PrismMock prism;
    BondHandler handler;

    function _deploy(
        address collateralToken
    ) internal override returns (BitcoinOracle) {
        prism = new PrismMock();
        return new BitcoinOracle(address(prism), collateralToken);
    }

    function _setTip(
        uint256 height
    ) internal override {
        prism.setTip(height);
    }

    function _setBlockHash(
        uint256 height,
        bytes32 blockHash
    ) internal override {
        prism.setBlockHash(height, blockHash);
    }

    function setUp() public override {
        super.setUp();
        handler = new BondHandler(
            bitcoinOracle, collateral, _include(_paymentTx()), BLOCK_HEIGHT, _previousHeader(), START_TIME
        );
        address[3] memory actors = [POSTER, BENEFICIARY, PAYOUT_RECIPIENT];
        for (uint256 i; i < actors.length; ++i) {
            handler.addActor(actors[i]);
        }

        // An output without a bond, 4 bonded outputs and 2 more orders for one of those outputs.
        handler.addOrder(bytes32(0), _payoutOutput(), 0, address(0), 0);
        for (uint256 i = 1; i < 5; ++i) {
            uint128 amount = uint128(i * BOND);
            address beneficiary = actors[i % actors.length];
            uint32 slashTime = uint32(START_TIME + i * 1 hours);
            bytes memory context = _rawPayoutContext(_id(PAYOUT_RECIPIENT), amount, 0, _id(beneficiary), slashTime);
            handler.addOrder(bytes32(i), _output(0, context), amount, beneficiary, slashTime);
        }
        handler.addOrder(bytes32(uint256(5)), _bondedOutput(), BOND, BENEFICIARY, SLASH_TIME);
        handler.addOrder(bytes32(uint256(6)), _bondedOutput(), BOND, BENEFICIARY, SLASH_TIME);

        bytes4[] memory selectors = new bytes4[](5);
        selectors[0] = BondHandler.warp.selector;
        selectors[1] = BondHandler.post.selector;
        selectors[2] = BondHandler.prove.selector;
        selectors[3] = BondHandler.slash.selector;
        selectors[4] = BondHandler.withdraw.selector;
        targetContract(address(handler));
        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
    }

    /// @dev Bonds and credits follow the model, every proof attests and the oracle holds exactly the collateral of
    /// its Bonded bonds and its credits.
    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 128
    function invariant_bonds_follow_model() external view {
        assertFalse(handler.mismatch(), "mismatch");

        uint256 held;
        uint256 numOrders = handler.numOrders();
        for (uint256 i; i < numOrders; ++i) {
            BondHandler.Order memory order = handler.getOrder(i);
            _assertBond(order.orderId, order.output, order.poster, order.state);
            if (order.state == BitcoinOracle.BondState.Bonded) held += order.amount;

            bytes32 solver = _id(PAYOUT_RECIPIENT);
            assertEq(_isAttested(solver, order.orderId, BLOCK_TIME, order.output), order.proven);
            assertEq(_isAttested(solver, order.orderId, PREV_BLOCK_TIME, order.output), order.provenWithPreviousHeader);
        }

        uint256 numActors = handler.numActors();
        for (uint256 i; i < numActors; ++i) {
            address actor = handler.actors(i);
            assertEq(bitcoinOracle.credits(actor), handler.credit(actor), "credit");
            held += handler.credit(actor);
        }
        assertEq(collateral.balanceOf(address(bitcoinOracle)), held, "held");
    }
}
