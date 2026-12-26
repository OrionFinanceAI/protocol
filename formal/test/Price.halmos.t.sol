// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import { LoBase } from "./LoBase.sol";
import { MockUnderlyingAsset } from "../../contracts/test/MockUnderlyingAsset.sol";
import { MockExecutionAdapter } from "../../contracts/test/MockExecutionAdapter.sol";
import { IPriceAdapter } from "../../contracts/interfaces/IPriceAdapter.sol";

/// @notice Price adapter whose behaviour the proof chooses: 0 reverts, 1 and 2 return `raw` (14 decimals, which the
///         registry reads unchanged; a raw price of 0 makes the registry revert).
contract FormalSymbolicFeed {
    uint8 public mode;
    uint256 public raw;

    function set(uint8 mode_, uint256 raw_) external {
        mode = mode_;
        raw = raw_;
    }

    function getPriceData(address) external view returns (uint256, uint8) {
        require(mode != 0, "feed down");
        return (raw, 14);
    }

    // solhint-disable-next-line no-empty-blocks
    function validatePriceAdapter(address) external pure {}
}

/// @notice Price adapter with a free raw price and free decimals; mode 0 makes it revert.
contract FormalDecimalFeed {
    uint8 public mode;
    uint256 public raw;
    uint8 public dec;

    function set(uint8 mode_, uint256 raw_, uint8 dec_) external {
        mode = mode_;
        raw = raw_;
        dec = dec_;
    }

    function getPriceData(address) external view returns (uint256, uint8) {
        require(mode != 0, "feed down");
        return (raw, dec);
    }

    // solhint-disable-next-line no-empty-blocks
    function validatePriceAdapter(address) external pure {}
}

/// @notice Price rules of #318: a failing feed does not stop an epoch (LO-24), prices are seeded when an asset is
///         whitelisted (REG-03).
contract PriceHalmosTest is LoBase {
    function _price(address asset) internal view returns (uint256) {
        address[] memory a = new address[](1);
        a[0] = asset;
        return lo.getAssetPrices(a)[0];
    }

    function _newAsset() internal returns (MockUnderlyingAsset d, FormalSymbolicFeed feed, MockExecutionAdapter ea) {
        d = new MockUnderlyingAsset(18);
        feed = new FormalSymbolicFeed();
        ea = new MockExecutionAdapter();
    }

    function _whitelist(address d, address feed, address ea) internal returns (bool ok) {
        hevm.prank(OWNER);
        (ok, ) = address(config).call(abi.encodeCall(config.addWhitelistedAsset, (d, feed, ea)));
    }

    function _quotes(uint8 mode, uint256 raw) internal pure returns (bool) {
        return mode != 0 && raw > 0;
    }

    /* ------------------------------- REG-02 ------------------------------- */

    /// @dev REG-02, the underlying: its price is 10 ** priceAdapterDecimals whatever else is registered, and the
    ///      registry's decimals are those of the configuration.
    function check_REG_02_underlying() public {
        assert(registry.getPrice(address(underlying)) == 10 ** uint256(config.priceAdapterDecimals()));
        assert(registry.priceAdapterDecimals() == 14);
    }

    /// @dev Non-vacuity of REG-02: a non-zero raw price with decimals above the registry's rounds down to the floor of 1.
    function check_REG_02_control_flooredToOne() public {
        address asset = address(0xA55E7);
        FormalDecimalFeed feed = new FormalDecimalFeed();
        feed.set(1, 5, 20);
        hevm.prank(address(config));
        registry.setPriceAdapter(asset, IPriceAdapter(address(feed)));
        assert(registry.getPrice(asset) == 1);
        feed.set(1, 5, 10);
        assert(registry.getPrice(asset) == 5 * 10 ** 4);
    }

    /* ------------------------------- LO-24 -------------------------------- */

    /// @dev LO-24: whatever the feed of one asset does at epoch start (reverts, reports zero, reports a price), the
    ///      epoch starts; the epoch price of that asset is the feed's price when it quotes and otherwise the stored one
    ///      (the seed from whitelisting); the other assets are priced live.
    function check_LO_24_feedFailureNeverStopsEpoch(uint8 mode, uint256 raw, uint256 seed) public {
        hevm.assume(mode < 3 && raw <= 1e30 && seed >= 1 && seed <= 1e30);
        (MockUnderlyingAsset d, FormalSymbolicFeed feed, MockExecutionAdapter ea) = _newAsset();
        feed.set(2, seed);
        assert(_whitelist(address(d), address(feed), address(ea)));
        assert(_price(address(d)) == seed);

        feed.set(mode, raw);
        hevm.warp(block.timestamp + 2 * EPOCH);
        assert(_performBare());
        assert(_phase() == 1);
        assert(_price(address(d)) == (_quotes(mode, raw) ? raw : seed));
        assert(_price(address(underlying)) == 10 ** uint256(config.priceAdapterDecimals()));
        assert(_price(address(assetB)) == registry.getPrice(address(assetB)));
    }

    /// @dev LO-24, the stored price carries over: a feed that quoted in one epoch and fails in the next leaves the last
    ///      live price in force, and one that recovers is read live again.
    function check_LO_24_lastPriceCarriesOver(uint256 live, uint8 mode2, uint256 raw2) public {
        hevm.assume(live >= 1 && live <= 1e30 && mode2 < 3 && raw2 <= 1e30);
        (MockUnderlyingAsset d, FormalSymbolicFeed feed, MockExecutionAdapter ea) = _newAsset();
        feed.set(2, 1);
        assert(_whitelist(address(d), address(feed), address(ea)));
        feed.set(2, live);
        hevm.warp(block.timestamp + 2 * EPOCH);
        assert(_performBare());
        assert(_price(address(d)) == live);
        _toIdle();

        feed.set(mode2, raw2);
        hevm.warp(block.timestamp + 2 * EPOCH);
        assert(_performBare());
        assert(_phase() == 1);
        assert(_price(address(d)) == (_quotes(mode2, raw2) ? raw2 : live));
    }

    function _toIdle() internal {
        while (_phase() == 1) assert(_performBare());
        while (_phase() >= 2) assert(_perform(_emptyStates(config.orionVaultsLength())));
        assert(_phase() == 0);
    }

    /* ------------------------------- REG-03 ------------------------------- */

    /// @dev REG-03: addWhitelistedAsset succeeds exactly when the registry can quote the asset (feed does not revert
    ///      and reports a non-zero price); then the asset is whitelisted with that price stored. Otherwise nothing is
    ///      whitelisted and no price is stored.
    function check_REG_03_seedOnWhitelist(uint8 mode, uint256 raw) public {
        hevm.assume(mode < 3 && raw <= 1e30);
        (MockUnderlyingAsset d, FormalSymbolicFeed feed, MockExecutionAdapter ea) = _newAsset();
        feed.set(mode, raw);
        bool ok = _whitelist(address(d), address(feed), address(ea));
        assert(ok == _quotes(mode, raw));
        assert(config.isWhitelisted(address(d)) == ok);
        assert(_price(address(d)) == (ok ? raw : 0));
    }

    /// @dev REG-03: replacing the adapter of a whitelisted asset refreshes the stored price.
    function check_REG_03_replaceRefreshes(uint256 first, uint256 second) public {
        hevm.assume(first >= 1 && first <= 1e30 && second >= 1 && second <= 1e30);
        (MockUnderlyingAsset d, FormalSymbolicFeed feed, MockExecutionAdapter ea) = _newAsset();
        FormalSymbolicFeed feed2 = new FormalSymbolicFeed();
        feed.set(2, first);
        feed2.set(2, second);
        assert(_whitelist(address(d), address(feed), address(ea)));
        assert(_price(address(d)) == first);
        assert(_whitelist(address(d), address(feed2), address(ea)));
        assert(_price(address(d)) == second);
    }

    /// @dev REG-03: only OrionConfig can seed a price, in any phase; the configuration's call does.
    function check_REG_03_seedOnlyConfig(uint8 phase, address caller, uint256 raw) public {
        hevm.assume(phase < 5 && caller != address(config) && caller != address(0));
        hevm.assume(raw >= 1 && raw <= 1e30);
        (MockUnderlyingAsset d, FormalSymbolicFeed feed, MockExecutionAdapter ea) = _newAsset();
        feed.set(2, 1);
        assert(_whitelist(address(d), address(feed), address(ea)));
        feed.set(2, raw);
        _driveTo(phase);
        uint256 before = _price(address(d));
        hevm.prank(caller);
        (bool ok, ) = address(lo).call(abi.encodeCall(lo.seedPrice, (address(d))));
        assert(!ok);
        assert(_price(address(d)) == before);
        hevm.prank(address(config));
        (ok, ) = address(lo).call(abi.encodeCall(lo.seedPrice, (address(d))));
        assert(ok && _price(address(d)) == raw);
    }
}

/// @notice REG-02 with symbolic prices and decimals. The registry divides by powers of ten, which the default solver
///         cannot decide in time; run with the integer solver (the `model` tier):
///         `FOUNDRY_PROFILE=model formal/.venv/bin/halmos --forge-build-out formal/out-model --solver cvc5-int --contract PriceModelHalmosTest`.
contract PriceModelHalmosTest is LoBase {
    function _expectedPrice(uint256 raw, uint8 dec) internal pure returns (uint256 p) {
        p = dec < 14 ? raw * 10 ** (14 - dec) : raw / 10 ** (dec - 14);
        if (p == 0) p = 1;
    }

    /// @dev REG-02: for a feed that reverts, reports zero or reports a price with any decimals 0..18, getPrice reverts
    ///      or returns the decimal-normalised price floored to 1, never 0; without an adapter it reverts.
    function check_REG_02_neverZero(uint8 mode, uint256 raw, uint8 dec) public {
        hevm.assume(mode < 2 && raw <= 1e30 && dec <= 18);
        if (dec == 0) _neverZero(mode, raw, 0);
        else if (dec == 1) _neverZero(mode, raw, 1);
        else if (dec == 2) _neverZero(mode, raw, 2);
        else if (dec == 3) _neverZero(mode, raw, 3);
        else if (dec == 4) _neverZero(mode, raw, 4);
        else if (dec == 5) _neverZero(mode, raw, 5);
        else if (dec == 6) _neverZero(mode, raw, 6);
        else if (dec == 7) _neverZero(mode, raw, 7);
        else if (dec == 8) _neverZero(mode, raw, 8);
        else if (dec == 9) _neverZero(mode, raw, 9);
        else if (dec == 10) _neverZero(mode, raw, 10);
        else if (dec == 11) _neverZero(mode, raw, 11);
        else if (dec == 12) _neverZero(mode, raw, 12);
        else if (dec == 13) _neverZero(mode, raw, 13);
        else if (dec == 14) _neverZero(mode, raw, 14);
        else if (dec == 15) _neverZero(mode, raw, 15);
        else if (dec == 16) _neverZero(mode, raw, 16);
        else if (dec == 17) _neverZero(mode, raw, 17);
        else if (dec == 18) _neverZero(mode, raw, 18);
    }

    function _neverZero(uint8 mode, uint256 raw, uint8 dec) internal {
        address asset = address(0xA55E7);
        (bool ok, ) = address(registry).call(abi.encodeCall(registry.getPrice, (asset)));
        assert(!ok); // no adapter
        FormalDecimalFeed feed = new FormalDecimalFeed();
        feed.set(mode, raw, dec);
        hevm.prank(address(config));
        registry.setPriceAdapter(asset, IPriceAdapter(address(feed)));
        bytes memory ret;
        (ok, ret) = address(registry).call(abi.encodeCall(registry.getPrice, (asset)));
        assert(ok == (mode == 1 && raw > 0));
        if (ok) {
            uint256 price = abi.decode(ret, (uint256));
            assert(price > 0);
            assert(price == _expectedPrice(raw, dec));
        }
    }
}
