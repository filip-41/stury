"""Stamps are one file per job and key, and keys hash every file once per run."""
from __future__ import annotations

import os
import tempfile
import time
import unittest
from pathlib import Path

from runner.graph import STAMP_KEEP_PER_JOB, STAMP_MAX_AGE_DAYS, StampStore, hash_packages

JOB = "test:lib/a/test(minimal)"
KEY_A = "a" * 64
KEY_B = "b" * 64


class StampStoreTest(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name)

    def store(self) -> StampStore:
        return StampStore(self.root)

    def test_two_keys_of_one_job_hold_side_by_side(self) -> None:
        first = self.store()
        first.mark_passed(JOB, KEY_A, 1.0)
        first.mark_passed(JOB, KEY_B, 1.0)
        later = self.store()
        self.assertTrue(later.is_fresh(JOB, KEY_A))
        self.assertTrue(later.is_fresh(JOB, KEY_B))
        self.assertFalse(later.is_fresh(JOB, "c" * 64))
        self.assertFalse(later.is_fresh("test:other", KEY_A))

    def test_prune_keeps_the_newest_per_job_and_drops_old_and_keyless_stamps(self) -> None:
        store = self.store()
        keys = [f"{i:016x}" + "0" * 48 for i in range(STAMP_KEEP_PER_JOB + 3)]
        now = time.time()
        for i, key in enumerate(keys):
            store.mark_passed(JOB, key, 1.0)
            os.utime(store.dir / store._stamp_name(JOB, key), (now - 10 * i, now - 10 * i))
        old = store._stamp_name("test:old", KEY_A)
        (store.dir / old).touch()
        os.utime(store.dir / old, (now - (STAMP_MAX_AGE_DAYS + 1) * 86400,) * 2)
        (store.dir / "legacy_job.stamp").write_text(KEY_A, encoding="utf-8")
        store = self.store()
        store.prune()
        names = sorted(p.name for p in store.dir.glob("*.stamp"))
        self.assertEqual(len(names), STAMP_KEEP_PER_JOB)
        self.assertTrue(store.is_fresh(JOB, keys[0]))
        self.assertFalse(store.is_fresh(JOB, keys[-1]))
        self.assertFalse(store.is_fresh("test:old", KEY_A))

    def test_prune_survives_a_stamp_another_run_removed(self) -> None:
        store = self.store()
        store.mark_passed(JOB, KEY_A, 1.0)
        store.mark_passed(JOB, KEY_B, 1.0)
        (store.dir / store._stamp_name(JOB, KEY_A)).unlink()
        store.prune()
        self.assertFalse(store.is_fresh(JOB, KEY_A))
        self.assertTrue(store.is_fresh(JOB, KEY_B))

    def test_clear_removes_every_stamp(self) -> None:
        store = self.store()
        store.mark_passed(JOB, KEY_A, 1.0)
        store.clear()
        self.assertFalse(store.is_fresh(JOB, KEY_A))
        self.assertEqual(list(store.dir.glob("*.stamp")), [])


class HashPackagesTest(unittest.TestCase):
    def tree(self, body: str) -> Path:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name).resolve()
        (root / "lib/a").mkdir(parents=True)
        (root / "lib/b").mkdir(parents=True)
        (root / "lib/a/a.odin").write_text(f"package a\n{body}\n", encoding="utf-8")
        (root / "lib/b/b.odin").write_text('package b\nimport "stury:lib/a"\n', encoding="utf-8")
        return root

    def test_key_follows_imports_and_ignores_comments(self) -> None:
        base = self.tree("x :: 1")
        commented = self.tree("x :: 1 // note")
        changed = self.tree("x :: 2")
        key = lambda root, pkg: hash_packages((pkg,), ("amd64",), "e", oses=("linux",), root=root)  # noqa: E731
        self.assertEqual(key(base, "lib/b"), key(commented, "lib/b"))
        self.assertNotEqual(key(base, "lib/b"), key(changed, "lib/b"))
        self.assertNotEqual(key(base, "lib/a"), key(changed, "lib/a"))

    def test_extra_changes_the_key(self) -> None:
        root = self.tree("x :: 1")
        self.assertNotEqual(
            hash_packages(("lib/a",), ("amd64",), "one", root=root),
            hash_packages(("lib/a",), ("amd64",), "two", root=root),
        )


if __name__ == "__main__":
    unittest.main()
