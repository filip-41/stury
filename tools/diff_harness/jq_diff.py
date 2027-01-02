"""Differential jq harness against jq 1.8.2.

Reuses the divergence rules for ``tests/fixtures/jq/divergences.tsv``,
``JQ_ERROR`` regex, and ``known()`` classifier directly without masking real bugs.
"""

from __future__ import annotations

import base64
import concurrent.futures
import json
import math
import os
import random
import re
import tempfile
import time
from typing import Any, Optional

from . import _jq_oracle as jq_oracle

from .common import Env, ReproRecorder, ServeClient, SuiteResult, run_cli, same_value, strict_json_loads

_STURY_ERR_PREFIX = re.compile(r"^stury: (?:jq: )?(?:error )?(?:\(at [^)]*\): )?")
_STURY_CLI_ERR_PREFIX = re.compile(r"^stury: error(?: \([^)]*\))?: ", re.M)
_JQ_SIMPLE_ERR_PREFIX = re.compile(r"^jq: error: ", re.M)


def _rand_string(rng: random.Random, *, allow_empty: bool = True) -> str:
    pool = [
        "", "a", "b", "abc", "hello world", "a,b,c", "  trim  ", "A b C",
        "123", "-4.5", "true", "null", "é", "日本語", "a/b", 'a"b\\c',
        "line1\nline2", "tab\there", "🚀", "👨‍👩‍👧‍👦", "𐐷", "café\u0301",
        "foo123bar", "aaa", "abab", "2020-01-02T03:04:05Z", "0123", "NaN", "Infinity",
    ]
    if rng.random() < 0.75:
        s = rng.choice(pool)
        return s if allow_empty or s else "a"
    n = rng.randint(0 if allow_empty else 1, 8)
    alphabet = "abc012 ,._-/:é🚀"
    return "".join(rng.choice(alphabet) for _ in range(n))


def _rand_scalar_json(rng: random.Random) -> str:
    kind = rng.random()
    if kind < 0.14:
        return "null"
    if kind < 0.28:
        return "true" if rng.random() < 0.5 else "false"
    if kind < 0.55:
        return str(rng.choice([
            0, 1, -1, 2, -2, 3, 5, 10, -10, 42, 100, -999,
            2**31 - 1, -2**31, 2**52, 2**53,
        ]))
    if kind < 0.70:
        return rng.choice([
            "0.0", "-0.0", "0.5", "-0.5", "1.5", "-2.5", "3.14", "1e3", "1e-5",
            "1e20", "1.25", "100.0",
        ])
    if kind < 0.76:
        return rng.choice([
            str(2**53 + 1), str(2**62), str(2**63 - 1), str(-2**63),
            "100000000000000000000", "1e308",
        ])
    return json.dumps(_rand_string(rng), ensure_ascii=False)


def rand_json_text(rng: random.Random, depth: int = 0) -> str:
    if depth >= 3 or rng.random() < 0.42:
        return _rand_scalar_json(rng)
    if rng.random() < 0.52:
        n = rng.choices([0, 1, 2, 3, 4], weights=[2, 3, 4, 3, 2])[0]
        return "[" + ",".join(rand_json_text(rng, depth + 1) for _ in range(n)) + "]"
    keys = ["a", "b", "c", "x", "y", "k", "name", "id", "val", "0", ""]
    n = rng.choices([0, 1, 2, 3], weights=[2, 3, 4, 2])[0]
    chosen = rng.sample(keys, k=n)
    return "{" + ",".join(f"{json.dumps(k)}:{rand_json_text(rng, depth + 1)}" for k in chosen) + "}"


def rand_null_heavy_json(rng: random.Random) -> str:
    def gen(d: int) -> str:
        r = rng.random()
        if r < 0.4:
            return "null"
        if r < 0.55:
            return rng.choice(["false", "0", '""', "[]", "{}"])
        if d >= 2:
            return _rand_scalar_json(rng)
        if r < 0.8:
            return "[" + ",".join(gen(d + 1) for _ in range(rng.randint(0, 3))) + "]"
        return "{" + ",".join(f'"{k}":{gen(d + 1)}' for k in rng.sample(["a", "b", "c"], rng.randint(1, 3))) + "}"
    return gen(0)


_KEYS = ["a", "b", "c", "x", "y", "name", "id", "val"]
_REGEXES = ['"a"', '"[0-9]+"', '"a|b"', '"^a"', '"b$"', '"(?<g>[a-z]+)"', '","', '"\\\\s+"', '"foo.bar"', '"a # comment\\nb"']
_REGEX_FLAGS = ["", "g", "i", "m", "s", "x", "gi", "ms", "ix"]


def _maybe_try(rng: random.Random, expr: str) -> str:
    """Wrap only ~50% of generated expressions in try/catch so exit-5 runtime errors are tested."""
    return f"try ({expr}) catch ." if rng.random() < 0.5 else expr


def _opt(rng: random.Random, prob: float = 0.35) -> str:
    return "?" if rng.random() < prob else ""


def _rand_filter(rng: random.Random, depth: int = 0) -> str:
    if depth >= 2:
        q = _opt(rng)
        return rng.choice([
            ".", ".a", ".b", f".a{q}", ".[0]", f".[0]{q}", f".[-1]{q}", f".[]{q}",
            "null", "true", "false", "0", "1", "-1", "2", "0.5", '""', '"a"', '"b"',
            "[]", "{}", "type", f"length{q}", "not", "tostring", f"tonumber{q}", "empty",
            f"keys{q}", f"keys_unsorted{q}", f"to_entries{q}", f"from_entries{q}",
            f"ascii_downcase{q}", f"ascii_upcase{q}", f"utf8bytelength{q}", "tojson", f"fromjson{q}",
            f"explode{q}", f"implode{q}", f"reverse{q}", f"sort{q}", f"unique{q}", f"add{q}", f"any{q}", f"all{q}",
            "values", "nulls", "booleans", "numbers", "strings", "arrays", "objects", "scalars",
            f"first{q}", f"last{q}", f"abs{q}", f"floor{q}", f"ceil{q}", f"round{q}",
            "@uri", "@base64", "@html", "@sh",
        ])

    choice = rng.choice([
        "arith", "bool", "cmp", "alt", "pipe", "index", "slice",
        "ctor_arr", "ctor_obj", "select", "map", "sort_group",
        "reduce", "foreach", "try_catch", "path_del", "update",
        "entries", "string_re", "if_then", "comma",
        "def_destructure", "loops", "formats",
    ])
    sub = lambda: _rand_filter(rng, depth + 1)

    if choice == "arith":
        return f"(({sub()}) {rng.choice(['+', '-', '*', '/', '%'])} ({sub()}))"
    if choice == "bool":
        if rng.random() < 0.25:
            return f"(({sub()}) | not)"
        return f"(({sub()}) {rng.choice(['and', 'or'])} ({sub()}))"
    if choice == "cmp":
        return f"(({sub()}) {rng.choice(['==', '!=', '<', '<=', '>', '>='])} ({sub()}))"
    if choice == "alt":
        return f"(({sub()}) // ({sub()}))"
    if choice == "pipe":
        return f"{sub()} | {sub()}"
    if choice == "index":
        idx = rng.choice(["0", "1", "-1", "null", f'"{rng.choice(_KEYS)}"', "1.5"])
        return f".[{idx}]{_opt(rng)}"
    if choice == "slice":
        lo = rng.choice(["", "0", "1", "-1", "null"])
        hi = rng.choice(["", "1", "2", "-1", "null"])
        return f".[{lo}:{hi}]{_opt(rng)}"
    if choice == "ctor_arr":
        return f"[{sub()}, {sub()}]"
    if choice == "ctor_obj":
        k1, k2 = rng.sample(_KEYS, 2)
        return f"{{{k1}: ({sub()}), {k2}: ({sub()})}}"
    if choice == "select":
        return f"[.[]? | select({sub()})]"
    if choice == "map":
        return _maybe_try(rng, f"{rng.choice(['map', 'map_values'])}({sub()})")
    if choice == "sort_group":
        fn = rng.choice(["sort_by", "group_by", "unique_by", "min_by", "max_by"])
        key = rng.choice([".", f".a{_opt(rng)}", "type", f"length{_opt(rng)}"])
        return _maybe_try(rng, f"[.[]?] | {fn}({key})")
    if choice == "reduce":
        return rng.choice([
            "reduce .[]? as $x (0; . + (try ($x | tonumber) catch 0))",
            "reduce .[]? as $x ([]; . + [$x])",
            "reduce (1,2,3) as $x (0; . + $x)",
            _maybe_try(rng, "reduce .[]? as $x (null; {v: $x, prev: .})"),
        ])
    if choice == "foreach":
        return rng.choice([
            "[foreach .[]? as $x (0; . + 1)]",
            "[foreach .[]? as $x (0; . + 1; [., $x])]",
            "[foreach (1,2,3) as $x (0; . + $x; . * 2)]",
        ])
    if choice == "try_catch":
        return f"try ({sub()}) catch ({rng.choice(['.', '\"err\"', 'type', 'null'])})"
    if choice == "path_del":
        k = rng.choice(_KEYS)
        p = rng.choice([f".{k}", ".[0]", ".[-1]", f".{k}?", ".[]?", ".[1:2]"])
        return _maybe_try(rng, f"[path({p})]" if rng.random() < 0.5 else f"del({p})")
    if choice == "update":
        k = rng.choice(_KEYS)
        p = rng.choice([f".{k}", ".[0]", ".a.b"])
        op = rng.choice(["=", "|=", "+=", "//="])
        rhs = rng.choice([".", "[.]", "type", "empty"]) if op == "|=" else ("1" if op == "+=" else rng.choice(["1", '"x"', "null", "empty", "[.]"]))
        return _maybe_try(rng, f"{p} {op} {rhs}")
    if choice == "entries":
        return _maybe_try(rng, rng.choice([
            "to_entries",
            "to_entries | from_entries",
            "with_entries(.value |= tostring)",
            "with_entries(select(.value != null))",
        ]))
    if choice == "string_re":
        rx = rng.choice(_REGEXES)
        fl = rng.choice(_REGEX_FLAGS)
        farg = f'; "{fl}"' if fl else ""
        return _maybe_try(rng, rng.choice([
            f"test({rx}{farg})",
            f"match({rx}{farg})",
            f"[match({rx}; \"g{'i' if 'i' in fl else ''}\")]",
            f"capture({rx}{farg})",
            f'sub({rx}; "X"{farg})',
            f'gsub({rx}; "X"{farg})',
            f"[scan({rx}{farg})]",
            'split(",")',
            'split(",") | join("-")',
            'ltrimstr("a")',
            'rtrimstr("c")',
            'startswith("a")',
            'endswith("c")',
            "trim",
            "tojson | fromjson",
            "ascii_downcase",
            "ascii_upcase",
        ]))
    if choice == "def_destructure":
        return rng.choice([
            _maybe_try(rng, "def dbl: . * 2; dbl"),
            f'def f($k): .[$k]{_opt(rng)}; f("a")',
            _maybe_try(rng, ". as [$x, $y] ?// {a: $x, b: $y} | [$x, $y]"),
            _maybe_try(rng, ". as {a: [$x]} ?// {a: $x} | $x"),
        ])
    if choice == "loops":
        return rng.choice([
            "[range(4)]",
            "[range(0; 7; 2)]",
            "[limit(2; .[]?)]",
            "[0 | while(. < 4; . + 1)]",
            "0 | until(. >= 3; . + 1)",
        ])
    if choice == "formats":
        return _maybe_try(rng, rng.choice(["@csv", "@tsv", "@uri", "@base64", "@html", "@sh"]))
    if choice == "if_then":
        return f"if ({sub()}) then ({sub()}) else ({sub()}) end"
    return f"({sub()}), ({sub()})"


_FLAG_COMBOS = [
    ["-c"],
    ["-c", "-e"],
    ["-r"],
    ["-r", "-e"],
    ["-c", "-s"],
    ["-c", "-s", "-e"],
    ["-c", "-n"],
    ["-c", "-n", "-e"],
    ["-c", "-S"],
    ["-c", "-R"],
    ["-c", "-R", "-s"],
]

_TARGETED_EDGE_CASES: list[tuple[list[str], str, str, str]] = [
    (["-c", "-e"], "false", "null", "exit_e_false"),
    (["-c", "-e"], "null", "null", "exit_e_null"),
    (["-c", "-e"], "true", "null", "exit_e_true"),
    (["-c", "-e"], "0", "null", "exit_e_zero"),
    (["-c", "-e"], "empty", "null", "exit_e_empty"),
    (["-c", "-e"], "(false, true)", "null", "exit_e_last_true"),
    (["-c", "-e"], "(true, false)", "null", "exit_e_last_false"),
    (["-c"], "1 +", "null", "compile_err_syntax"),
    (["-c"], "nosuchbuiltin", "null", "compile_err_undef"),
    (["-c"], 'error("boom")', "null", "runtime_err_str"),
    (["-c"], "error({a:1})", "null", "runtime_err_obj"),
    (["-c"], 'error("(not a string): foo")', "null", "runtime_err_notstr_spoof"),
    (["-c"], 'error("parse error: fake")', "null", "runtime_err_parse_spoof"),
    (["-n"], 'error("boom")', "", "null_input_err_str"),
    (["-n"], "error({a:1})", "", "null_input_err_obj"),
    (["-c"], "1 / 0", "null", "runtime_err_div0"),
    (["-c"], "fromjson", '"{"', "runtime_err_fromjson"),
    (["-c"], ".", "{bad json", "parse_err_input"),
    (["-c"], ".", '"0123"', "string_looks_like_leading_zero"),
    (["-c"], ".", '"NaN"', "string_looks_like_nan"),
    (["-c"], ".", '{"a":1,"a":2}', "dup_key_last_wins"),
    (["-c"], ".", '"\\uD800"', "lone_surrogate_input"),
    (["-c"], ".", '"a\x01b"', "ctrl_char_input"),
    (["--no-such-flag-xyz"], ".", "null", "usage_err"),
    (["-r"], ".a", '{"a":"hello\\nworld"}', "raw_newline"),
    (["-r"], ".[]", '["a",1,null,true,{"x":2}]', "raw_mixed"),
    (["-c", "-s"], "add", "1\n2\n3\n", "slurp_add"),
    (["-c", "-s"], "length", "", "slurp_empty"),
    (["-c", "-n"], "{a:1,b:[2,3]}", "ignored", "null_input"),
    (["-c", "-n", "-e"], "empty", "", "null_input_e_empty"),
    (["-c"], "try ([1] | .[-2] = 1) catch .", "null", "neg_oob_assign"),
    (["-c"], "reduce range(5) as $i (0; . + $i)", "null", "reduce_range"),
    (["-c"], "[foreach range(4) as $i (0; . + $i; [., $i])]", "null", "foreach_range"),
    (["-c"], "to_entries | from_entries", '{"a":1,"b":null}', "entries_roundtrip"),
    (["-c"], "path(.a[1].b)", '{"a":[0,{"b":2}]}', "path_nested"),
    (["-c"], "del(.[1,3])", "[0,1,2,3,4]", "del_multi"),
    (["-c"], 'gsub("(?<x>[a-z])"; "<\\(.x)>")', '"ab1c"', "gsub_named"),
    (["-c"], 'group_by(.k) | map({k:.[0].k, n:length})', '[{"k":"a"},{"k":"b"},{"k":"a"}]', "group_by_obj"),
    (["-c"], "sort_by(.x) | map(.x)", '[{"x":3},{"x":null},{"x":1},{"x":true}]', "sort_by_mixed"),
    (["-c"], "unique_by(.x)", '[{"x":1,"id":1},{"x":1,"id":2},{"x":2,"id":3}]', "unique_by_stable"),
    (["-c"], '.a // .b // "fallback"', '{"a":false,"b":null}', "alt_false_null"),
    (["-c"], "(.a, .b) |= (. // 0) + 1", '{"a":1,"b":null}', "update_alt"),
    (["-c"], 'def f: . + 1; [1,2] | map(f)', "null", "def_helper"),
    (["-c"], '. as [$a] ?// {x: $a} | $a', '{"x":9}', "alt_destructure"),
    (["-c"], "@csv", '[1,"a,b",true,null]', "fmt_csv"),
    (["-c"], "@tsv", '[1,"a\\tb",true,null]', "fmt_tsv"),
    (["-c"], "@uri", '"a b/c?d=1"', "fmt_uri"),
    (["-c"], "@base64", '"stury"', "fmt_base64"),
    (["-c"], "@html", '"<b>&</b>"', "fmt_html"),
    (["-c"], "@sh", '"it\'s ok"', "fmt_sh"),
    # Multi-doc streams WITHOUT -s
    (["-c"], ". + 1", "1\n2\n3\n", "stream_ndjson"),
    (["-c", "-e"], ".", "true\nfalse\n", "stream_e_last_false"),
    (["-c", "-e"], ".", "false\ntrue\n", "stream_e_last_true"),
    (["-c"], "[., input]", "1\n2\n", "stream_input"),
    (["-c"], "[inputs]", "1\n2\n3\n", "stream_inputs"),
    (["-c"], ".", '{"a":1}{"b":2}', "stream_concat"),
    (["-c"], ".", "1\n{bad\n3\n", "stream_parse_err_line2"),
    (["-c"], ".x", '{"x":1}\n2\n', "stream_rt_err_doc2"),
    # -R / -Rs / -S / --arg / --argjson / --seq
    (["-c", "-R"], "ascii_upcase", "foo\nbar\nbaz\n", "raw_input_lines"),
    (["-c", "-R", "-s"], "split(\"\\n\")", "a\nb\nc\n", "raw_input_slurp"),
    (["-c", "-S"], ".", '{"z":1,"a":{"d":4,"b":2},"m":3}', "sort_keys"),
    (["-c", "--arg", "k", "hello", "--argjson", "n", "42"], "{k:$k, n:$n, in:.}", '{"x":1}', "args_binding"),
    (["-c", "--argjson", "obj", '{"nested":[1,2]}'], "$obj.nested[1]", "null", "argjson_nested"),
    (["-c", "--seq"], ". + 1", "\x1e1\n\x1e2\n\x1e3\n", "rfc7464_seq"),
    # Regex flags & Unicode/astral strings
    (["-c"], 'test("abc"; "i")', '"xABCy"', "re_flag_i"),
    (["-c"], 'test("^b"; "m")', '"a\\nb"', "re_flag_m"),
    (["-c"], 'test("a.b"; "s")', '"a\\nb"', "re_flag_s"),
    (["-c"], 'test("a # one\\n b"; "x")', '"ab"', "re_flag_x"),
    (["-c"], '[match("(?<w>[a-z]+)"; "gi") | .string]', '"Abc 123 dEF"', "re_flags_gi"),
    (["-c"], "length", '"🚀𐐷é"', "unicode_astral_len"),
    (["-c"], "utf8bytelength", '"🚀𐐷é"', "unicode_astral_bytes"),
    (["-c"], "explode | implode", '"🚀é"', "unicode_astral_explode"),
]


def _err_category(rc: Optional[int]) -> str:
    if rc is None:
        return "timeout"
    return {
        0: "ok",
        1: "false_null",
        2: "usage",
        3: "compile",
        4: "empty",
        5: "parse_or_runtime",
    }.get(rc, f"other_{rc}")


def _extract_error_msg(stderr: str, is_stury: bool) -> str:
    m = jq_oracle.JQ_ERROR.search(stderr)
    if m:
        return stderr[m.end():].rstrip("\n") + (" (not a string)" if m.group(1) else "")
    if not is_stury:
        msgs = [ln for ln in stderr.splitlines() if ln.startswith("jq: error")]
        return msgs[-1] if msgs else stderr.strip()
    lines = [ln for ln in stderr.splitlines() if ln.strip()]
    if not lines:
        return ""
    msg = lines[0]
    msg = _STURY_CLI_ERR_PREFIX.sub("", msg)
    msg = _JQ_SIMPLE_ERR_PREFIX.sub("", msg)
    msg = _STURY_ERR_PREFIX.sub("", msg)
    return msg.strip()


def _parse_json_lines(text: str) -> tuple[bool, list[Any]]:
    vals = []
    for ln in text.splitlines():
        if not ln:
            continue
        try:
            vals.append(jq_oracle.parse_json(ln))
        except Exception:
            return False, []
    return True, vals


def _nums_close_pair(s_str: str, j_str: str) -> bool:
    """True when strings differ ONLY in decimal/scientific spelling of equal float values."""
    pat = re.compile(r"-?(?:\d+\.\d+|\d+)(?:[eE][+-]?\d+)?")

    def _norm(s: str) -> list[tuple[str, Optional[float]]]:
        s = s.replace("%2B", "+").replace("%2b", "+")
        parts: list[tuple[str, Optional[float]]] = []
        pos = 0
        for m in pat.finditer(s):
            if m.start() > pos:
                parts.append((s[pos:m.start()], None))
            try:
                parts.append(("", float(m.group(0))))
            except ValueError:
                parts.append((m.group(0), None))
            pos = m.end()
        if pos < len(s):
            parts.append((s[pos:], None))
        return parts

    sp, jp = _norm(s_str), _norm(j_str)
    if len(sp) != len(jp):
        return False
    saw_num_diff = False
    for (st, sv), (jt, jv) in zip(sp, jp):
        if sv is None or jv is None:
            if sv is not None or jv is not None or st != jt:
                return False
        elif sv == jv or math.isclose(sv, jv, rel_tol=1e-12, abs_tol=0.0):
            saw_num_diff = True
        else:
            return False
    return saw_num_diff


def _only_signed_zero_diff(a: Any, b: Any) -> bool:
    return same_value(a, b, strict_signed_zero=False) and not same_value(a, b, strict_signed_zero=True)


def _try_b64_norm(tok: str) -> str:
    try:
        dec = base64.b64decode(tok, validate=True).decode("utf-8")
        return re.sub(r"-?(?:\d+\.\d+|\d+)(?:[eE][+-]?\d+)?", lambda m: f"{float(m.group(0)):.12g}", dec)
    except Exception:
        return tok


def _check_known_divergence(
    prog: str,
    input_text: str,
    kind: str,
    detail: str,
    svals: Optional[list[Any]] = None,
    jvals: Optional[list[Any]] = None,
) -> Optional[str]:
    if kind == "outputs" and svals is not None and jvals is not None and len(svals) == len(jvals):
        if all(_only_signed_zero_diff(a, b) or same_value(a, b, strict_signed_zero=True) for a, b in zip(svals, jvals)) and any(_only_signed_zero_diff(a, b) for a, b in zip(svals, jvals)):
            return "better: library writes -0 as 0 where jq writes -0 (divergences.tsv)"
    if "fromjson" in prog and not strict_json_loads(input_text)[0] and re.search(r"NaN|Infinity|-Infinity", input_text):
        return "reader: fromjson follows strict RFC 8259 and refuses NaN/Infinity literals"
    if kind in ("outputs", "error-message") and ("@csv" in prog or "@tsv" in prog):
        def _norm_csv_tsv_str(s: str) -> str:
            return s.replace("only an array can be", "only array").replace("in a tsv row", "in a csv row")
        if kind == "error-message":
            m = re.match(r"^stury '(.*)', jq '(.*)'$", detail, re.S)
            if m and _norm_csv_tsv_str(m.group(1)) == m.group(2) and m.group(1) != m.group(2):
                return "better: @csv/@tsv error wording (divergences.tsv)"
        elif svals is not None and jvals is not None and len(svals) == len(jvals):
            def _norm_csv_tsv(v: Any) -> Any:
                if isinstance(v, str):
                    return _norm_csv_tsv_str(v)
                if isinstance(v, list):
                    return [_norm_csv_tsv(x) for x in v]
                if isinstance(v, dict):
                    return {k: _norm_csv_tsv(x) for k, x in v.items()}
                return v
            if same_value(_norm_csv_tsv(svals), _norm_csv_tsv(jvals)) and not same_value(svals, jvals):
                return "better: @csv/@tsv error wording (divergences.tsv)"
    if kind == "outputs" and "@base64" in prog and re.search(r"\d[eE][+-]?\d", input_text) and svals is not None and jvals is not None and len(svals) == len(jvals):
        def _dec_b64_close(sv: Any, jv: Any) -> bool:
            if not (isinstance(sv, str) and isinstance(jv, str)):
                return False
            try:
                sb = base64.b64decode(sv, validate=True).decode("utf-8")
                jb = base64.b64decode(jv, validate=True).decode("utf-8")
                return _nums_close_pair(sb, jb)
            except Exception:
                return False
        if all(_dec_b64_close(a, b) or same_value(a, b, strict_signed_zero=True) for a, b in zip(svals, jvals)) and any(_dec_b64_close(a, b) for a, b in zip(svals, jvals)):
            return "better: a decimal literal is a double, where jq keeps its digits"
        norm_s = re.sub(r'[A-Za-z0-9+/]{12,}={0,2}', lambda m: _try_b64_norm(m.group(0)), json.dumps(svals))
        norm_j = re.sub(r'[A-Za-z0-9+/]{12,}={0,2}', lambda m: _try_b64_norm(m.group(0)), json.dumps(jvals))
        if norm_s == norm_j and norm_s != json.dumps(svals):
            return "better: a decimal literal is a double, where jq keeps its digits"
    fake_case = jq_oracle.Case("diff_harness", prog, input_text, "generated")
    why = jq_oracle.known(fake_case, kind, detail)
    if why:
        if kind == "outputs" and ("decimal literal" in why or "exact integers" in why):
            if svals is not None and jvals is not None:
                try:
                    if _nums_close_pair(json.dumps(svals), json.dumps(jvals)):
                        return why
                except Exception:
                    pass
                return None
        return why
    return None


def _compare_cli_run(
    flags: list[str],
    prog: str,
    input_text: str,
    stury_res: tuple[Optional[int], bytes, bytes],
    jq_res: tuple[Optional[int], bytes, bytes],
) -> tuple[Optional[str], Optional[str], Optional[str]]:
    src, sout_b, serr_b = stury_res
    jrc, jout_b, jerr_b = jq_res
    if jrc is None:
        return "skip", "jq_timeout", "jq timed out"
    if src is None:
        return "fail", "stury_timeout", f"stury timed out on {prog!r}"

    sout = sout_b.decode("utf-8", "replace")
    serr = serr_b.decode("utf-8", "replace")
    jout = jout_b.decode("utf-8", "replace")
    jerr = jerr_b.decode("utf-8", "replace")

    scat = _err_category(src)
    jcat = _err_category(jrc)

    if src != jrc:
        detail = f"exit stury={src} ({scat}) jq={jrc} ({jcat}) sout={sout[:160]!r} jout={jout[:160]!r} serr={serr[:160]!r} jerr={jerr[:160]!r}"
        if jrc == 0 and src == 5 and "-n" not in flags and "-R" not in flags and not strict_json_loads(input_text)[0] and "parse error" in serr.lower():
            return "ledger", "reader: strict RFC 8259 rejects input jq repairs", detail
        if jrc == 0 and src == 5 and "-n" not in flags and "-R" not in flags and strict_json_loads(input_text)[0] and re.search(r"\\u[dD][89a-fA-F][0-9a-fA-F]{2}", input_text) and "surrogate" in serr.lower():
            return "ledger", "reader: strict RFC 8259 UTF-8 rejects lone surrogate escape", detail
        return "fail", f"exit_{scat}_vs_{jcat}", detail

    if jrc in (2, 3):
        if not serr.strip() or not jerr.strip():
            return "fail", f"empty_stderr_{jcat}", f"rc={jrc} stury_err={serr!r} jq_err={jerr!r}"
        return None, None, None

    if "-r" in flags:
        if sout != jout:
            detail = f"raw out stury={sout[:200]!r} jq={jout[:200]!r}"
            if sout.splitlines() == [ln.replace("-0", "0") if ln == "-0" else ln for ln in jout.splitlines()] and "-0" in jout.splitlines():
                return "ledger", "better: library writes -0 as 0 where jq writes -0 (divergences.tsv)", detail
            why = _check_known_divergence(prog, input_text, "outputs", detail)
            if why:
                return "ledger", why, detail
            return "fail", "raw_output", detail
    elif "-S" in flags or "--seq" in flags:
        if sout != jout:
            detail = f"exact out stury={sout[:200]!r} jq={jout[:200]!r}"
            why = _check_known_divergence(prog, input_text, "outputs", detail)
            if why:
                return "ledger", why, detail
            return "fail", "outputs", detail
    else:
        sok, svals = _parse_json_lines(sout)
        jok, jvals = _parse_json_lines(jout)
        if sok and jok:
            agree = len(svals) == len(jvals) and all(same_value(a, b, strict_signed_zero=True) for a, b in zip(svals, jvals))
            if not agree:
                detail = f"stury={sout.splitlines()[:4]} jq={jout.splitlines()[:4]}"
                if not jerr and not serr and jq_oracle.nearly_equal(svals, jvals):
                    return "ledger", "platform: the libm's last digit", detail
                why = _check_known_divergence(prog, input_text, "outputs", detail, svals, jvals)
                if why:
                    return "ledger", why, detail
                return "fail", "outputs", detail
        elif sout != jout:
            detail = f"text stury={sout[:200]!r} jq={jout[:200]!r}"
            why = _check_known_divergence(prog, input_text, "outputs", detail)
            if why:
                return "ledger", why, detail
            return "fail", "outputs", detail

    if jrc == 5:
        s_is_jq_rt = jq_oracle.JQ_ERROR.search(serr) is not None
        j_is_jq_rt = jq_oracle.JQ_ERROR.search(jerr) is not None
        s_is_parse = serr.lstrip().startswith("stury: parse error")
        j_is_parse = jerr.lstrip().startswith("jq: parse error:")
        if s_is_parse and j_is_parse and not s_is_jq_rt and not j_is_jq_rt:
            return "ledger", "reader: JSON parse error wording", f"stury {serr.splitlines()[0]!r}, jq {jerr.splitlines()[0]!r}"
        smsg = _extract_error_msg(serr, is_stury=True)
        jmsg = _extract_error_msg(jerr, is_stury=False)
        if smsg != jmsg:
            detail = f"stury {smsg!r}, jq {jmsg!r}"
            why = _check_known_divergence(prog, input_text, "error-message", detail)
            if why:
                return "ledger", why, detail
            return "fail", "error-message", detail

    return None, None, None


def _run_module_and_serve_checks(env: Env, jq_bin: str, repro: ReproRecorder, res: SuiteResult) -> None:
    utc_env = {"TZ": "UTC"}
    # -L module import/include differential
    with tempfile.TemporaryDirectory() as td:
        with open(os.path.join(td, "helper.jq"), "w", encoding="utf-8") as f:
            f.write('def double: . * 2;\ndef tag($p): "\\($p):\\(.)";\n')
        mod_cases = [
            ("mod_import", 'import "helper" as h; [h::double, (h::double | h::tag("v"))]', "7\n"),
            ("mod_include", 'include "helper"; double + 1', "10\n"),
        ]
        for cid, prog, inp in mod_cases:
            jq_args = ["-c", "-L", td, "--", prog]
            stury_args = ["--jq", *jq_args]
            sr = run_cli(env.stury_bin, stury_args, input_bytes=inp.encode("utf-8"), timeout=5.0, env=utc_env)
            jr = run_cli(jq_bin, jq_args, input_bytes=inp.encode("utf-8"), timeout=5.0, env=utc_env)
            status, kind, detail = _compare_cli_run(["-c"], prog, inp, sr, jr)
            if status is None:
                res.passed += 1
            elif status == "ledger":
                res.note_ledger(kind or "ledger")
            else:
                rp = repro.save("jq", cid, kind or "mismatch", detail or "")
                res.note_failure(cid, kind or "mismatch", detail or "", rp)

    # serve vs CLI parity
    srv = ServeClient(env.stury_bin, timeout=10.0)
    try:
        for i, (prog, data) in enumerate([
            (".a + .b", {"a": 2, "b": 40}),
            ("[.[] | select(. > 2)]", [1, 2, 3, 4]),
            ("to_entries | from_entries", {"x": 1, "y": None}),
            ('error("boom")', None),
        ]):
            inp = json.dumps(data) + "\n"
            src, sout_b, _ = run_cli(env.stury_bin, ["--jq", "-c", "--", prog], input_bytes=inp.encode("utf-8"), timeout=5.0, env=utc_env)
            resp = srv.request("query", {"lang": "jq", "filter": prog, "data": data})
            cli_ok = (src == 0)
            srv_ok = "result" in resp
            if cli_ok != srv_ok:
                rp = repro.save("jq", f"serve_parity:{i}", "serve_cli_mismatch", f"prog={prog!r} cli_rc={src} srv={resp}")
                res.note_failure(f"serve_parity:{i}", "serve_cli_mismatch", f"{prog!r}: cli_rc={src} srv_ok={srv_ok}", rp)
            elif cli_ok:
                _, cli_vals = _parse_json_lines(sout_b.decode("utf-8", "replace"))
                srv_vals = resp["result"].get("results", [])
                if not same_value(cli_vals, srv_vals, strict_signed_zero=True):
                    rp = repro.save("jq", f"serve_parity:{i}", "serve_value_mismatch", f"prog={prog!r} cli={cli_vals} srv={srv_vals}")
                    res.note_failure(f"serve_parity:{i}", "serve_value_mismatch", f"{prog!r}", rp)
                else:
                    res.passed += 1
            else:
                res.passed += 1
    finally:
        srv.close()


def run_jq_suite(
    env: Env,
    cases: int,
    seed: int,
    extended: bool,
    repro: ReproRecorder,
) -> SuiteResult:
    t0 = time.monotonic()
    res = SuiteResult(name="jq")
    if not env.has("jq"):
        res.note_skip("jq binary not found on PATH")
        res.elapsed_s = time.monotonic() - t0
        return res

    jq_bin = env.path("jq")
    assert jq_bin is not None

    rng = random.Random(seed)
    items: list[tuple[str, list[str], str, str]] = [
        (f"edge:{tag}", flags, prog, inp)
        for flags, prog, inp, tag in _TARGETED_EDGE_CASES
    ]

    n_gen = max(cases, 1)
    for i in range(n_gen):
        flags = rng.choice(_FLAG_COMBOS) if i % 7 == 0 else ["-c"]
        if "-n" in flags:
            inp = ""
        elif "-R" in flags:
            inp = "\n".join(_rand_string(rng) for _ in range(rng.randint(1, 4))) + "\n"
        elif "-s" in flags or (i % 13 == 0 and "-r" not in flags):
            k = rng.randint(0, 4) if "-s" in flags else rng.randint(2, 4)
            inp = "\n".join(rand_json_text(rng) for _ in range(k)) + ("\n" if k else "")
        elif rng.random() < 0.2:
            inp = rand_null_heavy_json(rng)
        else:
            inp = rand_json_text(rng)
        prog = _rand_filter(rng)
        items.append((f"gen:{i}", flags, prog, inp))

    utc_env = {"TZ": "UTC"}
    workers = 8 if extended else 6

    def _exec_one(item: tuple[str, list[str], str, str]):
        cid, flags, prog, inp = item
        inp_bytes = (inp + ("\n" if inp and not inp.endswith("\n") else "")).encode("utf-8", "replace")
        args = [*flags, prog] if "--no-such-flag-xyz" in flags else [*flags, "--", prog]
        sr = run_cli(env.stury_bin, ["--jq", *args], input_bytes=inp_bytes, timeout=5.0, env=utc_env)
        jr = run_cli(jq_bin, args, input_bytes=inp_bytes, timeout=5.0, env=utc_env)
        return item, sr, jr

    with concurrent.futures.ThreadPoolExecutor(workers) as pool:
        for (cid, flags, prog, inp), sr, jr in pool.map(_exec_one, items):
            status, kind, detail = _compare_cli_run(flags, prog, inp, sr, jr)
            if status is None:
                res.passed += 1
            elif status == "skip":
                res.note_skip(detail or "skipped")
            elif status == "ledger":
                res.note_ledger(kind or "ledger")
            else:
                repro_cmd = (
                    f"printf %s {json.dumps(inp)} | {env.stury_bin} --jq {' '.join(flags)} -- {json.dumps(prog)}"
                )
                rpath = repro.save(
                    "jq", cid, kind or "mismatch", f"flags={flags} prog={prog!r} {detail}",
                    repro_cmd=repro_cmd,
                    artifacts={"filter.jq": prog, "input.json": inp},
                )
                res.note_failure(cid, kind or "mismatch", f"prog={prog!r} {detail}", rpath)

    _run_module_and_serve_checks(env, jq_bin, repro, res)

    res.elapsed_s = time.monotonic() - t0
    return res
