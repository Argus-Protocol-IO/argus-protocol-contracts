// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {LocalSetup} from "./LocalSetup.sol";
import {IArgusTypes} from "../../src/interfaces/IArgusTypes.sol";
import {ArgusTreasury} from "../../src/ArgusTreasury.sol";
import {MockERC20} from "../mocks/Tokens.sol";
import {MockV2Pair} from "../mocks/Pools.sol";

/// @notice $ARGUS without a burn function (buyback must fall back to the dead address).
contract NoBurnToken is MockERC20 {
    constructor() MockERC20("Argus", "ARGUS", 18) {}

    function burn(uint256) external pure override {
        revert("no burn");
    }
}

contract ArgusTreasuryTest is LocalSetup {
    MockERC20 internal argus;
    MockV2Pair internal argusPair;
    address internal staker = makeAddr("staker");

    function setUp() public override {
        super.setUp();
        argus = new MockERC20("Argus", "ARGUS", 18);
        argus.mint(address(this), 1e27);
        argusPair = new MockV2Pair(address(whype), address(argus));
        whype.transfer(address(argusPair), 100e18);
        argus.transfer(address(argusPair), 1_000_000e18);
        argusPair.sync();

        vm.prank(owner);
        staking.setArgusToken(address(argus));
        argus.transfer(staker, 1000e18);
        vm.startPrank(staker);
        argus.approve(address(staking), type(uint256).max);
        staking.stake(1000e18);
        vm.stopPrank();
    }

    function _noHops() internal pure returns (IArgusTypes.Hop[] memory h) {}

    function test_distribute_native_splits_and_burns() public {
        vm.prank(owner);
        treasury.setArgusToken(address(argus));
        vm.deal(address(treasury), 10 ether);
        IArgusTypes.Hop[] memory bb = _hops(address(argus), _legs(_leg2(address(argusPair), 10_000, 3000)));
        uint256 supply0 = argus.totalSupply();
        vm.prank(owner);
        treasury.distribute(address(0), _noHops(), 0, bb, 1, block.timestamp);
        assertEq(staking.earned(staker), 5 ether, "50% to stakers");
        assertLt(argus.totalSupply(), supply0, "bought $ARGUS burned");
        assertEq(argus.balanceOf(address(treasury)), 0);
        assertEq(address(treasury).balance, 0);
        _assertRouterEmpty(_arr(address(argus)));
    }

    function test_distribute_converts_token_first() public {
        vm.prank(owner);
        treasury.setArgusToken(address(argus));
        T.transfer(address(treasury), 10e18);
        IArgusTypes.Hop[] memory conv = _hops(address(0), _legs(_leg4(kHT, 10_000)));
        IArgusTypes.Hop[] memory bb = _hops(address(argus), _legs(_leg2(address(argusPair), 10_000, 3000)));
        vm.prank(owner);
        treasury.distribute(address(T), conv, 9e18, bb, 1, block.timestamp);
        assertEq(T.balanceOf(address(treasury)), 0);
        assertApproxEqRel(staking.earned(staker), 4.95e18, 0.01e18);
        assertEq(T.allowance(address(treasury), address(router)), 0, "approval reset");
    }

    function test_distribute_unwraps_whype() public {
        whype.transfer(address(treasury), 2e18);
        vm.prank(owner);
        treasury.distribute(address(whype), _noHops(), 0, _noHops(), 0, block.timestamp);
        assertEq(staking.earned(staker), 1e18);
        assertEq(treasury.pendingBuyback(), 1e18, "no $ARGUS yet: buyback half pending");
        assertEq(address(treasury).balance, 1e18);
    }

    function test_pending_buyback_spent_after_token_set() public {
        vm.deal(address(treasury), 4 ether);
        vm.prank(owner);
        treasury.distribute(address(0), _noHops(), 0, _noHops(), 0, block.timestamp);
        assertEq(treasury.pendingBuyback(), 2 ether);
        vm.deal(address(treasury), address(treasury).balance + 2 ether);
        vm.startPrank(owner);
        treasury.setArgusToken(address(argus));
        treasury.distribute(
            address(0),
            _noHops(),
            0,
            _hops(address(argus), _legs(_leg2(address(argusPair), 10_000, 3000))),
            1,
            block.timestamp
        );
        vm.stopPrank();
        assertEq(staking.earned(staker), 3 ether);
        assertEq(treasury.pendingBuyback(), 0);
        assertEq(address(treasury).balance, 0);
    }

    function test_buyback_falls_back_to_dead_without_burn() public {
        NoBurnToken nb = new NoBurnToken();
        nb.mint(address(this), 1e27);
        MockV2Pair pair = new MockV2Pair(address(whype), address(nb));
        whype.transfer(address(pair), 100e18);
        nb.transfer(address(pair), 1_000_000e18);
        pair.sync();
        vm.prank(owner);
        treasury.setArgusToken(address(nb));
        vm.deal(address(treasury), 2 ether);
        vm.prank(owner);
        treasury.distribute(
            address(0), _noHops(), 0, _hops(address(nb), _legs(_leg2(address(pair), 10_000, 3000))), 1, block.timestamp
        );
        assertGt(nb.balanceOf(treasury.DEAD()), 0);
        assertEq(nb.balanceOf(address(treasury)), 0);
    }

    function test_access_and_rescue_rules() public {
        vm.prank(user);
        vm.expectPartialRevert(Ownable.OwnableUnauthorizedAccount.selector);
        treasury.distribute(address(0), _noHops(), 0, _noHops(), 0, block.timestamp);

        vm.startPrank(owner);
        treasury.setArgusToken(address(argus));
        vm.expectRevert(ArgusTreasury.TokenAlreadySet.selector);
        treasury.setArgusToken(address(T));
        vm.expectRevert(ArgusTreasury.NotRescuable.selector);
        treasury.rescue(address(0), owner, 1);
        vm.expectRevert(ArgusTreasury.NotRescuable.selector);
        treasury.rescue(address(whype), owner, 1);
        vm.expectRevert(ArgusTreasury.NotRescuable.selector);
        treasury.rescue(address(argus), owner, 1);
        U.mint(address(treasury), 7);
        treasury.rescue(address(U), owner, 7);
        vm.expectRevert(ArgusTreasury.NothingToDistribute.selector);
        treasury.distribute(address(0), _noHops(), 0, _noHops(), 0, block.timestamp);
        vm.stopPrank();
        assertEq(U.balanceOf(owner), 7);
    }

    function test_bad_routes_rejected() public {
        T.transfer(address(treasury), 1e18);
        vm.startPrank(owner);
        // conversion must end in native HYPE
        vm.expectRevert(ArgusTreasury.BadRoute.selector);
        treasury.convert(address(T), _hops(address(U), _legs(_leg4(kTU, 10_000))), 0, block.timestamp);
        treasury.setArgusToken(address(argus));
        vm.deal(address(treasury), 1 ether);
        // buyback must end in $ARGUS
        vm.expectRevert(ArgusTreasury.BadRoute.selector);
        treasury.distribute(address(0), _noHops(), 0, _hops(address(T), _legs(_leg4(kHT, 10_000))), 0, block.timestamp);
        vm.stopPrank();
    }

    function test_protocol_share_flows_end_to_end() public {
        // a capture swap pays the treasury, then distribute pays stakers
        IArgusTypes.SwapParams memory p =
            _params(address(0), address(T), 50e18, _hops(address(T), _legs(_leg4(kHT, 10_000))), rcpt);
        p.capture = _capture(address(0), 10e18, 1, _legs(_leg2(address(v2), 0, 3000), _leg4(kHT, 0)));
        vm.prank(user);
        router.swapExactIn{value: 50e18}(p);
        uint256 got = address(treasury).balance;
        assertGt(got, 0);
        vm.prank(owner);
        treasury.distribute(address(0), _noHops(), 0, _noHops(), 0, block.timestamp);
        assertApproxEqAbs(staking.earned(staker), got / 2, 1e6);
    }
}
