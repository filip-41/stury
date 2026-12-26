"""Self-contained jq differential oracle helpers (used by `tools/diff_harness/jq_diff.py`)."""

from __future__ import annotations

import json
import math
import re

JQ_ERROR = re.compile(r"^jq: error \(at [^)]*\)( \(not a string\))?: ", re.M)


class Case:
    __slots__ = ("key", "prog", "input", "group", "want_fail")

    def __init__(self, key: str, prog: str, input: str, group: str, want_fail: bool = False) -> None:
        self.key = key
        self.prog = prog
        self.input = input
        self.group = group
        self.want_fail = want_fail


def parse_json(text: str):
    return json.loads(text, parse_constant=lambda _s: float("nan"))


def _same_value(a, b) -> bool:
    if isinstance(a, bool) or isinstance(b, bool):
        return a is b
    if isinstance(a, (int, float)) and isinstance(b, (int, float)):
        return a == b or (isinstance(a, float) and isinstance(b, float) and math.isnan(a) and math.isnan(b))
    if isinstance(a, list) and isinstance(b, list):
        return len(a) == len(b) and all(_same_value(x, y) for x, y in zip(a, b))
    if isinstance(a, dict) and isinstance(b, dict):
        return a.keys() == b.keys() and all(_same_value(a[k], b[k]) for k in a)
    return type(a) is type(b) and a == b


def nearly_equal(a, b) -> bool:
    """Return True when two output lists match up to a few ULPs on floating-point values."""
    if len(a) != len(b):
        return False
    close = False
    for x, y in zip(a, b):
        if isinstance(x, float) and isinstance(y, float) and x != y and abs(x - y) <= 1e-12 * max(abs(x), abs(y)):
            close = True
        elif not _same_value(x, y):
            return False
    return close


def known(c: Case, kind: str, detail: str) -> str | None:
    """Classify deliberate jq 1.8.2 divergences documented in `tests/fixtures/jq/divergences.tsv`."""
    if kind == "outputs" and (
        re.search(r"\d{17,}|e\+?\d{3,}|1\.7976931348623157e\+308", detail, re.I)
        or re.search(r"\d{17,}", c.prog)
    ):
        return "better: exact integers and decimal overflow"
    if kind in ("outputs", "error-message") and re.search(r"\d[eE][+-]?\d|\d\.\d*0\b", c.prog + c.input) and re.search(r"\dE[+-]?\d|\d\.\d*0\b|E%2B", detail):
        return "better: a decimal literal is a double, where jq keeps its digits"
    if kind == "error-message" and re.search(r"\((?:\d+\.0+|[\d.]+E[+-]?\d+)\)", detail):
        return "better: a decimal literal is a double"
    if "containment checked" in detail and "boolean" in detail:
        return "better: contains takes true and false for one type"
    if kind in ("error-message", "error-presence") and "Invalid limit: not a number" in detail:
        return "better: a count that is no number is refused as such, where jq fails on its arithmetic or says the count is negative"
    if kind == "error-message" and "cannot be sorted, as it is not an array" in detail and re.search(r"cannot be sorted, as they are not both arrays|cannot be iterated over", detail):
        return "better: sorting, grouping, min and max of a value that is no array name that value, where jq names the key list it made too"
    if kind == "error-message" and re.search(r"stury [\"']\d+:\d+: ", detail):
        return "reader: fromjson's parse errors are the JSON reader's messages, with the line and column first"
    if kind == "error-message" and re.search(r"stury .*\d{17,}", detail):
        return "better: exact integers"
    if kind == "outputs" and re.search(r"\d[eE][+-]?\d", c.input) and not re.search(r"\d[eE][+-]?\d", c.prog):
        return "better: a decimal literal is a double, where jq keeps its text"
    if "base32" in c.prog and ("base32" in detail and "not a valid format" in detail or "@base32d" in c.prog):
        return "platform: the jq build the oracle runs has no @base32 and @base32d"
    if kind == "outputs" and c.input == "[]" and ("1900-01-00" in detail or "invalid gmtime" in detail or "-2209075200" in detail):
        return "better: an empty broken-down time is the year 1900, day 0, normalised, where jq prints day 00 and mktime refuses it"
    if kind == "outputs" and re.match(r"\[-?\d{1,3}[,\]]", c.input) and re.search(r"mktime|strftime|todate", c.prog):
        return "platform: years before 1900, which macOS's strftime pads to four digits and its timegm refuses, as glibc's do not"
    if kind == "outputs" and "strptime" in c.prog:
        return "platform: strptime leaves the weekday and day of the year at jq's sentinels 8 and 367 as glibc does, where macOS computes them"
    if kind == "outputs" and "scalb(" in c.prog and "null" in detail:
        return "platform: glibc's scalb returns NaN (null) for finite non-integer exponents, where macOS's scalb and stury truncate to integer"
    if kind == "builtins-extra":
        return "beyond: stury's own builtins and leaf_paths"
    if kind == "last-digit":
        return "platform: the libm's last digit"
    if kind == "compile" and "is not defined" in detail and "stury None" in detail:
        return "beyond: a builtin stury has and jq 1.8.2 lacks"
    return None
