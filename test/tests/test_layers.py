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
        for fmt in ("json", "dsv", "cbor", "msgpack", "toml", "xml", "html", "yaml"):
            self.assertTrue(is_format(fmt), fmt)
        for non_fmt in (
            "render", "unknown", "host", "testkit", "test/util", "test/mock", "json/test",
            "cli", "capi", "engine", "stury", "jq", "jsonpath",
            "lib/base/kernel", "lib/core/tape", "lib/ops/build", "lib/schema/model", "lib/query",
        ):
            self.assertFalse(is_format(non_fmt), non_fmt)

    def test_render_and_facade_layer_enforcement(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # Allowed edges: render -> tape/write; engine -> render + formats; stury -> engine/jq/jsonpath; capi -> stury/engine/lib.
            self._write(root, "render/ok.odin", 'package render\nimport "stury:lib/core/tape"\nimport "stury:lib/ops/write"\n')
            self._write(root, "engine/ok.odin", 'package engine\nimport "stury:render"\nimport "stury:json"\nimport "stury:yaml"\n')
            self._write(root, "stury/ok.odin", 'package stury\nimport "stury:engine"\nimport "stury:jq"\nimport "stury:jsonpath"\n')
            self._write(root, "capi/ok.odin", 'package capi\nimport "stury:stury"\nimport "stury:engine"\nimport "stury:lib/core/tape"\n')

            # Disallowed edges: render importing formats/query/other ops; stury/capi importing formats/render/host; engine importing host.
            self._write(root, "render/bad_fmt.odin", 'package render\nimport "stury:json"\n')
            self._write(root, "render/bad_op.odin", 'package render\nimport "stury:lib/ops/edit"\n')
            self._write(root, "stury/bad_fmt.odin", 'package stury\nimport "stury:json"\n')
            self._write(root, "stury/bad_render.odin", 'package stury\nimport "stury:render"\n')
            self._write(root, "stury/bad_host.odin", 'package stury\nimport "stury:host"\n')
            self._write(root, "capi/bad_fmt.odin", 'package capi\nimport "stury:yaml"\n')
            self._write(root, "capi/bad_render.odin", 'package capi\nimport "stury:render"\n')
            self._write(root, "engine/bad_host.odin", 'package engine\nimport "stury:host"\n')
            self._write(root, "mystery/bad.odin", 'package mystery\nimport "stury:lib/core/tape"\n')

            errs = check_layers(root)
            self.assertEqual(len(errs), 9, errs)
            for want in (
                "render/bad_fmt.odin: render may not import json",
                "render/bad_op.odin: render may not import lib/ops/edit",
                "stury/bad_fmt.odin: stury may not import json",
                "stury/bad_render.odin: stury may not import render",
                "stury/bad_host.odin: stury may not import host",
                "capi/bad_fmt.odin: capi may not import yaml",
                "capi/bad_render.odin: capi may not import render",
                "engine/bad_host.odin: engine may not import host",
                "mystery/bad.odin: mystery may not import lib/core/tape",
            ):
                self.assertTrue(any(want in e for e in errs), f"missing {want!r} in {errs}")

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
