"""Shared infrastructure for stury's external differential harnesses.

Zero mandatory third-party dependencies. ``run.py`` re-execs into
``bench/.venv/bin/python`` (including the main checkout's venv from a git
worktree) when optional packages are missing from the invoking interpreter.
Lazily compiles optional ``simdjson`` / ``yyjson`` stdin probes into
``build/diff_harness/`` when ``pkg-config`` and a C/C++ compiler are available.
"""

from __future__ import annotations

import atexit
import base64
import collections
import dataclasses
import hashlib
import importlib.metadata as md
import json
import math
import os
import shlex
import shutil
import subprocess
import sys
import threading
import weakref
from typing import Any, Optional

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
BUILD = os.path.join(ROOT, "build")
HARNESS_BUILD = os.path.join(BUILD, "diff_harness")
DEFAULT_REPRO_DIR = os.path.join(HARNESS_BUILD, "repro")

TOOLS_DIR = os.path.join(ROOT, "tools")
if TOOLS_DIR not in sys.path:
    sys.path.insert(0, TOOLS_DIR)

_MAX_STDERR_KEEP = 65536

_SIMDJSON_PROBE_SRC = r"""
#include <iostream>
#include <string>
#include <simdjson.h>

static void write_escaped(const char *s) {
    std::cout << '"';
    for (; *s; ++s) {
        unsigned char c = static_cast<unsigned char>(*s);
        if (c == '"' || c == '\\') std::cout << '\\' << *s;
        else if (c < 0x20) std::cout << ' ';
        else std::cout << *s;
    }
    std::cout << '"';
}

int main() {
    std::string data((std::istreambuf_iterator<char>(std::cin)),
                     std::istreambuf_iterator<char>());
    simdjson::padded_string padded(data);
    simdjson::dom::parser parser;
    simdjson::dom::element elem;
    auto err = parser.parse(padded).get(elem);
    if (err) {
        std::cout << "{\"ok\":false,\"err\":";
        write_escaped(simdjson::error_message(err));
        std::cout << "}\n";
        return 0;
    }
    std::cout << "{\"ok\":true}\n";
    return 0;
}
"""

_YYJSON_PROBE_SRC = r"""
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <yyjson.h>

static void write_escaped(const char *s) {
    putchar('"');
    for (; s && *s; ++s) {
        unsigned char c = (unsigned char)*s;
        if (c == '"' || c == '\\') { putchar('\\'); putchar(*s); }
        else if (c < 0x20) putchar(' ');
        else putchar(*s);
    }
    putchar('"');
}

int main(void) {
    size_t cap = 4096, len = 0;
    char *buf = (char *)malloc(cap + YYJSON_PADDING_SIZE);
    if (!buf) return 2;
    for (;;) {
        if (len + 4096 > cap) {
            cap *= 2;
            char *nb = (char *)realloc(buf, cap + YYJSON_PADDING_SIZE);
            if (!nb) { free(buf); return 2; }
            buf = nb;
        }
        size_t n = fread(buf + len, 1, 4096, stdin);
        len += n;
        if (n == 0) break;
    }
    memset(buf + len, 0, YYJSON_PADDING_SIZE);
    yyjson_read_err err;
    yyjson_doc *doc = yyjson_read_opts(buf, len, YYJSON_READ_NOFLAG, NULL, &err);
    if (!doc) {
        printf("{\"ok\":false,\"err\":");
        write_escaped(err.msg ? err.msg : "parse error");
        printf("}\n");
        free(buf);
        return 0;
    }
    size_t out_len = 0;
    char *out = yyjson_write(doc, YYJSON_WRITE_NOFLAG, &out_len);
    if (!out) {
        printf("{\"ok\":true}\n");
    } else {
        printf("{\"ok\":true,\"json\":");
        fwrite(out, 1, out_len, stdout);
        printf("}\n");
        free(out);
    }
    yyjson_doc_free(doc);
    free(buf);
    return 0;
}
"""


def _safe_terminate(proc: Optional[subprocess.Popen], drainer: Optional[threading.Thread] = None) -> None:
    if proc is None:
        return
    try:
        if proc.stdin and not proc.stdin.closed:
            proc.stdin.close()
    except Exception:
        pass
    try:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=2.0)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=2.0)
        else:
            proc.wait(timeout=1.0)
    except Exception:
        pass
    if drainer is not None:
        drainer.join(timeout=0.5)
    for stream in (proc.stdout, proc.stderr):
        try:
            if stream and not stream.closed:
                stream.close()
        except Exception:
            pass


def _start_stderr_drainer(proc: subprocess.Popen) -> tuple[list[str], threading.Thread]:
    """Drain ``proc.stderr`` on a daemon thread to avoid >64 KiB pipe deadlocks."""
    buf: list[str] = []
    size = 0

    def _drain() -> None:
        nonlocal size
        stream = proc.stderr
        if stream is None:
            return
        try:
            for chunk in iter(lambda: stream.read(4096), ""):
                if size < _MAX_STDERR_KEEP:
                    keep = chunk[: _MAX_STDERR_KEEP - size]
                    buf.append(keep)
                    size += len(keep)
        except Exception:
            pass

    t = threading.Thread(target=_drain, daemon=True)
    t.start()
    return buf, t


def _register_weak_close(obj: Any) -> None:
    ref = weakref.ref(obj)

    def _cb() -> None:
        inst = ref()
        if inst is not None:
            inst.close()

    atexit.register(_cb)


@dataclasses.dataclass
class Capability:
    name: str
    ok: bool
    detail: str
    path: Optional[str] = None


def _cmd_version(cmd: list[str]) -> str:
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=5)
        out = (r.stdout.strip() or r.stderr.strip()).splitlines()
        return out[0] if out else f"rc={r.returncode}"
    except Exception as e:
        return str(e)


def _compile_probe(
    name: str,
    pkg_name: str,
    compiler: str,
    ext: str,
    src_text: str,
    extra_flags: list[str],
) -> Capability:
    pkg_cfg = shutil.which("pkg-config")
    comp = shutil.which(compiler)
    if not pkg_cfg:
        return Capability(name, False, "pkg-config not found")
    if not comp:
        return Capability(name, False, f"{compiler} not found")
    chk = subprocess.run([pkg_cfg, "--exists", pkg_name], capture_output=True)
    if chk.returncode != 0:
        return Capability(name, False, f"{pkg_name} not found by pkg-config")
    ver = _cmd_version([pkg_cfg, "--modversion", pkg_name])
    cflags = shlex.split(subprocess.check_output([pkg_cfg, "--cflags", pkg_name], text=True))
    libs = shlex.split(subprocess.check_output([pkg_cfg, "--libs", pkg_name], text=True))

    os.makedirs(HARNESS_BUILD, exist_ok=True)
    src_path = os.path.join(HARNESS_BUILD, f"{name}_probe.{ext}")
    bin_path = os.path.join(HARNESS_BUILD, f"{name}_probe")
    stamp_path = os.path.join(HARNESS_BUILD, f"{name}_probe.sha256")
    digest = hashlib.sha256((src_text + "|" + ver + "|" + " ".join(cflags + libs)).encode()).hexdigest()

    if (
        os.path.isfile(bin_path)
        and os.access(bin_path, os.X_OK)
        and os.path.isfile(stamp_path)
        and open(stamp_path, encoding="utf-8").read().strip() == digest
    ):
        return Capability(name, True, f"{ver} ({os.path.relpath(bin_path, ROOT)})", path=bin_path)

    with open(src_path, "w", encoding="utf-8") as f:
        f.write(src_text)
    cmd = [comp, "-O2", *extra_flags, src_path, *cflags, *libs, "-o", bin_path]
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
    if r.returncode != 0:
        msg = (r.stderr.strip() or r.stdout.strip()).splitlines()
        return Capability(name, False, f"compile failed: {msg[0] if msg else 'unknown'}")
    with open(stamp_path, "w", encoding="utf-8") as f:
        f.write(digest + "\n")
    return Capability(name, True, f"{ver} ({os.path.relpath(bin_path, ROOT)})", path=bin_path)


def resolve_stury_bin(bin_arg: Optional[str], root: str = ROOT) -> str:
    if bin_arg:
        p = bin_arg if os.path.isabs(bin_arg) else os.path.join(root, bin_arg)
        if not os.path.isfile(p) or not os.access(p, os.X_OK):
            raise FileNotFoundError(f"stury binary not found or not executable: {p}")
        return p
    for rel in ("target/release/stury", "target/debug/stury", "build/stury"):
        p = os.path.join(root, rel)
        if os.path.isfile(p) and os.access(p, os.X_OK):
            return p
    raise FileNotFoundError(
        "no stury binary found (expected target/release/stury, target/debug/stury, or build/stury); run `cargo build --bin stury`"
    )


def normalize_value(v: Any, *, cbor2_mod: Any = None) -> Any:
    """Single normalization path for PyYAML, cbor2, and msgpack values."""
    if v is None or isinstance(v, (bool, int, float, str)):
        return v
    if isinstance(v, (bytes, bytearray, memoryview)):
        return base64.b64encode(bytes(v)).decode("ascii")
    if isinstance(v, (list, tuple, set)):
        return [normalize_value(x, cbor2_mod=cbor2_mod) for x in v]
    if isinstance(v, dict):
        out: dict[str, Any] = {}
        for k, val in v.items():
            if isinstance(k, str):
                ks = k
            elif isinstance(k, bool):
                ks = "true" if k else "false"
            elif isinstance(k, (bytes, bytearray)):
                ks = base64.b64encode(bytes(k)).decode("ascii")
            elif k is None:
                ks = "null"
            else:
                ks = str(k)
            out[ks] = normalize_value(val, cbor2_mod=cbor2_mod)
        return out
    if cbor2_mod is not None:
        if hasattr(v, "tag") and hasattr(v, "value"):
            return normalize_value(v.value, cbor2_mod=cbor2_mod)
        if v is getattr(cbor2_mod, "undefined", object()):
            return None
    if hasattr(v, "isoformat"):
        return v.isoformat()
    return str(v)


def strict_json_loads(raw: bytes | str) -> tuple[bool, Any]:
    """Parse strict RFC 8259 JSON, rejecting NaN/Infinity/-Infinity and invalid UTF-8."""
    def _reject(c: str) -> Any:
        raise ValueError(f"non-finite JSON constant: {c}")

    try:
        text = raw.decode("utf-8") if isinstance(raw, bytes) else raw
        return True, json.loads(text, parse_constant=_reject)
    except Exception as e:
        return False, str(e)


class Env:
    """Discovered external tools, Python packages, and compiled probes."""

    def __init__(self, stury_bin: str, root: str = ROOT) -> None:
        self.root = root
        self.stury_bin = stury_bin
        self.caps: dict[str, Capability] = {}
        self._discover()

    def _discover(self) -> None:
        stury_ver = _cmd_version([self.stury_bin, "--version"])
        self.caps["stury"] = Capability("stury", True, f"{stury_ver} ({os.path.relpath(self.stury_bin, self.root)})", path=self.stury_bin)

        for cap_name, exe, vargs in (
            ("jq", os.environ.get("JQ") or "jq", ["--version"]),
            ("duckdb", "duckdb", ["--version"]),
            ("xmllint", "xmllint", ["--version"]),
            ("xmlstarlet", "xmlstarlet", ["--version"]),
            ("yq", "yq", ["--version"]),
        ):
            p = shutil.which(exe)
            if p:
                p = os.path.abspath(p)
                self.caps[cap_name] = Capability(cap_name, True, _cmd_version([p, *vargs]), path=p)
            else:
                self.caps[cap_name] = Capability(cap_name, False, f"{exe} not found on PATH")

        import sqlite3
        self.caps["sqlite3"] = Capability("sqlite3", True, f"stdlib {sqlite3.sqlite_version}")
        try:
            import tomllib  # noqa: F401
            self.caps["tomllib"] = Capability("tomllib", True, "stdlib")
        except ImportError:
            self.caps["tomllib"] = Capability("tomllib", False, "tomllib unavailable (requires Python >=3.11)")

        for cap_name, mod_name, dist_name in (
            ("pyyaml", "yaml", "pyyaml"),
            ("cbor2", "cbor2", "cbor2"),
            ("tomli_w", "tomli_w", "tomli-w"),
            ("msgpack", "msgpack", "msgpack"),
        ):
            try:
                mod = __import__(mod_name)
                ver = getattr(mod, "__version__", None)
                if not ver:
                    try:
                        ver = md.version(dist_name)
                    except Exception:
                        ver = "installed"
                self.caps[cap_name] = Capability(cap_name, True, ver)
            except ImportError:
                self.caps[cap_name] = Capability(cap_name, False, "not installed in current python or bench/.venv")

        self.caps["simdjson"] = _compile_probe("simdjson", "simdjson", "clang++", "cpp", _SIMDJSON_PROBE_SRC, ["-std=c++17"])
        self.caps["yyjson"] = _compile_probe("yyjson", "yyjson", "clang", "c", _YYJSON_PROBE_SRC, ["-std=c11"])

    def has(self, name: str) -> bool:
        c = self.caps.get(name)
        return bool(c and c.ok)

    def path(self, name: str) -> Optional[str]:
        c = self.caps.get(name)
        return c.path if c and c.ok else None

    def missing_capabilities(self) -> list[Capability]:
        return [c for c in self.caps.values() if not c.ok]

    def print_capabilities(self, out=None) -> None:
        out = out or sys.stdout
        print("Capabilities:", file=out)
        for c in self.caps.values():
            line = f"  {c.name:<12} [OK]  {c.detail}" if c.ok else f"  {c.name:<12} [SKIPPED: {c.detail}]"
            print(line, file=out)


class ServeClient:
    """Persistent ``stury serve --stdio`` client with stderr draining and id verification."""

    def __init__(self, stury_bin: str, *, timeout: float = 15.0) -> None:
        self.stury_bin = stury_bin
        self.timeout = timeout
        self._lock = threading.Lock()
        self._next_id = 1
        self._proc: Optional[subprocess.Popen] = None
        self._stderr_buf: list[str] = []
        self._stderr_thread: Optional[threading.Thread] = None
        _register_weak_close(self)

    def _ensure(self) -> subprocess.Popen:
        if self._proc is None or self._proc.poll() is not None:
            self._proc = subprocess.Popen(
                [self.stury_bin, "serve", "--stdio"],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                encoding="utf-8",
            )
            self._stderr_buf, self._stderr_thread = _start_stderr_drainer(self._proc)
        return self._proc

    def _reset_proc(self, proc: subprocess.Popen) -> str:
        _safe_terminate(proc, self._stderr_thread)
        err = "".join(self._stderr_buf).strip()
        self._proc = None
        self._stderr_thread = None
        return err

    def request_raw(
        self,
        payload_json: str,
        timeout: Optional[float] = None,
        expected_id: Optional[int] = None,
    ) -> tuple[dict[str, Any], Optional[str]]:
        eff_timeout = self.timeout if timeout is None else timeout
        with self._lock:
            proc = self._ensure()
            assert proc.stdin is not None and proc.stdout is not None
            try:
                proc.stdin.write(payload_json + "\n")
                proc.stdin.flush()
            except BrokenPipeError:
                err = self._reset_proc(proc)
                return {"ok": False, "error": {"code": "CRASH", "message": f"broken pipe: {err}"}}, err or "broken pipe"
            try:
                line = self._readline(proc, eff_timeout)
            except TimeoutError:
                self._reset_proc(proc)
                raise
            if not line:
                rc = proc.poll()
                err = self._reset_proc(proc)
                note = f"exit={rc} {err}".strip()
                return {"ok": False, "error": {"code": "CRASH", "message": f"serve EOF: {note}"}}, note
            try:
                resp = json.loads(line)
            except json.JSONDecodeError as e:
                self._reset_proc(proc)
                return {"ok": False, "error": {"code": "BAD_JSON", "message": f"{e}: {line[:200]}"}}, f"bad json: {e}"
            if expected_id is not None and resp.get("id") != expected_id:
                self._reset_proc(proc)
                msg = f"id mismatch: expected {expected_id}, got {resp.get('id')}"
                return {"ok": False, "error": {"code": "PROTOCOL_ERROR", "message": msg}}, msg
            return resp, None

    def request(
        self,
        method: str | dict[str, Any],
        params: Optional[dict[str, Any]] = None,
        timeout: Optional[float] = None,
    ) -> dict[str, Any]:
        with self._lock:
            rid = self._next_id
            self._next_id += 1
        if isinstance(method, dict):
            req_method = method.get("method") or method.get("op")
            req_params = (
                method["params"]
                if "params" in method
                else {k: v for k, v in method.items() if k not in ("op", "method")}
            )
        else:
            req_method = method
            req_params = {} if params is None else params
        obj = {"jsonrpc": "2.0", "id": rid, "method": req_method, "params": req_params}
        resp, _ = self.request_raw(json.dumps(obj, ensure_ascii=False), timeout=timeout, expected_id=rid)
        return resp

    @staticmethod
    def _readline(proc: subprocess.Popen, timeout: float) -> str:
        result: list[str] = []

        def _read() -> None:
            assert proc.stdout is not None
            result.append(proc.stdout.readline())

        t = threading.Thread(target=_read, daemon=True)
        t.start()
        t.join(timeout)
        if t.is_alive():
            raise TimeoutError(f"stury serve request timed out after {timeout}s")
        return result[0] if result else ""

    def close(self) -> None:
        with self._lock:
            if self._proc is not None:
                self._reset_proc(self._proc)


def run_cli(
    bin_path: str,
    args: list[str],
    input_bytes: Optional[bytes] = None,
    timeout: float = 10.0,
    env: Optional[dict[str, str]] = None,
    cwd: Optional[str] = None,
) -> tuple[Optional[int], bytes, bytes]:
    """Run any CLI binary directly. Returns ``(returncode, stdout, stderr)``; ``returncode=None`` on timeout."""
    full_env = os.environ.copy()
    if env:
        full_env.update(env)
    try:
        r = subprocess.run(
            [bin_path, *args],
            input=input_bytes,
            capture_output=True,
            timeout=timeout,
            env=full_env,
            cwd=cwd,
        )
        return r.returncode, r.stdout, r.stderr
    except subprocess.TimeoutExpired:
        return None, b"", b"timeout"


def same_value(
    a: Any,
    b: Any,
    *,
    float_tol: float = 0.0,
    strict_signed_zero: bool = False,
) -> bool:
    if isinstance(a, bool) or isinstance(b, bool):
        return a is b
    if a is None or b is None:
        return a is None and b is None
    if isinstance(a, (int, float)) and isinstance(b, (int, float)):
        if isinstance(a, float) and math.isnan(a) and isinstance(b, float) and math.isnan(b):
            return True
        if isinstance(a, float) and math.isinf(a) and isinstance(b, float) and math.isinf(b):
            return (a > 0) == (b > 0)
        if a == b:
            if strict_signed_zero and a == 0 and isinstance(a, float) and isinstance(b, float):
                return math.copysign(1.0, a) == math.copysign(1.0, b)
            return True
        if float_tol > 0.0:
            fa, fb = float(a), float(b)
            if math.isfinite(fa) and math.isfinite(fb):
                return abs(fa - fb) <= float_tol * max(1.0, abs(fa), abs(fb))
        return False
    if isinstance(a, list) and isinstance(b, list):
        return len(a) == len(b) and all(
            same_value(x, y, float_tol=float_tol, strict_signed_zero=strict_signed_zero)
            for x, y in zip(a, b)
        )
    if isinstance(a, dict) and isinstance(b, dict):
        return a.keys() == b.keys() and all(
            same_value(a[k], b[k], float_tol=float_tol, strict_signed_zero=strict_signed_zero)
            for k in a
        )
    return type(a) is type(b) and a == b


@dataclasses.dataclass
class SuiteResult:
    name: str
    passed: int = 0
    ledger: int = 0
    skipped: int = 0
    failed: int = 0
    ledger_reasons: dict[str, int] = dataclasses.field(default_factory=lambda: collections.Counter())
    skip_reasons: list[str] = dataclasses.field(default_factory=list)
    failures: list[dict[str, Any]] = dataclasses.field(default_factory=list)
    elapsed_s: float = 0.0

    def note_ledger(self, reason: str) -> None:
        self.ledger += 1
        self.ledger_reasons[reason] += 1

    def note_skip(self, reason: str) -> None:
        self.skipped += 1
        if reason not in self.skip_reasons:
            self.skip_reasons.append(reason)

    def note_failure(self, case_id: str, kind: str, detail: str, repro_path: Optional[str] = None) -> None:
        self.failed += 1
        self.failures.append({"case_id": case_id, "kind": kind, "detail": detail, "repro": repro_path})


class ReproRecorder:
    """Writes reproducible failure artifacts under ``repro_dir``."""

    def __init__(self, repro_dir: str, seed: int, stury_bin: str) -> None:
        self.repro_dir = repro_dir
        self.seed = seed
        self.stury_bin = stury_bin
        self._count = 0

    def save(
        self,
        suite: str,
        case_id: str,
        kind: str,
        detail: str,
        *,
        repro_cmd: Optional[str] = None,
        artifacts: Optional[dict[str, bytes | str]] = None,
    ) -> str:
        self._count += 1
        safe_id = "".join(c if c.isalnum() or c in "-_." else "_" for c in f"{suite}_{case_id}")[:80]
        case_dir = os.path.join(self.repro_dir, f"{self._count:04d}_{safe_id}")
        os.makedirs(case_dir, exist_ok=True)
        saved_files: dict[str, str] = {}
        for fname, content in (artifacts or {}).items():
            fpath = os.path.join(case_dir, fname)
            if isinstance(content, bytes):
                with open(fpath, "wb") as f:
                    f.write(content)
            else:
                with open(fpath, "w", encoding="utf-8") as f:
                    f.write(content)
            saved_files[fname] = fpath
        meta = {
            "suite": suite,
            "case_id": case_id,
            "kind": kind,
            "seed": self.seed,
            "stury_bin": self.stury_bin,
            "detail": detail,
            "repro_cmd": repro_cmd or f"python3 tools/diff_harness/run.py --suites {suite} --seed {self.seed} --bin {shlex.quote(self.stury_bin)}",
            "artifacts": saved_files,
        }
        meta_path = os.path.join(case_dir, "repro.json")
        with open(meta_path, "w", encoding="utf-8") as f:
            json.dump(meta, f, indent=2, ensure_ascii=False)
        return case_dir


def print_summary(results: list[SuiteResult], out=None, show_failures: int = 5) -> None:
    out = out or sys.stdout
    print("\nSummary:", file=out)
    tot_pass = tot_led = tot_skip = tot_fail = 0
    for r in results:
        tot_pass += r.passed
        tot_led += r.ledger
        tot_skip += r.skipped
        tot_fail += r.failed
        status = "PASS" if r.failed == 0 else "FAIL"
        print(
            f"  [{status}] {r.name:<10} passed={r.passed} ledger={r.ledger} skipped={r.skipped} failed={r.failed} ({r.elapsed_s:.2f}s)",
            file=out,
        )
        for reason, n in sorted(r.ledger_reasons.items(), key=lambda kv: -kv[1])[:5]:
            print(f"         ledger {n:4d}  {reason}", file=out)
        for reason in r.skip_reasons:
            print(f"         skip: {reason}", file=out)
        for f in r.failures[:show_failures]:
            repro = f" (repro: {f['repro']})" if f.get("repro") else ""
            print(f"         FAIL {f['case_id']} [{f['kind']}]: {f['detail'][:300]}{repro}", file=out)
        if len(r.failures) > show_failures:
            print(f"         ... and {len(r.failures) - show_failures} more failure(s)", file=out)
    print(
        f"Total: passed={tot_pass} ledger={tot_led} skipped={tot_skip} failed={tot_fail}",
        file=out,
    )
