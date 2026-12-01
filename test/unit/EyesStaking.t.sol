// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {EyesStaking} from "../../src/EyesStaking.sol";
import {MockERC20} from "../mocks/Tokens.sol";

contract EyesStakingTest is Test {
    EyesStaking internal s;
    MockERC20 internal argus;
    address internal owner = makeAddr("owner");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");

    function setUp() public {
        s = new EyesStaking(owner);
        argus = new MockERC20("Argus", "ARGUS", 18);
        vm.prank(owner);
        s.setArgusToken(address(argus));
        address[3] memory us = [alice, bob, carol];
        for (uint256 i; i < 3; ++i) {
            argus.mint(us[i], 1e27);
            vm.prank(us[i]);
            argus.approve(address(s), type(uint256).max);
        }
        vm.deal(address(this), 1e30);
    }

    function _stake(address u, uint256 a) internal {
        vm.prank(u);
        s.stake(a);
    }

    function test_token_set_once() public {
        vm.prank(owner);
        vm.expectRevert(EyesStaking.TokenAlreadySet.selector);
        s.setArgusToken(address(1));
        EyesStaking fresh = new EyesStaking(owner);
        vm.expectRevert(EyesStaking.TokenNotSet.selector);
        fresh.stake(1);
        vm.prank(alice);
        vm.expectPartialRevert(Ownable.OwnableUnauthorizedAccount.selector);
        fresh.setArgusToken(address(argus));
    }

    function test_tiers_default() public {
        assertEq(s.traderShareBps(alice), 7000);
        _stake(alice, 99_999e18);
        assertEq(s.traderShareBps(alice), 7000);
        _stake(alice, 1e18);
        assertEq(s.traderShareBps(alice), 7400);
        assertEq(s.tierOf(alice), 1);
        _stake(bob, 1_000_000e18);
        assertEq(s.traderShareBps(bob), 7700);
        _stake(carol, 5_000_000e18);
        assertEq(s.traderShareBps(carol), 8000);
        assertEq(s.tierOf(carol), 3);
    }

    function test_setTiers_validation() public {
        EyesStaking.Tier[4] memory t;
        t[0] = EyesStaking.Tier(0, 7000);
        t[1] = EyesStaking.Tier(10e18, 7500);
        t[2] = EyesStaking.Tier(20e18, 8000);
        t[3] = EyesStaking.Tier(30e18, 9000);
        vm.prank(owner);
        s.setTiers(t);
        _stake(alice, 30e18);
        assertEq(s.traderShareBps(alice), 9000);

        EyesStaking.Tier[4] memory bad = t;
        bad[3].traderBps = 9001; // above cap
        _expectBadTiers(bad);
        bad = t;
        bad[0].traderBps = 5999; // below floor
        _expectBadTiers(bad);
        bad = t;
        bad[0].threshold = 1; // tier 0 must start at 0
        _expectBadTiers(bad);
        bad = t;
        bad[2].threshold = 10e18; // not increasing
        _expectBadTiers(bad);
        bad = t;
        bad[2].traderBps = 7400; // share decreasing
        _expectBadTiers(bad);
    }

    function _expectBadTiers(EyesStaking.Tier[4] memory t) internal {
        vm.prank(owner);
        vm.expectRevert(EyesStaking.BadTiers.selector);
        s.setTiers(t);
    }

    function test_rewards_pro_rata() public {
        _stake(alice, 100e18);
        _stake(bob, 300e18);
        s.notifyReward{value: 4 ether}();
        assertEq(s.earned(alice), 1 ether);
        assertEq(s.earned(bob), 3 ether);
        uint256 b0 = alice.balance;
        vm.prank(alice);
        s.claim();
        assertEq(alice.balance - b0, 1 ether);
        assertEq(s.earned(alice), 0);
    }

    function test_late_staker_gets_nothing_from_past_rewards() public {
        _stake(alice, 100e18);
        s.notifyReward{value: 1 ether}();
        _stake(bob, 100e18);
        assertEq(s.earned(bob), 0);
        s.notifyReward{value: 2 ether}();
        assertEq(s.earned(alice), 2 ether);
        assertEq(s.earned(bob), 1 ether);
    }

    function test_rewards_queued_when_nobody_staked() public {
        s.notifyReward{value: 5 ether}();
        assertEq(s.queuedRewards(), 5 ether);
        _stake(alice, 1e18);
        assertEq(s.earned(alice), 0);
        s.notifyReward{value: 1 ether}();
        assertEq(s.earned(alice), 6 ether);
        assertEq(s.queuedRewards(), 0);
    }

    function test_unstake_cooldown() public {
        _stake(alice, 100e18);
        vm.prank(alice);
        vm.expectPartialRevert(EyesStaking.CooldownActive.selector);
        s.unstake(1);
        uint256 t0 = block.timestamp;
        vm.warp(t0 + 1 days);
        uint256 b0 = argus.balanceOf(alice);
        vm.prank(alice);
        s.unstake(40e18);
        assertEq(argus.balanceOf(alice) - b0, 40e18);
        assertEq(s.balanceOf(alice), 60e18);
        assertEq(s.totalStaked(), 60e18);
        // restaking restarts the cooldown
        _stake(alice, 1);
        vm.prank(alice);
        vm.expectPartialRevert(EyesStaking.CooldownActive.selector);
        s.unstake(1);
        vm.warp(t0 + 2 days);
        vm.prank(alice);
        vm.expectRevert(EyesStaking.InsufficientStake.selector);
        s.unstake(61e18);
    }

    function test_unstake_keeps_earned() public {
        _stake(alice, 100e18);
        s.notifyReward{value: 1 ether}();
        vm.warp(block.timestamp + 2 days);
        vm.prank(alice);
        s.unstake(100e18);
        assertEq(s.earned(alice), 1 ether);
        s.notifyReward{value: 1 ether}(); // nobody staked -> queued
        assertEq(s.earned(alice), 1 ether);
        vm.prank(alice);
        assertEq(s.claim(), 1 ether);
    }

    function test_cooldown_cap_and_rescue_rules() public {
        vm.startPrank(owner);
        vm.expectRevert(EyesStaking.BadTiers.selector);
        s.setCooldown(31 days);
        s.setCooldown(0);
        vm.expectRevert(EyesStaking.CannotRescueStake.selector);
        s.rescue(address(argus), owner, 1);
        MockERC20 other = new MockERC20("X", "X", 18);
        other.mint(address(s), 5);
        s.rescue(address(other), owner, 5);
        vm.stopPrank();
        assertEq(other.balanceOf(owner), 5);
    }

    function test_claim_reentrancy_safe() public {
        Reclaimer r = new Reclaimer(s);
        argus.mint(address(r), 10e18);
        r.go(address(argus));
        s.notifyReward{value: 1 ether}();
        r.claim();
        assertEq(address(r).balance, 1 ether); // the nested claim was blocked and did not double pay
        assertEq(address(s).balance, 0);
    }

    /// @dev Conservation: claimed + claimable + queued == notified, for any sequence of stakes and rewards.
    function testFuzz_reward_conservation(uint96[3] calldata stakes, uint96[4] calldata rewards, uint8 order) public {
        address[3] memory us = [alice, bob, carol];
        uint256 total;
        for (uint256 i; i < 4; ++i) {
            if (i < 3) {
                uint256 a = bound(stakes[i], 1, 1e27);
                _stake(us[(i + order) % 3], a);
            }
            uint256 r = bound(rewards[i], 0, 1e24);
            total += r;
            s.notifyReward{value: r}();
        }
        uint256 claimable;
        for (uint256 i; i < 3; ++i) {
            claimable += s.earned(us[i]);
        }
        // rounding never over-allocates
        assertLe(claimable + s.queuedRewards(), total);
        // and loses at most a few wei per staker per notify
        assertGe(claimable + s.queuedRewards() + 16, total);
        uint256 paid;
        for (uint256 i; i < 3; ++i) {
            uint256 b0 = us[i].balance;
            vm.prank(us[i]);
            s.claim();
            paid += us[i].balance - b0;
        }
        assertEq(paid, claimable);
        assertGe(address(s).balance, s.queuedRewards());
    }

    function testFuzz_tier_monotonic(uint256 a, uint256 b) public {
        a = bound(a, 1, 1e27);
        b = bound(b, a, 1e27);
        _stake(alice, a);
        _stake(bob, b);
        assertLe(s.traderShareBps(alice), s.traderShareBps(bob));
    }
}

contract Reclaimer {
    EyesStaking internal s;
    bool internal inside;

    constructor(EyesStaking s_) {
        s = s_;
    }

    function go(address token) external {
        MockERC20(token).approve(address(s), type(uint256).max);
        s.stake(10e18);
    }

    function claim() external {
        s.claim();
    }

    receive() external payable {
        if (!inside) {
            inside = true;
            try s.claim() {} catch {}
        }
    }
}
