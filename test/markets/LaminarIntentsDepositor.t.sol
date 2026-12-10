// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {ILaminarRegistry} from "../../src/interfaces/ILaminarRegistry.sol";

import {MockERC20} from "../mocks/MockERC20.sol";
import {OpenMarketsTestBase} from "./OpenMarketsTestBase.sol";
import {
    DepositKind,
    DepositPlan,
    ILaminarIntentsDepositorFactory
} from "../../src/markets/intents/ILaminarIntentsDepositor.sol";
import {LaminarIntentsDepositor} from "../../src/markets/intents/LaminarIntentsDepositor.sol";
import {LaminarIntentsDepositorFactory} from "../../src/markets/intents/LaminarIntentsDepositorFactory.sol";

/// @dev A fund stand-in: an ERC-4626 vault with a Vault B and a receiver allowlist, like `LaminarFund`.
contract MockAllowlistFund is ERC4626 {
    address public immutable vaultB;
    mapping(address => bool) public allowed;

    constructor(IERC20 asset_, address vaultB_) ERC20("Fund", "F") ERC4626(asset_) {
        vaultB = vaultB_;
    }

    function allow(address who) external {
        allowed[who] = true;
    }

    function deposit(uint256 assets, address receiver) public override returns (uint256) {
        require(allowed[receiver], "NotAllowed");
        return super.deposit(assets, receiver);
    }
}

/// @dev Only `fundOf` is read by the depositor.
contract MockFundRegistry {
    mapping(address => ILaminarRegistry.FundRecord) internal _records;

    function register(address fund, address vaultB) external {
        _records[vaultB].fund = fund;
        _records[vaultB].vaultB = vaultB;
    }

    function fundOf(address vaultB) external view returns (ILaminarRegistry.FundRecord memory) {
        return _records[vaultB];
    }
}

/// @notice A 1Click delivery to a predicted depositor address becomes a deposit into a Laminar market, escrow vault
///         or fund in one permissionless call, always credited to the owner, and anything that cannot be deposited
///         stays under the owner's control.
contract LaminarIntentsDepositorTest is OpenMarketsTestBase {
    LaminarIntentsDepositorFactory internal depositors;
    MockFundRegistry internal registry;
    MockAllowlistFund internal fund;
    address internal user = makeAddr("user");
    address internal keeper = makeAddr("keeper");

    function setUp() public override {
        super.setUp();
        registry = new MockFundRegistry();
        fund = new MockAllowlistFund(IERC20(address(usdc)), makeAddr("vaultB"));
        registry.register(address(fund), fund.vaultB());
        depositors = new LaminarIntentsDepositorFactory(address(factory), address(registry));
    }

    function _plan(DepositKind kind, address target) internal pure returns (DepositPlan memory) {
        return DepositPlan({kind: kind, target: target, minIn: 100e6, keeperFeeCap: 5e6});
    }

    function _deliver(DepositPlan memory p, uint256 amount) internal returns (address at) {
        at = depositors.predict(user, p);
        MockERC20(ERC4626(p.target).asset()).mint(at, amount);
    }

    // ---------------------------------------------------------------- happy paths

    function test_DeliveryIsLentInTheMarketForTheOwner() public {
        DepositPlan memory p = _plan(DepositKind.Market, address(market));
        address at = _deliver(p, 1000e6);
        vm.prank(keeper);
        (address d, uint256 shares) = depositors.deployAndPush(user, p, 2e6);
        assertEq(d, at);
        assertEq(market.balanceOf(user), shares);
        assertApproxEqAbs(market.convertToAssets(shares), 998e6, 1);
        assertEq(usdc.balanceOf(keeper), 2e6);
        assertEq(usdc.balanceOf(at), 0);
        assertTrue(depositors.isDepositor(at));
        assertEq(LaminarIntentsDepositor(at).owner(), user);
    }

    function test_DeliveryIsHeldAsCollateralWithNoLoan() public {
        DepositPlan memory p =
            DepositPlan({kind: DepositKind.Escrow, target: address(wbtcEscrow), minIn: 0.01e8, keeperFeeCap: 0.0001e8});
        _deliver(p, 0.5e8);
        vm.prank(keeper);
        depositors.deployAndPush(user, p, 0);
        assertEq(wbtcEscrow.balanceOf(user), 0.5e8);
        assertEq(market.debtOf(user), 0);
    }

    function test_DeliveryBuysFundSharesForAnAllowedOwner() public {
        fund.allow(user);
        DepositPlan memory p = _plan(DepositKind.Fund, address(fund));
        _deliver(p, 500e6);
        vm.prank(keeper);
        depositors.deployAndPush(user, p, 1e6);
        assertEq(fund.balanceOf(user), fund.convertToShares(499e6));
    }

    function test_AnyoneCanPushAgainAndItAlwaysCreditsTheOwner() public {
        DepositPlan memory p = _plan(DepositKind.Market, address(market));
        address at = _deliver(p, 200e6);
        depositors.deployAndPush(user, p, 0);
        usdc.mint(at, 300e6);
        vm.prank(stranger);
        LaminarIntentsDepositor(at).push(0);
        assertApproxEqAbs(market.convertToAssets(market.balanceOf(user)), 500e6, 1);
        assertEq(market.balanceOf(stranger), 0);
    }

    function test_PredictMatchesAndDeployIsIdempotent() public {
        DepositPlan memory p = _plan(DepositKind.Market, address(market));
        address predicted = depositors.predict(user, p);
        assertEq(depositors.deploy(user, p), predicted);
        assertEq(depositors.deploy(user, p), predicted);
        p.minIn = 1;
        assertTrue(depositors.predict(user, p) != predicted);
    }

    // ---------------------------------------------------------------- refusals

    function test_RejectsATargetThatIsNotALaminarVault() public {
        MockAllowlistFund rogue = new MockAllowlistFund(IERC20(address(usdc)), makeAddr("otherVaultB"));
        rogue.allow(user);
        DepositPlan[3] memory bad = [
            _plan(DepositKind.Market, address(rogue)),
            _plan(DepositKind.Escrow, address(market)),
            _plan(DepositKind.Fund, address(rogue))
        ];
        for (uint256 i; i < bad.length; ++i) {
            _deliver(bad[i], 1000e6);
            vm.expectRevert(
                abi.encodeWithSelector(LaminarIntentsDepositor.NotLaminarVault.selector, bad[i].kind, bad[i].target)
            );
            depositors.deployAndPush(user, bad[i], 0);
        }
    }

    function test_FundPlansFailWithoutARegistry() public {
        LaminarIntentsDepositorFactory noFunds = new LaminarIntentsDepositorFactory(address(factory), address(0));
        fund.allow(user);
        DepositPlan memory p = _plan(DepositKind.Fund, address(fund));
        usdc.mint(noFunds.predict(user, p), 500e6);
        vm.expectRevert(
            abi.encodeWithSelector(LaminarIntentsDepositor.NotLaminarVault.selector, DepositKind.Fund, address(fund))
        );
        noFunds.deployAndPush(user, p, 0);
    }

    function test_KeeperFeeIsCappedByPlanAndByShare() public {
        DepositPlan memory p = _plan(DepositKind.Market, address(market));
        _deliver(p, 1000e6);
        vm.expectRevert(abi.encodeWithSelector(LaminarIntentsDepositor.FeeAboveCap.selector, 6e6, 5e6));
        depositors.deployAndPush(user, p, 6e6);

        p.keeperFeeCap = 1000e6;
        p.minIn = 1;
        _deliver(p, 40e6);
        // 5% of 40 is 2.
        vm.expectRevert(abi.encodeWithSelector(LaminarIntentsDepositor.FeeAboveCap.selector, 3e6, 2e6));
        depositors.deployAndPush(user, p, 3e6);
    }

    function test_BelowMinimumStaysForTheOwnerToSweep() public {
        DepositPlan memory p = _plan(DepositKind.Market, address(market));
        address at = _deliver(p, 99e6);
        vm.expectRevert(abi.encodeWithSelector(LaminarIntentsDepositor.BelowMinimumIn.selector, 99e6, 100e6));
        depositors.deployAndPush(user, p, 0);

        depositors.deploy(user, p);
        vm.prank(stranger);
        vm.expectRevert(LaminarIntentsDepositor.NotOwner.selector);
        LaminarIntentsDepositor(at).sweep(address(usdc), 99e6, stranger);

        vm.prank(user);
        LaminarIntentsDepositor(at).sweep(address(usdc), 99e6, user);
        assertEq(usdc.balanceOf(user), 99e6);
    }

    function test_FundAllowlistRefusalLeavesTheDeliveryInPlace() public {
        DepositPlan memory p = _plan(DepositKind.Fund, address(fund));
        address at = _deliver(p, 500e6);
        vm.expectRevert(bytes("NotAllowed"));
        depositors.deployAndPush(user, p, 0);
        assertEq(usdc.balanceOf(at), 500e6);
        // Once the owner is allowed, a retry goes through.
        fund.allow(user);
        depositors.deployAndPush(user, p, 0);
        assertEq(fund.balanceOf(user), fund.convertToShares(500e6));
    }

    function test_OnlyTheFactoryInitialisesOrPushesFor() public {
        DepositPlan memory p = _plan(DepositKind.Market, address(market));
        LaminarIntentsDepositor d = LaminarIntentsDepositor(depositors.deploy(user, p));
        vm.expectRevert(LaminarIntentsDepositor.NotFactory.selector);
        d.initialize(stranger, p);
        vm.expectRevert(LaminarIntentsDepositor.NotFactory.selector);
        d.pushFor(stranger, 0);
        LaminarIntentsDepositor impl = LaminarIntentsDepositor(depositors.implementation());
        vm.prank(address(depositors));
        vm.expectRevert(LaminarIntentsDepositor.AlreadyInitialized.selector);
        impl.initialize(user, p);
    }

    function test_ZeroOwnerRefused() public {
        vm.expectRevert(ILaminarIntentsDepositorFactory.ZeroOwner.selector);
        depositors.deploy(address(0), _plan(DepositKind.Market, address(market)));
    }

    // ---------------------------------------------------------------- mutation gaps (slither-mutate, 2026-11-27)

    function test_AFeeExactlyAtThePlansCapIsPaid() public {
        DepositPlan memory p = _plan(DepositKind.Market, address(market));
        _deliver(p, 1000e6);
        vm.prank(keeper);
        depositors.deployAndPush(user, p, 5e6);
        assertEq(usdc.balanceOf(keeper), 5e6);
    }

    function test_AFeeExactlyAtFivePercentIsPaidAndOneMoreIsNot() public {
        DepositPlan memory p =
            DepositPlan({kind: DepositKind.Market, target: address(market), minIn: 0, keeperFeeCap: 100e6});
        _deliver(p, 200e6);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(LaminarIntentsDepositor.FeeAboveCap.selector, 10e6 + 1, 10e6));
        depositors.deployAndPush(user, p, 10e6 + 1);
        vm.prank(keeper);
        depositors.deployAndPush(user, p, 10e6);
        assertEq(usdc.balanceOf(keeper), 10e6);
    }

    function test_ADepositExactlyAtTheMinimumGoesIn() public {
        DepositPlan memory p = _plan(DepositKind.Market, address(market));
        _deliver(p, 102e6);
        vm.prank(keeper);
        (, uint256 shares) = depositors.deployAndPush(user, p, 2e6);
        assertApproxEqAbs(market.convertToAssets(shares), 100e6, 1);
    }

    function test_AnEmptyPushIsRefusedEvenWithNoMinimum() public {
        DepositPlan memory p =
            DepositPlan({kind: DepositKind.Market, target: address(market), minIn: 0, keeperFeeCap: 0});
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(LaminarIntentsDepositor.BelowMinimumIn.selector, 0, 1));
        depositors.deployAndPush(user, p, 0);
    }
}
