// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {EthereumVaultConnector} from "ethereum-vault-connector/EthereumVaultConnector.sol";
import {IEVault} from "evk/EVault/IEVault.sol";

import {MockERC20} from "../../mocks/MockERC20.sol";
import {MockAssetOracle} from "../mocks/MockAssetOracle.sol";
import {OpenMarketsDeployBase} from "../../../script/markets/OpenMarketsDeployBase.sol";
import {ILaminarMarketFactory} from "../../../src/markets/ILaminarMarketFactory.sol";

/// @notice Test fixture for the Open Markets liquidation bot (bots/open-markets-liquidator/test). Broadcasts to a local
///         anvil chain whose canonical Permit2 address already holds Permit2's code: deploys a fresh EVC and the real
///         Open Markets deployment, one USDC (6 dp) market against WBTC (8 dp) priced in USD, supplies it, opens two
///         positions near the borrow LTV, funds the liquidator, and prints every address as `FIXTURE <name> <address>`.
/// @dev Keys come from the environment: DEPLOYER_KEY, LENDER_KEY, BORROWER_KEY, BORROWER2_KEY; LIQUIDATOR is an address.
contract LiqbotFixture is Script, OpenMarketsDeployBase {
    address internal constant USD = address(840);

    function run() external {
        uint256 deployerKey = vm.envUint("DEPLOYER_KEY");
        address deployer = vm.addr(deployerKey);
        address liquidator = vm.envAddress("LIQUIDATOR");

        vm.startBroadcast(deployerKey);
        address evc = address(new EthereumVaultConnector());
        OpenMarketsDeployment memory d = _deployOpenMarkets(deployer, evc, deployer);
        MockERC20 usdc = new MockERC20("USD Coin", "USDC", 6);
        MockERC20 wbtc = new MockERC20("Wrapped BTC", "WBTC", 8);
        MockAssetOracle usdcOracle = new MockAssetOracle(address(usdc), 6, USD, 1e18);
        MockAssetOracle wbtcOracle = new MockAssetOracle(address(wbtc), 8, USD, 60_000e18);
        ILaminarMarketFactory.CollateralParams[] memory cs = new ILaminarMarketFactory.CollateralParams[](1);
        cs[0] = ILaminarMarketFactory.CollateralParams(address(wbtc), address(wbtcOracle), 0.75e4, 0.8e4);
        (address market,) = d.marketFactory
            .createMarket(
                ILaminarMarketFactory.MarketParams({
                    borrowAsset: address(usdc),
                    borrowAssetOracle: address(usdcOracle),
                    unitOfAccount: USD,
                    irm: d.kinkIrmFactory.deploy(0, 1_406_417_851, 19_050_045_013, 2_147_483_648),
                    interestFee: 0.1e4,
                    feeReceiver: deployer,
                    maxLiquidationDiscount: 0.15e4,
                    supplyCap: 0,
                    borrowCap: 0,
                    collaterals: cs
                })
            );
        address escrow = d.marketFactory.escrowVaultOf(address(wbtc));
        usdc.mint(liquidator, 30_000e6);
        vm.stopBroadcast();

        // Lender
        uint256 lenderKey = vm.envUint("LENDER_KEY");
        vm.startBroadcast(lenderKey);
        usdc.mint(vm.addr(lenderKey), 1_000_000e6);
        usdc.approve(market, type(uint256).max);
        IEVault(market).deposit(1_000_000e6, vm.addr(lenderKey));
        vm.stopBroadcast();

        // Two borrowers: 1 WBTC against 44k USDC, and 1 WBTC against 30k USDC.
        _open(vm.envUint("BORROWER_KEY"), evc, market, escrow, wbtc, 44_000e6);
        _open(vm.envUint("BORROWER2_KEY"), evc, market, escrow, wbtc, 30_000e6);

        console2.log("FIXTURE factory", address(d.marketFactory));
        console2.log("FIXTURE evc", evc);
        console2.log("FIXTURE market", market);
        console2.log("FIXTURE escrow", escrow);
        console2.log("FIXTURE usdc", address(usdc));
        console2.log("FIXTURE wbtc", address(wbtc));
        console2.log("FIXTURE wbtcOracle", address(wbtcOracle));
        console2.log("FIXTURE usdcOracle", address(usdcOracle));
    }

    function _open(uint256 key, address evc, address market, address escrow, MockERC20 wbtc, uint256 debt) internal {
        address who = vm.addr(key);
        vm.startBroadcast(key);
        wbtc.mint(who, 1e8);
        wbtc.approve(escrow, type(uint256).max);
        IEVault(escrow).deposit(1e8, who);
        EthereumVaultConnector(payable(evc)).enableCollateral(who, escrow);
        EthereumVaultConnector(payable(evc)).enableController(who, market);
        IEVault(market).borrow(debt, who);
        vm.stopBroadcast();
    }
}
