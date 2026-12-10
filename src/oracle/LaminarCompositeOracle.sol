// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {IPriceOracle} from "euler-price-oracle/interfaces/IPriceOracle.sol";
import {ILaminarCompositeOracle} from "../interfaces/ILaminarCompositeOracle.sol";

/// @dev The two leg getters of the stock `CrossAdapter` (`CrossAdapter.sol:24,27`).
interface ICrossAdapterLegs {
    function oracleBaseCross() external view returns (address);
    function oracleCrossQuote() external view returns (address);
}

/// @title LaminarCompositeOracle
/// @notice Median-of-N `IPriceOracle` for an asset -> USDC leg (spec section 4.6, 8.4 item 1, I15), serving both
///         `(base, quote)` and `(quote, base)` by passing the requested direction to every provider (stock adapters
///         are bidirectional).
///
/// Each provider is called with `try getQuote{gas: PROVIDER_GAS}` so that a reverting provider (staleness, bad
/// answer, gas burn) is dropped instead of propagating through `EulerRouter.resolveOracle`, which has no try/catch.
/// Before every provider call the 63/64 guard `gasleft() >= PROVIDER_GAS * 64 / 63 + GAS_MARGIN` makes the result
/// independent of the caller's gas budget: either every provider receives its full stipend or the call reverts
/// `InsufficientGas` as a whole, so a caller cannot starve the last providers to shift the median or drop the quorum.
///
/// Push and pull providers (section 4.6). A pull-updated provider (a stock `PythOracle` or `RedstoneCoreOracle`,
/// directly or as a leg of a `CrossAdapter` path, classified once in the constructor into `pullMask`) answers from a
/// cache that anybody can refresh with a newer signed price inside the very transaction that reads it
/// (`PythOracle.sol:116-121` reads `getPriceUnsafe`; `RedstoneCoreOracle.updatePrice` is permissionless,
/// `RedstoneCoreOracle.sol:78-101`). A settled quote that depended on such a provider would let one caller price a
/// fund entry on the cached value and the exit on the refreshed one in the same transaction. Pull providers therefore
/// count for the quorum and for the deviation check but never set the settled price: the reference is the median of
/// the successful push providers (the lower middle for an even count, conservative for collateral), which nobody
/// can move inside a transaction.
///
/// `getQuotes` returns `(ref, ref)` when a push provider answered and the spread `(max - min) / ref` of all successful
/// quotes is within `maxDeviationBps`, else `(min, max)` of all successful quotes, and `(min, max(max, min + 1))` when
/// no push provider answered, so pull providers alone never settle the book (step 2 spec section 3.10 item 4);
/// `getQuote` returns `ref` in the first case, else the upper median `all[n / 2]` of all successful quotes (liveness
/// for liquidation, I15; step 2 spec section 3.10 item 3: with two quotes the higher one, so one feed reading low
/// cannot set the liquidation price alone). `bid <= mid <= ask` holds by construction, and since every quote
/// `(bid, ask)` brackets the push reference, which is fixed within a transaction, no entry at an ask and exit at a
/// later bid of the same transaction can gain. `QuorumNotMet` below `quorum` successful providers of either kind.
/// Providers and bounds are immutable: a different set is a new adapter switched in through `LaminarOracleGovernor`.
contract LaminarCompositeOracle is ILaminarCompositeOracle {
    /// @inheritdoc IPriceOracle
    string public constant name = "LaminarCompositeOracle";
    /// @inheritdoc ILaminarCompositeOracle
    uint32 public constant override PROVIDER_GAS = 150_000;
    /// @inheritdoc ILaminarCompositeOracle
    uint32 public constant override GAS_MARGIN = 30_000;

    uint256 internal constant BPS = 1e4;
    /// @dev Nesting bound of `CrossAdapter` paths inspected by the classification; a deeper path counts as pull.
    uint256 internal constant MAX_CROSS_DEPTH = 4;
    /// @dev ABI-encoded `name()` of the stock pull adapters (`PythOracle.sol:34`, `RedstoneCoreOracle.sol:26`) and of
    ///      `CrossAdapter` (`CrossAdapter.sol:15`), whose two legs are classified in turn.
    bytes32 internal constant PYTH_NAME = keccak256(abi.encode("PythOracle"));
    bytes32 internal constant REDSTONE_NAME = keccak256(abi.encode("RedstoneCoreOracle"));
    bytes32 internal constant CROSS_NAME = keccak256(abi.encode("CrossAdapter"));

    /// @inheritdoc ILaminarCompositeOracle
    address public immutable override base;
    /// @inheritdoc ILaminarCompositeOracle
    address public immutable override quote;
    /// @inheritdoc ILaminarCompositeOracle
    uint8 public immutable override quorum;
    /// @inheritdoc ILaminarCompositeOracle
    uint16 public immutable override maxDeviationBps;
    /// @notice Bit `i` set iff `providers()[i]` is pull-updated (a stock `PythOracle` or `RedstoneCoreOracle`, directly
    ///         or on a `CrossAdapter` path): it counts for the quorum and the deviation check only, never for the
    ///         settled price (section 4.6).
    uint256 public immutable pullMask;

    /// @dev Written once in the constructor; there is no setter (providers are immutable by construction).
    address[] internal _providers;

    /// @notice Deploy a composite over `providers_`.
    /// @param base_ The base asset (e.g. the SY asset of a Pendle market).
    /// @param quote_ The quote asset (USDC).
    /// @param providers_ Stock adapters quoting `base_/quote_` in both directions; distinct, deployed contracts, at most
    ///        256, at least one of them push-updated (not a `PythOracle`/`RedstoneCoreOracle` path).
    /// @param quorum_ Minimum successful providers; `>= 2`, or `1` only with `allowQuorumOfOne` over exactly one
    ///        provider.
    /// @param maxDeviationBps_ Spread above which `getQuotes` returns `(min, max)`; in `(0, 1e4)`.
    /// @param allowQuorumOfOne The explicit stable-pair allowance for `quorum_ == 1` when `providers_.length == 1`
    ///        (section 4.6).
    constructor(
        address base_,
        address quote_,
        address[] memory providers_,
        uint8 quorum_,
        uint16 maxDeviationBps_,
        bool allowQuorumOfOne
    ) {
        if (base_ == address(0) || quote_ == address(0) || base_ == quote_) {
            revert InvalidConfiguration();
        }
        if (quorum_ == 0 || providers_.length < quorum_) revert InvalidConfiguration();
        // Section 4.6: `quorum >= 2`, or 1 only for the explicitly allowed single-provider stable/USDC pair. A quorum
        // of 1 over several providers would keep quoting with all but one feed reverting (I15 only nominally).
        if (quorum_ == 1 && (!allowQuorumOfOne || providers_.length != 1)) revert InvalidConfiguration();
        if (maxDeviationBps_ == 0 || maxDeviationBps_ >= BPS) revert InvalidConfiguration();
        if (providers_.length > 256) revert InvalidConfiguration();
        uint256 mask;
        uint256 pushCount;
        for (uint256 i; i < providers_.length; ++i) {
            address p = providers_[i];
            if (p == address(0) || p.code.length == 0) revert InvalidConfiguration();
            for (uint256 j; j < i; ++j) {
                if (providers_[j] == p) revert InvalidConfiguration();
            }
            if (_isPull(p, 0)) mask |= 1 << i;
            else ++pushCount;
        }
        // Section 4.6: without a push provider every settled quote would be a value any caller can choose.
        if (pushCount == 0) revert InvalidConfiguration();

        base = base_;
        quote = quote_;
        quorum = quorum_;
        maxDeviationBps = maxDeviationBps_;
        pullMask = mask;
        _providers = providers_;
    }

    // ================================================================================================================
    // IPriceOracle
    // ================================================================================================================

    /// @inheritdoc IPriceOracle
    /// @dev The push reference when the book is settled (a push provider answered and the spread is within
    ///      `maxDeviationBps`), else the upper median `all[n / 2]` of all successful quotes; reverts `QuorumNotMet` iff
    ///      fewer than `quorum` providers succeed (I15), `InsufficientGas` when the caller's gas budget could starve a
    ///      provider.
    function getQuote(uint256 inAmount, address base_, address quote_) external view override returns (uint256 mid) {
        _checkPair(base_, quote_);
        (,, mid) = _price(inAmount, base_, quote_);
    }

    /// @inheritdoc IPriceOracle
    /// @dev `(ref, ref)` with `ref` the median of the successful push providers when one answered and
    ///      `(max - min) * 1e4 <= ref * maxDeviationBps` over all successful quotes, else `(min, max)`, with the ask
    ///      at least `min + 1` when no push provider answered.
    function getQuotes(uint256 inAmount, address base_, address quote_)
        external
        view
        override
        returns (uint256 bid, uint256 ask)
    {
        _checkPair(base_, quote_);
        (bid, ask,) = _price(inAmount, base_, quote_);
    }

    // ================================================================================================================
    // ILaminarCompositeOracle views
    // ================================================================================================================

    /// @inheritdoc ILaminarCompositeOracle
    function providers() external view override returns (address[] memory) {
        return _providers;
    }

    /// @inheritdoc ILaminarCompositeOracle
    function providersLength() external view override returns (uint256) {
        return _providers.length;
    }

    // ================================================================================================================
    // Internals
    // ================================================================================================================

    /// @dev Bid, ask and mid (section 4.6; step 2 spec section 3.10 items 3-4): `(ref, ref, ref)` when a push provider
    ///      answered and the spread of all successful quotes is within `maxDeviationBps` of `ref`; otherwise the
    ///      unsettled mid is the upper median `all[n / 2]` (for an even count one quote alone, a single low pull with
    ///      the push stale or diverged, can no longer set the liquidation price below every other quote; odd counts are
    ///      unchanged), with `(lo, hi)` when a push provider answered and `(lo, max(hi, lo + 1))` when none did, so a
    ///      book priced by pull providers alone never reads settled (`ask > bid` even when they agree to the wei).
    function _price(uint256 inAmount, address base_, address quote_)
        internal
        view
        returns (uint256 bid, uint256 ask, uint256 mid)
    {
        (uint256[] memory all, uint256 n, uint256[] memory push, uint256 m) = _collect(inAmount, base_, quote_);
        uint256 lo = all[0];
        uint256 hi = all[n - 1];
        mid = all[n / 2];
        if (m != 0) {
            uint256 ref = push[(m - 1) / 2];
            if ((hi - lo) * BPS <= ref * maxDeviationBps) return (ref, ref, ref);
            return (lo, hi, mid);
        }
        // `lo == type(uint256).max` implies `hi == lo`: saturate instead of overflowing (no quote can exceed it)
        return (lo, hi > lo || lo == type(uint256).max ? hi : lo + 1, mid);
    }

    /// @dev Query every provider behind the 63/64 guard with a `PROVIDER_GAS` stipend, drop reverts, enforce the
    ///      quorum and return the successful quotes sorted ascending (first `n` entries of `all`), and those of the
    ///      push providers alone (first `m` entries of `push`).
    function _collect(uint256 inAmount, address base_, address quote_)
        internal
        view
        returns (uint256[] memory all, uint256 n, uint256[] memory push, uint256 m)
    {
        uint256 len = _providers.length;
        all = new uint256[](len);
        push = new uint256[](len);
        uint256 threshold = uint256(PROVIDER_GAS) * 64 / 63 + GAS_MARGIN;
        for (uint256 i; i < len; ++i) {
            if (gasleft() < threshold) revert InsufficientGas();
            try IPriceOracle(_providers[i]).getQuote{gas: PROVIDER_GAS}(inAmount, base_, quote_) returns (uint256 q) {
                _insert(all, n++, q);
                if ((pullMask >> i) & 1 == 0) _insert(push, m++, q);
            } catch {}
        }
        if (n < quorum) revert QuorumNotMet(n, quorum);
    }

    /// @dev Insert `q` into the ascending prefix `a[0 .. count)`.
    function _insert(uint256[] memory a, uint256 count, uint256 q) internal pure {
        uint256 j = count;
        while (j > 0 && a[j - 1] > q) {
            a[j] = a[j - 1];
            --j;
        }
        a[j] = q;
    }

    /// @dev True iff `p` is pull-updated: a stock `PythOracle` or `RedstoneCoreOracle` (identified by `name()`), or a
    ///      `CrossAdapter` with such a leg at any depth up to `MAX_CROSS_DEPTH` (a deeper path, or a `CrossAdapter`
    ///      whose legs cannot be read, counts as pull). Anything else (`ChainlinkOracle`, `ChronicleOracle`, ...) is
    ///      push: its answer cannot be moved by the caller inside a transaction.
    function _isPull(address p, uint256 depth) internal view returns (bool) {
        (bool ok, bytes memory ret) = p.staticcall(abi.encodeCall(IPriceOracle.name, ()));
        if (!ok) return false;
        bytes32 h = keccak256(ret);
        if (h == PYTH_NAME || h == REDSTONE_NAME) return true;
        if (h != CROSS_NAME) return false;
        if (depth >= MAX_CROSS_DEPTH) return true;
        (bool okBase, address legBase) = _readAddress(p, ICrossAdapterLegs.oracleBaseCross.selector);
        (bool okQuote, address legQuote) = _readAddress(p, ICrossAdapterLegs.oracleCrossQuote.selector);
        if (!okBase || !okQuote) return true;
        return _isPull(legBase, depth + 1) || _isPull(legQuote, depth + 1);
    }

    /// @dev `p.selector()` as an address, `ok == false` unless the call succeeds with one clean address word.
    function _readAddress(address p, bytes4 selector) internal view returns (bool ok, address a) {
        bytes memory ret;
        (ok, ret) = p.staticcall(abi.encodeWithSelector(selector));
        if (!ok || ret.length != 32) return (false, address(0));
        uint256 word = abi.decode(ret, (uint256));
        if (word > type(uint160).max) return (false, address(0));
        a = address(uint160(word));
    }

    /// @dev Only `(base, quote)` and `(quote, base)` are served.
    function _checkPair(address base_, address quote_) internal view {
        bool forward = base_ == base && quote_ == quote;
        bool backward = base_ == quote && quote_ == base;
        if (!forward && !backward) revert NotSupported(base_, quote_);
    }
}
