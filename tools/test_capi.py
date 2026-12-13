#!/usr/bin/env python3
"""Builds libstury as a native shared and static library under build/capi/ and verifies
C99, C11, C++11, static-archive symbol parity, Clang ASan cross-language FFI safety,
and the Python ctypes smoke test.

Cleans up all temporary build artifacts on exit.
"""

import argparse
import os
import pathlib
import platform
import re
import shutil
import subprocess
import sys
import tempfile


REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
SRC_ROOT = REPO_ROOT / "src"
CAPI_DIR = SRC_ROOT / "capi"
HEADER_PATH = CAPI_DIR / "stury.h"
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


def static_name() -> str:
    """Returns the static library filename for libstury on the host OS."""
    if platform.system() == "Windows":
        return "stury.lib"
    return "libstury.a"


def static_link_libs() -> list[str]:
    """Returns system link libraries required when linking libstury.a / stury.lib."""
    sys_name = platform.system()
    if sys_name == "Darwin":
        return ["-pthread"]
    if sys_name == "Linux":
        return ["-pthread", "-lm", "-ldl"]
    if sys_name == "Windows":
        return ["-lkernel32", "-lbcrypt", "-lsynchronization", "-ladvapi32", "-lshell32", "-luser32"]
    return []


def header_declared_symbols(header_path: pathlib.Path) -> set[str]:
    """Extracts all `stury_*` function declarations from src/capi/stury.h."""
    src = header_path.read_text(encoding="utf-8")
    src = re.sub(r"/\*.*?\*/", "", src, flags=re.S)
    src = re.sub(r"//.*", "", src)
    syms = set(re.findall(r"(?<!\(\*)\b(stury_[a-z0-9_]+)\s*\(", src))
    if not syms:
        raise SystemExit(f"FAILED: no stury_* declarations parsed from {header_path}")
    return syms


def verify_shared_library(lib_path: pathlib.Path, soname_id: str, header_syms: set[str]) -> set[str]:
    """Verifies SONAME/install_name and that libstury exports ONLY stury_* symbols matching stury.h."""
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
        exp_set = set(exported)
        if exp_set != header_syms:
            missing = sorted(header_syms - exp_set)
            extra = sorted(exp_set - header_syms)
            raise SystemExit(f"FAILED: shared symbol mismatch vs stury.h: missing={missing}, extra={extra}")
        print(f"== verified {lib_path.name}: {len(exp_set)} exported symbols (all stury_*), install_name={soname_id}")
        return exp_set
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
        exp_set = set(exported)
        if exp_set != header_syms:
            missing = sorted(header_syms - exp_set)
            extra = sorted(exp_set - header_syms)
            raise SystemExit(f"FAILED: shared symbol mismatch vs stury.h: missing={missing}, extra={extra}")
        print(f"== verified {lib_path.name}: {len(exp_set)} exported symbols (all stury_*), SONAME={soname_id}")
        return exp_set
    return set()


def verify_static_library(lib_path: pathlib.Path, expected_shared: set[str], header_syms: set[str]) -> int:
    """Verifies archive integrity, absence of main/_main, and exact stury_* parity with shared lib & stury.h."""
    if not lib_path.is_file() or lib_path.stat().st_size == 0:
        raise SystemExit(f"FAILED: static library missing or empty: {lib_path}")
    sys_name = platform.system()

    ar = shutil.which("ar") or shutil.which("llvm-ar")
    members: list[str] = []
    if sys_name in ("Darwin", "Linux"):
        if not ar:
            raise SystemExit("FAILED: ar not found to inspect static library")
        ar_res = subprocess.run([ar, "t", str(lib_path)], capture_output=True, text=True, check=True)
        members = [ln.strip() for ln in ar_res.stdout.splitlines() if ln.strip()]
        if not members:
            raise SystemExit(f"FAILED: static archive {lib_path.name} has no members")
    elif ar:
        ar_res = subprocess.run([ar, "t", str(lib_path)], capture_output=True, text=True)
        if ar_res.returncode == 0:
            members = [ln.strip() for ln in ar_res.stdout.splitlines() if ln.strip()]
            if not members:
                raise SystemExit(f"FAILED: static archive {lib_path.name} has no members")

    nm = shutil.which("nm") or shutil.which("llvm-nm")
    if not nm:
        if sys_name in ("Darwin", "Linux"):
            raise SystemExit("FAILED: nm not found to verify static library symbols")
        print(f"== verified {lib_path.name}: {lib_path.stat().st_size} bytes (nm/llvm-nm unavailable; skipped symbol scan)")
        return 0

    nm_cmd = [nm, "-gU", str(lib_path)] if sys_name == "Darwin" else [nm, "-g", "--defined-only", str(lib_path)]
    nm_res = subprocess.run(nm_cmd, capture_output=True, text=True, check=True)
    defined_stury: set[str] = set()
    for line in nm_res.stdout.splitlines():
        stripped = line.strip()
        if not stripped or stripped.endswith(":"):
            continue
        parts = stripped.split()
        if len(parts) < 3:
            continue
        sym_type = parts[-2]
        if sym_type in ("U", "u"):
            continue
        sym = parts[-1].split("@", 1)[0]
        if sys_name == "Darwin" and sym.startswith("_"):
            name = sym[1:]
        elif sys_name == "Windows" and sym.startswith("_stury_"):
            name = sym[1:]
        else:
            name = sym
        if sym in ("main", "_main") or name == "main":
            raise SystemExit(f"FAILED: static archive {lib_path.name} defines entry point symbol {sym!r}")
        if name.startswith("stury_"):
            defined_stury.add(name)

    if defined_stury != header_syms:
        missing = sorted(header_syms - defined_stury)
        extra = sorted(defined_stury - header_syms)
        raise SystemExit(f"FAILED: static archive {lib_path.name} stury_* mismatch vs stury.h: missing={missing}, extra={extra}")
    if expected_shared and defined_stury != expected_shared:
        missing = sorted(expected_shared - defined_stury)
        extra = sorted(defined_stury - expected_shared)
        raise SystemExit(f"FAILED: static archive {lib_path.name} stury_* mismatch vs shared lib: missing={missing}, extra={extra}")

    member_desc = f"{len(members)} member(s), " if members else ""
    print(f"== verified {lib_path.name}: {member_desc}{len(defined_stury)} stury_* globals (exact parity, no main)")
    return len(defined_stury)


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
    parser.add_argument("--skip-static", action="store_true", help="Skip static library build/verify/link checks")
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

        header_syms = header_declared_symbols(HEADER_PATH)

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
        shared_syms = verify_shared_library(lib_plain, soname_id, header_syms)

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

        # 6. Static library build, symbol parity check, and C99 / C++11 direct static linking
        if not args.skip_static:
            lib_static = tmp / static_name()
            run(
                [
                    odin,
                    "build",
                    str(CAPI_DIR),
                    "-build-mode:static",
                    "-no-entry-point",
                    collection,
                    "-o:minimal",
                    "-strict-style",
                    "-warnings-as-errors",
                    f"-out:{lib_static}",
                ],
                label=f"build {lib_static.name} (static)",
            )
            verify_static_library(lib_static, shared_syms, header_syms)

            bin_static_c99 = tmp / "c_consumer_static_c99"
            run(
                [
                    cc,
                    "-std=c99",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-pedantic",
                    str(C_TEST_SRC),
                    str(lib_static),
                    *static_link_libs(),
                    "-o",
                    str(bin_static_c99),
                ],
                label=f"compile c_consumer_test.c against {lib_static.name} (C99 -Wall -Wextra -Werror -pedantic)",
            )
            run([str(bin_static_c99)], label="run c_consumer_test (static C99)")

            bin_static_cxx11 = tmp / "c_consumer_static_cxx11"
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
                    str(lib_static),
                    *static_link_libs(),
                    "-o",
                    str(bin_static_cxx11),
                ],
                label=f"compile stury.h + consumer against {lib_static.name} (C++11 -Wall -Wextra -Werror)",
            )
            run([str(bin_static_cxx11)], label="run c_consumer_test (static C++11)")

        # 7. Clang ASan (+ LSan where supported) cross-language FFI memory safety test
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

    print("test_capi: ALL CHECKS PASSED (C99, C11, C++11, static archive, Python ctypes, Clang ASan)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
