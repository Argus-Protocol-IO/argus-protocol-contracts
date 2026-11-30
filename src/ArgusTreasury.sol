// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import {IArgusTypes} from "./interfaces/IArgusTypes.sol";
import {IEyesStaking} from "./interfaces/IEyesStaking.sol";
import {IWHYPE} from "./interfaces/IExternal.sol";

/// @notice Router entry point used by the treasury for conversions and buybacks.
interface IArgusSwap is IArgusTypes {
    function swapExactIn(SwapParams calldata p) external payable returns (uint256 amountOut);
}

/// @notice Optional burn function of $ARGUS.
interface IBurnable {
    function burn(uint256 amount) external;
}

/// @title ArgusTreasury
/// @notice Receives the protocol share of Argus captures (any token). The owner triggers `distribute`, which
///         converts the token to HYPE through the Argus router if needed, then sends 50% of the HYPE to EyesStaking
///         as staker rewards and uses 50% to buy back $ARGUS and burn it.
/// @dev Funds can leave only through: staking rewards, the buyback (bought $ARGUS is burned), and `rescue`, which
///      cannot touch HYPE, WHYPE or $ARGUS. `rescue` exists for tokens that cannot be routed to HYPE (for example
///      dust of a token without liquidity); the owner can use it on any other token, which is a trust assumption.
///      Until $ARGUS is set, the buyback half is held as `pendingBuyback` and spent by the first buyback after.
contract ArgusTreasury is Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    address internal constant NATIVE = address(0);
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;

    /// @notice Wrapped HYPE.
    address public immutable WHYPE;
    /// @notice Staker rewards destination.
    IEyesStaking public immutable staking;
    /// @notice Argus router used for conversions and buybacks.
    IArgusSwap public router;
    /// @notice $ARGUS (set once).
    address public argus;
    /// @notice HYPE reserved for the next buyback.
    uint256 public pendingBuyback;

    event RouterSet(address router);
    event ArgusTokenSet(address token);
    event Converted(address indexed token, uint256 amountIn, uint256 hypeOut);
    event Distributed(uint256 toStakers, uint256 toBuyback, uint256 pendingBuyback);
    event BuybackBurned(uint256 hypeIn, uint256 argusBurned, bool viaBurn);
    event Rescued(address indexed token, address indexed to, uint256 amount);

    error ZeroAddress();
    error TokenAlreadySet();
    error NotRescuable();
    error NothingToDistribute();
    error RouterNotSet();
    error BadRoute();

    constructor(address owner_, address whype_, IEyesStaking staking_) Ownable(owner_) {
        if (whype_ == address(0) || address(staking_) == address(0)) revert ZeroAddress();
        WHYPE = whype_;
        staking = staking_;
    }

    receive() external payable {}

    /* ------------------------------------------------------------------ */
    /*                              Distribution                          */
    /* ------------------------------------------------------------------ */

    /// @notice Converts `token` to HYPE (if it is not HYPE already), then distributes all undistributed HYPE:
    ///         50% to stakers, 50% to buyback-and-burn.
    /// @param token Token to convert first (`address(0)` = HYPE only, skip conversion; WHYPE is unwrapped).
    /// @param convertHops Route token -> HYPE (ignored for HYPE/WHYPE).
    /// @param minHypeOut Slippage bound of the conversion.
    /// @param buybackHops Route HYPE -> $ARGUS (empty = keep the buyback half pending).
    /// @param minArgusOut Slippage bound of the buyback.
    function distribute(
        address token,
        IArgusTypes.Hop[] calldata convertHops,
        uint256 minHypeOut,
        IArgusTypes.Hop[] calldata buybackHops,
        uint256 minArgusOut,
        uint256 deadline
    ) external onlyOwner nonReentrant {
        if (token != NATIVE) _convert(token, convertHops, minHypeOut, deadline);

        uint256 available = address(this).balance - pendingBuyback;
        if (available == 0 && (pendingBuyback == 0 || buybackHops.length == 0)) revert NothingToDistribute();
        uint256 toStakers = available / 2;
        uint256 toBuyback = pendingBuyback + (available - toStakers);
        if (toStakers != 0) staking.notifyReward{value: toStakers}();

        if (argus != address(0) && buybackHops.length != 0 && toBuyback != 0) {
            pendingBuyback = 0;
            _buyback(toBuyback, buybackHops, minArgusOut, deadline);
        } else {
            pendingBuyback = toBuyback;
        }
        emit Distributed(toStakers, toBuyback, pendingBuyback);
    }

    /// @notice Converts `token` to HYPE only (no distribution).
    function convert(address token, IArgusTypes.Hop[] calldata hops, uint256 minHypeOut, uint256 deadline)
        external
        onlyOwner
        nonReentrant
    {
        _convert(token, hops, minHypeOut, deadline);
    }

    function _convert(address token, IArgusTypes.Hop[] calldata hops, uint256 minHypeOut, uint256 deadline) private {
        if (token == NATIVE) return;
        uint256 amount = IERC20(token).balanceOf(address(this));
        if (amount == 0) return;
        uint256 before = address(this).balance;
        if (token == WHYPE) {
            IWHYPE(WHYPE).withdraw(amount);
        } else {
            IArgusSwap r = router;
            if (address(r) == address(0)) revert RouterNotSet();
            if (hops.length == 0 || hops[hops.length - 1].tokenOut != NATIVE) revert BadRoute();
            IERC20(token).forceApprove(address(r), amount);
            r.swapExactIn(_params(token, NATIVE, amount, minHypeOut, deadline, hops));
            IERC20(token).forceApprove(address(r), 0);
        }
        emit Converted(token, amount, address(this).balance - before);
    }

    function _buyback(uint256 hypeIn, IArgusTypes.Hop[] calldata hops, uint256 minArgusOut, uint256 deadline) private {
        IArgusSwap r = router;
        if (address(r) == address(0)) revert RouterNotSet();
        if (_kHype(hops[hops.length - 1].tokenOut) != argus) revert BadRoute();
        r.swapExactIn{value: hypeIn}(_params(NATIVE, argus, hypeIn, minArgusOut, deadline, hops));
        uint256 bought = IERC20(argus).balanceOf(address(this));
        bool viaBurn;
        try IBurnable(argus).burn(bought) {
            viaBurn = IERC20(argus).balanceOf(address(this)) == 0;
        } catch {}
        if (!viaBurn) {
            uint256 left = IERC20(argus).balanceOf(address(this));
            if (left != 0) IERC20(argus).safeTransfer(DEAD, left);
        }
        emit BuybackBurned(hypeIn, bought, viaBurn);
    }

    function _params(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minOut,
        uint256 deadline,
        IArgusTypes.Hop[] calldata hops
    ) private view returns (IArgusTypes.SwapParams memory p) {
        p.tokenIn = tokenIn;
        p.tokenOut = tokenOut;
        p.amountIn = amountIn;
        p.minAmountOut = minOut;
        p.deadline = deadline;
        p.recipient = address(this); // forced: conversions and buybacks always come back here
        p.maxSellTaxBps = 10_000;
        p.hops = hops;
    }

    function _kHype(address a) private view returns (address) {
        return a == NATIVE ? WHYPE : a;
    }

    /* ------------------------------------------------------------------ */
    /*                                 Admin                              */
    /* ------------------------------------------------------------------ */

    function setRouter(address r) external onlyOwner {
        if (r == address(0)) revert ZeroAddress();
        router = IArgusSwap(r);
        emit RouterSet(r);
    }

    /// @notice Sets $ARGUS. Can be called only once.
    function setArgusToken(address token) external onlyOwner {
        if (argus != address(0)) revert TokenAlreadySet();
        if (token == address(0)) revert ZeroAddress();
        argus = token;
        emit ArgusTokenSet(token);
    }

    /// @notice Emergency recovery of tokens that are NOT accounted protocol assets. HYPE, WHYPE and $ARGUS can never
    ///         be rescued: they only leave through `distribute` (stakers and buyback-and-burn).
    function rescue(address token, address to, uint256 amount) external onlyOwner nonReentrant {
        if (token == NATIVE || token == WHYPE || (token == argus) || to == address(0)) revert NotRescuable();
        IERC20(token).safeTransfer(to, amount);
        emit Rescued(token, to, amount);
    }
}
