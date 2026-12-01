// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {SplitMath} from "../../src/libraries/SplitMath.sol";

contract SplitMathTest is Test {
    function test_default_split_70_20_10() public pure {
        (uint256 t, uint256 lp, uint256 p) = SplitMath.split(1000, 7000, 1000);
        assertEq(t, 700);
        assertEq(lp, 100);
        assertEq(p, 200);
    }

    function test_tiers() public pure {
        uint16[4] memory tiers = [7000, 7400, 7700, 8000];
        uint16[4] memory prot = [2000, 1600, 1300, 1000];
        for (uint256 i; i < 4; ++i) {
            (uint256 t, uint256 lp, uint256 p) = SplitMath.shares(tiers[i], 1000);
            assertEq(t, tiers[i]);
            assertEq(lp, 1000);
            assertEq(p, prot[i]);
        }
    }

    function test_protocol_cap_moves_excess_to_trader() public pure {
        (uint256 t, uint256 lp, uint256 p) = SplitMath.shares(6000, 0);
        assertEq(p, 3000);
        assertEq(t, 7000);
        assertEq(lp, 0);
    }

    function testFuzz_split_sums_and_caps(uint256 profit, uint256 traderBps, uint256 lpBps) public pure {
        profit = bound(profit, 0, type(uint128).max);
        traderBps = bound(traderBps, 0, 20_000);
        lpBps = bound(lpBps, 0, 20_000);
        (uint256 t, uint256 l, uint256 p) = SplitMath.shares(traderBps, lpBps);
        assertEq(t + l + p, 10_000, "bps sum");
        assertLe(l, 2000, "lp cap");
        assertLe(p, 3000, "protocol cap");
        assertGe(t, 6000, "trader floor");
        (uint256 ta, uint256 la, uint256 pa) = SplitMath.split(profit, traderBps, lpBps);
        assertEq(ta + la + pa, profit, "amount sum");
        assertLe(la, profit * 2000 / 10_000, "lp amount cap");
        // protocol takes only rounding dust above its share
        assertLe(pa, profit * p / 10_000 + 2, "protocol amount cap");
    }

    function testFuzz_legAmounts_sum_to_total(uint256 total, uint16 a, uint16 b, uint16 c) public pure {
        total = bound(total, 0, type(uint128).max);
        a = uint16(bound(a, 1, 9998));
        b = uint16(bound(b, 1, 9999 - a));
        c = 10_000 - a - b;
        uint16[3] memory s = [a, b, c];
        uint256 remaining = total;
        uint256 sum;
        for (uint256 i; i < 3; ++i) {
            uint256 x = SplitMath.legAmount(total, s[i], remaining, i == 2);
            assertLe(x, remaining);
            remaining -= x;
            sum += x;
            if (i < 2) assertEq(x, total * s[i] / 10_000);
        }
        assertEq(sum, total);
        assertEq(remaining, 0);
    }
}
