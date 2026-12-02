"""Layer rules (`testkit`, `is_format`) and `freestanding_wasm32` check selection."""
from __future__ import annotations

import tempfile
import unittest
from pathlib import Path
from unittest import mock

from runner import cli
from runner.graph import RepoPackages
from runner.layers import check_layers, is_format
from runner.targets import FREESTANDING_TARGETS


class LayersTest(unittest.TestCase):
    def _write(self, root: Path, rel: str, text: str) -> None:
        path = root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    def test_is_format_classifies_formats_and_excludes_non_formats(self) -> None:
        for fmt in ("json", "dsv", "cbor", "msgpack", "toml", "xml", "html", "yaml", "render"):
            self.assertTrue(is_format(fmt), fmt)
        for non_fmt in (
            "host", "testkit", "test/util", "test/mock", "json/test",
            "cli", "capi", "engine", "stury", "jq", "jsonpath",
            "lib/base/kernel", "lib/core/tape", "lib/ops/build", "lib/schema/model", "lib/query",
        ):
            self.assertFalse(is_format(non_fmt), non_fmt)

    def test_testkit_layer_enforcement(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._write(root, "testkit/kit.odin", 'package testkit\nimport "stury:host"\nimport "stury:lib/core/tape"\n')
            self._write(root, "json/test/t.odin", 'package json_tests\nimport "stury:testkit"\n')
            self._write(root, "json/bad.odin", 'package json\nimport "stury:testkit"\n')
            self._write(root, "engine/bad.odin", 'package engine\nimport "stury:testkit"\n')
            self._write(root, "test/util/bad.odin", 'package util\nimport "stury:testkit"\n')
            errs = check_layers(root)
            self.assertEqual(len(errs), 3, errs)
            self.assertTrue(any("json/bad.odin: json may not import testkit" in e for e in errs), errs)
            self.assertTrue(any("engine/bad.odin: engine may not import testkit" in e for e in errs), errs)
            self.assertTrue(any("test/util/bad.odin: test/util may not import testkit" in e for e in errs), errs)

    def test_wasm32_check_selection(self) -> None:
        lib = (
            "lib/base/kernel",
            "lib/core/tape",
            "lib/ops/build",
            "lib/schema/model",
            "lib/query",
            "json",
            "render",
            "jq",
            "jsonpath",
            "host",
            "testkit",
            "test/util",
            "test/mock",
            "engine",
            "stury",
            "capi",
        )
        pkgs = RepoPackages(lib=lib, test=("json/test",), probes=(), has_cli=True, all_pkgs=lib + ("json/test", "cli"))
        with mock.patch.object(cli, "hash_packages", return_value="k"):
            names = {job.name for job in cli._check_jobs("odin", "cid", pkgs, pkg_filter=[], skip_host_tests=set())}

        for tgt in FREESTANDING_TARGETS:
            self.assertIn(f"check:lib/base/kernel({tgt})", names)
        for pkg in ("lib/core/tape", "lib/ops/build", "lib/schema/model", "jq", "jsonpath"):
            self.assertIn(f"check:{pkg}(freestanding_wasm32)", names)
        for pkg in ("json", "render", "host", "testkit", "test/util", "test/mock", "engine", "stury", "capi", "cli", "lib/query"):
            self.assertNotIn(f"check:{pkg}(freestanding_wasm32)", names)


if __name__ == "__main__":
    unittest.main()
