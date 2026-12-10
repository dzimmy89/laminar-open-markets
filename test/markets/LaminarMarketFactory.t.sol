// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {IEVC} from "ethereum-vault-connector/interfaces/IEthereumVaultConnector.sol";
import {GenericFactory} from "evk/GenericFactory/GenericFactory.sol";
import {ProtocolConfig} from "evk/ProtocolConfig/ProtocolConfig.sol";
import {IEVault} from "evk/EVault/IEVault.sol";
import {Errors} from "evk/EVault/shared/Errors.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {MockERC20} from "../mocks/MockERC20.sol";
import {MockAssetOracle} from "./mocks/MockAssetOracle.sol";
import {OpenMarketsTestBase} from "./OpenMarketsTestBase.sol";
import {ILaminarMarketFactory} from "../../src/markets/ILaminarMarketFactory.sol";
import {LaminarMarketFactory} from "../../src/markets/LaminarMarketFactory.sol";
import {LaminarMarketOracle} from "../../src/markets/LaminarMarketOracle.sol";
import {LaminarFeeCollector} from "../../src/markets/LaminarFeeCollector.sol";
import {IFactory} from "evk-periphery/BaseFactory/interfaces/IFactory.sol";
import {IRMTestDefault} from "evk-test/mocks/IRMTestDefault.sol";

/// @notice Open Markets phase 1: the deployment is keyless, every market is frozen at creation, broken parameters are
///         refused, and frozen markets lend, liquidate, isolate bad debt and pay the fixed fee split.
contract LaminarMarketFactoryTest is OpenMarketsTestBase {
    IFactory internal kink;
    IFactory internal adaptive;

    function setUp() public override {
        super.setUp();
        kink = IFactory(address(d.kinkIrmFactory));
        adaptive = IFactory(address(d.adaptiveIrmFactory));
    }

    // ================================================================================================================
    // 1. Deployment: no key survives
    // ================================================================================================================

    function test_DeploymentDestroysEveryAdminKey() public {
        assertEq(d.evkFactory.upgradeAdmin(), address(0));
        assertEq(d.protocolConfig.admin(), address(d.nullAdmin));
        assertEq(address(d.nullAdmin).code.length > 0, true);
        (address receiver, uint16 share) = d.protocolConfig.protocolFeeConfig(address(market));
        assertEq(receiver, address(d.feeCollector));
        assertEq(share, 0.1e4);

        address[4] memory callers = [deployer, laminarSafe, address(factory), stranger];
        for (uint256 i; i < callers.length; ++i) {
            vm.startPrank(callers[i]);
            vm.expectRevert(GenericFactory.E_Unauthorized.selector);
            d.evkFactory.setImplementation(address(1));
            vm.expectRevert(GenericFactory.E_Unauthorized.selector);
            d.evkFactory.setUpgradeAdmin(callers[i]);
            vm.expectRevert(ProtocolConfig.E_OnlyAdmin.selector);
            d.protocolConfig.setAdmin(callers[i]);
            vm.expectRevert(ProtocolConfig.E_OnlyAdmin.selector);
            d.protocolConfig.setFeeReceiver(callers[i]);
            vm.expectRevert(ProtocolConfig.E_OnlyAdmin.selector);
            d.protocolConfig.setProtocolFeeShare(0.5e4);
            vm.expectRevert(ProtocolConfig.E_OnlyAdmin.selector);
            d.protocolConfig.setInterestFeeRange(0, 1e4);
            vm.expectRevert(ProtocolConfig.E_OnlyAdmin.selector);
            d.protocolConfig.setVaultInterestFeeRange(address(market), true, 0, 1e4);
            vm.expectRevert(ProtocolConfig.E_OnlyAdmin.selector);
            d.protocolConfig.setVaultFeeConfig(address(market), true, callers[i], 0.5e4);
            vm.stopPrank();
        }
    }

    function test_FactoryRefusesAnEvkFactoryWithALiveUpgradeAdmin() public {
        GenericFactory live = new GenericFactory(address(this));
        live.setImplementation(d.evaultImpl);
        vm.expectRevert(ILaminarMarketFactory.NotFrozenFactory.selector);
        new LaminarMarketFactory(live, kink, adaptive);

        GenericFactory empty = new GenericFactory(address(this));
        empty.setUpgradeAdmin(address(0));
        vm.expectRevert(ILaminarMarketFactory.NotFrozenFactory.selector);
        new LaminarMarketFactory(empty, kink, adaptive);
    }

    function test_FactoryRefusesMissingIrmFactories() public {
        address none = makeAddr("noIrmFactory");
        vm.expectRevert(abi.encodeWithSelector(ILaminarMarketFactory.BadIrmFactory.selector, none));
        new LaminarMarketFactory(d.evkFactory, IFactory(none), adaptive);
        vm.expectRevert(abi.encodeWithSelector(ILaminarMarketFactory.BadIrmFactory.selector, none));
        new LaminarMarketFactory(d.evkFactory, kink, IFactory(none));
    }

    /// @dev Review finding F-1: an IRM that is not an IRM-factory deployment is refused, including an empty address
    ///      that could get code later through CREATE2 and an ordinary contract that could be a proxy.
    function test_RefusesAnIrmThatIsNotAFactoryDeployment() public {
        ILaminarMarketFactory.MarketParams memory p = _params();
        address empty = makeAddr("futureCreate2Irm");
        p.irm = empty;
        _expectCreateRevert(p, abi.encodeWithSelector(ILaminarMarketFactory.BadIrm.selector, empty));

        address loose = address(new IRMTestDefault()); // same model as the factory IRM, but not from a factory
        p.irm = loose;
        _expectCreateRevert(p, abi.encodeWithSelector(ILaminarMarketFactory.BadIrm.selector, loose));
    }

    function test_AcceptsNoIrmOrEitherFactorysIrm() public {
        ILaminarMarketFactory.MarketParams memory p = _params();
        p.irm = address(0);
        (address m,) = _create(creator, p);
        assertEq(IEVault(m).interestRateModel(), address(0));

        p = _params();
        int256 year = 365 days;
        p.irm = d.adaptiveIrmFactory.deploy(0.9e18, 0.04e18 / year, 0.01e18 / year, 2e18 / year, 4e18, 50e18 / year);
        (m,) = _create(creator, p);
        assertEq(IEVault(m).interestRateModel(), p.irm);
    }

    // ================================================================================================================
    // 2. Every market and escrow is frozen at creation
    // ================================================================================================================

    function test_MarketIsConfiguredAndFrozen() public view {
        assertEq(market.governorAdmin(), address(0));
        assertEq(market.asset(), address(usdc));
        assertEq(market.oracle(), marketOracle);
        assertEq(market.unitOfAccount(), USD);
        assertEq(market.interestRateModel(), irm);
        assertEq(market.interestFee(), 0.1e4);
        assertEq(market.feeReceiver(), creatorFeeReceiver);
        assertEq(market.maxLiquidationDiscount(), 0.15e4);
        assertEq(market.liquidationCoolOffTime(), 1);
        assertEq(market.LTVBorrow(address(wbtcEscrow)), 0.75e4);
        assertEq(market.LTVLiquidation(address(wbtcEscrow)), 0.8e4);
        assertEq(market.LTVBorrow(address(wethEscrow)), 0.7e4);
        assertEq(market.LTVLiquidation(address(wethEscrow)), 0.78e4);
        assertEq(market.LTVList().length, 2);
        (address hookTarget, uint32 hookedOps) = market.hookConfig();
        assertEq(hookTarget, address(0));
        assertEq(hookedOps, 0);
        assertFalse(d.evkFactory.getProxyConfig(address(market)).upgradeable);
        assertTrue(factory.isMarket(address(market)));
        assertEq(factory.marketCount(), 1);
        assertEq(factory.marketAt(0), address(market));

        IEVault[2] memory escrows = [wbtcEscrow, wethEscrow];
        for (uint256 i; i < 2; ++i) {
            assertEq(escrows[i].governorAdmin(), address(0));
            assertEq(escrows[i].oracle(), address(0), "escrow vaults never borrow");
            assertEq(escrows[i].LTVList().length, 0);
            (hookTarget, hookedOps) = escrows[i].hookConfig();
            assertEq(hookedOps, 0);
            assertFalse(d.evkFactory.getProxyConfig(address(escrows[i])).upgradeable);
            assertEq(factory.assetOfEscrow(address(escrows[i])), escrows[i].asset());
            assertFalse(factory.isMarket(address(escrows[i])));
        }
    }

    function test_EveryGovernorFunctionRevertsForEveryCaller() public {
        IEVault[3] memory vaults = [market, wbtcEscrow, wethEscrow];
        address[5] memory callers = [deployer, creator, address(factory), stranger, laminarSafe];
        for (uint256 k; k < vaults.length; ++k) {
            IEVault v = vaults[k];
            bytes[] memory calls = new bytes[](11);
            calls[0] = abi.encodeCall(v.setGovernorAdmin, (stranger));
            calls[1] = abi.encodeCall(v.setFeeReceiver, (stranger));
            calls[2] = abi.encodeCall(v.setLTV, (address(wbtcEscrow), 0.9e4, 0.95e4, 0));
            calls[3] = abi.encodeCall(v.setMaxLiquidationDiscount, (0.5e4));
            calls[4] = abi.encodeCall(v.setLiquidationCoolOffTime, (0));
            calls[5] = abi.encodeCall(v.setInterestRateModel, (address(0)));
            calls[6] = abi.encodeCall(v.setHookConfig, (address(0), 0xffff));
            calls[7] = abi.encodeCall(v.setConfigFlags, (1));
            calls[8] = abi.encodeCall(v.setCaps, (1, 1));
            calls[9] = abi.encodeCall(v.setInterestFee, (0.5e4));
            calls[10] = abi.encodeCall(v.setLTV, (address(wbtcEscrow), 0, 0, 0));
            for (uint256 i; i < callers.length; ++i) {
                for (uint256 j; j < calls.length; ++j) {
                    vm.prank(callers[i]);
                    (bool ok, bytes memory ret) = address(v).call(calls[j]);
                    assertFalse(ok);
                    assertEq(bytes4(ret), Errors.E_Unauthorized.selector);
                    vm.prank(callers[i]);
                    (ok,) = address(evc).call(abi.encodeCall(IEVC.call, (address(v), callers[i], 0, calls[j])));
                    assertFalse(ok);
                }
            }
        }
    }

    function test_AnyoneCreatesMarketsAndEscrowsAreShared() public {
        MockERC20 dai = new MockERC20("Dai", "DAI", 18);
        MockAssetOracle daiOracle = new MockAssetOracle(address(dai), 18, USD, 1e18);
        ILaminarMarketFactory.MarketParams memory p = _params();
        p.borrowAsset = address(dai);
        p.borrowAssetOracle = address(daiOracle);
        p.interestFee = 0;
        p.feeReceiver = address(0);
        (address m2,) = _create(stranger, p);
        assertEq(IEVault(m2).governorAdmin(), address(0));
        assertEq(IEVault(m2).LTVBorrow(address(wbtcEscrow)), 0.75e4, "same canonical escrow");
        assertEq(factory.escrowVaultOf(address(wbtc)), address(wbtcEscrow));
        assertEq(factory.marketCount(), 2);
        // A zero interest fee means nothing accrues to either receiver.
        assertEq(IEVault(m2).interestFee(), 0);
    }

    function test_EscrowOfIsIdempotentAndPermissionless() public {
        vm.prank(stranger);
        assertEq(factory.escrowOf(address(wbtc)), address(wbtcEscrow));
        MockERC20 link = new MockERC20("Chainlink", "LINK", 18);
        vm.prank(stranger);
        address e = factory.escrowOf(address(link));
        assertEq(IEVault(e).governorAdmin(), address(0));
        assertEq(factory.assetOfEscrow(e), address(link));
        vm.expectRevert(abi.encodeWithSelector(ILaminarMarketFactory.BadAsset.selector, address(0xdead)));
        factory.escrowOf(address(0xdead));
    }

    function test_UnitOfAccountAsBorrowAssetNeedsNoOracle() public {
        ILaminarMarketFactory.MarketParams memory p = _params();
        p.unitOfAccount = address(usdc);
        p.borrowAssetOracle = address(0);
        p.collaterals[0].oracle = address(new MockAssetOracle(address(wbtc), 8, address(usdc), 60_000e6));
        p.collaterals[1].oracle = address(new MockAssetOracle(address(weth), 18, address(usdc), 3000e6));
        (address m, address o) = _create(stranger, p);
        assertEq(LaminarMarketOracle(o).getQuote(5e6, address(usdc), address(usdc)), 5e6);
        _supply(IEVault(m), lender, 100_000e6);
        _depositCollateral(wbtcEscrow, borrower, 1e8);
        _borrow(IEVault(m), borrower, 44_000e6);
        assertApproxEqRel(IEVault(m).debtOf(borrower), 44_000e6, 1e12);
    }

    // ================================================================================================================
    // 3. Broken parameters are refused
    // ================================================================================================================

    function _expectCreateRevert(ILaminarMarketFactory.MarketParams memory p, bytes memory err) internal {
        vm.prank(creator);
        vm.expectRevert(err);
        factory.createMarket(p);
    }

    function test_RefusesBadCollateralCounts() public {
        ILaminarMarketFactory.MarketParams memory p = _params();
        p.collaterals = new ILaminarMarketFactory.CollateralParams[](0);
        _expectCreateRevert(p, abi.encodeWithSelector(ILaminarMarketFactory.BadCollateralCount.selector, 0));

        p.collaterals = new ILaminarMarketFactory.CollateralParams[](11);
        _expectCreateRevert(p, abi.encodeWithSelector(ILaminarMarketFactory.BadCollateralCount.selector, 11));
    }

    function test_RefusesDuplicateOrSelfCollateral() public {
        ILaminarMarketFactory.MarketParams memory p = _params();
        p.collaterals[1] = p.collaterals[0];
        _expectCreateRevert(
            p, abi.encodeWithSelector(ILaminarMarketFactory.DuplicateCollateral.selector, address(wbtc))
        );

        p = _params();
        p.collaterals[1].asset = address(usdc);
        p.collaterals[1].oracle = address(usdcOracle);
        _expectCreateRevert(
            p, abi.encodeWithSelector(ILaminarMarketFactory.CollateralIsBorrowAsset.selector, address(usdc))
        );
    }

    function test_RefusesBadLTVs() public {
        uint16[2][4] memory bad = [[uint16(0), uint16(0.8e4)], [0.8e4, 0.8e4], [0.9e4, 0.8e4], [0.9e4, 0.9801e4]];
        for (uint256 i; i < bad.length; ++i) {
            ILaminarMarketFactory.MarketParams memory p = _params();
            p.collaterals[0].borrowLTV = bad[i][0];
            p.collaterals[0].liquidationLTV = bad[i][1];
            _expectCreateRevert(
                p, abi.encodeWithSelector(ILaminarMarketFactory.BadLTV.selector, address(wbtc), bad[i][0], bad[i][1])
            );
        }
    }

    function test_RefusesBadFeesAndDiscounts() public {
        ILaminarMarketFactory.MarketParams memory p = _params();
        p.interestFee = 0.5001e4;
        _expectCreateRevert(p, abi.encodeWithSelector(ILaminarMarketFactory.BadInterestFee.selector, 0.5001e4));

        p = _params();
        p.feeReceiver = address(0);
        _expectCreateRevert(p, abi.encodeWithSelector(ILaminarMarketFactory.ZeroFeeReceiver.selector));

        p = _params();
        p.maxLiquidationDiscount = 99;
        _expectCreateRevert(p, abi.encodeWithSelector(ILaminarMarketFactory.BadLiquidationDiscount.selector, 99));
        p.maxLiquidationDiscount = 2001;
        _expectCreateRevert(p, abi.encodeWithSelector(ILaminarMarketFactory.BadLiquidationDiscount.selector, 2001));
    }

    function test_RefusesMissingOrBrokenOracles() public {
        ILaminarMarketFactory.MarketParams memory p = _params();
        p.borrowAssetOracle = address(0);
        _expectCreateRevert(p, abi.encodeWithSelector(ILaminarMarketFactory.MissingOracle.selector, address(usdc)));

        p = _params();
        p.collaterals[1].oracle = address(0);
        _expectCreateRevert(p, abi.encodeWithSelector(ILaminarMarketFactory.MissingOracle.selector, address(weth)));

        p = _params();
        p.collaterals[0].oracle = address(wethOracle); // wrong pair
        _expectCreateRevert(p, abi.encodeWithSelector(ILaminarMarketFactory.OracleCannotPrice.selector, address(wbtc)));

        p = _params();
        wethOracle.setDead(true);
        _expectCreateRevert(p, abi.encodeWithSelector(ILaminarMarketFactory.OracleCannotPrice.selector, address(weth)));
        wethOracle.setDead(false);

        p = _params();
        usdcOracle.setPrice(0);
        _expectCreateRevert(p, abi.encodeWithSelector(ILaminarMarketFactory.OracleCannotPrice.selector, address(usdc)));
        usdcOracle.setPrice(1e18);

        p = _params();
        p.collaterals[0].oracle = address(0xbeef); // no code: the call reverts
        _expectCreateRevert(p, abi.encodeWithSelector(ILaminarMarketFactory.OracleCannotPrice.selector, address(wbtc)));
    }

    function test_RefusesBadAssetsAndUnitOfAccount() public {
        ILaminarMarketFactory.MarketParams memory p = _params();
        p.unitOfAccount = address(0);
        _expectCreateRevert(p, abi.encodeWithSelector(ILaminarMarketFactory.BadUnitOfAccount.selector));

        p = _params();
        p.borrowAsset = address(0x1234);
        _expectCreateRevert(p, abi.encodeWithSelector(ILaminarMarketFactory.BadAsset.selector, address(0x1234)));

        p = _params();
        p.collaterals[0].asset = address(new NoDecimals());
        _expectCreateRevert(p, abi.encodeWithSelector(ILaminarMarketFactory.BadAsset.selector, p.collaterals[0].asset));
    }

    /// @dev OM-R1 L-1 and L-2: an escrow or a market of this deployment is never an asset. As collateral, an
    ///      escrow-of-escrow would be priced at creation through the underlying's oracle and at runtime through the
    ///      creator's; as the borrow asset against its own underlying, it would lend X against escrowed X.
    function test_RefusesThisDeploymentsVaultsAsAssets() public {
        ILaminarMarketFactory.MarketParams memory p = _params();
        p.collaterals[0].asset = address(wbtcEscrow);
        _expectCreateRevert(p, abi.encodeWithSelector(ILaminarMarketFactory.BadAsset.selector, address(wbtcEscrow)));

        p = _params();
        p.collaterals[0].asset = address(market);
        _expectCreateRevert(p, abi.encodeWithSelector(ILaminarMarketFactory.BadAsset.selector, address(market)));

        p = _params();
        address usdcEscrow = factory.escrowOf(address(usdc));
        p.borrowAsset = usdcEscrow;
        p.collaterals[1].asset = address(usdc);
        p.collaterals[1].oracle = address(usdcOracle);
        _expectCreateRevert(p, abi.encodeWithSelector(ILaminarMarketFactory.BadAsset.selector, usdcEscrow));

        vm.expectRevert(abi.encodeWithSelector(ILaminarMarketFactory.BadAsset.selector, address(wbtcEscrow)));
        factory.escrowOf(address(wbtcEscrow));
    }

    /// @dev OM-R1 I-4: the collector's owner can rotate but never renounce, or every protocol fee share is stuck.
    function test_FeeCollectorCannotBeRenounced() public {
        vm.prank(laminarSafe);
        vm.expectRevert(LaminarFeeCollector.RenounceDisabled.selector);
        d.feeCollector.renounceOwnership();
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        d.feeCollector.renounceOwnership();
        assertEq(d.feeCollector.owner(), laminarSafe);
    }

    function testFuzz_LTVsEitherRefusedOrFrozenAsGiven(uint16 borrowLTV, uint16 liquidationLTV) public {
        ILaminarMarketFactory.MarketParams memory p = _params();
        p.collaterals[0].borrowLTV = borrowLTV;
        p.collaterals[0].liquidationLTV = liquidationLTV;
        bool valid = borrowLTV > 0 && borrowLTV < liquidationLTV && liquidationLTV <= 9800;
        vm.prank(stranger);
        if (!valid) {
            vm.expectRevert(
                abi.encodeWithSelector(ILaminarMarketFactory.BadLTV.selector, address(wbtc), borrowLTV, liquidationLTV)
            );
            factory.createMarket(p);
            return;
        }
        (address m,) = factory.createMarket(p);
        assertEq(IEVault(m).governorAdmin(), address(0));
        assertEq(IEVault(m).LTVBorrow(address(wbtcEscrow)), borrowLTV);
        assertEq(IEVault(m).LTVLiquidation(address(wbtcEscrow)), liquidationLTV);
    }

    // ================================================================================================================
    // 4. The market oracle
    // ================================================================================================================

    function test_OracleResolvesEscrowSharesThroughTheEscrowRate() public {
        LaminarMarketOracle o = LaminarMarketOracle(marketOracle);
        assertEq(o.factory(), address(factory));
        assertEq(o.unitOfAccount(), USD);
        assertEq(o.oracleOf(address(wbtc)), address(wbtcOracle));
        assertEq(o.assets().length, 3);

        _depositCollateral(wbtcEscrow, borrower, 2e8);
        uint256 shares = wbtcEscrow.balanceOf(borrower);
        assertEq(o.getQuote(shares, address(wbtcEscrow), USD), 120_000e18);
        assertEq(o.getQuote(1e8, address(wbtc), USD), 60_000e18);
        assertEq(o.getQuote(1e6, address(usdc), USD), 1e18);

        wbtcOracle.setSpread(100);
        (uint256 bid, uint256 ask) = o.getQuotes(shares, address(wbtcEscrow), USD);
        assertEq(bid, 118_800e18);
        assertEq(ask, 121_200e18);
    }

    function test_OracleRefusesOtherPairs() public {
        LaminarMarketOracle o = LaminarMarketOracle(marketOracle);
        vm.expectRevert(
            abi.encodeWithSelector(LaminarMarketOracle.PriceOracle_NotSupported.selector, address(wbtc), address(usdc))
        );
        o.getQuote(1e8, address(wbtc), address(usdc));
        MockERC20 other = new MockERC20("Other", "OTH", 18);
        vm.expectRevert(
            abi.encodeWithSelector(LaminarMarketOracle.PriceOracle_NotSupported.selector, address(other), USD)
        );
        o.getQuote(1e18, address(other), USD);
        // An escrow of an asset this market does not list is not priced either.
        address linkEscrow = factory.escrowOf(address(other));
        vm.expectRevert(abi.encodeWithSelector(LaminarMarketOracle.PriceOracle_NotSupported.selector, linkEscrow, USD));
        o.getQuote(1e18, linkEscrow, USD);
    }

    function test_OracleConstructorRefusesBadConfig() public {
        address[] memory a = new address[](2);
        address[] memory o = new address[](2);
        a[0] = address(wbtc);
        a[1] = address(wbtc);
        o[0] = address(wbtcOracle);
        o[1] = address(wbtcOracle);
        vm.expectRevert(LaminarMarketOracle.BadConfig.selector);
        new LaminarMarketOracle(USD, a, o); // duplicate
        a[1] = USD;
        vm.expectRevert(LaminarMarketOracle.BadConfig.selector);
        new LaminarMarketOracle(USD, a, o); // the unit of account itself
        a[1] = address(weth);
        o[1] = address(0);
        vm.expectRevert(LaminarMarketOracle.BadConfig.selector);
        new LaminarMarketOracle(USD, a, o); // zero oracle
        vm.expectRevert(LaminarMarketOracle.BadConfig.selector);
        new LaminarMarketOracle(address(0), new address[](0), new address[](0));
        vm.expectRevert(LaminarMarketOracle.BadConfig.selector);
        new LaminarMarketOracle(USD, a, new address[](1));
    }

    /// @dev EVK uses the bid/ask (`getQuotes`) for new borrows and the mid (`getQuote`) for liquidation. An oracle
    ///      whose sources disagree widens the spread: new risk stops, liquidation keeps working at the fair price.
    function test_WideSpreadBlocksBorrowingButLiquidationRunsAtMid() public {
        _supply(market, lender, 1_000_000e6);
        _depositCollateral(wbtcEscrow, borrower, 1e8);
        _borrow(market, borrower, 40_000e6);

        wbtcOracle.setSpread(1000); // 10%: collateral bid 54k * 0.75 = 40.5k
        vm.prank(borrower);
        vm.expectRevert(Errors.E_AccountLiquidity.selector);
        market.borrow(1000e6, borrower);

        (uint256 collateralValue, uint256 liabilityValue) = market.accountLiquidity(borrower, true);
        assertGt(collateralValue, liabilityValue, "healthy at mid");
        wbtcOracle.setPrice(48_000e18); // 48k * 0.8 = 38.4k < 40k at mid
        (collateralValue, liabilityValue) = market.accountLiquidity(borrower, true);
        assertLt(collateralValue, liabilityValue);
        (uint256 maxRepay,) = market.checkLiquidation(liquidator, borrower, address(wbtcEscrow));
        assertGt(maxRepay, 0);
    }

    // ================================================================================================================
    // 5. A frozen market lends, liquidates, isolates bad debt and pays the fixed fee split
    // ================================================================================================================

    function test_FullLifecycleAndTheTenNinetyFeeSplit() public {
        _supply(market, lender, 1_000_000e6);
        _depositCollateral(wbtcEscrow, borrower, 1e8);
        _depositCollateral(wethEscrow, borrower, 5e18);
        _borrow(market, borrower, 50_000e6); // max 45k + 10.5k = 55.5k

        skip(180 days);
        assertGt(market.debtOf(borrower), 50_000e6);
        vm.prank(stranger);
        market.convertFees();
        uint256 protocolShares = market.balanceOf(address(d.feeCollector));
        uint256 creatorShares = market.balanceOf(creatorFeeReceiver);
        assertGt(protocolShares, 0);
        assertApproxEqRel(creatorShares, protocolShares * 9, 1e15);

        // Only the Laminar Safe sweeps the collector, and only the collector's own balance.
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        d.feeCollector.sweep(IERC20(address(market)), stranger, protocolShares);
        vm.prank(laminarSafe);
        d.feeCollector.sweep(IERC20(address(market)), laminarSafe, protocolShares);
        assertEq(market.balanceOf(laminarSafe), protocolShares);

        // BTC falls 25%: anyone liquidates against the WBTC escrow.
        wbtcOracle.setPrice(45_000e18);
        _depositCollateral(wbtcEscrow, liquidator, 1e8);
        usdc.mint(liquidator, 100_000e6);
        vm.startPrank(liquidator);
        usdc.approve(address(market), type(uint256).max);
        evc.enableController(liquidator, address(market));
        (uint256 maxRepay,) = market.checkLiquidation(liquidator, borrower, address(wbtcEscrow));
        assertGt(maxRepay, 0);
        market.liquidate(borrower, address(wbtcEscrow), maxRepay, 0);
        market.repay(type(uint256).max, liquidator);
        market.disableController();
        vm.stopPrank();
        assertGt(wbtcEscrow.balanceOf(liquidator), 1e8);

        // The borrower repays the rest and leaves; the lender leaves with interest.
        uint256 left = market.debtOf(borrower);
        usdc.mint(borrower, left);
        vm.startPrank(borrower);
        usdc.approve(address(market), type(uint256).max);
        market.repay(type(uint256).max, borrower);
        market.disableController();
        wethEscrow.redeem(wethEscrow.balanceOf(borrower), borrower, borrower);
        vm.stopPrank();
        assertEq(weth.balanceOf(borrower), 5e18);
        uint256 lenderShares = market.balanceOf(lender);
        vm.prank(lender);
        assertGt(market.redeem(lenderShares, lender, lender), 1_000_000e6);
    }

    function test_BadDebtStaysInTheMarketThatTookIt() public {
        MockERC20 dai = new MockERC20("Dai", "DAI", 18);
        ILaminarMarketFactory.MarketParams memory p = _params();
        p.borrowAsset = address(dai);
        p.borrowAssetOracle = address(new MockAssetOracle(address(dai), 18, USD, 1e18));
        (address m2a,) = _create(stranger, p);
        IEVault m2 = IEVault(m2a);

        _supply(market, lender, 100_000e6);
        _supply(m2, lender, 100_000e18);
        _depositCollateral(wbtcEscrow, borrower, 1e8);
        _borrow(market, borrower, 44_000e6);
        address other = makeAddr("other");
        _depositCollateral(wbtcEscrow, other, 1e8);
        _borrow(m2, other, 10_000e18);

        // BTC crashes 70%: the first borrower is deeply underwater; the second is still healthy in its own market.
        wbtcOracle.setPrice(18_000e18);
        _depositCollateral(wbtcEscrow, liquidator, 1e8);
        usdc.mint(liquidator, 100_000e6);
        vm.startPrank(liquidator);
        usdc.approve(address(market), type(uint256).max);
        evc.enableController(liquidator, address(market));
        (uint256 maxRepay,) = market.checkLiquidation(liquidator, borrower, address(wbtcEscrow));
        market.liquidate(borrower, address(wbtcEscrow), maxRepay, 0);
        market.repay(type(uint256).max, liquidator);
        vm.stopPrank();

        assertEq(market.debtOf(borrower), 0, "bad debt written off");
        assertLt(market.totalAssets(), 100_000e6, "the first market's lenders took the loss");
        assertGe(m2.totalAssets(), 100_000e18, "the second market lost nothing");
        assertApproxEqRel(m2.debtOf(other), 10_000e18, 1e12);
        // The shared escrow never lent: every share is still fully backed.
        assertEq(wbtcEscrow.totalAssets(), wbtc.balanceOf(address(wbtcEscrow)));
        assertEq(wbtcEscrow.totalBorrows(), 0);
    }

    // ================================================================================================================
    // Mutation gaps (slither-mutate on LaminarMarketFactory and LaminarMarketOracle, 2026-11-27)
    // ================================================================================================================

    function test_AcceptsExactlyTheMostCollateralsAndEveryOneIsListed() public {
        ILaminarMarketFactory.MarketParams memory p = _params();
        p.collaterals = new ILaminarMarketFactory.CollateralParams[](10);
        for (uint256 i; i < 10; ++i) {
            MockERC20 t = new MockERC20("Coin", "COIN", 18);
            MockAssetOracle o = new MockAssetOracle(address(t), 18, USD, (i + 1) * 1e18);
            p.collaterals[i] =
                ILaminarMarketFactory.CollateralParams(address(t), address(o), uint16(5000 + i), uint16(6000 + i));
        }
        (address m,) = _create(creator, p);
        address[] memory ltvs = IEVault(m).LTVList();
        assertEq(ltvs.length, 10);
        for (uint256 i; i < 10; ++i) {
            assertEq(factory.assetOfEscrow(ltvs[i]), p.collaterals[i].asset);
            assertEq(IEVault(m).LTVBorrow(ltvs[i]), 5000 + i);
            assertEq(IEVault(m).LTVLiquidation(ltvs[i]), 6000 + i);
        }
    }

    function test_AcceptsTheLimitsOfFeeAndDiscountThemselves() public {
        ILaminarMarketFactory.MarketParams memory p = _params();
        p.interestFee = 5000;
        p.maxLiquidationDiscount = 100;
        (address m,) = _create(creator, p);
        assertEq(IEVault(m).interestFee(), 5000);
        assertEq(IEVault(m).maxLiquidationDiscount(), 100);
        p.maxLiquidationDiscount = 2000;
        (m,) = _create(creator, p);
        assertEq(IEVault(m).maxLiquidationDiscount(), 2000);
    }

    function test_AcceptsThirtySixDecimalsAndRefusesThirtySeven() public {
        MockERC20 t36 = new MockERC20("Fine", "FINE", 36);
        MockERC20 t37 = new MockERC20("Finer", "FINER", 37);
        ILaminarMarketFactory.MarketParams memory p = _params();
        p.collaterals[1].asset = address(t37);
        p.collaterals[1].oracle = address(new MockAssetOracle(address(t37), 37, USD, 1e18));
        _expectCreateRevert(p, abi.encodeWithSelector(ILaminarMarketFactory.BadAsset.selector, address(t37)));
        p.collaterals[1].asset = address(t36);
        p.collaterals[1].oracle = address(new MockAssetOracle(address(t36), 36, USD, 1e18));
        _create(creator, p);
    }

    function test_UnitOfAccountAsCollateralNeedsNoOracle() public {
        ILaminarMarketFactory.MarketParams memory p = _params();
        // Borrow WETH against USDC, priced in USDC: only WETH needs an oracle.
        p.borrowAsset = address(weth);
        p.unitOfAccount = address(usdc);
        p.borrowAssetOracle = address(new MockAssetOracle(address(weth), 18, address(usdc), 3000e6));
        p.collaterals = new ILaminarMarketFactory.CollateralParams[](1);
        p.collaterals[0] = ILaminarMarketFactory.CollateralParams(address(usdc), address(0), 0.8e4, 0.85e4);
        (, address o) = _create(creator, p);
        address usdcEscrow = factory.escrowVaultOf(address(usdc));
        assertEq(LaminarMarketOracle(o).getQuote(7e6, usdcEscrow, address(usdc)), 7e6);
        (uint256 bid, uint256 ask) = LaminarMarketOracle(o).getQuotes(7e6, address(usdc), address(usdc));
        assertEq(bid, 7e6);
        assertEq(ask, 7e6);
    }

    function test_OracleConstructorRefusesEitherListBeingLonger() public {
        address[] memory two = new address[](2);
        two[0] = address(wbtc);
        two[1] = address(weth);
        address[] memory twoOracles = new address[](2);
        twoOracles[0] = address(wbtcOracle);
        twoOracles[1] = address(wethOracle);
        address[] memory one = new address[](1);
        one[0] = address(wbtc);
        address[] memory oneOracle = new address[](1);
        oneOracle[0] = address(wbtcOracle);
        vm.expectRevert(LaminarMarketOracle.BadConfig.selector);
        new LaminarMarketOracle(USD, two, oneOracle);
        vm.expectRevert(LaminarMarketOracle.BadConfig.selector);
        new LaminarMarketOracle(USD, one, twoOracles);
    }
}

contract NoDecimals {}
