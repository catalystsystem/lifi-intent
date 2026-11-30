// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

import { StandardOrder } from "../input/types/StandardOrderType.sol";

import { InputSettlerBase } from "../input/InputSettlerBase.sol";

interface IHooklessInputSettlerCompact {
    enum OrderStatus {
        None,
        Claimed
    }

    /**
     * @notice Finalises a proven order, claiming its resource lock to the owner of the order. Anyone can call this
     * function.
     * @dev If the owner has no lock tag and The Compact transfers it the resource lock because the token could not be
     * withdrawn, the call reverts unless the caller is the owner.
     * @param destination Has to be the owner of the order: its purchaser, or its payout recipient if it was not
     * purchased.
     */
    function finalise(
        StandardOrder calldata order,
        bytes calldata signatures,
        InputSettlerBase.SolveParams[] calldata solveParams,
        bytes32 destination
    ) external;

    /**
     * @notice Finalises a proven order through the signature of the standard settler's `finalise`. There is no
     * callback.
     * @param destination Has to be the owner of the order: its purchaser, or its payout recipient if it was not
     * purchased.
     * @param call Has to be empty.
     */
    function finalise(
        StandardOrder calldata order,
        bytes calldata signatures,
        InputSettlerBase.SolveParams[] calldata solveParams,
        bytes32 destination,
        bytes calldata call
    ) external;

    /**
     * @notice Buys an order that allows it, at any time before it expires and at the same price for every caller:
     * the caller pays the payout recipient the order's input less the purchase fee and the purchaser becomes the
     * owner of the order. Anyone can call this function.
     * @param purchaser The new order owner. The leftmost 12 bytes are the lock tag the claim is paid under, 0
     * withdraws the token.
     */
    function purchaseOrder(
        StandardOrder calldata order,
        bytes calldata sponsorSignature,
        bytes32 purchaser,
        uint64 minFee
    ) external;

    function orderIdentifier(
        StandardOrder calldata order
    ) external view returns (bytes32);

    function orderStatus(
        bytes32 orderId
    ) external view returns (OrderStatus);
}
