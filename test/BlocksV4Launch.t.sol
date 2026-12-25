// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {BlocksDrandVerifier} from "../src/BlocksDrandVerifier.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {BlocksV4Launch} from "../src/BlocksV4Launch.sol";
import {BlocksV4Liquidity} from "../src/BlocksV4Liquidity.sol";
import {BlocksMiningLazy} from "../src/BlocksMiningLazy.sol";

interface IV4NftApproval {
    function approve(address spender, uint256 tokenId) external;
}

/// @notice One launch rehearsal on the real Robinhood mainnet state.
/// Foundry fork balances and transactions are local; nothing is broadcast.
contract BlocksV4LaunchTest is Test {
    address private constant BUN_ADDRESS =
        address(bytes20(hex"07ebb29a38fbcb41563817e5e19f2cec619c90d2"));
    address private constant DEV =
        address(bytes20(hex"9a30cf4527d2cc80884405e16337149ab59e3d6e"));
    IERC20 private constant bun = IERC20(BUN_ADDRESS);

    address private alice = makeAddr("v4LaunchAlice");
    address private guardian = makeAddr("v4LaunchGuardian");

    function testRealV4LaunchAndTwoPurchases() public {
        assertEq(block.chainid, 4663, "Robinhood fork required");
        assertLe(type(BlocksV4Launch).creationCode.length + 64, 49_152);

        deal(BUN_ADDRESS, address(this), 5 ether);
        deal(BUN_ADDRESS, alice, 200 ether);

        BlocksDrandVerifier v = new BlocksDrandVerifier();
        bytes memory initCode = abi.encodePacked(
            vm.getCode("src/BlocksV4Launch.sol:BlocksV4Launch"),
            abi.encode(guardian, 2 ether, address(v))
        );

        assertLe(initCode.length, 49_152);

        bytes32 salt = keccak256("BLOCKS_V4_REHEARSAL");

        address predicted = address(uint160(uint256(keccak256(
            abi.encodePacked(
                bytes1(0xff), address(this), salt, keccak256(initCode)
            )
        ))));

        assertTrue(bun.approve(predicted, 5 ether));

        address deployed;
        assembly {
            deployed := create2(0, add(initCode, 32), mload(initCode), salt)
            if iszero(deployed) {
                let ptr := mload(0x40)
                returndatacopy(ptr, 0, returndatasize())
                revert(ptr, returndatasize())
            }
        }

        BlocksV4Launch l = BlocksV4Launch(deployed);
        assertEq(deployed, predicted);

        assertLe(address(l).code.length, 24_576);
        assertEq(bun.balanceOf(address(this)), 0);
        assertEq(bun.allowance(address(this), predicted), 0);

        BlocksV4Liquidity a = l.liquidity();
        BlocksMiningLazy m = l.mining();
        uint256 id = l.positionId();

        assertEq(a.POSITION_MANAGER().ownerOf(id), DEV);
        assertEq(a.LP_OWNER(), DEV);
        assertEq(m.DEV_WALLET(), DEV);
        assertEq(m.PAUSE_GUARDIAN(), guardian);
        assertEq(m.token().totalSupply(), 100_000 ether);
        assertEq(a.totalBunDeposited() + a.pendingBunDust(), 5 ether);
        assertEq(a.matchingReserve() + a.totalBlocksMatched(), 100_000 ether);
        assertApproxEqAbs(a.matchingReserve(), 99_995 ether, a.MAX_BUN_DUST());

        // Only one NFT, approved for increases by its actual owner.
        uint256 nextId = a.POSITION_MANAGER().nextTokenId();
        uint128 initialLiquidity = a.POSITION_MANAGER().getPositionLiquidity(id);
        assertGt(initialLiquidity, 0);
        assertFalse(a.positionApproved());
        vm.startPrank(DEV);
        IV4NftApproval(address(a.POSITION_MANAGER())).approve(address(a), id);
        vm.stopPrank();
        assertTrue(a.positionApproved());

        vm.prank(alice);
        assertTrue(bun.approve(address(m), 200 ether));
        vm.warp(l.miningStart());

        uint256 devBefore = bun.balanceOf(DEV);
        _purchase(m, a);
        uint128 afterOne = a.POSITION_MANAGER().getPositionLiquidity(id);
        assertGt(afterOne, initialLiquidity);

        _purchase(m, a);
        uint128 afterTwo = a.POSITION_MANAGER().getPositionLiquidity(id);
        assertGt(afterTwo, afterOne);

        assertEq(a.positionId(), id);
        assertEq(a.POSITION_MANAGER().nextTokenId(), nextId);
        assertEq(a.POSITION_MANAGER().ownerOf(id), DEV);
        assertEq(m.totalMinersSold(), 2);
        assertEq(m.totalBunAllocatedToLiquidity(), 190 ether);
        assertEq(a.totalBunDeposited() + a.pendingBunDust(), 195 ether);
        assertLe(a.pendingBunDust(), a.MAX_BUN_DUST());
        assertEq(a.matchingReserve() + a.totalBlocksMatched(), 100_000 ether);
        assertEq(bun.balanceOf(alice), 0);
        assertEq(bun.balanceOf(DEV), devBefore + 10 ether);
        assertEq(bun.allowance(address(m), address(a)), 0);
        assertEq(bun.allowance(address(a), address(a.PERMIT2())), 0);
        assertEq(m.token().allowance(address(a), address(a.PERMIT2())), 0);

        (uint160 sqrtPrice,,,) = a.STATE_VIEW().getSlot0(a.poolId());
        assertEq(uint256(sqrtPrice), uint256(1) << 96, "Matching should not move spot");
    }

    function _purchase(BlocksMiningLazy m, BlocksV4Liquidity a) private {
        BlocksV4Liquidity.Quote memory q = a.quote(95 ether);
        vm.prank(alice);
        m.buyMiners(
            1, q.blocksMatched * 99 / 100, uint256(q.expectedLP) * 99 / 100,
            block.timestamp + 5 minutes
        );
    }
}
