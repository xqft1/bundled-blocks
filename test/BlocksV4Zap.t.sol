// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {BlocksV4Liquidity} from "../src/BlocksV4Liquidity.sol";
import {BlocksMiningLazy} from "../src/BlocksMiningLazy.sol";
import {BlocksDrandVerifier} from "../src/BlocksDrandVerifier.sol";

interface IZapNftApproval {
    function approve(address spender, uint256 tokenId) external;
}

/// @notice Real Robinhood fork only. No live transactions.
/// Deploy components separately to test fallback independently of launcher size.
contract BlocksV4ZapTest is Test {
    address private constant BUN_ADDRESS =
        address(bytes20(hex"07ebb29a38fbcb41563817e5e19f2cec619c90d2"));
    address private constant DEV =
        address(bytes20(hex"9a30cf4527d2cc80884405e16337149ab59e3d6e"));
    IERC20 private constant bun = IERC20(BUN_ADDRESS);

    address private alice = makeAddr("v4ZapAlice");
    BlocksV4Liquidity private a;
    BlocksMiningLazy private m;

    function setUp() public {
        assertEq(block.chainid, 4663, "Robinhood fork required");
        a = new BlocksV4Liquidity(address(this), DEV, 2 ether);
        BlocksDrandVerifier v = new BlocksDrandVerifier();
        uint256 start = block.timestamp + 1 hours;
        m = new BlocksMiningLazy(bun, DEV, makeAddr("v4ZapGuardian"), a, v, address(a), start);

        deal(BUN_ADDRESS, address(this), 5 ether);
        deal(BUN_ADDRESS, alice, 105_300 ether);
        assertTrue(bun.approve(address(a), 5 ether));
        a.initializeAndSeed(address(m));

        address posm = address(a.POSITION_MANAGER());
        uint256 id = a.positionId();
        vm.prank(DEV);
        IZapNftApproval(posm).approve(address(a), id);
        assertTrue(a.positionApproved());

        vm.prank(alice);
        assertTrue(bun.approve(address(m), 105_300 ether));
        vm.warp(start);
    }

    function testRealV4SwitchesAutomaticallyToSwapAndAdd() public {
        uint256 id = a.positionId();
        uint256 nextId = a.POSITION_MANAGER().nextTokenId();
        uint256 devBefore = bun.balanceOf(DEV);

        // Matching at the initial 1:1 price consumes 99,940 BLOCKS.
        _purchase(1000);
        _purchase(52);
        assertEq(a.totalBunSwapped(), 0);
        assertLt(a.matchingReserve(), 95 ether);

        // The fallback fails closed on excessive depth-relative input.
        vm.expectRevert(BlocksV4Liquidity.ZapDepthTooLow.selector);
        a.quote(5_000 ether);

        BlocksV4Liquidity.Quote memory q = a.quote(95 ether);
        assertGt(q.bunToSwap, 0);
        assertGt(q.blocksBought, 0);
        uint128 beforeLP = a.POSITION_MANAGER().getPositionLiquidity(id);

        _purchase(1);

        assertGt(a.POSITION_MANAGER().getPositionLiquidity(id), beforeLP);
        assertEq(a.positionId(), id);
        assertEq(a.POSITION_MANAGER().nextTokenId(), nextId);
        assertEq(a.POSITION_MANAGER().ownerOf(id), DEV);
        assertEq(m.totalMinersSold(), 1053);
        assertEq(m.totalBunAllocatedToLiquidity(), 1053 * 95 ether);
        assertEq(a.totalBunDeposited() + a.pendingBunDust(), 5 ether + 1053 * 95 ether);
        assertLe(a.pendingBunDust(), a.MAX_BUN_DUST());
        assertGt(a.totalBunSwapped(), 0);
        assertGt(a.totalBlocksBoughtForLiquidity(), 0);
        assertEq(
            a.matchingReserve() + a.totalBlocksMatched() - a.totalBlocksBoughtForLiquidity(),
            100_000 ether
        );
        assertEq(m.token().totalSupply(), 100_000 ether, "Fallback must never mint");
        assertEq(bun.balanceOf(alice), 0);
        assertGe(bun.balanceOf(DEV), devBefore + 1053 * 5 ether);
        assertEq(bun.allowance(address(m), address(a)), 0);
        assertEq(bun.allowance(address(a), address(a.PERMIT2())), 0);
        assertEq(m.token().allowance(address(a), address(a.PERMIT2())), 0);
    }

    function _purchase(uint256 quantity) private {
        BlocksV4Liquidity.Quote memory q = a.quote(quantity * 95 ether);
        vm.prank(alice);
        m.buyMiners(
            quantity, q.blocksMatched * 99 / 100, uint256(q.expectedLP) * 99 / 100,
            block.timestamp + 5 minutes
        );
    }
}
