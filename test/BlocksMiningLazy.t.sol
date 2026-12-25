// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {BlocksToken} from "../src/BlocksToken.sol";
import {BlocksVestingLazy} from "../src/BlocksVestingLazy.sol";
import {BlocksMiningLazy, IBlocksBeacon} from "../src/BlocksMiningLazy.sol";
import {IBlocksLiquidity} from "../src/BlocksMining.sol";

// All mocks below are for LOCAL TESTS ONLY.
contract LazyTestBun is ERC20 {
    constructor() ERC20("Test BUN", "BUN") {}
    function mint(address to, uint256 amount) external { _mint(to, amount); }
}

contract LazyTestLiquidity is IBlocksLiquidity {
    IERC20 public immutable bun;
    constructor(IERC20 bun_) { bun = bun_; }

    function addLiquidity(uint256 amount, uint256, uint256 minLiquidity, uint256)
        external override returns (uint256)
    {
        require(bun.transferFrom(msg.sender, address(this), amount), "test transfer failed");
        return minLiquidity;
    }
}

/// @dev Mock format is deliberately NOT real drand cryptographic signature verification.
contract LazyTestBeacon is IBlocksBeacon {
    error BadProof();

    function proofFor(uint64 beaconRound) external pure returns (bytes memory) {
        return abi.encode(beaconRound, keccak256(abi.encode("TEST_ONLY", beaconRound)));
    }

    function verify(uint64 beaconRound, bytes calldata signature)
        external pure override returns (bytes32)
    {
        if (signature.length != 64) revert BadProof();
        (uint64 suppliedRound, bytes32 suppliedWord) = abi.decode(signature, (uint64, bytes32));
        if (
            suppliedRound != beaconRound ||
            suppliedWord != keccak256(abi.encode("TEST_ONLY", beaconRound))
        ) revert BadProof();

        return sha256(signature);
    }
}

contract BlocksMiningLazyTest is Test {
    LazyTestBun internal bun;
    LazyTestLiquidity internal liquidity;
    LazyTestBeacon internal beacon;
    BlocksMiningLazy internal mining;
    BlocksToken internal token;
    BlocksVestingLazy internal vesting;

    address internal alice = makeAddr("lazyAlice");
    address internal bob = makeAddr("lazyBob");
    address internal carol = makeAddr("lazyCarol");
    address internal dev = makeAddr("lazyDev");
    address internal guardian = makeAddr("lazyGuardian");
    address internal bootstrap = makeAddr("lazyBootstrap");
    uint256 internal start;

    function setUp() public {
        vm.warp(1_800_000_000);
        start = block.timestamp + 1 hours;
        bun = new LazyTestBun();
        liquidity = new LazyTestLiquidity(bun);
        beacon = new LazyTestBeacon();
        mining = new BlocksMiningLazy(bun, dev, guardian, liquidity, beacon, bootstrap, start);
        token = mining.token();
        vesting = mining.vesting();

        bun.mint(alice, 100_000 ether);
        bun.mint(bob, 100_000 ether);
        bun.mint(carol, 100_000 ether);
        vm.prank(alice);
        bun.approve(address(mining), type(uint256).max);
        vm.prank(bob);
        bun.approve(address(mining), type(uint256).max);
        vm.prank(carol);
        bun.approve(address(mining), type(uint256).max);
    }

    function _buy(address buyer, uint256 count) internal {
        vm.prank(buyer);
        mining.buyMiners(count, 1, 1, block.timestamp + 1 hours);
    }

    function _proof(uint256 roundId) internal view returns (bytes memory) {
        return beacon.proofFor(mining.beaconRoundFor(roundId));
    }

    function _startedOneMiner() internal {
        vm.warp(start);
        _buy(alice, 1);
    }

    function _roundIds(uint256 roundId) internal pure returns (uint256[] memory ids) {
        ids = new uint256[](1);
        ids[0] = roundId;
    }

    function testAtomicConfiguration() public view {
        assertEq(token.MINING_CONTROLLER(), address(mining));
        assertEq(token.VESTING_VAULT(), address(vesting));
        assertEq(vesting.MINING_CONTROLLER(), address(mining));
        assertEq(address(vesting.token()), address(token));
        assertEq(token.balanceOf(bootstrap), 100_000 ether);
        assertEq(mining.REVEAL_DELAY(), 97 hours);
        assertEq(token.ROUND_INTERVAL(), 1 hours);
    }

    function testPurchaseSplitUnchanged() public {
        vm.warp(start);
        _buy(alice, 2);

        assertEq(bun.balanceOf(alice), 99_800 ether);
        assertEq(bun.balanceOf(dev), 10 ether);
        assertEq(bun.balanceOf(address(liquidity)), 190 ether);
        assertEq(bun.balanceOf(address(mining)), 0);
        assertEq(mining.totalMinersSold(), 2);
        assertEq(mining.totalBunAllocatedToLiquidity(), 190 ether);
        assertEq(mining.activeWalletMiners(alice), 2);
    }

    function testDeterministicBeaconSchedule() public view {
        uint256 target = mining.roundEnd(0) + 97 hours;
        uint256 t = mining.revealTimeFor(0);
        assertGe(t, target);
        assertLt(t, target + 3 seconds);
        assertEq(mining.revealTimeFor(1), t + 1 hours);
        assertEq(uint256(mining.beaconRoundFor(1)) - uint256(mining.beaconRoundFor(0)), 1200);
    }

    function testNoClaimBeforeReveal() public {
        _startedOneMiner();
        bytes memory proof = _proof(0);
        vm.warp(mining.revealTimeFor(0) - 1);

        vm.prank(alice);
        vm.expectRevert(BlocksMiningLazy.RoundNotRevealed.selector);
        mining.claimMinedBlock(0, proof);

        assertEq(token.totalSupply(), 100_000 ether);
    }

    function testViewComputesWinnerWithoutMintingOrSettlement() public {
        vm.warp(start);
        _buy(alice, 2);
        _buy(bob, 2);

        bytes memory proof = _proof(0);
        vm.warp(mining.revealTimeFor(0));

        BlocksMiningLazy.RoundResult memory r = mining.previewBlock(0, proof);
        assertEq(r.eligibleMiners, 4);
        assertEq(r.winnerEligibleMiners, 2);
        assertGe(r.winningMinerId, 1);
        assertLe(r.winningMinerId, 4);
        assertTrue(r.winner == alice || r.winner == bob);
        assertTrue(r.blockHash != bytes32(0));

        assertEq(token.totalSupply(), 100_000 ether);
        assertEq(mining.totalClaimedRounds(), 0);
        assertEq(vesting.totalAwarded(), 0);
    }

    function testFirstClaimUsesOriginalScheduledVestingStart() public {
        _startedOneMiner();
        bytes memory proof = _proof(0);
        uint256 scheduledEnd = mining.roundEnd(0);
        vm.warp(mining.revealTimeFor(0));

        uint256 reward = token.rewardForRound(0);
        uint256 expected = reward * (block.timestamp - scheduledEnd) / 30 days;

        vm.prank(alice);
        uint256 payout = mining.claimMinedBlock(0, proof);

        assertEq(payout, expected);
        assertEq(token.balanceOf(alice), expected);
        assertEq(token.balanceOf(address(vesting)), reward - expected);
        assertEq(token.totalSupply(), 100_000 ether + reward);
        assertEq(mining.totalClaimedRounds(), 1);
        assertEq(vesting.totalAwarded(), reward);

        (address beneficiary, uint256 vestingStart, uint256 amount, uint256 claimed) =
            vesting.rewards(0);

        assertEq(beneficiary, alice);
        assertEq(vestingStart, scheduledEnd);
        assertEq(amount, reward);
        assertEq(claimed, payout);

        vm.warp(scheduledEnd + 30 days);
        uint256[] memory ids = _roundIds(0);
        vm.prank(alice);
        vesting.claim(ids);

        assertEq(token.balanceOf(alice), reward);
        assertEq(vesting.outstandingRewards(), 0);
    }

    function testWinnerCanClaimFullyMaturedRoundWithOneTransaction() public {
        _startedOneMiner();
        bytes memory proof = _proof(0);
        vm.warp(mining.roundEnd(0) + 31 days);

        uint256 reward = token.rewardForRound(0);
        vm.prank(alice);
        uint256 payout = mining.claimMinedBlock(0, proof);

        assertEq(payout, reward);
        assertEq(token.balanceOf(alice), reward);
        assertEq(vesting.outstandingRewards(), 0);
    }

    function testDuplicateClaimCannotMintAgain() public {
        _startedOneMiner();
        bytes memory proof = _proof(0);
        vm.warp(mining.revealTimeFor(0));

        vm.prank(alice);
        mining.claimMinedBlock(0, proof);
        uint256 supply = token.totalSupply();

        vm.prank(alice);
        vm.expectRevert(BlocksMiningLazy.RoundAlreadyClaimed.selector);
        mining.claimMinedBlock(0, proof);

        assertEq(token.totalSupply(), supply);
    }

    function testWrongWalletCannotClaimEvenWithPublicProof() public {
        _startedOneMiner();
        bytes memory proof = _proof(0);
        vm.warp(mining.revealTimeFor(0));

        vm.prank(bob);
        vm.expectRevert(BlocksMiningLazy.Unauthorized.selector);
        mining.claimMinedBlock(0, proof);

        assertFalse(token.roundMinted(0));
    }

    function testWrongBeaconCannotClaimAnotherRound() public {
        _startedOneMiner();
        bytes memory proof0 = _proof(0);
        vm.warp(mining.revealTimeFor(1));

        vm.prank(alice);
        vm.expectRevert(LazyTestBeacon.BadProof.selector);
        mining.claimMinedBlock(1, proof0);

        assertFalse(token.roundMinted(1));
    }

    function testCannotClaimEmptyRound() public {
        bytes memory proof = _proof(0);
        vm.warp(mining.revealTimeFor(0));

        vm.prank(alice);
        vm.expectRevert(BlocksMiningLazy.NoEligibleMiners.selector);
        mining.claimMinedBlock(0, proof);
    }

    function testLatePurchaseExcludedFromHistoricalCutoff() public {
        vm.warp(start);
        _buy(alice, 2);

        vm.warp(start + 1 hours);
        _buy(bob, 2);

        vm.warp(mining.revealTimeFor(0));
        BlocksMiningLazy.RoundResult memory r = mining.previewBlock(0, _proof(0));
        assertEq(r.eligibleMiners, 2);
        assertEq(r.winner, alice);
        assertEq(mining.eligibleWalletMinersForRound(bob, 0), 0);
    }

    function testCanClaimOutOfOrderWithoutChangingEitherBlockHash() public {
        _startedOneMiner();
        bytes memory p0 = _proof(0);
        bytes memory p1 = _proof(1);
        vm.warp(mining.revealTimeFor(1));

        BlocksMiningLazy.RoundResult memory r0 = mining.previewBlock(0, p0);
        BlocksMiningLazy.RoundResult memory r1 = mining.previewBlock(1, p1);

        vm.startPrank(alice);
        mining.claimMinedBlock(1, p1);
        mining.claimMinedBlock(0, p0);
        vm.stopPrank();

        assertEq(mining.getClaimedBlock(0).blockHash, r0.blockHash);
        assertEq(mining.getClaimedBlock(1).blockHash, r1.blockHash);
        assertEq(mining.totalClaimedRounds(), 2);
        assertEq(vesting.totalAwarded(), token.miningMinted());
    }

    function testHashDoesNotDependOnTimeOrClaimOrder() public {
        _startedOneMiner();
        bytes memory proof = _proof(0);
        vm.warp(mining.revealTimeFor(0));
        bytes32 first = mining.previewBlock(0, proof).blockHash;

        vm.warp(block.timestamp + 30 days);
        assertEq(mining.previewBlock(0, proof).blockHash, first);
    }

    function testBatchFirstClaims() public {
        _startedOneMiner();
        uint256[] memory ids = new uint256[](2);
        bytes[] memory proofs = new bytes[](2);
        ids[0] = 0;
        ids[1] = 1;
        proofs[0] = _proof(0);
        proofs[1] = _proof(1);

        vm.warp(mining.roundEnd(1) + 31 days);
        uint256 expected = token.rewardForRound(0) + token.rewardForRound(1);

        vm.prank(alice);
        uint256 payout = mining.claimMinedBlocks(ids, proofs);
        assertEq(payout, expected);
        assertEq(token.balanceOf(alice), expected);
        assertEq(mining.totalClaimedRounds(), 2);
    }

    function testBatchRollsBackIfAnyProofInvalid() public {
        _startedOneMiner();
        uint256[] memory ids = new uint256[](2);
        bytes[] memory proofs = new bytes[](2);
        ids[0] = 0;
        ids[1] = 1;
        proofs[0] = _proof(0);
        proofs[1] = _proof(0); // invalid for round 1

        vm.warp(mining.revealTimeFor(1));

        vm.prank(alice);
        vm.expectRevert(LazyTestBeacon.BadProof.selector);
        mining.claimMinedBlocks(ids, proofs);

        assertEq(token.totalSupply(), 100_000 ether);
        assertEq(mining.totalClaimedRounds(), 0);
        assertFalse(token.roundMinted(0));
        assertEq(vesting.totalAwarded(), 0);
    }

    function testGuardianCannotPreventWinnerClaiming() public {
        _startedOneMiner();
        bytes memory proof = _proof(0);

        vm.prank(guardian);
        mining.setPurchasesPaused(true);

        vm.warp(mining.revealTimeFor(0));
        vm.prank(alice);
        mining.claimMinedBlock(0, proof);

        assertTrue(token.roundMinted(0));
    }

    function testVestingCannotRecordWithoutMint() public {
        vm.prank(address(mining));
        vm.expectRevert(BlocksVestingLazy.RewardNotMinted.selector);
        vesting.recordAndPay(0, alice);
    }

    function testFuzzFirstPayoutNeverExceedsReward(uint256 extraDelay) public {
        _startedOneMiner();
        bytes memory proof = _proof(0);

        extraDelay = bound(extraDelay, 0, 60 days);
        vm.warp(mining.revealTimeFor(0) + extraDelay);

        uint256 elapsed = block.timestamp - mining.roundEnd(0);
        uint256 reward = token.rewardForRound(0);
        uint256 expected = elapsed >= 30 days ? reward : reward * elapsed / 30 days;

        vm.prank(alice);
        uint256 paid = mining.claimMinedBlock(0, proof);

        assertEq(paid, expected);
        assertLe(paid, reward);
        assertEq(vesting.outstandingRewards(), reward - paid);
        assertEq(token.balanceOf(address(vesting)), reward - paid);
    }
}
