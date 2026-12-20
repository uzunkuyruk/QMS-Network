// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {KeccakF1600} from "./KeccakF1600.sol";

/// @title Shake
/// @notice SHAKE128 / SHAKE256 extendable-output functions (FIPS 202) for the EVM.
/// @dev A sponge context is 50 memory words: 25 lanes of state followed by 25 words of
///      scratch space for the permutation. Lanes hold little-endian 64-bit values, as in
///      FIPS 202; byte order conversion happens when absorbing and squeezing.
library Shake {
    uint256 internal constant RATE128 = 168;
    uint256 internal constant RATE256 = 136;
    uint256 private constant CTX_BYTES = 1600; // 50 words

    /// @notice Allocates a zeroed sponge context.
    function init() internal pure returns (uint256 ctx) {
        assembly ("memory-safe") {
            ctx := mload(0x40)
            calldatacopy(ctx, calldatasize(), CTX_BYTES) // zero fill
            mstore(0x40, add(ctx, CTX_BYTES))
        }
    }

    /// @notice Absorbs `len` bytes at memory pointer `data`, pads (SHAKE domain 0x1F) and
    ///         permutes. After this call the first output block can be squeezed.
    function absorb(uint256 ctx, uint256 rate, uint256 data, uint256 len) internal pure {
        uint256 off;
        while (len - off >= rate) {
            _xorBlock(ctx, data + off, rate);
            KeccakF1600.permute(ctx, ctx + 800);
            unchecked {
                off += rate;
            }
        }
        // Final, padded block built in scratch memory past the free memory pointer.
        uint256 tmp;
        uint256 rem = len - off;
        assembly ("memory-safe") {
            tmp := mload(0x40)
            calldatacopy(tmp, calldatasize(), add(rate, 32))
            mcopy(tmp, add(data, off), rem)
            mstore8(add(tmp, rem), 0x1f)
            let lastPtr := add(tmp, sub(rate, 1))
            mstore8(lastPtr, or(byte(0, mload(lastPtr)), 0x80))
        }
        _xorBlock(ctx, tmp, rate);
        KeccakF1600.permute(ctx, ctx + 800);
    }

    /// @notice Writes the current `rate`-byte output block to `out`. Writes up to 24 bytes
    ///         past `out + rate`; callers must reserve that slack.
    function squeezeBlock(uint256 ctx, uint256 rate, uint256 out) internal pure {
        assembly ("memory-safe") {
            for { let i := 0 } lt(i, rate) { i := add(i, 8) } {
                let v := mload(add(ctx, shl(2, i))) // lane i/8 sits at ctx + 32 * (i / 8)
                // little-endian lane -> 8 output bytes
                v := or(shl(8, and(v, 0x00ff00ff00ff00ff)), and(shr(8, v), 0x00ff00ff00ff00ff))
                v := or(shl(16, and(v, 0x0000ffff0000ffff)), and(shr(16, v), 0x0000ffff0000ffff))
                v := and(or(shl(32, v), shr(32, v)), 0xffffffffffffffff)
                mstore(add(out, i), shl(192, v))
            }
        }
    }

    /// @notice Permutes the state to produce the next output block.
    function next(uint256 ctx) internal pure {
        KeccakF1600.permute(ctx, ctx + 800);
    }

    /// @notice One-shot SHAKE over a byte string.
    function hash(bytes memory input, uint256 rate, uint256 outLen) internal pure returns (bytes memory out) {
        uint256 ctx = init();
        uint256 inPtr;
        assembly ("memory-safe") {
            inPtr := add(input, 32)
        }
        absorb(ctx, rate, inPtr, input.length);
        uint256 blocks = (outLen + rate - 1) / rate;
        out = new bytes(blocks * rate + 32);
        uint256 outPtr;
        assembly ("memory-safe") {
            outPtr := add(out, 32)
        }
        for (uint256 i; i < blocks; ++i) {
            if (i > 0) next(ctx);
            squeezeBlock(ctx, rate, outPtr + i * rate);
        }
        assembly ("memory-safe") {
            mstore(out, outLen)
        }
    }

    function shake128(bytes memory input, uint256 outLen) internal pure returns (bytes memory) {
        return hash(input, RATE128, outLen);
    }

    function shake256(bytes memory input, uint256 outLen) internal pure returns (bytes memory) {
        return hash(input, RATE256, outLen);
    }

    /// @dev XORs `rate` bytes at `p` into the state, as little-endian 64-bit lanes.
    function _xorBlock(uint256 ctx, uint256 p, uint256 rate) private pure {
        assembly ("memory-safe") {
            for { let i := 0 } lt(i, rate) { i := add(i, 8) } {
                let v := shr(192, mload(add(p, i)))
                v := or(shl(8, and(v, 0x00ff00ff00ff00ff)), and(shr(8, v), 0x00ff00ff00ff00ff))
                v := or(shl(16, and(v, 0x0000ffff0000ffff)), and(shr(16, v), 0x0000ffff0000ffff))
                v := and(or(shl(32, v), shr(32, v)), 0xffffffffffffffff)
                let lanePtr := add(ctx, shl(2, i))
                mstore(lanePtr, xor(mload(lanePtr), v))
            }
        }
    }
}
