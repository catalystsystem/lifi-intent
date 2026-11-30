// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Test } from "forge-std/Test.sol";
import { Ownable } from "solady/auth/Ownable.sol";

import { UnsignedPurchase } from "../../../src/input/hookless/UnsignedPurchase.sol";

import { MockERC20 } from "../../mocks/MockERC20.sol";

contract UnsignedPurchaseHarness is UnsignedPurchase {
    constructor(
        address initialOwner,
        uint64 initialPurchaseFee
    ) UnsignedPurchase(initialOwner, initialPurchaseFee) { }

    function purchase(
        bytes32 orderId,
        address token,
        uint256 amount,
        bytes32 payoutRecipient,
        bool purchasable,
        bytes32 purchaser,
        uint64 minFee
    ) external {
        _purchase(orderId, token, amount, payoutRecipient, purchasable, purchaser, minFee);
    }

    function orderOwner(
        bytes32 orderId,
        bytes32 payoutRecipient
    ) external view returns (bytes32) {
        return _orderOwner(orderId, payoutRecipient);
    }
}

/// @dev Takes 1% of every transfer.
contract FeeOnTransferERC20 is MockERC20 {
    constructor() MockERC20("Fee", "FEE", 18) { }

    function transferFrom(
        address from,
        address to,
        uint256 amount
    ) public override returns (bool) {
        super.transferFrom(from, to, amount);
        _burn(to, amount / 100);
        return true;
    }
}

contract UnsignedPurchaseTest is Test {
    event NextPurchaseFee(uint64 nextPurchaseFee, uint64 nextPurchaseFeeTime);
    event OrderPurchased(bytes32 indexed orderId, bytes32 purchaser, uint256 paid);
    event PurchaseFeeChanged(uint64 oldPurchaseFee, uint64 newPurchaseFee);

    uint64 constant MAX_FEE = 0.05e18;
    uint64 constant FEE = 0.001e18; // 0.1%
    bytes32 constant ORDER_ID = keccak256("order");

    UnsignedPurchaseHarness settler;
    MockERC20 token;

    address admin = makeAddr("admin");
    address recipient = makeAddr("recipient");
    address buyer = makeAddr("buyer");
    bytes32 recipientId = bytes32(uint256(uint160(recipient)));
    bytes32 buyerId = bytes32(uint256(uint160(buyer)));

    function setUp() public {
        settler = new UnsignedPurchaseHarness(admin, FEE);
        token = new MockERC20("Mock", "MOCK", 18);
        vm.prank(buyer);
        token.approve(address(settler), type(uint256).max);
    }

    // --- Purchase fee --- //

    function test_constructor() external view {
        assertEq(settler.owner(), admin);
        assertEq(settler.purchaseFee(), FEE);
        assertEq(settler.nextPurchaseFeeTime(), type(uint64).max);
        assertEq(settler.MAX_PURCHASE_FEE(), MAX_FEE);
        assertEq(settler.PURCHASE_FEE_CHANGE_DELAY(), 7 days);
    }

    function test_constructor_revert_fee_above_max() external {
        new UnsignedPurchaseHarness(admin, MAX_FEE);

        vm.expectRevert(UnsignedPurchase.PurchaseFeeTooHigh.selector);
        new UnsignedPurchaseHarness(admin, MAX_FEE + 1);
    }

    function test_set_and_apply_purchase_fee(
        uint64 newFee
    ) external {
        newFee = uint64(bound(newFee, 0, MAX_FEE));

        vm.expectEmit();
        emit NextPurchaseFee(newFee, uint64(block.timestamp) + 7 days);
        vm.prank(admin);
        settler.setPurchaseFee(newFee);
        assertEq(settler.purchaseFee(), FEE);

        skip(7 days - 1);
        vm.expectRevert(UnsignedPurchase.PurchaseFeeChangeNotReady.selector);
        settler.applyPurchaseFee();

        skip(1);
        vm.expectEmit();
        emit PurchaseFeeChanged(FEE, newFee);
        vm.prank(makeAddr("anyone"));
        settler.applyPurchaseFee();
        assertEq(settler.purchaseFee(), newFee);

        // A fee is applied once.
        vm.expectRevert(UnsignedPurchase.PurchaseFeeChangeNotReady.selector);
        settler.applyPurchaseFee();
    }

    function test_set_purchase_fee_revert_above_max() external {
        vm.prank(admin);
        vm.expectRevert(UnsignedPurchase.PurchaseFeeTooHigh.selector);
        settler.setPurchaseFee(MAX_FEE + 1);
    }

    function test_set_purchase_fee_revert_not_owner(
        address caller
    ) external {
        vm.assume(caller != admin);
        vm.prank(caller);
        vm.expectRevert(Ownable.Unauthorized.selector);
        settler.setPurchaseFee(0);
    }

    function test_apply_purchase_fee_revert_nothing_scheduled() external {
        skip(365 days);
        vm.expectRevert(UnsignedPurchase.PurchaseFeeChangeNotReady.selector);
        settler.applyPurchaseFee();
    }

    function test_rescheduling_restarts_the_delay() external {
        vm.prank(admin);
        settler.setPurchaseFee(1);
        skip(6 days);
        vm.prank(admin);
        settler.setPurchaseFee(2);
        skip(6 days);

        vm.expectRevert(UnsignedPurchase.PurchaseFeeChangeNotReady.selector);
        settler.applyPurchaseFee();

        skip(1 days);
        settler.applyPurchaseFee();
        assertEq(settler.purchaseFee(), 2);
    }

    // --- Purchase --- //

    function test_purchase() external {
        uint256 amount = 1000e18;
        token.mint(buyer, amount);

        assertEq(settler.orderOwner(ORDER_ID, recipientId), recipientId);

        vm.expectEmit();
        emit OrderPurchased(ORDER_ID, buyerId, 999e18);
        vm.prank(buyer);
        settler.purchase(ORDER_ID, address(token), amount, recipientId, true, buyerId, FEE);

        assertEq(token.balanceOf(recipient), 999e18);
        assertEq(token.balanceOf(buyer), 1e18);
        assertEq(token.balanceOf(address(settler)), 0);
        assertEq(settler.purchasers(ORDER_ID), buyerId);
        assertEq(settler.orderOwner(ORDER_ID, recipientId), buyerId);
    }

    /// @dev The payout recipient is paid at least its exact share and at most 1 unit more.
    function test_purchase_payment_rounding(
        uint256 amount,
        uint64 fee
    ) external {
        fee = uint64(bound(fee, 0, MAX_FEE));
        settler = new UnsignedPurchaseHarness(admin, fee);
        vm.prank(buyer);
        token.approve(address(settler), type(uint256).max);
        token.mint(buyer, amount);

        vm.prank(buyer);
        settler.purchase(ORDER_ID, address(token), amount, recipientId, true, buyerId, 0);

        uint256 paid = token.balanceOf(recipient);
        assertEq(paid + token.balanceOf(buyer), amount);
        // The exact share is amount * (1 - fee). Its floor is amount less the fee rounded up.
        uint256 exactFloor = amount - _mulDivUp(amount, fee);
        assertGe(paid, exactFloor);
        assertLe(paid - exactFloor, 1);
        if (fee == 0) assertEq(paid, amount);
    }

    function test_purchase_keeps_purchaser_lock_tag() external {
        bytes32 taggedBuyer = bytes32((uint256(0xabcdef) << 160) | uint256(buyerId));
        token.mint(buyer, 1e18);

        vm.prank(buyer);
        settler.purchase(ORDER_ID, address(token), 1e18, recipientId, true, taggedBuyer, 0);
        assertEq(settler.orderOwner(ORDER_ID, recipientId), taggedBuyer);
    }

    function test_purchase_revert_not_purchasable() external {
        token.mint(buyer, 1e18);
        vm.prank(buyer);
        vm.expectRevert(UnsignedPurchase.NotPurchasable.selector);
        settler.purchase(ORDER_ID, address(token), 1e18, recipientId, false, buyerId, 0);
    }

    function test_purchase_revert_invalid_purchaser(
        uint96 lockTag
    ) external {
        token.mint(buyer, 1e18);
        vm.prank(buyer);
        vm.expectRevert(UnsignedPurchase.InvalidPurchaser.selector);
        settler.purchase(ORDER_ID, address(token), 1e18, recipientId, true, bytes32(uint256(lockTag) << 160), 0);
    }

    function test_purchase_revert_already_purchased() external {
        token.mint(buyer, 2e18);
        vm.startPrank(buyer);
        settler.purchase(ORDER_ID, address(token), 1e18, recipientId, true, buyerId, 0);

        vm.expectRevert(UnsignedPurchase.AlreadyPurchased.selector);
        settler.purchase(ORDER_ID, address(token), 1e18, recipientId, true, buyerId, 0);
        vm.stopPrank();
    }

    function test_purchase_revert_fee_below_minimum() external {
        token.mint(buyer, 1e18);
        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(UnsignedPurchase.PurchaseFeeBelowMinimum.selector, FEE, FEE + 1));
        settler.purchase(ORDER_ID, address(token), 1e18, recipientId, true, buyerId, FEE + 1);
    }

    /// @dev A fee change that lands before a purchase cannot make the purchaser pay more than it accepted.
    function test_purchase_min_fee_protects_against_fee_decrease() external {
        token.mint(buyer, 1e18);
        vm.prank(admin);
        settler.setPurchaseFee(0);
        skip(7 days);
        settler.applyPurchaseFee();

        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(UnsignedPurchase.PurchaseFeeBelowMinimum.selector, 0, FEE));
        settler.purchase(ORDER_ID, address(token), 1e18, recipientId, true, buyerId, FEE);
    }

    function test_purchase_revert_fee_on_transfer() external {
        FeeOnTransferERC20 feeToken = new FeeOnTransferERC20();
        feeToken.mint(buyer, 1000e18);
        vm.startPrank(buyer);
        feeToken.approve(address(settler), type(uint256).max);

        // 999e18 is paid, of which 1% never arrives.
        vm.expectRevert(
            abi.encodeWithSelector(UnsignedPurchase.InvalidPurchasePayment.selector, 999e18, 999e18 - 9.99e18)
        );
        settler.purchase(ORDER_ID, address(feeToken), 1000e18, recipientId, true, buyerId, 0);
        vm.stopPrank();
        assertEq(settler.purchasers(ORDER_ID), bytes32(0));
    }

    function test_purchase_revert_no_allowance() external {
        address poor = makeAddr("poor");
        vm.prank(poor);
        vm.expectRevert();
        settler.purchase(ORDER_ID, address(token), 1e18, recipientId, true, buyerId, 0);
        assertEq(settler.purchasers(ORDER_ID), bytes32(0));
    }

    function _mulDivUp(
        uint256 amount,
        uint256 fee
    ) internal pure returns (uint256 result) {
        // amount * fee / 1e18 rounded up, without overflowing: fee <= 5e16 < 1e18.
        uint256 whole = amount / 1e18;
        uint256 rest = amount % 1e18;
        result = whole * fee + (rest * fee + 1e18 - 1) / 1e18;
    }
}
