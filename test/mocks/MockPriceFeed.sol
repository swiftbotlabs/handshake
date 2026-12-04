// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @notice Rehearsal-only price source: its runtime code is etched (anvil_setCode) over the Aave oracle's WETH source on a
///         LOCAL Base fork, so the fork sees an ETH price drop. Slot 0 holds the answer (8 decimals). Never deployed for real.
contract MockPriceFeed {
    int256 public latestAnswer;

    function decimals() external pure returns (uint8) {
        return 8;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, latestAnswer, block.timestamp, block.timestamp, 1);
    }
}
