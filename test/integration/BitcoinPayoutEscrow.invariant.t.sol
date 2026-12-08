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
import { BLOCK_HEADER, BLOCK_HEIGHT, BLOCK_TIME } from "../oracle/bitcoin/blocksinfo.t.sol";
import { BitcoinPayoutFixture, Payment } from "./BitcoinPayout.base.t.sol";

/**
 * @dev Drives a set of orders through the escrow settler and the oracle in any order and at any time. Every order
 * names the script and amount of the same mainnet payment, which is proven against the real light client. No call is
 * expected to succeed: the invariant only reads what the contracts hold.
 */
contract BitcoinPayoutEscrowHandler is CommonBase {
    HooklessInputSettlerEscrow immutable ESCROW;
    BitcoinOracle immutable ORACLE;
    BtcPrism immutable PRISM;
    MockERC20 immutable TOKEN;
    address immutable SOLVER;

    bytes[] encodedOrders;
    address[] public actors;

    BtcTxProof proof;

    /// @dev Time of the next call. Kept here since the block is reset between the calls of a run.
    uint256 public time;
    /// @dev Calls that succeeded, by name. Not asserted: it shows what a run reached when the handler is changed.
    mapping(bytes32 => uint256) public succeeded;

    constructor(
        HooklessInputSettlerEscrow escrow,
        BitcoinOracle oracle,
        MockERC20 token,
        address solver,
        Payment memory payment,
        uint256 startTime
    ) {
        ESCROW = escrow;
        ORACLE = oracle;
        PRISM = BtcPrism(oracle.LIGHT_CLIENT());
        TOKEN = token;
        SOLVER = solver;
        proof = payment.proof;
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

    /// @notice Gives the light client the header of the block of the payment, once the time of that header has come.
    function mine() external {
        vm.warp(time);
        if (PRISM.getLatestBlockHeight() >= BLOCK_HEIGHT || time < BLOCK_TIME) return;
        PRISM.submit(BLOCK_HEIGHT, BLOCK_HEADER);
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
        } catch {
            // Only what the escrow took stays in circulation.
            TOKEN.burn(SOLVER, amount);
        }
        vm.stopPrank();
    }

    /// @notice Finalises to an actor as the solver of the fill: the actor the output is exclusive to is 1 of them.
    function finalise(
        uint256 orderSeed,
        uint256 callerSeed,
        uint256 solverSeed
    ) external {
        vm.warp(time);
        StandardOrder memory order = _order(orderSeed);
        bytes32 solverId = bytes32(uint256(uint160(_actor(solverSeed))));

        InputSettlerBase.SolveParams[] memory solveParams = new InputSettlerBase.SolveParams[](1);
        solveParams[0] = InputSettlerBase.SolveParams({ timestamp: uint32(BLOCK_TIME), solver: solverId });
        vm.prank(_actor(callerSeed));
        try ESCROW.finalise(order, solveParams, solverId) {
            _count("finalise");
        } catch { }
    }

    /// @notice Finalises with the identifier the context of the output names, whatever it is.
    function finaliseToExclusiveFor(
        uint256 orderSeed,
        uint256 callerSeed
    ) external {
        vm.warp(time);
        StandardOrder memory order = _order(orderSeed);
        bytes memory context = order.outputs[0].context;
        if (context.length != 33) return;
        bytes32 solverId;
        assembly ("memory-safe") {
            solverId := mload(add(context, 0x21)) // bytes[1:33]
        }

        InputSettlerBase.SolveParams[] memory solveParams = new InputSettlerBase.SolveParams[](1);
        solveParams[0] = InputSettlerBase.SolveParams({ timestamp: uint32(BLOCK_TIME), solver: solverId });
        vm.prank(_actor(callerSeed));
        try ESCROW.finalise(order, solveParams, solverId) {
            _count("finalise");
        } catch { }
    }

    function refund(
        uint256 orderSeed,
        uint256 callerSeed
    ) external {
        vm.warp(time);
        vm.prank(_actor(callerSeed));
        try ESCROW.refund(_order(orderSeed)) {
            _count("refund");
        } catch { }
    }

    // --- Oracle --- //

    function prove(
        uint256 orderSeed,
        uint256 callerSeed
    ) external {
        vm.warp(time);
        StandardOrder memory order = _order(orderSeed);
        bytes32 orderId = ESCROW.orderIdentifier(order);
        vm.prank(_actor(callerSeed));
        try ORACLE.verify(orderId, order.outputs[0], BLOCK_HEIGHT, proof, 0) {
            _count("prove");
        } catch { }
    }
}

contract BitcoinPayoutEscrowInvariantTest is BitcoinPayoutFixture {
    uint256 constant NUM_ORDERS = 8;
    uint256 constant NUM_USERS = 3;
    /// @dev Index of the order whose output is exclusive to an identifier with dirty leftmost 12 bytes. Its user is
    /// still paid: the settler pays the address in the rightmost 20 bytes.
    uint256 constant DIRTY_ID_ORDER = 5;
    /// @dev Index of the order whose output is open. Nobody claims it, so it is never proven.
    uint256 constant OPEN_OUTPUT_ORDER = 6;
    /// @dev Index of the order whose fill deadline is before the timestamp of the block of the payment.
    uint256 constant LATE_ORDER = 7;
    /// @dev Shorter than in the scenarios, so that a run reaches the expiry of its orders.
    uint32 constant MIN_PROOF_WINDOW = 30 minutes;

    HooklessInputSettlerEscrow escrow;
    MockERC20 token;
    BitcoinPayoutEscrowHandler handler;

    address solver = makeAddr("solver");
    /// @dev The users the outputs are exclusive to. They are actors too: each tries to be paid for every order.
    address[NUM_USERS] users = [makeAddr("alice"), makeAddr("bob"), makeAddr("carol")];

    function setUp() public {
        _deployBitcoin();
        token = new MockERC20("Mock ERC20", "MOCK", 18);
        escrow = new HooklessInputSettlerEscrow(MIN_PROOF_WINDOW);

        Payment memory payment = _paymentA();
        handler = new BitcoinPayoutEscrowHandler(escrow, bitcoinOracle, token, solver, payment, OPEN_TIME);
        handler.addActor(solver);
        for (uint256 i; i < NUM_USERS; ++i) {
            handler.addActor(users[i]);
        }

        // Orders that differ in user, deadlines and amount.
        for (uint256 i; i < NUM_ORDERS; ++i) {
            bytes memory context = _context(_exclusiveFor(i));
            if (i == OPEN_OUTPUT_ORDER) context = hex"";
            uint32 fillDeadline = OPEN_TIME + 2 hours;
            if (i == LATE_ORDER) fillDeadline = PAYMENT_TIME - 1;

            uint256[2][] memory inputs = new uint256[2][](1);
            inputs[0] = [uint256(uint160(address(token))), _amount(i)];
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

        bytes4[] memory selectors = new bytes4[](7);
        selectors[0] = BitcoinPayoutEscrowHandler.warp.selector;
        selectors[1] = BitcoinPayoutEscrowHandler.mine.selector;
        selectors[2] = BitcoinPayoutEscrowHandler.open.selector;
        selectors[3] = BitcoinPayoutEscrowHandler.finalise.selector;
        selectors[4] = BitcoinPayoutEscrowHandler.finaliseToExclusiveFor.selector;
        selectors[5] = BitcoinPayoutEscrowHandler.refund.selector;
        selectors[6] = BitcoinPayoutEscrowHandler.prove.selector;
        targetContract(address(handler));
        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
    }

    function _amount(
        uint256 index
    ) internal pure returns (uint256) {
        return (index + 1) * 1e18;
    }

    /// @dev The identifier the output of an order is exclusive to.
    function _exclusiveFor(
        uint256 index
    ) internal view returns (bytes32 id) {
        id = _id(users[index % NUM_USERS]);
        if (index == DIRTY_ID_ORDER) id = bytes32(uint256(1) << 160) | id;
    }

    /// @dev The escrow holds exactly the inputs of its Deposited orders. Every input that left it went to the user
    /// its order's output is exclusive to, if the order was finalised, and to the solver if it was refunded. An
    /// order is only finalised once the oracle holds its fill by that user and only refunded after it has expired.
    /// The orders that cannot be finalised never are.
    /// forge-config: default.invariant.runs = 48
    /// forge-config: default.invariant.depth = 192
    function invariant_escrow_holds_the_inputs_of_open_orders_and_pays_only_the_credited_user() external view {
        uint256 escrowed;
        uint256 refunded;
        uint256[NUM_USERS] memory paid;
        for (uint256 i; i < NUM_ORDERS; ++i) {
            StandardOrder memory order = handler.getOrder(i);
            bytes32 orderId = escrow.orderIdentifier(order);
            IHooklessInputSettlerEscrow.OrderStatus status = escrow.orderStatus(orderId);
            if (status == IHooklessInputSettlerEscrow.OrderStatus.Deposited) escrowed += _amount(i);
            if (status == IHooklessInputSettlerEscrow.OrderStatus.Refunded) {
                assertGt(handler.time(), order.expires, "refunded before expiry");
                refunded += _amount(i);
            }
            if (status == IHooklessInputSettlerEscrow.OrderStatus.Claimed) {
                assertTrue(i != OPEN_OUTPUT_ORDER && i != LATE_ORDER, "not finalisable");
                assertTrue(_isAttested(orderId, order.outputs[0], _exclusiveFor(i), PAYMENT_TIME), "unproven");
                paid[i % NUM_USERS] += _amount(i);
            }
        }

        assertEq(token.balanceOf(address(escrow)), escrowed, "escrowed");
        assertEq(token.balanceOf(solver), refunded, "refunded");
        for (uint256 i; i < NUM_USERS; ++i) {
            assertEq(token.balanceOf(users[i]), paid[i], "paid");
        }
        assertEq(token.totalSupply(), escrowed + refunded + paid[0] + paid[1] + paid[2], "supply");
    }
}
