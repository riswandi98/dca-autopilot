// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test } from "forge-std/Test.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { MockERC20 } from "../src/MockERC20.sol";
import { MockAMM } from "../src/MockAMM.sol";
import { DcaVault } from "../src/DcaVault.sol";
import { DcaScheduler } from "../src/DcaScheduler.sol";
import { MockSystemContract } from "./MockSystemContract.sol";

/// @notice Full local coverage of DCA Autopilot: schedule mirroring from
///         vault events, cron-tick due checks, the emulated end-to-end loop
///         (cron log -> scheduler react -> callback request -> proxy delivery
///         -> vault buy on the pool), callback authentication, pause/cancel,
///         caps, and the insufficient-balance skip path.
contract DcaAutopilotTest is Test {
    address payable internal constant SYSTEM_ADDR = payable(0x8888888888888888888888888888888888888888);
    uint256 internal constant SEPOLIA = 11155111;
    uint256 internal constant CRON_TOPIC = uint256(keccak256("Cron10(uint256)"));
    address internal constant LEGACY_SERVICE = 0x0000000000000000000000000000000000fffFfF;

    address payable internal proxy = payable(makeAddr("callbackProxy"));
    address internal user = makeAddr("user");
    address internal stranger = makeAddr("stranger");

    MockSystemContract internal system;
    MockERC20 internal quote;
    MockERC20 internal target;
    MockAMM internal amm;
    DcaVault internal vault;
    DcaScheduler internal scheduler;

    uint256 internal constant START = 1_000_000;

    function setUp() public {
        vm.warp(START);

        MockSystemContract mock = new MockSystemContract();
        vm.etch(SYSTEM_ADDR, address(mock).code);
        system = MockSystemContract(SYSTEM_ADDR);

        quote = new MockERC20("Test USD", "TUSD");
        target = new MockERC20("Test Target", "TTGT");
        amm = new MockAMM(quote, target);

        // Seed the pool: 10,000 TUSD against 20,000 TTGT (1 TUSD ~ 2 TTGT).
        quote.mint(address(this), 10_000 ether);
        target.mint(address(this), 20_000 ether);
        quote.approve(address(amm), type(uint256).max);
        target.approve(address(amm), type(uint256).max);
        amm.addLiquidity(10_000 ether, 20_000 ether);

        scheduler = new DcaScheduler{ value: 1 ether }(SEPOLIA, CRON_TOPIC);
        vault = new DcaVault{ value: 1 ether }(IPayable(proxy), address(scheduler), quote, target, amm);
        scheduler.setVault(address(vault));

        // Fund the user with 1,000 TUSD and deposit 500 into the vault.
        quote.mint(user, 1_000 ether);
        vm.startPrank(user);
        quote.approve(address(vault), type(uint256).max);
        vault.deposit(500 ether);
        vm.stopPrank();
    }

    // ------------------------------------------------------------- helpers

    function _createdRecord(address user_, uint256 amountPerBuy, uint256 interval, uint256 firstBuyAt)
        internal
        view
        returns (IReactive.LogRecord memory)
    {
        return IReactive.LogRecord({
            chainId: SEPOLIA,
            contractAddress: address(vault),
            topic0: scheduler.SCHEDULE_CREATED_TOPIC(),
            topic1: uint256(uint160(user_)),
            topic2: 0,
            topic3: 0,
            data: abi.encode(amountPerBuy, interval, firstBuyAt),
            blockNumber: 1,
            opCode: 2,
            blockHash: 0,
            txHash: 0,
            logIndex: 0
        });
    }

    function _cancelledRecord(address user_) internal view returns (IReactive.LogRecord memory) {
        return IReactive.LogRecord({
            chainId: SEPOLIA,
            contractAddress: address(vault),
            topic0: scheduler.SCHEDULE_CANCELLED_TOPIC(),
            topic1: uint256(uint160(user_)),
            topic2: 0,
            topic3: 0,
            data: "",
            blockNumber: 2,
            opCode: 2,
            blockHash: 0,
            txHash: 0,
            logIndex: 0
        });
    }

    function _cronRecord() internal view returns (IReactive.LogRecord memory) {
        return IReactive.LogRecord({
            chainId: scheduler.LASNA_CHAIN_ID(),
            contractAddress: LEGACY_SERVICE,
            topic0: CRON_TOPIC,
            topic1: 0,
            topic2: 0,
            topic3: 0,
            data: abi.encode(block.timestamp),
            blockNumber: 3,
            opCode: 2,
            blockHash: 0,
            txHash: 0,
            logIndex: 0
        });
    }

    function _createSchedule(uint256 amountPerBuy, uint256 interval, uint256 totalBuys) internal returns (uint256 firstBuyAt) {
        firstBuyAt = block.timestamp + interval;
        // Build the record BEFORE pranking: evaluating it makes external
        // getter calls, which would otherwise consume the prank.
        IReactive.LogRecord memory record = _createdRecord(user, amountPerBuy, interval, firstBuyAt);
        vm.prank(user);
        vault.createSchedule(amountPerBuy, interval, totalBuys, firstBuyAt);
        vm.prank(SYSTEM_ADDR);
        scheduler.react(record);
    }

    function _deliverCron() internal {
        IReactive.LogRecord memory record = _cronRecord();
        vm.prank(SYSTEM_ADDR);
        scheduler.react(record);
    }

    function _deliverCancelled(address user_) internal {
        IReactive.LogRecord memory record = _cancelledRecord(user_);
        vm.prank(SYSTEM_ADDR);
        scheduler.react(record);
    }

    function _deliverLastCallback() internal {
        bytes memory payload = system.lastCallbackPayload();
        address schedulerAddr = address(scheduler);
        assembly {
            mstore(add(payload, 0x24), schedulerAddr)
        }
        vm.prank(proxy);
        (bool ok, bytes memory err) = address(vault).call(payload);
        if (!ok) {
            assembly {
                revert(add(err, 0x20), mload(err))
            }
        }
    }

    // --------------------------------------------------------------- tests

    function test_SchedulerSubscribesToCronAndVaultEvents() public view {
        // 1 cron subscription at construction + 2 vault subscriptions in setVault.
        assertEq(system.subscribeCalls(), 3);
        assertEq(system.lastSubContract(), address(vault));
        assertEq(system.lastSubTopic0(), scheduler.SCHEDULE_CANCELLED_TOPIC());
    }

    function test_ScheduleCreatedIsMirrored() public {
        uint256 firstBuyAt = _createSchedule(50 ether, 600, 5);

        (uint256 interval, uint256 nextBuyAt, bool active) = scheduler.mirrors(user);
        assertEq(interval, 600);
        assertEq(nextBuyAt, firstBuyAt);
        assertTrue(active);
        assertEq(scheduler.userCount(), 1);
        assertEq(scheduler.schedulesSeen(), 1);
    }

    function test_CronTickBeforeDueRequestsNothing() public {
        _createSchedule(50 ether, 600, 5);

        _deliverCron();

        assertEq(scheduler.ticks(), 1);
        assertEq(system.callbackRequests(), 0);
    }

    function test_CronTickWhenDueRequestsBuyCallback() public {
        uint256 firstBuyAt = _createSchedule(50 ether, 600, 5);
        vm.warp(firstBuyAt);

        _deliverCron();

        assertEq(system.callbackRequests(), 1);
        assertEq(system.lastCallbackChainId(), SEPOLIA);
        assertEq(system.lastCallbackRecipient(), address(vault));
        assertEq(scheduler.buysTriggered(), 1);

        bytes memory payload = system.lastCallbackPayload();
        bytes4 selector;
        address reserved;
        address who;
        assembly {
            selector := mload(add(payload, 0x20))
            reserved := mload(add(payload, 0x24))
            who := mload(add(payload, 0x44))
        }
        assertEq(selector, bytes4(keccak256("executeBuy(address,address)")));
        assertEq(reserved, address(0)); // placeholder the network overwrites
        assertEq(who, user);
    }

    function test_FullLoopCronToBuy() public {
        uint256 firstBuyAt = _createSchedule(50 ether, 600, 5);
        vm.warp(firstBuyAt);

        // Cron fires on Lasna; the scheduler requests the callback.
        _deliverCron();
        assertEq(system.callbackRequests(), 1);

        // The proxy delivers it on Sepolia with the scheduler address injected.
        uint256 expectedOut = amm.getAmountOut(50 ether);
        _deliverLastCallback();

        assertEq(vault.quoteBalance(user), 450 ether);
        assertEq(vault.targetBalance(user), expectedOut);
        assertGt(expectedOut, 0);

        (,,, uint256 buysLeft, bool active, bool paused) = vault.schedules(user);
        assertEq(buysLeft, 4);
        assertTrue(active);
        assertFalse(paused);
    }

    function test_BuyNotDueIsIgnoredByVault() public {
        _createSchedule(50 ether, 600, 5);

        vm.prank(proxy);
        vault.executeBuy(address(scheduler), user);

        assertEq(vault.quoteBalance(user), 500 ether);
        assertEq(vault.targetBalance(user), 0);
    }

    function test_ExecuteBuyRejectsNonProxyCaller() public {
        _createSchedule(50 ether, 600, 5);
        vm.prank(stranger);
        vm.expectRevert();
        vault.executeBuy(address(scheduler), user);
    }

    function test_ExecuteBuyRejectsWrongReactiveSender() public {
        _createSchedule(50 ether, 600, 5);
        vm.prank(proxy);
        vm.expectRevert();
        vault.executeBuy(stranger, user);
    }

    function test_SchedulerReactRejectsNonSystemCaller() public {
        IReactive.LogRecord memory record = _cronRecord();
        vm.prank(stranger);
        vm.expectRevert();
        scheduler.react(record);
    }

    function test_PausedScheduleDoesNotBuy() public {
        uint256 firstBuyAt = _createSchedule(50 ether, 600, 5);
        vm.prank(user);
        vault.pauseSchedule();
        vm.warp(firstBuyAt);

        _deliverCron();
        _deliverLastCallback();

        assertEq(vault.quoteBalance(user), 500 ether);
        assertEq(vault.targetBalance(user), 0);
    }

    function test_CancelStopsFutureBuys() public {
        _createSchedule(50 ether, 600, 5);

        vm.prank(user);
        vault.cancelSchedule();
        _deliverCancelled(user);

        (,, bool active) = scheduler.mirrors(user);
        assertFalse(active);
        assertEq(scheduler.userCount(), 0);

        vm.warp(block.timestamp + 3600);
        _deliverCron();
        assertEq(system.callbackRequests(), 0);
    }

    function test_ScheduleCompletesAfterLastBuy() public {
        uint256 firstBuyAt = _createSchedule(50 ether, 600, 1);
        vm.warp(firstBuyAt);

        _deliverCron();
        _deliverLastCallback();

        (,,, uint256 buysLeft, bool active,) = vault.schedules(user);
        assertEq(buysLeft, 0);
        assertFalse(active);
        assertEq(vault.quoteBalance(user), 450 ether);
        assertGt(vault.targetBalance(user), 0);
    }

    function test_InsufficientBalanceSkipsAndAdvances() public {
        // Deposit is 500; schedule wants 600 per buy.
        uint256 firstBuyAt = _createSchedule(600 ether, 600, 3);
        vm.warp(firstBuyAt);

        _deliverCron();
        _deliverLastCallback();

        assertEq(vault.quoteBalance(user), 500 ether);
        assertEq(vault.targetBalance(user), 0);
        (,, uint256 nextBuyAt, uint256 buysLeft, bool active,) = vault.schedules(user);
        assertEq(nextBuyAt, firstBuyAt + 600);
        assertEq(buysLeft, 3); // a skip does not consume a buy
        assertTrue(active);
    }

    function test_ScheduleCapsAreEnforced() public {
        vm.startPrank(user);
        vm.expectRevert();
        vault.createSchedule(50 ether, 59, 5, 0); // below MIN_INTERVAL
        vm.expectRevert();
        vault.createSchedule(50 ether, 31 days, 5, 0); // above MAX_INTERVAL
        vm.expectRevert();
        vault.createSchedule(10_001 ether, 600, 5, 0); // above MAX_AMOUNT_PER_BUY
        vm.expectRevert();
        vault.createSchedule(50 ether, 600, 0, 0); // zero buys
        vm.expectRevert();
        vault.createSchedule(50 ether, 600, 366, 0); // above MAX_BUYS
        vm.expectRevert();
        vault.createSchedule(50 ether, 600, 5, block.timestamp - 1); // first buy in the past
        vm.stopPrank();
    }

    function test_SecondActiveScheduleReverts() public {
        _createSchedule(50 ether, 600, 5);
        vm.prank(user);
        vm.expectRevert();
        vault.createSchedule(10 ether, 600, 5, 0);
    }

    function test_WithdrawQuoteAndTarget() public {
        uint256 firstBuyAt = _createSchedule(50 ether, 600, 5);
        vm.warp(firstBuyAt);
        _deliverCron();
        _deliverLastCallback();

        uint256 targetHeld = vault.targetBalance(user);
        assertGt(targetHeld, 0);

        vm.startPrank(user);
        vault.withdrawQuote(100 ether);
        vault.withdrawTarget(targetHeld);
        vm.stopPrank();

        assertEq(vault.quoteBalance(user), 350 ether);
        assertEq(vault.targetBalance(user), 0);
        assertEq(quote.balanceOf(user), 600 ether); // 500 undeposited + 100 back
        assertEq(target.balanceOf(user), targetHeld);
    }
}
