// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { CommonBase } from "forge-std/Base.sol";
import { Test } from "forge-std/Test.sol";
import { IMulticall3 } from "forge-std/interfaces/IMulticall3.sol";

import { InputSettlerBase } from "../../src/input/InputSettlerBase.sol";
import { InputSettlerEscrow } from "../../src/input/escrow/InputSettlerEscrow.sol";
import { HooklessInputSettlerEscrow } from "../../src/input/hookless/HooklessInputSettlerEscrow.sol";
import { MandateOutput } from "../../src/input/types/MandateOutputType.sol";
import { StandardOrder } from "../../src/input/types/StandardOrderType.sol";
import { HashlockOracle } from "../../src/integrations/oracles/hashlock/HashlockOracle.sol";

import { HashlockRecordingBatcher } from "../mocks/HashlockSwapMocks.sol";
import { MockERC20 } from "../mocks/MockERC20.sol";
import { RefEncodingLib } from "../util/RefEncodingLib.sol";

/// @dev The finalise of HooklessInputSettlerEscrow without `destination` and `call`, for abi.encodeCall.
interface IHooklessFinaliseInvariant {
    function finalise(
        StandardOrder calldata order,
        InputSettlerBase.SolveParams[] calldata solveParams
    ) external;
}

/**
 * @dev Drives a set of hashlock legs through one escrow without an owner and one oracle, in any order and at any time,
 * by every actor. No call is expected to succeed. Besides what the contracts hold, the handler keeps a model of what
 * each actor should hold, updated only from the calls that succeeded and from who the escrow should pay: the
 * invariant compares the two.
 */
contract HashlockSwapEscrowHandler is CommonBase {
    /// @notice Set if a batch was ever sent by someone other than the chosen actor. It is a flag and not a revert: the
    /// invariant run tolerates handler reverts, so a revert here would be dropped.
    bool public senderMismatch;

    HooklessInputSettlerEscrow immutable ESCROW;
    HashlockOracle immutable ORACLE;
    MockERC20 immutable TOKEN;
    HashlockRecordingBatcher immutable BATCHER;

    bytes[] encodedOrders;
    /// @dev The secret of the output of each order and the filler its context credits.
    bytes32[] public secrets;
    address[] public fillers;
    address[] public actors;

    /// @dev Time of the next call. Kept here since the block is reset between the calls of a run.
    uint256 public time;
    /// @dev Calls that succeeded, by name. Not asserted by the invariant: it shows what a run reached.
    mapping(bytes32 => uint256) public succeeded;

    /// @dev The time the secret of an order's output was first revealed for its order id, or 0.
    mapping(uint256 => uint256) public firstReveal;
    /// @dev How often an order was finalised or refunded.
    mapping(uint256 => uint256) public ended;
    /// @dev Who an order paid when it ended, and when.
    mapping(uint256 => address) public paidTo;
    mapping(uint256 => uint256) public endedAt;
    /// @dev The purchaser of an order from a solver.
    mapping(uint256 => mapping(address => address)) public purchaserOf;
    /// @dev What each actor should hold.
    mapping(address => uint256) public expected;

    constructor(
        HooklessInputSettlerEscrow escrow,
        HashlockOracle oracle,
        MockERC20 token,
        HashlockRecordingBatcher batcher,
        uint256 startTime
    ) {
        ESCROW = escrow;
        ORACLE = oracle;
        TOKEN = token;
        BATCHER = batcher;
        time = startTime;
    }

    function addActor(
        address actor
    ) external {
        actors.push(actor);
    }

    function addOrder(
        StandardOrder memory order,
        bytes32 secret,
        address filler
    ) external {
        encodedOrders.push(abi.encode(order));
        secrets.push(secret);
        fillers.push(filler);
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

    function _id(
        address account
    ) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(account)));
    }

    function _count(
        bytes32 call
    ) internal {
        ++succeeded[call];
    }

    function _solveParams(
        uint32 timestamp,
        address solver
    ) internal pure returns (InputSettlerBase.SolveParams[] memory solveParams) {
        solveParams = new InputSettlerBase.SolveParams[](1);
        solveParams[0] = InputSettlerBase.SolveParams({ timestamp: timestamp, solver: _id(solver) });
    }

    /// @dev Records the first reveal of an order, once a reveal of it succeeded.
    function _revealed(
        uint256 index
    ) internal {
        if (firstReveal[index] == 0) firstReveal[index] = time;
    }

    /// @dev An order was finalised with `solver` as the solver of its fill: it pays the purchaser from that solver, or
    /// the solver.
    function _finalised(
        uint256 index,
        address solver
    ) internal {
        address owner = purchaserOf[index][solver];
        if (owner == address(0)) owner = solver;
        _ended(index, owner);
    }

    function _ended(
        uint256 index,
        address to
    ) internal {
        ++ended[index];
        paidTo[index] = to;
        endedAt[index] = time;
        expected[to] += getOrder(index).inputs[0][1];
    }

    // --- Time --- //

    function warp(
        uint16 duration
    ) external {
        time += 2 minutes + duration % 30 minutes;
    }

    // --- Escrow --- //

    function open(
        uint256 orderSeed
    ) external {
        vm.warp(time);
        StandardOrder memory order = getOrder(orderSeed % numOrders());
        uint256 amount = order.inputs[0][1];

        TOKEN.mint(order.user, amount);
        vm.startPrank(order.user);
        TOKEN.approve(address(ESCROW), amount);
        try ESCROW.open(order) {
            _count("open");
        } catch {
            // Only what the escrow took stays in circulation.
            TOKEN.burn(order.user, amount);
        }
        vm.stopPrank();
    }

    /// @notice Finalises with the filler of the output or any actor as the solver, at the order's deadline or at any
    /// time.
    function finalise(
        uint256 orderSeed,
        uint256 callerSeed,
        uint256 solverSeed,
        bool toFiller,
        bool atOrderDeadline,
        uint32 anyTimestamp
    ) external {
        vm.warp(time);
        uint256 index = orderSeed % numOrders();
        StandardOrder memory order = getOrder(index);
        address solver = toFiller ? fillers[index] : _actor(solverSeed);
        uint32 timestamp = atOrderDeadline ? order.fillDeadline : anyTimestamp;
        vm.prank(_actor(callerSeed));
        try ESCROW.finalise(order, _solveParams(timestamp, solver)) {
            _count("finalise");
            _finalised(index, solver);
        } catch { }
    }

    /// @notice What a relayer of a paid leg sends: reveal and finalise in one transaction.
    function revealAndFinalise(
        uint256 orderSeed,
        uint256 callerSeed
    ) external {
        vm.warp(time);
        uint256 index = orderSeed % numOrders();
        StandardOrder memory order = getOrder(index);
        bytes32 orderId = ESCROW.orderIdentifier(order);
        IMulticall3.Call[] memory calls = new IMulticall3.Call[](2);
        calls[0] = IMulticall3.Call({
            target: address(ORACLE),
            callData: abi.encodeCall(
                HashlockOracle.reveal, (orderId, order.outputs[0], secrets[index], order.fillDeadline)
            )
        });
        calls[1] = IMulticall3.Call({
            target: address(ESCROW),
            callData: abi.encodeCall(
                IHooklessFinaliseInvariant.finalise, (order, _solveParams(order.fillDeadline, fillers[index]))
            )
        });
        address caller = _actor(callerSeed);
        vm.prank(caller);
        try BATCHER.aggregate(calls) {
            if (BATCHER.lastSender() != caller) senderMismatch = true;
            _count("revealAndFinalise");
            _revealed(index);
            _finalised(index, fillers[index]);
        } catch { }
    }

    function refund(
        uint256 orderSeed,
        uint256 callerSeed
    ) external {
        vm.warp(time);
        uint256 index = orderSeed % numOrders();
        StandardOrder memory order = getOrder(index);
        vm.prank(_actor(callerSeed));
        try ESCROW.refund(order) {
            _count("refund");
            _ended(index, order.user);
        } catch { }
    }

    /// @notice Refunds on the non-fill of the output. With `attestFirst` the caller first asks the oracle for the
    /// non-fill by the order's deadline, as the relayer of a leg that was not paid does in one transaction.
    function refundOnNonFill(
        uint256 orderSeed,
        uint256 callerSeed,
        bool attestFirst
    ) external {
        vm.warp(time);
        uint256 index = orderSeed % numOrders();
        StandardOrder memory order = getOrder(index);
        if (attestFirst) {
            // The order id is read before the prank: reading it is a call, which would spend the prank.
            bytes32 orderId = ESCROW.orderIdentifier(order);
            vm.prank(_actor(callerSeed));
            try ORACLE.attestNotFilled(orderId, order.outputs[0], order.fillDeadline) {
                _count("attestNotFilled");
            } catch { }
        }
        vm.prank(_actor(callerSeed));
        try ESCROW.refundOnNonFill(order, 0) {
            _count("refundOnNonFill");
            _ended(index, order.user);
        } catch { }
    }

    /// @notice Buys an order from its filler or from any actor, at the price of its inputs. The escrow has no owner and
    /// takes no fee.
    function purchase(
        uint256 orderSeed,
        uint256 buyerSeed,
        uint256 solverSeed,
        bool fromFiller
    ) external {
        vm.warp(time);
        uint256 index = orderSeed % numOrders();
        StandardOrder memory order = getOrder(index);
        uint256 amount = order.inputs[0][1];
        address buyer = _actor(buyerSeed);
        address solver = fromFiller ? fillers[index] : _actor(solverSeed);

        TOKEN.mint(buyer, amount);
        vm.startPrank(buyer);
        TOKEN.approve(address(ESCROW), amount);
        try ESCROW.purchaseOrder(order, _id(solver), buyer, time) {
            _count("purchase");
            purchaserOf[index][solver] = buyer;
            // The minted amount ends with the solver, whoever bought.
            expected[solver] += amount;
        } catch {
            TOKEN.burn(buyer, amount);
        }
        vm.stopPrank();
    }

    // --- Oracle --- //

    /// @notice Reveals the right secret, or the secret of the next order, for the order's deadline or any deadline.
    function reveal(
        uint256 orderSeed,
        uint256 callerSeed,
        bool rightSecret,
        bool atOrderDeadline,
        uint32 anyDeadline
    ) external {
        vm.warp(time);
        uint256 index = orderSeed % numOrders();
        StandardOrder memory order = getOrder(index);
        bytes32 secret = secrets[rightSecret ? index : (index + 1) % numOrders()];
        uint32 deadline = atOrderDeadline ? order.fillDeadline : anyDeadline;
        bytes32 orderId = ESCROW.orderIdentifier(order);
        vm.prank(_actor(callerSeed));
        try ORACLE.reveal(orderId, order.outputs[0], secret, deadline) {
            _count(atOrderDeadline ? bytes32("reveal") : bytes32("revealOtherDeadline"));
            _revealed(index);
        } catch { }
    }

    /// @notice Attests the non-fill of the output for the order's deadline or any deadline.
    function attestNotFilled(
        uint256 orderSeed,
        uint256 callerSeed,
        bool atOrderDeadline,
        uint32 anyDeadline
    ) external {
        vm.warp(time);
        StandardOrder memory order = getOrder(orderSeed % numOrders());
        uint32 deadline = atOrderDeadline ? order.fillDeadline : anyDeadline;
        bytes32 orderId = ESCROW.orderIdentifier(order);
        vm.prank(_actor(callerSeed));
        try ORACLE.attestNotFilled(orderId, order.outputs[0], deadline) {
            _count(atOrderDeadline ? bytes32("attestNotFilled") : bytes32("attestOtherDeadline"));
        } catch { }
    }
}

contract HashlockSwapEscrowInvariantTest is Test {
    uint256 constant NUM_ORDERS = 8;
    uint32 constant START = 1_750_000_000;
    /// @dev Orders 6 and 7 share a hashlock.
    uint256 constant SHARED_A = 6;
    uint256 constant SHARED_B = 7;

    HooklessInputSettlerEscrow escrow;
    HashlockOracle oracle;
    MockERC20 token;
    HashlockSwapEscrowHandler handler;

    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address solver1 = makeAddr("solver1");
    address solver2 = makeAddr("solver2");
    address carol = makeAddr("carol");
    address[5] actors = [alice, bob, solver1, solver2, carol];

    function setUp() public {
        vm.warp(START);
        escrow = new HooklessInputSettlerEscrow(address(0));
        oracle = new HashlockOracle();
        token = new MockERC20("Mock ERC20", "MOCK", 18);
        handler = new HashlockSwapEscrowHandler(escrow, oracle, token, new HashlockRecordingBatcher(), START);
        for (uint256 i; i < actors.length; ++i) {
            handler.addActor(actors[i]);
        }

        // Alice and Bob lock in turn. The fillers are the solvers, and Alice or Bob for the legs that pay them. The
        // fill deadlines are 1 to 4 hours away; orders 0 and 4 expire at their fill deadline, the others 30 minutes to
        // 6 hours after it.
        address[NUM_ORDERS] memory fillers = [solver1, solver2, solver1, alice, solver2, solver1, solver2, bob];
        uint32[4] memory expiryDelays = [uint32(0), 30 minutes, 2 hours, 6 hours];
        for (uint256 i; i < NUM_ORDERS; ++i) {
            bytes32 secret = keccak256(abi.encode("secret", i == SHARED_B ? SHARED_A : i));
            uint32 fillDeadline = START + uint32(1 + i % 4) * 1 hours;

            MandateOutput[] memory outputs = new MandateOutput[](1);
            outputs[0] = MandateOutput({
                oracle: _id(address(oracle)),
                settler: _id(address(oracle)),
                chainId: block.chainid,
                token: keccak256("counter-leg token"),
                amount: 1e18,
                recipient: _id(fillers[i]),
                callbackData: hex"",
                context: abi.encodePacked(sha256(abi.encodePacked(secret)), _id(fillers[i]))
            });
            uint256[2][] memory inputs = new uint256[2][](1);
            inputs[0] = [uint256(uint160(address(token))), _amount(i)];
            handler.addOrder(
                StandardOrder({
                    user: i % 2 == 0 ? alice : bob,
                    nonce: i,
                    originChainId: block.chainid,
                    expires: fillDeadline + expiryDelays[i % 4],
                    fillDeadline: fillDeadline,
                    inputOracle: address(oracle),
                    inputs: inputs,
                    outputs: outputs
                }),
                secret,
                fillers[i]
            );
        }

        bytes4[] memory selectors = new bytes4[](9);
        selectors[0] = HashlockSwapEscrowHandler.warp.selector;
        selectors[1] = HashlockSwapEscrowHandler.open.selector;
        selectors[2] = HashlockSwapEscrowHandler.finalise.selector;
        selectors[3] = HashlockSwapEscrowHandler.revealAndFinalise.selector;
        selectors[4] = HashlockSwapEscrowHandler.refund.selector;
        selectors[5] = HashlockSwapEscrowHandler.refundOnNonFill.selector;
        selectors[6] = HashlockSwapEscrowHandler.purchase.selector;
        selectors[7] = HashlockSwapEscrowHandler.reveal.selector;
        selectors[8] = HashlockSwapEscrowHandler.attestNotFilled.selector;
        targetContract(address(handler));
        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
    }

    function _id(
        address account
    ) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(account)));
    }

    function _amount(
        uint256 index
    ) internal pure returns (uint256) {
        return (index + 1) * 1e18;
    }

    /**
     * @dev For every order, whatever was called by whom and when:
     * - The escrow holds exactly the inputs of the orders that are Deposited.
     * - An order ends at most once: it is Claimed or Refunded, never both, and never paid and refunded.
     * - An order is Claimed only if the secret of its output was first revealed, for its order id, at or before its
     *   fill deadline; its inputs went to its filler, or to whoever purchased it from its filler.
     * - An order Refunded at or before `expires` was refunded after its fill deadline, with no reveal at or before it,
     *   and paid `order.user`. After `expires` an order with a timely reveal can be refunded: the escrow's known race.
     * - The time of the first reveal the oracle records is the one the handler saw.
     * - Every actor holds what the model says it should: what it was paid by the escrow and by purchasers. With the
     *   escrow, that is the whole token supply.
     */
    /// forge-config: default.invariant.runs = 48
    /// forge-config: default.invariant.depth = 192
    function invariant_escrow_pays_each_leg_once_to_the_filler_after_a_timely_reveal_or_back_to_the_user() public view {
        assertFalse(handler.senderMismatch(), "batch not sent by the actor");
        uint256 escrowed;
        for (uint256 i; i < NUM_ORDERS; ++i) {
            StandardOrder memory order = handler.getOrder(i);
            bytes32 orderId = escrow.orderIdentifier(order);
            uint256 firstReveal = handler.firstReveal(i);
            bool timelyReveal = firstReveal != 0 && firstReveal <= order.fillDeadline;
            assertEq(
                oracle.revealedAt(orderId, keccak256(RefEncodingLib.encodeMandateOutput(order.outputs[0]))),
                firstReveal,
                "revealedAt"
            );

            InputSettlerEscrow.OrderStatus status = escrow.orderStatus(orderId);
            uint256 ended = handler.ended(i);
            assertLe(ended, 1, "ended more than once");
            if (status == InputSettlerEscrow.OrderStatus.None || status == InputSettlerEscrow.OrderStatus.Deposited) {
                assertEq(ended, 0, "ended but open");
            }
            if (status == InputSettlerEscrow.OrderStatus.Deposited) escrowed += _amount(i);
            if (status == InputSettlerEscrow.OrderStatus.Claimed) {
                assertEq(ended, 1, "claimed");
                assertTrue(timelyReveal, "claimed without a timely reveal");
                address filler = handler.fillers(i);
                address paidTo = handler.paidTo(i);
                address purchaser = handler.purchaserOf(i, filler);
                assertTrue(paidTo == filler || (purchaser != address(0) && paidTo == purchaser), "not paid to filler");
            }
            if (status == InputSettlerEscrow.OrderStatus.Refunded) {
                assertEq(ended, 1, "refunded");
                assertEq(handler.paidTo(i), order.user, "refunded to another");
                uint256 endedAt = handler.endedAt(i);
                if (endedAt <= order.expires) {
                    assertGt(endedAt, order.fillDeadline, "refunded before the fill deadline");
                    assertFalse(timelyReveal, "refunded early after a timely reveal");
                }
            }
        }

        assertEq(token.balanceOf(address(escrow)), escrowed, "escrowed");
        uint256 supply = escrowed;
        for (uint256 i; i < actors.length; ++i) {
            assertEq(token.balanceOf(actors[i]), handler.expected(actors[i]), "actor balance");
            supply += token.balanceOf(actors[i]);
        }
        assertEq(token.totalSupply(), supply, "supply");
    }

    // --- The handler reaches every way an order ends --- //

    function _warpTo(
        uint256 time
    ) internal {
        while (handler.time() < time) handler.warp(0);
    }

    function _assertStatus(
        uint256 index,
        InputSettlerEscrow.OrderStatus status
    ) internal view {
        bytes32 orderId = escrow.orderIdentifier(handler.getOrder(index));
        assertEq(uint8(escrow.orderStatus(orderId)), uint8(status), "status");
    }

    /// @dev A walk through the handler that ends orders in each way an order can end, so that the invariant is known
    /// to be checked on each: finalised to the filler in one batch, finalised to a purchaser, two orders sharing a
    /// hashlock both finalised, refunded on non-fill, refunded after expiry without a reveal, and refunded after
    /// expiry although the secret was revealed in time (the known race).
    function test_handler_reaches_every_way_an_order_ends() external {
        for (uint256 i; i < NUM_ORDERS; ++i) {
            handler.open(i);
            _assertStatus(i, InputSettlerEscrow.OrderStatus.Deposited);
        }
        invariant_escrow_pays_each_leg_once_to_the_filler_after_a_timely_reveal_or_back_to_the_user();

        // Order 0 is paid to its filler, solver1, in one batch.
        handler.revealAndFinalise(0, 4);
        assertEq(handler.succeeded("revealAndFinalise"), 1);
        _assertStatus(0, InputSettlerEscrow.OrderStatus.Claimed);
        assertEq(handler.paidTo(0), solver1);
        invariant_escrow_pays_each_leg_once_to_the_filler_after_a_timely_reveal_or_back_to_the_user();

        // Order 1 is bought from its filler, solver2, by carol, then revealed and finalised to carol.
        handler.purchase(1, 4, 0, true);
        assertEq(handler.succeeded("purchase"), 1);
        handler.reveal(1, 0, true, true, 0);
        assertEq(handler.succeeded("reveal"), 1);
        handler.finalise(1, 1, 0, true, true, 0);
        assertEq(handler.succeeded("finalise"), 1);
        _assertStatus(1, InputSettlerEscrow.OrderStatus.Claimed);
        assertEq(handler.paidTo(1), carol);
        invariant_escrow_pays_each_leg_once_to_the_filler_after_a_timely_reveal_or_back_to_the_user();

        // Orders 6 and 7 share a hashlock: both are settled with the one secret.
        handler.revealAndFinalise(SHARED_A, 0);
        handler.revealAndFinalise(SHARED_B, 0);
        assertEq(handler.succeeded("revealAndFinalise"), 3);
        _assertStatus(SHARED_A, InputSettlerEscrow.OrderStatus.Claimed);
        _assertStatus(SHARED_B, InputSettlerEscrow.OrderStatus.Claimed);
        invariant_escrow_pays_each_leg_once_to_the_filler_after_a_timely_reveal_or_back_to_the_user();

        // Order 4 expires at its fill deadline. Its secret is revealed in time and it is not finalised: one second
        // after the deadline it is refunded.
        handler.reveal(4, 2, true, true, 0);
        assertEq(handler.succeeded("reveal"), 2);
        _warpTo(uint256(handler.getOrder(4).fillDeadline) + 1);
        handler.refundOnNonFill(4, 0, true);
        assertEq(handler.succeeded("refundOnNonFill"), 0);
        handler.refund(4, 0);
        assertEq(handler.succeeded("refund"), 1);
        _assertStatus(4, InputSettlerEscrow.OrderStatus.Refunded);
        invariant_escrow_pays_each_leg_once_to_the_filler_after_a_timely_reveal_or_back_to_the_user();

        // Order 2 is never revealed: refunded on its non-fill after its fill deadline, before it expires.
        _warpTo(uint256(handler.getOrder(2).fillDeadline) + 1);
        handler.revealAndFinalise(2, 0);
        assertEq(handler.succeeded("revealAndFinalise"), 3);
        handler.refundOnNonFill(2, 0, true);
        assertEq(handler.succeeded("attestNotFilled"), 1);
        assertEq(handler.succeeded("refundOnNonFill"), 1);
        assertLt(handler.time(), handler.getOrder(2).expires);
        _assertStatus(2, InputSettlerEscrow.OrderStatus.Refunded);
        invariant_escrow_pays_each_leg_once_to_the_filler_after_a_timely_reveal_or_back_to_the_user();

        // Order 3 is refunded after it expires.
        handler.refund(3, 0);
        assertEq(handler.succeeded("refund"), 1);
        _warpTo(uint256(handler.getOrder(3).expires) + 1);
        handler.refund(3, 0);
        assertEq(handler.succeeded("refund"), 2);
        _assertStatus(3, InputSettlerEscrow.OrderStatus.Refunded);
        invariant_escrow_pays_each_leg_once_to_the_filler_after_a_timely_reveal_or_back_to_the_user();

        assertEq(token.balanceOf(solver1), _amount(0));
        assertEq(token.balanceOf(solver2), _amount(1) + _amount(SHARED_A));
        assertEq(token.balanceOf(carol), _amount(1));
        assertEq(token.balanceOf(bob), _amount(SHARED_B) + _amount(3));
        assertEq(token.balanceOf(alice), _amount(4) + _amount(2));
    }
}
