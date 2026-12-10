// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {GenericFactory} from "evk/GenericFactory/GenericFactory.sol";
import {IEVault} from "evk/EVault/IEVault.sol";
import {IPriceOracle} from "euler-price-oracle/interfaces/IPriceOracle.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IFactory} from "evk-periphery/BaseFactory/interfaces/IFactory.sol";
import {ILaminarMarketFactory} from "./ILaminarMarketFactory.sol";
import {LaminarMarketOracle} from "./LaminarMarketOracle.sol";

/// @title LaminarMarketFactory
/// @notice Laminar Open Markets. Anyone creates an isolated lending market on unmodified Euler Vault Kit; the
///         factory checks the parameters, configures the vault and renounces its governor in the same transaction.
///         There is no owner, allowlist, pause or upgrade path here or in anything this contract deploys.
///
/// Every market is: one EVK borrow vault (non-upgradeable proxy, governor address(0)), one `LaminarMarketOracle`
/// (immutable), and LTV entries pointing at the canonical *escrow* vault of each collateral asset. Escrow vaults are
/// shared between markets (one per asset, also frozen) so a user's collateral deposit can back any market that lists
/// it, while bad debt stays inside the market that took it: escrow vaults never lend.
///
/// The checks below stop broken markets (that would brick or misprice at once), not risky ones. Risk is the lender's
/// opt-in choice, graded off-chain by the app (spec "Permissionless, defined").
contract LaminarMarketFactory is ILaminarMarketFactory {
    /// @notice Highest accepted collateral count; bounds the EVK account-status-check loop.
    uint256 public constant MAX_COLLATERALS = 10;
    /// @notice Highest liquidation LTV, 1e4 scale. Leaves a buffer for the liquidation discount.
    uint16 public constant MAX_LIQUIDATION_LTV = 9800;
    /// @notice Liquidation discount bounds, 1e4 scale. Too low and nobody liquidates; too high and borrowers are
    ///         looted.
    uint16 public constant MIN_LIQUIDATION_DISCOUNT = 100;
    uint16 public constant MAX_LIQUIDATION_DISCOUNT = 2000;
    /// @notice Highest interest fee, 1e4 scale; matches the frozen `ProtocolConfig` interest fee range.
    uint16 public constant MAX_INTEREST_FEE = 5000;
    /// @notice EVK liquidation cool-off after a status check, seconds. Blocks same-block deposit-and-liquidate games.
    uint16 public constant LIQUIDATION_COOL_OFF = 1;

    /// @notice The EVK factory that deploys every vault. Its upgrade admin is address(0), checked at construction.
    GenericFactory public immutable evkFactory;
    /// @notice The two evk-periphery IRM factories whose deployments a market may use (linear kink and adaptive
    ///         curve). Their IRMs are immutable contracts with bounded rates, so a market's rate model cannot change or
    ///         be swapped for code that reverts or burns gas after creation (review finding F-1).
    IFactory public immutable kinkIrmFactory;
    IFactory public immutable adaptiveIrmFactory;

    mapping(address asset => address escrow) public escrowVaultOf;
    mapping(address escrow => address asset) public assetOfEscrow;
    mapping(address vault => bool) public isMarket;
    address[] internal _markets;

    /// @param evkFactory_ A `GenericFactory` whose upgrade admin was already set to address(0), so no proxy it made
    ///        or will make can change implementation.
    /// @param kinkIrmFactory_ evk-periphery `EulerKinkIRMFactory`.
    /// @param adaptiveIrmFactory_ evk-periphery `EulerIRMAdaptiveCurveFactory`.
    constructor(GenericFactory evkFactory_, IFactory kinkIrmFactory_, IFactory adaptiveIrmFactory_) {
        if (evkFactory_.upgradeAdmin() != address(0) || evkFactory_.implementation() == address(0)) {
            revert NotFrozenFactory();
        }
        if (address(kinkIrmFactory_).code.length == 0) revert BadIrmFactory(address(kinkIrmFactory_));
        if (address(adaptiveIrmFactory_).code.length == 0) revert BadIrmFactory(address(adaptiveIrmFactory_));
        evkFactory = evkFactory_;
        kinkIrmFactory = kinkIrmFactory_;
        adaptiveIrmFactory = adaptiveIrmFactory_;
    }

    /// @inheritdoc ILaminarMarketFactory
    function createMarket(MarketParams calldata p) external returns (address market, address oracle) {
        oracle = _validateAndDeployOracle(p);

        market = evkFactory.createProxy(address(0), false, abi.encodePacked(p.borrowAsset, oracle, p.unitOfAccount));
        IEVault v = IEVault(market);
        for (uint256 i; i < p.collaterals.length; ++i) {
            CollateralParams calldata c = p.collaterals[i];
            v.setLTV(escrowOf(c.asset), c.borrowLTV, c.liquidationLTV, 0);
        }
        v.setInterestRateModel(p.irm);
        v.setMaxLiquidationDiscount(p.maxLiquidationDiscount);
        v.setLiquidationCoolOffTime(LIQUIDATION_COOL_OFF);
        v.setCaps(p.supplyCap, p.borrowCap);
        v.setInterestFee(p.interestFee);
        v.setFeeReceiver(p.feeReceiver);
        // A new EVK vault starts with every operation hooked to a zero target, i.e. disabled. Open it before the
        // governor is renounced, or it is bricked for good (phase 0 finding 1).
        v.setHookConfig(address(0), 0);
        v.setGovernorAdmin(address(0));

        isMarket[market] = true;
        _markets.push(market);
        emit MarketCreated(market, p.borrowAsset, msg.sender, oracle, p.irm);
    }

    /// @inheritdoc ILaminarMarketFactory
    function escrowOf(address asset) public returns (address escrow) {
        escrow = escrowVaultOf[asset];
        if (escrow != address(0)) return escrow;
        _checkAsset(asset);
        escrow = evkFactory.createProxy(address(0), false, abi.encodePacked(asset, address(0), address(0)));
        IEVault(escrow).setHookConfig(address(0), 0);
        IEVault(escrow).setGovernorAdmin(address(0));
        escrowVaultOf[asset] = escrow;
        assetOfEscrow[escrow] = asset;
        emit EscrowCreated(asset, escrow);
    }

    /// @inheritdoc ILaminarMarketFactory
    function marketCount() external view returns (uint256) {
        return _markets.length;
    }

    /// @inheritdoc ILaminarMarketFactory
    function marketAt(uint256 index) external view returns (address) {
        return _markets[index];
    }

    // ------------------------------------------------------------------ validation

    function _validateAndDeployOracle(MarketParams calldata p) internal returns (address oracle) {
        uint256 n = p.collaterals.length;
        if (n == 0 || n > MAX_COLLATERALS) revert BadCollateralCount(n);
        if (p.unitOfAccount == address(0)) revert BadUnitOfAccount();
        _checkAsset(p.borrowAsset);
        if (p.maxLiquidationDiscount < MIN_LIQUIDATION_DISCOUNT || p.maxLiquidationDiscount > MAX_LIQUIDATION_DISCOUNT)
        {
            revert BadLiquidationDiscount(p.maxLiquidationDiscount);
        }
        if (p.interestFee > MAX_INTEREST_FEE) revert BadInterestFee(p.interestFee);
        if (p.interestFee != 0 && p.feeReceiver == address(0)) revert ZeroFeeReceiver();
        // No IRM (zero interest) or one from the two IRM factories. EVK calls the IRM on every status check, so an
        // arbitrary address could later get code that ruins borrowers or freezes every withdrawal (F-1).
        if (
            p.irm != address(0) && !kinkIrmFactory.isValidDeployment(p.irm)
                && !adaptiveIrmFactory.isValidDeployment(p.irm)
        ) revert BadIrm(p.irm);

        // Oracle inputs: every asset except the unit of account needs an oracle.
        address[] memory assets = new address[](n + 1);
        address[] memory oracles = new address[](n + 1);
        uint256 m;
        if (p.borrowAsset != p.unitOfAccount) {
            if (p.borrowAssetOracle == address(0)) revert MissingOracle(p.borrowAsset);
            assets[m] = p.borrowAsset;
            oracles[m++] = p.borrowAssetOracle;
        }
        for (uint256 i; i < n; ++i) {
            CollateralParams calldata c = p.collaterals[i];
            if (c.asset == p.borrowAsset) revert CollateralIsBorrowAsset(c.asset);
            for (uint256 j; j < i; ++j) {
                if (p.collaterals[j].asset == c.asset) revert DuplicateCollateral(c.asset);
            }
            _checkAsset(c.asset);
            if (c.borrowLTV == 0 || c.borrowLTV >= c.liquidationLTV || c.liquidationLTV > MAX_LIQUIDATION_LTV) {
                revert BadLTV(c.asset, c.borrowLTV, c.liquidationLTV);
            }
            if (c.asset != p.unitOfAccount) {
                if (c.oracle == address(0)) revert MissingOracle(c.asset);
                assets[m] = c.asset;
                oracles[m++] = c.oracle;
            }
        }
        assembly ("memory-safe") {
            mstore(assets, m)
            mstore(oracles, m)
        }

        LaminarMarketOracle o = new LaminarMarketOracle(p.unitOfAccount, assets, oracles);
        // Every configured oracle must price one whole unit of its asset to a non-zero value today. This catches a
        // wrong address, wrong base/quote pair or a dead feed; it says nothing about the oracle's quality.
        for (uint256 i; i < m; ++i) {
            _checkPrices(o, assets[i], p.unitOfAccount);
        }
        oracle = address(o);
    }

    function _checkPrices(IPriceOracle o, address asset, address unitOfAccount) internal view {
        uint256 one = 10 ** IERC20Metadata(asset).decimals();
        try o.getQuote(one, asset, unitOfAccount) returns (uint256 q) {
            if (q == 0) revert OracleCannotPrice(asset);
        } catch {
            revert OracleCannotPrice(asset);
        }
    }

    /// @dev The asset must be a contract whose `decimals()` answers with at most 36 (the bound Euler's oracle adapters
    ///      accept). This refuses typos and EOAs; it does not judge the token. It also refuses any vault of this
    ///      deployment's EVK factory (an escrow or a market): an escrow listed as an asset would be priced at creation
    ///      through its underlying's oracle but at runtime through the creator's (OM-R1 L-1), and would let a market
    ///      lend X against escrowed X, which the collateral-equals-borrow-asset rule refuses (OM-R1 L-2).
    function _checkAsset(address asset) internal view {
        if (asset.code.length == 0 || evkFactory.isProxy(asset)) revert BadAsset(asset);
        try IERC20Metadata(asset).decimals() returns (uint8 d) {
            if (d > 36) revert BadAsset(asset);
        } catch {
            revert BadAsset(asset);
        }
    }
}
