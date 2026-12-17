// SPDX-License-Identifier: GPL-3.0-only
pragma solidity ^0.8.28;

/// @notice Relay's Depository: escrow for Relay settlement orders. A deposit credits `depositor` and
///         is tagged with the id of the order it pays for.
interface IRelayDepository {
    /// Pulls `amount` of `token` from the caller and emits RelayErc20Deposit(depositor, token, amount, id).
    function depositErc20(address depositor, address token, uint256 amount, bytes32 id) external;
}
