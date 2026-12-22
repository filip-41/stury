from __future__ import annotations

import argparse
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
from pathlib import Path

from .graph import (
    COSTS_PATH,
    RepoPackages,
    StampStore,
    compiler_identity,
    committed_costs,
    discover_deep_tests,
    discover_packages,
    hash_packages,
    imports_package,
    changed_files,
    select_for_sanitizer,
    target_arch,
    target_os,
)
from .layers import QUERY_FRONTENDS, check_layers, check_test_deadlines
from .sched import Job, run_jobs, shard_jobs
from .targets import (
    BUILD_DIR,
    BUILD_THREADS,
    CACHE_DIR,
    CHECK_THREADS,
    CROSS_TARGETS,
    DEEP_SPEED_SLOTS,
    EXE_SUFFIX,
    FREESTANDING_TARGETS,
    HOST_ARCH,
    HOST_OS,
    LINT_FLAGS,
    REPO_ROOT,
    SPEED_SLOTS,
    SRC_ROOT,
    TIER_SPECS,
    TierSpec,
    find_llvm_tool,
    find_odin,
    has_rosetta,
    sanitizer_env,
    test_defines,
)
from .tier_check import analyze as analyze_tiers, collect_objs
from .wasm import run_wasm_probe

VALID_TARGETS = ("host", "x86", "wasm", "all")
VALID_OPTS = ("none", "minimal", "speed")


def _format_exit_status(returncode: int) -> str:
    if returncode < 0:
        sig = -returncode
        try:
            name = signal.Signals(sig).name
            return f"killed by signal {name} ({returncode})"
        except ValueError:
            if os.name == "posix":
                return f"killed by signal {sig} ({returncode})"
    return f"exited with code {returncode}"


def _run_cmd(cmd: list[str], *, env: dict[str, str] | None = None) -> tuple[bool, str]:
    r = subprocess.run(cmd, cwd=REPO_ROOT, capture_output=True, text=True, encoding="utf-8", errors="replace", env=env)
    if r.returncode != 0:
        out = ((r.stdout or "") + (r.stderr or "")).strip()
        status = _format_exit_status(r.returncode)
        return False, f"{out}\n{status}" if out else status
    return True, ""


def _parse_csv(raw: str, valid: tuple[str, ...], flag: str) -> tuple[str, ...]:
    items = tuple(dict.fromkeys(part.strip() for part in raw.split(",") if part.strip()))
    if not items:
        raise SystemExit(f"{flag} must not be empty")
    bad = [x for x in items if x not in valid]
    if bad:
        raise SystemExit(f"invalid {flag} value(s): {', '.join(bad)} (choose from: {', '.join(valid)})")
    return items


def _timing_pkg_exists(name: str) -> bool:
    if name == "layers+deadlines":
        return True
    rest = name.split(":", 1)[1] if ":" in name else ""
    if rest.startswith(("address:", "thread:")):
        rest = rest.split(":", 1)[1]
    pkg = rest.split("(", 1)[0]
    if not pkg or not (REPO_ROOT / pkg).exists():
        return False
    if name.startswith("deep:") and (REPO_ROOT / pkg / "deep").is_dir():
        return False
    return True


def write_costs(stamps: StampStore) -> None:
    """Writes local timings for active packages as shard weights. Checks are left out: they cost under a second."""
    costs = {
        name: max(0.1, round(sec, 1))
        for name, sec in sorted(stamps.timings.items())
        if not name.startswith("check:") and _timing_pkg_exists(name)
    }
    COSTS_PATH.write_text(json.dumps(costs, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(f"wrote {len(costs)} costs to {COSTS_PATH.relative_to(REPO_ROOT)}")


def _parse_shard(raw: str) -> tuple[int, int]:
    index, sep, count = raw.partition("/")
    if not (sep and index.isdigit() and count.isdigit() and 1 <= int(index) <= int(count)):
        raise argparse.ArgumentTypeError(f"{raw!r} is not K/N with 1 <= K <= N")
    return int(index), int(count)


def _prune_bin_cache(prefix: str, keep: Path, max_keep: int = 2) -> None:
    """Bounds `build/cache/` growth by keeping at most `max_keep` binaries per cache prefix."""
    try:
        matches: list[tuple[int, Path]] = []
        for p in CACHE_DIR.glob(f"{prefix}*{EXE_SUFFIX}"):
            if p == keep or p.name.startswith(".") or p.suffix == ".dSYM":
                continue
            try:
                st = p.stat()
            except OSError:
                continue
            matches.append((st.st_mtime_ns, p))
    except OSError:
        return
    if len(matches) < max_keep:
        return
    matches.sort(key=lambda item: item[0], reverse=True)
    for _, old in matches[max_keep - 1 :]:
        old.unlink(missing_ok=True)
        shutil.rmtree(Path(f"{old}.dSYM"), ignore_errors=True)


def _ensure_cli_minimal_bin(odin: str, cid: str) -> tuple[bool, Path | None, str]:
    """Builds and caches a host `-o:minimal` CLI binary for subprocess tests in `src/cli/test`."""
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    cli_key = hash_packages(("src/cli",), (HOST_ARCH,), f"cli-bin|{cid}|{HOST_OS}_{HOST_ARCH}|minimal", oses=(HOST_OS,))
    cache_prefix = f"stury-cli-host-minimal-"
    bin_path = CACHE_DIR / f"{cache_prefix}{cli_key[:12]}{EXE_SUFFIX}"
    if bin_path.is_file():
        return True, bin_path, ""
    tmp_path = CACHE_DIR / f".{os.getpid()}-{threading.get_ident()}-{cache_prefix}{cli_key[:12]}{EXE_SUFFIX}"
    tmp_dsym = Path(f"{tmp_path}.dSYM")
    bin_dsym = Path(f"{bin_path}.dSYM")
    cmd = [
        odin,
        "build",
        str(REPO_ROOT / "src/cli"),
        f"-collection:stury={SRC_ROOT}",
        "-o:minimal",
        "-strict-style",
        "-warnings-as-errors",
        BUILD_THREADS,
        f"-out:{tmp_path}",
    ]
    if HOST_OS == "windows":
        cmd.append("-extra-linker-flags:/STACK:8388608")
    ok, err = _run_cmd(cmd)
    if not ok:
        tmp_path.unlink(missing_ok=True)
        shutil.rmtree(tmp_dsym, ignore_errors=True)
        return False, None, err
    try:
        os.replace(tmp_path, bin_path)
        if tmp_dsym.is_dir():
            shutil.rmtree(bin_dsym, ignore_errors=True)
            try:
                os.replace(tmp_dsym, bin_dsym)
            except OSError:
                shutil.rmtree(tmp_dsym, ignore_errors=True)
    except OSError:
        tmp_path.unlink(missing_ok=True)
        shutil.rmtree(tmp_dsym, ignore_errors=True)
        if not bin_path.is_file():
            raise
    _prune_bin_cache(cache_prefix, bin_path)
    return True, bin_path, ""


def _build_and_run_odin_test(
    odin: str,
    pkg: str,
    key: str,
    *,
    opt: str,
    target: str | None = None,
    separate_modules: bool = False,
    vet: bool = False,
    no_escape: bool = False,
    sanitize: str | None = None,
    rounds: int | None = None,
    seed: int | None = None,
    tier: int | None = None,
    threads: int | None = None,
    names: str | None = None,
    timeout: int = 120,
    run_prefix: tuple[str, ...] = (),
    cid: str = "",
) -> tuple[bool, str]:
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    slug = pkg.replace("/", "-")
    tier_tag = "auto" if tier is None else f"t{tier}"
    variant = f"{target or 'host'}-{tier_tag}-{sanitize or 'plain'}"
    cache_prefix = f"{slug}-{variant}-{opt}-"
    bin_path = CACHE_DIR / f"{cache_prefix}{key[:12]}{EXE_SUFFIX}"
    env = sanitizer_env() if sanitize else None
    if pkg == "src/cli/test" and target is None and sanitize is None and not os.environ.get("STURY_BINARY"):
        ok_cli, cli_bin, cli_err = _ensure_cli_minimal_bin(odin, cid or compiler_identity(odin))
        if not ok_cli or cli_bin is None:
            return False, cli_err
        env = dict(env if env is not None else os.environ)
        env["STURY_BINARY"] = str(cli_bin)

    if not bin_path.is_file():
        tmp_path = CACHE_DIR / f".{os.getpid()}-{threading.get_ident()}-{cache_prefix}{key[:12]}{EXE_SUFFIX}"
        tmp_dsym = Path(f"{tmp_path}.dSYM")
        bin_dsym = Path(f"{bin_path}.dSYM")
        cmd = [
            odin,
            "build",
            str(REPO_ROOT / pkg),
            "-build-mode:test",
            f"-o:{opt}",
            *test_defines(
                timeout_seconds=timeout,
                parallel_from_zero=imports_package(pkg, "lib/ops/build", target=target) or imports_package(pkg, "lib/ops/typed", target=target),
                rounds=rounds,
                seed=seed,
                tier=tier,
                threads=threads,
                names=names,
            ),
            f"-out:{tmp_path}",
        ]
        if vet:
            cmd.extend(LINT_FLAGS[1:])  # collection already passed in test_defines
        if no_escape:
            cmd.append("-no-escape-analysis")
        if target:
            cmd.append(f"-target:{target}")
        if separate_modules:
            cmd.append("-use-separate-modules")
        if sanitize:
            cmd.extend(["-debug", f"-sanitize:{sanitize}", "-thread-count:4"])
        else:
            cmd.append(BUILD_THREADS)
        if HOST_OS == "windows" and not target:
            # Match POSIX's 8 MiB thread stack reserve so deep corpus tests do not hit Windows' 1 MiB PE default.
            cmd.append("-extra-linker-flags:/STACK:8388608")
        ok, err = _run_cmd(cmd, env=env)
        if not ok:
            tmp_path.unlink(missing_ok=True)
            shutil.rmtree(tmp_dsym, ignore_errors=True)
            return False, err
        try:
            os.replace(tmp_path, bin_path)
            if tmp_dsym.is_dir():
                shutil.rmtree(bin_dsym, ignore_errors=True)
                try:
                    os.replace(tmp_dsym, bin_dsym)
                except OSError:
                    shutil.rmtree(tmp_dsym, ignore_errors=True)
        except OSError:
            tmp_path.unlink(missing_ok=True)
            shutil.rmtree(tmp_dsym, ignore_errors=True)
            if not bin_path.is_file():
                raise
        _prune_bin_cache(cache_prefix, bin_path)

    run_cmd = [*run_prefix, str(bin_path)]
    return _run_cmd(run_cmd, env=env)


def _match_pkgs(available: tuple[str, ...], wanted: list[str]) -> tuple[str, ...]:
    if not wanted:
        return available
    norm = [w.rstrip("/") for w in wanted]
    def _hit(p: str, w: str) -> bool:
        if p == w or p.startswith(w + "/"):
            return True
        if p.startswith("src/"):
            sp = p[4:]
            if sp == w or sp.startswith(w + "/"):
                return True
        return False
    return tuple(p for p in available if any(_hit(p, w) for w in norm))


def _discover_bench_targets() -> list[tuple[str, Path, bool, bool]]:
    """Returns `(rel_label, path, is_file, no_entry)` for `bench/harness` and committed `bench/probes/*`."""
    bench_root = REPO_ROOT / "bench"
    found: list[tuple[str, Path, bool, bool]] = []
    harness_dir = bench_root / "harness"
    if harness_dir.is_dir() and any(harness_dir.glob("*.odin")):
        found.append(("bench/harness", harness_dir, False, True))
    probes_dir = bench_root / "probes"
    if probes_dir.is_dir():
        for entry in sorted(probes_dir.iterdir()):
            if entry.name.startswith("."):
                continue
            if entry.is_dir() and any(entry.glob("*.odin")):
                found.append((f"bench/probes/{entry.name}", entry, False, False))
            elif entry.is_file() and entry.suffix == ".odin":
                found.append((f"bench/probes/{entry.name}", entry, True, False))
    return found


def _validate_pkg_filter(pkgs: RepoPackages, wanted: list[str], *, include_bench: bool = False) -> None:
    if not wanted:
        return
    pool = pkgs.all_pkgs
    if include_bench:
        pool = pool + tuple(label for label, _, _, _ in _discover_bench_targets())
    if not _match_pkgs(pool, wanted):
        raise SystemExit(f"no root packages match: {', '.join(wanted)} (available: {', '.join(pool)})")


def _layers_job(pkgs: RepoPackages, cid: str) -> Job:
    key = hash_packages(pkgs.all_pkgs, (), f"layers|{cid}", all_files=True)

    def _fn() -> tuple[bool, str]:
        errs = check_layers()
        errs.extend(check_test_deadlines(pkgs.test))
        return (len(errs) == 0), "\n".join(errs)

    return Job("layers+deadlines", key, _fn)


def _check_jobs(
    odin: str,
    cid: str,
    pkgs: RepoPackages,
    *,
    pkg_filter: list[str],
    skip_host_tests: set[str],
) -> list[Job]:
    jobs: list[Job] = []
    lib_pkgs = _match_pkgs(pkgs.lib, pkg_filter)
    test_pkgs = _match_pkgs(pkgs.test, pkg_filter)
    vet_sig = " ".join(LINT_FLAGS[1:])  # omit repo-root collection path for worktree-shared stamps
    host_target = f"{HOST_OS}_{HOST_ARCH}"
    cross_targets = tuple(t for t in CROSS_TARGETS if t != host_target)

    def add_check(pkg: str, tgt: str | None, *, entry_point: bool = False) -> None:
        arch = target_arch(tgt) if tgt else HOST_ARCH
        os_name = target_os(tgt) if tgt else HOST_OS
        label = f"check:{pkg}" if not tgt else f"check:{pkg}({tgt})"
        extra = f"check|{cid}|{pkg}|{tgt or host_target}|ep={entry_point}|{vet_sig}"
        key = hash_packages((pkg,), (arch,), extra, oses=(os_name,))

        def _fn(p: str = pkg, t: str | None = tgt, ep: bool = entry_point) -> tuple[bool, str]:
            cmd = [odin, "check", str(REPO_ROOT / p), *LINT_FLAGS, CHECK_THREADS]
            if not ep:
                cmd.insert(3, "-no-entry-point")
            if t:
                # Host check/test already runs full escape analysis; cross-target checks emit no code.
                cmd.extend([f"-target:{t}", "-no-escape-analysis"])
            return _run_cmd(cmd)

        jobs.append(Job(label, key, _fn))

    for p in lib_pkgs:
        add_check(p, None)
        for tgt in cross_targets:
            add_check(p, tgt)
        sp = p[4:] if p.startswith("src/") else p
        if sp.startswith("lib/base/"):
            for tgt in FREESTANDING_TARGETS:
                add_check(p, tgt)
        elif sp.startswith(("lib/core/", "lib/ops/", "lib/schema/", "lib/codec/")) or sp in QUERY_FRONTENDS:
            # Format packages use `#must_tail` (needing `-target-features:tail-call`, which `odin check` does not
            # accept) and are built and executed on wasm32 via `test/probes/wasm_*`.
            add_check(p, "freestanding_wasm32")

    for p in test_pkgs:
        if p not in skip_host_tests:
            add_check(p, None)
        for tgt in cross_targets:
            add_check(p, tgt)

    if pkgs.has_cli and (not pkg_filter or _match_pkgs(("src/cli",), pkg_filter)):
        add_check("src/cli", None, entry_point=True)
        for tgt in cross_targets:
            add_check("src/cli", tgt, entry_point=True)

    # Host-only check for fuzz harnesses (keeps `make check` fast without 5x cross-checks).
    for p in _match_pkgs(pkgs.fuzz, pkg_filter):
        fuzz_col = f"-collection:fuzz={REPO_ROOT / 'test' / 'fuzz'}"
        label = f"check:{p}"
        extra = f"check|{cid}|{p}|{host_target}|ep=False|{vet_sig}|fuzz"
        key = hash_packages((p,), (HOST_ARCH,), extra, oses=(HOST_OS,))

        def _fn(pkg: str = p, fcol: str = fuzz_col) -> tuple[bool, str]:
            cmd = [odin, "check", str(REPO_ROOT / pkg), "-no-entry-point", fcol, *LINT_FLAGS, CHECK_THREADS]
            return _run_cmd(cmd)

        jobs.append(Job(label, key, _fn))

    return jobs


def _bench_check_jobs(odin: str, cid: str, pkg_filter: list[str]) -> list[Job]:
    """Stamped strict `odin check` jobs for `bench/harness` and committed `bench/probes/*`."""
    bench_root = REPO_ROOT / "bench"
    targets = _discover_bench_targets()
    if pkg_filter:
        wanted = set(_match_pkgs(tuple(t[0] for t in targets), pkg_filter))
        targets = [t for t in targets if t[0] in wanted]

    vet_sig = " ".join(LINT_FLAGS[1:])
    host_target = f"{HOST_OS}_{HOST_ARCH}"
    jobs: list[Job] = []
    for rel_label, path, is_file, no_entry in targets:
        extra = f"bench-check|{cid}|{rel_label}|{host_target}|file={is_file}|ne={no_entry}|{vet_sig}"
        key = hash_packages((rel_label,), (HOST_ARCH,), extra, oses=(HOST_OS,))

        def _fn(p: Path = path, is_f: bool = is_file, ne: bool = no_entry) -> tuple[bool, str]:
            cmd = [
                odin,
                "check",
                str(p),
                f"-collection:bench={bench_root}",
                *LINT_FLAGS,
                CHECK_THREADS,
            ]
            if is_f:
                cmd.append("-file")
            if ne:
                cmd.append("-no-entry-point")
            return _run_cmd(cmd)

        jobs.append(Job(f"check:{rel_label}", key, _fn))
    return jobs


def _tier_check_jobs(odin: str, cid: str, pkgs: RepoPackages, pkg_filter: list[str]) -> list[Job]:
    objdump = find_llvm_tool("llvm-objdump", "OBJDUMP")
    if not objdump:
        return [Job("tiers:missing-objdump", "none", lambda: (False, "llvm-objdump not found (set OBJDUMP=...)"), stampable=False)]

    active = [TIER_SPECS[p] for p in pkgs.test if p in TIER_SPECS]
    if pkg_filter:
        wanted = set(_match_pkgs(pkgs.test, pkg_filter))
        active = [s for s in active if s.pkg in wanted]

    # Package vetting is already covered by `_check_jobs` for `linux_amd64`.
    base_flags = (f"-collection:stury={SRC_ROOT}", "-terse-errors", "-max-error-count:500", BUILD_THREADS)
    jobs: list[Job] = []
    for spec in active:
        slug = spec.pkg.replace("/", "-")

        none_extra = f"tier-check|{cid}|{spec.pkg}|none|{spec.require}"
        none_key = hash_packages((spec.pkg,), ("amd64",), none_extra, oses=("linux",))

        def _fn_none(sp: TierSpec = spec, od: str = objdump, sl: str = slug) -> tuple[bool, str]:
            BUILD_DIR.mkdir(parents=True, exist_ok=True)
            with tempfile.TemporaryDirectory(dir=BUILD_DIR, prefix=f"tiers-{sl}-none-") as tmp:
                none_dir = Path(tmp)
                ok, err = _run_cmd([
                    odin, "test", str(REPO_ROOT / sp.pkg),
                    "-build-mode:obj", "-use-separate-modules", "-target:linux_amd64", "-o:none",
                    "-no-escape-analysis",
                    *base_flags, f"-out:{none_dir / 'm.o'}",
                ])
                if not ok:
                    return False, err
                rc, errs = analyze_tiers(od, collect_objs([str(none_dir)]), inlined=False, required=sp.require)
                return rc == 0, "\n".join(errs)

        jobs.append(Job(f"tiers:{spec.pkg}(none)", none_key, _fn_none, slots=1))

        spd_extra = f"tier-check|{cid}|{spec.pkg}|speed|{spec.require}|{spec.separate_speed}|{spec.inlined_skips}"
        spd_key = hash_packages((spec.pkg,), ("amd64",), spd_extra, oses=("linux",))

        def _fn_speed(sp: TierSpec = spec, od: str = objdump, sl: str = slug) -> tuple[bool, str]:
            BUILD_DIR.mkdir(parents=True, exist_ok=True)
            with tempfile.TemporaryDirectory(dir=BUILD_DIR, prefix=f"tiers-{sl}-speed-") as tmp:
                tmp_path = Path(tmp)
                if sp.separate_speed:
                    ok, err = _run_cmd([
                        odin, "test", str(REPO_ROOT / sp.pkg),
                        "-build-mode:obj", "-use-separate-modules", "-target:linux_amd64", "-o:speed",
                        "-no-escape-analysis",
                        *base_flags, f"-out:{tmp_path / 'm.o'}",
                    ])
                    if not ok:
                        return False, err
                    objs = collect_objs([str(tmp_path)])
                else:
                    spd_obj = tmp_path / "speed.o"
                    ok, err = _run_cmd([
                        odin, "test", str(REPO_ROOT / sp.pkg),
                        "-build-mode:obj", "-use-single-module", "-target:linux_amd64", "-o:speed",
                        "-no-escape-analysis",
                        *base_flags, f"-out:{spd_obj}",
                    ])
                    if not ok:
                        return False, err
                    objs = [str(spd_obj)]
                rc, errs = analyze_tiers(
                    od, objs, inlined=True, required=sp.require, inlined_skips=sp.inlined_skips
                )
                return rc == 0, "\n".join(errs)

        spd_slots = SPEED_SLOTS if spec.separate_speed else DEEP_SPEED_SLOTS
        jobs.append(Job(f"tiers:{spec.pkg}(speed)", spd_key, _fn_speed, slots=spd_slots))
    return jobs


def _host_test_jobs(
    odin: str,
    cid: str,
    test_pkgs: tuple[str, ...],
    *,
    opt: str,
    vet: bool,
    sanitize: str | None = None,
    rounds: int | None = None,
    seed: int | None = None,
    names: str | None = None,
) -> list[Job]:
    jobs: list[Job] = []
    threads = 4 if sanitize else None
    timeout = 900 if sanitize else (3600 if (rounds or 1) > 1 else 120)
    sep = bool(sanitize)
    tag = f"{sanitize}:" if sanitize else ""
    r_part = f",r{rounds}" if rounds else ""
    nv_part = ",novet" if (not vet and not sanitize) else ""
    for pkg in test_pkgs:
        extra = f"test|{cid}|{pkg}|{HOST_OS}_{HOST_ARCH}|{opt}|vet={vet}|san={sanitize}|r={rounds}|s={seed}|n={names}"
        key = hash_packages((pkg,), (HOST_ARCH,), extra, oses=(HOST_OS,))
        stampable = names is None and seed is None

        no_esc = opt != "speed" and (sanitize is not None or not vet)

        def _fn(p: str = pkg, k: str = key, ne: bool = no_esc) -> tuple[bool, str]:
            return _build_and_run_odin_test(
                odin, p, k, opt=opt, vet=vet, no_escape=ne, separate_modules=sep, sanitize=sanitize,
                rounds=rounds, seed=seed, threads=threads, names=names, timeout=timeout, cid=cid,
            )

        host_slots = DEEP_SPEED_SLOTS if opt == "speed" else (2 if sanitize else 1)
        jobs.append(Job(f"test:{tag}{pkg}({opt}{r_part}{nv_part})", key, _fn, slots=host_slots, stampable=stampable))
    return jobs


def _x86_tier_test_jobs(
    odin: str,
    cid: str,
    test_pkgs: tuple[str, ...],
    *,
    opts: tuple[str, ...],
    skip_auto_opts: set[str] | None = None,
) -> list[Job]:
    if HOST_ARCH == "amd64":
        target = None
        os_name = HOST_OS
        prefix: tuple[str, ...] = ()
    elif has_rosetta():
        target = "darwin_amd64"
        os_name = "darwin"
        prefix = ("arch", "-x86_64")
    else:
        print("note: x86-64 tier execution skipped (non-x86 host without Rosetta)")
        return []

    skip_auto = skip_auto_opts or set()
    jobs: list[Job] = []
    for pkg in test_pkgs:
        spec = TIER_SPECS.get(pkg)
        if not spec or not spec.run_x86_tests:
            continue
        names = ",".join(spec.x86_test_names) if spec.x86_test_names else None
        for opt in opts:
            for tier in (0, 1, None):
                # On native amd64, host tests already cover unforced `auto` at these opt levels.
                if HOST_ARCH == "amd64" and tier is None and opt in skip_auto:
                    continue
                t_label = "auto" if tier is None else f"t{tier}"
                # Single-module `-o:speed` inlining is already verified by `tiers:*(speed)`; Rosetta runs use separate modules.
                sep = True
                extra = f"x86|{cid}|{pkg}|{target or HOST_OS + '_amd64'}|{opt}|{t_label}|sep={sep}|n={names}"
                key = hash_packages((pkg,), ("amd64",), extra, oses=(os_name,))

                def _fn(
                    p: str = pkg, k: str = key, o: str = opt, tr: int | None = tier,
                    sm: bool = sep, nm: str | None = names,
                ) -> tuple[bool, str]:
                    return _build_and_run_odin_test(
                        odin, p, k, opt=o, target=target, separate_modules=sm,
                        no_escape=True, tier=tr, names=nm, run_prefix=prefix,
                    )

                x86_slots = SPEED_SLOTS if opt == "speed" else 1
                jobs.append(Job(f"x86:{pkg}({t_label},{opt})", key, _fn, slots=x86_slots))
    return jobs


def _deep_stack_jobs(odin: str, cid: str, test_pkgs: tuple[str, ...]) -> list[Job]:
    jobs: list[Job] = []
    for pkg in test_pkgs:
        names = discover_deep_tests(pkg, arch=HOST_ARCH, os_name=HOST_OS)
        if not names:
            continue
        for opt in ("none", "speed"):
            sep = opt == "speed"
            extra = f"deep|{cid}|{pkg}|{HOST_OS}_{HOST_ARCH}|{opt}|sep={sep}|{names}"
            key = hash_packages((pkg,), (HOST_ARCH,), extra, oses=(HOST_OS,))

            def _fn(p: str = pkg, k: str = key, o: str = opt, sm: bool = sep, nm: str = names) -> tuple[bool, str]:
                return _build_and_run_odin_test(odin, p, k, opt=o, separate_modules=sm, no_escape=True, names=nm)

            jobs.append(Job(f"deep:{pkg}({opt})", key, _fn, slots=DEEP_SPEED_SLOTS if opt == "speed" else 1))
    return jobs


def _wasm_jobs(odin: str, cid: str, pkgs: RepoPackages, pkg_filter: list[str] | None = None) -> list[Job]:
    jobs: list[Job] = []
    probes = _match_pkgs(pkgs.probes, pkg_filter or [])
    for probe in probes:
        if not probe.startswith("test/probes/wasm"):
            continue
        for features in ("tail-call", "tail-call,simd128"):
            extra = f"wasm|{cid}|{probe}|{features}|speed|sep=True"
            key = hash_packages((probe,), ("wasm32",), extra, oses=("freestanding",))

            def _fn(p: str = probe, f: str = features, k: str = key) -> tuple[bool, str]:
                return run_wasm_probe(odin, p, f, k, opt="speed")

            jobs.append(Job(f"wasm:{probe}({features})", key, _fn, slots=SPEED_SLOTS))
    return jobs


def main(argv: list[str] | None = None) -> int:
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--odin", default=argparse.SUPPRESS, help="Path to odin compiler (default: $ODIN or odin on PATH)")
    common.add_argument("-j", "--jobs", type=int, default=argparse.SUPPRESS, help="Parallel worker slots")
    common.add_argument("--force", action="store_true", default=argparse.SUPPRESS, help="Ignore pass stamps and re-run everything due")
    common.add_argument("--list", dest="list_only", action="store_true", default=argparse.SUPPRESS, help="List due/cached jobs without running")

    ap = argparse.ArgumentParser(prog="stury-test", description="Root test, lint, and gate runner for stury.")
    ap.add_argument("--odin", default=None, help="Path to odin compiler (default: $ODIN or odin on PATH)")
    ap.add_argument("-j", "--jobs", type=int, default=min(os.cpu_count() or 4, 8), help="Parallel worker slots")
    ap.add_argument("--force", action="store_true", default=False, help="Ignore pass stamps and re-run everything due")
    ap.add_argument("--list", dest="list_only", action="store_true", default=False, help="List due/cached jobs without running")

    sub = ap.add_subparsers(dest="cmd", required=True)

    p_check = sub.add_parser("check", parents=[common], help="Fast edit loop: layers, due host tests (with vet), due cross-checks")
    p_check.add_argument("pkgs", nargs="*", help="Optional package prefixes to narrow")

    p_lint = sub.add_parser("lint", parents=[common], help="Layers, multi-target strict vet, x86 tier isolation, Wasm, and bench checks")
    p_lint.add_argument("pkgs", nargs="*")
    p_lint.add_argument("--layers", action="store_true", help="Run layer & deadline checks only")
    p_lint.add_argument("--vet", action="store_true", help="Run multi-target odin check only")
    p_lint.add_argument("--tiers", action="store_true", help="Run x86-64 tier_check only")
    p_lint.add_argument("--wasm", action="store_true", help="Run Wasm probe checks only")
    p_lint.add_argument("--bench", action="store_true", help="Run bench/harness and bench/probes/* checks only")

    p_test = sub.add_parser("test", parents=[common], help="Run unit tests on host, x86-64 tiers, and/or Wasm")
    p_test.add_argument("pkgs", nargs="*")
    p_test.add_argument("-t", "--test-name", help="Filter to specific test name(s) via ODIN_TEST_NAMES")
    p_test.add_argument("--target", default="all", help="Comma-separated targets: host, x86, wasm, or all (default: all)")
    p_test.add_argument("--opt", default="minimal", help="Comma-separated optimization levels: none, minimal, speed (default: minimal)")
    p_test.add_argument("--x86-opts", default=None, help="Comma-separated opt levels for x86 tier tests (default: --opt for x86-only, minimal otherwise)")
    p_test.add_argument("--no-layers", action="store_true", help="Skip layer & deadline checks")
    p_test.add_argument("--no-deep", action="store_true", help="Skip _in_one_mib deep stack tests")
    p_test.add_argument("--asan", action="store_true", help="Run under AddressSanitizer")
    p_test.add_argument("--tsan", action="store_true", help="Run under ThreadSanitizer")
    p_test.add_argument("--needs-threads", action="store_true", help="Only test packages whose import closure uses threads")
    p_test.add_argument(
        "--changed-since", metavar="REF",
        help="Only test packages affected by files changed since REF; with --needs-threads, the union of both",
    )
    p_test.add_argument("--rounds", type=int, help="Override -define:ROUNDS=N")
    p_test.add_argument("--seed", type=int, help="Override -define:SEED=N")

    p_gate = sub.add_parser("gate", parents=[common], help="Stamped parallel gate: quick, merge, or full")
    p_gate.add_argument("tier", nargs="?", choices=("quick", "merge", "full"), default="merge")

    for sharded in (p_lint, p_test, p_gate):
        sharded.add_argument("--shard", type=_parse_shard, metavar="K/N", help="Run only shard K of N, balanced by committed job costs")

    sub.add_parser("costs", parents=[common], help="Write local job timings to test/runner/costs.json for shard balancing")

    p_clean = sub.add_parser("clean", parents=[common], help="Remove test binary cache (keeps build/bench unless --all)")
    p_clean.add_argument("--stamps", action="store_true", help="Also clear pass stamps")
    p_clean.add_argument("--all", action="store_true", help="Remove all of build/ (including build/bench/) and clear stamps")

    args = ap.parse_args(argv)
    stamps = StampStore()

    if args.cmd == "clean":
        if args.all:
            shutil.rmtree(BUILD_DIR, ignore_errors=True)
            stamps.clear()
            print("cleaned build/ and stamps")
            return 0
        shutil.rmtree(CACHE_DIR, ignore_errors=True)
        if BUILD_DIR.is_dir():
            for stale in BUILD_DIR.glob("tiers-*"):
                shutil.rmtree(stale, ignore_errors=True)
        if args.stamps:
            stamps.clear()
        print("cleaned build/cache/" + (" and stamps" if args.stamps else ""))
        return 0

    if args.cmd == "costs":
        write_costs(stamps)
        return 0

    odin = find_odin(args.odin)
    cid = compiler_identity(odin)
    pkgs = discover_packages()
    jobs: list[Job] = []

    if args.cmd == "check":
        _validate_pkg_filter(pkgs, args.pkgs)
        test_pkgs = _match_pkgs(pkgs.test, args.pkgs)
        jobs.append(_layers_job(pkgs, cid))
        jobs.extend(_host_test_jobs(odin, cid, test_pkgs, opt="minimal", vet=True))
        # Only skip host `odin check` on test packages already built with vet above (Odin only vets the root package).
        jobs.extend(_check_jobs(odin, cid, pkgs, pkg_filter=args.pkgs, skip_host_tests=set(test_pkgs)))

    elif args.cmd == "lint":
        _validate_pkg_filter(pkgs, args.pkgs, include_bench=True)
        any_flag = args.layers or args.vet or args.tiers or args.wasm or args.bench
        if not any_flag or args.layers:
            jobs.append(_layers_job(pkgs, cid))
        if not any_flag or args.vet:
            jobs.extend(_check_jobs(odin, cid, pkgs, pkg_filter=args.pkgs, skip_host_tests=set()))
        if not any_flag or args.tiers:
            jobs.extend(_tier_check_jobs(odin, cid, pkgs, args.pkgs))
        if not any_flag or args.wasm:
            jobs.extend(_wasm_jobs(odin, cid, pkgs, args.pkgs))
        if not any_flag or args.bench:
            jobs.extend(_bench_check_jobs(odin, cid, args.pkgs))

    elif args.cmd == "test":
        _validate_pkg_filter(pkgs, args.pkgs)
        targets = set(_parse_csv(args.target, VALID_TARGETS, "--target"))
        if "all" in targets:
            targets = {"host", "x86", "wasm"}
        opts = _parse_csv(args.opt, VALID_OPTS, "--opt")
        test_pkgs = _match_pkgs(pkgs.test, args.pkgs)
        if args.needs_threads or args.changed_since:
            test_pkgs = select_for_sanitizer(
                test_pkgs,
                threads=args.needs_threads,
                changed=changed_files(args.changed_since) if args.changed_since else None,
            )
        if args.asan or args.tsan:
            if targets != {"host"} and args.target != "all":
                raise SystemExit("--asan/--tsan only support --target host")
            if args.asan:
                jobs.extend(_host_test_jobs(
                    odin, cid, test_pkgs, opt="minimal", vet=False, sanitize="address",
                    rounds=args.rounds, seed=args.seed, names=args.test_name,
                ))
            if args.tsan:
                jobs.extend(_host_test_jobs(
                    odin, cid, test_pkgs, opt="minimal", vet=False, sanitize="thread",
                    rounds=args.rounds, seed=args.seed, names=args.test_name,
                ))
        else:
            host_opts_ran: set[str] = set()
            if "host" in targets:
                if not args.no_layers and not args.test_name:
                    jobs.append(_layers_job(pkgs, cid))
                for opt in opts:
                    host_opts_ran.add(opt)
                    jobs.extend(_host_test_jobs(
                        odin, cid, test_pkgs, opt=opt, vet=True,
                        rounds=args.rounds, seed=args.seed, names=args.test_name,
                    ))
                if not args.no_deep and not args.test_name:
                    jobs.extend(_deep_stack_jobs(odin, cid, test_pkgs))
            if "x86" in targets and not args.test_name:
                if args.x86_opts:
                    x86_opts = _parse_csv(args.x86_opts, VALID_OPTS, "--x86-opts")
                else:
                    x86_opts = opts if targets == {"x86"} else ("minimal",)
                jobs.extend(_x86_tier_test_jobs(odin, cid, test_pkgs, opts=x86_opts, skip_auto_opts=host_opts_ran))
            if "wasm" in targets and not args.test_name:
                jobs.extend(_wasm_jobs(odin, cid, pkgs, args.pkgs))

    elif args.cmd == "gate":
        jobs.append(_layers_job(pkgs, cid))
        jobs.extend(_host_test_jobs(odin, cid, pkgs.test, opt="minimal", vet=True))
        jobs.extend(_check_jobs(odin, cid, pkgs, pkg_filter=[], skip_host_tests=set(pkgs.test)))
        jobs.extend(_bench_check_jobs(odin, cid, []))
        if args.tier in ("merge", "full"):
            jobs.extend(_tier_check_jobs(odin, cid, pkgs, []))
            jobs.extend(_x86_tier_test_jobs(odin, cid, pkgs.test, opts=("minimal", "speed"), skip_auto_opts={"minimal"}))
            jobs.extend(_deep_stack_jobs(odin, cid, pkgs.test))
            jobs.extend(_wasm_jobs(odin, cid, pkgs))
        if args.tier == "full":
            if HOST_OS in ("linux", "darwin"):
                jobs.extend(_host_test_jobs(odin, cid, pkgs.test, opt="minimal", vet=False, sanitize="address"))
            else:
                print(f"note: skipping ASan on {HOST_OS}")
            if HOST_OS == "linux":
                jobs.extend(_host_test_jobs(odin, cid, pkgs.test, opt="minimal", vet=False, sanitize="thread"))
            else:
                print(f"note: skipping TSan on {HOST_OS}")
            jobs.extend(_host_test_jobs(odin, cid, pkgs.test, opt="minimal", vet=False, rounds=16))

    if getattr(args, "shard", None):
        jobs = shard_jobs(jobs, *args.shard, committed_costs())
    return run_jobs(jobs, stamps, max_workers=args.jobs, force=args.force, list_only=args.list_only)


if __name__ == "__main__":
    sys.exit(main())
