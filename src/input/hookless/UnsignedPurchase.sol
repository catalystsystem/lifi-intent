// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IERC20 } from "openzeppelin/token/ERC20/IERC20.sol";
import { SafeERC20 } from "openzeppelin/token/ERC20/utils/SafeERC20.sol";
import { Math } from "openzeppelin/utils/math/Math.sol";
import { Ownable } from "solady/auth/Ownable.sol";

import { LibAddress } from "../../libs/LibAddress.sol";

/**
 * @title Unsigned Purchase
 * @notice Lets anyone buy a payout order: the purchaser pays the order's payout recipient its input less the purchase
 * fee and becomes the owner of the order, to be paid the full input once the order is finalised.
 * @dev Nobody signs a purchase. An order opts in through its payout context and the price is set by the contract: one
 * purchase fee for every purchaser and every order, whatever the state of the fill. It changes only when the owner's
 * scheduled fee is applied, which also reprices orders that are already open.
 *
 * The purchase fee is what the purchaser earns for carrying the risk that the order is not finalised: a purchaser
 * that buys such an order has no claim on anyone. An order can also be bought once it is proven, when a buyer can
 * finalise it at once, so a payout recipient that allows purchases should expect to be paid the input less the fee.
 *
 * The owner of the contract can only schedule the purchase fee, bounded by MAX_PURCHASE_FEE and delayed by
 * PURCHASE_FEE_CHANGE_DELAY. It has no power over any order or its funds.
 *
 * The integrating settler has to validate that the order exists, is unresolved and has not expired before calling
 * _purchase, and has to release the order to _orderOwner.
 */
abstract contract UnsignedPurchase is Ownable {
    using LibAddress for bytes32;

    error AlreadyPurchased();
    error InvalidPurchasePayment(uint256 expectedBalance, uint256 actualBalance);
    error InvalidPurchaser();
    error NotPurchasable();
    error PurchaseFeeBelowMinimum(uint64 purchaseFee, uint64 minFee);
    error PurchaseFeeChangeNotReady();
    error PurchaseFeeTooHigh();

    event NextPurchaseFee(uint64 nextPurchaseFee, uint64 nextPurchaseFeeTime);
    event OrderPurchased(bytes32 indexed orderId, bytes32 purchaser, uint256 paid);
    event PurchaseFeeChanged(uint64 oldPurchaseFee, uint64 newPurchaseFee);

    uint64 public constant PURCHASE_FEE_CHANGE_DELAY = 7 days;
    uint256 internal constant PURCHASE_FEE_DENOM = 10 ** 18;
    uint64 public constant MAX_PURCHASE_FEE = 10 ** 18 * 0.05; // 5%

    /// @notice Share of an order's input a purchaser keeps. Denominated in PURCHASE_FEE_DENOM.
    uint64 public purchaseFee;
    uint64 public nextPurchaseFee;
    uint64 public nextPurchaseFeeTime = type(uint64).max;

    /// @notice Purchaser of an order. 0 if the order has not been purchased.
    mapping(bytes32 orderId => bytes32 purchaser) public purchasers;

    constructor(
        address initialOwner,
        uint64 initialPurchaseFee
    ) {
        if (initialPurchaseFee > MAX_PURCHASE_FEE) revert PurchaseFeeTooHigh();
        _initializeOwner(initialOwner);
        purchaseFee = initialPurchaseFee;
    }

    // --- Purchase fee --- //

    /**
     * @notice Schedules a new purchase fee. Replaces a fee that has been scheduled but not applied.
     * @param _nextPurchaseFee New purchase fee. Is bounded by MAX_PURCHASE_FEE.
     */
    function setPurchaseFee(
        uint64 _nextPurchaseFee
    ) external onlyOwner {
        if (_nextPurchaseFee > MAX_PURCHASE_FEE) revert PurchaseFeeTooHigh();
        nextPurchaseFee = _nextPurchaseFee;
        nextPurchaseFeeTime = uint64(block.timestamp) + PURCHASE_FEE_CHANGE_DELAY;

        emit NextPurchaseFee(_nextPurchaseFee, nextPurchaseFeeTime);
    }

    /**
     * @notice Applies a scheduled purchase fee once its delay has passed. Anyone can call this function.
     */
    function applyPurchaseFee() external {
        if (block.timestamp < nextPurchaseFeeTime) revert PurchaseFeeChangeNotReady();
        uint64 oldPurchaseFee = purchaseFee;
        uint64 newPurchaseFee = nextPurchaseFee;
        purchaseFee = newPurchaseFee;
        // Ensure this function can't be called again.
        nextPurchaseFeeTime = type(uint64).max;

        emit PurchaseFeeChanged(oldPurchaseFee, newPurchaseFee);
    }

    // --- Purchase --- //

    /**
     * @notice The party an order is released to: its purchaser, or its payout recipient if it was not purchased.
     * @param orderId Identifier of the order.
     * @param payoutRecipient Payout recipient of the order's payout context.
     */
    function _orderOwner(
        bytes32 orderId,
        bytes32 payoutRecipient
    ) internal view returns (bytes32 orderOwner) {
        orderOwner = purchasers[orderId];
        if (orderOwner == bytes32(0)) orderOwner = payoutRecipient;
    }

    /**
     * @notice Registers the purchase of an order and pays its payout recipient from the caller.
     * @dev The purchase is registered before the token is called. The payout recipient has to receive the exact
     * payment: a token that takes a fee on transfer cannot be used to purchase.
     * @param orderId Identifier of the order.
     * @param token Token of the order's input.
     * @param amount Amount of the order's input.
     * @param payoutRecipient Payout recipient of the order's payout context.
     * @param purchasable Whether the order's payout context allows purchases.
     * @param purchaser Identifier of the new order owner. Only the rightmost 20 bytes are validated, the leftmost 12
     * bytes are left for the settler to interpret.
     * @param minFee Reverts if the purchase fee is lower, which protects the caller from a fee change landing first.
     */
    function _purchase(
        bytes32 orderId,
        address token,
        uint256 amount,
        bytes32 payoutRecipient,
        bool purchasable,
        bytes32 purchaser,
        uint64 minFee
    ) internal {
        if (!purchasable) revert NotPurchasable();
        if (purchaser.fromIdentifier() == address(0)) revert InvalidPurchaser();
        if (purchasers[orderId] != bytes32(0)) revert AlreadyPurchased();
        uint64 fee = purchaseFee;
        if (fee < minFee) revert PurchaseFeeBelowMinimum(fee, minFee);

        purchasers[orderId] = purchaser;

        // The fee is rounded down: the payout recipient is never paid less than its exact share.
        uint256 paid = amount - Math.mulDiv(amount, fee, PURCHASE_FEE_DENOM);
        address recipient = payoutRecipient.fromIdentifier();
        uint256 expectedBalance = IERC20(token).balanceOf(recipient) + paid;
        SafeERC20.safeTransferFrom(IERC20(token), msg.sender, recipient, paid);
        uint256 actualBalance = IERC20(token).balanceOf(recipient);
        if (actualBalance != expectedBalance) revert InvalidPurchasePayment(expectedBalance, actualBalance);

        emit OrderPurchased(orderId, purchaser, paid);
    }
}
