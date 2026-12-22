// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import { IOrionHolderAccessControl } from "../interfaces/IOrionAccessControl.sol";
import "@openzeppelin/contracts/utils/introspection/ERC165.sol";

/**
 * @title MockRevertingHolderAccessControl
 * @notice Holder access control whose canHoldShares can be switched to revert or to burn all gas, to model a
 *         hostile or broken manager-configured contract (ERC-165 support is checked only when it is set).
 * @author Orion Finance
 */
contract MockRevertingHolderAccessControl is IOrionHolderAccessControl, ERC165 {
    bool public allowAll = true;
    bool public shouldRevert;
    bool public shouldBurnGas;
    bool public shouldReturnWide;
    uint256 public gasToBurn;

    function setAllowAll(bool allowed) external {
        allowAll = allowed;
    }

    function setShouldRevert(bool enabled) external {
        shouldRevert = enabled;
    }

    function setShouldBurnGas(bool enabled) external {
        shouldBurnGas = enabled;
    }

    /// @notice Make a well-behaved call consume about `amount` gas before answering `allowAll`.
    function setGasToBurn(uint256 amount) external {
        gasToBurn = amount;
    }

    function setShouldReturnWide(bool enabled) external {
        shouldReturnWide = enabled;
    }

    /// @inheritdoc IOrionHolderAccessControl
    function canHoldShares(address) external view override returns (bool) {
        if (shouldRevert) revert("holder-acl: boom");
        if (shouldBurnGas) {
            // solhint-disable-next-line no-empty-blocks
            while (true) {}
        }
        if (gasToBurn != 0) {
            uint256 target = gasleft() > gasToBurn ? gasleft() - gasToBurn : 0;
            // solhint-disable-next-line no-empty-blocks
            while (gasleft() > target) {}
        }
        if (shouldReturnWide) {
            // Malformed return: two words where one bool is expected (the first word is a valid 'true').
            // solhint-disable-next-line no-inline-assembly
            assembly ("memory-safe") {
                mstore(0x00, 1)
                mstore(0x20, 1)
                return(0x00, 0x40)
            }
        }
        return allowAll;
    }

    /// @inheritdoc IERC165
    function supportsInterface(bytes4 interfaceId) public view virtual override(ERC165, IERC165) returns (bool) {
        return interfaceId == type(IOrionHolderAccessControl).interfaceId || super.supportsInterface(interfaceId);
    }
}
