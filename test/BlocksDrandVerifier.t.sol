// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {BlocksDrandVerifier} from "../src/BlocksDrandVerifier.sol";
import {BlocksMiningLazy} from "../src/BlocksMiningLazy.sol";
import {
    BlocksAutoLiquidity,
    IV2BlocksFactory,
    IV2BlocksPair
} from "../src/BlocksAutoLiquidity.sol";

contract BlocksDrandVerifierTest is Test {
    BlocksDrandVerifier internal verifier;

    function setUp() public {
        verifier = new BlocksDrandVerifier();
    }

    /// @dev Genuine evmnet round 1000 fetched from api.drand.sh.
    function _proof() internal pure returns (bytes memory) {
        return hex"06fd5996329504d3a56b482d9222bf7205857d0a9559ddd216ca31a286f6a8cc0a120f021aac2f13553fb164f62bc3a5ca32c76dea88a777b39bcf3cac5fdbd6";
    }

    function testGenuineDrandSignatureVerifies() public view {
        bytes32 expected =
            0x0e6745667465a6f9dce5d5f994656955080be14c469ff17fc4fc588c925a8504;
        assertEq(verifier.verify(1000, _proof()), expected);
        assertEq(verifier.verify(1000, _proof()), sha256(_proof()));
    }

    function testWrongRoundCannotReuseGenuineSignature() public {
        vm.expectRevert();
        verifier.verify(1001, _proof());
    }

    function testRejectRoundZero() public {
        vm.expectRevert(BlocksDrandVerifier.InvalidRound.selector);
        verifier.verify(0, _proof());
    }

    function testRejectAlteredSignature() public {
        bytes memory signature = _proof();
        signature[63] = bytes1(uint8(signature[63]) ^ 1);
        vm.expectRevert();
        verifier.verify(1000, signature);
    }

    function testRejectZeroPoint() public {
        vm.expectRevert(BlocksDrandVerifier.InvalidSignature.selector);
        verifier.verify(1000, new bytes(64));
    }

    function testRejectNoncanonicalCoordinates() public {
        vm.expectRevert(BlocksDrandVerifier.InvalidSignature.selector);
        verifier.verify(1000, abi.encode(type(uint256).max, uint256(1)));
    }

    function testRejectShortSignature() public {
        vm.expectRevert(BlocksDrandVerifier.InvalidProofLength.selector);
        verifier.verify(1000, new bytes(63));
    }

    function testRejectTrailingBytes() public {
        vm.expectRevert(BlocksDrandVerifier.InvalidProofLength.selector);
        verifier.verify(1000, bytes.concat(_proof(), hex"00"));
    }

    function testFuzzGenuineSignatureCannotVerifyOtherRounds(uint64 wrongRound) public {
        vm.assume(wrongRound != 0 && wrongRound != 1000);
        vm.expectRevert();
        verifier.verify(wrongRound, _proof());
    }
}

/// @notice Simulated complete flow using real Robinhood BUN, official Uniswap
/// v2, a genuine historical drand proof and the claim-on-demand controller.
/// No transactions are broadcast. The historical timestamps are simulated.
contract BlocksDrandForkTest is Test {
    address internal constant BUN_ADDRESS =
        address(bytes20(hex"07ebb29a38fbcb41563817e5e19f2cec619c90d2"));
    address internal constant FACTORY_ADDRESS =
        address(bytes20(hex"8bceaa40b9acdfaedf85adf4ff01f5ad6517937f"));
    uint64 internal constant BEACON_ROUND = 200000;

    IERC20 internal bun;
    BlocksAutoLiquidity internal adapter;
    BlocksMiningLazy internal mining;
    address internal alice;
    address internal dev;

    function testRealProofAndRealLiquidityEndToEnd() public {
        assertEq(block.chainid, 4663, "Use Robinhood mainnet fork");
        bytes memory proof = vm.envBytes("DRAND_PROOF_200000");
        require(proof.length == 64, "Expected genuine evmnet round-200000 signature");

        BlocksDrandVerifier verifier = new BlocksDrandVerifier();
        assertEq(verifier.verify(BEACON_ROUND, proof), sha256(proof));

        uint256 revealTime = verifier.BEACON_GENESIS()
            + (uint256(BEACON_ROUND) - 1) * verifier.BEACON_PERIOD();
        uint256 scheduledEnd = revealTime - 97 hours;
        uint256 start = scheduledEnd - 1 hours;
        vm.warp(start - 1 hours);

        _deployAndSeed(verifier, start);
        _testPurchase(start);

        assertEq(mining.beaconRoundFor(0), BEACON_ROUND);
        assertEq(mining.revealTimeFor(0), revealTime);

        vm.warp(revealTime);
        _verifyAndClaim(mining, alice, proof, scheduledEnd);
    }

    function _deployAndSeed(BlocksDrandVerifier verifier, uint256 start) private {
        bun = IERC20(BUN_ADDRESS);
        alice = makeAddr("realProofAlice");
        dev = makeAddr("realProofDev");
        address guardian = makeAddr("realProofGuardian");

        adapter = new BlocksAutoLiquidity(
            bun, IV2BlocksFactory(FACTORY_ADDRESS), address(this)
        );
        mining = new BlocksMiningLazy(
            bun, dev, guardian, adapter, verifier, address(adapter), start
        );

        deal(BUN_ADDRESS, address(this), 10_000 ether);
        deal(BUN_ADDRESS, alice, 1_000 ether);
        assertTrue(bun.approve(address(adapter), 10_000 ether));
        adapter.initializeAndSeed(address(mining), 10_000 ether);
    }

    function _testPurchase(uint256 start) private {
        IV2BlocksPair pair = adapter.pair();
        uint256 previousLP = pair.balanceOf(adapter.LP_LOCK());
        uint256 devBefore = bun.balanceOf(dev);

        vm.warp(start);
        vm.prank(alice);
        assertTrue(bun.approve(address(mining), 100 ether));
        _purchase(mining, adapter, alice);

        (uint256 bunReserve, uint256 blocksReserve) = adapter.reserves();
        assertEq(bunReserve, 10_095 ether);
        assertEq(blocksReserve, 100_000 ether);
        assertGt(pair.balanceOf(adapter.LP_LOCK()), previousLP);
        assertEq(mining.totalMinersSold(), 1);
        assertEq(bun.balanceOf(dev), devBefore + 5 ether);
    }

    function _purchase(BlocksMiningLazy mining, BlocksAutoLiquidity adapter, address buyer)
        private
    {
        BlocksAutoLiquidity.ZapQuote memory q = adapter.quote(95 ether);
        vm.prank(buyer);
        mining.buyMiners(1, q.blocksOut, q.expectedLP, block.timestamp + 1 hours);
    }

    function _verifyAndClaim(
        BlocksMiningLazy mining, address alice, bytes memory proof, uint256 scheduledEnd
    ) private {
        assertEq(mining.token().totalSupply(), 100_000 ether);
        assertFalse(mining.token().roundMinted(0));

        BlocksMiningLazy.RoundResult memory result = mining.previewBlock(0, proof);
        assertEq(result.winner, alice);
        assertEq(result.eligibleMiners, 1);
        assertEq(result.scheduledEnd, scheduledEnd);
        assertEq(mining.totalClaimedRounds(), 0);
        assertFalse(mining.token().roundMinted(0));

        uint256 reward = mining.token().rewardForRound(0);
        uint256 expected = reward * (block.timestamp - scheduledEnd) / 30 days;
        vm.prank(alice);
        uint256 payout = mining.claimMinedBlock(0, proof);

        assertEq(payout, expected);
        assertEq(mining.token().balanceOf(alice), payout);
        assertEq(mining.token().totalSupply(), 100_000 ether + reward);
        assertEq(mining.vesting().outstandingRewards(), reward - payout);
        assertEq(mining.getClaimedBlock(0).blockHash, result.blockHash);
        assertEq(mining.totalClaimedRounds(), 1);
    }
}
