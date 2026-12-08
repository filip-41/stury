#!/usr/bin/env python3
"""Generate `lib/base/spell/zmij/{pow10_sig,exp_shift}.bin`.

- `pow10_sig.bin` (`[]u64le`, 684 pairs): 128-bit floor significand `(hi, lo)` of `10^k` with bit 127 set,
  for `-342 <= k <= 341`.
- `exp_shift.bin` (`[2048]u8`): `zmij_compute_exp_shift(bin_exp, dec_exp + 1) + EXTRA_SHIFT` for each biased
  IEEE-754 binary64 exponent `0..2047`.
"""

from __future__ import annotations

import argparse
import struct
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent.parent
OUT_DIR = REPO_ROOT / "src" / "lib" / "base" / "spell" / "zmij"

MASK64 = (1 << 64) - 1
MIN_EXP = -342
MAX_EXP = 341
EXP_OFFSET = 1023 + 52
EXTRA_SHIFT = 6


def _exact_pow10(k: int) -> int:
    """The 128-bit floor of `10^k`, normalized with bit 127 set."""
    if k >= 0:
        v = 10**k
        n = v.bit_length()
        return v << (128 - n) if n <= 128 else v >> (n - 128)
    d = 10 ** (-k)
    s = 127 + d.bit_length()
    q = (1 << s) // d
    assert q.bit_length() == 128
    return q


def _exp_shift(raw_exp: int) -> int:
    """`zmij_to_decimal` shift for biased exponent `raw_exp`, matching its `i32`/`u64` arithmetic."""
    bin_exp = max(raw_exp, 1) - EXP_OFFSET
    product = ((bin_exp % (1 << 64)) * (78913 << 46)) >> 64
    dec_exp = (product & 0xFFFFFFFF) - ((product & 0x80000000) << 1)
    return bin_exp + ((-(dec_exp + 1) * 217707) >> 16) + 1 + EXTRA_SHIFT


def build_tables() -> dict[Path, bytes]:
    words: list[int] = []
    for k in range(MIN_EXP, MAX_EXP + 1):
        v = _exact_pow10(k)
        hi, lo = v >> 64, v & MASK64
        assert hi >> 63
        words.append(hi)
        words.append(lo)

    assert (words[(-MIN_EXP) * 2], words[(-MIN_EXP) * 2 + 1]) == (0x8000000000000000, 0)
    assert (words[0], words[1]) == (0xEEF453D6923BD65A, 0x113FAA2906A13B3F)
    assert (words[-2], words[-1]) == (0xDB68C2CA82ED2A05, 0xA67398DB9F6820E1)

    shifts = [_exp_shift(e) for e in range(2048)]
    assert all(0 <= v < 64 for v in shifts)

    return {
        OUT_DIR / "pow10_sig.bin": struct.pack(f"<{len(words)}Q", *words),
        OUT_DIR / "exp_shift.bin": bytes(shifts),
    }


def run(*, check: bool = False) -> list[str]:
    outputs = build_tables()
    diffs: list[str] = []
    for path, data in outputs.items():
        if check:
            if not path.is_file() or path.read_bytes() != data:
                diffs.append(path.relative_to(REPO_ROOT).as_posix())
        else:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
    return diffs


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Generate or verify lib/base/spell/zmij/*.bin.")
    ap.add_argument("--check", action="store_true", help="Verify checked-in .bin files match without writing")
    args = ap.parse_args(argv)
    diffs = run(check=args.check)
    if args.check and diffs:
        for d in diffs:
            print(f"OUT OF DATE: {d}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
