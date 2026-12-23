// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { LoBase } from "./LoBase.sol";
import { OrionConfig } from "../../contracts/OrionConfig.sol";
import { ErrorsLib } from "../../contracts/libraries/ErrorsLib.sol";
import { EventsLib } from "../../contracts/libraries/EventsLib.sol";

/// @notice Access-control, configuration and registry proofs (#301). Callers are never address(0): no key controls it,
///         and OrionConfig's `guardian` is address(0) until it is set.
contract CfgHalmosTest is LoBase {
    function _selector(bytes memory ret) internal pure returns (bytes4 sel) {
        if (ret.length >= 4) {
            assembly {
                sel := mload(add(ret, 32))
            }
        }
    }

    /* ------------------------------ CFG-05 ------------------------------ */

    /// @dev A configuration that has not been wired yet (initialised, owner OWNER).
    function _bareConfig() internal returns (OrionConfig c) {
        address impl = address(new OrionConfig());
        c = OrionConfig(
            address(new ERC1967Proxy(impl, abi.encodeCall(OrionConfig.initialize, (OWNER, address(underlying)))))
        );
    }

    function _wireData(uint8 which, address a) internal pure returns (bytes memory data) {
        if (which == 0) data = abi.encodeCall(OrionConfig.setLiquidityOrchestrator, (a));
        else if (which == 1) data = abi.encodeCall(OrionConfig.setVaultFactory, (a));
        else if (which == 2) data = abi.encodeCall(OrionConfig.setEncryptedVaultFactory, (a));
        else data = abi.encodeCall(OrionConfig.setPriceAdapterRegistry, (a));
    }

    function _wire(OrionConfig c, uint8 which, address a) internal returns (bool ok, bytes memory ret) {
        bytes memory data = _wireData(which, a);
        hevm.prank(OWNER);
        (ok, ret) = address(c).call(data);
    }

    function _wired(OrionConfig c, uint8 which) internal view returns (address) {
        if (which == 0) return c.liquidityOrchestrator();
        if (which == 1) return c.transparentVaultFactory();
        if (which == 2) return c.encryptedVaultFactory();
        return c.priceAdapterRegistry();
    }

    /// @dev CFG-05: from an unwired configuration, the first call with a non-zero address (and, for the two factory
    ///      setters, in Idle) succeeds and stores it; a call with address(0) never succeeds; after a success no later
    ///      call succeeds or changes the stored address. In Idle the second call reverts with AlreadyRegistered
    ///      (ZeroAddress for address(0)); for the two factory setters the Idle check comes first, so outside Idle
    ///      they revert with SystemNotIdle.
    function check_CFG_05_wiringOnce(uint8 which, uint8 phase, address a, address b) public {
        hevm.assume(which < 4 && phase < 5);
        OrionConfig c = _bareConfig();
        if (which != 0) {
            hevm.prank(OWNER);
            c.setLiquidityOrchestrator(address(lo));
        }
        _driveTo(phase);
        bool idleGate = (which == 1 || which == 2) && phase != 0;

        (bool ok1, bytes memory r1) = _wire(c, which, a);
        assert(ok1 == (a != address(0) && !idleGate));
        assert(_wired(c, which) == (ok1 ? a : address(0)));
        if (!ok1) {
            bytes4 expect = idleGate ? ErrorsLib.SystemNotIdle.selector : ErrorsLib.ZeroAddress.selector;
            assert(_selector(r1) == expect);
        }

        address before = _wired(c, which);
        (bool ok2, bytes memory r2) = _wire(c, which, b);
        if (ok1) {
            assert(!ok2);
            assert(_wired(c, which) == before);
            bytes4 expect2 =
                idleGate
                    ? ErrorsLib.SystemNotIdle.selector
                    : (b == address(0) ? ErrorsLib.ZeroAddress.selector : ErrorsLib.AlreadyRegistered.selector);
            assert(_selector(r2) == expect2);
        }
    }

    /// @dev CFG-05, first-call authorisation: on an unwired configuration (Idle) a non-owner call of each wiring setter
    ///      with a valid non-zero address reverts and wires nothing; the owner's call from the same state succeeds.
    function check_CFG_05_wiringOwnerOnly(uint8 which, address caller, address a) public {
        hevm.assume(which < 4 && caller != OWNER && caller != address(0) && a != address(0));
        OrionConfig c = _bareConfig();
        if (which != 0) {
            hevm.prank(OWNER);
            c.setLiquidityOrchestrator(address(lo));
        }
        hevm.prank(caller);
        (bool ok, ) = address(c).call(_wireData(which, a));
        assert(!ok);
        assert(_wired(c, which) == address(0));
        (ok, ) = _wire(c, which, a);
        assert(ok && _wired(c, which) == a);
    }

    /// @dev CFG-05 on the wired deployment: whatever the caller and the phase, none of the four setters changes
    ///      anything that was already set (the three set by deployment: orchestrator, vault factory, registry).
    function check_CFG_05_deployedWiringImmutable(uint8 which, uint8 phase, address caller, address a) public {
        hevm.assume(which != 2 && which < 4 && phase < 5 && caller != address(0));
        _driveTo(phase);
        address before = _wired(config, which);
        bytes memory data;
        if (which == 0) data = abi.encodeCall(OrionConfig.setLiquidityOrchestrator, (a));
        else if (which == 1) data = abi.encodeCall(OrionConfig.setVaultFactory, (a));
        else data = abi.encodeCall(OrionConfig.setPriceAdapterRegistry, (a));
        hevm.prank(caller);
        (bool ok, ) = address(config).call(data);
        assert(!ok);
        assert(_wired(config, which) == before && before != address(0));
    }

    /* ------------------------------ CFG-08 ------------------------------ */

    function _underlyingStillWhitelisted() internal view {
        assert(config.isWhitelisted(address(underlying)));
        address[] memory d = config.decommissioningAssets();
        for (uint256 i = 0; i < d.length; ++i) assert(d[i] != address(underlying));
    }

    function _anyConfigCall(address caller) internal {
        bytes memory data = svm.createCalldata("OrionConfig");
        hevm.assume(bytes4(data) != config.upgradeToAndCall.selector);
        hevm.prank(caller);
        (bool ok, ) = address(config).call(data);
        ok;
    }

    /// @dev CFG-08: from each of five states (no queued asset; B queued; B and C queued; B queued then removed; B and C
    ///      queued, B removed) the underlying is still whitelisted and still not in the decommissioning list after one
    ///      arbitrary call (any selector, any caller, owner and orchestrator included, in every phase).
    ///      `upgradeToAndCall` is excluded (UPG-02). The step is inductive because the only writers of the whitelist
    ///      (`removeWhitelistedAsset`, `completeAssetsRemoval`) act on assets that `removeWhitelistedAsset` accepted into
    ///      the queue, and it rejects the underlying.
    function check_CFG_08_underlyingStaysWhitelisted(uint8 phase, uint8 start, address caller) public {
        hevm.assume(phase < 5 && start < 5 && caller != address(0));
        if (start == 1 || start == 2 || start == 4) {
            hevm.prank(OWNER);
            config.removeWhitelistedAsset(address(assetB));
        }
        if (start == 2 || start == 4) {
            hevm.prank(OWNER);
            config.removeWhitelistedAsset(address(assetC));
        }
        if (start == 3) {
            hevm.prank(OWNER);
            config.removeWhitelistedAsset(address(assetB));
            hevm.prank(address(lo));
            config.completeAssetsRemoval(new address[](0));
        }
        if (start == 4) {
            address[] memory failedC = new address[](1);
            failedC[0] = address(assetC);
            hevm.prank(address(lo));
            config.completeAssetsRemoval(failedC);
        }
        _driveTo(phase);
        _underlyingStillWhitelisted();
        _anyConfigCall(caller);
        _underlyingStillWhitelisted();
    }

    /// @dev CFG-08: removeWhitelistedAsset(underlying) reverts for the owner in Idle (the only caller that can pass the
    ///      other checks) and for everyone else.
    function check_CFG_08_removeUnderlyingReverts(address caller) public {
        hevm.assume(caller != address(0));
        hevm.prank(caller);
        (bool ok, ) = address(config).call(abi.encodeCall(OrionConfig.removeWhitelistedAsset, (address(underlying))));
        assert(!ok);
        hevm.prank(OWNER);
        (ok, ) = address(config).call(abi.encodeCall(OrionConfig.removeWhitelistedAsset, (address(underlying))));
        assert(!ok);
        _underlyingStillWhitelisted();
    }

    /* --------------------- roles: CFG-01..04, CFG-13 --------------------- */

    address internal constant GUARDIAN = address(0x6A2D);
    address internal constant ENC_FACTORY = address(0xEF);

    /// @dev Wire a guardian and an encrypted-vault factory so that every role of the configuration is held by someone.
    function _allRoles() internal {
        hevm.prank(OWNER);
        config.setGuardian(GUARDIAN);
        hevm.prank(OWNER);
        config.setEncryptedVaultFactory(ENC_FACTORY);
    }

    function _ownerOnly(bytes4 s) internal pure returns (bool) {
        return
            s == OrionConfig.updateProtocolFees.selector ||
            s == OrionConfig.setLiquidityOrchestrator.selector ||
            s == OrionConfig.setVaultFactory.selector ||
            s == OrionConfig.setEncryptedVaultFactory.selector ||
            s == OrionConfig.setPriceAdapterRegistry.selector ||
            s == OrionConfig.setProtocolRiskFreeRate.selector ||
            s == OrionConfig.setFeeChangeCooldownDuration.selector ||
            s == OrionConfig.setMaxFulfillBatchSize.selector ||
            s == OrionConfig.setGuardian.selector ||
            s == OrionConfig.setHpkePublicKey.selector ||
            s == OrionConfig.addWhitelistedAsset.selector ||
            s == OrionConfig.removeWhitelistedAsset.selector ||
            s == OrionConfig.removeWhitelistedManager.selector ||
            s == OrionConfig.setMaxOrionVaults.selector;
    }

    function _idleGated(bytes4 s) internal pure returns (bool) {
        return
            s == OrionConfig.updateProtocolFees.selector ||
            s == OrionConfig.setProtocolRiskFreeRate.selector ||
            s == OrionConfig.setMinDepositAmount.selector ||
            s == OrionConfig.setMinRedeemAmount.selector ||
            s == OrionConfig.setFeeChangeCooldownDuration.selector ||
            s == OrionConfig.setMaxFulfillBatchSize.selector ||
            s == OrionConfig.setVaultFactory.selector ||
            s == OrionConfig.setEncryptedVaultFactory.selector ||
            s == OrionConfig.addWhitelistedAsset.selector ||
            s == OrionConfig.removeWhitelistedAsset.selector ||
            s == OrionConfig.removeWhitelistedManager.selector ||
            s == OrionConfig.removeOrionVault.selector;
    }

    function _call(address caller, bytes memory data) internal returns (bool ok) {
        hevm.prank(caller);
        (ok, ) = address(config).call(data);
    }

    /// @dev CFG-01 and CFG-02: each onlyOwner entrypoint reverts for every caller other than owner(), whatever the
    ///      arguments, in every phase and with every other role (guardian, orchestrator, both factories) held.
    function check_CFG_02_ownerOnlyEntrypoints(uint8 phase, address caller) public {
        hevm.assume(phase < 5 && caller != OWNER && caller != address(0));
        _allRoles();
        _driveTo(phase);
        bytes memory data = svm.createCalldata("OrionConfig");
        hevm.assume(_ownerOnly(bytes4(data)));
        assert(!_call(caller, data));
    }

    /// @dev Non-vacuity of CFG-02: the owner does get through (a parameter setter in Idle).
    function check_CFG_02_control_ownerSucceeds(uint256 size) public {
        hevm.assume(size != 0);
        assert(_call(OWNER, abi.encodeCall(OrionConfig.setMaxFulfillBatchSize, (size))));
        assert(config.maxFulfillBatchSize() == size);
    }

    /// @dev CFG-03: setMinDepositAmount, setMinRedeemAmount and addWhitelistedManager revert for every caller other
    ///      than the owner and the guardian.
    function check_CFG_03_ownerOrGuardianOnly(uint8 phase, address caller) public {
        hevm.assume(phase < 5 && caller != OWNER && caller != GUARDIAN && caller != address(0));
        _allRoles();
        _driveTo(phase);
        bytes memory data = svm.createCalldata("OrionConfig");
        bytes4 sel = bytes4(data);
        hevm.assume(
            sel == OrionConfig.setMinDepositAmount.selector ||
                sel == OrionConfig.setMinRedeemAmount.selector ||
                sel == OrionConfig.addWhitelistedManager.selector
        );
        assert(!_call(caller, data));
    }

    /// @dev Non-vacuity of CFG-03: the guardian can call all three in Idle.
    function check_CFG_03_control_guardianSucceeds(uint256 amount, address manager) public {
        hevm.assume(amount != 0 && !config.isWhitelistedManager(manager));
        _allRoles();
        assert(_call(GUARDIAN, abi.encodeCall(OrionConfig.setMinDepositAmount, (amount))));
        assert(_call(GUARDIAN, abi.encodeCall(OrionConfig.setMinRedeemAmount, (amount))));
        assert(_call(GUARDIAN, abi.encodeCall(OrionConfig.addWhitelistedManager, (manager))));
        assert(config.minDepositAmount() == amount && config.isWhitelistedManager(manager));
    }

    /// @dev CFG-04: outside Idle every parameter setter that carries the idle check reverts, for every caller and
    ///      every argument.
    function check_CFG_04_idleGate(uint8 phase, address caller) public {
        hevm.assume(phase >= 1 && phase < 5);
        _allRoles();
        _driveTo(phase);
        assert(uint8(lo.currentPhase()) == phase);
        bytes memory data = svm.createCalldata("OrionConfig");
        hevm.assume(_idleGated(bytes4(data)));
        assert(!_call(caller, data));
    }

    /// @dev CFG-13: addOrionVault reverts for every caller that is neither registered factory, in every phase (the cap
    ///      leaves room for the vault, so the revert is the gate's).
    function check_CFG_13_addOrionVaultGated(uint8 phase, address caller, address vault, bool encrypted) public {
        hevm.assume(phase < 5 && caller != address(factory) && caller != ENC_FACTORY);
        hevm.assume(vault != address(0) && !config.isOrionVault(vault));
        _allRoles();
        hevm.prank(OWNER);
        config.setMaxOrionVaults(3); // room for one more, so that only the gate can make the call revert
        _driveTo(phase);
        assert(
            !_call(
                caller,
                abi.encodeCall(
                    OrionConfig.addOrionVault,
                    (vault, encrypted ? EventsLib.VaultType.Encrypted : EventsLib.VaultType.Transparent)
                )
            )
        );
    }

    /// @dev CFG-13: completeVaultDecommissioning and completeAssetsRemoval revert for every caller other than the
    ///      registered orchestrator, in every phase, with a vault in the decommissioning list and an asset queued for
    ///      removal (both queued in Idle, then the epoch is driven to `phase`).
    function check_CFG_13_lifecycleCallbacksGated(uint8 phase, address caller, bool vaultCall) public {
        hevm.assume(phase < 5 && caller != address(lo));
        _allRoles();
        hevm.prank(OWNER);
        config.removeOrionVault(address(vault0));
        hevm.prank(OWNER);
        config.removeWhitelistedAsset(address(assetB));
        _driveTo(phase);
        bytes memory data =
            vaultCall
                ? abi.encodeCall(OrionConfig.completeVaultDecommissioning, (address(vault0)))
                : abi.encodeCall(OrionConfig.completeAssetsRemoval, (new address[](0)));
        assert(!_call(caller, data));
        assert(config.isDecommissioningVault(address(vault0)) && config.decommissioningAssets().length == 1);
    }

    /// @dev Non-vacuity of CFG-13: the factory and the orchestrator get through.
    function check_CFG_13_control_rolesSucceed(address newVault) public {
        hevm.assume(newVault != address(0) && !config.isOrionVault(newVault) && newVault != address(vault0));
        hevm.assume(newVault != address(vault1));
        hevm.prank(OWNER);
        config.setMaxOrionVaults(3);
        assert(
            _call(
                address(factory),
                abi.encodeCall(OrionConfig.addOrionVault, (newVault, EventsLib.VaultType.Transparent))
            )
        );
        assert(config.isOrionVault(newVault));
        hevm.prank(OWNER);
        config.removeOrionVault(address(vault0));
        assert(_call(address(lo), abi.encodeCall(OrionConfig.completeVaultDecommissioning, (address(vault0)))));
        assert(config.isDecommissionedVault(address(vault0)) && !config.isOrionVault(address(vault0)));
    }

    function _cfgScalars() internal view returns (bytes32) {
        (uint16 nf, uint16 rf) = config.activeProtocolFees();
        return
            keccak256(
                abi.encode(
                    config.owner(),
                    config.pendingOwner(),
                    config.guardian(),
                    config.liquidityOrchestrator(),
                    config.transparentVaultFactory(),
                    config.encryptedVaultFactory(),
                    config.priceAdapterRegistry(),
                    config.upgradeTimelock()
                )
            ) ^
            keccak256(
                abi.encode(
                    config.riskFreeRate(),
                    config.minDepositAmount(),
                    config.minRedeemAmount(),
                    config.feeChangeCooldownDuration(),
                    config.maxFulfillBatchSize(),
                    config.maxOrionVaults(),
                    config.newProtocolFeeRatesTimestamp(),
                    config.hpkePublicKey(),
                    nf,
                    rf
                )
            );
    }

    function _cfgSets() internal view returns (bytes32) {
        return
            keccak256(
                abi.encode(
                    config.getAllWhitelistedAssets(),
                    config.getAllOrionManagers(),
                    config.getAllOrionVaults(EventsLib.VaultType.Transparent),
                    config.getAllOrionVaults(EventsLib.VaultType.Encrypted),
                    config.getAllDecommissionedVaults(),
                    config.decommissioningAssets(),
                    config.isDecommissioningVault(address(vault0)),
                    config.isDecommissioningVault(address(vault1))
                )
            );
    }

    /// @dev CFG-02, parametric over every selector: a caller with no role (not the owner, guardian, orchestrator,
    ///      either factory, nor a vault manager) leaves every piece of the configuration's state unchanged, whatever
    ///      the function and arguments, in every phase.
    function check_CFG_02_unprivilegedCallerChangesNothing(uint8 phase, address caller) public {
        hevm.assume(phase < 5 && caller != address(0) && caller != OWNER && caller != GUARDIAN);
        hevm.assume(caller != address(lo) && caller != address(factory) && caller != ENC_FACTORY);
        _allRoles();
        _driveTo(phase);
        bytes32 a = _cfgScalars();
        bytes32 b = _cfgSets();
        bytes memory data = svm.createCalldata("OrionConfig");
        _call(caller, data);
        assert(_cfgScalars() == a && _cfgSets() == b);
    }
}
