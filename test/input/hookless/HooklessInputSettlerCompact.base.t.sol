// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { InputSettlerBase } from "../../../src/input/InputSettlerBase.sol";
import { HooklessInputSettlerCompact } from "../../../src/input/hookless/HooklessInputSettlerCompact.sol";
import { MandateOutput } from "../../../src/input/types/MandateOutputType.sol";
import { StandardOrder } from "../../../src/input/types/StandardOrderType.sol";
import { PayoutContextLib } from "../../../src/libs/PayoutContextLib.sol";

import { MockERC20 } from "../../mocks/MockERC20.sol";
import { InputSettlerCompactTestBase } from "../compact/InputSettlerCompact.base.t.sol";

/// @dev The sponsor of a payout order is the solver. `solver` deposits and signs, `recipient` is the paying user's
/// address on this chain, `buyer` purchases and `caller` is unrelated to the order.
contract HooklessInputSettlerCompactTestBase is InputSettlerCompactTestBase {
    event Finalised(bytes32 indexed orderId, bytes32 solver, bytes32 destination);
    event OrderPurchased(bytes32 indexed orderId, bytes32 purchaser, uint256 paid);

    bytes32 constant BATCH_COMPACT_MANDATE_TYPEHASH = keccak256(
        "BatchCompact(address arbiter,address sponsor,uint256 nonce,uint256 expires,Lock[] commitments,Mandate mandate)Lock(bytes12 lockTag,address token,uint256 amount)Mandate(uint32 fillDeadline,address inputOracle,MandateOutput[] outputs)MandateOutput(bytes32 oracle,bytes32 settler,uint256 chainId,bytes32 token,uint256 amount,bytes32 recipient,bytes callbackData,bytes context)"
    );

    /// @dev 0xBC in the 20th byte from the right, then 1 confirmation and P2WPKH in the last 2 bytes.
    bytes32 constant BITCOIN_TOKEN = 0x000000000000000000000000BC00000000000000000000000000000000000103;

    uint64 constant FEE = 0.001e18; // 0.1%
    uint256 constant AMOUNT = 1000e18;
    uint256 constant PAID = 999e18;

    uint32 constant NOW = 1_700_000_000;
    uint32 constant FILL_DEADLINE = NOW + 1 hours;
    uint32 constant EXPIRES = NOW + 1 days;

    HooklessInputSettlerCompact hookless;

    address admin = makeAddr("admin");
    address recipient = makeAddr("payoutRecipient");
    address buyer = makeAddr("buyer");
    address caller = makeAddr("caller");
    bytes32 recipientId = bytes32(uint256(uint160(recipient)));
    bytes32 buyerId = bytes32(uint256(uint160(buyer)));

    function setUp() public virtual override {
        super.setUp();
        vm.warp(NOW);

        hookless = new HooklessInputSettlerCompact(address(theCompact), admin, FEE);

        vm.prank(buyer);
        token.approve(address(hookless), type(uint256).max);
    }

    // --- Orders --- //

    /// @dev Mints `amount` to `sponsor` and locks it in The Compact.
    function _deposit(
        address sponsor,
        address tkn,
        bytes12 lockTag,
        uint256 amount
    ) internal returns (uint256 tokenId) {
        MockERC20(tkn).mint(sponsor, amount);
        vm.startPrank(sponsor);
        MockERC20(tkn).approve(address(theCompact), amount);
        tokenId = theCompact.depositERC20(tkn, lockTag, amount, sponsor);
        vm.stopPrank();
    }

    function _deposit(
        uint256 amount
    ) internal returns (uint256 tokenId) {
        return _deposit(solver, address(token), alwaysOkAllocatorLockTag, amount);
    }

    function _context(
        uint8 flags
    ) internal view returns (bytes memory) {
        return PayoutContextLib.encode(recipientId, 0, flags, bytes32(0), 0);
    }

    function _order(
        uint256 tokenId,
        uint256 amount,
        bytes memory context
    ) internal view returns (StandardOrder memory order) {
        uint256[2][] memory inputs = new uint256[2][](1);
        inputs[0] = [tokenId, amount];
        MandateOutput[] memory outputs = new MandateOutput[](1);
        outputs[0] = MandateOutput({
            oracle: bytes32(uint256(uint160(alwaysYesOracle))),
            settler: bytes32(uint256(uint160(alwaysYesOracle))),
            chainId: block.chainid,
            token: BITCOIN_TOKEN,
            amount: 100_000,
            recipient: keccak256("bitcoin script"),
            callbackData: hex"",
            context: context
        });
        order = StandardOrder({
            user: solver,
            nonce: 0,
            originChainId: block.chainid,
            expires: EXPIRES,
            fillDeadline: FILL_DEADLINE,
            inputOracle: alwaysYesOracle,
            inputs: inputs,
            outputs: outputs
        });
    }

    /// @dev A funded order for AMOUNT of `token` that pays `recipient`.
    function _order(
        bool purchasable
    ) internal returns (StandardOrder memory order) {
        return _order(_deposit(AMOUNT), AMOUNT, _context(purchasable ? 1 : 0));
    }

    // --- Signatures --- //

    function _claimHash(
        StandardOrder memory order,
        address arbiter
    ) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                BATCH_COMPACT_MANDATE_TYPEHASH,
                arbiter,
                order.user,
                order.nonce,
                order.expires,
                getLockHash(order.inputs),
                witnessHash(order)
            )
        );
    }

    function _sign(
        StandardOrder memory order,
        uint256 privateKey,
        address arbiter
    ) internal view returns (bytes memory) {
        return getCompactBatchWitnessSignature(
            privateKey, arbiter, order.user, order.nonce, order.expires, order.inputs, witnessHash(order)
        );
    }

    /// @dev Signature of the order's sponsor `solver` for the hookless settler.
    function _sign(
        StandardOrder memory order
    ) internal view returns (bytes memory) {
        return _sign(order, solverPrivateKey, address(hookless));
    }

    function _signatures(
        StandardOrder memory order
    ) internal view returns (bytes memory) {
        return abi.encode(_sign(order), hex"");
    }

    function _solveParams(
        uint32 timestamp
    ) internal view returns (InputSettlerBase.SolveParams[] memory solveParams) {
        solveParams = new InputSettlerBase.SolveParams[](1);
        solveParams[0] = InputSettlerBase.SolveParams({ solver: recipientId, timestamp: timestamp });
    }

    // --- Actions --- //

    function _finalise(
        StandardOrder memory order,
        bytes32 destination
    ) internal {
        vm.prank(caller);
        hookless.finalise(order, _signatures(order), _solveParams(NOW), destination);
    }

    function _purchase(
        StandardOrder memory order,
        bytes32 purchaser
    ) internal {
        _purchase(order, purchaser, hex"");
    }

    /// @dev Purchases as `buyer`, who holds the whole input amount. Expects `err` if it is not empty.
    function _purchase(
        StandardOrder memory order,
        bytes32 purchaser,
        bytes memory err
    ) internal {
        token.mint(buyer, order.inputs[0][1]);
        bytes memory sponsorSignature = _sign(order);
        vm.prank(buyer);
        if (err.length != 0) vm.expectRevert(err);
        hookless.purchaseOrder(order, sponsorSignature, purchaser, 0);
    }

    function _withLockTag(
        bytes12 lockTag,
        address account
    ) internal pure returns (bytes32) {
        return bytes32(lockTag) | bytes32(uint256(uint160(account)));
    }

    function _withLockTag(
        bytes12 lockTag,
        uint256 tokenId
    ) internal pure returns (uint256) {
        return uint256(bytes32(lockTag)) | uint256(uint160(tokenId));
    }
}
