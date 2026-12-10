// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {DepositPlan, ILaminarIntentsDepositorFactory} from "./ILaminarIntentsDepositor.sol";
import {LaminarIntentsDepositor} from "./LaminarIntentsDepositor.sol";

/// @title LaminarIntentsDepositorFactory
/// @notice Deploys one `LaminarIntentsDepositor` clone per `(owner, plan)` at a CREATE2 address the app predicts
///         before it exists, the same pattern as `LaminarIntentsGateway`. The app passes that address to NEAR Intents
///         1Click as the quote's recipient; the refund address stays the user's own proven wallet. No admin.
contract LaminarIntentsDepositorFactory is ILaminarIntentsDepositorFactory {
    address public immutable marketFactory;
    address public immutable registry;
    address public immutable implementation;

    mapping(address depositor => bool) public isDepositor;

    constructor(address marketFactory_, address registry_) {
        marketFactory = marketFactory_;
        registry = registry_;
        implementation = address(new LaminarIntentsDepositor(marketFactory_, registry_, address(this)));
    }

    function salt(address owner, DepositPlan calldata plan) public pure returns (bytes32) {
        return keccak256(abi.encode(owner, plan));
    }

    /// @notice The address a depositor for `(owner, plan)` has or will have.
    function predict(address owner, DepositPlan calldata plan) external view returns (address) {
        return Clones.predictDeterministicAddress(implementation, salt(owner, plan));
    }

    /// @notice Deploys the depositor for `(owner, plan)`, or returns it if it exists. Permissionless: the address
    ///         fixes the owner and plan, so whoever pays the gas changes nothing.
    function deploy(address owner, DepositPlan calldata plan) public returns (address depositor) {
        if (owner == address(0)) revert ZeroOwner();
        bytes32 s = salt(owner, plan);
        depositor = Clones.predictDeterministicAddress(implementation, s);
        if (isDepositor[depositor]) return depositor;
        Clones.cloneDeterministic(implementation, s);
        isDepositor[depositor] = true;
        LaminarIntentsDepositor(depositor).initialize(owner, plan);
        emit DepositorDeployed(owner, depositor, plan);
    }

    /// @notice Deploys if needed and pushes in one call: the keeper's entry point once 1Click reports the delivery.
    function deployAndPush(address owner, DepositPlan calldata plan, uint256 keeperFee)
        external
        returns (address depositor, uint256 shares)
    {
        depositor = deploy(owner, plan);
        shares = LaminarIntentsDepositor(depositor).pushFor(msg.sender, keeperFee);
    }
}
