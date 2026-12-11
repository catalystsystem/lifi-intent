// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Test } from "forge-std/Test.sol";

import { HashlockOracle } from "../../../src/integrations/oracles/hashlock/HashlockOracle.sol";
import { MandateOutput } from "../../../src/libs/MandateOutputEncodingLib.sol";
import { RefEncodingLib } from "../../util/RefEncodingLib.sol";

/**
 * @notice Reveals secrets and attests non-fills for a fixed set of outputs, for deadlines from a fixed set per order
 * and around the current time, while the clock moves forward. Calls the oracle rejects are caught: the oracle
 * decides what is allowed. Every deadline the handler tries is recorded, so the invariants read the oracle for
 * attestations the ghosts did not expect too.
 *
 * Orders 0 and 1 share a hashlock. Orders 3 and 4 are one order id with 2 outputs.
 */
contract HashlockOracleHandler is Test {
    uint256 public constant NUM_ORDERS = 6;
    uint32 public constant START_TIME = 1_800_000_000;

    HashlockOracle public oracle;
    bytes32 public immutable SELF;

    /// @dev The handler's clock: the block is reset between calls of the invariant run.
    uint256 public time;

    /// @dev Ghost: the time of the first successful reveal of an order, or 0.
    mapping(uint256 order => uint32) public firstReveal;
    mapping(uint256 order => uint256) public reveals;
    mapping(uint256 order => mapping(uint32 deadline => bool)) public ghostFill;
    mapping(uint256 order => mapping(uint32 deadline => bool)) public ghostNonFill;
    /// @dev `revealedAt` of the order when the non-fill for a deadline was first attested.
    mapping(uint256 order => mapping(uint32 deadline => uint32)) public revealedAtAtNonFill;

    /// @dev Every deadline the handler tried for an order, once.
    mapping(uint256 order => uint32[]) internal _tried;
    mapping(uint256 order => mapping(uint32 deadline => bool)) internal _isTried;

    uint256 public fills;
    uint256 public nonFills;
    uint256 public revertedReveals;
    uint256 public revertedNonFills;
    /// @dev Set if the oracle ever changed `revealedAt` once set, or accepted a wrong secret.
    bool public revealedAtChanged;
    bool public wrongSecretAccepted;
    /// @dev Set if a call of the oracle succeeded or reverted other than the model allows. The first mismatch is
    /// kept: what the model expected and what was observed, with 0 for success.
    bool public outcomeMismatch;
    bytes4 public mismatchExpected;
    bytes4 public mismatchObserved;

    constructor() {
        oracle = new HashlockOracle();
        SELF = bytes32(uint256(uint160(address(oracle))));
        time = START_TIME;
        vm.warp(time);
    }

    // --- Orders --- //

    function orderId(
        uint256 order
    ) public pure returns (bytes32) {
        // Orders 3 and 4 have one order id.
        if (order == 4) order = 3;
        return keccak256(abi.encode("order", order));
    }

    function secretOf(
        uint256 order
    ) public pure returns (bytes32) {
        // Orders 0 and 1 share a secret, and so do orders 3 and 4.
        if (order == 1) order = 0;
        if (order == 4) order = 3;
        return keccak256(abi.encode("secret", order));
    }

    function fillerOf(
        uint256 order
    ) public pure returns (bytes32) {
        return keccak256(abi.encode("filler", order));
    }

    function output(
        uint256 order
    ) public view returns (MandateOutput memory) {
        return MandateOutput({
            oracle: SELF,
            settler: SELF,
            chainId: block.chainid,
            token: keccak256(abi.encode("token", order)),
            amount: 1e18 + order,
            recipient: keccak256(abi.encode("recipient", order)),
            callbackData: hex"",
            context: abi.encodePacked(sha256(abi.encodePacked(secretOf(order))), fillerOf(order))
        });
    }

    function outputHash(
        uint256 order
    ) public view returns (bytes32) {
        return keccak256(RefEncodingLib.encodeMandateOutput(output(order)));
    }

    function revealedAt(
        uint256 order
    ) public view returns (uint32) {
        return oracle.revealedAt(orderId(order), outputHash(order));
    }

    function tried(
        uint256 order
    ) external view returns (uint32[] memory) {
        return _tried[order];
    }

    /// @notice A deadline from a fixed set for the order, at or around its first reveal, or around now.
    function _deadline(
        uint256 order,
        uint256 seed
    ) internal returns (uint32 deadline) {
        uint256 kind = seed % 8;
        seed >>= 8;
        if (kind < 4) {
            uint32[4] memory offsets = [uint32(60), 10 minutes, 1 hours, 4 hours];
            deadline = START_TIME + uint32(order) * 7 + offsets[kind];
        } else if (kind == 4 && firstReveal[order] != 0) {
            deadline = firstReveal[order];
        } else if (kind == 5 && firstReveal[order] != 0) {
            deadline = firstReveal[order] - 1;
        } else {
            deadline = uint32(time - 2 hours + seed % (4 hours + 1));
        }
        if (!_isTried[order][deadline]) {
            _isTried[order][deadline] = true;
            _tried[order].push(deadline);
        }
    }

    function _selector(
        bytes memory reason
    ) internal pure returns (bytes4 selector) {
        // A revert without a 4-byte selector, or with the zero selector that stands for success, never matches an
        // expected outcome.
        if (reason.length < 4 || bytes4(reason) == bytes4(0)) return bytes4(0xffffffff);
        selector = bytes4(reason);
    }

    function _observe(
        bytes4 expected,
        bytes4 observed
    ) internal {
        if (expected == observed || outcomeMismatch) return;
        outcomeMismatch = true;
        mismatchExpected = expected;
        mismatchObserved = observed;
    }

    // --- Actions --- //

    /// @notice Time passes. It only moves forward.
    function warp(
        uint256 dt
    ) external {
        time += _bound(dt, 1, 30 minutes);
        vm.warp(time);
    }

    function reveal(
        uint256 order,
        uint256 deadlineSeed,
        bool rightSecret
    ) external {
        vm.warp(time);
        order = _bound(order, 0, NUM_ORDERS - 1);
        uint32 deadline = _deadline(order, deadlineSeed);
        bytes32 secret = rightSecret ? secretOf(order) : keccak256(abi.encode(secretOf(order), deadlineSeed));

        // The outcome the model allows, decided before the call: success (0) or the error.
        uint32 first = firstReveal[order];
        bytes4 expected;
        if (!rightSecret) {
            expected = HashlockOracle.WrongSecret.selector;
        } else if (first == 0 ? time == 0 || time > deadline : first > deadline) {
            expected = HashlockOracle.FillDeadlinePassed.selector;
        }

        uint32 before = revealedAt(order);
        try oracle.reveal(orderId(order), output(order), secret, deadline) {
            _observe(expected, bytes4(0));
            if (!rightSecret) wrongSecretAccepted = true;
            ++fills;
            ++reveals[order];
            if (firstReveal[order] == 0) firstReveal[order] = uint32(time);
            ghostFill[order][deadline] = true;
        } catch (bytes memory reason) {
            _observe(expected, _selector(reason));
            ++revertedReveals;
        }
        uint32 afterwards = revealedAt(order);
        if (before != 0 && afterwards != before) revealedAtChanged = true;
    }

    function attestNotFilled(
        uint256 order,
        uint256 deadlineSeed
    ) external {
        vm.warp(time);
        order = _bound(order, 0, NUM_ORDERS - 1);
        uint32 deadline = _deadline(order, deadlineSeed);

        // The outcome the model allows, decided before the call: success (0) or the error.
        uint32 first = firstReveal[order];
        bytes4 expected;
        if (time <= deadline) expected = HashlockOracle.FillDeadlineNotPassed.selector;
        else if (first != 0 && first <= deadline) expected = HashlockOracle.AlreadyFilled.selector;

        uint32 before = revealedAt(order);
        try oracle.attestNotFilled(orderId(order), output(order), deadline) {
            _observe(expected, bytes4(0));
            ++nonFills;
            if (!ghostNonFill[order][deadline]) {
                ghostNonFill[order][deadline] = true;
                revealedAtAtNonFill[order][deadline] = before;
            }
        } catch (bytes memory reason) {
            _observe(expected, _selector(reason));
            ++revertedNonFills;
        }
        if (revealedAt(order) != before) revealedAtChanged = true;
    }
}

contract HashlockOracleInvariantTest is Test {
    HashlockOracleHandler handler;
    HashlockOracle oracle;

    function setUp() public {
        handler = new HashlockOracleHandler();
        oracle = handler.oracle();

        bytes4[] memory selectors = new bytes4[](3);
        selectors[0] = HashlockOracleHandler.warp.selector;
        selectors[1] = HashlockOracleHandler.reveal.selector;
        selectors[2] = HashlockOracleHandler.attestNotFilled.selector;
        targetContract(address(handler));
        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
    }

    function _proven(
        bytes32 dataHash
    ) internal view returns (bool) {
        bytes32 self = bytes32(uint256(uint160(address(oracle))));
        return oracle.isProven(block.chainid, self, self, dataHash);
    }

    /// @dev Whether a fill and a non-fill are attested, read from the oracle, for every deadline tried for `order`.
    function _attested(
        uint256 order
    ) internal view returns (uint32[] memory deadlines, bool[] memory filled, bool[] memory notFilled) {
        MandateOutput memory output = handler.output(order);
        bytes32 orderId = handler.orderId(order);
        bytes32 filler = handler.fillerOf(order);
        deadlines = handler.tried(order);
        filled = new bool[](deadlines.length);
        notFilled = new bool[](deadlines.length);
        for (uint256 i; i < deadlines.length; ++i) {
            filled[i] = _proven(keccak256(RefEncodingLib.encodeFillDescription(filler, orderId, deadlines[i], output)));
            notFilled[i] = _proven(keccak256(RefEncodingLib.encodeNotFilledDescription(orderId, deadlines[i], output)));
        }
    }

    /**
     * @notice No deadline has a non-fill together with a fill for a time at or before it. Read from the oracle,
     * which agrees with the ghosts.
     */
    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 256
    function invariant_no_fill_by_deadline_and_non_fill_for_it() public view {
        for (uint256 order; order < handler.NUM_ORDERS(); ++order) {
            (uint32[] memory deadlines, bool[] memory filled, bool[] memory notFilled) = _attested(order);
            for (uint256 i; i < deadlines.length; ++i) {
                assertEq(filled[i], handler.ghostFill(order, deadlines[i]), "fill attested as recorded");
                assertEq(notFilled[i], handler.ghostNonFill(order, deadlines[i]), "non-fill attested as recorded");
                if (!filled[i]) continue;
                for (uint256 j; j < deadlines.length; ++j) {
                    if (notFilled[j]) assertGt(deadlines[i], deadlines[j], "fill by a non-filled deadline");
                }
            }
        }
    }

    /// @notice `revealedAt` is the time of the first successful reveal, 0 if none, and never changes once set.
    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 256
    function invariant_revealed_at_is_first_reveal() public view {
        assertFalse(handler.revealedAtChanged(), "revealedAt changed");
        assertFalse(handler.wrongSecretAccepted(), "wrong secret accepted");
        for (uint256 order; order < handler.NUM_ORDERS(); ++order) {
            uint32 revealedAt = handler.revealedAt(order);
            assertEq(revealedAt, handler.firstReveal(order), "revealedAt is the first reveal");
            assertEq(revealedAt == 0, handler.reveals(order) == 0, "revealedAt is 0 iff never revealed");
        }
    }

    /// @notice A fill is attested only for deadlines at or after the reveal, a non-fill only for deadlines before it.
    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 256
    function invariant_attestations_respect_reveal_time() public view {
        for (uint256 order; order < handler.NUM_ORDERS(); ++order) {
            uint32 revealedAt = handler.revealedAt(order);
            (uint32[] memory deadlines, bool[] memory filled, bool[] memory notFilled) = _attested(order);
            for (uint256 i; i < deadlines.length; ++i) {
                if (filled[i]) {
                    assertGt(revealedAt, 0, "fill without reveal");
                    assertLe(revealedAt, deadlines[i], "fill before reveal");
                }
                if (notFilled[i]) {
                    uint32 then = handler.revealedAtAtNonFill(order, deadlines[i]);
                    assertTrue(then == 0 || then > deadlines[i], "non-fill after reveal by its deadline");
                    assertTrue(revealedAt == 0 || revealedAt > deadlines[i], "non-fill for a revealed deadline");
                }
            }
        }
    }

    /// @notice The oracle accepts exactly the calls the model allows, and refuses the others with the model's error.
    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 256
    function invariant_oracle_accepts_exactly_the_allowed_calls() public view {
        assertFalse(
            handler.outcomeMismatch(),
            string.concat(
                "expected ",
                vm.toString(abi.encodePacked(handler.mismatchExpected())),
                ", observed ",
                vm.toString(abi.encodePacked(handler.mismatchObserved()))
            )
        );
    }

    function _checkInvariants() internal view {
        invariant_oracle_accepts_exactly_the_allowed_calls();
        invariant_no_fill_by_deadline_and_non_fill_for_it();
        invariant_revealed_at_is_first_reveal();
        invariant_attestations_respect_reveal_time();
    }

    /// @dev Seed of `_deadline` for a fixed deadline (0 to 3), the first reveal (4), the second before it (5) or
    /// `time + offset - 2 hours` (6).
    function _seed(
        uint256 kind,
        uint256 offset
    ) internal pure returns (uint256) {
        return kind | (offset << 8);
    }

    /// @notice The handler reaches each way an output ends, so the invariants are not held by nothing happening.
    function test_handler_reaches_every_ending() external {
        uint32 start = handler.START_TIME();

        // Order 0 is revealed in time for its deadline of 10 minutes, then for its deadline of 1 hour.
        handler.reveal(0, _seed(1, 0), true);
        assertEq(handler.revealedAt(0), start);
        assertEq(handler.fills(), 1);
        _checkInvariants();
        handler.reveal(0, _seed(2, 0), true);
        assertEq(handler.fills(), 2);
        _checkInvariants();

        // A wrong secret for order 2 is refused.
        handler.reveal(2, _seed(1, 0), false);
        assertEq(handler.revertedReveals(), 1);
        assertEq(handler.revealedAt(2), 0);
        _checkInvariants();

        // Order 1 shares the hashlock of order 0 but is not revealed by its deadline of 60 seconds.
        handler.warp(30 minutes);
        handler.warp(1 minutes);
        handler.attestNotFilled(1, _seed(0, 0));
        assertEq(handler.nonFills(), 1);
        assertTrue(handler.ghostNonFill(1, start + 7 + 60));
        _checkInvariants();

        // Its fill for that deadline is refused, while one for its deadline of 1 hour is attested.
        handler.reveal(1, _seed(0, 0), true);
        assertEq(handler.revertedReveals(), 2);
        handler.reveal(1, _seed(2, 0), true);
        assertEq(handler.revealedAt(1), start + 31 minutes);
        assertEq(handler.fills(), 3);
        _checkInvariants();

        // A non-fill for a deadline before the reveal is attested; one for the reveal time is refused.
        handler.attestNotFilled(1, _seed(5, 0));
        assertEq(handler.nonFills(), 2);
        handler.warp(1);
        handler.attestNotFilled(1, _seed(4, 0));
        assertEq(handler.revertedNonFills(), 1);
        _checkInvariants();

        // Order 0 cannot be refunded for its deadline of 10 minutes, which has passed.
        handler.attestNotFilled(0, _seed(1, 0));
        assertEq(handler.revertedNonFills(), 2);
        _checkInvariants();

        // Order 3 is revealed. Order 4 has its order id and hashlock but another output: it is not.
        handler.reveal(3, _seed(6, 2 hours + 10 minutes), true);
        assertGt(handler.revealedAt(3), 0);
        assertEq(handler.revealedAt(4), 0);
        handler.warp(30 minutes);
        handler.attestNotFilled(4, _seed(6, 2 hours - 1));
        assertEq(handler.nonFills(), 3);
        _checkInvariants();

        // A reveal for a deadline at the reveal time, once it has passed.
        handler.reveal(3, _seed(4, 0), true);
        assertEq(handler.fills(), 5);
        _checkInvariants();
    }
}
