// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {ILaminarRegistry} from "../../interfaces/ILaminarRegistry.sol";
import {ILaminarMarketFactory} from "../ILaminarMarketFactory.sol";
import {DepositKind, DepositPlan} from "./ILaminarIntentsDepositor.sol";

interface IHasVaultB {
    function vaultB() external view returns (address);
}

/// @title LaminarIntentsDepositor
/// @notice One user's inbox for one Laminar vault. NEAR Intents 1Click delivers the vault's asset here; anyone may
///         call `push()`, which deposits the whole balance into the vault with the owner as receiver and pays the
///         caller a capped fee out of it. So a move from another chain takes one signature on the origin chain and no
///         gas on Ethereum.
/// @dev    No admin, no allowlist, no pause. `push()` only ever credits the owner, so it is safe for anyone to call at
///         any time. A delivery that cannot be deposited (fund allowlist, a vault cap, below the plan's minimum) stays
///         here, and the owner alone can `sweep` it, or anything else sent here, to any address.
contract LaminarIntentsDepositor is ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    uint256 internal constant BPS = 1e4;
    /// The most a keeper may take from one push, as a share of it: the plan's absolute cap alone could take nearly
    /// all of a small delivery.
    uint256 public constant MAX_KEEPER_FEE_BPS = 0.05e4;

    ILaminarMarketFactory public immutable marketFactory;
    ILaminarRegistry public immutable registry;
    address public immutable factory;

    address public owner;
    DepositPlan internal _plan;

    event Pushed(
        address indexed owner, address indexed target, uint256 assets, uint256 shares, address keeper, uint256 keeperFee
    );
    event Swept(address indexed token, uint256 amount, address to);

    error AlreadyInitialized();
    error NotFactory();
    error NotOwner();
    error NotLaminarVault(DepositKind kind, address target);
    error BelowMinimumIn(uint256 amount, uint256 minimum);
    error FeeAboveCap(uint256 fee, uint256 cap);

    constructor(address marketFactory_, address registry_, address factory_) {
        marketFactory = ILaminarMarketFactory(marketFactory_);
        registry = ILaminarRegistry(registry_);
        factory = factory_;
        // The implementation itself can never be initialised.
        owner = address(0xdead);
    }

    /// @notice Called once by the factory in the clone's deployment transaction.
    function initialize(address owner_, DepositPlan calldata plan_) external {
        if (msg.sender != factory) revert NotFactory();
        if (owner != address(0)) revert AlreadyInitialized();
        owner = owner_;
        _plan = plan_;
    }

    function plan() external view returns (DepositPlan memory) {
        return _plan;
    }

    /// @notice The token 1Click must deliver here: the target vault's asset.
    function asset() public view returns (address) {
        return IERC4626(_plan.target).asset();
    }

    /// @notice Deposits the whole balance of the vault's asset into the vault for the owner, less `keeperFee` for the
    ///         caller.
    function push(uint256 keeperFee) external nonReentrant returns (uint256 shares) {
        return _push(msg.sender, keeperFee);
    }

    /// @notice `push` on behalf of the keeper that called the factory's `deployAndPush`.
    function pushFor(address keeper, uint256 keeperFee) external nonReentrant returns (uint256 shares) {
        if (msg.sender != factory) revert NotFactory();
        return _push(keeper, keeperFee);
    }

    /// @notice Sends any token held here to `to`: a delivery that could not be deposited, or a token sent by mistake.
    function sweep(address token, uint256 amount, address to) external nonReentrant {
        if (msg.sender != owner) revert NotOwner();
        IERC20(token).safeTransfer(to, amount);
        emit Swept(token, amount, to);
    }

    /// @notice Whether the plan's target is the kind of Laminar vault it claims to be.
    function targetValid() public view returns (bool) {
        DepositPlan memory p = _plan;
        if (p.kind == DepositKind.Market) return marketFactory.isMarket(p.target);
        if (p.kind == DepositKind.Escrow) return marketFactory.assetOfEscrow(p.target) != address(0);
        if (address(registry) == address(0)) return false;
        (bool ok, bytes memory ret) = p.target.staticcall(abi.encodeCall(IHasVaultB.vaultB, ()));
        if (!ok || ret.length != 32) return false;
        return registry.fundOf(abi.decode(ret, (address))).fund == p.target;
    }

    function _push(address keeper, uint256 keeperFee) internal returns (uint256 shares) {
        DepositPlan memory p = _plan;
        if (!targetValid()) revert NotLaminarVault(p.kind, p.target);
        if (keeperFee > p.keeperFeeCap) revert FeeAboveCap(keeperFee, p.keeperFeeCap);

        IERC20 token = IERC20(IERC4626(p.target).asset());
        uint256 amount = token.balanceOf(address(this));
        uint256 shareCap = amount * MAX_KEEPER_FEE_BPS / BPS;
        if (keeperFee > shareCap) revert FeeAboveCap(keeperFee, shareCap);
        uint256 assets = amount - keeperFee;
        uint256 floor = p.minIn > 1 ? p.minIn : 1;
        if (assets < floor) revert BelowMinimumIn(assets, floor);

        token.forceApprove(p.target, assets);
        shares = IERC4626(p.target).deposit(assets, owner);
        token.forceApprove(p.target, 0);
        if (keeperFee != 0) token.safeTransfer(keeper, keeperFee);

        emit Pushed(owner, p.target, assets, shares, keeper, keeperFee);
    }
}
