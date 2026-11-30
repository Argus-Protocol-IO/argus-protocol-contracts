// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IEyesStaking} from "./interfaces/IEyesStaking.sol";

/// @title EyesStaking
/// @notice Stake $ARGUS to raise your share of capture cashback, and earn HYPE from the protocol share.
///         Tiers (defaults, token units with 18 decimals): Watcher 0 -> 70%, Sentinel 100K -> 74%,
///         Warden 1M -> 77%, Panoptes 5M -> 80% trader share.
/// @dev HYPE rewards use reward-per-token accounting: each `notifyReward` adds `amount * 1e18 / totalStaked` to the
///      accumulator; rounding remainders and rewards sent while nothing is staked are carried to the next notify.
///      Every stake restarts an unstake cooldown (default 1 day), so tiers and rewards cannot be gamed with
///      flash-borrowed or same-block stakes.
contract EyesStaking is IEyesStaking, Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    struct Tier {
        uint128 threshold; // minimum stake, in token units
        uint16 traderBps; // trader share of capture profit
    }

    uint256 public constant TIER_COUNT = 4;
    uint16 public constant MIN_TRADER_BPS = 6_000;
    uint16 public constant MAX_TRADER_BPS = 9_000;
    uint256 public constant MAX_COOLDOWN = 30 days;
    uint256 private constant ACC = 1e18;

    /// @notice $ARGUS (set once, since the token launches after these contracts).
    IERC20 public argus;
    /// @notice Minimum time between a user's last stake and an unstake.
    uint256 public cooldown = 1 days;

    uint256 public totalStaked;
    mapping(address => uint256) public balanceOf;
    mapping(address => uint256) public lastStakeAt;

    /// @notice Accumulated HYPE per staked token, scaled by 1e18.
    uint256 public rewardPerToken;
    /// @notice HYPE waiting for the next notify (sent while nothing was staked, plus rounding remainders).
    uint256 public queuedRewards;
    mapping(address => uint256) public rewardPerTokenPaid;
    mapping(address => uint256) public rewards;

    Tier[TIER_COUNT] internal _tiers;

    event ArgusTokenSet(address token);
    event TiersSet(Tier[4] tiers);
    event CooldownSet(uint256 cooldown);
    event Staked(address indexed user, uint256 amount, uint256 balance);
    event Unstaked(address indexed user, uint256 amount, uint256 balance);
    event RewardAdded(address indexed from, uint256 amount, uint256 distributed, uint256 queued);
    event RewardPaid(address indexed user, uint256 amount);
    event Rescued(address indexed token, address indexed to, uint256 amount);

    error TokenAlreadySet();
    error TokenNotSet();
    error ZeroAmount();
    error ZeroAddress();
    error BadTiers();
    error CooldownActive(uint256 until);
    error InsufficientStake();
    error TransferFailed();
    error CannotRescueStake();

    constructor(address owner_) Ownable(owner_) {
        _tiers[0] = Tier(0, 7_000);
        _tiers[1] = Tier(100_000e18, 7_400);
        _tiers[2] = Tier(1_000_000e18, 7_700);
        _tiers[3] = Tier(5_000_000e18, 8_000);
    }

    /* ------------------------------------------------------------------ */
    /*                                 Views                              */
    /* ------------------------------------------------------------------ */

    /// @inheritdoc IEyesStaking
    function traderShareBps(address user) external view returns (uint16) {
        return _tiers[tierOf(user)].traderBps;
    }

    /// @notice Tier index (0 Watcher .. 3 Panoptes) for `user`'s current stake.
    function tierOf(address user) public view returns (uint256 t) {
        uint256 b = balanceOf[user];
        for (uint256 i = TIER_COUNT; i > 0; --i) {
            if (b >= _tiers[i - 1].threshold) return i - 1;
        }
    }

    function tiers() external view returns (Tier[4] memory) {
        return _tiers;
    }

    /// @notice HYPE claimable by `user`.
    function earned(address user) public view returns (uint256) {
        return rewards[user] + balanceOf[user] * (rewardPerToken - rewardPerTokenPaid[user]) / ACC;
    }

    /* ------------------------------------------------------------------ */
    /*                               Staking                              */
    /* ------------------------------------------------------------------ */

    function stake(uint256 amount) external nonReentrant {
        IERC20 token = argus;
        if (address(token) == address(0)) revert TokenNotSet();
        if (amount == 0) revert ZeroAmount();
        _accrue(msg.sender);
        uint256 b = token.balanceOf(address(this));
        token.safeTransferFrom(msg.sender, address(this), amount);
        uint256 received = token.balanceOf(address(this)) - b; // fee-on-transfer safe
        if (received == 0) revert ZeroAmount();
        balanceOf[msg.sender] += received;
        totalStaked += received;
        lastStakeAt[msg.sender] = block.timestamp;
        emit Staked(msg.sender, received, balanceOf[msg.sender]);
    }

    function unstake(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        uint256 until = lastStakeAt[msg.sender] + cooldown;
        if (block.timestamp < until) revert CooldownActive(until);
        uint256 b = balanceOf[msg.sender];
        if (amount > b) revert InsufficientStake();
        _accrue(msg.sender);
        balanceOf[msg.sender] = b - amount;
        totalStaked -= amount;
        argus.safeTransfer(msg.sender, amount);
        emit Unstaked(msg.sender, amount, b - amount);
    }

    /// @notice Sends all earned HYPE to the caller.
    function claim() external nonReentrant returns (uint256 amount) {
        _accrue(msg.sender);
        amount = rewards[msg.sender];
        if (amount == 0) return 0;
        rewards[msg.sender] = 0;
        (bool ok,) = msg.sender.call{value: amount}("");
        if (!ok) revert TransferFailed();
        emit RewardPaid(msg.sender, amount);
    }

    /// @inheritdoc IEyesStaking
    /// @dev Anyone may add rewards (normally ArgusTreasury).
    function notifyReward() external payable {
        uint256 pool = msg.value + queuedRewards;
        uint256 ts = totalStaked;
        if (ts == 0 || pool == 0) {
            queuedRewards = pool;
            emit RewardAdded(msg.sender, msg.value, 0, pool);
            return;
        }
        uint256 inc = pool * ACC / ts;
        // Round the booked amount UP so that rounding can never allocate more HYPE than was received
        // (claims are floored per user; this keeps sum(earned) <= sum(booked) <= sum(received)).
        uint256 distributed = Math.mulDiv(inc, ts, ACC, Math.Rounding.Ceil);
        rewardPerToken += inc;
        queuedRewards = pool - distributed;
        emit RewardAdded(msg.sender, msg.value, distributed, pool - distributed);
    }

    function _accrue(address user) private {
        rewards[user] = earned(user);
        rewardPerTokenPaid[user] = rewardPerToken;
    }

    /* ------------------------------------------------------------------ */
    /*                                 Admin                              */
    /* ------------------------------------------------------------------ */

    /// @notice Sets $ARGUS. Can be called only once.
    function setArgusToken(address token) external onlyOwner {
        if (address(argus) != address(0)) revert TokenAlreadySet();
        if (token == address(0)) revert ZeroAddress();
        argus = IERC20(token);
        emit ArgusTokenSet(token);
    }

    /// @notice Replaces the tier table. Rules: tier 0 threshold is 0, thresholds strictly increase, trader shares
    ///         never decrease and stay within [6000, 9000] bps.
    function setTiers(Tier[4] calldata t) external onlyOwner {
        if (t[0].threshold != 0) revert BadTiers();
        for (uint256 i; i < TIER_COUNT; ++i) {
            if (t[i].traderBps < MIN_TRADER_BPS || t[i].traderBps > MAX_TRADER_BPS) revert BadTiers();
            if (i > 0 && (t[i].threshold <= t[i - 1].threshold || t[i].traderBps < t[i - 1].traderBps)) {
                revert BadTiers();
            }
            _tiers[i] = t[i];
        }
        emit TiersSet(t);
    }

    function setCooldown(uint256 c) external onlyOwner {
        if (c > MAX_COOLDOWN) revert BadTiers();
        cooldown = c;
        emit CooldownSet(c);
    }

    /// @notice Recovers ERC20 tokens sent here by mistake. Cannot touch staked $ARGUS (nor HYPE rewards, which are
    ///         native and have no rescue path).
    function rescue(address token, address to, uint256 amount) external onlyOwner {
        if (token == address(argus)) revert CannotRescueStake();
        if (to == address(0)) revert ZeroAddress();
        IERC20(token).safeTransfer(to, amount);
        emit Rescued(token, to, amount);
    }
}
