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

    function finalise(
        StandardOrder calldata order,
        InputSettlerBase.SolveParams[] calldata solveParams,
        bytes32 destination,
        bytes calldata call
    ) external;

    function refund(
        StandardOrder calldata order
    ) external;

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
