// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {GenericFactory} from "evk/GenericFactory/GenericFactory.sol";
import {ProtocolConfig} from "evk/ProtocolConfig/ProtocolConfig.sol";
import {IEVault} from "evk/EVault/IEVault.sol";

import {LaminarMarketFactory} from "../../src/markets/LaminarMarketFactory.sol";
import {LaminarFeeCollector} from "../../src/markets/LaminarFeeCollector.sol";
import {LaminarNullAdmin} from "../../src/markets/LaminarNullAdmin.sol";
import {LaminarFeeRouter} from "../../src/markets/LaminarFeeRouter.sol";

/// @title OpenMarketsVerify
/// @notice Reads a live Open Markets deployment and reverts unless every admin key is gone and the frozen settings
///         are the intended ones. The deploy script makes the same checks inside its own broadcast (`FreezeFailed`);
///         this one starts from the market factory's address alone, so anyone can run it against the chain after
///         the deploy, and again at any later time (review finding OM-R1 F-5). It changes nothing.
/// @dev What it cannot show: that the deployed bytecode is this repository's. The EVault implementation and its
///      modules carry immutables, so their code is compared by verifying the sources on the block explorer.
abstract contract OpenMarketsVerify {
    address internal constant VERIFY_PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    uint16 internal constant VERIFY_PROTOCOL_FEE_SHARE = 0.1e4;
    uint16 internal constant VERIFY_MAX_INTEREST_FEE = 0.5e4;
    uint16 internal constant VERIFY_MAX_ROUTER_FEE_BPS = 50;

    struct OpenMarketsReport {
        address evc;
        address evkFactory;
        address evaultImpl;
        address protocolConfig;
        address nullAdmin;
        address feeCollector;
        address feeOwner;
        uint256 markets;
        uint256 escrows;
    }

    /// @notice A key that should be gone or a setting that should be frozen is not what it must be.
    error VerifyFailed(string what, address found);

    function _verifyOpenMarkets(address marketFactory, address expectedEvc, address expectedFeeOwner)
        internal
        view
        returns (OpenMarketsReport memory r)
    {
        if (marketFactory.code.length == 0) revert VerifyFailed("market factory has no code", marketFactory);
        LaminarMarketFactory f = LaminarMarketFactory(marketFactory);

        // 1. No proxy made by the EVK factory can ever change implementation.
        GenericFactory g = f.evkFactory();
        r.evkFactory = address(g);
        if (g.upgradeAdmin() != address(0)) {
            revert VerifyFailed("GenericFactory.upgradeAdmin is alive", g.upgradeAdmin());
        }
        r.evaultImpl = g.implementation();
        if (r.evaultImpl.code.length == 0) revert VerifyFailed("EVault implementation has no code", r.evaultImpl);

        // 2. The implementation is wired to this chain's EVC and Permit2, with no balance tracker to govern.
        address impl = r.evaultImpl;
        r.evc = _implAddress(impl, bytes4(keccak256("EVC()")));
        if (r.evc != expectedEvc || r.evc.code.length == 0) revert VerifyFailed("EVC is not the expected one", r.evc);
        address permit2 = _implAddress(impl, bytes4(keccak256("permit2Address()")));
        if (permit2 != VERIFY_PERMIT2) revert VerifyFailed("Permit2", permit2);
        address tracker = _implAddress(impl, bytes4(keccak256("balanceTrackerAddress()")));
        if (tracker != address(0)) revert VerifyFailed("balance tracker is set", tracker);

        _verifyFees(r, _implAddress(impl, bytes4(keccak256("protocolConfigAddress()"))), expectedFeeOwner);
        _verifyVaults(r, f, g);
    }

    function _verifyFees(OpenMarketsReport memory r, address protocolConfig, address expectedFeeOwner) private view {
        // 3. ProtocolConfig's admin is the contract with no functions, and the fee settings are the frozen ones.
        ProtocolConfig pc = ProtocolConfig(protocolConfig);
        r.protocolConfig = address(pc);
        r.nullAdmin = pc.admin();
        if (r.nullAdmin.codehash != keccak256(type(LaminarNullAdmin).runtimeCode)) {
            revert VerifyFailed("ProtocolConfig.admin is not LaminarNullAdmin", r.nullAdmin);
        }
        r.feeCollector = pc.feeReceiver();
        (address receiver, uint16 share) = pc.protocolFeeConfig(address(0));
        if (receiver != r.feeCollector || share != VERIFY_PROTOCOL_FEE_SHARE) {
            revert VerifyFailed("protocol fee config", receiver);
        }
        (uint16 minFee, uint16 maxFee) = pc.interestFeeRange(address(0));
        if (minFee != 0 || maxFee != VERIFY_MAX_INTEREST_FEE) revert VerifyFailed("interest fee range", address(pc));

        // 4. The one key left: the fee collector's owner. It must be the expected Safe, with no hand-over pending.
        if (r.feeCollector.code.length == 0) revert VerifyFailed("fee collector has no code", r.feeCollector);
        LaminarFeeCollector fc = LaminarFeeCollector(r.feeCollector);
        r.feeOwner = fc.owner();
        if (r.feeOwner != expectedFeeOwner) revert VerifyFailed("fee collector owner is not FEE_OWNER", r.feeOwner);
        if (fc.pendingOwner() != address(0)) revert VerifyFailed("fee collector hand-over pending", fc.pendingOwner());
    }

    function _verifyVaults(OpenMarketsReport memory r, LaminarMarketFactory f, GenericFactory g) private view {
        // 5. Every market and every escrow vault it uses: made by this factory, not upgradeable, no governor.
        r.markets = f.marketCount();
        for (uint256 i; i < r.markets; ++i) {
            address market = f.marketAt(i);
            _verifyVault(g, market, r.evaultImpl);
            address[] memory escrows = IEVault(market).LTVList();
            for (uint256 j; j < escrows.length; ++j) {
                if (f.assetOfEscrow(escrows[j]) == address(0)) {
                    revert VerifyFailed("collateral is not an escrow", escrows[j]);
                }
                _verifyVault(g, escrows[j], r.evaultImpl);
                ++r.escrows;
            }
        }
    }

    /// @notice The app's fee router: wired to this deployment's EVC, factory and fee collector, owned by the same
    ///         Safe as the collector with no hand-over pending, and every rate within the cap.
    function _verifyFeeRouter(OpenMarketsReport memory r, address router, address marketFactory) internal view {
        if (router.code.length == 0) revert VerifyFailed("fee router has no code", router);
        LaminarFeeRouter fr = LaminarFeeRouter(router);
        if (address(fr.evc()) != r.evc) revert VerifyFailed("fee router EVC", address(fr.evc()));
        if (address(fr.marketFactory()) != marketFactory) {
            revert VerifyFailed("fee router market factory", address(fr.marketFactory()));
        }
        if (fr.feeCollector() != r.feeCollector) revert VerifyFailed("fee router collector", fr.feeCollector());
        if (fr.owner() != r.feeOwner) revert VerifyFailed("fee router owner is not FEE_OWNER", fr.owner());
        if (fr.pendingOwner() != address(0)) revert VerifyFailed("fee router hand-over pending", fr.pendingOwner());
        uint16 cap = fr.MAX_FEE_BPS();
        if (cap != VERIFY_MAX_ROUTER_FEE_BPS) revert VerifyFailed("fee router cap", router);
        for (uint256 i; i < 6; ++i) {
            if (fr.feeBps(LaminarFeeRouter.Action(i)) > cap) revert VerifyFailed("fee router rate", router);
        }
    }

    /// @dev Reads an immutable address from the EVault implementation itself, so the check also works before the
    ///      first market exists. EVK code expects the proxy's 64 bytes of metadata (asset, oracle, unit of account)
    ///      after the calldata and reverts without them; these getters do not use them, so zeros are appended.
    function _implAddress(address impl, bytes4 selector) private view returns (address) {
        (bool ok, bytes memory out) = impl.staticcall(abi.encodePacked(selector, new bytes(64)));
        if (!ok || out.length != 32) revert VerifyFailed("EVault implementation does not answer", impl);
        return abi.decode(out, (address));
    }

    function _verifyVault(GenericFactory g, address vault, address impl) private view {
        if (!g.isProxy(vault)) revert VerifyFailed("vault is not from the EVK factory", vault);
        GenericFactory.ProxyConfig memory c = g.getProxyConfig(vault);
        if (c.upgradeable || c.implementation != impl) revert VerifyFailed("vault is upgradeable", vault);
        if (IEVault(vault).governorAdmin() != address(0)) revert VerifyFailed("vault has a governor", vault);
    }

    /// @notice The EVC a fresh deploy uses. Mainnet's address is the default on mainnet only: on any other chain the
    ///         same address may hold other code, so `EVC` must be given (review finding OM-R1 F-8).
    function _evcFor(uint256 chainId, address fromEnv) internal pure returns (address) {
        if (fromEnv != address(0)) return fromEnv;
        if (chainId != 1) revert VerifyFailed("EVC must be set on this chain", address(0));
        return 0x0C9a3dd6b8F28529d72d7f9cE918D493519EE383;
    }

    /// @notice The EVC an existing deployment runs on, read from its own EVault implementation.
    function _evcOf(address marketFactory) internal view returns (address) {
        if (marketFactory.code.length == 0) revert VerifyFailed("market factory has no code", marketFactory);
        return
            _implAddress(LaminarMarketFactory(marketFactory).evkFactory().implementation(), bytes4(keccak256("EVC()")));
    }
}
