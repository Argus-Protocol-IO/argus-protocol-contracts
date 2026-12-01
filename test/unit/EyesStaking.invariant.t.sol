// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {EyesStaking} from "../../src/EyesStaking.sol";
import {MockERC20} from "../mocks/Tokens.sol";

/// @notice Random stake / unstake / notify / claim sequences.
contract StakingHandler is Test {
    EyesStaking public s;
    MockERC20 public argus;
    address[4] public actors;
    uint256 public notified;
    uint256 public claimed;
    uint256 public staked;

    constructor(EyesStaking s_, MockERC20 a_) {
        s = s_;
        argus = a_;
        for (uint256 i; i < 4; ++i) {
            actors[i] = address(uint160(0xA11CE + i));
            a_.mint(actors[i], 1e30);
            vm.prank(actors[i]);
            a_.approve(address(s_), type(uint256).max);
        }
        vm.deal(address(this), 1e30);
    }

    function stake(uint256 who, uint256 amt) external {
        address a = actors[who % 4];
        amt = bound(amt, 1, 1e27);
        vm.prank(a);
        s.stake(amt);
        staked += amt;
    }

    function unstake(uint256 who, uint256 amt) external {
        address a = actors[who % 4];
        uint256 b = s.balanceOf(a);
        if (b == 0) return;
        amt = bound(amt, 1, b);
        vm.warp(block.timestamp + 1 days);
        vm.prank(a);
        s.unstake(amt);
        staked -= amt;
    }

    function notify(uint256 amt) external {
        amt = bound(amt, 0, 1e24);
        s.notifyReward{value: amt}();
        notified += amt;
    }

    function claim(uint256 who) external {
        address a = actors[who % 4];
        uint256 b0 = a.balance;
        vm.prank(a);
        s.claim();
        claimed += a.balance - b0;
    }

    function totalEarned() external view returns (uint256 t) {
        for (uint256 i; i < 4; ++i) {
            t += s.earned(actors[i]);
        }
    }
}

contract EyesStakingInvariantTest is Test {
    EyesStaking internal s;
    MockERC20 internal argus;
    StakingHandler internal h;

    function setUp() public {
        s = new EyesStaking(address(this));
        argus = new MockERC20("Argus", "ARGUS", 18);
        s.setArgusToken(address(argus));
        h = new StakingHandler(s, argus);
        targetContract(address(h));
    }

    /// HYPE held always covers every claim plus queued rewards (no over-allocation).
    function invariant_solvent() public view {
        assertGe(address(s).balance, h.totalEarned() + s.queuedRewards());
    }

    /// Everything notified is either claimed, claimable, queued, or lost to rounding dust only.
    function invariant_conservation() public view {
        uint256 accounted = h.claimed() + h.totalEarned() + s.queuedRewards();
        assertLe(accounted, h.notified());
        assertEq(address(s).balance + h.claimed(), h.notified());
    }

    /// Staked principal is fully backed.
    function invariant_principal() public view {
        assertEq(s.totalStaked(), h.staked());
        assertEq(argus.balanceOf(address(s)), s.totalStaked());
    }
}
