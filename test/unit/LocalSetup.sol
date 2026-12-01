// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolModifyLiquidityTest} from "v4-core/test/PoolModifyLiquidityTest.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {ArgusTestBase} from "../utils/ArgusTestBase.sol";
import {ArgusRouter} from "../../src/ArgusRouter.sol";
import {ArgusTreasury} from "../../src/ArgusTreasury.sol";
import {EyesStaking} from "../../src/EyesStaking.sol";
import {MockERC20, MockWHYPE} from "../mocks/Tokens.sol";
import {MockV2Pair, MockV3Pool} from "../mocks/Pools.sol";

/// @notice Local deployment: real Uniswap v4 PoolManager, mock WHYPE, mock v2/v3 pools, Argus contracts.
abstract contract LocalSetup is ArgusTestBase {
    IPoolManager internal pm;
    PoolModifyLiquidityTest internal lpr;
    MockWHYPE internal whype;
    MockERC20 internal T;
    MockERC20 internal U;
    EyesStaking internal staking;
    ArgusTreasury internal treasury;
    MockV2Pair internal v2;
    MockV3Pool internal v3;

    PoolKey internal kHT; // native HYPE / T, 0.30%
    PoolKey internal kWT; // WHYPE / T, 0.30%
    PoolKey internal kTU; // T / U, 0.30%

    address internal owner = makeAddr("owner");
    address internal user = makeAddr("user");
    address internal rcpt = makeAddr("rcpt");

    receive() external payable {}

    function setUp() public virtual {
        pm = IPoolManager(deployCode("PoolManager.sol:PoolManager", abi.encode(address(this))));
        lpr = new PoolModifyLiquidityTest(pm);
        whype = new MockWHYPE();
        whypeAddr = address(whype);
        T = new MockERC20("Meme", "T", 18);
        U = new MockERC20("Dollar", "U", 18);

        staking = new EyesStaking(owner);
        treasury = new ArgusTreasury(owner, address(whype), staking);
        router = new ArgusRouter(owner, pm, address(whype), address(0x22), address(treasury), staking);
        vm.prank(owner);
        treasury.setRouter(address(router));

        vm.deal(address(this), 1e25);
        T.mint(address(this), 1e25);
        U.mint(address(this), 1e25);
        whype.deposit{value: 1e24}();
        T.approve(address(lpr), type(uint256).max);
        U.approve(address(lpr), type(uint256).max);
        whype.approve(address(lpr), type(uint256).max);

        kHT = _key(NATIVE, address(T), 3000, 60, address(0));
        kWT = _key(address(whype), address(T), 3000, 60, address(0));
        kTU = _key(address(T), address(U), 3000, 60, address(0));
        _initLiq(kHT, 1000e18);
        _initLiq(kWT, 1000e18);
        _initLiq(kTU, 1000e18);

        v2 = new MockV2Pair(address(whype), address(T));
        whype.transfer(address(v2), 500e18);
        T.transfer(address(v2), 500e18);
        v2.sync();

        v3 = new MockV3Pool(address(whype), address(T));
        whype.transfer(address(v3), 500e18);
        T.transfer(address(v3), 500e18);

        vm.deal(user, 1e22);
        T.mint(user, 1e22);
        U.mint(user, 1e22);
        vm.startPrank(user);
        T.approve(address(router), type(uint256).max);
        U.approve(address(router), type(uint256).max);
        whype.approve(address(router), type(uint256).max);
        vm.stopPrank();
        vm.deal(user, 1e22);
        vm.prank(user);
        whype.deposit{value: 1e21}();
    }

    function _initLiq(PoolKey memory k, uint256 L) internal {
        pm.initialize(k, SQRT_1_1);
        _addLiq(k, L);
    }

    function _addLiq(PoolKey memory k, uint256 L) internal {
        uint256 v = k.currency0.isAddressZero() ? L * 2 : 0;
        lpr.modifyLiquidity{value: v}(k, IPoolManager.ModifyLiquidityParams(-887220, 887220, int256(L), 0), "");
    }

    function _tokens() internal view returns (address[] memory) {
        return _arr(address(T), address(U), address(whype));
    }
}
