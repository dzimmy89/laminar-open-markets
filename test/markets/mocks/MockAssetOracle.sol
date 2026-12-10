// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {IPriceOracle} from "euler-price-oracle/interfaces/IPriceOracle.sol";

/// @notice One-pair test oracle: prices `base` in `quote` at `price` quote units per whole base token, with an
///         optional symmetric bid/ask spread and a switch to revert (a dead feed).
contract MockAssetOracle is IPriceOracle {
    string public constant name = "MockAssetOracle";
    address public immutable base;
    address public immutable quote;
    uint256 public immutable baseUnit;
    uint256 public price;
    uint256 public spreadBps;
    bool public dead;

    error Dead();
    error WrongPair(address base, address quote);

    constructor(address base_, uint8 baseDecimals, address quote_, uint256 price_) {
        base = base_;
        quote = quote_;
        baseUnit = 10 ** baseDecimals;
        price = price_;
    }

    function setPrice(uint256 p) external {
        price = p;
    }

    function setSpread(uint256 bps) external {
        spreadBps = bps;
    }

    function setDead(bool d) external {
        dead = d;
    }

    function getQuote(uint256 inAmount, address b, address q) external view returns (uint256) {
        return _mid(inAmount, b, q);
    }

    function getQuotes(uint256 inAmount, address b, address q) external view returns (uint256, uint256) {
        uint256 mid = _mid(inAmount, b, q);
        return (mid * (1e4 - spreadBps) / 1e4, mid * (1e4 + spreadBps) / 1e4);
    }

    function _mid(uint256 inAmount, address b, address q) internal view returns (uint256) {
        if (dead) revert Dead();
        if (b != base || q != quote) revert WrongPair(b, q);
        return inAmount * price / baseUnit;
    }
}
