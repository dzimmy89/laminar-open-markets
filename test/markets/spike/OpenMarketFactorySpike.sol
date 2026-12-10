// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {GenericFactory} from "evk/GenericFactory/GenericFactory.sol";
import {IEVault} from "evk/EVault/IEVault.sol";

/// @notice Admin sink for the EVK `ProtocolConfig`, which refuses `setAdmin(address(0))`. It has no functions, so
///         once it is the admin nothing can ever call an `onlyAdmin` setter again.
contract NullAdmin {}

/// @title OpenMarketFactorySpike
/// @notice PHASE 0 SPIKE, NOT PRODUCTION CODE. The smallest factory that proves the Open Markets claim on the
///         vendored, unmodified EVK: anyone can create an isolated market, and the market is frozen (governor =
///         address(0), non-upgradeable proxy) in the same transaction. No validity checks, no oracle combiner.
contract OpenMarketFactorySpike {
    struct Collateral {
        address asset;
        uint16 borrowLTV;
        uint16 liquidationLTV;
    }

    struct Params {
        address borrowAsset;
        address oracle;
        address unitOfAccount;
        address irm;
        uint16 interestFee;
        address feeReceiver;
        uint16 maxLiquidationDiscount;
        uint16 supplyCap; // EVK AmountCap encoding, 0 = none
        uint16 borrowCap;
        Collateral[] collaterals;
    }

    GenericFactory public immutable evkFactory;
    mapping(address asset => address escrow) public escrowVaultOf;
    mapping(address vault => bool) public isMarket;

    event MarketCreated(address indexed borrowVault, address indexed borrowAsset, address oracle, address creator);
    event EscrowCreated(address indexed asset, address escrow);

    constructor(GenericFactory evkFactory_) {
        evkFactory = evkFactory_;
    }

    function createMarket(Params calldata p) external returns (address vault) {
        vault = evkFactory.createProxy(address(0), false, abi.encodePacked(p.borrowAsset, p.oracle, p.unitOfAccount));
        IEVault v = IEVault(vault);
        for (uint256 i; i < p.collaterals.length; ++i) {
            Collateral calldata c = p.collaterals[i];
            v.setLTV(escrowOf(c.asset), c.borrowLTV, c.liquidationLTV, 0);
        }
        v.setInterestRateModel(p.irm);
        v.setMaxLiquidationDiscount(p.maxLiquidationDiscount);
        v.setLiquidationCoolOffTime(1);
        v.setCaps(p.supplyCap, p.borrowCap);
        v.setInterestFee(p.interestFee);
        v.setFeeReceiver(p.feeReceiver);
        // A new EVK vault starts with every operation hooked to a zero hook target, i.e. disabled. It must be
        // opened before the governor is renounced or the vault is bricked for good.
        v.setHookConfig(address(0), 0);
        v.setGovernorAdmin(address(0));
        isMarket[vault] = true;
        emit MarketCreated(vault, p.borrowAsset, p.oracle, msg.sender);
    }

    /// @notice The canonical escrow vault of `asset`: created by whoever needs it first, frozen at once.
    function escrowOf(address asset) public returns (address escrow) {
        escrow = escrowVaultOf[asset];
        if (escrow != address(0)) return escrow;
        escrow = evkFactory.createProxy(address(0), false, abi.encodePacked(asset, address(0), address(0)));
        IEVault(escrow).setHookConfig(address(0), 0);
        IEVault(escrow).setGovernorAdmin(address(0));
        escrowVaultOf[asset] = escrow;
        emit EscrowCreated(asset, escrow);
    }
}
