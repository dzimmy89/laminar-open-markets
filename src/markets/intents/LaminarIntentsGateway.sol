// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IntentsPlan, ILaminarIntentsGateway} from "./ILaminarIntentsGateway.sol";
import {LaminarIntentsPosition} from "./LaminarIntentsPosition.sol";

/// @title LaminarIntentsGateway
/// @notice Deploys one `LaminarIntentsPosition` clone per `(owner, plan)` at a CREATE2 address the app predicts
///         before the position exists. The app passes that address to NEAR Intents 1Click as the quote's recipient,
///         so the delivered collateral lands where only this owner and plan can use it, and the quote's refund
///         address stays the user's own wallet (1Click terms 4.1(h)). No admin, no allowlist, no pause. The
///         gateway never calls the 1Click API; only an app does, through `compliance/`'s `GuardedOneClick`.
contract LaminarIntentsGateway is ILaminarIntentsGateway {
    address public immutable evc;
    address public immutable marketFactory;
    address public immutable implementation;
    uint256 public immutable minOpenValueUsd;

    mapping(address position => bool) public isPosition;

    constructor(address evc_, address marketFactory_, uint256 minOpenValueUsd_) {
        evc = evc_;
        marketFactory = marketFactory_;
        minOpenValueUsd = minOpenValueUsd_;
        implementation = address(new LaminarIntentsPosition(evc_, marketFactory_, address(this)));
    }

    function salt(address owner, IntentsPlan calldata plan) public pure returns (bytes32) {
        return keccak256(abi.encode(owner, plan));
    }

    /// @notice The address a position for `(owner, plan)` has or will have.
    function predict(address owner, IntentsPlan calldata plan) external view returns (address) {
        return Clones.predictDeterministicAddress(implementation, salt(owner, plan));
    }

    /// @notice Deploys the position for `(owner, plan)`, or returns it if it exists. Permissionless: the address
    ///         fixes the owner and plan, so whoever pays the gas changes nothing.
    function deploy(address owner, IntentsPlan calldata plan) public returns (address position) {
        if (owner == address(0)) revert ZeroOwner();
        bytes32 s = salt(owner, plan);
        position = Clones.predictDeterministicAddress(implementation, s);
        if (isPosition[position]) return position;
        Clones.cloneDeterministic(implementation, s);
        isPosition[position] = true;
        LaminarIntentsPosition(position).initialize(owner, plan);
        emit PositionDeployed(owner, position, plan);
    }

    /// @notice Deploys if needed and opens in one call: the keeper's entry point once 1Click reports the delivery.
    function deployAndOpen(address owner, IntentsPlan calldata plan, uint256 keeperFee)
        external
        returns (address position, uint256 borrowed)
    {
        position = deploy(owner, plan);
        borrowed = LaminarIntentsPosition(position).openFor(msg.sender, keeperFee);
    }
}
