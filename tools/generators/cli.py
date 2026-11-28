"""CLI entry point for `stury-tools`: binary table generators and verification."""

from __future__ import annotations

import argparse
import sys
import time
from collections.abc import Callable

from . import html_entities, zmij_tables

# Offline deterministic generators verified by `stury-tools gen --check` and CI.
GENERATORS: dict[str, Callable[..., list[str]]] = {
    "html_entities": html_entities.run,
    "zmij_tables": zmij_tables.run,
}

# On-demand generators requiring external tools (jq, libonig, node, UCD downloads).
MANUAL_GENERATORS: dict[str, str] = {
    "unicode_tables": "python3 tools/generators/unicode_tables.py [libonig [UCD_DIR...]]",
}


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="stury-tools", description="Table generators for stury.")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_gen = sub.add_parser("gen", help="Generate (or --check) binary lookup tables")
    p_gen.add_argument("--check", action="store_true", help="Verify checked-in tables match without modifying them")
    p_gen.add_argument("names", nargs="*", help=f"Generators to run (default: all: {', '.join(GENERATORS)})")

    sub.add_parser("list", help="List available table generators")

    args = ap.parse_args(argv)
    if args.cmd == "list":
        for name in sorted(GENERATORS):
            print(name)
        for name, usage in sorted(MANUAL_GENERATORS.items()):
            print(f"{name} (manual: {usage})")
        return 0

    names = args.names or list(GENERATORS)
    unknown = [n for n in names if n not in GENERATORS]
    if unknown:
        print(f"unknown generator(s): {', '.join(unknown)} (known: {', '.join(GENERATORS)})", file=sys.stderr)
        return 2

    bad = 0
    for name in names:
        t0 = time.monotonic()
        diffs = GENERATORS[name](check=args.check)
        dt = time.monotonic() - t0
        if args.check and diffs:
            bad += 1
            print(f"  FAIL  gen:{name:42} {dt:5.2f}s", file=sys.stderr)
            for d in diffs:
                print(f"        out of date: {d}", file=sys.stderr)
        else:
            verb = "gen" if not args.check else "check"
            print(f"  ok    {verb}:{name:40} {dt:5.2f}s")
    if bad:
        print(f"FAILED: {bad} generator(s) out of date (run `make gen`)", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
