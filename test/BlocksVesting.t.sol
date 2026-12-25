// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {BlocksToken} from "../src/BlocksToken.sol";
import {BlocksVesting} from "../src/BlocksVesting.sol";

contract BlocksVestingTest is Test {
    BlocksToken internal token;
    BlocksVesting internal vault;

    address internal controller = makeAddr("controller");
    address internal bootstrap = makeAddr("bootstrap");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    uint256 internal miningStart;

    function setUp() public {
        miningStart = block.timestamp + 1 hours;
        vault = new BlocksVesting(controller);
        token = new BlocksToken(controller, address(vault), bootstrap, miningStart);

        vm.prank(controller);
        vault.initializeToken(token);
    }

    function _award(uint256 round, address beneficiary) internal returns (uint256 amount) {
        uint256 ends = miningStart + (round + 1) * 1 hours;
        if (block.timestamp < ends) vm.warp(ends);

        vm.startPrank(controller);
        amount = token.mintMiningReward(round);
        vault.recordReward(round, beneficiary);
        vm.stopPrank();
    }

    function _roundIds(uint256 round) internal pure returns (uint256[] memory ids) {
        ids = new uint256[](1);
        ids[0] = round;
    }

    function testInitializeOnlyOnce() public {
        vm.prank(controller);
        vm.expectRevert(BlocksVesting.AlreadyInitialized.selector);
        vault.initializeToken(token);
    }

    function testUnauthorizedInitialize() public {
        BlocksVesting uninitialized = new BlocksVesting(controller);
        vm.prank(bob);
        vm.expectRevert(BlocksVesting.Unauthorized.selector);
        uninitialized.initializeToken(token);
    }

    function testRejectTokenForDifferentVault() public {
        BlocksVesting uninitialized = new BlocksVesting(controller);
        vm.prank(controller);
        vm.expectRevert(BlocksVesting.InvalidConfiguration.selector);
        uninitialized.initializeToken(token);
    }

    function testCannotRecordWithoutMint() public {
        vm.prank(controller);
        vm.expectRevert(BlocksVesting.RewardNotMinted.selector);
        vault.recordReward(0, alice);
    }

    function testOnlyControllerCanRecord() public {
        vm.warp(miningStart + 1 hours);
        vm.prank(controller);
        token.mintMiningReward(0);

        vm.prank(bob);
        vm.expectRevert(BlocksVesting.Unauthorized.selector);
        vault.recordReward(0, bob);
    }

    function testCannotRecordSameRoundTwice() public {
        _award(0, alice);

        vm.prank(controller);
        vm.expectRevert(BlocksVesting.RewardAlreadyRecorded.selector);
        vault.recordReward(0, bob);
    }

    function testCannotRecordWithoutExactMintReconciliation() public {
        vm.warp(miningStart + 2 hours);
        vm.startPrank(controller);
        token.mintMiningReward(0);
        token.mintMiningReward(1);

        vm.expectRevert(BlocksVesting.FundingMismatch.selector);
        vault.recordReward(0, alice);
        vm.stopPrank();
    }

    function testNoImmediateUnlock() public {
        uint256 amount = _award(0, alice);

        assertEq(vault.claimable(0), 0);
        assertEq(token.balanceOf(address(vault)), amount);
        assertEq(vault.totalAwarded(), amount);
        assertEq(vault.outstandingRewards(), amount);

        vm.prank(alice);
        vm.expectRevert(BlocksVesting.NothingToClaim.selector);
        vault.claim(_roundIds(0));
    }

    function testLinearVestingAndFinalClaim() public {
        uint256 amount = _award(0, alice);
        uint256 awardedAt = block.timestamp;

        vm.warp(awardedAt + 15 days);
        assertEq(vault.claimable(0), amount / 2);

        vm.prank(alice);
        uint256 firstClaim = vault.claim(_roundIds(0));

        assertEq(firstClaim, amount / 2);
        assertEq(token.balanceOf(alice), firstClaim);
        assertEq(vault.claimable(0), 0);

        vm.warp(awardedAt + 30 days);
        vm.prank(alice);
        uint256 finalClaim = vault.claim(_roundIds(0));

        assertEq(firstClaim + finalClaim, amount);
        assertEq(token.balanceOf(alice), amount);
        assertEq(vault.totalClaimed(), amount);
        assertEq(vault.outstandingRewards(), 0);
    }

    function testCannotStealAnotherWalletReward() public {
        _award(0, alice);
        vm.warp(block.timestamp + 30 days);

        vm.prank(bob);
        vm.expectRevert(BlocksVesting.Unauthorized.selector);
        vault.claim(_roundIds(0));

        assertEq(token.balanceOf(bob), 0);
    }

    function testDuplicateClaimIdsCannotDoublePay() public {
        uint256 amount = _award(0, alice);
        vm.warp(block.timestamp + 30 days);

        uint256[] memory ids = new uint256[](2);
        ids[0] = 0;
        ids[1] = 0;

        vm.prank(alice);
        uint256 paid = vault.claim(ids);
        assertEq(paid, amount);

        vm.prank(alice);
        vm.expectRevert(BlocksVesting.NothingToClaim.selector);
        vault.claim(ids);
    }

    function testSeparateRewardsAndClaimBatch() public {
        uint256 a = _award(0, alice);
        uint256 b = _award(1, alice);
        uint256 c = _award(2, bob);

        vm.warp(block.timestamp + 30 days);

        uint256[] memory ids = new uint256[](2);
        ids[0] = 0;
        ids[1] = 1;

        vm.prank(alice);
        vault.claim(ids);
        assertEq(token.balanceOf(alice), a + b);
        assertEq(vault.outstandingRewards(), c);
        assertEq(token.balanceOf(address(vault)), c);

        vm.prank(bob);
        vault.claim(_roundIds(2));
        assertEq(token.balanceOf(bob), c);
        assertEq(vault.outstandingRewards(), 0);
    }

    function testClaimBatchLimit() public {
        uint256[] memory ids = new uint256[](51);
        vm.expectRevert(BlocksVesting.InvalidBatch.selector);
        vault.claim(ids);
    }

    function testFuzzNeverClaimMoreThanAward(uint256 elapsed) public {
        uint256 amount = _award(0, alice);
        elapsed = bound(elapsed, 0, 90 days);
        vm.warp(block.timestamp + elapsed);

        uint256 expected = elapsed >= 30 days ? amount : amount * elapsed / 30 days;
        assertEq(vault.claimable(0), expected);
        assertLe(expected, amount);

        if (expected > 0) {
            vm.prank(alice);
            uint256 paid = vault.claim(_roundIds(0));
            assertEq(paid, expected);
            assertEq(vault.outstandingRewards(), amount - paid);
            assertGe(token.balanceOf(address(vault)), vault.outstandingRewards());
        }
    }
}
