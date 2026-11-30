// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PoolKey} from "v4-core/types/PoolKey.sol";

/// @title Argus shared types
/// @notice Structs used by ArgusRouter, ArgusTreasury and off-chain integrators (the Argus app's quote engine).
/// @dev Native HYPE is `address(0)`. HYPE and WHYPE are one asset for routing: the router wraps or unwraps between
///      legs as each pool requires.
interface IArgusTypes {
    /// @notice Pool family a leg executes on.
    /// @dev V4 = Uniswap v4 PoolManager pool (including Montra launch pools, which are v4 pools with a hook).
    ///      V2 = constant-product pair with `swap(uint,uint,address,bytes)` (Uniswap v2 interface).
    ///      V3 = concentrated pool with `swap(address,bool,int256,uint160,bytes)` and `uniswapV3SwapCallback`.
    enum Venue {
        V4,
        V2,
        V3
    }

    /// @notice One pool used by a hop.
    /// @param venue Pool family.
    /// @param pool Pool address for V2/V3 (ignored for V4).
    /// @param key v4 PoolKey (ignored for V2/V3).
    /// @param shareBps Share of the hop's input routed to this leg, in bps; a hop's shares sum to 10_000.
    ///        Ignored for capture legs (each capture leg consumes the previous leg's full output).
    /// @param v2Fee V2 only: pair fee in pips (3000 = 0.30%). 0 = ask the pair itself via `getAmountOut(uint256,address)`.
    /// @param hookData V4 only: passed to the pool's hook.
    struct Leg {
        Venue venue;
        address pool;
        PoolKey key;
        uint16 shareBps;
        uint24 v2Fee;
        bytes hookData;
    }

    /// @notice A hop swaps everything the previous hop produced (or `amountIn` for the first hop) into `tokenOut`,
    ///         split across `legs` by `shareBps`. The token direction of every leg is derived on-chain from the pool.
    struct Hop {
        address tokenOut;
        Leg[] legs;
    }

    /// @notice Optional arbitrage plan computed off-chain (empty `legs` = no capture).
    /// @param asset Asset the cycle starts and ends in (the profit asset), e.g. HYPE.
    /// @param amountIn Amount of `asset` flash-borrowed from the PoolManager for the cycle.
    /// @param minProfit Minimum on-chain measured profit, in `asset` units; below it the capture is skipped.
    /// @param legs 2-4 legs forming a cycle asset -> ... -> asset.
    struct CapturePlan {
        address asset;
        uint256 amountIn;
        uint256 minProfit;
        Leg[] legs;
    }

    /// @notice Parameters of `ArgusRouter.swapExactIn`.
    /// @param maxSellTaxBps Shield: highest round-trip cost the test sell may show (bps). 10_000 disables the shield.
    struct SwapParams {
        address tokenIn;
        address tokenOut;
        uint256 amountIn;
        uint256 minAmountOut;
        uint256 deadline;
        address recipient;
        uint16 maxSellTaxBps;
        Hop[] hops;
        CapturePlan capture;
    }
}
