from __future__ import annotations

import dataclasses
import time
from concurrent.futures import FIRST_COMPLETED, Future, ThreadPoolExecutor, wait
from typing import Callable

from .graph import StampStore, estimated_seconds


@dataclasses.dataclass
class Job:
    name: str
    key: str
    fn: Callable[[], tuple[bool, str]]
    slots: int = 1
    stampable: bool = True


def shard_jobs(jobs: list[Job], index: int, count: int, costs: dict[str, float]) -> list[Job]:
    """Returns the jobs of shard `index` (1-based) of `count`: longest first, each to the least loaded shard.

    The split depends only on job names and committed costs, so every shard computes the same one.
    """
    loads = [0.0] * count
    mine: list[Job] = []
    for job in sorted(jobs, key=lambda j: (-estimated_seconds(j.name, costs), j.name)):
        target = min(range(count), key=lambda i: (loads[i], i))
        loads[target] += estimated_seconds(job.name, costs)
        if target == index - 1:
            mine.append(job)
    return mine


def run_jobs(
    jobs: list[Job],
    stamps: StampStore,
    *,
    max_workers: int,
    force: bool = False,
    list_only: bool = False,
) -> int:
    max_workers = max(1, max_workers)
    due: list[Job] = []
    skipped = 0
    for job in jobs:
        if not force and job.stampable and stamps.is_fresh(job.name, job.key):
            skipped += 1
            continue
        due.append(job)

    # Run longest expected jobs first to minimize tail latency.
    due.sort(key=lambda j: (-stamps.expected_seconds(j.name), j.name))

    if list_only:
        for j in due:
            est_s = f"{stamps.expected_seconds(j.name):.1f}s" if stamps.has_timing(j.name) else "new"
            print(f"  due   {j.name:48} ({est_s})")
        print(f"{len(due)} due, {skipped} cached")
        return 0

    if not due:
        print(f"all {skipped} checks cached (use --force to re-run)")
        return 0

    t0 = time.monotonic()
    pending = list(due)
    running: dict[Future[tuple[bool, str, float]], Job] = {}
    used_slots = 0
    failed = False
    passed = 0

    def _exec(job: Job) -> tuple[bool, str, float]:
        start = time.monotonic()
        try:
            ok, out = job.fn()
        except Exception as exc:
            return False, f"{type(exc).__name__}: {exc}", time.monotonic() - start
        return ok, out, time.monotonic() - start

    with ThreadPoolExecutor(max_workers=max_workers) as pool:
        while (pending and not failed) or running:
            while pending and not failed:
                # Head-of-line reservation: when the longest waiting job needs multiple slots and does not fit yet,
                # drain running jobs instead of backfilling smaller ones ahead of it.
                head_need = min(max(1, pending[0].slots), max_workers)
                if head_need > 1 and used_slots + head_need > max_workers:
                    break
                pick_idx = None
                for i, j in enumerate(pending):
                    need = min(max(1, j.slots), max_workers)
                    if used_slots + need <= max_workers:
                        pick_idx = i
                        break
                if pick_idx is None:
                    break
                job = pending.pop(pick_idx)
                used_slots += min(max(1, job.slots), max_workers)
                fut = pool.submit(_exec, job)
                running[fut] = job

            if not running:
                break

            done, _ = wait(running.keys(), return_when=FIRST_COMPLETED)
            for fut in done:
                job = running.pop(fut)
                used_slots -= min(max(1, job.slots), max_workers)
                ok, out, elapsed = fut.result()
                if ok:
                    passed += 1
                    if job.stampable:
                        stamps.mark_passed(job.name, job.key, elapsed)
                    print(f"  ok    {job.name:48} {elapsed:5.2f}s", flush=True)
                else:
                    failed = True
                    print(f"  FAIL  {job.name:48} {elapsed:5.2f}s", flush=True)
                    if out:
                        for line in out.splitlines():
                            print(f"        {line}", flush=True)

    stamps.save_timings()
    stamps.prune()
    total = time.monotonic() - t0
    if failed:
        print(f"FAILED after {total:.2f}s ({passed} passed, {skipped} cached)", flush=True)
        return 1
    print(f"ok: {passed} ran, {skipped} cached in {total:.2f}s", flush=True)
    return 0
