#!/usr/bin/env python3
"""Differential oracle of stury's --sql engine against Python's sqlite3 (and duckdb if installed).

Run from the repository root:
  python3 tools/sql_oracle.py [--bin build/stury-minimal] [--only GROUP] [--quick] [--show N] [--class NAME]

Each query and input runs through stury (`--sql -c`) and through in-memory SQLite3 (plus DuckDB when
installed). Answers compare row-by-row (or as sorted multisets for unordered queries). Documented
dialect nuances between SQLite and stury (0/1 vs JSON booleans, integer vs float `/` division,
default NULL ordering without NULLS FIRST/LAST) are accounted for in the oracle ledger, while any
unexpected semantic discrepancy fails with exit code 1.
"""

import argparse
import collections
import concurrent.futures
import json
import math
import os
import re
import shutil
import sqlite3
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ODIN = os.environ.get("ODIN", "odin")
BUILD = os.path.join(ROOT, "build")
JOBS = int(os.environ.get("ORACLE_JOBS", "8"))


class Case:
    __slots__ = (
        "key",
        "group",
        "sql",
        "rows",
        "aux",
        "ordered",
        "sqlite_sql",
        "sqlite_skip",
    )

    def __init__(
        self,
        key,
        group,
        sql,
        rows,
        aux=None,
        ordered=True,
        sqlite_sql=None,
        sqlite_skip=None,
    ):
        self.key = key
        self.group = group
        self.sql = sql
        self.rows = rows
        self.aux = aux or {}
        self.ordered = ordered
        self.sqlite_sql = sqlite_sql
        self.sqlite_skip = sqlite_skip


# ---- datasets

SALES = [
    {"dept": "eng", "emp": "ada", "sal": 100, "bonus": 10},
    {"dept": "eng", "emp": "bob", "sal": 200, "bonus": None},
    {"dept": "eng", "emp": "ada", "sal": 150, "bonus": 20},
    {"dept": "ops", "emp": "cy", "sal": 80, "bonus": 5},
    {"dept": "hr", "emp": "dan", "sal": 60, "bonus": None},
    {"dept": None, "emp": "eve", "sal": 90, "bonus": 15},
]

ORDERS = [
    {"oid": 1, "uid": 10, "region": "eu", "total": 50},
    {"oid": 2, "uid": 20, "region": "us", "total": 30},
    {"oid": 3, "uid": 99, "region": "eu", "total": 70},
    {"oid": 4, "uid": None, "region": "eu", "total": 40},
]

USERS = [
    {"id": 10, "region": "eu", "name": "ada"},
    {"id": 10, "region": "eu", "name": "ada-dup"},
    {"id": 20, "region": "ap", "name": "grace"},
    {"id": None, "region": "eu", "name": "ghost"},
]

TIERS = [
    {"tier": "gold", "min_total": 45},
    {"tier": "silver", "min_total": 25},
]

EMP_WIN = [
    {"id": 1, "dept": "eng", "val": 100},
    {"id": 2, "dept": "eng", "val": 100},
    {"id": 3, "dept": "eng", "val": 80},
    {"id": 4, "dept": "sales", "val": 90},
    {"id": 5, "dept": "sales", "val": 70},
]

NULL_VALS = [
    {"id": 1, "x": 3, "tag": "a"},
    {"id": 2, "x": 5, "tag": "b"},
    {"id": 3, "x": None, "tag": "c"},
    {"id": 4, "x": None, "tag": None},
]

ORG = [
    {"id": 1, "name": "CEO", "mgr": None},
    {"id": 2, "name": "VP", "mgr": 1},
    {"id": 3, "name": "Eng1", "mgr": 2},
    {"id": 4, "name": "Eng2", "mgr": 2},
]

EDGES = [
    {"u": 1, "v": 2},
    {"u": 2, "v": 3},
    {"u": 3, "v": 1},
    {"u": 2, "v": 4},
]

SINGLE = [{"id": 1, "a": 5, "b": 2}]


def build_cases():
    cases = []

    def add(group, sql, rows, **kw):
        cases.append(Case(f"{group}:{len(cases) + 1}", group, sql, rows, **kw))

    # 1. Aggregates
    add("aggregates", "SELECT COUNT(*) AS n, COUNT(bonus) AS bn, SUM(sal) AS s, MIN(sal) AS lo, MAX(sal) AS hi FROM _", SALES)
    add("aggregates", "SELECT COUNT(DISTINCT dept) AS dd, COUNT(DISTINCT emp) AS de, SUM(DISTINCT sal) AS sdist FROM _", SALES)
    add("aggregates", "SELECT COUNT(*) AS n, SUM(sal) AS s, AVG(sal) AS a, MIN(sal) AS lo, MAX(sal) AS hi FROM _ WHERE sal > 9999", SALES)
    add("aggregates", "SELECT ROUND(AVG(sal), 2) AS avg_sal, ROUND(AVG(bonus), 2) AS avg_bonus FROM _", SALES)
    add("aggregates", "SELECT COALESCE(SUM(bonus), 0) AS coal_b, SUM(sal) / 2 AS half_sum FROM _", SALES, sqlite_sql="SELECT COALESCE(SUM(bonus), 0) AS coal_b, SUM(sal) / 2.0 AS half_sum FROM _")
    add("aggregates", "SELECT STRING_AGG(emp, ',') AS emps FROM (SELECT emp FROM _ WHERE dept = 'ops' OR dept = 'hr' ORDER BY emp)", SALES)
    add("aggregates", "SELECT MEDIAN(sal) AS med FROM _", SALES, sqlite_skip="MEDIAN() is DuckDB/stury dialect")
    add("aggregates", "SELECT (a / b) AS exact_div FROM _", SINGLE, sqlite_skip="SQLite uses integer division for INT/INT (stury and DuckDB return 2.5)")
    add("aggregates", "SELECT (a * 1.0 / b) AS fdiv, CAST(FLOOR(a * 1.0 / b) AS INT) AS int_div FROM _", SINGLE)

    # 2. GROUP BY
    add("group_by", "SELECT dept, COUNT(*) AS cnt, COUNT(bonus) AS bcnt, SUM(sal) AS tot FROM _ GROUP BY dept ORDER BY dept NULLS FIRST", SALES)
    add("group_by", "SELECT dept, emp, SUM(sal) AS tot FROM _ GROUP BY dept, emp ORDER BY dept NULLS LAST, emp", SALES)
    add("group_by", "SELECT dept, COUNT(DISTINCT emp) AS uemp FROM _ GROUP BY 1 ORDER BY 1 NULLS LAST", SALES)
    add("group_by", "SELECT dept, COUNT(*) AS cnt FROM _ WHERE sal > 9999 GROUP BY dept", SALES, ordered=False)
    add("group_by", "SELECT (sal >= 100) AS high_sal, COUNT(*) AS cnt FROM _ GROUP BY (sal >= 100) ORDER BY high_sal", SALES)

    # 3. HAVING
    add("having", "SELECT dept, SUM(sal) AS tot FROM _ GROUP BY dept HAVING SUM(sal) >= 100 ORDER BY tot DESC", SALES)
    add("having", "SELECT dept, COUNT(*) AS cnt, MAX(sal) AS mx FROM _ WHERE bonus IS NOT NULL GROUP BY dept HAVING COUNT(*) >= 1 AND MAX(sal) > 80 ORDER BY dept NULLS LAST", SALES)
    add("having", "SELECT dept, COUNT(*) AS cnt FROM _ GROUP BY dept HAVING COUNT(*) > 1 OR dept IS NULL ORDER BY cnt DESC, dept NULLS LAST", SALES)
    add("having", "SELECT dept FROM _ GROUP BY dept HAVING AVG(sal) > 100 ORDER BY dept", SALES)

    # 4. ORDER BY + LIMIT / OFFSET + DISTINCT
    add("order_limit", "SELECT DISTINCT sal FROM _ ORDER BY sal ASC", SALES)
    add("order_limit", "SELECT DISTINCT dept FROM _ ORDER BY dept ASC NULLS FIRST LIMIT 3 OFFSET 1", SALES)
    add("order_limit", "SELECT DISTINCT dept FROM _ ORDER BY dept DESC NULLS LAST LIMIT 2", SALES)
    add("order_limit", "SELECT emp, sal FROM _ ORDER BY sal DESC, emp ASC LIMIT 3 OFFSET 2", SALES)
    add("order_limit", "SELECT emp FROM _ ORDER BY sal DESC LIMIT 0", SALES)
    add("order_limit", "SELECT emp FROM _ ORDER BY sal ASC LIMIT 5 OFFSET 100", SALES)
    add("order_limit", "SELECT id, x FROM _ ORDER BY x ASC", NULL_VALS, sqlite_skip="Default ASC NULLS order differs (SQLite NULLS FIRST vs stury/DuckDB NULLS LAST)")
    add("order_limit", "SELECT id, x FROM _ ORDER BY x DESC", NULL_VALS, sqlite_skip="Default DESC NULLS order differs (SQLite NULLS LAST vs stury/DuckDB NULLS FIRST)")

    # 5. JOINs
    add("joins", "SELECT o.oid, u.name FROM _ o INNER JOIN users u ON o.uid = u.id ORDER BY o.oid, u.name", ORDERS, aux={"users": USERS})
    add("joins", "SELECT o.oid, u.name FROM _ o JOIN users u ON o.uid = u.id AND o.region = u.region ORDER BY o.oid, u.name", ORDERS, aux={"users": USERS})
    add("joins", "SELECT o.oid, u.name FROM _ o LEFT OUTER JOIN users u ON o.uid = u.id AND o.region = u.region ORDER BY o.oid, u.name NULLS LAST", ORDERS, aux={"users": USERS})
    add("joins", "SELECT o.oid AS oid, u.id AS uid, u.name FROM _ o RIGHT OUTER JOIN users u ON o.uid = u.id ORDER BY uid NULLS LAST, oid NULLS LAST, u.name", ORDERS, aux={"users": USERS})
    add("joins", "SELECT o.oid AS oid, u.id AS uid, u.name FROM _ o FULL OUTER JOIN users u ON o.uid = u.id ORDER BY oid NULLS LAST, uid NULLS LAST, u.name NULLS LAST", ORDERS, aux={"users": USERS})
    add(
        "joins",
        "SELECT o.oid FROM _ o SEMI JOIN users u ON o.uid = u.id ORDER BY o.oid",
        ORDERS,
        aux={"users": USERS},
        sqlite_sql="SELECT o.oid FROM _ o WHERE EXISTS (SELECT 1 FROM users u WHERE o.uid = u.id) ORDER BY o.oid",
    )
    add(
        "joins",
        "SELECT o.oid FROM _ o ANTI JOIN users u ON o.uid = u.id ORDER BY o.oid",
        ORDERS,
        aux={"users": USERS},
        sqlite_sql="SELECT o.oid FROM _ o WHERE NOT EXISTS (SELECT 1 FROM users u WHERE o.uid = u.id) ORDER BY o.oid",
    )
    add("joins", "SELECT o.oid, t.tier FROM _ o JOIN tiers t ON o.total >= t.min_total WHERE o.oid <= 2 ORDER BY o.oid, t.tier", ORDERS, aux={"tiers": TIERS})
    add("joins", "SELECT l.id, l.total, r.label FROM _ l JOIN rhs r USING (id) ORDER BY l.id", [{"id": 1, "total": 10}, {"id": 2, "total": 20}], aux={"rhs": [{"id": 2, "label": "ok"}, {"id": 3, "label": "skip"}]})
    add("joins", "SELECT a.x, b.y FROM _ a CROSS JOIN rhs b ORDER BY a.x, b.y", [{"x": 1}, {"x": 2}], aux={"rhs": [{"y": "p"}, {"y": "q"}]})

    # 6. NULL / 3-valued logic
    add(
        "null_logic",
        "SELECT (TRUE AND NULL) AS t_and_n, (FALSE AND NULL) AS f_and_n, (TRUE OR NULL) AS t_or_n, (FALSE OR NULL) AS f_or_n, (NOT NULL) AS not_n, (NULL = NULL) AS n_eq_n, (NULL != 5) AS n_ne_5, (NULL < 5) AS n_lt_5, (NULL IS NULL) AS is_n, (NULL IS NOT NULL) AS is_nn",
        SINGLE,
    )
    add("null_logic", "SELECT (1 IN (1, NULL)) AS a, (2 IN (1, NULL)) AS b, (2 NOT IN (1, NULL)) AS c, (2 NOT IN (1, 3)) AS d, (NULL IN (1, 2)) AS e", SINGLE)
    add("null_logic", "SELECT (5 BETWEEN 1 AND 10) AS bt1, (5 BETWEEN 6 AND NULL) AS bt2, (5 BETWEEN 1 AND NULL) AS bt3, COALESCE(NULL, NULL, 'fb', 'late') AS co, IFNULL(NULL, 42) AS ifn, NULLIF(5, 5) AS nf1, NULLIF(5, 6) AS nf2, (10 + NULL) AS add_n, ('a' || NULL) AS cat_n", SINGLE)
    add("null_logic", "SELECT id FROM _ WHERE x != 5 ORDER BY id", NULL_VALS)
    add("null_logic", "SELECT id FROM _ WHERE x IS NULL ORDER BY id", NULL_VALS)
    add("null_logic", "SELECT id FROM _ WHERE x NOT IN (5, NULL) ORDER BY id", NULL_VALS)
    add("null_logic", "SELECT id FROM _ WHERE (x = 3) IS NOT TRUE ORDER BY id", NULL_VALS)

    # 7. CASE
    add(
        "case",
        "SELECT id, CASE WHEN x IS NULL THEN 'missing' WHEN x >= 5 THEN 'big' ELSE 'small' END AS bucket, CASE x WHEN 3 THEN 'three' WHEN NULL THEN 'never' ELSE 'other' END AS exact, CASE x WHEN 3 THEN 'three' END AS no_else FROM _ ORDER BY id",
        NULL_VALS,
    )
    add("case", "SELECT CASE NULL WHEN NULL THEN 'bad' ELSE 'ok' END AS c1, CASE WHEN NULL THEN 'bad' ELSE 'ok' END AS c2", SINGLE)
    add("case", "SELECT dept, SUM(CASE WHEN bonus IS NULL THEN 1 ELSE 0 END) AS no_bonus, SUM(CASE WHEN sal >= 100 THEN sal ELSE 0 END) AS big_sal FROM _ GROUP BY dept ORDER BY dept NULLS LAST", SALES)

    # 8. Window functions
    add("windows", "SELECT id, dept, ROW_NUMBER() OVER (PARTITION BY dept ORDER BY val DESC, id ASC) AS rn, RANK() OVER (PARTITION BY dept ORDER BY val DESC) AS rnk, DENSE_RANK() OVER (PARTITION BY dept ORDER BY val DESC) AS drnk, NTILE(2) OVER (PARTITION BY dept ORDER BY val DESC, id ASC) AS bucket FROM _ ORDER BY id", EMP_WIN)
    add("windows", "SELECT id, LAG(val) OVER (PARTITION BY dept ORDER BY id) AS prev_v, LAG(val, 2, -1) OVER (PARTITION BY dept ORDER BY id) AS prev2_v, LEAD(val, 1, 0) OVER (PARTITION BY dept ORDER BY id) AS next_v, FIRST_VALUE(val) OVER (PARTITION BY dept ORDER BY id) AS fv, LAST_VALUE(val) OVER (PARTITION BY dept ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS lv, NTH_VALUE(val, 2) OVER (PARTITION BY dept ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS nv2 FROM _ ORDER BY id", EMP_WIN)
    add("windows", "SELECT id, SUM(val) OVER () AS grand_tot, SUM(val) OVER (PARTITION BY dept) AS dept_tot, SUM(val) OVER (PARTITION BY dept ORDER BY val DESC) AS range_run, SUM(val) OVER (PARTITION BY dept ORDER BY val DESC, id ASC ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS rows_run, COUNT(*) OVER (PARTITION BY dept ORDER BY id ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) AS win_cnt, MIN(val) OVER (PARTITION BY dept ORDER BY id ROWS BETWEEN CURRENT ROW AND UNBOUNDED FOLLOWING) AS rem_min, MAX(val) OVER (PARTITION BY dept) AS dept_max FROM _ ORDER BY id", EMP_WIN)
    add("windows", "SELECT id, val - LAG(val, 1, val) OVER w AS delta, ROUND(100.0 * val / SUM(val) OVER (), 2) AS pct FROM _ WINDOW w AS (PARTITION BY dept ORDER BY id) ORDER BY id", EMP_WIN)
    add("windows", "SELECT dept, SUM(val) AS tot, RANK() OVER (ORDER BY SUM(val) DESC) AS rnk FROM _ GROUP BY dept HAVING SUM(val) > 100 ORDER BY rnk, dept", EMP_WIN)
    add("windows", "SELECT id, ROUND(PERCENT_RANK() OVER (PARTITION BY dept ORDER BY val), 4) AS pr, ROUND(CUME_DIST() OVER (PARTITION BY dept ORDER BY val), 4) AS cd FROM _ ORDER BY id", EMP_WIN)

    # 9. Subqueries & CTEs & Set ops
    add("subqueries", "SELECT sub.dept, sub.tot FROM (SELECT dept, SUM(sal) AS tot FROM _ GROUP BY dept) AS sub WHERE sub.tot > 100 ORDER BY sub.dept NULLS LAST", SALES)
    add("subqueries", "SELECT s.emp, s.sal FROM _ s WHERE s.sal > (SELECT AVG(sal) FROM _ s2 WHERE (s2.dept = s.dept) OR (s2.dept IS NULL AND s.dept IS NULL)) ORDER BY s.emp", SALES)
    add("subqueries", "SELECT o.oid FROM _ o WHERE o.uid IN (SELECT id FROM users WHERE region = 'eu') ORDER BY o.oid", ORDERS, aux={"users": USERS})
    add("subqueries", "SELECT o.oid FROM _ o WHERE o.uid NOT IN (SELECT id FROM users WHERE region = 'eu') ORDER BY o.oid", ORDERS, aux={"users": USERS})
    add("subqueries", "SELECT o.oid FROM _ o WHERE EXISTS (SELECT 1 FROM users u WHERE u.id = o.uid) ORDER BY o.oid", ORDERS, aux={"users": USERS})
    add("subqueries", "WITH paid AS (SELECT dept, sal FROM _ WHERE bonus IS NOT NULL), totals AS (SELECT dept, SUM(sal) AS rev FROM paid GROUP BY dept) SELECT dept, rev FROM totals WHERE rev >= 80 ORDER BY rev DESC, dept NULLS LAST", SALES)
    add("subqueries", "WITH RECURSIVE cnt(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM cnt WHERE n < 5) SELECT n FROM cnt ORDER BY n", SINGLE)
    add("subqueries", "WITH RECURSIVE tree(id, name, lvl, path) AS (SELECT id, name, 0, name FROM _ WHERE mgr IS NULL UNION ALL SELECT s.id, s.name, t.lvl + 1, t.path || '/' || s.name FROM _ s JOIN tree t ON s.mgr = t.id) SELECT id, lvl, path FROM tree ORDER BY id", ORG)
    add("subqueries", "WITH RECURSIVE reach(node) AS (SELECT 1 UNION SELECT e.v FROM _ e JOIN reach r ON e.u = r.node) SELECT node FROM reach ORDER BY node", EDGES)
    add("subqueries", "SELECT id FROM _ WHERE id <= 2 UNION ALL SELECT id FROM _ WHERE id >= 2 ORDER BY id", EMP_WIN)
    add("subqueries", "SELECT id FROM _ WHERE id <= 3 INTERSECT SELECT id FROM _ WHERE id >= 2 ORDER BY id", EMP_WIN)
    add("subqueries", "SELECT id FROM _ WHERE id <= 4 EXCEPT SELECT id FROM _ WHERE id <= 2 ORDER BY id", EMP_WIN)

    return cases


# ---- schema & execution helpers

def infer_col_type(rows, col, for_duckdb=False):
    saw_bool = False
    saw_int = False
    saw_float = False
    saw_str = False
    for r in rows:
        v = r.get(col)
        if v is None:
            continue
        if isinstance(v, bool):
            saw_bool = True
        elif isinstance(v, int):
            saw_int = True
        elif isinstance(v, float):
            saw_float = True
        else:
            saw_str = True
    if saw_str:
        return "VARCHAR" if for_duckdb else "TEXT"
    if saw_float:
        return "DOUBLE" if for_duckdb else "REAL"
    if saw_int:
        return "BIGINT" if for_duckdb else "INTEGER"
    if saw_bool:
        return "BOOLEAN" if for_duckdb else "INTEGER"
    return "VARCHAR" if for_duckdb else "TEXT"


def sql_literal(v):
    if v is None:
        return "NULL"
    if isinstance(v, bool):
        return "TRUE" if v else "FALSE"
    if isinstance(v, (int, float)):
        return repr(v)
    return "'" + str(v).replace("'", "''") + "'"


def table_ddl_info(c, for_duckdb=False):
    tables = {"_": c.rows}
    tables.update(c.aux)
    out = []
    for name, rows in tables.items():
        cols = list(dict.fromkeys(k for r in rows for k in r.keys())) or ["_empty"]
        col_defs = ", ".join(f'"{col}" {infer_col_type(rows, col, for_duckdb=for_duckdb)}' for col in cols)
        out.append((name, rows, cols, f'CREATE TABLE "{name}" ({col_defs})'))
    return out


def run_sqlite(c):
    if c.sqlite_skip:
        return ("skip", c.sqlite_skip)
    q = c.sqlite_sql or c.sql
    conn = sqlite3.connect(":memory:")
    try:
        for name, rows, cols, ddl in table_ddl_info(c):
            conn.execute(ddl)
            if rows:
                placeholders = ", ".join("?" for _ in cols)
                col_names = ", ".join(f'"{col}"' for col in cols)
                data = [
                    tuple((1 if r.get(col) is True else 0 if r.get(col) is False else r.get(col)) for col in cols)
                    for r in rows
                ]
                conn.executemany(f'INSERT INTO "{name}" ({col_names}) VALUES ({placeholders})', data)
        cur = conn.execute(q)
        cols = [d[0] for d in cur.description] if cur.description else []
        out = [{col: val for col, val in zip(cols, row)} for row in cur.fetchall()]
        return ("ok", out)
    except Exception as exc:
        return ("err", str(exc))
    finally:
        conn.close()


def run_duckdb(c, duckdb_bin):
    if not duckdb_bin:
        return None
    stmts = []
    for name, rows, cols, ddl in table_ddl_info(c, for_duckdb=True):
        stmts.append(f"{ddl};")
        if rows:
            col_names = ", ".join(f'"{col}"' for col in cols)
            vals = ", ".join(
                "(" + ", ".join(sql_literal(r.get(col)) for col in cols) + ")"
                for r in rows
            )
            stmts.append(f'INSERT INTO "{name}" ({col_names}) VALUES {vals};')
    stmts.append(c.sql.rstrip(";") + ";")
    script = "\n".join(stmts)
    try:
        r = subprocess.run([duckdb_bin, "-json", "-c", script], capture_output=True, text=True, timeout=15)
    except subprocess.TimeoutExpired:
        return ("err", "timeout")
    if r.returncode != 0:
        return ("err", r.stderr.strip())
    txt = r.stdout.strip()
    if not txt:
        return ("ok", [])
    try:
        return ("ok", json.loads(txt))
    except json.JSONDecodeError as exc:
        return ("err", f"json decode error: {exc}: {txt[:200]}")


def run_stury(c, stury_bin, workdir):
    case_dir = os.path.join(workdir, c.key.replace(":", "_"))
    os.makedirs(case_dir, exist_ok=True)
    main_path = os.path.join(case_dir, "main.json")
    with open(main_path, "w", encoding="utf-8") as f:
        json.dump(c.rows, f)
    cmd = [stury_bin, "--sql", "-c"]
    for name, rows in c.aux.items():
        aux_path = os.path.join(case_dir, f"{name}.json")
        with open(aux_path, "w", encoding="utf-8") as f:
            json.dump(rows, f)
        cmd.extend(["--with", f"{name}={aux_path}"])
    cmd.extend([c.sql, main_path])
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=15)
    except subprocess.TimeoutExpired:
        return ("err", "timeout")
    if r.returncode != 0:
        return ("err", r.stderr.strip() or f"exit {r.returncode}")
    out = []
    for line in r.stdout.splitlines():
        if line:
            out.append(json.loads(line))
    return ("ok", out)


# ---- comparison & ledger

def same_scalar(a, b, engine="sqlite"):
    if a is None or b is None:
        return a is None and b is None
    if isinstance(a, bool):
        if isinstance(b, bool):
            return a is b
        if engine == "sqlite" and isinstance(b, int) and not isinstance(b, bool) and b in (0, 1):
            return a == bool(b)
        return False
    if isinstance(b, bool):
        return False
    if isinstance(a, (int, float)) and isinstance(b, (int, float)):
        if math.isnan(a) and math.isnan(b):
            return True
        return a == b or abs(float(a) - float(b)) <= 1e-9 * max(1.0, abs(float(a)), abs(float(b)))
    # DuckDB -json renders HUGEINT aggregates (e.g. SUM(INT)) as decimal strings.
    if engine == "duckdb" and isinstance(a, int) and isinstance(b, str) and re.fullmatch(r"-?\d+", b):
        return str(a) == b
    return type(a) is type(b) and a == b


def row_sort_key(row):
    parts = []
    for k in sorted(row.keys()):
        v = row[k]
        if v is None:
            parts.append((0, k, ""))
        elif isinstance(v, bool):
            parts.append((1, k, "1" if v else "0"))
        elif isinstance(v, (int, float)):
            parts.append((2, k, f"{float(v):.12g}"))
        else:
            parts.append((3, k, str(v)))
    return tuple(parts)


def rows_match(stury_rows, ref_rows, ordered, engine):
    if len(stury_rows) != len(ref_rows):
        return False
    s_list = stury_rows if ordered else sorted(stury_rows, key=row_sort_key)
    r_list = ref_rows if ordered else sorted(ref_rows, key=row_sort_key)
    for sr, rr in zip(s_list, r_list):
        if set(sr.keys()) != set(rr.keys()):
            return False
        for k in sr:
            if not same_scalar(sr[k], rr[k], engine=engine):
                return False
    return True


def has_bool_int_bridge(stury_rows, sqlite_rows):
    for sr, rr in zip(stury_rows, sqlite_rows):
        for k in sr:
            if isinstance(sr[k], bool) and isinstance(rr.get(k), int) and not isinstance(rr.get(k), bool):
                return True
    return False


def ensure_stury_bin(bin_arg):
    if bin_arg:
        path = bin_arg if os.path.isabs(bin_arg) else os.path.join(ROOT, bin_arg)
        if not os.path.exists(path):
            sys.exit(f"stury binary not found: {path}")
        return path
    default_bin = os.path.join(BUILD, "stury")
    if os.path.exists(default_bin):
        return default_bin
    cmd = ["make", "build-cli"]
    if ODIN != "odin":
        cmd.append(f"ODIN={ODIN}")
    print("building build/stury ...", file=sys.stderr)
    r = subprocess.run(cmd, cwd=ROOT)
    if r.returncode != 0 or not os.path.exists(default_bin):
        sys.exit("failed to build build/stury; pass --bin build/stury-minimal or run make build-cli")
    return default_bin


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", help="path to stury CLI binary (defaults to build/stury, building if absent)")
    ap.add_argument("--only", action="append", help="filter to specific query groups")
    ap.add_argument("--quick", action="store_true", help="run a fast subset per group")
    ap.add_argument("--show", type=int, default=5, help="examples shown per mismatch class")
    ap.add_argument("--class", dest="cls", help="show every case of this mismatch class")
    ap.add_argument("--unique", action="store_true", help="with --class, show unique SQL text")
    ap.add_argument("--no-duckdb", action="store_true", help="skip duckdb differential checks even if installed")
    ap.add_argument("--workdir", default=os.path.join(BUILD, "oracle-sql"))
    a = ap.parse_args()

    stury_bin = ensure_stury_bin(a.bin)
    duckdb_bin = None if a.no_duckdb else shutil.which("duckdb")

    cases = build_cases()
    if a.only:
        only = set(a.only)
        cases = [c for c in cases if c.group in only]
    if a.quick:
        seen = collections.Counter()
        kept = []
        for c in cases:
            if seen[c.group] < 2:
                kept.append(c)
                seen[c.group] += 1
        cases = kept

    if os.path.exists(a.workdir):
        shutil.rmtree(a.workdir)
    os.makedirs(a.workdir, exist_ok=True)

    print(
        f"{len(cases)} sql queries (stury={os.path.relpath(stury_bin, ROOT)}, sqlite3={sqlite3.sqlite_version}"
        + (f", duckdb={duckdb_bin}" if duckdb_bin else ", duckdb=none")
        + ")",
        file=sys.stderr,
    )

    with concurrent.futures.ThreadPoolExecutor(JOBS) as pool:
        stury_res = list(pool.map(lambda c: run_stury(c, stury_bin, a.workdir), cases))
        sqlite_res = [run_sqlite(c) for c in cases]
        duck_res = list(pool.map(lambda c: run_duckdb(c, duckdb_bin), cases)) if duckdb_bin else [None] * len(cases)

    counts = collections.Counter()
    reasons = collections.Counter()
    classes = collections.defaultdict(list)

    for c, sr, qr, dr in zip(cases, stury_res, sqlite_res, duck_res):
        if sr[0] != "ok":
            counts["differ"] += 1
            classes[(c.group, "stury-error")].append((c, sr[1]))
            continue

        s_rows = sr[1]
        case_ledger = []
        case_diff = []

        if qr[0] == "skip":
            case_ledger.append(f"sqlite3 skipped: {qr[1]}")
        elif qr[0] != "ok":
            case_diff.append(("sqlite-error", qr[1]))
        elif not rows_match(s_rows, qr[1], c.ordered, engine="sqlite"):
            case_diff.append(("sqlite-mismatch", f"stury={s_rows[:3]} sqlite={qr[1][:3]}"))
        elif has_bool_int_bridge(s_rows, qr[1]):
            case_ledger.append("sqlite3 boolean represented as 0/1 integer")

        if dr is not None:
            if dr[0] == "skip":
                case_ledger.append(f"duckdb skipped: {dr[1]}")
            elif dr[0] != "ok":
                case_diff.append(("duckdb-error", dr[1]))
            elif not rows_match(s_rows, dr[1], c.ordered, engine="duckdb"):
                case_diff.append(("duckdb-mismatch", f"stury={s_rows[:3]} duckdb={dr[1][:3]}"))

        if case_diff:
            counts["differ"] += 1
            for kind, detail in case_diff:
                classes[(c.group, kind)].append((c, detail))
        elif case_ledger:
            counts["ledger"] += 1
            for rsn in case_ledger:
                reasons[rsn] += 1
        else:
            counts["agree"] += 1

    print(f"queries {len(cases)}, agreeing {counts['agree']}, ledger {counts['ledger']}, differing {counts['differ']}")
    for why, n in reasons.most_common():
        print(f"  ledger {n:5}  {why}")
    for (group, kind), items in sorted(classes.items(), key=lambda x: -len(x[1])):
        if a.cls and a.cls != "all" and a.cls != f"{group}/{kind}":
            continue
        print(f"\n{group}/{kind}: {len(items)}")
        shown, seen = [], set()
        for c, detail in items:
            if a.unique and c.sql in seen:
                continue
            seen.add(c.sql)
            shown.append((c, detail))
        for c, detail in shown if a.cls else shown[: a.show]:
            print(f"  {c.key}  {c.sql!r}\n      {detail[:400]}")
    return 1 if counts["differ"] else 0


if __name__ == "__main__":
    sys.exit(main())
