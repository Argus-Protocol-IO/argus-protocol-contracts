// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {BalanceDelta} from "v4-core/types/BalanceDelta.sol";
import {TransientStateLibrary} from "v4-core/libraries/TransientStateLibrary.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {IArgusTypes} from "./interfaces/IArgusTypes.sol";
import {IWHYPE, IPoolTokens, IV2Pair, IV3Pool} from "./interfaces/IExternal.sol";

/// @title RouteExecutor
/// @notice Executes single swap legs on Uniswap v4 (inside an open PoolManager unlock), v2-style pairs and
///         v3-style pools. Every leg is fully settled before it returns: the router physically holds the output
///         and owes nothing to the PoolManager, except where a caller deliberately opened a flash debt.
/// @dev All amounts are measured with balance deltas (never return values), so fee-on-transfer tokens are priced
///      by what actually arrives. Native HYPE is `address(0)`; HYPE and WHYPE are one routing asset and are
///      wrapped or unwrapped just before a leg that needs the other form.
abstract contract RouteExecutor is IArgusTypes {
    using SafeERC20 for IERC20;
    using TransientStateLibrary for IPoolManager;

    address internal constant NATIVE = address(0);

    /// @notice Uniswap v4 PoolManager.
    IPoolManager public immutable poolManager;
    /// @notice Wrapped HYPE.
    address public immutable WHYPE;

    // Transient slots (EIP-1153) guarding the v3 callback. Arbitrary unique constants.
    bytes32 private constant T_V3_POOL = keccak256("argus.v3.pool");
    bytes32 private constant T_V3_TOKEN = keccak256("argus.v3.token");
    bytes32 private constant T_V3_MAX = keccak256("argus.v3.max");
    bytes32 private constant T_V3_PAID = keccak256("argus.v3.paid");

    error Unauthorized();
    error LegMismatch();
    error BadDelta();
    error UnsettledDelta();
    error ZeroOutput();
    error BadFee();

    constructor(IPoolManager poolManager_, address whype_) {
        poolManager = poolManager_;
        WHYPE = whype_;
    }

    /* ------------------------------------------------------------------ */
    /*                              Leg execution                         */
    /* ------------------------------------------------------------------ */

    /// @notice Executes one exact-input leg.
    /// @param inKey Input asset (HYPE-normalised: native HYPE is given as WHYPE).
    /// @return out Output received (balance delta of `outCur`).
    /// @return outCur Output currency in the pool's own form (native or WHYPE for HYPE pools).
    /// @return spent Input the pool actually consumed (<= amountIn; less only on a partial fill).
    function _execLeg(Leg memory leg, address inKey, uint256 amountIn)
        internal
        returns (uint256 out, address outCur, uint256 spent)
    {
        if (amountIn == 0 || amountIn > uint256(uint128(type(int128).max))) revert BadDelta();
        (address c0, address c1) = _legTokens(leg);
        address k0 = _k(c0);
        address k1 = _k(c1);
        if (k0 == k1) revert LegMismatch();
        bool zeroForOne;
        if (k0 == inKey) zeroForOne = true;
        else if (k1 != inKey) revert LegMismatch();
        address inCur = zeroForOne ? c0 : c1;
        outCur = zeroForOne ? c1 : c0;

        _ensureForm(inCur, amountIn);
        uint256 before = _bal(outCur);
        if (leg.venue == Venue.V4) {
            spent = _swapV4(leg, zeroForOne, inCur, outCur, amountIn);
        } else if (leg.venue == Venue.V2) {
            spent = _swapV2(leg.pool, leg.v2Fee, zeroForOne, inCur, amountIn);
        } else {
            spent = _swapV3(leg.pool, zeroForOne, inCur, amountIn);
        }
        out = _bal(outCur) - before;
        if (out == 0) revert ZeroOutput();
    }

    /// @dev The two currencies of a leg's pool (v4: from the key; v2/v3: read from the pool).
    function _legTokens(Leg memory leg) internal view returns (address c0, address c1) {
        if (leg.venue == Venue.V4) {
            return (Currency.unwrap(leg.key.currency0), Currency.unwrap(leg.key.currency1));
        }
        if (leg.pool.code.length == 0) revert LegMismatch();
        return (IPoolTokens(leg.pool).token0(), IPoolTokens(leg.pool).token1());
    }

    function _swapV4(Leg memory leg, bool zeroForOne, address inCur, address outCur, uint256 amountIn)
        private
        returns (uint256 spent)
    {
        IPoolManager pm = poolManager;
        int256 deltaBefore = pm.currencyDelta(address(this), Currency.wrap(inCur));
        BalanceDelta d = pm.swap(
            leg.key,
            IPoolManager.SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(amountIn),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            leg.hookData
        );
        int128 a = zeroForOne ? d.amount0() : d.amount1();
        int128 b = zeroForOne ? d.amount1() : d.amount0();
        if (a > 0 || b < 0) revert BadDelta();
        spent = uint256(uint128(-a));
        if (spent > amountIn) revert BadDelta();
        _settle(inCur, spent);
        if (b > 0) pm.take(Currency.wrap(outCur), address(this), uint256(uint128(b)));
        // A fee-on-transfer input under-settles: the PoolManager credits what it received, not what we sent.
        if (pm.currencyDelta(address(this), Currency.wrap(inCur)) != deltaBefore) revert UnsettledDelta();
    }

    function _swapV2(address pool, uint24 fee, bool zeroForOne, address inCur, uint256 amountIn)
        private
        returns (uint256)
    {
        if (fee >= 1e6) revert BadFee();
        (uint256 r0, uint256 r1) = _reserves(pool);
        (uint256 rIn, uint256 rOut) = zeroForOne ? (r0, r1) : (r1, r0);
        IERC20(inCur).safeTransfer(pool, amountIn);
        // Price what the pair actually received (fee-on-transfer safe).
        uint256 received = IERC20(inCur).balanceOf(pool) - rIn;
        uint256 amountOut;
        if (fee == 0) {
            amountOut = IV2Pair(pool).getAmountOut(received, inCur);
        } else {
            uint256 inWithFee = received * (1e6 - fee);
            amountOut = inWithFee * rOut / (rIn * 1e6 + inWithFee);
        }
        if (amountOut == 0) revert ZeroOutput();
        IV2Pair(pool).swap(zeroForOne ? 0 : amountOut, zeroForOne ? amountOut : 0, address(this), "");
        return amountIn;
    }

    /// @dev Reads the first two words of getReserves(), compatible with (uint112,uint112,uint32) and
    ///      (uint256,uint256,uint256) return shapes.
    function _reserves(address pool) private view returns (uint256 r0, uint256 r1) {
        (bool ok, bytes memory ret) = pool.staticcall(abi.encodeWithSignature("getReserves()"));
        if (!ok || ret.length < 64) revert LegMismatch();
        (r0, r1) = abi.decode(ret, (uint256, uint256));
    }

    function _swapV3(address pool, bool zeroForOne, address inCur, uint256 amountIn) private returns (uint256 spent) {
        _tstore(T_V3_POOL, uint256(uint160(pool)));
        _tstore(T_V3_TOKEN, uint256(uint160(inCur)));
        _tstore(T_V3_MAX, amountIn);
        IV3Pool(pool)
            .swap(
                address(this),
                zeroForOne,
                int256(amountIn),
                zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1,
                ""
            );
        spent = _tload(T_V3_PAID);
        if (spent == 0) revert BadDelta(); // the pool never called back
        _tstore(T_V3_POOL, 0);
        _tstore(T_V3_PAID, 0);
    }

    /// @notice v3-style swap callback. Only the pool currently being swapped may call it, only once per leg, and it
    ///         is paid at most the leg's input amount in the leg's input token.
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external {
        address pool = address(uint160(_tload(T_V3_POOL)));
        if (pool == address(0) || msg.sender != pool || _tload(T_V3_PAID) != 0) revert Unauthorized();
        if (amount0Delta <= 0 && amount1Delta <= 0) revert BadDelta();
        uint256 owed = uint256(amount0Delta > 0 ? amount0Delta : amount1Delta);
        if (owed > _tload(T_V3_MAX)) revert BadDelta();
        _tstore(T_V3_PAID, owed);
        IERC20(address(uint160(_tload(T_V3_TOKEN)))).safeTransfer(pool, owed);
    }

    /* ------------------------------------------------------------------ */
    /*                     PoolManager settlement / HYPE form             */
    /* ------------------------------------------------------------------ */

    /// @dev Pays `amount` of `cur` to the PoolManager against the router's open debt.
    function _settle(address cur, uint256 amount) internal {
        if (amount == 0) return;
        _ensureForm(cur, amount);
        if (cur == NATIVE) {
            poolManager.settle{value: amount}();
        } else {
            poolManager.sync(Currency.wrap(cur));
            IERC20(cur).safeTransfer(address(poolManager), amount);
            poolManager.settle();
        }
    }

    /// @dev Makes sure at least `amount` of HYPE is held in the requested form (native or WHYPE).
    function _ensureForm(address cur, uint256 amount) internal {
        if (cur == NATIVE) {
            uint256 nb = address(this).balance;
            if (nb < amount) IWHYPE(WHYPE).withdraw(amount - nb);
        } else if (cur == WHYPE) {
            uint256 wb = IWHYPE(WHYPE).balanceOf(address(this));
            if (wb < amount) IWHYPE(WHYPE).deposit{value: amount - wb}();
        }
    }

    /// @dev Routing key: native HYPE and WHYPE are the same asset.
    function _k(address a) internal view returns (address) {
        return a == NATIVE ? WHYPE : a;
    }

    /// @dev Balance in one specific form.
    function _bal(address cur) internal view returns (uint256) {
        return cur == NATIVE ? address(this).balance : IERC20(cur).balanceOf(address(this));
    }

    /// @dev Balance of a routing asset (HYPE = native + WHYPE).
    function _balK(address key) internal view returns (uint256) {
        if (key == WHYPE) return address(this).balance + IWHYPE(WHYPE).balanceOf(address(this));
        return IERC20(key).balanceOf(address(this));
    }

    function _tstore(bytes32 slot, uint256 v) internal {
        assembly ("memory-safe") {
            tstore(slot, v)
        }
    }

    function _tload(bytes32 slot) internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := tload(slot)
        }
    }
}
