// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {GenericFactory} from "evk/GenericFactory/GenericFactory.sol";
import {EVault} from "evk/EVault/EVault.sol";
import {ProtocolConfig} from "evk/ProtocolConfig/ProtocolConfig.sol";
import {SequenceRegistry} from "evk/SequenceRegistry/SequenceRegistry.sol";
import {Dispatch} from "evk/EVault/Dispatch.sol";
import {Initialize} from "evk/EVault/modules/Initialize.sol";
import {Token} from "evk/EVault/modules/Token.sol";
import {Vault} from "evk/EVault/modules/Vault.sol";
import {Borrowing} from "evk/EVault/modules/Borrowing.sol";
import {Liquidation} from "evk/EVault/modules/Liquidation.sol";
import {BalanceForwarder} from "evk/EVault/modules/BalanceForwarder.sol";
import {RiskManager} from "evk/EVault/modules/RiskManager.sol";
import {Governance} from "evk/EVault/modules/Governance.sol";
import {Base} from "evk/EVault/shared/Base.sol";

import {EulerKinkIRMFactory} from "evk-periphery/IRMFactory/EulerKinkIRMFactory.sol";
import {EulerIRMAdaptiveCurveFactory} from "evk-periphery/IRMFactory/EulerIRMAdaptiveCurveFactory.sol";
import {IFactory} from "evk-periphery/BaseFactory/interfaces/IFactory.sol";
import {LaminarMarketFactory} from "../../src/markets/LaminarMarketFactory.sol";
import {LaminarFeeCollector} from "../../src/markets/LaminarFeeCollector.sol";
import {LaminarNullAdmin} from "../../src/markets/LaminarNullAdmin.sol";
import {LaminarIntentsGateway} from "../../src/markets/intents/LaminarIntentsGateway.sol";
import {LaminarFeeRouter} from "../../src/markets/LaminarFeeRouter.sol";

/// @title OpenMarketsDeployBase
/// @notice The Open Markets deployment, shared by `DeployOpenMarkets` (broadcast) and the tests (prank), so the
///         tests run exactly what mainnet gets. Every key is destroyed before the market factory exists:
///         `ProtocolConfig` admin -> `LaminarNullAdmin`, `GenericFactory` upgrade admin -> address(0). The only key
///         left anywhere is the `LaminarFeeCollector` owner, which reaches Laminar's own fee income and nothing else.
abstract contract OpenMarketsDeployBase {
    /// @notice Laminar's fixed share of every market's interest fee, 1e4 scale (spec "Open questions, answered").
    uint16 internal constant PROTOCOL_FEE_SHARE = 0.1e4;
    /// @notice The interest fee range a market creator may choose from; matches `LaminarMarketFactory.MAX_INTEREST_FEE`.
    uint16 internal constant MIN_INTEREST_FEE = 0;
    uint16 internal constant MAX_INTEREST_FEE = 0.5e4;
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    /// @notice The intents gateway's dust floor: a position in a USD-unit market must post at least $100 of collateral
    ///         (18-decimal USD, the unit `address(840)` quotes in). Immutable once the gateway is deployed.
    uint256 internal constant MIN_OPEN_VALUE_USD = 100e18;

    struct OpenMarketsDeployment {
        address evc;
        GenericFactory evkFactory;
        ProtocolConfig protocolConfig;
        address evaultImpl;
        LaminarFeeCollector feeCollector;
        LaminarNullAdmin nullAdmin;
        LaminarMarketFactory marketFactory;
        EulerKinkIRMFactory kinkIrmFactory;
        EulerIRMAdaptiveCurveFactory adaptiveIrmFactory;
    }

    /// @notice Starting fee router rates in bps, in `LaminarFeeRouter.Action` order: supply, withdraw, collateral in,
    ///         collateral out, borrow, repay (owner-approved schedule, docs/spec/open-markets-tx-fees.md).
    uint16 internal constant FEE_SUPPLY_BPS = 5;
    uint16 internal constant FEE_WITHDRAW_BPS = 5;
    uint16 internal constant FEE_COLLATERAL_IN_BPS = 5;
    uint16 internal constant FEE_COLLATERAL_OUT_BPS = 5;
    uint16 internal constant FEE_BORROW_BPS = 10;
    uint16 internal constant FEE_REPAY_BPS = 0;

    error MissingCode(address target);
    error FreezeFailed();
    error GatewayMiswired();
    error FeeRouterMiswired();

    /// @param deployer The account sending every transaction (broadcaster, or the pranked test account). It is the
    ///        temporary admin of `GenericFactory` and `ProtocolConfig` and gives both up before this returns.
    /// @param evc The chain's existing Ethereum Vault Connector (mainnet 0x0C9a3dd6b8F28529d72d7f9cE918D493519EE383).
    /// @param feeOwner The Laminar Safe that owns the fee collector.
    function _deployOpenMarkets(address deployer, address evc, address feeOwner)
        internal
        returns (OpenMarketsDeployment memory d)
    {
        if (evc.code.length == 0) revert MissingCode(evc);
        if (PERMIT2.code.length == 0) revert MissingCode(PERMIT2);
        d.evc = evc;
        d.feeCollector = new LaminarFeeCollector(feeOwner);
        d.protocolConfig = new ProtocolConfig(deployer, address(d.feeCollector));
        d.evkFactory = new GenericFactory(deployer);

        // No balance tracker: EVK then refuses `enableBalanceForwarder`, so no reward hook exists to govern.
        Base.Integrations memory integrations =
            Base.Integrations(evc, address(d.protocolConfig), address(new SequenceRegistry()), address(0), PERMIT2);
        Dispatch.DeployedModules memory modules = Dispatch.DeployedModules({
            initialize: address(new Initialize(integrations)),
            token: address(new Token(integrations)),
            vault: address(new Vault(integrations)),
            borrowing: address(new Borrowing(integrations)),
            liquidation: address(new Liquidation(integrations)),
            riskManager: address(new RiskManager(integrations)),
            balanceForwarder: address(new BalanceForwarder(integrations)),
            governance: address(new Governance(integrations))
        });
        d.evaultImpl = address(new EVault(integrations, modules));
        d.evkFactory.setImplementation(d.evaultImpl);

        // The freeze. Order matters: settings first, then the admin keys.
        d.protocolConfig.setProtocolFeeShare(PROTOCOL_FEE_SHARE);
        d.protocolConfig.setInterestFeeRange(MIN_INTEREST_FEE, MAX_INTEREST_FEE);
        d.nullAdmin = new LaminarNullAdmin();
        d.protocolConfig.setAdmin(address(d.nullAdmin));
        d.evkFactory.setUpgradeAdmin(address(0));

        // Markets may only use IRMs from these two ownerless factories (review finding F-1).
        d.kinkIrmFactory = new EulerKinkIRMFactory();
        d.adaptiveIrmFactory = new EulerIRMAdaptiveCurveFactory();
        d.marketFactory = new LaminarMarketFactory(
            d.evkFactory, IFactory(address(d.kinkIrmFactory)), IFactory(address(d.adaptiveIrmFactory))
        );

        if (
            d.protocolConfig.admin() != address(d.nullAdmin) || d.evkFactory.upgradeAdmin() != address(0)
                || d.evkFactory.implementation() != d.evaultImpl
        ) revert FreezeFailed();
    }

    /// @notice Deploys the NEAR Intents gateway against an existing Open Markets deployment. Kept apart from
    ///         `_deployOpenMarkets` so a chain that already runs Open Markets can add the gateway on its own, and so
    ///         the core deployment's addresses do not move. The gateway has no admin: nothing to hand over afterwards.
    /// @param evc The chain's EVC, the same one the markets use.
    /// @param marketFactory The chain's `LaminarMarketFactory`; the gateway only opens positions in its markets.
    /// @param minOpenValueUsd The dust floor in 18-decimal USD (`MIN_OPEN_VALUE_USD` unless a chain needs another).
    function _deployIntentsGateway(address evc, address marketFactory, uint256 minOpenValueUsd)
        internal
        returns (LaminarIntentsGateway gateway)
    {
        if (evc.code.length == 0) revert MissingCode(evc);
        if (marketFactory.code.length == 0) revert MissingCode(marketFactory);
        gateway = new LaminarIntentsGateway(evc, marketFactory, minOpenValueUsd);
        address impl = gateway.implementation();
        if (
            gateway.evc() != evc || gateway.marketFactory() != marketFactory
                || gateway.minOpenValueUsd() != minOpenValueUsd || impl.code.length == 0
        ) revert GatewayMiswired();
    }

    /// @notice The schedule's starting rates, in `LaminarFeeRouter.Action` order.
    function _defaultFeeBps() internal pure returns (uint16[6] memory bps) {
        bps = [
            FEE_SUPPLY_BPS,
            FEE_WITHDRAW_BPS,
            FEE_COLLATERAL_IN_BPS,
            FEE_COLLATERAL_OUT_BPS,
            FEE_BORROW_BPS,
            FEE_REPAY_BPS
        ];
    }

    /// @notice Deploys the app's fee router against an existing Open Markets deployment. Its owner is the fee Safe
    ///         (the collector's owner) and its fees go to the collector. Kept apart from `_deployOpenMarkets` so the
    ///         core addresses do not move.
    function _deployFeeRouter(address feeOwner, address evc, address marketFactory, address feeCollector)
        internal
        returns (LaminarFeeRouter router)
    {
        if (evc.code.length == 0) revert MissingCode(evc);
        if (marketFactory.code.length == 0) revert MissingCode(marketFactory);
        if (feeCollector.code.length == 0) revert MissingCode(feeCollector);
        router = new LaminarFeeRouter(feeOwner, evc, marketFactory, feeCollector, _defaultFeeBps());
        if (
            address(router.evc()) != evc || address(router.marketFactory()) != marketFactory
                || router.feeCollector() != feeCollector || router.owner() != feeOwner
        ) revert FeeRouterMiswired();
    }
}
