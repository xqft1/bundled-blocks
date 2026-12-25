// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol";
import {Math} from "openzeppelin-contracts/contracts/utils/math/Math.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {SqrtPriceMath} from "v4-core/libraries/SqrtPriceMath.sol";
import {FullMath} from "v4-core/libraries/FullMath.sol";
import {Actions} from "v4-periphery/src/libraries/Actions.sol";
import {BlocksToken} from "./BlocksToken.sol";
import {IBlocksLiquidity} from "./BlocksMining.sol";

// Minimal ABI interfaces use the same tuple layout as Uniswap v4 PoolKey.
struct BlocksV4PoolKey {
    address currency0;
    address currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

struct BlocksV4SwapParams {
    bool zeroForOne;
    int256 amountSpecified;
    uint160 sqrtPriceLimitX96;
}

interface IBlocksV4PoolManager {
    function initialize(BlocksV4PoolKey memory key, uint160 sqrtPriceX96)
        external returns (int24);
    function unlock(bytes calldata data) external returns (bytes memory);
    function swap(BlocksV4PoolKey memory key, BlocksV4SwapParams memory params, bytes calldata hookData)
        external returns (int256);
    function sync(address currency) external;
    function settle() external payable returns (uint256);
    function take(address currency, address recipient, uint256 amount) external;
}

interface IBlocksV4StateView {
    function getSlot0(bytes32 poolId)
        external view returns (uint160, int24, uint24, uint24);
    function getLiquidity(bytes32 poolId) external view returns (uint128);
}

interface IBlocksV4PositionManager {
    function poolManager() external view returns (address);
    function nextTokenId() external view returns (uint256);
    function ownerOf(uint256 tokenId) external view returns (address);
    function getApproved(uint256 tokenId) external view returns (address);
    function isApprovedForAll(address owner, address operator) external view returns (bool);
    function getPositionLiquidity(uint256 tokenId) external view returns (uint128);
    function getPoolAndPositionInfo(uint256 tokenId)
        external view returns (BlocksV4PoolKey memory, uint256);
    function modifyLiquidities(bytes calldata unlockData, uint256 deadline) external payable;
}

interface IBlocksV4Permit2 {
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
}

interface IBlocksV4Controller {
    function BUN() external view returns (IERC20);
    function LIQUIDITY() external view returns (IBlocksLiquidity);
    function DEV_WALLET() external view returns (address);
    function token() external view returns (BlocksToken);
}

/// @notice V4 paired-liquidity and automatic swap-and-add adapter. Protocol purchases add
/// liquidity to the same developer-owned full-range NFT. Neither the reserve
/// nor accidental token transfers have an administrative withdrawal path.
/// @dev The developer can revoke approval, withdraw or transfer the NFT using
/// Uniswap directly. This is NOT a permanent liquidity lock.
///
/// The initial 100,000 BLOCKS allocation supplies the 5 BLOCKS seed and
/// matching reserve. No extra issuance. A configurable immutable match cap
/// limits reserve BLOCKS spent per BUN. If reserve matching is unavailable,
/// a bounded single-sided swap-and-add uses only incoming BUN. All swaps,
/// additions and reconciliation are atomic; unsafe quotes fail closed.
/// This cap is not an independent price oracle; this is an experimental design
/// requiring a real-chain fork rehearsal and independent security review.
contract BlocksV4Liquidity is IBlocksLiquidity, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant CHAIN_ID = 4663;
    IERC20 public constant BUN =
        IERC20(address(bytes20(hex"07ebb29a38fbcb41563817e5e19f2cec619c90d2")));
    IBlocksV4PoolManager public constant POOL_MANAGER =
        IBlocksV4PoolManager(address(bytes20(hex"8366a39cc670b4001a1121b8f6a443a643e40951")));
    IBlocksV4PositionManager public constant POSITION_MANAGER =
        IBlocksV4PositionManager(address(bytes20(hex"58daec3116aae6d93017baaea7749052e8a04fa7")));
    IBlocksV4StateView public constant STATE_VIEW =
        IBlocksV4StateView(address(bytes20(hex"f3334192d15450cdd385c8b70e03f9a6bd9e673b")));
    IBlocksV4Permit2 public constant PERMIT2 =
        IBlocksV4Permit2(address(bytes20(hex"000000000022d473030f116ddee9f6b43ac78ba3")));

    uint24 public constant POOL_FEE = 3000;
    int24 public constant TICK_SPACING = 60;
    int24 public constant LOWER_TICK = -887220;
    int24 public constant UPPER_TICK = 887220;
    uint160 private constant Q96 = uint160(1 << 96);
    uint256 public constant SEED_BUN = 5 ether;
    uint256 public constant SEED_BLOCKS = 5 ether;
    // At most one billion wei = 0.000000001 BUN may remain as rounding dust.
    // It is retained for the next successful deposit, never withdrawable.
    uint256 public constant MAX_BUN_DUST = 1e9;
    uint256 public constant MAX_ZAP_BPS = 500; // 5% of protocol BUN principal
    uint256 private constant BPS = 10_000;
    uint256 private constant FEE_DENOMINATOR = 1_000_000;
    uint256 private constant ZAP_ROUNDING_BUFFER = 10_000; // BUN wei

    address public immutable BOOTSTRAPPER;
    address public immutable LP_OWNER;
    uint256 public immutable MAX_BLOCKS_PER_BUN_WAD;

    address public miningController;
    BlocksToken public blocks;
    BlocksV4PoolKey public poolKey;
    bytes32 public poolId;
    uint256 public positionId;
    uint256 public pendingBunDust;
    uint256 public totalBunDeposited;
    uint256 public totalBlocksMatched;
    uint256 public totalBunSwapped;
    uint256 public totalBlocksBoughtForLiquidity;
    bytes32 private zapContext;

    struct Quote {
        // Includes the swap input in fallback mode. The remaining amount
        // pays the BUN principal of the NFT increase.
        uint256 bunSpent;
        uint256 blocksMatched;
        uint128 expectedLP;
        uint256 bunToSwap;
        uint256 blocksBought;
        uint160 sqrtPriceAfter;
    }

    struct ZapState {
        uint160 sqrtPrice;
        uint128 activeLiquidity;
        uint24 swapFee;
        bool bunFirst;
        uint256 available;
    }

    error Unauthorized();
    error InvalidConfiguration();
    error NotInitialized();
    error AlreadyInitialized();
    error PoolAlreadyExists();
    error InvalidPosition();
    error PositionNotApproved();
    error InvalidQuote();
    error MatchLimitExceeded();
    error MatchingReserveInsufficient();
    error UnexpectedBalance();
    error PriceOutsideRange();
    error ExcessiveRoundingDust();
    error InsufficientLiquidity();
    error ZapDepthTooLow();
    error ZapReconciliationFailed();
    error ZapCallbackUnauthorized();

    event Initialized(address indexed controller, bytes32 indexed poolId, uint256 indexed positionId);
    event LiquidityAdded(
        uint256 indexed positionId,
        uint256 bunReceived,
        uint256 bunDeposited,
        uint256 blocksMatched,
        uint256 liquidityAdded,
        uint256 pendingBunDust
    );

    /// @param maxBlocksPerBunWad Maximum BLOCKS matched for one BUN, scaled
    /// to 1e18. Example: 2 ether means at most 2 BLOCKS per BUN, a hard
    /// exposure cap rather than an estimate of exchange value.
    constructor(address bootstrapper, address lpOwner, uint256 maxBlocksPerBunWad) {
        if (
            block.chainid != CHAIN_ID ||
            bootstrapper == address(0) ||
            lpOwner == address(0) ||
            lpOwner == address(this) ||
            maxBlocksPerBunWad < 1 ether ||
            address(BUN).code.length == 0 ||
            address(POOL_MANAGER).code.length == 0 ||
            address(POSITION_MANAGER).code.length == 0 ||
            address(STATE_VIEW).code.length == 0 ||
            address(PERMIT2).code.length == 0 ||
            POSITION_MANAGER.poolManager() != address(POOL_MANAGER)
        ) revert InvalidConfiguration();

        BOOTSTRAPPER = bootstrapper;
        LP_OWNER = lpOwner;
        MAX_BLOCKS_PER_BUN_WAD = maxBlocksPerBunWad;
    }

    /// @notice Bind once and mint the only protocol position into LP_OWNER.
    /// The token must have minted its initial allocation to this adapter.
    /// LP_OWNER must subsequently approve this adapter for this NFT.
    function initializeAndSeed(address controller) external nonReentrant {
        if (msg.sender != BOOTSTRAPPER) revert Unauthorized();
        if (miningController != address(0)) revert AlreadyInitialized();
        if (controller.code.length == 0) revert InvalidConfiguration();

        IBlocksV4Controller c = IBlocksV4Controller(controller);
        BlocksToken t = c.token();
        if (
            address(c.BUN()) != address(BUN) ||
            address(c.LIQUIDITY()) != address(this) ||
            c.DEV_WALLET() != LP_OWNER ||
            t.MINING_CONTROLLER() != controller ||
            t.INITIAL_LIQUIDITY() != 100_000 ether ||
            t.balanceOf(address(this)) < t.INITIAL_LIQUIDITY()
        ) revert InvalidConfiguration();

        bool bunFirst = address(BUN) < address(t);
        BlocksV4PoolKey memory key = BlocksV4PoolKey({
            currency0: bunFirst ? address(BUN) : address(t),
            currency1: bunFirst ? address(t) : address(BUN),
            fee: POOL_FEE,
            tickSpacing: TICK_SPACING,
            hooks: address(0)
        });

        bytes32 id = keccak256(abi.encode(key));
        (uint160 existing,,,) = STATE_VIEW.getSlot0(id);
        if (existing != 0) revert PoolAlreadyExists();

        miningController = controller;
        blocks = t;
        poolKey = key;
        poolId = id;

        POOL_MANAGER.initialize(key, Q96);

        // The seed is bounded on BOTH sides. Full-range tick rounding can
        // leave a few wei; any BUN remainder joins pendingBunDust.
        Quote memory q = _quoteAtPrice(Q96, SEED_BUN, bunFirst);
        if (q.blocksMatched > SEED_BLOCKS) {
            q = _quoteForBlockSeed(Q96, bunFirst);
        }
        if (q.blocksMatched > SEED_BLOCKS || SEED_BLOCKS - q.blocksMatched > MAX_BUN_DUST) {
            revert InvalidQuote();
        }
        _validateDust(SEED_BUN, q.bunSpent);

        uint256 bunBefore = BUN.balanceOf(address(this));
        uint256 blocksBefore = t.balanceOf(address(this));
        _pullBun(msg.sender, SEED_BUN, bunBefore);

        positionId = POSITION_MANAGER.nextTokenId();
        _mintPosition(key, q, block.timestamp + 60);

        if (
            POSITION_MANAGER.ownerOf(positionId) != LP_OWNER ||
            POSITION_MANAGER.getPositionLiquidity(positionId) != q.expectedLP
        ) revert InvalidPosition();

        _checkBalances(bunBefore, blocksBefore, SEED_BUN, q);
        pendingBunDust = SEED_BUN - q.bunSpent;
        totalBunDeposited = q.bunSpent;
        totalBlocksMatched = q.blocksMatched;

        emit Initialized(controller, id, positionId);
        emit LiquidityAdded(positionId, SEED_BUN, q.bunSpent, q.blocksMatched, q.expectedLP, pendingBunDust);
    }

    function matchingReserve() external view returns (uint256) {
        if (address(blocks) == address(0)) return 0;
        return blocks.balanceOf(address(this));
    }

    function positionApproved() public view returns (bool) {
        if (miningController == address(0)) return false;
        if (POSITION_MANAGER.ownerOf(positionId) != LP_OWNER) return false;
        return POSITION_MANAGER.getApproved(positionId) == address(this)
            || POSITION_MANAGER.isApprovedForAll(LP_OWNER, address(this));
    }

    function quote(uint256 bunAmount) public view returns (Quote memory q) {
        _validatePosition();
        if (bunAmount == 0) revert InvalidQuote();

        uint256 available = bunAmount + pendingBunDust;
        (uint160 sqrtPrice,,,) = STATE_VIEW.getSlot0(poolId);
        q = _quoteAtPrice(sqrtPrice, available, poolKey.currency0 == address(BUN));
        _validateDust(available, q.bunSpent);

        if (
            q.blocksMatched > Math.mulDiv(available, MAX_BLOCKS_PER_BUN_WAD, 1 ether) ||
            q.blocksMatched > blocks.balanceOf(address(this))
        ) {
            // No new BLOCKS are minted. Fall back to swapping part of the
            // incoming BUN into BLOCKS through the same canonical pool.
            q = _quoteZap(available);
        }
    }

    /// @notice Existing mining controller ABI: minBlocksOut now means
    /// minimum BLOCKS matched into the LP, not tokens received from a swap.
    /// The returned LP value is the actual V4 liquidity increment, NOT
    /// an ERC20 LP token amount.
    function addLiquidity(
        uint256 bunAmount,
        uint256 minBlocksOut,
        uint256 minLiquidity,
        uint256 deadline
    ) external override nonReentrant returns (uint256 lpTokens) {
        if (msg.sender != miningController || miningController == address(0)) revert Unauthorized();
        if (deadline < block.timestamp || minBlocksOut == 0 || minLiquidity == 0) {
            revert InvalidQuote();
        }

        Quote memory q = quote(bunAmount);
        if (q.blocksMatched < minBlocksOut || q.expectedLP < minLiquidity) revert InvalidQuote();

        uint128 liquidityBefore = POSITION_MANAGER.getPositionLiquidity(positionId);

        uint256 bunBefore = BUN.balanceOf(address(this));
        uint256 blocksBefore = blocks.balanceOf(address(this));
        _pullBun(msg.sender, bunAmount, bunBefore);

        if (q.bunToSwap != 0) {
            q = _executeZap(q, bunAmount + pendingBunDust);
            if (q.blocksMatched < minBlocksOut || q.expectedLP < minLiquidity) {
                revert InvalidQuote();
            }
        }

        // Collect accumulated fees, including any from the internal swap,
        // before increasing principal. Zero liquidity is removed.
        _collectFees(deadline);
        if (POSITION_MANAGER.getPositionLiquidity(positionId) != liquidityBefore) {
            revert InvalidPosition();
        }

        _increasePosition(poolKey, q, deadline);

        uint128 liquidityAfter = POSITION_MANAGER.getPositionLiquidity(positionId);
        if (
            POSITION_MANAGER.ownerOf(positionId) != LP_OWNER ||
            liquidityAfter != uint256(liquidityBefore) + q.expectedLP
        ) revert InvalidPosition();

        _checkBalances(bunBefore, blocksBefore, bunAmount, q);
        pendingBunDust = pendingBunDust + bunAmount - q.bunSpent;
        totalBunDeposited += q.bunSpent;
        totalBlocksMatched += q.blocksMatched;
        totalBunSwapped += q.bunToSwap;
        totalBlocksBoughtForLiquidity += q.blocksBought;
        lpTokens = q.expectedLP;

        emit LiquidityAdded(positionId, bunAmount, q.bunSpent, q.blocksMatched, lpTokens, pendingBunDust);
    }

    /// @dev A quote models a constant-active-liquidity swap. The actual
    /// swap must settle fully within its quoted price limit and reconcile
    /// with a fresh post-swap quote. Tick crossing or thin depth may cause
    /// the purchase to revert rather than overspend or leave substantial dust.
    function _zapState(uint256 available) private view returns (ZapState memory z) {
        (uint160 p,, uint24 protocolFee, uint24 lpFee) = STATE_VIEW.getSlot0(poolId);
        bool bunFirst = poolKey.currency0 == address(BUN);
        uint128 protocolLiquidity = POSITION_MANAGER.getPositionLiquidity(positionId);

        uint256 bunPrincipal = bunFirst
            ? SqrtPriceMath.getAmount0Delta(p, TickMath.getSqrtPriceAtTick(UPPER_TICK), protocolLiquidity, false)
            : SqrtPriceMath.getAmount1Delta(TickMath.getSqrtPriceAtTick(LOWER_TICK), p, protocolLiquidity, false);
        if (available > Math.mulDiv(bunPrincipal, MAX_ZAP_BPS, BPS) || available < 2) {
            revert ZapDepthTooLow();
        }

        uint24 directionalFee = bunFirst ? protocolFee & 0xfff : protocolFee >> 12;
        uint24 swapFee = directionalFee + lpFee
            - uint24(uint256(directionalFee) * lpFee / FEE_DENOMINATOR);
        uint128 active = STATE_VIEW.getLiquidity(poolId);
        if (active == 0 || swapFee >= FEE_DENOMINATOR) revert InsufficientLiquidity();

        z = ZapState(p, active, swapFee, bunFirst, available);
    }

    function _quoteZap(uint256 available) private view returns (Quote memory q) {
        ZapState memory z = _zapState(available);
        uint256 swapIn = _findSwap(z);

        // Slightly overbuy BLOCKS by a few wei to handle amount rounding.
        // Surplus BLOCKS remain in the matching reserve, not a fee recipient.
        uint256 room = available - swapIn - 1;
        swapIn += Math.min(room, ZAP_ROUNDING_BUFFER);

        (uint160 postPrice, uint256 bought) = _simulateSwap(z, swapIn);
        q = _quoteAtPrice(postPrice, available - swapIn, z.bunFirst);
        if (q.blocksMatched > bought) revert ZapReconciliationFailed();
        q.bunToSwap = swapIn;
        q.blocksBought = bought;
        q.sqrtPriceAfter = postPrice;
        q.bunSpent += swapIn;
        _validateDust(available, q.bunSpent);
    }

    /// @dev Binary search for the minimum input buying enough BLOCKS to
    /// match every remaining BUN wei at the simulated post-swap price.
    function _findSwap(ZapState memory z) private pure returns (uint256) {
        uint256 lo = 1;
        uint256 hi = z.available - 1;
        while (lo < hi) {
            uint256 mid = lo + (hi - lo) / 2;
            (uint160 postPrice, uint256 bought) = _simulateSwap(z, mid);
            Quote memory q = _quoteAtPrice(postPrice, z.available - mid, z.bunFirst);
            if (bought >= q.blocksMatched) hi = mid;
            else lo = mid + 1;
        }
        return lo;
    }

    function _simulateSwap(ZapState memory z, uint256 amountIn)
        private pure returns (uint160 postPrice, uint256 out)
    {
        uint256 lessFee = FullMath.mulDiv(amountIn, FEE_DENOMINATOR - z.swapFee, FEE_DENOMINATOR);
        postPrice = SqrtPriceMath.getNextSqrtPriceFromInput(
            z.sqrtPrice, z.activeLiquidity, lessFee, z.bunFirst
        );
        out = z.bunFirst
            ? SqrtPriceMath.getAmount1Delta(postPrice, z.sqrtPrice, z.activeLiquidity, false)
            : SqrtPriceMath.getAmount0Delta(z.sqrtPrice, postPrice, z.activeLiquidity, false);
    }

    function _executeZap(Quote memory expected, uint256 available) private returns (Quote memory q) {
        bytes memory data = abi.encode(expected.bunToSwap, expected.blocksBought, expected.sqrtPriceAfter);
        zapContext = keccak256(data);
        bytes memory result = POOL_MANAGER.unlock(data);
        if (zapContext != bytes32(0)) revert ZapReconciliationFailed();
        uint256 bought = abi.decode(result, (uint256));

        (uint160 priceAfter,,,) = STATE_VIEW.getSlot0(poolId);
        q = _quoteAtPrice(priceAfter, available - expected.bunToSwap, poolKey.currency0 == address(BUN));
        if (q.blocksMatched > bought) revert ZapReconciliationFailed();
        q.bunToSwap = expected.bunToSwap;
        q.blocksBought = bought;
        q.sqrtPriceAfter = priceAfter;
        q.bunSpent += expected.bunToSwap;
        _validateDust(available, q.bunSpent);
    }

    /// @notice Called ONLY by the canonical PoolManager during this adapter's
    /// one-shot unlock. There is no arbitrary execution or settlement target.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (
            msg.sender != address(POOL_MANAGER) ||
            zapContext == bytes32(0) ||
            keccak256(data) != zapContext
        ) revert ZapCallbackUnauthorized();

        zapContext = bytes32(0);
        (uint256 swapAmount, uint256 expectedOut, uint160 expectedPrice) =
            abi.decode(data, (uint256, uint256, uint160));
        bool bunFirst = poolKey.currency0 == address(BUN);

        // Limit the actual swap to the quoted post-swap price (+/- one Q96
        // unit for exact-input rounding). An incomplete input must revert.
        uint160 limit = bunFirst ? expectedPrice - 1 : expectedPrice + 1;
        if (swapAmount > uint256(uint128(type(int128).max))) revert InvalidQuote();

        int256 packed = POOL_MANAGER.swap(
            poolKey,
            BlocksV4SwapParams(bunFirst, -int256(swapAmount), limit),
            bytes("")
        );
        int128 d0 = int128(packed >> 128);
        int128 d1 = int128(uint128(uint256(packed)));
        int128 inDelta = bunFirst ? d0 : d1;
        int128 outDelta = bunFirst ? d1 : d0;
        if (int256(inDelta) != -int256(swapAmount) || outDelta <= 0) {
            revert ZapReconciliationFailed();
        }
        uint256 bought = uint256(uint128(outDelta));
        // Allow only negligible rounding versus the internal quote.
        if (bought + MAX_BUN_DUST < expectedOut) revert ZapReconciliationFailed();

        POOL_MANAGER.sync(address(BUN));
        BUN.safeTransfer(address(POOL_MANAGER), swapAmount);
        if (POOL_MANAGER.settle() != swapAmount) revert UnexpectedBalance();
        POOL_MANAGER.take(address(blocks), address(this), bought);

        return abi.encode(bought);
    }

    function _validatePosition() private view {
        if (miningController == address(0)) revert NotInitialized();
        if (!positionApproved()) revert PositionNotApproved();
        if (POSITION_MANAGER.getPositionLiquidity(positionId) == 0) revert InsufficientLiquidity();
        (BlocksV4PoolKey memory key,) = POSITION_MANAGER.getPoolAndPositionInfo(positionId);
        if (keccak256(abi.encode(key)) != poolId) revert InvalidPosition();
    }

    function _quoteAtPrice(uint160 p, uint256 bunAmount, bool bunFirst)
        private pure returns (Quote memory)
    {
        return _quoteFromAsset(p, bunAmount, bunFirst, bunFirst);
    }

    function _quoteForBlockSeed(uint160 p, bool bunFirst) private pure returns (Quote memory) {
        return _quoteFromAsset(p, SEED_BLOCKS, !bunFirst, bunFirst);
    }

    function _quoteFromAsset(uint160 p, uint256 amount, bool asset0, bool bunFirst)
        private pure returns (Quote memory q)
    {
        uint160 lo = TickMath.getSqrtPriceAtTick(LOWER_TICK);
        uint160 hi = TickMath.getSqrtPriceAtTick(UPPER_TICK);
        if (p <= lo || p >= hi) revert PriceOutsideRange();

        uint256 l;
        if (asset0) {
            uint256 intermediate = FullMath.mulDiv(p, hi, Q96);
            l = FullMath.mulDiv(amount, intermediate, hi - p);
        } else {
            l = FullMath.mulDiv(amount, Q96, p - lo);
        }

        if (l == 0 || l > uint256(uint128(type(int128).max))) revert InsufficientLiquidity();
        q.expectedLP = uint128(l);

        uint256 a0 = SqrtPriceMath.getAmount0Delta(p, hi, q.expectedLP, true);
        uint256 a1 = SqrtPriceMath.getAmount1Delta(lo, p, q.expectedLP, true);
        if (a0 == 0 || a1 == 0 || a0 > type(uint128).max || a1 > type(uint128).max) {
            revert InvalidQuote();
        }

        (q.bunSpent, q.blocksMatched) = bunFirst ? (a0, a1) : (a1, a0);
    }

    function _validateDust(uint256 available, uint256 spent) private pure {
        if (spent > available || available - spent > MAX_BUN_DUST) revert ExcessiveRoundingDust();
    }

    function _pullBun(address payer, uint256 amount, uint256 beforeBalance) private {
        BUN.safeTransferFrom(payer, address(this), amount);
        if (BUN.balanceOf(address(this)) != beforeBalance + amount) revert UnexpectedBalance();
    }

    function _checkBalances(uint256 bunBefore, uint256 blocksBefore, uint256 bunReceived, Quote memory q)
        private view
    {
        if (
            BUN.balanceOf(address(this)) != bunBefore + bunReceived - q.bunSpent ||
            blocks.balanceOf(address(this)) != blocksBefore + q.blocksBought - q.blocksMatched
        ) revert UnexpectedBalance();
    }

    function _approveExact(IERC20 asset, uint256 amount) private {
        asset.forceApprove(address(PERMIT2), amount);
        PERMIT2.approve(address(asset), address(POSITION_MANAGER), uint160(amount), uint48(block.timestamp + 60));
    }

    function _clearApproval(IERC20 asset) private {
        PERMIT2.approve(address(asset), address(POSITION_MANAGER), 0, 0);
        asset.forceApprove(address(PERMIT2), 0);
    }

    function _prepareSettlement(BlocksV4PoolKey memory key, Quote memory q)
        private returns (uint128 a0, uint128 a1)
    {
        uint256 bunPrincipal = q.bunSpent - q.bunToSwap;
        _approveExact(BUN, bunPrincipal);
        _approveExact(IERC20(address(blocks)), q.blocksMatched);
        (a0, a1) = key.currency0 == address(BUN)
            ? (uint128(bunPrincipal), uint128(q.blocksMatched))
            : (uint128(q.blocksMatched), uint128(bunPrincipal));
    }

    function _clearSettlement() private {
        _clearApproval(BUN);
        _clearApproval(IERC20(address(blocks)));
    }

    function _mintPosition(BlocksV4PoolKey memory key, Quote memory q, uint256 deadline) private {
        (uint128 a0, uint128 a1) = _prepareSettlement(key, q);
        bytes memory actions = abi.encodePacked(uint8(Actions.MINT_POSITION), uint8(Actions.SETTLE_PAIR));
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(key, LOWER_TICK, UPPER_TICK, uint256(q.expectedLP), a0, a1, LP_OWNER, bytes(""));
        params[1] = abi.encode(key.currency0, key.currency1);
        POSITION_MANAGER.modifyLiquidities(abi.encode(actions, params), deadline);
        _clearSettlement();
    }

    function _increasePosition(BlocksV4PoolKey memory key, Quote memory q, uint256 deadline) private {
        (uint128 a0, uint128 a1) = _prepareSettlement(key, q);
        bytes memory actions = abi.encodePacked(uint8(Actions.INCREASE_LIQUIDITY), uint8(Actions.SETTLE_PAIR));
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(positionId, uint256(q.expectedLP), a0, a1, bytes(""));
        params[1] = abi.encode(key.currency0, key.currency1);
        POSITION_MANAGER.modifyLiquidities(abi.encode(actions, params), deadline);
        _clearSettlement();
    }

    function _collectFees(uint256 deadline) private {
        bytes memory actions = abi.encodePacked(uint8(Actions.DECREASE_LIQUIDITY), uint8(Actions.TAKE_PAIR));
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(positionId, uint256(0), uint128(0), uint128(0), bytes(""));
        params[1] = abi.encode(poolKey.currency0, poolKey.currency1, LP_OWNER);
        POSITION_MANAGER.modifyLiquidities(abi.encode(actions, params), deadline);
    }
}
