// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "openzeppelin-contracts/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {BlocksMining, IBlocksRandomness} from "../src/BlocksMining.sol";
import {
    BlocksAutoLiquidity,
    IV2BlocksFactory,
    IV2BlocksPair
} from "../src/BlocksAutoLiquidity.sol";

// Test-only stub. Never use this in a deployed protocol.
contract LiquidityTestRandomness is IBlocksRandomness {
    function requestRandomness(uint256) external pure override returns (uint256) { return 1; }
    function readRandomness(uint256) external pure override returns (bool, uint256) {
        return (false, 0);
    }
}

/// @notice Fork tests against the actual Robinhood BUN and Uniswap v2 factory.
/// Run only on a local fork; no transactions are broadcast.
contract BlocksAutoLiquidityTest is Test {
    address internal constant BUN_ADDRESS =
        address(bytes20(hex"07ebb29a38fbcb41563817e5e19f2cec619c90d2"));
    address internal constant FACTORY_ADDRESS =
        address(bytes20(hex"8bceaa40b9acdfaedf85adf4ff01f5ad6517937f"));

    uint256 internal constant SEED_BUN = 10_000 ether;
    uint256 internal constant SEED_BLOCKS = 100_000 ether;

    IERC20 internal bun;
    BlocksAutoLiquidity internal adapter;
    BlocksMining internal mining;
    IV2BlocksPair internal pair;

    address internal alice = makeAddr("liquidityAlice");
    address internal dev = makeAddr("liquidityDev");
    address internal guardian = makeAddr("liquidityGuardian");
    address internal attacker = makeAddr("liquidityAttacker");

    uint256 internal start;

    function setUp() public {
        assertEq(block.chainid, 4663, "Run on the Robinhood mainnet fork");
        assertGt(BUN_ADDRESS.code.length, 0, "BUN contract missing");
        assertGt(FACTORY_ADDRESS.code.length, 0, "v2 factory missing");
        assertEq(IERC20Metadata(BUN_ADDRESS).decimals(), 18, "BUN decimals");

        bun = IERC20(BUN_ADDRESS);
        adapter = new BlocksAutoLiquidity(
            bun, IV2BlocksFactory(FACTORY_ADDRESS), address(this)
        );

        LiquidityTestRandomness randomness = new LiquidityTestRandomness();
        start = block.timestamp + 1 hours;
        mining = new BlocksMining(
            bun, dev, guardian, adapter, randomness, address(adapter), start
        );

        // Simulated fork balances; these changes never touch the real chain.
        deal(BUN_ADDRESS, address(this), SEED_BUN);
        deal(BUN_ADDRESS, alice, 100_000 ether);
        deal(BUN_ADDRESS, attacker, 100_000 ether);

        assertTrue(bun.approve(address(adapter), SEED_BUN));
        adapter.initializeAndSeed(address(mining), SEED_BUN);
        pair = adapter.pair();

        vm.prank(alice);
        assertTrue(bun.approve(address(mining), type(uint256).max));
    }

    function _buy(uint256 quantity) internal {
        BlocksAutoLiquidity.ZapQuote memory q = adapter.quote(quantity * 95 ether);
        vm.prank(alice);
        mining.buyMiners(
            quantity, q.blocksOut * 99 / 100, q.expectedLP * 99 / 100, block.timestamp + 1 hours
        );
    }

    function testCanonicalPairAndSeedLocked() public view {
        assertEq(pair.factory(), FACTORY_ADDRESS);
        assertEq(
            IV2BlocksFactory(FACTORY_ADDRESS).getPair(BUN_ADDRESS, address(mining.token())),
            address(pair)
        );

        (uint256 rBun, uint256 rBlocks) = adapter.reserves();
        assertEq(rBun, SEED_BUN);
        assertEq(rBlocks, SEED_BLOCKS);
        assertGt(pair.balanceOf(adapter.LP_LOCK()), 0);
        assertEq(pair.balanceOf(address(adapter)), 0);
        assertEq(pair.balanceOf(address(this)), 0);
        assertEq(mining.token().balanceOf(address(adapter)), 0);
    }

    function testSeedCannotRepeat() public {
        vm.expectRevert(BlocksAutoLiquidity.AlreadyInitialized.selector);
        adapter.initializeAndSeed(address(mining), SEED_BUN);
    }

    function testCannotBuyWithoutMatureOracle() public {
        vm.expectRevert(BlocksAutoLiquidity.OracleUnavailable.selector);
        adapter.quote(95 ether);
    }

    function testRealPairReceivesExactly95BunAndLocksLP() public {
        vm.warp(start);
        uint256 lpBefore = pair.balanceOf(adapter.LP_LOCK());
        uint256 devBefore = bun.balanceOf(dev);
        uint256 aliceBefore = bun.balanceOf(alice);

        _buy(1);

        (uint256 rBun, uint256 rBlocks) = adapter.reserves();
        assertEq(rBun, SEED_BUN + 95 ether);
        assertEq(rBlocks, SEED_BLOCKS);
        assertEq(bun.balanceOf(dev), devBefore + 5 ether);
        assertEq(bun.balanceOf(alice), aliceBefore - 100 ether);
        assertGt(pair.balanceOf(adapter.LP_LOCK()), lpBefore);
        assertEq(pair.balanceOf(address(adapter)), 0);
        assertEq(bun.balanceOf(address(adapter)), 0);
        assertEq(mining.token().balanceOf(address(adapter)), 0);
        assertEq(bun.allowance(address(mining), address(adapter)), 0);
        assertEq(mining.totalMinersSold(), 1);
        assertEq(mining.totalBunAllocatedToLiquidity(), 95 ether);
    }

    function testUnauthorizedCannotUseAdapter() public {
        vm.warp(start);
        vm.prank(attacker);
        vm.expectRevert(BlocksAutoLiquidity.Unauthorized.selector);
        adapter.addLiquidity(95 ether, 1, 1, block.timestamp + 1 hours);
    }

    function testMaxDepositFailsAtomically() public {
        vm.warp(start);
        uint256 beforeAlice = bun.balanceOf(alice);

        // 6 miners direct 570 BUN to LP, exceeding 5% of the 10,000 BUN seed.
        vm.prank(alice);
        vm.expectRevert(BlocksAutoLiquidity.DepositTooLarge.selector);
        mining.buyMiners(6, 1, 1, block.timestamp + 1 hours);

        assertEq(bun.balanceOf(alice), beforeAlice);
        assertEq(mining.totalMinersSold(), 0);
        assertEq(mining.totalBunAllocatedToLiquidity(), 0);
    }

    function testSlippageRevertsPurchase() public {
        vm.warp(start);
        uint256 beforeAlice = bun.balanceOf(alice);

        vm.prank(alice);
        vm.expectRevert(BlocksAutoLiquidity.InvalidQuote.selector);
        mining.buyMiners(1, type(uint256).max, 1, block.timestamp + 1 hours);

        assertEq(bun.balanceOf(alice), beforeAlice);
        assertEq(mining.totalMinersSold(), 0);
    }

    function testMinimumLPRevertsPurchase() public {
        vm.warp(start);
        (uint256 beforeBun, uint256 beforeBlocks) = adapter.reserves();
        uint256 lpBefore = pair.balanceOf(adapter.LP_LOCK());

        vm.prank(alice);
        vm.expectRevert(BlocksAutoLiquidity.InsufficientLiquidity.selector);
        mining.buyMiners(1, 1, type(uint256).max, block.timestamp + 1 hours);

        (uint256 afterBun, uint256 afterBlocks) = adapter.reserves();
        assertEq(afterBun, beforeBun);
        assertEq(afterBlocks, beforeBlocks);
        assertEq(pair.balanceOf(adapter.LP_LOCK()), lpBefore);
        assertEq(mining.totalMinersSold(), 0);
    }

    function testSpotManipulationFailsClosed() public {
        vm.warp(start);

        // Move the actual pair's reserve ratio in this block.
        vm.prank(attacker);
        assertTrue(bun.transfer(address(pair), 2_000 ether));
        pair.sync();

        vm.prank(alice);
        vm.expectRevert(BlocksAutoLiquidity.SpotDeviation.selector);
        mining.buyMiners(1, 1, 1, block.timestamp + 1 hours);

        assertEq(mining.totalMinersSold(), 0);
    }

    function testTinyPairDonationDoesNotBrickPurchases() public {
        vm.warp(start);

        vm.prank(attacker);
        assertTrue(bun.transfer(address(pair), 1));

        _buy(1);
        (uint256 rBun, uint256 rBlocks) = adapter.reserves();
        assertEq(rBun, SEED_BUN + 95 ether + 1);
        assertEq(rBlocks, SEED_BLOCKS);
        assertEq(mining.totalMinersSold(), 1);
    }

    function testStaleOracleFailsClosed() public {
        vm.warp(start + 4 hours);
        vm.prank(alice);
        vm.expectRevert(BlocksAutoLiquidity.OracleUnavailable.selector);
        mining.buyMiners(1, 1, 1, block.timestamp + 1 hours);

        assertEq(mining.totalMinersSold(), 0);
    }

    function testPermissionlessOracleRefresh() public {
        vm.warp(start);
        vm.prank(attacker);
        adapter.poke();

        // The previous anchor is still mature and usable immediately.
        _buy(1);
        assertEq(mining.totalMinersSold(), 1);
    }

    function testStaleOracleCanRecoverWithoutAdministrator() public {
        vm.warp(start + 4 hours);
        vm.prank(attacker);
        adapter.poke();

        vm.expectRevert(BlocksAutoLiquidity.OracleUnavailable.selector);
        adapter.quote(95 ether);

        vm.warp(block.timestamp + 30 minutes);
        _buy(1);
        assertEq(mining.totalMinersSold(), 1);
    }


    function testAutomaticOracleMaintenance() public {
        vm.warp(start);
        _buy(1);

        (uint256 observedAt,) = adapter.latestObservation();
        assertEq(observedAt, start);

        vm.warp(start + 3 hours);
        _buy(1);

        vm.warp(start + 6 hours);
        _buy(1);

        assertEq(mining.totalMinersSold(), 3);
    }

    function testEarlyPurchasePreservesOracle() public {
        vm.warp(start);
        _buy(1);

        vm.warp(start + 15 minutes);
        _buy(1);

        (uint256 observedAt,) = adapter.latestObservation();
        assertEq(observedAt, start);
    }

    function testRevertedPurchaseCannotRefreshOracle() public {
        vm.warp(start);

        (uint256 beforeTime, uint256 beforePrice) =
            adapter.latestObservation();

        vm.prank(alice);
        vm.expectRevert(
            BlocksAutoLiquidity.InsufficientLiquidity.selector
        );
        mining.buyMiners(
            1, 1, type(uint256).max, block.timestamp + 1 hours
        );

        (uint256 afterTime, uint256 afterPrice) =
            adapter.latestObservation();

        assertEq(beforeTime, afterTime);
        assertEq(beforePrice, afterPrice);
    }

    function testPermanentLockHasNoExecutionPath() public {
        uint256 lp = pair.balanceOf(adapter.LP_LOCK());

        (bool ok,) = adapter.LP_LOCK().call(
            abi.encodeWithSignature("transfer(address,uint256)", alice, lp)
        );

        assertFalse(ok);
        assertEq(pair.balanceOf(adapter.LP_LOCK()), lp);
        assertEq(pair.balanceOf(alice), 0);
    }

    function testFuzzActualPoolReconciles(uint256 quantity) public {
        quantity = bound(quantity, 1, 5);
        vm.warp(start);
        uint256 beforeLP = pair.balanceOf(adapter.LP_LOCK());
        _buy(quantity);

        (uint256 rBun, uint256 rBlocks) = adapter.reserves();
        assertEq(rBun, SEED_BUN + quantity * 95 ether);
        assertEq(rBlocks, SEED_BLOCKS);
        assertGt(pair.balanceOf(adapter.LP_LOCK()), beforeLP);
        assertEq(mining.totalMinersSold(), quantity);
        assertEq(bun.balanceOf(address(adapter)), 0);
        assertEq(mining.token().balanceOf(address(adapter)), 0);
    }
}
