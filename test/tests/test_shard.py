"""`--shard K/N`: every job lands in exactly one shard, and the shards are balanced by cost."""
from __future__ import annotations

import unittest

from runner.cli import _parse_shard
from runner.sched import Job, shard_jobs

COSTS = {"test:big": 30.0, "test:mid": 10.0, "test:small": 2.0, "x86:a": 12.0, "x86:b": 12.0}


def _jobs(names: list[str]) -> list[Job]:
    return [Job(n, "k", lambda: (True, "")) for n in names]


class ShardTest(unittest.TestCase):
    def test_shards_partition_the_jobs(self) -> None:
        jobs = _jobs(list(COSTS) + ["wasm:p", "layers+deadlines"])
        for count in (1, 2, 3, 7):
            shards = [[j.name for j in shard_jobs(jobs, i, count, COSTS)] for i in range(1, count + 1)]
            flat = [n for s in shards for n in s]
            self.assertEqual(sorted(flat), sorted(j.name for j in jobs), count)

    def test_split_is_the_same_whatever_the_input_order(self) -> None:
        jobs = _jobs(list(COSTS))
        forward = [j.name for j in shard_jobs(jobs, 1, 2, COSTS)]
        backward = [j.name for j in shard_jobs(list(reversed(jobs)), 1, 2, COSTS)]
        self.assertEqual(sorted(forward), sorted(backward))

    def test_shards_are_balanced(self) -> None:
        jobs = _jobs(list(COSTS))
        loads = [sum(COSTS[j.name] for j in shard_jobs(jobs, i, 2, COSTS)) for i in (1, 2)]
        self.assertEqual(sorted(loads), [32.0, 34.0])

    def test_speed_and_rounds_jobs_balance_across_shards(self) -> None:
        base_costs = {f"test:pkg{i}(minimal)": 10.0 + i for i in range(6)}
        jobs = _jobs(
            [f"test:pkg{i}(minimal,r16)" for i in range(6)]
            + [f"test:pkg{i}(speed,r16)" for i in range(6)]
        )
        s1 = [j.name for j in shard_jobs(jobs, 1, 2, base_costs)]
        s2 = [j.name for j in shard_jobs(jobs, 2, 2, base_costs)]
        self.assertEqual(sum(1 for n in s1 if "(speed" in n), 3)
        self.assertEqual(sum(1 for n in s2 if "(speed" in n), 3)

    def test_parse_accepts_k_of_n_only(self) -> None:
        self.assertEqual(_parse_shard("2/3"), (2, 3))
        for bad in ("0/3", "4/3", "1", "a/b", "1/0"):
            with self.assertRaises(Exception, msg=bad):
                _parse_shard(bad)


if __name__ == "__main__":
    unittest.main()
