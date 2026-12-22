// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;
import {Test} from "forge-std/Test.sol";
/// @dev encodeRow (UseHint and w1Encode) against FIPS 204, on every residue modulo q.
abstract contract RowBase is Test {
    uint256 constant Q = 8380417;
    // FIPS 204 Algorithms 36, 37 and 40, written directly
    function w1(uint256 r, bool hint) internal pure returns (uint256 r1) { unchecked {
        uint256 r0 = r % 190464; bool pos; uint256 d;
        if (r0 > 95232) { d = r - r0 + 190464; } else { d = r - r0; pos = r0 > 0; }
        if (d == Q - 1) { r1 = 0; pos = pos && r0 > 1; } else r1 = d / 190464;
        if (hint) r1 = pos ? (r1 + 1) % 44 : (r1 + 43) % 44;
    } }
    function row(address h, uint256 s, uint256 m, uint256 n, bytes memory hints) internal view returns (bytes memory o) {
        bool ok; (ok, o) = h.staticcall(abi.encodePacked(s, m, n, hints)); require(ok && o.length == 800);
    }
    function got(bytes memory o, uint256 i) internal pure returns (uint256 v) { unchecked {
        uint256 bit_ = i * 6; uint256 l = bit_ / 64; uint256 a; uint256 b;
        assembly { a := mload(add(o, add(32, shl(5, l)))) if lt(l, 23) { b := mload(add(o, add(64, shl(5, l)))) } }
        v = ((a | (b << 64)) >> (bit_ % 64)) & 63;
    } }
    function plain(uint256 a, uint256 b) internal {
        address h = vm.deployCode("RowHarness.sol:RowHarness"); bytes memory none = new bytes(80);
        for (uint256 s = a; s < b; s += 256) {
            bytes memory o = row(h, s, (s >> 8) % 97, 0, none);
            for (uint256 i; i < 256; ++i) if (got(o, i) != w1((s + i) % Q, false)) revert("mismatch");
        }
    }
}
contract FastRowATest is RowBase { function test_All() public { plain(0, 2097152); } }
contract FastRowBTest is RowBase { function test_All() public { plain(2097152, 4194304); } }
contract FastRowCTest is RowBase { function test_All() public { plain(4194304, 6291456); } }
contract FastRowDTest is RowBase { function test_All() public { plain(6291456, Q); } }
contract FastRowHintsTest is RowBase {
    function test_HintBoundaries() public {
        address h = vm.deployCode("RowHarness.sol:RowHarness"); bytes memory hs = new bytes(80); for (uint256 i; i < 80; ++i) hs[i] = bytes1(uint8(i * 3));
        for (uint256 a; a <= 88; ++a) for (uint256 off; off < 3; ++off) {
            uint256 s = (a * 95232 + Q - 120 + off) % Q; bytes memory o = row(h, s, a % 97, 80, hs);
            for (uint256 i; i < 256; ++i) assertEq(got(o, i), w1((s + i) % Q, i % 3 == 0 && i < 240));
        }
    }
    function test_HintOrder() public {
        address h = vm.deployCode("RowHarness.sol:RowHarness"); bytes memory hs = new bytes(80);
        uint8[2][4] memory c = [[5, 5], [6, 5], [0, 0], [255, 254]];
        for (uint256 i; i < 4; ++i) { hs[0] = bytes1(c[i][0]); hs[1] = bytes1(c[i][1]); bytes memory o = row(h, 0, 0, 2, hs); assertEq(uint256(bytes32(this.tail(o))), 81); }
        hs[0] = 0; hs[1] = 0xff; assertEq(uint256(bytes32(this.tail(row(h, 0, 0, 2, hs)))), 2);
        assertEq(uint256(bytes32(this.tail(row(h, 0, 0, 81, hs)))), 81);
    }
    function tail(bytes calldata o) external pure returns (bytes calldata) { return o[768:800]; }
}
