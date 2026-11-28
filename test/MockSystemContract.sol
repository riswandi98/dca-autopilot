// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";

/// @title MockSystemContract
/// @notice Test double for the Reactive system contract. Etched over the real
///         system contract address in tests; records subscriptions and
///         callback requests so the reactive flow can be asserted locally.
contract MockSystemContract is ISystemContract {
    uint256 public subscribeCalls;
    uint256 public lastSubChainId;
    address public lastSubContract;
    uint256 public lastSubTopic0;

    uint256 public callbackRequests;
    uint256 public lastCallbackChainId;
    address public lastCallbackRecipient;
    uint64 public lastCallbackGasLimit;
    bytes public lastCallbackPayload;

    function subscribe(uint256 chainId_, address contract_, uint256 topic0_, uint256, uint256, uint256) external override {
        subscribeCalls++;
        lastSubChainId = chainId_;
        lastSubContract = contract_;
        lastSubTopic0 = topic0_;
    }

    function unsubscribe(uint256, address, uint256, uint256, uint256, uint256) external override {}

    function requestCallback(CallbackVersion version_, bytes memory config_) external override {
        CallbackConfiguration_V_1_0 memory config = abi.decode(config_, (CallbackConfiguration_V_1_0));
        require(version_ == CallbackVersion.V_1_0, "bad version");
        _record(config);
    }

    function requestCallbackV_1_0(CallbackConfiguration_V_1_0 memory config_) external override {
        _record(config_);
    }

    function _record(CallbackConfiguration_V_1_0 memory config) internal {
        callbackRequests++;
        lastCallbackChainId = config.chainId;
        lastCallbackRecipient = config.recipient;
        lastCallbackGasLimit = config.gasLimit;
        lastCallbackPayload = config.payload;
    }

    function debt(address) external pure override returns (uint256) {
        return 0;
    }

    receive() external payable override {}
}
