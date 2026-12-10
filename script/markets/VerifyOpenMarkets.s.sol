// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";

import {OpenMarketsVerify} from "./OpenMarketsVerify.sol";

interface ISafeLike {
    function getThreshold() external view returns (uint256);
    function getOwners() external view returns (address[] memory);
}

interface IWired {
    function evc() external view returns (address);
    function marketFactory() external view returns (address);
}

/// @title VerifyOpenMarkets
/// @notice The after-deploy check. Reads the chain, sends nothing, and reverts unless every admin key of an Open
///         Markets deployment is gone and its settings are the frozen ones.
/// @dev Usage: `MARKET_FACTORY=<address> FEE_OWNER=<Laminar Safe> [EVC=<address>] [GATEWAY=<address>]
///      [DEPOSITOR_FACTORY=<address>] [FEE_ROUTER=<address>] [DEPLOYER=<address>] forge script script/markets/VerifyOpenMarkets.s.sol
///      --rpc-url <chain>`. On mainnet `FEE_OWNER` must be a Safe with a threshold of at least 2
///      (`MIN_SAFE_THRESHOLD`, default 2 on chain 1 and 0 elsewhere).
contract VerifyOpenMarkets is Script, OpenMarketsVerify {
    function run() external view returns (OpenMarketsReport memory r) {
        address marketFactory = vm.envAddress("MARKET_FACTORY");
        address feeOwner = vm.envAddress("FEE_OWNER");
        address evc = _evcFor(block.chainid, vm.envOr("EVC", address(0)));
        r = _verifyOpenMarkets(marketFactory, evc, feeOwner);

        uint256 minThreshold = vm.envOr("MIN_SAFE_THRESHOLD", uint256(block.chainid == 1 ? 2 : 0));
        if (minThreshold > 0) {
            if (feeOwner.code.length == 0) revert VerifyFailed("FEE_OWNER is not a contract", feeOwner);
            uint256 threshold = ISafeLike(feeOwner).getThreshold();
            uint256 owners = ISafeLike(feeOwner).getOwners().length;
            if (threshold < minThreshold || owners < threshold) {
                revert VerifyFailed("FEE_OWNER Safe threshold", feeOwner);
            }
            console2.log("FEE_OWNER Safe threshold", threshold);
            console2.log("FEE_OWNER Safe owners", owners);
        }

        // The deployer must hold nothing. Its powers were over these three places only.
        address deployer = vm.envOr("DEPLOYER", address(0));
        if (deployer != address(0) && (deployer == r.feeOwner || deployer == r.nullAdmin)) {
            revert VerifyFailed("the deployer still holds a key", deployer);
        }

        address gateway = vm.envOr("GATEWAY", address(0));
        if (gateway != address(0)) _wired(gateway, r.evc, marketFactory, true);
        address depositorFactory = vm.envOr("DEPOSITOR_FACTORY", address(0));
        if (depositorFactory != address(0)) _wired(depositorFactory, r.evc, marketFactory, false);
        address feeRouter = vm.envOr("FEE_ROUTER", address(0));
        if (feeRouter != address(0)) {
            _verifyFeeRouter(r, feeRouter, marketFactory);
            console2.log("LaminarFeeRouter (owner is FEE_OWNER)", feeRouter);
        }

        console2.log("chain", block.chainid);
        console2.log("EVC", r.evc);
        console2.log("GenericFactory (upgrade admin is zero)", r.evkFactory);
        console2.log("EVault implementation", r.evaultImpl);
        console2.log("ProtocolConfig", r.protocolConfig);
        console2.log("LaminarNullAdmin (ProtocolConfig admin)", r.nullAdmin);
        console2.log("LaminarFeeCollector", r.feeCollector);
        console2.log("fee collector owner", r.feeOwner);
        console2.log("markets checked", r.markets);
        console2.log("escrow vaults checked", r.escrows);
        console2.log("OK: no admin key is left except the fee collector's owner");
    }

    function _wired(address target, address evc, address marketFactory, bool hasEvc) private view {
        if (target.code.length == 0) revert VerifyFailed("no code", target);
        if (IWired(target).marketFactory() != marketFactory) {
            revert VerifyFailed("wired to another market factory", target);
        }
        if (hasEvc && IWired(target).evc() != evc) revert VerifyFailed("wired to another EVC", target);
    }
}
