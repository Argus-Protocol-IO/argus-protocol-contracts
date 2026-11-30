// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title SplitMath
/// @notice Pure math for route splits and the capture profit split. Hard caps live here so they cannot be
///         configured away: trader share is clamped to [6000, 9000] bps, LP share to <= 2000 bps and the
///         protocol share to <= 3000 bps (any excess goes to the trader).
library SplitMath {
    uint256 internal constant BPS = 10_000;
    uint256 internal constant MIN_TRADER_BPS = 6_000;
    uint256 internal constant MAX_TRADER_BPS = 9_000;
    uint256 internal constant MAX_LP_BPS = 2_000;
    uint256 internal constant MAX_PROTOCOL_BPS = 3_000;

    /// @notice Effective (trader, lp, protocol) bps after caps. Always sums to 10_000.
    function shares(uint256 traderBps, uint256 lpBps) internal pure returns (uint256 t, uint256 lp, uint256 p) {
        t = traderBps < MIN_TRADER_BPS ? MIN_TRADER_BPS : traderBps > MAX_TRADER_BPS ? MAX_TRADER_BPS : traderBps;
        lp = lpBps > MAX_LP_BPS ? MAX_LP_BPS : lpBps;
        if (lp > BPS - t) lp = BPS - t;
        p = BPS - t - lp;
        if (p > MAX_PROTOCOL_BPS) {
            p = MAX_PROTOCOL_BPS;
            t = BPS - lp - p;
        }
    }

    /// @notice Splits `profit` into (trader, lp, protocol) amounts. Rounding dust goes to the protocol share,
    ///         and the three amounts always sum to `profit`.
    function split(uint256 profit, uint256 traderBps, uint256 lpBps)
        internal
        pure
        returns (uint256 trader, uint256 lpCut, uint256 protocol)
    {
        (uint256 t, uint256 l,) = shares(traderBps, lpBps);
        trader = profit * t / BPS;
        lpCut = profit * l / BPS;
        protocol = profit - trader - lpCut;
    }

    /// @notice Amount for leg `i` of `n` given its share; the last leg takes the remainder so no input is stranded.
    /// @param remaining Input not yet assigned to earlier legs.
    function legAmount(uint256 total, uint256 shareBps, uint256 remaining, bool last) internal pure returns (uint256) {
        if (last) return remaining;
        uint256 a = total * shareBps / BPS;
        return a > remaining ? remaining : a;
    }
}
