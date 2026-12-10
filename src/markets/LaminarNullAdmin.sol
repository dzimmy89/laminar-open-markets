// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

/// @title LaminarNullAdmin
/// @notice The admin of Open Markets' EVK `ProtocolConfig` after deployment. EVK's `ProtocolConfig.setAdmin` refuses
///         address(0) (phase 0 finding 2), so the admin is handed to this contract instead: it has no function and no
///         fallback, so it can never call any `onlyAdmin` setter, and the fee share, fee receiver and interest fee
///         range are fixed for good.
contract LaminarNullAdmin {}
