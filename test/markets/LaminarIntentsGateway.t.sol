// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IEVault} from "evk/EVault/IEVault.sol";

import {MockERC20} from "../mocks/MockERC20.sol";
import {MockAssetOracle} from "./mocks/MockAssetOracle.sol";
import {ILaminarMarketFactory} from "../../src/markets/ILaminarMarketFactory.sol";
import {OpenMarketsTestBase} from "./OpenMarketsTestBase.sol";
import {IntentsPlan, ILaminarIntentsGateway} from "../../src/markets/intents/ILaminarIntentsGateway.sol";
import {LaminarIntentsGateway} from "../../src/markets/intents/LaminarIntentsGateway.sol";
import {LaminarIntentsPosition} from "../../src/markets/intents/LaminarIntentsPosition.sol";

/// @notice Open Markets intents gateway: a 1Click delivery to a predicted address becomes a loan in one call, with
///         no admin anywhere, and the owner keeps every exit (spec invariants "a position owner can always repay and
///         withdraw surplus collateral" and "open() either completes or leaves the collateral under the owner").
contract LaminarIntentsGatewayTest is OpenMarketsTestBase {
    LaminarIntentsGateway internal gateway;
    address internal user = makeAddr("user");
    address internal keeper = makeAddr("keeper");
    address internal bridgeOut = makeAddr("oneClickDepositAddress");

    uint256 internal constant MIN_USD = MIN_OPEN_VALUE_USD;

    function setUp() public override {
        super.setUp();
        // The deploy script's own path, so these tests run exactly what mainnet gets.
        gateway = _deployIntentsGateway(address(evc), address(factory), MIN_USD);
        _supply(market, lender, 1_000_000e6);
    }

    function _plan() internal view returns (IntentsPlan memory p) {
        p = IntentsPlan({
            market: address(market),
            collateral: address(wbtc),
            targetLtvBps: 0.5e4,
            minCollateralIn: 0.01e8,
            receiver: address(0),
            keeperFeeCap: 20e6,
            maxLoanPerCollateralX36: 0,
            publicOpenUntil: 0
        });
    }

    /// @dev What 1Click does: the solver sends the collateral to the predicted address.
    function _deliver(address to, uint256 amount) internal {
        wbtc.mint(to, amount);
    }

    function _open(IntentsPlan memory p, uint256 btc, uint256 fee) internal returns (LaminarIntentsPosition pos) {
        address predicted = gateway.predict(user, p);
        _deliver(predicted, btc);
        vm.prank(keeper);
        (address position,) = gateway.deployAndOpen(user, p, fee);
        assertEq(position, predicted);
        pos = LaminarIntentsPosition(position);
    }

    // ================================================================================================================
    // 1. Open
    // ================================================================================================================

    function test_DeliveryToThePredictedAddressOpensInOneCall() public {
        IntentsPlan memory p = _plan();
        LaminarIntentsPosition pos = _open(p, 1e8, 10e6);

        // 1 BTC at $60k, 50% target LTV: 30k borrowed, 10 to the keeper, the rest to the owner.
        assertEq(market.debtOf(address(pos)), 30_000e6);
        assertEq(usdc.balanceOf(keeper), 10e6);
        assertEq(usdc.balanceOf(user), 30_000e6 - 10e6);
        assertEq(wbtcEscrow.balanceOf(address(pos)), 1e8);
        assertEq(wbtc.balanceOf(address(pos)), 0);
        assertTrue(evc.isCollateralEnabled(address(pos), address(wbtcEscrow)));
        assertTrue(evc.isControllerEnabled(address(pos), address(market)));
        assertEq(pos.owner(), user);
        assertTrue(gateway.isPosition(address(pos)));
    }

    function test_LoanCanLeaveThroughA1ClickDepositAddress() public {
        IntentsPlan memory p = _plan();
        p.receiver = bridgeOut;
        _open(p, 1e8, 0);
        assertEq(usdc.balanceOf(bridgeOut), 30_000e6);
        assertEq(usdc.balanceOf(user), 0);
    }

    function test_OnlyTheOwnerOpensASecondDelivery() public {
        IntentsPlan memory p = _plan();
        LaminarIntentsPosition pos = _open(p, 1e8, 0);
        assertTrue(pos.opened());
        _deliver(address(pos), 0.5e8);
        // OM-R1 M-1: a stranger can no longer turn a later transfer into a loan the owner did not ask for.
        vm.prank(stranger);
        vm.expectRevert(LaminarIntentsPosition.AlreadyOpened.selector);
        pos.open(0);
        vm.prank(keeper);
        vm.expectRevert(LaminarIntentsPosition.AlreadyOpened.selector);
        gateway.deployAndOpen(user, p, 0);
        // The owner may open it on purpose.
        vm.prank(user);
        assertEq(pos.open(0), 15_000e6);
        assertEq(wbtcEscrow.balanceOf(address(pos)), 1.5e8);
        assertEq(market.debtOf(address(pos)), 45_000e6);
    }

    function test_OwnerTopUpPostsCollateralWithoutBorrowing() public {
        IntentsPlan memory p = _plan();
        LaminarIntentsPosition pos = _open(p, 1e8, 0);
        wbtc.mint(user, 0.5e8);
        vm.startPrank(user);
        wbtc.approve(address(pos), 0.5e8);
        assertEq(pos.addCollateral(0.5e8), 0.5e8);
        vm.stopPrank();
        assertEq(wbtcEscrow.balanceOf(address(pos)), 1.5e8);
        assertEq(market.debtOf(address(pos)), 30_000e6); // LTV fell from 50% to 33%
        assertEq(wbtc.balanceOf(address(pos)), 0);
        vm.prank(stranger);
        vm.expectRevert(LaminarIntentsPosition.NotOwner.selector);
        pos.addCollateral(0);
    }

    function test_OwnerRescuesAPositionAboveBorrowLtvWithIdleCollateral() public {
        IntentsPlan memory p = _plan();
        LaminarIntentsPosition pos = _open(p, 1e8, 0);
        // BTC falls to $38,500: 30k debt on $38.5k is 77.9%, above the 75% borrow LTV, below the 80% liquidation LTV.
        wbtcOracle.setPrice(38_500e18);
        (uint256 c, uint256 l) = market.accountLiquidity(address(pos), true);
        assertGt(c, l); // not liquidatable yet
        // A transfer that already arrived (open would refuse it) is posted by the owner without borrowing.
        _deliver(address(pos), 0.2e8);
        vm.prank(user);
        pos.addCollateral(0);
        assertEq(wbtcEscrow.balanceOf(address(pos)), 1.2e8);
        assertEq(market.debtOf(address(pos)), 30_000e6);
    }

    function test_KeeperFeeIsCappedAtTenPercentOfTheLoan() public {
        IntentsPlan memory p = _plan();
        p.minCollateralIn = 0;
        p.keeperFeeCap = 20e6;
        // 0.004 BTC = $240, 50% LTV: a $120 loan, so at most $12 to the keeper even though the plan allows $20.
        address predicted = gateway.predict(user, p);
        _deliver(predicted, 0.004e8);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(LaminarIntentsPosition.FeeAboveCap.selector, 13e6, 12e6));
        gateway.deployAndOpen(user, p, 13e6);
        vm.prank(keeper);
        (, uint256 borrowed) = gateway.deployAndOpen(user, p, 12e6);
        assertEq(borrowed, 120e6);
        assertEq(usdc.balanceOf(keeper), 12e6);
    }

    function test_DeployIsIdempotentAndBindsOwnerAndPlan() public {
        IntentsPlan memory p = _plan();
        address a = gateway.deploy(user, p);
        assertEq(gateway.deploy(user, p), a);
        vm.prank(stranger);
        assertEq(gateway.deploy(user, p), a); // whoever pays changes nothing
        IntentsPlan memory q = _plan();
        q.targetLtvBps = 0.4e4;
        assertTrue(gateway.predict(user, q) != a);
        assertTrue(gateway.predict(stranger, p) != a);
        vm.expectRevert(ILaminarIntentsGateway.ZeroOwner.selector);
        gateway.deploy(address(0), p);
    }

    function test_NoOneButTheGatewayInitialises() public {
        LaminarIntentsPosition impl = LaminarIntentsPosition(gateway.implementation());
        vm.expectRevert(LaminarIntentsPosition.NotGateway.selector);
        impl.initialize(user, _plan());
        address pos = gateway.deploy(user, _plan());
        vm.prank(address(gateway));
        vm.expectRevert(LaminarIntentsPosition.AlreadyInitialized.selector);
        LaminarIntentsPosition(pos).initialize(stranger, _plan());
        vm.prank(stranger);
        vm.expectRevert(LaminarIntentsPosition.NotGateway.selector);
        LaminarIntentsPosition(pos).openFor(stranger, 0);
    }

    // ================================================================================================================
    // 2. A refused open leaves the delivery with the owner
    // ================================================================================================================

    function _expectRefused(IntentsPlan memory p, uint256 btc, uint256 fee, bytes memory err) internal {
        address predicted = gateway.predict(user, p);
        _deliver(predicted, btc);
        vm.prank(keeper);
        vm.expectRevert(err);
        gateway.deployAndOpen(user, p, fee);
        // The coins stay at the address; the owner deploys and takes them back.
        address pos = gateway.deploy(user, p);
        vm.prank(user);
        LaminarIntentsPosition(pos).withdrawIdle(address(wbtc), btc, user);
        assertEq(wbtc.balanceOf(user), btc);
    }

    function test_RefusesAFeeAboveTheCap() public {
        _expectRefused(
            _plan(), 1e8, 21e6, abi.encodeWithSelector(LaminarIntentsPosition.FeeAboveCap.selector, 21e6, 20e6)
        );
    }

    function test_RefusesATargetLtvAtOrAboveTheMarketsBorrowLtv() public {
        IntentsPlan memory p = _plan();
        p.targetLtvBps = 0.75e4;
        _expectRefused(
            p, 1e8, 0, abi.encodeWithSelector(LaminarIntentsPosition.LtvAboveLimit.selector, uint16(0.75e4), 0.75e4)
        );
    }

    function test_RefusesADeliveryBelowThePlansMinimum() public {
        _expectRefused(
            _plan(), 0.005e8, 0, abi.encodeWithSelector(LaminarIntentsPosition.BelowMinimumIn.selector, 0.005e8, 0.01e8)
        );
    }

    function test_RefusesDustBelowTheDeploymentMinimum() public {
        IntentsPlan memory p = _plan();
        p.minCollateralIn = 0;
        // 0.001 BTC = $60 < $100
        _expectRefused(
            p, 0.001e8, 0, abi.encodeWithSelector(LaminarIntentsPosition.BelowMinimumValue.selector, 60e18, MIN_USD)
        );
    }

    function test_RefusesAMarketTheFactoryDidNotCreate() public {
        IntentsPlan memory p = _plan();
        p.market = address(wbtcEscrow);
        _expectRefused(p, 1e8, 0, abi.encodeWithSelector(LaminarIntentsPosition.NotMarket.selector, p.market));
    }

    function test_RefusesACollateralTheMarketDoesNotAccept() public {
        MockERC20 other = new MockERC20("Other", "OTH", 18);
        address otherEscrow = factory.escrowOf(address(other));
        IntentsPlan memory p = _plan();
        p.collateral = address(other);
        address predicted = gateway.predict(user, p);
        other.mint(predicted, 1e18);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(LaminarIntentsPosition.NotCollateral.selector, otherEscrow));
        gateway.deployAndOpen(user, p, 0);
    }

    function test_RefusesWhenTheMarketCannotLendThatMuch() public {
        // The lender withdraws all but 1,000 USDC.
        uint256 shares = market.balanceOf(lender) - market.convertToShares(1000e6);
        vm.prank(lender);
        market.redeem(shares, lender, lender);
        address predicted = gateway.predict(user, _plan());
        _deliver(predicted, 1e8);
        vm.prank(keeper);
        vm.expectRevert();
        gateway.deployAndOpen(user, _plan(), 0);
        assertEq(wbtc.balanceOf(predicted), 1e8);
    }

    function test_RefusesWithNothingDelivered() public {
        address pos = gateway.deploy(user, _plan());
        vm.expectRevert(LaminarIntentsPosition.NothingToOpen.selector);
        LaminarIntentsPosition(pos).open(0);
    }

    // ================================================================================================================
    // 3. The owner's exits
    // ================================================================================================================

    function test_OnlyTheOwnerBorrowsMoreAndTheMarketBoundsIt() public {
        LaminarIntentsPosition pos = _open(_plan(), 1e8, 0);
        vm.prank(stranger);
        vm.expectRevert(LaminarIntentsPosition.NotOwner.selector);
        pos.borrowMore(1e6, stranger);
        vm.prank(user);
        pos.borrowMore(10_000e6, user);
        assertEq(market.debtOf(address(pos)), 40_000e6);
        // Borrow LTV 75% of $60k = $45k: 5,001 more is refused.
        vm.prank(user);
        vm.expectRevert();
        pos.borrowMore(5001e6, user);
    }

    function test_AnyoneRepaysAndTheOwnerUnwindsToAnyAddress() public {
        LaminarIntentsPosition pos = _open(_plan(), 1e8, 0);
        skip(30 days);
        uint256 debt = market.debtOf(address(pos));
        assertGt(debt, 30_000e6);

        usdc.mint(stranger, 5000e6);
        vm.startPrank(stranger);
        usdc.approve(address(pos), type(uint256).max);
        assertEq(pos.repay(5000e6), 5000e6);
        vm.stopPrank();

        vm.prank(stranger);
        vm.expectRevert(LaminarIntentsPosition.NotOwner.selector);
        pos.unwind(0, stranger);

        // The owner pays back the rest (plus a surplus that is returned) and sends the BTC to a 1Click address.
        uint256 rest = market.debtOf(address(pos));
        usdc.mint(user, rest + 7e6);
        uint256 before = usdc.balanceOf(user);
        vm.startPrank(user);
        usdc.approve(address(pos), type(uint256).max);
        (uint256 repaid, uint256 out) = pos.unwind(rest + 7e6, bridgeOut);
        vm.stopPrank();
        assertEq(repaid, rest);
        assertEq(out, 1e8);
        assertEq(wbtc.balanceOf(bridgeOut), 1e8);
        assertEq(market.debtOf(address(pos)), 0);
        assertFalse(evc.isControllerEnabled(address(pos), address(market)));
        assertEq(usdc.balanceOf(user), before - rest);
    }

    function test_UnwindRefusesWhileDebtRemains() public {
        LaminarIntentsPosition pos = _open(_plan(), 1e8, 0);
        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(LaminarIntentsPosition.DebtOutstanding.selector, 30_000e6));
        pos.unwind(0, user);
    }

    function test_OwnerWithdrawsSurplusCollateralButNotBelowTheLtv() public {
        LaminarIntentsPosition pos = _open(_plan(), 1e8, 0);
        // $30k debt at 75% borrow LTV needs $40k of BTC: 0.3 BTC ($18k) is surplus, 0.4 is not.
        vm.prank(user);
        pos.withdrawCollateral(0.3e8, user);
        assertEq(wbtc.balanceOf(user), 0.3e8);
        vm.prank(user);
        vm.expectRevert();
        pos.withdrawCollateral(0.1e8, user);
        vm.prank(stranger);
        vm.expectRevert(LaminarIntentsPosition.NotOwner.selector);
        pos.withdrawCollateral(1, stranger);
    }

    function test_EscrowSharesCannotLeaveThroughWithdrawIdleBelowTheLtv() public {
        LaminarIntentsPosition pos = _open(_plan(), 1e8, 0);
        vm.prank(user);
        vm.expectRevert();
        pos.withdrawIdle(address(wbtcEscrow), 1e8, user);
    }

    // ================================================================================================================
    // 4. Liquidation works on a gateway position like any other account
    // ================================================================================================================

    function test_AnUnderwaterPositionIsLiquidatedAndTheOwnerKeepsTheRest() public {
        LaminarIntentsPosition pos = _open(_plan(), 1e8, 0);
        vm.prank(user);
        pos.borrowMore(14_000e6, user); // $44k of $45k
        skip(2);
        wbtcOracle.setPrice(50_000e18); // liquidation LTV 80% of $50k = $40k < $44k

        _depositCollateral(wbtcEscrow, liquidator, 1e8);
        usdc.mint(liquidator, 100_000e6);
        vm.startPrank(liquidator);
        usdc.approve(address(market), type(uint256).max);
        evc.enableController(liquidator, address(market));
        (uint256 maxRepay,) = market.checkLiquidation(liquidator, address(pos), address(wbtcEscrow));
        assertGt(maxRepay, 0);
        market.liquidate(address(pos), address(wbtcEscrow), maxRepay, 0);
        market.repay(type(uint256).max, liquidator);
        market.disableController();
        vm.stopPrank();

        // The owner repays what is left and takes the remaining BTC home.
        uint256 left = market.debtOf(address(pos));
        uint256 sharesLeft = wbtcEscrow.balanceOf(address(pos));
        assertGt(sharesLeft, 0);
        usdc.mint(user, left);
        vm.startPrank(user);
        usdc.approve(address(pos), type(uint256).max);
        (, uint256 out) = pos.unwind(left, user);
        vm.stopPrank();
        assertGt(out, 0);
        assertEq(market.debtOf(address(pos)), 0);
    }

    // ================================================================================================================
    // 5. No key
    // ================================================================================================================

    function test_GatewayAndPositionsHoldNoAdminFunction() public view {
        // The gateway's only state is its immutables and the deployed-position set; positions answer only to their
        // owner. Nothing here can pause, list, delist or upgrade.
        assertEq(gateway.evc(), address(evc));
        assertEq(gateway.marketFactory(), address(factory));
        assertEq(gateway.minOpenValueUsd(), MIN_USD);
        assertEq(LaminarIntentsPosition(gateway.implementation()).owner(), address(0xdead));
        assertEq(IERC20(address(market)).balanceOf(address(gateway)), 0);
        assertEq(IEVault(address(market)).governorAdmin(), address(0));
    }

    function testFuzz_OpenBorrowsTheTargetLtvOrRefuses(uint256 btc, uint16 ltv) public {
        btc = bound(btc, 1, 10e8);
        ltv = uint16(bound(ltv, 1, 0.8e4));
        IntentsPlan memory p = _plan();
        p.targetLtvBps = ltv;
        p.minCollateralIn = 0;
        p.keeperFeeCap = 0;
        address predicted = gateway.predict(user, p);
        _deliver(predicted, btc);
        vm.prank(keeper);
        // Opens exactly when the target is under the borrow LTV and the delivery is worth at least $100 and lends
        // something; otherwise the whole delivery is still at the address.
        uint256 expected = btc * 60_000e6 / 1e8 * ltv / 1e4;
        bool opens = ltv < 0.75e4 && btc * 60_000e18 / 1e8 >= MIN_USD && expected > 0;
        try gateway.deployAndOpen(user, p, 0) returns (address pos, uint256 borrowed) {
            assertTrue(opens, "opened a plan it should refuse");
            assertEq(borrowed, expected);
            assertEq(market.debtOf(pos), borrowed);
            assertEq(usdc.balanceOf(user), borrowed);
            assertEq(wbtcEscrow.balanceOf(pos), btc);
        } catch {
            assertFalse(opens, "refused a plan it should open");
            assertEq(wbtc.balanceOf(predicted), btc);
        }
    }

    // ================================================================================================================
    // Loan bound (OM-R1 G-3)
    // ================================================================================================================

    /// @dev The loan the app quotes for 1 BTC at $60,000 and a 50% target, plus 2%: 30,600 USDC per BTC.
    uint256 internal constant BOUND_X36 = uint256(30_600e6) * 1e36 / 1e8;

    function _attackOpen(IntentsPlan memory p) internal returns (address position, uint256 borrowed) {
        position = gateway.predict(user, p);
        _deliver(position, 1e8);
        // One transaction of an attacker who can move the collateral's price: up, open, back.
        wbtcOracle.setPrice(100_000e18);
        vm.prank(stranger);
        (, borrowed) = gateway.deployAndOpen(user, p, 0);
        wbtcOracle.setPrice(60_000e18);
        vm.warp(block.timestamp + 2); // past the liquidation cool-off
    }

    function test_LoanBound_ZeroMeansNoBound_OpenAtAMovedPriceIsLiquidatable() public {
        // The finding itself, kept as the record of what the bound is for.
        (address position, uint256 borrowed) = _attackOpen(_plan());
        assertEq(borrowed, 50_000e6);
        (uint256 maxRepay,) = market.checkLiquidation(liquidator, position, address(wbtcEscrow));
        assertGt(maxRepay, 0);
    }

    function test_LoanBound_CutsTheLoanAtAMovedPrice() public {
        IntentsPlan memory p = _plan();
        p.maxLoanPerCollateralX36 = BOUND_X36;
        (address position, uint256 borrowed) = _attackOpen(p);
        assertEq(borrowed, 30_600e6, "cut to the owner's bound, not sized at the moved price");
        assertApproxEqAbs(market.debtOf(position), 30_600e6, 100, "two seconds of interest at most");
        assertEq(usdc.balanceOf(user), 30_600e6);
        assertEq(wbtcEscrow.balanceOf(position), 1e8, "all the collateral is still posted");
        (uint256 maxRepay, uint256 maxYield) = market.checkLiquidation(liquidator, position, address(wbtcEscrow));
        assertEq(maxRepay, 0, "healthy at the real price");
        assertEq(maxYield, 0);
    }

    function test_LoanBound_AboveTheHonestLoanChangesNothing() public {
        IntentsPlan memory p = _plan();
        p.maxLoanPerCollateralX36 = BOUND_X36;
        LaminarIntentsPosition pos = _open(p, 1e8, 10e6);
        assertEq(market.debtOf(address(pos)), 30_000e6);
        assertEq(usdc.balanceOf(user), 30_000e6 - 10e6);
    }

    function test_LoanBound_ScalesWithTheDelivery() public {
        IntentsPlan memory p = _plan();
        p.maxLoanPerCollateralX36 = BOUND_X36;
        address position = gateway.predict(user, p);
        _deliver(position, 0.25e8);
        wbtcOracle.setPrice(100_000e18);
        vm.prank(keeper);
        (, uint256 borrowed) = gateway.deployAndOpen(user, p, 0);
        assertEq(borrowed, 30_600e6 / 4);
    }

    function test_LoanBound_KeeperFeeShareIsOfTheCutLoan() public {
        IntentsPlan memory p = _plan();
        p.keeperFeeCap = 10_000e6;
        p.maxLoanPerCollateralX36 = BOUND_X36;
        address position = gateway.predict(user, p);
        _deliver(position, 1e8);
        wbtcOracle.setPrice(100_000e18);
        // 10% of the uncut 50,000 loan would be 5,000; of the cut loan it is 3,060.
        uint256 shareCap = 30_600e6 * 0.1e4 / 1e4;
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(LaminarIntentsPosition.FeeAboveCap.selector, shareCap + 1, shareCap));
        gateway.deployAndOpen(user, p, shareCap + 1);
        vm.prank(keeper);
        (, uint256 borrowed) = gateway.deployAndOpen(user, p, shareCap);
        assertEq(borrowed, 30_600e6);
        assertEq(usdc.balanceOf(keeper), shareCap);
    }

    function test_LoanBound_IsPartOfTheAddress() public view {
        IntentsPlan memory p = _plan();
        IntentsPlan memory q = _plan();
        q.maxLoanPerCollateralX36 = BOUND_X36;
        assertTrue(gateway.predict(user, p) != gateway.predict(user, q));
        IntentsPlan memory r = _plan();
        r.maxLoanPerCollateralX36 = BOUND_X36 + 1;
        assertTrue(gateway.predict(user, q) != gateway.predict(user, r));
    }

    function test_LoanBound_AHugeBoundCannotOverflow() public {
        IntentsPlan memory p = _plan();
        p.maxLoanPerCollateralX36 = type(uint256).max;
        LaminarIntentsPosition pos = _open(p, 1e8, 0);
        assertEq(market.debtOf(address(pos)), 30_000e6);

        // An 18-decimal collateral, where delivery times bound exceeds 2^256: the 512-bit product still fits.
        IntentsPlan memory q = _plan();
        q.collateral = address(weth);
        q.minCollateralIn = 1e18;
        q.maxLoanPerCollateralX36 = type(uint256).max;
        address position = gateway.predict(user, q);
        weth.mint(position, 10e18); // $30,000 at $3,000
        vm.prank(keeper);
        (, uint256 borrowed) = gateway.deployAndOpen(user, q, 0);
        assertEq(borrowed, 15_000e6);
    }

    function test_LoanBound_OwnersSecondOpenIsBoundToo() public {
        IntentsPlan memory p = _plan();
        p.maxLoanPerCollateralX36 = BOUND_X36;
        LaminarIntentsPosition pos = _open(p, 1e8, 0);
        _deliver(address(pos), 1e8);
        wbtcOracle.setPrice(100_000e18);
        vm.prank(user);
        uint256 borrowed = pos.open(0);
        assertEq(borrowed, 30_600e6, "bound on the collateral of this open only");
        assertEq(market.debtOf(address(pos)), 60_600e6);
    }

    function test_LoanBound_CutsOnAnEighteenDecimalCollateral() public {
        // 10 WETH at $3,000 and a 50% target: 15,000 honest; the bound allows 1,530 USDC per WETH.
        IntentsPlan memory q = _plan();
        q.collateral = address(weth);
        q.minCollateralIn = 1e18;
        q.maxLoanPerCollateralX36 = uint256(1530e6) * 1e36 / 1e18;
        address position = gateway.predict(user, q);
        weth.mint(position, 10e18);
        wethOracle.setPrice(5000e18);
        vm.prank(stranger);
        (, uint256 borrowed) = gateway.deployAndOpen(user, q, 0);
        assertEq(borrowed, 15_300e6);
    }

    function test_LoanBound_HoldsWhenTheLoanAssetsPriceIsPushedDown() public {
        // The other way to enlarge the loan: make the borrowed asset look cheap. The bound is in units, so it holds.
        IntentsPlan memory p = _plan();
        p.maxLoanPerCollateralX36 = BOUND_X36;
        address position = gateway.predict(user, p);
        _deliver(position, 1e8);
        usdcOracle.setPrice(0.6e18);
        vm.prank(stranger);
        (, uint256 borrowed) = gateway.deployAndOpen(user, p, 0);
        assertEq(borrowed, 30_600e6);
    }

    function test_LoanBound_HoldsOnADirectOpenOfADeployedClone() public {
        IntentsPlan memory p = _plan();
        p.maxLoanPerCollateralX36 = BOUND_X36;
        LaminarIntentsPosition pos = LaminarIntentsPosition(gateway.deploy(user, p));
        _deliver(address(pos), 1e8);
        wbtcOracle.setPrice(100_000e18);
        vm.prank(stranger);
        assertEq(pos.open(0), 30_600e6);
        assertEq(pos.plan().maxLoanPerCollateralX36, BOUND_X36);
    }

    function test_LoanBound_ADonationRaisesBoundAndCollateralTogether() public {
        IntentsPlan memory p = _plan();
        p.maxLoanPerCollateralX36 = BOUND_X36;
        address position = gateway.predict(user, p);
        _deliver(position, 1e8);
        _deliver(position, 1e8); // a stranger's gift
        wbtcOracle.setPrice(100_000e18);
        vm.prank(stranger);
        (, uint256 borrowed) = gateway.deployAndOpen(user, p, 0);
        assertEq(borrowed, 61_200e6, "the same loan per unit of collateral");
        assertEq(wbtcEscrow.balanceOf(position), 2e8);
    }

    function test_LoanBound_ABoundThatRoundsToZeroOpensNothing() public {
        IntentsPlan memory p = _plan();
        p.maxLoanPerCollateralX36 = 1; // rounds to a loan of zero
        address position = gateway.predict(user, p);
        _deliver(position, 1e8);
        vm.prank(keeper);
        vm.expectRevert(LaminarIntentsPosition.NothingToOpen.selector);
        gateway.deployAndOpen(user, p, 0);
        assertEq(wbtc.balanceOf(position), 1e8, "the delivery waits, untouched");
    }

    function test_LoanBound_ABoundAtOrBelowTheFeeOpensNothing() public {
        IntentsPlan memory p = _plan();
        p.maxLoanPerCollateralX36 = uint256(10e6) * 1e36 / 1e8; // a 10 USDC loan per BTC
        address position = gateway.predict(user, p);
        _deliver(position, 1e8);
        vm.prank(keeper);
        vm.expectRevert(LaminarIntentsPosition.NothingToOpen.selector);
        gateway.deployAndOpen(user, p, 10e6); // the fee would be the whole cut loan
        vm.prank(keeper);
        (, uint256 borrowed) = gateway.deployAndOpen(user, p, 1e6); // 10% of the cut loan
        assertEq(borrowed, 10e6);
    }

    function test_LoanBound_FineGrainedForACheapCollateral() public {
        // The reviewer's case: an 18-decimal token worth $0.00001 against a 6-decimal loan asset. One token borrows
        // 5 micro-USDC at a 50% target; the bound adds 2%. At a 1e18 scale that bound would be the integer 5 (no
        // tolerance) or 6 (20% over); at 1e36 it is exact.
        MockERC20 cheap = new MockERC20("Cheap", "CHEAP", 18);
        MockAssetOracle cheapOracle = new MockAssetOracle(address(cheap), 18, USD, 0.00001e18);
        ILaminarMarketFactory.MarketParams memory mp = _params();
        ILaminarMarketFactory.CollateralParams[] memory cs = new ILaminarMarketFactory.CollateralParams[](1);
        cs[0] = ILaminarMarketFactory.CollateralParams(address(cheap), address(cheapOracle), 0.75e4, 0.8e4);
        mp.collaterals = cs;
        (address m,) = _create(creator, mp);
        _supply(IEVault(m), lender, 100_000e6);

        IntentsPlan memory p = _plan();
        p.market = m;
        p.collateral = address(cheap);
        p.minCollateralIn = 1e18;
        p.maxLoanPerCollateralX36 = uint256(5.1e6) * 1e36 / 1e24; // 5.1 USDC per 1,000,000 tokens
        address position = gateway.predict(user, p);
        cheap.mint(position, 100_000_000e18); // $1,000
        cheapOracle.setPrice(0.0001e18); // moved up ten times
        vm.prank(stranger);
        (, uint256 borrowed) = gateway.deployAndOpen(user, p, 0);
        assertEq(borrowed, 510e6, "the honest 500 plus exactly 2%");
    }

    function testFuzz_LoanBound_NeverMoreThanTheBoundAndHealthyAtTheQuotedPrice(uint256 btc, uint256 pumped) public {
        btc = bound(btc, 0.01e8, 30e8); // the market holds 1,000,000 USDC
        pumped = bound(pumped, 60_000e18, 10_000_000e18);
        IntentsPlan memory p = _plan();
        p.maxLoanPerCollateralX36 = BOUND_X36;
        address position = gateway.predict(user, p);
        _deliver(position, btc);
        wbtcOracle.setPrice(pumped);
        vm.prank(stranger);
        (, uint256 borrowed) = gateway.deployAndOpen(user, p, 0);
        wbtcOracle.setPrice(60_000e18);
        assertLe(borrowed, btc * BOUND_X36 / 1e36);
        vm.warp(block.timestamp + 2);
        (uint256 maxRepay,) = market.checkLiquidation(liquidator, position, address(wbtcEscrow));
        assertEq(maxRepay, 0);
    }

    // ================================================================================================================
    // Public open deadline
    // ================================================================================================================

    function test_PublicOpenUntil_AfterItOnlyTheOwnerOpens() public {
        IntentsPlan memory p = _plan();
        p.maxLoanPerCollateralX36 = BOUND_X36;
        p.publicOpenUntil = uint64(block.timestamp + 1 hours);
        address position = gateway.predict(user, p);
        _deliver(position, 1e8);

        vm.warp(block.timestamp + 1 hours + 1);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(LaminarIntentsPosition.PublicOpenOver.selector, p.publicOpenUntil));
        gateway.deployAndOpen(user, p, 0);

        // The owner still opens, or takes the delivery back.
        LaminarIntentsPosition pos = LaminarIntentsPosition(gateway.deploy(user, p));
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(LaminarIntentsPosition.PublicOpenOver.selector, p.publicOpenUntil));
        pos.open(0);
        vm.prank(user);
        assertEq(pos.open(0), 30_000e6);
    }

    function test_PublicOpenUntil_AtTheDeadlineAnyoneStillOpens() public {
        IntentsPlan memory p = _plan();
        p.publicOpenUntil = uint64(block.timestamp + 1 hours);
        address position = gateway.predict(user, p);
        _deliver(position, 1e8);
        vm.warp(p.publicOpenUntil);
        vm.prank(keeper);
        (, uint256 borrowed) = gateway.deployAndOpen(user, p, 0);
        assertEq(borrowed, 30_000e6);
    }

    function test_PublicOpenUntil_OwnerTakesAnUnopenedDeliveryBack() public {
        IntentsPlan memory p = _plan();
        p.publicOpenUntil = uint64(block.timestamp + 1 hours);
        LaminarIntentsPosition pos = LaminarIntentsPosition(gateway.deploy(user, p));
        _deliver(address(pos), 1e8);
        vm.warp(block.timestamp + 2 hours);
        vm.prank(user);
        pos.withdrawIdle(address(wbtc), 1e8, user);
        assertEq(wbtc.balanceOf(user), 1e8);
    }

    function test_PublicOpenUntil_IsPartOfTheAddress() public view {
        IntentsPlan memory p = _plan();
        IntentsPlan memory q = _plan();
        q.publicOpenUntil = 1;
        assertTrue(gateway.predict(user, p) != gateway.predict(user, q));
    }

    function test_PublicOpenUntil_TheOwnerOpensThroughTheGatewayAfterIt() public {
        IntentsPlan memory p = _plan();
        p.publicOpenUntil = uint64(block.timestamp + 1 hours);
        address position = gateway.predict(user, p);
        _deliver(position, 1e8);
        vm.warp(block.timestamp + 2 hours);
        vm.prank(user);
        (, uint256 borrowed) = gateway.deployAndOpen(user, p, 0);
        assertEq(borrowed, 30_000e6);
    }

    function test_PublicOpenUntil_AnOpenedPositionStillAnswersAlreadyOpened() public {
        IntentsPlan memory p = _plan();
        p.publicOpenUntil = uint64(block.timestamp + 1 hours);
        LaminarIntentsPosition pos = _open(p, 1e8, 0);
        _deliver(address(pos), 1e8);
        vm.warp(block.timestamp + 2 hours);
        vm.prank(stranger);
        vm.expectRevert(LaminarIntentsPosition.AlreadyOpened.selector);
        pos.open(0);
    }

    // ================================================================================================================
    // Mutation gaps (slither-mutate on LaminarIntentsPosition, 2026-11-27)
    // ================================================================================================================

    function test_RefusesATargetLtvAboveTheMarketsBorrowLtvByItsOwnCheck() public {
        IntentsPlan memory p = _plan();
        p.targetLtvBps = 0.76e4;
        _expectRefused(
            p, 1e8, 0, abi.encodeWithSelector(LaminarIntentsPosition.LtvAboveLimit.selector, uint16(0.76e4), 0.75e4)
        );
    }

    function test_ADeliveryWorthExactlyTheMinimumOpens() public {
        IntentsPlan memory p = _plan();
        p.minCollateralIn = 0;
        wbtcOracle.setPrice(50_000e18);
        // 0.002 BTC at $50k is exactly $100.
        LaminarIntentsPosition pos = _open(p, 0.002e8, 0);
        assertEq(market.debtOf(address(pos)), 50e6);
    }

    function test_AddCollateralWithNothingToAddIsRefused() public {
        LaminarIntentsPosition pos = _open(_plan(), 1e8, 0);
        vm.prank(user);
        vm.expectRevert(LaminarIntentsPosition.NothingToOpen.selector);
        pos.addCollateral(0);
    }

    function test_RepayTakesNoMoreThanTheDebt() public {
        LaminarIntentsPosition pos = _open(_plan(), 1e8, 0);
        uint256 debt = market.debtOf(address(pos));
        usdc.mint(stranger, debt + 500e6);
        vm.startPrank(stranger);
        usdc.approve(address(pos), type(uint256).max);
        assertEq(pos.repay(debt + 500e6), debt);
        vm.stopPrank();
        assertEq(usdc.balanceOf(stranger), 500e6);
        assertEq(usdc.balanceOf(address(pos)), 0);
        assertEq(market.debtOf(address(pos)), 0);
        // With no debt left a repay takes nothing.
        vm.prank(stranger);
        assertEq(pos.repay(100e6), 0);
        assertEq(usdc.balanceOf(stranger), 500e6);
    }

    function test_OwnerBorrowsAgainAfterAnUnwind() public {
        LaminarIntentsPosition pos = _open(_plan(), 1e8, 0);
        uint256 debt = market.debtOf(address(pos));
        usdc.mint(user, debt);
        vm.startPrank(user);
        usdc.approve(address(pos), debt);
        pos.unwind(debt, user);
        assertFalse(evc.isControllerEnabled(address(pos), address(market)));
        // The unwind switched the market off as controller; borrowMore switches it on again.
        wbtc.approve(address(pos), 1e8);
        pos.addCollateral(1e8);
        pos.borrowMore(10_000e6, user);
        vm.stopPrank();
        assertEq(market.debtOf(address(pos)), 10_000e6);
        assertTrue(evc.isControllerEnabled(address(pos), address(market)));
    }

    function test_TheDollarMinimumAppliesOnlyToDollarMarkets() public {
        // A market whose unit of account is its own borrow asset: values are in USDC units, not 18-decimal USD.
        MockAssetOracle btcInUsdc = new MockAssetOracle(address(wbtc), 8, address(usdc), 60_000e6);
        ILaminarMarketFactory.MarketParams memory mp = _params();
        mp.unitOfAccount = address(usdc);
        mp.borrowAssetOracle = address(0);
        ILaminarMarketFactory.CollateralParams[] memory cs = new ILaminarMarketFactory.CollateralParams[](1);
        cs[0] = ILaminarMarketFactory.CollateralParams(address(wbtc), address(btcInUsdc), 0.75e4, 0.8e4);
        mp.collaterals = cs;
        (address m,) = _create(creator, mp);
        _supply(IEVault(m), lender, 100_000e6);

        IntentsPlan memory p = _plan();
        p.market = m;
        p.minCollateralIn = 0;
        // 0.001 BTC = 60 USDC: below $100, but this market has no dollar unit to measure it in.
        _open(p, 0.001e8, 0);
        assertEq(IEVault(m).debtOf(gateway.predict(user, p)), 30e6);
    }
}
