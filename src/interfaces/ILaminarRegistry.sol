// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

/// @title ILaminarRegistry
/// @notice The part of the Laminar registry that Open Markets reads: the lookup of a registered fund by its
///         credit vault. `LaminarIntentsDepositor` uses it to check a fund deposit target. Open Markets launches
///         with no registry set, and a fund plan then never deposits.
interface ILaminarRegistry {
    /// @notice One registered fund.
    struct FundRecord {
        address fund;
        address strategy;
        address vaultB;
        address governor;
        address hookTarget;
        address irm;
        address reserve;
    }

    /// @notice Record of the fund whose Vault B is `vaultB` (all-zero when unknown).
    function fundOf(address vaultB) external view returns (FundRecord memory);
}
