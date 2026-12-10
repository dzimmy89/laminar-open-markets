// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {IEVault} from "evk/EVault/IEVault.sol";

import {OpenMarketsTestBase} from "./OpenMarketsTestBase.sol";
import {DeployOpenMarkets} from "../../script/markets/DeployOpenMarkets.s.sol";
import {DeployIntentsGateway} from "../../script/markets/DeployIntentsGateway.s.sol";
import {DeployIntentsDepositor} from "../../script/markets/DeployIntentsDepositor.s.sol";
import {DeployFeeRouter} from "../../script/markets/DeployFeeRouter.s.sol";
import {LaminarFeeRouter} from "../../src/markets/LaminarFeeRouter.sol";
import {VerifyOpenMarkets, ISafeLike} from "../../script/markets/VerifyOpenMarkets.s.sol";
import {OpenMarketsVerify} from "../../script/markets/OpenMarketsVerify.sol";
import {OpenMarketsDeployBase} from "../../script/markets/OpenMarketsDeployBase.sol";
import {IntentsPlan} from "../../src/markets/intents/ILaminarIntentsGateway.sol";
import {LaminarIntentsDepositorFactory} from "../../src/markets/intents/LaminarIntentsDepositorFactory.sol";
import {LaminarIntentsGateway} from "../../src/markets/intents/LaminarIntentsGateway.sol";
import {LaminarIntentsPosition} from "../../src/markets/intents/LaminarIntentsPosition.sol";

/// @notice The gateway deployment: both broadcast scripts wire the gateway to the chain's EVC and market factory with
///         the configured dust floor, the shared deploy function refuses a missing EVC or factory, and a gateway from
///         the script opens a real position in a market of the factory it was given.
contract DeployIntentsGatewayTest is OpenMarketsTestBase {
    /// @dev External so `expectRevert` sees the internal function's revert one call deep.
    function deployGateway(address evc_, address factory_, uint256 minUsd) external returns (LaminarIntentsGateway) {
        return _deployIntentsGateway(evc_, factory_, minUsd);
    }

    /// @dev Both scripts read the same process-wide variables, so they run in one test to keep parallel tests apart.
    function test_Scripts_DeployWiredGateway() public {
        vm.setEnv("EVC", vm.toString(address(evc)));
        vm.setEnv("FEE_OWNER", vm.toString(laminarSafe));
        vm.setEnv("MIN_OPEN_VALUE_USD", "250000000000000000000");

        // Fresh chain: Open Markets and the gateway in one broadcast.
        (OpenMarketsDeployment memory fresh, LaminarIntentsGateway g1) = new DeployOpenMarkets().run();
        assertEq(g1.evc(), address(evc));
        assertEq(g1.marketFactory(), address(fresh.marketFactory));
        assertEq(g1.minOpenValueUsd(), 250e18);
        assertGt(g1.implementation().code.length, 0);
        assertEq(fresh.protocolConfig.admin(), address(fresh.nullAdmin));
        assertEq(fresh.evkFactory.upgradeAdmin(), address(0));

        // Existing chain: the gateway alone, against the factory already running here.
        vm.setEnv("MARKET_FACTORY", vm.toString(address(factory)));
        LaminarIntentsGateway g2 = new DeployIntentsGateway().run();
        assertEq(g2.evc(), address(evc));
        assertEq(g2.marketFactory(), address(factory));
        assertEq(g2.minOpenValueUsd(), 250e18);
        assertTrue(address(g2) != address(g1));

        // The app's fee router, against the same factory: fees to the chain's collector, owned by its Safe.
        LaminarFeeRouter router = new DeployFeeRouter().run();
        assertEq(address(router.evc()), address(evc));
        assertEq(address(router.marketFactory()), address(factory));
        assertEq(router.feeCollector(), address(d.feeCollector));
        assertEq(router.owner(), laminarSafe);
        assertEq(router.feeBps(LaminarFeeRouter.Action.Borrow), 10);
        vm.setEnv("FEE_OWNER", vm.toString(stranger));
        DeployFeeRouter badOwner = new DeployFeeRouter();
        vm.expectRevert(
            abi.encodeWithSelector(
                OpenMarketsVerify.VerifyFailed.selector, "FEE_OWNER is not the fee collector's owner", stranger
            )
        );
        badOwner.run();
        vm.setEnv("FEE_OWNER", vm.toString(laminarSafe));

        // The script's gateway works end to end against this factory's market.
        _supply(market, lender, 1_000_000e6);
        address user = makeAddr("user");
        IntentsPlan memory p = IntentsPlan({
            market: address(market),
            collateral: address(wbtc),
            targetLtvBps: 0.5e4,
            minCollateralIn: 0.01e8,
            receiver: address(0),
            keeperFeeCap: 0,
            maxLoanPerCollateralX36: 0,
            publicOpenUntil: 0
        });
        address position = g2.predict(user, p);
        wbtc.mint(position, 0.01e8); // $600, above the $250 floor
        (address deployed, uint256 borrowed) = g2.deployAndOpen(user, p, 0);
        assertEq(deployed, position);
        assertEq(borrowed, 300e6);
        assertEq(usdc.balanceOf(user), 300e6);
        assertEq(IEVault(address(market)).debtOf(position), 300e6);
        assertEq(LaminarIntentsPosition(position).owner(), user);

        // The after-deploy check (OM-R1 F-5) on this deployment, with the gateway named. A wrong fee owner, a gateway
        // of another factory and, where a Safe is required, an owner that is not a 2-signer Safe are all refused.
        vm.setEnv("GATEWAY", vm.toString(address(g2)));
        vm.setEnv("MIN_SAFE_THRESHOLD", "0");
        OpenMarketsVerify.OpenMarketsReport memory rep = new VerifyOpenMarkets().run();
        assertEq(rep.feeOwner, laminarSafe);
        assertEq(rep.markets, 1);
        VerifyOpenMarkets verifier = new VerifyOpenMarkets();
        vm.setEnv("GATEWAY", vm.toString(address(g1)));
        vm.expectRevert(
            abi.encodeWithSelector(
                OpenMarketsVerify.VerifyFailed.selector, "wired to another market factory", address(g1)
            )
        );
        verifier.run();
        vm.setEnv("GATEWAY", vm.toString(address(g2)));
        vm.setEnv("MIN_SAFE_THRESHOLD", "2");
        vm.expectRevert(
            abi.encodeWithSelector(OpenMarketsVerify.VerifyFailed.selector, "FEE_OWNER is not a contract", laminarSafe)
        );
        verifier.run();
        vm.etch(laminarSafe, hex"00");
        address[] memory owners = new address[](3);
        vm.mockCall(laminarSafe, abi.encodeCall(ISafeLike.getOwners, ()), abi.encode(owners));
        vm.mockCall(laminarSafe, abi.encodeCall(ISafeLike.getThreshold, ()), abi.encode(uint256(1)));
        vm.expectRevert(
            abi.encodeWithSelector(OpenMarketsVerify.VerifyFailed.selector, "FEE_OWNER Safe threshold", laminarSafe)
        );
        verifier.run();
        vm.mockCall(laminarSafe, abi.encodeCall(ISafeLike.getThreshold, ()), abi.encode(uint256(2)));
        verifier.run(); // 2 of 3 passes
        vm.setEnv("MIN_SAFE_THRESHOLD", "0");
        vm.setEnv("FEE_OWNER", vm.toString(deployer));
        vm.expectRevert(
            abi.encodeWithSelector(
                OpenMarketsVerify.VerifyFailed.selector, "fee collector owner is not FEE_OWNER", laminarSafe
            )
        );
        verifier.run();
        vm.setEnv("FEE_OWNER", vm.toString(laminarSafe));

        // The gateway script takes the EVC from the factory; an `EVC` that disagrees is refused (OM-R1 F-8).
        vm.setEnv("EVC", vm.toString(address(usdc)));
        DeployIntentsGateway gatewayScript = new DeployIntentsGateway();
        vm.expectRevert(
            abi.encodeWithSelector(
                OpenMarketsVerify.VerifyFailed.selector, "EVC is not the market factory's", address(usdc)
            )
        );
        gatewayScript.run();
        vm.setEnv("EVC", vm.toString(address(evc)));

        // The depositor factory's script reads the same variable (review round 2, S-1): it wires the factory it is
        // given, with no registry unless one is named, and refuses a contract that is not a market factory.
        LaminarIntentsDepositorFactory d = new DeployIntentsDepositor().run();
        assertEq(d.marketFactory(), address(factory));
        assertEq(d.registry(), address(0));
        vm.setEnv("MARKET_FACTORY", vm.toString(address(usdc)));
        DeployIntentsDepositor script = new DeployIntentsDepositor();
        vm.expectRevert(abi.encodeWithSelector(DeployIntentsDepositor.NotMarketFactory.selector, address(usdc)));
        script.run();
    }

    function test_Default_MinOpenValueIs100Usd() public view {
        assertEq(MIN_OPEN_VALUE_USD, 100e18);
    }

    function test_RevertWhen_FactoryHasNoCode() public {
        address nothing = makeAddr("noFactory");
        vm.expectRevert(abi.encodeWithSelector(OpenMarketsDeployBase.MissingCode.selector, nothing));
        this.deployGateway(address(evc), nothing, MIN_OPEN_VALUE_USD);
    }

    function test_RevertWhen_EvcHasNoCode() public {
        address nothing = makeAddr("noEvc");
        vm.expectRevert(abi.encodeWithSelector(OpenMarketsDeployBase.MissingCode.selector, nothing));
        this.deployGateway(nothing, address(factory), MIN_OPEN_VALUE_USD);
    }
}
