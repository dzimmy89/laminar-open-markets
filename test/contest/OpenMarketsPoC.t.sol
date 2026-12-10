// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {IEVault} from "evk/EVault/IEVault.sol";

import {OpenMarketsTestBase} from "../markets/OpenMarketsTestBase.sol";
import {IntentsPlan} from "../../src/markets/intents/ILaminarIntentsGateway.sol";
import {LaminarIntentsGateway} from "../../src/markets/intents/LaminarIntentsGateway.sol";

/// @title OpenMarketsPoC
/// @notice Contest PoC base. `setUp` deploys the real Open Markets stack through the deploy script's own code
///         (`OpenMarketsDeployBase`): EVK modules, frozen `GenericFactory` and `ProtocolConfig`, the IRM factories, the
///         market factory and the intents gateway. It then creates a USDC market (6 dp) against WBTC (8 dp, $60,000)
///         and WETH (18 dp, $3,000), priced in USD (`address(840)`), with 1,000,000 USDC supplied by `lender`.
///
///         Available from the base: `d` (the deployment), `factory`, `evc`, `market`, `wbtcEscrow`, `wethEscrow`,
///         `usdc`, `wbtc`, `weth` (mintable mocks), `usdcOracle`, `wbtcOracle`, `wethOracle` (`setPrice`, `setSpread`,
///         `setDead`), the actors `creator`, `lender`, `borrower`, `liquidator`, `stranger`, and the helpers `_create`,
///         `_supply`, plus `gateway` and `_plan()` here.
///
///         Write the PoC as one `test_` function below, state the impact in its comment, and assert it: an attacker
///         balance that grows, a victim balance that falls, or an invariant that breaks.
contract OpenMarketsPoC is OpenMarketsTestBase {
    LaminarIntentsGateway internal gateway;
    address internal user = makeAddr("user");
    address internal attacker = makeAddr("attacker");

    function setUp() public override {
        super.setUp();
        gateway = _deployIntentsGateway(address(evc), address(factory), MIN_OPEN_VALUE_USD);
        _supply(market, lender, 1_000_000e6);
    }

    /// @dev A valid plan: borrow USDC at 50% LTV against WBTC delivered to the predicted position.
    function _plan() internal view returns (IntentsPlan memory) {
        return IntentsPlan({
            market: address(market),
            collateral: address(wbtc),
            targetLtvBps: 0.5e4,
            minCollateralIn: 0.01e8,
            receiver: address(0),
            keeperFeeCap: 20e6,
            maxLoanPerCollateralX36: 0,
            publicOpenUntil: 0
        });
    }

    /// @notice Sanity check that the harness works; replace or add your PoC next to it.
    function test_Harness() public {
        address position = gateway.predict(user, _plan());
        wbtc.mint(position, 1e8);
        (, uint256 borrowed) = gateway.deployAndOpen(user, _plan(), 0);
        assertEq(borrowed, 30_000e6);
        assertEq(IEVault(address(market)).debtOf(position), 30_000e6);
    }
}
