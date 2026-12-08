// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { StandardOrder, StandardOrderType } from "../types/StandardOrderType.sol";

import { InputSettlerEscrow } from "../escrow/InputSettlerEscrow.sol";

/**
 * @title Hookless Input Settler using an explicit escrow.
 * @notice InputSettlerEscrow where anyone can finalise a proven order to its owner: the solver of its first output,
 * or the purchaser if the order was bought in time. Settling an order needs no action from the party that is paid. It
 * fits orders whose output is filled by a party that cannot, or should not have to, send a transaction on this chain,
 * such as a user paying a Bitcoin address.
 *
 * The settler does not check what the order's outputs ask for, only that their fills are proven. Whoever shows a user
 * an address to pay against an order has to validate the order first: that its outputs ask for that payment, that the
 * fill of its first output is credited to the user, and that its inputs, input oracle and deadlines are as agreed. The
 * inputs are collected when the order is opened: wait for the opening to be final before paying.
 *
 * Differences to InputSettlerEscrow:
 * - `finalise` is open to anyone. `destination` has to be the order owner and `call` has to be empty.
 * - EIP-712 domain "OIFHooklessEscrow".
 *
 * @dev
 * - As anyone can finalise an order, its inputs may be paid out unexpectedly, at any time and by anyone.
 * - Fee-on-transfer tokens are explicitly not supported.
 */
contract HooklessInputSettlerEscrow is InputSettlerEscrow {
    using StandardOrderType for StandardOrder;

    /// @dev `finalise` was given a call. Anyone can finalise, so finalisation has no callback.
    error CallNotSupported();
    /// @dev `destination` is not the order owner. Anyone can finalise, so the inputs can only be paid to the owner.
    error DestinationNotOrderOwner(bytes32 orderOwner, bytes32 destination);

    function _domainName() internal view virtual override returns (string memory) {
        return "OIFHooklessEscrow";
    }

    /**
     * @notice Finalises a proven order, paying its inputs to the order owner. Anyone can call this function.
     * @dev Finalise is not blocked after the expiry of orders.
     * @param order StandardOrder description of the intent.
     * @param solveParams List of solve parameters for when the outputs were filled
     * @param destination Has to be the order owner: the purchaser if the order was bought in time, otherwise
     * `solveParams[0].solver`.
     * @param call Has to be empty.
     */
    function finalise(
        StandardOrder calldata order,
        SolveParams[] calldata solveParams,
        bytes32 destination,
        bytes calldata call
    ) external virtual override {
        if (call.length != 0) revert CallNotSupported();
        _validateDestination(destination);
        _validateInputChain(order.originChainId);

        bytes32 orderId = order.orderIdentifier();
        bytes32 orderOwner = _purchaseGetOrderOwner(orderId, solveParams);
        if (destination != orderOwner) revert DestinationNotOrderOwner(orderOwner, destination);

        _validateFills(order.fillDeadline, order.inputOracle, order.outputs, orderId, solveParams);

        _finalise(order, orderId, solveParams[0].solver, destination);
    }
}
