// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {ProtocolConfig} from "evk/ProtocolConfig/ProtocolConfig.sol";

import {OpenMarketsDeployBase} from "./OpenMarketsDeployBase.sol";
import {OpenMarketsVerify} from "./OpenMarketsVerify.sol";
import {LaminarFeeRouter} from "../../src/markets/LaminarFeeRouter.sol";
import {LaminarFeeCollector} from "../../src/markets/LaminarFeeCollector.sol";
import {LaminarMarketFactory} from "../../src/markets/LaminarMarketFactory.sol";

/// @title DeployFeeRouter
/// @notice Adds the app's fee router to a chain that already runs Open Markets. Its fees go to the deployment's
///         fee collector (read from the chain) and its owner is the collector's owner, the Laminar fee Safe.
/// @dev Usage: `MARKET_FACTORY=<LaminarMarketFactory> [FEE_OWNER=<Safe>] forge script
///      script/markets/DeployFeeRouter.s.sol --rpc-url <chain> --broadcast`. `FEE_OWNER`, when given, must equal the
///      collector's owner. The deployer keeps nothing. Give the logged address to the app's deployment manifest.
contract DeployFeeRouter is Script, OpenMarketsDeployBase, OpenMarketsVerify {
    function run() external returns (LaminarFeeRouter router) {
        address marketFactory = vm.envAddress("MARKET_FACTORY");
        address evc = _evcOf(marketFactory);
        (bool ok, bytes memory out) = _implOf(marketFactory)
            .staticcall(abi.encodePacked(bytes4(keccak256("protocolConfigAddress()")), new bytes(64)));
        if (!ok || out.length != 32) revert VerifyFailed("EVault implementation does not answer", marketFactory);
        address collector = ProtocolConfig(abi.decode(out, (address))).feeReceiver();
        address feeOwner = LaminarFeeCollector(collector).owner();
        address named = vm.envOr("FEE_OWNER", feeOwner);
        if (named != feeOwner) revert VerifyFailed("FEE_OWNER is not the fee collector's owner", named);

        vm.startBroadcast();
        router = _deployFeeRouter(feeOwner, evc, marketFactory, collector);
        vm.stopBroadcast();

        console2.log("LaminarFeeRouter", address(router));
        console2.log("owner (fee Safe)", feeOwner);
        console2.log("fee collector", collector);
    }

    function _implOf(address marketFactory) private view returns (address) {
        return LaminarMarketFactory(marketFactory).evkFactory().implementation();
    }
}
