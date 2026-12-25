// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "openzeppelin-contracts/contracts/utils/math/Math.sol";
import {ReentrancyGuard} from "openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol";
import {BlocksToken} from "./BlocksToken.sol";
import {IBlocksLiquidity} from "./BlocksMining.sol";

interface IV2BlocksFactory {
    function getPair(address a, address b) external view returns (address);
    function createPair(address a, address b) external returns (address);
}

interface IV2BlocksPair is IERC20 {
    function factory() external view returns (address);
    function token0() external view returns (address);
    function token1() external view returns (address);
    function getReserves() external view returns (uint112, uint112, uint32);
    function price0CumulativeLast() external view returns (uint256);
    function price1CumulativeLast() external view returns (uint256);
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
    function mint(address to) external returns (uint256);
    function sync() external;
}

interface IBlocksLiquidityController {
    function BUN() external view returns (IERC20);
    function LIQUIDITY() external view returns (IBlocksLiquidity);
    function token() external view returns (BlocksToken);
}

/// @notice Deliberately has no transfer, approval, upgrade, or withdrawal path.
/// LP tokens sent here cannot be removed by the protocol or its operators.
contract BlocksPermanentLpLock {}

/// @notice Single-sided BUN liquidity for the immutable canonical v2 pair.
/// @dev Uses the v2 0.30% swap fee. Initial seeding must use the adapter as the
/// token's bootstrap recipient. A production deployment orchestrator should
/// create the controller, bind the adapter and seed the pair atomically.
contract BlocksAutoLiquidity is IBlocksLiquidity, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant BPS = 10_000;
    uint256 public constant MAX_DEPOSIT_BPS = 500; // 5% of pre-swap BUN reserve
    uint256 public constant MAX_SPOT_DEVIATION_BPS = 500; // 5% vs TWAP
    uint256 public constant MAX_RATIO_DUST_BPS = 1; // 0.01%
    uint256 public constant MIN_TWAP_WINDOW = 30 minutes;
    uint256 public constant MAX_TWAP_WINDOW = 4 hours;

    IERC20 public immutable BUN;
    IV2BlocksFactory public immutable FACTORY;
    address public immutable BOOTSTRAPPER;
    address public immutable LP_LOCK;

    address public miningController;
    BlocksToken public blocks;
    IV2BlocksPair public pair;

    bool public bunIsToken0;

    struct Observation {
        uint256 timestamp;
        uint256 cumulative;
    }

    struct ZapQuote {
        uint256 bunToSwap;
        uint256 blocksOut;
        uint256 expectedLP;
    }

    Observation public previousObservation;
    Observation public latestObservation;

    error Unauthorized();
    error InvalidConfiguration();
    error AlreadyInitialized();
    error NotInitialized();
    error PairNotEmpty();
    error InvalidQuote();
    error UnexpectedBalance();
    error InsufficientLiquidity();
    error DepositTooLarge();
    error OracleUnavailable();
    error ObservationTooSoon();
    error SpotDeviation();
    error RatioMismatch();

    event PoolInitialized(
        address indexed controller,
        address indexed pair,
        address indexed lpLock,
        uint256 bunSeed,
        uint256 blocksSeed,
        uint256 lpLocked
    );
    event ObservationUpdated(uint256 timestamp, uint256 cumulative);
    event LiquidityLocked(
        uint256 bunAmount, uint256 bunSwapped, uint256 blocksSwapped, uint256 lpLocked
    );

    constructor(IERC20 bun, IV2BlocksFactory factory, address bootstrapper) {
        if (
            address(bun).code.length == 0 ||
            address(factory).code.length == 0 ||
            bootstrapper == address(0)
        ) revert InvalidConfiguration();

        BUN = bun;
        FACTORY = factory;
        BOOTSTRAPPER = bootstrapper;
        LP_LOCK = address(new BlocksPermanentLpLock());
    }

    /// @notice One-time binding and seeding, with initial LP locked permanently.
    /// BUN is paid by the bootstrapper; the 100,000 BLOCKS seed must already
    /// have been minted to this adapter by the controller's token constructor.
    function initializeAndSeed(address controller, uint256 bunSeed) external nonReentrant {
        if (msg.sender != BOOTSTRAPPER) revert Unauthorized();
        if (miningController != address(0)) revert AlreadyInitialized();
        if (controller.code.length == 0 || bunSeed == 0 || bunSeed > type(uint112).max) {
            revert InvalidConfiguration();
        }

        IBlocksLiquidityController c = IBlocksLiquidityController(controller);
        BlocksToken t = c.token();
        if (
            address(c.BUN()) != address(BUN) ||
            address(c.LIQUIDITY()) != address(this) ||
            t.MINING_CONTROLLER() != controller
        ) revert InvalidConfiguration();

        address p = FACTORY.getPair(address(BUN), address(t));
        if (p == address(0)) p = FACTORY.createPair(address(BUN), address(t));
        IV2BlocksPair v2 = IV2BlocksPair(p);
        bool first = v2.token0() == address(BUN);

        if (
            v2.factory() != address(FACTORY) ||
            (first ? v2.token1() != address(t) :
                v2.token0() != address(t) || v2.token1() != address(BUN))
        ) revert InvalidConfiguration();

        (uint112 r0, uint112 r1,) = v2.getReserves();
        if (
            r0 != 0 || r1 != 0 || v2.totalSupply() != 0 ||
            BUN.balanceOf(p) != 0 || t.balanceOf(p) != 0
        ) revert PairNotEmpty();

        uint256 blocksSeed = t.INITIAL_LIQUIDITY();
        if (t.balanceOf(address(this)) < blocksSeed) revert UnexpectedBalance();

        miningController = controller;
        blocks = t;
        pair = v2;
        bunIsToken0 = first;

        BUN.safeTransferFrom(msg.sender, p, bunSeed);
        IERC20(address(t)).safeTransfer(p, blocksSeed);
        if (BUN.balanceOf(p) != bunSeed || t.balanceOf(p) != blocksSeed) {
            revert UnexpectedBalance();
        }

        uint256 lpLocked = _mintAndVerifyLock();
        _verifyReserves(bunSeed, blocksSeed);

        latestObservation = Observation(block.timestamp, _currentCumulative());
        emit ObservationUpdated(latestObservation.timestamp, latestObservation.cumulative);
        emit PoolInitialized(controller, p, LP_LOCK, bunSeed, blocksSeed, lpLocked);
    }

    function reserves() public view returns (uint256 reserveBun, uint256 reserveBlocks) {
        if (address(pair) == address(0)) revert NotInitialized();
        (uint112 r0, uint112 r1,) = pair.getReserves();
        return bunIsToken0 ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
    }

    /// @notice Permissionless observation maintenance; no arbitrary price inputs.
    function poke() external nonReentrant {
        if (address(pair) == address(0)) revert NotInitialized();
        if (block.timestamp - latestObservation.timestamp < MIN_TWAP_WINDOW) {
            revert ObservationTooSoon();
        }
        previousObservation = latestObservation;
        latestObservation = Observation(block.timestamp, _currentCumulative());
        emit ObservationUpdated(latestObservation.timestamp, latestObservation.cumulative);
    }

    function _spot(uint256 reserveBun, uint256 reserveBlocks) private pure returns (uint256) {
        if (reserveBun == 0 || reserveBlocks == 0) revert InsufficientLiquidity();
        return (reserveBlocks << 112) / reserveBun;
    }

    /// @dev Counterfactual v2 cumulative price, including deliberate wrapping
    /// of the pair's uint32 timestamps and uint256 cumulative price.
    function _currentCumulative() private view returns (uint256 cumulative) {
        (uint112 r0, uint112 r1, uint32 pairTimestamp) = pair.getReserves();
        uint256 rBun = bunIsToken0 ? r0 : r1;
        uint256 rBlocks = bunIsToken0 ? r1 : r0;
        cumulative = bunIsToken0 ? pair.price0CumulativeLast() : pair.price1CumulativeLast();
        unchecked {
            uint32 elapsed = uint32(block.timestamp) - pairTimestamp;
            if (elapsed != 0) cumulative += _spot(rBun, rBlocks) * elapsed;
        }
    }

    function _usable(Observation memory o) private view returns (bool) {
        if (o.timestamp == 0 || block.timestamp < o.timestamp) return false;
        uint256 age = block.timestamp - o.timestamp;
        return age >= MIN_TWAP_WINDOW && age <= MAX_TWAP_WINDOW;
    }

    /// @notice Use the newest sufficiently old anchor, or the previous one.
    /// Purchases fail closed if observations are stale or not yet mature.
    function twap() public view returns (uint256 average) {
        if (address(pair) == address(0)) revert NotInitialized();
        Observation memory o = latestObservation;
        if (!_usable(o)) o = previousObservation;
        if (!_usable(o)) revert OracleUnavailable();

        uint256 current = _currentCumulative();
        unchecked { average = (current - o.cumulative) / (block.timestamp - o.timestamp); }
        if (average == 0) revert OracleUnavailable();
    }

    function _checkSpot(uint256 reserveBun, uint256 reserveBlocks) private view {
        uint256 spot = _spot(reserveBun, reserveBlocks);
        uint256 average = twap();
        uint256 diff = spot > average ? spot - average : average - spot;
        if (diff > Math.mulDiv(average, MAX_SPOT_DEVIATION_BPS, BPS)) revert SpotDeviation();
    }

    /// @notice Optimal one-sided deposit split for a 997/1000 v2 swap.
    function _quote(uint256 amount, uint256 rBun, uint256 rBlocks)
        private view returns (ZapQuote memory q)
    {
        if (rBun == 0 || rBlocks == 0 || amount == 0) revert InsufficientLiquidity();
        if (
            amount > Math.mulDiv(rBun, MAX_DEPOSIT_BPS, BPS) ||
            amount > uint256(type(uint112).max) - rBun
        ) revert DepositTooLarge();

        // rBun and amount are uint112-bounded; this radicand fits uint256.
        uint256 root = Math.sqrt(rBun * (amount * 3988000 + rBun * 3988009));
        q.bunToSwap = (root - rBun * 1997) / 1994;
        if (q.bunToSwap == 0 || q.bunToSwap >= amount) revert InsufficientLiquidity();

        uint256 inputWithFee = q.bunToSwap * 997;
        q.blocksOut = Math.mulDiv(inputWithFee, rBlocks, rBun * 1000 + inputWithFee);
        if (q.blocksOut == 0 || q.blocksOut >= rBlocks) revert InsufficientLiquidity();

        uint256 postBun = rBun + q.bunToSwap;
        uint256 postBlocks = rBlocks - q.blocksOut;
        uint256 remainingBun = amount - q.bunToSwap;

        // Both sides must match the post-swap reserve ratio, except tiny
        // unavoidable integer-rounding dust; all inputs remain in the pool.
        uint256 left = remainingBun * postBlocks;
        uint256 right = q.blocksOut * postBun;
        uint256 diff = left > right ? left - right : right - left;
        uint256 larger = left > right ? left : right;
        if (diff > Math.mulDiv(larger, MAX_RATIO_DUST_BPS, BPS)) revert RatioMismatch();

        uint256 supply = pair.totalSupply();
        q.expectedLP = Math.min(
            Math.mulDiv(remainingBun, supply, postBun),
            Math.mulDiv(q.blocksOut, supply, postBlocks)
        );
        if (q.expectedLP == 0) revert InsufficientLiquidity();
    }

    /// @notice Read-only quote for the frontend's minimum output and LP checks.
    function quote(uint256 bunAmount) external view returns (ZapQuote memory) {
        (uint256 rBun, uint256 rBlocks) = reserves();
        _checkSpot(rBun, rBlocks);
        return _quote(bunAmount, rBun, rBlocks);
    }

    function _mintAndVerifyLock() private returns (uint256 lpTokens) {
        uint256 beforeLP = pair.balanceOf(LP_LOCK);
        lpTokens = pair.mint(LP_LOCK);
        if (lpTokens == 0 || pair.balanceOf(LP_LOCK) != beforeLP + lpTokens) {
            revert InsufficientLiquidity();
        }
    }

    function _verifyReserves(uint256 expectedBun, uint256 expectedBlocks) private view {
        (uint256 rBun, uint256 rBlocks) = reserves();
        if (
            rBun != expectedBun || rBlocks != expectedBlocks ||
            BUN.balanceOf(address(pair)) != expectedBun ||
            blocks.balanceOf(address(pair)) != expectedBlocks
        ) revert UnexpectedBalance();
    }

    /// @dev Reconcile direct token donations before quoting. The TWAP check
    /// still applies after this reconciliation, so a large price movement fails closed.
    function _syncIfNeeded() private {
        (uint256 rBun, uint256 rBlocks) = reserves();
        if (BUN.balanceOf(address(pair)) != rBun || blocks.balanceOf(address(pair)) != rBlocks) {
            pair.sync();
        }
    }

    function addLiquidity(uint256 bunAmount, uint256 minBlocksOut, uint256 minLiquidity, uint256 deadline)
        external override nonReentrant returns (uint256 lpTokens)
    {
        if (miningController == address(0)) revert NotInitialized();
        if (msg.sender != miningController) revert Unauthorized();
        if (minBlocksOut == 0 || minLiquidity == 0 || deadline < block.timestamp) {
            revert InvalidQuote();
        }

        _syncIfNeeded();
        (uint256 rBun, uint256 rBlocks) = reserves();
        _checkSpot(rBun, rBlocks);
        ZapQuote memory q = _quote(bunAmount, rBun, rBlocks);
        if (q.blocksOut < minBlocksOut) revert InvalidQuote();

        if (block.timestamp - latestObservation.timestamp >= MIN_TWAP_WINDOW) {
            previousObservation = latestObservation;
            latestObservation = Observation(block.timestamp, _currentCumulative());
            emit ObservationUpdated(latestObservation.timestamp, latestObservation.cumulative);
        }

        lpTokens = _executeZap(bunAmount, rBun, rBlocks, q);
        if (lpTokens < minLiquidity || lpTokens < q.expectedLP) revert InsufficientLiquidity();

        emit LiquidityLocked(bunAmount, q.bunToSwap, q.blocksOut, lpTokens);
    }

    /// @dev Direct canonical-pair integration avoids allowing a replaceable
    /// router or arbitrary token path. Any failed reconciliation rolls back.
    function _executeZap(uint256 bunAmount, uint256 rBun, uint256 rBlocks, ZapQuote memory q)
        private returns (uint256 lpTokens)
    {
        address p = address(pair);
        uint256 beforeBun = BUN.balanceOf(address(this));
        uint256 beforeBlocks = blocks.balanceOf(address(this));

        BUN.safeTransferFrom(msg.sender, address(this), bunAmount);
        if (BUN.balanceOf(address(this)) != beforeBun + bunAmount) revert UnexpectedBalance();

        BUN.safeTransfer(p, q.bunToSwap);
        if (BUN.balanceOf(p) != rBun + q.bunToSwap) revert UnexpectedBalance();

        if (bunIsToken0) pair.swap(0, q.blocksOut, address(this), "");
        else pair.swap(q.blocksOut, 0, address(this), "");

        if (blocks.balanceOf(address(this)) != beforeBlocks + q.blocksOut) {
            revert UnexpectedBalance();
        }
        _verifyReserves(rBun + q.bunToSwap, rBlocks - q.blocksOut);

        BUN.safeTransfer(p, bunAmount - q.bunToSwap);
        IERC20(address(blocks)).safeTransfer(p, q.blocksOut);
        lpTokens = _mintAndVerifyLock();

        // All 95 BUN per miner enter the designated pair. BLOCKS bought
        // during the internal swap are returned completely to that pair.
        _verifyReserves(rBun + bunAmount, rBlocks);
        if (
            BUN.balanceOf(address(this)) != beforeBun ||
            blocks.balanceOf(address(this)) != beforeBlocks
        ) revert UnexpectedBalance();
    }
}
