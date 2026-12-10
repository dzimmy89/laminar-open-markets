// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

/// @notice What one intents position does, fixed forever in its CREATE2 address.
/// @param market An Open Markets borrow vault (`LaminarMarketFactory.isMarket`).
/// @param collateral The token NEAR Intents 1Click delivers to the position. It is posted to the factory's canonical
///        escrow vault of that token, which `market` must accept as collateral.
/// @param targetLtvBps The loan `open()` takes against each delivery, 1e4 scale, on the market oracle's mid price.
///        Must stay below the market's borrow LTV of the collateral; the gap absorbs the oracle's bid/ask spread.
/// @param minCollateralIn The least collateral one `open()` accepts (the 1Click quote's minimum amount out).
/// @param receiver Where the borrowed asset goes: the owner's wallet, or a 1Click deposit address that carries it to
///        another chain. Zero means the owner.
/// @param keeperFeeCap The most `open()` may pay its caller, in the borrowed asset, out of the loan.
/// @param maxLoanPerCollateralX36 The most one `open()` borrows per unit of collateral it posts: borrowed-asset units
///        per collateral unit, times 1e36 (both in their smallest units). A loan above it is cut to it, so a price
///        moved for the length of the opening transaction cannot enlarge the loan (review finding OM-R1 G-3). The
///        app sets it from the quoted price plus a tolerance, rounded up. Zero means no bound.
/// @param publicOpenUntil The last second at which someone other than the owner may make the first `open()`. The
///        loan bound is a price of the day the plan was made, so it protects less the longer a plan waits; after
///        this time only the owner opens. Zero means no deadline.
struct IntentsPlan {
    address market;
    address collateral;
    uint16 targetLtvBps;
    uint256 minCollateralIn;
    address receiver;
    uint256 keeperFeeCap;
    uint256 maxLoanPerCollateralX36;
    uint64 publicOpenUntil;
}

/// @title ILaminarIntentsGateway
/// @notice Laminar Open Markets: turns a NEAR Intents 1Click delivery into a collateralised loan in one call
///         (spec: "LaminarIntentsGateway and IntentsPosition").
///         No admin, no allowlist, no pause: any Open Markets market and any of its collaterals may be used.
interface ILaminarIntentsGateway {
    event PositionDeployed(address indexed owner, address indexed position, IntentsPlan plan);

    error ZeroOwner();

    function evc() external view returns (address);
    function marketFactory() external view returns (address);
    function implementation() external view returns (address);
    /// @notice The least value, in USD with 18 decimals, of the collateral one `open()` posts into a market whose
    ///         unit of account is USD (ISO 4217 code 840). Markets in any other unit carry no minimum here.
    function minOpenValueUsd() external view returns (uint256);
    function isPosition(address position) external view returns (bool);

    function salt(address owner, IntentsPlan calldata plan) external pure returns (bytes32);
    function predict(address owner, IntentsPlan calldata plan) external view returns (address);
    function deploy(address owner, IntentsPlan calldata plan) external returns (address position);
    function deployAndOpen(address owner, IntentsPlan calldata plan, uint256 keeperFee)
        external
        returns (address position, uint256 borrowed);
}
