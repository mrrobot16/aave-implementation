// SPDX-License-Identifier: UNLICENSED
pragma solidity >=0.8.28 <0.9.0;

import {IPriceFeed} from 'src/spoke/interfaces/IPriceFeed.sol';

/// @title MockPriceFeed
/// @author HG
/// @notice Minimal Chainlink-compatible price feed for use on testnets.
/// @dev Answers in the same decimals as AaveOracle (default: 8).
///      The owner can update the price at any time.
contract MockPriceFeed is IPriceFeed {
  /// @notice The base number of decimals for the price. 
  uint8   public immutable DECIMAL_BASE;
  /// @notice The current price.
  int256  private _price;
  /// @notice The owner of the contract.
  address public owner;

  modifier onlyOwner() {
    require(msg.sender == owner, 'not owner');
    _;
  }
  /// @notice constructor. 
  /// @param decimals_ The number of decimals for the price.
  /// @param initialPrice_ The initial price.
  constructor(uint8 decimals_, int256 initialPrice_) {
    DECIMAL_BASE = decimals_;
    _price   = initialPrice_;
    owner    = msg.sender;
  }

  /// @notice Update the reported price.
  /// @param newPrice The new price value to set.
  function setPrice(int256 newPrice) external onlyOwner {
    _price = newPrice;
  }
  

  /// @inheritdoc IPriceFeed
  function decimals() external view override returns (uint8) {
    return DECIMAL_BASE;
  }

  /// @inheritdoc IPriceFeed
  function description() external pure override returns (string memory) {
    return 'MockPriceFeed';
  }

  /// @inheritdoc IPriceFeed
  function latestAnswer() external view override returns (int256) {
    return _price;
  }
}
