// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {PoolModifyLiquidityTest} from "v4-core/test/PoolModifyLiquidityTest.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Vm} from "forge-std/Vm.sol";

import {ForkBase} from "./ForkBase.sol";
import {IArgusTypes} from "../../src/interfaces/IArgusTypes.sol";
import {ISignatureTransfer} from "../../src/interfaces/IExternal.sol";
import {ArgusRouter} from "../../src/ArgusRouter.sol";
import {ShieldProbe} from "../../src/ShieldProbe.sol";
import {TrapToken} from "../mocks/Tokens.sol";

interface IV2Factory {
    function createPair(address a, address b, bool stable) external returns (address);
}

interface IV2Mint {
    function mint(address to) external returns (uint256);
}

interface IPermit2Domain {
    function DOMAIN_SEPARATOR() external view returns (bytes32);
}

/// @notice Capture, shield, Permit2 and treasury flows against live Elysium state.
contract ForkProtocolTest is ForkBase {
    receive() external payable {}

    /* ------------------------------------------------------------------ */
    /*                                Capture                             */
    /* ------------------------------------------------------------------ */

    uint256 internal constant BUY = 300 ether;

    /// @dev User buys KNTQ on the HYPE/KNTQ 0.30% v4 pool; the capture buys KNTQ on the deep WHYPE/KNTQ hooked v4
    ///      pool (flash-borrowing WHYPE from the PoolManager) and sells it back into the pool the user pushed up.
    function _buy(uint256 capAmt) internal returns (uint256 out) {
        IArgusTypes.SwapParams memory p = _params(NATIVE, KNTQ, BUY, _hops(KNTQ, _legs(_leg4(kKntqHype, 10_000))), rcpt);
        if (capAmt != 0) {
            p.capture = _capture(NATIVE, capAmt, 1, _legs(_leg4(kKntqWhype, 0), _leg4(kKntqHype, 0)));
        }
        vm.prank(user);
        out = router.swapExactIn{value: BUY}(p);
    }

    function test_fork_capture_two_v4_pools() public {
        uint256 s0 = vm.snapshotState();
        uint256 plain = _buy(0);
        vm.revertToState(s0);

        // off-chain sizing stand-in: grid search like the app's quote engine would
        uint256 best;
        uint256 bestAmt;
        for (uint256 a = 10 ether; a <= 200 ether; a += 10 ether) {
            uint256 s = vm.snapshotState();
            _buy(a);
            if (rcpt.balance > best) {
                best = rcpt.balance;
                bestAmt = a;
            }
            vm.revertToState(s);
        }
        assertGt(bestAmt, 0, "a profitable capture exists after a 300 HYPE buy");

        uint256 tre0 = address(treasury).balance;
        vm.recordLogs();
        uint256 g = gasleft();
        uint256 out = _buy(bestAmt);
        uint256 gasUsed = g - gasleft();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool lpDonated;
        bool seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == ArgusRouter.Capture.selector) {
                (,,,,, lpDonated) = abi.decode(logs[i].data, (bytes32[], uint256, uint256, uint256, uint256, bool));
                seen = true;
            }
        }
        assertTrue(seen, "Capture event");
        uint256 cash = rcpt.balance;
        uint256 toTreasury = address(treasury).balance - tre0;

        assertEq(out, plain, "KNTQ output identical to the no-capture swap");
        assertGt(cash, 0, "cashback paid");
        assertGt(toTreasury, 0, "protocol share paid");
        _assertRouterEmpty(_arr(KNTQ));

        emit log_named_decimal_uint("KNTQ out (with and without capture)", out, 18);
        emit log_named_decimal_uint("capture size HYPE", bestAmt, 18);
        emit log_named_decimal_uint("cashback to trader HYPE", cash, 18);
        emit log_named_decimal_uint("to treasury HYPE", toTreasury, 18);
        emit log_named_uint("gas: buy + capture", gasUsed);
        emit log_named_uint("LP share donated to v4 pool (1=yes)", lpDonated ? 1 : 0);
    }

    function test_fork_capture_v4_with_v3_pool() public {
        // capture between the WHYPE/KNTQ v3-interface pool and the v4 pool the user moved
        IArgusTypes.SwapParams memory p = _params(NATIVE, KNTQ, BUY, _hops(KNTQ, _legs(_leg4(kKntqHype, 10_000))), rcpt);
        uint256 s0 = vm.snapshotState();
        vm.prank(user);
        uint256 plain = router.swapExactIn{value: BUY}(p);
        vm.revertToState(s0);
        uint256 best;
        uint256 bestAmt;
        for (uint256 a = 5 ether; a <= 100 ether; a += 5 ether) {
            uint256 s = vm.snapshotState();
            p.capture = _capture(NATIVE, a, 1, _legs(_leg3(AMM_KNTQ_WHYPE, 0), _leg4(kKntqHype, 0)));
            vm.prank(user);
            router.swapExactIn{value: BUY}(p);
            if (rcpt.balance > best) {
                best = rcpt.balance;
                bestAmt = a;
            }
            vm.revertToState(s);
        }
        assertGt(bestAmt, 0, "v3<->v4 capture profitable");
        p.capture = _capture(NATIVE, bestAmt, 1, _legs(_leg3(AMM_KNTQ_WHYPE, 0), _leg4(kKntqHype, 0)));
        vm.prank(user);
        uint256 out = router.swapExactIn{value: BUY}(p);
        assertEq(out, plain);
        assertEq(rcpt.balance, best);
        _assertRouterEmpty(_arr(KNTQ));
        emit log_named_decimal_uint("v3<->v4 cashback HYPE", best, 18);
    }

    function test_fork_capture_never_hurts_when_no_gap() public {
        // a tiny buy leaves no profitable gap: the capture is skipped and output is unchanged
        IArgusTypes.SwapParams memory p =
            _params(NATIVE, KNTQ, 0.1 ether, _hops(KNTQ, _legs(_leg4(kKntqHype, 10_000))), rcpt);
        uint256 s0 = vm.snapshotState();
        vm.prank(user);
        uint256 plain = router.swapExactIn{value: 0.1 ether}(p);
        vm.revertToState(s0);
        p.capture = _capture(NATIVE, 50 ether, 1, _legs(_leg4(kKntqWhype, 0), _leg4(kKntqHype, 0)));
        vm.prank(user);
        uint256 out = router.swapExactIn{value: 0.1 ether}(p);
        assertEq(out, plain);
        assertEq(rcpt.balance, 0);
        _assertRouterEmpty(_arr(KNTQ));
    }

    /* ------------------------------------------------------------------ */
    /*                                 Shield                             */
    /* ------------------------------------------------------------------ */

    /// @dev A fresh token + pool deployed into the fork, on the real PoolManager.
    function _trapV4(uint256 sellTax, bool blockSells) internal returns (TrapToken trap, PoolKey memory k) {
        trap = new TrapToken();
        PoolModifyLiquidityTest lpr = new PoolModifyLiquidityTest(IPoolManager(PM));
        trap.setWhitelisted(address(lpr), true);
        trap.approve(address(lpr), type(uint256).max);
        k = PoolKey(Currency.wrap(address(0)), Currency.wrap(address(trap)), 3000, 60, IHooks(address(0)));
        IPoolManager(PM).initialize(k, SQRT_1_1);
        vm.deal(address(this), 1000 ether);
        lpr.modifyLiquidity{value: 200 ether}(k, IPoolManager.ModifyLiquidityParams(-887220, 887220, 100 ether, 0), "");
        trap.setPair(PM, true);
        trap.setTaxes(0, sellTax);
        trap.setBlockSells(blockSells, false);
    }

    function _buyTrap(TrapToken trap, PoolKey memory k, uint16 maxTax) internal returns (uint256) {
        IArgusTypes.SwapParams memory p =
            _params(NATIVE, address(trap), 1 ether, _hops(address(trap), _legs(_leg4(k, 10_000))), rcpt);
        p.maxSellTaxBps = maxTax;
        vm.prank(user);
        return router.swapExactIn{value: 1 ether}(p);
    }

    function test_fork_shield_passes_clean_token() public {
        (TrapToken trap, PoolKey memory k) = _trapV4(0, false);
        assertGt(_buyTrap(trap, k, 1000), 0);
        _assertRouterEmpty(_arr(address(trap)));
    }

    function test_fork_shield_blocks_honeypot_v4() public {
        (TrapToken trap, PoolKey memory k) = _trapV4(0, true);
        vm.expectRevert(abi.encodeWithSelector(ShieldProbe.ShieldBlocked.selector, address(trap), 10_000));
        _buyTrap(trap, k, 1000);
    }

    function test_fork_shield_blocks_fee_on_transfer_v4() public {
        (TrapToken trap, PoolKey memory k) = _trapV4(1000, false);
        vm.expectRevert(abi.encodeWithSelector(ShieldProbe.ShieldBlocked.selector, address(trap), 10_000));
        _buyTrap(trap, k, 5000);
    }

    function test_fork_shield_measures_tax_on_v2_pair() public {
        TrapToken trap = new TrapToken();
        address pair = IV2Factory(V2_FACTORY).createPair(address(trap), WHYPE, false);
        vm.deal(address(this), 100 ether);
        (bool ok,) = WHYPE.call{value: 10 ether}("");
        assertTrue(ok);
        trap.transfer(pair, 100_000 ether);
        IERC20(WHYPE).transfer(pair, 10 ether);
        IV2Mint(pair).mint(address(this));
        trap.setPair(pair, true);
        trap.setTaxes(0, 3000); // 30% sell tax

        IArgusTypes.SwapParams memory p =
            _params(NATIVE, address(trap), 0.1 ether, _hops(address(trap), _legs(_leg2(pair, 10_000, 0))), rcpt);
        p.maxSellTaxBps = 1000;
        vm.prank(user);
        vm.expectPartialRevert(ShieldProbe.ShieldBlocked.selector);
        router.swapExactIn{value: 0.1 ether}(p);

        trap.setTaxes(0, 0);
        vm.prank(user);
        assertGt(router.swapExactIn{value: 0.1 ether}(p), 0, "clean after the tax is removed");
        _assertRouterEmpty(_arr(address(trap)));
    }

    function test_fork_shield_real_tokens_pass() public {
        // live tokens pass a 10% shield through their real pools
        IArgusTypes.SwapParams memory p =
            _params(NATIVE, KNTQ, 5 ether, _hops(KNTQ, _legs(_leg4(kKntqWhype, 10_000))), rcpt);
        p.maxSellTaxBps = 1000;
        vm.prank(user);
        router.swapExactIn{value: 5 ether}(p);
        p = _params(NATIVE, EACCAT, 5 ether, _hops(EACCAT, _legs(_leg4(kEaccat, 10_000))), rcpt);
        p.maxSellTaxBps = 1000;
        vm.prank(user);
        router.swapExactIn{value: 5 ether}(p);
        _assertRouterEmpty(_arr(KNTQ, EACCAT));
    }

    /* ------------------------------------------------------------------ */
    /*                                Permit2                             */
    /* ------------------------------------------------------------------ */

    function test_fork_permit2_swap() public {
        (address signer, uint256 pk) = makeAddrAndKey("permit-user");
        uint256 bought = _buyFor(signer, kKntqHype, KNTQ, 5 ether);
        vm.prank(signer);
        IERC20(KNTQ).approve(PERMIT2, type(uint256).max);

        ISignatureTransfer.PermitTransferFrom memory permit = ISignatureTransfer.PermitTransferFrom(
            ISignatureTransfer.TokenPermissions(KNTQ, bought), 7, block.timestamp + 100
        );
        bytes32 tokenPerm =
            keccak256(abi.encode(keccak256("TokenPermissions(address token,uint256 amount)"), KNTQ, bought));
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256(
                    "PermitTransferFrom(TokenPermissions permitted,address spender,uint256 nonce,uint256 deadline)TokenPermissions(address token,uint256 amount)"
                ),
                tokenPerm,
                address(router),
                uint256(7),
                block.timestamp + 100
            )
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", IPermit2Domain(PERMIT2).DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);

        IArgusTypes.SwapParams memory p =
            _params(KNTQ, NATIVE, bought, _hops(NATIVE, _legs(_leg4(kKntqHype, 10_000))), rcpt);
        vm.prank(signer);
        uint256 out = router.swapExactInWithPermit2(p, permit, abi.encodePacked(r, s, v));
        assertGt(out, 4.9 ether);
        assertEq(IERC20(KNTQ).balanceOf(signer), 0);
        _assertRouterEmpty(_arr(KNTQ));

        // replay fails (nonce used)
        vm.prank(signer);
        vm.expectRevert();
        router.swapExactInWithPermit2(p, permit, abi.encodePacked(r, s, v));
    }

    /* ------------------------------------------------------------------ */
    /*                                Treasury                            */
    /* ------------------------------------------------------------------ */

    function test_fork_treasury_convert_distribute_buyback() public {
        // stand-in for $ARGUS: a live Montra token (EACCAT), so the buyback runs through a real Montra pool
        address staker = makeAddr("staker");
        uint256 eac = _buyFor(staker, kEaccat, EACCAT, 10 ether);
        vm.startPrank(owner);
        staking.setArgusToken(EACCAT);
        treasury.setArgusToken(EACCAT);
        vm.stopPrank();
        vm.startPrank(staker);
        IERC20(EACCAT).approve(address(staking), type(uint256).max);
        staking.stake(eac);
        vm.stopPrank();

        // treasury holds KNTQ (a protocol share in a non-HYPE asset)
        uint256 k = _buyFor(address(this), kKntqHype, KNTQ, 20 ether);
        IERC20(KNTQ).transfer(address(treasury), k);

        uint256 dead0 = IERC20(EACCAT).balanceOf(treasury.DEAD());
        uint256 supply0 = IERC20(EACCAT).totalSupply();
        vm.prank(owner);
        treasury.distribute(
            KNTQ,
            _hops(NATIVE, _legs(_leg4(kKntqHype, 10_000))),
            19 ether,
            _hops(EACCAT, _legs(_leg4(kEaccat, 10_000))),
            1,
            block.timestamp + 60
        );
        uint256 rewards = staking.earned(staker);
        assertGt(rewards, 9.5 ether, "~50% of ~19.8 HYPE to stakers");
        assertTrue(
            IERC20(EACCAT).totalSupply() < supply0 || IERC20(EACCAT).balanceOf(treasury.DEAD()) > dead0,
            "bought tokens burned"
        );
        assertEq(IERC20(EACCAT).balanceOf(address(treasury)), 0);
        assertEq(IERC20(KNTQ).balanceOf(address(treasury)), 0);
        assertEq(address(treasury).balance, 0);
        _assertRouterEmpty(_arr(KNTQ, EACCAT));

        uint256 b0 = staker.balance;
        vm.prank(staker);
        staking.claim();
        assertEq(staker.balance - b0, rewards);
    }
}
