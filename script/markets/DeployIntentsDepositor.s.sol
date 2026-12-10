// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";

import {ILaminarMarketFactory} from "../../src/markets/ILaminarMarketFactory.sol";
import {LaminarIntentsDepositorFactory} from "../../src/markets/intents/LaminarIntentsDepositorFactory.sol";

/// @title DeployIntentsDepositor
/// @notice Adds the NEAR Intents depositor factory to a chain that already runs Open Markets (and, optionally, funds).
/// @dev Usage: `MARKET_FACTORY=<LaminarMarketFactory> [LAMINAR_REGISTRY=<ILaminarRegistry>]
///      forge script script/markets/DeployIntentsDepositor.s.sol --rpc-url <chain> --broadcast`. Without a registry,
///      fund plans are refused and market and escrow plans work. No admin, so the deployer keeps nothing. Give the
///      logged address to the app's deployment manifest as `intentsDepositorFactory`.
contract DeployIntentsDepositor is Script {
    error MissingCode(address target);
    error Mismatch();
    error NotMarketFactory(address target);

    function run() external returns (LaminarIntentsDepositorFactory depositors) {
        address marketFactory = vm.envAddress("MARKET_FACTORY");
        address registry = vm.envOr("LAMINAR_REGISTRY", address(0));
        if (marketFactory.code.length == 0) revert MissingCode(marketFactory);
        if (registry != address(0) && registry.code.length == 0) revert MissingCode(registry);
        // The depositor factory has no admin, so a wrong address here means a new deployment: the address must answer
        // as a market factory (review round 2, S-1).
        try ILaminarMarketFactory(marketFactory).isMarket(address(0)) returns (bool listed) {
            if (listed) revert NotMarketFactory(marketFactory);
        } catch {
            revert NotMarketFactory(marketFactory);
        }
        vm.startBroadcast();
        depositors = new LaminarIntentsDepositorFactory(marketFactory, registry);
        vm.stopBroadcast();
        if (
            depositors.marketFactory() != marketFactory || depositors.registry() != registry
                || depositors.implementation().code.length == 0
        ) revert Mismatch();

        console2.log("chain id", block.chainid);
        console2.log("LaminarIntentsDepositorFactory", address(depositors));
        console2.log("LaminarIntentsDepositor implementation", depositors.implementation());
    }
}
