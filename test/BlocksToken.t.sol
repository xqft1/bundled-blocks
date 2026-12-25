// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {BlocksToken} from "../src/BlocksToken.sol";

contract BlocksTokenTest is Test {
    BlocksToken internal token;

    address internal controller = makeAddr("controller");
    address internal vault = makeAddr("vestingVault");
    address internal bootstrap = makeAddr("bootstrap");
    address internal attacker = makeAddr("attacker");

    uint256 internal start;

    function setUp() public {
        start = block.timestamp + 1 hours;
        token = new BlocksToken(controller, vault, bootstrap, start);
    }

    function testGenesisAllocation() public view {
        assertEq(token.name(), "Bundled Blocks");
        assertEq(token.symbol(), "BLOCKS");
        assertEq(token.decimals(), 18);
        assertEq(token.cap(), 20_999_999 ether);
        assertEq(token.totalSupply(), 100_000 ether);
        assertEq(token.balanceOf(bootstrap), 100_000 ether);
        assertEq(token.balanceOf(controller), 0);
        assertEq(token.balanceOf(vault), 0);
    }

    function testUnauthorizedMintReverts() public {
        vm.warp(start + 1 hours);
        vm.prank(attacker);
        vm.expectRevert(BlocksToken.Unauthorized.selector);
        token.mintMiningReward(0);
    }

    function testCannotMintBeforeStart() public {
        vm.prank(controller);
        vm.expectRevert(BlocksToken.RoundNotComplete.selector);
        token.mintMiningReward(0);
    }

    function testCannotMintBeforeRoundEnds() public {
        vm.warp(start + 1 hours - 1);
        vm.prank(controller);
        vm.expectRevert(BlocksToken.RoundNotComplete.selector);
        token.mintMiningReward(0);
    }

    function testMintOnlyToVault() public {
        vm.warp(start + 1 hours);
        vm.prank(controller);
        uint256 reward = token.mintMiningReward(0);

        assertEq(reward, token.MINING_BUDGET() / 2 / token.ROUNDS_PER_ERA());
        assertEq(token.balanceOf(vault), reward);
        assertEq(token.balanceOf(controller), 0);
        assertEq(token.miningMinted(), reward);
        assertEq(token.totalSupply(), 100_000 ether + reward);
        assertTrue(token.roundMinted(0));
    }

    function testDuplicateRoundReverts() public {
        vm.warp(start + 1 hours);
        vm.prank(controller);
        token.mintMiningReward(0);

        vm.prank(controller);
        vm.expectRevert(BlocksToken.RoundAlreadyMinted.selector);
        token.mintMiningReward(0);
    }

    function testHalvingBoundary() public view {
        uint256 budget = token.MINING_BUDGET();
        assertEq(token.ROUNDS_PER_ERA(), 2190);
        assertEq(token.rewardForRound(2189), (budget / 2) / 2190);
        assertEq(token.rewardForRound(2190), (budget / 4) / 2190);
        assertEq(token.rewardForRound(4380), (budget / 8) / 2190);
    }

    function testEntireEmissionScheduleBelowCap() public view {
        uint256 total = token.INITIAL_LIQUIDITY();
        uint256 rounds = token.ROUNDS_PER_ERA();
        for (uint256 era; era < 256; ++era) {
            total += token.rewardForRound(era * rounds) * rounds;
        }
        assertLt(total, 21_000_000 ether);
        assertLe(total, token.cap());
    }

    function testNoMoreIssuanceAfterRewardsRoundToZero() public {
        uint256 round = token.ROUNDS_PER_ERA() * 255;
        vm.warp(start + (round + 1) * token.ROUND_INTERVAL());
        vm.prank(controller);
        vm.expectRevert(BlocksToken.NoReward.selector);
        token.mintMiningReward(round);
    }

    function testFuzzMintCompletedRound(uint256 round) public {
        round = bound(round, 0, 10 * token.ROUNDS_PER_ERA() - 1);
        vm.warp(start + (round + 1) * token.ROUND_INTERVAL());

        vm.prank(controller);
        uint256 amount = token.mintMiningReward(round);

        assertEq(amount, token.rewardForRound(round));
        assertEq(token.balanceOf(vault), amount);
        assertLe(token.totalSupply(), token.cap());
    }

    function testRejectZeroController() public {
        vm.expectRevert(BlocksToken.InvalidConfiguration.selector);
        new BlocksToken(address(0), vault, bootstrap, start);
    }

    function testRejectBackdatedLaunch() public {
        vm.warp(start + 1);
        vm.expectRevert(BlocksToken.InvalidConfiguration.selector);
        new BlocksToken(controller, vault, bootstrap, start);
    }
}
