// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import { LoBase } from "./LoBase.sol";
import { OrionConfig } from "../../contracts/OrionConfig.sol";
import { EventsLib } from "../../contracts/libraries/EventsLib.sol";

interface VaultLike {
    function manager() external view returns (address);
    function isDecommissioning() external view returns (bool);
}

/// @notice Registry, whitelist and ownership proofs for OrionConfig (#301): CFG-06, 07, 09, 10, 11, 12. Callers are
///         never address(0). The harness starts Idle with two registered vaults and maxOrionVaults = 2.
contract CfgRegistryHalmosTest is LoBase {
    address internal constant ENC_FACTORY = address(0xEF);
    address internal constant M2 = address(0x0A2);

    function _as(address caller, bytes memory data) internal returns (bool ok) {
        hevm.prank(caller);
        (ok, ) = address(config).call(data);
    }

    function _inList(address[] memory l, address a) internal pure returns (bool) {
        for (uint256 i = 0; i < l.length; ++i) if (l[i] == a) return true;
        return false;
    }

    function _registered(address a) internal view returns (bool) {
        return config.isOrionVault(a);
    }

    function _inBoth(address a) internal view returns (bool) {
        return
            _inList(config.getAllOrionVaults(EventsLib.VaultType.Transparent), a) &&
            _inList(config.getAllOrionVaults(EventsLib.VaultType.Encrypted), a);
    }

    /// @dev A second whitelisted manager M2 with its own vault, so that vaults of different managers coexist.
    function _withSecondManager() internal returns (address v2) {
        hevm.prank(OWNER);
        config.setMaxOrionVaults(3);
        hevm.prank(OWNER);
        config.addWhitelistedManager(M2);
        hevm.prank(M2);
        v2 = factory.createVault(STRATEGIST, "Vault2", "V2", 0, 0, 0, address(0), address(0), address(0));
    }

    /* ---------------------------- CFG-06, CFG-07 ---------------------------- */

    /// @dev One step of the registry life cycle by the role that owns it. kind: 0 transparent factory adds `v`,
    ///      1 encrypted factory adds `v`, 2 owner sets the cap to `x`, 3 owner starts decommissioning of a vault,
    ///      4 the orchestrator completes the decommissioning of a vault, 5 the owner removes a manager.
    function _step(uint8 kind, uint256 x, address v) internal {
        address target = x % 3 == 0 ? address(vault0) : (x % 3 == 1 ? address(vault1) : v);
        if (kind == 0) {
            _as(address(factory), abi.encodeCall(OrionConfig.addOrionVault, (v, EventsLib.VaultType.Transparent)));
        } else if (kind == 1) {
            _as(ENC_FACTORY, abi.encodeCall(OrionConfig.addOrionVault, (v, EventsLib.VaultType.Encrypted)));
        } else if (kind == 2) {
            _as(OWNER, abi.encodeCall(OrionConfig.setMaxOrionVaults, (x)));
        } else if (kind == 3) {
            _as(OWNER, abi.encodeCall(OrionConfig.removeOrionVault, (target)));
        } else if (kind == 4) {
            _as(address(lo), abi.encodeCall(OrionConfig.completeVaultDecommissioning, (target)));
        } else {
            _as(OWNER, abi.encodeCall(OrionConfig.removeWhitelistedManager, (x % 2 == 0 ? OWNER : v)));
        }
    }

    function _capHolds() internal view {
        assert(config.orionVaultsLength() <= config.maxOrionVaults());
    }

    /// @dev CFG-06: across two arbitrary steps of the registry life cycle (additions by either factory, cap changes,
    ///      decommissioning start and completion, manager removal) the number of registered vaults never exceeds the
    ///      cap. No assumption on the factories: a repeated or mistyped addition is allowed.
    function check_CFG_06_vaultCap(uint8 k1, uint8 k2, uint256 x1, uint256 x2, address v) public {
        hevm.assume(k1 < 6 && k2 < 6 && v != address(0));
        _as(OWNER, abi.encodeCall(OrionConfig.setEncryptedVaultFactory, (ENC_FACTORY)));
        _capHolds();
        _step(k1, x1, v);
        _capHolds();
        _step(k2, x2, v);
        _capHolds();
    }

    /// @dev CFG-06: setMaxOrionVaults(n) succeeds exactly when the owner calls it with n != 0 and n >= the number of
    ///      registered vaults; a failed call leaves the cap alone.
    function check_CFG_06_setMaxOrionVaults(address caller, uint256 n) public {
        hevm.assume(caller != address(0));
        uint256 before = config.maxOrionVaults();
        bool ok = _as(caller, abi.encodeCall(OrionConfig.setMaxOrionVaults, (n)));
        assert(ok == (caller == OWNER && n != 0 && n >= config.orionVaultsLength()));
        assert(config.maxOrionVaults() == (ok ? n : before));
    }

    function _consistent(address a) internal view {
        assert(!_inBoth(a));
        if (config.isDecommissioningVault(a)) assert(_registered(a));
        if (config.isDecommissionedVault(a)) assert(!_registered(a) && !config.isDecommissioningVault(a));
    }

    /// @dev CFG-07: across two arbitrary life-cycle steps, with factories that register each new vault once (the
    ///      added address is fresh: not registered, not decommissioning, not decommissioned), no vault is in both
    ///      type sets, every vault being decommissioned is still registered, and a decommissioned vault is neither
    ///      registered nor in progress. Checked on both initial vaults and on the symbolic vault `v`.
    function check_CFG_07_registryConsistency(uint8 k1, uint8 k2, uint256 x1, uint256 x2, address v) public {
        hevm.assume(k1 < 6 && k2 < 6 && v != address(0));
        hevm.assume(v != address(vault0) && v != address(vault1));
        _as(OWNER, abi.encodeCall(OrionConfig.setEncryptedVaultFactory, (ENC_FACTORY)));
        _step3(k1, x1, v);
        _step3(k2, x2, v);
    }

    function _step3(uint8 kind, uint256 x, address v) internal {
        if (kind <= 1)
            hevm.assume(!_registered(v) && !config.isDecommissioningVault(v) && !config.isDecommissionedVault(v));
        bool wasInProgress = config.isDecommissioningVault(
            x % 3 == 0 ? address(vault0) : (x % 3 == 1 ? address(vault1) : v)
        );
        address target = x % 3 == 0 ? address(vault0) : (x % 3 == 1 ? address(vault1) : v);
        bool wasRegistered = _registered(target);
        _step(kind, x, v);
        if (kind == 4 && wasInProgress && wasRegistered) {
            // completeVaultDecommissioning is atomic: registered and in progress -> decommissioned only
            assert(
                config.isDecommissionedVault(target) && !_registered(target) && !config.isDecommissioningVault(target)
            );
        }
        _consistent(address(vault0));
        _consistent(address(vault1));
        _consistent(v);
    }

    /* ------------------------------- CFG-09 ------------------------------- */

    /// @dev CFG-09: removeWhitelistedAsset only queues the asset (it stays whitelisted); only the orchestrator's
    ///      completeAssetsRemoval drops it, and an asset in the failedTokens argument stays whitelisted and queued.
    function check_CFG_09_twoStepRemoval(uint8 failedSet, bool twice) public {
        hevm.assume(failedSet < 4);
        _as(OWNER, abi.encodeCall(OrionConfig.removeWhitelistedAsset, (address(assetB))));
        if (twice) _as(OWNER, abi.encodeCall(OrionConfig.removeWhitelistedAsset, (address(assetB))));
        _as(OWNER, abi.encodeCall(OrionConfig.removeWhitelistedAsset, (address(assetC))));
        assert(config.isWhitelisted(address(assetB)) && config.isWhitelisted(address(assetC)));
        assert(config.decommissioningAssets().length == 2);

        address[] memory failed;
        if (failedSet == 0) {
            failed = new address[](0);
        } else if (failedSet == 1) {
            failed = new address[](1);
            failed[0] = address(assetB);
        } else if (failedSet == 2) {
            failed = new address[](1);
            failed[0] = address(assetC);
        } else {
            failed = new address[](2);
            failed[0] = address(assetB);
            failed[1] = address(assetC);
        }
        assert(_as(address(lo), abi.encodeCall(OrionConfig.completeAssetsRemoval, (failed))));

        bool keepB = failedSet == 1 || failedSet == 3;
        bool keepC = failedSet == 2 || failedSet == 3;
        assert(config.isWhitelisted(address(assetB)) == keepB);
        assert(config.isWhitelisted(address(assetC)) == keepC);
        assert(_inList(config.decommissioningAssets(), address(assetB)) == keepB);
        assert(_inList(config.decommissioningAssets(), address(assetC)) == keepC);
        assert(config.decommissioningAssets().length == (keepB ? 1 : 0) + (keepC ? 1 : 0));
        assert(config.isWhitelisted(address(underlying)));
    }

    /* ------------------------------- CFG-10 ------------------------------- */

    /// @dev CFG-10: removeWhitelistedManager(m) in Idle succeeds exactly for the owner and a whitelisted m; afterwards
    ///      m is not whitelisted, every registered vault managed by m is in progress and flagged decommissioning, and
    ///      the vaults of other managers are untouched.
    function check_CFG_10_removeManagerAtomic(uint8 pick, address other) public {
        hevm.assume(pick < 3 && other != address(0));
        address v2 = _withSecondManager();
        address m = pick == 0 ? OWNER : (pick == 1 ? M2 : other);
        bool wasListed = config.isWhitelistedManager(m);
        assert(_as(OWNER, abi.encodeCall(OrionConfig.removeWhitelistedManager, (m))) == wasListed);
        address[3] memory vs = [address(vault0), address(vault1), v2];
        for (uint256 i = 0; i < 3; ++i) {
            bool managed = wasListed && VaultLike(vs[i]).manager() == m;
            assert(config.isDecommissioningVault(vs[i]) == managed);
            assert(VaultLike(vs[i]).isDecommissioning() == managed);
            assert(config.isOrionVault(vs[i]));
        }
        if (wasListed) assert(!config.isWhitelistedManager(m));
        assert(_as(OWNER, abi.encodeCall(OrionConfig.removeWhitelistedManager, (m))) == false);
    }

    /* ------------------------------- CFG-11 ------------------------------- */

    /// @dev CFG-11: removeOrionVault(v) succeeds exactly when the system is Idle, v is registered and the caller is the
    ///      owner or v's manager; it only marks the vault (it stays registered, is in progress and flagged).
    function check_CFG_11_removeOrionVault(uint8 phase, uint8 pick, address caller, address any) public {
        hevm.assume(phase < 5 && pick < 4 && caller != address(0));
        address v2 = _withSecondManager();
        address v = pick == 0 ? address(vault0) : (pick == 1 ? address(vault1) : (pick == 2 ? v2 : any));
        _driveTo(phase);
        bool registered = config.isOrionVault(v);
        address manager = registered ? VaultLike(v).manager() : address(0);
        bool ok = _as(caller, abi.encodeCall(OrionConfig.removeOrionVault, (v)));
        assert(ok == (phase == 0 && registered && (caller == OWNER || caller == manager)));
        if (ok) {
            assert(config.isOrionVault(v) && config.isDecommissioningVault(v) && VaultLike(v).isDecommissioning());
            assert(!config.isDecommissionedVault(v));
        }
    }

    /* ------------------------------- CFG-12 ------------------------------- */

    /// @dev One arbitrary call from a state with the given owner and pending owner; the rule that every change of the
    ///      owner or of the pending owner must satisfy.
    function _ownershipStep(address caller, bytes memory data) internal {
        address ownerBefore = config.owner();
        address pendingBefore = config.pendingOwner();
        bytes4 sel = bytes4(data);
        _as(caller, data);
        address ownerAfter = config.owner();
        address pendingAfter = config.pendingOwner();
        if (ownerAfter != ownerBefore) {
            bool accepted =
                sel == bytes4(keccak256("acceptOwnership()")) && caller == pendingBefore && ownerAfter == pendingBefore;
            bool renounced =
                sel == bytes4(keccak256("renounceOwnership()")) && caller == ownerBefore && ownerAfter == address(0);
            assert(accepted || renounced);
            assert(pendingAfter == address(0));
        }
        if (pendingAfter != pendingBefore) {
            bool nominated = caller == ownerBefore && sel == bytes4(keccak256("transferOwnership(address)"));
            bool accepted =
                caller == pendingBefore && sel == bytes4(keccak256("acceptOwnership()")) && pendingAfter == address(0);
            bool renounced =
                caller == ownerBefore && sel == bytes4(keccak256("renounceOwnership()")) && pendingAfter == address(0);
            assert(nominated || accepted || renounced);
        }
        if (sel == bytes4(keccak256("transferOwnership(address)"))) assert(ownerAfter == ownerBefore);
    }

    /// @dev CFG-12: from every reachable (owner, pending owner) pair, one arbitrary call (any selector and caller)
    ///      changes the owner only through acceptOwnership by the pending owner or renounceOwnership by the owner, and
    ///      changes the pending owner only through transferOwnership by the owner (or clears it through accept or renounce). The pair is made symbolic through the
    ///      real calls: the owner nominates `o`, `o` accepts, `o` nominates `p`. Every reachable state has this form, so
    ///      this is the induction step for any sequence of calls.
    function check_CFG_12_twoStepOwnership(address o, address p, address caller, uint8 mode) public {
        hevm.assume(o != address(0) && caller != address(0) && mode < 2);
        _as(OWNER, abi.encodeWithSignature("transferOwnership(address)", o));
        assert(config.owner() == OWNER && config.pendingOwner() == o);
        assert(_as(o, abi.encodeWithSignature("acceptOwnership()")));
        assert(config.owner() == o && config.pendingOwner() == address(0));
        if (mode == 1) {
            assert(_as(o, abi.encodeWithSignature("transferOwnership(address)", p)));
            assert(config.pendingOwner() == p && config.owner() == o);
        }
        bytes memory data = svm.createCalldata("OrionConfig");
        hevm.assume(bytes4(data) != config.upgradeToAndCall.selector); // replaces the logic: UPG-02
        _ownershipStep(caller, data);
    }

    /// @dev Non-vacuity of CFG-12: the nominated owner can take over.
    function check_CFG_12_control_acceptSucceeds(address nominee) public {
        hevm.assume(nominee != address(0) && nominee != OWNER);
        _as(OWNER, abi.encodeWithSignature("transferOwnership(address)", nominee));
        assert(config.owner() == OWNER);
        assert(_as(nominee, abi.encodeWithSignature("acceptOwnership()")));
        assert(config.owner() == nominee);
    }
}
