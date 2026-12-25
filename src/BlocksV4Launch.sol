// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {BlocksToken} from "./BlocksToken.sol";
import {BlocksMiningLazy} from "./BlocksMiningLazy.sol";
import {BlocksDrandVerifier} from "./BlocksDrandVerifier.sol";
import {BlocksV4Liquidity} from "./BlocksV4Liquidity.sol";

/// @notice Atomic contract creation and 5 BUN / 5 BLOCKS V4 pool bootstrap.
/// @dev Developer must approve the adapter for the minted NFT after launch.
/// The exact seed must be approved to the predicted CREATE address beforehand.
/// Stage-one rehearsal, not a production deployment recommendation.
contract BlocksV4Launch {
    using SafeERC20 for IERC20;

    address public constant DEV_WALLET =
        address(bytes20(hex"9a30cf4527d2cc80884405e16337149ab59e3d6e"));
    IERC20 public constant BUN =
        IERC20(address(bytes20(hex"07ebb29a38fbcb41563817e5e19f2cec619c90d2")));
    uint256 public constant SEED = 5 ether;

    BlocksMiningLazy public immutable mining;
    BlocksV4Liquidity public immutable liquidity;
    BlocksDrandVerifier public immutable verifier;
    address public immutable token;
    address public immutable vesting;
    bytes32 public immutable poolId;
    uint256 public immutable positionId;
    uint256 public immutable miningStart;

    error InvalidConfiguration();
    error FundingMismatch();
    error LaunchInvariantFailed();

    event Launched(
        address indexed mining,
        address indexed token,
        uint256 indexed positionId,
        bytes32 poolId,
        uint256 miningStart
    );

    bytes32 public constant VERIFIER_CODEHASH = 0x4a2852a6d411797b0dcede030fc95b5aa8f6c1784181f2ee2ca1cd9122bae7cc;

    constructor(address guardian, uint256 maxBlocksPerBunWad, address verifierAddress) {
        if (verifierAddress.codehash != VERIFIER_CODEHASH) revert InvalidConfiguration();
        if (block.chainid != 4663 || guardian == address(0)
            || address(BUN).code.length == 0) revert InvalidConfiguration();

        uint256 balanceBefore = BUN.balanceOf(address(this));
        BUN.safeTransferFrom(msg.sender, address(this), SEED);
        if (BUN.balanceOf(address(this)) != balanceBefore + SEED) revert FundingMismatch();

        // Gives the developer at least an hour to approve the minted NFT.
        uint256 start = ((block.timestamp + 2 hours - 1) / 1 hours) * 1 hours;

        BlocksDrandVerifier v = BlocksDrandVerifier(verifierAddress);
        BlocksV4Liquidity a = new BlocksV4Liquidity(address(this), DEV_WALLET, maxBlocksPerBunWad);
        BlocksMiningLazy m = new BlocksMiningLazy(BUN, DEV_WALLET, guardian, a, v, address(a), start);

        _verifyConfiguration(m);

        BUN.forceApprove(address(a), SEED);
        a.initializeAndSeed(address(m));
        BUN.forceApprove(address(a), 0);

        if (BUN.balanceOf(address(this)) != balanceBefore) revert FundingMismatch();
        _verifySeed(m, a);

        mining = m;
        liquidity = a;
        verifier = v;
        token = address(m.token());
        vesting = address(m.vesting());
        poolId = a.poolId();
        positionId = a.positionId();
        miningStart = start;

        emit Launched(address(m), token, positionId, poolId, start);
    }

    function _verifyConfiguration(BlocksMiningLazy m) private view {
        BlocksToken t = m.token();
        if (
            m.REVEAL_DELAY() != 97 hours ||
            t.ROUND_INTERVAL() != 1 hours ||
            t.ROUNDS_PER_ERA() != 2_190 ||
            t.MAX_SUPPLY() != 20_999_999 ether ||
            t.INITIAL_LIQUIDITY() != 100_000 ether
        ) revert LaunchInvariantFailed();
    }

    function _verifySeed(BlocksMiningLazy m, BlocksV4Liquidity a) private view {
        if (
            a.miningController() != address(m) ||
            address(a.blocks()) != address(m.token()) ||
            a.LP_OWNER() != DEV_WALLET ||
            a.POSITION_MANAGER().ownerOf(a.positionId()) != DEV_WALLET ||
            a.POSITION_MANAGER().getPositionLiquidity(a.positionId()) == 0 ||
            a.totalBunDeposited() + a.pendingBunDust() != SEED ||
            a.totalBlocksMatched() > 5 ether ||
            a.totalBlocksMatched() + a.MAX_BUN_DUST() < 5 ether ||
            a.matchingReserve() + a.totalBlocksMatched() != m.token().INITIAL_LIQUIDITY() ||
            BUN.allowance(address(this), address(a)) != 0
        ) revert LaunchInvariantFailed();
    }
}
