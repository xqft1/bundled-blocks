// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BLS} from "../lib/bls-solidity/src/libraries/BLS.sol";
import {IBlocksBeacon} from "./BlocksMiningLazy.sol";

/// @notice Read-only proof verification against the permanently pinned drand
/// League of Entropy evmnet public key and BN254 signature scheme.
/// @dev BLS dependency pinned to randa-mu/bls-solidity commit
/// 11af179a8287d978659aae07adb66aa60f64b8a6. This implementation needs independent
/// cryptographic review before production; no owner, updater, or random-word setter.
contract BlocksDrandVerifier is IBlocksBeacon {
    bytes32 public constant BEACON_CHAIN_HASH =
        0x04f1e9062b8a81f848fded9c12306733282b2727ecced50032187751166ec8c3;
    uint256 public constant BEACON_GENESIS = 1727521075;
    uint256 public constant BEACON_PERIOD = 3 seconds;

    string public constant DST = "BLS_SIG_BN254G1_XMD:KECCAK-256_SVDW_RO_NUL_";

    // BN254 base field, not the distinct scalar field.
    uint256 private constant FIELD =
        21888242871839275222246405745257275088696311157297823662689037894645226208583;

    error InvalidRound();
    error InvalidProofLength();
    error InvalidSignature();

    /// @dev Upstream evmnet verifier ordering: Fp2 real limb, imaginary limb.
    /// The API serializes the imaginary limb before the real limb.
    function publicKey() public pure returns (BLS.PointG2 memory) {
        return BLS.PointG2(
            [
                0x557ec32c2ad488e4d4f6008f89a346f18492092ccc0d594610de2732c8b808f,
                0x7e1d1d335df83fa98462005690372c643340060d205306a9aa8106b6bd0b382
            ],
            [
                0x297d3a4f9749b33eb2d904c9d9ebf17224150ddd7abd7567a9bec6c74480ee0b,
                0x95685ae3a85ba243747b1b2f426049010f6b73a0cf1d389351d5aaaa1047f6
            ]
        );
    }

    /// @notice Verify a 64-byte canonical G1 signature for exactly beaconRound.
    /// A valid proof yields the standard drand SHA-256 signature randomness.
    function verify(uint64 beaconRound, bytes calldata signature)
        external view override returns (bytes32 randomness)
    {
        if (beaconRound == 0) revert InvalidRound();
        if (signature.length != 64) revert InvalidProofLength();

        // Reject noncanonical encodings, the point at infinity, and off-curve
        // inputs before invoking the pairing verifier.
        (uint256 x, uint256 y) = abi.decode(signature, (uint256, uint256));
        if (x >= FIELD || y >= FIELD || (x == 0 && y == 0)) revert InvalidSignature();
        if (mulmod(y, y, FIELD) != addmod(mulmod(mulmod(x, x, FIELD), x, FIELD), 3, FIELD)) {
            revert InvalidSignature();
        }

        // Exactly the upstream evmnet message format: Keccak-256 of the
        // 8-byte big-endian uint64 round, hashed to G1 using the pinned DST.
        (bool callSuccess, bool pairingSuccess) = BLS.verifySingle(
            BLS.g1Unmarshal(signature),
            publicKey(),
            BLS.hashToPoint(bytes(DST), abi.encodePacked(keccak256(abi.encodePacked(beaconRound))))
        );
        if (!callSuccess || !pairingSuccess) revert InvalidSignature();

        return sha256(signature);
    }
}
