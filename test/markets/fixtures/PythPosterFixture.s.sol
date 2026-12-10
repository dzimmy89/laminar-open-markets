// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {EthereumVaultConnector} from "ethereum-vault-connector/EthereumVaultConnector.sol";
import {IEVault} from "evk/EVault/IEVault.sol";
import {PythOracle} from "euler-price-oracle/adapter/pyth/PythOracle.sol";
import {MockPyth} from "@pyth/MockPyth.sol";

import {MockERC20} from "../../mocks/MockERC20.sol";
import {MockAssetOracle} from "../mocks/MockAssetOracle.sol";
import {OpenMarketsDeployBase} from "../../../script/markets/OpenMarketsDeployBase.sol";
import {ILaminarMarketFactory} from "../../../src/markets/ILaminarMarketFactory.sol";
import {LaminarCompositeOracle} from "../../../src/oracle/LaminarCompositeOracle.sol";

/// @dev The two getters of a `LaminarPTOracle` the liquidation bot reads to find the composite behind a PT.
contract PtOracleShape {
    string public constant name = "LaminarPTOracle";
    address public immutable assetLeg;

    constructor(address assetLeg_) {
        assetLeg = assetLeg_;
    }
}

/// @notice Test fixture for the liquidation bot's Pyth poster (bots/open-markets-liquidator/test/pyth.local.test.ts;
///         review LC-1, LC-2). Like `LiqbotFixture`, but WBTC is priced as at launch: a real `LaminarCompositeOracle`
///         with a quorum of 2 over two push sources (stand-ins for the Chainlink path and the backup TWAP, each with
///         a settable price) and the stock `PythOracle` over a `MockPyth`. One borrower: 1 WBTC against 44k USDC.
/// @dev Keys from the environment: DEPLOYER_KEY, LENDER_KEY, BORROWER_KEY; LIQUIDATOR is an address.
contract PythPosterFixture is Script, OpenMarketsDeployBase {
    address internal constant USD = address(840);
    bytes32 internal constant FEED = keccak256("WBTC/USD");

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
        MockPyth pyth = new MockPyth(600, 1);
        address[] memory providers = new address[](3);
        providers[0] = address(new MockAssetOracle(address(wbtc), 8, USD, 60_000e18));
        providers[1] = address(new MockAssetOracle(address(wbtc), 8, USD, 60_000e18));
        providers[2] = address(new PythOracle(address(pyth), address(wbtc), USD, FEED, 10 minutes, 100));
        address composite = address(new LaminarCompositeOracle(address(wbtc), USD, providers, 2, 200, false));
        address market = _market(d, deployer, address(usdc), address(usdcOracle), address(wbtc), composite);
        address escrow = d.marketFactory.escrowVaultOf(address(wbtc));
        usdc.mint(liquidator, 30_000e6);
        console2.log("FIXTURE ptShape", address(new PtOracleShape(composite)));
        vm.stopBroadcast();

        uint256 lenderKey = vm.envUint("LENDER_KEY");
        vm.startBroadcast(lenderKey);
        usdc.mint(vm.addr(lenderKey), 1_000_000e6);
        usdc.approve(market, type(uint256).max);
        IEVault(market).deposit(1_000_000e6, vm.addr(lenderKey));
        vm.stopBroadcast();

        uint256 borrowerKey = vm.envUint("BORROWER_KEY");
        address who = vm.addr(borrowerKey);
        vm.startBroadcast(borrowerKey);
        wbtc.mint(who, 1e8);
        wbtc.approve(escrow, type(uint256).max);
        IEVault(escrow).deposit(1e8, who);
        EthereumVaultConnector(payable(evc)).enableCollateral(who, escrow);
        EthereumVaultConnector(payable(evc)).enableController(who, market);
        IEVault(market).borrow(44_000e6, who);
        vm.stopBroadcast();

        console2.log("FIXTURE factory", address(d.marketFactory));
        console2.log("FIXTURE evc", evc);
        console2.log("FIXTURE market", market);
        console2.log("FIXTURE escrow", escrow);
        console2.log("FIXTURE usdc", address(usdc));
        console2.log("FIXTURE wbtc", address(wbtc));
        console2.log("FIXTURE chainlink", providers[0]);
        console2.log("FIXTURE twap", providers[1]);
        console2.log("FIXTURE pythAdapter", providers[2]);
        console2.log("FIXTURE pyth", address(pyth));
        console2.log("FIXTURE composite", composite);
    }

    function _market(
        OpenMarketsDeployment memory d,
        address deployer,
        address usdc,
        address usdcOracle,
        address wbtc,
        address composite
    ) internal returns (address market) {
        ILaminarMarketFactory.CollateralParams[] memory cs = new ILaminarMarketFactory.CollateralParams[](1);
        cs[0] = ILaminarMarketFactory.CollateralParams(wbtc, composite, 0.75e4, 0.8e4);
        (market,) = d.marketFactory
            .createMarket(
                ILaminarMarketFactory.MarketParams({
                    borrowAsset: usdc,
                    borrowAssetOracle: usdcOracle,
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
    }
}
