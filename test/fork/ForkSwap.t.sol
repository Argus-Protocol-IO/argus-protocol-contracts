// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ForkBase} from "./ForkBase.sol";
import {IArgusTypes} from "../../src/interfaces/IArgusTypes.sol";

/// @notice Real swaps through live Elysium pools: Uniswap v4 (plain, hooked, Montra), v3-interface
///         concentrated pools and a v2-interface pair. Every test checks the router ends holding nothing.
contract ForkSwapTest is ForkBase {
    function _tok() internal pure returns (address[] memory) {
        return _arr(KNTQ, USDC, LIQUIDV);
    }

    function test_fork_v4_buy_matches_official_quoter() public {
        uint256 q = _quote(kKntqHype, true, 10 ether);
        IArgusTypes.SwapParams memory p =
            _params(NATIVE, KNTQ, 10 ether, _hops(KNTQ, _legs(_leg4(kKntqHype, 10_000))), rcpt);
        p.minAmountOut = q;
        vm.prank(user);
        uint256 out = router.swapExactIn{value: 10 ether}(p);
        assertEq(out, q, "router output == V4Quoter quote");
        assertEq(IERC20(KNTQ).balanceOf(rcpt), out);
        _assertRouterEmpty(_tok());
        emit log_named_decimal_uint("10 HYPE -> KNTQ", out, 18);
    }

    function test_fork_v4_hooked_pool_sell_to_native() public {
        uint256 bought = _buyFor(user, kKntqHype, KNTQ, 20 ether);
        _approve(user, KNTQ);
        uint256 q = _quote(kKntqWhype, false, bought);
        IArgusTypes.SwapParams memory p =
            _params(KNTQ, NATIVE, bought, _hops(NATIVE, _legs(_leg4(kKntqWhype, 10_000))), rcpt);
        vm.prank(user);
        uint256 out = router.swapExactIn(p);
        assertEq(out, q, "hooked dynamic-fee pool output == quoter");
        assertEq(rcpt.balance, out, "delivered as native HYPE (unwrapped)");
        _assertRouterEmpty(_tok());
    }

    function test_fork_montra_pool_buy_with_shield_and_sell() public {
        uint256 q = _quote(kLiquidV, true, 5 ether);
        IArgusTypes.SwapParams memory p =
            _params(NATIVE, LIQUIDV, 5 ether, _hops(LIQUIDV, _legs(_leg4(kLiquidV, 10_000))), user);
        p.maxSellTaxBps = 1000; // shield on, 10%
        vm.prank(user);
        uint256 out = router.swapExactIn{value: 5 ether}(p);
        assertEq(out, q, "Montra pool output == quoter");
        _assertRouterEmpty(_tok());

        _approve(user, LIQUIDV);
        uint256 b0 = rcpt.balance;
        p = _params(LIQUIDV, NATIVE, out, _hops(NATIVE, _legs(_leg4(kLiquidV, 10_000))), rcpt);
        vm.prank(user);
        uint256 back = router.swapExactIn(p);
        assertEq(rcpt.balance - b0, back);
        assertGt(back, 4.5 ether, "round trip through the Montra pool");
        _assertRouterEmpty(_tok());
        emit log_named_decimal_uint("Montra round trip 5 HYPE ->", back, 18);
    }

    function test_fork_v3_interface_pools() public {
        IArgusTypes.SwapParams memory p = _params(
            NATIVE, KNTQ, 10 ether, _hops(KNTQ, _legs(_leg3(CL_KNTQ_WHYPE, 5000), _leg3(AMM_KNTQ_WHYPE, 5000))), rcpt
        );
        vm.prank(user);
        uint256 out = router.swapExactIn{value: 10 ether}(p);
        assertGt(out, 0);
        assertEq(IERC20(KNTQ).balanceOf(rcpt), out);
        _assertRouterEmpty(_tok());
    }

    function test_fork_v2_interface_pair_self_pricing() public {
        // a live (small) pair; fee 0 = ask the pair's own getAmountOut
        address btrfly = 0xeC60E2EB9c8f2dDDabD55B9799e691bEeA6DA768;
        IArgusTypes.SwapParams memory p =
            _params(NATIVE, btrfly, 0.001 ether, _hops(btrfly, _legs(_leg2(V2_BTRFLY_WHYPE, 10_000, 0))), rcpt);
        vm.prank(user);
        uint256 out = router.swapExactIn{value: 0.001 ether}(p);
        assertGt(out, 0);
        assertEq(IERC20(btrfly).balanceOf(rcpt), out);
        _assertRouterEmpty(_arr(btrfly));
    }

    function test_fork_split_beats_best_single_pool() public {
        uint256 amt = 300 ether;
        IArgusTypes.Leg[] memory legs = _legs(
            _leg4(kKntqWhype, 4500), _leg4(kKntqHype, 2000), _leg3(AMM_KNTQ_WHYPE, 3000), _leg3(CL_KNTQ_WHYPE, 500)
        );
        uint256 best;
        IArgusTypes.Leg[4] memory singles = [
            _leg4(kKntqWhype, 10_000),
            _leg4(kKntqHype, 10_000),
            _leg3(AMM_KNTQ_WHYPE, 10_000),
            _leg3(CL_KNTQ_WHYPE, 10_000)
        ];
        for (uint256 i; i < 4; ++i) {
            uint256 s = vm.snapshotState();
            vm.prank(user);
            uint256 o = router.swapExactIn{value: amt}(_params(NATIVE, KNTQ, amt, _hops(KNTQ, _legs(singles[i])), rcpt));
            if (o > best) best = o;
            vm.revertToState(s);
        }
        vm.prank(user);
        uint256 out = router.swapExactIn{value: amt}(_params(NATIVE, KNTQ, amt, _hops(KNTQ, legs), rcpt));
        assertGt(out, best, "4-way split > best single pool");
        _assertRouterEmpty(_tok());
        emit log_named_decimal_uint("best single pool", best, 18);
        emit log_named_decimal_uint("4-way split     ", out, 18);
    }

    function test_fork_multi_hop_hype_kntq_usdc() public {
        IArgusTypes.SwapParams memory p = _params(
            NATIVE,
            USDC,
            10 ether,
            _hops(KNTQ, _legs(_leg4(kKntqHype, 10_000)), USDC, _legs(_leg3(AMM_USDC_KNTQ, 10_000))),
            rcpt
        );
        vm.prank(user);
        uint256 out = router.swapExactIn{value: 10 ether}(p);
        assertGt(out, 0);
        assertEq(IERC20(USDC).balanceOf(rcpt), out);
        _assertRouterEmpty(_tok());
        emit log_named_decimal_uint("10 HYPE -> KNTQ -> USDC", out, 6);
    }

    function test_fork_min_out_and_deadline() public {
        uint256 q = _quote(kKntqHype, true, 1 ether);
        IArgusTypes.SwapParams memory p =
            _params(NATIVE, KNTQ, 1 ether, _hops(KNTQ, _legs(_leg4(kKntqHype, 10_000))), rcpt);
        p.minAmountOut = q + 1;
        vm.prank(user);
        vm.expectRevert();
        router.swapExactIn{value: 1 ether}(p);
        p.minAmountOut = q;
        p.deadline = block.timestamp - 1;
        vm.prank(user);
        vm.expectRevert();
        router.swapExactIn{value: 1 ether}(p);
    }

    function test_fork_gas_single_v4_leg() public {
        IArgusTypes.SwapParams memory p =
            _params(NATIVE, KNTQ, 1 ether, _hops(KNTQ, _legs(_leg4(kKntqHype, 10_000))), rcpt);
        uint256 s0 = vm.snapshotState();
        vm.prank(user);
        uint256 g = gasleft();
        router.swapExactIn{value: 1 ether}(p);
        emit log_named_uint("gas: HYPE->KNTQ one v4 leg (cold)", g - gasleft());
        vm.revertToState(s0);

        p.maxSellTaxBps = 1000;
        vm.prank(user);
        g = gasleft();
        router.swapExactIn{value: 1 ether}(p);
        emit log_named_uint("gas: same + shield probe (cold)", g - gasleft());
        vm.revertToState(s0);

        IArgusTypes.SwapParams memory q = _params(
            NATIVE,
            KNTQ,
            1 ether,
            _hops(KNTQ, _legs(_leg4(kKntqWhype, 5000), _leg4(kKntqHype, 3000), _leg3(AMM_KNTQ_WHYPE, 2000))),
            rcpt
        );
        vm.prank(user);
        g = gasleft();
        router.swapExactIn{value: 1 ether}(q);
        emit log_named_uint("gas: 3-leg split v4+v4+v3 (cold)", g - gasleft());
    }
}
