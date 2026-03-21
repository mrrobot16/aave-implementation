// SPDX-License-Identifier: UNLICENSED
pragma solidity >=0.8.28 <0.9.0;

import {Script, console2 as console} from 'forge-std/Script.sol';
import {MockPriceFeed} from './MockPriceFeed.sol';

/// @notice Deploys a MockPriceFeed and optionally a mock ERC-20 underlying.
///
/// Environment variables:
///   DEPLOYER_PRIVATE_KEY  - deployer private key
///   MOCK_PRICE            - initial price in feed units (e.g. 200000000000 = $2000 with 8 decimals)
///   ORACLE_DECIMALS       - must match AaveOracle decimals (default: 8)
///
/// Usage:
///   forge script scripts/DeployMockPriceFeed.s.sol \
///     --rpc-url $RPC_URL --broadcast -vvvv
contract DeployMockPriceFeed is Script {
  function run() external {
    uint256 deployerKey    = vm.envUint('DEPLOYER_PRIVATE_KEY');
    int256  mockPrice      = int256(vm.envOr('MOCK_PRICE', uint256(2_000e8))); // $2 000 default
    uint8   oracleDecimals = uint8(vm.envOr('ORACLE_DECIMALS', uint256(8)));

    vm.startBroadcast(deployerKey);
    MockPriceFeed feed = new MockPriceFeed(oracleDecimals, mockPrice);
    vm.stopBroadcast();

    console.log('MockPriceFeed deployed:', address(feed));
    console.log('  decimals :', feed.decimals());
    console.log('  price    :', uint256(mockPrice));
  }
}
