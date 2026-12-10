// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {EthereumVaultConnector} from "ethereum-vault-connector/EthereumVaultConnector.sol";
import {IEVault} from "evk/EVault/IEVault.sol";

import {MockERC20} from "../mocks/MockERC20.sol";
import {MockAssetOracle} from "./mocks/MockAssetOracle.sol";
import {OpenMarketsTestBase} from "./OpenMarketsTestBase.sol";
import {LaminarMarketFactory} from "../../src/markets/LaminarMarketFactory.sol";
import {IntentsPlan} from "../../src/markets/intents/ILaminarIntentsGateway.sol";
import {LaminarIntentsGateway} from "../../src/markets/intents/LaminarIntentsGateway.sol";
import {LaminarIntentsPosition} from "../../src/markets/intents/LaminarIntentsPosition.sol";
import {DepositKind, DepositPlan} from "../../src/markets/intents/ILaminarIntentsDepositor.sol";
import {LaminarIntentsDepositor} from "../../src/markets/intents/LaminarIntentsDepositor.sol";
import {LaminarIntentsDepositorFactory} from "../../src/markets/intents/LaminarIntentsDepositorFactory.sol";

/// @notice Random owners, keepers and strangers use the intents gateway, its positions and the depositors: deliveries
///         to predicted addresses, public opens at an honest or a pushed price, owner exits, stranger attempts on
///         every owner-only entry, price moves, liquidations and waits. A broken rule is recorded as a violation
///         (the handler never relies on a revert being seen) and the invariants read the record.
contract OpenMarketsIntentsHandler is Test {
    uint256 internal constant SCALE = 1e36;

    LaminarMarketFactory internal immutable factory;
    EthereumVaultConnector internal immutable evc;
    LaminarIntentsGateway internal immutable gateway;
    LaminarIntentsDepositorFactory internal immutable depositors;
    IEVault internal immutable market;
    MockERC20 internal immutable usdc;
    MockERC20[2] internal coins;
    MockAssetOracle[2] internal oracles;
    uint256[2] internal fairStart;

    address[3] internal owners;
    address[2] internal keepers;
    address internal immutable stranger = makeAddr("inv-stranger");
    address internal immutable liquidator = makeAddr("inv-liquidator");
    address internal immutable bridgeOut = makeAddr("inv-bridge-out");

    struct Tracked {
        address owner;
        uint8 coin;
        uint256 delivered; // every unit of collateral that ever reached the position
        uint256 ownerOut; // collateral the owner took back
        uint256 seized; // collateral lost to liquidators
    }

    address[] public positions;
    mapping(address => Tracked) public tracked;
    address[] public depositorList;
    mapping(address => address) public depositorOwner;

    uint256 public nonce;
    uint256 public violations;
    string public lastViolation;
    uint256 public keeperFeesPaid; // loan asset paid to the two keepers by opens
    uint256 public strangerLoanAsset; // loan asset the stranger was given by the handler (always 0)

    // Coverage counters, read by the invariant test's last check so that a handler that silently does nothing fails.
    uint256 public opensOk;
    uint256 public pushedOpensOk;
    uint256 public pushesOk;
    uint256 public unwindsOk;
    uint256 public liquidationsOk;

    constructor(
        LaminarMarketFactory factory_,
        EthereumVaultConnector evc_,
        LaminarIntentsGateway gateway_,
        LaminarIntentsDepositorFactory depositors_,
        IEVault market_,
        MockERC20 usdc_,
        MockERC20[2] memory coins_,
        MockAssetOracle[2] memory oracles_
    ) {
        factory = factory_;
        evc = evc_;
        gateway = gateway_;
        depositors = depositors_;
        market = market_;
        usdc = usdc_;
        coins = coins_;
        oracles = oracles_;
        fairStart = [oracles_[0].price(), oracles_[1].price()];
        for (uint256 i; i < 3; ++i) {
            owners[i] = makeAddr(string(abi.encodePacked("inv-owner", vm.toString(i))));
        }
        keepers = [makeAddr("inv-keeper0"), makeAddr("inv-keeper1")];
    }

    function positionCount() external view returns (uint256) {
        return positions.length;
    }

    function depositorCount() external view returns (uint256) {
        return depositorList.length;
    }

    function keeperBalance() external view returns (uint256) {
        return usdc.balanceOf(keepers[0]) + usdc.balanceOf(keepers[1]);
    }

    function strangerBalances() external view returns (uint256 loanAsset, uint256 coin0, uint256 coin1) {
        return (usdc.balanceOf(stranger), coins[0].balanceOf(stranger), coins[1].balanceOf(stranger));
    }

    function _violate(string memory what) internal {
        ++violations;
        lastViolation = what;
    }

    function _escrow(uint256 c) internal view returns (IEVault) {
        return IEVault(factory.escrowVaultOf(address(coins[c])));
    }

    function _amount(uint256 c, uint256 seed) internal pure returns (uint256) {
        return c == 0 ? bound(seed, 0.01e8, 2e8) : bound(seed, 0.2e18, 40e18);
    }

    /// @dev The bound the app is to send: the loan per collateral unit at the quoted price and the target LTV, plus
    ///      2%, rounded up (docs/spec/open-markets-g3-loan-bound.md).
    function _boundAt(uint256 c, uint256 price, uint16 ltv) internal view returns (uint256) {
        // loan units per collateral unit = price(1e18 USD per whole coin) * 1e6 / (10^coinDecimals * 1e18) * ltv
        uint256 coinUnit = 10 ** coins[c].decimals();
        return Math.mulDiv(price * ltv * 102, SCALE * 1e6, coinUnit * 1e18 * 1e4 * 100, Math.Rounding.Ceil);
    }

    // ---------------------------------------------------------------- first open by a keeper

    struct OpenCtx {
        uint256 c;
        address owner;
        address keeper;
        uint256 amount;
        uint256 fair;
        bool pushed;
        bool late;
        address predicted;
        address to;
        uint256 toBefore;
        uint256 keeperBefore;
        uint256 fee;
    }

    /// @param pushPct A multiple of 4: the keeper has pushed the collateral price up for this one transaction (the
    ///        G-3 attack) and the plan carries the app's bound. Otherwise the keeper opens at the honest price.
    function deliverAndOpen(
        uint256 ownerSeed,
        uint8 coinSeed,
        uint256 amountSeed,
        uint16 ltvSeed,
        uint256 feeSeed,
        uint16 pushPct,
        uint8 flags
    ) external {
        OpenCtx memory x;
        x.c = coinSeed % 2;
        x.owner = owners[ownerSeed % 3];
        x.keeper = keepers[feeSeed % 2];
        x.amount = _amount(x.c, amountSeed);
        x.fair = oracles[x.c].price();
        x.pushed = pushPct % 4 == 0;

        IntentsPlan memory p = IntentsPlan({
            market: address(market),
            collateral: address(coins[x.c]),
            targetLtvBps: uint16(bound(ltvSeed, 500, 6500)),
            minCollateralIn: ++nonce, // a new plan, so a new position, every time
            receiver: flags & 1 == 0 ? address(0) : bridgeOut,
            keeperFeeCap: bound(feeSeed, 0, 50e6),
            maxLoanPerCollateralX36: 0,
            publicOpenUntil: flags & 2 == 0 ? 0 : uint64(block.timestamp + bound(feeSeed, 0, 2 hours))
        });
        // A plan with no bound is only ever opened at the honest price here: with no bound a pushed price does make
        // the position borrow too much, which is why the app must always send one.
        if (x.pushed || flags & 4 == 0) p.maxLoanPerCollateralX36 = _boundAt(x.c, x.fair, p.targetLtvBps);

        x.predicted = gateway.predict(x.owner, p);
        coins[x.c].mint(x.predicted, x.amount);
        if (flags & 8 != 0 && p.publicOpenUntil != 0) skip(3 hours); // the delivery came too late for a public open
        x.late = p.publicOpenUntil != 0 && block.timestamp > p.publicOpenUntil;

        x.to = p.receiver == address(0) ? x.owner : p.receiver;
        x.toBefore = usdc.balanceOf(x.to);
        x.keeperBefore = usdc.balanceOf(x.keeper);
        x.fee = bound(feeSeed >> 8, 0, p.keeperFeeCap + 1);

        if (x.pushed) oracles[x.c].setPrice(x.fair * bound(pushPct, 101, 400) / 100);
        vm.prank(x.keeper);
        try gateway.deployAndOpen(x.owner, p, x.fee) returns (address position, uint256 borrowed) {
            oracles[x.c].setPrice(x.fair);
            _track(position, x.owner, x.c, x.amount);
            ++opensOk;
            keeperFeesPaid += x.fee;
            _checkOpen(x, p, position, borrowed);
        } catch {
            oracles[x.c].setPrice(x.fair);
            // Refused: the delivery sits at the predicted address, which only the owner's position can ever be.
            if (coins[x.c].balanceOf(x.predicted) < x.amount) _violate("a refused open lost the delivery");
            if (x.predicted.code.length != 0) _track(x.predicted, x.owner, x.c, x.amount);
            else _lateDelivery(x.owner, p, x.c, x.amount, x.predicted);
        }
    }

    function _checkOpen(OpenCtx memory x, IntentsPlan memory p, address position, uint256 borrowed) internal {
        if (x.late) _violate("a keeper opened after publicOpenUntil");
        if (position != x.predicted) _violate("position is not at the predicted address");
        if (x.fee > p.keeperFeeCap || x.fee * 10 > borrowed) _violate("keeper fee above a cap");
        if (usdc.balanceOf(x.keeper) - x.keeperBefore != x.fee) {
            _violate("keeper was paid something other than the fee");
        }
        if (usdc.balanceOf(x.to) - x.toBefore != borrowed - x.fee) {
            _violate("receiver did not get the loan less the fee");
        }
        if (coins[x.c].balanceOf(position) != 0) _violate("collateral left idle by a successful open");
        if (p.maxLoanPerCollateralX36 == 0) return;
        if (borrowed > Math.mulDiv(x.amount, p.maxLoanPerCollateralX36, SCALE)) {
            _violate("loan above the owner's bound");
        }
        // The G-3 property itself: whatever price the keeper showed the position for one transaction, at the honest
        // price the new loan is inside the market's borrow LTV (target + 2% is below it here).
        (uint256 collateralValue, uint256 liabilityValue) = market.accountLiquidity(position, false);
        if (liabilityValue > collateralValue) _violate("a bounded public open is unhealthy at the honest price");
        if (x.pushed) ++pushedOpensOk;
    }

    /// @dev A delivery whose public open was refused before the position existed: the owner deploys the position
    ///      (anyone can) and is the only one who can open it or take the delivery back.
    function _lateDelivery(address owner, IntentsPlan memory p, uint256 c, uint256 amount, address predicted) internal {
        address position = gateway.deploy(owner, p);
        if (position != predicted) _violate("position is not at the predicted address");
        _track(position, owner, c, amount);
    }

    function _track(address position, address owner, uint256 c, uint256 amount) internal {
        Tracked storage t = tracked[position];
        if (t.owner == address(0)) {
            positions.push(position);
            t.owner = owner;
            t.coin = uint8(c);
        }
        t.delivered += amount;
    }

    function _pick(uint256 seed) internal view returns (LaminarIntentsPosition pos, Tracked storage t) {
        pos = LaminarIntentsPosition(positions[seed % positions.length]);
        t = tracked[address(pos)];
    }

    // ---------------------------------------------------------------- later deliveries and the owner's entries

    function laterDelivery(uint256 posSeed, uint256 amountSeed) external {
        if (positions.length == 0) return;
        (LaminarIntentsPosition pos, Tracked storage t) = _pick(posSeed);
        uint256 amount = _amount(t.coin, amountSeed) / 4 + 1;
        coins[t.coin].mint(address(pos), amount);
        t.delivered += amount;
    }

    function ownerOpens(uint256 posSeed) external {
        if (positions.length == 0) return;
        (LaminarIntentsPosition pos, Tracked storage t) = _pick(posSeed);
        vm.prank(t.owner);
        try pos.open(0) {} catch {}
    }

    function ownerAddsCollateral(uint256 posSeed, uint256 amountSeed) external {
        if (positions.length == 0) return;
        (LaminarIntentsPosition pos, Tracked storage t) = _pick(posSeed);
        uint256 pull = amountSeed % 3 == 0 ? 0 : _amount(t.coin, amountSeed) / 4;
        coins[t.coin].mint(t.owner, pull);
        vm.startPrank(t.owner);
        coins[t.coin].approve(address(pos), pull);
        try pos.addCollateral(pull) {
            t.delivered += pull;
        } catch {
            coins[t.coin].approve(address(pos), 0);
            // keep the owner's wallet out of the books
            coins[t.coin].transfer(address(0xdead), pull);
        }
        vm.stopPrank();
    }

    function repay(uint256 posSeed, uint256 amountSeed, bool byOwner) external {
        if (positions.length == 0) return;
        (LaminarIntentsPosition pos, Tracked storage t) = _pick(posSeed);
        uint256 debt = market.debtOf(address(pos));
        if (debt == 0) return;
        // Anyone may repay for a position; the payer here is the owner or the liquidator's wallet, never the stranger.
        address payer = byOwner ? t.owner : liquidator;
        uint256 amount = bound(amountSeed, 1, debt * 2);
        usdc.mint(payer, amount);
        vm.startPrank(payer);
        usdc.approve(address(pos), amount);
        uint256 repaid = pos.repay(amount);
        usdc.approve(address(pos), 0);
        vm.stopPrank();
        if (repaid != (amount > debt ? debt : amount)) _violate("repay took something other than min(amount, debt)");
        if (market.debtOf(address(pos)) > debt - repaid) _violate("repay did not lower the debt by what it took");
    }

    function ownerUnwinds(uint256 posSeed, bool toOwner) external {
        if (positions.length == 0) return;
        (LaminarIntentsPosition pos, Tracked storage t) = _pick(posSeed);
        uint256 debt = market.debtOf(address(pos));
        address to = toOwner ? t.owner : bridgeOut;
        // The owner sends a little more than the debt: the rest must come back, not stay in the position.
        uint256 pull = debt + 7e6;
        usdc.mint(t.owner, pull);
        vm.startPrank(t.owner);
        usdc.approve(address(pos), pull);
        // An owner with the money for the debt can always close and take every unit of posted collateral.
        uint256 posted = _escrow(t.coin).balanceOf(address(pos));
        try pos.unwind(pull, to) returns (uint256, uint256 collateralOut) {
            t.ownerOut += collateralOut;
            ++unwindsOk;
            if (collateralOut != posted) _violate("unwind returned less than the posted collateral");
            if (market.debtOf(address(pos)) != 0) _violate("unwind left debt");
            if (evc.isControllerEnabled(address(pos), address(market))) _violate("unwind left the controller on");
        } catch {
            _violate("an owner holding the whole debt could not unwind");
        }
        vm.stopPrank();
    }

    function ownerWithdraws(uint256 posSeed, uint256 amountSeed, bool idle) external {
        if (positions.length == 0) return;
        (LaminarIntentsPosition pos, Tracked storage t) = _pick(posSeed);
        MockERC20 coin = coins[t.coin];
        vm.startPrank(t.owner);
        if (idle) {
            uint256 have = coin.balanceOf(address(pos));
            if (have != 0) {
                uint256 amount = bound(amountSeed, 1, have);
                pos.withdrawIdle(address(coin), amount, t.owner);
                t.ownerOut += amount;
            }
        } else {
            uint256 posted = _escrow(t.coin).balanceOf(address(pos));
            if (posted != 0) {
                uint256 amount = bound(amountSeed, 1, posted);
                // refused when it would leave the loan under-collateralised
                try pos.withdrawCollateral(amount, t.owner) {
                    t.ownerOut += amount;
                } catch {}
            }
        }
        vm.stopPrank();
    }

    function ownerBorrowsMore(uint256 posSeed, uint256 amountSeed) external {
        if (positions.length == 0) return;
        (LaminarIntentsPosition pos, Tracked storage t) = _pick(posSeed);
        vm.prank(t.owner);
        try pos.borrowMore(bound(amountSeed, 1, 20_000e6), t.owner) {} catch {}
    }

    // ---------------------------------------------------------------- the stranger

    /// @dev Every entry a stranger might try on someone else's position or depositor. None may succeed, except a
    ///      first open of a position that was deployed but never opened, which is public by design.
    function strangerTries(uint256 posSeed, uint8 which, uint256 amountSeed) external {
        if (positions.length == 0) return;
        (LaminarIntentsPosition pos, Tracked storage t) = _pick(posSeed);
        bool wasOpened = pos.opened();
        IntentsPlan memory p = pos.plan();
        bool late = p.publicOpenUntil != 0 && block.timestamp > p.publicOpenUntil;
        uint256 amount = bound(amountSeed, 1, 1e8);
        vm.startPrank(stranger);
        uint256 w = which % 8;
        bool ok;
        if (w == 0) {
            try pos.open(0) {
                ok = true;
            } catch {}
            if (ok && (wasOpened || late)) _violate("a stranger opened an opened or expired position");
            vm.stopPrank();
            return;
        } else if (w == 1) {
            try pos.addCollateral(0) {
                ok = true;
            } catch {}
        } else if (w == 2) {
            try pos.borrowMore(amount, stranger) {
                ok = true;
            } catch {}
        } else if (w == 3) {
            try pos.unwind(0, stranger) {
                ok = true;
            } catch {}
        } else if (w == 4) {
            try pos.withdrawCollateral(amount, stranger) {
                ok = true;
            } catch {}
        } else if (w == 5) {
            try pos.withdrawIdle(address(coins[t.coin]), amount, stranger) {
                ok = true;
            } catch {}
        } else if (w == 6) {
            try pos.initialize(stranger, p) {
                ok = true;
            } catch {}
        } else {
            try pos.openFor(stranger, 0) {
                ok = true;
            } catch {}
        }
        vm.stopPrank();
        if (ok) _violate("a stranger got through an owner-only or gateway-only entry of a position");
    }

    function strangerTriesDepositor(uint256 depSeed, uint8 which, uint256 amountSeed) external {
        if (depositorList.length == 0) return;
        LaminarIntentsDepositor dep = LaminarIntentsDepositor(depositorList[depSeed % depositorList.length]);
        DepositPlan memory p = dep.plan();
        address token = dep.asset();
        bool ok;
        vm.startPrank(stranger);
        if (which % 3 == 0) {
            try dep.sweep(token, bound(amountSeed, 0, 1e8), stranger) {
                ok = true;
            } catch {}
        } else if (which % 3 == 1) {
            try dep.initialize(stranger, p) {
                ok = true;
            } catch {}
        } else {
            try dep.pushFor(stranger, 0) {
                ok = true;
            } catch {}
        }
        vm.stopPrank();
        if (ok) _violate("a stranger got through an owner-only or factory-only entry of a depositor");
    }

    // ---------------------------------------------------------------- depositors

    function deliverAndPush(uint256 ownerSeed, uint8 kindSeed, uint256 amountSeed, uint256 feeSeed) external {
        address owner = owners[ownerSeed % 3];
        address keeper = keepers[feeSeed % 2];
        uint256 k = kindSeed % 4;
        DepositPlan memory p;
        MockERC20 token;
        uint256 amount;
        if (k == 0) {
            p.kind = DepositKind.Market;
            p.target = address(market);
            token = usdc;
            amount = bound(amountSeed, 1, 500_000e6);
        } else if (k == 3) {
            // With no fund registry set (the launch configuration, OM-R2 D-1) a fund plan never deposits.
            p.kind = DepositKind.Fund;
            p.target = address(market);
            token = usdc;
            amount = bound(amountSeed, 1, 500_000e6);
        } else {
            p.kind = DepositKind.Escrow;
            p.target = address(_escrow(k - 1));
            token = coins[k - 1];
            amount = _amount(k - 1, amountSeed);
        }
        p.minIn = ++nonce;
        p.keeperFeeCap = bound(feeSeed, 0, amount / 10);
        uint256 fee = bound(feeSeed >> 8, 0, p.keeperFeeCap + 1);

        address predicted = depositors.predict(owner, p);
        token.mint(predicted, amount);
        uint256 sharesBefore = IEVault(p.target).balanceOf(owner);
        uint256 keeperBefore = token.balanceOf(keeper);
        vm.prank(keeper);
        try depositors.deployAndPush(owner, p, fee) returns (address dep, uint256 shares) {
            ++pushesOk;
            _trackDepositor(dep, owner);
            if (p.kind == DepositKind.Fund) _violate("a fund plan deposited with no registry");
            if (dep != predicted) _violate("depositor is not at the predicted address");
            if (fee > p.keeperFeeCap || fee * 20 > amount) _violate("depositor keeper fee above a cap");
            if (token.balanceOf(keeper) - keeperBefore != fee) _violate("depositor paid the keeper something else");
            if (IEVault(p.target).balanceOf(owner) - sharesBefore != shares) {
                _violate("shares did not go to the owner");
            }
            if (token.balanceOf(dep) != 0) _violate("a push left tokens behind");
            if (token == usdc) keeperFeesPaid += fee;
        } catch {
            if (token.balanceOf(predicted) < amount) _violate("a refused push lost the delivery");
            // The owner takes a refused delivery back.
            address dep = depositors.deploy(owner, p);
            _trackDepositor(dep, owner);
            vm.prank(owner);
            LaminarIntentsDepositor(dep).sweep(address(token), amount, owner);
        }
    }

    function _trackDepositor(address dep, address owner) internal {
        if (depositorOwner[dep] == address(0)) {
            depositorList.push(dep);
            depositorOwner[dep] = owner;
        }
    }

    // ---------------------------------------------------------------- the world

    function movePrice(uint8 coinSeed, uint16 pctOfNow) external {
        uint256 c = coinSeed % 2;
        uint256 p = oracles[c].price() * bound(pctOfNow, 60, 150) / 100;
        oracles[c].setPrice(bound(p, fairStart[c] / 5, fairStart[c] * 5));
    }

    function wait(uint32 secs) external {
        skip(bound(secs, 1, 20 days));
    }

    /// @param dropPct The collateral price falls by up to 40% first (never below the floor), so that liquidations
    ///        of gateway positions do happen in a run.
    function liquidate(uint256 posSeed, uint8 dropPct) external {
        if (positions.length == 0) return;
        (LaminarIntentsPosition pos, Tracked storage t) = _pick(posSeed);
        uint256 lower = oracles[t.coin].price() * (100 - bound(dropPct, 0, 40)) / 100;
        oracles[t.coin].setPrice(bound(lower, fairStart[t.coin] / 5, fairStart[t.coin] * 5));
        IEVault escrowVault = _escrow(t.coin);
        try market.checkLiquidation(liquidator, address(pos), address(escrowVault)) returns (
            uint256 maxRepay, uint256
        ) {
            if (maxRepay == 0) return;
            uint256 before = escrowVault.balanceOf(address(pos));
            vm.startPrank(liquidator);
            evc.enableCollateral(liquidator, address(escrowVault));
            evc.enableController(liquidator, address(market));
            try market.liquidate(address(pos), address(escrowVault), maxRepay, 0) {
                t.seized += before - escrowVault.balanceOf(address(pos));
                ++liquidationsOk;
            } catch {}
            vm.stopPrank();
        } catch {}
    }
}

/// @notice Invariants of the cross-chain entry points (spec: a delivery is either posted for the owner or still under
///         the owner's control; only the plan's receiver and a capped keeper fee ever leave an open; nobody but the
///         owner moves a position; a bounded public open cannot be made to over-borrow, OM-R1 G-3).
/// forge-config: default.invariant.runs = 16
/// forge-config: default.invariant.depth = 48
/// forge-config: ci.invariant.runs = 64
/// forge-config: ci.invariant.depth = 64
contract OpenMarketsIntentsInvariantsTest is OpenMarketsTestBase {
    OpenMarketsIntentsHandler internal handler;
    LaminarIntentsGateway internal gateway;
    LaminarIntentsDepositorFactory internal depositors;
    MockERC20[2] internal coins;

    function setUp() public override {
        super.setUp();
        gateway = _deployIntentsGateway(address(evc), address(factory), MIN_OPEN_VALUE_USD);
        // The launch configuration: no fund registry.
        depositors = new LaminarIntentsDepositorFactory(address(factory), address(0));
        _supply(market, lender, 1_000_000_000e6);
        coins = [wbtc, weth];
        MockAssetOracle[2] memory oracles = [wbtcOracle, wethOracle];
        handler = new OpenMarketsIntentsHandler(factory, evc, gateway, depositors, market, usdc, coins, oracles);
        // The liquidator carries the debt it takes over on its own collateral.
        _depositCollateral(wethEscrow, makeAddr("inv-liquidator"), 1_000_000e18);
        targetContract(address(handler));
    }

    function invariant_NoRuleWasBroken() public view {
        assertEq(handler.violations(), 0, handler.lastViolation());
    }

    /// @dev Every unit of collateral that reached a position is idle in it, posted in the escrow under it, back
    ///      with its owner, or was taken by a liquidation. Nothing else can hold it.
    function invariant_EveryDeliveryIsAccountedFor() public view {
        uint256 n = handler.positionCount();
        for (uint256 i; i < n; ++i) {
            address pos = handler.positions(i);
            (address owner, uint8 c, uint256 delivered, uint256 ownerOut, uint256 seized) = handler.tracked(pos);
            IEVault escrowVault = IEVault(factory.escrowVaultOf(address(coins[c])));
            assertEq(
                coins[c].balanceOf(pos) + escrowVault.convertToAssets(escrowVault.balanceOf(pos)) + ownerOut + seized,
                delivered,
                "collateral books"
            );
            assertEq(LaminarIntentsPosition(pos).owner(), owner, "owner never changes");
            assertEq(gateway.predict(owner, LaminarIntentsPosition(pos).plan()), pos, "plan never changes");
            assertTrue(gateway.isPosition(pos));
            assertEq(usdc.balanceOf(pos), 0, "a position holds no loan asset at rest");
            assertEq(market.balanceOf(pos), 0);
        }
    }

    function invariant_DepositorsHoldNothingAndKeepTheirOwner() public view {
        uint256 n = handler.depositorCount();
        for (uint256 i; i < n; ++i) {
            address dep = handler.depositorList(i);
            address owner = handler.depositorOwner(dep);
            assertEq(LaminarIntentsDepositor(dep).owner(), owner, "owner never changes");
            assertEq(depositors.predict(owner, LaminarIntentsDepositor(dep).plan()), dep, "plan never changes");
            assertEq(usdc.balanceOf(dep) + wbtc.balanceOf(dep) + weth.balanceOf(dep), 0, "nothing at rest");
            assertEq(market.balanceOf(dep) + wbtcEscrow.balanceOf(dep) + wethEscrow.balanceOf(dep), 0);
        }
    }

    /// @dev Keepers only ever hold the fees the opens and pushes paid them, and a stranger never gains anything.
    function invariant_OnlyFeesReachKeepersAndNothingReachesStrangers() public view {
        assertEq(handler.keeperBalance(), handler.keeperFeesPaid());
        (uint256 loanAsset, uint256 c0, uint256 c1) = handler.strangerBalances();
        assertEq(loanAsset + c0 + c1, 0);
    }

    /// @dev The implementations behind the clones can never be initialised or used.
    function invariant_ImplementationsStayDead() public view {
        assertEq(LaminarIntentsPosition(gateway.implementation()).owner(), address(0xdead));
        assertEq(LaminarIntentsDepositor(depositors.implementation()).owner(), address(0xdead));
    }
}
