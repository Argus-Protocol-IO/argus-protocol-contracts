// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {ArgusRouter} from "../../src/ArgusRouter.sol";
import {IArgusTypes} from "../../src/interfaces/IArgusTypes.sol";

/// @notice Param builders and balance assertions shared by unit and fork tests.
abstract contract ArgusTestBase is Test {
    address internal constant NATIVE = address(0);
    uint160 internal constant SQRT_1_1 = 79228162514264337593543950336;

    ArgusRouter internal router;
    address internal whypeAddr;

    /* ----------------------------- legs ----------------------------- */

    function _leg4(PoolKey memory k, uint16 share) internal pure returns (IArgusTypes.Leg memory l) {
        l.venue = IArgusTypes.Venue.V4;
        l.key = k;
        l.shareBps = share;
    }

    function _leg2(address pool, uint16 share, uint24 fee) internal pure returns (IArgusTypes.Leg memory l) {
        l.venue = IArgusTypes.Venue.V2;
        l.pool = pool;
        l.shareBps = share;
        l.v2Fee = fee;
    }

    function _leg3(address pool, uint16 share) internal pure returns (IArgusTypes.Leg memory l) {
        l.venue = IArgusTypes.Venue.V3;
        l.pool = pool;
        l.shareBps = share;
    }

    function _legs(IArgusTypes.Leg memory a) internal pure returns (IArgusTypes.Leg[] memory r) {
        r = new IArgusTypes.Leg[](1);
        r[0] = a;
    }

    function _legs(IArgusTypes.Leg memory a, IArgusTypes.Leg memory b)
        internal
        pure
        returns (IArgusTypes.Leg[] memory r)
    {
        r = new IArgusTypes.Leg[](2);
        r[0] = a;
        r[1] = b;
    }

    function _legs(IArgusTypes.Leg memory a, IArgusTypes.Leg memory b, IArgusTypes.Leg memory c)
        internal
        pure
        returns (IArgusTypes.Leg[] memory r)
    {
        r = new IArgusTypes.Leg[](3);
        r[0] = a;
        r[1] = b;
        r[2] = c;
    }

    function _legs(
        IArgusTypes.Leg memory a,
        IArgusTypes.Leg memory b,
        IArgusTypes.Leg memory c,
        IArgusTypes.Leg memory d
    ) internal pure returns (IArgusTypes.Leg[] memory r) {
        r = new IArgusTypes.Leg[](4);
        r[0] = a;
        r[1] = b;
        r[2] = c;
        r[3] = d;
    }

    function _hops(address out, IArgusTypes.Leg[] memory legs) internal pure returns (IArgusTypes.Hop[] memory h) {
        h = new IArgusTypes.Hop[](1);
        h[0] = IArgusTypes.Hop(out, legs);
    }

    function _hops(address out1, IArgusTypes.Leg[] memory l1, address out2, IArgusTypes.Leg[] memory l2)
        internal
        pure
        returns (IArgusTypes.Hop[] memory h)
    {
        h = new IArgusTypes.Hop[](2);
        h[0] = IArgusTypes.Hop(out1, l1);
        h[1] = IArgusTypes.Hop(out2, l2);
    }

    function _params(address tin, address tout, uint256 amt, IArgusTypes.Hop[] memory hops, address to)
        internal
        view
        returns (IArgusTypes.SwapParams memory p)
    {
        p.tokenIn = tin;
        p.tokenOut = tout;
        p.amountIn = amt;
        p.minAmountOut = 0;
        p.deadline = block.timestamp + 60;
        p.recipient = to;
        p.maxSellTaxBps = 10_000;
        p.hops = hops;
    }

    function _capture(address asset, uint256 amountIn, uint256 minProfit, IArgusTypes.Leg[] memory legs)
        internal
        pure
        returns (IArgusTypes.CapturePlan memory c)
    {
        c.asset = asset;
        c.amountIn = amountIn;
        c.minProfit = minProfit;
        c.legs = legs;
    }

    function _key(address a, address b, uint24 fee, int24 ts, address hooks) internal pure returns (PoolKey memory k) {
        (address c0, address c1) = a < b ? (a, b) : (b, a);
        k = PoolKey(Currency.wrap(c0), Currency.wrap(c1), fee, ts, IHooks(hooks));
    }

    /* --------------------------- balances --------------------------- */

    function _bal(address token, address who) internal view returns (uint256) {
        return token == NATIVE ? who.balance : IERC20(token).balanceOf(who);
    }

    /// @dev The router must end every swap holding nothing.
    function _assertRouterEmpty(address[] memory tokens) internal view {
        assertEq(address(router).balance, 0, "router holds HYPE");
        assertEq(IERC20(whypeAddr).balanceOf(address(router)), 0, "router holds WHYPE");
        for (uint256 i; i < tokens.length; ++i) {
            if (tokens[i] == NATIVE) continue;
            assertEq(IERC20(tokens[i]).balanceOf(address(router)), 0, "router holds token");
        }
    }

    function _arr(address a) internal pure returns (address[] memory r) {
        r = new address[](1);
        r[0] = a;
    }

    function _arr(address a, address b) internal pure returns (address[] memory r) {
        r = new address[](2);
        r[0] = a;
        r[1] = b;
    }

    function _arr(address a, address b, address c) internal pure returns (address[] memory r) {
        r = new address[](3);
        r[0] = a;
        r[1] = b;
        r[2] = c;
    }
}
