// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {DeployPermit2} from "permit2/test/utils/DeployPermit2.sol";
import {EthereumVaultConnector} from "ethereum-vault-connector/EthereumVaultConnector.sol";
import {IEVault} from "evk/EVault/IEVault.sol";

import {MockERC20} from "../mocks/MockERC20.sol";
import {MockAssetOracle} from "./mocks/MockAssetOracle.sol";
import {OpenMarketsDeployBase} from "../../script/markets/OpenMarketsDeployBase.sol";
import {ILaminarMarketFactory} from "../../src/markets/ILaminarMarketFactory.sol";
import {LaminarMarketFactory} from "../../src/markets/LaminarMarketFactory.sol";

/// @notice Shared setup: the real Open Markets deployment (the same code `DeployOpenMarkets` broadcasts) on a local
///         EVC, a USDC/WBTC market priced in USD (ISO 840), and position helpers.
abstract contract OpenMarketsTestBase is Test, DeployPermit2, OpenMarketsDeployBase {
    address internal constant USD = address(840);

    OpenMarketsDeployment internal d;
    LaminarMarketFactory internal factory;
    EthereumVaultConnector internal evc;
    address internal irm;

    MockERC20 internal usdc; // borrow asset, 6 decimals
    MockERC20 internal wbtc; // collateral, 8 decimals
    MockERC20 internal weth; // second collateral, 18 decimals
    MockAssetOracle internal usdcOracle;
    MockAssetOracle internal wbtcOracle;
    MockAssetOracle internal wethOracle;

    IEVault internal market;
    address internal marketOracle;
    IEVault internal wbtcEscrow;
    IEVault internal wethEscrow;

    address internal deployer = makeAddr("deployer");
    address internal laminarSafe = makeAddr("laminarSafe");
    address internal creator = makeAddr("creator");
    address internal creatorFeeReceiver = makeAddr("creatorFeeReceiver");
    address internal lender = makeAddr("lender");
    address internal borrower = makeAddr("borrower");
    address internal liquidator = makeAddr("liquidator");
    address internal stranger = makeAddr("stranger");

    function setUp() public virtual {
        vm.warp(1_704_067_200);
        deployPermit2();
        evc = new EthereumVaultConnector();
        vm.startPrank(deployer);
        d = _deployOpenMarkets(deployer, address(evc), laminarSafe);
        vm.stopPrank();
        factory = d.marketFactory;
        irm = d.kinkIrmFactory.deploy(0, 1_406_417_851, 19_050_045_013, 2_147_483_648);

        usdc = new MockERC20("USD Coin", "USDC", 6);
        wbtc = new MockERC20("Wrapped BTC", "WBTC", 8);
        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        usdcOracle = new MockAssetOracle(address(usdc), 6, USD, 1e18);
        wbtcOracle = new MockAssetOracle(address(wbtc), 8, USD, 60_000e18);
        wethOracle = new MockAssetOracle(address(weth), 18, USD, 3000e18);

        (address m, address o) = _create(creator, _params());
        market = IEVault(m);
        marketOracle = o;
        wbtcEscrow = IEVault(factory.escrowVaultOf(address(wbtc)));
        wethEscrow = IEVault(factory.escrowVaultOf(address(weth)));
    }

    function _params() internal view returns (ILaminarMarketFactory.MarketParams memory p) {
        ILaminarMarketFactory.CollateralParams[] memory cs = new ILaminarMarketFactory.CollateralParams[](2);
        cs[0] = ILaminarMarketFactory.CollateralParams(address(wbtc), address(wbtcOracle), 0.75e4, 0.8e4);
        cs[1] = ILaminarMarketFactory.CollateralParams(address(weth), address(wethOracle), 0.7e4, 0.78e4);
        p = ILaminarMarketFactory.MarketParams({
            borrowAsset: address(usdc),
            borrowAssetOracle: address(usdcOracle),
            unitOfAccount: USD,
            irm: irm,
            interestFee: 0.1e4,
            feeReceiver: creatorFeeReceiver,
            maxLiquidationDiscount: 0.15e4,
            supplyCap: 0,
            borrowCap: 0,
            collaterals: cs
        });
    }

    function _create(address who, ILaminarMarketFactory.MarketParams memory p) internal returns (address, address) {
        vm.prank(who);
        return factory.createMarket(p);
    }

    function _supply(IEVault m, address who, uint256 amount) internal {
        MockERC20 a = MockERC20(m.asset());
        a.mint(who, amount);
        vm.startPrank(who);
        a.approve(address(m), type(uint256).max);
        m.deposit(amount, who);
        vm.stopPrank();
    }

    function _depositCollateral(IEVault escrow, address who, uint256 amount) internal {
        MockERC20 a = MockERC20(escrow.asset());
        a.mint(who, amount);
        vm.startPrank(who);
        a.approve(address(escrow), type(uint256).max);
        escrow.deposit(amount, who);
        evc.enableCollateral(who, address(escrow));
        vm.stopPrank();
    }

    function _borrow(IEVault m, address who, uint256 amount) internal {
        vm.startPrank(who);
        evc.enableController(who, address(m));
        m.borrow(amount, who);
        vm.stopPrank();
        skip(2); // past the 1-second liquidation cool-off
    }
}
