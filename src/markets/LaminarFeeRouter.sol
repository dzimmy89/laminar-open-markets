// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {IEVC} from "ethereum-vault-connector/interfaces/IEthereumVaultConnector.sol";
import {IEVault} from "evk/EVault/IEVault.sol";
import {ILaminarMarketFactory} from "./ILaminarMarketFactory.sol";

/// @title LaminarFeeRouter
/// @notice The Laminar app's way into Open Markets. It charges a fee in basis points on each action and sends it to
///         the `LaminarFeeCollector`. The markets themselves are frozen EVK vaults and charge nothing per action, so
///         anyone who calls them directly pays no router fee; this contract only prices the app's path
///         (spec docs/spec/open-markets-tx-fees.md).
///
///         Money in (supply, collateral in, repay): the router pulls the amount from the caller, keeps the fee, and
///         deposits or repays the rest for the receiver. Called through the EVC inside the user's batch, it pulls from
///         the acting account's owner and pays only into that owner's own accounts.
///         Money out (withdraw, collateral out, borrow): inside the user's own EVC batch the vault pays out to the
///         router, then `payOut` (called through the EVC on behalf of the same account) keeps the fee and sends the
///         rest to that account's owner. The router needs no operator rights on any account.
///
/// @dev    The owner (the Laminar fee Safe) sets the rates and nothing else: no pause, no upgrade, no way to move a
///         user's tokens or positions. Every rate is capped at `MAX_FEE_BPS` forever. A raise takes effect
///         `RAISE_DELAY` after it is proposed; a cut takes effect at once. Callers pass `maxFeeBps`, so a rate that
///         rose after they signed is never charged. The router holds no balance between transactions.
contract LaminarFeeRouter is Ownable2Step, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    /// @notice What the user did. Supply and collateral in, and withdraw and collateral out, are told apart by the
    ///         vault kind (market or escrow) where the router sees the vault.
    enum Action {
        Supply,
        Withdraw,
        CollateralIn,
        CollateralOut,
        Borrow,
        Repay
    }

    uint256 internal constant BPS = 1e4;
    uint256 internal constant ACTIONS = 6;
    /// @notice The highest rate any action can ever carry: 0.50%.
    uint16 public constant MAX_FEE_BPS = 50;
    /// @notice How long a proposed raise waits before it applies.
    uint256 public constant RAISE_DELAY = 48 hours;

    IEVC public immutable evc;
    ILaminarMarketFactory public immutable marketFactory;
    /// @notice Where every fee goes. Fixed: the collector's owner can be rotated there instead.
    address public immutable feeCollector;

    struct Rate {
        uint16 current;
        uint16 pending;
        uint64 pendingFrom;
    }

    Rate[ACTIONS] internal _rates;

    event FeeCharged(Action indexed action, address indexed token, address indexed account, uint256 gross, uint256 fee);
    event FeeSet(Action indexed action, uint16 bps);
    event FeeRaiseProposed(Action indexed action, uint16 bps, uint64 effectiveFrom);

    error FeeAboveMax(uint16 bps);
    error FeeAboveLimit(uint16 bps, uint16 maxFeeBps);
    error NotOpenMarketsVault(address vault);
    error NotMarket(address vault);
    error NotEVC();
    error WrongAction(Action action);
    error NothingToPay();
    error ZeroAddress();
    error NotOwnersAccount(address receiver);
    error NotOwner();
    error BelowMinimum(uint256 net, uint256 minNet);
    error RenounceDisabled();

    /// @param owner_ The Laminar fee Safe.
    /// @param initialBps Starting rate per action, in `Action` order; each at most `MAX_FEE_BPS`.
    constructor(
        address owner_,
        address evc_,
        address marketFactory_,
        address feeCollector_,
        uint16[ACTIONS] memory initialBps
    ) Ownable(owner_) {
        if (evc_ == address(0) || marketFactory_ == address(0) || feeCollector_ == address(0)) {
            revert ZeroAddress();
        }
        evc = IEVC(evc_);
        marketFactory = ILaminarMarketFactory(marketFactory_);
        feeCollector = feeCollector_;
        for (uint256 i; i < ACTIONS; ++i) {
            if (initialBps[i] > MAX_FEE_BPS) revert FeeAboveMax(initialBps[i]);
            _rates[i].current = initialBps[i];
            emit FeeSet(Action(i), initialBps[i]);
        }
    }

    // ---------------------------------------------------------------- rates

    /// @notice The rate charged now for `action`, in bps (a proposed raise counts once its delay has passed).
    function feeBps(Action action) public view returns (uint16) {
        Rate memory r = _rates[uint256(action)];
        if (r.pendingFrom != 0 && block.timestamp >= r.pendingFrom) return r.pending;
        return r.current;
    }

    /// @notice A raise waiting for its delay: its rate and the time it applies (both 0 when none).
    function pendingFee(Action action) external view returns (uint16 bps, uint64 effectiveFrom) {
        Rate memory r = _rates[uint256(action)];
        if (r.pendingFrom == 0 || block.timestamp >= r.pendingFrom) return (0, 0);
        return (r.pending, r.pendingFrom);
    }

    /// @notice The fee on `gross` for `action` at today's rate.
    function quote(Action action, uint256 gross) external view returns (uint256) {
        return gross * feeBps(action) / BPS;
    }

    /// @notice Set the rate for `action`. A cut or no change applies at once and drops any pending raise; a raise
    ///         applies `RAISE_DELAY` from now and replaces any earlier pending raise.
    function setFee(Action action, uint16 bps) external onlyOwner {
        if (bps > MAX_FEE_BPS) revert FeeAboveMax(bps);
        Rate storage r = _rates[uint256(action)];
        uint16 now_ = feeBps(action);
        if (bps <= now_) {
            r.current = bps;
            r.pending = 0;
            r.pendingFrom = 0;
            emit FeeSet(action, bps);
        } else {
            uint64 from = uint64(block.timestamp + RAISE_DELAY);
            r.current = now_;
            r.pending = bps;
            r.pendingFrom = from;
            emit FeeRaiseProposed(action, bps, from);
        }
    }

    /// @notice Disabled, so the rates can always be cut.
    function renounceOwnership() public view override onlyOwner {
        revert RenounceDisabled();
    }

    // ---------------------------------------------------------------- money in

    /// @notice Supply `gross` of the vault's asset from the caller: the fee goes to the collector and the rest is
    ///         deposited for `receiver`. A market vault is charged the supply rate; an escrow (collateral) vault the
    ///         collateral-in rate.
    function supply(address vault, uint256 gross, address receiver, uint16 maxFeeBps)
        external
        nonReentrant
        returns (uint256 shares)
    {
        Action action;
        if (marketFactory.isMarket(vault)) action = Action.Supply;
        else if (marketFactory.assetOfEscrow(vault) != address(0)) action = Action.CollateralIn;
        else revert NotOpenMarketsVault(vault);
        if (receiver == address(0)) revert ZeroAddress();

        IERC20 token = IERC20(IEVault(vault).asset());
        uint256 received = _pull(token, _payer(receiver), gross);
        uint256 net = _charge(action, token, receiver, received, maxFeeBps);
        token.forceApprove(vault, net);
        shares = IEVault(vault).deposit(net, receiver);
    }

    /// @notice Repay `gross` of the market's asset from the caller for `receiver`'s debt: the fee goes to the
    ///         collector and the rest is repaid. `type(uint256).max` repays the whole debt and pulls the debt plus the
    ///         fee on it.
    function repay(address vault, uint256 gross, address receiver, uint16 maxFeeBps)
        external
        nonReentrant
        returns (uint256 repaid)
    {
        if (!marketFactory.isMarket(vault)) revert NotMarket(vault);
        if (receiver == address(0)) revert ZeroAddress();
        IERC20 token = IERC20(IEVault(vault).asset());
        address payer = _payer(receiver);

        if (gross == type(uint256).max) {
            uint16 bps = feeBps(Action.Repay);
            if (bps > maxFeeBps) revert FeeAboveLimit(bps, maxFeeBps);
            uint256 debt = IEVault(vault).debtOf(receiver);
            if (debt == 0) revert NothingToPay();
            uint256 fee = debt * bps / BPS;
            uint256 received = _pull(token, payer, debt + fee);
            if (fee != 0) token.safeTransfer(feeCollector, fee);
            emit FeeCharged(Action.Repay, address(token), receiver, received, fee);
            token.forceApprove(vault, received - fee);
            repaid = IEVault(vault).repay(received - fee, receiver);
        } else {
            uint256 received = _pull(token, payer, gross);
            uint256 net = _charge(Action.Repay, token, receiver, received, maxFeeBps);
            token.forceApprove(vault, net);
            repaid = IEVault(vault).repay(net, receiver);
        }
        // EVK refuses a repay above the debt (E_RepayTooMuch), so the exact approval is always used up.
    }

    // ---------------------------------------------------------------- money out

    /// @notice Second step of a withdraw, collateral withdraw or borrow. Call it through the EVC on behalf of the
    ///         account that just had the vault pay out to this router, in the same batch, as the very next item. It
    ///         charges `action`'s rate on the router's whole balance of `token` and sends the rest to that account's
    ///         owner, and reverts unless at least `minNet` is sent. Only the owner (not an operator) may call it.
    function payOut(IERC20 token, Action action, uint16 maxFeeBps, uint256 minNet)
        external
        nonReentrant
        returns (uint256 net)
    {
        if (msg.sender != address(evc)) revert NotEVC();
        if (evc.isOperatorAuthenticated() || evc.isControlCollateralInProgress()) revert NotOwner();
        if (action != Action.Withdraw && action != Action.CollateralOut && action != Action.Borrow) {
            revert WrongAction(action);
        }
        (address account,) = evc.getCurrentOnBehalfOfAccount(address(0));
        address to = evc.getAccountOwner(account);
        uint256 gross = token.balanceOf(address(this));
        if (gross == 0) revert NothingToPay();
        net = _charge(action, token, account, gross, maxFeeBps);
        // Another call in the same batch could have swept the router's balance first (a token with a transfer hook
        // re-entering through `evc.call`), so the caller states what must arrive (review FR-M1).
        if (net < minNet) revert BelowMinimum(net, minNet);
        token.safeTransfer(to, net);
    }

    // ---------------------------------------------------------------- internals

    /// @dev Who pays a money-in call. Called directly, the caller pays and may name any receiver. Called through the
    ///      EVC (inside the user's batch), the owner of the acting account pays, and only into an account of that
    ///      same owner. The owner must have authenticated themselves (directly or by a permit they signed): an
    ///      operator of one account, or a controller in `controlCollateral`, must never reach the owner's wallet
    ///      approval (review FR-H1).
    function _payer(address receiver) internal view returns (address payer) {
        if (msg.sender != address(evc)) return msg.sender;
        if (evc.isOperatorAuthenticated() || evc.isControlCollateralInProgress()) revert NotOwner();
        (address account,) = evc.getCurrentOnBehalfOfAccount(address(0));
        payer = evc.getAccountOwner(account);
        if (!evc.haveCommonOwner(receiver, payer)) revert NotOwnersAccount(receiver);
    }

    function _pull(IERC20 token, address payer, uint256 amount) internal returns (uint256 received) {
        uint256 before = token.balanceOf(address(this));
        token.safeTransferFrom(payer, address(this), amount);
        received = token.balanceOf(address(this)) - before;
        if (received == 0) revert NothingToPay();
    }

    function _charge(Action action, IERC20 token, address account, uint256 gross, uint16 maxFeeBps)
        internal
        returns (uint256 net)
    {
        uint16 bps = feeBps(action);
        if (bps > maxFeeBps) revert FeeAboveLimit(bps, maxFeeBps);
        uint256 fee = gross * bps / BPS;
        if (fee != 0) token.safeTransfer(feeCollector, fee);
        emit FeeCharged(action, address(token), account, gross, fee);
        net = gross - fee;
    }
}
