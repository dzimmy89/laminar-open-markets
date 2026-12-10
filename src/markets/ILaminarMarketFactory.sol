// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

/// @title ILaminarMarketFactory
/// @notice Laminar Open Markets: anyone creates an isolated EVK lending market, frozen in the same transaction
///         (Open Markets phase 0 spec).
interface ILaminarMarketFactory {
    /// @notice One accepted collateral of a market.
    /// @param asset The collateral token. Deposited into the factory's canonical escrow vault of that token.
    /// @param oracle Prices `asset` in the market's unit of account (an `IPriceOracle`, typically a
    ///        `LaminarCompositeOracle`). Zero only when `asset` is the unit of account.
    /// @param borrowLTV Borrow LTV, 1e4 scale. Checked on new borrows and withdrawals.
    /// @param liquidationLTV Liquidation LTV, 1e4 scale, above `borrowLTV`, at most `MAX_LIQUIDATION_LTV`.
    struct CollateralParams {
        address asset;
        address oracle;
        uint16 borrowLTV;
        uint16 liquidationLTV;
    }

    /// @notice Everything a market is, fixed forever at creation.
    /// @param borrowAsset The asset lenders supply and borrowers borrow.
    /// @param borrowAssetOracle Prices `borrowAsset` in `unitOfAccount`. Zero only when they are the same.
    /// @param unitOfAccount The unit every value is compared in (an asset, or an ISO 4217 code such as 840 for USD).
    /// @param irm The interest rate model. Zero means a zero rate forever.
    /// @param interestFee Share of borrower interest kept as fees, 1e4 scale, at most `MAX_INTEREST_FEE`. The
    ///        protocol's fixed share of it is set in the frozen `ProtocolConfig`.
    /// @param feeReceiver Receives the creator's part of the fees. Must be non-zero when `interestFee` is non-zero:
    ///        EVK hands a zero receiver's whole fee to the protocol.
    /// @param maxLiquidationDiscount Cap of EVK's health-scaled liquidation discount, 1e4 scale.
    /// @param supplyCap EVK `AmountCap` encoding of the borrow vault's supply cap, 0 for none.
    /// @param borrowCap EVK `AmountCap` encoding of the borrow cap, 0 for none.
    /// @param collaterals 1 to `MAX_COLLATERALS` accepted collaterals.
    struct MarketParams {
        address borrowAsset;
        address borrowAssetOracle;
        address unitOfAccount;
        address irm;
        uint16 interestFee;
        address feeReceiver;
        uint16 maxLiquidationDiscount;
        uint16 supplyCap;
        uint16 borrowCap;
        CollateralParams[] collaterals;
    }

    event MarketCreated(
        address indexed market, address indexed borrowAsset, address indexed creator, address oracle, address irm
    );
    event EscrowCreated(address indexed asset, address indexed escrow);

    error NotFrozenFactory();
    error BadAsset(address asset);
    error BadUnitOfAccount();
    error MissingOracle(address asset);
    error OracleCannotPrice(address asset);
    error BadCollateralCount(uint256 count);
    error DuplicateCollateral(address asset);
    error CollateralIsBorrowAsset(address asset);
    error BadLTV(address asset, uint16 borrowLTV, uint16 liquidationLTV);
    error BadLiquidationDiscount(uint16 discount);
    error BadInterestFee(uint16 interestFee);
    error ZeroFeeReceiver();
    error BadIrm(address irm);
    error BadIrmFactory(address irmFactory);

    /// @notice Create, configure and freeze a market. Anyone may call it.
    /// @return market The EVK borrow vault. Its governor is address(0) when this returns.
    /// @return oracle The market's `LaminarMarketOracle`.
    function createMarket(MarketParams calldata p) external returns (address market, address oracle);

    /// @notice The canonical escrow vault of `asset`, creating and freezing it if it does not exist yet.
    function escrowOf(address asset) external returns (address escrow);

    function escrowVaultOf(address asset) external view returns (address);
    function assetOfEscrow(address escrow) external view returns (address);
    function isMarket(address vault) external view returns (bool);
    function marketCount() external view returns (uint256);
    function marketAt(uint256 index) external view returns (address);
}
