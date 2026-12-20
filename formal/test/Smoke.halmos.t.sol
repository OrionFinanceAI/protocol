// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import { FormalBase } from "./FormalBase.sol";
import { EventsLib } from "../../contracts/libraries/EventsLib.sol";
import { OrionConfig } from "../../contracts/OrionConfig.sol";

/// @notice Feasibility smoke test for Halmos on the core contracts (issue #297). No real properties.
contract SmokeHalmosTest is FormalBase {
    function setUp() public {
        _deployProtocol();
    }

    /// @dev Sanity: the harness really has 2 vaults + 2 whitelisted assets wired to one LO.
    function check_harnessShape() public view {
        assert(config.liquidityOrchestrator() == address(lo));
        assert(config.getAllOrionVaults(EventsLib.VaultType.Transparent).length == 2);
        assert(config.isWhitelisted(address(underlying)));
        assert(config.isWhitelisted(address(assetB)));
        assert(config.getAllWhitelistedAssets().length == 2);
        assert(address(vault0.config()) == address(config) && address(vault1.config()) == address(config));
    }

    /// @dev Access control: no caller other than the owner can change a protocol parameter.
    function check_CFG_01_setMaxFulfillBatchSize_onlyOwner(uint256 newSize) public {
        address caller = svm.createAddress("caller");
        hevm.assume(caller != OWNER);

        hevm.prank(caller);
        (bool ok, ) = address(config).call(abi.encodeCall(OrionConfig.setMaxFulfillBatchSize, (newSize)));
        assert(!ok);
    }

    /// @dev Non-vacuity control: the owner CAN call it, so the check above is not trivially true.
    function check_CFG_01_control_ownerSucceeds(uint256 newSize) public {
        hevm.assume(newSize != 0);
        hevm.prank(OWNER);
        config.setMaxFulfillBatchSize(newSize);
        assert(config.maxFulfillBatchSize() == newSize);
    }
}
