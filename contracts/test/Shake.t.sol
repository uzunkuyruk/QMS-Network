// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {Shake} from "../src/crypto/Shake.sol";
import {KeccakF1600} from "../src/crypto/KeccakF1600.sol";

contract ShakeHarness {
    function shake128(bytes memory input, uint256 outLen) external pure returns (bytes memory) {
        return Shake.shake128(input, outLen);
    }

    function shake256(bytes memory input, uint256 outLen) external pure returns (bytes memory) {
        return Shake.shake256(input, outLen);
    }

    /// Keccak-256 built from the raw permutation, with Keccak padding (0x01) instead of
    /// SHAKE padding. Must equal the EVM's KECCAK256 opcode.
    function keccak256ViaPermutation(bytes memory input) external pure returns (bytes32 out) {
        uint256 ctx = Shake.init();
        uint256 rate = 136;
        uint256 len = input.length;
        uint256 off;
        uint256 data;
        assembly {
            data := add(input, 32)
        }
        while (len - off >= rate) {
            _xor(ctx, data + off, rate);
            KeccakF1600.permute(ctx, ctx + 800);
            off += rate;
        }
        uint256 tmp;
        uint256 rem = len - off;
        assembly {
            tmp := mload(0x40)
            calldatacopy(tmp, calldatasize(), 200)
            mcopy(tmp, add(data, off), rem)
            mstore8(add(tmp, rem), 0x01)
            let lastPtr := add(tmp, 135)
            mstore8(lastPtr, or(byte(0, mload(lastPtr)), 0x80))
        }
        _xor(ctx, tmp, rate);
        KeccakF1600.permute(ctx, ctx + 800);
        bytes memory o = new bytes(200);
        uint256 optr;
        assembly {
            optr := add(o, 32)
        }
        Shake.squeezeBlock(ctx, rate, optr);
        assembly {
            out := mload(optr)
        }
    }

    function _xor(uint256 ctx, uint256 p, uint256 rate) private pure {
        assembly {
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

contract ShakeTest is Test {
    ShakeHarness internal h;

    function setUp() public {
        h = new ShakeHarness();
    }

    function test_KeccakPermutationMatchesOpcode() public view {
        bytes[5] memory inputs = [bytes(""), bytes("abc"), new bytes(135), new bytes(136), new bytes(300)];
        for (uint256 i; i < inputs.length; ++i) {
            assertEq(h.keccak256ViaPermutation(inputs[i]), keccak256(inputs[i]));
        }
    }

    function testFuzz_KeccakPermutationMatchesOpcode(bytes calldata input) public view {
        assertEq(h.keccak256ViaPermutation(input), keccak256(input));
    }

    function test_Shake128Vectors() public view {
        string memory json = vm.readFile("test/vectors/shake.json");
        for (uint256 i; i < 11; ++i) {
            string memory key = string.concat(".s128[", vm.toString(i), "]");
            bytes memory input = vm.parseJsonBytes(json, string.concat(key, ".input"));
            bytes memory expected = vm.parseJsonBytes(json, string.concat(key, ".out"));
            assertEq(h.shake128(input, expected.length), expected, "shake128");
        }
    }

    function test_Shake256Vectors() public view {
        string memory json = vm.readFile("test/vectors/shake.json");
        for (uint256 i; i < 11; ++i) {
            string memory key = string.concat(".s256[", vm.toString(i), "]");
            bytes memory input = vm.parseJsonBytes(json, string.concat(key, ".input"));
            bytes memory expected = vm.parseJsonBytes(json, string.concat(key, ".out"));
            assertEq(h.shake256(input, expected.length), expected, "shake256");
        }
    }
}
