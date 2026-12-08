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
    ) external payable;

    function openFor(
        StandardOrder calldata order,
        address sponsor,
        bytes calldata signature
    ) external payable;

    /**
     * @notice Finalises a proven order, paying its inputs to the solver the input oracle attested for the fill of its
     * first output. Anyone can call this function.
     * @param destination Has to be the attested solver, `solveParams[0].solver`.
     */
    function finalise(
        StandardOrder calldata order,
        InputSettlerBase.SolveParams[] calldata solveParams,
        bytes32 destination
    ) external;

    /**
     * @notice Finalises a proven order through the signature of the standard settler's `finalise`. There is no
     * callback.
     * @param destination Has to be the attested solver, `solveParams[0].solver`.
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

    function orderIdentifier(
        StandardOrder calldata order
    ) external view returns (bytes32);

    function orderStatus(
        bytes32 orderId
    ) external view returns (OrderStatus);
}
