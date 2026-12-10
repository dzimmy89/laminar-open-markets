// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";

import {OpenMarketsDeployBase} from "./OpenMarketsDeployBase.sol";
import {OpenMarketsVerify} from "./OpenMarketsVerify.sol";
import {LaminarIntentsGateway} from "../../src/markets/intents/LaminarIntentsGateway.sol";

/// @title DeployOpenMarkets
/// @notice Deploys Laminar Open Markets on one chain, destroys every admin key, and adds the NEAR Intents gateway, all
///         in the same broadcast.
/// @dev Usage: `[EVC=<address>, required off mainnet] FEE_OWNER=<Laminar Safe> forge script script/markets/DeployOpenMarkets.s.sol
///      --rpc-url <chain> --broadcast` (optional `MIN_OPEN_VALUE_USD`, 18-dp USD, default $100). After it, the deployer holds no power over anything deployed; check with the
///      logged addresses (`ProtocolConfig.admin()` is the null admin, `GenericFactory.upgradeAdmin()` is zero).
contract DeployOpenMarkets is Script, OpenMarketsDeployBase, OpenMarketsVerify {
    function run() external returns (OpenMarketsDeployment memory d, LaminarIntentsGateway gateway) {
        // Mainnet's EVC is the default on mainnet only; any other chain must name its own (OM-R1 F-8).
        address evc = _evcFor(block.chainid, vm.envOr("EVC", address(0)));
        address feeOwner = vm.envAddress("FEE_OWNER");
        uint256 minOpenValueUsd = vm.envOr("MIN_OPEN_VALUE_USD", MIN_OPEN_VALUE_USD);
        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();
        d = _deployOpenMarkets(deployer, evc, feeOwner);
        gateway = _deployIntentsGateway(d.evc, address(d.marketFactory), minOpenValueUsd);
        vm.stopBroadcast();
        // The same checks anyone can run afterwards with VerifyOpenMarkets (OM-R1 F-5).
        _verifyOpenMarkets(address(d.marketFactory), evc, feeOwner);

        console2.log("chain", block.chainid);
        console2.log("EVC", d.evc);
        console2.log("GenericFactory", address(d.evkFactory));
        console2.log("ProtocolConfig", address(d.protocolConfig));
        console2.log("EVault implementation", d.evaultImpl);
        console2.log("LaminarNullAdmin", address(d.nullAdmin));
        console2.log("LaminarFeeCollector", address(d.feeCollector));
        console2.log("LaminarMarketFactory", address(d.marketFactory));
        console2.log("EulerKinkIRMFactory", address(d.kinkIrmFactory));
        console2.log("EulerIRMAdaptiveCurveFactory", address(d.adaptiveIrmFactory));
        console2.log("LaminarIntentsGateway", address(gateway));
        console2.log("LaminarIntentsPosition implementation", gateway.implementation());
    }
}
