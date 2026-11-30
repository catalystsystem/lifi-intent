// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

import { StandardOrder } from "../input/types/StandardOrderType.sol";

import { InputSettlerBase } from "../input/InputSettlerBase.sol";

interface IHooklessInputSettlerEscrow {
    enum OrderStatus {
        None,
        Deposited,
        Claimed,
        Refunded
    }

    /// @notice Least time an order has to leave between its fill deadline and its expiry.
    function MIN_PROOF_WINDOW() external view returns (uint32);

    function open(
        StandardOrder calldata order
    ) external;

    function openFor(
        StandardOrder calldata order,
        address sponsor,
        bytes calldata signature
    ) external;

    /**
     * @notice Finalises a proven order, paying its input to its owner. Anyone can call this function.
     * @param destination Has to be the order's owner: its purchaser, or else its payout recipient.
     */
    function finalise(
        StandardOrder calldata order,
        InputSettlerBase.SolveParams[] calldata solveParams,
        bytes32 destination
    ) external;

    /**
     * @notice Finalises a proven order through the signature of the standard settler's `finalise`. There is no
     * callback.
     * @param destination Has to be the order's owner: its purchaser, or else its payout recipient.
     * @param call Has to be empty.
     */
    function finalise(
        StandardOrder calldata order,
        InputSettlerBase.SolveParams[] calldata solveParams,
        bytes32 destination,
        bytes calldata call
    ) external;

    function refund(
        StandardOrder calldata order
    ) external;

    /**
     * @notice Buys an order that allows it, at any time before it expires and at the same price for every caller.
     * The caller pays the order's payout recipient its input less the purchase fee and `purchaser` becomes its owner.
     */
    function purchaseOrder(
        StandardOrder calldata order,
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
