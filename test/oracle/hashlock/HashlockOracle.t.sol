// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Test, Vm } from "forge-std/Test.sol";

import { HashlockOracle } from "../../../src/integrations/oracles/hashlock/HashlockOracle.sol";
import { MandateOutput } from "../../../src/libs/MandateOutputEncodingLib.sol";
import { OutputVerificationLib } from "../../../src/libs/OutputVerificationLib.sol";
import { BaseInputOracle } from "../../../src/oracles/BaseInputOracle.sol";
import { RefEncodingLib } from "../../util/RefEncodingLib.sol";

/**
 * @notice Behaviour of HashlockOracle. Expected attestations are computed with RefEncodingLib, independently of the
 * encoding library the oracle uses.
 */
contract HashlockOracleTest is Test {
    event OutputFilled(
        bytes32 indexed orderId, bytes32 solver, uint32 timestamp, MandateOutput output, uint256 finalAmount
    );
    event OutputNotFilled(bytes32 indexed orderId, MandateOutput output, uint32 fillDeadline);
    event SecretRevealed(bytes32 indexed orderId, bytes32 indexed hashlock, bytes32 secret);

    uint32 constant START = 1_800_000_000;
    uint32 constant DEADLINE = START + 1 hours;

    /// @dev Not a palindrome: reversing its bytes gives another value.
    bytes32 constant SECRET = keccak256("secret");
    bytes32 constant ORDER_ID = keccak256("orderId");
    bytes32 constant FILLER = keccak256("filler");

    HashlockOracle oracle;
    bytes32 self;
    /// @dev Computed once: the sha256 precompile is a call, which would consume a pending `vm.expectRevert`.
    bytes32 hashlock;

    function setUp() public {
        oracle = new HashlockOracle();
        self = bytes32(uint256(uint160(address(oracle))));
        hashlock = _hashlock(SECRET);
        vm.warp(START);
    }

    // --- Helpers --- //

    function _hashlock(
        bytes32 secret
    ) internal pure returns (bytes32) {
        return sha256(abi.encodePacked(secret));
    }

    function _output(
        bytes32 lock,
        bytes32 filler
    ) internal view returns (MandateOutput memory) {
        return MandateOutput({
            oracle: self,
            settler: self,
            chainId: block.chainid,
            token: keccak256("token on the other chain"),
            amount: 1e18,
            recipient: keccak256("recipient on the other chain"),
            callbackData: hex"",
            context: abi.encodePacked(lock, filler)
        });
    }

    function _output() internal view returns (MandateOutput memory) {
        return _output(hashlock, FILLER);
    }

    function _outputHash(
        MandateOutput memory output
    ) internal pure returns (bytes32) {
        return keccak256(RefEncodingLib.encodeMandateOutput(output));
    }

    function _fillHash(
        bytes32 solver,
        bytes32 orderId,
        uint32 timestamp,
        MandateOutput memory output
    ) internal pure returns (bytes32) {
        return keccak256(RefEncodingLib.encodeFillDescription(solver, orderId, timestamp, output));
    }

    function _notFilledHash(
        bytes32 orderId,
        uint32 fillDeadline,
        MandateOutput memory output
    ) internal pure returns (bytes32) {
        return keccak256(RefEncodingLib.encodeNotFilledDescription(orderId, fillDeadline, output));
    }

    function _proven(
        bytes32 dataHash
    ) internal view returns (bool) {
        return oracle.isProven(block.chainid, self, self, dataHash);
    }

    function _fillProven(
        bytes32 orderId,
        uint32 timestamp,
        MandateOutput memory output
    ) internal view returns (bool) {
        return _proven(_fillHash(FILLER, orderId, timestamp, output));
    }

    function _notFilledProven(
        bytes32 orderId,
        uint32 fillDeadline,
        MandateOutput memory output
    ) internal view returns (bool) {
        return _proven(_notFilledHash(orderId, fillDeadline, output));
    }

    /// @dev Asserts the attestation through both read functions of the oracle.
    function _assertProven(
        uint256 chainId,
        bytes32 remoteOracle,
        bytes32 application,
        bytes32 dataHash,
        bool expected
    ) internal {
        assertEq(oracle.isProven(chainId, remoteOracle, application, dataHash), expected);
        bytes memory proof = abi.encodePacked(chainId, remoteOracle, application, dataHash);
        if (!expected) vm.expectRevert(BaseInputOracle.NotProven.selector);
        oracle.efficientRequireProven(proof);
    }

    function _assertProven(
        bytes32 dataHash,
        bool expected
    ) internal {
        _assertProven(block.chainid, self, self, dataHash, expected);
    }

    function _reveal(
        uint32 fillDeadline
    ) internal {
        oracle.reveal(ORDER_ID, _output(), SECRET, fillDeadline);
    }

    function _revealedAt() internal view returns (uint32) {
        return oracle.revealedAt(ORDER_ID, _outputHash(_output()));
    }

    /// @dev The recorded logs the oracle emitted: the test's own `emit` for `vm.expectEmit` are recorded too.
    function _oracleLogs() internal view returns (Vm.Log[] memory logs) {
        Vm.Log[] memory all = vm.getRecordedLogs();
        logs = new Vm.Log[](all.length);
        uint256 n;
        for (uint256 i; i < all.length; ++i) {
            if (all[i].emitter == address(oracle)) logs[n++] = all[i];
        }
        assembly ("memory-safe") {
            mstore(logs, n)
        }
    }

    function _reverse(
        bytes32 value
    ) internal pure returns (bytes32 reversed) {
        for (uint256 i; i < 32; ++i) {
            reversed |= bytes32(uint256(uint8(value[i])) << (8 * i));
        }
    }

    function _tryReveal(
        uint32 fillDeadline
    ) internal returns (bool success) {
        try oracle.reveal(ORDER_ID, _output(), SECRET, fillDeadline) {
            success = true;
        } catch { }
    }

    function _tryAttestNotFilled(
        uint32 fillDeadline
    ) internal returns (bool success) {
        try oracle.attestNotFilled(ORDER_ID, _output(), fillDeadline) {
            success = true;
        } catch { }
    }

    // --- Reveal --- //

    function test_reveal_attests_the_fill_and_records_the_time() external {
        MandateOutput memory output = _output();

        vm.recordLogs();
        vm.expectEmit(address(oracle));
        emit SecretRevealed(ORDER_ID, hashlock, SECRET);
        vm.expectEmit(address(oracle));
        emit OutputFilled(ORDER_ID, FILLER, DEADLINE, output, output.amount);
        _reveal(DEADLINE);
        assertEq(_oracleLogs().length, 2);

        assertEq(_revealedAt(), START);
        _assertProven(_fillHash(FILLER, ORDER_ID, DEADLINE, output), true);
        // Read storage directly, independently of the getters: `_attestations` is slot 0 and `revealedAt` slot 1.
        bytes32 revealedAtSlot = keccak256(abi.encode(_outputHash(output), keccak256(abi.encode(ORDER_ID, uint256(1)))));
        assertEq(uint256(vm.load(address(oracle), revealedAtSlot)), START);
        bytes32 attestationSlot = keccak256(
            abi.encode(
                _fillHash(FILLER, ORDER_ID, DEADLINE, output),
                keccak256(abi.encode(self, keccak256(abi.encode(self, keccak256(abi.encode(block.chainid, 0))))))
            )
        );
        assertEq(uint256(vm.load(address(oracle), attestationSlot)), 1);
        // The time is recorded for this output hash only.
        assertEq(oracle.revealedAt(ORDER_ID, keccak256("another output")), 0);
    }

    /// @notice Nothing but the exact fill is attested: any change to the description or to the lookup misses it.
    function test_reveal_attests_only_the_exact_fill(
        uint256 field,
        bytes32 noise,
        bool nonFill
    ) external {
        if (noise == bytes32(0)) noise = bytes32(uint256(1));
        uint32 noise32 = uint32(uint256(noise));
        if (noise32 == 0) noise32 = 1;

        if (nonFill) {
            vm.warp(DEADLINE + 1);
            oracle.attestNotFilled(ORDER_ID, _output(), DEADLINE);
        } else {
            _reveal(DEADLINE);
        }

        bytes32 solver = FILLER;
        bytes32 orderId = ORDER_ID;
        uint32 timestamp = DEADLINE;
        MandateOutput memory output = _output();
        uint256 chainId = block.chainid;
        bytes32 remoteOracle = self;
        bytes32 application = self;

        field = _bound(field, 0, 9);
        if (field == 0) {
            // A non-fill has no solver: mutate the order instead.
            if (nonFill) orderId ^= noise;
            else solver ^= noise;
        } else if (field == 1) {
            orderId ^= noise;
        } else if (field == 2) {
            timestamp ^= noise32;
        } else if (field == 3) {
            output.token ^= noise;
        } else if (field == 4) {
            output.amount ^= uint256(noise);
        } else if (field == 5) {
            output.recipient ^= noise;
        } else if (field == 6) {
            uint256 at = uint256(noise) % 64;
            output.context[at] = output.context[at] ^ bytes1(uint8(uint256(noise) >> 8) | 1);
        } else if (field == 7) {
            chainId ^= uint256(noise);
        } else if (field == 8) {
            remoteOracle ^= noise;
        } else {
            application ^= noise;
        }

        bytes32 dataHash =
            nonFill ? _notFilledHash(orderId, timestamp, output) : _fillHash(solver, orderId, timestamp, output);
        _assertProven(chainId, remoteOracle, application, dataHash, false);
    }

    function test_reveal_attests_no_other_timestamp() external {
        MandateOutput memory output = _output();
        _reveal(DEADLINE);

        _assertProven(_fillHash(FILLER, ORDER_ID, DEADLINE, output), true);
        _assertProven(_fillHash(FILLER, ORDER_ID, DEADLINE - 1, output), false);
        _assertProven(_fillHash(FILLER, ORDER_ID, DEADLINE + 1, output), false);
        _assertProven(_fillHash(FILLER, ORDER_ID, START, output), false);
        // The fill is no non-fill.
        _assertProven(_notFilledHash(ORDER_ID, DEADLINE, output), false);
    }

    function test_reveal_revert_wrong_secret(
        bytes32 secret
    ) external {
        vm.assume(secret != SECRET);
        vm.expectRevert(HashlockOracle.WrongSecret.selector);
        oracle.reveal(ORDER_ID, _output(), secret, DEADLINE);
        assertEq(_revealedAt(), 0);
    }

    function test_reveal_revert_reversed_secret() external {
        assertTrue(_reverse(SECRET) != SECRET);
        vm.expectRevert(HashlockOracle.WrongSecret.selector);
        oracle.reveal(ORDER_ID, _output(), _reverse(SECRET), DEADLINE);

        // Nor is the secret the preimage of the hash of its reversed bytes.
        MandateOutput memory output = _output(_hashlock(_reverse(SECRET)), FILLER);
        vm.expectRevert(HashlockOracle.WrongSecret.selector);
        oracle.reveal(ORDER_ID, output, SECRET, DEADLINE);
    }

    function test_reveal_revert_hashlock_of_hex_text() external {
        MandateOutput memory output = _output(sha256(bytes(vm.toString(SECRET))), FILLER);
        vm.expectRevert(HashlockOracle.WrongSecret.selector);
        oracle.reveal(ORDER_ID, output, SECRET, DEADLINE);
    }

    function test_reveal_revert_keccak_hashlock() external {
        MandateOutput memory output = _output(keccak256(abi.encodePacked(SECRET)), FILLER);
        vm.expectRevert(HashlockOracle.WrongSecret.selector);
        oracle.reveal(ORDER_ID, output, SECRET, DEADLINE);
    }

    function test_reveal_revert_wrong_chain(
        uint256 chainId
    ) external {
        vm.assume(chainId != block.chainid);
        MandateOutput memory output = _output();
        output.chainId = chainId;
        vm.expectRevert(abi.encodeWithSelector(OutputVerificationLib.WrongChain.selector, chainId, block.chainid));
        oracle.reveal(ORDER_ID, output, SECRET, DEADLINE);
    }

    function test_reveal_revert_wrong_settler(
        bytes32 settler
    ) external {
        vm.assume(settler != self);
        MandateOutput memory output = _output();
        output.settler = settler;
        vm.expectRevert(abi.encodeWithSelector(OutputVerificationLib.WrongOutputSettler.selector, self, settler));
        oracle.reveal(ORDER_ID, output, SECRET, DEADLINE);
    }

    function test_reveal_revert_wrong_oracle(
        bytes32 outputOracle
    ) external {
        vm.assume(outputOracle != self);
        MandateOutput memory output = _output();
        output.oracle = outputOracle;
        vm.expectRevert(abi.encodeWithSelector(OutputVerificationLib.WrongOutputOracle.selector, self, outputOracle));
        oracle.reveal(ORDER_ID, output, SECRET, DEADLINE);
    }

    function test_reveal_revert_dirty_settler_and_oracle(
        uint96 dirt
    ) external {
        vm.assume(dirt != 0);
        bytes32 dirty = self | bytes32(uint256(dirt) << 160);

        MandateOutput memory output = _output();
        output.settler = dirty;
        vm.expectRevert(abi.encodeWithSelector(OutputVerificationLib.WrongOutputSettler.selector, self, dirty));
        oracle.reveal(ORDER_ID, output, SECRET, DEADLINE);

        output = _output();
        output.oracle = dirty;
        vm.expectRevert(abi.encodeWithSelector(OutputVerificationLib.WrongOutputOracle.selector, self, dirty));
        oracle.reveal(ORDER_ID, output, SECRET, DEADLINE);
    }

    function test_reveal_revert_callback_data() external {
        MandateOutput memory output = _output();
        output.callbackData = hex"00";
        vm.expectRevert(HashlockOracle.CallbackNotSupported.selector);
        oracle.reveal(ORDER_ID, output, SECRET, DEADLINE);
    }

    function test_reveal_revert_context_length() external {
        uint256[4] memory lengths = [uint256(0), 63, 65, 96];
        bytes memory full = abi.encodePacked(hashlock, FILLER, bytes32(0));
        for (uint256 i; i < lengths.length; ++i) {
            MandateOutput memory output = _output();
            bytes memory context = new bytes(lengths[i]);
            for (uint256 j; j < lengths[i]; ++j) {
                context[j] = full[j];
            }
            output.context = context;
            vm.expectRevert(abi.encodeWithSelector(HashlockOracle.ContextLength.selector, lengths[i]));
            oracle.reveal(ORDER_ID, output, SECRET, DEADLINE);
        }
    }

    function test_reveal_at_fill_deadline() external {
        vm.warp(DEADLINE);
        _reveal(DEADLINE);
        assertEq(_revealedAt(), DEADLINE);
        assertTrue(_fillProven(ORDER_ID, DEADLINE, _output()));
    }

    function test_reveal_revert_after_fill_deadline() external {
        vm.warp(DEADLINE + 1);
        vm.expectRevert(HashlockOracle.FillDeadlinePassed.selector);
        _reveal(DEADLINE);
        assertEq(_revealedAt(), 0);
    }

    function test_reveal_revert_at_time_zero() external {
        vm.warp(0);
        vm.recordLogs();
        vm.expectRevert(HashlockOracle.FillDeadlinePassed.selector);
        _reveal(DEADLINE);
        assertEq(_oracleLogs().length, 0);
        assertEq(_revealedAt(), 0);
        assertFalse(_fillProven(ORDER_ID, DEADLINE, _output()));
    }

    function test_reveal_again_same_deadline_changes_nothing() external {
        _reveal(DEADLINE);
        vm.warp(START + 10);

        vm.record();
        vm.recordLogs();
        _reveal(DEADLINE);
        assertEq(_oracleLogs().length, 0);
        (, bytes32[] memory writes) = vm.accesses(address(oracle));
        assertEq(writes.length, 0);

        assertEq(_revealedAt(), START);
        _assertProven(_fillHash(FILLER, ORDER_ID, DEADLINE, _output()), true);
    }

    function test_reveal_again_later_deadline_attests_another_fill() external {
        MandateOutput memory output = _output();
        _reveal(DEADLINE);
        uint32 later = DEADLINE + 1 days;
        vm.warp(DEADLINE + 1);

        vm.recordLogs();
        vm.expectEmit(address(oracle));
        emit OutputFilled(ORDER_ID, FILLER, later, output, output.amount);
        _reveal(later);
        Vm.Log[] memory logs = _oracleLogs();
        assertEq(logs.length, 1);
        assertEq(logs[0].topics[0], OutputFilled.selector);

        assertEq(_revealedAt(), START);
        assertTrue(_fillProven(ORDER_ID, DEADLINE, output));
        assertTrue(_fillProven(ORDER_ID, later, output));
    }

    function test_reveal_again_revert_deadline_before_reveal() external {
        vm.warp(START + 100);
        _reveal(DEADLINE);
        vm.expectRevert(HashlockOracle.FillDeadlinePassed.selector);
        _reveal(START + 99);
        assertFalse(_fillProven(ORDER_ID, START + 99, _output()));
    }

    function test_reveal_again_deadline_at_reveal() external {
        vm.warp(START + 100);
        _reveal(DEADLINE);
        vm.warp(DEADLINE + 1);
        _reveal(START + 100);
        assertTrue(_fillProven(ORDER_ID, START + 100, _output()));
    }

    /// @notice A fill revealed with a later deadline than the order's can still be attested for the order's own
    /// deadline once it has passed.
    function test_reveal_recovers_fill_for_earlier_deadline(
        uint32 t,
        uint32 t0,
        uint32 t1
    ) external {
        t = uint32(_bound(t, 1, type(uint32).max - 2));
        t0 = uint32(_bound(t0, t, type(uint32).max - 1));
        t1 = uint32(_bound(t1, t0 + 1, type(uint32).max));
        MandateOutput memory output = _output();

        vm.warp(t);
        _reveal(t1);
        vm.warp(uint256(t0) + 1);

        vm.expectEmit(address(oracle));
        emit OutputFilled(ORDER_ID, FILLER, t0, output, output.amount);
        _reveal(t0);
        assertTrue(_fillProven(ORDER_ID, t0, output));
        assertTrue(_fillProven(ORDER_ID, t1, output));
        assertEq(_revealedAt(), t);
    }

    function test_reveal_by_anyone_credits_the_filler(
        address caller
    ) external {
        bytes32 callerId = bytes32(uint256(uint160(caller)));
        vm.assume(callerId != FILLER);
        MandateOutput memory output = _output();

        vm.prank(caller);
        _reveal(DEADLINE);

        assertTrue(_fillProven(ORDER_ID, DEADLINE, output));
        assertFalse(_proven(_fillHash(callerId, ORDER_ID, DEADLINE, output)));
    }

    function test_reveal_max_fill_deadline() external {
        vm.warp(type(uint32).max);
        _reveal(type(uint32).max);
        assertEq(_revealedAt(), type(uint32).max);
        _assertProven(_fillHash(FILLER, ORDER_ID, type(uint32).max, _output()), true);
    }

    function test_reveal_succeeds_iff_revealed_by_fill_deadline(
        uint256 time,
        uint32 fillDeadline
    ) external {
        time = _bound(time, 0, type(uint40).max);
        vm.warp(time);

        bool expected = time != 0 && time <= fillDeadline;
        if (!expected) vm.expectRevert(HashlockOracle.FillDeadlinePassed.selector);
        _reveal(fillDeadline);

        assertEq(_revealedAt(), expected ? time : 0);
        assertEq(_fillProven(ORDER_ID, fillDeadline, _output()), expected);
    }

    function test_reveal_orders_are_independent() external {
        bytes32 otherOrderId = keccak256("otherOrderId");
        MandateOutput memory output = _output();

        _reveal(DEADLINE);
        assertEq(oracle.revealedAt(otherOrderId, _outputHash(output)), 0);
        assertFalse(_fillProven(otherOrderId, DEADLINE, output));

        // The other order can still be refunded although it has the same hashlock.
        vm.warp(DEADLINE + 1);
        oracle.attestNotFilled(otherOrderId, output, DEADLINE);
        assertTrue(_notFilledProven(otherOrderId, DEADLINE, output));

        // Its secret is public now, but a reveal for its own deadline is late.
        vm.expectRevert(HashlockOracle.FillDeadlinePassed.selector);
        oracle.reveal(otherOrderId, output, SECRET, DEADLINE);

        oracle.reveal(otherOrderId, output, SECRET, DEADLINE + 1 hours);
        assertEq(oracle.revealedAt(otherOrderId, _outputHash(output)), DEADLINE + 1);
        assertEq(_revealedAt(), START);
    }

    // --- Non-fill --- //

    function test_attest_not_filled_revert_wrong_chain(
        uint256 chainId
    ) external {
        vm.assume(chainId != block.chainid);
        vm.warp(DEADLINE + 1);
        MandateOutput memory output = _output();
        output.chainId = chainId;
        vm.expectRevert(abi.encodeWithSelector(OutputVerificationLib.WrongChain.selector, chainId, block.chainid));
        oracle.attestNotFilled(ORDER_ID, output, DEADLINE);
    }

    function test_attest_not_filled_revert_wrong_settler(
        bytes32 settler
    ) external {
        vm.assume(settler != self);
        vm.warp(DEADLINE + 1);
        MandateOutput memory output = _output();
        output.settler = settler;
        vm.expectRevert(abi.encodeWithSelector(OutputVerificationLib.WrongOutputSettler.selector, self, settler));
        oracle.attestNotFilled(ORDER_ID, output, DEADLINE);
    }

    function test_attest_not_filled_revert_wrong_oracle(
        bytes32 outputOracle
    ) external {
        vm.assume(outputOracle != self);
        vm.warp(DEADLINE + 1);
        MandateOutput memory output = _output();
        output.oracle = outputOracle;
        vm.expectRevert(abi.encodeWithSelector(OutputVerificationLib.WrongOutputOracle.selector, self, outputOracle));
        oracle.attestNotFilled(ORDER_ID, output, DEADLINE);
    }

    function test_attest_not_filled_revert_dirty_settler_and_oracle(
        uint96 dirt
    ) external {
        vm.assume(dirt != 0);
        vm.warp(DEADLINE + 1);
        bytes32 dirty = self | bytes32(uint256(dirt) << 160);

        MandateOutput memory output = _output();
        output.settler = dirty;
        vm.expectRevert(abi.encodeWithSelector(OutputVerificationLib.WrongOutputSettler.selector, self, dirty));
        oracle.attestNotFilled(ORDER_ID, output, DEADLINE);

        output = _output();
        output.oracle = dirty;
        vm.expectRevert(abi.encodeWithSelector(OutputVerificationLib.WrongOutputOracle.selector, self, dirty));
        oracle.attestNotFilled(ORDER_ID, output, DEADLINE);
    }

    function test_attest_not_filled_revert_callback_data() external {
        vm.warp(DEADLINE + 1);
        MandateOutput memory output = _output();
        output.callbackData = hex"00";
        vm.expectRevert(HashlockOracle.CallbackNotSupported.selector);
        oracle.attestNotFilled(ORDER_ID, output, DEADLINE);
    }

    function test_attest_not_filled_revert_context_length() external {
        vm.warp(DEADLINE + 1);
        uint256[4] memory lengths = [uint256(0), 63, 65, 96];
        for (uint256 i; i < lengths.length; ++i) {
            MandateOutput memory output = _output();
            output.context = new bytes(lengths[i]);
            vm.expectRevert(abi.encodeWithSelector(HashlockOracle.ContextLength.selector, lengths[i]));
            oracle.attestNotFilled(ORDER_ID, output, DEADLINE);
        }
    }

    function test_attest_not_filled_revert_at_fill_deadline() external {
        vm.warp(DEADLINE);
        vm.expectRevert(HashlockOracle.FillDeadlineNotPassed.selector);
        oracle.attestNotFilled(ORDER_ID, _output(), DEADLINE);
    }

    function test_attest_not_filled_after_fill_deadline() external {
        MandateOutput memory output = _output();
        vm.warp(DEADLINE + 1);

        vm.recordLogs();
        vm.expectEmit(address(oracle));
        emit OutputNotFilled(ORDER_ID, output, DEADLINE);
        oracle.attestNotFilled(ORDER_ID, output, DEADLINE);
        assertEq(_oracleLogs().length, 1);

        _assertProven(_notFilledHash(ORDER_ID, DEADLINE, output), true);
        _assertProven(_fillHash(FILLER, ORDER_ID, DEADLINE, output), false);

        // A second identical call changes nothing.
        vm.record();
        oracle.attestNotFilled(ORDER_ID, output, DEADLINE);
        assertEq(_oracleLogs().length, 0);
        (, bytes32[] memory writes) = vm.accesses(address(oracle));
        assertEq(writes.length, 0);
        _assertProven(_notFilledHash(ORDER_ID, DEADLINE, output), true);
    }

    function test_attest_not_filled_revert_already_filled(
        uint32 fillDeadline
    ) external {
        vm.warp(START + 100);
        _reveal(DEADLINE);
        vm.warp(DEADLINE + 1 days);
        fillDeadline = uint32(_bound(fillDeadline, START + 100, DEADLINE + 1 days - 1));

        vm.expectRevert(HashlockOracle.AlreadyFilled.selector);
        oracle.attestNotFilled(ORDER_ID, _output(), fillDeadline);
        assertFalse(_notFilledProven(ORDER_ID, fillDeadline, _output()));
    }

    /// @notice A non-fill can be attested for a deadline before the reveal. It is inert for the order's real
    /// deadline, whose fill stays attested.
    function test_attest_not_filled_for_deadline_before_reveal(
        uint32 fillDeadline
    ) external {
        MandateOutput memory output = _output();
        vm.warp(START + 100);
        _reveal(DEADLINE);
        vm.warp(DEADLINE + 1);
        fillDeadline = uint32(_bound(fillDeadline, 0, START + 99));

        oracle.attestNotFilled(ORDER_ID, output, fillDeadline);
        assertTrue(_notFilledProven(ORDER_ID, fillDeadline, output));
        assertFalse(_notFilledProven(ORDER_ID, DEADLINE, output));
        assertTrue(_fillProven(ORDER_ID, DEADLINE, output));
        assertFalse(_fillProven(ORDER_ID, fillDeadline, output));
    }

    function test_reveal_after_non_fill_only_for_later_deadline() external {
        MandateOutput memory output = _output();
        vm.warp(DEADLINE + 1);
        oracle.attestNotFilled(ORDER_ID, output, DEADLINE);

        vm.expectRevert(HashlockOracle.FillDeadlinePassed.selector);
        _reveal(DEADLINE);

        uint32 later = DEADLINE + 1 hours;
        _reveal(later);
        assertEq(_revealedAt(), DEADLINE + 1);

        assertTrue(_notFilledProven(ORDER_ID, DEADLINE, output));
        assertFalse(_fillProven(ORDER_ID, DEADLINE, output));
        assertTrue(_fillProven(ORDER_ID, later, output));
        assertFalse(_notFilledProven(ORDER_ID, later, output));

        // The non-fill for the later deadline is refused once that deadline passed.
        vm.warp(later + 1);
        vm.expectRevert(HashlockOracle.AlreadyFilled.selector);
        oracle.attestNotFilled(ORDER_ID, output, later);
    }

    function test_attest_not_filled_writes_only_the_attestation() external {
        vm.warp(DEADLINE + 1);
        vm.record();
        oracle.attestNotFilled(ORDER_ID, _output(), DEADLINE);
        (, bytes32[] memory writes) = vm.accesses(address(oracle));
        assertEq(writes.length, 1);
        assertEq(_revealedAt(), 0);
    }

    function test_attest_not_filled_after_last_uint32_time() external {
        uint32 fillDeadline = type(uint32).max;
        vm.warp(uint256(type(uint32).max) + 1);

        oracle.attestNotFilled(ORDER_ID, _output(), fillDeadline);
        _assertProven(_notFilledHash(ORDER_ID, fillDeadline, _output()), true);

        vm.expectRevert(HashlockOracle.FillDeadlinePassed.selector);
        _reveal(fillDeadline);
        assertEq(_revealedAt(), 0);
    }

    function test_attest_not_filled_succeeds_iff_not_revealed_by_deadline(
        bool revealed,
        uint256 revealTime,
        uint32 fillDeadline,
        uint256 time
    ) external {
        revealTime = _bound(revealTime, 1, type(uint32).max);
        if (revealed) {
            vm.warp(revealTime);
            _reveal(type(uint32).max);
        }
        time = _bound(time, revealed ? revealTime : 0, type(uint40).max);
        vm.warp(time);

        bool expected = time > fillDeadline && (!revealed || revealTime > fillDeadline);
        if (time <= fillDeadline) vm.expectRevert(HashlockOracle.FillDeadlineNotPassed.selector);
        else if (!expected) vm.expectRevert(HashlockOracle.AlreadyFilled.selector);
        oracle.attestNotFilled(ORDER_ID, _output(), fillDeadline);

        assertEq(_notFilledProven(ORDER_ID, fillDeadline, _output()), expected);
        assertEq(_revealedAt(), revealed ? revealTime : 0);
    }

    // --- Core property --- //

    /// @notice After any 2 actions, no deadline has a non-fill together with a fill for a time at or before it.
    function test_no_fill_by_deadline_and_non_fill_for_it(
        bool firstIsReveal,
        bool secondIsReveal,
        uint256 t1,
        uint256 dt,
        uint256 d1,
        uint256 d2
    ) external {
        t1 = _bound(t1, 0, 20);
        uint256 t2 = t1 + _bound(dt, 0, 20);
        uint32[2] memory deadlines = [uint32(_bound(d1, 0, 40)), uint32(_bound(d2, 0, 40))];

        // The model: the time of the first reveal, 0 if none.
        uint256 modelRevealedAt;
        uint256[2] memory times = [t1, t2];
        bool[2] memory isReveal = [firstIsReveal, secondIsReveal];
        for (uint256 k; k < 2; ++k) {
            vm.warp(times[k]);
            uint32 d = deadlines[k];
            bool expected;
            if (isReveal[k]) {
                expected = modelRevealedAt == 0 ? times[k] != 0 && times[k] <= d : modelRevealedAt <= d;
                assertEq(_tryReveal(d), expected, "reveal outcome");
                if (expected && modelRevealedAt == 0) modelRevealedAt = times[k];
            } else {
                expected = times[k] > d && (modelRevealedAt == 0 || modelRevealedAt > d);
                assertEq(_tryAttestNotFilled(d), expected, "non-fill outcome");
            }
        }
        assertEq(_revealedAt(), modelRevealedAt);

        MandateOutput memory output = _output();
        uint32 revealed = _revealedAt();
        for (uint256 i; i < 2; ++i) {
            bool filled = _fillProven(ORDER_ID, deadlines[i], output);
            if (filled) assertLe(revealed, deadlines[i]);
            if (filled) assertGt(revealed, 0);
            for (uint256 j; j < 2; ++j) {
                if (filled && _notFilledProven(ORDER_ID, deadlines[j], output)) {
                    assertGt(deadlines[i], deadlines[j]);
                }
            }
        }
    }

    // --- Gas --- //

    /// forge-config: default.isolate = true
    function test_reveal_gas() external {
        _reveal(DEADLINE);
        vm.snapshotGasLastCall("oracle", "hashlockReveal");
    }

    /// @dev A second reveal that attests the fill for another deadline.
    /// forge-config: default.isolate = true
    function test_reveal_again_gas() external {
        _reveal(DEADLINE);
        vm.warp(DEADLINE + 1);
        _reveal(DEADLINE + 1 hours);
        vm.snapshotGasLastCall("oracle", "hashlockRevealAgain");
    }

    /// @dev A second reveal for the same deadline: it attests nothing new and changes nothing.
    /// forge-config: default.isolate = true
    function test_reveal_noop_gas() external {
        _reveal(DEADLINE);
        vm.warp(START + 10);
        _reveal(DEADLINE);
        vm.snapshotGasLastCall("oracle", "hashlockRevealNoop");
    }

    /// forge-config: default.isolate = true
    function test_attest_not_filled_gas() external {
        vm.warp(DEADLINE + 1);
        oracle.attestNotFilled(ORDER_ID, _output(), DEADLINE);
        vm.snapshotGasLastCall("oracle", "hashlockAttestNotFilled");
    }
}
