#!/usr/bin/env python3
"""Renders contracts/src/crypto/MLDSA44.sol from its template, injecting the NTT constants
zetas[m] = 1753^brv8(m) mod q (FIPS 204, Appendix B)."""
from pathlib import Path

Q = 8380417


def brv8(m):
    return int(format(m, "08b")[::-1], 2)


def main():
    zetas = [pow(1753, brv8(m), Q) for m in range(256)]
    assert zetas[1] == 4808194 and pow(256, -1, Q) == 8347681
    blob = "".join(z.to_bytes(3, "big").hex() for z in zetas)
    root = Path(__file__).resolve().parents[2]
    src = (root / "tools" / "codegen" / "MLDSA44.sol.tmpl").read_text().replace("__ZETAS__", blob)
    (root / "contracts" / "src" / "crypto" / "MLDSA44.sol").write_text(src)
    print("wrote contracts/src/crypto/MLDSA44.sol")


if __name__ == "__main__":
    main()
