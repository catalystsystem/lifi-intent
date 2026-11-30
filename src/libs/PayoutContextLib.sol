// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/**
 * @notice Decodes and validates the context of a Bitcoin payout output.
 * @dev A payout output is paid on Bitcoin by a user who has no key on the input chain. The context fixes who receives
 * the order's inputs, the bond backing the order and whether the order may be purchased.
 *
 * Layout (86 bytes):
 * PAYOUT_ORDER (1) | payoutRecipient (32) | bond (16) | flags (1) | beneficiary (32) | slashTime (4)
 *
 * - payoutRecipient: address on the input chain that receives the order's inputs.
 * - bond: amount of the oracle's collateral token. 0 is no bond.
 * - flags: FLAG_PURCHASABLE allows the order to be purchased. Every other bit has to be 0.
 * - beneficiary: address on the oracle's chain that receives a slashed bond.
 * - slashTime: timestamp after which the bond of an unproven order can be slashed.
 *
 * Without a bond, beneficiary and slashTime have to be 0. With a bond, neither can be. Both addresses are encoded as
 * identifiers: 12 zero bytes followed by the address.
 */
library PayoutContextLib {
    /// @dev The context is not 86 bytes or does not start with PAYOUT_ORDER.
    error NotPayoutContext();
    /// @dev An address is 0 or has dirty upper bytes.
    error InvalidPayoutAddress(bytes32 identifier);
    error UnknownPayoutFlags(uint8 flags);
    /// @dev beneficiary or slashTime is set without a bond, or slashTime is 0 with a bond.
    error InvalidBondTerms();

    bytes1 internal constant PAYOUT_ORDER = 0xb1;
    uint256 internal constant PAYOUT_CONTEXT_LENGTH = 86;
    uint8 internal constant FLAG_PURCHASABLE = 0x01;

    /**
     * @notice Whether a context claims to be a payout context. Does not validate the content.
     */
    function isPayoutContext(
        bytes calldata context
    ) internal pure returns (bool) {
        return context.length != 0 && bytes1(context) == PAYOUT_ORDER;
    }

    /**
     * @notice Decodes a payout context. Reverts unless the context is canonical.
     * @param context Output context.
     * @return payoutRecipient Identifier of the address that receives the order's inputs.
     * @return bond Amount of collateral backing the order.
     * @return purchasable Whether the order may be purchased.
     * @return beneficiary Identifier of the address that receives a slashed bond. 0 without a bond.
     * @return slashTime Timestamp after which the bond can be slashed. 0 without a bond.
     */
    function decode(
        bytes calldata context
    )
        internal
        pure
        returns (bytes32 payoutRecipient, uint128 bond, bool purchasable, bytes32 beneficiary, uint32 slashTime)
    {
        if (context.length != PAYOUT_CONTEXT_LENGTH || bytes1(context) != PAYOUT_ORDER) revert NotPayoutContext();

        uint8 flags;
        assembly ("memory-safe") {
            payoutRecipient := calldataload(add(context.offset, 0x01)) // bytes[1:33]
            bond := shr(128, calldataload(add(context.offset, 0x21))) // bytes[33:49]
            flags := shr(248, calldataload(add(context.offset, 0x31))) // bytes[49:50]
            beneficiary := calldataload(add(context.offset, 0x32)) // bytes[50:82]
            slashTime := shr(224, calldataload(add(context.offset, 0x52))) // bytes[82:86]
        }

        _validateAddress(payoutRecipient);
        if (flags & ~FLAG_PURCHASABLE != 0) revert UnknownPayoutFlags(flags);
        purchasable = flags & FLAG_PURCHASABLE != 0;

        if (bond == 0) {
            if (beneficiary != bytes32(0) || slashTime != 0) revert InvalidBondTerms();
        } else {
            _validateAddress(beneficiary);
            if (slashTime == 0) revert InvalidBondTerms();
        }
    }

    /**
     * @notice Encodes a payout context. Helper for solvers, scripts and tests; does not validate.
     */
    function encode(
        bytes32 payoutRecipient,
        uint128 bond,
        uint8 flags,
        bytes32 beneficiary,
        uint32 slashTime
    ) internal pure returns (bytes memory context) {
        return abi.encodePacked(PAYOUT_ORDER, payoutRecipient, bond, flags, beneficiary, slashTime);
    }

    function _validateAddress(
        bytes32 identifier
    ) private pure {
        if (identifier == bytes32(0) || uint256(identifier) >> 160 != 0) revert InvalidPayoutAddress(identifier);
    }
}
