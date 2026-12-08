#!/usr/bin/env python3
"""Generate `lib/base/spell/entities/*.bin` from WHATWG `entities.json`.

Each node is one character of an HTML5 named character reference.
- `nodes.bin` (`[]u32le`): `ch | count << 7 | first << 13`, children contiguous in byte order, root at 0.
- `root.bin` (`[128]u8`): the root's child for each character, 0 for none.
- `terminals.bin` (`[]u16le`): 0 or `1 + value_index`.
- `offsets.bin` (`[]u16le`) + `text.bin`: value `v`'s UTF-8 bytes are `text[offsets[v]:offsets[v + 1]]`.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import struct
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent.parent
SOURCE = Path(__file__).resolve().parent / "data" / "entities.json"
OUT_DIR = REPO_ROOT / "src" / "lib" / "base" / "spell" / "entities"
DIGEST = "d741d877ac77c4194c4ad526b5b4a19aef8dfe411ab840a466891cdbb9f362e6"


def build_tables() -> dict[Path, bytes]:
    raw = SOURCE.read_bytes()
    digest = hashlib.sha256(raw).hexdigest()
    if digest != DIGEST:
        raise RuntimeError(f"{SOURCE}: sha256 {digest}, expected {DIGEST}")

    table = json.loads(raw)
    names: dict[str, bytes] = {}
    for key, entry in table.items():
        assert key[0] == "&" and all(ord(c) < 128 for c in key), key
        names[key[1:]] = entry["characters"].encode("utf-8")

    # Breadth-first trie so each node's sorted children sit contiguously.
    children: list[dict[str, int]] = [{}]
    terminal: list[bytes | None] = [None]
    for name, value in names.items():
        node = 0
        for c in name:
            nxt = children[node].get(c)
            if nxt is None:
                nxt = len(children)
                children[node][c] = nxt
                children.append({})
                terminal.append(None)
            node = nxt
        terminal[node] = value

    order = [0]
    first: dict[int, int] = {}
    for node in order:
        first[node] = len(order)
        for c in sorted(children[node]):
            order.append(children[node][c])

    char_of = {0: 0}
    for node, kids in enumerate(children):
        for c, kid in kids.items():
            char_of[kid] = ord(c)

    values = sorted({v for v in terminal if v is not None})
    value_index = {v: i for i, v in enumerate(values)}
    offsets: list[int] = []
    text = bytearray()
    for v in values:
        offsets.append(len(text))
        text.extend(v)
    offsets.append(len(text))

    nodes: list[int] = []
    terminals: list[int] = []
    for node in order:
        count = len(children[node])
        head = first[node] if count else 0
        assert char_of[node] < 128 and count < 64 and head < (1 << 19)
        nodes.append(char_of[node] | (count << 7) | (head << 13))
        v = terminal[node]
        terminals.append(0 if v is None else 1 + value_index[v])

    root = bytearray(128)
    for c, kid in children[0].items():
        root[ord(c)] = order.index(kid)

    assert len(values) < (1 << 16) and len(text) < (1 << 16)
    return {
        OUT_DIR / "nodes.bin": struct.pack(f"<{len(nodes)}I", *nodes),
        OUT_DIR / "root.bin": bytes(root),
        OUT_DIR / "terminals.bin": struct.pack(f"<{len(terminals)}H", *terminals),
        OUT_DIR / "offsets.bin": struct.pack(f"<{len(offsets)}H", *offsets),
        OUT_DIR / "text.bin": bytes(text),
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
    ap = argparse.ArgumentParser(description="Generate or verify lib/base/spell/entities/*.bin.")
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
