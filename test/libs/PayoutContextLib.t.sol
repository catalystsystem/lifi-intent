// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Test } from "forge-std/Test.sol";

import { PayoutContextLib } from "../../src/libs/PayoutContextLib.sol";

contract PayoutContextLibHarness {
    function decode(
        bytes calldata context
    )
        external
        pure
        returns (bytes32 payoutRecipient, uint128 bond, bool purchasable, bytes32 beneficiary, uint32 slashTime)
    {
        return PayoutContextLib.decode(context);
    }

    function isPayoutContext(
        bytes calldata context
    ) external pure returns (bool) {
        return PayoutContextLib.isPayoutContext(context);
    }
}

contract PayoutContextLibTest is Test {
    PayoutContextLibHarness lib;

    bytes32 constant RECIPIENT = bytes32(uint256(uint160(0x1111111111111111111111111111111111111111)));
    bytes32 constant BENEFICIARY = bytes32(uint256(uint160(0x2222222222222222222222222222222222222222)));

    /// @dev Shared vectors of STRUCTURE.md "Bitcoin payout orders".
    bytes constant VECTOR_NO_BOND_PURCHASABLE =
        hex"b100000000000000000000000011111111111111111111111111111111111111110000000000000000000000000000000001000000000000000000000000000000000000000000000000000000000000000000000000";
    bytes constant VECTOR_BOND_NOT_PURCHASABLE =
        hex"b10000000000000000000000001111111111111111111111111111111111111111000000000000000000000000000f42400000000000000000000000000022222222222222222222222222222222222222226955b900";

    function setUp() public {
        lib = new PayoutContextLibHarness();
    }

    function test_vector_no_bond_purchasable() external view {
        assertEq(VECTOR_NO_BOND_PURCHASABLE.length, 86);
        assertEq(PayoutContextLib.encode(RECIPIENT, 0, 1, bytes32(0), 0), VECTOR_NO_BOND_PURCHASABLE);

        (bytes32 payoutRecipient, uint128 bond, bool purchasable, bytes32 beneficiary, uint32 slashTime) =
            lib.decode(VECTOR_NO_BOND_PURCHASABLE);
        assertEq(payoutRecipient, RECIPIENT);
        assertEq(bond, 0);
        assertTrue(purchasable);
        assertEq(beneficiary, bytes32(0));
        assertEq(slashTime, 0);
    }

    function test_vector_bond_not_purchasable() external view {
        assertEq(VECTOR_BOND_NOT_PURCHASABLE.length, 86);
        assertEq(
            PayoutContextLib.encode(RECIPIENT, 1_000_000, 0, BENEFICIARY, 1_767_225_600), VECTOR_BOND_NOT_PURCHASABLE
        );

        (bytes32 payoutRecipient, uint128 bond, bool purchasable, bytes32 beneficiary, uint32 slashTime) =
            lib.decode(VECTOR_BOND_NOT_PURCHASABLE);
        assertEq(payoutRecipient, RECIPIENT);
        assertEq(bond, 1_000_000);
        assertFalse(purchasable);
        assertEq(beneficiary, BENEFICIARY);
        assertEq(slashTime, 1_767_225_600);
    }

    /// forge-config: default.fuzz.runs = 1000
    function test_decode_roundtrip(
        address payoutRecipient,
        uint128 bond,
        bool purchasable,
        address beneficiary,
        uint32 slashTime
    ) external view {
        vm.assume(payoutRecipient != address(0));
        if (bond == 0) {
            beneficiary = address(0);
            slashTime = 0;
        } else {
            vm.assume(beneficiary != address(0));
            vm.assume(slashTime != 0);
        }
        bytes memory context = PayoutContextLib.encode(
            bytes32(uint256(uint160(payoutRecipient))),
            bond,
            purchasable ? 1 : 0,
            bytes32(uint256(uint160(beneficiary))),
            slashTime
        );

        (bytes32 r, uint128 b, bool p, bytes32 f, uint32 s) = lib.decode(context);
        assertEq(r, bytes32(uint256(uint160(payoutRecipient))));
        assertEq(b, bond);
        assertEq(p, purchasable);
        assertEq(f, bytes32(uint256(uint160(beneficiary))));
        assertEq(s, slashTime);
    }

    function test_isPayoutContext() external view {
        assertTrue(lib.isPayoutContext(VECTOR_NO_BOND_PURCHASABLE));
        assertTrue(lib.isPayoutContext(hex"b1"));
        assertFalse(lib.isPayoutContext(hex""));
        assertFalse(lib.isPayoutContext(hex"00"));
        assertFalse(lib.isPayoutContext(hex"e0"));
    }

    function test_revert_wrong_length() external {
        bytes memory context = VECTOR_NO_BOND_PURCHASABLE;
        vm.expectRevert(PayoutContextLib.NotPayoutContext.selector);
        lib.decode(bytes.concat(context, hex"00"));

        assembly ("memory-safe") {
            mstore(context, 85)
        }
        vm.expectRevert(PayoutContextLib.NotPayoutContext.selector);
        lib.decode(context);

        vm.expectRevert(PayoutContextLib.NotPayoutContext.selector);
        lib.decode(hex"");
    }

    function test_revert_wrong_tag(
        bytes1 tag
    ) external {
        vm.assume(tag != 0xb1);
        bytes memory context = VECTOR_NO_BOND_PURCHASABLE;
        context[0] = tag;
        vm.expectRevert(PayoutContextLib.NotPayoutContext.selector);
        lib.decode(context);
    }

    function test_revert_zero_recipient() external {
        bytes memory context = PayoutContextLib.encode(bytes32(0), 0, 0, bytes32(0), 0);
        vm.expectRevert(abi.encodeWithSelector(PayoutContextLib.InvalidPayoutAddress.selector, bytes32(0)));
        lib.decode(context);
    }

    function test_revert_dirty_recipient(
        uint96 dirt
    ) external {
        vm.assume(dirt != 0);
        bytes32 dirty = bytes32((uint256(dirt) << 160) | uint256(RECIPIENT));
        bytes memory context = PayoutContextLib.encode(dirty, 0, 0, bytes32(0), 0);
        vm.expectRevert(abi.encodeWithSelector(PayoutContextLib.InvalidPayoutAddress.selector, dirty));
        lib.decode(context);
    }

    function test_revert_unknown_flags(
        uint8 flags
    ) external {
        vm.assume(flags > 1);
        bytes memory context = PayoutContextLib.encode(RECIPIENT, 0, flags, bytes32(0), 0);
        vm.expectRevert(abi.encodeWithSelector(PayoutContextLib.UnknownPayoutFlags.selector, flags));
        lib.decode(context);
    }

    function test_revert_bond_terms_without_bond() external {
        vm.expectRevert(PayoutContextLib.InvalidBondTerms.selector);
        lib.decode(PayoutContextLib.encode(RECIPIENT, 0, 0, BENEFICIARY, 0));

        vm.expectRevert(PayoutContextLib.InvalidBondTerms.selector);
        lib.decode(PayoutContextLib.encode(RECIPIENT, 0, 0, bytes32(0), 1));
    }

    function test_revert_bond_without_terms() external {
        vm.expectRevert(abi.encodeWithSelector(PayoutContextLib.InvalidPayoutAddress.selector, bytes32(0)));
        lib.decode(PayoutContextLib.encode(RECIPIENT, 1, 0, bytes32(0), 1));

        bytes32 dirty = bytes32((uint256(1) << 160) | uint256(BENEFICIARY));
        vm.expectRevert(abi.encodeWithSelector(PayoutContextLib.InvalidPayoutAddress.selector, dirty));
        lib.decode(PayoutContextLib.encode(RECIPIENT, 1, 0, dirty, 1));

        vm.expectRevert(PayoutContextLib.InvalidBondTerms.selector);
        lib.decode(PayoutContextLib.encode(RECIPIENT, 1, 0, BENEFICIARY, 0));
    }
}
