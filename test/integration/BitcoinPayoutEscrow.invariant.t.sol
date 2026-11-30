// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { CommonBase } from "forge-std/Base.sol";

import { InputSettlerBase } from "../../src/input/InputSettlerBase.sol";
import { HooklessInputSettlerEscrow } from "../../src/input/hookless/HooklessInputSettlerEscrow.sol";
import { MandateOutput } from "../../src/input/types/MandateOutputType.sol";
import { StandardOrder } from "../../src/input/types/StandardOrderType.sol";
import { BitcoinOracle } from "../../src/integrations/oracles/bitcoin/BitcoinOracle.sol";
import { BtcPrism } from "../../src/integrations/oracles/bitcoin/external/BtcPrism.sol";
import { BtcTxProof } from "../../src/integrations/oracles/bitcoin/external/library/BtcProof.sol";
import { IHooklessInputSettlerEscrow } from "../../src/interfaces/IHooklessInputSettlerEscrow.sol";

import { MockERC20 } from "../mocks/MockERC20.sol";
import { BitcoinPayoutFixture, Payment } from "./BitcoinPayout.base.t.sol";
import { BitcoinPayoutVectors as Vectors } from "./BitcoinPayoutVectors.sol";

/**
 * @dev Drives a set of payout orders through the escrow settler and the oracle in any order and at any time. Every
 * order names the script and amount of the same mainnet payment, which is proven against the real light client. No
 * call is expected to succeed: the invariant only reads what the contracts hold.
 */
contract BitcoinPayoutEscrowHandler is CommonBase {
    HooklessInputSettlerEscrow immutable ESCROW;
    BitcoinOracle immutable ORACLE;
    BtcPrism immutable PRISM;
    MockERC20 immutable TOKEN;
    MockERC20 immutable COLLATERAL;
    address immutable SOLVER;

    bytes[] encodedOrders;
    address[] public actors;

    BtcTxProof proof;
    bytes previousHeader;

    /// @dev Time of the next call. Kept here since the block is reset between the calls of a run.
    uint256 public time;
    /// @dev Calls that succeeded, by name. Not asserted: it shows what a run reached when the handler is changed.
    mapping(bytes32 => uint256) public succeeded;

    constructor(
        HooklessInputSettlerEscrow escrow,
        BitcoinOracle oracle,
        MockERC20 token,
        MockERC20 collateral,
        address solver,
        Payment memory payment,
        uint256 startTime
    ) {
        ESCROW = escrow;
        ORACLE = oracle;
        PRISM = BtcPrism(oracle.LIGHT_CLIENT());
        TOKEN = token;
        COLLATERAL = collateral;
        SOLVER = solver;
        proof = payment.proof;
        previousHeader = payment.previousBlockHeader;
        time = startTime;
    }

    function addActor(
        address actor
    ) external {
        actors.push(actor);
    }

    function addOrder(
        StandardOrder memory order
    ) external {
        encodedOrders.push(abi.encode(order));
    }

    function numOrders() external view returns (uint256) {
        return encodedOrders.length;
    }

    function numActors() external view returns (uint256) {
        return actors.length;
    }

    function getOrder(
        uint256 index
    ) public view returns (StandardOrder memory) {
        return abi.decode(encodedOrders[index], (StandardOrder));
    }

    function _order(
        uint256 seed
    ) internal view returns (StandardOrder memory) {
        return getOrder(seed % encodedOrders.length);
    }

    function _actor(
        uint256 seed
    ) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function _count(
        bytes32 call
    ) internal {
        ++succeeded[call];
    }

    // --- Time and Bitcoin --- //

    function warp(
        uint16 duration
    ) external {
        time += 2 minutes + duration % 30 minutes;
    }

    /// @notice Gives the light client its next header, once the time of that header has come.
    function mine() external {
        vm.warp(time);
        uint256 next = PRISM.getLatestBlockHeight() + 1;
        if (next > Vectors.HEIGHT_858616) return;
        bool first = next == Vectors.HEIGHT_858615;
        if (time < (first ? Vectors.TIME_858615 : Vectors.TIME_858616)) return;
        PRISM.submit(next, first ? Vectors.HEADER_858615 : Vectors.HEADER_858616);
        _count("mine");
    }

    // --- Settler --- //

    function open(
        uint256 orderSeed
    ) external {
        vm.warp(time);
        StandardOrder memory order = _order(orderSeed);
        uint256 amount = order.inputs[0][1];

        TOKEN.mint(SOLVER, amount);
        vm.startPrank(SOLVER);
        TOKEN.approve(address(ESCROW), amount);
        try ESCROW.open(order) {
            _count("open");
        } catch { }
        vm.stopPrank();
    }

    function purchase(
        uint256 orderSeed,
        uint256 actorSeed
    ) external {
        vm.warp(time);
        StandardOrder memory order = _order(orderSeed);
        address actor = _actor(actorSeed);
        uint256 amount = order.inputs[0][1];

        TOKEN.mint(actor, amount);
        vm.startPrank(actor);
        TOKEN.approve(address(ESCROW), amount);
        try ESCROW.purchaseOrder(order, bytes32(uint256(uint160(actor))), 0) {
            _count("purchase");
        } catch { }
        vm.stopPrank();
    }

    /// @notice Finalises to the owner of the order, with each of the timestamps a proof can attest.
    function finalise(
        uint256 orderSeed,
        uint256 actorSeed
    ) external {
        vm.warp(time);
        StandardOrder memory order = _order(orderSeed);
        bytes32 payoutRecipient = _payoutRecipient(order);
        bytes32 orderOwner = ESCROW.purchasers(ESCROW.orderIdentifier(order));
        if (orderOwner == bytes32(0)) orderOwner = payoutRecipient;

        uint32[2] memory timestamps = [Vectors.TIME_858615, Vectors.TIME_858614];
        for (uint256 i; i < timestamps.length; ++i) {
            InputSettlerBase.SolveParams[] memory solveParams = new InputSettlerBase.SolveParams[](1);
            solveParams[0] = InputSettlerBase.SolveParams({ timestamp: timestamps[i], solver: payoutRecipient });
            vm.prank(_actor(actorSeed));
            try ESCROW.finalise(order, solveParams, orderOwner, hex"") {
                _count("finalise");
            } catch { }
        }
    }

    function refund(
        uint256 orderSeed,
        uint256 actorSeed
    ) external {
        vm.warp(time);
        vm.prank(_actor(actorSeed));
        try ESCROW.refund(_order(orderSeed)) {
            _count("refund");
        } catch { }
    }

    // --- Oracle --- //

    function prove(
        uint256 orderSeed,
        bool previousBlock
    ) external {
        vm.warp(time);
        StandardOrder memory order = _order(orderSeed);
        bytes32 orderId = ESCROW.orderIdentifier(order);

        if (previousBlock) {
            try ORACLE.verify(orderId, order.outputs[0], Vectors.HEIGHT_858615, proof, 0, previousHeader) {
                _count("prove");
            } catch { }
        } else {
            try ORACLE.verify(orderId, order.outputs[0], Vectors.HEIGHT_858615, proof, 0) {
                _count("prove");
            } catch { }
        }
    }

    function bond(
        uint256 orderSeed,
        uint256 actorSeed
    ) external {
        vm.warp(time);
        StandardOrder memory order = _order(orderSeed);
        address actor = _actor(actorSeed);

        COLLATERAL.mint(actor, type(uint128).max);
        vm.startPrank(actor);
        COLLATERAL.approve(address(ORACLE), type(uint128).max);
        try ORACLE.bond(ESCROW.orderIdentifier(order), order.outputs[0]) {
            _count("bond");
        } catch { }
        vm.stopPrank();
        // Only what the oracle took stays in circulation.
        COLLATERAL.burn(actor, COLLATERAL.balanceOf(actor));
    }

    function slash(
        uint256 orderSeed,
        uint256 actorSeed
    ) external {
        vm.warp(time);
        StandardOrder memory order = _order(orderSeed);
        bytes32 orderId = ESCROW.orderIdentifier(order);
        vm.prank(_actor(actorSeed));
        try ORACLE.slash(orderId, order.outputs[0]) {
            _count("slash");
        } catch { }
    }

    function withdraw(
        uint256 actorSeed
    ) external {
        vm.warp(time);
        address actor = _actor(actorSeed);
        vm.prank(actor);
        try ORACLE.withdraw() {
            _count("withdraw");
        } catch { }
    }

    function _payoutRecipient(
        StandardOrder memory order
    ) internal pure returns (bytes32 payoutRecipient) {
        bytes memory context = order.outputs[0].context;
        assembly ("memory-safe") {
            payoutRecipient := mload(add(context, 0x21)) // bytes[1:33]
        }
    }
}

contract BitcoinPayoutEscrowInvariantTest is BitcoinPayoutFixture {
    uint256 constant NUM_ORDERS = 8;
    /// @dev Index of the order whose fill deadline is before both timestamps a proof can attest.
    uint256 constant LATE_ORDER = 7;
    /// @dev Shorter than in the scenarios, so that a run reaches the expiry of its orders.
    uint32 constant MIN_PROOF_WINDOW = 30 minutes;

    HooklessInputSettlerEscrow escrow;
    MockERC20 token;
    BitcoinPayoutEscrowHandler handler;

    address solver = makeAddr("solver");

    function setUp() public {
        _deployBitcoin();
        token = new MockERC20("Mock ERC20", "MOCK", 18);
        escrow = new HooklessInputSettlerEscrow(MIN_PROOF_WINDOW, makeAddr("feeAdmin"), 0.001e18);

        Payment memory payment = _paymentA();
        handler = new BitcoinPayoutEscrowHandler(escrow, bitcoinOracle, token, collateral, solver, payment, OPEN_TIME);
        address[4] memory actors = [solver, makeAddr("alice"), makeAddr("bob"), makeAddr("carol")];
        for (uint256 i; i < actors.length; ++i) {
            handler.addActor(actors[i]);
        }

        // Orders that differ in recipient, purchasability, bond, deadlines and amount. Order 6 can only be finalised
        // with the timestamp of the previous block and order 7 not at all: its payment is late.
        for (uint256 i; i < NUM_ORDERS; ++i) {
            address recipient = actors[i % actors.length];
            uint8 flags = uint8(i & 1);
            bytes memory context = i % 3 == 0
                ? _context(recipient, flags)
                : _context(
                    recipient,
                    uint128(i * BOND),
                    flags,
                    actors[(i + 1) % actors.length],
                    uint32(Vectors.TIME_858615 + i * 20 minutes)
                );
            uint32 fillDeadline = OPEN_TIME + 2 hours;
            if (i == 6) fillDeadline = Vectors.TIME_858615 - 1;
            if (i == LATE_ORDER) fillDeadline = Vectors.TIME_858614 - 1;

            uint256[2][] memory inputs = new uint256[2][](1);
            inputs[0] = [uint256(uint160(address(token))), (i + 1) * 1e18];
            MandateOutput[] memory outputs = new MandateOutput[](1);
            outputs[0] = _output(payment, context);
            handler.addOrder(
                StandardOrder({
                    user: solver,
                    nonce: i,
                    originChainId: block.chainid,
                    expires: uint32(fillDeadline + MIN_PROOF_WINDOW + i * 10 minutes),
                    fillDeadline: fillDeadline,
                    inputOracle: address(bitcoinOracle),
                    inputs: inputs,
                    outputs: outputs
                })
            );
        }

        bytes4[] memory selectors = new bytes4[](10);
        selectors[0] = BitcoinPayoutEscrowHandler.warp.selector;
        selectors[1] = BitcoinPayoutEscrowHandler.mine.selector;
        selectors[2] = BitcoinPayoutEscrowHandler.open.selector;
        selectors[3] = BitcoinPayoutEscrowHandler.purchase.selector;
        selectors[4] = BitcoinPayoutEscrowHandler.finalise.selector;
        selectors[5] = BitcoinPayoutEscrowHandler.refund.selector;
        selectors[6] = BitcoinPayoutEscrowHandler.prove.selector;
        selectors[7] = BitcoinPayoutEscrowHandler.bond.selector;
        selectors[8] = BitcoinPayoutEscrowHandler.slash.selector;
        selectors[9] = BitcoinPayoutEscrowHandler.withdraw.selector;
        targetContract(address(handler));
        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
    }

    /// @dev The escrow holds exactly the inputs of its Deposited orders and the oracle exactly the collateral of its
    /// Bonded bonds and of its credits. The order whose payment is late is never finalised. Who is paid is not
    /// checked here: the totals are read from the contracts.
    /// forge-config: default.invariant.runs = 48
    /// forge-config: default.invariant.depth = 192
    function invariant_escrow_and_oracle_hold_what_they_owe() external view {
        uint256 escrowed;
        uint256 owed;
        for (uint256 i; i < NUM_ORDERS; ++i) {
            StandardOrder memory order = handler.getOrder(i);
            bytes32 orderId = escrow.orderIdentifier(order);
            if (escrow.orderStatus(orderId) == IHooklessInputSettlerEscrow.OrderStatus.Deposited) {
                escrowed += order.inputs[0][1];
            }
            if (_bondState(orderId, order.outputs[0]) == BitcoinOracle.BondState.Bonded) owed += i * BOND;
        }
        uint256 numActors = handler.numActors();
        for (uint256 i; i < numActors; ++i) {
            owed += bitcoinOracle.credits(handler.actors(i));
        }

        bytes32 lateOrderId = escrow.orderIdentifier(handler.getOrder(LATE_ORDER));
        assertNotEq(
            uint8(escrow.orderStatus(lateOrderId)), uint8(IHooklessInputSettlerEscrow.OrderStatus.Claimed), "late"
        );
        assertEq(token.balanceOf(address(escrow)), escrowed, "escrowed");
        assertEq(collateral.balanceOf(address(bitcoinOracle)), owed, "owed");
    }
}
