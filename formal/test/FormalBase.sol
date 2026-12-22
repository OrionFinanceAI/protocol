// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { BeaconProxy } from "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import { UpgradeableBeacon } from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";

import { OrionConfig } from "../../contracts/OrionConfig.sol";
import { PriceAdapterRegistry } from "../../contracts/PriceAdapterRegistry.sol";
import { LiquidityOrchestrator } from "../../contracts/LiquidityOrchestrator.sol";
import { TransparentVaultFactory } from "../../contracts/factories/TransparentVaultFactory.sol";
import { OrionTransparentVault } from "../../contracts/vaults/OrionTransparentVault.sol";

import { MockUnderlyingAsset } from "../../contracts/test/MockUnderlyingAsset.sol";
import { MockBlacklistUnderlying } from "../../contracts/test/MockBlacklistUnderlying.sol";
import { MockPriceAdapter } from "../../contracts/test/MockPriceAdapter.sol";
import { MockExecutionAdapter } from "../../contracts/test/MockExecutionAdapter.sol";

/// @dev Halmos symbolic-execution cheatcodes (see https://github.com/a16z/halmos-cheatcodes).
///      Declared locally so that no forge-std / git submodule dependency is needed.
interface SVM {
    function createAddress(string calldata name) external returns (address);
    function createUint256(string calldata name) external returns (uint256);
    function createBool(string calldata name) external returns (bool);
    function createBytes(uint256 length, string calldata name) external returns (bytes memory);
    function createCalldata(string calldata contractName) external returns (bytes memory);
}

interface HEVM {
    function prank(address caller) external;
    function startPrank(address caller) external;
    function stopPrank() external;
    function assume(bool condition) external;
    function warp(uint256 newTimestamp) external;
    function load(address target, bytes32 slot) external view returns (bytes32);
}

/// @notice Deploys the full upgradeable protocol exactly as `test/helpers/deployUpgradeable.ts`:
///         implementation -> ERC1967Proxy(impl, initData) for OrionConfig / PriceAdapterRegistry /
///         LiquidityOrchestrator / TransparentVaultFactory, and BeaconProxy for vaults.
///         Result: 1 config, 1 LO, 2 transparent vaults, 2 whitelisted assets (underlying + assetB).
abstract contract FormalBase {
    SVM internal constant svm = SVM(address(uint160(uint256(keccak256("svm cheat code")))));
    HEVM internal constant hevm = HEVM(address(uint160(uint256(keccak256("hevm cheat code")))));

    address internal constant OWNER = address(0xA11CE);
    address internal constant AUTOMATION = address(0xA070);
    address internal constant STRATEGIST = address(0x57A7);
    bytes32 internal constant VKEY = bytes32(uint256(1));

    MockBlacklistUnderlying internal underlying; // asset #1 (6 decimals); behaves as a plain ERC-20 until denylisted
    MockUnderlyingAsset internal assetB; // asset #2 (18 decimals)
    OrionConfig internal config;
    PriceAdapterRegistry internal registry;
    LiquidityOrchestrator internal lo;
    TransparentVaultFactory internal factory;
    UpgradeableBeacon internal beacon;
    OrionTransparentVault internal vault0;
    OrionTransparentVault internal vault1;

    /// @dev Number of vaults created by `_deployProtocol` (0..2); a harness overrides it to start from an empty registry.
    function _vaultCount() internal pure virtual returns (uint256) {
        return 2;
    }

    function _deployProtocol() internal {
        underlying = new MockBlacklistUnderlying(6);
        assetB = new MockUnderlyingAsset(18);

        // OrionConfig (UUPS proxy). The implementation constructor calls _disableInitializers(),
        // so the proxy MUST be deployed with initData; initializing the impl directly reverts.
        address configImpl = address(new OrionConfig());
        config = OrionConfig(
            address(new ERC1967Proxy(configImpl, abi.encodeCall(OrionConfig.initialize, (OWNER, address(underlying)))))
        );

        address registryImpl = address(new PriceAdapterRegistry());
        registry = PriceAdapterRegistry(
            address(new ERC1967Proxy(registryImpl, abi.encodeCall(PriceAdapterRegistry.initialize, (address(config)))))
        );

        // LiquidityOrchestrator: verifier is only stored (not called) until performUpkeep reaches
        // proof verification, so any non-zero address is enough for the skeleton harness.
        address loImpl = address(new LiquidityOrchestrator());
        lo = LiquidityOrchestrator(
            address(
                new ERC1967Proxy(
                    loImpl,
                    abi.encodeCall(
                        LiquidityOrchestrator.initialize,
                        (address(config), AUTOMATION, address(0x5B1), VKEY)
                    )
                )
            )
        );

        address vaultImpl = address(new OrionTransparentVault());
        beacon = new UpgradeableBeacon(vaultImpl, OWNER);
        address factoryImpl = address(new TransparentVaultFactory());
        factory = TransparentVaultFactory(
            address(
                new ERC1967Proxy(
                    factoryImpl,
                    abi.encodeCall(TransparentVaultFactory.initialize, (address(config), address(beacon)))
                )
            )
        );

        // Wire config (owner-only, one-shot setters; order matters: LO + registry before assets).
        hevm.prank(OWNER);
        config.setPriceAdapterRegistry(address(registry));
        hevm.prank(OWNER);
        config.setLiquidityOrchestrator(address(lo));
        hevm.prank(OWNER);
        config.setVaultFactory(address(factory));
        hevm.prank(OWNER);
        config.setMaxOrionVaults(2);

        // Second asset (underlying is auto-whitelisted in OrionConfig.initialize).
        MockPriceAdapter pa = new MockPriceAdapter();
        MockExecutionAdapter ea = new MockExecutionAdapter();
        hevm.prank(OWNER);
        config.addWhitelistedAsset(address(assetB), address(pa), address(ea));

        // Vaults, created by the (whitelisted) owner-as-manager through the factory -> BeaconProxy.
        if (_vaultCount() > 0) {
            hevm.prank(OWNER);
            vault0 = OrionTransparentVault(
                factory.createVault(STRATEGIST, "Vault0", "V0", 0, 0, 0, address(0), address(0), address(0))
            );
        }
        if (_vaultCount() > 1) {
            hevm.prank(OWNER);
            vault1 = OrionTransparentVault(
                factory.createVault(STRATEGIST, "Vault1", "V1", 0, 0, 0, address(0), address(0), address(0))
            );
        }
    }
}
