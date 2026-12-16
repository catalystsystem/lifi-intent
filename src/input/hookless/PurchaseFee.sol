// SPDX-License-Identifier: LGPL-3.0-only
pragma solidity ^0.8.26;

import { Ownable } from "solady/auth/Ownable.sol";

/**
 * @notice Purchase fee timelock
 * Allows for safely setting and changing a purchase fee through a built in time-lock. The purchase fee is the share of
 * an order's inputs a purchase pays the owner. The owner can only set it, bounded by MAX_PURCHASE_FEE.
 */
abstract contract PurchaseFee is Ownable {
    error PurchaseFeeTooHigh();
    error PurchaseFeeChangeNotReady();

    /**
     * @notice Purchase fee will be changed shortly.
     */
    event NextPurchaseFee(uint64 nextPurchaseFee, uint64 nextPurchaseFeeTime);

    /**
     * @notice Purchase fee changed. This fee is paid to the owner on purchases.
     */
    event PurchaseFeeChanged(uint64 oldPurchaseFee, uint64 newPurchaseFee);

    /**
     * @notice When a new purchase fee is set, when will it be applicable.
     * @dev Is used to prevent the owner from changing the fee mid-flight.
     */
    uint64 constant PURCHASE_FEE_CHANGE_DELAY = 7 days;
    /**
     * @dev Resolution of the purchase fee. Need to fit in uint64.
     */
    uint256 constant PURCHASE_FEE_DENOM = 10 ** 18;
    /**
     * @dev Max possible fee.
     */
    uint64 constant MAX_PURCHASE_FEE = 10 ** 18 * 0.01; // 1%

    /**
     * @notice Current applied purchase fee.
     */
    uint64 public purchaseFee = 0;
    /**
     * @notice Next purchase fee. Anyone can apply it with applyPurchaseFee from nextPurchaseFeeTime.
     */
    uint64 public nextPurchaseFee = 0;
    /**
     * @notice From when the next purchase fee can be applied. Is type(uint64).max when no change is scheduled.
     */
    uint64 public nextPurchaseFeeTime = type(uint64).max;

    /**
     * @notice Sets a new purchaseFee. Is applied after a call to applyPurchaseFee
     * @param _nextPurchaseFee New purchase fee. Is bounded by MAX_PURCHASE_FEE.
     */
    function setPurchaseFee(
        uint64 _nextPurchaseFee
    ) external onlyOwner {
        if (_nextPurchaseFee > MAX_PURCHASE_FEE) revert PurchaseFeeTooHigh();
        nextPurchaseFee = _nextPurchaseFee;
        nextPurchaseFeeTime = uint64(block.timestamp) + PURCHASE_FEE_CHANGE_DELAY;

        emit NextPurchaseFee(nextPurchaseFee, nextPurchaseFeeTime);
    }

    /**
     * @notice Applies a scheduled purchase fee change.
     */
    function applyPurchaseFee() external {
        if (block.timestamp < nextPurchaseFeeTime) revert PurchaseFeeChangeNotReady();
        // Load the previous purchase fee.
        uint64 oldPurchaseFee = purchaseFee;
        // Set the next purchaseFee.
        purchaseFee = nextPurchaseFee;
        // Ensure this function can't be called again.
        nextPurchaseFeeTime = type(uint64).max;

        // Emit associated event.
        emit PurchaseFeeChanged(oldPurchaseFee, nextPurchaseFee);
    }

    /**
     * @notice Helper function to compute the fee.
     * @param amount To compute fee of.
     * @param fee Fee to subtract from amount. Is percentage and PURCHASE_FEE_DENOM based.
     * @return amountFee Fee
     */
    function _calcFee(
        uint256 amount,
        uint256 fee
    ) internal pure returns (uint256 amountFee) {
        unchecked {
            // Check if amount * fee overflows. If it does, don't take the fee.
            if (fee == 0 || amount >= type(uint256).max / fee) return amountFee = 0;
            // The above check ensures that amount * fee < type(uint256).max.
            // amount >= amount * fee / PURCHASE_FEE_DENOM since fee < PURCHASE_FEE_DENOM
            return amountFee = (amount * fee) / PURCHASE_FEE_DENOM;
        }
    }
}
