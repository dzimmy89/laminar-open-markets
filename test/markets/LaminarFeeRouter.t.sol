// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IEVC} from "ethereum-vault-connector/interfaces/IEthereumVaultConnector.sol";
import {IEVault} from "evk/EVault/IEVault.sol";

import {MockERC20} from "../mocks/MockERC20.sol";
import {OpenMarketsTestBase} from "./OpenMarketsTestBase.sol";
import {LaminarFeeRouter} from "../../src/markets/LaminarFeeRouter.sol";

/// @notice A controller that seizes through `controlCollateral`, to show the router refuses that path (no hooks, no checks).
contract SeizingController {
    IEVC internal immutable evc;

    constructor(IEVC evc_) {
        evc = evc_;
    }

    function checkAccountStatus(address, address[] calldata) external pure returns (bytes4) {
        return this.checkAccountStatus.selector;
    }

    function seize(address target, address account, bytes calldata data) external {
        evc.controlCollateral(target, account, 0, data);
    }
}

contract LaminarFeeRouterTest is OpenMarketsTestBase {
    LaminarFeeRouter internal router;
    address internal collector;

    function setUp() public override {
        super.setUp();
        collector = address(d.feeCollector);
        router = _deployFeeRouter(laminarSafe, address(evc), address(factory), collector);
    }

    // ---------------------------------------------------------------- helpers

    function _routerSupply(IEVault vault, address who, uint256 gross, uint16 maxBps) internal returns (uint256) {
        MockERC20 a = MockERC20(vault.asset());
        a.mint(who, gross);
        vm.startPrank(who);
        a.approve(address(router), gross);
        uint256 shares = router.supply(address(vault), gross, who, maxBps);
        vm.stopPrank();
        return shares;
    }

    function _payOutBatch(
        address owner_,
        address account,
        address vault,
        bytes memory vaultCall,
        LaminarFeeRouter.Action a
    ) internal {
        IEVC.BatchItem[] memory items = new IEVC.BatchItem[](2);
        items[0] = IEVC.BatchItem(vault, account, 0, vaultCall);
        items[1] = IEVC.BatchItem(
            address(router),
            account,
            0,
            abi.encodeCall(LaminarFeeRouter.payOut, (IERC20(IEVault(vault).asset()), a, 50, 0))
        );
        vm.prank(owner_);
        evc.batch(items);
    }

    // ---------------------------------------------------------------- deploy and rates

    function test_DeploysWithTheApprovedSchedule() public view {
        assertEq(router.owner(), laminarSafe);
        assertEq(router.feeCollector(), collector);
        assertEq(address(router.evc()), address(evc));
        assertEq(address(router.marketFactory()), address(factory));
        assertEq(router.feeBps(LaminarFeeRouter.Action.Supply), 5);
        assertEq(router.feeBps(LaminarFeeRouter.Action.Withdraw), 5);
        assertEq(router.feeBps(LaminarFeeRouter.Action.CollateralIn), 5);
        assertEq(router.feeBps(LaminarFeeRouter.Action.CollateralOut), 5);
        assertEq(router.feeBps(LaminarFeeRouter.Action.Borrow), 10);
        assertEq(router.feeBps(LaminarFeeRouter.Action.Repay), 0);
        assertEq(router.MAX_FEE_BPS(), 50);
        assertEq(router.RAISE_DELAY(), 48 hours);
    }

    function test_ConstructorRefusesARateAboveTheCap() public {
        uint16[6] memory bps = [uint16(5), 5, 5, 5, 51, 0];
        vm.expectRevert(abi.encodeWithSelector(LaminarFeeRouter.FeeAboveMax.selector, uint16(51)));
        new LaminarFeeRouter(laminarSafe, address(evc), address(factory), collector, bps);
    }

    function test_ConstructorTakesRatesAtTheCap() public {
        uint16[6] memory bps = [uint16(50), 50, 50, 50, 50, 50];
        LaminarFeeRouter r = new LaminarFeeRouter(laminarSafe, address(evc), address(factory), collector, bps);
        assertEq(r.feeBps(LaminarFeeRouter.Action.Repay), 50);
    }

    function test_SettingTheSameRateLeavesNothingPending() public {
        vm.prank(laminarSafe);
        router.setFee(LaminarFeeRouter.Action.Borrow, 10);
        (uint16 p, uint64 from) = router.pendingFee(LaminarFeeRouter.Action.Borrow);
        assertEq(p, 0);
        assertEq(from, 0);
        assertEq(router.feeBps(LaminarFeeRouter.Action.Borrow), 10);
    }

    function _seizer() internal returns (SeizingController c) {
        c = new SeizingController(IEVC(address(evc)));
        vm.startPrank(lender);
        evc.enableCollateral(lender, address(router));
        evc.enableController(lender, address(c));
        vm.stopPrank();
    }

    function test_AControllerCannotPullTheOwnersApproval() public {
        SeizingController c = _seizer();
        usdc.mint(lender, 1000e6);
        vm.prank(lender);
        usdc.approve(address(router), 1000e6);
        vm.expectRevert(LaminarFeeRouter.NotOwner.selector);
        c.seize(address(router), lender, abi.encodeCall(LaminarFeeRouter.supply, (address(market), 1000e6, lender, 50)));
        assertEq(usdc.balanceOf(lender), 1000e6);
    }

    function test_AControllerCannotRunPayOut() public {
        SeizingController c = _seizer();
        usdc.mint(address(router), 1e6);
        vm.expectRevert(LaminarFeeRouter.NotOwner.selector);
        c.seize(
            address(router),
            lender,
            abi.encodeCall(LaminarFeeRouter.payOut, (IERC20(address(usdc)), LaminarFeeRouter.Action.Withdraw, 50, 0))
        );
    }

    function test_ConstructorRefusesZeroAddresses() public {
        uint16[6] memory bps;
        vm.expectRevert(LaminarFeeRouter.ZeroAddress.selector);
        new LaminarFeeRouter(laminarSafe, address(0), address(factory), collector, bps);
        vm.expectRevert(LaminarFeeRouter.ZeroAddress.selector);
        new LaminarFeeRouter(laminarSafe, address(evc), address(0), collector, bps);
        vm.expectRevert(LaminarFeeRouter.ZeroAddress.selector);
        new LaminarFeeRouter(laminarSafe, address(evc), address(factory), address(0), bps);
    }

    function test_ACutAppliesAtOnce() public {
        vm.prank(laminarSafe);
        router.setFee(LaminarFeeRouter.Action.Borrow, 3);
        assertEq(router.feeBps(LaminarFeeRouter.Action.Borrow), 3);
        (uint16 p, uint64 from) = router.pendingFee(LaminarFeeRouter.Action.Borrow);
        assertEq(p, 0);
        assertEq(from, 0);
    }

    function test_ARaiseWaitsFortyEightHours() public {
        vm.prank(laminarSafe);
        router.setFee(LaminarFeeRouter.Action.Supply, 20);
        assertEq(router.feeBps(LaminarFeeRouter.Action.Supply), 5);
        (uint16 p, uint64 from) = router.pendingFee(LaminarFeeRouter.Action.Supply);
        assertEq(p, 20);
        assertEq(from, block.timestamp + 48 hours);

        skip(48 hours - 1);
        assertEq(router.feeBps(LaminarFeeRouter.Action.Supply), 5);
        skip(1);
        assertEq(router.feeBps(LaminarFeeRouter.Action.Supply), 20);
        (p, from) = router.pendingFee(LaminarFeeRouter.Action.Supply);
        assertEq(p, 0);
        assertEq(from, 0);
    }

    function test_ACutCancelsAPendingRaise() public {
        vm.startPrank(laminarSafe);
        router.setFee(LaminarFeeRouter.Action.Supply, 40);
        router.setFee(LaminarFeeRouter.Action.Supply, 5);
        vm.stopPrank();
        skip(3 days);
        assertEq(router.feeBps(LaminarFeeRouter.Action.Supply), 5);
    }

    function test_ANewRaiseRestartsTheDelay() public {
        vm.startPrank(laminarSafe);
        router.setFee(LaminarFeeRouter.Action.Supply, 10);
        skip(47 hours);
        router.setFee(LaminarFeeRouter.Action.Supply, 12);
        vm.stopPrank();
        skip(2 hours);
        assertEq(router.feeBps(LaminarFeeRouter.Action.Supply), 5);
        skip(46 hours);
        assertEq(router.feeBps(LaminarFeeRouter.Action.Supply), 12);
    }

    function test_ARaiseFromAnAppliedRaiseKeepsTheAppliedRate() public {
        vm.startPrank(laminarSafe);
        router.setFee(LaminarFeeRouter.Action.Supply, 10);
        skip(48 hours);
        router.setFee(LaminarFeeRouter.Action.Supply, 15);
        vm.stopPrank();
        assertEq(router.feeBps(LaminarFeeRouter.Action.Supply), 10);
        skip(48 hours);
        assertEq(router.feeBps(LaminarFeeRouter.Action.Supply), 15);
    }

    function test_SetFeeRefusesAboveTheCapAndStrangers() public {
        vm.prank(laminarSafe);
        vm.expectRevert(abi.encodeWithSelector(LaminarFeeRouter.FeeAboveMax.selector, uint16(51)));
        router.setFee(LaminarFeeRouter.Action.Supply, 51);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        router.setFee(LaminarFeeRouter.Action.Supply, 1);
    }

    function test_RenounceIsDisabled() public {
        vm.prank(laminarSafe);
        vm.expectRevert(LaminarFeeRouter.RenounceDisabled.selector);
        router.renounceOwnership();
    }

    function test_QuoteRoundsDown() public view {
        assertEq(router.quote(LaminarFeeRouter.Action.Supply, 1_000_000e6), 500e6);
        assertEq(router.quote(LaminarFeeRouter.Action.Borrow, 1999), 1);
        assertEq(router.quote(LaminarFeeRouter.Action.Supply, 1999), 0);
    }

    // ---------------------------------------------------------------- money in

    function test_SupplyChargesTheSupplyRate() public {
        uint256 shares = _routerSupply(market, lender, 10_000e6, 50);
        assertEq(usdc.balanceOf(collector), 5e6);
        assertEq(market.convertToAssets(shares), 9995e6);
        assertEq(market.balanceOf(lender), shares);
        assertEq(usdc.balanceOf(address(router)), 0);
        assertEq(usdc.allowance(address(router), address(market)), 0);
    }

    function test_CollateralInChargesTheCollateralRate() public {
        vm.prank(laminarSafe);
        router.setFee(LaminarFeeRouter.Action.CollateralIn, 2);
        uint256 shares = _routerSupply(wbtcEscrow, borrower, 1e8, 50);
        assertEq(wbtc.balanceOf(collector), 2e4);
        assertEq(wbtcEscrow.convertToAssets(shares), 1e8 - 2e4);
    }

    function test_SupplyRefusesOtherVaults() public {
        usdc.mint(lender, 1e6);
        vm.startPrank(lender);
        usdc.approve(address(router), 1e6);
        vm.expectRevert(abi.encodeWithSelector(LaminarFeeRouter.NotOpenMarketsVault.selector, stranger));
        router.supply(stranger, 1e6, lender, 50);
        vm.stopPrank();
    }

    function test_SupplyRefusesAZeroReceiver() public {
        usdc.mint(lender, 1e6);
        vm.startPrank(lender);
        usdc.approve(address(router), 1e6);
        vm.expectRevert(LaminarFeeRouter.ZeroAddress.selector);
        router.supply(address(market), 1e6, address(0), 50);
        vm.stopPrank();
    }

    function test_SupplyRefusesARateAboveTheCallersLimit() public {
        usdc.mint(lender, 1e6);
        vm.startPrank(lender);
        usdc.approve(address(router), 1e6);
        vm.expectRevert(abi.encodeWithSelector(LaminarFeeRouter.FeeAboveLimit.selector, uint16(5), uint16(4)));
        router.supply(address(market), 1e6, lender, 4);
        vm.stopPrank();
    }

    function test_SupplyRefusesNothing() public {
        vm.prank(lender);
        vm.expectRevert(LaminarFeeRouter.NothingToPay.selector);
        router.supply(address(market), 0, lender, 50);
    }

    function test_ARaiseSignedForBeforeItAppliesIsNotCharged() public {
        vm.prank(laminarSafe);
        router.setFee(LaminarFeeRouter.Action.Supply, 30);
        skip(48 hours);
        usdc.mint(lender, 1e6);
        vm.startPrank(lender);
        usdc.approve(address(router), 1e6);
        vm.expectRevert(abi.encodeWithSelector(LaminarFeeRouter.FeeAboveLimit.selector, uint16(30), uint16(5)));
        router.supply(address(market), 1e6, lender, 5);
        vm.stopPrank();
    }

    function _openLoan() internal {
        _supply(market, lender, 100_000e6);
        _depositCollateral(wbtcEscrow, borrower, 1e8);
        _borrow(market, borrower, 10_000e6);
    }

    function test_RepayPartAtTheDefaultRateChargesNothing() public {
        _openLoan();
        uint256 debtBefore = market.debtOf(borrower);
        usdc.mint(stranger, 1000e6);
        vm.startPrank(stranger);
        usdc.approve(address(router), 1000e6);
        uint256 repaid = router.repay(address(market), 1000e6, borrower, 50);
        vm.stopPrank();
        assertEq(repaid, 1000e6);
        assertEq(usdc.balanceOf(collector), 0);
        assertApproxEqAbs(market.debtOf(borrower), debtBefore - 1000e6, 1);
    }

    function test_RepayPartChargesTheRepayRate() public {
        _openLoan();
        vm.prank(laminarSafe);
        router.setFee(LaminarFeeRouter.Action.Repay, 10);
        skip(48 hours);
        uint256 debtBefore = market.debtOf(borrower);
        usdc.mint(borrower, 1000e6);
        vm.startPrank(borrower);
        usdc.approve(address(router), 1000e6);
        uint256 repaid = router.repay(address(market), 1000e6, borrower, 10);
        vm.stopPrank();
        assertEq(repaid, 999e6);
        assertEq(usdc.balanceOf(collector), 1e6);
        assertApproxEqAbs(market.debtOf(borrower), debtBefore - 999e6, 1);
    }

    function test_RepayAllPullsTheDebtPlusTheFee() public {
        _openLoan();
        vm.prank(laminarSafe);
        router.setFee(LaminarFeeRouter.Action.Repay, 10);
        skip(48 hours);
        uint256 debt = market.debtOf(borrower);
        uint256 fee = debt * 10 / 1e4;
        usdc.mint(borrower, debt + fee + 7);
        vm.startPrank(borrower);
        usdc.approve(address(router), type(uint256).max);
        uint256 repaid = router.repay(address(market), type(uint256).max, borrower, 10);
        vm.stopPrank();
        assertEq(repaid, debt);
        assertEq(market.debtOf(borrower), 0);
        assertEq(usdc.balanceOf(collector), fee);
        assertEq(usdc.balanceOf(borrower), 10_000e6 + 7); // the loan itself plus the spare 7
        assertEq(usdc.balanceOf(address(router)), 0);
        assertEq(usdc.allowance(address(router), address(market)), 0);
    }

    function test_RepayAllRefusesARateAboveTheLimitAndNoDebt() public {
        _openLoan();
        vm.prank(laminarSafe);
        router.setFee(LaminarFeeRouter.Action.Repay, 1);
        skip(48 hours);
        vm.prank(borrower);
        vm.expectRevert(abi.encodeWithSelector(LaminarFeeRouter.FeeAboveLimit.selector, uint16(1), uint16(0)));
        router.repay(address(market), type(uint256).max, borrower, 0);
        vm.prank(stranger);
        vm.expectRevert(LaminarFeeRouter.NothingToPay.selector);
        router.repay(address(market), type(uint256).max, stranger, 50);
    }

    function test_RepayAboveTheDebtReverts() public {
        _openLoan();
        uint256 debt = market.debtOf(borrower);
        usdc.mint(borrower, debt + 1e6);
        vm.startPrank(borrower);
        usdc.approve(address(router), type(uint256).max);
        vm.expectRevert();
        router.repay(address(market), debt + 1e6, borrower, 50);
        vm.stopPrank();
    }

    function test_RepayRefusesEscrowsAndZeroReceiver() public {
        vm.expectRevert(abi.encodeWithSelector(LaminarFeeRouter.NotMarket.selector, address(wbtcEscrow)));
        router.repay(address(wbtcEscrow), 1, borrower, 50);
        vm.expectRevert(LaminarFeeRouter.ZeroAddress.selector);
        router.repay(address(market), 1, address(0), 50);
    }

    // ---------------------------------------------------------------- money out

    function test_WithdrawThroughTheRouter() public {
        _supply(market, lender, 10_000e6);
        _payOutBatch(
            lender,
            lender,
            address(market),
            abi.encodeWithSignature("withdraw(uint256,address,address)", 4000e6, address(router), lender),
            LaminarFeeRouter.Action.Withdraw
        );
        assertEq(usdc.balanceOf(lender), 3998e6);
        assertEq(usdc.balanceOf(collector), 2e6);
        assertEq(usdc.balanceOf(address(router)), 0);
    }

    function test_WithdrawAllWithRedeemMax() public {
        _supply(market, lender, 10_000e6);
        _payOutBatch(
            lender,
            lender,
            address(market),
            abi.encodeWithSignature("redeem(uint256,address,address)", type(uint256).max, address(router), lender),
            LaminarFeeRouter.Action.Withdraw
        );
        assertEq(market.balanceOf(lender), 0);
        assertEq(usdc.balanceOf(lender), 9995e6);
        assertEq(usdc.balanceOf(collector), 5e6);
        assertEq(usdc.balanceOf(address(router)), 0);
    }

    function test_CollateralOutThroughTheRouter() public {
        _depositCollateral(wbtcEscrow, borrower, 1e8);
        _payOutBatch(
            borrower,
            borrower,
            address(wbtcEscrow),
            abi.encodeWithSignature("withdraw(uint256,address,address)", 1e8, address(router), borrower),
            LaminarFeeRouter.Action.CollateralOut
        );
        assertEq(wbtc.balanceOf(borrower), 1e8 - 5e4);
        assertEq(wbtc.balanceOf(collector), 5e4);
    }

    function test_BorrowFromASubAccountPaysTheOwner() public {
        _supply(market, lender, 100_000e6);
        address sub = address(uint160(borrower) ^ 1);
        MockERC20(address(wbtc)).mint(borrower, 1e8);
        vm.startPrank(borrower);
        wbtc.approve(address(wbtcEscrow), 1e8);
        wbtcEscrow.deposit(1e8, sub);
        evc.enableCollateral(sub, address(wbtcEscrow));
        evc.enableController(sub, address(market));
        vm.stopPrank();

        _payOutBatch(
            borrower,
            sub,
            address(market),
            abi.encodeWithSignature("borrow(uint256,address)", 10_000e6, address(router)),
            LaminarFeeRouter.Action.Borrow
        );
        assertEq(usdc.balanceOf(borrower), 9990e6);
        assertEq(usdc.balanceOf(sub), 0);
        assertEq(usdc.balanceOf(collector), 10e6);
        assertEq(market.debtOf(sub), 10_000e6);
    }

    function test_PayOutOnlyThroughTheEVC() public {
        usdc.mint(address(router), 1e6);
        vm.prank(stranger);
        vm.expectRevert(LaminarFeeRouter.NotEVC.selector);
        router.payOut(IERC20(address(usdc)), LaminarFeeRouter.Action.Withdraw, 50, 0);
    }

    function test_PayOutRefusesMoneyInActions() public {
        LaminarFeeRouter.Action[3] memory bad =
            [LaminarFeeRouter.Action.Supply, LaminarFeeRouter.Action.CollateralIn, LaminarFeeRouter.Action.Repay];
        for (uint256 i; i < 3; ++i) {
            IEVC.BatchItem[] memory items = new IEVC.BatchItem[](1);
            items[0] = IEVC.BatchItem(
                address(router),
                lender,
                0,
                abi.encodeCall(LaminarFeeRouter.payOut, (IERC20(address(usdc)), bad[i], 50, 0))
            );
            vm.prank(lender);
            vm.expectRevert(abi.encodeWithSelector(LaminarFeeRouter.WrongAction.selector, bad[i]));
            evc.batch(items);
        }
    }

    function test_PayOutRefusesAnEmptyBalance() public {
        IEVC.BatchItem[] memory items = new IEVC.BatchItem[](1);
        items[0] = IEVC.BatchItem(
            address(router),
            lender,
            0,
            abi.encodeCall(LaminarFeeRouter.payOut, (IERC20(address(usdc)), LaminarFeeRouter.Action.Withdraw, 50, 0))
        );
        vm.prank(lender);
        vm.expectRevert(LaminarFeeRouter.NothingToPay.selector);
        evc.batch(items);
    }

    function test_PayOutRefusesARateAboveTheCallersLimit() public {
        _supply(market, lender, 10_000e6);
        IEVC.BatchItem[] memory items = new IEVC.BatchItem[](2);
        items[0] = IEVC.BatchItem(
            address(market),
            lender,
            0,
            abi.encodeWithSignature("withdraw(uint256,address,address)", 1e6, address(router), lender)
        );
        items[1] = IEVC.BatchItem(
            address(router),
            lender,
            0,
            abi.encodeCall(LaminarFeeRouter.payOut, (IERC20(address(usdc)), LaminarFeeRouter.Action.Withdraw, 4, 0))
        );
        vm.prank(lender);
        vm.expectRevert(abi.encodeWithSelector(LaminarFeeRouter.FeeAboveLimit.selector, uint16(5), uint16(4)));
        evc.batch(items);
    }

    // ---------------------------------------------------------------- through the EVC

    function test_CollateralInThroughTheEVCWithEnableInOneBatch() public {
        address sub = address(uint160(borrower) ^ 2);
        wbtc.mint(borrower, 1e8);
        vm.prank(borrower);
        wbtc.approve(address(router), 1e8);
        IEVC.BatchItem[] memory items = new IEVC.BatchItem[](2);
        items[0] = IEVC.BatchItem(
            address(router), sub, 0, abi.encodeCall(LaminarFeeRouter.supply, (address(wbtcEscrow), 1e8, sub, 50))
        );
        items[1] = IEVC.BatchItem(
            address(evc), address(0), 0, abi.encodeCall(IEVC.enableCollateral, (sub, address(wbtcEscrow)))
        );
        vm.prank(borrower);
        evc.batch(items);
        assertEq(wbtcEscrow.convertToAssets(wbtcEscrow.balanceOf(sub)), 1e8 - 5e4);
        assertEq(wbtc.balanceOf(collector), 5e4);
        assertTrue(evc.isCollateralEnabled(sub, address(wbtcEscrow)));
    }

    function test_ThroughTheEVCOnlyIntoTheOwnersAccounts() public {
        usdc.mint(lender, 1e6);
        vm.prank(lender);
        usdc.approve(address(router), 1e6);
        IEVC.BatchItem[] memory items = new IEVC.BatchItem[](1);
        items[0] = IEVC.BatchItem(
            address(router), lender, 0, abi.encodeCall(LaminarFeeRouter.supply, (address(market), 1e6, stranger, 50))
        );
        vm.prank(lender);
        vm.expectRevert(abi.encodeWithSelector(LaminarFeeRouter.NotOwnersAccount.selector, stranger));
        evc.batch(items);
    }

    function test_AnOperatorCannotPullTheOwnersTokensElsewhere() public {
        usdc.mint(lender, 1e6);
        vm.startPrank(lender);
        usdc.approve(address(router), 1e6);
        evc.setAccountOperator(lender, stranger, true);
        vm.stopPrank();
        IEVC.BatchItem[] memory items = new IEVC.BatchItem[](1);
        items[0] = IEVC.BatchItem(
            address(router), lender, 0, abi.encodeCall(LaminarFeeRouter.supply, (address(market), 1e6, stranger, 50))
        );
        vm.prank(stranger);
        vm.expectRevert(LaminarFeeRouter.NotOwner.selector);
        evc.batch(items);
    }

    function test_RepayAllThroughTheEVCThenReleaseTheController() public {
        _openLoan();
        uint256 debt = market.debtOf(borrower);
        usdc.mint(borrower, debt);
        vm.prank(borrower);
        usdc.approve(address(router), debt);
        IEVC.BatchItem[] memory items = new IEVC.BatchItem[](2);
        items[0] = IEVC.BatchItem(
            address(router),
            borrower,
            0,
            abi.encodeCall(LaminarFeeRouter.repay, (address(market), type(uint256).max, borrower, 50))
        );
        items[1] = IEVC.BatchItem(address(market), borrower, 0, abi.encodeWithSignature("disableController()"));
        vm.prank(borrower);
        evc.batch(items);
        assertEq(market.debtOf(borrower), 0);
        assertFalse(evc.isControllerEnabled(borrower, address(market)));
        assertEq(usdc.allowance(borrower, address(router)), 0);
    }

    function test_PayOutRefusesLessThanTheStatedMinimum() public {
        _supply(market, lender, 10_000e6);
        IEVC.BatchItem[] memory items = new IEVC.BatchItem[](2);
        items[0] = IEVC.BatchItem(
            address(market),
            lender,
            0,
            abi.encodeWithSignature("withdraw(uint256,address,address)", 1000e6, address(router), lender)
        );
        items[1] = IEVC.BatchItem(
            address(router),
            lender,
            0,
            abi.encodeCall(
                LaminarFeeRouter.payOut, (IERC20(address(usdc)), LaminarFeeRouter.Action.Withdraw, 50, 999.5e6 + 1)
            )
        );
        vm.prank(lender);
        vm.expectRevert(abi.encodeWithSelector(LaminarFeeRouter.BelowMinimum.selector, 999.5e6, 999.5e6 + 1));
        evc.batch(items);
        items[1].data = abi.encodeCall(
            LaminarFeeRouter.payOut, (IERC20(address(usdc)), LaminarFeeRouter.Action.Withdraw, 50, 999.5e6)
        );
        vm.prank(lender);
        evc.batch(items);
        assertEq(usdc.balanceOf(lender), 999.5e6);
    }

    // ---------------------------------------------------------------- fuzz

    function testFuzz_SupplySplitsExactly(uint96 gross, uint16 bps) public {
        gross = uint96(bound(gross, 1, 1e30));
        bps = uint16(bound(bps, 0, 5));
        vm.prank(laminarSafe);
        router.setFee(LaminarFeeRouter.Action.Supply, bps);
        uint256 shares = _routerSupply(market, lender, gross, 50);
        uint256 fee = uint256(gross) * bps / 1e4;
        assertEq(usdc.balanceOf(collector), fee);
        assertEq(market.convertToAssets(shares), gross - fee);
        assertEq(usdc.balanceOf(address(router)), 0);
    }

    function testFuzz_WithdrawSplitsExactly(uint64 amount) public {
        amount = uint64(bound(amount, 1, 10_000e6));
        _supply(market, lender, 10_000e6);
        _payOutBatch(
            lender,
            lender,
            address(market),
            abi.encodeWithSignature("withdraw(uint256,address,address)", amount, address(router), lender),
            LaminarFeeRouter.Action.Withdraw
        );
        uint256 fee = uint256(amount) * 5 / 1e4;
        assertEq(usdc.balanceOf(collector), fee);
        assertEq(usdc.balanceOf(lender), amount - fee);
        assertEq(usdc.balanceOf(address(router)), 0);
    }

    function testFuzz_SupplyThenWithdrawNeverLeavesABalance(uint64 amount, uint16 inBps, uint16 outBps) public {
        amount = uint64(bound(amount, 1, 1e15));
        inBps = uint16(bound(inBps, 0, 50));
        outBps = uint16(bound(outBps, 0, 50));
        vm.startPrank(laminarSafe);
        router.setFee(LaminarFeeRouter.Action.Supply, inBps);
        router.setFee(LaminarFeeRouter.Action.Withdraw, outBps);
        vm.stopPrank();
        vm.warp(block.timestamp + 48 hours);
        _routerSupply(market, lender, amount, 50);
        _payOutBatch(
            lender,
            lender,
            address(market),
            abi.encodeWithSignature("redeem(uint256,address,address)", type(uint256).max, address(router), lender),
            LaminarFeeRouter.Action.Withdraw
        );
        // Everything the user put in is back with the user or with the collector; the router holds nothing.
        assertEq(usdc.balanceOf(address(router)), 0);
        assertApproxEqAbs(usdc.balanceOf(lender) + usdc.balanceOf(collector), amount, 1);
        assertLe(usdc.balanceOf(collector), uint256(amount) * (uint256(inBps) + outBps) / 1e4 + 1);
    }
}
