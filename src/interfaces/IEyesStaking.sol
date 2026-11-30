// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @notice Read and reward interface of EyesStaking used by ArgusRouter and ArgusTreasury.
interface IEyesStaking {
    /// @notice Trader share of capture profit for `user`, in bps (6000-9000).
    function traderShareBps(address user) external view returns (uint16);

    /// @notice Adds HYPE (msg.value) to the stakers' reward pool.
    function notifyReward() external payable;
}
