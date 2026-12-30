"""SQLancer metamorphic oracles + sqlite3/duckdb differential + DDL STRICT + parity checks."""

from __future__ import annotations

import collections
import concurrent.futures
import json
import os
import random
import re
import sqlite3
import tempfile
import time
from typing import Any, Optional

from . import _sql_oracle as sql_oracle

from .common import Env, ReproRecorder, ServeClient, SuiteResult, run_cli, same_value


def _gen_table(rng: random.Random, n_rows: int) -> list[dict[str, Any]]:
    tags = ["a", "b", "c", "d", "ab", None]
    depts = ["eng", "ops", "hr", None]
    return [
        {
            "id": i,
            "x": None if rng.random() < 0.25 else rng.choice([-5, -1, 0, 1, 2, 3, 5, 10, 20]),
            "y": None if rng.random() < 0.25 else rng.choice([-3, 0, 1, 2, 4, 5, 10]),
            "dept": rng.choice(depts),
            "tag": rng.choice(tags),
        }
        for i in range(1, n_rows + 1)
    ]


def _gen_aux_table(rng: random.Random, n_rows: int) -> list[dict[str, Any]]:
    return [
        {
            "rid": i,
            "k": None if rng.random() < 0.25 else rng.choice([0, 1, 2, 3, 5, 9]),
            "label": rng.choice(["p", "q", "r", None]),
            "val": None if rng.random() < 0.2 else rng.choice([10, 20, 30, 50]),
        }
        for i in range(1, n_rows + 1)
    ]


def _eval_3vl_and(a: Optional[bool], b: Optional[bool]) -> Optional[bool]:
    if a is False or b is False:
        return False
    return True if (a is True and b is True) else None


def _eval_3vl_or(a: Optional[bool], b: Optional[bool]) -> Optional[bool]:
    if a is True or b is True:
        return True
    return False if (a is False and b is False) else None


def _eval_3vl_not(a: Optional[bool]) -> Optional[bool]:
    return None if a is None else (not a)


def _eval_cmp(op: str, a: Any, b: Any) -> Optional[bool]:
    if a is None or b is None:
        return None
    return {"=": a == b, "!=": a != b, "<": a < b, "<=": a <= b, ">": a > b, ">=": a >= b}[op]


def _gen_num_expr(rng: random.Random, row: dict[str, Any], depth: int = 0) -> tuple[str, Optional[float]]:
    if depth >= 2 or rng.random() < 0.55:
        if rng.random() < 0.6:
            col = rng.choice(["x", "y"])
            return col, row[col]
        lit = rng.choice([-2, 0, 1, 2, 3, 5])
        return str(lit), lit
    kind = rng.choice(["add", "sub", "mul", "div", "mod", "coalesce", "case", "cast"])
    if kind == "coalesce":
        e1, v1 = _gen_num_expr(rng, row, depth + 1)
        e2, v2 = _gen_num_expr(rng, row, depth + 1)
        return f"COALESCE({e1}, {e2})", (v1 if v1 is not None else v2)
    if kind == "case":
        c = rng.choice(["x", "y"])
        e1, v1 = _gen_num_expr(rng, row, depth + 1)
        e2, v2 = _gen_num_expr(rng, row, depth + 1)
        val = v1 if (row[c] is not None and row[c] > 0) else v2
        return f"(CASE WHEN {c} > 0 THEN {e1} ELSE {e2} END)", val
    if kind == "cast":
        e, v = _gen_num_expr(rng, row, depth + 1)
        return f"CAST({e} AS DOUBLE)", (None if v is None else float(v))
    if kind == "div":
        e1, v1 = _gen_num_expr(rng, row, depth + 1)
        d = rng.choice([2, 4, -2])
        return f"({e1} / {d})", (None if v1 is None else v1 / d)
    if kind == "mod":
        c = rng.choice(["x", "y"])
        cv, d = row[c], rng.choice([2, 3, 5])
        return f"({c} % {d})", (None if cv is None else cv - int(cv / d) * d)
    e1, v1 = _gen_num_expr(rng, row, depth + 1)
    e2, v2 = _gen_num_expr(rng, row, depth + 1)
    val = None if (v1 is None or v2 is None) else (v1 + v2 if kind == "add" else v1 - v2 if kind == "sub" else v1 * v2)
    sym = "+" if kind == "add" else "-" if kind == "sub" else "*"
    return f"({e1} {sym} {e2})", val


def _sql_like_match(s: str, pat: str) -> bool:
    regex = "^" + "".join(".*" if ch == "%" else "." if ch == "_" else re.escape(ch) for ch in pat) + "$"
    return re.match(regex, s) is not None


def _gen_pred_ast(rng: random.Random, row: dict[str, Any], depth: int = 0) -> tuple[str, Optional[bool]]:
    if depth >= 2 or rng.random() < 0.52:
        kind = rng.choice(["cmp", "str_cmp", "like", "is_null", "between", "in_list"])
        if kind == "cmp":
            e1, v1 = _gen_num_expr(rng, row, 1)
            e2, v2 = _gen_num_expr(rng, row, 1)
            op = rng.choice(["=", "!=", "<", "<=", ">", ">="])
            return f"({e1} {op} {e2})", _eval_cmp(op, v1, v2)
        if kind == "str_cmp":
            col = rng.choice(["dept", "tag"])
            lit = rng.choice(["eng", "ops", "a", "b", "z", None])
            op = rng.choice(["=", "!="])
            return (f"({col} {op} NULL)", None) if lit is None else (f"({col} {op} '{lit}')", _eval_cmp(op, row[col], lit))
        if kind == "like":
            col = rng.choice(["dept", "tag"])
            pat = rng.choice(["a%", "%b", "e_g", "%", "z"])
            v = row[col]
            return f"({col} LIKE '{pat}')", (None if v is None else _sql_like_match(v, pat))
        if kind == "is_null":
            col = rng.choice(["x", "y", "dept", "tag"])
            return (f"({col} IS NOT NULL)", row[col] is not None) if rng.random() < 0.5 else (f"({col} IS NULL)", row[col] is None)
        if kind == "between":
            e, v = _gen_num_expr(rng, row, 1)
            lo, hi = rng.choice([-1, 0, 2, None]), rng.choice([2, 5, 10, None])
            return (
                f"({e} BETWEEN {'NULL' if lo is None else lo} AND {'NULL' if hi is None else hi})",
                _eval_3vl_and(_eval_cmp(">=", v, lo), _eval_cmp("<=", v, hi)),
            )
        col = rng.choice(["x", "y"])
        v = row[col]
        vals = [rng.choice([0, 1, 2, 5, None]) for _ in range(rng.randint(1, 3))]
        neg = rng.random() < 0.45
        has_null = any(x is None for x in vals)
        hit = False if v is None else any(x == v for x in vals if x is not None)
        res_in: Optional[bool] = None if v is None else True if hit else None if has_null else False
        lits = ", ".join("NULL" if x is None else str(x) for x in vals)
        return f"({col} {'NOT IN' if neg else 'IN'} ({lits}))", (_eval_3vl_not(res_in) if neg else res_in)

    kind = rng.choice(["and", "or", "not"])
    if kind == "not":
        s, v = _gen_pred_ast(rng, row, depth + 1)
        return f"(NOT {s})", _eval_3vl_not(v)
    s1, v1 = _gen_pred_ast(rng, row, depth + 1)
    s2, v2 = _gen_pred_ast(rng, row, depth + 1)
    return (f"({s1} AND {s2})", _eval_3vl_and(v1, v2)) if kind == "and" else (f"({s1} OR {s2})", _eval_3vl_or(v1, v2))


def _gen_simple_pred(rng: random.Random) -> str:
    return _gen_pred_ast(rng, {"x": 0, "y": 0, "dept": "a", "tag": "a"}, depth=0)[0]


def _multiset_key(rows: list[dict[str, Any]]) -> collections.Counter:
    return collections.Counter(sql_oracle.row_sort_key(r) for r in rows)


def _serve_sql(srv: ServeClient, sql: str, rows: list[dict[str, Any]]) -> tuple[bool, Any]:
    try:
        resp = srv.request({"op": "query", "lang": "sql", "filter": sql, "data": rows})
    except TimeoutError as e:
        return False, f"TIMEOUT: {e}"
    if resp.get("ok"):
        return True, resp.get("results", [])
    err = resp.get("error", {})
    return False, f"{err.get('code')}: {err.get('message')}"


def _run_cli_sql_json(env: Env, args: list[str]) -> tuple[bool, Any]:
    rc, out_b, err_b = run_cli(env.stury_bin, ["--sql", "-c", *args], timeout=10.0)
    if rc != 0:
        return False, f"rc={rc} {err_b.decode('utf-8', 'replace').strip()}"
    try:
        return True, [json.loads(ln) for ln in out_b.decode("utf-8", "replace").splitlines() if ln]
    except json.JSONDecodeError as e:
        return False, f"invalid json output: {e}"


def _run_metamorphic(
    env: Env,
    srv: ServeClient,
    cases: int,
    seed: int,
    extended: bool,
    repro: ReproRecorder,
    res: SuiteResult,
) -> None:
    rng = random.Random(seed ^ 0x51A1C3)
    n_iter = max(cases // 2, 16)

    for i in range(n_iter):
        rows = _gen_table(rng, rng.randint(4, 14 if extended else 10))
        pred = _gen_simple_pred(rng)
        mode = i % 7

        if mode == 0:  # NoREC
            q_opt = f"SELECT COUNT(*) AS n FROM _ WHERE {pred}"
            q_ref = f"SELECT COALESCE(SUM(CASE WHEN ({pred}) THEN 1 ELSE 0 END), 0) AS n FROM _"
            ok1, r1 = _serve_sql(srv, q_opt, rows)
            ok2, r2 = _serve_sql(srv, q_ref, rows)
            if not ok1 or not ok2:
                rp = repro.save("sql", f"norec:{i}", "sql_error", f"q1={q_opt} ({ok1}:{r1}) q2={q_ref} ({ok2}:{r2})", artifacts={"rows.json": json.dumps(rows)})
                res.note_failure(f"norec:{i}", "sql_error", f"{r1} / {r2}", rp)
            elif r1 != r2:
                rp = repro.save("sql", f"norec:{i}", "norec_mismatch", f"opt={r1} ref={r2} pred={pred}", artifacts={"rows.json": json.dumps(rows)})
                res.note_failure(f"norec:{i}", "norec_mismatch", f"opt={r1} ref={r2} pred={pred}", rp)
            else:
                res.passed += 1
        elif mode == 1:  # PQS
            pivot = rng.choice(rows)
            pred_sql, val_3vl = _gen_pred_ast(rng, pivot, depth=0)
            rect = f"({pred_sql}) IS TRUE" if val_3vl is True else f"({pred_sql}) IS FALSE" if val_3vl is False else f"({pred_sql}) IS NULL"
            q = f"SELECT id FROM _ WHERE {rect}"
            ok, out = _serve_sql(srv, q, rows)
            if not ok:
                rp = repro.save("sql", f"pqs:{i}", "sql_error", f"q={q} err={out}", artifacts={"rows.json": json.dumps(rows)})
                res.note_failure(f"pqs:{i}", "sql_error", f"{out}", rp)
            elif [r.get("id") for r in out].count(pivot["id"]) != 1:
                rp = repro.save("sql", f"pqs:{i}", "pqs_pivot_count", f"pivot={pivot} val_3vl={val_3vl} q={q} out={out}", artifacts={"rows.json": json.dumps(rows)})
                res.note_failure(f"pqs:{i}", "pqs_pivot_count", f"pivot id={pivot['id']} for {val_3vl}: {pred_sql}", rp)
            else:
                res.passed += 1
        elif mode == 2:  # TLP Base
            qs = [
                "SELECT id, x, dept FROM _",
                f"SELECT id, x, dept FROM _ WHERE ({pred})",
                f"SELECT id, x, dept FROM _ WHERE NOT ({pred})",
                f"SELECT id, x, dept FROM _ WHERE ({pred}) IS NULL",
            ]
            rs = [_serve_sql(srv, q, rows) for q in qs]
            if not all(ok for ok, _ in rs):
                rp = repro.save("sql", f"tlp_base:{i}", "sql_error", f"pred={pred} errs={[x for x in rs if not x[0]]}", artifacts={"rows.json": json.dumps(rows)})
                res.note_failure(f"tlp_base:{i}", "sql_error", f"pred={pred}", rp)
            elif _multiset_key(rs[0][1]) != _multiset_key(rs[1][1] + rs[2][1] + rs[3][1]):
                rp = repro.save("sql", f"tlp_base:{i}", "tlp_base_mismatch", f"pred={pred}", artifacts={"rows.json": json.dumps(rows)})
                res.note_failure(f"tlp_base:{i}", "tlp_base_mismatch", f"pred={pred}", rp)
            else:
                res.passed += 1
        elif mode == 3:  # TLP DISTINCT
            qs = [
                "SELECT DISTINCT dept, tag FROM _",
                f"SELECT DISTINCT dept, tag FROM _ WHERE ({pred})",
                f"SELECT DISTINCT dept, tag FROM _ WHERE NOT ({pred})",
                f"SELECT DISTINCT dept, tag FROM _ WHERE ({pred}) IS NULL",
            ]
            rs = [_serve_sql(srv, q, rows) for q in qs]
            if not all(ok for ok, _ in rs):
                rp = repro.save("sql", f"tlp_distinct:{i}", "sql_error", f"pred={pred}", artifacts={"rows.json": json.dumps(rows)})
                res.note_failure(f"tlp_distinct:{i}", "sql_error", f"pred={pred}", rp)
            elif {sql_oracle.row_sort_key(r) for r in rs[0][1]} != {sql_oracle.row_sort_key(r) for r in (rs[1][1] + rs[2][1] + rs[3][1])}:
                rp = repro.save("sql", f"tlp_distinct:{i}", "tlp_distinct_mismatch", f"pred={pred}", artifacts={"rows.json": json.dumps(rows)})
                res.note_failure(f"tlp_distinct:{i}", "tlp_distinct_mismatch", f"pred={pred}", rp)
            else:
                res.passed += 1
        elif mode == 4:  # TLP GROUP BY / HAVING
            hpred = rng.choice(["COUNT(*) > 1", "SUM(x) >= 0", "MAX(x) > 2", "MIN(y) < 3", "COUNT(x) = 0", "AVG(x) > 1"])
            qs = [
                "SELECT dept, COUNT(*) AS c FROM _ GROUP BY dept",
                f"SELECT dept, COUNT(*) AS c FROM _ GROUP BY dept HAVING ({hpred})",
                f"SELECT dept, COUNT(*) AS c FROM _ GROUP BY dept HAVING NOT ({hpred})",
                f"SELECT dept, COUNT(*) AS c FROM _ GROUP BY dept HAVING ({hpred}) IS NULL",
            ]
            rs = [_serve_sql(srv, q, rows) for q in qs]
            if not all(ok for ok, _ in rs):
                rp = repro.save("sql", f"tlp_having:{i}", "sql_error", f"hpred={hpred}", artifacts={"rows.json": json.dumps(rows)})
                res.note_failure(f"tlp_having:{i}", "sql_error", f"hpred={hpred}", rp)
            elif _multiset_key(rs[0][1]) != _multiset_key(rs[1][1] + rs[2][1] + rs[3][1]):
                rp = repro.save("sql", f"tlp_having:{i}", "tlp_having_mismatch", f"hpred={hpred}", artifacts={"rows.json": json.dumps(rows)})
                res.note_failure(f"tlp_having:{i}", "tlp_having_mismatch", f"hpred={hpred}", rp)
            else:
                res.passed += 1
        elif mode == 5:  # TLP Aggregates
            sel = "SELECT COUNT(*) AS c, COUNT(x) AS cx, SUM(x) AS sx, AVG(x) AS ax, MIN(x) AS mnx, MAX(x) AS mxx, COUNT(DISTINCT x) AS cdx FROM _"
            rs = [_serve_sql(srv, q, rows) for q in (sel, f"{sel} WHERE ({pred})", f"{sel} WHERE NOT ({pred})", f"{sel} WHERE ({pred}) IS NULL")]
            if not all(ok for ok, _ in rs):
                rp = repro.save("sql", f"tlp_agg:{i}", "sql_error", f"pred={pred}", artifacts={"rows.json": json.dumps(rows)})
                res.note_failure(f"tlp_agg:{i}", "sql_error", f"pred={pred}", rp)
            else:
                exp = rs[0][1][0]
                pr = [r[1][0] for r in rs[1:]]
                got_c = sum(p["c"] for p in pr)
                got_cx = sum(p["cx"] for p in pr)
                non_null_sx = [p["sx"] for p in pr if p["sx"] is not None]
                got_sx = sum(non_null_sx) if non_null_sx else None
                got_ax = (got_sx / got_cx) if (got_sx is not None and got_cx > 0) else None
                non_null_mn = [p["mnx"] for p in pr if p["mnx"] is not None]
                non_null_mx = [p["mxx"] for p in pr if p["mxx"] is not None]
                cd_ok = max(p["cdx"] for p in pr) <= exp["cdx"] <= sum(p["cdx"] for p in pr)
                exp_cmp = {k: exp[k] for k in ("c", "cx", "sx", "ax", "mnx", "mxx")}
                got_cmp = {"c": got_c, "cx": got_cx, "sx": got_sx, "ax": got_ax, "mnx": min(non_null_mn) if non_null_mn else None, "mxx": max(non_null_mx) if non_null_mx else None}
                if not cd_ok or not same_value(exp_cmp, got_cmp, float_tol=1e-9):
                    rp = repro.save("sql", f"tlp_agg:{i}", "tlp_agg_mismatch", f"exp={exp_cmp} got={got_cmp} cd_ok={cd_ok}", artifacts={"rows.json": json.dumps(rows)})
                    res.note_failure(f"tlp_agg:{i}", "tlp_agg_mismatch", f"pred={pred}", rp)
                else:
                    res.passed += 1
        else:  # mode == 6: TLP JOIN
            aux = _gen_aux_table(rng, rng.randint(3, 6))
            jtype = rng.choice(["INNER JOIN", "LEFT JOIN", "RIGHT JOIN", "FULL OUTER JOIN", "CROSS JOIN", "SEMI JOIN", "ANTI JOIN"])
            with tempfile.TemporaryDirectory() as td:
                mp, ap = os.path.join(td, "main.json"), os.path.join(td, "rhs.json")
                with open(mp, "w", encoding="utf-8") as f:
                    json.dump(rows, f)
                with open(ap, "w", encoding="utf-8") as f:
                    json.dump(aux, f)
                if jtype == "CROSS JOIN":
                    base = f"SELECT l.id, r.rid FROM _ l {jtype} rhs r"
                    jp = rng.choice(["l.x > 0", "r.val >= 20", "l.x = r.k"])
                elif jtype in ("SEMI JOIN", "ANTI JOIN"):
                    base = f"SELECT l.id FROM _ l {jtype} rhs r ON l.x = r.k"
                    jp = rng.choice(["l.x > 0", "l.dept = 'eng'", "l.y IS NULL"])
                else:
                    base = f"SELECT l.id, r.rid FROM _ l {jtype} rhs r ON l.x = r.k"
                    jp = rng.choice(["l.x > 0", "r.val >= 20", "l.x = r.k", "r.label = 'p'"])
                out_rs = [_run_cli_sql_json(env, ["--with", f"rhs={ap}", q, mp]) for q in (base, f"{base} WHERE ({jp})", f"{base} WHERE NOT ({jp})", f"{base} WHERE ({jp}) IS NULL")]
                if not all(ok for ok, _ in out_rs):
                    rp = repro.save("sql", f"tlp_join:{i}", "sql_error", f"{jtype} {jp}: {out_rs}", artifacts={"main.json": json.dumps(rows), "rhs.json": json.dumps(aux)})
                    res.note_failure(f"tlp_join:{i}", "sql_error", f"{jtype} {jp}", rp)
                elif _multiset_key(out_rs[0][1]) != _multiset_key(out_rs[1][1] + out_rs[2][1] + out_rs[3][1]):
                    rp = repro.save("sql", f"tlp_join:{i}", "tlp_join_mismatch", f"{jtype} {jp}", artifacts={"main.json": json.dumps(rows), "rhs.json": json.dumps(aux)})
                    res.note_failure(f"tlp_join:{i}", "tlp_join_mismatch", f"{jtype} {jp}", rp)
                else:
                    res.passed += 1


def _build_ref_cases(rng: random.Random) -> list[sql_oracle.Case]:
    cases = list(sql_oracle.build_cases())
    extra_id = 0

    def add(group: str, sql: str, rows: list[dict[str, Any]], **kw):
        nonlocal extra_id
        extra_id += 1
        cases.append(sql_oracle.Case(f"dh_{group}:{extra_id}", group, sql, rows, **kw))

    cast_rows = [
        {"id": 1, "s": "42", "n": 3, "f": 2.7},
        {"id": 2, "s": "abc", "n": -5, "f": -1.2},
        {"id": 3, "s": None, "n": None, "f": None},
    ]
    add("cast", "SELECT id, CAST(n AS DOUBLE) AS d, CAST(n AS TEXT) AS t, CAST(f AS INT) AS fi FROM _ ORDER BY id", cast_rows, sqlite_skip="SQLite truncates CAST(float AS INT), while stury and DuckDB round")
    add("cast", "SELECT id, TRY_CAST(s AS INT) AS ti, TRY_CAST(n AS TEXT) AS ts FROM _ ORDER BY id", cast_rows, sqlite_skip="TRY_CAST is DuckDB/stury syntax")

    # Empty tables, floats, bools, dates
    empty_cols = {"x": ("INTEGER", "BIGINT"), "dept": ("TEXT", "VARCHAR")}
    add("empty", "SELECT COUNT(*) AS c, SUM(x) AS s, AVG(x) AS a, MIN(x) AS mn, MAX(x) AS mx FROM _", [], cols=empty_cols)
    add("empty", "SELECT dept, COUNT(*) AS c FROM _ GROUP BY dept", [], ordered=False, cols=empty_cols)
    typed_rows = [
        {"id": 1, "f": 1.25, "b": True, "d": "2024-01-15"},
        {"id": 2, "f": -2.5, "b": False, "d": "2025-06-30"},
        {"id": 3, "f": None, "b": None, "d": None},
    ]
    add("types", "SELECT id, f, b, d FROM _ WHERE b = TRUE OR f < 0 ORDER BY id", typed_rows)
    add("types", "SELECT id, ROUND(f * 2, 1) AS f2, d FROM _ ORDER BY d NULLS LAST, id", typed_rows)

    wrows = _gen_table(rng, 8)
    add(
        "windows_rand",
        "SELECT id, ROW_NUMBER() OVER (PARTITION BY dept ORDER BY x NULLS LAST, id) AS rn, "
        "RANK() OVER (PARTITION BY dept ORDER BY x NULLS LAST) AS rnk, "
        "DENSE_RANK() OVER (PARTITION BY dept ORDER BY x NULLS LAST) AS drnk, "
        "LAG(x, 1, -99) OVER (PARTITION BY dept ORDER BY id) AS lg, "
        "LEAD(x, 1, -88) OVER (PARTITION BY dept ORDER BY id) AS ld, "
        "FIRST_VALUE(x) OVER (PARTITION BY dept ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS fv, "
        "LAST_VALUE(x) OVER (PARTITION BY dept ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS lv "
        "FROM _ ORDER BY id",
        wrows,
    )
    add(
        "windows_rand",
        "SELECT id, SUM(x) OVER (PARTITION BY dept ORDER BY id ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) AS wsum, "
        "COUNT(*) OVER (PARTITION BY dept ORDER BY x NULLS LAST RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS rcnt "
        "FROM _ ORDER BY id",
        wrows,
    )
    trows = _gen_table(rng, 10)
    add(
        "null3vl_rand",
        "SELECT id, (x IN (1, 2, NULL)) AS a, (x NOT IN (1, NULL)) AS b, "
        "(x BETWEEN 0 AND 5) AS c, COALESCE(x, y, -1) AS co, NULLIF(x, 0) AS nf, "
        "CASE WHEN x IS NULL THEN 'n' WHEN x > 0 THEN 'p' ELSE 'z' END AS cs "
        "FROM _ ORDER BY id",
        trows,
    )
    # Randomized correlated subquery, CTE, set ops, 3-table join
    srows = _gen_table(rng, 10)
    add("subq_rand", "SELECT t.id FROM _ t WHERE EXISTS (SELECT 1 FROM _ t2 WHERE t2.dept = t.dept AND t2.x > t.x) ORDER BY t.id", srows)
    add("cte_rand", "WITH hi AS (SELECT id, dept, x FROM _ WHERE x > 0), agg AS (SELECT dept, COUNT(*) AS n FROM hi GROUP BY dept) SELECT dept, n FROM agg ORDER BY dept NULLS LAST", srows)
    add("setop_rand", "SELECT id FROM _ WHERE x >= 0 UNION SELECT id FROM _ WHERE y > 0 ORDER BY id", srows)
    add("setop_rand", "SELECT id FROM _ WHERE x IS NOT NULL INTERSECT SELECT id FROM _ WHERE y IS NOT NULL ORDER BY id", srows)
    add("setop_rand", "SELECT id FROM _ WHERE x IS NOT NULL EXCEPT SELECT id FROM _ WHERE dept = 'eng' ORDER BY id", srows)
    a1, a2 = _gen_aux_table(rng, 6), _gen_aux_table(rng, 6)
    add("join3_rand", "SELECT l.id, r1.rid AS r1id, r2.rid AS r2id FROM _ l JOIN r1 ON l.x = r1.k LEFT JOIN r2 ON r1.val = r2.val ORDER BY l.id, r1.rid, r2.rid NULLS LAST", srows, aux={"r1": a1, "r2": a2})
    return cases


def _run_ref_differential(
    env: Env,
    seed: int,
    repro: ReproRecorder,
    res: SuiteResult,
) -> None:
    rng = random.Random(seed ^ 0xD1FF00)
    cases = _build_ref_cases(rng)
    duckdb_bin = env.path("duckdb")

    with tempfile.TemporaryDirectory() as workdir:
        with concurrent.futures.ThreadPoolExecutor(6) as pool:
            stury_res = list(pool.map(lambda c: sql_oracle.run_stury(c, env.stury_bin, workdir), cases))
            sqlite_res = [sql_oracle.run_sqlite(c) for c in cases]
            duck_res = list(pool.map(lambda c: sql_oracle.run_duckdb(c, duckdb_bin), cases)) if duckdb_bin else [None] * len(cases)

    if not duckdb_bin:
        res.note_skip("duckdb not found on PATH")

    for c, sr, qr, dr in zip(cases, stury_res, sqlite_res, duck_res):
        if sr[0] != "ok":
            rp = repro.save("sql", c.key, "stury_error", f"sql={c.sql!r} err={sr[1]}", artifacts={"rows.json": json.dumps(c.rows)})
            res.note_failure(c.key, "stury_error", f"{c.sql!r}: {sr[1]}", rp)
            continue
        s_rows, failed, used_ledger = sr[1], False, False
        if qr[0] == "skip":
            res.note_ledger(f"sqlite3 skipped: {qr[1]}")
            used_ledger = True
        elif qr[0] != "ok":
            rp = repro.save("sql", c.key, "sqlite_error", f"sql={c.sql!r} err={qr[1]}")
            res.note_failure(c.key, "sqlite_error", qr[1], rp)
            failed = True
        elif not sql_oracle.rows_match(s_rows, qr[1], c.ordered, engine="sqlite"):
            rp = repro.save("sql", c.key, "sqlite_mismatch", f"sql={c.sql!r} stury={s_rows[:3]} sqlite={qr[1][:3]}", artifacts={"rows.json": json.dumps(c.rows)})
            res.note_failure(c.key, "sqlite_mismatch", f"{c.sql!r} stury={s_rows[:2]} sqlite={qr[1][:2]}", rp)
            failed = True
        elif sql_oracle.has_bool_int_bridge(s_rows, qr[1]):
            res.note_ledger("sqlite3 boolean represented as 0/1 integer")
            used_ledger = True
        if dr is not None:
            if dr[0] != "ok":
                rp = repro.save("sql", c.key, "duckdb_error", f"sql={c.sql!r} err={dr[1]}")
                res.note_failure(c.key, "duckdb_error", dr[1], rp)
                failed = True
            elif not sql_oracle.rows_match(s_rows, dr[1], c.ordered, engine="duckdb"):
                rp = repro.save("sql", c.key, "duckdb_mismatch", f"sql={c.sql!r} stury={s_rows[:3]} duckdb={dr[1][:3]}", artifacts={"rows.json": json.dumps(c.rows)})
                res.note_failure(c.key, "duckdb_mismatch", f"{c.sql!r} stury={s_rows[:2]} duckdb={dr[1][:2]}", rp)
                failed = True
        if not failed and not used_ledger:
            res.passed += 1


def _run_extra_sql_checks(env: Env, srv: ServeClient, repro: ReproRecorder, res: SuiteResult) -> None:
    # 1. UNNEST differential vs duckdb (if installed)
    duckdb_bin = env.path("duckdb")
    if duckdb_bin:
        unnest_rows = [{"id": 1, "tags": ["a", "b"]}, {"id": 2, "tags": ["c"]}, {"id": 3, "tags": []}]
        with tempfile.TemporaryDirectory() as td:
            mp = os.path.join(td, "u.json")
            with open(mp, "w", encoding="utf-8") as f:
                json.dump(unnest_rows, f)
            q = "SELECT id, tag FROM _, UNNEST(tags) AS t(tag) ORDER BY id, tag"
            sok, srows = _run_cli_sql_json(env, [q, mp])
            drc, dout, derr = run_cli(duckdb_bin, ["-json", "-c", f"CREATE TABLE _ AS SELECT * FROM read_json_auto('{mp}'); {q};"])
            if not sok or drc != 0:
                rp = repro.save("sql", "unnest", "unnest_error", f"stury=({sok},{srows}) duckdb=({drc},{derr.decode('utf-8','replace')})")
                res.note_failure("unnest", "unnest_error", f"stury_ok={sok} duckdb_rc={drc}", rp)
            elif not sql_oracle.rows_match(srows, json.loads(dout.decode("utf-8")), True, engine="duckdb"):
                rp = repro.save("sql", "unnest", "unnest_mismatch", f"stury={srows} duckdb={dout.decode('utf-8')}")
                res.note_failure("unnest", "unnest_mismatch", f"stury={srows}", rp)
            else:
                res.passed += 1

    # 2. Multi-format SQL inputs (CSV, NDJSON, Parquet via duckdb)
    with tempfile.TemporaryDirectory() as td:
        csv_p = os.path.join(td, "d.csv")
        ndjson_p = os.path.join(td, "d.ndjson")
        with open(csv_p, "w", encoding="utf-8") as f:
            f.write("id,val\n1,10\n2,20\n3,30\n")
        with open(ndjson_p, "w", encoding="utf-8") as f:
            f.write('{"id":1,"val":10}\n{"id":2,"val":20}\n{"id":3,"val":30}\n')
        q = "SELECT COUNT(*) AS n, SUM(val) AS s FROM _"
        for cid, args in [
            ("multifmt_csv", [q, csv_p]),
            ("multifmt_ndjson", [q, ndjson_p]),
        ]:
            ok, out = _run_cli_sql_json(env, args)
            if not ok or out != [{"n": 3, "s": 60}]:
                rp = repro.save("sql", cid, "multifmt_mismatch", f"ok={ok} out={out}")
                res.note_failure(cid, "multifmt_mismatch", f"ok={ok} out={out}", rp)
            else:
                res.passed += 1
        if duckdb_bin:
            pq_p = os.path.join(td, "d.parquet")
            rc, _, _ = run_cli(duckdb_bin, ["-c", f"COPY (SELECT 1 AS id, 10 AS val UNION ALL SELECT 2, 20 UNION ALL SELECT 3, 30) TO '{pq_p}' (FORMAT PARQUET);"])
            if rc == 0:
                ok, out = _run_cli_sql_json(env, [q, pq_p])
                if not ok or out != [{"n": 3, "s": 60}]:
                    rp = repro.save("sql", "multifmt_parquet", "multifmt_mismatch", f"ok={ok} out={out}")
                    res.note_failure("multifmt_parquet", "multifmt_mismatch", f"ok={ok} out={out}", rp)
                else:
                    res.passed += 1

    # 3. serve vs CLI parity AND sq vs SQL parity
    rows = [{"id": 1, "dept": "eng", "sal": 100}, {"id": 2, "dept": "ops", "sal": 80}, {"id": 3, "dept": "eng", "sal": 150}]
    with tempfile.TemporaryDirectory() as td:
        mp = os.path.join(td, "p.json")
        with open(mp, "w", encoding="utf-8") as f:
            json.dump(rows, f)
        sql_q = "SELECT id, sal FROM _ WHERE dept = 'eng' ORDER BY sal DESC"
        cok, c_out = _run_cli_sql_json(env, [sql_q, mp])
        sok, s_out = _serve_sql(srv, sql_q, rows)
        if not cok or not sok or c_out != s_out:
            rp = repro.save("sql", "serve_cli_parity", "serve_cli_mismatch", f"cli=({cok},{c_out}) srv=({sok},{s_out})")
            res.note_failure("serve_cli_parity", "serve_cli_mismatch", f"cli={c_out} srv={s_out}", rp)
        else:
            res.passed += 1

        sq_q = 'for r in input where r.dept == "eng" { order by r.sal desc; yield { id: r.id, sal: r.sal } }'
        qrc, qout_b, qerr_b = run_cli(env.stury_bin, ["--sq", "-c", sq_q, mp], timeout=10.0)
        q_out = [json.loads(ln) for ln in qout_b.decode("utf-8", "replace").splitlines() if ln] if qrc == 0 else []
        if not cok or qrc != 0 or c_out != q_out:
            rp = repro.save("sql", "sq_sql_parity", "sq_sql_mismatch", f"sql=({cok},{c_out}) sq=({qrc},{q_out},{qerr_b.decode('utf-8','replace')})")
            res.note_failure("sq_sql_parity", "sq_sql_mismatch", f"sql={c_out} sq={q_out}", rp)
        else:
            res.passed += 1


def _run_ddl_strict_diff(
    env: Env,
    cases: int,
    seed: int,
    repro: ReproRecorder,
    res: SuiteResult,
) -> None:
    rng = random.Random(seed ^ 0xDD1157)
    ddl = (
        "CREATE TABLE items (\n"
        "  id INTEGER PRIMARY KEY,\n"
        "  qty INTEGER NOT NULL CHECK (qty >= 0 AND qty <= 100),\n"
        "  max_qty INTEGER DEFAULT 100 CHECK (max_qty >= 0),\n"
        "  price REAL CHECK (price > 0),\n"
        "  name TEXT NOT NULL UNIQUE CHECK (name != ''),\n"
        "  note TEXT,\n"
        "  CHECK (qty <= max_qty)\n"
        ") STRICT;\n"
    )
    base = {"id": 1, "qty": 5, "max_qty": 100, "price": 2.5, "name": "ok", "note": None}
    tests: list[tuple[str, dict[str, Any], Optional[str]]] = [
        ("valid_min", {"id": 1, "qty": 0, "max_qty": 0, "price": None, "name": "a", "note": None}, None),
        ("valid_max", {"id": 2, "qty": 100, "max_qty": 100, "price": 10, "name": "b", "note": "hi"}, None),
        ("bad_id_null", {**base, "id": None}, "/id"),
        ("bad_id_str", {**base, "id": "abc"}, None),
        ("coerc_id_numstr", {**base, "id": "7"}, "/id"),
        ("bad_qty_neg", {**base, "qty": -1}, None),
        ("bad_qty_high", {**base, "qty": 101}, None),
        ("bad_qty_float", {**base, "qty": 5.5}, None),
        ("bad_qty_null", {**base, "qty": None}, None),
        ("bad_qty_bool", {**base, "qty": True}, "/qty"),
        ("coerc_qty_numstr", {**base, "qty": "5"}, "/qty"),
        ("bad_qty_neg_numstr", {**base, "qty": "-5"}, "/qty"),
        ("bad_qty_nonnum_str", {**base, "qty": "nope"}, "/qty"),
        ("bad_qty_gt_max", {**base, "qty": 50, "max_qty": 20}, None),
        ("bad_price_zero", {**base, "price": 0}, None),
        ("bad_price_neg", {**base, "price": -2.5}, None),
        ("coerc_price_numstr", {**base, "price": "2.5"}, "/price"),
        ("coerc_price_scistr", {**base, "price": "1e2"}, "/price"),
        ("bad_name_empty", {**base, "name": ""}, None),
        ("bad_name_null", {**base, "name": None}, None),
        ("coerc_name_int", {**base, "name": 123}, "/name"),
        ("coerc_note_int", {**base, "note": 7}, "/note"),
        ("bad_note_bool", {**base, "note": False}, "/note"),
    ]
    n_rand = max(min(cases // 8, 40), 8)
    for idx in range(n_rand):
        col = rng.choice(["qty", "max_qty", "price", "name", "note"])
        mut = {
            "qty": rng.choice([-5, 0, 10, 100, 150, 3.5, "10", "-1", True, None]),
            "max_qty": rng.choice([-1, 0, 2, 100, "50", None]),
            "price": rng.choice([-1.0, 0.0, 0.5, 10, "1.5", "1e1", None]),
            "name": rng.choice(["", "a", "item", 42, True, None]),
            "note": rng.choice([None, "note", 7, 1.5, True]),
        }[col]
        tests.append((f"rand_{idx}_{col}", {**base, "id": 100 + idx, col: mut}, f"/{col}"))

    with tempfile.TemporaryDirectory() as td:
        schema_path = os.path.join(td, "t.sql")
        with open(schema_path, "w", encoding="utf-8") as f:
            f.write(ddl)

        for tag, row, mut_ptr in tests:
            conn = sqlite3.connect(":memory:")
            conn.execute(ddl)
            try:
                conn.execute(
                    "INSERT INTO items (id, qty, max_qty, price, name, note) VALUES (?, ?, ?, ?, ?, ?)",
                    (row["id"], row["qty"], row["max_qty"], row["price"], row["name"], row["note"]),
                )
                sq_ok, sq_err = True, ""
            except sqlite3.Error as e:
                sq_ok, sq_err = False, str(e)
            finally:
                conn.close()

            rc, _, err_b = run_cli(env.stury_bin, ["check", "--schema", schema_path], input_bytes=json.dumps(row).encode("utf-8"), timeout=10.0)
            st_ok, st_err = (rc == 0), err_b.decode("utf-8", "replace").strip()

            if sq_ok != st_ok:
                err_lines = [ln for ln in st_err.splitlines() if " at /" in ln or ": /" in ln]
                only_mut_col = bool(mut_ptr) and bool(err_lines) and all(
                    (f" at {mut_ptr}" in ln and "expected " in ln)
                    or f": {mut_ptr}: [type]" in ln
                    for ln in err_lines
                )
                val = row[mut_ptr[1:]] if mut_ptr else None
                col_is_coercible = (
                    (mut_ptr in ("/id", "/qty", "/max_qty") and isinstance(val, str) and re.fullmatch(r"-?\d+", val))
                    or (mut_ptr == "/price" and isinstance(val, str) and re.fullmatch(r"-?\d+(\.\d+)?([eE][+-]?\d+)?", val))
                    or (mut_ptr in ("/name", "/note") and isinstance(val, (int, float)) and not isinstance(val, bool))
                )
                if sq_ok and not st_ok and only_mut_col and col_is_coercible:
                    res.note_ledger("sqlite3 STRICT coerces numeric text/numbers across INTEGER/REAL/TEXT")
                elif sq_ok and not st_ok and only_mut_col and mut_ptr in ("/id", "/qty", "/max_qty", "/name", "/note") and isinstance(val, bool):
                    res.note_ledger("python sqlite3 binds bool as 1/0 integer (accepted by STRICT INTEGER/TEXT)")
                elif sq_ok and not st_ok and only_mut_col and mut_ptr == "/id" and val is None:
                    res.note_ledger("sqlite3 INTEGER PRIMARY KEY allows NULL (auto-assigns rowid)")
                elif not sq_ok and st_ok and "CHECK constraint failed: qty <= max_qty" in sq_err:
                    res.note_ledger("cross-column SQL CHECK (qty <= max_qty) is stored as OpaqueCheck")
                else:
                    rp = repro.save("sql", f"ddl:{tag}", "ddl_mismatch", f"row={row} sqlite_ok={sq_ok} ({sq_err}) stury_ok={st_ok} ({st_err})", artifacts={"t.sql": ddl, "row.json": json.dumps(row)})
                    res.note_failure(f"ddl:{tag}", "ddl_mismatch", f"sqlite={sq_ok} stury={st_ok} ({st_err[:120]})", rp)
            else:
                res.passed += 1

        # Multi-row JSON arrays (-s) AND CSV to exercise PRIMARY KEY, UNIQUE, and DEFAULT/missing-column
        multi_cases = [
            ("multi_pk_ok", "json", json.dumps([{**base, "id": 1, "name": "a"}, {**base, "id": 2, "name": "b"}]).encode("utf-8"), True),
            ("multi_pk_dup", "json", json.dumps([{**base, "id": 1, "name": "a"}, {**base, "id": 1, "name": "b"}]).encode("utf-8"), False),
            ("multi_uniq_dup", "json", json.dumps([{**base, "id": 1, "name": "same"}, {**base, "id": 2, "name": "same"}]).encode("utf-8"), False),
            ("default_missing_col", "json", json.dumps({"id": 10, "qty": 5, "price": 1.5, "name": "def"}).encode("utf-8"), True),
            ("csv_pk_ok", "csv", b"id,qty,max_qty,price,name,note\n1,5,10,2.5,a,hi\n2,3,10,1.5,b,\n", True),
            ("csv_pk_dup", "csv", b"id,qty,max_qty,price,name,note\n1,5,10,2.5,a,hi\n1,3,10,1.5,b,\n", False),
            ("csv_uniq_dup", "csv", b"id,qty,max_qty,price,name,note\n1,5,10,2.5,same,hi\n2,3,10,1.5,same,\n", False),
        ]
        for cid, fmt, payload, want_ok in multi_cases:
            args = ["check", "--from", fmt, "--schema", schema_path]
            rc, _, err_b = run_cli(env.stury_bin, args, input_bytes=payload, timeout=10.0)
            if (rc == 0) != want_ok:
                rp = repro.save("sql", f"ddl:{cid}", "ddl_multi_mismatch", f"want_ok={want_ok} rc={rc} err={err_b.decode('utf-8','replace').strip()}")
                res.note_failure(f"ddl:{cid}", "ddl_multi_mismatch", f"want_ok={want_ok} rc={rc}", rp)
            else:
                res.passed += 1

        # FOREIGN KEY DDL check
        fk_ddl = "CREATE TABLE parents (id INTEGER PRIMARY KEY) STRICT;\nCREATE TABLE children (id INTEGER PRIMARY KEY, pid INTEGER REFERENCES parents(id)) STRICT;\n"
        fk_path = os.path.join(td, "fk.sql")
        with open(fk_path, "w", encoding="utf-8") as f:
            f.write(fk_ddl)
        rc, _, err_b = run_cli(env.stury_bin, ["check", "--schema", fk_path], input_bytes=b'{"id":1,"pid":99}', timeout=10.0)
        if rc not in (0, 1):
            rp = repro.save("sql", "ddl:fk_parse", "ddl_fk_error", f"rc={rc} err={err_b.decode('utf-8','replace')}")
            res.note_failure("ddl:fk_parse", "ddl_fk_error", f"rc={rc}", rp)
        else:
            res.passed += 1


def run_sql_suite(
    env: Env,
    cases: int,
    seed: int,
    extended: bool,
    repro: ReproRecorder,
) -> SuiteResult:
    t0 = time.monotonic()
    res = SuiteResult(name="sql")

    srv = ServeClient(env.stury_bin, timeout=15.0)
    try:
        _run_metamorphic(env, srv, cases, seed, extended, repro, res)
        _run_extra_sql_checks(env, srv, repro, res)
    finally:
        srv.close()

    _run_ref_differential(env, seed, repro, res)
    _run_ddl_strict_diff(env, cases, seed, repro, res)

    res.elapsed_s = time.monotonic() - t0
    return res
