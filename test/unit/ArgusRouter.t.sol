// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {LocalSetup} from "./LocalSetup.sol";
import {IArgusTypes} from "../../src/interfaces/IArgusTypes.sol";
import {ArgusRouter} from "../../src/ArgusRouter.sol";
import {RouteExecutor} from "../../src/RouteExecutor.sol";
import {ShieldProbe} from "../../src/ShieldProbe.sol";
import {CaptureEngine} from "../../src/CaptureEngine.sol";
import {MockERC20, TrapToken} from "../mocks/Tokens.sol";
import {MockV2Pair, MockV3Pool} from "../mocks/Pools.sol";

/// @notice Token that re-enters the router during transferFrom.
contract ReentrantToken is MockERC20 {
    address public target;
    bytes public payload;

    constructor() MockERC20("Re", "RE", 18) {}

    function arm(address t, bytes calldata p) external {
        target = t;
        payload = p;
    }

    function _update(address from, address to, uint256 v) internal override {
        super._update(from, to, v);
        if (target != address(0) && from != address(0)) {
            address t = target;
            target = address(0);
            (bool ok, bytes memory r) = t.call(payload);
            if (!ok) {
                assembly {
                    revert(add(r, 32), mload(r))
                }
            }
        }
    }
}

contract ArgusRouterUnitTest is LocalSetup {
    /* ------------------------------------------------------------------ */
    /*                               Basic legs                           */
    /* ------------------------------------------------------------------ */

    function test_v4_erc20_to_erc20() public {
        IArgusTypes.SwapParams memory p =
            _params(address(T), address(U), 10e18, _hops(address(U), _legs(_leg4(kTU, 10_000))), rcpt);
        vm.prank(user);
        uint256 out = router.swapExactIn(p);
        assertGt(out, 9.8e18);
        assertEq(U.balanceOf(rcpt), out);
        _assertRouterEmpty(_tokens());
    }

    function test_v4_native_in_and_native_out() public {
        IArgusTypes.SwapParams memory p =
            _params(NATIVE, address(T), 5e18, _hops(address(T), _legs(_leg4(kHT, 10_000))), user);
        uint256 tBefore = T.balanceOf(user);
        vm.prank(user);
        uint256 out = router.swapExactIn{value: 5e18}(p);
        assertEq(T.balanceOf(user) - tBefore, out);
        _assertRouterEmpty(_tokens());

        // and back to native HYPE
        p = _params(address(T), NATIVE, out, _hops(NATIVE, _legs(_leg4(kHT, 10_000))), rcpt);
        vm.prank(user);
        uint256 back = router.swapExactIn(p);
        assertEq(rcpt.balance, back);
        assertGt(back, 4.9e18);
        _assertRouterEmpty(_tokens());
    }

    function test_native_in_through_whype_pools_wraps() public {
        // v2 and v3 pools hold WHYPE; the user pays native HYPE
        IArgusTypes.SwapParams memory p = _params(
            NATIVE,
            address(T),
            4e18,
            _hops(address(T), _legs(_leg2(address(v2), 5000, 3000), _leg3(address(v3), 5000))),
            rcpt
        );
        vm.prank(user);
        uint256 out = router.swapExactIn{value: 4e18}(p);
        assertGt(out, 3.9e18);
        assertEq(T.balanceOf(rcpt), out);
        _assertRouterEmpty(_tokens());
    }

    function test_whype_out_from_native_pool_wraps() public {
        IArgusTypes.SwapParams memory p =
            _params(address(T), address(whype), 3e18, _hops(address(whype), _legs(_leg4(kHT, 10_000))), rcpt);
        vm.prank(user);
        uint256 out = router.swapExactIn(p);
        assertEq(whype.balanceOf(rcpt), out);
        assertEq(rcpt.balance, 0);
        _assertRouterEmpty(_tokens());
    }

    function test_split_four_legs_all_venues() public {
        IArgusTypes.SwapParams memory p = _params(
            NATIVE,
            address(T),
            40e18,
            _hops(
                address(T),
                _legs(_leg4(kHT, 4000), _leg4(kWT, 3000), _leg2(address(v2), 2000, 3000), _leg3(address(v3), 1000))
            ),
            rcpt
        );
        // single-pool baseline
        uint256 snap = vm.snapshotState();
        IArgusTypes.SwapParams memory single =
            _params(NATIVE, address(T), 40e18, _hops(address(T), _legs(_leg4(kHT, 10_000))), rcpt);
        vm.prank(user);
        uint256 singleOut = router.swapExactIn{value: 40e18}(single);
        vm.revertToState(snap);

        vm.prank(user);
        uint256 out = router.swapExactIn{value: 40e18}(p);
        assertGt(out, singleOut, "split beats single pool");
        _assertRouterEmpty(_tokens());
    }

    function test_multi_hop_erc20_via_hype() public {
        // U -> T (v4) -> HYPE (v2 WHYPE pair) delivered as native
        IArgusTypes.SwapParams memory p = _params(
            address(U),
            NATIVE,
            5e18,
            _hops(address(T), _legs(_leg4(kTU, 10_000)), NATIVE, _legs(_leg2(address(v2), 10_000, 3000))),
            rcpt
        );
        vm.prank(user);
        uint256 out = router.swapExactIn(p);
        assertEq(rcpt.balance, out);
        assertGt(out, 4.85e18);
        _assertRouterEmpty(_tokens());
    }

    function test_v2_self_pricing_pair_mode() public {
        // fee 0 = ask pair.getAmountOut; the mock has none -> reverts cleanly
        IArgusTypes.SwapParams memory p =
            _params(address(T), NATIVE, 1e18, _hops(NATIVE, _legs(_leg2(address(v2), 10_000, 0))), rcpt);
        vm.prank(user);
        vm.expectRevert();
        router.swapExactIn(p);
    }

    function test_v2_bad_fee_reverts() public {
        IArgusTypes.SwapParams memory p =
            _params(address(T), NATIVE, 1e18, _hops(NATIVE, _legs(_leg2(address(v2), 10_000, 1e6))), rcpt);
        vm.prank(user);
        vm.expectRevert(RouteExecutor.BadFee.selector);
        router.swapExactIn(p);
    }

    function test_feeOnTransfer_input_via_v2() public {
        TrapToken trap = new TrapToken();
        MockV2Pair pair = new MockV2Pair(address(trap), address(whype));
        trap.transfer(address(pair), 1000e18);
        whype.transfer(address(pair), 100e18);
        pair.sync();
        trap.setPair(address(pair), true);
        trap.setTaxes(0, 1000); // 10% on transfers into the pair
        trap.transfer(user, 100e18);
        vm.prank(user);
        trap.approve(address(router), type(uint256).max);

        IArgusTypes.SwapParams memory p =
            _params(address(trap), NATIVE, 10e18, _hops(NATIVE, _legs(_leg2(address(pair), 10_000, 3000))), rcpt);
        vm.prank(user);
        uint256 out = router.swapExactIn(p);
        // ~9 TRAP reached the pair (10% taxed): ~0.89 HYPE out of a 1000:100 pool
        assertApproxEqRel(out, 0.888e18, 0.01e18);
        _assertRouterEmpty(_arr(address(trap), address(whype)));
    }

    function test_v4_feeOnTransfer_input_reverts() public {
        TrapToken trap = new TrapToken();
        PoolKey memory k = _key(address(trap), NATIVE, 3000, 60, address(0));
        trap.approve(address(lpr), type(uint256).max);
        _initLiq(k, 100e18);
        trap.setPair(address(pm), true);
        trap.setTaxes(0, 500);
        trap.transfer(user, 10e18);
        vm.prank(user);
        trap.approve(address(router), type(uint256).max);
        IArgusTypes.SwapParams memory p =
            _params(address(trap), NATIVE, 1e18, _hops(NATIVE, _legs(_leg4(k, 10_000))), rcpt);
        vm.prank(user);
        vm.expectRevert(RouteExecutor.UnsettledDelta.selector);
        router.swapExactIn(p);
    }

    /* ------------------------------------------------------------------ */
    /*                              Validation                            */
    /* ------------------------------------------------------------------ */

    function test_minAmountOut_enforced() public {
        IArgusTypes.SwapParams memory p =
            _params(address(T), address(U), 10e18, _hops(address(U), _legs(_leg4(kTU, 10_000))), rcpt);
        p.minAmountOut = 10e18; // impossible after fee
        vm.prank(user);
        vm.expectPartialRevert(ArgusRouter.InsufficientOutput.selector);
        router.swapExactIn(p);
    }

    function test_deadline_enforced() public {
        IArgusTypes.SwapParams memory p =
            _params(address(T), address(U), 1e18, _hops(address(U), _legs(_leg4(kTU, 10_000))), rcpt);
        p.deadline = block.timestamp - 1;
        vm.prank(user);
        vm.expectRevert(ArgusRouter.Expired.selector);
        router.swapExactIn(p);
    }

    function test_bad_params() public {
        IArgusTypes.SwapParams memory p =
            _params(address(T), address(U), 1e18, _hops(address(U), _legs(_leg4(kTU, 10_000))), rcpt);

        IArgusTypes.SwapParams memory q = p;
        q.recipient = address(0);
        _expectBad(q, 0);

        q = _params(address(T), address(U), 0, p.hops, rcpt);
        _expectBad(q, 0);

        q = _params(address(T), address(T), 1e18, _hops(address(T), _legs(_leg4(kTU, 10_000))), rcpt);
        _expectBad(q, 0);

        q = _params(NATIVE, address(whype), 1e18, _hops(address(whype), _legs(_leg4(kHT, 10_000))), rcpt);
        _expectBad(q, 1e18); // HYPE -> WHYPE is the same asset

        q = _params(address(T), address(U), 1e18, _hops(address(whype), _legs(_leg4(kTU, 10_000))), rcpt);
        _expectBad(q, 0); // last hop output != tokenOut

        q = _params(address(T), address(U), 1e18, _hops(address(U), _legs(_leg4(kTU, 6000), _leg4(kTU, 3000))), rcpt);
        _expectBad(q, 0); // shares != 100%

        q = _params(address(T), address(U), 1e18, _hops(address(U), _legs(_leg4(kTU, 10_000), _leg4(kTU, 0))), rcpt);
        _expectBad(q, 0); // zero share

        q = p;
        q.maxSellTaxBps = 10_001;
        _expectBad(q, 0);

        q = _params(NATIVE, address(T), 1e18, _hops(address(T), _legs(_leg4(kHT, 10_000))), rcpt);
        _expectBad(q, 2e18); // msg.value mismatch

        q = p;
        _expectBad(q, 1); // value with ERC20 input

        q = _params(address(T), address(U), 1e18, new IArgusTypes.Hop[](0), rcpt);
        _expectBad(q, 0);
    }

    function _expectBad(IArgusTypes.SwapParams memory p, uint256 value) internal {
        vm.prank(user);
        vm.expectRevert(ArgusRouter.BadParams.selector);
        router.swapExactIn{value: value}(p);
    }

    function test_leg_mismatch_reverts() public {
        // T -> U hop but routed through a HYPE/T pool
        IArgusTypes.SwapParams memory p =
            _params(address(U), address(T), 1e18, _hops(address(T), _legs(_leg4(kHT, 10_000))), rcpt);
        vm.prank(user);
        vm.expectRevert(RouteExecutor.LegMismatch.selector);
        router.swapExactIn(p);
    }

    function test_pause_and_token_pause() public {
        IArgusTypes.SwapParams memory p =
            _params(address(T), address(U), 1e18, _hops(address(U), _legs(_leg4(kTU, 10_000))), rcpt);
        vm.prank(user);
        vm.expectPartialRevert(Ownable.OwnableUnauthorizedAccount.selector);
        router.pause();

        vm.prank(owner);
        router.pause();
        vm.prank(user);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        router.swapExactIn(p);
        vm.prank(owner);
        router.unpause();

        vm.prank(owner);
        router.setTokenPaused(address(U), true);
        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(ArgusRouter.TokenIsPaused.selector, address(U)));
        router.swapExactIn(p);
        vm.prank(owner);
        router.setTokenPaused(address(U), false);
        vm.prank(user);
        router.swapExactIn(p);
    }

    /* ------------------------------------------------------------------ */
    /*                            Access control                          */
    /* ------------------------------------------------------------------ */

    function test_self_only_entry_points() public {
        IArgusTypes.Leg memory l = _leg4(kHT, 10_000);
        vm.expectRevert(RouteExecutor.Unauthorized.selector);
        router.probeSell(l, address(T), 1);
        vm.expectRevert(RouteExecutor.Unauthorized.selector);
        router.probeExec(l, address(T), 1);
        vm.expectRevert(RouteExecutor.Unauthorized.selector);
        router.runCapture(_capture(NATIVE, 1, 0, _legs(l, l)), address(T));
        vm.expectRevert(RouteExecutor.Unauthorized.selector);
        router.donateLp(kHT, NATIVE, 1);
    }

    function test_unlockCallback_only_poolManager_during_swap() public {
        vm.expectRevert(RouteExecutor.Unauthorized.selector);
        router.unlockCallback("");
        vm.prank(address(pm));
        vm.expectRevert(RouteExecutor.Unauthorized.selector);
        router.unlockCallback("");
    }

    function test_v3_callback_only_active_pool() public {
        vm.expectRevert(RouteExecutor.Unauthorized.selector);
        router.uniswapV3SwapCallback(1, 0, "");
        vm.prank(address(v3));
        vm.expectRevert(RouteExecutor.Unauthorized.selector);
        router.uniswapV3SwapCallback(1, 0, "");
    }

    function test_v3_pool_asking_too_much_reverts() public {
        v3.setEvil(1);
        IArgusTypes.SwapParams memory p =
            _params(address(T), NATIVE, 1e18, _hops(NATIVE, _legs(_leg3(address(v3), 10_000))), rcpt);
        vm.prank(user);
        vm.expectRevert(RouteExecutor.BadDelta.selector);
        router.swapExactIn(p);
    }

    function test_v3_pool_double_callback_reverts() public {
        v3.setEvil(2);
        IArgusTypes.SwapParams memory p =
            _params(address(T), NATIVE, 1e18, _hops(NATIVE, _legs(_leg3(address(v3), 10_000))), rcpt);
        vm.prank(user);
        vm.expectRevert(RouteExecutor.Unauthorized.selector);
        router.swapExactIn(p);
    }

    function test_receive_rejects_strangers() public {
        vm.deal(user, 1 ether);
        vm.prank(user);
        (bool ok,) = address(router).call{value: 1}("");
        assertFalse(ok);
    }

    function test_reentrancy_blocked() public {
        ReentrantToken re = new ReentrantToken();
        re.mint(user, 10e18);
        vm.prank(user);
        re.approve(address(router), type(uint256).max);
        IArgusTypes.SwapParams memory inner =
            _params(address(T), address(U), 1e18, _hops(address(U), _legs(_leg4(kTU, 10_000))), rcpt);
        re.arm(address(router), abi.encodeCall(ArgusRouter.swapExactIn, (inner)));
        // outer swap: RE -> U through a pool that does not matter; the pull re-enters first
        IArgusTypes.SwapParams memory p =
            _params(address(re), address(U), 1e18, _hops(address(U), _legs(_leg4(kTU, 10_000))), rcpt);
        vm.prank(user);
        vm.expectRevert(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
        router.swapExactIn(p);
    }

    function test_admin_setters_and_caps() public {
        vm.startPrank(owner);
        vm.expectRevert(ArgusRouter.CapExceeded.selector);
        router.setLpShareBps(2001);
        router.setLpShareBps(2000);
        assertEq(router.lpShareBps(), 2000);
        vm.expectRevert(ArgusRouter.ZeroAddress.selector);
        router.setTreasury(address(0));
        router.setTreasury(address(0xBEEF));
        router.setStaking(staking);
        vm.stopPrank();
        (uint256 t, uint256 lp, uint256 pr) = router.traderShareOf(user);
        assertEq(t + lp + pr, 10_000);
        assertEq(t, 7000);
        assertEq(lp, 2000);
        assertEq(pr, 1000);
    }

    function test_rescue_stray_tokens() public {
        T.mint(address(router), 5);
        vm.prank(owner);
        router.rescue(address(T), owner, 5);
        assertEq(T.balanceOf(owner), 5);
    }

    /* ------------------------------------------------------------------ */
    /*                                 Shield                             */
    /* ------------------------------------------------------------------ */

    function _trapPool(uint256 buyTax, uint256 sellTax) internal returns (TrapToken trap, MockV2Pair pair) {
        trap = new TrapToken();
        pair = new MockV2Pair(address(trap), address(whype));
        trap.transfer(address(pair), 1000e18);
        whype.transfer(address(pair), 100e18);
        pair.sync();
        trap.setPair(address(pair), true);
        trap.setTaxes(buyTax, sellTax);
    }

    function _buyTrap(TrapToken trap, MockV2Pair pair, uint16 maxTax) internal returns (uint256) {
        IArgusTypes.SwapParams memory p =
            _params(NATIVE, address(trap), 1e18, _hops(address(trap), _legs(_leg2(address(pair), 10_000, 3000))), rcpt);
        p.maxSellTaxBps = maxTax;
        vm.prank(user);
        return router.swapExactIn{value: 1e18}(p);
    }

    function test_shield_passes_clean_token() public {
        (TrapToken trap, MockV2Pair pair) = _trapPool(0, 0);
        uint256 out = _buyTrap(trap, pair, 1000);
        assertGt(out, 0);
        _assertRouterEmpty(_arr(address(trap)));
    }

    function test_shield_blocks_high_sell_tax() public {
        (TrapToken trap, MockV2Pair pair) = _trapPool(0, 5000);
        vm.expectPartialRevert(ShieldProbe.ShieldBlocked.selector);
        _buyTrap(trap, pair, 1000);
    }

    function test_shield_measures_tax() public {
        (TrapToken trap, MockV2Pair pair) = _trapPool(0, 2000);
        // round trip = 20% tax + 2 x 0.3% fee - the favourable post-buy price (~1% impact on this pool)
        try this.buyTrapExternal(trap, pair, 1000) {
            fail();
        } catch (bytes memory r) {
            assertEq(bytes4(r), ShieldProbe.ShieldBlocked.selector);
            (, uint256 tax) = abi.decode(_slice(r), (address, uint256));
            assertGt(tax, 1900);
            assertLt(tax, 2080);
        }
        // and passes when the user accepts 25%
        _buyTrap(trap, pair, 2500);
    }

    function buyTrapExternal(TrapToken trap, MockV2Pair pair, uint16 maxTax) external returns (uint256) {
        return _buyTrap(trap, pair, maxTax);
    }

    function test_shield_blocks_honeypot_and_forged_probe_result() public {
        (TrapToken trap, MockV2Pair pair) = _trapPool(0, 0);
        trap.setBlockSells(true, false);
        vm.expectRevert(abi.encodeWithSelector(ShieldProbe.ShieldBlocked.selector, address(trap), 10_000));
        _buyTrap(trap, pair, 9_999);

        // the token forges ProbeResult(1e30, true) revert data: still blocked
        trap.setBlockSells(true, true);
        vm.expectRevert(abi.encodeWithSelector(ShieldProbe.ShieldBlocked.selector, address(trap), 10_000));
        _buyTrap(trap, pair, 9_999);
    }

    function test_shield_buy_tax_counts() public {
        (TrapToken trap, MockV2Pair pair) = _trapPool(3000, 0);
        vm.expectPartialRevert(ShieldProbe.ShieldBlocked.selector);
        _buyTrap(trap, pair, 1000);
    }

    function test_shield_v4_fot_token_blocked() public {
        TrapToken trap = new TrapToken();
        PoolKey memory k = _key(address(trap), NATIVE, 3000, 60, address(0));
        trap.approve(address(lpr), type(uint256).max);
        _initLiq(k, 100e18);
        trap.setPair(address(pm), true);
        trap.setTaxes(0, 100); // 1% on transfers into the PoolManager (sells)
        IArgusTypes.SwapParams memory p =
            _params(NATIVE, address(trap), 1e18, _hops(address(trap), _legs(_leg4(k, 10_000))), rcpt);
        p.maxSellTaxBps = 5000;
        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(ShieldProbe.ShieldBlocked.selector, address(trap), 10_000));
        router.swapExactIn{value: 1e18}(p);
    }

    function test_shield_off_lets_honeypot_through() public {
        (TrapToken trap, MockV2Pair pair) = _trapPool(0, 0);
        trap.setBlockSells(true, false);
        assertGt(_buyTrap(trap, pair, 10_000), 0);
    }

    function _slice(bytes memory r) internal pure returns (bytes memory o) {
        o = new bytes(r.length - 4);
        for (uint256 i; i < o.length; ++i) {
            o[i] = r[i + 4];
        }
    }

    /* ------------------------------------------------------------------ */
    /*                                Capture                             */
    /* ------------------------------------------------------------------ */

    /// @dev User buys T with 50 HYPE on the native v4 pool, which leaves T cheaper on the v2 pair.
    function _buyWithCapture(uint256 capAmount, uint256 minProfit) internal returns (uint256 out) {
        IArgusTypes.SwapParams memory p =
            _params(NATIVE, address(T), 50e18, _hops(address(T), _legs(_leg4(kHT, 10_000))), rcpt);
        if (capAmount != 0) {
            p.capture = _capture(NATIVE, capAmount, minProfit, _legs(_leg2(address(v2), 0, 3000), _leg4(kHT, 0)));
        }
        vm.prank(user);
        out = router.swapExactIn{value: 50e18}(p);
    }

    function test_capture_pays_trader_protocol_lp() public {
        uint256 snap = vm.snapshotState();
        uint256 plain = _buyWithCapture(0, 0);
        vm.revertToState(snap);

        uint256 tre0 = address(treasury).balance;
        vm.expectEmit(true, true, false, false, address(router));
        emit ArgusRouter.Capture(user, address(whype), new bytes32[](0), 0, 0, 0, 0, false);
        uint256 out = _buyWithCapture(10e18, 1);

        assertEq(out, plain, "user's T output unchanged by the capture");
        uint256 cash = rcpt.balance;
        uint256 prot = address(treasury).balance - tre0;
        assertGt(cash, 0, "cashback paid in HYPE");
        // 70 / 20 / 10 with LP donated to the v4 pool
        assertApproxEqAbs(cash * 2000, prot * 7000, 7000 * 3, "trader:protocol = 70:20");
        _assertRouterEmpty(_tokens());
    }

    function test_capture_best_size_beats_plain_value() public {
        // the value received (T + HYPE cashback) beats the no-capture swap
        uint256 snap = vm.snapshotState();
        uint256 plain = _buyWithCapture(0, 0);
        vm.revertToState(snap);
        uint256 best;
        uint256 bestAmt;
        for (uint256 a = 2e18; a <= 30e18; a += 4e18) {
            uint256 s = vm.snapshotState();
            _buyWithCapture(a, 1);
            if (rcpt.balance > best) {
                best = rcpt.balance;
                bestAmt = a;
            }
            vm.revertToState(s);
        }
        assertGt(best, 0.05e18, "meaningful cashback");
        uint256 out = _buyWithCapture(bestAmt, 1);
        assertEq(out, plain);
        emit log_named_uint("best capture size (HYPE)", bestAmt);
        emit log_named_uint("cashback (wei HYPE)", best);
    }

    function test_capture_unprofitable_is_skipped() public {
        uint256 snap = vm.snapshotState();
        uint256 plain = _buyWithCapture(0, 0);
        vm.revertToState(snap);
        // reversed direction: buy T on the expensive pool and sell on the cheap one = loss
        IArgusTypes.SwapParams memory p =
            _params(NATIVE, address(T), 50e18, _hops(address(T), _legs(_leg4(kHT, 10_000))), rcpt);
        p.capture = _capture(NATIVE, 10e18, 1, _legs(_leg4(kHT, 0), _leg2(address(v2), 0, 3000)));
        // the loss surfaces as a failed repayment (insufficient balance) -> skipped
        vm.expectEmit(true, false, false, false, address(router));
        emit ArgusRouter.CaptureSkipped(user, bytes4(0));
        vm.prank(user);
        uint256 out = router.swapExactIn{value: 50e18}(p);
        assertEq(out, plain);
        assertEq(rcpt.balance, 0);
        _assertRouterEmpty(_tokens());
    }

    function test_capture_minProfit_respected() public {
        _buyWithCapture(10e18, 1000e18); // impossible minProfit -> skipped
        assertEq(rcpt.balance, 0);
        _assertRouterEmpty(_tokens());
    }

    function test_capture_bad_plans_are_skipped_not_reverted() public {
        IArgusTypes.SwapParams memory p =
            _params(NATIVE, address(T), 5e18, _hops(address(T), _legs(_leg4(kHT, 10_000))), rcpt);
        // one-leg cycle
        p.capture = _capture(NATIVE, 1e18, 1, _legs(_leg4(kHT, 0)));
        vm.prank(user);
        router.swapExactIn{value: 5e18}(p);
        // cycle that does not return to the asset
        p.capture = _capture(NATIVE, 1e18, 1, _legs(_leg4(kHT, 0), _leg4(kTU, 0)));
        vm.prank(user);
        router.swapExactIn{value: 5e18}(p);
        // pool with no code
        p.capture = _capture(NATIVE, 1e18, 1, _legs(_leg2(address(0xdead), 0, 3000), _leg4(kHT, 0)));
        vm.prank(user);
        router.swapExactIn{value: 5e18}(p);
        // more than the PoolManager holds
        p.capture = _capture(NATIVE, 1e30, 1, _legs(_leg2(address(v2), 0, 3000), _leg4(kHT, 0)));
        vm.prank(user);
        router.swapExactIn{value: 5e18}(p);
        _assertRouterEmpty(_tokens());
    }

    function test_capture_on_sell_adds_to_output() public {
        // user sells T for HYPE on the v2 pair (T gets cheaper there) -> buy T on v2, sell on v4 native pool
        IArgusTypes.SwapParams memory p =
            _params(address(T), NATIVE, 50e18, _hops(NATIVE, _legs(_leg2(address(v2), 10_000, 3000))), rcpt);
        uint256 snap = vm.snapshotState();
        vm.prank(user);
        uint256 plain = router.swapExactIn(p);
        vm.revertToState(snap);
        p.capture = _capture(NATIVE, 5e18, 1, _legs(_leg2(address(v2), 0, 3000), _leg4(kHT, 0)));
        uint256 tre0 = address(treasury).balance;
        vm.prank(user);
        uint256 out = router.swapExactIn(p);
        assertGt(out, plain, "cashback added to HYPE output");
        assertGt(address(treasury).balance, tre0);
        assertEq(rcpt.balance, out);
        _assertRouterEmpty(_tokens());
    }

    function test_capture_lp_to_treasury_when_no_v4_pool() public {
        // capture between v2 and v3 only: LP share cannot be donated -> treasury gets protocol + LP
        IArgusTypes.SwapParams memory p =
            _params(NATIVE, address(T), 30e18, _hops(address(T), _legs(_leg3(address(v3), 10_000))), rcpt);
        p.capture = _capture(NATIVE, 5e18, 1, _legs(_leg2(address(v2), 0, 3000), _leg3(address(v3), 0)));
        uint256 tre0 = address(treasury).balance;
        vm.prank(user);
        router.swapExactIn{value: 30e18}(p);
        uint256 cash = rcpt.balance;
        uint256 toTre = address(treasury).balance - tre0;
        assertGt(cash, 0);
        // trader 70 vs treasury 30
        assertApproxEqAbs(cash * 3000, toTre * 7000, 7000 * 3);
        _assertRouterEmpty(_tokens());
    }

    function test_capture_with_staking_tier() public {
        MockERC20 argus = new MockERC20("Argus", "ARGUS", 18);
        vm.prank(owner);
        staking.setArgusToken(address(argus));
        argus.mint(user, 5_000_000e18);
        vm.startPrank(user);
        argus.approve(address(staking), type(uint256).max);
        staking.stake(5_000_000e18);
        vm.stopPrank();
        (uint256 t,, uint256 pr) = router.traderShareOf(user);
        assertEq(t, 8000);
        assertEq(pr, 1000);
        uint256 tre0 = address(treasury).balance;
        _buyWithCapture(10e18, 1);
        uint256 cash = rcpt.balance;
        uint256 prot = address(treasury).balance - tre0;
        assertApproxEqAbs(cash * 1000, prot * 8000, 8000 * 3, "80:10");
    }

    /* ------------------------------------------------------------------ */
    /*                                 Fuzz                               */
    /* ------------------------------------------------------------------ */

    function testFuzz_split_route_never_strands_funds(uint16 s1, uint16 s2, uint96 amt) public {
        s1 = uint16(bound(s1, 1, 9_998));
        s2 = uint16(bound(s2, 1, 9_999 - s1));
        uint16 s3 = 10_000 - s1 - s2;
        uint256 a = bound(amt, 1e12, 20e18);
        IArgusTypes.SwapParams memory p = _params(
            NATIVE,
            address(T),
            a,
            _hops(address(T), _legs(_leg4(kHT, s1), _leg2(address(v2), s2, 3000), _leg3(address(v3), s3))),
            rcpt
        );
        vm.prank(user);
        uint256 out = router.swapExactIn{value: a}(p);
        assertEq(T.balanceOf(rcpt), out);
        _assertRouterEmpty(_tokens());
    }
}
