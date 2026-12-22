"""Differential format-parser harness (JSON, NDJSON/JSONC/JSON5, YAML, TOML, CBOR, MsgPack, Parquet, CSV/TSV, INI, .bstury, .properties, Lua)."""

from __future__ import annotations

import configparser
import csv
import io
import json
import os
import random
import re
import tempfile
import time
from typing import Any, Optional

from .common import Env, ReproRecorder, SuiteResult, normalize_value, run_cli, same_value, strict_json_loads


def _stury_to_json(env: Env, fmt: str, raw: bytes, extra: Optional[list[str]] = None) -> tuple[bool, Any]:
    args = ["fmt", "--from", fmt, "--to", "json", "-c", *(extra or [])]
    rc, out_b, err_b = run_cli(env.stury_bin, args, input_bytes=raw, timeout=8.0)
    if rc != 0:
        return False, err_b.decode("utf-8", "replace").strip() or f"rc={rc}"
    txt = out_b.decode("utf-8", "replace").strip()
    if not txt:
        return True, None
    try:
        return True, json.loads(txt)
    except Exception as e:
        return False, f"stury emitted invalid json: {e}: {txt[:120]}"


def _check_matches_fmt(env: Env, fmt: str, raw: bytes, fmt_ok: bool, cid: str, repro: ReproRecorder, res: SuiteResult, extra: Optional[list[str]] = None) -> bool:
    """Verify `stury check --from <fmt>` agrees with `stury fmt --from <fmt> --to json`."""
    crc, _, cerr = run_cli(env.stury_bin, ["check", "--from", fmt, *(extra or [])], input_bytes=raw, timeout=8.0)
    chk_ok = (crc == 0)
    if chk_ok != fmt_ok:
        rp = repro.save("parsers", f"check_{fmt}:{cid}", "check_fmt_mismatch", f"check_rc={crc} fmt_ok={fmt_ok} cerr={cerr.decode('utf-8','replace').strip()}", artifacts={f"input.{fmt}": raw})
        res.note_failure(f"check_{fmt}:{cid}", "check_fmt_mismatch", f"check_rc={crc} fmt_ok={fmt_ok}", rp)
        return False
    return True


_JSON_EDGE_CASES: list[tuple[str, bytes]] = [
    ("obj_empty", b"{}"),
    ("arr_empty", b"[]"),
    ("scalars", b'[null,true,false,0,-1,3.14,1e5,1e-5,"","hi"]'),
    ("escapes", br'"\"\\\/\b\f\n\r\t\u0041\u00e9"'),
    ("surrogate_pair", br'"\uD83D\uDE80"'),
    ("ws", b' \t\r\n { "a" : [ 1 , 2 ] } \n'),
    ("neg_zero", b"-0"),
    ("big_int_53", b"9007199254740993"),
    ("i64_max", b"9223372036854775807"),
    ("i64_min", b"-9223372036854775808"),
    ("nested_ok", b'{"a":{"b":{"c":[1,2,{"d":true}]}}}'),
    ("bad_nan", b"NaN"),
    ("bad_inf", b"Infinity"),
    ("bad_neginf", b"-Infinity"),
    ("bad_trailing_comma_arr", b"[1,]"),
    ("bad_trailing_comma_obj", b'{"a":1,}'),
    ("bad_leading_zero", b"01"),
    ("bad_neg_leading_zero", b"-01"),
    ("bad_plus_num", b"+1"),
    ("bad_single_quote", b"'a'"),
    ("bad_unquoted_key", b"{a:1}"),
    ("bad_comment", b"/*c*/{}"),
    ("bad_trailing_garbage", b"{} 1"),
    ("bad_ctrl_in_str", b'"a\x00b"'),
    ("bad_ctrl_1f", b'"a\x1fb"'),
    ("bad_unesc_nl", b'"a\nb"'),
    ("bad_lone_high_surr", br'"\uD800"'),
    ("bad_lone_low_surr", br'"\uDC00"'),
    ("bad_invalid_utf8", b'"\xff"'),
    ("bad_empty", b""),
    ("bad_trunc_arr", b"[1,2"),
    ("bad_trunc_num", b"1."),
    ("bad_trunc_exp", b"1e"),
    ("bad_hex_num", b"0x10"),
]


def _rand_py_value(rng: random.Random, depth: int, *, allow_bytes: bool = False, allow_none: bool = True) -> Any:
    if depth >= 3 or rng.random() < 0.45:
        choices = ["int", "float", "bool", "str"]
        if allow_none:
            choices.append("none")
        if allow_bytes:
            choices.append("bytes")
        k = rng.choice(choices)
        if k == "none":
            return None
        if k == "bool":
            return rng.choice([True, False])
        if k == "int":
            return rng.choice([0, 1, -1, 42, -100, 123456, 2**53 + 1 if allow_bytes else 999])
        if k == "float":
            return rng.choice([0.5, -2.5, 3.25, 10.75])
        if k == "bytes":
            return rng.randbytes(rng.randint(0, 8))
        return rng.choice(["", "hello", "a:b", "yes", "no", "true", "010", "é", "line1\nline2"])
    if rng.random() < 0.5:
        return [_rand_py_value(rng, depth + 1, allow_bytes=allow_bytes, allow_none=allow_none) for _ in range(rng.randint(0, 3))]
    keys = rng.sample(["a", "b", "c", "x", "y", "k"], rng.randint(0, 3))
    return {k: _rand_py_value(rng, depth + 1, allow_bytes=allow_bytes, allow_none=allow_none) for k in keys}


def _mutate_json(rng: random.Random, raw: bytes) -> bytes:
    if not raw:
        return b"{"
    b = bytearray(raw)
    kind = rng.choice(["truncate", "flip_byte", "insert_comma", "drop_byte", "append_garbage"])
    if kind == "truncate":
        return bytes(b[: rng.randint(1, max(1, len(b) - 1))])
    if kind == "flip_byte":
        b[rng.randrange(len(b))] = rng.choice([ord(","), ord(":"), ord("]"), ord('"'), ord("\\"), 0x01, 0xFF])
        return bytes(b)
    if kind == "insert_comma":
        pos = rng.randrange(len(b))
        b[pos:pos] = b","
        return bytes(b)
    if kind == "drop_byte":
        del b[rng.randrange(len(b))]
        return bytes(b)
    return bytes(b) + rng.choice([b" 1", b",", b"]", b"\x00"])


def _run_json_diff(env: Env, cases: int, rng: random.Random, repro: ReproRecorder, res: SuiteResult) -> None:
    simdjson_bin = env.path("simdjson")
    yyjson_bin = env.path("yyjson")
    if not simdjson_bin:
        res.note_skip("simdjson probe unavailable")
    if not yyjson_bin:
        res.note_skip("yyjson probe unavailable")

    test_cases = list(_JSON_EDGE_CASES)
    n_rand = max(min(cases // 4, 120), 20)
    for i in range(n_rand):
        raw = json.dumps(_rand_py_value(rng, 0), ensure_ascii=False).encode("utf-8")
        test_cases.append((f"rand_json_{i}", raw))
        if i % 3 == 0:
            test_cases.append((f"rand_bad_json_{i}", _mutate_json(rng, raw)))

    for cid, raw in test_cases:
        py_ok, py_val = strict_json_loads(raw)
        st_ok, st_val = _stury_to_json(env, "json", raw)
        # Compare `check` exit code against `fmt` exit code directly (for single-value JSON
        # validity we still check `py_ok` / `simdjson` / `yyjson` right below).
        crc, _, cerr = run_cli(env.stury_bin, ["check", "--from", "json"], input_bytes=raw, timeout=8.0)
        frc, _, ferr = run_cli(env.stury_bin, ["fmt", "--from", "json", "--to", "json", "-c"], input_bytes=raw, timeout=8.0)
        if (crc == 0) != (frc == 0):
            rp = repro.save("parsers", f"check_json:{cid}", "check_fmt_mismatch", f"check_rc={crc} fmt_rc={frc} cerr={cerr.decode('utf-8','replace').strip()} ferr={ferr.decode('utf-8','replace').strip()}", artifacts={"input.json": raw})
            res.note_failure(f"check_json:{cid}", "check_fmt_mismatch", f"check_rc={crc} fmt_rc={frc}", rp)
            continue

        failed = False
        if py_ok != st_ok:
            if py_ok and not st_ok and cid in ("bad_lone_high_surr", "bad_lone_low_surr"):
                # Do NOT continue: still cross-check simdjson & yyjson below!
                res.note_ledger("python json.loads permits lone UTF-16 surrogates; RFC 8259 UTF-8 rejects them")
            else:
                rp = repro.save("parsers", f"json:{cid}", "json_validity_mismatch", f"python={py_ok} stury={st_ok} ({st_val})", artifacts={"input.json": raw})
                res.note_failure(f"json:{cid}", "json_validity_mismatch", f"python={py_ok} stury={st_ok}", rp)
                continue
        elif py_ok and not same_value(py_val, st_val):
            rp = repro.save("parsers", f"json:{cid}", "json_value_mismatch", f"python={py_val!r} stury={st_val!r}", artifacts={"input.json": raw})
            res.note_failure(f"json:{cid}", "json_value_mismatch", f"python={py_val!r} stury={st_val!r}", rp)
            continue

        for name, probe_bin in (("simdjson", simdjson_bin), ("yyjson", yyjson_bin)):
            if not probe_bin:
                continue
            rc, out_b, err_b = run_cli(probe_bin, [], input_bytes=raw, timeout=5.0)
            if rc != 0:
                rp = repro.save("parsers", f"json_{name}:{cid}", f"{name}_probe_error", f"rc={rc} stderr={err_b.decode('utf-8','replace')}", artifacts={"input.json": raw})
                res.note_failure(f"json_{name}:{cid}", f"{name}_probe_error", f"rc={rc}", rp)
                failed = True
                break
            try:
                pj = json.loads(out_b.decode("utf-8"))
            except Exception as e:
                res.note_failure(f"json_{name}:{cid}", f"{name}_probe_bad_json", str(e))
                failed = True
                break
            p_ok = bool(pj.get("ok"))
            if p_ok != st_ok:
                rp = repro.save("parsers", f"json_{name}:{cid}", f"{name}_mismatch", f"{name}={p_ok} ({pj.get('err','')}) stury={st_ok}", artifacts={"input.json": raw})
                res.note_failure(f"json_{name}:{cid}", f"{name}_mismatch", f"{name}={p_ok} stury={st_ok}", rp)
                failed = True
                break
            if name == "yyjson" and p_ok and "json" in pj and not same_value(pj["json"], st_val):
                rp = repro.save("parsers", f"json_yyjson:{cid}", "yyjson_value_mismatch", f"yyjson={pj['json']!r} stury={st_val!r}", artifacts={"input.json": raw})
                res.note_failure(f"json_yyjson:{cid}", "yyjson_value_mismatch", f"yyjson={pj['json']!r} stury={st_val!r}", rp)
                failed = True
                break
        if not failed:
            res.passed += 1


def _run_json_dialects_diff(env: Env, repro: ReproRecorder, res: SuiteResult) -> None:
    # NDJSON
    nd_raw = b'{"a":1}\n{"b":2}\n[true,null]\n'
    rc, out_b, err_b = run_cli(env.stury_bin, ["fmt", "--from", "ndjson", "--to", "json", "-c"], input_bytes=nd_raw)
    lines = [json.loads(ln) for ln in out_b.decode("utf-8", "replace").splitlines() if ln] if rc == 0 else []
    if rc != 0 or lines != [{"a": 1}, {"b": 2}, [True, None]]:
        rp = repro.save("parsers", "ndjson:basic", "ndjson_mismatch", f"rc={rc} lines={lines} err={err_b.decode('utf-8','replace')}")
        res.note_failure("ndjson:basic", "ndjson_mismatch", f"rc={rc} lines={lines}", rp)
    else:
        res.passed += 1
    # JSONC / JSON5
    for cid, fmt, raw, want in [
        ("jsonc_comments", "jsonc", b'// line\n{/* block */ "a": 1, "b": [2, 3,],}\n', {"a": 1, "b": [2, 3]}),
        ("json5_basic", "json5", b"{unquoted: 'hi', num: +4, hex: 0x10, arr: [1,],}\n", {"unquoted": "hi", "num": 4, "hex": 16, "arr": [1]}),
    ]:
        ok, val = _stury_to_json(env, fmt, raw)
        if not ok or not same_value(val, want):
            rp = repro.save("parsers", f"{fmt}:{cid}", f"{fmt}_mismatch", f"ok={ok} val={val!r} want={want!r}", artifacts={f"in.{fmt}": raw})
            res.note_failure(f"{fmt}:{cid}", f"{fmt}_mismatch", f"ok={ok} val={val!r}", rp)
        elif _check_matches_fmt(env, fmt, raw, ok, cid, repro, res):
            res.passed += 1


_YAML_CASES: list[tuple[str, str]] = [
    ("basic_map", "a: 1\nb: hello\nc: true\nd: null\n"),
    ("seq_block", "- 1\n- two\n- false\n- null\n"),
    ("nested", "root:\n  items:\n    - name: alpha\n      val: 10\n    - name: beta\n      val: 20\n"),
    ("flow", "{a: [1, 2, 3], b: {x: true, y: 'str'}}\n"),
    ("literal_block", "text: |\n  line1\n  line2\n"),
    ("folded_block", "text: >\n  hello\n  world\n"),
    ("anchors", "base: &b\n  x: 1\n  y: 2\ncopy: *b\n"),
    ("yaml12_yes_oct", "y: yes\nn: no\noct: 010\n"),
    ("quoted_yn", "a: 'y'\nb: 'n'\n'y': 1\n'n': 2\n"),
    ("explicit_tags", "a: !!str 123\nb: !!int '45'\n"),
    ("unicode", "k: 日本語\nemoji: 🚀\n"),
    ("quoted_keys", "'true': 1\n'123': two\n"),
    ("bad_tabs", "a:\n\t- 1\n"),
    ("bad_unclosed_flow", "{a: [1, 2}\n"),
]

_UNQUOTED_YN_RE = re.compile(r"(?<![\"'A-Za-z0-9_])([yYnN])(?=\s*[:,\}\]\n]|$)")


def _has_unquoted_yn(text: str) -> bool:
    for line in text.splitlines():
        stripped = re.sub(r"'[^']*'|\"[^\"]*\"", "", line)
        stripped = re.sub(r"(?:^|\s)#.*$", "", stripped)
        if _UNQUOTED_YN_RE.search(stripped):
            return True
    return False


def _gen_random_yaml(rng: random.Random) -> str:
    if rng.random() < 0.15:
        return rng.choice(["a:\n\t- 1\n", "{a: [1, 2}\n", "- a\n  b: 1\n", "a: 'unterminated\n"])
    lines = [
        f"{k}: {rng.choice(['1', '-2', '3.5', 'true', 'false', 'null', 'hello', chr(39)+'y'+chr(39), chr(39)+'n'+chr(39), '[1, 2]'])}"
        for k in rng.sample(["a", "b", "c", "name", "flag", "count"], rng.randint(1, 4))
    ]
    return "\n".join(lines) + "\n"


def _run_yaml_diff(env: Env, cases: int, extended: bool, rng: random.Random, repro: ReproRecorder, res: SuiteResult) -> None:
    yq_bin = env.path("yq")
    has_pyyaml = env.has("pyyaml")
    if not yq_bin:
        res.note_skip("yq not found on PATH")
    if not has_pyyaml:
        res.note_skip("pyyaml not installed")
    yaml_mod = __import__("yaml") if has_pyyaml else None

    yaml_cases = list(_YAML_CASES)
    for i in range(max(min(cases // 8, 60 if extended else 20), 6)):
        yaml_cases.append((f"rand_yaml_{i}", _gen_random_yaml(rng)))

    for cid, text in yaml_cases:
        raw = text.encode("utf-8")
        if yq_bin:
            st_ok, st_val = _stury_to_json(env, "yaml", raw)
            rc, out_b, _ = run_cli(yq_bin, ["-p", "yaml", "-o", "json", "-I", "0"], input_bytes=raw, timeout=8.0)
            yq_ok, yq_val = (rc == 0), None
            if yq_ok:
                try:
                    yq_val = json.loads(out_b.decode("utf-8"))
                except Exception:
                    yq_ok = False
            if st_ok != yq_ok:
                rp = repro.save("parsers", f"yaml_yq:{cid}", "yaml_validity_mismatch", f"yq={yq_ok} stury={st_ok} ({st_val})", artifacts={"input.yaml": raw})
                res.note_failure(f"yaml_yq:{cid}", "yaml_validity_mismatch", f"yq={yq_ok} stury={st_ok}", rp)
            elif st_ok and not same_value(st_val, yq_val):
                rp = repro.save("parsers", f"yaml_yq:{cid}", "yaml_value_mismatch", f"yq={yq_val!r} stury={st_val!r}", artifacts={"input.yaml": raw})
                res.note_failure(f"yaml_yq:{cid}", "yaml_value_mismatch", f"yq={yq_val!r} stury={st_val!r}", rp)
            elif _check_matches_fmt(env, "yaml", raw, st_ok, cid, repro, res):
                res.passed += 1

        if yaml_mod is not None:
            st_ok, st_val = _stury_to_json(env, "yaml", raw, extra=["--yaml-schema", "1.1"])
            try:
                py_ok, py_val = True, normalize_value(yaml_mod.load(text, Loader=yaml_mod.SafeLoader))
            except Exception as e:
                py_ok, py_val = False, f"{type(e).__name__}: {e}"
            if st_ok != py_ok:
                rp = repro.save("parsers", f"yaml_py:{cid}", "pyyaml_validity_mismatch", f"pyyaml={py_ok} ({py_val}) stury={st_ok} ({st_val})", artifacts={"input.yaml": raw})
                res.note_failure(f"yaml_py:{cid}", "pyyaml_validity_mismatch", f"pyyaml={py_ok} stury={st_ok}", rp)
            elif st_ok and not same_value(st_val, py_val):
                def _norm_yn(v: Any) -> Any:
                    if isinstance(v, dict):
                        return {("true" if k in ("y", "Y") else "false" if k in ("n", "N") else k): _norm_yn(x) for k, x in v.items()}
                    if isinstance(v, list):
                        return [_norm_yn(x) for x in v]
                    return True if v in ("y", "Y") else False if v in ("n", "N") else v
                if _has_unquoted_yn(text) and same_value(st_val, _norm_yn(py_val)):
                    res.note_ledger("pyyaml omits single-letter YAML 1.1 y/Y/n/N booleans")
                else:
                    rp = repro.save("parsers", f"yaml_py:{cid}", "pyyaml_value_mismatch", f"pyyaml={py_val!r} stury={st_val!r}", artifacts={"input.yaml": raw})
                    res.note_failure(f"yaml_py:{cid}", "pyyaml_value_mismatch", f"pyyaml={py_val!r} stury={st_val!r}", rp)
            else:
                res.passed += 1


_TOML_CASES: list[tuple[str, str]] = [
    ("basic", 'title = "demo"\ncount = 42\npi = 3.5\nok = true\n'),
    ("tables", '[a]\nx = 1\n[a.b]\ny = "hi"\n'),
    ("array_of_tables", '[[items]]\nname = "a"\n[[items]]\nname = "b"\n'),
    ("inline_table", 'p = { x = 1, y = 2 }\narr = [1, "two", false]\n'),
    ("multiline", 's = """\nhello\nworld"""\nlit = \'a\\b\'\n'),
    ("integers", "hex = 0x10\noct = 0o10\nbin = 0b1010\nsep = 1_000\n"),
    ("dotted_keys", "a.b.c = 99\n"),
    ("bad_dup_key", "a = 1\na = 2\n"),
    ("bad_dotted_conflict", "a.b = 1\na = 2\n"),
    ("bad_syntax", "a = [\n"),
    ("bad_leading_zero", "a = 01\n"),
    ("bad_bare_value", "a = foo\n"),
]


def _run_toml_diff(env: Env, cases: int, extended: bool, rng: random.Random, repro: ReproRecorder, res: SuiteResult) -> None:
    if not env.has("tomllib"):
        res.note_skip("tomllib unavailable")
        return
    import tomllib

    toml_cases = list(_TOML_CASES)
    n_rand = max(min(cases // 10, 50 if extended else 15), 5)
    if env.has("tomli_w"):
        import tomli_w
        for i in range(n_rand):
            obj = {f"k{j}": _rand_py_value(rng, 1, allow_none=False) for j in range(rng.randint(1, 4))}
            try:
                toml_cases.append((f"roundtrip_{i}", tomli_w.dumps(obj)))
            except Exception:
                pass
    else:
        res.note_skip("tomli_w not installed (TOML round-trip generation skipped)")

    for i in range(max(n_rand // 3, 4)):
        toml_cases.append((f"rand_bad_{i}", rng.choice([f"k = 0{i+1}\n", f"a = {i}\na = {i+1}\n", "t = { a = 1, }\n", "x = [1, 2\n"])))

    for cid, text in toml_cases:
        raw = text.encode("utf-8")
        try:
            py_ok, py_val, py_err = True, tomllib.loads(text), ""
        except Exception as e:
            py_ok, py_val, py_err = False, None, str(e)
        st_ok, st_val = _stury_to_json(env, "toml1.0", raw)
        if py_ok != st_ok:
            rp = repro.save("parsers", f"toml:{cid}", "toml_validity_mismatch", f"tomllib={py_ok} ({py_err}) stury={st_ok} ({st_val})", artifacts={"input.toml": raw})
            res.note_failure(f"toml:{cid}", "toml_validity_mismatch", f"tomllib={py_ok} stury={st_ok}", rp)
        elif py_ok and not same_value(py_val, st_val):
            rp = repro.save("parsers", f"toml:{cid}", "toml_value_mismatch", f"tomllib={py_val!r} stury={st_val!r}", artifacts={"input.toml": raw})
            res.note_failure(f"toml:{cid}", "toml_value_mismatch", f"tomllib={py_val!r} stury={st_val!r}", rp)
        elif _check_matches_fmt(env, "toml1.0", raw, st_ok, cid, repro, res):
            res.passed += 1


def _run_cbor_diff(env: Env, rng: random.Random, repro: ReproRecorder, res: SuiteResult) -> None:
    if not env.has("cbor2"):
        res.note_skip("cbor2 not installed")
        return
    import cbor2

    values: list[Any] = [
        None, True, False, 0, 1, -1, 42, -1000, 2**32, 2**50, -2**63,
        0.5, -2.5, "", "hello", "日本語",
        [], [1, "a", True, None],
        {}, {"a": 1, "b": [2, 3], "c": {"d": False}},
        b"\x00\x01\xffhello",
        {"bin": b"stury"},
        cbor2.CBORTag(24, b"\x01"),
        cbor2.undefined,
    ]
    for _ in range(15):
        values.append(_rand_py_value(rng, 0, allow_bytes=True))

    samples: list[tuple[str, bytes]] = [(f"valid_{i}", cbor2.dumps(v)) for i, v in enumerate(values)]
    samples.extend([
        ("indef_array", b"\x9f\x01\x02\xff"),
        ("indef_map", b"\xbf\x61a\x01\xff"),
        ("float16_one", b"\xf9\x3c\x00"),
        ("bad_trunc_str", b"\x65ab"),
        ("bad_trunc_arr", b"\x82\x01"),
        ("bad_reserved", b"\x1c"),
    ])

    for cid, raw in samples:
        try:
            py_ok, py_val = True, normalize_value(cbor2.loads(raw), cbor2_mod=cbor2)
        except Exception as e:
            py_ok, py_val = False, f"{type(e).__name__}: {e}"
        st_ok, st_val = _stury_to_json(env, "cbor", raw)
        if py_ok != st_ok:
            rp = repro.save("parsers", f"cbor:{cid}", "cbor_validity_mismatch", f"cbor2={py_ok} ({py_val}) stury={st_ok} ({st_val})", artifacts={"input.cbor": raw})
            res.note_failure(f"cbor:{cid}", "cbor_validity_mismatch", f"cbor2={py_ok} stury={st_ok}", rp)
        elif py_ok and not same_value(py_val, st_val):
            rp = repro.save("parsers", f"cbor:{cid}", "cbor_value_mismatch", f"cbor2={py_val!r} stury={st_val!r}", artifacts={"input.cbor": raw})
            res.note_failure(f"cbor:{cid}", "cbor_value_mismatch", f"cbor2={py_val!r} stury={st_val!r}", rp)
        elif _check_matches_fmt(env, "cbor", raw, st_ok, cid, repro, res):
            res.passed += 1

    for cid, raw, want_out in [("seq_empty", b"", b""), ("seq_two_ints", b"\x01\x02", b"1\n2\n")]:
        crc, _, _ = run_cli(env.stury_bin, ["check", "--from", "cbor"], input_bytes=raw, timeout=8.0)
        frc, fout, _ = run_cli(env.stury_bin, ["fmt", "--from", "cbor", "--to", "json", "-c"], input_bytes=raw, timeout=8.0)
        if crc != 0 or frc != 0 or fout != want_out:
            rp = repro.save("parsers", f"cbor:{cid}", "cbor_seq_mismatch", f"check_rc={crc} fmt_rc={frc} got={fout!r} want={want_out!r}", artifacts={"input.cbor": raw})
            res.note_failure(f"cbor:{cid}", "cbor_seq_mismatch", f"got={fout!r} want={want_out!r}", rp)
        else:
            res.passed += 1


def _run_msgpack_diff(env: Env, rng: random.Random, repro: ReproRecorder, res: SuiteResult) -> None:
    if not env.has("msgpack"):
        res.note_skip("msgpack not installed")
        return
    import msgpack

    samples: list[tuple[str, bytes]] = [
        ("null", b"\xc0"), ("true", b"\xc3"), ("false", b"\xc2"),
        ("int_pos", b"\x2a"), ("int_neg", b"\xff"), ("str", b"\xa5hello"),
        ("arr", b"\x93\x01\x02\x03"), ("map", b"\x81\xa1a\x01"), ("bin", b"\xc4\x03abc"),
        ("bad_trunc", b"\xa5ab"), ("bad_trailing", b"\x01\x02"),
    ]
    for i in range(15):
        samples.append((f"rand_{i}", msgpack.packb(_rand_py_value(rng, 0, allow_bytes=True), use_bin_type=True)))
    for cid, raw in samples:
        try:
            py_ok, py_val = True, normalize_value(msgpack.unpackb(raw, raw=False, strict_map_key=False))
        except Exception as e:
            py_ok, py_val = False, f"{type(e).__name__}: {e}"
        st_ok, st_val = _stury_to_json(env, "msgpack", raw)
        if py_ok != st_ok:
            rp = repro.save("parsers", f"msgpack:{cid}", "msgpack_validity_mismatch", f"msgpack={py_ok} ({py_val}) stury={st_ok}", artifacts={"input.msgpack": raw})
            res.note_failure(f"msgpack:{cid}", "msgpack_validity_mismatch", f"msgpack={py_ok} stury={st_ok}", rp)
        elif py_ok and not same_value(py_val, st_val):
            rp = repro.save("parsers", f"msgpack:{cid}", "msgpack_value_mismatch", f"msgpack={py_val!r} stury={st_val!r}", artifacts={"input.msgpack": raw})
            res.note_failure(f"msgpack:{cid}", "msgpack_value_mismatch", f"msgpack={py_val!r} stury={st_val!r}", rp)
        elif _check_matches_fmt(env, "msgpack", raw, st_ok, cid, repro, res):
            res.passed += 1


def _run_parquet_diff(env: Env, repro: ReproRecorder, res: SuiteResult) -> None:
    duckdb_bin = env.path("duckdb")
    if not duckdb_bin:
        res.note_skip("duckdb not found on PATH (Parquet differential skipped)")
        return
    queries = [
        ("pq_basic", "SELECT 1 AS id, 'alpha' AS s, 2.5::DOUBLE AS f, true AS b UNION ALL SELECT 2, NULL, -1.25::DOUBLE, false"),
        ("pq_empty", "SELECT 1 AS id, 'x' AS s WHERE false"),
    ]
    with tempfile.TemporaryDirectory() as td:
        for cid, q in queries:
            pq_p = os.path.join(td, f"{cid}.parquet")
            rc, _, derr = run_cli(duckdb_bin, ["-c", f"COPY ({q}) TO '{pq_p}' (FORMAT PARQUET);"])
            if rc != 0:
                res.note_failure(cid, "duckdb_write_error", derr.decode("utf-8", "replace"))
                continue
            drc, dout, _ = run_cli(duckdb_bin, ["-json", "-c", f"SELECT * FROM read_parquet('{pq_p}');"])
            want = json.loads(dout.decode("utf-8")) if (drc == 0 and dout.strip()) else []
            src, sout, serr = run_cli(env.stury_bin, ["fmt", "--from", "parquet", "--to", "json", "-c", pq_p])
            got = json.loads(sout.decode("utf-8")) if (src == 0 and sout.strip()) else None
            if src != 0 or not same_value(got, want):
                rp = repro.save("parsers", cid, "parquet_mismatch", f"want={want!r} got={got!r} err={serr.decode('utf-8','replace')}")
                res.note_failure(cid, "parquet_mismatch", f"want={want!r} got={got!r}", rp)
            else:
                res.passed += 1


def _run_dsv_ini_diff(env: Env, repro: ReproRecorder, res: SuiteResult) -> None:
    for cid, fmt, delim, text in [
        ("csv_basic", "csv", ",", 'a,b,c\n1,"x,y","he""llo"\n2,z,\n'),
        ("tsv_basic", "tsv", "\t", "a\tb\tc\n1\tx\t\n2\ty\tz\n"),
    ]:
        raw = text.encode("utf-8")
        want = list(csv.DictReader(io.StringIO(text), delimiter=delim))
        if fmt == "tsv":
            # Stury TSV has no quoting to distinguish "" from NULL, so empty TSV cells decode to null.
            want = [{k: (None if v == "" else v) for k, v in row.items()} for row in want]
        ok, got = _stury_to_json(env, fmt, raw)
        if not ok or not same_value(got, want):
            rp = repro.save("parsers", cid, f"{fmt}_mismatch", f"want={want!r} got={got!r}", artifacts={f"in.{fmt}": raw})
            res.note_failure(cid, f"{fmt}_mismatch", f"want={want!r} got={got!r}", rp)
        elif _check_matches_fmt(env, fmt, raw, ok, cid, repro, res):
            res.passed += 1

    ini_text = "[sec]\nhost = localhost\nport = 8080\nflag = true\n"
    raw = ini_text.encode("utf-8")
    cp = configparser.ConfigParser()
    cp.read_string(ini_text)
    want_ini = {s: {k: v for k, v in cp.items(s)} for s in cp.sections()}
    ok, got_ini = _stury_to_json(env, "ini", raw)
    # stury infers scalar types in INI where configparser returns strings.
    norm_got = {s: {k: ("true" if v is True else "false" if v is False else str(v)) for k, v in d.items()} for s, d in got_ini.items()} if ok and isinstance(got_ini, dict) else None
    if not ok or not same_value(norm_got, want_ini):
        rp = repro.save("parsers", "ini:basic", "ini_mismatch", f"want={want_ini!r} got={got_ini!r}", artifacts={"in.ini": raw})
        res.note_failure("ini:basic", "ini_mismatch", f"got={got_ini!r}", rp)
    elif _check_matches_fmt(env, "ini", raw, ok, "basic", repro, res):
        res.passed += 1


def _parse_properties(text: str) -> dict[str, str]:
    out: dict[str, str] = {}
    for ln in text.splitlines():
        s = ln.strip()
        if not s or s[0] in "#!":
            continue
        m = re.match(r"^([^=: \t]+)\s*(?:[=:]\s*|\s+)(.*)$", s)
        if not m:
            continue
        k, v = m.group(1), m.group(2)
        v = v.replace("\\n", "\n").replace("\\t", "\t").replace("\\\\", "\\")
        out[k] = v
    return out


def _run_bstury_props_lua_diff(env: Env, repro: ReproRecorder, res: SuiteResult) -> None:
    # .bstury roundtrip + scan parity
    obj = {"a": 1, "b": [True, False, None, 2.5, "hello"], "nested": {"k": 42}}
    raw_json = json.dumps(obj).encode("utf-8")
    rc1, b_out, _ = run_cli(env.stury_bin, ["fmt", "--from", "json", "--to", "bstury"], input_bytes=raw_json)
    ok_rt, val_rt = _stury_to_json(env, "bstury", b_out) if rc1 == 0 else (False, None)
    with tempfile.TemporaryDirectory() as td:
        bp = os.path.join(td, "d.bstury")
        with open(bp, "wb") as f:
            f.write(b_out)
        rc_scan, scan_out, _ = run_cli(env.stury_bin, ["-c", ".nested.k", bp]) if rc1 == 0 else (rc1, b"", b"")
    if rc1 != 0 or not ok_rt or not same_value(val_rt, obj) or rc_scan != 0 or scan_out.strip() != b"42":
        rp = repro.save("parsers", "bstury:roundtrip", "bstury_mismatch", f"rc1={rc1} rt={val_rt!r} scan=({rc_scan},{scan_out!r})")
        res.note_failure("bstury:roundtrip", "bstury_mismatch", f"rc1={rc1} scan={scan_out!r}", rp)
    else:
        res.passed += 1

    # .properties pure-Python oracle
    props_text = "# comment\na=1\nb = hello\\nworld\nc: val\n"
    raw_props = props_text.encode("utf-8")
    want_props = _parse_properties(props_text)
    ok_p, got_p = _stury_to_json(env, "properties", raw_props)
    if not ok_p or not same_value(got_p, want_props):
        rp = repro.save("parsers", "properties:basic", "properties_mismatch", f"want={want_props!r} got={got_p!r}", artifacts={"in.properties": raw_props})
        res.note_failure("properties:basic", "properties_mismatch", f"got={got_p!r}", rp)
    elif _check_matches_fmt(env, "properties", raw_props, ok_p, "basic", repro, res):
        res.passed += 1

    # Lua roundtrip + check validation parity
    lua_cases = [
        ("lua_valid", b'return { a = 1, b = "hi", c = {1, 2, true} }\n', True),
        ("lua_invalid", b"return { a = }\n", False),
    ]
    for cid, raw_lua, want_ok in lua_cases:
        ok_l, val_l = _stury_to_json(env, "lua", raw_lua)
        if ok_l != want_ok:
            rp = repro.save("parsers", f"lua:{cid}", "lua_validity_mismatch", f"want_ok={want_ok} ok={ok_l} val={val_l!r}", artifacts={"in.lua": raw_lua})
            res.note_failure(f"lua:{cid}", "lua_validity_mismatch", f"want_ok={want_ok} ok={ok_l}", rp)
            continue
        if not _check_matches_fmt(env, "lua", raw_lua, ok_l, cid, repro, res):
            continue
        if ok_l:
            rc_rt, lua_rt, _ = run_cli(env.stury_bin, ["fmt", "--from", "lua", "--to", "lua"], input_bytes=raw_lua)
            ok_rt2, val_rt2 = _stury_to_json(env, "lua", lua_rt) if rc_rt == 0 else (False, None)
            if rc_rt != 0 or not ok_rt2 or not same_value(val_rt2, val_l):
                rp = repro.save("parsers", f"lua:{cid}", "lua_roundtrip_mismatch", f"val={val_l!r} rt={val_rt2!r}")
                res.note_failure(f"lua:{cid}", "lua_roundtrip_mismatch", f"rt_ok={ok_rt2}", rp)
                continue
        res.passed += 1


def run_parsers_suite(
    env: Env,
    cases: int,
    seed: int,
    extended: bool,
    repro: ReproRecorder,
) -> SuiteResult:
    t0 = time.monotonic()
    res = SuiteResult(name="parsers")
    rng = random.Random(seed ^ 0x9A85E2)

    _run_json_diff(env, cases, rng, repro, res)
    _run_json_dialects_diff(env, repro, res)
    _run_yaml_diff(env, cases, extended, rng, repro, res)
    _run_toml_diff(env, cases, extended, rng, repro, res)
    _run_cbor_diff(env, rng, repro, res)
    _run_msgpack_diff(env, rng, repro, res)
    _run_parquet_diff(env, repro, res)
    _run_dsv_ini_diff(env, repro, res)
    _run_bstury_props_lua_diff(env, repro, res)

    res.elapsed_s = time.monotonic() - t0
    return res
