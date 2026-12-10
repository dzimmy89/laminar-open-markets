// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {IEVC} from "ethereum-vault-connector/interfaces/IEthereumVaultConnector.sol";
import {IEVault} from "evk/EVault/IEVault.sol";
import {IPriceOracle} from "evk/interfaces/IPriceOracle.sol";
import {ILaminarMarketFactory} from "../ILaminarMarketFactory.sol";
import {IntentsPlan, ILaminarIntentsGateway} from "./ILaminarIntentsGateway.sol";

/// @title LaminarIntentsPosition
/// @notice One user's loan in an Open Markets market, fed by NEAR Intents. 1Click delivers the collateral token to
///         this address; anyone may call `open()`, which posts every idle unit of it to the market's escrow vault,
///         borrows the plan's target LTV against it and sends the loan to the plan's receiver (the owner, or a 1Click
///         deposit address that carries it to another chain), paying the caller a capped fee out of the loan.
/// @dev    The position is its own EVC account: it calls the EVK vaults directly, so they authenticate it as the
///         account owner. Nothing here has an admin, an allowlist or a pause. The owner alone can borrow more,
///         unwind and withdraw; anyone can repay. `open()` either completes or reverts, so a delivery that cannot be
///         opened stays here under the owner's control (`withdrawIdle`).
contract LaminarIntentsPosition is ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    uint256 internal constant BPS = 1e4;
    /// @dev Scale of `IntentsPlan.maxLoanPerCollateralX36`. 1e36 keeps the bound fine-grained for a cheap 18-decimal
    ///      collateral against a low-decimal loan asset, where a 1e18 scale would leave only a few steps.
    uint256 internal constant LOAN_BOUND_SCALE = 1e36;
    /// ISO 4217 code of the US dollar, as EVK units of account encode it.
    address internal constant USD = address(840);
    /// The most a keeper may take from one open, as a share of the loan: the plan's absolute cap alone could take
    /// nearly all of a small loan.
    uint256 public constant MAX_KEEPER_FEE_BPS = 0.1e4;

    IEVC public immutable evc;
    ILaminarMarketFactory public immutable marketFactory;
    address public immutable gateway;

    address public owner;
    /// Set by the first open. After it only the owner may open again, so nobody can turn a later transfer of the
    /// collateral (a top-up, or a delivery the owner means to withdraw) into a loan the owner did not ask for.
    bool public opened;
    IntentsPlan internal _plan;

    event Opened(
        address indexed owner,
        address indexed market,
        uint256 collateralIn,
        uint256 borrowed,
        address receiver,
        address keeper,
        uint256 keeperFee
    );
    event BorrowedMore(uint256 amount, address to);
    event Repaid(address indexed payer, uint256 amount);
    event Unwound(uint256 repaid, uint256 collateralOut, address collateralTo);
    event CollateralAdded(uint256 collateralIn);
    event CollateralWithdrawn(uint256 assets, address to);
    event IdleWithdrawn(address indexed token, uint256 amount, address to);

    error AlreadyInitialized();
    error NotGateway();
    error NotOwner();
    error NotMarket(address market);
    error NoEscrow(address collateral);
    error NotCollateral(address escrow);
    error LtvAboveLimit(uint16 targetLtvBps, uint16 borrowLtvBps);
    error BelowMinimumIn(uint256 collateralIn, uint256 minimum);
    error BelowMinimumValue(uint256 valueUsd, uint256 minimum);
    error FeeAboveCap(uint256 fee, uint256 cap);
    error NothingToOpen();
    error DebtOutstanding(uint256 debt);
    error AlreadyOpened();
    error PublicOpenOver(uint64 publicOpenUntil);

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(address evc_, address marketFactory_, address gateway_) {
        evc = IEVC(evc_);
        marketFactory = ILaminarMarketFactory(marketFactory_);
        gateway = gateway_;
        // The implementation itself can never be initialised.
        owner = address(0xdead);
    }

    /// @notice Called once by the gateway in the clone's deployment transaction.
    function initialize(address owner_, IntentsPlan calldata plan_) external {
        if (msg.sender != gateway) revert NotGateway();
        if (owner != address(0)) revert AlreadyInitialized();
        owner = owner_;
        _plan = plan_;
    }

    function plan() external view returns (IntentsPlan memory) {
        return _plan;
    }

    /// @notice The market's canonical escrow vault of the plan's collateral (zero until someone creates it).
    function escrow() public view returns (address) {
        return marketFactory.escrowVaultOf(_plan.collateral);
    }

    /// @notice Where `open()` sends the loan.
    function receiver() public view returns (address) {
        address r = _plan.receiver;
        return r == address(0) ? owner : r;
    }

    // ---------------------------------------------------------------- open

    /// @notice Posts every idle unit of the collateral, borrows the plan's target LTV against it and sends the loan
    ///         to the receiver, less `keeperFee` for the caller. Anyone may make the first open; after it only the
    ///         owner may open again (a second delivery to the same address).
    function open(uint256 keeperFee) external nonReentrant returns (uint256 borrowed) {
        return _open(msg.sender, keeperFee);
    }

    /// @notice `open` on behalf of the keeper that called the gateway's `deployAndOpen`.
    function openFor(address keeper, uint256 keeperFee) external nonReentrant returns (uint256 borrowed) {
        if (msg.sender != gateway) revert NotGateway();
        return _open(keeper, keeperFee);
    }

    function _open(address keeper, uint256 keeperFee) internal returns (uint256 borrowAmount) {
        if (opened && keeper != owner) revert AlreadyOpened();
        opened = true;
        IntentsPlan memory p = _plan;
        if (keeper != owner && p.publicOpenUntil != 0 && block.timestamp > p.publicOpenUntil) {
            revert PublicOpenOver(p.publicOpenUntil);
        }
        if (keeperFee > p.keeperFeeCap) revert FeeAboveCap(keeperFee, p.keeperFeeCap);
        IEVault market = IEVault(p.market);
        address escrowVault = _checkPlan(p, market);

        uint256 collateralIn;
        (collateralIn, borrowAmount) = _post(p, market, escrowVault);
        if (borrowAmount <= keeperFee) revert NothingToOpen();
        uint256 shareCap = borrowAmount * MAX_KEEPER_FEE_BPS / BPS;
        if (keeperFee > shareCap) revert FeeAboveCap(keeperFee, shareCap);

        market.borrow(borrowAmount, address(this));
        IERC20 asset = IERC20(market.asset());
        if (keeperFee != 0) asset.safeTransfer(keeper, keeperFee);
        address to = receiver();
        asset.safeTransfer(to, borrowAmount - keeperFee);

        emit Opened(owner, p.market, collateralIn, borrowAmount, to, keeper, keeperFee);
    }

    /// @dev The plan must name an Open Markets market, a collateral it accepts, and a target under its borrow LTV.
    function _checkPlan(IntentsPlan memory p, IEVault market) internal view returns (address escrowVault) {
        if (!marketFactory.isMarket(p.market)) revert NotMarket(p.market);
        escrowVault = marketFactory.escrowVaultOf(p.collateral);
        if (escrowVault == address(0)) revert NoEscrow(p.collateral);
        uint16 borrowLtv = market.LTVBorrow(escrowVault);
        if (borrowLtv == 0) revert NotCollateral(escrowVault);
        if (p.targetLtvBps == 0 || p.targetLtvBps >= borrowLtv) revert LtvAboveLimit(p.targetLtvBps, borrowLtv);
    }

    /// @dev Posts every idle unit of the collateral and returns the plan-LTV loan for it, in the borrowed asset.
    function _post(IntentsPlan memory p, IEVault market, address escrowVault)
        internal
        returns (uint256 collateralIn, uint256 borrowAmount)
    {
        IERC20 coin = IERC20(p.collateral);
        collateralIn = coin.balanceOf(address(this));
        if (collateralIn == 0) revert NothingToOpen();
        if (collateralIn < p.minCollateralIn) revert BelowMinimumIn(collateralIn, p.minCollateralIn);

        coin.forceApprove(escrowVault, collateralIn);
        uint256 shares = IEVault(escrowVault).deposit(collateralIn, address(this));
        evc.enableCollateral(address(this), escrowVault);
        evc.enableController(address(this), address(market));

        (uint256 valueInUnit, address unit) = _valueInUnit(market, escrowVault, shares);
        if (unit == USD) {
            uint256 minimum = ILaminarIntentsGateway(gateway).minOpenValueUsd();
            if (valueInUnit < minimum) revert BelowMinimumValue(valueInUnit, minimum);
        }
        borrowAmount = _toAsset(market, unit, valueInUnit) * p.targetLtvBps / BPS;
        // The owner's bound on the loan per unit of collateral. The oracle price in this transaction sizes the loan,
        // and anyone may send the first open, so without the bound a caller who can move that price for one
        // transaction makes the position borrow more than it can carry at the real price (OM-R1 G-3). The loan is
        // cut, not refused: the position then opens at the LTV the owner expected or below it. The escrow's
        // deposit above has already refused an amount over EVK's 2^112, so the 512-bit product divided by 1e36
        // fits; an amount that somehow did not is left unbounded rather than reverting.
        uint256 perUnit = p.maxLoanPerCollateralX36;
        if (perUnit != 0 && collateralIn <= type(uint112).max) {
            uint256 bound = Math.mulDiv(collateralIn, perUnit, LOAN_BOUND_SCALE);
            if (borrowAmount > bound) borrowAmount = bound;
        }
    }

    // ---------------------------------------------------------------- owner actions

    /// @notice Pulls `pull` of the collateral from the owner and posts it, with any idle collateral already here, to
    ///         the escrow without borrowing: a top-up that lowers the LTV, including on a position above its borrow
    ///         LTV that `open` would refuse. Pulling in the same call leaves no idle balance for anyone to `open`.
    function addCollateral(uint256 pull) external onlyOwner nonReentrant returns (uint256 collateralIn) {
        IERC20 coin = IERC20(_plan.collateral);
        if (pull != 0) coin.safeTransferFrom(msg.sender, address(this), pull);
        address escrowVault = escrow();
        if (escrowVault == address(0)) revert NoEscrow(_plan.collateral);
        collateralIn = coin.balanceOf(address(this));
        if (collateralIn == 0) revert NothingToOpen();
        coin.forceApprove(escrowVault, collateralIn);
        IEVault(escrowVault).deposit(collateralIn, address(this));
        evc.enableCollateral(address(this), escrowVault);
        emit CollateralAdded(collateralIn);
    }

    /// @notice Borrows `amount` more against the posted collateral and sends it to `to`. The market's own account
    ///         check (borrow LTV on its bid/ask prices) bounds it.
    function borrowMore(uint256 amount, address to) external onlyOwner nonReentrant {
        IEVault market = IEVault(_plan.market);
        if (!evc.isControllerEnabled(address(this), address(market))) {
            evc.enableController(address(this), address(market));
        }
        market.borrow(amount, to);
        emit BorrowedMore(amount, to);
    }

    /// @notice Repays up to `amount` of the loan with the caller's tokens (`type(uint256).max` for all of it).
    ///         Permissionless, so anyone can top up a position before it is liquidated.
    function repay(uint256 amount) external nonReentrant returns (uint256 repaid) {
        IEVault market = IEVault(_plan.market);
        uint256 debt = market.debtOf(address(this));
        repaid = amount > debt ? debt : amount;
        if (repaid == 0) return 0;
        IERC20 asset = IERC20(market.asset());
        asset.safeTransferFrom(msg.sender, address(this), repaid);
        _repay(market, asset, repaid, debt);
        emit Repaid(msg.sender, repaid);
    }

    /// @notice Repays the loan from the borrowed asset held here plus `pull` taken from the owner, then, once the
    ///         loan is zero, releases every escrow share as collateral to `collateralTo` (which may be a 1Click
    ///         deposit address back to the collateral's home chain). Any borrowed asset left goes to the owner.
    ///         Reverts while any debt remains, so a partial unwind never strands collateral.
    function unwind(uint256 pull, address collateralTo)
        external
        onlyOwner
        nonReentrant
        returns (uint256 repaid, uint256 collateralOut)
    {
        IEVault market = IEVault(_plan.market);
        IERC20 asset = IERC20(market.asset());
        if (pull != 0) asset.safeTransferFrom(msg.sender, address(this), pull);

        uint256 debt = market.debtOf(address(this));
        uint256 cash = asset.balanceOf(address(this));
        repaid = cash > debt ? debt : cash;
        if (repaid != 0) _repay(market, asset, repaid, debt);
        uint256 left = market.debtOf(address(this));
        if (left != 0) revert DebtOutstanding(left);

        if (evc.isControllerEnabled(address(this), address(market))) market.disableController();
        address escrowVault = escrow();
        if (escrowVault != address(0)) {
            uint256 shares = IERC20(escrowVault).balanceOf(address(this));
            if (shares != 0) collateralOut = IEVault(escrowVault).redeem(shares, collateralTo, address(this));
        }

        uint256 rest = asset.balanceOf(address(this));
        if (rest != 0) asset.safeTransfer(owner, rest);
        emit Unwound(repaid, collateralOut, collateralTo);
    }

    /// @notice Withdraws posted collateral; the market's account check refuses any amount that breaks its LTV.
    function withdrawCollateral(uint256 assets, address to) external onlyOwner nonReentrant {
        IEVault(escrow()).withdraw(assets, to, address(this));
        emit CollateralWithdrawn(assets, to);
    }

    /// @notice Sends any token held here to `to`: a delivery that could not be opened, a refund, or a token sent by
    ///         mistake. Escrow shares sent this way are still subject to the market's account check.
    function withdrawIdle(address token, uint256 amount, address to) external onlyOwner nonReentrant {
        IERC20(token).safeTransfer(to, amount);
        emit IdleWithdrawn(token, amount, to);
    }

    // ---------------------------------------------------------------- internals

    /// @dev Mid-price value of escrow shares in the market's unit of account, through the market's own oracle (the
    ///      Open Markets oracle router resolves escrow shares to their underlying itself).
    function _valueInUnit(IEVault market, address escrowVault, uint256 shares)
        internal
        view
        returns (uint256 value, address unit)
    {
        unit = market.unitOfAccount();
        value = IPriceOracle(market.oracle()).getQuote(shares, escrowVault, unit);
    }

    /// @dev Converts a unit-of-account value into the borrowed asset at the price of one whole asset token. The
    ///      market's oracle router prices assets into the unit, never the reverse, so the inverse is computed here.
    function _toAsset(IEVault market, address unit, uint256 value) internal view returns (uint256) {
        address asset = market.asset();
        if (unit == asset) return value;
        uint256 one = 10 ** IERC20Metadata(asset).decimals();
        return value * one / IPriceOracle(market.oracle()).getQuote(one, asset, unit);
    }

    function _repay(IEVault market, IERC20 asset, uint256 amount, uint256 debt) internal {
        asset.forceApprove(address(market), amount);
        // Repaying the whole debt with max clears the sub-wei interest remainder.
        market.repay(amount == debt ? type(uint256).max : amount, address(this));
        asset.forceApprove(address(market), 0);
    }
}
