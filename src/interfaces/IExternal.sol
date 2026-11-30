// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @notice Wrapped HYPE (WETH9 interface).
interface IWHYPE {
    function deposit() external payable;
    function withdraw(uint256) external;
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
}

/// @notice Minimal pool token getters shared by v2 pairs and v3 pools.
interface IPoolTokens {
    function token0() external view returns (address);
    function token1() external view returns (address);
}

/// @notice Constant-product pair (Uniswap v2 interface). `getAmountOut` exists only on pairs that price themselves.
interface IV2Pair {
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
    function getAmountOut(uint256 amountIn, address tokenIn) external view returns (uint256);
}

/// @notice Concentrated-liquidity pool (Uniswap v3 interface).
interface IV3Pool {
    function swap(
        address recipient,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 sqrtPriceLimitX96,
        bytes calldata data
    ) external returns (int256 amount0, int256 amount1);
}

/// @notice Permit2 SignatureTransfer subset.
interface ISignatureTransfer {
    struct TokenPermissions {
        address token;
        uint256 amount;
    }

    struct PermitTransferFrom {
        TokenPermissions permitted;
        uint256 nonce;
        uint256 deadline;
    }

    struct SignatureTransferDetails {
        address to;
        uint256 requestedAmount;
    }

    function permitTransferFrom(
        PermitTransferFrom calldata permit,
        SignatureTransferDetails calldata transferDetails,
        address owner,
        bytes calldata signature
    ) external;
}
