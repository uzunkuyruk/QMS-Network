// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Shake} from "./Shake.sol";

/// @title MLDSA44
/// @notice On-chain verification of ML-DSA-44 signatures (NIST FIPS 204, security category 2),
///         the post-quantum half of the hybrid signature QMS uses for block finality.
/// @dev Implements ML-DSA.Verify (FIPS 204, Algorithms 3 and 8) for the pure variant with a
///      context string. Polynomials are 256 memory words; coefficients are kept in [0, q).
///      GENERATED from tools/codegen/MLDSA44.sol.tmpl (the NTT constants are injected).
library MLDSA44 {
    uint256 internal constant Q = 8380417;
    uint256 internal constant PK_BYTES = 1312;
    uint256 internal constant SIG_BYTES = 2420;

    /// zetas[m] = 1753^brv8(m) mod q, 3 bytes each, big-endian.
    bytes internal constant ZETAS = hex"000001495e023975673965694f062b53df734fe0334f066b76b1ae360dd528edb0207fe439728370894a0881926d3dc84c729441e0b428a3d266528a4a18a77940340a52ee6b7d814e9f1d1a28772571df1649ee7611bd492bb72af69722d8d536f72a30911e29d13f49267350685f2010a23887f711b2c30603a40e2bed10b72c4a5f351f9d15428cd43177f420e612341c1d1ad87373668149553f3952f662564a65ad05439a1c53aa5f30b622087f383b0e6d2c83da1c496e330e2b1c5b702ee3f1137eb957a9303ac6ef3fd54c4eb2ea503ee17bb1752648b41ef2561d90a245a6d42ae59b52589c6ef1f53f7288175102075d591187ba52aca9773e9e0296d82592ec4cff12404ce84aa5821e54e64f16c11a7e7903978f4e481731b8595884cc1b48275b63d05d787a35225e400c7e6c09d15bd5326bc4d3258ecb2e534c097a6c3b88206d285c2ca4f8337caa14b2a055853628f18655795d4af670234a8675e82678de6605528c7adf590f6e175bf3da459b7e628b345dbecb1a9e7b0006d96257c5574b3c69a8ef28983864b5fe7ef8f52a4e78120a230154a809b7ff435e87437ff85cd5b44dc04e4728af7f735d0c8d0d0f66d55a6d8061ab98185d96437f314682986629604bd57928de06465d8d49b0e309b4347c0db35a68b0409ba964d3d521762a658591246e3948c39b7bc7594f5859392db223092312eb67454df230c31c28542413232e7faf802dbfcb022a0b7e832c26587a6b3375095b766be1cc5e061e78e00d628c373da6044ae53c1f1d686330bb7361b85ea06c671ac7201fc65ba4ff60d77208f2016de024080e6d56038e6956881e6d3e2603bd6a9dfa07c0176dbfd474d0bd63e1e35195737ab60d2867ba2decd458018c3f4cf50b7009427e233cbd372733336739571a4b5d1969261ef20611c14e4c76c83cf42f7fb19a6af66c2e16693352d6034760085260741e782f63166f0a1107c0f1776d0b0d1ff03458240223d468c5595e88852faa3223fc655e694251e0ed65adb32ca5e679e1fe7b406435e1dd433aac464ade1cfe1473f1ce10170e74b6d7";

    /// @notice ML-DSA.Verify(pk, M, sig, ctx) for the pure (non pre-hash) variant.
    function verify(bytes memory pk, bytes memory message, bytes memory ctx, bytes memory sig)
        internal
        pure
        returns (bool)
    {
        if (pk.length != PK_BYTES || sig.length != SIG_BYTES || ctx.length > 255) return false;
        bytes memory tr = Shake.shake256(pk, 64);
        // M' = 0x00 || len(ctx) || ctx || M ; mu = H(tr || M', 64)
        bytes memory mu = Shake.shake256(abi.encodePacked(tr, uint8(0), uint8(ctx.length), ctx, message), 64);
        return verifyMu(pk, mu, sig);
    }

    /// @notice ML-DSA.Verify_internal with a precomputed message representative mu.
    function verifyMu(bytes memory pk, bytes memory mu, bytes memory sig) internal pure returns (bool) {
        if (pk.length != PK_BYTES || sig.length != SIG_BYTES || mu.length != 64) return false;
        uint256 pkPtr;
        assembly ("memory-safe") {
            pkPtr := add(pk, 32)
        }
        return _core(pkPtr, false, mu, sig);
    }

    /// @notice Size of an expanded key: tr (64) || A^ (16 polys) || NTT(t1 * 2^d) (4 polys),
    ///         every coefficient as 3 big-endian bytes.
    uint256 internal constant EK_BYTES = 64 + 20 * 768;

    /// @notice Expands a public key into the form `verifyExpanded` consumes. This does all the
    ///         key-only work of verification (SHAKE128 matrix sampling, t1 NTT, tr) once.
    /// @dev Run it on-chain when a key is registered and store keccak256(ek): verifiers must
    ///      only accept an `ek` whose hash matches that commitment.
    function expandKey(bytes memory pk) internal pure returns (bytes memory ek) {
        require(pk.length == PK_BYTES, "MLDSA44: pk length");
        ek = new bytes(EK_BYTES);
        uint256 pkPtr;
        uint256 ekPtr;
        assembly ("memory-safe") {
            pkPtr := add(pk, 32)
            ekPtr := add(ek, 32)
        }
        bytes memory tr = Shake.shake256(pk, 64);
        assembly ("memory-safe") {
            mcopy(ekPtr, add(tr, 32), 64)
        }
        uint256 zt = _zetas();
        uint256 a = _alloc(256);
        uint256 ctx = Shake.init();
        uint256 buf = _alloc(8);
        for (uint256 r; r < 4; ++r) {
            for (uint256 s; s < 4; ++s) {
                _rejNttPoly(pkPtr, s, r, a, ctx, buf);
                _pack(a, ekPtr + 64 + (r * 4 + s) * 768);
            }
            _unpackT1(pkPtr, r, a);
            _ntt(a, zt);
            _pack(a, ekPtr + 64 + (16 + r) * 768);
        }
    }

    /// @notice ML-DSA.Verify with an expanded key from `expandKey`. Same result as `verify`
    ///         on the original public key, at a fraction of the gas.
    /// @dev The caller MUST check `ek` against a stored commitment (keccak256 of the output of
    ///      `expandKey`); an arbitrary `ek` is not a public key.
    function verifyExpanded(bytes memory ek, bytes memory message, bytes memory ctx, bytes memory sig)
        internal
        pure
        returns (bool)
    {
        if (ek.length != EK_BYTES || sig.length != SIG_BYTES || ctx.length > 255) return false;
        uint256 ekPtr;
        bytes memory tr = new bytes(64);
        assembly ("memory-safe") {
            ekPtr := add(ek, 32)
            mcopy(add(tr, 32), ekPtr, 64)
        }
        bytes memory mu = Shake.shake256(abi.encodePacked(tr, uint8(0), uint8(ctx.length), ctx, message), 64);
        return _core(ekPtr, true, mu, sig);
    }

    /// @dev Shared body of Verify_internal. `keyPtr` is a raw public key or, when `expanded`,
    ///      an expanded key.
    function _core(uint256 keyPtr, bool expanded, bytes memory mu, bytes memory sig) private pure returns (bool) {
        uint256 sigPtr;
        assembly ("memory-safe") {
            sigPtr := add(sig, 32)
        }

        // 1. Hints. A malformed hint encoding rejects the signature.
        (bool ok, uint256 h) = _unpackHints(sigPtr);
        if (!ok) return false;

        // 2. z, with the norm check ||z||_inf < gamma1 - beta.
        uint256 z = _alloc(1024);
        if (!_unpackZ(sigPtr + 32, z)) return false;

        uint256 zt = _zetas();
        for (uint256 s; s < 4; ++s) {
            _ntt(z + s * 8192, zt);
        }

        // 3. Challenge polynomial c = SampleInBall(c~), in NTT form.
        uint256 c = _sampleInBall(sigPtr);
        _ntt(c, zt);

        // 4. w'_approx = NTT^-1(A * NTT(z) - NTT(c) * NTT(t1 * 2^d)), row by row, then
        //    w1' = UseHint(h, w'_approx), encoded straight into the final hash input.
        bytes memory hashInput = new bytes(64 + 768 + 32);
        uint256 hiPtr;
        assembly ("memory-safe") {
            hiPtr := add(hashInput, 32)
            mcopy(hiPtr, add(mu, 32), 64)
        }
        if (expanded) {
            uint256 w = _alloc(256);
            for (uint256 r; r < 4; ++r) {
                _rowExpanded(keyPtr, r, z, c, w, zt);
                _useHintEncode(w, h + r * 256, hiPtr + 64 + r * 192);
            }
        } else {
            Work memory wk =
                Work({a: _alloc(256), w: _alloc(256), t: _alloc(256), ctx: Shake.init(), buf: _alloc(8), zt: zt});
            for (uint256 r; r < 4; ++r) {
                _row(keyPtr, r, z, c, h + r * 256, hiPtr + 64 + r * 192, wk);
            }
        }

        // 5. c~' = H(mu || w1Encode(w1'), 32) must equal c~.
        assembly ("memory-safe") {
            mstore(hashInput, 832)
        }
        bytes memory cPrime = Shake.shake256(hashInput, 32);
        bytes32 got;
        bytes32 want;
        assembly ("memory-safe") {
            got := mload(add(cPrime, 32))
            want := mload(sigPtr)
        }
        return got == want;
    }

    // ------------------------------------------------------------------ helpers

    /// @dev Scratch buffers shared across rows (keeps the stack shallow).
    struct Work {
        uint256 a;
        uint256 w;
        uint256 t;
        uint256 ctx;
        uint256 buf;
        uint256 zt;
    }

    /// @dev Row r of w'_approx = NTT^-1(sum_s A[r][s] * z^[s] - c^ * NTT(t1[r] * 2^d)),
    ///      then UseHint and w1Encode into `out` (192 bytes).
    function _row(uint256 pkPtr, uint256 r, uint256 z, uint256 c, uint256 hp, uint256 out, Work memory wk)
        private
        pure
    {
        _zero(wk.w, 256);
        for (uint256 s; s < 4; ++s) {
            _rejNttPoly(pkPtr, s, r, wk.a, wk.ctx, wk.buf);
            _mulAcc(wk.w, wk.a, z + s * 8192);
        }
        _unpackT1(pkPtr, r, wk.t);
        _ntt(wk.t, wk.zt);
        _mulSub(wk.w, c, wk.t);
        _invNtt(wk.w, wk.zt);
        _useHintEncode(wk.w, hp, out);
    }

    function _alloc(uint256 words) private pure returns (uint256 p) {
        assembly ("memory-safe") {
            p := mload(0x40)
            calldatacopy(p, calldatasize(), shl(5, words))
            mstore(0x40, add(p, shl(5, words)))
        }
    }

    function _zero(uint256 p, uint256 words) private pure {
        assembly ("memory-safe") {
            calldatacopy(p, calldatasize(), shl(5, words))
        }
    }

    /// @dev Row r of w'_approx from an expanded key: NTT^-1(sum_s A^[r][s] o z^[s] - c^ o t1^[r]).
    function _rowExpanded(uint256 ekPtr, uint256 r, uint256 z, uint256 c, uint256 w, uint256 zt) private pure {
        _zero(w, 256);
        uint256 base = ekPtr + 64;
        for (uint256 s; s < 4; ++s) {
            _mulAccPacked(w, base + (r * 4 + s) * 768, z + s * 8192);
        }
        _mulSubPacked(w, base + (16 + r) * 768, c);
        _invNtt(w, zt);
    }

    /// @dev Writes 256 coefficients (each < 2^24) as 3 big-endian bytes each.
    function _pack(uint256 a, uint256 dst) private pure {
        assembly ("memory-safe") {
            for { let i := 0 } lt(i, 256) { i := add(i, 1) } {
                let v := mload(add(a, shl(5, i)))
                let d := add(dst, mul(i, 3))
                mstore8(d, shr(16, v))
                mstore8(add(d, 1), shr(8, v))
                mstore8(add(d, 2), v)
            }
        }
    }

    /// @dev w += unpack(packed) o b. Integrity of the packed data is checked by the caller
    ///      (hash commitment); any 24-bit value is still reduced correctly by mulmod.
    function _mulAccPacked(uint256 w, uint256 packed, uint256 b) private pure {
        assembly ("memory-safe") {
            for { let i := 0 } lt(i, 256) { i := add(i, 1) } {
                let p := add(w, shl(5, i))
                let a := shr(232, mload(add(packed, mul(i, 3))))
                mstore(p, addmod(mload(p), mulmod(a, mload(add(b, shl(5, i))), 8380417), 8380417))
            }
        }
    }

    /// @dev w -= unpack(packed) o b.
    function _mulSubPacked(uint256 w, uint256 packed, uint256 b) private pure {
        assembly ("memory-safe") {
            for { let i := 0 } lt(i, 256) { i := add(i, 1) } {
                let p := add(w, shl(5, i))
                let a := shr(232, mload(add(packed, mul(i, 3))))
                let prod := mulmod(a, mload(add(b, shl(5, i))), 8380417)
                mstore(p, addmod(mload(p), sub(8380417, prod), 8380417))
            }
        }
    }

    /// @dev Decodes the 256 NTT constants into a 256-word table.
    function _zetas() private pure returns (uint256 zt) {
        bytes memory zb = ZETAS;
        zt = _alloc(256);
        assembly ("memory-safe") {
            let src := add(zb, 32)
            for { let i := 0 } lt(i, 256) { i := add(i, 1) } {
                mstore(add(zt, shl(5, i)), shr(232, mload(add(src, mul(i, 3)))))
            }
        }
    }

    /// @dev HintBitUnpack (FIPS 204, Algorithm 21). Hint flags are returned as 4 x 256 bytes.
    function _unpackHints(uint256 sigPtr) private pure returns (bool ok, uint256 h) {
        h = _alloc(33);
        assembly ("memory-safe") {
            function unpack(y, hp) -> res {
                let idx := 0
                for { let i := 0 } lt(i, 4) { i := add(i, 1) } {
                    let cnt := byte(0, mload(add(y, add(80, i))))
                    if or(lt(cnt, idx), gt(cnt, 80)) { leave }
                    let first := idx
                    for {} lt(idx, cnt) { idx := add(idx, 1) } {
                        let cur := byte(0, mload(add(y, idx)))
                        if gt(idx, first) {
                            if iszero(lt(byte(0, mload(add(y, sub(idx, 1)))), cur)) { leave }
                        }
                        mstore8(add(hp, add(shl(8, i), cur)), 1)
                    }
                }
                for {} lt(idx, 80) { idx := add(idx, 1) } {
                    if byte(0, mload(add(y, idx))) { leave }
                }
                res := 1
            }
            ok := unpack(add(sigPtr, 2336), h)
        }
    }

    /// @dev Unpacks z (4 polynomials, 18-bit coefficients encoded as gamma1 - z) and checks
    ///      ||z||_inf < gamma1 - beta, i.e. 78 < encoded < 262066.
    function _unpackZ(uint256 src, uint256 dst) private pure returns (bool ok) {
        assembly ("memory-safe") {
            function unz(s, d) -> res {
                for { let k := 0 } lt(k, 256) { k := add(k, 1) } {
                    let wd := mload(add(s, mul(k, 9)))
                    let v := 0
                    for { let b := 0 } lt(b, 9) { b := add(b, 1) } { v := or(v, shl(shl(3, b), byte(b, wd))) }
                    for { let t := 0 } lt(t, 4) { t := add(t, 1) } {
                        let e := and(shr(mul(18, t), v), 0x3ffff)
                        if or(lt(e, 79), gt(e, 262065)) { leave }
                        mstore(add(d, shl(5, add(shl(2, k), t))), addmod(131072, sub(8380417, e), 8380417))
                    }
                }
                res := 1
            }
            ok := unz(src, dst)
        }
    }

    /// @dev t1 row r, multiplied by 2^d (d = 13). 10-bit coefficients, 4 per 5 bytes.
    function _unpackT1(uint256 pkPtr, uint256 r, uint256 t) private pure {
        assembly ("memory-safe") {
            let src := add(add(pkPtr, 32), mul(r, 320))
            for { let k := 0 } lt(k, 64) { k := add(k, 1) } {
                let wd := mload(add(src, mul(k, 5)))
                let v := or(or(or(byte(0, wd), shl(8, byte(1, wd))), or(shl(16, byte(2, wd)), shl(24, byte(3, wd)))), shl(32, byte(4, wd)))
                for { let j := 0 } lt(j, 4) { j := add(j, 1) } {
                    mstore(add(t, shl(5, add(shl(2, k), j))), shl(13, and(shr(mul(10, j), v), 0x3ff)))
                }
            }
        }
    }

    /// @dev RejNTTPoly(rho || s || r) via SHAKE128 (FIPS 204, Algorithms 30 and 32).
    function _rejNttPoly(uint256 pkPtr, uint256 s, uint256 r, uint256 a, uint256 ctx, uint256 buf) private pure {
        assembly ("memory-safe") {
            calldatacopy(ctx, calldatasize(), 800)
            mcopy(buf, pkPtr, 32)
            mstore8(add(buf, 32), s)
            mstore8(add(buf, 33), r)
        }
        Shake.absorb(ctx, 168, buf, 34);
        uint256 j;
        while (true) {
            Shake.squeezeBlock(ctx, 168, buf);
            assembly ("memory-safe") {
                for { let i := 0 } and(lt(i, 168), lt(j, 256)) { i := add(i, 3) } {
                    let wd := mload(add(buf, i))
                    let v := or(or(byte(0, wd), shl(8, byte(1, wd))), shl(16, and(byte(2, wd), 0x7f)))
                    if lt(v, 8380417) {
                        mstore(add(a, shl(5, j)), v)
                        j := add(j, 1)
                    }
                }
            }
            if (j == 256) break;
            Shake.next(ctx);
        }
    }

    /// @dev SampleInBall(c~) with tau = 39 (FIPS 204, Algorithm 29).
    function _sampleInBall(uint256 sigPtr) private pure returns (uint256 c) {
        c = _alloc(256);
        uint256 ctx = Shake.init();
        Shake.absorb(ctx, 136, sigPtr, 32);
        uint256 buf = _alloc(6); // 136 + slack bytes
        Shake.squeezeBlock(ctx, 136, buf);
        uint256 signs;
        assembly ("memory-safe") {
            let wd := mload(buf)
            for { let i := 0 } lt(i, 8) { i := add(i, 1) } { signs := or(signs, shl(shl(3, i), byte(i, wd))) }
        }
        uint256 pos = 8;
        for (uint256 i = 217; i < 256; ++i) {
            uint256 j;
            while (true) {
                if (pos == 136) {
                    Shake.next(ctx);
                    Shake.squeezeBlock(ctx, 136, buf);
                    pos = 0;
                }
                assembly ("memory-safe") {
                    j := byte(0, mload(add(buf, pos)))
                }
                ++pos;
                if (j <= i) break;
            }
            uint256 coeff = ((signs >> (i - 217)) & 1) == 1 ? Q - 1 : 1;
            assembly ("memory-safe") {
                mstore(add(c, shl(5, i)), mload(add(c, shl(5, j))))
                mstore(add(c, shl(5, j)), coeff)
            }
        }
    }

    /// @dev Forward NTT (FIPS 204, Algorithm 41), in place.
    function _ntt(uint256 w, uint256 zt) private pure {
        assembly ("memory-safe") {
            let m := 0
            for { let len := 128 } gt(len, 0) { len := shr(1, len) } {
                for { let start := 0 } lt(start, 256) { start := add(start, shl(1, len)) } {
                    m := add(m, 1)
                    let z := mload(add(zt, shl(5, m)))
                    let off := shl(5, len)
                    let end := add(w, shl(5, add(start, len)))
                    for { let pj := add(w, shl(5, start)) } lt(pj, end) { pj := add(pj, 32) } {
                        let pjl := add(pj, off)
                        let t := mulmod(z, mload(pjl), 8380417)
                        let x := mload(pj)
                        mstore(pjl, addmod(x, sub(8380417, t), 8380417))
                        mstore(pj, addmod(x, t, 8380417))
                    }
                }
            }
        }
    }

    /// @dev Inverse NTT (FIPS 204, Algorithm 42), in place, including the 256^-1 scaling.
    function _invNtt(uint256 w, uint256 zt) private pure {
        assembly ("memory-safe") {
            let m := 256
            for { let len := 1 } lt(len, 256) { len := shl(1, len) } {
                for { let start := 0 } lt(start, 256) { start := add(start, shl(1, len)) } {
                    m := sub(m, 1)
                    let z := sub(8380417, mload(add(zt, shl(5, m))))
                    let off := shl(5, len)
                    let end := add(w, shl(5, add(start, len)))
                    for { let pj := add(w, shl(5, start)) } lt(pj, end) { pj := add(pj, 32) } {
                        let pjl := add(pj, off)
                        let x := mload(pj)
                        let y := mload(pjl)
                        mstore(pj, addmod(x, y, 8380417))
                        mstore(pjl, mulmod(z, addmod(x, sub(8380417, y), 8380417), 8380417))
                    }
                }
            }
            let end := add(w, 8192)
            for { let p := w } lt(p, end) { p := add(p, 32) } { mstore(p, mulmod(mload(p), 8347681, 8380417)) }
        }
    }

    /// @dev w += a o b (pointwise, NTT domain).
    function _mulAcc(uint256 w, uint256 a, uint256 b) private pure {
        assembly ("memory-safe") {
            for { let i := 0 } lt(i, 8192) { i := add(i, 32) } {
                let p := add(w, i)
                mstore(p, addmod(mload(p), mulmod(mload(add(a, i)), mload(add(b, i)), 8380417), 8380417))
            }
        }
    }

    /// @dev w -= a o b (pointwise, NTT domain).
    function _mulSub(uint256 w, uint256 a, uint256 b) private pure {
        assembly ("memory-safe") {
            for { let i := 0 } lt(i, 8192) { i := add(i, 32) } {
                let p := add(w, i)
                let prod := mulmod(mload(add(a, i)), mload(add(b, i)), 8380417)
                mstore(p, addmod(mload(p), sub(8380417, prod), 8380417))
            }
        }
    }

    /// @dev UseHint (Algorithm 40) with gamma2 = (q-1)/88, then w1Encode: 6 bits per
    ///      coefficient, 4 coefficients per 3 bytes, little-endian.
    function _useHintEncode(uint256 w, uint256 hp, uint256 out) private pure {
        assembly ("memory-safe") {
            function useHint(r, hint) -> r1 {
                let rp := mod(r, 190464)
                let diff
                let r0pos
                switch gt(rp, 95232)
                case 1 {
                    diff := add(sub(r, rp), 190464)
                    r0pos := 0
                }
                default {
                    diff := sub(r, rp)
                    r0pos := gt(rp, 0)
                }
                switch eq(diff, 8380416)
                case 1 {
                    r1 := 0
                    r0pos := and(r0pos, gt(rp, 1))
                }
                default { r1 := div(diff, 190464) }
                if hint {
                    switch r0pos
                    case 1 { r1 := mod(add(r1, 1), 44) }
                    default { r1 := mod(add(r1, 43), 44) }
                }
            }
            for { let k := 0 } lt(k, 64) { k := add(k, 1) } {
                let v := 0
                for { let j := 0 } lt(j, 4) { j := add(j, 1) } {
                    let idx := add(shl(2, k), j)
                    let hint := byte(0, mload(add(hp, idx)))
                    v := or(v, shl(mul(6, j), useHint(mload(add(w, shl(5, idx))), hint)))
                }
                let o := add(out, mul(k, 3))
                mstore8(o, and(v, 0xff))
                mstore8(add(o, 1), and(shr(8, v), 0xff))
                mstore8(add(o, 2), shr(16, v))
            }
        }
    }
}
