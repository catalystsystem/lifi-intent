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
     * @notice Finalises a proven order, claiming its resource lock for the solver the input oracle attested for the
     * fill of its output. Anyone can call this function.
     * @dev If The Compact transfers the solver the resource lock because the token could not be withdrawn, the call
     * reverts unless the caller is the solver.
     * @param destination Has to be the attested solver, `solveParams[0].solver`.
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
     * @param destination Has to be the attested solver, `solveParams[0].solver`.
     * @param call Has to be empty.
     */
    function finalise(
        StandardOrder calldata order,
        bytes calldata signatures,
        InputSettlerBase.SolveParams[] calldata solveParams,
        bytes32 destination,
        bytes calldata call
    ) external;

    function orderIdentifier(
        StandardOrder calldata order
    ) external view returns (bytes32);

    function orderStatus(
        bytes32 orderId
    ) external view returns (OrderStatus);
}
