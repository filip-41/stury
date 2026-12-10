"""Layer rules (`testkit`, `is_format`) and `freestanding_wasm32` check selection."""
from __future__ import annotations

import tempfile
import unittest
from pathlib import Path
from unittest import mock

from runner import cli
from runner.graph import RepoPackages
from runner.layers import check_layers, is_codec, is_format
from runner.targets import FREESTANDING_TARGETS


class LayersTest(unittest.TestCase):
    def _write(self, root: Path, rel: str, text: str) -> None:
        path = root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    def test_is_format_classifies_formats_and_excludes_non_formats(self) -> None:
        for fmt in ("formats/json", "formats/dsv", "formats/cbor", "formats/msgpack", "formats/toml", "formats/xml", "formats/html", "formats/yaml", "formats/dotenv", "formats/ini", "formats/hcl", "src/formats/json"):
            self.assertTrue(is_format(fmt), fmt)
        for non_fmt in (
            "render", "unknown", "host", "testkit", "testkit/util", "testkit/mock", "formats/json/test",
            "cli", "capi", "engine", "stury", "lang/jq", "lang/jsonpath",
            "lib/base/kernel", "lib/core/tape", "lib/core/docbuf", "lib/ops/build",
            "lib/schema/model", "lib/query", "lib/codec/binary", "lib/codec/config", "lib/codec/markup",
        ):
            self.assertFalse(is_format(non_fmt), non_fmt)
        self.assertTrue(is_codec("lib/codec/binary"))
        self.assertTrue(is_codec("lib/codec/config"))
        self.assertTrue(is_codec("lib/codec/markup"))
        self.assertFalse(is_codec("lib/codec/unknown"))
        self.assertFalse(is_codec("formats/cbor"))

    def test_docbuf_and_codec_layer_enforcement(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # Allowed: docbuf -> base/tape; ops -> docbuf; codecs -> base/core/ops/schema; family formats -> own codec.
            self._write(root, "src/lib/core/docbuf/ok.odin", 'package docbuf\nimport "stury:lib/base/spell"\nimport "stury:lib/core/tape"\n')
            self._write(root, "src/lib/ops/write/ok.odin", 'package write\nimport "stury:lib/core/docbuf"\n')
            self._write(root, "src/lib/codec/binary/ok.odin", 'package binary\nimport "stury:lib/core/tape"\nimport "stury:lib/ops/build"\nimport "stury:lib/ops/edit"\nimport "stury:lib/schema/rules"\n')
            self._write(root, "src/lib/codec/markup/ok.odin", 'package markup\nimport "stury:lib/core/tape"\nimport "stury:lib/ops/edit"\nimport "stury:lib/ops/typed"\n')
            self._write(root, "src/lib/codec/config/ok.odin", 'package config\nimport "stury:lib/core/tape"\nimport "stury:lib/ops/write"\n')
            self._write(root, "src/formats/cbor/ok.odin", 'package cbor\nimport "stury:lib/codec/binary"\n')
            self._write(root, "src/formats/msgpack/ok.odin", 'package msgpack\nimport "stury:lib/codec/binary"\n')
            self._write(root, "src/formats/xml/ok.odin", 'package xml\nimport "stury:lib/codec/markup"\n')
            self._write(root, "src/formats/html/ok.odin", 'package html\nimport "stury:lib/codec/markup"\n')
            self._write(root, "src/formats/dotenv/ok.odin", 'package dotenv\nimport "stury:lib/codec/config"\n')
            self._write(root, "src/formats/ini/ok.odin", 'package ini\nimport "stury:lib/codec/config"\n')
            self._write(root, "src/formats/hcl/ok.odin", 'package hcl\nimport "stury:lib/codec/config"\n')

            # Disallowed edges across docbuf, codecs, and cross-family/non-family formats.
            self._write(root, "src/lib/core/docbuf/bad_hook.odin", 'package docbuf\nimport "stury:lib/core/hook"\n')
            self._write(root, "src/lib/core/tape/bad_docbuf.odin", 'package tape\nimport "stury:lib/core/docbuf"\n')
            self._write(root, "src/lib/core/hook/bad_docbuf.odin", 'package hook\nimport "stury:lib/core/docbuf"\n')
            self._write(root, "src/lib/ops/build/bad_codec.odin", 'package build\nimport "stury:lib/codec/binary"\n')
            self._write(root, "src/lib/codec/binary/bad_sib.odin", 'package binary\nimport "stury:lib/codec/markup"\n')
            self._write(root, "src/lib/codec/binary/bad_query.odin", 'package binary\nimport "stury:lib/query"\n')
            self._write(root, "src/lib/codec/markup/bad_fmt.odin", 'package markup\nimport "stury:formats/xml"\n')
            self._write(root, "src/formats/json/bad_codec.odin", 'package json\nimport "stury:lib/codec/binary"\n')
            self._write(root, "src/formats/xml/bad_codec.odin", 'package xml\nimport "stury:lib/codec/binary"\n')
            self._write(root, "src/formats/cbor/bad_codec.odin", 'package cbor\nimport "stury:lib/codec/markup"\n')
            self._write(root, "src/engine/bad_codec.odin", 'package engine\nimport "stury:lib/codec/markup"\n')

            errs = check_layers(root)
            self.assertEqual(len(errs), 11, errs)
            for want in (
                "src/lib/core/docbuf/bad_hook.odin: src/lib/core/docbuf may not import lib/core/hook",
                "src/lib/core/tape/bad_docbuf.odin: src/lib/core/tape may not import lib/core/docbuf",
                "src/lib/core/hook/bad_docbuf.odin: src/lib/core/hook may not import lib/core/docbuf",
                "src/lib/ops/build/bad_codec.odin: src/lib/ops/build may not import lib/codec/binary",
                "src/lib/codec/binary/bad_sib.odin: src/lib/codec/binary may not import lib/codec/markup",
                "src/lib/codec/binary/bad_query.odin: src/lib/codec/binary may not import lib/query",
                "src/lib/codec/markup/bad_fmt.odin: src/lib/codec/markup may not import formats/xml",
                "src/formats/json/bad_codec.odin: src/formats/json may not import lib/codec/binary",
                "src/formats/xml/bad_codec.odin: src/formats/xml may not import lib/codec/binary",
                "src/formats/cbor/bad_codec.odin: src/formats/cbor may not import lib/codec/markup",
                "src/engine/bad_codec.odin: src/engine may not import lib/codec/markup",
            ):
                self.assertTrue(any(want in e for e in errs), f"missing {want!r} in {errs}")

    def test_os_and_temp_allocator_bans(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # Allowed: cli, host, tests, and comments mentioning them.
            self._write(root, "src/cli/ok.odin", 'package cli\nimport "core:os"\nf :: proc() { _ = context.temp_allocator }\n')
            self._write(root, "src/host/ok.odin", 'package host\nimport "core:os"\n')
            self._write(root, "src/formats/json/test/ok.odin", 'package json_tests\nimport "core:os"\nf :: proc() { _ = context.temp_allocator }\n')
            self._write(root, "src/lib/ops/write/comment_ok.odin", 'package write\n// zero core:os and zero context.temp_allocator\n')

            # Disallowed in library, codec, format, and facade packages.
            self._write(root, "src/lib/core/docbuf/bad_os.odin", 'package docbuf\nimport "core:os"\n')
            self._write(root, "src/lib/codec/binary/bad_os2.odin", 'package binary\nimport "core:os/os2"\n')
            self._write(root, "src/formats/xml/bad_temp.odin", 'package xml\nf :: proc() { _ = context.temp_allocator }\n')
            self._write(root, "src/engine/bad_os.odin", 'package engine\nimport "core:os"\n')
            self._write(root, "src/capi/bad_temp.odin", 'package capi\nf :: proc() { _ = context.temp_allocator }\n')
            self._write(root, "src/stury/bad_temp.odin", 'package stury\nf :: proc() { _ = context.temp_allocator }\n')
            self._write(root, "src/render/bad_os.odin", 'package render\nimport "core:os"\n')
            self._write(root, "src/lang/jq/bad_temp.odin", 'package jq\nf :: proc() { _ = context.temp_allocator }\n')

            errs = check_layers(root)
            self.assertEqual(len(errs), 8, errs)
            for want in (
                "src/lib/core/docbuf/bad_os.odin: src/lib/core/docbuf may not import core:os",
                "src/lib/codec/binary/bad_os2.odin: src/lib/codec/binary may not import core:os/os2",
                "src/formats/xml/bad_temp.odin: src/formats/xml may not use context.temp_allocator",
                "src/engine/bad_os.odin: src/engine may not import core:os",
                "src/capi/bad_temp.odin: src/capi may not use context.temp_allocator",
                "src/stury/bad_temp.odin: src/stury may not use context.temp_allocator",
                "src/render/bad_os.odin: src/render may not import core:os",
                "src/lang/jq/bad_temp.odin: src/lang/jq may not use context.temp_allocator",
            ):
                self.assertTrue(any(want in e for e in errs), f"missing {want!r} in {errs}")

    def test_render_and_facade_layer_enforcement(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # Allowed edges: render -> tape/write; engine -> render + formats; stury -> engine/lang; capi -> stury/engine/lib.
            self._write(root, "src/render/ok.odin", 'package render\nimport "stury:lib/core/tape"\nimport "stury:lib/ops/write"\n')
            self._write(root, "src/engine/ok.odin", 'package engine\nimport "stury:render"\nimport "stury:formats/json"\nimport "stury:formats/yaml"\n')
            self._write(root, "src/stury/ok.odin", 'package stury\nimport "stury:engine"\nimport "stury:lang/jq"\nimport "stury:lang/jsonpath"\n')
            self._write(root, "src/capi/ok.odin", 'package capi\nimport "stury:stury"\nimport "stury:engine"\nimport "stury:lib/core/tape"\n')

            # Disallowed edges: render importing formats/query/other ops; stury/capi importing formats/render/host; engine importing host.
            self._write(root, "src/render/bad_fmt.odin", 'package render\nimport "stury:formats/json"\n')
            self._write(root, "src/render/bad_op.odin", 'package render\nimport "stury:lib/ops/edit"\n')
            self._write(root, "src/stury/bad_fmt.odin", 'package stury\nimport "stury:formats/json"\n')
            self._write(root, "src/stury/bad_render.odin", 'package stury\nimport "stury:render"\n')
            self._write(root, "src/stury/bad_host.odin", 'package stury\nimport "stury:host"\n')
            self._write(root, "src/capi/bad_fmt.odin", 'package capi\nimport "stury:formats/yaml"\n')
            self._write(root, "src/capi/bad_render.odin", 'package capi\nimport "stury:render"\n')
            self._write(root, "src/engine/bad_host.odin", 'package engine\nimport "stury:host"\n')
            self._write(root, "src/mystery/bad.odin", 'package mystery\nimport "stury:lib/core/tape"\n')

            errs = check_layers(root)
            self.assertEqual(len(errs), 9, errs)
            for want in (
                "src/render/bad_fmt.odin: src/render may not import formats/json",
                "src/render/bad_op.odin: src/render may not import lib/ops/edit",
                "src/stury/bad_fmt.odin: src/stury may not import formats/json",
                "src/stury/bad_render.odin: src/stury may not import render",
                "src/stury/bad_host.odin: src/stury may not import host",
                "src/capi/bad_fmt.odin: src/capi may not import formats/yaml",
                "src/capi/bad_render.odin: src/capi may not import render",
                "src/engine/bad_host.odin: src/engine may not import host",
                "src/mystery/bad.odin: src/mystery may not import lib/core/tape",
            ):
                self.assertTrue(any(want in e for e in errs), f"missing {want!r} in {errs}")

    def test_testkit_layer_enforcement(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._write(root, "src/testkit/kit.odin", 'package testkit\nimport "stury:host"\nimport "stury:lib/core/tape"\n')
            self._write(root, "src/formats/json/test/t.odin", 'package json_tests\nimport "stury:testkit"\n')
            self._write(root, "src/formats/json/bad.odin", 'package json\nimport "stury:testkit"\n')
            self._write(root, "src/engine/bad.odin", 'package engine\nimport "stury:testkit"\n')
            self._write(root, "src/testkit/util/bad.odin", 'package util\nimport "stury:testkit"\n')
            errs = check_layers(root)
            self.assertEqual(len(errs), 3, errs)
            self.assertTrue(any("src/formats/json/bad.odin: src/formats/json may not import testkit" in e for e in errs), errs)
            self.assertTrue(any("src/engine/bad.odin: src/engine may not import testkit" in e for e in errs), errs)
            self.assertTrue(any("src/testkit/util/bad.odin: src/testkit/util may not import testkit" in e for e in errs), errs)

    def test_wasm32_check_selection(self) -> None:
        lib = (
            "src/lib/base/kernel",
            "src/lib/core/tape",
            "src/lib/core/docbuf",
            "src/lib/ops/build",
            "src/lib/schema/model",
            "src/lib/query",
            "src/lib/codec/binary",
            "src/lib/codec/markup",
            "src/formats/json",
            "src/render",
            "src/lang/jq",
            "src/lang/jsonpath",
            "src/host",
            "src/testkit",
            "src/testkit/util",
            "src/testkit/mock",
            "src/engine",
            "src/stury",
            "src/capi",
        )
        pkgs = RepoPackages(lib=lib, test=("src/formats/json/test",), probes=(), has_cli=True, all_pkgs=lib + ("src/formats/json/test", "src/cli"))
        with mock.patch.object(cli, "hash_packages", return_value="k"):
            names = {job.name for job in cli._check_jobs("odin", "cid", pkgs, pkg_filter=[], skip_host_tests=set())}

        for tgt in FREESTANDING_TARGETS:
            self.assertIn(f"check:src/lib/base/kernel({tgt})", names)
        for pkg in ("src/lib/core/tape", "src/lib/core/docbuf", "src/lib/ops/build", "src/lib/schema/model", "src/lib/codec/binary", "src/lib/codec/markup", "src/lang/jq", "src/lang/jsonpath"):
            self.assertIn(f"check:{pkg}(freestanding_wasm32)", names)
        for pkg in ("src/formats/json", "src/render", "src/host", "src/testkit", "src/testkit/util", "src/testkit/mock", "src/engine", "src/stury", "src/capi", "src/cli", "src/lib/query"):
            self.assertNotIn(f"check:{pkg}(freestanding_wasm32)", names)


if __name__ == "__main__":
    unittest.main()
