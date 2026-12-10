// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

/// @notice Which kind of Laminar vault a depositor feeds. Each is an ERC-4626 vault, checked differently.
/// @dev Market: an Open Markets borrow vault (`LaminarMarketFactory.isMarket`), so the delivery is lent out.
///      Escrow: an Open Markets escrow vault (`LaminarMarketFactory.assetOfEscrow`), so the delivery is held as
///      collateral the owner can borrow against, with no loan taken.
///      Fund: a Laminar fund registered in `ILaminarRegistry` (looked up by its Vault B). The fund's own allowlist
///      still applies to the owner as receiver.
enum DepositKind {
    Market,
    Escrow,
    Fund
}

/// @notice What one depositor does, fixed forever in its CREATE2 address.
/// @param kind How `target` is checked.
/// @param target The ERC-4626 vault the delivery goes into, with the owner as receiver.
/// @param minIn The least of the vault's asset one `push()` accepts (the 1Click quote's minimum amount out).
/// @param keeperFeeCap The most `push()` may pay its caller, in the vault's asset, out of the delivery.
struct DepositPlan {
    DepositKind kind;
    address target;
    uint256 minIn;
    uint256 keeperFeeCap;
}

/// @title ILaminarIntentsDepositorFactory
/// @notice Turns a NEAR Intents 1Click delivery into a deposit into a Laminar market, escrow vault or fund in one
///         permissionless call (cross-chain portfolio spec, "Moving across chains"). No admin, no allowlist, no pause.
interface ILaminarIntentsDepositorFactory {
    event DepositorDeployed(address indexed owner, address indexed depositor, DepositPlan plan);

    error ZeroOwner();

    function marketFactory() external view returns (address);
    /// @notice The Laminar registry funds are looked up in; zero on a chain without funds (fund plans then fail).
    function registry() external view returns (address);
    function implementation() external view returns (address);
    function isDepositor(address depositor) external view returns (bool);

    function salt(address owner, DepositPlan calldata plan) external pure returns (bytes32);
    function predict(address owner, DepositPlan calldata plan) external view returns (address);
    function deploy(address owner, DepositPlan calldata plan) external returns (address depositor);
    function deployAndPush(address owner, DepositPlan calldata plan, uint256 keeperFee)
        external
        returns (address depositor, uint256 shares);
}
