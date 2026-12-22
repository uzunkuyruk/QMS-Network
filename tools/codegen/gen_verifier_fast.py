"""Generates contracts/src/crypto/MLDSA44VerifierFast.sol: ML-DSA-44 verification in Yul with packed
arithmetic (four coefficients per word) and a lazily normalised Keccak-f[1600].

    python3 tools/codegen/gen_verifier_fast.py     # writes the contract and the test harness

check_bounds.py proves that no packed lane can overflow."""
from pathlib import Path

Q = 8380417
M256 = (1 << 256) - 1
R4 = sum(1 << (64 * i) for i in range(4))          # one per 64-bit lane
R2 = 1 | (1 << 128)                                 # one per 128-bit lane
hx = hex

# ---------------------------------------------------------------- memory map (absolute)
S = 0x000                 # Keccak state, 25 words, each lane repeated four times
B = S + 800               # second Keccak buffer
T = B + 800               # zeta table, 128 entries of 8 bytes (zeta' || zeta)
LN = T + 1024             # 119 words: the final hash input as 64-bit lanes
C = LN + 119 * 32         # challenge, 128 words
Z = C + 4096              # z, later w: 4 x 128 words
EK = Z + 4 * 4096         # expanded key
EKLEN = 64 + 512 * 32
SIG = EK + EKLEN          # signature copy (2420 bytes + slack)
HW = SIG + 2432 + 32      # 8 words of packed w1
PK = HW + 256             # raw public key (expandKey only)
T2 = PK + 1312 + 32       # zetas 128..255, 4 bytes each (expandKey only)
TMP = T2 + 512 + 32       # 256-word scratch polynomial (expandKey only)
MSG = TMP + 8192          # message buffer, open ended

# ---------------------------------------------------------------- constants
def brv8(x): return int(f'{x:08b}'[::-1], 2)
ZT = [pow(1753, brv8(i), Q) for i in range(256)]

# ================================================================ Keccak
ROT = {}
x, y = 1, 0
for t in range(24):
    ROT[(x, y)] = ((t + 1) * (t + 2) // 2) % 64
    x, y = y, (2 * x + 3 * y) % 5
ROT[(0, 0)] = 0
RC = []
r = 1
for i in range(24):
    v = 0
    for j in range(7):
        if r & 1: v |= 1 << ((1 << j) - 1)
        r = (r << 1) ^ (0x171 if r & 0x80 else 0)
    RC.append(v)
assert RC[0] == 1 and RC[1] == 0x8082 and RC[23] == 0x8000000080008008
SRC = {}                       # (X, Y) of B <- (x, y) of A
for x in range(5):
    for y in range(5): SRC[(y, (2 * x + 3 * y) % 5)] = (x, y)
M64 = (1 << 64) - 1

def keccak_fn():
    """permute(): 24 rounds as 4 calls of 6 rounds. A word holds a lane repeated 4 times, so a
    rotation is a single shift that spoils some bits at one end. [lo, hi) is the range of bits
    that is still periodic; after 3 rounds the lane is cut out and repeated again."""
    out = []
    p = out.append
    p('function rounds6(k0, k1) {')
    win = {(x, y): (0, 256) for x in range(5) for y in range(5)}
    for rd in range(6):
        src, dst = (S, B) if rd % 2 == 0 else (B, S)
        a = lambda x, y: hx(src + 32 * (x + 5 * y))
        d = lambda x, y: hx(dst + 32 * (x + 5 * y))
        inter = lambda ws: (max(w[0] for w in ws), min(w[1] for w in ws))
        cw = [inter([win[(x, y)] for y in range(5)]) for x in range(5)]
        dw = [inter([cw[(x + 4) % 5], (cw[(x + 1) % 5][0] + 1, cw[(x + 1) % 5][1])]) for x in range(5)]
        p('{')
        for x in range(5):
            m = [f'mload({a(x, y)})' for y in range(5)]
            p(f'let d{x} := xor(xor(xor(xor({m[0]}, {m[1]}), {m[2]}), {m[3]}), {m[4]})')
        p('{ let t0 := d0 let t1 := d1 let t2 := d2 let t3 := d3')
        p('d0 := xor(d4, add(d1, d1))')
        p('d1 := xor(t0, add(d2, d2))')
        p('d2 := xor(t1, add(d3, d3))')
        p('d3 := xor(t2, add(d4, d4))')
        p('d4 := xor(t3, add(t0, t0)) }')
        nw = {}
        for Y in range(5):
            p('{')
            bw = []
            for X in range(5):
                sx, sy = SRC[(X, Y)]
                n = ROT[(sx, sy)]
                lo, hi = inter([win[(sx, sy)], dw[sx]])
                e = f'xor(mload({a(sx, sy)}), d{sx})'
                if n == 0: pass
                elif n <= (21 if rd % 3 == 0 else 20): e, lo = f'shl({n}, {e})', lo + n
                else: e, hi = f'shr({64 - n}, {e})', hi - (64 - n)
                bw.append((lo, hi))
                p(f'let b{X} := {e}')
            for X in range(5):
                w = inter([bw[X], bw[(X + 1) % 5], bw[(X + 2) % 5]])
                assert w[1] - w[0] >= 64, (rd, X, Y, w)
                e = f'xor(b{X}, and(not(b{(X + 1) % 5}), b{(X + 2) % 5}))'
                rc = None
                if (X, Y) == (0, 0):
                    k, i = ('k0', rd) if rd < 3 else ('k1', rd - 3)
                    rc = f'and(shr({64 * i}, {k}), {hx(M64)})' if i else f'and({k}, {hx(M64)})'
                if rd % 3 == 2:
                    assert w[0] <= 64 and w[1] >= 128, (rd, X, Y, w)   # bits 64..127 are a clean copy
                    e = f'and(shr(64, {e}), {hx(M64)})'
                    if rc: e = f'xor({e}, {rc})'
                    e = f'mul({e}, {hx(R4)})'
                    w = (0, 256)
                elif rc:
                    e = f'xor({e}, mul({rc}, {hx(R4)}))'
                nw[(X, Y)] = w
                p(f'mstore({d(X, Y)}, {e})')
            p('}')
        p('}')
        win = nw
    p('}')
    p('function permute() {')
    for c in range(4):
        k = [sum(RC[6 * c + 3 * h + i] << (64 * i) for i in range(3)) for h in range(2)]
        p(f'rounds6({hx(k[0])}, {hx(k[1])})')
    p('}')
    return '\n'.join(out)

# ================================================================ packed arithmetic helpers
MASK32x4 = R4 * 0xffffffff
def shoup(b, z, zp):
    """b * zeta mod q, per 64-bit lane, result < 1.5q. Needs b < 2^31."""
    return f'sub(mul({b}, {z}), mul(and(shr(32, mul({b}, {zp})), {hx(MASK32x4)}), {Q}))'
def zp(z): return (z << 32) // Q
def L4(v): return hx(v * R4)
def L2(v): return hx(v * R2)
def entry(at):     # table word whose low 64 bits are (zeta' << 32 | zeta) of index `at`
    return f'mload(add({hx(T - 24)}, shl(3, {at})))'

def table_init():
    out = []
    for w in range(32):
        v = 0
        for j in range(4):
            z = ZT[4 * w + j] if 4 * w + j else 0
            v = (v << 64) | (zp(z) << 32) | z
        out.append(f'mstore({hx(T + 32 * w)}, {hx(v)})')
    return '\n'.join(out)

def fwd_unit(o, z):
    """radix-4 Cooley-Tukey unit on words at ptr + o*{0,1,2,3}; z = names/literals of 3 zeta pairs"""
    Q2 = L4(2 * Q)
    return f'''
let a := mload(ptr)
let b := mload(add(ptr, {hx(o)}))
{{
  let u := mload(add(ptr, {hx(2 * o)}))
  u := {shoup('u', *z[0])}
  let v := mload(add(ptr, {hx(3 * o)}))
  v := {shoup('v', *z[0])}
  let c := sub(add(a, {Q2}), u)
  a := add(a, u)
  let d := sub(add(b, {Q2}), v)
  b := add(b, v)
  d := {shoup('d', *z[2])}
  mstore(add(ptr, {hx(2 * o)}), add(c, d))
  mstore(add(ptr, {hx(3 * o)}), sub(add(c, {Q2}), d))
}}
b := {shoup('b', *z[1])}
mstore(ptr, add(a, b))
mstore(add(ptr, {hx(o)}), sub(add(a, {Q2}), b))
'''

def inv_unit(o, z, k1, k2):
    """radix-4 Gentleman-Sande unit; k1, k2 = multiples of q that keep the two subtractions positive"""
    return f'''
let a := mload(ptr)
let b := mload(add(ptr, {hx(o)}))
{{
  let c := mload(add(ptr, {hx(2 * o)}))
  let d := mload(add(ptr, {hx(3 * o)}))
  {{
    let t := sub(add(b, {L4(k1 * Q)}), a)
    a := add(a, b)
    b := {shoup('t', *z[1])}
  }}
  {{
    let t := sub(add(d, {L4(k1 * Q)}), c)
    c := add(c, d)
    d := {shoup('t', *z[2])}
  }}
  mstore(ptr, add(a, c))
  mstore(add(ptr, {hx(o)}), add(b, d))
  c := sub(add(c, {L4(k2 * Q)}), a)
  mstore(add(ptr, {hx(2 * o)}), {shoup('c', *z[0])})
  d := sub(add(d, {L4(k2 * Q)}), b)
  mstore(add(ptr, {hx(3 * o)}), {shoup('d', *z[0])})
}}
'''
F32 = 0xffffffff
def load_z(names, idx):
    s = ''
    for n, i in zip(names, idx):
        s += f'let {n}p := {entry(i)}\nlet {n} := and({n}p, {hx(F32)})\n{n}p := and(shr(32, {n}p), {hx(F32)})\n'
    return s
lit = lambda i: (hx(ZT[i]), hx(zp(ZT[i])))
nm = [('x', 'xp'), ('y', 'yp'), ('w', 'wp')]

def ntt_fn():
    ML = hx(M64 * R2)
    M32x2 = hx(F32 * R2)
    return f'''
// Forward NTT, 7 of 8 layers. In: 64 words of 4 lanes in the upper half of the polynomial at
// `p`. Out: 128 words of 2 lanes, residues modulo X^2 - zeta and X^2 + zeta.
function ntt(p) {{
  let q := add(p, 2048)
  for {{ let ptr := q let end := add(q, 512) }} lt(ptr, end) {{ ptr := add(ptr, 32) }} {{
    {fwd_unit(512, [lit(1), lit(2), lit(3)])}
  }}
  for {{ let g := 0 }} lt(g, 4) {{ g := add(g, 1) }} {{
    {load_z(['x', 'y', 'w'], ['add(4, g)', 'add(8, shl(1, g))', 'add(9, shl(1, g))'])}
    for {{ let ptr := add(q, shl(9, g)) let end := add(ptr, 128) }} lt(ptr, end) {{ ptr := add(ptr, 32) }} {{
      {fwd_unit(128, nm)}
    }}
  }}
  for {{ let g := 0 }} lt(g, 16) {{ g := add(g, 1) }} {{
    {load_z(['x', 'y', 'w'], ['add(16, g)', 'add(32, shl(1, g))', 'add(33, shl(1, g))'])}
    let ptr := add(q, shl(7, g))
    {fwd_unit(32, nm)}
  }}
  for {{ let g := 64 }} lt(g, 128) {{ g := add(g, 1) }} {{
    {load_z(['x'], ['g'])}
    let a := mload(q)
    let b := and(shr(64, a), {ML})
    a := and(a, {ML})
    b := sub(mul(b, x), mul(and(shr(32, mul(b, xp)), {M32x2}), {Q}))
    mstore(p, add(a, b))
    mstore(add(p, 32), sub(add(a, {L2(2 * Q)}), b))
    p := add(p, 64)
    q := add(q, 32)
  }}
}}'''

def intt_fn():
    # Barrett for 128-bit lanes below 2^81
    s = 64
    m = (1 << (22 + s)) // Q
    ma = hx(((1 << 62) - 1) * R2)
    red = lambda v: f'sub({v}, mul(and(shr({s}, mul(and(shr(22, {v}), {ma}), {hx(m)})), {ma}), {Q}))'
    K = ((1 << 80) // Q + 1) * Q
    M32x2 = hx(F32 * R2)
    return f'''
// Inverse of ntt() without the factor 2^-7, which the expanded key already carries.
// Out: 64 words of 4 lanes in the lower half, each lane below 96q.
function intt(p) {{
  {{
    let o := p
    for {{ let g := 127 }} gt(g, 63) {{ g := sub(g, 1) }} {{
      let u := mload(p)
      let v := mload(add(p, 32))
      p := add(p, 64)
      let s := add(u, v)
      s := {red('s')}
      v := sub(add(v, {L2(K)}), u)
      v := {red('v')}
      {load_z(['x'], ['g'])}
      v := sub(mul(v, x), mul(and(shr(32, mul(v, xp)), {M32x2}), {Q}))
      mstore(o, or(s, shl(64, v)))
      o := add(o, 32)
    }}
    p := sub(o, 2048)
  }}
  for {{ let g := 0 }} lt(g, 16) {{ g := add(g, 1) }} {{
    {load_z(['x', 'y', 'w'], ['sub(31, g)', 'sub(63, shl(1, g))', 'sub(62, shl(1, g))'])}
    let ptr := add(p, shl(7, g))
    {inv_unit(32, nm, 2, 4)}
  }}
  for {{ let g := 0 }} lt(g, 4) {{ g := add(g, 1) }} {{
    {load_z(['x', 'y', 'w'], ['sub(7, g)', 'sub(15, shl(1, g))', 'sub(14, shl(1, g))'])}
    for {{ let ptr := add(p, shl(9, g)) let end := add(ptr, 128) }} lt(ptr, end) {{ ptr := add(ptr, 32) }} {{
      {inv_unit(128, nm, 8, 16)}
    }}
  }}
  for {{ let ptr := p let end := add(p, 512) }} lt(ptr, end) {{ ptr := add(ptr, 32) }} {{
    {inv_unit(512, [lit(1), lit(3), lit(2)], 32, 64)}
  }}
}}'''

# ================================================================ sponge plumbing
def bswap_fn():
    m = lambda n: hx(sum(((1 << n) - 1) << (2 * n * i) for i in range(256 // (2 * n))))
    s = 'function bswap(v) -> r {\nr := v\n'
    for n in (8, 16, 32, 64):
        s += f'r := or(and(shr({n}, r), {m(n)}), shl({n}, and(r, {m(n)})))\n'
    return s + 'r := or(shr(128, r), shl(128, r))\n}'

def zero_state(): return f'calldatacopy({hx(S)}, calldatasize(), 800)'

sponge = f'''
// XORs lane number i with the 64-bit value v.
function xorLane(i, v) {{
  let p := add({hx(S)}, shl(5, i))
  mstore(p, xor(mload(p), mul(v, {hx(R4)})))
}}
// XORs n lanes of input bytes at p into the state.
function xorBytes(p, n) {{
  let v
  for {{ let i := 0 }} lt(i, n) {{ i := add(i, 1) }} {{
    if iszero(and(i, 3)) {{ v := bswap(mload(add(p, shl(3, i)))) }}
    xorLane(i, and(v, {hx(M64)}))
    v := shr(64, v)
  }}
}}
// Absorbs len bytes at p and pads (SHAKE, rate in lanes). The buffer needs 200 writable bytes
// after its end.
function absorb(p, len, lanes) {{
  {zero_state()}
  let rate := shl(3, lanes)
  let end := add(p, len)
  for {{}} iszero(lt(sub(end, p), rate)) {{ p := add(p, rate) }} {{
    xorBytes(p, lanes)
    permute()
  }}
  calldatacopy(end, calldatasize(), 200)
  mstore8(end, 0x1f)
  xorBytes(p, lanes)
  xorLane(sub(lanes, 1), {hx(1 << 63)})
  permute()
}}
// Four lanes starting at lane i, as one little-endian 256-bit integer.
function squeeze4(i) -> v {{
  let p := add({hx(S)}, shl(5, i))
  v := or(or(and(mload(p), {hx(M64)}), and(mload(add(p, 32)), {hx(M64 << 64)})),
          or(and(mload(add(p, 64)), {hx(M64 << 128)}), and(mload(add(p, 96)), {hx(M64 << 192)})))
}}'''

# ================================================================ signature decoding
def unpack_z():
    m18 = (1 << 18) - 1
    a = hx((1 << 36) - 1); b = hx(((1 << 36) - 1) << 64)
    c = hx(m18 | m18 << 64); d = hx((m18 | m18 << 64) << 128)
    hib = R4 << 63
    k1 = hx(hib - 79 * R4); k2 = hx(hib - 262066 * R4)
    def one(sh, dst):
        y = f'shr({sh}, x)' if sh else 'x'
        return f'''{{
      let y := {y}
      y := or(and(y, {a}), and(shl(28, y), {b}))
      y := or(and(y, {c}), and(shl(110, y), {d}))
      lows := and(lows, add(y, {k1}))
      highs := or(highs, add(y, {k2}))
      mstore({dst}, sub({L4(131072 + Q)}, y))
    }}'''
    # 256 groups of 9 bytes; group g goes to word 64 + (g % 64) of polynomial g / 64.
    return f'''
// z: 1024 coefficients of 18 bits, stored as gamma1 - z. False unless ||z|| < gamma1 - beta.
function unpackZ() -> ok {{
  let lows := not(0)
  let highs := 0
  let src := {hx(SIG + 32)}
  for {{ let s := {hx(Z + 2048)} }} lt(s, {hx(Z + 2048 + 16384)}) {{ s := add(s, 4096) }} {{
    let o := s
    for {{ let end := add(s, 2016) }} lt(o, end) {{ o := add(o, 96) }} {{
      let x := bswap(mload(src))
      src := add(src, 27)
      {one(0, 'o')}
      {one(72, 'add(o, 32)')}
      {one(144, 'add(o, 64)')}
    }}
    let x := bswap(mload(src))
    src := add(src, 9)
    {one(0, 'o')}
  }}
  ok := and(eq(and(lows, {hx(hib)}), {hx(hib)}), iszero(and(highs, {hx(hib)})))
}}'''

def challenge():
    # bytes 0, 1, 2 stand for 0, 1, -1
    return f'''
// SampleInBall(c~), tau = 39, written as 64 words of 4 lanes in the upper half of C.
function challenge() {{
  {zero_state()}
  xorBytes({hx(SIG)}, 4)
  xorLane(4, 0x1f)
  xorLane(16, {hx(1 << 63)})
  permute()
  let signs := and(mload({hx(S)}), {hx(M64)})
  let pos := 8
  calldatacopy({hx(C)}, calldatasize(), 256)
  for {{ let i := 217 }} lt(i, 256) {{ i := add(i, 1) }} {{
    let j
    for {{}} 1 {{}} {{
      if eq(pos, 136) {{ permute() pos := 0 }}
      j := and(shr(shl(3, and(pos, 7)), mload(add({hx(S)}, and(shl(2, pos), 0x3e0)))), 0xff)
      pos := add(pos, 1)
      if iszero(gt(j, i)) {{ break }}
    }}
    mstore8(add({hx(C)}, i), shr(248, mload(add({hx(C)}, j))))
    mstore8(add({hx(C)}, j), add(1, and(signs, 1)))
    signs := shr(1, signs)
  }}
  let o := {hx(C + 2048)}
  for {{ let i := {hx(C)} }} lt(i, {hx(C + 256)}) {{ i := add(i, 4) }} {{
    let v := shr(224, mload(i))
    if v {{
      v := or(or(shr(24, v), shl(112, and(v, 0xff0000))), or(shl(56, and(v, 0xff00)), shl(192, and(v, 0xff))))
      v := add(and(v, {L4(1)}), mul(and(shr(1, v), {L4(1)}), {Q - 1}))
    }}
    mstore(o, v)
    o := add(o, 32)
  }}
}}'''

def matrix():
    m25 = hx(((1 << 25) - 1) * R2)
    def row(r):
        e = ''
        w = f'mload(add(e, {hx(EK + 64 + r * 4096)}))'
        terms = []
        for k, v in enumerate(['z0', 'z1', 'z2', 'z3', 'cc']):
            f = f'shr({25 * k}, w)' if k else 'w'
            terms.append(f'mulmod(and({f}, {m25}), {v}, n)')
        acc = terms[0]
        for t in terms[1:]: acc = f'add({acc}, {t})'
        return f'{{ let w := {w}\nmstore(add(e, {hx(Z + r * 4096)}), {acc}) }}\n'
    body = f'''
      let z0 := mload(add(e, {hx(Z)}))
      let z1 := mload(add(e, {hx(Z + 4096)}))
      let z2 := mload(add(e, {hx(Z + 8192)}))
      let z3 := mload(add(e, {hx(Z + 12288)}))
      let cc := mload(add(e, {hx(C)}))
      ''' + ''.join(row(r) for r in range(4))
    return f'''
// w^ = A^ z^ - c^ t1^ in the rings Z_q[X]/(X^2 -+ zeta). With X = 2^128, mulmod by 2^256 -+ zeta
// is the product of two degree-1 polynomials. Overwrites z.
function matrix() {{
  for {{ let i := 0 }} lt(i, 128) {{ i := add(i, 1) }} {{
    let n := and({entry('add(64, shr(1, i))')}, {hx(F32)})
    switch and(i, 1)
    case 0 {{ n := sub(0, n) }}
    default {{ n := sub(n, {Q}) }}
    let e := shl(5, i)
    {body}
  }}
}}'''

def high_bits():
    s = 55
    mb = (1 << s) // Q + 1
    s2 = 41
    ml = (1 << s2) // 190464
    assert (1 << s2) % 190464
    for k in range(0, 45):                       # exhaustive at the boundaries
        for d in (-1, 0, 1):
            y = k * 190464 + d
            if 0 <= y < Q: assert (y * ml) >> s2 == (max(y - 1, 0)) // 190464, y
    gather = (1 << 192) + (1 << 70) + (1 << 140) + (1 << 18)
    word = f'''{{
      let y := add(mload(sub(p, OFF)), {L4(95232)})
      y := sub(y, mul(and(shr({s}, mul(y, {hx(mb)})), {L4(511)}), {Q}))
      v := or(shl(24, v), shr(192, mul(and(shr({s2}, mul(y, {hx(ml)})), {L4(63)}), {hx(gather)})))
    }}'''
    words = '\n'.join(word.replace('sub(p, OFF)', f'add(p, {hx(32 * (7 - j))})' if j < 7 else 'p') for j in range(8))
    return f'''
// UseHint and w1Encode for row r. False if the hint encoding is not canonical.
function encodeRow(r, idx) -> next {{
  let base := add({hx(Z)}, shl(12, r))
  for {{ let k := 0 }} lt(k, 8) {{ k := add(k, 1) }} {{
    let p := add(base, shl(8, k))
    let v := 0
    {words}
    mstore(add({hx(HW)}, shl(5, k)), v)
  }}
  // hints: positions strictly increasing within the row
  next := byte(0, mload(add({hx(SIG + 2336 + 80)}, r)))
  if or(lt(next, idx), gt(next, 80)) {{ next := 81 leave }}
  let prev := 256
  for {{}} lt(idx, next) {{ idx := add(idx, 1) }} {{
    let n := byte(0, mload(add({hx(SIG + 2336)}, idx)))
    if iszero(or(eq(prev, 256), lt(prev, n))) {{ next := 81 leave }}
    prev := n
    let y := mload(add(base, shl(5, shr(2, n))))
    y := and(shr(or(shl(7, and(n, 1)), shl(5, and(n, 2))), y), {hx(M64)})
    y := mod(add(y, 95232), {Q})
    let hp := add({hx(HW)}, shl(5, shr(5, n)))
    let h := mload(hp)
    let sh := mul(6, and(n, 31))
    let a := and(shr(sh, h), 63)
    let a2
    switch gt(y, add(95232, mul(190464, a)))
    case 1 {{ a2 := mul(iszero(eq(a, 43)), add(a, 1)) }}
    default {{ a2 := sub(add(a, mul(44, iszero(a))), 1) }}
    mstore(hp, xor(h, shl(sh, xor(a, a2))))
  }}
  let o := add({hx(LN + 256)}, mul(r, 768))
  for {{ let k := {hx(HW)} }} lt(k, {hx(HW + 256)}) {{ k := add(k, 32) }} {{
    let v := mload(k)
    mstore(o, and(v, {hx(M64)}))
    mstore(add(o, 32), and(shr(64, v), {hx(M64)}))
    mstore(add(o, 64), shr(128, v))
    o := add(o, 96)
  }}
}}'''

def final_hash():
    lanes = '\n'.join(
        f'mstore({hx(S + 32 * i)}, xor(mload({hx(S + 32 * i)}), mul(mload(add(p, {hx(32 * i)})), {hx(R4)})))' for i in range(17))
    return f'''
// c~ == H(mu || w1Encode(w1), 32)
function finalHash() -> ok {{
  {zero_state()}
  calldatacopy({hx(LN + 104 * 32)}, calldatasize(), 480)
  mstore({hx(LN + 104 * 32)}, 0x1f)
  mstore({hx(LN + 118 * 32)}, {hx(1 << 63)})
  for {{ let p := {hx(LN)} }} lt(p, {hx(LN + 119 * 32)}) {{ p := add(p, {17 * 32}) }} {{
    {lanes}
    permute()
  }}
  ok := eq(squeeze4(0), bswap(mload({hx(SIG)})))
}}'''

# ================================================================ key expansion
INV2_8 = pow(256, -1, Q)
INV2_7 = pow(128, -1, Q)
def expand():
    t2 = '\n'.join(f'mstore({hx(T2 + 32 * w)}, {hx(sum(ZT[128 + 8 * w + j] << (32 * (7 - j)) for j in range(8)))})' for w in range(16))
    return f'''
// Expanded key at EK from the public key at PK: tr, then for each row r and index i one word with
// A^[r][0..3][i] and -t1^[r][i], each a pair of 25-bit fields 128 bits apart.
function expand() {{
  {t2}
  calldatacopy({hx(EK)}, calldatasize(), {EKLEN})
  // tr = H(pk, 64); absorb() writes past the key, so work on a copy
  mcopy({hx(MSG)}, {hx(PK)}, 1312)
  absorb({hx(MSG)}, 1312, 17)
  mstore({hx(EK)}, bswap(squeeze4(0)))
  mstore({hx(EK + 32)}, bswap(squeeze4(4)))
  let rho := bswap(mload({hx(PK)}))
  for {{ let rs := 0 }} lt(rs, 16) {{ rs := add(rs, 1) }} {{
    {zero_state()}
    for {{ let i := 0 }} lt(i, 4) {{ i := add(i, 1) }} {{ xorLane(i, and(shr(shl(6, i), rho), {hx(M64)})) }}
    // bytes 32, 33 = s, r; then the 0x1f padding byte
    xorLane(4, or(0x1f0000, or(and(rs, 3), shl(8, shr(2, rs)))))
    xorLane(20, {hx(1 << 63)})
    let j := 0
    for {{}} lt(j, 256) {{}} {{
      permute()
      for {{ let l := 0 }} lt(l, 21) {{ l := add(l, 3) }} {{
        let v := squeeze4(l)
        for {{ let k := 0 }} lt(k, 8) {{ k := add(k, 1) }} {{
          let t := and(v, 0x7fffff)
          v := shr(24, v)
          if and(lt(t, {Q}), lt(j, 256)) {{
            mstore(add({hx(TMP)}, shl(5, j)), t)
            j := add(j, 1)
          }}
        }}
      }}
    }}
    // undo the last NTT layer: residues modulo X -+ zeta to a pair modulo X^2 - zeta^2
    let dst := add({hx(EK + 64)}, shl(12, shr(2, rs)))
    let sh := mul(25, and(rs, 3))
    for {{ let i := 0 }} lt(i, 128) {{ i := add(i, 1) }} {{
      let u := mload(add({hx(TMP)}, shl(6, i)))
      let v := mload(add({hx(TMP + 32)}, shl(6, i)))
      let z := and(mload(sub({hx(T2 + 127 * 4 - 28)}, shl(2, i))), {hx(F32)})
      let a0 := mulmod(add(u, v), {INV2_8}, {Q})
      let a1 := mulmod(mulmod(add(v, sub({Q}, u)), z, {Q}), {INV2_8}, {Q})
      let d := add(dst, shl(5, i))
      mstore(d, or(mload(d), shl(sh, or(a0, shl(128, a1)))))
    }}
  }}
  // t1: 10-bit coefficients, 4 per 5 bytes
  for {{ let r := 0 }} lt(r, 4) {{ r := add(r, 1) }} {{
    let src := add({hx(PK + 32)}, mul(r, 320))
    for {{ let i := 0 }} lt(i, 64) {{ i := add(i, 1) }} {{
      let v := and(bswap(mload(add(src, mul(5, i)))), 0xffffffffff)
      mstore(add({hx(C + 2048)}, shl(5, i)), shl(13, or(
        or(and(v, 0x3ff), shl(118, and(v, 0xffc00))),
        or(shl(44, and(v, 0x3ff00000)), shl(162, and(v, 0xffc0000000))))))
    }}
    ntt({hx(C)})
    let dst := add({hx(EK + 64)}, shl(12, r))
    for {{ let i := 0 }} lt(i, 4096) {{ i := add(i, 32) }} {{
      let v := mload(add({hx(C)}, i))
      let a0 := mulmod(and(v, {hx(M64)}), {Q - INV2_7}, {Q})
      let a1 := mulmod(shr(128, v), {Q - INV2_7}, {Q})
      let d := add(dst, i)
      mstore(d, or(mload(d), shl(100, or(a0, shl(128, a1)))))
    }}
  }}
}}'''

def contract(name):
    fns = '\n'.join([keccak_fn(), bswap_fn(), sponge, ntt_fn(), intt_fn(), unpack_z(), challenge(), matrix(), high_bits(), final_hash(), expand()])
    return f'''// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {{IMLDSA44Verifier}} from "../interfaces/IMLDSA44Verifier.sol";

/// @title MLDSA44VerifierFast
/// @notice ML-DSA-44 (FIPS 204, pure) verifier with the same interface and results as
///         MLDSA44Verifier, at about 30% of the gas for verifyExpanded.
/// @dev GENERATED by tools/codegen/gen_verifier_fast.py. Do not edit by hand.
///      The expanded key format differs from MLDSA44Verifier: keys must be expanded again.
///      verifyExpanded trusts `ek`: the caller must check it against its own commitment.
///      Memory is laid out by hand from address 0, so the assembly is deliberately not marked
///      memory-safe, and every external function ends inside _run.
contract {name} is IMLDSA44Verifier {{
    uint256 internal constant EK_BYTES = {EKLEN};

    function verify(bytes calldata pk, bytes calldata message, bytes calldata ctx, bytes calldata sig)
        external
        pure
        override
        returns (bool)
    {{
        if (pk.length != 1312 || sig.length != 2420 || ctx.length > 255) return false;
        _load(message, ctx, sig);
        assembly {{ calldatacopy({hx(PK)}, pk.offset, 1312) }}
        _run(1, message.length + ctx.length + 66);
    }}

    function expandKey(bytes calldata pk) external pure override returns (bytes memory) {{
        require(pk.length == 1312);
        assembly {{ calldatacopy({hx(PK)}, pk.offset, 1312) }}
        _run(2, 0);
    }}

    function verifyExpanded(bytes calldata ek, bytes calldata message, bytes calldata ctx, bytes calldata sig)
        external
        pure
        override
        returns (bool)
    {{
        if (ek.length != EK_BYTES || sig.length != 2420 || ctx.length > 255) return false;
        _load(message, ctx, sig);
        assembly {{ calldatacopy({hx(EK)}, ek.offset, {EKLEN}) }}
        _run(0, message.length + ctx.length + 66);
    }}

    /// @dev Signature to SIG; 0x00 || len(ctx) || ctx || message to MSG + 64, after room for tr.
    function _load(bytes calldata message, bytes calldata ctx, bytes calldata sig) private pure {{
        assembly {{
            calldatacopy({hx(SIG)}, sig.offset, 2420)
            mstore8({hx(MSG + 64)}, 0)
            mstore8({hx(MSG + 65)}, ctx.length)
            calldatacopy({hx(MSG + 66)}, ctx.offset, ctx.length)
            calldatacopy(add({hx(MSG + 66)}, ctx.length), message.offset, message.length)
        }}
    }}

    /// @dev Ends the call. Memory is laid out by hand from address 0, so this never returns to
    ///      Solidity code. mode: 0 = expanded key at EK, 1 = public key at PK, 2 = expandKey.
    ///      Halting here is the point: Solidity's free memory pointer has been overwritten.
    // slither-disable-next-line incorrect-return
    function _run(uint256 mode, uint256 msgLen) private pure {{
        assembly {{
{fns}
function finish(ok) {{ mstore(0, ok) return(0, 32) }}
{table_init()}
if mode {{
  if eq(mode, 1) {{ mcopy({hx(MSG + 65536)}, {hx(MSG)}, msgLen) }}
  expand()
  if eq(mode, 2) {{
    mstore({hx(EK - 64)}, 32)
    mstore({hx(EK - 32)}, {EKLEN})
    return({hx(EK - 64)}, {EKLEN + 64})
  }}
  mcopy({hx(MSG)}, {hx(MSG + 65536)}, msgLen)
}}
if iszero(unpackZ()) {{ finish(0) }}
// mu = H(tr || M', 64)
mcopy({hx(MSG)}, {hx(EK)}, 64)
absorb({hx(MSG)}, msgLen, 17)
for {{ let i := 0 }} lt(i, 256) {{ i := add(i, 32) }} {{
  mstore(add({hx(LN)}, i), and(mload(add({hx(S)}, i)), {hx(M64)}))
}}
challenge()
ntt({hx(C)})
ntt({hx(Z)})
ntt({hx(Z + 4096)})
ntt({hx(Z + 8192)})
ntt({hx(Z + 12288)})
matrix()
let idx := 0
for {{ let r := 0 }} lt(r, 4) {{ r := add(r, 1) }} {{
  intt(add({hx(Z)}, shl(12, r)))
  idx := encodeRow(r, idx)
  if gt(idx, 80) {{ finish(0) }}
}}
for {{}} lt(idx, 80) {{ idx := add(idx, 1) }} {{
  if byte(0, mload(add({hx(SIG + 2336)}, idx))) {{ finish(0) }}
}}
finish(finalHash())
        }}
    }}
}}
'''
def row_harness():
    return f'''// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;
/// @dev GENERATED by tools/codegen/gen_verifier_fast.py. Exposes encodeRow() for exhaustive tests.
contract RowHarness {{
  // calldata: start(32) mul(32) nHints(32) hints(80). Coefficient i is (start + i) % q + mul*q.
  fallback() external {{ assembly ("memory-safe") {{
{bswap_fn()}
{high_bits()}
    let s := calldataload(0) let k := mul(calldataload(32), {Q})
    for {{ let w := 0 }} lt(w, 64) {{ w := add(w, 1) }} {{
      let v := 0
      for {{ let j := 0 }} lt(j, 4) {{ j := add(j, 1) }} {{ v := or(v, shl(shl(6, j), add(k, mod(add(s, add(shl(2, w), j)), {Q})))) }}
      mstore(add({hx(Z)}, shl(5, w)), v)
    }}
    calldatacopy({hx(SIG+2336)}, 96, 80)
    mstore8({hx(SIG+2336+80)}, calldataload(64))
    let n := encodeRow(0, 0)
    if calldataload(4096) {{ n := encodeRow(1, n) n := encodeRow(2, n) }}
    mstore({hx(LN+256+768)}, n)
    return({hx(LN+256)}, 800)
  }} }}
}}
'''

if __name__ == '__main__':
    root = Path(__file__).resolve().parents[2] / 'contracts'
    (root / 'src/crypto/MLDSA44VerifierFast.sol').write_text(contract('MLDSA44VerifierFast'))
    (root / 'test/utils/RowHarness.sol').write_text(row_harness())
