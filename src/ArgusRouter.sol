// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/interfaces/callback/IUnlockCallback.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

import {RouteExecutor} from "./RouteExecutor.sol";
import {ShieldProbe} from "./ShieldProbe.sol";
import {CaptureEngine} from "./CaptureEngine.sol";
import {SplitMath} from "./libraries/SplitMath.sol";
import {IEyesStaking} from "./interfaces/IEyesStaking.sol";
import {IWHYPE, ISignatureTransfer} from "./interfaces/IExternal.sol";

/// @title ArgusRouter
/// @notice Argus Protocol swap router for Elysium. One call:
///         1. pulls `tokenIn` (approval, Permit2 signature, or native HYPE);
///         2. opens a single Uniswap v4 PoolManager unlock and, inside it, executes the route (hops split across
///            Uniswap v4 / v2-style / v3-style pools);
///         3. on buys, runs the honeypot shield (revert-probe test sell) and reverts with `ShieldBlocked` if the
///            token cannot be sold or costs more than `maxSellTaxBps` to sell;
///         4. runs the optional capture (self-backrun arbitrage funded by a PoolManager flash borrow). The capture
///            is wrapped in try/catch: when it fails or pays less than `minProfit` it is skipped and the swap
///            proceeds unchanged;
///         5. splits the capture profit: trader share (70-80% by EyesStaking tier) to the recipient, LP share
///            donated to the v4 pool's in-range LPs (or to the treasury when no donation is possible), protocol
///            share to ArgusTreasury;
///         6. delivers the whole output to `recipient`, enforces `minAmountOut`, and refunds any leftover input or
///            intermediate dust to the caller. The router never holds balances between transactions.
/// @dev No upgradeability. Owner (Ownable2Step) can pause globally or per token, set the treasury/staking
///      addresses and the LP share (hard-capped at 20%). There is no router fee: Argus earns only from captures.
contract ArgusRouter is ShieldProbe, CaptureEngine, Ownable2Step, Pausable, ReentrancyGuardTransient, IUnlockCallback {
    using SafeERC20 for IERC20;
    using PoolIdLibrary for PoolKey;

    /// @notice Most hops in a route.
    uint256 public constant MAX_HOPS = 4;
    /// @notice Most legs (pools) in one hop.
    uint256 public constant MAX_LEGS = 8;
    /// @notice Trader share when staking is unset or unreadable (Watcher tier).
    uint16 public constant DEFAULT_TRADER_BPS = 7_000;
    /// @notice `maxSellTaxBps` value that disables the shield (sells, or tokens the user already trusts).
    uint16 public constant SHIELD_OFF = 10_000;

    /// @notice Canonical Permit2.
    address public immutable PERMIT2;

    /// @notice Receives the protocol share of captures.
    address public treasury;
    /// @notice Tier source for the trader share.
    IEyesStaking public staking;
    /// @notice LP share of capture profit in bps (default 10%, hard cap 20%).
    uint16 public lpShareBps;
    /// @notice Per-token pause (keyed by routing asset: HYPE is WHYPE).
    mapping(address => bool) public tokenPaused;

    bytes32 private constant T_ACTIVE = keccak256("argus.active");

    /// @dev Values returned by the unlock callback.
    struct Result {
        uint256 out;
        uint256 profit;
        uint256 trader;
        uint256 protocol;
        uint256 lp;
        bool lpDonated;
    }

    /// @notice A swap was executed.
    /// @param routeHash keccak256 of the ABI-encoded hops (the app indexes routes off-chain).
    event Swap(
        address indexed user,
        address indexed recipient,
        address indexed tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOut,
        bytes32 routeHash
    );
    /// @notice A capture was executed. `pools` holds v4 pool ids, or v2/v3 pool addresses as bytes32.
    event Capture(
        address indexed user,
        address indexed asset,
        bytes32[] pools,
        uint256 profit,
        uint256 traderCut,
        uint256 protocolCut,
        uint256 lpCut,
        bool lpDonated
    );
    /// @notice A capture plan was supplied but skipped (unprofitable or failed); the swap went through without it.
    event CaptureSkipped(address indexed user, bytes4 reason);
    event TreasurySet(address treasury);
    event StakingSet(address staking);
    event LpShareSet(uint16 bps);
    event TokenPauseSet(address indexed token, bool paused);
    event Rescued(address indexed token, address indexed to, uint256 amount);

    error Expired();
    error BadParams();
    error TokenIsPaused(address token);
    error InsufficientOutput(uint256 amountOut, uint256 minAmountOut);
    error NativeTransferFailed();
    error ZeroAddress();
    error CapExceeded();

    /// @param owner_ Initial owner (should become a multisig via Ownable2Step).
    /// @param poolManager_ Uniswap v4 PoolManager.
    /// @param whype_ Wrapped HYPE.
    /// @param permit2_ Canonical Permit2.
    /// @param treasury_ ArgusTreasury.
    /// @param staking_ EyesStaking (may be zero: everyone gets the default trader share).
    constructor(
        address owner_,
        IPoolManager poolManager_,
        address whype_,
        address permit2_,
        address treasury_,
        IEyesStaking staking_
    ) RouteExecutor(poolManager_, whype_) Ownable(owner_) {
        if (address(poolManager_) == address(0) || whype_ == address(0) || treasury_ == address(0)) {
            revert ZeroAddress();
        }
        PERMIT2 = permit2_;
        treasury = treasury_;
        staking = staking_;
        lpShareBps = 1_000;
        emit TreasurySet(treasury_);
        emit StakingSet(address(staking_));
        emit LpShareSet(1_000);
    }

    /// @notice Accepts HYPE only from WHYPE (unwrap) and the PoolManager (take). Users pay via `swapExactIn`.
    receive() external payable {
        if (msg.sender != WHYPE && msg.sender != address(poolManager)) revert Unauthorized();
    }

    /* ------------------------------------------------------------------ */
    /*                                 Swaps                              */
    /* ------------------------------------------------------------------ */

    /// @notice Swaps an exact `amountIn` of `tokenIn` (approval to this router, or native HYPE as msg.value).
    /// @return amountOut Total delivered to `recipient` in `tokenOut` (includes cashback when the capture asset
    ///         is `tokenOut`).
    function swapExactIn(SwapParams calldata p)
        external
        payable
        nonReentrant
        whenNotPaused
        returns (uint256 amountOut)
    {
        _validate(p);
        uint256 received;
        if (p.tokenIn == NATIVE) {
            if (msg.value != p.amountIn) revert BadParams();
            received = msg.value;
        } else {
            if (msg.value != 0) revert BadParams();
            uint256 b = IERC20(p.tokenIn).balanceOf(address(this));
            IERC20(p.tokenIn).safeTransferFrom(msg.sender, address(this), p.amountIn);
            received = IERC20(p.tokenIn).balanceOf(address(this)) - b;
        }
        return _swap(p, received);
    }

    /// @notice Same as `swapExactIn`, pulling `tokenIn` with a Permit2 SignatureTransfer signed by the caller.
    function swapExactInWithPermit2(
        SwapParams calldata p,
        ISignatureTransfer.PermitTransferFrom calldata permit,
        bytes calldata signature
    ) external nonReentrant whenNotPaused returns (uint256 amountOut) {
        _validate(p);
        if (p.tokenIn == NATIVE || permit.permitted.token != p.tokenIn) revert BadParams();
        uint256 b = IERC20(p.tokenIn).balanceOf(address(this));
        ISignatureTransfer(PERMIT2)
            .permitTransferFrom(
                permit, ISignatureTransfer.SignatureTransferDetails(address(this), p.amountIn), msg.sender, signature
            );
        uint256 received = IERC20(p.tokenIn).balanceOf(address(this)) - b;
        return _swap(p, received);
    }

    function _validate(SwapParams calldata p) private view {
        if (block.timestamp > p.deadline) revert Expired();
        if (p.recipient == address(0) || p.amountIn == 0 || p.amountIn > type(uint128).max) revert BadParams();
        if (p.maxSellTaxBps > SHIELD_OFF) revert BadParams();
        uint256 n = p.hops.length;
        if (n == 0 || n > MAX_HOPS) revert BadParams();
        address inKey = _k(p.tokenIn);
        address outKey = _k(p.tokenOut);
        if (inKey == outKey || _k(p.hops[n - 1].tokenOut) != outKey) revert BadParams();
        if (tokenPaused[inKey]) revert TokenIsPaused(p.tokenIn);
        if (tokenPaused[outKey]) revert TokenIsPaused(p.tokenOut);
    }

    function _swap(SwapParams calldata p, uint256 received) private returns (uint256 amountOut) {
        if (received == 0) revert BadParams();
        _tstore(T_ACTIVE, 1);
        Result memory r = abi.decode(poolManager.unlock(abi.encode(msg.sender, p, received)), (Result));
        _tstore(T_ACTIVE, 0);

        address outKey = _k(p.tokenOut);
        if (r.profit != 0) {
            address assetKey = _k(p.capture.asset);
            _payAsset(assetKey, treasury, r.protocol + (r.lpDonated ? 0 : r.lp));
            if (assetKey != outKey) _payAsset(assetKey, p.recipient, r.trader);
            emit Capture(msg.sender, assetKey, _poolIds(p.capture), r.profit, r.trader, r.protocol, r.lp, r.lpDonated);
        }

        amountOut = _deliver(p.tokenOut, p.recipient);
        if (amountOut < p.minAmountOut) revert InsufficientOutput(amountOut, p.minAmountOut);
        _refundLeftovers(p, outKey, r.profit != 0);
        emit Swap(msg.sender, p.recipient, p.tokenIn, p.tokenOut, received, amountOut, keccak256(abi.encode(p.hops)));
    }

    /* ------------------------------------------------------------------ */
    /*                         PoolManager unlock callback                */
    /* ------------------------------------------------------------------ */

    /// @notice Runs route, shield and capture inside one PoolManager unlock. Only the PoolManager may call it, and
    ///         only during this router's own `swapExactIn` (single use per swap).
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager) || _tload(T_ACTIVE) != 1) revert Unauthorized();
        _tstore(T_ACTIVE, 2);
        (address user, SwapParams memory p, uint256 amountIn) = abi.decode(data, (address, SwapParams, uint256));
        Result memory r;

        Leg memory probeLeg;
        uint256 probeSpent;
        uint256 probeOut;
        (r.out, probeLeg, probeSpent, probeOut) = _runHops(p.hops, _k(p.tokenIn), amountIn);

        if (p.maxSellTaxBps < SHIELD_OFF) {
            _shield(probeLeg, _k(p.tokenOut), probeSpent, probeOut, p.maxSellTaxBps);
        }
        if (p.capture.legs.length != 0) _capture(user, p, r);
        return abi.encode(r);
    }

    /// @dev Executes all hops. Returns the final output and, for the shield, the last hop's largest leg.
    function _runHops(Hop[] memory hops, address inKey, uint256 amount)
        private
        returns (uint256, Leg memory probeLeg, uint256 probeSpent, uint256 probeOut)
    {
        uint256 nh = hops.length;
        for (uint256 h; h < nh; ++h) {
            Leg[] memory legs = hops[h].legs;
            address outKey = _k(hops[h].tokenOut);
            uint256 n = legs.length;
            if (n == 0 || n > MAX_LEGS || outKey == inKey) revert BadParams();
            uint256 sum;
            for (uint256 i; i < n; ++i) {
                if (legs[i].shareBps == 0) revert BadParams();
                sum += legs[i].shareBps;
            }
            if (sum != SplitMath.BPS) revert BadParams();

            uint256 remaining = amount;
            uint256 total;
            for (uint256 i; i < n; ++i) {
                uint256 a = SplitMath.legAmount(amount, legs[i].shareBps, remaining, i == n - 1);
                if (a == 0) continue;
                remaining -= a;
                (uint256 o, address oc, uint256 s) = _execLeg(legs[i], inKey, a);
                if (_k(oc) != outKey) revert LegMismatch();
                total += o;
                if (h == nh - 1 && o > probeOut) {
                    probeLeg = legs[i];
                    probeSpent = s;
                    probeOut = o;
                }
            }
            amount = total;
            inKey = outKey;
        }
        return (amount, probeLeg, probeSpent, probeOut);
    }

    function _capture(address user, SwapParams memory p, Result memory r) private {
        try this.runCapture(p.capture, _k(p.tokenOut)) returns (uint256 profit) {
            r.profit = profit;
            (r.trader, r.lp, r.protocol) = SplitMath.split(profit, _traderBps(user), lpShareBps);
            if (r.lp != 0) {
                (bool found, uint256 idx, address cur) = _donationTarget(p.capture);
                if (found) {
                    try this.donateLp(p.capture.legs[idx].key, cur, r.lp) {
                        r.lpDonated = true;
                    } catch {}
                }
            }
        } catch (bytes memory reason) {
            emit CaptureSkipped(user, reason.length >= 4 ? bytes4(reason) : bytes4(0));
        }
    }

    /* ------------------------------------------------------------------ */
    /*                         Delivery and refunds                       */
    /* ------------------------------------------------------------------ */

    /// @dev Sends the router's whole balance of the output asset to `to`.
    function _deliver(address tokenOut, address to) private returns (uint256 amt) {
        if (tokenOut == NATIVE) {
            uint256 w = IWHYPE(WHYPE).balanceOf(address(this));
            if (w != 0) IWHYPE(WHYPE).withdraw(w);
            amt = address(this).balance;
            (bool ok,) = to.call{value: amt}("");
            if (!ok) revert NativeTransferFailed();
        } else if (tokenOut == WHYPE) {
            uint256 nb = address(this).balance;
            if (nb != 0) IWHYPE(WHYPE).deposit{value: nb}();
            amt = IWHYPE(WHYPE).balanceOf(address(this));
            IERC20(WHYPE).safeTransfer(to, amt);
        } else {
            amt = IERC20(tokenOut).balanceOf(address(this));
            IERC20(tokenOut).safeTransfer(to, amt);
        }
    }

    /// @dev Pays `amt` of a routing asset; HYPE goes out as native (falls back to WHYPE if `to` rejects native).
    function _payAsset(address key, address to, uint256 amt) private {
        if (amt == 0) return;
        if (key != WHYPE) {
            IERC20(key).safeTransfer(to, amt);
            return;
        }
        _ensureForm(NATIVE, amt);
        (bool ok,) = to.call{value: amt}("");
        if (!ok) {
            IWHYPE(WHYPE).deposit{value: amt}();
            IERC20(WHYPE).safeTransfer(to, amt);
        }
    }

    /// @dev Returns unused input (partial fills) and intermediate dust to the caller so the router ends at zero.
    function _refundLeftovers(SwapParams calldata p, address outKey, bool captured) private {
        bool hype = outKey != WHYPE;
        _refund(p.tokenIn, outKey);
        uint256 nh = p.hops.length;
        for (uint256 h; h + 1 < nh; ++h) {
            _refund(p.hops[h].tokenOut, outKey);
        }
        if (captured) {
            uint256 n = p.capture.legs.length;
            for (uint256 i; i < n; ++i) {
                (address c0, address c1) = _legTokens(p.capture.legs[i]);
                _refund(c0, outKey);
                _refund(c1, outKey);
            }
        }
        if (hype) {
            uint256 nb = address(this).balance;
            if (nb != 0) _payAsset(WHYPE, msg.sender, nb);
            uint256 wb = IWHYPE(WHYPE).balanceOf(address(this));
            if (wb != 0) IERC20(WHYPE).safeTransfer(msg.sender, wb);
        }
    }

    function _refund(address token, address outKey) private {
        address key = _k(token);
        if (key == outKey || key == WHYPE) return; // output already delivered; HYPE handled once at the end
        uint256 b = IERC20(key).balanceOf(address(this));
        if (b != 0) IERC20(key).safeTransfer(msg.sender, b);
    }

    function _poolIds(CapturePlan calldata c) private pure returns (bytes32[] memory ids) {
        uint256 n = c.legs.length;
        ids = new bytes32[](n);
        for (uint256 i; i < n; ++i) {
            ids[i] = c.legs[i].venue == Venue.V4
                ? PoolId.unwrap(c.legs[i].key.toId())
                : bytes32(uint256(uint160(c.legs[i].pool)));
        }
    }

    /* ------------------------------------------------------------------ */
    /*                                 Views                              */
    /* ------------------------------------------------------------------ */

    /// @notice Trader share (bps) applied to `user`'s captures.
    function traderShareOf(address user) external view returns (uint256 traderBps, uint256 lpBps, uint256 protocolBps) {
        return SplitMath.shares(_traderBps(user), lpShareBps);
    }

    /// @notice Split of a hypothetical `profit` for `user`.
    function captureSplitFor(address user, uint256 profit)
        external
        view
        returns (uint256 trader, uint256 lpCut, uint256 protocol)
    {
        return SplitMath.split(profit, _traderBps(user), lpShareBps);
    }

    function _traderBps(address user) private view returns (uint256) {
        IEyesStaking s = staking;
        if (address(s) == address(0)) return DEFAULT_TRADER_BPS;
        try s.traderShareBps{gas: 60_000}(user) returns (uint16 b) {
            return b;
        } catch {
            return DEFAULT_TRADER_BPS;
        }
    }

    /* ------------------------------------------------------------------ */
    /*                                 Admin                              */
    /* ------------------------------------------------------------------ */

    function setTreasury(address t) external onlyOwner {
        if (t == address(0)) revert ZeroAddress();
        treasury = t;
        emit TreasurySet(t);
    }

    /// @notice Zero is allowed (everyone gets `DEFAULT_TRADER_BPS`).
    function setStaking(IEyesStaking s) external onlyOwner {
        staking = s;
        emit StakingSet(address(s));
    }

    function setLpShareBps(uint16 bps) external onlyOwner {
        if (bps > SplitMath.MAX_LP_BPS) revert CapExceeded();
        lpShareBps = bps;
        emit LpShareSet(bps);
    }

    function setTokenPaused(address token, bool paused_) external onlyOwner {
        tokenPaused[_k(token)] = paused_;
        emit TokenPauseSet(_k(token), paused_);
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    /// @notice Recovers tokens sent to the router by mistake. The router holds no user funds between
    ///         transactions (every swap ends at a zero balance), so this cannot touch user funds.
    function rescue(address token, address to, uint256 amount) external onlyOwner nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        if (token == NATIVE) {
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert NativeTransferFailed();
        } else {
            IERC20(token).safeTransfer(to, amount);
        }
        emit Rescued(token, to, amount);
    }
}
