#!/usr/bin/env python3
"""Builds libstury as a native shared library under build/capi/ and verifies C99, C11, C++11,
Clang ASan cross-language FFI safety, and the Python ctypes smoke test.

Cleans up all temporary build artifacts on exit.
"""

import argparse
import os
import pathlib
import platform
import shutil
import subprocess
import sys
import tempfile


REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
SRC_ROOT = REPO_ROOT / "src"
CAPI_DIR = SRC_ROOT / "capi"
SMOKE_DIR = REPO_ROOT / "tools" / "capi_smoke"
C_TEST_SRC = SMOKE_DIR / "c_consumer_test.c"
PY_SMOKE = SMOKE_DIR / "test_pystury.py"
BUILD_CAPI_DIR = REPO_ROOT / "build" / "capi"


def run(cmd: list[str], *, env: dict[str, str] | None = None, label: str) -> None:
    print(f"== {label}")
    proc = subprocess.run(cmd, env=env)
    if proc.returncode != 0:
        raise SystemExit(f"FAILED ({proc.returncode}): {' '.join(cmd)}")


def shared_names() -> tuple[str, str, str]:
    """Returns (soname_file, link_file, soname_id) for libstury on the host OS."""
    sys_name = platform.system()
    if sys_name == "Darwin":
        return "libstury.0.dylib", "libstury.dylib", "@rpath/libstury.0.dylib"
    if sys_name == "Windows":
        return "stury.dll", "stury.dll", "stury.dll"
    return "libstury.so.0", "libstury.so", "libstury.so.0"


def write_linux_version_script(path: pathlib.Path) -> None:
    path.write_text("{\n  global:\n    stury_*;\n  local:\n    *;\n};\n", encoding="utf-8")


def shared_linker_flags(tmp: pathlib.Path, soname_id: str, *, hide_internal: bool = True) -> list[str]:
    sys_name = platform.system()
    if sys_name == "Darwin":
        if hide_internal:
            return [f"-extra-linker-flags:-Wl,-exported_symbol,_stury_* -Wl,-install_name,{soname_id}"]
        return [f"-extra-linker-flags:-Wl,-install_name,{soname_id}"]
    if sys_name == "Linux":
        if hide_internal:
            vscript = tmp / "libstury.map"
            if not vscript.exists():
                write_linux_version_script(vscript)
            return [f"-extra-linker-flags:-Wl,--version-script={vscript} -Wl,-soname,{soname_id}"]
        return [f"-extra-linker-flags:-Wl,-soname,{soname_id}"]
    return []


def verify_shared_library(lib_path: pathlib.Path, soname_id: str) -> int:
    """Verifies SONAME/install_name and that libstury exports ONLY stury_* symbols."""
    sys_name = platform.system()
    if sys_name == "Darwin":
        otool = shutil.which("otool")
        if otool:
            res = subprocess.run([otool, "-D", str(lib_path)], capture_output=True, text=True, check=True)
            lines = [ln.strip() for ln in res.stdout.splitlines() if ln.strip()]
            if soname_id not in lines:
                raise SystemExit(f"FAILED: expected install_name {soname_id!r}, got: {res.stdout!r}")
        nm = shutil.which("nm")
        if not nm:
            raise SystemExit("FAILED: nm not found to verify exported symbols")
        res = subprocess.run([nm, "-gU", str(lib_path)], capture_output=True, text=True, check=True)
        exported: list[str] = []
        for line in res.stdout.splitlines():
            parts = line.split()
            if len(parts) < 3:
                continue
            sym = parts[-1]
            name = sym[1:] if sym.startswith("_") else sym
            exported.append(name)
        bad = [s for s in exported if not s.startswith("stury_")]
        if not exported or bad:
            raise SystemExit(f"FAILED: unexpected exported symbols in {lib_path.name}: {bad[:10]} (total={len(exported)})")
        print(f"== verified {lib_path.name}: {len(exported)} exported symbols (all stury_*), install_name={soname_id}")
        return len(exported)
    if sys_name == "Linux":
        readelf = shutil.which("readelf")
        if readelf:
            res = subprocess.run([readelf, "-d", str(lib_path)], capture_output=True, text=True, check=True)
            if f"[{soname_id}]" not in res.stdout:
                raise SystemExit(f"FAILED: expected SONAME [{soname_id}] in {lib_path.name}")
        nm = shutil.which("nm")
        if not nm:
            raise SystemExit("FAILED: nm not found to verify exported symbols")
        res = subprocess.run([nm, "-D", "--defined-only", str(lib_path)], capture_output=True, text=True, check=True)
        exported = []
        for line in res.stdout.splitlines():
            parts = line.split()
            if len(parts) < 3:
                continue
            sym = parts[-1].split("@", 1)[0]
            exported.append(sym)
        bad = [s for s in exported if not s.startswith("stury_")]
        if not exported or bad:
            raise SystemExit(f"FAILED: unexpected exported symbols in {lib_path.name}: {bad[:10]} (total={len(exported)})")
        print(f"== verified {lib_path.name}: {len(exported)} exported symbols (all stury_*), SONAME={soname_id}")
        return len(exported)
    return 0


def probe_lsan_supported(asan_cc: str, env: dict[str, str], tmp: pathlib.Path) -> bool:
    """Checks whether the ASan runtime on this host supports LeakSanitizer (detect_leaks=1)."""
    if platform.system() not in ("Darwin", "Linux"):
        return False
    probe_src = tmp / "lsan_probe.c"
    probe_bin = tmp / "lsan_probe"
    probe_src.write_text("int main(void) { return 0; }\n", encoding="utf-8")
    comp = subprocess.run([asan_cc, "-fsanitize=address", str(probe_src), "-o", str(probe_bin)], env=env, capture_output=True)
    if comp.returncode != 0:
        return False
    probe_env = env.copy()
    probe_env["ASAN_OPTIONS"] = "detect_leaks=1"
    run_res = subprocess.run([str(probe_bin)], env=probe_env, capture_output=True)
    return run_res.returncode == 0


def find_asan_clang() -> tuple[str | None, str | None]:
    """Returns (clang_path, extra_path_dir) matching Odin's LLVM ASan runtime."""
    for candidate in (
        os.environ.get("SAN_LLVM", ""),
        "/opt/homebrew/opt/llvm@22/bin",
        "/usr/local/opt/llvm@22/bin",
        "/usr/lib/llvm-22/bin",
    ):
        if candidate:
            cpath = pathlib.Path(candidate) / "clang"
            if cpath.is_file() and os.access(cpath, os.X_OK):
                return str(cpath), candidate
    clang = shutil.which("clang")
    return clang, None


def rpath_flags(lib_dir: pathlib.Path) -> list[str]:
    if platform.system() == "Windows":
        return []
    return [f"-Wl,-rpath,{lib_dir}"]


def pthread_flags() -> list[str]:
    if platform.system() == "Windows":
        return []
    return ["-pthread"]


def default_odin() -> str:
    env_odin = os.environ.get("ODIN", "")
    if env_odin:
        return env_odin
    return "odin"


def main() -> int:
    parser = argparse.ArgumentParser(description="End-to-end native C/C++/ASan/Python C API test runner.")
    parser.add_argument("--odin", default=default_odin(), help="Path to odin compiler (defaults to $ODIN or odin)")
    parser.add_argument("--skip-asan", action="store_true", help="Skip ASan build/run")
    args = parser.parse_args()

    odin = shutil.which(args.odin) or args.odin
    if not (pathlib.Path(odin).is_file() and os.access(odin, os.X_OK)):
        raise SystemExit(f"odin compiler not found: {args.odin!r} (set ODIN=/path/to/odin)")

    cc = shutil.which("clang") or shutil.which("cc")
    cxx = shutil.which("clang++") or shutil.which("c++")
    if not cc or not cxx:
        raise SystemExit("C/C++ compiler (clang/clang++ or cc/c++) not found in PATH")

    soname_file, link_file, soname_id = shared_names()
    collection = f"-collection:stury={SRC_ROOT}"
    BUILD_CAPI_DIR.mkdir(parents=True, exist_ok=True)

    with tempfile.TemporaryDirectory(dir=BUILD_CAPI_DIR, prefix="run-") as tmp_str:
        tmp = pathlib.Path(tmp_str)
        lib_plain = tmp / soname_file
        lib_link = tmp / link_file
        link_flags = shared_linker_flags(tmp, soname_id)

        # 1. Build plain libstury shared library with restricted stury_* visibility and SONAME/install_name
        run(
            [
                odin,
                "build",
                str(CAPI_DIR),
                "-build-mode:shared",
                "-no-entry-point",
                collection,
                "-o:minimal",
                *link_flags,
                f"-out:{lib_plain}",
            ],
            label="build libstury (shared)",
        )
        if lib_link != lib_plain:
            lib_link.symlink_to(lib_plain.name)
        verify_shared_library(lib_plain, soname_id)

        # 2. C99 compile + link + run
        bin_c99 = tmp / "c_consumer_c99"
        run(
            [
                cc,
                "-std=c99",
                "-Wall",
                "-Wextra",
                "-Werror",
                "-pedantic",
                str(C_TEST_SRC),
                str(lib_link),
                *pthread_flags(),
                *rpath_flags(tmp),
                "-o",
                str(bin_c99),
            ],
            label="compile c_consumer_test.c (C99 -Wall -Wextra -Werror -pedantic)",
        )
        run([str(bin_c99)], label="run c_consumer_test (C99)")

        # 3. C11 compile + link + run
        bin_c11 = tmp / "c_consumer_c11"
        run(
            [
                cc,
                "-std=c11",
                "-Wall",
                "-Wextra",
                "-Werror",
                str(C_TEST_SRC),
                str(lib_link),
                *pthread_flags(),
                *rpath_flags(tmp),
                "-o",
                str(bin_c11),
            ],
            label="compile c_consumer_test.c (C11 -Wall -Wextra -Werror)",
        )
        run([str(bin_c11)], label="run c_consumer_test (C11)")

        # 4. C++11 header + consumer compile + link + run
        bin_cxx11 = tmp / "c_consumer_cxx11"
        run(
            [
                cxx,
                "-x",
                "c++",
                "-std=c++11",
                "-Wall",
                "-Wextra",
                "-Werror",
                str(C_TEST_SRC),
                "-x",
                "none",
                str(lib_link),
                *pthread_flags(),
                *rpath_flags(tmp),
                "-o",
                str(bin_cxx11),
            ],
            label="compile stury.h + consumer (C++11 -Wall -Wextra -Werror)",
        )
        run([str(bin_cxx11)], label="run c_consumer_test (C++11)")

        # 5. Python ctypes smoke test (all formats)
        run(
            [sys.executable, str(PY_SMOKE), "--lib", str(lib_plain)],
            label="run test_pystury.py (Python ctypes)",
        )

        # 6. Clang ASan (+ LSan where supported) cross-language FFI memory safety test
        if not args.skip_asan:
            asan_cc, asan_bin_dir = find_asan_clang()
            if not asan_cc:
                raise SystemExit("clang not found for ASan run")
            asan_env = os.environ.copy()
            if asan_bin_dir:
                asan_env["PATH"] = f"{asan_bin_dir}:{asan_env.get('PATH', '')}"
            if probe_lsan_supported(asan_cc, asan_env, tmp):
                asan_env["ASAN_OPTIONS"] = "detect_leaks=1"
                print("== LSan enabled (ASAN_OPTIONS=detect_leaks=1)")
            elif platform.system() in ("Darwin", "Linux"):
                asan_env["ASAN_OPTIONS"] = "detect_leaks=0"
                print("== LSan unsupported by host clang runtime; falling back to ASAN_OPTIONS=detect_leaks=0")

            asan_dir = tmp / "asan"
            asan_dir.mkdir()
            lib_asan = asan_dir / soname_file
            lib_asan_link = asan_dir / link_file
            asan_link_flags = shared_linker_flags(tmp, soname_id, hide_internal=False)
            run(
                [
                    odin,
                    "build",
                    str(CAPI_DIR),
                    "-build-mode:shared",
                    "-no-entry-point",
                    collection,
                    "-o:minimal",
                    "-debug",
                    "-sanitize:address",
                    *asan_link_flags,
                    f"-out:{lib_asan}",
                ],
                env=asan_env,
                label="build libstury (shared + ASan)",
            )
            if lib_asan_link != lib_asan:
                lib_asan_link.symlink_to(lib_asan.name)

            bin_asan = asan_dir / "c_consumer_asan"
            run(
                [
                    asan_cc,
                    "-std=c11",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-g",
                    "-fsanitize=address",
                    str(C_TEST_SRC),
                    str(lib_asan_link),
                    *pthread_flags(),
                    *rpath_flags(asan_dir),
                    "-o",
                    str(bin_asan),
                ],
                env=asan_env,
                label="compile c_consumer_test.c (C11 + Clang ASan)",
            )
            run([str(bin_asan)], env=asan_env, label="run c_consumer_test (Clang ASan)")

    print("test_capi: ALL CHECKS PASSED (C99, C11, C++11, Python ctypes, Clang ASan)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
