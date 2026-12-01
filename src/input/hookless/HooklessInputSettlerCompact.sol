// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { TheCompact } from "the-compact/src/TheCompact.sol";
import { DomainLib } from "the-compact/src/lib/DomainLib.sol";
import { HashLib } from "the-compact/src/lib/HashLib.sol";
import { BatchClaim } from "the-compact/src/types/BatchClaims.sol";
import { BatchClaimComponent, Component } from "the-compact/src/types/Components.sol";
import {
    BATCH_COMPACT_TYPESTRING_FRAGMENT_FIVE,
    BATCH_COMPACT_TYPESTRING_FRAGMENT_FOUR,
    BATCH_COMPACT_TYPESTRING_FRAGMENT_ONE,
    BATCH_COMPACT_TYPESTRING_FRAGMENT_SIX,
    BATCH_COMPACT_TYPESTRING_FRAGMENT_THREE,
    BATCH_COMPACT_TYPESTRING_FRAGMENT_TWO
} from "the-compact/src/types/EIP712Types.sol";

import { EIP712 } from "openzeppelin/utils/cryptography/EIP712.sol";
import { SignatureChecker } from "openzeppelin/utils/cryptography/SignatureChecker.sol";

import { IHooklessInputSettlerCompact } from "../../interfaces/IHooklessInputSettlerCompact.sol";

import { BytesLib } from "../../libs/BytesLib.sol";
import { LibAddress } from "../../libs/LibAddress.sol";
import { PayoutContextLib } from "../../libs/PayoutContextLib.sol";

import { StandardOrder, StandardOrderType } from "../types/StandardOrderType.sol";

import { InputSettlerBase } from "../InputSettlerBase.sol";
import { UnsignedPurchase } from "./UnsignedPurchase.sol";

/**
 * @title Hookless Input Settler supporting `The Compact`
 * @notice Claims the single resource lock of an order once the order's output is proven filled. The order names who
 * is paid, so settling it needs no action from whoever filled the output. This is the difference to
 * InputSettlerCompact, where the solver that filled the output, or whoever it sold the order to, decides where the
 * input goes:
 * - Anyone can finalise a proven order. The lock is claimed to the order's owner: the payout recipient named in the
 * output's context, or the purchaser if the order was purchased.
 * - Anyone can purchase an order that allows it, at any time before it expires and at the same price for every
 * buyer: the input less the contract's purchase fee, paid to the payout recipient. The purchaser becomes the order's
 * owner.
 *
 * It fits orders whose output is filled by a party that cannot, or should not have to, sign or send a transaction on
 * this chain. `order.user` is the sponsor of the lock. An order that is not finalised before it expires is never
 * claimed, so there is nothing to refund.
 * @dev Accepts only orders with exactly one ERC-20 input and one output carrying a valid payout context, see
 * PayoutContextLib. The settler uses the payout recipient and the purchase flag of that context. Its other fields
 * belong to the output's oracle and are only checked for form. There is no finalisation signed by the owner and no
 * governance fee. The claim still needs the sponsor's and the allocator's authorisation.
 *
 * Hookless: the settler has no callbacks. An order's output cannot carry callback data and a finalisation carries no
 * call. The only contracts the settler calls are The Compact and the input oracle and, for a purchase, the input
 * token and a sponsor that is a contract.
 *
 * Before relying on it, note that:
 * - The owner is paid in a transaction and at a time it does not choose. Do not rely on a call to the owner to
 * account for the payment. `finalise` with a `call` argument exists only for callers of the standard settler
 * interface and reverts unless `call` is empty.
 * - Do not rely on The Compact's withdrawal fallback. An owner without a lock tag is paid the underlying token. The
 * Compact does not revert if that withdrawal fails, be it because the token refuses the owner or because the caller
 * supplied too little gas: it transfers the resource lock to the owner instead. Only the owner can finalise an order
 * that way, for anyone else the finalisation reverts. An owner that cannot receive the token therefore has to
 * finalise the order itself.
 * - A proven order has to be finalised before `order.expires`: The Compact rejects the claim from then on. The
 * settler enforces no time between an order's fill deadline and its expiry, so an order can leave too little to
 * prove and finalise it.
 * - The solver attested for the fill has no claim on the input. Only the owner is paid.
 * - The settler pays on the word of `order.inputOracle`. What counts as a fill, and whether the terms in the output's
 * context are enforced, is up to that oracle.
 * - The price of a purchase does not depend on whether the output has been proven. Once it is, a buyer can purchase
 * and finalise in one transaction, so expect a purchasable order to pay its payout recipient the input less the
 * purchase fee rather than the full input. The fee is set by the contract's owner within MAX_PURCHASE_FEE and
 * applies to orders that can already be bought, see UnsignedPurchase.
 * - A purchaser of an order that is not finalised is not repaid. A purchase checks the sponsor's authorisation of
 * the claim and nothing else about whether the claim can be made, see `::purchaseOrder`.
 *
 * The owner of the contract can only schedule the purchase fee, see UnsignedPurchase.
 */
contract HooklessInputSettlerCompact is InputSettlerBase, UnsignedPurchase, IHooklessInputSettlerCompact {
    using LibAddress for bytes32;
    using LibAddress for uint256;

    /// @dev The order has already been claimed.
    error AlreadyClaimed();
    /// @dev `finalise` was given a call. Finalisation has no callback.
    error CallNotSupported();
    /// @dev The output carries callback data. Orders of this settler have no callbacks.
    error CallbackNotSupported();
    /// @dev The inputs can only be sent to the owner of the order.
    error DestinationNotOrderOwner(bytes32 orderOwner, bytes32 destination);
    /// @dev Native token is not supported.
    error NativeTokenNotSupported();
    /// @dev The order does not have exactly one input.
    error NotSingleInput(uint256 numInputs);
    /// @dev The order does not have exactly one output.
    error NotSingleOutput(uint256 numOutputs);
    /// @dev The user cannot be the settler.
    error UserCannotBeSettler();
    /// @dev The token could not be withdrawn to the owner. Only the owner can accept the resource lock instead.
    error WithdrawalFailed();

    /// @dev Typehash of the claim The Compact derives for a batch claim with the Mandate witness. It is built from the
    /// same fragments and witness typestring The Compact hashes when the claim is made.
    bytes32 internal constant BATCH_COMPACT_MANDATE_TYPEHASH = keccak256(
        abi.encodePacked(
            BATCH_COMPACT_TYPESTRING_FRAGMENT_ONE,
            BATCH_COMPACT_TYPESTRING_FRAGMENT_TWO,
            BATCH_COMPACT_TYPESTRING_FRAGMENT_THREE,
            BATCH_COMPACT_TYPESTRING_FRAGMENT_FOUR,
            BATCH_COMPACT_TYPESTRING_FRAGMENT_FIVE,
            BATCH_COMPACT_TYPESTRING_FRAGMENT_SIX,
            StandardOrderType.BATCH_COMPACT_SUB_TYPES,
            ")"
        )
    );

    mapping(bytes32 orderId => OrderStatus) public orderStatus;

    TheCompact public immutable COMPACT;

    constructor(
        address compact,
        address initialOwner,
        uint64 initialPurchaseFee
    ) EIP712("OIFHooklessCompact", "1") UnsignedPurchase(initialOwner, initialPurchaseFee) {
        COMPACT = TheCompact(compact);
    }

    // --- Order --- //

    /**
     * @notice Computes the order identifier for a Standard Order.
     * @param order The Standard Order.
     * @return The order identifier.
     */
    function orderIdentifier(
        StandardOrder calldata order
    ) external view returns (bytes32) {
        return StandardOrderType.orderIdentifier(order);
    }

    /**
     * @notice Validates that an order is one this settler can claim: one ERC-20 input, one output with a canonical
     * payout context and a sponsor that is not the settler.
     * @param order The Standard Order.
     * @return payoutRecipient Identifier of the address the order's input is released to unless it is purchased.
     * @return purchasable Whether the order may be purchased.
     */
    function _validateOrder(
        StandardOrder calldata order
    ) internal view returns (bytes32 payoutRecipient, bool purchasable) {
        if (order.inputs.length != 1) revert NotSingleInput(order.inputs.length);
        if (order.outputs.length != 1) revert NotSingleOutput(order.outputs.length);
        if (order.outputs[0].callbackData.length != 0) revert CallbackNotSupported();
        if (order.inputs[0][0].fromIdentifier() == address(0)) revert NativeTokenNotSupported();
        // The Compact skips signature checks for msg.sender. Ensure no accidental intents are issued.
        if (order.user == address(this)) revert UserCannotBeSettler();

        (payoutRecipient,, purchasable,,) = PayoutContextLib.decode(order.outputs[0].context);
    }

    // --- Finalise Orders --- //

    /**
     * @notice Finalises a proven order, claiming its resource lock to the owner of the order. Anyone can call this
     * function.
     * @dev The Compact rejects the claim once the order has expired. If the owner has no lock tag and The Compact
     * transfers it the resource lock because the token could not be withdrawn, the call reverts unless the caller is
     * the owner.
     * @param order StandardOrder signed in conjunction with a Compact to form an order.
     * @param signatures A signature for the sponsor and the allocator. abi.encode(bytes(sponsorSignature),
     * bytes(allocatorData))
     * @param solveParams Solve parameters for when the output was filled.
     * @param destination Has to be the owner of the order: its purchaser, or its payout recipient if it was not
     * purchased.
     */
    function finalise(
        StandardOrder calldata order,
        bytes calldata signatures,
        SolveParams[] calldata solveParams,
        bytes32 destination
    ) external {
        _finalise(order, signatures, solveParams, destination);
    }

    /**
     * @notice Finalises a proven order through the signature of the standard settler's `finalise`. Anyone can call
     * this function.
     * @dev It is the function above for callers that pass a `call` argument. There is no callback.
     * @param order StandardOrder signed in conjunction with a Compact to form an order.
     * @param signatures A signature for the sponsor and the allocator. abi.encode(bytes(sponsorSignature),
     * bytes(allocatorData))
     * @param solveParams Solve parameters for when the output was filled.
     * @param destination Has to be the owner of the order: its purchaser, or its payout recipient if it was not
     * purchased.
     * @param call Has to be empty.
     */
    function finalise(
        StandardOrder calldata order,
        bytes calldata signatures,
        SolveParams[] calldata solveParams,
        bytes32 destination,
        bytes calldata call
    ) external {
        if (call.length != 0) revert CallNotSupported();
        _finalise(order, signatures, solveParams, destination);
    }

    /**
     * @notice Validates that `destination` is the owner of an order and that its output has been filled, marks the
     * order claimed and claims its resource lock to the owner.
     * @param order StandardOrder signed in conjunction with a Compact to form an order.
     * @param signatures A signature for the sponsor and the allocator. abi.encode(bytes(sponsorSignature),
     * bytes(allocatorData))
     * @param solveParams Solve parameters for when the output was filled.
     * @param destination Has to be the owner of the order: its purchaser, or its payout recipient if it was not
     * purchased.
     */
    function _finalise(
        StandardOrder calldata order,
        bytes calldata signatures,
        SolveParams[] calldata solveParams,
        bytes32 destination
    ) internal {
        _validateInputChain(order.originChainId);
        (bytes32 payoutRecipient,) = _validateOrder(order);

        bytes32 orderId = StandardOrderType.orderIdentifier(order);
        bytes32 orderOwner = _orderOwner(orderId, payoutRecipient);
        if (destination != orderOwner) revert DestinationNotOrderOwner(orderOwner, destination);

        _validateFills(order.fillDeadline, order.inputOracle, order.outputs, orderId, solveParams);

        // The order is marked before The Compact is called: the allocator and the token are called during the claim
        // and can neither claim the order again nor purchase it.
        if (orderStatus[orderId] != OrderStatus.None) revert AlreadyClaimed();
        orderStatus[orderId] = OrderStatus.Claimed;

        _claimToOwner(order, signatures, orderOwner);

        emit Finalised(orderId, solveParams[0].solver, destination);
    }

    /**
     * @notice Claims the resource lock of an order to its owner. Only the owner can accept the resource lock in place
     * of the withdrawal it asked for.
     * @param order The Standard Order.
     * @param signatures A signature for the sponsor and the allocator. abi.encode(bytes(sponsorSignature),
     * bytes(allocatorData))
     * @param orderOwner Owner of the order. The leftmost 12 bytes are the lock tag the claim is paid under, 0
     * withdraws the token.
     */
    function _claimToOwner(
        StandardOrder calldata order,
        bytes calldata signatures,
        bytes32 orderOwner
    ) internal {
        address ownerAccount = orderOwner.fromIdentifier();
        bool withdrawalRequired = uint256(orderOwner) >> 160 == 0 && msg.sender != ownerAccount;
        uint256 lockId = order.inputs[0][0];
        uint256 lockBalance = withdrawalRequired ? COMPACT.balanceOf(ownerAccount, lockId) : 0;

        _claim(order, BytesLib.toBytes(signatures, 0x00), BytesLib.toBytes(signatures, 0x20), orderOwner);

        // A resource lock transferred to the owner raises its balance. For an owner that is the sponsor it leaves
        // the balance unchanged, where a withdrawal lowers it.
        if (withdrawalRequired) {
            uint256 newLockBalance = COMPACT.balanceOf(ownerAccount, lockId);
            if (ownerAccount == order.user ? newLockBalance >= lockBalance : newLockBalance > lockBalance) {
                revert WithdrawalFailed();
            }
        }
    }

    /**
     * @notice Claims the resource lock of an order to a single claimant.
     * @param order The Standard Order.
     * @param sponsorSignature The sponsor's signature for the Compact Claim. Is not used for a registered compact.
     * @param allocatorData The allocator's authorisation of the Compact Claim.
     * @param claimant Receiver of the lock. The leftmost 12 bytes are the lock tag the claim is paid under, 0
     * withdraws the token.
     */
    function _claim(
        StandardOrder calldata order,
        bytes calldata sponsorSignature,
        bytes calldata allocatorData,
        bytes32 claimant
    ) internal {
        uint256[2] calldata input = order.inputs[0];
        uint256 amount = input[1];

        Component[] memory components = new Component[](1);
        components[0] = Component({ claimant: uint256(claimant), amount: amount });
        BatchClaimComponent[] memory batchClaimComponents = new BatchClaimComponent[](1);
        batchClaimComponents[0] = BatchClaimComponent({ id: input[0], allocatedAmount: amount, portions: components });

        require(
            COMPACT.batchClaim(
                BatchClaim({
                    allocatorData: allocatorData,
                    sponsorSignature: sponsorSignature,
                    sponsor: order.user,
                    nonce: order.nonce,
                    expires: order.expires,
                    witness: StandardOrderType.witnessHash(order),
                    witnessTypestring: string(StandardOrderType.BATCH_COMPACT_SUB_TYPES),
                    claims: batchClaimComponents
                })
            ) != bytes32(0)
        );
    }

    // --- Purchase Order --- //

    /**
     * @notice Buys an order: the caller pays the payout recipient the order's input less the purchase fee, and the
     * order's resource lock is claimed to the purchaser once the order is finalised. Anyone can call this function.
     * @dev The price is the same for every caller and does not depend on whether the output has been filled or
     * proven. It changes only with the contract's purchase fee.
     *
     * Only the sponsor's authorisation of the claim is checked. Whether the claim can be made is not: the lock
     * can be underfunded or withdrawn, the allocator can refuse the claim, the nonce can be consumed and a sponsor
     * that is a contract can answer The Compact differently. A purchaser that buys an order that is not finalised
     * before it expires has no claim on anyone.
     * @param order Order to purchase.
     * @param sponsorSignature The sponsor's signature for the Compact Claim. Is not used for a registered compact.
     * @param purchaser The new order owner. The leftmost 12 bytes are the lock tag the claim is paid under, 0
     * withdraws the token. A lock tag without a registered allocator makes the order impossible to finalise.
     * @param minFee Reverts if the purchase fee is lower.
     */
    function purchaseOrder(
        StandardOrder calldata order,
        bytes calldata sponsorSignature,
        bytes32 purchaser,
        uint64 minFee
    ) external {
        _validateInputChain(order.originChainId);
        _validateTimestampHasNotPassed(order.expires);
        (bytes32 payoutRecipient, bool purchasable) = _validateOrder(order);

        bytes32 orderId = StandardOrderType.orderIdentifier(order);
        if (orderStatus[orderId] != OrderStatus.None) revert AlreadyClaimed();
        _validateSponsorAuthorisation(order, sponsorSignature);

        uint256[2] calldata input = order.inputs[0];
        _purchase(orderId, input[0].fromIdentifier(), input[1], payoutRecipient, purchasable, purchaser, minFee);
    }

    /**
     * @notice Validates that the sponsor has authorised the claim this settler makes for an order: the compact is
     * registered in The Compact or the sponsor has signed it.
     * @dev Accepts a subset of what The Compact accepts. An authorisation that only an emissary can verify is rejected.
     * @param order The Standard Order. Has to have a single input.
     * @param sponsorSignature Signature of the compact by the sponsor, ECDSA or ERC-1271.
     */
    function _validateSponsorAuthorisation(
        StandardOrder calldata order,
        bytes calldata sponsorSignature
    ) internal view {
        address sponsor = order.user;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = order.inputs[0][1];
        bytes32 claimHash = HashLib.toClaimHashFromBatchDeposit(
            sponsor,
            order.inputs,
            address(this),
            order.nonce,
            order.expires,
            BATCH_COMPACT_MANDATE_TYPEHASH,
            StandardOrderType.witnessHash(order),
            amounts
        );
        if (COMPACT.isRegistered(sponsor, claimHash, BATCH_COMPACT_MANDATE_TYPEHASH)) return;

        bytes32 digest = DomainLib.withDomain(claimHash, COMPACT.DOMAIN_SEPARATOR());
        if (!SignatureChecker.isValidSignatureNowCalldata(sponsor, digest, sponsorSignature)) revert InvalidSigner();
    }
}
