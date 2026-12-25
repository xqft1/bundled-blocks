// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "openzeppelin-contracts/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol";
import {BlocksToken} from "./BlocksToken.sol";
import {BlocksVesting} from "./BlocksVesting.sol";

/// @dev Production implementation must atomically use the designated Uniswap pool,
/// enforce price protections, and permanently lock all minted LP tokens.
interface IBlocksLiquidity {
    function addLiquidity(
        uint256 bunAmount, uint256 minBlocksOut, uint256 minLiquidity, uint256 deadline
    ) external returns (uint256 liquidity);
}

/// @dev Production implementation must provide authenticated, immutable results
/// bound to the original request; it must not allow rerolls.
interface IBlocksRandomness {
    function requestRandomness(uint256 roundId) external returns (uint256 requestId);
    function readRandomness(uint256 requestId) external view returns (bool ready, uint256 randomWord);
}

/// @notice Hourly mining rounds. Purchases and historical snapshots remain
/// bounded by binary searches rather than loops over all miners.
contract BlocksMining is ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant MINER_PRICE = 100 ether;
    uint256 public constant LIQUIDITY_PER_MINER = 95 ether;
    uint256 public constant DEV_PER_MINER = 5 ether;
    uint256 public constant ROUND_INTERVAL = 1 hours;
    uint256 public constant MINER_LIFESPAN = 7 days;
    uint256 public constant MAX_PURCHASE = 1000;
    uint256 public constant MAX_TOTAL_MINERS = type(uint64).max;

    IERC20 public immutable BUN;
    address public immutable DEV_WALLET;
    address public immutable PAUSE_GUARDIAN;
    IBlocksLiquidity public immutable LIQUIDITY;
    IBlocksRandomness public immutable RANDOMNESS;
    uint256 public immutable MINING_START;
    BlocksToken public immutable token;
    BlocksVesting public immutable vesting;

    struct Batch {
        uint256 purchasedAt;
        uint256 lastMinerId;
        address buyer;
    }

    struct Checkpoint {
        uint256 purchasedAt;
        uint256 cumulative;
    }

    struct PendingRound {
        uint256 requestId;
        uint256 firstMinerId;
        uint256 eligibleMiners;
        bool active;
    }

    struct BlockRecord {
        uint256 height;
        address winner;
        uint256 winningMinerId;
        uint256 eligibleMiners;
        uint256 winnerEligibleMiners;
        uint256 reward;
        uint256 minedAt;
        bytes32 previousHash;
        bytes32 blockHash;
    }

    Batch[] private batches;
    mapping(address => Checkpoint[]) private walletCheckpoints;
    mapping(uint256 => BlockRecord) private records;
    mapping(uint256 => uint256) public roundForHeight;
    mapping(uint256 => bool) public usedRequestIds;

    PendingRound public pending;
    uint256 public nextRoundId;
    uint256 public totalMinersSold;
    uint256 public totalMinedBlocks;
    uint256 public totalBunAllocatedToLiquidity;
    bytes32 public latestBlockHash;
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
    error RoundNotComplete();
    error RoundAlreadyPending();
    error NoPendingRound();
    error RandomnessNotReady();
    error InvalidRequestId();
    error UnknownMiner();
    error UnknownBlock();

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
    event RoundRequested(
        uint256 indexed roundId,
        uint256 indexed requestId,
        uint256 firstMinerId,
        uint256 eligibleMiners
    );
    event RoundSkipped(uint256 indexed roundId);
    event BlockMined(
        uint256 indexed roundId,
        uint256 indexed height,
        address indexed winner,
        uint256 winningMinerId,
        uint256 eligibleMiners,
        uint256 winnerEligibleMiners,
        uint256 reward,
        uint256 minedAt,
        bytes32 blockHash,
        bytes32 previousHash
    );

    constructor(
        IERC20 bun,
        address devWallet,
        address pauseGuardian,
        IBlocksLiquidity liquidity,
        IBlocksRandomness randomness,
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
            address(randomness).code.length == 0 ||
            miningStart < block.timestamp
        ) revert InvalidConfiguration();

        BUN = bun;
        DEV_WALLET = devWallet;
        PAUSE_GUARDIAN = pauseGuardian;
        LIQUIDITY = liquidity;
        RANDOMNESS = randomness;
        MINING_START = miningStart;

        // All three immutable roles are bound atomically during construction.
        BlocksVesting v = new BlocksVesting(address(this));
        BlocksToken t = new BlocksToken(address(this), address(v), liquidityBootstrap, miningStart);
        if (t.ROUND_INTERVAL() != ROUND_INTERVAL) revert InvalidConfiguration();
        v.initializeToken(t);
        token = t;
        vesting = v;
    }

    /// @notice Guardian can only pause/unpause new purchases, not mining or claims.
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

    /// @dev Snapshot is the half-open purchase window [end - 7 days, end).
    /// A purchase at the exact cutoff belongs to the next round.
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

    /// @notice Active now, excluding miners at or beyond their expiry timestamp.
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

    /// @notice Permissionless. A round is permanently skipped if no eligible
    /// miners exist or scheduled issuance has rounded to zero.
    function requestNextRound() external nonReentrant {
        if (pending.active) revert RoundAlreadyPending();
        uint256 roundId = nextRoundId;
        if (block.timestamp < roundEnd(roundId)) revert RoundNotComplete();

        (uint256 first, uint256 count) = eligibleMinersForRound(roundId);
        if (count == 0 || token.rewardForRound(roundId) == 0) {
            nextRoundId = roundId + 1;
            emit RoundSkipped(roundId);
            return;
        }

        pending = PendingRound(0, first, count, true);
        uint256 requestId = RANDOMNESS.requestRandomness(roundId);
        if (requestId == 0 || usedRequestIds[requestId]) revert InvalidRequestId();
        usedRequestIds[requestId] = true;
        pending.requestId = requestId;

        emit RoundRequested(roundId, requestId, first, count);
    }

    /// @notice Permissionless. Resolves only the frozen snapshot and original
    /// randomness request. No administrator can replace or reroll the result.
    function finalizeNextRound() external nonReentrant {
        PendingRound memory p = pending;
        if (!p.active) revert NoPendingRound();

        (bool ready, uint256 randomWord) = RANDOMNESS.readRandomness(p.requestId);
        if (!ready) revert RandomnessNotReady();

        uint256 roundId = nextRoundId;
        uint256 selected = p.firstMinerId + _uniformIndex(randomWord, p.eligibleMiners, roundId);

        BlockRecord memory r;
        r.height = totalMinedBlocks + 1;
        r.winningMinerId = selected;
        (r.winner,) = minerInfo(selected);
        r.eligibleMiners = p.eligibleMiners;
        r.winnerEligibleMiners = eligibleWalletMinersForRound(r.winner, roundId);
        r.minedAt = block.timestamp;
        r.previousHash = latestBlockHash;

        // All issuance and vesting crediting are one atomic transaction.
        delete pending;
        nextRoundId = roundId + 1;
        r.reward = token.mintMiningReward(roundId);
        vesting.recordReward(roundId, r.winner);

        // The record's hash field is zero at this point.
        r.blockHash = keccak256(abi.encode(block.chainid, address(this), roundId, r, randomWord));
        records[roundId] = r;
        roundForHeight[r.height] = roundId;
        totalMinedBlocks = r.height;
        latestBlockHash = r.blockHash;
        _emitBlock(roundId, r);
    }

    function _emitBlock(uint256 roundId, BlockRecord memory r) private {
        emit BlockMined(
            roundId, r.height, r.winner, r.winningMinerId, r.eligibleMiners,
            r.winnerEligibleMiners, r.reward, r.minedAt, r.blockHash, r.previousHash
        );
    }

    function getBlock(uint256 roundId) external view returns (BlockRecord memory) {
        BlockRecord memory r = records[roundId];
        if (r.height == 0) revert UnknownBlock();
        return r;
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

    /// @dev Rejection sampling removes modulo bias. With a uint64 upper bound
    /// on tickets the rejection probability is at most approximately 2^-192.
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
