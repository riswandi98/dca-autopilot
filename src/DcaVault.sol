// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";
import { MockERC20 } from "./MockERC20.sol";
import { MockAMM } from "./MockAMM.sol";

/// @title DcaVault
/// @notice The destination-chain half of DCA Autopilot (deployed on Ethereum
///         Sepolia). A user deposits a quote token once, creates one schedule
///         (fixed amount per buy, fixed interval, fixed number of buys), and
///         then does nothing: a reactive contract on the Reactive Network
///         calls `executeBuy` back into this vault on schedule, and each call
///         swaps one slice of the user's deposit into the target token on
///         the pool. No server, no keeper bot, no further signatures.
///
///         The vault is the source of truth for every schedule: `executeBuy`
///         re-checks activeness, pause state, due time, and balance itself,
///         so an early, late, or duplicated callback can never cause a
///         wrong buy.
contract DcaVault is AbstractCallback {
    uint256 public constant MIN_INTERVAL = 60; // seconds
    uint256 public constant MAX_INTERVAL = 30 days;
    uint256 public constant MAX_AMOUNT_PER_BUY = 10_000 ether; // in quote-token units
    uint256 public constant MAX_BUYS = 365;

    MockERC20 public immutable quoteToken;
    MockERC20 public immutable targetToken;
    MockAMM public immutable amm;

    struct Schedule {
        uint256 amountPerBuy;
        uint256 intervalSeconds;
        uint256 nextBuyAt;
        uint256 buysLeft;
        bool active;
        bool paused;
    }

    mapping(address => uint256) public quoteBalance;
    mapping(address => uint256) public targetBalance;
    mapping(address => Schedule) public schedules;

    event Deposited(address indexed user, uint256 amount);
    event QuoteWithdrawn(address indexed user, uint256 amount);
    event TargetWithdrawn(address indexed user, uint256 amount);
    event ScheduleCreated(address indexed user, uint256 amountPerBuy, uint256 intervalSeconds, uint256 firstBuyAt);
    event SchedulePaused(address indexed user);
    event ScheduleResumed(address indexed user);
    event ScheduleCancelled(address indexed user);
    event ScheduleCompleted(address indexed user);
    event BuyExecuted(address indexed user, uint256 amountIn, uint256 amountOut, uint256 nextBuyAt);
    event BuySkipped(address indexed user, string reason);

    error ScheduleExists();
    error NoActiveSchedule();
    error BadAmount();
    error BadInterval();
    error BadBuyCount();
    error BadFirstBuy();
    error InsufficientBalance();

    constructor(IPayable callbackProxy_, address callbackSender_, MockERC20 quoteToken_, MockERC20 targetToken_, MockAMM amm_)
        payable
        AbstractCallback(callbackProxy_, callbackSender_)
    {
        quoteToken = quoteToken_;
        targetToken = targetToken_;
        amm = amm_;
    }

    // ------------------------------------------------------------------ funds

    /// @notice Deposit quote tokens. Approve this vault first.
    function deposit(uint256 amount) external {
        require(amount > 0, "zero");
        quoteToken.transferFrom(msg.sender, address(this), amount);
        quoteBalance[msg.sender] += amount;
        emit Deposited(msg.sender, amount);
    }

    /// @notice Withdraw unspent quote tokens at any time.
    function withdrawQuote(uint256 amount) external {
        if (quoteBalance[msg.sender] < amount) revert InsufficientBalance();
        quoteBalance[msg.sender] -= amount;
        quoteToken.transfer(msg.sender, amount);
        emit QuoteWithdrawn(msg.sender, amount);
    }

    /// @notice Withdraw target tokens accumulated by executed buys.
    function withdrawTarget(uint256 amount) external {
        if (targetBalance[msg.sender] < amount) revert InsufficientBalance();
        targetBalance[msg.sender] -= amount;
        targetToken.transfer(msg.sender, amount);
        emit TargetWithdrawn(msg.sender, amount);
    }

    // -------------------------------------------------------------- schedules

    /// @notice Create the caller's one active schedule. Emits ScheduleCreated,
    ///         which the reactive scheduler mirrors to know when to fire.
    /// @param firstBuyAt Timestamp of the first buy; 0 means "one interval from now".
    function createSchedule(uint256 amountPerBuy, uint256 intervalSeconds, uint256 totalBuys, uint256 firstBuyAt) external {
        Schedule storage s = schedules[msg.sender];
        if (s.active) revert ScheduleExists();
        if (amountPerBuy == 0 || amountPerBuy > MAX_AMOUNT_PER_BUY) revert BadAmount();
        if (intervalSeconds < MIN_INTERVAL || intervalSeconds > MAX_INTERVAL) revert BadInterval();
        if (totalBuys == 0 || totalBuys > MAX_BUYS) revert BadBuyCount();

        uint256 first = firstBuyAt == 0 ? block.timestamp + intervalSeconds : firstBuyAt;
        if (first < block.timestamp) revert BadFirstBuy();

        s.amountPerBuy = amountPerBuy;
        s.intervalSeconds = intervalSeconds;
        s.nextBuyAt = first;
        s.buysLeft = totalBuys;
        s.active = true;
        s.paused = false;

        emit ScheduleCreated(msg.sender, amountPerBuy, intervalSeconds, first);
    }

    function pauseSchedule() external {
        Schedule storage s = schedules[msg.sender];
        if (!s.active) revert NoActiveSchedule();
        s.paused = true;
        emit SchedulePaused(msg.sender);
    }

    function resumeSchedule() external {
        Schedule storage s = schedules[msg.sender];
        if (!s.active) revert NoActiveSchedule();
        s.paused = false;
        emit ScheduleResumed(msg.sender);
    }

    /// @notice Cancel the schedule. Funds stay in the vault and can be
    ///         withdrawn. Emits ScheduleCancelled for the scheduler mirror.
    function cancelSchedule() external {
        Schedule storage s = schedules[msg.sender];
        if (!s.active) revert NoActiveSchedule();
        s.active = false;
        s.paused = false;
        s.buysLeft = 0;
        emit ScheduleCancelled(msg.sender);
    }

    // --------------------------------------------------------------- callback

    /// @notice Called by the chain's callback proxy, on behalf of the DCA
    ///         scheduler reactive contract, when a buy comes due. The first
    ///         argument is injected by the Reactive Network (the scheduler's
    ///         own address) and authenticated by `onlyCallbackSender`.
    function executeBuy(address reactive_, address user) external onlyServiceProvider onlyCallbackSender(reactive_) {
        Schedule storage s = schedules[user];

        if (!s.active || s.paused) return;
        if (block.timestamp < s.nextBuyAt) return;

        if (quoteBalance[user] < s.amountPerBuy) {
            s.nextBuyAt = block.timestamp + s.intervalSeconds;
            emit BuySkipped(user, "insufficient balance");
            return;
        }

        uint256 amountIn = s.amountPerBuy;
        quoteBalance[user] -= amountIn;

        if (quoteToken.allowance(address(this), address(amm)) < amountIn) {
            quoteToken.approve(address(amm), type(uint256).max);
        }
        uint256 amountOut = amm.swapQuoteForTarget(amountIn, 0, address(this));
        targetBalance[user] += amountOut;

        s.buysLeft -= 1;
        s.nextBuyAt = block.timestamp + s.intervalSeconds;
        emit BuyExecuted(user, amountIn, amountOut, s.nextBuyAt);

        if (s.buysLeft == 0) {
            s.active = false;
            emit ScheduleCompleted(user);
        }
    }

    /// @notice Lets anyone settle this contract's callback debt from its own
    ///         balance so callback delivery can resume.
    function coverDebt() external {
        _coverDebt();
    }
}
