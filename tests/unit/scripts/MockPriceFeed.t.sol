// SPDX-License-Identifier: UNLICENSED
// Copyright (c) 2025 Aave Labs
pragma solidity ^0.8.0;

import {Test} from 'forge-std/Test.sol';
import {IPriceFeed} from 'src/spoke/interfaces/IPriceFeed.sol';
import {MockPriceFeed} from '../../../scripts/MockPriceFeed.sol';

/// @notice Unit tests for `scripts/MockPriceFeed.sol` (deploy-script mock), not `tests/mocks/MockPriceFeed.sol`.
contract ScriptMockPriceFeedTest is Test {
  address internal alice = makeAddr('alice');

  function test_constructor_setsDecimalsOwnerAndInitialPrice() public {
    uint8 dec = 8;
    int256 initial = 2_000e8;
    vm.prank(alice);
    MockPriceFeed feed = new MockPriceFeed(dec, initial);

    assertEq(feed.DECIMAL_BASE(), dec);
    assertEq(feed.owner(), alice);
    assertEq(feed.latestAnswer(), initial);
    assertEq(IPriceFeed(address(feed)).decimals(), dec);
  }

  function test_description() public {
    MockPriceFeed feed = new MockPriceFeed(8, 1e8);
    assertEq(feed.description(), 'MockPriceFeed');
  }

  function test_setPrice_updatesLatestAnswer() public {
    vm.prank(alice);
    MockPriceFeed feed = new MockPriceFeed(8, 100e8);

    int256 next = 150e8;
    vm.prank(alice);
    feed.setPrice(next);
    assertEq(feed.latestAnswer(), next);
  }

  function test_setPrice_revertsWhenNotOwner() public {
    vm.prank(alice);
    MockPriceFeed feed = new MockPriceFeed(8, 1e8);

    vm.expectRevert(abi.encodeWithSignature('Error(string)', 'not owner'));
    feed.setPrice(2e8);
  }
}
