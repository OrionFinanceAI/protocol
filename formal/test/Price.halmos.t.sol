// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import { LoBase } from "./LoBase.sol";
import { MockUnderlyingAsset } from "../../contracts/test/MockUnderlyingAsset.sol";
import { MockExecutionAdapter } from "../../contracts/test/MockExecutionAdapter.sol";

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
