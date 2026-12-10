// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {GenericFactory} from "evk/GenericFactory/GenericFactory.sol";
import {ProtocolConfig} from "evk/ProtocolConfig/ProtocolConfig.sol";
import {IEVault} from "evk/EVault/IEVault.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

import {OpenMarketsTestBase} from "./OpenMarketsTestBase.sol";
import {OpenMarketsVerify} from "../../script/markets/OpenMarketsVerify.sol";
import {LaminarFeeRouter} from "../../src/markets/LaminarFeeRouter.sol";

/// @notice The after-deploy check (OM-R1 F-5, F-8): it passes on the real deployment and names what is wrong when a
///         key is alive, a setting is off, or the wrong EVC or fee owner is expected. Faults are staged with
///         `vm.mockCall`, because the real contracts refuse to get into these states.
contract OpenMarketsVerifyTest is OpenMarketsTestBase, OpenMarketsVerify {
    function verify(address f, address evc_, address owner_) external view returns (OpenMarketsReport memory) {
        return _verifyOpenMarkets(f, evc_, owner_);
    }

    function verifyRouter(address router) external view {
        OpenMarketsReport memory r = _verifyOpenMarkets(address(factory), address(evc), laminarSafe);
        _verifyFeeRouter(r, router, address(factory));
    }

    function evcFor(uint256 chainId, address fromEnv) external pure returns (address) {
        return _evcFor(chainId, fromEnv);
    }

    function _expect(string memory what, address found) internal {
        vm.expectRevert(abi.encodeWithSelector(VerifyFailed.selector, what, found));
    }

    function test_Verify_PassesOnTheRealDeployment() public view {
        OpenMarketsReport memory r = this.verify(address(factory), address(evc), laminarSafe);
        assertEq(r.evc, address(evc));
        assertEq(r.evkFactory, address(d.evkFactory));
        assertEq(r.evaultImpl, d.evaultImpl);
        assertEq(r.protocolConfig, address(d.protocolConfig));
        assertEq(r.nullAdmin, address(d.nullAdmin));
        assertEq(r.feeCollector, address(d.feeCollector));
        assertEq(r.feeOwner, laminarSafe);
        assertEq(r.markets, 1);
        assertEq(r.escrows, 2);
        assertEq(_evcOf(address(factory)), address(evc));
    }

    function test_Verify_RevertWhen_WrongFactoryEvcOrOwner() public {
        _expect("market factory has no code", stranger);
        this.verify(stranger, address(evc), laminarSafe);
        _expect("EVC is not the expected one", address(evc));
        this.verify(address(factory), stranger, laminarSafe);
        _expect("fee collector owner is not FEE_OWNER", laminarSafe);
        this.verify(address(factory), address(evc), deployer);
    }

    function test_Verify_RevertWhen_UpgradeAdminAlive() public {
        vm.mockCall(address(d.evkFactory), abi.encodeWithSignature("upgradeAdmin()"), abi.encode(deployer));
        _expect("GenericFactory.upgradeAdmin is alive", deployer);
        this.verify(address(factory), address(evc), laminarSafe);
    }

    function test_Verify_RevertWhen_ProtocolConfigAdminIsNotTheNullAdmin() public {
        // A key holder, and also any other contract: only the code with no functions passes.
        vm.mockCall(address(d.protocolConfig), abi.encodeWithSignature("admin()"), abi.encode(deployer));
        _expect("ProtocolConfig.admin is not LaminarNullAdmin", deployer);
        this.verify(address(factory), address(evc), laminarSafe);
        vm.mockCall(address(d.protocolConfig), abi.encodeWithSignature("admin()"), abi.encode(address(usdc)));
        _expect("ProtocolConfig.admin is not LaminarNullAdmin", address(usdc));
        this.verify(address(factory), address(evc), laminarSafe);
    }

    function test_Verify_RevertWhen_FeeSettingsAreNotTheFrozenOnes() public {
        vm.mockCall(
            address(d.protocolConfig),
            abi.encodeCall(ProtocolConfig.protocolFeeConfig, (address(0))),
            abi.encode(address(d.feeCollector), uint16(0.5e4))
        );
        _expect("protocol fee config", address(d.feeCollector));
        this.verify(address(factory), address(evc), laminarSafe);
        vm.clearMockedCalls();
        vm.mockCall(
            address(d.protocolConfig),
            abi.encodeCall(ProtocolConfig.interestFeeRange, (address(0))),
            abi.encode(uint16(0), uint16(1e4))
        );
        _expect("interest fee range", address(d.protocolConfig));
        this.verify(address(factory), address(evc), laminarSafe);
    }

    function test_Verify_RevertWhen_FeeCollectorHandOverPending() public {
        vm.prank(laminarSafe);
        Ownable2Step(address(d.feeCollector)).transferOwnership(stranger);
        _expect("fee collector hand-over pending", stranger);
        this.verify(address(factory), address(evc), laminarSafe);
    }

    function test_Verify_RevertWhen_AVaultHasAGovernorOrIsUpgradeable() public {
        vm.mockCall(address(wethEscrow), abi.encodeWithSignature("governorAdmin()"), abi.encode(creator));
        _expect("vault has a governor", address(wethEscrow));
        this.verify(address(factory), address(evc), laminarSafe);
        vm.clearMockedCalls();
        GenericFactory.ProxyConfig memory c = d.evkFactory.getProxyConfig(address(market));
        c.upgradeable = true;
        vm.mockCall(
            address(d.evkFactory), abi.encodeCall(GenericFactory.getProxyConfig, (address(market))), abi.encode(c)
        );
        _expect("vault is upgradeable", address(market));
        this.verify(address(factory), address(evc), laminarSafe);
    }

    function test_EvcFor_MainnetDefaultOnMainnetOnly() public {
        assertEq(this.evcFor(1, address(0)), 0x0C9a3dd6b8F28529d72d7f9cE918D493519EE383);
        assertEq(this.evcFor(1, stranger), stranger);
        assertEq(this.evcFor(8453, stranger), stranger);
        _expect("EVC must be set on this chain", address(0));
        this.evcFor(8453, address(0));
    }

    function test_VerifyFeeRouter_PassesOnTheRealDeployment() public {
        LaminarFeeRouter router = _deployFeeRouter(laminarSafe, address(evc), address(factory), address(d.feeCollector));
        this.verifyRouter(address(router));
    }

    function test_VerifyFeeRouter_RevertWhen_MiswiredOrWrongOwner() public {
        _expect("fee router has no code", stranger);
        this.verifyRouter(stranger);

        uint16[6] memory bps;
        LaminarFeeRouter wrongCollector =
            new LaminarFeeRouter(laminarSafe, address(evc), address(factory), stranger, bps);
        _expect("fee router collector", stranger);
        this.verifyRouter(address(wrongCollector));

        LaminarFeeRouter wrongOwner =
            new LaminarFeeRouter(deployer, address(evc), address(factory), address(d.feeCollector), bps);
        _expect("fee router owner is not FEE_OWNER", deployer);
        this.verifyRouter(address(wrongOwner));

        LaminarFeeRouter wrongFactory =
            new LaminarFeeRouter(laminarSafe, address(evc), stranger, address(d.feeCollector), bps);
        _expect("fee router market factory", stranger);
        this.verifyRouter(address(wrongFactory));

        LaminarFeeRouter wrongEvc =
            new LaminarFeeRouter(laminarSafe, stranger, address(factory), address(d.feeCollector), bps);
        _expect("fee router EVC", stranger);
        this.verifyRouter(address(wrongEvc));

        LaminarFeeRouter router = _deployFeeRouter(laminarSafe, address(evc), address(factory), address(d.feeCollector));
        vm.prank(laminarSafe);
        router.transferOwnership(stranger);
        _expect("fee router hand-over pending", stranger);
        this.verifyRouter(address(router));
    }
}
