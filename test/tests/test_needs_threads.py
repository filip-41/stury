"""The `--needs-threads` selection against an independent walk of the package graph."""
from __future__ import annotations

import re
import tempfile
import unittest
from pathlib import Path

from runner.graph import REPO_ROOT, affected_by, discover_packages, needs_threads, select_for_sanitizer, stripped_text

THREAD_SIGNAL = re.compile(r'import\s+(?:\w+\s+)?"(?:core:thread|core:sync[^"]*|stury:host[^"]*)"|\bRunner\b')
STURY_IMPORT = re.compile(r'import\s+(?:\w+\s+)?"stury:([^"]+)"')
EXCLUDED = ("src/lib/base/regex/test", "src/lib/base/spell/test")


def _texts(pkg: str) -> list[str]:
    return [stripped_text(f) for f in sorted((REPO_ROOT / pkg).glob("*.odin"))]


def _closure(pkg: str) -> set[str]:
    seen: set[str] = set()
    todo = [pkg]
    while todo:
        cur = todo.pop()
        if cur in seen:
            continue
        seen.add(cur)
        for text in _texts(cur):
            todo.extend("src/" + imp for imp in STURY_IMPORT.findall(text))
    return seen


class NeedsThreadsTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tests = discover_packages().test

    def test_pure_packages_are_excluded(self) -> None:
        for pkg in EXCLUDED:
            self.assertFalse(needs_threads(pkg), pkg)

    def test_every_package_with_threads_in_its_closure_is_selected(self) -> None:
        for pkg in self.tests:
            uses = any(THREAD_SIGNAL.search(t) for c in _closure(pkg) for t in _texts(c))
            self.assertEqual(needs_threads(pkg), uses, pkg)

    def test_packages_that_start_threads_are_selected(self) -> None:
        starters = [p for p in self.tests if any('"core:thread"' in t for t in _texts(p))]
        self.assertTrue(starters)
        for pkg in starters:
            self.assertTrue(needs_threads(pkg), pkg)


class ChangedSelectionTest(unittest.TestCase):
    """Selection over a synthetic tree: `lib/a` (pure) <- `lib/b` (pure) <- `lib/b/test`, `lib/a/test`, and a threaded `lib/t/test`."""

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name)
        self._write("lib/a/a.odin", "package a\n")
        self._write("lib/a/tables/t.bin", "x")
        self._write("lib/a/test/a_test.odin", 'package a_test\nimport "stury:lib/a"\n')
        self._write("lib/b/b.odin", 'package b\nimport "stury:lib/a"\n')
        self._write("lib/b/test/b_test.odin", 'package b_test\nimport "stury:lib/b"\n')
        self._write("lib/c/c.odin", 'package c\nT :: #load("tables/c.bin")\n')
        self._write("lib/c/tables/c.bin", "x")
        self._write("lib/c/test/c_test.odin", 'package c_test\nimport "stury:lib/c"\n')
        self._write("lib/t/test/t_test.odin", 'package t_test\nimport "core:thread"\n')
        self.tests = ("lib/a/test", "lib/b/test", "lib/c/test", "lib/t/test")

    def _write(self, rel: str, text: str) -> None:
        path = self.root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    def _select(self, *, threads: bool, changed: tuple[str, ...] | None) -> tuple[str, ...]:
        return select_for_sanitizer(self.tests, threads=threads, changed=changed, root=self.root)

    def test_threads_only_is_the_thread_packages(self) -> None:
        self.assertEqual(self._select(threads=True, changed=None), ("lib/t/test",))

    def test_changed_package_selects_itself_and_its_importers(self) -> None:
        self.assertEqual(self._select(threads=False, changed=("lib/a/a.odin",)), ("lib/a/test", "lib/b/test"))

    def test_changed_importer_does_not_select_its_dependency(self) -> None:
        self.assertEqual(self._select(threads=False, changed=("lib/b/b.odin",)), ("lib/b/test",))

    def test_changed_test_package_selects_only_itself(self) -> None:
        self.assertEqual(self._select(threads=False, changed=("lib/a/test/a_test.odin",)), ("lib/a/test",))

    def test_changed_loaded_file_selects_the_loading_closure(self) -> None:
        self.assertEqual(self._select(threads=False, changed=("lib/c/tables/c.bin",)), ("lib/c/test",))
        self.assertFalse(affected_by("lib/a/test", ("lib/c/tables/c.bin",), root=self.root))

    def test_union_with_threads(self) -> None:
        self.assertEqual(
            self._select(threads=True, changed=("lib/a/a.odin",)),
            ("lib/a/test", "lib/b/test", "lib/t/test"),
        )

    def test_unrelated_change_selects_nothing_extra(self) -> None:
        self.assertEqual(self._select(threads=True, changed=("docs/x.md",)), ("lib/t/test",))

    def test_runner_change_selects_every_package(self) -> None:
        self.assertEqual(self._select(threads=False, changed=("test/runner/cli.py",)), self.tests)


if __name__ == "__main__":
    unittest.main()
