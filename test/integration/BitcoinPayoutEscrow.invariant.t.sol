// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { CommonBase } from "forge-std/Base.sol";

import { InputSettlerBase } from "../../src/input/InputSettlerBase.sol";
import { InputSettlerEscrow } from "../../src/input/escrow/InputSettlerEscrow.sol";
import { HooklessInputSettlerEscrow } from "../../src/input/hookless/HooklessInputSettlerEscrow.sol";
import { MandateOutput } from "../../src/input/types/MandateOutputType.sol";
import { StandardOrder } from "../../src/input/types/StandardOrderType.sol";
import { BitcoinOracle } from "../../src/integrations/oracles/bitcoin/BitcoinOracle.sol";
import { BtcPrism } from "../../src/integrations/oracles/bitcoin/external/BtcPrism.sol";
import { BtcTxProof } from "../../src/integrations/oracles/bitcoin/external/library/BtcProof.sol";

import { MockERC20 } from "../mocks/MockERC20.sol";
import { BLOCK_HEADER, BLOCK_HEIGHT, NEXT_BLOCK_HEADER } from "../oracle/bitcoin/blocksinfo.t.sol";
import { BitcoinPayoutFixture, Payment } from "./BitcoinPayout.base.t.sol";

/**
 * @dev Drives a set of orders through the escrow settler and the oracle in any order and at any time. Every order
 * names the script and amount of 1 of 2 mainnet payments, in blocks 858615 and 858616, which are proven against the
 * real light client. The light client is given the mainnet headers up to 858640, none before its own timestamp. No
 * call is expected to succeed: the invariant only reads what the contracts hold and what the handler did.
 */
contract BitcoinPayoutEscrowHandler is CommonBase {
    HooklessInputSettlerEscrow immutable ESCROW;
    BitcoinOracle immutable ORACLE;
    BtcPrism immutable PRISM;
    MockERC20 immutable TOKEN;
    address immutable SOLVER;

    bytes[] encodedOrders;
    /// @dev The payment each order names, as abi.encode(blockNum, proof, txOutIndex).
    bytes[] encodedPayments;
    address[] public actors;

    /// @dev The mainnet headers from 858615 on, back to back.
    bytes headers;

    /// @dev Time of the next call. Kept here since the block is reset between the calls of a run.
    uint256 public time;
    /// @dev Calls that succeeded, by name. Not asserted by the invariant: it shows what a run reached.
    mapping(bytes32 => uint256) public succeeded;

    /// @dev The solver the claim on the output of an order names, by index of the order. 0 before the claim.
    mapping(uint256 => bytes32) public claimedSolver;
    /// @dev The time at which that claim was made.
    mapping(uint256 => uint32) public claimTime;

    constructor(
        HooklessInputSettlerEscrow escrow,
        BitcoinOracle oracle,
        MockERC20 token,
        address solver,
        bytes memory headers_,
        uint256 startTime
    ) {
        ESCROW = escrow;
        ORACLE = oracle;
        PRISM = BtcPrism(oracle.LIGHT_CLIENT());
        TOKEN = token;
        SOLVER = solver;
        headers = headers_;
        time = startTime;
    }

    function addActor(
        address actor
    ) external {
        actors.push(actor);
    }

    function addOrder(
        StandardOrder memory order,
        Payment memory payment
    ) external {
        encodedOrders.push(abi.encode(order));
        encodedPayments.push(abi.encode(payment.blockNum, payment.proof, payment.txOutIndex));
    }

    function numActors() external view returns (uint256) {
        return actors.length;
    }

    function numOrders() public view returns (uint256) {
        return encodedOrders.length;
    }

    function getOrder(
        uint256 index
    ) public view returns (StandardOrder memory) {
        return abi.decode(encodedOrders[index], (StandardOrder));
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
        time += 5 minutes + duration % 60 minutes;
    }

    /// @notice Gives the light client its next header, and up to 2 more, once the time of each header has come.
    function mine(
        uint8 more
    ) external {
        vm.warp(time);
        for (uint256 i; i <= more % 3; ++i) {
            uint256 next = PRISM.getLatestBlockHeight() + 1;
            uint256 offset = 80 * (next - BLOCK_HEIGHT);
            if (offset >= headers.length) return;

            bytes memory header = new bytes(80);
            for (uint256 j; j < 80; ++j) {
                header[j] = headers[offset + j];
            }
            // The timestamp of a header: 4 little-endian bytes at offset 68.
            uint256 headerTime = uint256(uint8(header[68])) | uint256(uint8(header[69])) << 8
                | uint256(uint8(header[70])) << 16 | uint256(uint8(header[71])) << 24;
            if (time < headerTime) return;

            PRISM.submit(next, header);
            _count("mine");
        }
    }

    // --- Settler --- //

    function open(
        uint256 orderSeed
    ) external {
        vm.warp(time);
        StandardOrder memory order = getOrder(orderSeed % numOrders());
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

    function _finalise(
        StandardOrder memory order,
        address caller,
        bytes32 solverId,
        uint32 timestamp
    ) internal {
        InputSettlerBase.SolveParams[] memory solveParams = new InputSettlerBase.SolveParams[](1);
        solveParams[0] = InputSettlerBase.SolveParams({ timestamp: timestamp, solver: solverId });
        vm.prank(caller);
        try ESCROW.finalise(order, solveParams, solverId, hex"") {
            _count("finalise");
        } catch { }
    }

    /// @notice Finalises to an actor as the solver of the fill, whoever the claim names: each actor tries to be paid
    /// for every order. The fill is said to have the time of the claim, or any other time.
    function finalise(
        uint256 orderSeed,
        uint256 callerSeed,
        uint256 solverSeed,
        uint32 timestamp,
        bool atClaimTime
    ) external {
        vm.warp(time);
        uint256 index = orderSeed % numOrders();
        bytes32 solverId = bytes32(uint256(uint160(_actor(solverSeed))));
        _finalise(getOrder(index), _actor(callerSeed), solverId, atClaimTime ? claimTime[index] : timestamp);
    }

    /// @notice Finalises with the solver and the time of the claim on the output.
    function finaliseToClaimedSolver(
        uint256 orderSeed,
        uint256 callerSeed
    ) external {
        vm.warp(time);
        uint256 index = orderSeed % numOrders();
        _finalise(getOrder(index), _actor(callerSeed), claimedSolver[index], claimTime[index]);
    }

    function refund(
        uint256 orderSeed,
        uint256 callerSeed
    ) external {
        vm.warp(time);
        vm.prank(_actor(callerSeed));
        try ESCROW.refund(getOrder(orderSeed % numOrders())) {
            _count("refund");
        } catch { }
    }

    /// @notice Refunds an order on the non-fill of its output. With `attestFirst` the caller first asks the oracle for
    /// the non-fill by the deadline of the order, as a relayer that refunds an order does.
    function refundOnNonFill(
        uint256 orderSeed,
        uint256 callerSeed,
        bool attestFirst
    ) external {
        vm.warp(time);
        uint256 index = orderSeed % numOrders();
        StandardOrder memory order = getOrder(index);
        if (attestFirst) {
            bytes32 orderId = ESCROW.orderIdentifier(order);
            vm.prank(_actor(callerSeed));
            try ORACLE.attestNotFilled(orderId, order.outputs[0], order.fillDeadline) {
                _count("attestNotFilled");
            } catch { }
        }
        vm.prank(_actor(callerSeed));
        try ESCROW.refundOnNonFill(order, 0) {
            _count("refundOnNonFill");
            // The non-fill of an output that was claimed by the deadline of its order is that of a closed claim.
            if (claimTime[index] != 0 && claimTime[index] <= order.fillDeadline) _count("refundOnClose");
        } catch { }
    }

    // --- Oracle --- //

    function _claim(
        uint256 index,
        address caller,
        bytes32 solverId,
        bool nameOrderDeadline
    ) internal {
        StandardOrder memory order = getOrder(index);
        bytes32 orderId = ESCROW.orderIdentifier(order);
        // A caller that does not name the deadline of the order can claim after it.
        uint32 fillDeadline = nameOrderDeadline ? order.fillDeadline : type(uint32).max;
        vm.prank(caller);
        try ORACLE.claim(solverId, orderId, order.outputs[0], fillDeadline) {
            claimedSolver[index] = solverId;
            claimTime[index] = uint32(time);
            _count("claim");
        } catch { }
    }

    /// @notice Claims the output of an order in the name of an actor.
    function claim(
        uint256 orderSeed,
        uint256 callerSeed,
        uint256 solverSeed,
        bool nameOrderDeadline
    ) external {
        vm.warp(time);
        bytes32 solverId = bytes32(uint256(uint160(_actor(solverSeed))));
        _claim(orderSeed % numOrders(), _actor(callerSeed), solverId, nameOrderDeadline);
    }

    /// @notice Claims the output of an order in the name its context is exclusive to, whatever it is.
    function claimForExclusiveFor(
        uint256 orderSeed,
        uint256 callerSeed,
        bool nameOrderDeadline
    ) external {
        vm.warp(time);
        uint256 index = orderSeed % numOrders();
        bytes memory context = getOrder(index).outputs[0].context;
        if (context.length != 78 && context.length != 34) return;
        // 0xbe: bytes[42:74]. 0xbf: bytes[2:34].
        uint256 offset = context.length == 78 ? 0x4a : 0x22;
        bytes32 solverId;
        assembly ("memory-safe") {
            solverId := mload(add(context, offset))
        }
        _claim(index, _actor(callerSeed), solverId, nameOrderDeadline);
    }

    function prove(
        uint256 orderSeed,
        uint256 callerSeed
    ) external {
        vm.warp(time);
        uint256 index = orderSeed % numOrders();
        StandardOrder memory order = getOrder(index);
        bytes32 orderId = ESCROW.orderIdentifier(order);
        (uint256 blockNum, BtcTxProof memory proof, uint256 txOutIndex) =
            abi.decode(encodedPayments[index], (uint256, BtcTxProof, uint256));
        vm.prank(_actor(callerSeed));
        try ORACLE.verify(orderId, order.outputs[0], blockNum, proof, txOutIndex) {
            _count("prove");
        } catch { }
    }

    /// @notice Attests the non-fill of the output of an order: by the deadline of the order, by the second before its
    /// claim or by any deadline.
    function attestNotFilled(
        uint256 orderSeed,
        uint256 callerSeed,
        uint8 mode,
        uint32 anyDeadline
    ) external {
        vm.warp(time);
        uint256 index = orderSeed % numOrders();
        StandardOrder memory order = getOrder(index);
        bytes32 orderId = ESCROW.orderIdentifier(order);

        uint32 fillDeadline = order.fillDeadline;
        if (mode % 4 == 1 && claimTime[index] != 0) fillDeadline = claimTime[index] - 1;
        if (mode % 4 == 2) fillDeadline = anyDeadline;

        vm.prank(_actor(callerSeed));
        try ORACLE.attestNotFilled(orderId, order.outputs[0], fillDeadline) {
            _count(fillDeadline == order.fillDeadline ? bytes32("attestNotFilled") : bytes32("attestOtherDeadline"));
        } catch { }
    }
}

contract BitcoinPayoutEscrowInvariantTest is BitcoinPayoutFixture {
    uint256 constant NUM_ORDERS = 8;
    uint256 constant NUM_USERS = 3;
    /// @dev Index of the order whose output is exclusive to its user only until START_TIME. From then on anyone can
    /// be named the solver of its claim, and is paid.
    uint256 constant START_TIME_ORDER = 4;
    uint32 constant START_TIME = OPEN_TIME + 30 minutes;
    /// @dev Index of the order whose output is exclusive to an identifier with dirty leftmost 12 bytes. Its user is
    /// still paid: the settler pays the address in the rightmost 20 bytes.
    uint256 constant DIRTY_ID_ORDER = 5;
    /// @dev Index of the order whose output is open: anyone can be named the solver of its claim, and is paid.
    uint256 constant OPEN_OUTPUT_ORDER = 6;
    /// @dev Index of the order whose fill deadline is 15 minutes after OPEN_TIME. Most claims on it are late.
    uint256 constant EARLY_DEADLINE_ORDER = 7;
    /// @dev After the timestamp of block 858620 and before that of 858621. The earliest claim can be closed at
    /// 858623, after the fill deadline and, with the delay below, hours before any order expires.
    uint32 constant ORDER_FILL_DEADLINE = OPEN_TIME + 3 hours;
    uint32 constant EXPIRY_DELAY = 3 hours;

    HooklessInputSettlerEscrow escrow;
    MockERC20 token;
    BitcoinPayoutEscrowHandler handler;

    address solver = makeAddr("solver");
    /// @dev The users the outputs are exclusive to. They are actors too: each tries to be paid for every order.
    address[NUM_USERS] users = [makeAddr("alice"), makeAddr("bob"), makeAddr("carol")];

    function setUp() public {
        _deployBitcoin();
        token = new MockERC20("Mock ERC20", "MOCK", 18);
        escrow = new HooklessInputSettlerEscrow(address(0));

        handler = new BitcoinPayoutEscrowHandler(
            escrow, bitcoinOracle, token, solver, bytes.concat(BLOCK_HEADER, NEXT_BLOCK_HEADER, laterHeaders), OPEN_TIME
        );
        handler.addActor(solver);
        for (uint256 i; i < NUM_USERS; ++i) {
            handler.addActor(users[i]);
        }

        // Orders that differ in user, payment, window, confirmations, deadlines and amount. No output has a bond.
        for (uint256 i; i < NUM_ORDERS; ++i) {
            // Payment A is in 858615 and payment C in 858616.
            Payment memory payment = i % 2 == 0 ? _paymentA() : _paymentC();
            uint8 window = uint8(1 + i % 3);
            // Orders 0, 1 and 5 have the unclosable output of an order a user pays. Orders 2, 3 and 7 are exclusive for
            // good as well and their claims can be closed.
            bytes memory context = i % 4 < 2
                ? _context(window, _exclusiveFor(i))
                : _context(window, address(0), 0, _exclusiveFor(i), NEVER);
            if (i == START_TIME_ORDER) context = _context(window, address(0), 0, _exclusiveFor(i), START_TIME);
            if (i == OPEN_OUTPUT_ORDER) context = abi.encodePacked(bytes1(0xb0), window, bytes32(0), uint64(0));
            uint32 fillDeadline = i == EARLY_DEADLINE_ORDER ? OPEN_TIME + 15 minutes : ORDER_FILL_DEADLINE;

            uint256[2][] memory inputs = new uint256[2][](1);
            inputs[0] = [uint256(uint160(address(token))), _amount(i)];
            MandateOutput[] memory outputs = new MandateOutput[](1);
            outputs[0] = _output(payment, uint8(1 + i % 2), context);
            handler.addOrder(
                StandardOrder({
                    user: solver,
                    nonce: i,
                    originChainId: block.chainid,
                    expires: uint32(ORDER_FILL_DEADLINE + EXPIRY_DELAY + i * 20 minutes),
                    fillDeadline: fillDeadline,
                    inputOracle: address(bitcoinOracle),
                    inputs: inputs,
                    outputs: outputs
                }),
                payment
            );
        }

        bytes4[] memory selectors = new bytes4[](11);
        selectors[0] = BitcoinPayoutEscrowHandler.warp.selector;
        selectors[1] = BitcoinPayoutEscrowHandler.mine.selector;
        selectors[2] = BitcoinPayoutEscrowHandler.open.selector;
        selectors[3] = BitcoinPayoutEscrowHandler.finalise.selector;
        selectors[4] = BitcoinPayoutEscrowHandler.finaliseToClaimedSolver.selector;
        selectors[5] = BitcoinPayoutEscrowHandler.refund.selector;
        selectors[6] = BitcoinPayoutEscrowHandler.refundOnNonFill.selector;
        selectors[7] = BitcoinPayoutEscrowHandler.claim.selector;
        selectors[8] = BitcoinPayoutEscrowHandler.claimForExclusiveFor.selector;
        selectors[9] = BitcoinPayoutEscrowHandler.prove.selector;
        selectors[10] = BitcoinPayoutEscrowHandler.attestNotFilled.selector;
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

    /// @dev Index of an account among the actors: the solver, then the users.
    function _actorIndex(
        address account
    ) internal view returns (uint256) {
        if (account == solver) return 0;
        for (uint256 i; i < NUM_USERS; ++i) {
            if (account == users[i]) return i + 1;
        }
        revert("not an actor");
    }

    /**
     * @dev The escrow holds exactly the inputs of its Deposited orders, and every input that left it is accounted for:
     * - A finalised order paid the solver its claim names, at the address in the rightmost 20 bytes. The output was
     *   claimed at or before the fill deadline of the order and the oracle holds its fill by that solver at the time
     *   of the claim. For an output that is exclusive for good that solver is the user it is exclusive to.
     * - A refunded order paid `order.user`. The refund followed `expires`, or the fill deadline and a non-fill that
     *   the oracle attested for the order's own fill deadline.
     * For the deadline of its order, an output never has both a fill claimed at or before it and a non-fill.
     * The claim of an unclosable output is never closed, and no non-fill is attested for the deadline of its order if
     * it was claimed by then.
     */
    /// forge-config: default.invariant.runs = 48
    /// forge-config: default.invariant.depth = 192
    function invariant_escrow_holds_the_inputs_of_open_orders_and_pays_only_the_credited_user() public view {
        uint256 escrowed;
        // What each actor was paid: the solver its refunds, and every actor the orders finalised to it.
        uint256[NUM_USERS + 1] memory paid;
        for (uint256 i; i < NUM_ORDERS; ++i) {
            StandardOrder memory order = handler.getOrder(i);
            MandateOutput memory output = order.outputs[0];
            bytes32 orderId = escrow.orderIdentifier(order);
            bytes32 claimedSolver = handler.claimedSolver(i);
            uint32 claimTime = handler.claimTime(i);

            bool nonFill = _isNotFilledAttested(orderId, output, order.fillDeadline);
            bool fillInTime = claimedSolver != bytes32(0) && claimTime <= order.fillDeadline
                && _isAttested(orderId, output, claimedSolver, claimTime);
            assertFalse(nonFill && fillInTime, "fill and non-fill for the deadline of the order");
            if (bytes1(output.context) == 0xbf) {
                assertTrue(_status(orderId, output) != BitcoinOracle.Status.Closed, "unclosable output closed");
                if (claimTime != 0 && claimTime <= order.fillDeadline) assertFalse(nonFill, "non-fill of a claim");
            }

            InputSettlerEscrow.OrderStatus status = escrow.orderStatus(orderId);
            if (status == InputSettlerEscrow.OrderStatus.Deposited) escrowed += _amount(i);
            if (status == InputSettlerEscrow.OrderStatus.Refunded) {
                if (handler.time() <= order.expires) {
                    assertGt(handler.time(), order.fillDeadline, "refunded before the fill deadline");
                    assertTrue(nonFill, "refunded before expiry without a non-fill");
                }
                paid[0] += _amount(i);
            }
            if (status == InputSettlerEscrow.OrderStatus.Claimed) {
                assertTrue(fillInTime, "finalised without a fill claimed by the fill deadline");
                if (i != START_TIME_ORDER && i != OPEN_OUTPUT_ORDER) {
                    assertEq(claimedSolver, _exclusiveFor(i), "not the user the output is exclusive to");
                }
                paid[_actorIndex(address(uint160(uint256(claimedSolver))))] += _amount(i);
            }
        }

        assertEq(token.balanceOf(address(escrow)), escrowed, "escrowed");
        assertEq(token.balanceOf(solver), paid[0], "solver");
        uint256 supply = escrowed + paid[0];
        for (uint256 i; i < NUM_USERS; ++i) {
            assertEq(token.balanceOf(users[i]), paid[i + 1], "paid");
            supply += paid[i + 1];
        }
        assertEq(token.totalSupply(), supply, "supply");
    }

    // --- The handler reaches every way an order ends --- //

    function _warpTo(
        uint256 time
    ) internal {
        while (handler.time() < time) handler.warp(0);
    }

    /// @dev The handler gives the light client 1 header at a time, and waits when the time of the next has not come.
    function _handlerMinesTo(
        uint256 height
    ) internal {
        while (prism.getLatestBlockHeight() < height) {
            uint256 tip = prism.getLatestBlockHeight();
            handler.mine(0);
            if (prism.getLatestBlockHeight() == tip) handler.warp(0);
        }
    }

    function _assertStatus(
        uint256 index,
        InputSettlerEscrow.OrderStatus status
    ) internal view {
        bytes32 orderId = escrow.orderIdentifier(handler.getOrder(index));
        assertEq(uint8(escrow.orderStatus(orderId)), uint8(status), "status");
    }

    /// @dev A walk through the handler that ends 4 orders in the 4 ways an order can end, so that the invariant is
    /// known to be checked on each of them: finalised on a proven fill, refunded on the non-fill of an output that
    /// was never claimed, refunded on the non-fill of a claim that was closed, and refunded after expiry.
    function test_handler_reaches_every_way_an_order_ends() external {
        // Order 0: unclosable, payment A in 858615, a window of 1 block, 1 confirmation. Claimed for alice and proven.
        // Order 2: closable, payment A in 858615, a window of 3 blocks, 1 confirmation. Claimed for carol and never
        // proven. Order 1: never claimed. Order 3: neither claimed nor attested.
        // Order 5: unclosable, payment C in 858616, a window of 3 blocks, 2 confirmations. Claimed and proven late.
        for (uint256 i; i < 4; ++i) {
            handler.open(i);
            _assertStatus(i, InputSettlerEscrow.OrderStatus.Deposited);
        }
        handler.open(5);
        handler.claimForExclusiveFor(0, 0, true);
        handler.claimForExclusiveFor(2, 0, true);
        // No actor can be named the solver of the unclosable output of order 5 while it has no claim: not the solver,
        // not another user and not the address of its user without the dirty bytes of the identifier.
        for (uint256 actor; actor <= NUM_USERS; ++actor) {
            handler.claim(5, 0, actor, true);
        }
        assertEq(handler.succeeded("claim"), 2);
        assertEq(handler.claimedSolver(5), bytes32(0));
        handler.claimForExclusiveFor(5, 0, true);
        assertEq(handler.succeeded("claim"), 3);
        assertEq(handler.claimedSolver(5), _exclusiveFor(5));
        assertEq(handler.claimedSolver(0), _id(users[0]));
        assertEq(handler.claimTime(0), OPEN_TIME);

        _handlerMinesTo(858615);
        handler.prove(0, 0);
        assertEq(handler.succeeded("prove"), 1);
        handler.finaliseToClaimedSolver(0, 0);
        assertEq(handler.succeeded("finalise"), 1);
        _assertStatus(0, InputSettlerEscrow.OrderStatus.Claimed);
        assertEq(token.balanceOf(users[0]), _amount(0));
        invariant_escrow_holds_the_inputs_of_open_orders_and_pays_only_the_credited_user();

        // After the fill deadline the output that was never claimed is attested as not filled at once.
        _warpTo(uint256(ORDER_FILL_DEADLINE) + 1);
        handler.attestNotFilled(1, 0, 0, 0);
        assertEq(handler.succeeded("attestNotFilled"), 1);
        handler.refundOnNonFill(1, 0, false);
        assertEq(handler.succeeded("refundOnNonFill"), 1);
        assertEq(handler.succeeded("refundOnClose"), 0);
        _assertStatus(1, InputSettlerEscrow.OrderStatus.Refunded);
        invariant_escrow_holds_the_inputs_of_open_orders_and_pays_only_the_credited_user();

        // The claim on order 2 was made at 858614 with a window of 3 blocks: it is closed from 858617 + 8.
        _handlerMinesTo(858624);
        handler.attestNotFilled(2, 0, 0, 0);
        assertEq(handler.succeeded("attestNotFilled"), 1);
        _handlerMinesTo(858625);
        handler.attestNotFilled(2, 0, 0, 0);
        assertEq(handler.succeeded("attestNotFilled"), 2);
        assertLt(handler.time(), handler.getOrder(2).expires);
        handler.refundOnNonFill(2, 0, false);
        assertEq(handler.succeeded("refundOnNonFill"), 2);
        assertEq(handler.succeeded("refundOnClose"), 1);
        _assertStatus(2, InputSettlerEscrow.OrderStatus.Refunded);
        invariant_escrow_holds_the_inputs_of_open_orders_and_pays_only_the_credited_user();

        // The claim on order 5 has the same window and is not closed at that height, nor later: its output is
        // unclosable. The order is not refunded, and is finalised once its payment is proven.
        _handlerMinesTo(858626);
        handler.refundOnNonFill(5, 0, true);
        assertEq(handler.succeeded("attestNotFilled"), 2);
        assertEq(handler.succeeded("refundOnNonFill"), 2);
        _assertStatus(5, InputSettlerEscrow.OrderStatus.Deposited);
        handler.prove(5, 0);
        assertEq(handler.succeeded("prove"), 2);
        handler.finaliseToClaimedSolver(5, 0);
        assertEq(handler.succeeded("finalise"), 2);
        _assertStatus(5, InputSettlerEscrow.OrderStatus.Claimed);
        assertEq(token.balanceOf(users[5 % NUM_USERS]), _amount(5));
        invariant_escrow_holds_the_inputs_of_open_orders_and_pays_only_the_credited_user();

        handler.refund(3, 0);
        assertEq(handler.succeeded("refund"), 0);
        _warpTo(uint256(handler.getOrder(3).expires) + 1);
        handler.refund(3, 0);
        assertEq(handler.succeeded("refund"), 1);
        _assertStatus(3, InputSettlerEscrow.OrderStatus.Refunded);
        invariant_escrow_holds_the_inputs_of_open_orders_and_pays_only_the_credited_user();

        assertEq(token.balanceOf(solver), _amount(1) + _amount(2) + _amount(3));
        assertEq(token.balanceOf(address(escrow)), 0);
    }
}
