// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { LoBase, FormalPriceAdapter } from "./LoBase.sol";
import { OrionConfig } from "../../contracts/OrionConfig.sol";
import { PriceAdapterRegistry } from "../../contracts/PriceAdapterRegistry.sol";
import { LiquidityOrchestrator } from "../../contracts/LiquidityOrchestrator.sol";
import { TransparentVaultFactory } from "../../contracts/factories/TransparentVaultFactory.sol";
import { EncryptedVaultFactory } from "../../contracts/factories/EncryptedVaultFactory.sol";
import { OrionTransparentVault } from "../../contracts/vaults/OrionTransparentVault.sol";

interface UupsLike {
    function setUpgradeTimelock(address) external;
    function upgradeTimelock() external view returns (address);
    function upgradeToAndCall(address, bytes calldata) external payable;
}

/// @notice Upgrade-path, initialiser and registry-binding proofs (#301): UPG-01, UPG-02, UPG-03, REG-01. The five UUPS
///         contracts are the configuration, the price adapter registry, the orchestrator and both vault factories.
///         Callers are never address(0).
contract UpgHalmosTest is LoBase {
    bytes32 internal constant IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    EncryptedVaultFactory internal encFactory;

    function setUp() public override {
        super.setUp();
        address impl = address(new EncryptedVaultFactory());
        encFactory = EncryptedVaultFactory(
            address(
                new ERC1967Proxy(
                    impl,
                    abi.encodeCall(EncryptedVaultFactory.initialize, (address(config), address(beacon)))
                )
            )
        );
    }

    function _proxy(uint8 which) internal view returns (address) {
        if (which == 0) return address(config);
        if (which == 1) return address(registry);
        if (which == 2) return address(lo);
        if (which == 3) return address(factory);
        return address(encFactory);
    }

    function _freshImpl(uint8 which) internal returns (address) {
        if (which == 0) return address(new OrionConfig());
        if (which == 1) return address(new PriceAdapterRegistry());
        if (which == 2) return address(new LiquidityOrchestrator());
        if (which == 3) return address(new TransparentVaultFactory());
        return address(new EncryptedVaultFactory());
    }

    function _impl(address proxy) internal view returns (address) {
        return address(uint160(uint256(hevm.load(proxy, IMPL_SLOT))));
    }

    function _setTimelock(address target, address caller, address t) internal returns (bool ok) {
        hevm.prank(caller);
        (ok, ) = target.call(abi.encodeCall(UupsLike.setUpgradeTimelock, (t)));
    }

    /// @dev UPG-01: on each of the five contracts the timelock setter follows the rule at every step of a two-step
    ///      sequence of arbitrary callers and values: with no timelock only owner() succeeds, with one only that
    ///      timelock succeeds (the owner cannot bypass it), and address(0) is never accepted.
    function check_UPG_01_timelockSetter(uint8 which, address c1, address t1, address c2, address t2) public {
        hevm.assume(which < 5 && c1 != address(0) && c2 != address(0));
        address target = _proxy(which);
        assert(UupsLike(target).upgradeTimelock() == address(0));

        bool ok1 = _setTimelock(target, c1, t1);
        assert(ok1 == (c1 == OWNER && t1 != address(0)));
        address cur = ok1 ? t1 : address(0);
        assert(UupsLike(target).upgradeTimelock() == cur);

        bool ok2 = _setTimelock(target, c2, t2);
        assert(ok2 == ((cur == address(0) ? c2 == OWNER : c2 == cur) && t2 != address(0)));
        assert(UupsLike(target).upgradeTimelock() == (ok2 ? t2 : cur));
    }

    /// @dev UPG-02: upgradeToAndCall on each of the five contracts succeeds only for the active timelock when one is
    ///      set and otherwise only for owner(); on success the implementation slot holds the new implementation.
    function check_UPG_02_upgradeGate(uint8 which, address caller, address tl, bool timelocked) public {
        hevm.assume(which < 5 && caller != address(0) && tl != address(0));
        address target = _proxy(which);
        address newImpl = _freshImpl(which);
        if (timelocked) assert(_setTimelock(target, OWNER, tl));
        address before = _impl(target);

        hevm.prank(caller);
        (bool ok, ) = target.call(abi.encodeCall(UupsLike.upgradeToAndCall, (newImpl, "")));
        assert(ok == (timelocked ? caller == tl : caller == OWNER));
        assert(_impl(target) == (ok ? newImpl : before));
    }

    /// @dev UPG-03: the initialiser of an implementation contract and of an already initialised proxy never succeeds,
    ///      for any caller and arguments, on all five UUPS contracts and on the vault implementation and a vault proxy.
    function check_UPG_03_initialiserNeverRunsTwice(uint8 which, address caller, bool onProxy) public {
        hevm.assume(which < 6 && caller != address(0));
        string memory name;
        address target;
        if (which == 0) {
            name = "OrionConfig";
            target = onProxy ? address(config) : address(new OrionConfig());
        } else if (which == 1) {
            name = "PriceAdapterRegistry";
            target = onProxy ? address(registry) : address(new PriceAdapterRegistry());
        } else if (which == 2) {
            name = "LiquidityOrchestrator";
            target = onProxy ? address(lo) : address(new LiquidityOrchestrator());
        } else if (which == 3) {
            name = "TransparentVaultFactory";
            target = onProxy ? address(factory) : address(new TransparentVaultFactory());
        } else if (which == 4) {
            name = "EncryptedVaultFactory";
            target = onProxy ? address(encFactory) : address(new EncryptedVaultFactory());
        } else {
            name = "OrionTransparentVault";
            target = onProxy ? address(vault0) : address(new OrionTransparentVault());
        }
        bytes memory data = svm.createCalldata(name);
        hevm.assume(bytes4(data) == _initSelector(which));
        hevm.prank(caller);
        (bool ok, ) = target.call(data);
        assert(!ok);
    }

    function _initSelector(uint8 which) internal pure returns (bytes4) {
        if (which == 0) return OrionConfig.initialize.selector;
        if (which == 1) return PriceAdapterRegistry.initialize.selector;
        if (which == 2) return LiquidityOrchestrator.initialize.selector;
        if (which == 3) return TransparentVaultFactory.initialize.selector;
        if (which == 4) return EncryptedVaultFactory.initialize.selector;
        return OrionTransparentVault.initialize.selector;
    }

    /// @dev Non-vacuity of UPG-03: a proxy deployed without init data is initialised by the first call and by no later
    ///      call (the deployment scripts pass the init data to the proxy constructor, so no such window exists there).
    function check_UPG_03_control_firstInitSucceedsOnce(address c1, address c2, address owner2) public {
        hevm.assume(c1 != address(0) && c2 != address(0) && owner2 != address(0));
        // a read-only init call stands in for empty init data (Halmos cannot deploy an ERC1967Proxy with empty data)
        address proxy = address(
            new ERC1967Proxy(address(new OrionConfig()), abi.encodeWithSignature("pendingOwner()"))
        );
        hevm.prank(c1);
        (bool ok, ) = proxy.call(abi.encodeCall(OrionConfig.initialize, (owner2, address(underlying))));
        assert(ok);
        assert(OrionConfig(proxy).owner() == owner2);
        hevm.prank(c2);
        (ok, ) = proxy.call(abi.encodeCall(OrionConfig.initialize, (OWNER, address(underlying))));
        assert(!ok);
        assert(OrionConfig(proxy).owner() == owner2);
    }

    /* ------------------------------- REG-01 ------------------------------- */

    /// @dev REG-01: setPriceAdapter reverts for every caller other than OrionConfig and changes no adapter.
    function check_REG_01_onlyConfig(address caller, address asset, address adapter) public {
        hevm.assume(caller != address(config));
        address b0 = address(registry.adapterOf(asset));
        hevm.prank(caller);
        (bool ok, ) = address(registry).call(
            abi.encodeWithSignature("setPriceAdapter(address,address)", asset, adapter)
        );
        assert(!ok);
        assert(address(registry.adapterOf(asset)) == b0);
    }

    /// @dev REG-01 and the binding rule: outside Idle no call to the configuration, whoever makes it, changes the price
    ///      adapter or the execution adapter registered for any whitelisted asset.
    function check_REG_01_noAdapterSwapOutsideIdle(uint8 phase, address caller) public {
        hevm.assume(phase >= 1 && phase < 5 && caller != address(0));
        _driveTo(phase);
        address[3] memory assets = [address(underlying), address(assetB), address(assetC)];
        address[3] memory pa;
        address[3] memory ea;
        for (uint256 i = 0; i < 3; ++i) {
            pa[i] = address(registry.adapterOf(assets[i]));
            ea[i] = address(lo.executionAdapterOf(assets[i]));
        }
        bytes memory data = svm.createCalldata("OrionConfig");
        hevm.assume(bytes4(data) != config.upgradeToAndCall.selector); // UPG-02
        hevm.prank(caller);
        (bool ok, ) = address(config).call(data);
        ok;
        for (uint256 i = 0; i < 3; ++i) {
            assert(address(registry.adapterOf(assets[i])) == pa[i]);
            assert(address(lo.executionAdapterOf(assets[i])) == ea[i]);
        }
    }

    /// @dev Non-vacuity of the binding rule: in Idle the owner can rebind an asset's adapters through the configuration.
    function check_REG_01_control_ownerRebindsInIdle() public {
        address p = address(new FormalPriceAdapter());
        hevm.prank(OWNER);
        config.addWhitelistedAsset(address(assetB), p, address(hostile));
        assert(address(registry.adapterOf(address(assetB))) == p);
        assert(address(lo.executionAdapterOf(address(assetB))) == address(hostile));
    }
}
