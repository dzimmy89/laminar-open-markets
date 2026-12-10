// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {IPriceOracle} from "euler-price-oracle/interfaces/IPriceOracle.sol";

/// @title ILaminarCompositeOracle
/// @notice Median-of-N `IPriceOracle` for an asset -> USDC leg (spec section 4.6). Each provider is called with
///         `try getQuote{gas: PROVIDER_GAS}` behind a 63/64 `gasleft()` guard and the call reverts `QuorumNotMet`
///         below `quorum` successful providers. Pull-updated providers (Pyth, Redstone, also on `CrossAdapter` paths)
///         count for the quorum and the deviation check only: `getQuotes` returns `(ref, ref)`, `ref` the median of
///         the successful push providers, when one answered and the spread of all quotes is within
///         `maxDeviationBps`, else `(min, max)`, the ask at least `min + 1` when no push provider answered;
///         `getQuote` returns `ref`, else the upper median `all[n / 2]` of all quotes (step 2 spec section 3.10 items
///         3-4). Providers are immutable (I15).
interface ILaminarCompositeOracle is IPriceOracle {
    /// @notice `gasleft() < PROVIDER_GAS * 64 / 63 + GAS_MARGIN` before a provider call.
    error InsufficientGas();
    /// @notice Fewer than `quorum` providers answered.
    error QuorumNotMet(uint256 successes, uint256 quorum);
    /// @notice Base/quote are not (base, quote) or (quote, base).
    error NotSupported(address base, address quote);
    /// @notice `providers.length < quorum`, `quorum == 0`, `quorum == 1` outside the explicit single-provider
    ///         stable-pair allowance (`allowQuorumOfOne && providers.length == 1`), or no push provider.
    error InvalidConfiguration();

    function base() external view returns (address);
    function quote() external view returns (address);
    /// @notice Stock adapters (Chainlink/Pyth/Redstone/Chronicle or `CrossAdapter` paths).
    function providers() external view returns (address[] memory);
    function providersLength() external view returns (uint256);
    /// @notice Minimum successful providers, `>= 2` (1 only when explicitly allowed for a single-provider stable/USDC pair).
    function quorum() external view returns (uint8);
    /// @notice Spread above which `getQuotes` returns `(min, max)`, e.g. 100.
    function maxDeviationBps() external view returns (uint16);
    /// @notice Gas stipend per provider call, 150_000.
    function PROVIDER_GAS() external view returns (uint32);
    /// @notice Gas reserved for the loop and median bookkeeping in the 63/64 guard.
    function GAS_MARGIN() external view returns (uint32);
}
