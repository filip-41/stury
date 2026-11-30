from __future__ import annotations

import dataclasses
import difflib
import hashlib
import re
import subprocess
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from .build import find_llvm_tool

SYMBOL_RE = re.compile(r"^[0-9a-f]+\s+<(.+)>:$")
INSN_RE = re.compile(r"^\s*[0-9a-f]+:\s+(\S+)")
LABEL_RE = re.compile(r"^<L\d+>:$")
# Strip absolute hex addresses before symbolic targets (`0x10002b000 <sym+0x10>` -> `<sym+...>`).
HEX_BEFORE_SYM_RE = re.compile(r"(#\s*)?0x[0-9a-fA-F]+\s+(<[^>]+>)")
HEX_OFFSET_IN_SYM_RE = re.compile(r"(<[^>+-]+)[+-](?:0x)?[0-9a-fA-F]+>")
RIP_REL_RE = re.compile(r"-?0x[0-9a-fA-F]+\(%rip\)")
ADRP_RE = re.compile(r"^adrp\s+(x\d+),\s+")
PAGEOFF_ADD_RE = re.compile(r"^(add\s+(x\d+),\s+\2,\s+)#0x[0-9a-fA-F]+$")
PAGEOFF_MEM_RE = re.compile(r"^((?:ldr|ldrb|ldrh|ldrsw|str|strb|strh)\s+\S+,\s+\[(x\d+),\s+)#0x[0-9a-fA-F]+(\])$")

# Runtime/stdlib prefixes excluded from default disassembly diff so stury & ad-hoc probe symbols stay focused.
RUNTIME_DENY_RE = re.compile(
    r"^_?(?:runtime|os|fmt|strconv|strconv_decimal|strings|unicode|utf8|io|bufio|mem|time|sync|"
    r"sys_\w+|reflect|math|bits|intrinsics|c|posix|darwin|linux|win32|base)::"
    r"|^___|^__stubs$|^_?start$|^_?_?dyld"
)


@dataclasses.dataclass(frozen=True)
class SymDiff:
    name: str
    insns_a: int
    insns_b: int
    body_changed: bool

    @property
    def delta(self) -> int:
        return self.insns_b - self.insns_a

    @property
    def pct(self) -> float:
        if self.insns_a == 0:
            return 100.0 if self.insns_b > 0 else 0.0
        return (self.insns_b - self.insns_a) / self.insns_a * 100.0


def _normalize_insn(raw: str, adrp_regs: set[str]) -> str:
    s = HEX_BEFORE_SYM_RE.sub(lambda m: f"{m.group(1) or ''}{m.group(2)}", raw)
    s = HEX_OFFSET_IN_SYM_RE.sub(r"\1+...>", s)
    s = RIP_REL_RE.sub("<rip+...>(%rip)", s)
    if m := ADRP_RE.match(s):
        adrp_regs.add(m.group(1))
        return s
    if adrp_regs:
        if m := PAGEOFF_ADD_RE.match(s):
            if m.group(2) in adrp_regs:
                adrp_regs.discard(m.group(2))
                return f"{m.group(1)}#<pageoff>"
        elif m := PAGEOFF_MEM_RE.match(s):
            if m.group(2) in adrp_regs:
                return f"{m.group(1)}#<pageoff>{m.group(3)}"
    return s


def _disassemble_symbols(
    objdump: str,
    binary: Path,
    *,
    include_pat: re.Pattern[str] | None,
    probe_pkg: str | None,
) -> tuple[dict[str, list[str]], dict[str, int]]:
    r = subprocess.run(
        [objdump, "-d", "--no-show-raw-insn", "--demangle", "--symbolize-operands", str(binary)],
        capture_output=True,
        text=True,
        check=True,
    )
    probe_prefix = f"_{probe_pkg}::" if probe_pkg else None
    probe_prefix_elf = f"{probe_pkg}::" if probe_pkg else None

    def _keep(name: str) -> bool:
        if include_pat is not None:
            return bool(include_pat.search(name))
        if name in ("main", "_main"):
            return True
        if probe_prefix and (name.startswith(probe_prefix) or name.startswith(probe_prefix_elf or "")):
            return True
        if "::" not in name:
            return False
        return not bool(RUNTIME_DENY_RE.match(name))

    lines_by_sym: dict[str, list[str]] = {}
    counts_by_sym: dict[str, int] = {}
    cur: str | None = None
    adrp_regs: set[str] = set()
    for line in r.stdout.splitlines():
        if m := SYMBOL_RE.match(line):
            name = m.group(1)
            adrp_regs.clear()
            if _keep(name):
                cur = name
                lines_by_sym.setdefault(cur, [])
                counts_by_sym.setdefault(cur, 0)
            else:
                cur = None
            continue
        if cur is None:
            continue
        stripped = line.strip()
        if LABEL_RE.match(stripped):
            adrp_regs.clear()
            lines_by_sym[cur].append(stripped)
            continue
        if INSN_RE.match(line):
            _, body = line.split(":", 1)
            lines_by_sym[cur].append("  " + _normalize_insn(body.strip(), adrp_regs))
            counts_by_sym[cur] += 1
    return lines_by_sym, counts_by_sym


def _format_asm(lines_by_sym: dict[str, list[str]], counts_by_sym: dict[str, int]) -> str:
    chunks: list[str] = []
    for name in sorted(lines_by_sym):
        chunks.append(f"<{name}> ({counts_by_sym[name]} insns):")
        chunks.extend(lines_by_sym[name])
        chunks.append("")
    return "\n".join(chunks)


def compare_disassembly(
    bin_a: Path,
    bin_b: Path,
    out_dir: Path,
    *,
    sym_regex: str | None = None,
    probe_pkg: str | None = None,
) -> tuple[list[SymDiff], Path | None, str | None]:
    """Saves normalized `a.asm`, `b.asm`, and `asm.diff` into `out_dir`, returning sorted per-symbol deltas."""
    objdump = find_llvm_tool("llvm-objdump", "OBJDUMP")
    if not objdump:
        return [], None, "llvm-objdump not found (set OBJDUMP=... to enable disassembly diff)"

    try:
        include_pat = re.compile(sym_regex) if sym_regex else None
    except re.error as exc:
        return [], None, f"invalid --sym regex {sym_regex!r}: {exc}"

    try:
        with ThreadPoolExecutor(max_workers=2) as pool:
            fut_a = pool.submit(_disassemble_symbols, objdump, bin_a, include_pat=include_pat, probe_pkg=probe_pkg)
            fut_b = pool.submit(_disassemble_symbols, objdump, bin_b, include_pat=include_pat, probe_pkg=probe_pkg)
            (lines_a, cnt_a), (lines_b, cnt_b) = fut_a.result(), fut_b.result()
    except subprocess.CalledProcessError as exc:
        return [], None, f"llvm-objdump failed: {(exc.stderr or exc.stdout or str(exc)).strip()}"

    text_a = _format_asm(lines_a, cnt_a)
    text_b = _format_asm(lines_b, cnt_b)
    out_dir.mkdir(parents=True, exist_ok=True)
    (out_dir / "a.asm").write_text(text_a, encoding="utf-8")
    (out_dir / "b.asm").write_text(text_b, encoding="utf-8")

    diff_lines = list(difflib.unified_diff(
        text_a.splitlines(keepends=True),
        text_b.splitlines(keepends=True),
        fromfile="a.asm",
        tofile="b.asm",
        n=3,
    ))
    diff_path = out_dir / "asm.diff"
    diff_path.write_text("".join(diff_lines), encoding="utf-8")

    all_names = sorted(set(lines_a) | set(lines_b))
    deltas = [
        SymDiff(
            name=n,
            insns_a=cnt_a.get(n, 0),
            insns_b=cnt_b.get(n, 0),
            body_changed=(lines_a.get(n) != lines_b.get(n)),
        )
        for n in all_names
    ]
    deltas.sort(key=lambda d: (-abs(d.delta), not d.body_changed, -max(d.insns_a, d.insns_b), d.name))
    return deltas, diff_path, None


# Sections of constant bytes that hold no addresses, so they compare across builds whatever the layout.
_CONST_SECTIONS = ("__TEXT,__const", "__TEXT,__cstring", "__TEXT,__literal16", ".rodata")


def code_fingerprint(binary: Path, *, probe_pkg: str | None = None) -> str | None:
    """Hashes a probe binary's normalized code and its constant data, or None without llvm-objdump.

    Two binaries with one fingerprint run the same instructions over the same constants.
    """
    objdump = find_llvm_tool("llvm-objdump", "OBJDUMP")
    if not objdump:
        return None
    lines, counts = _disassemble_symbols(objdump, binary, include_pat=None, probe_pkg=probe_pkg)
    h = hashlib.sha256(_format_asm(lines, counts).encode())
    for section in _CONST_SECTIONS:
        r = subprocess.run([objdump, "-s", f"--section={section}", str(binary)], capture_output=True, text=True)
        if r.returncode == 0:
            # Each dump line is `ADDR HEX... ASCII`: keep the bytes, drop the address.
            for line in r.stdout.splitlines():
                parts = line.split()
                if len(parts) > 1 and all(c in "0123456789abcdef" for c in parts[0]):
                    h.update(" ".join(parts[1:5]).encode())
    return h.hexdigest()
