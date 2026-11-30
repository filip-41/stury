"""The `--needs-threads` selection against an independent walk of the package graph."""
from __future__ import annotations

import re
import unittest

from runner.graph import REPO_ROOT, discover_packages, needs_threads, stripped_text

THREAD_SIGNAL = re.compile(r'import\s+(?:\w+\s+)?"(?:core:thread|core:sync[^"]*|stury:host[^"]*)"|\bRunner\b')
STURY_IMPORT = re.compile(r'import\s+(?:\w+\s+)?"stury:([^"]+)"')
EXCLUDED = ("lib/base/regex/test", "lib/base/spell/test")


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
            todo.extend(STURY_IMPORT.findall(text))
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


if __name__ == "__main__":
    unittest.main()
