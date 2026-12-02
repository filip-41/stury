"""Deep-stack packages: `<dir>/test/deep` is a test package of its own, and its speed build takes the runner's slots."""
from __future__ import annotations

import tempfile
import unittest
from pathlib import Path
from unittest import mock

from runner import cli
from runner.graph import discover_deep_tests, discover_packages
from runner.sched import Job
from runner.targets import DEEP_SPEED_SLOTS


def _jobs_for(pkg: str, names: str) -> list[Job]:
    with mock.patch.object(cli, "discover_deep_tests", return_value=names):
        return cli._deep_stack_jobs("odin", "cid", (pkg,))


class DeepPackageTest(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name)
        self._write("json/json.odin", "package json\n")
        self._write("json/test/reads.odin", "package json_tests\n@(test)\nreads_things :: proc(t: ^testing.T) {}\n")
        self._write(
            "json/test/deep/deep.odin",
            "package json_deep\n@(test)\nreads_nest_in_one_mib :: proc(t: ^testing.T) {}\n"
            "@(test)\nreads_plain :: proc(t: ^testing.T) {}\n",
        )

    def _write(self, rel: str, text: str) -> None:
        path = self.root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    def test_deep_package_is_a_test_package_and_not_a_library(self) -> None:
        pkgs = discover_packages(self.root)
        self.assertIn("json/test/deep", pkgs.test)
        self.assertIn("json/test", pkgs.test)
        self.assertNotIn("json/test/deep", pkgs.lib)

    def test_only_the_deep_package_holds_the_deep_tests(self) -> None:
        self.assertEqual(discover_deep_tests("json/test/deep", self.root), "json_deep.reads_nest_in_one_mib")
        self.assertIsNone(discover_deep_tests("json/test", self.root))

    def test_speed_build_takes_every_slot_and_none_build_one(self) -> None:
        slots = {job.name: job.slots for job in _jobs_for("lib/base/kernel/test", "kernel_tests.x_in_one_mib")}
        self.assertEqual(slots["deep:lib/base/kernel/test(speed)"], DEEP_SPEED_SLOTS)
        self.assertEqual(slots["deep:lib/base/kernel/test(none)"], 1)
        self.assertGreaterEqual(DEEP_SPEED_SLOTS, 4)


if __name__ == "__main__":
    unittest.main()
