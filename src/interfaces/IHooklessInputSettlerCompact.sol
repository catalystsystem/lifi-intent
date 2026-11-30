// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

import { StandardOrder } from "../input/types/StandardOrderType.sol";

import { InputSettlerBase } from "../input/InputSettlerBase.sol";

interface IHooklessInputSettlerCompact {
    enum OrderStatus {
        None,
        Claimed
    }

    function finalise(
        StandardOrder calldata order,
        bytes calldata signatures,
        InputSettlerBase.SolveParams[] calldata solveParams,
        bytes32 destination,
        bytes calldata call
    ) external;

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
