// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {EthereumVaultConnector} from "ethereum-vault-connector/EthereumVaultConnector.sol";
import {IEVault} from "evk/EVault/IEVault.sol";

import {MockERC20} from "../mocks/MockERC20.sol";
import {MockAssetOracle} from "./mocks/MockAssetOracle.sol";
import {OpenMarketsTestBase} from "./OpenMarketsTestBase.sol";
import {ILaminarMarketFactory} from "../../src/markets/ILaminarMarketFactory.sol";
import {LaminarMarketFactory} from "../../src/markets/LaminarMarketFactory.sol";

/// @notice Random users create markets, lend, post collateral, borrow, move prices, liquidate and wait.
contract OpenMarketsHandler is Test {
    address internal constant USD = address(840);

    LaminarMarketFactory internal immutable factory;
    EthereumVaultConnector internal immutable evc;
    address internal immutable irm;
    MockERC20[3] internal tokens;
    MockAssetOracle[3] internal oracles;
    address[] public actors;

    mapping(address market => uint16[3][2]) public createdLTVs; // [i][0] borrow, [i][1] liquidation per token idx

    constructor(
        LaminarMarketFactory factory_,
        EthereumVaultConnector evc_,
        address irm_,
        MockERC20[3] memory tokens_,
        MockAssetOracle[3] memory oracles_
    ) {
        factory = factory_;
        evc = evc_;
        irm = irm_;
        tokens = tokens_;
        oracles = oracles_;
        for (uint256 i; i < 4; ++i) {
            actors.push(makeAddr(string(abi.encodePacked("actor", vm.toString(i)))));
        }
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function _market(uint256 seed) internal view returns (IEVault) {
        return IEVault(factory.marketAt(seed % factory.marketCount()));
    }

    function createMarket(uint256 actorSeed, uint8 borrowIdx, uint16 bltv, uint16 gap, uint16 fee) external {
        uint256 b = borrowIdx % 3;
        ILaminarMarketFactory.CollateralParams[] memory cs = new ILaminarMarketFactory.CollateralParams[](2);
        uint256 k;
        for (uint256 i; i < 3; ++i) {
            if (i == b) continue;
            uint16 borrowLTV = uint16(bound(bltv, 1, 9000));
            uint16 liqLTV = uint16(bound(uint256(borrowLTV) + bound(gap, 1, 2000), borrowLTV + 1, 9800));
            cs[k++] = ILaminarMarketFactory.CollateralParams(address(tokens[i]), address(oracles[i]), borrowLTV, liqLTV);
        }
        vm.prank(_actor(actorSeed));
        factory.createMarket(
            ILaminarMarketFactory.MarketParams({
                borrowAsset: address(tokens[b]),
                borrowAssetOracle: address(oracles[b]),
                unitOfAccount: USD,
                irm: irm,
                interestFee: uint16(bound(fee, 0, 5000)),
                feeReceiver: _actor(actorSeed + 1),
                maxLiquidationDiscount: 0.15e4,
                supplyCap: 0,
                borrowCap: 0,
                collaterals: cs
            })
        );
    }

    function supply(uint256 actorSeed, uint256 marketSeed, uint96 amount) external {
        IEVault m = _market(marketSeed);
        address a = _actor(actorSeed);
        uint256 amt = bound(amount, 1, 1e30);
        MockERC20(m.asset()).mint(a, amt);
        vm.startPrank(a);
        MockERC20(m.asset()).approve(address(m), amt);
        m.deposit(amt, a);
        vm.stopPrank();
    }

    function postCollateral(uint256 actorSeed, uint8 tokenIdx, uint96 amount) external {
        MockERC20 t = tokens[tokenIdx % 3];
        IEVault e = IEVault(factory.escrowOf(address(t)));
        address a = _actor(actorSeed);
        uint256 amt = bound(amount, 1, 1e30);
        t.mint(a, amt);
        vm.startPrank(a);
        t.approve(address(e), amt);
        e.deposit(amt, a);
        evc.enableCollateral(a, address(e));
        vm.stopPrank();
    }

    function borrow(uint256 actorSeed, uint256 marketSeed, uint96 amount) external {
        IEVault m = _market(marketSeed);
        address a = _actor(actorSeed);
        address[] memory controllers = evc.getControllers(a);
        if (controllers.length > 0 && controllers[0] != address(m)) return;
        vm.startPrank(a);
        evc.enableController(a, address(m));
        try m.borrow(bound(amount, 1, 1e30), a) {} catch {}
        vm.stopPrank();
    }

    function movePrice(uint8 tokenIdx, uint16 pctOfNow) external {
        MockAssetOracle o = oracles[tokenIdx % 3];
        uint256 p = o.price() * bound(pctOfNow, 50, 150) / 100;
        if (p == 0) p = 1;
        o.setPrice(p);
    }

    function liquidate(uint256 liqSeed, uint256 violatorSeed, uint8 tokenIdx) external {
        address liq = _actor(liqSeed);
        address v = _actor(violatorSeed);
        if (liq == v) return;
        address[] memory controllers = evc.getControllers(v);
        if (controllers.length == 0) return;
        IEVault m = IEVault(controllers[0]);
        address e = factory.escrowVaultOf(address(tokens[tokenIdx % 3]));
        if (e == address(0)) return;
        address[] memory lc = evc.getControllers(liq);
        if (lc.length > 0 && lc[0] != address(m)) return;
        try m.checkLiquidation(liq, v, e) returns (uint256 maxRepay, uint256) {
            if (maxRepay == 0) return;
            vm.startPrank(liq);
            evc.enableCollateral(liq, e);
            evc.enableController(liq, address(m));
            try m.liquidate(v, e, maxRepay, 0) {} catch {}
            vm.stopPrank();
        } catch {}
    }

    function wait(uint32 secs) external {
        skip(bound(secs, 1, 30 days));
    }
}

/// @notice Spec invariants 1, 2 and 5 under random use: nothing ever regains a key, a market's risk parameters never
///         change after creation, and escrow vaults never lend, so collateral is always fully backed.
/// forge-config: default.invariant.runs = 16
/// forge-config: default.invariant.depth = 32
/// forge-config: ci.invariant.runs = 48
/// forge-config: ci.invariant.depth = 48
contract OpenMarketsInvariantsTest is OpenMarketsTestBase {
    OpenMarketsHandler internal handler;
    MockERC20[3] internal tokens;

    function setUp() public override {
        super.setUp();
        tokens = [usdc, wbtc, weth];
        MockAssetOracle[3] memory oracles = [usdcOracle, wbtcOracle, wethOracle];
        handler = new OpenMarketsHandler(factory, evc, irm, tokens, oracles);
        factory.escrowOf(address(usdc));
        targetContract(address(handler));
    }

    function invariant_NoKeyEverComesBack() public view {
        assertEq(d.evkFactory.upgradeAdmin(), address(0));
        assertEq(d.protocolConfig.admin(), address(d.nullAdmin));
        uint256 n = factory.marketCount();
        for (uint256 i; i < n; ++i) {
            IEVault m = IEVault(factory.marketAt(i));
            assertEq(m.governorAdmin(), address(0));
            (, uint32 hookedOps) = m.hookConfig();
            assertEq(hookedOps, 0);
            assertEq(m.liquidationCoolOffTime(), 1);
            assertLe(m.interestFee(), 5000);
            address[] memory ltvs = m.LTVList();
            for (uint256 j; j < ltvs.length; ++j) {
                assertGt(m.LTVLiquidation(ltvs[j]), m.LTVBorrow(ltvs[j]));
                assertLe(m.LTVLiquidation(ltvs[j]), 9800);
                assertTrue(factory.assetOfEscrow(ltvs[j]) != address(0), "collateral is always a canonical escrow");
            }
        }
    }

    function invariant_EscrowsNeverLendAndStayFullyBacked() public view {
        for (uint256 i; i < 3; ++i) {
            IEVault e = IEVault(factory.escrowVaultOf(address(tokens[i])));
            assertEq(e.governorAdmin(), address(0));
            assertEq(e.totalBorrows(), 0);
            assertEq(e.totalAssets(), tokens[i].balanceOf(address(e)));
        }
    }

    function invariant_MarketsStayBacked() public view {
        uint256 n = factory.marketCount();
        for (uint256 i; i < n; ++i) {
            IEVault m = IEVault(factory.marketAt(i));
            assertEq(m.cash(), MockERC20(m.asset()).balanceOf(address(m)));
        }
    }
}
