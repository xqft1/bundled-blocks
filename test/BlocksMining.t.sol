// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {BlocksToken} from "../src/BlocksToken.sol";
import {BlocksVesting} from "../src/BlocksVesting.sol";
import {BlocksMining, IBlocksLiquidity, IBlocksRandomness} from "../src/BlocksMining.sol";

contract MockBun is ERC20 {
    constructor() ERC20("Mock BUN", "BUN") {}
    function mint(address to, uint256 amount) external { _mint(to, amount); }
}

// LOCAL TEST ONLY. This records payment but does NOT swap or lock LP tokens.
contract MockBlocksLiquidity is IBlocksLiquidity {
    IERC20 public immutable bun;
    bool public takeLess;
    bool public reportZero;
    uint256 public consumed;

    constructor(IERC20 bun_) { bun = bun_; }
    function setTakeLess(bool value) external { takeLess = value; }
    function setReportZero(bool value) external { reportZero = value; }

    function addLiquidity(uint256 amount, uint256, uint256 minLiquidity, uint256)
        external override returns (uint256)
    {
        uint256 pull = takeLess ? amount - 1 : amount;
        require(bun.transferFrom(msg.sender, address(this), pull), "test transfer");
        consumed += pull;
        return reportZero ? 0 : minLiquidity;
    }
}

// LOCAL TEST ONLY. Never deploy a mock or owner-selected randomness on mainnet.
contract MockBlocksRandomness is IBlocksRandomness {
    uint256 public lastId;
    mapping(uint256 => bool) public ready;
    mapping(uint256 => uint256) public words;

    function requestRandomness(uint256) external override returns (uint256 id) {
        id = ++lastId;
    }

    function fulfill(uint256 id, uint256 word) external {
        require(id != 0 && id <= lastId && !ready[id], "test request");
        ready[id] = true;
        words[id] = word;
    }

    function readRandomness(uint256 id) external view override returns (bool, uint256) {
        return (ready[id], words[id]);
    }
}

contract BlocksMiningTest is Test {
    MockBun internal bun;
    MockBlocksLiquidity internal liquidity;
    MockBlocksRandomness internal rng;
    BlocksMining internal mining;
    BlocksToken internal token;
    BlocksVesting internal vault;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");
    address internal dev = makeAddr("dev");
    address internal guardian = makeAddr("guardian");
    address internal bootstrap = makeAddr("bootstrap");
    uint256 internal start;

    function setUp() public {
        bun = new MockBun();
        liquidity = new MockBlocksLiquidity(bun);
        rng = new MockBlocksRandomness();
        start = block.timestamp + 1 hours;
        mining = new BlocksMining(bun, dev, guardian, liquidity, rng, bootstrap, start);
        token = mining.token();
        vault = mining.vesting();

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

    function _requestFirst(uint256 word) internal {
        vm.warp(start + 1 hours);
        mining.requestNextRound();
        rng.fulfill(rng.lastId(), word);
    }

    function testAtomicDeploymentConfiguration() public view {
        assertEq(token.MINING_CONTROLLER(), address(mining));
        assertEq(token.VESTING_VAULT(), address(vault));
        assertEq(vault.MINING_CONTROLLER(), address(mining));
        assertEq(address(vault.token()), address(token));
        assertEq(token.balanceOf(bootstrap), 100_000 ether);
        assertEq(token.ROUND_INTERVAL(), 1 hours);
        assertEq(token.ROUNDS_PER_ERA(), 8760);
    }

    function testPurchaseExactSplit() public {
        vm.warp(start);
        _buy(alice, 3);

        assertEq(bun.balanceOf(alice), 99_700 ether);
        assertEq(bun.balanceOf(dev), 15 ether);
        assertEq(bun.balanceOf(address(liquidity)), 285 ether);
        assertEq(bun.balanceOf(address(mining)), 0);
        assertEq(bun.allowance(address(mining), address(liquidity)), 0);
        assertEq(mining.totalBunAllocatedToLiquidity(), 285 ether);
        assertEq(mining.totalMinersSold(), 3);
        assertEq(mining.activeWalletMiners(alice), 3);

        (address owner, uint256 purchasedAt) = mining.minerInfo(2);
        assertEq(owner, alice);
        assertEq(purchasedAt, start);
    }

    function testCannotBuyBeforeStart() public {
        vm.prank(alice);
        vm.expectRevert(BlocksMining.MiningNotStarted.selector);
        mining.buyMiners(1, 1, 1, block.timestamp + 1 hours);
    }

    function testRejectZeroPurchase() public {
        vm.warp(start);
        vm.prank(alice);
        vm.expectRevert(BlocksMining.InvalidQuantity.selector);
        mining.buyMiners(0, 1, 1, block.timestamp + 1 hours);
    }

    function testRejectZeroSlippageProtection() public {
        vm.warp(start);
        vm.prank(alice);
        vm.expectRevert(BlocksMining.InvalidQuote.selector);
        mining.buyMiners(1, 0, 1, block.timestamp + 1 hours);
    }

    function testInsufficientPaymentCannotCreateMiner() public {
        vm.warp(start);
        vm.prank(makeAddr("unfunded"));
        vm.expectRevert();
        mining.buyMiners(1, 1, 1, block.timestamp + 1 hours);
        assertEq(mining.totalMinersSold(), 0);
    }

    function testPartialLiquidityPullRevertsEverything() public {
        vm.warp(start);
        liquidity.setTakeLess(true);

        vm.prank(alice);
        vm.expectRevert(BlocksMining.UnexpectedBunBalance.selector);
        mining.buyMiners(1, 1, 1, block.timestamp + 1 hours);

        assertEq(mining.totalMinersSold(), 0);
        assertEq(bun.balanceOf(alice), 100_000 ether);
        assertEq(bun.balanceOf(dev), 0);
        assertEq(bun.balanceOf(address(liquidity)), 0);
    }

    function testInsufficientLiquidityRevertsEverything() public {
        vm.warp(start);
        liquidity.setReportZero(true);
        vm.prank(alice);
        vm.expectRevert(BlocksMining.InsufficientLiquidity.selector);
        mining.buyMiners(1, 1, 1, block.timestamp + 1 hours);
        assertEq(mining.totalMinersSold(), 0);
        assertEq(bun.balanceOf(dev), 0);
    }

    function testMinerEligibleFor168Rounds() public {
        vm.warp(start);
        _buy(alice, 1);

        (, uint256 first) = mining.eligibleMinersForRound(0);
        (, uint256 last) = mining.eligibleMinersForRound(167);
        (, uint256 next) = mining.eligibleMinersForRound(168);

        assertEq(first, 1);
        assertEq(last, 1);
        assertEq(next, 0);

        vm.warp(start + 7 days - 1);
        assertEq(mining.activeMiners(), 1);
        vm.warp(start + 7 days);
        assertEq(mining.activeMiners(), 0);
        assertEq(mining.activeWalletMiners(alice), 0);
    }

    function testCutoffExcludesLaterPurchasesEvenIfRequestIsDelayed() public {
        vm.warp(start);
        _buy(alice, 1);

        vm.warp(start + 1 hours);
        _buy(bob, 2);

        vm.warp(start + 3 hours);
        _buy(carol, 5);
        mining.requestNextRound();

        (, uint256 first, uint256 count, bool active) = mining.pending();
        assertEq(first, 1);
        assertEq(count, 1);
        assertTrue(active);
        assertEq(mining.eligibleWalletMinersForRound(bob, 0), 0);
        assertEq(mining.eligibleWalletMinersForRound(carol, 0), 0);
    }

    function testCannotRequestFutureRound() public {
        vm.warp(start);
        vm.expectRevert(BlocksMining.RoundNotComplete.selector);
        mining.requestNextRound();
    }

    function testSkipEmptyRoundWithoutIssuance() public {
        vm.warp(start + 1 hours);
        mining.requestNextRound();

        assertEq(mining.nextRoundId(), 1);
        assertEq(mining.totalMinedBlocks(), 0);
        assertEq(rng.lastId(), 0);
        assertEq(token.totalSupply(), 100_000 ether);
    }

    function testWinnerRewardAndVestingAreAtomic() public {
        vm.warp(start);
        _buy(alice, 1);
        _buy(bob, 2);

        _requestFirst(4); // unbiased index 1 of 3 => miner ID 2 => Bob
        mining.finalizeNextRound();

        BlocksMining.BlockRecord memory r = mining.getBlock(0);
        uint256 reward = token.rewardForRound(0);

        assertEq(r.height, 1);
        assertEq(r.winner, bob);
        assertEq(r.winningMinerId, 2);
        assertEq(r.eligibleMiners, 3);
        assertEq(r.winnerEligibleMiners, 2);
        assertEq(r.reward, reward);
        assertEq(r.previousHash, bytes32(0));
        assertTrue(r.blockHash != bytes32(0));
        assertEq(mining.latestBlockHash(), r.blockHash);
        assertEq(mining.roundForHeight(1), 0);

        (address beneficiary,, uint256 amount, uint256 claimed) = vault.rewards(0);
        assertEq(beneficiary, bob);
        assertEq(amount, reward);
        assertEq(claimed, 0);
        assertEq(token.balanceOf(address(vault)), reward);
        assertEq(vault.totalAwarded(), reward);
        assertEq(token.balanceOf(bob), 0);
    }

    function testCannotRerollOrFinalizeTwice() public {
        vm.warp(start);
        _buy(alice, 1);
        vm.warp(start + 1 hours);
        mining.requestNextRound();

        vm.expectRevert(BlocksMining.RoundAlreadyPending.selector);
        mining.requestNextRound();

        vm.expectRevert(BlocksMining.RandomnessNotReady.selector);
        mining.finalizeNextRound();

        rng.fulfill(1, 42);
        mining.finalizeNextRound();

        vm.expectRevert(BlocksMining.NoPendingRound.selector);
        mining.finalizeNextRound();
        assertEq(mining.nextRoundId(), 1);
        assertEq(rng.lastId(), 1);
    }

    function testConsecutiveBlocksLinkHashes() public {
        vm.warp(start);
        _buy(alice, 1);
        _requestFirst(42);
        mining.finalizeNextRound();

        bytes32 firstHash = mining.latestBlockHash();

        vm.warp(start + 2 hours);
        mining.requestNextRound();
        rng.fulfill(2, 123);
        mining.finalizeNextRound();

        BlocksMining.BlockRecord memory second = mining.getBlock(1);
        assertEq(second.height, 2);
        assertEq(second.previousHash, firstHash);
        assertTrue(second.blockHash != firstHash);
        assertEq(mining.roundForHeight(2), 1);
        assertEq(vault.totalAwarded(), token.miningMinted());
    }

    function testGuardianCannotPreventExistingMiningRound() public {
        vm.warp(start);
        _buy(alice, 1);

        vm.prank(guardian);
        mining.setPurchasesPaused(true);

        vm.prank(bob);
        vm.expectRevert(BlocksMining.PurchasesPaused.selector);
        mining.buyMiners(1, 1, 1, block.timestamp + 1 hours);

        _requestFirst(42);
        mining.finalizeNextRound();
        assertEq(mining.totalMinedBlocks(), 1);
    }

    function testUnauthorizedPauseReverts() public {
        vm.prank(alice);
        vm.expectRevert(BlocksMining.Unauthorized.selector);
        mining.setPurchasesPaused(true);
    }

    function testFuzzWinningMinerAlwaysInsideSnapshot(uint256 a, uint256 b, uint256 word) public {
        a = bound(a, 1, 25);
        b = bound(b, 1, 25);
        vm.warp(start);
        _buy(alice, a);
        _buy(bob, b);
        _requestFirst(word);
        mining.finalizeNextRound();

        BlocksMining.BlockRecord memory r = mining.getBlock(0);
        assertGe(r.winningMinerId, 1);
        assertLe(r.winningMinerId, a + b);
        assertEq(r.eligibleMiners, a + b);
        if (r.winningMinerId <= a) {
            assertEq(r.winner, alice);
            assertEq(r.winnerEligibleMiners, a);
        } else {
            assertEq(r.winner, bob);
            assertEq(r.winnerEligibleMiners, b);
        }
    }
}
