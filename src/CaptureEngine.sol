// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PoolKey} from "v4-core/types/PoolKey.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {RouteExecutor} from "./RouteExecutor.sol";

/// @title CaptureEngine
/// @notice Executes the arbitrage left between pools of the same pair after the user's legs moved one of them.
///         The cycle `asset -> ... -> asset` is funded by a flash borrow from the Uniswap v4 PoolManager (`take`)
///         inside the already open unlock, and repaid (`settle`) before the cycle returns, so it needs no capital
///         and never holds inventory. Works for v4<->v4, v4<->v2 and v4<->v3 (and v2<->v3) pool pairs.
/// @dev `runCapture` is an external self-call wrapped in try/catch by the router: if the cycle reverts, loses
///      money, earns less than `minProfit`, or reduces the router's balance of the user's output token, every
///      state change it made is rolled back and the user's swap proceeds unchanged.
abstract contract CaptureEngine is RouteExecutor {
    /// @notice Most legs a capture cycle may have.
    uint256 public constant MAX_CAPTURE_LEGS = 4;

    error BadCapture();
    error NoProfit(uint256 profit);
    error OutputReduced();

    /// @notice Runs a capture cycle. Only callable by the router itself, inside its PoolManager unlock.
    /// @param outKey Routing key of the user's output token; its router balance must not decrease.
    /// @return profit Profit in `c.asset` measured by the router's balance delta.
    function runCapture(CapturePlan calldata c, address outKey) external returns (uint256 profit) {
        if (msg.sender != address(this)) revert Unauthorized();
        uint256 n = c.legs.length;
        if (n < 2 || n > MAX_CAPTURE_LEGS || c.amountIn == 0) revert BadCapture();
        address asset = _k(c.asset);
        uint256 before = _balK(asset);
        uint256 outBefore = outKey == asset ? 0 : _balK(outKey);

        // Flash-borrow the start asset in the form the first leg's pool uses.
        (address c0, address c1) = _legTokens(c.legs[0]);
        address borrowCur = _k(c0) == asset ? c0 : c1;
        if (_k(borrowCur) != asset) revert BadCapture();
        poolManager.take(Currency.wrap(borrowCur), address(this), c.amountIn);

        uint256 amt = c.amountIn;
        address key = asset;
        for (uint256 i; i < n; ++i) {
            address outCur;
            (amt, outCur,) = _execLeg(c.legs[i], key, amt);
            key = _k(outCur);
        }
        if (key != asset) revert BadCapture();

        _settle(borrowCur, c.amountIn);

        uint256 afterBal = _balK(asset);
        if (afterBal <= before) revert NoProfit(0);
        profit = afterBal - before;
        if (profit < c.minProfit) revert NoProfit(profit);
        if (outKey != asset && _balK(outKey) < outBefore) revert OutputReduced();
    }

    /// @notice Donates `amount` of `cur` to the in-range LPs of a v4 pool. Only callable by the router itself.
    function donateLp(PoolKey calldata key, address cur, uint256 amount) external {
        if (msg.sender != address(this)) revert Unauthorized();
        bool is0 = Currency.unwrap(key.currency0) == cur;
        if (!is0 && Currency.unwrap(key.currency1) != cur) revert BadCapture();
        poolManager.donate(key, is0 ? amount : 0, is0 ? 0 : amount, "");
        _settle(cur, amount);
    }

    /// @dev First v4 capture pool that holds the profit asset, and the asset's form in it.
    function _donationTarget(CapturePlan memory c) internal view returns (bool found, uint256 idx, address cur) {
        address asset = _k(c.asset);
        for (uint256 i; i < c.legs.length; ++i) {
            if (c.legs[i].venue != Venue.V4) continue;
            address c0 = Currency.unwrap(c.legs[i].key.currency0);
            address c1 = Currency.unwrap(c.legs[i].key.currency1);
            if (_k(c0) == asset) return (true, i, c0);
            if (_k(c1) == asset) return (true, i, c1);
        }
    }
}
