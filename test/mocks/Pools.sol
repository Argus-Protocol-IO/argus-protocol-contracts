// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

interface IV3Callback {
    function uniswapV3SwapCallback(int256 a0, int256 a1, bytes calldata data) external;
}

/// @notice Minimal Uniswap-v2-interface pair (0.3% fee, K check, balance-based input).
contract MockV2Pair {
    address public token0;
    address public token1;
    uint112 private r0;
    uint112 private r1;
    uint256 public feePips = 3000;

    constructor(address a, address b) {
        (token0, token1) = a < b ? (a, b) : (b, a);
    }

    function getReserves() external view returns (uint112, uint112, uint32) {
        return (r0, r1, uint32(block.timestamp));
    }

    function sync() public {
        r0 = uint112(IERC20(token0).balanceOf(address(this)));
        r1 = uint112(IERC20(token1).balanceOf(address(this)));
    }

    function swap(uint256 out0, uint256 out1, address to, bytes calldata) external {
        require(out0 > 0 || out1 > 0, "V2: out");
        require(out0 < r0 && out1 < r1, "V2: liq");
        if (out0 > 0) IERC20(token0).transfer(to, out0);
        if (out1 > 0) IERC20(token1).transfer(to, out1);
        uint256 b0 = IERC20(token0).balanceOf(address(this));
        uint256 b1 = IERC20(token1).balanceOf(address(this));
        uint256 in0 = b0 > r0 - out0 ? b0 - (r0 - out0) : 0;
        uint256 in1 = b1 > r1 - out1 ? b1 - (r1 - out1) : 0;
        require(in0 > 0 || in1 > 0, "V2: in");
        uint256 a0 = b0 * 1e6 - in0 * feePips;
        uint256 a1 = b1 * 1e6 - in1 * feePips;
        require(a0 * a1 >= uint256(r0) * uint256(r1) * 1e12, "V2: K");
        r0 = uint112(b0);
        r1 = uint112(b1);
    }
}

/// @notice Constant-product pool exposing the v3 swap interface and callback flow (exact input only).
///         `evil` modes: 1 = ask for 2x the input, 2 = call the callback twice, 3 = skip the callback.
contract MockV3Pool {
    address public token0;
    address public token1;
    uint256 public fee = 3000;
    uint8 public evil;

    constructor(address a, address b) {
        (token0, token1) = a < b ? (a, b) : (b, a);
    }

    function setEvil(uint8 e) external {
        evil = e;
    }

    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1)
    {
        require(amountSpecified > 0, "V3: exact in only");
        uint256 amountIn = uint256(amountSpecified);
        (address tin, address tout) = zeroForOne ? (token0, token1) : (token1, token0);
        uint256 rin = IERC20(tin).balanceOf(address(this));
        uint256 rout = IERC20(tout).balanceOf(address(this));
        uint256 inFee = amountIn * (1e6 - fee);
        uint256 out = inFee * rout / (rin * 1e6 + inFee);
        IERC20(tout).transfer(recipient, out);
        uint256 ask = evil == 1 ? amountIn * 2 : amountIn;
        (amount0, amount1) = zeroForOne ? (int256(ask), -int256(out)) : (-int256(out), int256(ask));
        if (evil != 3) IV3Callback(msg.sender).uniswapV3SwapCallback(amount0, amount1, data);
        if (evil == 2) IV3Callback(msg.sender).uniswapV3SwapCallback(amount0, amount1, data);
        require(IERC20(tin).balanceOf(address(this)) >= rin + amountIn, "V3: IIA");
    }
}
