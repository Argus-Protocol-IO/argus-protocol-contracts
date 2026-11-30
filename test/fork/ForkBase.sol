// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {ArgusTestBase} from "../utils/ArgusTestBase.sol";
import {ArgusRouter} from "../../src/ArgusRouter.sol";
import {ArgusTreasury} from "../../src/ArgusTreasury.sol";
import {EyesStaking} from "../../src/EyesStaking.sol";

interface IV4Quoter {
    struct QuoteExactSingleParams {
        PoolKey poolKey;
        bool zeroForOne;
        uint128 exactAmount;
        bytes hookData;
    }

    function quoteExactInputSingle(QuoteExactSingleParams memory params)
        external
        returns (uint256 amountOut, uint256 gasEstimate);
}

/// @notice Stand-in for the ArbSys precompile (0x64). Elysium is an Arbitrum-Orbit-style chain and some live
///         pool hooks call ArbSys.arbBlockNumber(); Foundry's fork EVM has no such precompile, so tests etch this
///         at 0x64. It only affects the fork EVM, never the contracts under test.
contract MockArbSys {
    function arbBlockNumber() external view returns (uint256) {
        return block.number;
    }

    function arbChainID() external view returns (uint256) {
        return block.chainid;
    }
}

/// @notice Fork of real Elysium state (chain 99901) at a pinned block. All pools and tokens below are live
///         mainnet contracts; addresses and v4 PoolKeys were read from the chain (PoolManager Initialize logs).
abstract contract ForkBase is ArgusTestBase {
    uint256 internal constant FORK_BLOCK = 15_259_900;

    address internal constant PM = 0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1;
    address internal constant QUOTER = 0x379F556c5a748BD7Cc9baF0F7A344094Ac1814f5;
    address internal constant WHYPE = 0xbA876237B0F021A6c6D852d6c26E107997cC5E81;
    address internal constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;

    address internal constant KNTQ = 0xe45a355d9e9cAd2aD85F2d03E3eE3102A036acF0;
    address internal constant LIQUIDV = 0xd12609Ddb1CD18280C7C14fB2CB5091CFEa37f2D; // Montra launch
    address internal constant EACCAT = 0x32193Afd14c53f12c45A4c04ECA9F7Ba98e3ec71; // Montra launch
    address internal constant MONTRA_HOOK = 0x6b1216A40B65c83e9c9e18a562C446697B8cf8EC;
    address internal constant KNTQ_HOOK = 0xd47020285b80Bb3f4a4BcbDf4f4D2891ba24BDe3;

    // v3-interface concentrated pools (uniswapV3SwapCallback)
    address internal constant CL_KNTQ_WHYPE = 0xde07161F99A7C01C56F602e73F31918cbDAc9BbC;
    address internal constant AMM_KNTQ_WHYPE = 0x5ecB73050f35D8bD67231512C3bef91ad0b3dcc7;
    address internal constant AMM_USDC_KNTQ = 0x4D5CCA6bF05aF4Fd6C59714B2F7CAa6DbFeeCA79;
    // v2-interface pair (self-pricing getAmountOut) and its factory
    address internal constant V2_BTRFLY_WHYPE = 0x69194bD599659F744DA051455f43FBf185d10e81;
    address internal constant V2_FACTORY = 0x088703700f4FA35BF9EABc8CDbCeAD3678432779;

    PoolKey internal kKntqWhype; // WHYPE/KNTQ, dynamic fee, hook        ~$1.2M
    PoolKey internal kKntqHype; // HYPE/KNTQ 0.30%, no hook               ~$300k
    PoolKey internal kKntqHype1; // HYPE/KNTQ 1%, no hook                 ~$18k
    PoolKey internal kLiquidV; // HYPE/LiquidV, Montra hook
    PoolKey internal kEaccat; // HYPE/EACCAT, Montra hook

    EyesStaking internal staking;
    ArgusTreasury internal treasury;

    address internal owner = makeAddr("owner");
    address internal user = makeAddr("user");
    address internal rcpt = makeAddr("rcpt");

    function setUp() public virtual {
        vm.createSelectFork(vm.envOr("ELYSIUM_RPC", string("https://rpc.elysium.kinetiq.xyz")), FORK_BLOCK);
        whypeAddr = WHYPE;
        vm.etch(address(0x64), address(new MockArbSys()).code);
        kKntqWhype = PoolKey(Currency.wrap(WHYPE), Currency.wrap(KNTQ), 0x800000, 50, IHooks(KNTQ_HOOK));
        kKntqHype = PoolKey(Currency.wrap(address(0)), Currency.wrap(KNTQ), 3000, 60, IHooks(address(0)));
        kKntqHype1 = PoolKey(Currency.wrap(address(0)), Currency.wrap(KNTQ), 10_000, 200, IHooks(address(0)));
        kLiquidV = PoolKey(Currency.wrap(address(0)), Currency.wrap(LIQUIDV), 0x800000, 200, IHooks(MONTRA_HOOK));
        kEaccat = PoolKey(Currency.wrap(address(0)), Currency.wrap(EACCAT), 0x800000, 200, IHooks(MONTRA_HOOK));

        staking = new EyesStaking(owner);
        treasury = new ArgusTreasury(owner, WHYPE, staking);
        router = new ArgusRouter(owner, IPoolManager(PM), WHYPE, PERMIT2, address(treasury), staking);
        vm.prank(owner);
        treasury.setRouter(address(router));

        vm.deal(user, 100_000 ether);
        vm.label(PM, "PoolManager");
        vm.label(WHYPE, "WHYPE");
        vm.label(KNTQ, "KNTQ");
        vm.label(address(router), "ArgusRouter");
    }

    function _quote(PoolKey memory k, bool zeroForOne, uint256 amount) internal returns (uint256 out) {
        (out,) = IV4Quoter(QUOTER)
            .quoteExactInputSingle(IV4Quoter.QuoteExactSingleParams(k, zeroForOne, uint128(amount), ""));
    }

    /// @dev Buys `token` with native HYPE for `who` through one v4 pool (setup helper, via the Argus router).
    function _buyFor(address who, PoolKey memory k, address token, uint256 hype) internal returns (uint256 out) {
        vm.deal(who, who.balance + hype);
        vm.prank(who);
        out = router.swapExactIn{value: hype}(_params(NATIVE, token, hype, _hops(token, _legs(_leg4(k, 10_000))), who));
    }

    function _approve(address who, address token) internal {
        vm.prank(who);
        IERC20(token).approve(address(router), type(uint256).max);
    }
}
