from __future__ import annotations

import bisect
import glob
import os
import re
import subprocess
import sys

FILE_HEADER = re.compile(r"^(.+):\tfile format ")
SECTION_HEADER = re.compile(r"^Disassembly of section (.+):$")
SYMBOL = re.compile(r"^[0-9a-f]+ <(.+)>:$")
SYMTAB_ENTRY = re.compile(r"^([0-9a-f]+)\s(.{7})\s(\S+)\t([0-9a-f]+)\s+(?:\.(?:hidden|protected|internal)\s+)?(.+)$")
RELOC_SECTION = re.compile(r"^RELOCATION RECORDS FOR \[(.+)\]:$")
RELOC_TABLE_ENTRY = re.compile(r"^[0-9a-f]+\s+(\S+)\s+(.+)$")
DIS_RELOC = re.compile(r"^\s+[0-9a-f]+:\s+(R_X86_64_\S+)\s+(.+)$")
ADDEND = re.compile(r"([+-])0x([0-9a-f]+)$")

TIER_ROOTS = (
    re.compile(r"kernel::(?:\[[^\]]+\]::)?scan_v3:"),
    re.compile(r"kernel::\[tier_amd64\.odin\]::lookup_v3"),
    re.compile(r"kernel::\[tier_amd64\.odin\]::set_v3"),
    re.compile(r"kernel::\[tier_amd64\.odin\]::index_bytes_v3"),
    re.compile(r"kernel::\[tier_amd64\.odin\]::clmul_prefix_xor"),
    re.compile(r"dsv::(?:\[[^\]]+\]::)?(pass_default|pass_with|read_chunk|line_end)_v3:"),
    re.compile(r"json::(?:\[[^\]]+\]::)?\w+_v3(?::|$)"),
    re.compile(r"xml::(?:\[[^\]]+\]::)?span_v3:"),
    re.compile(r"html::(?:\[[^\]]+\]::)?stop_at_v3(?::|$)"),
    re.compile(r"yaml::(?:\[[^\]]+\]::)?(classify_block|breaks_and_colons)_v3:"),
    re.compile(r"engine::(?:\[[^\]]+\]::)?(spine_quote_run|spine_scan_commas|spine_jsonc_scan|spine_jsonc_commas|spine_json5_scan|spine_json5_commas|dsv_scan_csv_seam)_v3(?::|$)"),
    # Odin stdlib `core:hash` CPUID-gated PCLMUL/AVX2 kernels (pulled in via `core:compress/{deflate,xz}` and `jq`).
    re.compile(r"hash::\[crc32_amd64\.odin\]::crc32_(?:hw_(?:128|256)|fold_128|reduce_128)"),
    re.compile(r"hash::\[crc64_xz_amd64\.odin\]::crc64_xz_(?:hw_(?:128|256)|fold_128|reduce_128)"),
    re.compile(r"hash::\[adler32_amd64\.odin\]::adler32_simd$"),
)
FILE_SCOPE = re.compile(r"::\[[^\]]+\]::")
BEYOND_V2 = re.compile(
    r"v\w+|(andn|bextr|blsi|blsmsk|blsr|bzhi|lzcnt|movbe|mulx|pdep|pext|rorx|sarx|shlx|shrx)[wlq]?|pclmul\w*"
)
_BEYOND_V2_EXACT = frozenset(
    base + suf
    for base in (
        "andn", "bextr", "blsi", "blsmsk", "blsr", "bzhi", "lzcnt", "movbe",
        "mulx", "pdep", "pext", "rorx", "sarx", "shlx", "shrx",
    )
    for suf in ("", "w", "l", "q")
)


def _is_beyond_v2(mnem: str) -> bool:
    if not mnem:
        return False
    c = mnem[0]
    if c == "v":
        return len(mnem) > 1 and BEYOND_V2.fullmatch(mnem) is not None
    if c == "p" and mnem.startswith("pclmul"):
        return BEYOND_V2.fullmatch(mnem) is not None
    return mnem in _BEYOND_V2_EXACT
INSTRUCTION = re.compile(r"^\s+[0-9a-f]+:\s+(\S+)")
REFERENCE = re.compile(r"<(.+?)(?:\+0x[0-9a-f]+)?>$")
DATA_RELOC_PREFIXES = (".data", ".rodata", ".tdata", ".init_array", ".fini_array", ".ctors", ".dtors")

Node = tuple[str, str]


def _strip_addend(value: str) -> tuple[str, int]:
    if m := ADDEND.search(value):
        sign = -1 if m.group(1) == "-" else 1
        return value[: m.start()], sign * int(m.group(2), 16)
    return value, 0


def _resolve_node(obj: str, name: str, local_syms: dict[str, set[str]]) -> Node:
    return (obj, name) if name in local_syms.get(obj, ()) else ("", name)


def _resolve_section_addr(
    obj: str,
    sec: str,
    reloc_type: str,
    addend: int,
    text_ranges: dict[tuple[str, str], tuple[list[int], list[tuple[int, int, Node]]]],
    *,
    is_code: bool = True,
) -> Node | None:
    entry = text_ranges.get((obj, sec))
    if not entry:
        return None
    addr = addend + 4 if is_code and reloc_type in ("R_X86_64_PC32", "R_X86_64_PLT32") else addend
    starts, spans = entry
    idx = bisect.bisect_right(starts, addr) - 1
    if idx >= 0:
        lo, hi, node = spans[idx]
        if lo <= addr < max(hi, lo + 1):
            return node
    return None


def _fmt_node(node: Node) -> str:
    obj, name = node
    return f"{os.path.basename(obj)}:{name}" if obj else name


def _reach(root: Node, callees: dict[Node, set[Node]], tier: set[Node]) -> set[Node]:
    seen, todo = {root}, [root]
    while todo:
        for callee in callees.get(todo.pop(), ()):
            if callee in tier and callee not in seen:
                seen.add(callee)
                todo.append(callee)
    return seen


def collect_objs(paths: list[str]) -> list[str]:
    objs: list[str] = []
    for path in paths:
        if os.path.isdir(path):
            found = sorted(glob.glob(os.path.join(path, "*.o")))
            if not found:
                raise ValueError(f"{path}: no .o files found")
            objs.extend(found)
        else:
            objs.append(path)
    if not objs:
        raise ValueError("no object files provided")
    return objs


def analyze(
    objdump: str,
    objs: list[str],
    *,
    inlined: bool = False,
    required: str = "kernel::scan_v3:",
    inlined_skips: tuple[str, ...] | list[str] = (),
) -> tuple[int, list[str]]:
    skips = list(inlined_skips)
    sym_out = subprocess.run([objdump, "-t", *objs], check=True, capture_output=True, text=True, encoding="utf-8", errors="replace").stdout
    local_syms: dict[str, set[str]] = {}
    defined_funcs: set[Node] = set()
    defined_in: dict[Node, str] = {}
    raw_ranges: dict[tuple[str, str], list[tuple[int, int, Node]]] = {}
    cur_obj = objs[0]
    for line in sym_out.splitlines():
        if m := FILE_HEADER.match(line):
            cur_obj = m.group(1)
            continue
        if not (m := SYMTAB_ENTRY.match(line)):
            continue
        addr_hex, flags, sec, size_hex, name = m.groups()
        if sec in ("*UND*", "*ABS*") or flags[5] == "d":
            continue
        if sec.startswith(".text") and (flags[6] == "F" or not name.startswith(".L")):
            is_local = flags[0] == "l"
            if is_local:
                local_syms.setdefault(cur_obj, set()).add(name)
            node = (cur_obj, name) if is_local else ("", name)
            defined_funcs.add(node)
            defined_in.setdefault(node, cur_obj)
            addr = int(addr_hex, 16)
            size = int(size_hex, 16)
            raw_ranges.setdefault((cur_obj, sec), []).append((addr, addr + size, node))
    text_ranges: dict[tuple[str, str], tuple[list[int], list[tuple[int, int, Node]]]] = {}
    for key, spans in raw_ranges.items():
        spans.sort(key=lambda item: (item[0], item[1]))
        text_ranges[key] = ([s[0] for s in spans], spans)

    callers: dict[Node, set[Node]] = {}
    callees: dict[Node, set[Node]] = {}

    rel_out = subprocess.run([objdump, "-r", *objs], check=True, capture_output=True, text=True, encoding="utf-8", errors="replace").stdout
    cur_obj = objs[0]
    cur_rel_sec = ""
    for line in rel_out.splitlines():
        if m := FILE_HEADER.match(line):
            cur_obj = m.group(1)
            cur_rel_sec = ""
            continue
        if m := RELOC_SECTION.match(line):
            cur_rel_sec = m.group(1)
            continue
        if not cur_rel_sec.startswith(DATA_RELOC_PREFIXES):
            continue
        if not (m := RELOC_TABLE_ENTRY.match(line)):
            continue
        reloc_type, value = m.group(1), m.group(2).strip()
        raw_target, addend = _strip_addend(value)
        target: Node | None = None
        if raw_target.startswith(".text"):
            if cur_rel_sec.startswith(".rodata") and reloc_type == "R_X86_64_PC32":
                continue
            target = _resolve_section_addr(cur_obj, raw_target, reloc_type, addend, text_ranges, is_code=False)
        elif not raw_target.startswith("."):
            cand = _resolve_node(cur_obj, raw_target, local_syms)
            if cand in defined_funcs:
                target = cand
        if target is not None:
            callers.setdefault(target, set()).add(("<data>", cur_rel_sec))

    beyond: dict[Node, set[str]] = {}
    cur_obj = objs[0]
    current: Node | None = None
    pending_ref: tuple[Node, Node] | None = None

    def flush_pending() -> None:
        nonlocal pending_ref
        if pending_ref is not None:
            src_node, dst_node = pending_ref
            callers.setdefault(dst_node, set()).add(src_node)
            callees.setdefault(src_node, set()).add(dst_node)
            pending_ref = None

    proc = subprocess.Popen(
        [objdump, "-dr", "--no-show-raw-insn", *objs],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    assert proc.stdout is not None
    for raw_line in proc.stdout:
        line = raw_line.rstrip("\r\n")
        if not line:
            continue
        c0 = line[0]
        if c0 == " " or c0 == "\t":
            if current is None:
                continue
            if "R_X86_64_" in line:
                if m := DIS_RELOC.match(line):
                    pending_ref = None
                    reloc_type, value = m.group(1), m.group(2).strip()
                    raw_target, addend = _strip_addend(value)
                    target = (
                        _resolve_section_addr(cur_obj, raw_target, reloc_type, addend, text_ranges, is_code=True)
                        if raw_target.startswith(".text")
                        else _resolve_node(cur_obj, raw_target, local_syms)
                    )
                    if target is not None and target != current:
                        callers.setdefault(target, set()).add(current)
                        callees.setdefault(current, set()).add(target)
                continue
            colon = line.find(":")
            if colon == -1:
                continue
            rest = line[colon + 1 :].lstrip()
            if not rest:
                continue
            flush_pending()
            sp = rest.find("\t")
            sp2 = rest.find(" ")
            if sp == -1 or (sp2 != -1 and sp2 < sp):
                sp = sp2
            mnem = rest if sp == -1 else rest[:sp]
            if _is_beyond_v2(mnem):
                beyond.setdefault(current, set()).add(mnem)
            if line.endswith(">"):
                if ref := REFERENCE.search(line):
                    target = _resolve_node(cur_obj, ref.group(1), local_syms)
                    if target != current:
                        pending_ref = (current, target)
            continue
        if line.endswith(">:"):
            if m := SYMBOL.match(line):
                sym_name = m.group(1)
                sym_node = _resolve_node(cur_obj, sym_name, local_syms)
                if sym_name.startswith(".L") and sym_node not in defined_funcs:
                    continue
                flush_pending()
                current = sym_node
                defined_funcs.add(current)
                defined_in.setdefault(current, cur_obj)
            continue
        if c0 == "D" and SECTION_HEADER.match(line):
            flush_pending()
            current = None
            continue
        if m := FILE_HEADER.match(line):
            flush_pending()
            cur_obj = m.group(1)
            current = None
            continue
    flush_pending()
    stderr_text = proc.stderr.read() if proc.stderr is not None else ""
    rc_proc = proc.wait()
    if rc_proc != 0:
        raise subprocess.CalledProcessError(rc_proc, proc.args, stderr=stderr_text)

    roots = {n for n in defined_funcs if any(r.search(n[1]) for r in TIER_ROOTS)}
    tier = set(roots)
    work = list(roots)
    while work:
        src = work.pop()
        for dst in callees.get(src, ()):
            if dst in defined_funcs and dst not in tier:
                cs = callers.get(dst)
                if cs and cs <= tier:
                    tier.add(dst)
                    work.append(dst)

    errors: list[str] = []
    label = objs[0] if len(objs) == 1 else os.path.dirname(objs[0]) or "."
    for n in sorted(beyond.keys() - tier):
        where = defined_in.get(n, label)
        errors.append(f"{where}: {_fmt_node(n)} holds {', '.join(sorted(beyond[n]))}")

    def _matches(pat: str, sym: str) -> bool:
        return pat in sym or pat in FILE_SCOPE.sub("::", sym)

    reaching = {n for n in roots if any(r in beyond for r in _reach(n, callees, tier))}
    if inlined:
        skipped = {n for n in roots if any(_matches(pat, n[1]) for pat in skips)}
        for pat in skips:
            if not any(_matches(pat, n[1]) for n in roots):
                errors.append(f"{label}: --inlined-skip {pat!r} matched no tier root")
        for n in sorted(roots - reaching - skipped):
            where = defined_in.get(n, label)
            errors.append(f"{where}: tier procedure {_fmt_node(n)} reaches no instruction past x86-64-v2")
    elif not reaching:
        errors.append(f"{label}: no tier procedure reaches an instruction past x86-64-v2")
    if not any(_matches(required, n[1]) for n in roots):
        errors.append(f"{label}: no {required} procedure in the disassembly")
    return (1 if errors else 0), errors


def main() -> int:
    if len(sys.argv) < 3:
        raise SystemExit("usage: tier_check.py OBJDUMP PATH... [--inlined] [--inlined-skip SUBSTR] [--require NAME]")
    objdump = sys.argv[1]
    inlined = False
    skips: list[str] = []
    required = "kernel::scan_v3:"
    paths: list[str] = []
    i = 2
    while i < len(sys.argv):
        arg = sys.argv[i]
        if arg == "--inlined":
            inlined = True
        elif arg == "--inlined-skip":
            if i + 1 >= len(sys.argv):
                raise SystemExit("--inlined-skip requires a pattern argument")
            i += 1
            skips.append(sys.argv[i])
        elif arg == "--require":
            if i + 1 >= len(sys.argv):
                raise SystemExit("--require requires a symbol argument")
            i += 1
            required = sys.argv[i]
        else:
            paths.append(arg)
        i += 1
    rc, errors = analyze(objdump, collect_objs(paths), inlined=inlined, required=required, inlined_skips=skips)
    for err in errors:
        print(err)
    return rc


if __name__ == "__main__":
    sys.exit(main())
