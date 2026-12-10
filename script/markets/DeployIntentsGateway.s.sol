// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";

import {OpenMarketsDeployBase} from "./OpenMarketsDeployBase.sol";
import {OpenMarketsVerify} from "./OpenMarketsVerify.sol";
import {LaminarIntentsGateway} from "../../src/markets/intents/LaminarIntentsGateway.sol";

/// @title DeployIntentsGateway
/// @notice Adds the NEAR Intents gateway to a chain that already runs Open Markets.
/// @dev Usage: `MARKET_FACTORY=<LaminarMarketFactory> [EVC=<address>] [MIN_OPEN_VALUE_USD=<18-dp USD>]
///      forge script script/markets/DeployIntentsGateway.s.sol --rpc-url <chain> --broadcast`. The gateway has no
///      admin, so the deployer keeps nothing. Give the logged address to the app's deployment manifest.
contract DeployIntentsGateway is Script, OpenMarketsDeployBase, OpenMarketsVerify {
    function run() external returns (LaminarIntentsGateway gateway) {
        address marketFactory = vm.envAddress("MARKET_FACTORY");
        // The EVC is the one the factory's markets run on, read from the chain. `EVC`, when given, must agree: there
        // is no default address any more (OM-R1 F-8).
        address evc = _evcOf(marketFactory);
        address named = vm.envOr("EVC", evc);
        if (named != evc) revert VerifyFailed("EVC is not the market factory's", named);
        uint256 minOpenValueUsd = vm.envOr("MIN_OPEN_VALUE_USD", MIN_OPEN_VALUE_USD);
        vm.startBroadcast();
        gateway = _deployIntentsGateway(evc, marketFactory, minOpenValueUsd);
        vm.stopBroadcast();

        console2.log("LaminarIntentsGateway", address(gateway));
        console2.log("LaminarIntentsPosition implementation", gateway.implementation());
        console2.log("minOpenValueUsd", gateway.minOpenValueUsd());
    }
}
