// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {IPriceOracle} from "euler-price-oracle/interfaces/IPriceOracle.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {ILaminarMarketFactory} from "./ILaminarMarketFactory.sol";

/// @title LaminarMarketOracle
/// @notice The oracle of one Open Markets market. Immutable: no owner, no setter.
///
/// EVK asks a market's oracle for the value of collateral *escrow-vault shares* and of the borrowed asset, both in
/// the market's unit of account (`LiquidityUtils.sol`: `getQuotes` for borrows and withdrawals, `getQuote` for
/// liquidation). Euler's `EulerRouter` resolves vault shares through a governor-set mapping, which a frozen market
/// cannot use (phase 0 finding 6). This contract does it without a governor: a `base` that is one of the factory's
/// canonical escrow vaults is converted to its asset with the escrow's own `convertToAssets` (an escrow vault has no
/// borrowing, so the rate only moves with EVK's virtual-deposit rounding) and then priced by that asset's oracle.
///
/// Each asset's oracle is the creator's choice, fixed here at creation. The intended one is a
/// `LaminarCompositeOracle` (median of several immutable adapters, bid/ask spread on disagreement, pull oracles
/// never setting the price), which is what the app grades as A or B.
contract LaminarMarketOracle is IPriceOracle {
    /// @inheritdoc IPriceOracle
    string public constant name = "LaminarMarketOracle";

    /// @notice The factory whose canonical escrow vaults this oracle resolves.
    address public immutable factory;
    /// @notice The only quote this oracle answers in.
    address public immutable unitOfAccount;

    mapping(address asset => address oracle) internal _oracleOf;
    address[] internal _assets;

    error PriceOracle_NotSupported(address base, address quote);
    error BadConfig();

    /// @param unitOfAccount_ The market's unit of account.
    /// @param assets_ Assets this oracle prices; none equal to `unitOfAccount_`, no duplicates.
    /// @param oracles_ Each asset's `IPriceOracle` in `unitOfAccount_`, non-zero.
    constructor(address unitOfAccount_, address[] memory assets_, address[] memory oracles_) {
        if (unitOfAccount_ == address(0) || assets_.length != oracles_.length) revert BadConfig();
        factory = msg.sender;
        unitOfAccount = unitOfAccount_;
        for (uint256 i; i < assets_.length; ++i) {
            address a = assets_[i];
            if (a == address(0) || a == unitOfAccount_ || oracles_[i] == address(0) || _oracleOf[a] != address(0)) {
                revert BadConfig();
            }
            _oracleOf[a] = oracles_[i];
            _assets.push(a);
        }
    }

    /// @notice The oracle that prices `asset`, or zero.
    function oracleOf(address asset) external view returns (address) {
        return _oracleOf[asset];
    }

    /// @notice Every asset this oracle prices (besides the unit of account itself).
    function assets() external view returns (address[] memory) {
        return _assets;
    }

    /// @inheritdoc IPriceOracle
    function getQuote(uint256 inAmount, address base, address quote) external view returns (uint256) {
        (uint256 amount, address asset, address oracle) = _resolve(inAmount, base, quote);
        if (oracle == address(0)) return amount;
        return IPriceOracle(oracle).getQuote(amount, asset, quote);
    }

    /// @inheritdoc IPriceOracle
    function getQuotes(uint256 inAmount, address base, address quote) external view returns (uint256, uint256) {
        (uint256 amount, address asset, address oracle) = _resolve(inAmount, base, quote);
        if (oracle == address(0)) return (amount, amount);
        return IPriceOracle(oracle).getQuotes(amount, asset, quote);
    }

    /// @dev Escrow shares become their asset; the unit of account prices at 1:1 (oracle zero); any other asset needs
    ///      its configured oracle.
    function _resolve(uint256 inAmount, address base, address quote)
        internal
        view
        returns (uint256 amount, address asset, address oracle)
    {
        if (quote != unitOfAccount) revert PriceOracle_NotSupported(base, quote);
        amount = inAmount;
        asset = base;
        address underlying = ILaminarMarketFactory(factory).assetOfEscrow(base);
        if (underlying != address(0)) {
            amount = IERC4626(base).convertToAssets(inAmount);
            asset = underlying;
        }
        if (asset == quote) return (amount, asset, address(0));
        oracle = _oracleOf[asset];
        if (oracle == address(0)) revert PriceOracle_NotSupported(base, quote);
    }
}
