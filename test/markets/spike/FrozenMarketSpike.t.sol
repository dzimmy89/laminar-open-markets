// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {DeployPermit2} from "permit2/test/utils/DeployPermit2.sol";

import {EthereumVaultConnector} from "ethereum-vault-connector/EthereumVaultConnector.sol";
import {IEVC} from "ethereum-vault-connector/interfaces/IEthereumVaultConnector.sol";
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
import {IEVault} from "evk/EVault/IEVault.sol";
import {Base} from "evk/EVault/shared/Base.sol";
import {Errors} from "evk/EVault/shared/Errors.sol";

import {MockBalanceTracker} from "evk-test/mocks/MockBalanceTracker.sol";
import {IRMTestDefault} from "evk-test/mocks/IRMTestDefault.sol";
import {MockPriceOracle} from "evk-test/mocks/MockPriceOracle.sol";

import {MockERC20} from "../../mocks/MockERC20.sol";
import {OpenMarketFactorySpike, NullAdmin} from "./OpenMarketFactorySpike.sol";

/// @notice Phase 0 gate of the Open Markets plan: a market created on the vendored, UNMODIFIED EVK (stock
///         `Governance` module, not the harness's `QuotingGovernance`) and renounced to address(0) is frozen for
///         good, and still lends, liquidates, socialises bad debt and pays fees.
contract FrozenMarketSpikeTest is Test, DeployPermit2 {
    address internal constant USD = address(840);

    EthereumVaultConnector internal evc;
    GenericFactory internal evkFactory;
    ProtocolConfig internal protocolConfig;
    address internal evaultImpl;
    Base.Integrations internal integrations;
    Dispatch.DeployedModules internal modules;
    OpenMarketFactorySpike internal spike;
    MockPriceOracle internal oracle;
    address internal irm;

    MockERC20 internal usdc; // borrow asset (18 decimals in this spike)
    MockERC20 internal wbtc; // collateral
    IEVault internal market;
    IEVault internal escrow;

    address internal deployer = makeAddr("deployer");
    address internal protocolFeeReceiver = makeAddr("protocolFeeReceiver");
    address internal creator = makeAddr("creator");
    address internal creatorFeeReceiver = makeAddr("creatorFeeReceiver");
    address internal lender = makeAddr("lender");
    address internal borrower = makeAddr("borrower");
    address internal liquidator = makeAddr("liquidator");
    address internal stranger = makeAddr("stranger");

    function setUp() public {
        vm.warp(1_704_067_200);
        vm.startPrank(deployer);
        evc = new EthereumVaultConnector();
        evkFactory = new GenericFactory(deployer);
        protocolConfig = new ProtocolConfig(deployer, protocolFeeReceiver);
        integrations = Base.Integrations(
            address(evc),
            address(protocolConfig),
            address(new SequenceRegistry()),
            address(new MockBalanceTracker()),
            deployPermit2()
        );
        modules = Dispatch.DeployedModules({
            initialize: address(new Initialize(integrations)),
            token: address(new Token(integrations)),
            vault: address(new Vault(integrations)),
            borrowing: address(new Borrowing(integrations)),
            liquidation: address(new Liquidation(integrations)),
            riskManager: address(new RiskManager(integrations)),
            balanceForwarder: address(new BalanceForwarder(integrations)),
            governance: address(new Governance(integrations))
        });
        evaultImpl = address(new EVault(integrations, modules));
        evkFactory.setImplementation(evaultImpl);

        // ---- the freeze: protocol-level keys are destroyed before any market exists
        protocolConfig.setProtocolFeeShare(0.1e4); // Laminar's fixed share of every market's interest fee
        protocolConfig.setInterestFeeRange(0, 0.5e4);
        protocolConfig.setAdmin(address(new NullAdmin()));
        evkFactory.setUpgradeAdmin(address(0));
        vm.stopPrank();

        spike = new OpenMarketFactorySpike(evkFactory);
        oracle = new MockPriceOracle();
        irm = address(new IRMTestDefault());
        usdc = new MockERC20("USD Coin", "USDC", 18);
        wbtc = new MockERC20("Wrapped BTC", "WBTC", 18);
        oracle.setPrice(address(usdc), USD, 1e18);
        oracle.setPrice(address(wbtc), USD, 60_000e18);

        market = IEVault(_createMarket(address(usdc), address(wbtc)));
        escrow = IEVault(spike.escrowVaultOf(address(wbtc)));
    }

    function _createMarket(address borrowAsset, address collateral) internal returns (address) {
        OpenMarketFactorySpike.Collateral[] memory cs = new OpenMarketFactorySpike.Collateral[](1);
        cs[0] = OpenMarketFactorySpike.Collateral(collateral, 0.75e4, 0.8e4);
        vm.prank(creator);
        return spike.createMarket(
            OpenMarketFactorySpike.Params({
                borrowAsset: borrowAsset,
                oracle: address(oracle),
                unitOfAccount: USD,
                irm: irm,
                interestFee: 0.1e4,
                feeReceiver: creatorFeeReceiver,
                maxLiquidationDiscount: 0.15e4,
                supplyCap: 0,
                borrowCap: 0,
                collaterals: cs
            })
        );
    }

    function _open(IEVault m, address who, uint256 collateral, uint256 debt) internal {
        wbtc.mint(who, collateral);
        vm.startPrank(who);
        wbtc.approve(address(escrow), type(uint256).max);
        escrow.deposit(collateral, who);
        evc.enableCollateral(who, address(escrow));
        evc.enableController(who, address(m));
        m.borrow(debt, who);
        vm.stopPrank();
        skip(2); // past the 1-second liquidation cool-off
    }

    function _supply(IEVault m, address who, uint256 amount) internal {
        usdc.mint(who, amount);
        vm.startPrank(who);
        usdc.approve(address(m), type(uint256).max);
        m.deposit(amount, who);
        vm.stopPrank();
    }

    // ================================================================================================================
    // 1. Protocol-level keys
    // ================================================================================================================

    function test_FactoryUpgradeAdminIsZeroAndNobodyCanSetImplementation() public {
        assertEq(evkFactory.upgradeAdmin(), address(0));
        address[4] memory callers = [deployer, creator, address(spike), stranger];
        for (uint256 i; i < callers.length; ++i) {
            vm.startPrank(callers[i]);
            vm.expectRevert(GenericFactory.E_Unauthorized.selector);
            evkFactory.setImplementation(evaultImpl);
            vm.expectRevert(GenericFactory.E_Unauthorized.selector);
            evkFactory.setUpgradeAdmin(callers[i]);
            vm.stopPrank();
        }
    }

    function test_ProtocolConfigAdminIsACodeOnlySinkAndEverySetterReverts() public {
        address admin = protocolConfig.admin();
        assertGt(admin.code.length, 0);
        // The sink has no function at all: any call to it fails, so it can never forward a setter.
        (bool ok,) = admin.call(abi.encodeWithSignature("anything()"));
        assertFalse(ok);

        address[4] memory callers = [deployer, creator, address(spike), stranger];
        for (uint256 i; i < callers.length; ++i) {
            vm.startPrank(callers[i]);
            vm.expectRevert(ProtocolConfig.E_OnlyAdmin.selector);
            protocolConfig.setAdmin(callers[i]);
            vm.expectRevert(ProtocolConfig.E_OnlyAdmin.selector);
            protocolConfig.setFeeReceiver(callers[i]);
            vm.expectRevert(ProtocolConfig.E_OnlyAdmin.selector);
            protocolConfig.setProtocolFeeShare(0.5e4);
            vm.expectRevert(ProtocolConfig.E_OnlyAdmin.selector);
            protocolConfig.setInterestFeeRange(0, 1e4);
            vm.expectRevert(ProtocolConfig.E_OnlyAdmin.selector);
            protocolConfig.setVaultInterestFeeRange(address(market), true, 0, 1e4);
            vm.expectRevert(ProtocolConfig.E_OnlyAdmin.selector);
            protocolConfig.setVaultFeeConfig(address(market), true, callers[i], 0.5e4);
            vm.stopPrank();
        }
        (address receiver, uint16 share) = protocolConfig.protocolFeeConfig(address(market));
        assertEq(receiver, protocolFeeReceiver);
        assertEq(share, 0.1e4);
    }

    function test_ProtocolConfigRefusesZeroAdmin_WhyTheSinkIsNeeded() public {
        ProtocolConfig fresh = new ProtocolConfig(address(this), protocolFeeReceiver);
        vm.expectRevert(ProtocolConfig.E_InvalidAdmin.selector);
        fresh.setAdmin(address(0));
    }

    // ================================================================================================================
    // 2. Market-level keys
    // ================================================================================================================

    function test_MarketAndEscrowAreFrozenAtCreation() public view {
        assertEq(market.governorAdmin(), address(0));
        assertEq(escrow.governorAdmin(), address(0));
        assertFalse(evkFactory.getProxyConfig(address(market)).upgradeable);
        assertFalse(evkFactory.getProxyConfig(address(escrow)).upgradeable);
        assertEq(evkFactory.getProxyConfig(address(market)).implementation, evaultImpl);
        assertEq(market.feeReceiver(), creatorFeeReceiver);
        assertEq(market.interestFee(), 0.1e4);
        assertEq(market.LTVBorrow(address(escrow)), 0.75e4);
        assertEq(market.LTVLiquidation(address(escrow)), 0.8e4);
        assertTrue(spike.isMarket(address(market)));
        (address hookTarget, uint32 hookedOps) = market.hookConfig();
        assertEq(hookTarget, address(0));
        assertEq(hookedOps, 0, "no operation is hooked or disabled");
    }

    /// @dev Finding: a vault renounced without first clearing the default hook config can never be used.
    function test_RenouncingBeforeOpeningTheHooksBricksAVault() public {
        vm.startPrank(stranger);
        IEVault v =
            IEVault(evkFactory.createProxy(address(0), false, abi.encodePacked(address(usdc), address(0), address(0))));
        v.setGovernorAdmin(address(0));
        usdc.mint(stranger, 1e18);
        usdc.approve(address(v), 1e18);
        vm.expectRevert(Errors.E_OperationDisabled.selector);
        v.deposit(1e18, stranger);
        vm.stopPrank();
    }

    function _governorCalls(IEVault v) internal view returns (bytes[] memory calls) {
        calls = new bytes[](11);
        calls[0] = abi.encodeCall(v.setGovernorAdmin, (stranger));
        calls[1] = abi.encodeCall(v.setFeeReceiver, (stranger));
        calls[2] = abi.encodeCall(v.setLTV, (address(escrow), 0.9e4, 0.95e4, 0));
        calls[3] = abi.encodeCall(v.setMaxLiquidationDiscount, (0.5e4));
        calls[4] = abi.encodeCall(v.setLiquidationCoolOffTime, (0));
        calls[5] = abi.encodeCall(v.setInterestRateModel, (address(0)));
        calls[6] = abi.encodeCall(v.setHookConfig, (address(0), 0xffff));
        calls[7] = abi.encodeCall(v.setConfigFlags, (1));
        calls[8] = abi.encodeCall(v.setCaps, (1, 1));
        calls[9] = abi.encodeCall(v.setInterestFee, (0.5e4));
        calls[10] = abi.encodeCall(v.setLTV, (address(escrow), 0, 0, 0));
    }

    function test_EveryGovernorFunctionRevertsForEveryCaller() public {
        IEVault[2] memory vaults = [market, escrow];
        address[6] memory callers = [deployer, creator, address(spike), stranger, address(evkFactory), address(0)];
        for (uint256 k; k < vaults.length; ++k) {
            bytes[] memory calls = _governorCalls(vaults[k]);
            for (uint256 i; i < callers.length; ++i) {
                for (uint256 j; j < calls.length; ++j) {
                    // A direct call.
                    vm.prank(callers[i]);
                    (bool ok, bytes memory ret) = address(vaults[k]).call(calls[j]);
                    // address(0) can never sign; the prank only shows what the modifier compares against.
                    if (callers[i] == address(0)) continue;
                    assertFalse(ok, "direct call must revert");
                    assertEq(bytes4(ret), Errors.E_Unauthorized.selector);
                    // Through the EVC, on behalf of the caller's own account.
                    vm.prank(callers[i]);
                    (ok,) = address(evc).call(abi.encodeCall(IEVC.call, (address(vaults[k]), callers[i], 0, calls[j])));
                    assertFalse(ok, "EVC call must revert");
                }
            }
        }
    }

    /// @dev The one path that could reach `governorAdmin == address(0)`: the EVC reporting a zero on-behalf-of
    ///      account. The EVC refuses to authenticate account zero on every entry point.
    function test_EvcNeverAuthenticatesAccountZero() public {
        bytes[] memory calls = _governorCalls(market);
        for (uint256 j; j < calls.length; ++j) {
            vm.startPrank(stranger);
            (bool ok,) = address(evc).call(abi.encodeCall(IEVC.call, (address(market), address(0), 0, calls[j])));
            assertFalse(ok, "evc.call with account zero must revert");

            IEVC.BatchItem[] memory items = new IEVC.BatchItem[](1);
            items[0] = IEVC.BatchItem(address(market), address(0), 0, calls[j]);
            (ok,) = address(evc).call(abi.encodeCall(IEVC.batch, (items)));
            assertFalse(ok, "evc.batch with account zero must revert");

            (ok,) =
                address(evc).call(abi.encodeCall(IEVC.controlCollateral, (address(market), address(0), 0, calls[j])));
            assertFalse(ok, "evc.controlCollateral with account zero must revert");
            vm.stopPrank();
        }
        assertEq(market.governorAdmin(), address(0));
    }

    /// @dev Even a factory whose upgrade admin is alive cannot move a non-upgradeable proxy to new code.
    function test_NonUpgradeableProxyIgnoresANewImplementation() public {
        GenericFactory live = new GenericFactory(address(this));
        live.setImplementation(evaultImpl);
        address fixedProxy =
            live.createProxy(address(0), false, abi.encodePacked(address(usdc), address(0), address(0)));
        address beaconProxy =
            live.createProxy(address(0), true, abi.encodePacked(address(usdc), address(0), address(0)));
        address impl2 = address(new EVault(integrations, modules));
        live.setImplementation(impl2);
        assertEq(live.getProxyConfig(fixedProxy).implementation, evaultImpl, "fixed proxy keeps its code");
        assertEq(live.getProxyConfig(beaconProxy).implementation, impl2, "an upgradeable proxy would have moved");
        // The fixed proxy has the implementation address baked into its bytecode; the beacon proxy does not.
        assertTrue(_contains(fixedProxy.code, abi.encodePacked(evaultImpl)));
        assertFalse(_contains(fixedProxy.code, abi.encodePacked(address(live))));
    }

    function _contains(bytes memory hay, bytes memory needle) internal pure returns (bool) {
        if (needle.length > hay.length) return false;
        for (uint256 i; i <= hay.length - needle.length; ++i) {
            bool m = true;
            for (uint256 j; j < needle.length; ++j) {
                if (hay[i + j] != needle[j]) {
                    m = false;
                    break;
                }
            }
            if (m) return true;
        }
        return false;
    }

    // ================================================================================================================
    // 3. A frozen market still works
    // ================================================================================================================

    function test_AnyoneCanCreateAMarketAndTheEscrowIsShared() public {
        MockERC20 dai = new MockERC20("Dai", "DAI", 18);
        oracle.setPrice(address(dai), USD, 1e18);
        vm.prank(stranger);
        OpenMarketFactorySpike.Collateral[] memory cs = new OpenMarketFactorySpike.Collateral[](1);
        cs[0] = OpenMarketFactorySpike.Collateral(address(wbtc), 0.5e4, 0.6e4);
        address m2 = spike.createMarket(
            OpenMarketFactorySpike.Params(address(dai), address(oracle), USD, irm, 0, address(0), 0.1e4, 0, 0, cs)
        );
        assertEq(IEVault(m2).governorAdmin(), address(0));
        assertEq(spike.escrowVaultOf(address(wbtc)), address(escrow), "one canonical escrow per asset");
        assertEq(IEVault(m2).LTVLiquidation(address(escrow)), 0.6e4);
    }

    function test_LendBorrowAccrueLiquidateRepayWithdrawAndFees() public {
        _supply(market, lender, 1_000_000e18);
        _open(market, borrower, 1e18, 40_000e18); // 1 BTC at 60k, borrow 40k (max 45k)

        // Over the borrow LTV: refused.
        vm.prank(borrower);
        vm.expectRevert(Errors.E_AccountLiquidity.selector);
        market.borrow(6000e18, borrower);

        skip(180 days);
        assertGt(market.debtOf(borrower), 40_000e18, "interest accrued");

        // Fees: anyone converts; the split is the frozen 10% protocol / 90% creator.
        vm.prank(stranger);
        market.convertFees();
        uint256 protocolShares = market.balanceOf(protocolFeeReceiver);
        uint256 creatorShares = market.balanceOf(creatorFeeReceiver);
        assertGt(protocolShares, 0);
        assertApproxEqRel(creatorShares, protocolShares * 9, 1e12);

        // Price falls 20%: 48k of collateral * 0.8 = 38.4k < debt, so the position is liquidatable by anyone.
        oracle.setPrice(address(wbtc), USD, 48_000e18);
        usdc.mint(liquidator, 100_000e18);
        wbtc.mint(liquidator, 5e18);
        vm.startPrank(liquidator);
        wbtc.approve(address(escrow), type(uint256).max);
        usdc.approve(address(market), type(uint256).max);
        escrow.deposit(5e18, liquidator);
        evc.enableCollateral(liquidator, address(escrow));
        evc.enableController(liquidator, address(market));
        (uint256 maxRepay, uint256 maxYield) = market.checkLiquidation(liquidator, borrower, address(escrow));
        assertGt(maxRepay, 0);
        market.liquidate(borrower, address(escrow), maxRepay, 0);
        market.repay(type(uint256).max, liquidator);
        evc.disableController(liquidator);
        vm.stopPrank();
        assertGt(escrow.balanceOf(liquidator), 5e18, "liquidator was paid in collateral");
        assertGt(maxYield, 0);

        // Whatever is left, the borrower can always repay and take collateral out.
        uint256 left = market.debtOf(borrower);
        if (left > 0) {
            usdc.mint(borrower, left);
            vm.startPrank(borrower);
            usdc.approve(address(market), type(uint256).max);
            market.repay(type(uint256).max, borrower);
            vm.stopPrank();
        }
        vm.startPrank(borrower);
        market.disableController();
        escrow.redeem(escrow.balanceOf(borrower), borrower, borrower);
        vm.stopPrank();

        // The lender exits with principal plus interest.
        vm.startPrank(lender);
        uint256 out = market.redeem(market.balanceOf(lender), lender, lender);
        vm.stopPrank();
        assertGt(out, 1_000_000e18);
    }

    /// @dev The oracle design rests on this: EVK checks new borrows against bid (collateral) and ask (debt), and
    ///      checks liquidation against the mid price.
    function test_WideBidAskBlocksBorrowingButNotLiquidationAtMid() public {
        _supply(market, lender, 1_000_000e18);
        _open(market, borrower, 1e18, 40_000e18);

        // Sources disagree: bid 50k, ask 70k, mid still 60k. Health at mid is fine, so no liquidation...
        oracle.setPrices(address(wbtc), USD, 50_000e18, 70_000e18);
        (uint256 maxRepay,) = market.checkLiquidation(liquidator, borrower, address(escrow));
        assertEq(maxRepay, 0, "mid price says healthy");
        // ...but a new borrow is valued at the bid: 50k * 0.75 = 37.5k < 40k + 1.
        vm.prank(borrower);
        vm.expectRevert(Errors.E_AccountLiquidity.selector);
        market.borrow(1e18, borrower);

        // The mid falls while bid/ask stay wide: liquidation follows the mid.
        oracle.setPrice(address(wbtc), USD, 48_000e18);
        (maxRepay,) = market.checkLiquidation(liquidator, borrower, address(escrow));
        assertGt(maxRepay, 0, "mid price says liquidatable");
    }

    function test_BadDebtIsSocialisedInsideOneMarketOnly() public {
        // A second market that shares the same WBTC escrow vault.
        MockERC20 dai = new MockERC20("Dai", "DAI", 18);
        oracle.setPrice(address(dai), USD, 1e18);
        IEVault m2 = IEVault(_createMarket(address(dai), address(wbtc)));
        dai.mint(lender, 500_000e18);
        vm.startPrank(lender);
        dai.approve(address(m2), type(uint256).max);
        m2.deposit(500_000e18, lender);
        vm.stopPrank();
        _supply(market, lender, 100_000e18);
        _open(market, borrower, 1e18, 40_000e18);

        uint256 m2AssetsBefore = m2.totalAssets();
        uint256 m2SharePriceBefore = m2.convertToAssets(1e18);
        uint256 sharePriceBefore = market.convertToAssets(1e18);

        // The collateral collapses below the debt: after liquidation there is nothing left to seize.
        oracle.setPrice(address(wbtc), USD, 20_000e18);
        usdc.mint(liquidator, 100_000e18);
        wbtc.mint(liquidator, 10e18);
        vm.startPrank(liquidator);
        wbtc.approve(address(escrow), type(uint256).max);
        usdc.approve(address(market), type(uint256).max);
        escrow.deposit(10e18, liquidator);
        evc.enableCollateral(liquidator, address(escrow));
        evc.enableController(liquidator, address(market));
        (uint256 maxRepay,) = market.checkLiquidation(liquidator, borrower, address(escrow));
        market.liquidate(borrower, address(escrow), maxRepay, 0);
        vm.stopPrank();

        assertEq(escrow.balanceOf(borrower), 0, "all collateral seized");
        assertEq(market.debtOf(borrower), 0, "remaining debt written off");
        assertLt(market.convertToAssets(1e18), sharePriceBefore, "this market's lenders took the loss");
        assertEq(m2.totalAssets(), m2AssetsBefore, "the other market is untouched");
        assertEq(m2.convertToAssets(1e18), m2SharePriceBefore);
    }
}
