// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "openzeppelin-contracts/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol";
import {BlocksToken} from "./BlocksToken.sol";
import {BlocksVestingLazy} from "./BlocksVestingLazy.sol";
import {IBlocksLiquidity} from "./BlocksMining.sol";

/// @notice Read-only verification of a proof for one exact drand evmnet round.
/// @dev Production verifier must pin the evmnet public key and scheme, verify
/// the BN254 signature cryptographically, and reject any invalid proof.
/// The verifier MUST NOT accept owner-supplied random words or mutable keys.
interface IBlocksBeacon {
    function verify(uint64 beaconRound, bytes calldata signature)
        external view returns (bytes32 randomness);
}

/// @notice Claim-on-demand hourly mining. No scheduled transaction is needed:
/// eligibility and beacon selection are deterministic, while winners supply
/// the verifiable proof when claiming. This contract is not itself a verifier.
contract BlocksMiningLazy is ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant MINER_PRICE = 100 ether;
    uint256 public constant LIQUIDITY_PER_MINER = 95 ether;
    uint256 public constant DEV_PER_MINER = 5 ether;
    uint256 public constant ROUND_INTERVAL = 1 hours;
    uint256 public constant MINER_LIFESPAN = 7 days;
    uint256 public constant MAX_PURCHASE = 1000;
    uint256 public constant MAX_TOTAL_MINERS = type(uint64).max;
    uint256 public constant MAX_CLAIM_BATCH = 12;

    // drand League of Entropy evmnet, bls-bn254-unchained-on-g1.
    // Verify these parameters and the pinned public key against the primary
    // drand metadata before release.
    bytes32 public constant BEACON_CHAIN_HASH =
        0x04f1e9062b8a81f848fded9c12306733282b2727ecced50032187751166ec8c3;
    uint256 public constant BEACON_GENESIS = 1727521075;
    uint256 public constant BEACON_PERIOD = 3 seconds;

    // A conservative buffer over the documented generic Arbitrum 96h past
    // timestamp bound; the specific Robinhood Chain bound must be verified.
    uint256 public constant REVEAL_DELAY = 97 hours;

    IERC20 public immutable BUN;
    address public immutable DEV_WALLET;
    address public immutable PAUSE_GUARDIAN;
    IBlocksLiquidity public immutable LIQUIDITY;
    IBlocksBeacon public immutable BEACON;
    uint256 public immutable MINING_START;
    BlocksToken public immutable token;
    BlocksVestingLazy public immutable vesting;

    struct Batch {
        uint256 purchasedAt;
        uint256 lastMinerId;
        address buyer;
    }

    struct Checkpoint {
        uint256 purchasedAt;
        uint256 cumulative;
    }

    struct RoundResult {
        uint256 roundId;
        uint64 beaconRound;
        uint256 scheduledEnd;
        uint256 revealTime;
        address winner;
        uint256 winningMinerId;
        uint256 eligibleMiners;
        uint256 winnerEligibleMiners;
        uint256 reward;
        bytes32 blockHash;
    }

    Batch[] private batches;
    mapping(address => Checkpoint[]) private walletCheckpoints;
    mapping(uint256 => RoundResult) private claimedRecords;
    mapping(uint256 => uint256) public claimedAt;

    uint256 public totalMinersSold;
    uint256 public totalClaimedRounds;
    uint256 public totalBunAllocatedToLiquidity;
    bool public purchasesPaused;

    error InvalidConfiguration();
    error Unauthorized();
    error PurchasesPaused();
    error MiningNotStarted();
    error MiningEnded();
    error InvalidQuantity();
    error InvalidQuote();
    error UnexpectedBunBalance();
    error InsufficientLiquidity();
    error RoundNotRevealed();
    error NoEligibleMiners();
    error RoundAlreadyClaimed();
    error InvalidProofLength();
    error InvalidBatch();
    error UnknownMiner();
    error UnknownClaimedRound();

    event PurchasesPauseChanged(bool paused);
    event MinersPurchased(
        address indexed buyer,
        uint256 indexed firstMinerId,
        uint256 indexed lastMinerId,
        uint256 purchasedAt,
        uint256 expiresAt,
        uint256 bunPaid,
        uint256 bunLiquidity,
        uint256 lpTokens
    );
    event BlockClaimed(
        uint256 indexed roundId,
        uint64 indexed beaconRound,
        address indexed winner,
        uint256 winningMinerId,
        uint256 eligibleMiners,
        uint256 winnerEligibleMiners,
        uint256 reward,
        uint256 firstPayout,
        bytes32 blockHash
    );

    constructor(
        IERC20 bun,
        address devWallet,
        address pauseGuardian,
        IBlocksLiquidity liquidity,
        IBlocksBeacon beacon,
        address liquidityBootstrap,
        uint256 miningStart
    ) {
        if (
            address(bun).code.length == 0 ||
            IERC20Metadata(address(bun)).decimals() != 18 ||
            devWallet == address(0) ||
            devWallet == address(this) ||
            devWallet == address(liquidity) ||
            pauseGuardian == address(0) ||
            address(liquidity).code.length == 0 ||
            address(beacon).code.length == 0 ||
            miningStart < block.timestamp ||
            miningStart < BEACON_GENESIS
        ) revert InvalidConfiguration();

        BUN = bun;
        DEV_WALLET = devWallet;
        PAUSE_GUARDIAN = pauseGuardian;
        LIQUIDITY = liquidity;
        BEACON = beacon;
        MINING_START = miningStart;

        BlocksVestingLazy v = new BlocksVestingLazy(address(this));
        BlocksToken t = new BlocksToken(address(this), address(v), liquidityBootstrap, miningStart);
        if (t.ROUND_INTERVAL() != ROUND_INTERVAL) revert InvalidConfiguration();
        v.initializeToken(t);
        token = t;
        vesting = v;
    }

    function setPurchasesPaused(bool paused) external {
        if (msg.sender != PAUSE_GUARDIAN) revert Unauthorized();
        purchasesPaused = paused;
        emit PurchasesPauseChanged(paused);
    }

    function buyMiners(
        uint256 quantity, uint256 minBlocksOut, uint256 minLiquidity, uint256 deadline
    ) external nonReentrant {
        if (purchasesPaused) revert PurchasesPaused();
        if (block.timestamp < MINING_START) revert MiningNotStarted();
        if (token.rewardForRound((block.timestamp - MINING_START) / ROUND_INTERVAL) == 0) {
            revert MiningEnded();
        }
        if (quantity == 0 || quantity > MAX_PURCHASE ||
            totalMinersSold + quantity > MAX_TOTAL_MINERS) revert InvalidQuantity();
        if (minBlocksOut == 0 || minLiquidity == 0 || deadline < block.timestamp) {
            revert InvalidQuote();
        }

        uint256 liquidityAmount = quantity * LIQUIDITY_PER_MINER;
        uint256 cost = quantity * MINER_PRICE;
        uint256 lpTokens = _collectAndAllocate(
            cost, quantity * DEV_PER_MINER, liquidityAmount, minBlocksOut, minLiquidity, deadline
        );

        _recordPurchase(msg.sender, quantity);
        totalBunAllocatedToLiquidity += liquidityAmount;

        emit MinersPurchased(
            msg.sender, totalMinersSold - quantity + 1, totalMinersSold,
            block.timestamp, block.timestamp + MINER_LIFESPAN, cost, liquidityAmount, lpTokens
        );
    }

    function _collectAndAllocate(
        uint256 cost,
        uint256 devAmount,
        uint256 liquidityAmount,
        uint256 minBlocksOut,
        uint256 minLiquidity,
        uint256 deadline
    ) private returns (uint256 lpTokens) {
        uint256 beforeBalance = BUN.balanceOf(address(this));
        BUN.safeTransferFrom(msg.sender, address(this), cost);
        if (BUN.balanceOf(address(this)) != beforeBalance + cost) revert UnexpectedBunBalance();

        uint256 devBefore = BUN.balanceOf(DEV_WALLET);
        BUN.safeTransfer(DEV_WALLET, devAmount);
        if (BUN.balanceOf(DEV_WALLET) != devBefore + devAmount) revert UnexpectedBunBalance();

        BUN.forceApprove(address(LIQUIDITY), liquidityAmount);
        lpTokens = LIQUIDITY.addLiquidity(liquidityAmount, minBlocksOut, minLiquidity, deadline);
        BUN.forceApprove(address(LIQUIDITY), 0);

        if (lpTokens < minLiquidity) revert InsufficientLiquidity();
        if (BUN.balanceOf(address(this)) != beforeBalance) revert UnexpectedBunBalance();
    }

    function _recordPurchase(address buyer, uint256 quantity) private {
        totalMinersSold += quantity;
        batches.push(Batch(block.timestamp, totalMinersSold, buyer));
        Checkpoint[] storage history = walletCheckpoints[buyer];
        uint256 previous = history.length == 0 ? 0 : history[history.length - 1].cumulative;
        history.push(Checkpoint(block.timestamp, previous + quantity));
    }

    function roundEnd(uint256 roundId) public view returns (uint256) {
        return MINING_START + (roundId + 1) * ROUND_INTERVAL;
    }

    /// @notice Exact, predetermined beacon round. Neither caller nor developer
    /// can choose a different beacon because of a known winning result.
    function beaconRoundFor(uint256 roundId) public view returns (uint64) {
        uint256 target = roundEnd(roundId) + REVEAL_DELAY;
        uint256 round = (target - BEACON_GENESIS + BEACON_PERIOD - 1) / BEACON_PERIOD + 1;
        if (round > type(uint64).max) revert InvalidConfiguration();
        return uint64(round);
    }

    function revealTimeFor(uint256 roundId) public view returns (uint256) {
        return BEACON_GENESIS + (uint256(beaconRoundFor(roundId)) - 1) * BEACON_PERIOD;
    }

    /// @dev Historical eligibility uses a half-open seven-day purchase window.
    function eligibleMinersForRound(uint256 roundId)
        public view returns (uint256 firstMinerId, uint256 eligible)
    {
        uint256 end = roundEnd(roundId);
        uint256 lower = end >= MINER_LIFESPAN ? end - MINER_LIFESPAN : 0;
        uint256 beforeWindow = _globalCountBefore(lower);
        uint256 throughWindow = _globalCountBefore(end);
        eligible = throughWindow - beforeWindow;
        firstMinerId = eligible == 0 ? 0 : beforeWindow + 1;
    }

    function eligibleWalletMinersForRound(address wallet, uint256 roundId)
        public view returns (uint256)
    {
        uint256 end = roundEnd(roundId);
        uint256 lower = end >= MINER_LIFESPAN ? end - MINER_LIFESPAN : 0;
        return _walletCountBefore(wallet, end) - _walletCountBefore(wallet, lower);
    }

    function activeMiners() external view returns (uint256) {
        uint256 lower = block.timestamp >= MINER_LIFESPAN
            ? block.timestamp - MINER_LIFESPAN + 1 : 0;
        return _globalCountBefore(block.timestamp + 1) - _globalCountBefore(lower);
    }

    function activeWalletMiners(address wallet) external view returns (uint256) {
        uint256 lower = block.timestamp >= MINER_LIFESPAN
            ? block.timestamp - MINER_LIFESPAN + 1 : 0;
        return _walletCountBefore(wallet, block.timestamp + 1) - _walletCountBefore(wallet, lower);
    }

    /// @notice Compute a round without changing blockchain state.
    /// Repeated valid proofs for the exact same round always give the same result.
    function previewBlock(uint256 roundId, bytes calldata proof)
        public view returns (RoundResult memory r)
    {
        r.roundId = roundId;
        r.beaconRound = beaconRoundFor(roundId);
        r.scheduledEnd = roundEnd(roundId);
        r.revealTime = revealTimeFor(roundId);

        if (block.timestamp < r.revealTime) revert RoundNotRevealed();
        if (proof.length != 64) revert InvalidProofLength();

        uint256 first;
        (first, r.eligibleMiners) = eligibleMinersForRound(roundId);
        if (r.eligibleMiners == 0) revert NoEligibleMiners();

        r.reward = token.rewardForRound(roundId);
        if (r.reward == 0) revert MiningEnded();

        bytes32 randomness = BEACON.verify(r.beaconRound, proof);
        uint256 seed = uint256(keccak256(abi.encode(
            BEACON_CHAIN_HASH, block.chainid, address(this), roundId, randomness
        )));

        r.winningMinerId = first + _uniformIndex(seed, r.eligibleMiners, roundId);
        (r.winner,) = minerInfo(r.winningMinerId);
        r.winnerEligibleMiners = eligibleWalletMinersForRound(r.winner, roundId);

        // No claim timestamp, claim ordering, caller, or mutable state enters the hash.
        r.blockHash = keccak256(abi.encode(block.chainid, address(this), r, randomness));
    }

    /// @notice First payout is handled in the same user-paid transaction.
    function claimMinedBlock(uint256 roundId, bytes calldata proof)
        external nonReentrant returns (uint256 payout)
    {
        return _claimBlock(roundId, proof);
    }

    /// @notice Claim several previously unclaimed winning rounds in one transaction.
    /// Every proof must be valid and every result must belong to the caller.
    function claimMinedBlocks(uint256[] calldata roundIds, bytes[] calldata proofs)
        external nonReentrant returns (uint256 totalPayout)
    {
        if (roundIds.length == 0 || roundIds.length > MAX_CLAIM_BATCH ||
            roundIds.length != proofs.length) revert InvalidBatch();

        for (uint256 i; i < roundIds.length; ++i) {
            totalPayout += _claimBlock(roundIds[i], proofs[i]);
        }
    }

    function _claimBlock(uint256 roundId, bytes calldata proof) private returns (uint256 payout) {
        if (token.roundMinted(roundId)) revert RoundAlreadyClaimed();

        RoundResult memory r = previewBlock(roundId, proof);
        if (msg.sender != r.winner) revert Unauthorized();

        claimedRecords[roundId] = r;
        claimedAt[roundId] = block.timestamp;
        totalClaimedRounds += 1;

        token.mintMiningReward(roundId);
        payout = vesting.recordAndPay(roundId, r.winner);

        emit BlockClaimed(
            roundId, r.beaconRound, r.winner, r.winningMinerId, r.eligibleMiners,
            r.winnerEligibleMiners, r.reward, payout, r.blockHash
        );
    }

    function getClaimedBlock(uint256 roundId) external view returns (RoundResult memory) {
        if (!token.roundMinted(roundId)) revert UnknownClaimedRound();
        return claimedRecords[roundId];
    }

    function minerInfo(uint256 minerId) public view returns (address owner, uint256 purchasedAt) {
        if (minerId == 0 || minerId > totalMinersSold) revert UnknownMiner();
        uint256 lo;
        uint256 hi = batches.length;
        while (lo < hi) {
            uint256 mid = lo + (hi - lo) / 2;
            if (batches[mid].lastMinerId < minerId) lo = mid + 1;
            else hi = mid;
        }
        Batch storage b = batches[lo];
        return (b.buyer, b.purchasedAt);
    }

    function _globalCountBefore(uint256 timestamp) private view returns (uint256) {
        uint256 lo;
        uint256 hi = batches.length;
        while (lo < hi) {
            uint256 mid = lo + (hi - lo) / 2;
            if (batches[mid].purchasedAt < timestamp) lo = mid + 1;
            else hi = mid;
        }
        return lo == 0 ? 0 : batches[lo - 1].lastMinerId;
    }

    function _walletCountBefore(address wallet, uint256 timestamp) private view returns (uint256) {
        Checkpoint[] storage history = walletCheckpoints[wallet];
        uint256 lo;
        uint256 hi = history.length;
        while (lo < hi) {
            uint256 mid = lo + (hi - lo) / 2;
            if (history[mid].purchasedAt < timestamp) lo = mid + 1;
            else hi = mid;
        }
        return lo == 0 ? 0 : history[lo - 1].cumulative;
    }

    function _uniformIndex(uint256 word, uint256 count, uint256 roundId)
        private view returns (uint256)
    {
        uint256 threshold = (type(uint256).max - count + 1) % count;
        while (word < threshold) {
            word = uint256(keccak256(abi.encode(word, roundId, address(this), block.chainid)));
        }
        return word % count;
    }
}
