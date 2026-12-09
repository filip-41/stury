"""WebAssembly compile and Node.js runtime execution helpers."""

from __future__ import annotations

import os
import subprocess
import threading
from pathlib import Path

from .targets import BUILD_THREADS, CACHE_DIR, LINT_FLAGS, REPO_ROOT, find_llvm_tool, find_node

NODE_RUNNER_JS = """
const fs = require('fs');
const bytes = fs.readFileSync(process.argv[1]);
WebAssembly.instantiate(bytes, {}).then(({ instance }) => {
  const rc = instance.exports.run();
  if (rc !== 0) {
    console.error(`wasm probe failed with code ${rc}`);
    process.exit(1);
  }
}).catch((err) => {
  console.error(err);
  process.exit(1);
});
""".strip()


def _prune_wasm_cache(prefix: str, keep: Path, max_keep: int = 2) -> None:
    try:
        matches = [
            p for p in CACHE_DIR.glob(f"{prefix}*.wasm")
            if p != keep and not p.name.startswith(".") and p.is_file()
        ]
    except OSError:
        return
    if len(matches) < max_keep:
        return
    matches.sort(key=lambda p: p.stat().st_mtime_ns, reverse=True)
    for old in matches[max_keep - 1 :]:
        old.unlink(missing_ok=True)


def run_wasm_probe(
    odin: str,
    probe_pkg: str,
    features: str,
    key: str,
    *,
    opt: str = "speed",
) -> tuple[bool, str]:
    """Compiles a freestanding_wasm32 probe (reusing cached `.wasm`) and executes `run()` in Node.js."""
    node = find_node()
    if not node:
        return False, "node is required to execute Wasm probes (install Node.js or set NODE=...)"

    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    cache_prefix = f"{probe_pkg.replace('/', '-')}-{features.replace(',', '_')}-{opt}-"
    slug = f"{cache_prefix}{key[:12]}.wasm"
    out_wasm = CACHE_DIR / slug

    if not out_wasm.is_file():
        env = dict(os.environ)
        if wasm_ld := find_llvm_tool("wasm-ld", "WASM_LD"):
            ld_dir = str(Path(wasm_ld).parent)
            env["PATH"] = f"{ld_dir}{os.pathsep}{env.get('PATH', '')}"
        tmp_wasm = CACHE_DIR / f".{os.getpid()}-{threading.get_ident()}-{slug}"
        cmd = [
            odin,
            "build",
            str(REPO_ROOT / probe_pkg),
            "-no-entry-point",
            "-use-separate-modules",
            "-no-escape-analysis",
            BUILD_THREADS,
            *LINT_FLAGS,
            f"-o:{opt}",
            "-target:freestanding_wasm32",
            f"-target-features:{features}",
            "-extra-linker-flags:--export=run",
            f"-out:{tmp_wasm}",
        ]
        r = subprocess.run(cmd, cwd=REPO_ROOT, capture_output=True, text=True, encoding="utf-8", errors="replace", env=env)
        if r.returncode != 0:
            tmp_wasm.unlink(missing_ok=True)
            return False, ((r.stdout or "") + (r.stderr or "")).strip()
        try:
            os.replace(tmp_wasm, out_wasm)
        except OSError:
            tmp_wasm.unlink(missing_ok=True)
            if not out_wasm.is_file():
                raise
        _prune_wasm_cache(cache_prefix, out_wasm)

    try:
        run_res = subprocess.run(
            [node, "-e", NODE_RUNNER_JS, str(out_wasm)],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=60,
        )
    except subprocess.TimeoutExpired:
        return False, f"wasm probe timed out after 60s: {out_wasm.name}"
    if run_res.returncode != 0:
        return False, ((run_res.stdout or "") + (run_res.stderr or "")).strip()
    return True, ""
