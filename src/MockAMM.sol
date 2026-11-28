// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { MockERC20 } from "./MockERC20.sol";

/// @title MockAMM
/// @notice A tiny constant-product pool that acts as the swap counterparty
///         for DCA Autopilot on testnet. It is deliberately simple — a
///         labelled testnet stand-in for a real DEX, seeded with test
///         tokens by its deployer. Not audited, not for mainnet use.
contract MockAMM {
    MockERC20 public immutable quoteToken;
    MockERC20 public immutable targetToken;

    uint256 public reserveQuote;
    uint256 public reserveTarget;

    event LiquidityAdded(uint256 amountQuote, uint256 amountTarget);
    event Swap(address indexed buyer, uint256 amountIn, uint256 amountOut);

    constructor(MockERC20 quoteToken_, MockERC20 targetToken_) {
        quoteToken = quoteToken_;
        targetToken = targetToken_;
    }

    /// @notice Seed (or top up) the pool. Caller must approve both tokens.
    function addLiquidity(uint256 amountQuote, uint256 amountTarget) external {
        require(amountQuote > 0 && amountTarget > 0, "zero");
        quoteToken.transferFrom(msg.sender, address(this), amountQuote);
        targetToken.transferFrom(msg.sender, address(this), amountTarget);
        reserveQuote += amountQuote;
        reserveTarget += amountTarget;
        emit LiquidityAdded(amountQuote, amountTarget);
    }

    /// @notice Constant-product quote: out = reserveTarget * in / (reserveQuote + in).
    function getAmountOut(uint256 amountIn) public view returns (uint256) {
        require(reserveQuote > 0 && reserveTarget > 0, "no liquidity");
        return (amountIn * reserveTarget) / (reserveQuote + amountIn);
    }

    /// @notice Swap quote tokens for target tokens at the pool price.
    ///         Caller must approve the quote token. Target goes to `to`.
    function swapQuoteForTarget(uint256 amountIn, uint256 minOut, address to) external returns (uint256 amountOut) {
        require(amountIn > 0, "zero in");
        amountOut = getAmountOut(amountIn);
        require(amountOut >= minOut, "slippage");
        require(amountOut < reserveTarget, "pool drained");

        quoteToken.transferFrom(msg.sender, address(this), amountIn);
        reserveQuote += amountIn;
        reserveTarget -= amountOut;
        targetToken.transfer(to, amountOut);

        emit Swap(msg.sender, amountIn, amountOut);
    }
}
