"""Declared x86 tier test names name tests that exist, so a rename cannot silently shrink the x86 runs."""
from __future__ import annotations

import re
import unittest

from runner.graph import REPO_ROOT, stripped_text
from runner.targets import TIER_SPECS

PACKAGE_RE = re.compile(r"^package\s+(\w+)", re.MULTILINE)
TEST_PROC_RE = re.compile(r"@\(test\)\s*(\w+)\s*::", re.MULTILINE)


def _tests_of(pkg: str) -> set[str]:
    found: set[str] = set()
    for path in sorted((REPO_ROOT / pkg).glob("*.odin")):
        text = stripped_text(path)
        package = PACKAGE_RE.search(text)
        if package:
            found.update(f"{package.group(1)}.{name}" for name in TEST_PROC_RE.findall(text))
    return found


class TierNamesTest(unittest.TestCase):
    def test_declared_names_exist(self) -> None:
        declared = {pkg: spec.x86_test_names for pkg, spec in TIER_SPECS.items() if spec.x86_test_names}
        self.assertIn("src/lib/base/regex/test", declared)
        for pkg, names in declared.items():
            if not (REPO_ROOT / pkg).is_dir():
                continue
            missing = sorted(set(names) - _tests_of(pkg))
            self.assertEqual(missing, [], pkg)


if __name__ == "__main__":
    unittest.main()
