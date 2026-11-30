// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {RouteExecutor} from "./RouteExecutor.sol";

/// @title ShieldProbe
/// @notice Honeypot shield using the revert-probe pattern. After the user's buy, the router test-sells a small part
///         of what it just bought back through the pool that filled most of the last hop, measures what comes out
///         and then undoes everything by reverting. The router reads the result from the revert data.
/// @dev Two nested self-calls keep the result unforgeable: `probeSell` (outer) calls `probeExec` (inner) inside
///      try/catch, so any revert data produced by a token or pool during the sell is swallowed and reported as a
///      failed sell. The only revert data that can leave `probeSell` is `ProbeResult` built by this contract (or an
///      out-of-gas, which is also treated as a failed sell).
///
///      What the cost measures: `taxBps = 1 - (sold back at the buy's own average price)`, i.e. the round-trip
///      cost of buying and immediately selling a small amount on the same pool. It includes both pool fees and any
///      buy tax, sell tax or hook fee, and excludes the user's own price impact (the probe sells at the post-buy
///      price, which is better than the average buy price). Users should set `maxSellTaxBps` with the pool fees in mind.
abstract contract ShieldProbe is RouteExecutor {
    /// @notice Share of the bought amount that the probe test-sells (1%).
    uint256 public constant PROBE_BPS = 100;

    /// @notice Revert payload of `probeSell`. `ok` is false when the test sell failed.
    error ProbeResult(uint256 amountOut, bool ok);
    /// @notice The shield blocked the buy: the test sell failed or cost more than `maxSellTaxBps`.
    /// @param token The token that was bought.
    /// @param taxBps Measured round-trip cost in bps (10_000 = the sell failed).
    error ShieldBlocked(address token, uint256 taxBps);

    /// @notice Probe entry point. Only callable by the router itself; ALWAYS reverts with `ProbeResult`.
    function probeSell(Leg calldata leg, address tokenKey, uint256 amount) external {
        if (msg.sender != address(this)) revert Unauthorized();
        uint256 out;
        bool ok;
        try this.probeExec(leg, tokenKey, amount) returns (uint256 o) {
            out = o;
            ok = true;
        } catch {}
        revert ProbeResult(out, ok);
    }

    /// @notice Executes the test sell. Only callable by the router itself (from `probeSell`).
    function probeExec(Leg calldata leg, address tokenKey, uint256 amount) external returns (uint256 out) {
        if (msg.sender != address(this)) revert Unauthorized();
        (out,,) = _execLeg(leg, tokenKey, amount);
    }

    /// @dev Runs the probe and reverts the whole swap with `ShieldBlocked` if the sell fails or costs too much.
    /// @param leg The leg that bought `tokenKey` (the probe sells back through the same pool).
    /// @param legSpent Input that leg consumed (in the leg's input asset).
    /// @param legOut Tokens that leg delivered.
    function _shield(Leg memory leg, address tokenKey, uint256 legSpent, uint256 legOut, uint256 maxTaxBps) internal {
        uint256 taxBps = _probeCost(leg, tokenKey, legSpent, legOut);
        if (taxBps > maxTaxBps) revert ShieldBlocked(tokenKey, taxBps);
    }

    function _probeCost(Leg memory leg, address tokenKey, uint256 legSpent, uint256 legOut)
        internal
        returns (uint256 taxBps)
    {
        if (legOut == 0 || legSpent == 0) return 10_000;
        uint256 q = legOut * PROBE_BPS / 10_000;
        if (q == 0) q = legOut;
        try this.probeSell(leg, tokenKey, q) {
            return 10_000; // unreachable: probeSell always reverts
        } catch (bytes memory r) {
            if (r.length != 68 || bytes4(r) != ProbeResult.selector) return 10_000;
            uint256 out;
            bool ok;
            assembly ("memory-safe") {
                out := mload(add(r, 36))
                ok := mload(add(r, 68))
            }
            if (!ok) return 10_000;
            uint256 expected = Math.mulDiv(q, legSpent, legOut);
            if (expected == 0 || out >= expected) return 0;
            return Math.mulDiv(expected - out, 10_000, expected, Math.Rounding.Ceil);
        }
    }
}
