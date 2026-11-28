// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { AbstractReactive } from "@reactive/src/base/AbstractReactive.sol";

/// @title DcaScheduler
/// @notice The Reactive-Network half of DCA Autopilot (deployed on Lasna).
///         It watches two things at once:
///
///         1. The DcaVault on the destination chain: every ScheduleCreated /
///            ScheduleCancelled event updates this contract's mirror of who
///            has an active schedule and when their next buy is due.
///         2. The Cron events emitted by the legacy service contract on
///            Lasna itself: every cron tick, each mirrored schedule is
///            checked, and any schedule whose time has come gets an
///            `executeBuy` callback requested to the vault.
///
///         This is what replaces the keeper bot in a normal DCA setup: the
///         schedule bookkeeping and the due-checks run inside this contract,
///         driven purely by on-chain events. The vault re-verifies every
///         condition before spending anything, so this mirror only decides
///         *when to knock*, never *whether a buy is valid*.
contract DcaScheduler is AbstractReactive {
    uint256 public constant LASNA_CHAIN_ID = 5318007;
    address public constant LEGACY_SERVICE = 0x0000000000000000000000000000000000fffFfF;

    uint256 public constant SCHEDULE_CREATED_TOPIC = uint256(keccak256("ScheduleCreated(address,uint256,uint256,uint256)"));
    uint256 public constant SCHEDULE_CANCELLED_TOPIC = uint256(keccak256("ScheduleCancelled(address)"));

    uint64 private constant CALLBACK_GAS_LIMIT = 1_000_000;

    address public owner;
    uint256 public immutable destinationChainId;
    uint256 public immutable cronTopic;

    address public vault;

    struct Mirror {
        uint256 intervalSeconds;
        uint256 nextBuyAt;
        bool active;
    }

    mapping(address => Mirror) public mirrors;
    address[] public users;
    mapping(address => uint256) private userIndexPlusOne;

    uint256 public ticks;
    uint256 public schedulesSeen;
    uint256 public buysTriggered;

    event VaultSet(address indexed vault);
    event ScheduleMirrored(address indexed user, uint256 intervalSeconds, uint256 nextBuyAt);
    event ScheduleMirrorCancelled(address indexed user);
    event BuyTriggered(address indexed user, uint256 nextBuyAt);

    error NotOwner();
    error VaultAlreadySet();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /// @param cronTopic_ Topic 0 of the legacy service contract's Cron event
    ///        to subscribe to (verified against live Lasna logs at deploy time).
    constructor(uint256 destinationChainId_, uint256 cronTopic_) payable {
        owner = msg.sender;
        destinationChainId = destinationChainId_;
        cronTopic = cronTopic_;

        SYSTEM.subscribe(
            LASNA_CHAIN_ID,
            LEGACY_SERVICE,
            cronTopic_,
            REACTIVE_IGNORE,
            REACTIVE_IGNORE,
            REACTIVE_IGNORE
        );
    }

    /// @notice Deployment-order bridge: the vault needs this contract's
    ///         address at construction, so the vault is set afterwards; this
    ///         call also creates the subscriptions to its schedule events.
    function setVault(address vault_) external onlyOwner {
        if (vault != address(0)) revert VaultAlreadySet();
        vault = vault_;
        emit VaultSet(vault_);

        SYSTEM.subscribe(
            destinationChainId,
            vault_,
            SCHEDULE_CREATED_TOPIC,
            REACTIVE_IGNORE,
            REACTIVE_IGNORE,
            REACTIVE_IGNORE
        );
        SYSTEM.subscribe(
            destinationChainId,
            vault_,
            SCHEDULE_CANCELLED_TOPIC,
            REACTIVE_IGNORE,
            REACTIVE_IGNORE,
            REACTIVE_IGNORE
        );
    }

    function userCount() external view returns (uint256) {
        return users.length;
    }

    /// @inheritdoc IReactive
    function react(LogRecord memory log_) external onlySystem {
        if (log_.contractAddress == LEGACY_SERVICE && log_.topic0 == cronTopic) {
            ticks++;
            _onTick();
            return;
        }

        if (log_.contractAddress != vault || vault == address(0)) {
            return;
        }

        if (log_.topic0 == SCHEDULE_CREATED_TOPIC) {
            address user = address(uint160(log_.topic1));
            (, uint256 intervalSeconds, uint256 firstBuyAt) = abi.decode(log_.data, (uint256, uint256, uint256));

            Mirror storage m = mirrors[user];
            m.intervalSeconds = intervalSeconds;
            m.nextBuyAt = firstBuyAt;
            m.active = true;

            if (userIndexPlusOne[user] == 0) {
                users.push(user);
                userIndexPlusOne[user] = users.length;
            }
            schedulesSeen++;
            emit ScheduleMirrored(user, intervalSeconds, firstBuyAt);
            return;
        }

        if (log_.topic0 == SCHEDULE_CANCELLED_TOPIC) {
            address user = address(uint160(log_.topic1));
            mirrors[user].active = false;
            _removeUser(user);
            emit ScheduleMirrorCancelled(user);
            return;
        }
    }

    function _onTick() internal {
        uint256 count = users.length;
        for (uint256 i = 0; i < count; i++) {
            address user = users[i];
            Mirror storage m = mirrors[user];
            if (!m.active || block.timestamp < m.nextBuyAt) {
                continue;
            }

            uint256 next = block.timestamp + m.intervalSeconds;
            m.nextBuyAt = next;
            buysTriggered++;

            // First payload argument is reserved: the network overwrites it
            // with this contract's address so the vault can authenticate.
            bytes memory payload = abi.encodeWithSignature("executeBuy(address,address)", address(0), user);
            SYSTEM.requestCallbackV_1_0(
                ISystemContract.CallbackConfiguration_V_1_0({
                    chainId: destinationChainId,
                    recipient: vault,
                    gasLimit: CALLBACK_GAS_LIMIT,
                    payload: payload
                })
            );

            emit BuyTriggered(user, next);
        }
    }

    function _removeUser(address user) internal {
        uint256 idxPlus = userIndexPlusOne[user];
        if (idxPlus == 0) return;
        uint256 idx = idxPlus - 1;
        uint256 last = users.length - 1;
        if (idx != last) {
            address moved = users[last];
            users[idx] = moved;
            userIndexPlusOne[moved] = idx + 1;
        }
        users.pop();
        userIndexPlusOne[user] = 0;
    }

    /// @notice Lets anyone settle this contract's reactive-service debt from
    ///         its own balance so event delivery can resume.
    function coverDebt() external {
        _coverDebt();
    }
}
