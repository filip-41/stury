from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys
import tempfile
import threading
from pathlib import Path

from .graph import (
    RepoPackages,
    StampStore,
    compiler_identity,
    discover_deep_tests,
    discover_packages,
    hash_packages,
    imports_package,
    target_arch,
)
from .layers import check_layers, check_test_deadlines
from .sched import Job, run_jobs
from .targets import (
    BUILD_DIR,
    CACHE_DIR,
    CROSS_TARGETS,
    EXE_SUFFIX,
    FREESTANDING_TARGETS,
    HOST_ARCH,
    HOST_OS,
    LINT_FLAGS,
    REPO_ROOT,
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


def _run_cmd(cmd: list[str], *, env: dict[str, str] | None = None) -> tuple[bool, str]:
    r = subprocess.run(cmd, cwd=REPO_ROOT, capture_output=True, text=True, encoding="utf-8", errors="replace", env=env)
    if r.returncode != 0:
        return False, ((r.stdout or "") + (r.stderr or "")).strip()
    return True, ""


def _build_and_run_odin_test(
    odin: str,
    pkg: str,
    key: str,
    *,
    opt: str,
    target: str | None = None,
    separate_modules: bool = False,
    vet: bool = False,
    sanitize: str | None = None,
    rounds: int | None = None,
    seed: int | None = None,
    tier: int | None = None,
    threads: int | None = None,
    names: str | None = None,
    timeout: int = 120,
    run_prefix: tuple[str, ...] = (),
) -> tuple[bool, str]:
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    slug = pkg.replace("/", "-")
    bin_path = CACHE_DIR / f"{slug}-{opt}-{key[:12]}{EXE_SUFFIX}"
    env = sanitizer_env() if sanitize else None

    if not bin_path.is_file():
        tmp_path = CACHE_DIR / f".{os.getpid()}-{threading.get_ident()}-{slug}-{opt}-{key[:12]}{EXE_SUFFIX}"
        cmd = [
            odin,
            "build",
            str(REPO_ROOT / pkg),
            "-build-mode:test",
            f"-o:{opt}",
            *test_defines(
                timeout_seconds=timeout,
                parallel_from_zero=imports_package(pkg, "lib/ops/build"),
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
        if target:
            cmd.append(f"-target:{target}")
        if separate_modules:
            cmd.append("-use-separate-modules")
        if sanitize:
            cmd.extend(["-debug", f"-sanitize:{sanitize}", "-thread-count:4"])
        ok, err = _run_cmd(cmd, env=env)
        if not ok:
            tmp_path.unlink(missing_ok=True)
            return False, err
        try:
            os.replace(tmp_path, bin_path)
        except OSError:
            tmp_path.unlink(missing_ok=True)
            if not bin_path.is_file():
                raise

    run_cmd = [*run_prefix, str(bin_path)]
    return _run_cmd(run_cmd, env=env)


def _match_pkgs(available: tuple[str, ...], wanted: list[str]) -> tuple[str, ...]:
    if not wanted:
        return available
    norm = [w.rstrip("/") for w in wanted]
    return tuple(p for p in available if any(p == w or p.startswith(w + "/") for w in norm))


def _validate_pkg_filter(pkgs: RepoPackages, wanted: list[str]) -> None:
    if not wanted:
        return
    if not _match_pkgs(pkgs.all_pkgs, wanted):
        raise SystemExit(f"no root packages match: {', '.join(wanted)} (available: {', '.join(pkgs.all_pkgs)})")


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

    def add_check(pkg: str, tgt: str | None, *, entry_point: bool = False) -> None:
        arch = target_arch(tgt) if tgt else HOST_ARCH
        label = f"check:{pkg}" if not tgt else f"check:{pkg}({tgt})"
        extra = f"check|{cid}|{pkg}|{tgt or HOST_OS + '_' + HOST_ARCH}|ep={entry_point}|{vet_sig}"
        key = hash_packages((pkg,), (arch,), extra)

        def _fn(p: str = pkg, t: str | None = tgt, ep: bool = entry_point) -> tuple[bool, str]:
            cmd = [odin, "check", str(REPO_ROOT / p), *LINT_FLAGS]
            if not ep:
                cmd.insert(3, "-no-entry-point")
            if t:
                cmd.append(f"-target:{t}")
            return _run_cmd(cmd)

        jobs.append(Job(label, key, _fn))

    for p in lib_pkgs:
        add_check(p, None)
        for tgt in CROSS_TARGETS:
            add_check(p, tgt)
        if p.startswith("lib/base/"):
            for tgt in FREESTANDING_TARGETS:
                add_check(p, tgt)

    for p in test_pkgs:
        if p not in skip_host_tests:
            add_check(p, None)
        for tgt in CROSS_TARGETS:
            add_check(p, tgt)

    if pkgs.has_cli and (not pkg_filter or _match_pkgs(("cli",), pkg_filter)):
        add_check("cli", None, entry_point=True)
        for tgt in CROSS_TARGETS:
            add_check("cli", tgt, entry_point=True)

    return jobs


def _tier_check_jobs(odin: str, cid: str, pkgs: RepoPackages, pkg_filter: list[str]) -> list[Job]:
    objdump = find_llvm_tool("llvm-objdump", "OBJDUMP")
    if not objdump:
        return [Job("tiers:missing-objdump", "none", lambda: (False, "llvm-objdump not found (set OBJDUMP=...)"), stampable=False)]

    active = [TIER_SPECS[p] for p in pkgs.test if p in TIER_SPECS]
    if pkg_filter:
        wanted = set(_match_pkgs(pkgs.test, pkg_filter))
        active = [s for s in active if s.pkg in wanted]

    jobs: list[Job] = []
    for spec in active:
        extra = f"tier-check|{cid}|{spec.pkg}|{spec.require}|{spec.separate_speed}|{spec.inlined_skips}"
        key = hash_packages((spec.pkg,), ("amd64",), extra)

        def _fn(sp: TierSpec = spec, od: str = objdump) -> tuple[bool, str]:
            BUILD_DIR.mkdir(parents=True, exist_ok=True)
            slug = sp.pkg.replace("/", "-")
            with tempfile.TemporaryDirectory(dir=BUILD_DIR, prefix=f"tiers-{slug}-") as tmp:
                tmp_path = Path(tmp)
                none_dir = tmp_path / "none"
                none_dir.mkdir()
                ok, err = _run_cmd([
                    odin, "test", str(REPO_ROOT / sp.pkg),
                    "-build-mode:obj", "-use-separate-modules", "-target:linux_amd64", "-o:none",
                    *LINT_FLAGS, f"-out:{none_dir / 'm.o'}",
                ])
                if not ok:
                    return False, err
                rc, errs = analyze_tiers(od, collect_objs([str(none_dir)]), inlined=False, required=sp.require)
                if rc != 0:
                    return False, "\n".join(errs)

                if sp.separate_speed:
                    spd_dir = tmp_path / "speed"
                    spd_dir.mkdir()
                    ok, err = _run_cmd([
                        odin, "test", str(REPO_ROOT / sp.pkg),
                        "-build-mode:obj", "-use-separate-modules", "-target:linux_amd64", "-o:speed",
                        *LINT_FLAGS, f"-out:{spd_dir / 'm.o'}",
                    ])
                    if not ok:
                        return False, err
                    objs = collect_objs([str(spd_dir)])
                else:
                    spd_obj = tmp_path / "speed.o"
                    ok, err = _run_cmd([
                        odin, "test", str(REPO_ROOT / sp.pkg),
                        "-build-mode:obj", "-use-single-module", "-target:linux_amd64", "-o:speed",
                        *LINT_FLAGS, f"-out:{spd_obj}",
                    ])
                    if not ok:
                        return False, err
                    objs = [str(spd_obj)]
                rc, errs = analyze_tiers(
                    od, objs, inlined=True, required=sp.require, inlined_skips=sp.inlined_skips
                )
                return rc == 0, "\n".join(errs)

        jobs.append(Job(f"tiers:{spec.pkg}", key, _fn, slots=2))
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
        key = hash_packages((pkg,), (HOST_ARCH,), extra)
        stampable = names is None and seed is None

        def _fn(p: str = pkg, k: str = key) -> tuple[bool, str]:
            return _build_and_run_odin_test(
                odin, p, k, opt=opt, vet=vet, separate_modules=sep, sanitize=sanitize,
                rounds=rounds, seed=seed, threads=threads, names=names, timeout=timeout,
            )

        jobs.append(Job(f"test:{tag}{pkg}({opt}{r_part}{nv_part})", key, _fn, slots=2 if sanitize else 1, stampable=stampable))
    return jobs


def _x86_tier_test_jobs(
    odin: str,
    cid: str,
    test_pkgs: tuple[str, ...],
    *,
    opts: tuple[str, ...],
) -> list[Job]:
    if HOST_ARCH == "amd64":
        target = None
        prefix: tuple[str, ...] = ()
    elif has_rosetta():
        target = "darwin_amd64"
        prefix = ("arch", "-x86_64")
    else:
        print("note: x86-64 tier execution skipped (non-x86 host without Rosetta)")
        return []

    jobs: list[Job] = []
    for pkg in test_pkgs:
        spec = TIER_SPECS.get(pkg)
        if not spec or not spec.run_x86_tests:
            continue
        names = ",".join(spec.x86_test_names) if spec.x86_test_names else None
        for opt in opts:
            for tier in (0, 1, None):
                t_label = "auto" if tier is None else f"t{tier}"
                sep = tier is not None or spec.separate_speed
                extra = f"x86|{cid}|{pkg}|{target or HOST_OS + '_amd64'}|{opt}|{t_label}|sep={sep}|n={names}"
                key = hash_packages((pkg,), ("amd64",), extra)

                def _fn(
                    p: str = pkg, k: str = key, o: str = opt, tr: int | None = tier,
                    sm: bool = sep, nm: str | None = names,
                ) -> tuple[bool, str]:
                    return _build_and_run_odin_test(
                        odin, p, k, opt=o, target=target, separate_modules=sm,
                        tier=tr, names=nm, run_prefix=prefix,
                    )

                jobs.append(Job(f"x86:{pkg}({t_label},{opt})", key, _fn, slots=1))
    return jobs


def _deep_stack_jobs(odin: str, cid: str, test_pkgs: tuple[str, ...]) -> list[Job]:
    jobs: list[Job] = []
    for pkg in test_pkgs:
        names = discover_deep_tests(pkg)
        if not names:
            continue
        for opt in ("none", "speed"):
            extra = f"deep|{cid}|{pkg}|{HOST_OS}_{HOST_ARCH}|{opt}|{names}"
            key = hash_packages((pkg,), (HOST_ARCH,), extra)

            def _fn(p: str = pkg, k: str = key, o: str = opt, nm: str = names) -> tuple[bool, str]:
                return _build_and_run_odin_test(odin, p, k, opt=o, names=nm)

            jobs.append(Job(f"deep:{pkg}({opt})", key, _fn))
    return jobs


def _wasm_jobs(odin: str, cid: str, pkgs: RepoPackages, pkg_filter: list[str] | None = None) -> list[Job]:
    jobs: list[Job] = []
    probes = _match_pkgs(pkgs.probes, pkg_filter or [])
    for probe in probes:
        if not probe.startswith("test/probes/wasm"):
            continue
        for features in ("tail-call", "tail-call,simd128"):
            extra = f"wasm|{cid}|{probe}|{features}|speed"
            key = hash_packages((probe,), ("wasm32",), extra)

            def _fn(p: str = probe, f: str = features, k: str = key) -> tuple[bool, str]:
                return run_wasm_probe(odin, p, f, k, opt="speed")

            jobs.append(Job(f"wasm:{probe}({features})", key, _fn))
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

    p_lint = sub.add_parser("lint", parents=[common], help="Layers, multi-target strict vet, x86 tier isolation, Wasm checks")
    p_lint.add_argument("pkgs", nargs="*")
    p_lint.add_argument("--layers", action="store_true", help="Run layer & deadline checks only")
    p_lint.add_argument("--vet", action="store_true", help="Run multi-target odin check only")
    p_lint.add_argument("--tiers", action="store_true", help="Run x86-64 tier_check only")
    p_lint.add_argument("--wasm", action="store_true", help="Run Wasm probe checks only")

    p_test = sub.add_parser("test", parents=[common], help="Run unit tests on host, x86-64 tiers, and/or Wasm")
    p_test.add_argument("pkgs", nargs="*")
    p_test.add_argument("-t", "--test-name", help="Filter to specific test name(s) via ODIN_TEST_NAMES")
    p_test.add_argument("--target", choices=("host", "x86", "wasm", "all"), default="all")
    p_test.add_argument("--opt", choices=("none", "minimal", "speed"), default="minimal")
    p_test.add_argument("--asan", action="store_true", help="Run under AddressSanitizer")
    p_test.add_argument("--tsan", action="store_true", help="Run under ThreadSanitizer")
    p_test.add_argument("--rounds", type=int, help="Override -define:ROUNDS=N")
    p_test.add_argument("--seed", type=int, help="Override -define:SEED=N")

    p_gate = sub.add_parser("gate", parents=[common], help="Stamped parallel gate: quick, merge, or full")
    p_gate.add_argument("tier", nargs="?", choices=("quick", "merge", "full"), default="merge")

    p_clean = sub.add_parser("clean", parents=[common], help="Remove build/ cache (and stamps with --stamps)")
    p_clean.add_argument("--stamps", action="store_true", help="Also clear pass stamps")

    args = ap.parse_args(argv)
    stamps = StampStore()

    if args.cmd == "clean":
        shutil.rmtree(BUILD_DIR, ignore_errors=True)
        if args.stamps:
            stamps.clear()
        print("cleaned build/" + (" and stamps" if args.stamps else ""))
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
        _validate_pkg_filter(pkgs, args.pkgs)
        any_flag = args.layers or args.vet or args.tiers or args.wasm
        if not any_flag or args.layers:
            jobs.append(_layers_job(pkgs, cid))
        if not any_flag or args.vet:
            jobs.extend(_check_jobs(odin, cid, pkgs, pkg_filter=args.pkgs, skip_host_tests=set()))
        if not any_flag or args.tiers:
            jobs.extend(_tier_check_jobs(odin, cid, pkgs, args.pkgs))
        if not any_flag or args.wasm:
            jobs.extend(_wasm_jobs(odin, cid, pkgs, args.pkgs))

    elif args.cmd == "test":
        _validate_pkg_filter(pkgs, args.pkgs)
        test_pkgs = _match_pkgs(pkgs.test, args.pkgs)
        if args.asan or args.tsan:
            if args.target in ("x86", "wasm"):
                raise SystemExit("--asan/--tsan only support --target host")
            if args.asan:
                jobs.extend(_host_test_jobs(
                    odin, cid, test_pkgs, opt="minimal", vet=False, sanitize="address",
                    rounds=args.rounds, seed=args.seed, names=args.test_name,
                ))
            if args.tsan:
                jobs.extend(_host_test_jobs(
                    odin, cid, test_pkgs, opt="speed", vet=False, sanitize="thread",
                    rounds=args.rounds, seed=args.seed, names=args.test_name,
                ))
        else:
            if args.target in ("host", "all"):
                jobs.append(_layers_job(pkgs, cid))
                jobs.extend(_host_test_jobs(
                    odin, cid, test_pkgs, opt=args.opt, vet=True,
                    rounds=args.rounds, seed=args.seed, names=args.test_name,
                ))
                if not args.test_name:
                    jobs.extend(_deep_stack_jobs(odin, cid, test_pkgs))
            if args.target in ("x86", "all") and not args.test_name:
                opts = (args.opt,) if args.target == "x86" else ("minimal",)
                jobs.extend(_x86_tier_test_jobs(odin, cid, test_pkgs, opts=opts))
            if args.target in ("wasm", "all") and not args.test_name:
                jobs.extend(_wasm_jobs(odin, cid, pkgs, args.pkgs))

    elif args.cmd == "gate":
        jobs.append(_layers_job(pkgs, cid))
        jobs.extend(_host_test_jobs(odin, cid, pkgs.test, opt="minimal", vet=True))
        jobs.extend(_check_jobs(odin, cid, pkgs, pkg_filter=[], skip_host_tests=set(pkgs.test)))
        if args.tier in ("merge", "full"):
            jobs.extend(_tier_check_jobs(odin, cid, pkgs, []))
            jobs.extend(_x86_tier_test_jobs(odin, cid, pkgs.test, opts=("minimal", "speed")))
            jobs.extend(_deep_stack_jobs(odin, cid, pkgs.test))
            jobs.extend(_wasm_jobs(odin, cid, pkgs))
        if args.tier == "full":
            if HOST_OS in ("linux", "darwin"):
                jobs.extend(_host_test_jobs(odin, cid, pkgs.test, opt="minimal", vet=False, sanitize="address"))
            else:
                print(f"note: skipping ASan on {HOST_OS}")
            if HOST_OS == "linux":
                jobs.extend(_host_test_jobs(odin, cid, pkgs.test, opt="speed", vet=False, sanitize="thread"))
            else:
                print(f"note: skipping TSan on {HOST_OS}")
            jobs.extend(_host_test_jobs(odin, cid, pkgs.test, opt="minimal", vet=False, rounds=16))

    return run_jobs(jobs, stamps, max_workers=args.jobs, force=args.force, list_only=args.list_only)


if __name__ == "__main__":
    sys.exit(main())
