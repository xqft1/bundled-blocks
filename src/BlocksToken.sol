// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";
import {ERC20Capped} from "openzeppelin-contracts/contracts/token/ERC20/extensions/ERC20Capped.sol";

/// @notice Fixed-rule BLOCKS issuance. The mining controller must verify the winner
/// and credit the vesting vault atomically when it calls mintMiningReward.
contract BlocksToken is ERC20Capped {
    uint256 public constant MAX_SUPPLY = 20_999_999 ether;
    uint256 public constant INITIAL_LIQUIDITY = 100_000 ether;
    uint256 public constant MINING_BUDGET = MAX_SUPPLY - INITIAL_LIQUIDITY;
    uint256 public constant ROUND_INTERVAL = 1 hours;
    uint256 public constant ROUNDS_PER_ERA = (365 days / 4) / ROUND_INTERVAL;

    address public immutable MINING_CONTROLLER;
    address public immutable VESTING_VAULT;
    uint256 public immutable MINING_START;

    uint256 public miningMinted;
    mapping(uint256 => bool) public roundMinted;

    error InvalidConfiguration();
    error Unauthorized();
    error RoundNotComplete();
    error RoundAlreadyMinted();
    error NoReward();
    error MiningBudgetExceeded();

    event MiningRewardMinted(uint256 indexed roundId, uint256 amount);

    constructor(
        address miningController,
        address vestingVault,
        address liquidityBootstrap,
        uint256 miningStart
    ) ERC20("Bundled Blocks", "BLOCKS") ERC20Capped(MAX_SUPPLY) {
        if (
            miningController == address(0) ||
            vestingVault == address(0) ||
            liquidityBootstrap == address(0) ||
            miningController == vestingVault ||
            miningController == liquidityBootstrap ||
            vestingVault == liquidityBootstrap ||
            miningStart < block.timestamp
        ) revert InvalidConfiguration();

        MINING_CONTROLLER = miningController;
        VESTING_VAULT = vestingVault;
        MINING_START = miningStart;

        // Fixed, one-time allocation. The deployment must direct this to a
        // dedicated bootstrap address for seeding the permanent liquidity pool.
        _mint(liquidityBootstrap, INITIAL_LIQUIDITY);
    }

    /// @notice Zero-indexed rounds; each quarterly era has 2,190 rounds.
    /// @dev Era n gets at most MINING_BUDGET / 2^(n+1), rounded down.
    function rewardForRound(uint256 roundId) public pure returns (uint256) {
        uint256 era = roundId / ROUNDS_PER_ERA;
        if (era >= 255) return 0;
        return (MINING_BUDGET >> (era + 1)) / ROUNDS_PER_ERA;
    }

    /// @notice Only the permanent mining controller can mint a completed round.
    /// Rewards can only go to the permanent vesting vault.
    function mintMiningReward(uint256 roundId) external returns (uint256 amount) {
        if (msg.sender != MINING_CONTROLLER) revert Unauthorized();
        if (
            block.timestamp < MINING_START ||
            roundId >= (block.timestamp - MINING_START) / ROUND_INTERVAL
        ) revert RoundNotComplete();
        if (roundMinted[roundId]) revert RoundAlreadyMinted();

        amount = rewardForRound(roundId);
        if (amount == 0) revert NoReward();
        if (miningMinted + amount > MINING_BUDGET) revert MiningBudgetExceeded();

        roundMinted[roundId] = true;
        miningMinted += amount;
        _mint(VESTING_VAULT, amount);

        emit MiningRewardMinted(roundId, amount);
    }
}
