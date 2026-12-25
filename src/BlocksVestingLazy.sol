// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol";
import {BlocksToken} from "./BlocksToken.sol";

/// @notice Claim-on-demand vesting. The start is the original scheduled round end,
/// not the later proof submission timestamp. There are no revocation or rescue roles.
contract BlocksVestingLazy is ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant VESTING_DURATION = 30 days;
    uint256 public constant MAX_CLAIM_BATCH = 50;

    address public immutable MINING_CONTROLLER;
    BlocksToken public token;

    struct Reward {
        address beneficiary;
        uint256 start;
        uint256 amount;
        uint256 claimed;
    }

    mapping(uint256 => Reward) public rewards;
    uint256 public totalAwarded;
    uint256 public totalClaimed;

    error InvalidConfiguration();
    error Unauthorized();
    error AlreadyInitialized();
    error NotInitialized();
    error InvalidBeneficiary();
    error RewardAlreadyRecorded();
    error RewardNotMinted();
    error FundingMismatch();
    error InvalidBatch();
    error NothingToClaim();

    event TokenInitialized(address indexed token);
    event RewardRecorded(
        uint256 indexed roundId, address indexed beneficiary, uint256 amount, uint256 start
    );
    event RewardClaimed(uint256 indexed roundId, address indexed beneficiary, uint256 amount);

    constructor(address controller) {
        if (controller == address(0)) revert InvalidConfiguration();
        MINING_CONTROLLER = controller;
    }

    modifier onlyMiningController() {
        if (msg.sender != MINING_CONTROLLER) revert Unauthorized();
        _;
    }

    function initializeToken(BlocksToken token_) external onlyMiningController {
        if (address(token) != address(0)) revert AlreadyInitialized();
        if (
            address(token_) == address(0) ||
            address(token_).code.length == 0 ||
            token_.MINING_CONTROLLER() != MINING_CONTROLLER ||
            token_.VESTING_VAULT() != address(this)
        ) revert InvalidConfiguration();

        token = token_;
        emit TokenInitialized(address(token_));
    }

    /// @notice Register a freshly minted round and immediately pay its already
    /// unlocked portion, directly to the verified beneficiary.
    /// @dev Issuance, registration and first payout must be one transaction.
    function recordAndPay(uint256 roundId, address beneficiary)
        external onlyMiningController nonReentrant returns (uint256 payout)
    {
        BlocksToken t = token;
        if (address(t) == address(0)) revert NotInitialized();
        if (beneficiary == address(0) || beneficiary == address(this)) revert InvalidBeneficiary();
        if (rewards[roundId].beneficiary != address(0)) revert RewardAlreadyRecorded();
        if (!t.roundMinted(roundId)) revert RewardNotMinted();

        uint256 amount = t.rewardForRound(roundId);
        uint256 newAwarded = totalAwarded + amount;
        if (
            amount == 0 ||
            newAwarded != t.miningMinted() ||
            t.balanceOf(address(this)) < newAwarded - totalClaimed
        ) revert FundingMismatch();

        uint256 scheduledStart = t.MINING_START() + (roundId + 1) * t.ROUND_INTERVAL();

        totalAwarded = newAwarded;
        rewards[roundId] = Reward(beneficiary, scheduledStart, amount, 0);
        emit RewardRecorded(roundId, beneficiary, amount, scheduledStart);

        payout = claimable(roundId);
        if (payout != 0) {
            rewards[roundId].claimed = payout;
            totalClaimed += payout;
            emit RewardClaimed(roundId, beneficiary, payout);
            IERC20(address(t)).safeTransfer(beneficiary, payout);
        }
    }

    function vestedAmount(uint256 roundId) public view returns (uint256) {
        Reward storage r = rewards[roundId];
        if (r.beneficiary == address(0) || block.timestamp <= r.start) return 0;

        uint256 elapsed = block.timestamp - r.start;
        if (elapsed >= VESTING_DURATION) return r.amount;
        return (r.amount * elapsed) / VESTING_DURATION;
    }

    function claimable(uint256 roundId) public view returns (uint256) {
        Reward storage r = rewards[roundId];
        uint256 vested = vestedAmount(roundId);
        return vested > r.claimed ? vested - r.claimed : 0;
    }

    /// @notice Claim further unlocked amounts for already registered rewards.
    function claim(uint256[] calldata roundIds) external nonReentrant returns (uint256 payout) {
        BlocksToken t = token;
        if (address(t) == address(0)) revert NotInitialized();
        if (roundIds.length == 0 || roundIds.length > MAX_CLAIM_BATCH) revert InvalidBatch();

        for (uint256 i; i < roundIds.length; ++i) {
            uint256 roundId = roundIds[i];
            Reward storage r = rewards[roundId];
            if (r.beneficiary != msg.sender) revert Unauthorized();

            uint256 amount = claimable(roundId);
            if (amount == 0) continue;

            r.claimed += amount;
            payout += amount;
            emit RewardClaimed(roundId, msg.sender, amount);
        }

        if (payout == 0) revert NothingToClaim();
        totalClaimed += payout;
        IERC20(address(t)).safeTransfer(msg.sender, payout);
    }

    function outstandingRewards() external view returns (uint256) {
        return totalAwarded - totalClaimed;
    }
}
