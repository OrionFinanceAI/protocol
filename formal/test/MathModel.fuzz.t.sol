// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.34;

import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { Math as MathModel } from "../model/Math.sol";

/// @notice Fidelity of the formal `mulDiv` model (formal/model/Math.sol) against the real OpenZeppelin library, for the
///         products the model covers (x * y < 2^256). Run in the DEFAULT profile, where `Math` is the real library:
///         `forge test --root . --out formal/out-forge --cache-path formal/cache-forge --match-contract MathModelFuzzTest --fuzz-runs 100000`.
///         Outside that range the model reverts (checked below); the 512-bit path is not modelled.
contract MathModelFuzzTest {
    function _fits(uint256 x, uint256 y) internal pure returns (bool) {
        unchecked {
            return x == 0 || (x * y) / x == y;
        }
    }

    function _roundings() internal pure returns (Math.Rounding[4] memory r) {
        r = [Math.Rounding.Floor, Math.Rounding.Ceil, Math.Rounding.Trunc, Math.Rounding.Expand];
    }

    function testFuzz_modelMatchesRealBelow2p256(
        uint256 x,
        uint256 y,
        uint256 d,
        uint8 sx,
        uint8 sy,
        uint8 sd
    ) public pure {
        x >>= uint256(sx) % 257 > 255 ? 255 : uint256(sx); // random bit lengths: both factors of any size
        y >>= sy;
        d >>= sd;
        if (d == 0) return;
        if (x != 0) y = y % (type(uint256).max / x); // keep the product below 2^256
        require(_fits(x, y), "bound");
        require(MathModel.mulDiv(x, y, d) == Math.mulDiv(x, y, d), "mulDiv");
        Math.Rounding[4] memory r = _roundings();
        for (uint256 i = 0; i < 4; ++i) {
            // the model's rounding overload is OZ's own, built on the model's mulDiv; the rounding enums are distinct types
            uint256 real = Math.mulDiv(x, y, d, r[i]);
            uint256 model = MathModel.mulDiv(x, y, d, MathModel.Rounding(uint8(r[i])));
            require(real == model, "mulDiv rounding");
        }
    }

    /// @dev Small operands exercise the exact-division and remainder cases that random 256-bit values rarely hit.
    function testFuzz_modelMatchesRealSmall(uint64 x, uint64 y, uint32 d) public pure {
        if (d == 0) return;
        require(MathModel.mulDiv(x, y, d) == Math.mulDiv(x, y, d), "small");
    }

    function testFuzz_modelRejectsDivisionByZero(uint256 x, uint256 y) public {
        try this.model(x, y, 0) returns (uint256) {
            revert("no revert");
        } catch {}
    }

    function model(uint256 x, uint256 y, uint256 d) external pure returns (uint256) {
        return MathModel.mulDiv(x, y, d);
    }

    /// @dev Above 2^256 the model reverts where the real library may succeed: the documented bound of the model.
    function testFuzz_modelRevertsOnOverflowingProduct(uint256 x, uint256 y) public {
        if (_fits(x, y)) return;
        try this.model(x, y, 1) returns (uint256) {
            revert("no revert");
        } catch {}
    }
}
