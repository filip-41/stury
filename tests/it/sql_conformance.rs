//! End-to-end analytical SQL conformance, optimizer soundness, multi-format execution, and
//! optional DuckDB differential cross-check suite.

use std::sync::Arc;

use stury::engine::opt::aegraph::ScopedAegraph;
use stury::engine::opt::{OptimizerConfig, optimize_plan};
use stury::ir::{BinaryOp, BuiltinId, ColId, EvalDialect, ExprArena, ExprNode, PlanOp, UnaryOp};
use stury::lang::sql::{ColumnDef, SqlOptions, TableSchema};
use stury::model::columnar::{LogicalType, ScalarValue};
use stury::ops::query::{BatchTableSource, QueryEngine, QueryOptions};

#[cfg(feature = "fmt-csv")]
use stury::ops::query::CsvTableSource;
#[cfg(feature = "fmt-json")]
use stury::ops::query::NdjsonTableSource;
#[cfg(feature = "fmt-parquet")]
use stury::ops::query::ParquetTableSource;

fn sample_sales_engine() -> QueryEngine {
    let sales_schema = TableSchema::from_pairs([
        ("id", LogicalType::Int64),
        ("dept", LogicalType::Utf8),
        ("region", LogicalType::Utf8),
        ("amount", LogicalType::Int64),
    ]);
    let sales = BatchTableSource::from_rows(
        sales_schema,
        &[
            vec![
                ScalarValue::Int64(1),
                ScalarValue::Utf8("eng".into()),
                ScalarValue::Utf8("us".into()),
                ScalarValue::Int64(100),
            ],
            vec![
                ScalarValue::Int64(2),
                ScalarValue::Utf8("eng".into()),
                ScalarValue::Utf8("eu".into()),
                ScalarValue::Int64(200),
            ],
            vec![
                ScalarValue::Int64(3),
                ScalarValue::Utf8("sales".into()),
                ScalarValue::Utf8("us".into()),
                ScalarValue::Int64(150),
            ],
            vec![
                ScalarValue::Int64(4),
                ScalarValue::Utf8("sales".into()),
                ScalarValue::Utf8("eu".into()),
                ScalarValue::Int64(50),
            ],
            vec![
                ScalarValue::Int64(5),
                ScalarValue::Utf8("ops".into()),
                ScalarValue::Utf8("us".into()),
                ScalarValue::Int64(300),
            ],
        ],
    )
    .unwrap();

    let depts_schema =
        TableSchema::from_pairs([("dept", LogicalType::Utf8), ("budget", LogicalType::Int64)]);
    let depts = BatchTableSource::from_rows(
        depts_schema,
        &[
            vec![ScalarValue::Utf8("eng".into()), ScalarValue::Int64(500)],
            vec![ScalarValue::Utf8("sales".into()), ScalarValue::Int64(250)],
            vec![ScalarValue::Utf8("hr".into()), ScalarValue::Int64(100)],
        ],
    )
    .unwrap();

    QueryEngine::new()
        .with_primary(Arc::new(sales.clone()))
        .with_table("sales", Arc::new(sales))
        .with_table("depts", Arc::new(depts))
}

#[test]
fn end_to_end_csv_parquet_ndjson_and_tree_tape() {
    // 1. CSV
    #[cfg(feature = "fmt-csv")]
    {
        let csv = b"id,name,score\n1,Alice,95\n2,Bob,82\n3,Carol,91\n".to_vec();
        let src = CsvTableSource::from_bytes(csv).unwrap();
        let eng = QueryEngine::new().with_primary(Arc::new(src));
        let res = eng
            .query_sql_serial("SELECT name, score FROM input WHERE score >= 90 ORDER BY score DESC")
            .unwrap();
        assert_eq!(
            res.rows(),
            vec![
                vec![ScalarValue::Utf8("Alice".into()), ScalarValue::Int64(95)],
                vec![ScalarValue::Utf8("Carol".into()), ScalarValue::Int64(91)],
            ]
        );
    }

    // 2. NDJSON
    #[cfg(feature = "fmt-json")]
    {
        let ndjson =
            b"{\"k\":\"a\",\"v\":10}\n{\"k\":\"b\",\"v\":25}\n{\"k\":\"a\",\"v\":15}\n".to_vec();
        let src = NdjsonTableSource::from_bytes(ndjson).unwrap();
        let eng = QueryEngine::new().with_primary(Arc::new(src));
        let res = eng
            .query_sql_serial("SELECT k, SUM(v) AS total FROM input GROUP BY k ORDER BY k ASC")
            .unwrap();
        let dec = |v: i128| ScalarValue::Decimal128 {
            value: v,
            precision: 38,
            scale: 0,
        };
        assert_eq!(
            res.rows(),
            vec![
                vec![ScalarValue::Utf8("a".into()), dec(25)],
                vec![ScalarValue::Utf8("b".into()), dec(25)],
            ]
        );
    }

    // 3. TreeTape (JSON array of objects)
    #[cfg(feature = "fmt-json")]
    {
        let json = br#"[{"city":"Prague","pop":1350},{"city":"Brno","pop":400}]"#;
        let tape = stury::formats::json::build(json).unwrap();
        let src = BatchTableSource::from_tree_tape(&tape).unwrap();
        let eng = QueryEngine::new().with_primary(Arc::new(src));
        let res = eng
            .query_sql_serial("SELECT city FROM _ WHERE pop > 500")
            .unwrap();
        assert_eq!(res.rows(), vec![vec![ScalarValue::Utf8("Prague".into())]]);
    }

    // 4. Parquet (via fixture if present in repo)
    #[cfg(feature = "fmt-parquet")]
    {
        let sample_path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("tests/fixtures/parquet/alltypes_plain.parquet");
        if sample_path.exists() {
            let bytes = std::fs::read(sample_path).unwrap();
            let reader = Arc::new(stury::host::OwnedReadAt::new(bytes.into()));
            let src = ParquetTableSource::from_read_at(reader).unwrap();
            let eng = QueryEngine::new().with_primary(Arc::new(src));
            let res = eng.query_sql_serial("SELECT COUNT(*) FROM input").unwrap();
            assert_eq!(res.row_count(), 1);
        }
    }
}

#[test]
fn correlated_subqueries_decorrelate_with_zero_nested_loop_and_empty_count_zero() {
    let eng = sample_sales_engine();

    // 1. Correlated scalar COUNT(*) over empty correlated group ('hr' has 0 rows in sales -> 0, not NULL!).
    let sql_count = "SELECT d.dept, (SELECT COUNT(*) FROM sales s WHERE s.dept = d.dept) AS n \
                     FROM depts d ORDER BY d.dept ASC";
    let plan = eng.compile_sql(sql_count).unwrap();
    // Verify Stage 1 eliminated ALL DependentJoin & Subquery nodes!
    assert!(
        plan.optimized
            .plan
            .nodes()
            .iter()
            .all(|n| !matches!(n.op, PlanOp::DependentJoin { .. })),
        "DependentJoin must be fully eliminated by Stage 1 decorrelation"
    );
    assert!(
        plan.optimized
            .plan
            .exprs()
            .nodes()
            .iter()
            .all(|n| !matches!(n, ExprNode::Subquery(_) | ExprNode::OuterCol(..))),
        "all Subquery/OuterCol nodes must be decorrelated"
    );
    let res = eng.query_sql_serial(sql_count).unwrap();
    assert_eq!(
        res.rows(),
        vec![
            vec![ScalarValue::Utf8("eng".into()), ScalarValue::Int64(2)],
            vec![ScalarValue::Utf8("hr".into()), ScalarValue::Int64(0)],
            vec![ScalarValue::Utf8("sales".into()), ScalarValue::Int64(2)],
        ]
    );

    // 2. Correlated EXISTS and NOT EXISTS
    let res_exists = eng
        .query_sql_serial(
            "SELECT d.dept FROM depts d \
             WHERE EXISTS (SELECT 1 FROM sales s WHERE s.dept = d.dept AND s.amount >= 200) \
             ORDER BY d.dept",
        )
        .unwrap();
    assert_eq!(
        res_exists.rows(),
        vec![vec![ScalarValue::Utf8("eng".into())]]
    );

    let res_not_exists = eng
        .query_sql_serial(
            "SELECT d.dept FROM depts d \
             WHERE NOT EXISTS (SELECT 1 FROM sales s WHERE s.dept = d.dept) \
             ORDER BY d.dept",
        )
        .unwrap();
    assert_eq!(
        res_not_exists.rows(),
        vec![vec![ScalarValue::Utf8("hr".into())]]
    );

    // 3. IN and NOT IN subqueries
    let res_in = eng
        .query_sql_serial("SELECT id FROM sales WHERE dept IN (SELECT dept FROM depts) ORDER BY id")
        .unwrap();
    assert_eq!(
        res_in.rows(),
        vec![
            vec![ScalarValue::Int64(1)],
            vec![ScalarValue::Int64(2)],
            vec![ScalarValue::Int64(3)],
            vec![ScalarValue::Int64(4)],
        ]
    );

    let res_not_in = eng
        .query_sql_serial(
            "SELECT id FROM sales WHERE dept NOT IN (SELECT dept FROM depts) ORDER BY id",
        )
        .unwrap();
    assert_eq!(res_not_in.rows(), vec![vec![ScalarValue::Int64(5)]]);

    // 4. LATERAL join
    let res_lat = eng
        .query_sql_serial(
            "SELECT d.dept, sub.total FROM depts d \
             JOIN LATERAL (SELECT SUM(s.amount) AS total FROM sales s WHERE s.dept = d.dept) sub ON TRUE \
             WHERE sub.total IS NOT NULL ORDER BY d.dept",
        )
        .unwrap();
    let dec = |v: i128| ScalarValue::Decimal128 {
        value: v,
        precision: 38,
        scale: 0,
    };
    assert_eq!(
        res_lat.rows(),
        vec![
            vec![ScalarValue::Utf8("eng".into()), dec(300)],
            vec![ScalarValue::Utf8("sales".into()), dec(200)],
        ]
    );
}

#[test]
fn recursive_cte_and_using_key_fixpoint() {
    let eng = QueryEngine::new();

    // Standard WITH RECURSIVE counter 1..=5
    let res = eng
        .query_sql_serial(
            "WITH RECURSIVE seq(n) AS ( \
                SELECT 1 \
                UNION ALL \
                SELECT n + 1 FROM seq WHERE n < 5 \
             ) SELECT n FROM seq ORDER BY n ASC",
        )
        .unwrap();
    assert_eq!(
        res.rows(),
        (1..=5)
            .map(|i| vec![ScalarValue::Int64(i)])
            .collect::<Vec<_>>()
    );

    // WITH RECURSIVE USING KEY retained-state fixpoint
    let res_key = eng
        .query_sql_serial(
            "WITH RECURSIVE acc(k, v) USING KEY (k) AS ( \
                SELECT 'a', 1 \
                UNION \
                SELECT k, v + 1 FROM acc WHERE v < 4 \
             ) SELECT k, v FROM acc",
        )
        .unwrap();
    assert_eq!(
        res_key.rows(),
        vec![vec![ScalarValue::Utf8("a".into()), ScalarValue::Int64(4)]]
    );
}

#[test]
fn pivot_unpivot_qualify_grouping_sets_windows_and_sketches() {
    let eng = sample_sales_engine();

    // 1. Static PIVOT (<= 20 values -> lowered to filtered HashAggregate)
    let res_piv = eng
        .query_sql_serial("PIVOT sales ON region IN ('us', 'eu') USING SUM(amount) GROUP BY dept")
        .unwrap();
    assert_eq!(res_piv.row_count(), 3);

    // 2. Dynamic PIVOT (no IN list -> 2-stage dynamic pivot)
    let res_dyn_piv = eng
        .query_sql_serial("PIVOT sales ON region USING SUM(amount) GROUP BY dept")
        .unwrap();
    assert_eq!(res_dyn_piv.row_count(), 3);
    assert_eq!(res_dyn_piv.column_names, &["dept", "eu", "us"]);

    // 3. UNPIVOT
    let wide = BatchTableSource::from_rows(
        TableSchema::from_pairs([
            ("k", LogicalType::Utf8),
            ("q1", LogicalType::Int64),
            ("q2", LogicalType::Int64),
        ]),
        &[
            vec![
                ScalarValue::Utf8("a".into()),
                ScalarValue::Int64(10),
                ScalarValue::Int64(20),
            ],
            vec![
                ScalarValue::Utf8("b".into()),
                ScalarValue::Int64(30),
                ScalarValue::Null,
            ],
        ],
    )
    .unwrap();
    let weng = QueryEngine::new().with_table("wide", Arc::new(wide));
    let res_unp = weng
        .query_sql_serial("UNPIVOT wide ON q1, q2 INTO NAME quarter VALUE rev")
        .unwrap();
    assert_eq!(res_unp.row_count(), 3); // skips NULL by default

    // 4. ROLLUP / CUBE / GROUPING SETS + GROUPING()
    let res_rollup = eng
        .query_sql_serial(
            "SELECT dept, region, SUM(amount), GROUPING(dept, region) \
             FROM sales GROUP BY ROLLUP(dept, region)",
        )
        .unwrap();
    assert!(res_rollup.row_count() >= 5);

    // 5. QUALIFY + ROW_NUMBER() + top-N window elimination
    let qual_sql =
        "SELECT id, amount FROM sales QUALIFY ROW_NUMBER() OVER (ORDER BY amount DESC) <= 2";
    let qual_plan = eng.compile_sql(qual_sql).unwrap();
    assert_eq!(qual_plan.optimized.stats.top_n_windows_eliminated, 1);
    let res_qual = eng.query_sql_serial(qual_sql).unwrap();
    assert_eq!(
        res_qual.rows(),
        vec![
            vec![ScalarValue::Int64(5), ScalarValue::Int64(300)],
            vec![ScalarValue::Int64(2), ScalarValue::Int64(200)],
        ]
    );

    // 6. GROUPS / EXCLUDE / IGNORE NULLS / INTERVAL RANGE windows
    let ts_src = BatchTableSource::from_rows(
        TableSchema::from_pairs([("d", LogicalType::Date32), ("v", LogicalType::Int64)]),
        &[
            vec![ScalarValue::Date32(19000), ScalarValue::Int64(10)],
            vec![ScalarValue::Date32(19001), ScalarValue::Null],
            vec![ScalarValue::Date32(19005), ScalarValue::Int64(30)],
        ],
    )
    .unwrap();
    let ts_eng = QueryEngine::new().with_table("ts", Arc::new(ts_src));
    let res_win = ts_eng
        .query_sql_serial(
            "SELECT d, \
             SUM(v) OVER (ORDER BY d ASC RANGE BETWEEN INTERVAL '2 days' PRECEDING AND CURRENT ROW), \
             LAST_VALUE(v IGNORE NULLS) OVER (ORDER BY d ASC ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) \
             FROM ts ORDER BY d ASC",
        )
        .unwrap();
    assert_eq!(res_win.row_count(), 3);
    assert_eq!(res_win.rows()[1][2], ScalarValue::Int64(10));

    // 7. APPROX_COUNT_DISTINCT / APPROX_QUANTILE
    let res_sk = eng
        .query_sql_serial(
            "SELECT APPROX_COUNT_DISTINCT(dept), APPROX_QUANTILE(amount, 0.5) FROM sales",
        )
        .unwrap();
    assert_eq!(res_sk.row_count(), 1);
    assert_eq!(res_sk.rows()[0][0], ScalarValue::Int64(3));
}

#[test]
fn describe_summarize_explain_and_params() {
    let eng = sample_sales_engine().with_param("min_amt", ScalarValue::Int64(150));

    let desc = eng.query_sql_serial("DESCRIBE sales").unwrap();
    assert_eq!(desc.row_count(), 4);

    let summ = eng.query_sql_serial("SUMMARIZE sales").unwrap();
    assert_eq!(summ.row_count(), 4);

    let exp = eng
        .query_sql_serial(
            "EXPLAIN SELECT dept, SUM(amount) FROM sales WHERE amount >= $min_amt GROUP BY dept",
        )
        .unwrap();
    assert_eq!(exp.row_count(), 1);
    let ScalarValue::Utf8(exp_txt) = &exp.rows()[0][0] else {
        panic!("expected explain string");
    };
    assert!(exp_txt.contains("Optimized Physical Plan"));
    assert!(exp_txt.contains("HashAggregate"));

    let exp_an = eng
        .query_sql_serial("EXPLAIN ANALYZE SELECT dept FROM sales WHERE amount >= $min_amt")
        .unwrap();
    let ScalarValue::Utf8(an_txt) = &exp_an.rows()[0][0] else {
        panic!("expected explain analyze string");
    };
    assert!(an_txt.contains("Execution Profile"));
    assert!(an_txt.contains("Operator"));

    // SELECT * EXCLUDE / REPLACE + DISTINCT + $param
    let res_star = eng
        .query_sql_serial(
            "SELECT * EXCLUDE (region) REPLACE (amount * 2 AS amount) FROM sales WHERE amount >= $min_amt ORDER BY id",
        )
        .unwrap();
    assert_eq!(res_star.column_names, vec!["id", "dept", "amount"]);
    assert_eq!(res_star.rows()[0][2], ScalarValue::Int64(400));
}

#[test]
fn stdlib_math_string_datetime_encoding_decimal_and_try_cast() {
    let eng = QueryEngine::new();
    let res = eng
        .query_sql_serial(
            "SELECT \
                ROUND(SQRT(2.0), 4), \
                ABS(-42), \
                UPPER(TRIM('  hello  ')), \
                SUBSTR('abcdef', 2, 3), \
                REPLACE('foo-bar', '-', '_'), \
                SPLIT_PART('a,b,c', ',', 2), \
                CONCAT_WS('-', 'x', NULL, 'y'), \
                'abc%' LIKE 'abc\\%' ESCAPE '\\', \
                STRFTIME(MAKE_DATE(2025, 3, 15), '%Y/%m/%d'), \
                EXTRACT(YEAR FROM DATE '2025-03-15'), \
                DATE_DIFF('day', DATE '2025-03-10', DATE '2025-03-15'), \
                TO_HEX('Hi'), \
                BASE64_ENCODE('stury'), \
                SHA256('abc'), \
                CAST('12.34' AS DECIMAL(10, 2)), \
                TRY_CAST('not_a_num' AS BIGINT)",
        )
        .unwrap();
    let row = &res.rows()[0];
    assert_eq!(row[0], ScalarValue::Float64(14_142.0 / 10_000.0));
    assert_eq!(row[1], ScalarValue::Int64(42));
    assert_eq!(row[2], ScalarValue::Utf8("HELLO".into()));
    assert_eq!(row[3], ScalarValue::Utf8("bcd".into()));
    assert_eq!(row[4], ScalarValue::Utf8("foo_bar".into()));
    assert_eq!(row[5], ScalarValue::Utf8("b".into()));
    assert_eq!(row[6], ScalarValue::Utf8("x-y".into()));
    assert_eq!(row[7], ScalarValue::Bool(true));
    assert_eq!(row[8], ScalarValue::Utf8("2025/03/15".into()));
    assert_eq!(row[9], ScalarValue::Int64(2025));
    assert_eq!(row[10], ScalarValue::Int64(5));
    assert_eq!(row[11], ScalarValue::Utf8("4869".into()));
    assert_eq!(row[12], ScalarValue::Utf8("c3R1cnk=".into()));
    assert_eq!(
        row[13],
        ScalarValue::Utf8(
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad".into()
        )
    );
    assert_eq!(
        row[14],
        ScalarValue::Decimal128 {
            value: 1234,
            precision: 10,
            scale: 2,
        }
    );
    assert_eq!(row[15], ScalarValue::Null);
}

#[test]
fn missing_column_strict_vs_null_and_loud_string_number_error() {
    let eng = sample_sales_engine();

    // 1. Strict missing column error by default
    let err = eng
        .compile_sql("SELECT nonexistent FROM sales")
        .unwrap_err();
    let msg = err.to_string();
    assert!(msg.contains("nonexistent"), "got: {msg}");

    // 2. With null_missing_columns = true, missing column evaluates to NULL
    let opts = QueryOptions {
        sql: SqlOptions {
            null_missing_columns: true,
            ..SqlOptions::default()
        },
        ..QueryOptions::default()
    };
    let lenient = sample_sales_engine().with_options(opts);
    let res = lenient
        .query_sql_serial("SELECT id, nonexistent FROM sales WHERE id = 1")
        .unwrap();
    assert_eq!(
        res.rows(),
        vec![vec![ScalarValue::Int64(1), ScalarValue::Null]]
    );

    // 3. Loud string-vs-number diagnostic
    let err_sn = eng
        .compile_sql("SELECT * FROM sales WHERE dept = 42")
        .unwrap_err();
    let msg_sn = err_sn.to_string();
    assert!(
        msg_sn.contains("CAST"),
        "expected loud CAST hint, got: {msg_sn}"
    );
}

#[test]
fn aegraph_dialect_soundness_blocks_unsound_rewrites() {
    // 1. `e = e` MUST NEVER rewrite to `true` in ANY dialect (NaN/NULL unsoundness!)
    for dialect in [EvalDialect::Sql3vl, EvalDialect::Jq2vl, EvalDialect::Sq] {
        let mut arena = ExprArena::new();
        let c = arena.col(ColId(0));
        let eq = arena.binary(BinaryOp::Eq, c, c);
        let mut g = ScopedAegraph::new(dialect);
        let opt = g.optimize_expr(&mut arena, eq);
        assert!(
            matches!(arena.node(opt), Some(ExprNode::Binary(BinaryOp::Eq, _, _))),
            "e = e must never fold to true under {dialect:?}"
        );
    }

    // 2. `x + 0` MUST NEVER rewrite to `x` (type-check / string / variant unsoundness!)
    for dialect in [EvalDialect::Sql3vl, EvalDialect::Jq2vl, EvalDialect::Sq] {
        let mut arena = ExprArena::new();
        let c = arena.col(ColId(0));
        let z = arena.lit_expr(ScalarValue::Int64(0));
        let add = arena.binary(BinaryOp::Add, c, z);
        let mut g = ScopedAegraph::new(dialect);
        let opt = g.optimize_expr(&mut arena, add);
        assert!(
            matches!(arena.node(opt), Some(ExprNode::Binary(BinaryOp::Add, _, _))),
            "x + 0 must never fold to x under {dialect:?}"
        );
    }

    // 3. `NOT (NOT col)` MUST NOT simplify under Jq2vl / Sq (non-bool truthiness!)
    for dialect in [EvalDialect::Jq2vl, EvalDialect::Sq] {
        let mut arena = ExprArena::new();
        let c = arena.col(ColId(0));
        let n1 = arena.unary(UnaryOp::Not, c);
        let n2 = arena.unary(UnaryOp::Not, n1);
        let mut g = ScopedAegraph::new(dialect);
        let opt = g.optimize_expr(&mut arena, n2);
        assert!(
            matches!(arena.node(opt), Some(ExprNode::Unary(UnaryOp::Not, _))),
            "NOT (NOT x) must be blocked under {dialect:?}"
        );
    }

    // 4. `COALESCE` constant fold blocked under Jq2vl/Sq (never conflated with `//` or `??`)
    for dialect in [EvalDialect::Jq2vl, EvalDialect::Sq] {
        let mut arena = ExprArena::new();
        let l1 = arena.lit_expr(ScalarValue::Bool(false));
        let l2 = arena.lit_expr(ScalarValue::Int64(1));
        let call = arena.call(BuiltinId::Coalesce, &[l1, l2]);
        let mut g = ScopedAegraph::new(dialect);
        let opt = g.optimize_expr(&mut arena, call);
        assert!(
            matches!(
                arena.node(opt),
                Some(ExprNode::Call(BuiltinId::Coalesce, _, _))
            ),
            "Coalesce must not fold across dialects under {dialect:?}"
        );
    }

    // 5. Path fusion & CSE work cleanly in O(n)
    let mut arena = ExprArena::new();
    let c = arena.col(ColId(0));
    let sa = arena.intern_sym("a");
    let sb = arena.intern_sym("b");
    let p1 = arena.path_get(c, &[sa]);
    let p2 = arena.path_get(p1, &[sb]);
    let mut g = ScopedAegraph::new(EvalDialect::Sql3vl);
    let fused = g.optimize_expr(&mut arena, p2);
    assert_eq!(arena.node(fused), Some(ExprNode::PathGet(c, 2, 2)));
    assert_eq!(arena.path(2, 2), &[sa, sb]);
}

fn format_diff_scalar(s: &ScalarValue) -> String {
    match s {
        ScalarValue::Null | ScalarValue::Absent => String::new(),
        ScalarValue::Bool(b) => b.to_string(),
        ScalarValue::Int32(v) => v.to_string(),
        ScalarValue::Int64(v) => v.to_string(),
        ScalarValue::UInt64(v) => v.to_string(),
        ScalarValue::Int128(v) => v.to_string(),
        ScalarValue::Decimal128 { value, scale, .. } => {
            if *scale <= 0 {
                value.to_string()
            } else {
                let sc = *scale as u32;
                let div = 10i128.pow(sc);
                let sign = if *value < 0 { "-" } else { "" };
                let abs = value.unsigned_abs();
                let whole = abs / (div as u128);
                let frac = abs % (div as u128);
                format!("{sign}{whole}.{frac:0>width$}", width = sc as usize)
            }
        }
        ScalarValue::Float64(f) => {
            if f.fract() == 0.0 && f.abs() < 1e15 {
                format!("{:.1}", f)
            } else {
                format!("{:.4}", f)
            }
        }
        ScalarValue::Utf8(v) => v.clone(),
        ScalarValue::Date32(d) => {
            // Format epoch days as YYYY-MM-DD using Howard Hinnant civil-from-days algorithm.
            let z = i64::from(*d) + 719_468;
            let era = z.div_euclid(146_097);
            let doe = (z - era * 146_097) as u64;
            let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
            let y = yoe as i64 + era * 400;
            let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
            let mp = (5 * doy + 2) / 153;
            let day = doy - (153 * mp + 2) / 5 + 1;
            let month = if mp < 10 { mp + 3 } else { mp - 9 };
            let year = y + i64::from(month <= 2);
            format!("{year:04}-{month:02}-{day:02}")
        }
        ScalarValue::Timestamp64 { ticks, unit, .. } => {
            use stury::model::columnar::TimeUnit;
            let secs = match unit {
                TimeUnit::Second => *ticks,
                TimeUnit::Millisecond => ticks.div_euclid(1_000),
                TimeUnit::Microsecond => ticks.div_euclid(1_000_000),
                TimeUnit::Nanosecond => ticks.div_euclid(1_000_000_000),
            };
            let days = secs.div_euclid(86_400) as i32;
            let rem = secs.rem_euclid(86_400);
            let hh = rem / 3600;
            let mm = (rem % 3600) / 60;
            let ss = rem % 60;
            format!(
                "{} {hh:02}:{mm:02}:{ss:02}",
                format_diff_scalar(&ScalarValue::Date32(days))
            )
        }
        other => format!("{other:?}"),
    }
}

fn normalize_diff_cell(raw: &str) -> String {
    let t = raw.trim().trim_matches('"');
    if let Ok(f) = t.parse::<f64>()
        && t.contains('.')
    {
        if f.fract() == 0.0 && f.abs() < 1e15 {
            return format!("{:.1}", f);
        }
        return format!("{:.4}", f);
    }
    t.to_string()
}

#[test]
fn optional_duckdb_differential_check() {
    use stury::model::columnar::TimeUnit;

    let require = std::env::var("STURY_REQUIRE_DUCKDB").as_deref() == Ok("1");
    let setup_sql = "\
        CREATE TABLE orders (id BIGINT, dept VARCHAR, region VARCHAR, amt BIGINT, price DECIMAL(10,2), tax DECIMAL(10,2), dt DATE, ts TIMESTAMP); \
        INSERT INTO orders VALUES \
          (1, 'eng', 'us', 100, 10.50, 1.25, DATE '2025-07-04', TIMESTAMP '2025-07-04 08:30:00'), \
          (2, 'eng', 'eu', 200, 19.50, 1.25, DATE '2025-07-05', TIMESTAMP '2025-07-05 09:45:00'), \
          (3, 'eng', 'us', 200, 30.00, 2.50, DATE '2025-07-06', TIMESTAMP '2025-07-06 10:00:00'), \
          (4, 'ops', 'us', 150, 15.00, 1.50, DATE '2025-07-04', TIMESTAMP '2025-07-04 14:15:00'), \
          (5, 'ops', 'eu', 300, 25.00, 2.50, DATE '2025-07-07', TIMESTAMP '2025-07-07 16:00:00'), \
          (6, 'hr',  'ap',  50,  5.00, 0.50, DATE '2025-07-08', TIMESTAMP '2025-07-08 18:20:00'); \
        CREATE TABLE depts (dept VARCHAR, lead_name VARCHAR); \
        INSERT INTO depts VALUES ('eng', 'ada'), ('ops', 'grace'), ('fin', 'alan');";

    let queries: &[(&str, &str, bool)] = &[
        // (label, sql, order_sensitive)
        (
            "scalar_math_date",
            "SELECT 1 + 2, UPPER('stury'), EXTRACT(YEAR FROM DATE '2025-07-04')",
            true,
        ),
        (
            "case_coalesce_nullif",
            "SELECT id, CASE WHEN amt >= 200 THEN 'hi' ELSE 'lo' END, COALESCE(NULLIF(dept, 'hr'), 'other') FROM orders ORDER BY id",
            true,
        ),
        (
            "inner_join",
            "SELECT o.id, d.lead_name FROM orders o INNER JOIN depts d ON o.dept = d.dept ORDER BY o.id",
            true,
        ),
        (
            "left_join",
            "SELECT o.id, COALESCE(d.lead_name, 'none') FROM orders o LEFT JOIN depts d ON o.dept = d.dept ORDER BY o.id",
            true,
        ),
        (
            "right_join",
            "SELECT COALESCE(o.id, -1), d.lead_name FROM orders o RIGHT JOIN depts d ON o.dept = d.dept ORDER BY d.lead_name, COALESCE(o.id, -1)",
            true,
        ),
        (
            "full_outer_join",
            "SELECT COALESCE(o.id, -1), COALESCE(d.lead_name, 'none') FROM orders o FULL OUTER JOIN depts d ON o.dept = d.dept ORDER BY COALESCE(o.id, -1), COALESCE(d.lead_name, 'none')",
            true,
        ),
        (
            "group_by_agg",
            "SELECT dept, COUNT(*), SUM(amt), MIN(amt), MAX(amt) FROM orders GROUP BY dept ORDER BY dept",
            true,
        ),
        (
            "group_by_having",
            "SELECT dept, SUM(amt) AS s FROM orders GROUP BY dept HAVING SUM(amt) >= 400 ORDER BY dept",
            true,
        ),
        (
            "group_by_rollup",
            "SELECT COALESCE(dept, 'ALL'), COALESCE(region, 'ALL'), SUM(amt) FROM orders GROUP BY ROLLUP(dept, region)",
            false,
        ),
        (
            "group_by_cube",
            "SELECT COALESCE(dept, 'ALL'), COALESCE(region, 'ALL'), COUNT(*) FROM orders GROUP BY CUBE(dept, region)",
            false,
        ),
        (
            "grouping_sets",
            "SELECT COALESCE(dept, 'ALL'), COALESCE(region, 'ALL'), SUM(amt) FROM orders GROUP BY GROUPING SETS((dept), (region), ())",
            false,
        ),
        (
            "win_row_number",
            "SELECT id, ROW_NUMBER() OVER (PARTITION BY dept ORDER BY id) FROM orders ORDER BY id",
            true,
        ),
        (
            "win_rank_dense",
            "SELECT id, RANK() OVER (PARTITION BY dept ORDER BY amt), DENSE_RANK() OVER (PARTITION BY dept ORDER BY amt) FROM orders ORDER BY id",
            true,
        ),
        (
            "win_lag_lead",
            "SELECT id, LAG(amt, 1, 0) OVER (PARTITION BY dept ORDER BY id), LEAD(amt, 1, 999) OVER (PARTITION BY dept ORDER BY id) FROM orders ORDER BY id",
            true,
        ),
        (
            "win_lag_lead_signed_defaults",
            "SELECT id, LAG(amt, 1, -1) OVER (PARTITION BY dept ORDER BY id), LEAD(amt, 1, -1) OVER (PARTITION BY dept ORDER BY id), LEAD(amt, 1, +42) OVER (PARTITION BY dept ORDER BY id) FROM orders ORDER BY id",
            true,
        ),
        (
            "win_running_sum",
            "SELECT id, SUM(amt) OVER (PARTITION BY dept ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) FROM orders ORDER BY id",
            true,
        ),
        (
            "win_part_total",
            "SELECT id, SUM(amt) OVER (PARTITION BY dept) FROM orders ORDER BY id",
            true,
        ),
        (
            "cast_ts_date",
            "SELECT id, CAST(ts AS DATE), CAST(dt AS TIMESTAMP) FROM orders WHERE id <= 3 ORDER BY id",
            true,
        ),
        (
            "strftime_dt_ts",
            "SELECT id, strftime(dt, '%Y-%m-%d'), strftime(ts, '%Y-%m-%d %H:%M:%S') FROM orders WHERE id <= 3 ORDER BY id",
            true,
        ),
        (
            "decimal_add_sub",
            "SELECT id, price + tax, price - tax FROM orders ORDER BY id",
            true,
        ),
        (
            "decimal_mul_div_mod",
            "SELECT id, price * tax, price / tax, price % tax, price * 2, price / 2 FROM orders ORDER BY id",
            true,
        ),
        (
            "decimal_filter_sum",
            "SELECT dept, SUM(price) FROM orders WHERE price + tax > 20 GROUP BY dept ORDER BY dept",
            true,
        ),
        (
            "cte_single",
            "WITH big AS (SELECT id, dept, amt FROM orders WHERE amt >= 150) SELECT dept, SUM(amt) FROM big GROUP BY dept ORDER BY dept",
            true,
        ),
        (
            "cte_chained",
            "WITH a AS (SELECT dept, SUM(amt) AS s FROM orders GROUP BY dept), b AS (SELECT dept, s FROM a WHERE s >= 450) SELECT dept, s FROM b ORDER BY dept",
            true,
        ),
        (
            "corr_exists",
            "SELECT d.dept FROM depts d WHERE EXISTS (SELECT 1 FROM orders o WHERE o.dept = d.dept AND o.amt >= 200) ORDER BY d.dept",
            true,
        ),
        (
            "corr_scalar_subq",
            "SELECT o.id FROM orders o WHERE o.amt > (SELECT AVG(o2.amt) FROM orders o2 WHERE o2.dept = o.dept) ORDER BY o.id",
            true,
        ),
        (
            "union_distinct",
            "SELECT dept FROM orders UNION SELECT dept FROM depts ORDER BY dept",
            true,
        ),
        (
            "union_all",
            "SELECT dept FROM depts UNION ALL SELECT dept FROM depts ORDER BY dept",
            true,
        ),
        (
            "intersect_op",
            "SELECT dept FROM orders INTERSECT SELECT dept FROM depts ORDER BY dept",
            true,
        ),
        (
            "except_op",
            "SELECT dept FROM depts EXCEPT SELECT dept FROM orders ORDER BY dept",
            true,
        ),
        (
            "unnest_list",
            "SELECT x FROM UNNEST([10, 20, 30]) AS u(x) ORDER BY x",
            true,
        ),
    ];

    // Batch all 29 queries into ONE single DuckDB CLI invocation!
    let mut script = String::from(setup_sql);
    for (idx, (_, sql, _)) in queries.iter().enumerate() {
        script.push_str(&format!("\nSELECT '__Q_{idx}__';\n{sql};"));
    }
    let output = match std::process::Command::new("duckdb")
        .args(["-csv", "-noheader", "-c", &script])
        .output()
    {
        Ok(o) => o,
        Err(e) => {
            if require {
                panic!("STURY_REQUIRE_DUCKDB=1 set but failed to run duckdb: {e}");
            }
            return;
        }
    };
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        panic!("duckdb exited with {}: {stderr}", output.status);
    }

    // Parse DuckDB batched output split by `__Q_{idx}__` sentinel lines.
    let stdout = String::from_utf8_lossy(&output.stdout);
    let mut duck_results: Vec<Vec<Vec<String>>> = vec![Vec::new(); queries.len()];
    let mut cur_q: Option<usize> = None;
    for line in stdout.lines() {
        let trimmed = line.trim();
        if let Some(rest) = trimmed
            .strip_prefix("__Q_")
            .and_then(|s| s.strip_suffix("__"))
            && let Ok(idx) = rest.parse::<usize>()
        {
            cur_q = Some(idx);
            continue;
        }
        if let Some(idx) = cur_q
            && !trimmed.is_empty()
        {
            duck_results[idx].push(trimmed.split(',').map(normalize_diff_cell).collect());
        }
    }

    // Build identical in-memory stury tables.
    let dec10_2 = LogicalType::Decimal {
        precision: 10,
        scale: 2,
    };
    let ts_us = LogicalType::Timestamp64 {
        unit: TimeUnit::Microsecond,
        tz_id: 0,
    };
    // 2025-07-04 is 20273 days since 1970-01-01.
    let d_jul4 = 20_273i32;
    let ts = |day_off: i64, h: i64, m: i64| -> ScalarValue {
        let secs = (i64::from(d_jul4) + day_off) * 86_400 + h * 3600 + m * 60;
        ScalarValue::Timestamp64 {
            ticks: secs * 1_000_000,
            unit: TimeUnit::Microsecond,
            tz_id: 0,
        }
    };
    let dec = |v: i128| ScalarValue::Decimal128 {
        value: v,
        precision: 10,
        scale: 2,
    };
    let orders_src = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([
                ("id", LogicalType::Int64),
                ("dept", LogicalType::Utf8),
                ("region", LogicalType::Utf8),
                ("amt", LogicalType::Int64),
                ("price", dec10_2.clone()),
                ("tax", dec10_2),
                ("dt", LogicalType::Date32),
                ("ts", ts_us),
            ]),
            &[
                vec![
                    ScalarValue::Int64(1),
                    ScalarValue::Utf8("eng".into()),
                    ScalarValue::Utf8("us".into()),
                    ScalarValue::Int64(100),
                    dec(1050),
                    dec(125),
                    ScalarValue::Date32(d_jul4),
                    ts(0, 8, 30),
                ],
                vec![
                    ScalarValue::Int64(2),
                    ScalarValue::Utf8("eng".into()),
                    ScalarValue::Utf8("eu".into()),
                    ScalarValue::Int64(200),
                    dec(1950),
                    dec(125),
                    ScalarValue::Date32(d_jul4 + 1),
                    ts(1, 9, 45),
                ],
                vec![
                    ScalarValue::Int64(3),
                    ScalarValue::Utf8("eng".into()),
                    ScalarValue::Utf8("us".into()),
                    ScalarValue::Int64(200),
                    dec(3000),
                    dec(250),
                    ScalarValue::Date32(d_jul4 + 2),
                    ts(2, 10, 0),
                ],
                vec![
                    ScalarValue::Int64(4),
                    ScalarValue::Utf8("ops".into()),
                    ScalarValue::Utf8("us".into()),
                    ScalarValue::Int64(150),
                    dec(1500),
                    dec(150),
                    ScalarValue::Date32(d_jul4),
                    ts(0, 14, 15),
                ],
                vec![
                    ScalarValue::Int64(5),
                    ScalarValue::Utf8("ops".into()),
                    ScalarValue::Utf8("eu".into()),
                    ScalarValue::Int64(300),
                    dec(2500),
                    dec(250),
                    ScalarValue::Date32(d_jul4 + 3),
                    ts(3, 16, 0),
                ],
                vec![
                    ScalarValue::Int64(6),
                    ScalarValue::Utf8("hr".into()),
                    ScalarValue::Utf8("ap".into()),
                    ScalarValue::Int64(50),
                    dec(500),
                    dec(50),
                    ScalarValue::Date32(d_jul4 + 4),
                    ts(4, 18, 20),
                ],
            ],
        )
        .unwrap(),
    );
    let depts_src = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([
                ("dept", LogicalType::Utf8),
                ("lead_name", LogicalType::Utf8),
            ]),
            &[
                vec![
                    ScalarValue::Utf8("eng".into()),
                    ScalarValue::Utf8("ada".into()),
                ],
                vec![
                    ScalarValue::Utf8("ops".into()),
                    ScalarValue::Utf8("grace".into()),
                ],
                vec![
                    ScalarValue::Utf8("fin".into()),
                    ScalarValue::Utf8("alan".into()),
                ],
            ],
        )
        .unwrap(),
    );
    let eng = QueryEngine::new()
        .with_table("orders", orders_src)
        .with_table("depts", depts_src);

    for (idx, &(label, sql, ordered)) in queries.iter().enumerate() {
        let res = eng
            .query_sql_serial(sql)
            .unwrap_or_else(|e| panic!("stury SQL failed on [{label}] `{sql}`: {e:?}"));
        let mut stury_rows: Vec<Vec<String>> = res
            .rows()
            .iter()
            .map(|r| {
                r.iter()
                    .map(|c| normalize_diff_cell(&format_diff_scalar(c)))
                    .collect()
            })
            .collect();
        let mut duck_rows = duck_results[idx].clone();
        if !ordered {
            stury_rows.sort();
            duck_rows.sort();
        }
        assert_eq!(
            stury_rows, duck_rows,
            "DuckDB differential mismatch on [{label}]:\nSQL: {sql}"
        );
    }

    // Also verify cost-based dynamic filter optimizer runs cleanly via optimize_plan.
    let plan = eng.compile_sql("SELECT 1").unwrap();
    let reopt = optimize_plan(plan.logical_plan, &OptimizerConfig::default()).unwrap();
    assert!(reopt.plan.root().is_some());
    let _ = ColumnDef::new("x", LogicalType::Int64);
}

#[test]
fn unnest_set_ops_distinct_on_intervals_and_embed_registry() {
    let eng = sample_sales_engine();

    // 1. UNNEST WITH ORDINALITY
    let u = eng
        .query_sql_serial("SELECT v, ord FROM UNNEST([10, 20, 30]) WITH ORDINALITY AS t(v, ord)")
        .unwrap();
    assert_eq!(
        u.rows(),
        vec![
            vec![ScalarValue::Int64(10), ScalarValue::Int64(1)],
            vec![ScalarValue::Int64(20), ScalarValue::Int64(2)],
            vec![ScalarValue::Int64(30), ScalarValue::Int64(3)],
        ]
    );

    // 2. UNION, INTERSECT, EXCEPT
    let set_r = eng
        .query_sql_serial(
            "(SELECT id FROM sales WHERE id <= 3 UNION SELECT id FROM sales WHERE id = 2) \
             EXCEPT SELECT id FROM sales WHERE id = 1 ORDER BY id",
        )
        .unwrap();
    assert_eq!(
        set_r.rows(),
        vec![vec![ScalarValue::Int64(2)], vec![ScalarValue::Int64(3)]]
    );

    let inter = eng
        .query_sql_serial(
            "SELECT id FROM sales WHERE id <= 3 INTERSECT SELECT id FROM sales WHERE id >= 2 ORDER BY id",
        )
        .unwrap();
    assert_eq!(
        inter.rows(),
        vec![vec![ScalarValue::Int64(2)], vec![ScalarValue::Int64(3)]]
    );

    // 3. DISTINCT ON
    let don = eng
        .query_sql_serial("SELECT DISTINCT ON (dept) dept, id FROM sales ORDER BY dept, id")
        .unwrap();
    assert_eq!(don.row_count(), 3);

    // 4. DATE + INTERVAL arithmetic
    let iv = eng
        .query_sql_serial("SELECT STRFTIME(DATE '2025-01-25' + INTERVAL '10 days', '%Y-%m-%d')")
        .unwrap();
    assert_eq!(
        iv.rows(),
        vec![vec![ScalarValue::Utf8("2025-02-04".into())]]
    );

    // 5. Built-in `~jsonpath{...}` embed registered on EmbedRegistry
    let emb = eng.query_sql_serial("SELECT * FROM ~jsonpath{$}").unwrap();
    assert_eq!(emb.row_count(), 1);
}

#[test]
fn decorrelation_correlated_in_wrapped_agg_limit_window_values_and_joins() {
    let eng = sample_sales_engine();

    // Correlated IN / NOT IN with aggregate (DelimJoin.delim_cols separate from spec.left_keys).
    let a = BatchTableSource::from_rows(
        TableSchema::from_pairs([("k", LogicalType::Int64), ("x", LogicalType::Int64)]),
        &[
            vec![ScalarValue::Int64(1), ScalarValue::Int64(10)],
            vec![ScalarValue::Int64(2), ScalarValue::Int64(20)],
        ],
    )
    .unwrap();
    let b = BatchTableSource::from_rows(
        TableSchema::from_pairs([("k", LogicalType::Int64), ("v", LogicalType::Int64)]),
        &[
            vec![ScalarValue::Int64(1), ScalarValue::Int64(4)],
            vec![ScalarValue::Int64(1), ScalarValue::Int64(6)],
            vec![ScalarValue::Int64(2), ScalarValue::Int64(99)],
        ],
    )
    .unwrap();
    let ab_eng = QueryEngine::new()
        .with_table("a", Arc::new(a))
        .with_table("b", Arc::new(b));
    let in_res = ab_eng
        .query_sql_serial("SELECT a.x FROM a WHERE a.x IN (SELECT SUM(b.v) FROM b WHERE b.k = a.k)")
        .unwrap();
    assert_eq!(in_res.rows(), vec![vec![ScalarValue::Int64(10)]]);
    let not_in_res = ab_eng
        .query_sql_serial(
            "SELECT a.x FROM a WHERE a.x NOT IN (SELECT SUM(b.v) FROM b WHERE b.k = a.k)",
        )
        .unwrap();
    assert_eq!(not_in_res.rows(), vec![vec![ScalarValue::Int64(20)]]);

    // Correlated scalar subquery with wrapped ungrouped aggregates (`COUNT(*) + 1`, `COALESCE(SUM(x), 0)`).
    let wrapped_cnt = eng
        .query_sql_serial(
            "SELECT d.dept, (SELECT COUNT(*) + 1 FROM sales s WHERE s.dept = d.dept) AS n \
             FROM depts d ORDER BY d.dept",
        )
        .unwrap();
    assert_eq!(
        wrapped_cnt.rows(),
        vec![
            vec![ScalarValue::Utf8("eng".into()), ScalarValue::Int64(3)],
            vec![ScalarValue::Utf8("hr".into()), ScalarValue::Int64(1)],
            vec![ScalarValue::Utf8("sales".into()), ScalarValue::Int64(3)],
        ]
    );
    let wrapped_sum = eng
        .query_sql_serial(
            "SELECT d.dept, (SELECT COALESCE(SUM(s.amount), 0) FROM sales s WHERE s.dept = d.dept) AS tot \
             FROM depts d ORDER BY d.dept",
        )
        .unwrap();
    let dec = |v: i128| ScalarValue::Decimal128 {
        value: v,
        precision: 38,
        scale: 0,
    };
    assert_eq!(
        wrapped_sum.rows(),
        vec![
            vec![ScalarValue::Utf8("eng".into()), dec(300)],
            vec![ScalarValue::Utf8("hr".into()), dec(0)],
            vec![ScalarValue::Utf8("sales".into()), dec(200)],
        ]
    );

    // Correlated ORDER BY ... LIMIT 1 (TopK) and LIMIT 1 OFFSET 1 (Limit over Sort).
    let corr_topk = eng
        .query_sql_serial(
            "SELECT d.dept, \
             (SELECT s.amount FROM sales s WHERE s.dept = d.dept ORDER BY s.amount DESC LIMIT 1) AS top1 \
             FROM depts d ORDER BY d.dept",
        )
        .unwrap();
    assert_eq!(
        corr_topk.rows(),
        vec![
            vec![ScalarValue::Utf8("eng".into()), ScalarValue::Int64(200)],
            vec![ScalarValue::Utf8("hr".into()), ScalarValue::Null],
            vec![ScalarValue::Utf8("sales".into()), ScalarValue::Int64(150)],
        ]
    );
    let corr_off = eng
        .query_sql_serial(
            "SELECT d.dept, \
             (SELECT s.amount FROM sales s WHERE s.dept = d.dept ORDER BY s.amount DESC LIMIT 1 OFFSET 1) AS top2 \
             FROM depts d ORDER BY d.dept",
        )
        .unwrap();
    assert_eq!(
        corr_off.rows(),
        vec![
            vec![ScalarValue::Utf8("eng".into()), ScalarValue::Int64(100)],
            vec![ScalarValue::Utf8("hr".into()), ScalarValue::Null],
            vec![ScalarValue::Utf8("sales".into()), ScalarValue::Int64(50)],
        ]
    );

    // Correlated Window inside subquery.
    let corr_win = eng
        .query_sql_serial(
            "SELECT d.dept, \
             (SELECT MAX(t.rn) FROM (SELECT ROW_NUMBER() OVER (ORDER BY s.amount) AS rn FROM sales s WHERE s.dept = d.dept) t) AS max_rn \
             FROM depts d ORDER BY d.dept",
        )
        .unwrap();
    assert_eq!(
        corr_win.rows(),
        vec![
            vec![ScalarValue::Utf8("eng".into()), ScalarValue::Int64(2)],
            vec![ScalarValue::Utf8("hr".into()), ScalarValue::Null],
            vec![ScalarValue::Utf8("sales".into()), ScalarValue::Int64(2)],
        ]
    );

    // Correlated VALUES inside subquery.
    let corr_vals = eng
        .query_sql_serial(
            "SELECT d.dept, (SELECT v FROM (VALUES (d.budget + 1)) t(v)) AS b1 \
             FROM depts d ORDER BY d.dept",
        )
        .unwrap();
    assert_eq!(
        corr_vals.rows(),
        vec![
            vec![ScalarValue::Utf8("eng".into()), ScalarValue::Int64(501)],
            vec![ScalarValue::Utf8("hr".into()), ScalarValue::Int64(101)],
            vec![ScalarValue::Utf8("sales".into()), ScalarValue::Int64(251)],
        ]
    );

    // Nested correlated subquery referencing outer scope two levels up.
    let nested = eng
        .query_sql_serial(
            "SELECT d.dept FROM depts d \
             WHERE EXISTS ( \
               SELECT 1 FROM sales s WHERE s.dept = d.dept \
               AND EXISTS (SELECT 1 FROM depts d2 WHERE d2.dept = d.dept AND d2.budget > s.amount) \
             ) ORDER BY d.dept",
        )
        .unwrap();
    assert_eq!(
        nested.rows(),
        vec![
            vec![ScalarValue::Utf8("eng".into())],
            vec![ScalarValue::Utf8("sales".into())],
        ]
    );

    // HashJoin inside correlated subquery preserves NULL != NULL semantics on original equi-keys.
    let null_t = BatchTableSource::from_rows(
        TableSchema::from_pairs([("grp", LogicalType::Int64), ("k", LogicalType::Int64)]),
        &[
            vec![ScalarValue::Int64(1), ScalarValue::Null],
            vec![ScalarValue::Int64(1), ScalarValue::Int64(7)],
        ],
    )
    .unwrap();
    let null_eng = QueryEngine::new()
        .with_table("t1", Arc::new(null_t.clone()))
        .with_table("t2", Arc::new(null_t));
    let join_res = null_eng
        .query_sql_serial(
            "SELECT o.grp, \
             (SELECT COUNT(*) FROM t1 l JOIN t2 r ON l.k = r.k WHERE l.grp = o.grp AND r.grp = o.grp) AS cnt \
             FROM (VALUES (1)) o(grp)",
        )
        .unwrap();
    // Only k=7 matches (1 match), NULL = NULL must NOT match!
    assert_eq!(
        join_res.rows(),
        vec![vec![ScalarValue::Int64(1), ScalarValue::Int64(1)]]
    );

    // Surviving OuterCol with no enclosing DependentJoin must return Err, never silently wipe to Null.
    let mut bad_plan = stury::ir::PlanArena::new();
    let one = bad_plan.exprs_mut().lit_expr(ScalarValue::Int64(1));
    let vals = bad_plan.add_named_node(
        EvalDialect::Sql3vl,
        PlanOp::Values {
            rows: vec![vec![one]],
        },
        vec![LogicalType::Int64],
        vec!["x".into()],
    );
    let oc = bad_plan.exprs_mut().outer_col(0, ColId(0));
    bad_plan.add_named_node(
        EvalDialect::Sql3vl,
        PlanOp::Project {
            input: vals,
            exprs: vec![oc],
        },
        vec![LogicalType::Int64],
        vec!["bad".into()],
    );
    assert!(
        stury::engine::opt::decorrelate_plan(&mut bad_plan).is_err(),
        "live OuterCol must error instead of silently turning into Null"
    );
}

#[test]
fn aggregation_having_structural_keys_and_distinct_aggregates() {
    let eng = sample_sales_engine();

    // HAVING with aggregate call AND HAVING with SELECT alias.
    let hav1 = eng
        .query_sql_serial(
            "SELECT dept, COUNT(*) FROM sales GROUP BY dept HAVING COUNT(*) > 1 ORDER BY dept",
        )
        .unwrap();
    assert_eq!(
        hav1.rows(),
        vec![
            vec![ScalarValue::Utf8("eng".into()), ScalarValue::Int64(2)],
            vec![ScalarValue::Utf8("sales".into()), ScalarValue::Int64(2)],
        ]
    );
    let hav2 = eng
        .query_sql_serial(
            "SELECT dept, COUNT(*) AS cnt FROM sales GROUP BY dept HAVING cnt > 1 ORDER BY dept",
        )
        .unwrap();
    assert_eq!(hav2.rows(), hav1.rows());

    // Structural GROUP BY expressions (`a + 1, b + 2`) and structural agg deduplication (`FILTER`, qualifiers).
    let struct_gb = eng
        .query_sql_serial(
            "SELECT id + 1 AS g1, amount + 2 AS g2, \
             SUM(id + 1) AS s1, SUM(amount + 2) AS s2 \
             FROM sales WHERE id <= 2 GROUP BY id + 1, amount + 2 ORDER BY g1",
        )
        .unwrap();
    let dec = |v: i128| ScalarValue::Decimal128 {
        value: v,
        precision: 38,
        scale: 0,
    };
    assert_eq!(
        struct_gb.rows(),
        vec![
            vec![
                ScalarValue::Int64(2),
                ScalarValue::Int64(102),
                dec(2),
                dec(102),
            ],
            vec![
                ScalarValue::Int64(3),
                ScalarValue::Int64(202),
                dec(3),
                dec(202),
            ],
        ]
    );

    // Distinct FILTER predicates on COUNT(*) must never collide.
    let flt = eng
        .query_sql_serial(
            "SELECT COUNT(*) FILTER (WHERE amount > 100) AS hi, \
                    COUNT(*) FILTER (WHERE amount <= 100) AS lo FROM sales",
        )
        .unwrap();
    assert_eq!(
        flt.rows(),
        vec![vec![ScalarValue::Int64(3), ScalarValue::Int64(2)]]
    );

    // Qualified aggregates on same column name across joined tables must never collide.
    let qual = eng
        .query_sql_serial(
            "SELECT SUM(s.amount), SUM(d.budget) FROM sales s JOIN depts d ON s.dept = d.dept",
        )
        .unwrap();
    assert_eq!(qual.rows(), vec![vec![dec(500), dec(1500)]]);

    // Ungrouped expression `id + 100` must not collide with `GROUP BY id + 1`.
    assert!(
        eng.compile_sql("SELECT id + 100 FROM sales GROUP BY id + 1")
            .is_err()
    );

    // COUNT(DISTINCT), SUM(DISTINCT), AVG(DISTINCT) both ungrouped and grouped.
    let cd = eng
        .query_sql_serial("SELECT COUNT(DISTINCT dept) FROM sales")
        .unwrap();
    assert_eq!(cd.rows(), vec![vec![ScalarValue::Int64(3)]]);

    let dup_tbl = BatchTableSource::from_rows(
        TableSchema::from_pairs([("g", LogicalType::Utf8), ("v", LogicalType::Int64)]),
        &[
            vec![ScalarValue::Utf8("a".into()), ScalarValue::Int64(10)],
            vec![ScalarValue::Utf8("a".into()), ScalarValue::Int64(10)],
            vec![ScalarValue::Utf8("a".into()), ScalarValue::Int64(20)],
            vec![ScalarValue::Utf8("a".into()), ScalarValue::Null],
            vec![ScalarValue::Utf8("b".into()), ScalarValue::Int64(5)],
            vec![ScalarValue::Utf8("b".into()), ScalarValue::Int64(5)],
        ],
    )
    .unwrap();
    let dup_eng = QueryEngine::new().with_table("t", Arc::new(dup_tbl));
    let dist_res = dup_eng
        .query_sql_serial(
            "SELECT g, COUNT(DISTINCT v), SUM(DISTINCT v), AVG(DISTINCT v) \
             FROM t GROUP BY g ORDER BY g",
        )
        .unwrap();
    assert_eq!(
        dist_res.rows(),
        vec![
            vec![
                ScalarValue::Utf8("a".into()),
                ScalarValue::Int64(2),
                dec(30),
                ScalarValue::Float64(15.0),
            ],
            vec![
                ScalarValue::Utf8("b".into()),
                ScalarValue::Int64(1),
                dec(5),
                ScalarValue::Float64(5.0),
            ],
        ]
    );
}

#[test]
fn set_ops_coercion_precedence_paren_limit_and_typed_scalars() {
    let eng = sample_sales_engine();

    // UNION ALL NULL + Int64 and Int64 + Float64 coercion.
    let u1 = eng
        .query_sql_serial("SELECT NULL UNION ALL SELECT 1")
        .unwrap();
    assert_eq!(
        u1.rows(),
        vec![vec![ScalarValue::Null], vec![ScalarValue::Int64(1)]]
    );
    let u2 = eng
        .query_sql_serial("SELECT 1 UNION ALL SELECT 1.5")
        .unwrap();
    assert_eq!(
        u2.rows(),
        vec![
            vec![ScalarValue::Float64(1.0)],
            vec![ScalarValue::Float64(1.5)],
        ]
    );
    assert!(eng.compile_sql("SELECT 'abc' UNION ALL SELECT 1").is_err());

    // INTERSECT has higher precedence than UNION.
    let prec = eng
        .query_sql_serial("SELECT 1 UNION SELECT 2 INTERSECT SELECT 3")
        .unwrap();
    assert_eq!(prec.rows(), vec![vec![ScalarValue::Int64(1)]]);

    // Parenthesized right-side ORDER BY / LIMIT is not stolen by enclosing UNION.
    let paren = eng
        .query_sql_serial(
            "(SELECT id FROM sales ORDER BY id DESC LIMIT 1) \
             UNION ALL \
             (SELECT id FROM sales ORDER BY id ASC LIMIT 1)",
        )
        .unwrap();
    assert_eq!(
        paren.rows(),
        vec![vec![ScalarValue::Int64(5)], vec![ScalarValue::Int64(1)]]
    );

    // Decimal rescaling and Date32 -> Timestamp64 conversion in VALUES / CASE / IS DISTINCT FROM.
    let dec_vals = eng
        .query_sql_serial("SELECT * FROM (VALUES (CAST(1.25 AS DECIMAL(10, 2))), (2)) t(v)")
        .unwrap();
    assert_eq!(
        dec_vals.rows(),
        vec![
            vec![ScalarValue::Decimal128 {
                value: 125,
                precision: 38,
                scale: 2,
            }],
            vec![ScalarValue::Decimal128 {
                value: 200,
                precision: 38,
                scale: 2,
            }],
        ]
    );
    let ts_vals = eng
        .query_sql_serial(
            "SELECT STRFTIME(v, '%Y-%m-%d %H:%M:%S') FROM \
             (VALUES (DATE '2025-01-02'), (TIMESTAMP '2025-01-03 12:30:00')) t(v)",
        )
        .unwrap();
    assert_eq!(
        ts_vals.rows(),
        vec![
            vec![ScalarValue::Utf8("2025-01-02 00:00:00".into())],
            vec![ScalarValue::Utf8("2025-01-03 12:30:00".into())],
        ]
    );
    let case_dec = eng
        .query_sql_serial(
            "SELECT CASE WHEN TRUE THEN CAST(12.34 AS DECIMAL(10, 2)) ELSE CAST(0.00 AS DECIMAL(10, 2)) END, \
             CAST(1.50 AS DECIMAL(10, 2)) IS NOT DISTINCT FROM CAST(1.5 AS DECIMAL(10, 1))",
        )
        .unwrap();
    assert_eq!(
        case_dec.rows(),
        vec![vec![
            ScalarValue::Decimal128 {
                value: 1234,
                precision: 10,
                scale: 2,
            },
            ScalarValue::Bool(true),
        ]]
    );

    // UNPIVOT uses unified value type across Int64 + Float64 columns.
    let mix = BatchTableSource::from_rows(
        TableSchema::from_pairs([
            ("k", LogicalType::Utf8),
            ("a", LogicalType::Int64),
            ("b", LogicalType::Float64),
        ]),
        &[vec![
            ScalarValue::Utf8("r1".into()),
            ScalarValue::Int64(1),
            ScalarValue::Float64(2.5),
        ]],
    )
    .unwrap();
    let mix_eng = QueryEngine::new().with_table("m", Arc::new(mix));
    let unp = mix_eng
        .query_sql_serial("UNPIVOT m ON a, b INTO NAME col VALUE val")
        .unwrap();
    assert_eq!(
        unp.rows(),
        vec![
            vec![
                ScalarValue::Utf8("r1".into()),
                ScalarValue::Utf8("a".into()),
                ScalarValue::Float64(1.0),
            ],
            vec![
                ScalarValue::Utf8("r1".into()),
                ScalarValue::Utf8("b".into()),
                ScalarValue::Float64(2.5),
            ],
        ]
    );
}

#[test]
fn parser_binder_guards_order_by_ambiguity_arrays_intervals_and_concat() {
    let eng = sample_sales_engine();

    // 0-argument window functions return semantic error instead of panicking.
    for q in [
        "SELECT SUM() OVER () FROM sales",
        "SELECT COUNT() OVER () FROM sales",
        "SELECT LAG() OVER () FROM sales",
    ] {
        assert!(eng.compile_sql(q).is_err(), "expected error for {q}");
    }

    // Deeply nested PIVOT / UNPIVOT returns Depth error without stack overflow.
    let deep_pivot = "PIVOT ".repeat(50_000);
    let err = eng.compile_sql(&deep_pivot).unwrap_err();
    assert!(err.to_string().contains("depth"), "got: {err}");
    let deep_unpivot = "UNPIVOT ".repeat(50_000);
    let err2 = eng.compile_sql(&deep_unpivot).unwrap_err();
    assert!(err2.to_string().contains("depth"), "got: {err2}");

    // Multiple hidden ORDER BY columns preserve independent sort keys.
    let multi_ord = eng
        .query_sql_serial("SELECT id FROM sales ORDER BY dept ASC, amount DESC")
        .unwrap();
    assert_eq!(
        multi_ord.rows(),
        vec![
            vec![ScalarValue::Int64(2)], // eng, 200
            vec![ScalarValue::Int64(1)], // eng, 100
            vec![ScalarValue::Int64(5)], // ops, 300
            vec![ScalarValue::Int64(3)], // sales, 150
            vec![ScalarValue::Int64(4)], // sales, 50
        ]
    );

    // SELECT DISTINCT rejects non-SELECT ORDER BY; out-of-range positional ORDER BY errors.
    assert!(
        eng.compile_sql("SELECT DISTINCT dept FROM sales ORDER BY amount")
            .is_err()
    );
    assert!(
        eng.compile_sql("SELECT dept FROM sales ORDER BY 100")
            .is_err()
    );

    // Ambiguous column reference returns semantic error.
    let amb = eng
        .compile_sql("SELECT dept FROM sales JOIN depts ON sales.dept = depts.dept")
        .unwrap_err();
    assert!(amb.to_string().contains("ambiguous"), "got: {amb}");

    // ARRAY[...] and nested [[...]] and -9223372036854775808 (i64::MIN).
    let arr = eng
        .query_sql_serial("SELECT ARRAY[1, 2, 3], [[1, 2], [3, 4]], -9223372036854775808")
        .unwrap();
    assert_eq!(
        arr.rows(),
        vec![vec![
            ScalarValue::List(vec![
                ScalarValue::Int64(1),
                ScalarValue::Int64(2),
                ScalarValue::Int64(3),
            ]),
            ScalarValue::List(vec![
                ScalarValue::List(vec![ScalarValue::Int64(1), ScalarValue::Int64(2)]),
                ScalarValue::List(vec![ScalarValue::Int64(3), ScalarValue::Int64(4)]),
            ]),
            ScalarValue::Int64(i64::MIN),
        ]]
    );

    // Empty and odd-token INTERVAL strings rejected.
    assert!(
        eng.compile_sql("SELECT DATE '2025-01-01' + INTERVAL ''")
            .is_err()
    );
    assert!(
        eng.compile_sql("SELECT DATE '2025-01-01' + INTERVAL '1 day extra'")
            .is_err()
    );

    // Linear `||` concat chain (40 chained concats) + NULL propagation.
    let chain = (0..40).map(|_| "'a'").collect::<Vec<_>>().join(" || ");
    let cat_res = eng
        .query_sql_serial(&format!("SELECT {chain}, 'a' || NULL || 'b'"))
        .unwrap();
    assert_eq!(
        cat_res.rows(),
        vec![vec![ScalarValue::Utf8("a".repeat(40)), ScalarValue::Null,]]
    );
}

#[test]
fn optimizer_short_circuit_pruning_pivot_distinct_on_qualify_unnest_and_strict_types() {
    let eng = sample_sales_engine();

    // Short-circuit `x <> 0 AND 10 / x > 2` preserved by aegraph.
    let zt = BatchTableSource::from_rows(
        TableSchema::from_pairs([("id", LogicalType::Int64), ("x", LogicalType::Int64)]),
        &[
            vec![ScalarValue::Int64(1), ScalarValue::Int64(0)],
            vec![ScalarValue::Int64(2), ScalarValue::Int64(2)],
            vec![ScalarValue::Int64(3), ScalarValue::Int64(10)],
        ],
    )
    .unwrap();
    let z_eng = QueryEngine::new().with_table("z", Arc::new(zt));
    let sc = z_eng
        .query_sql_serial("SELECT id FROM z WHERE x <> 0 AND 10 / x > 2")
        .unwrap();
    assert_eq!(sc.rows(), vec![vec![ScalarValue::Int64(2)]]);

    // Jq2vl Mul is non-commutative in aegraph.
    let mut arena = ExprArena::new();
    let c0 = arena.col(ColId(0));
    let c1 = arena.col(ColId(1));
    let m1 = arena.binary(BinaryOp::Mul, c1, c0);
    let mut g = ScopedAegraph::new(EvalDialect::Jq2vl);
    let m_opt = g.optimize_expr(&mut arena, m1);
    assert_eq!(
        arena.node(m_opt),
        Some(ExprNode::Binary(BinaryOp::Mul, c1, c0))
    );

    // Scan column pruning actually sets Scan.projection and increments stats.scans_pruned.
    let pruned = eng.compile_sql("SELECT dept FROM sales").unwrap();
    assert!(pruned.optimized.stats.scans_pruned >= 1);
    assert!(pruned.optimized.plan.nodes().iter().any(|n| matches!(
        &n.op,
        PlanOp::Scan {
            projection: Some(p),
            ..
        } if p.len() == 1
    )));
    assert_eq!(
        eng.query_sql_serial("SELECT dept FROM sales")
            .unwrap()
            .row_count(),
        5
    );

    // PIVOT with NULL key and COUNT(*) default 0 (static and dynamic).
    let p_tbl = BatchTableSource::from_rows(
        TableSchema::from_pairs([
            ("g", LogicalType::Utf8),
            ("k", LogicalType::Utf8),
            ("v", LogicalType::Int64),
        ]),
        &[
            vec![
                ScalarValue::Utf8("r1".into()),
                ScalarValue::Utf8("a".into()),
                ScalarValue::Int64(10),
            ],
            vec![
                ScalarValue::Utf8("r1".into()),
                ScalarValue::Null,
                ScalarValue::Int64(5),
            ],
            vec![
                ScalarValue::Utf8("r2".into()),
                ScalarValue::Utf8("b".into()),
                ScalarValue::Int64(7),
            ],
        ],
    )
    .unwrap();
    let p_eng = QueryEngine::new().with_table("p", Arc::new(p_tbl));
    let spiv = p_eng
        .query_sql_serial("PIVOT p ON k IN ('a', NULL) USING COUNT(*) GROUP BY g")
        .unwrap();
    assert_eq!(spiv.row_count(), 2);
    let r1 = spiv
        .rows()
        .into_iter()
        .find(|r| r[0] == ScalarValue::Utf8("r1".into()))
        .unwrap();
    assert_eq!(r1[1], ScalarValue::Int64(1));
    assert_eq!(r1[2], ScalarValue::Int64(1));
    let dpiv = p_eng
        .query_sql_serial("PIVOT p ON k USING COUNT(*) GROUP BY g")
        .unwrap();
    let dr2 = dpiv
        .rows()
        .into_iter()
        .find(|r| r[0] == ScalarValue::Utf8("r2".into()))
        .unwrap();
    // Dynamic pivot missing COUNT cell must be 0, not NULL!
    assert_eq!(dr2[1], ScalarValue::Int64(0));
    assert_eq!(dr2[2], ScalarValue::Int64(1));

    // DISTINCT ON sorts BEFORE deduplicating and supports non-column expressions.
    let don = eng
        .query_sql_serial(
            "SELECT DISTINCT ON (dept) dept, amount FROM sales ORDER BY dept ASC, amount DESC",
        )
        .unwrap();
    assert_eq!(
        don.rows(),
        vec![
            vec![ScalarValue::Utf8("eng".into()), ScalarValue::Int64(200)],
            vec![ScalarValue::Utf8("ops".into()), ScalarValue::Int64(300)],
            vec![ScalarValue::Utf8("sales".into()), ScalarValue::Int64(150)],
        ]
    );
    let don_expr = eng
        .query_sql_serial(
            "SELECT DISTINCT ON (UPPER(dept)) dept, amount FROM sales ORDER BY UPPER(dept) ASC, amount DESC",
        )
        .unwrap();
    assert_eq!(don_expr.rows(), don.rows());

    // QUALIFY resolves SELECT aliases.
    let q_alias = eng
        .query_sql_serial(
            "SELECT id, ROW_NUMBER() OVER (PARTITION BY dept ORDER BY amount DESC) AS rn \
             FROM sales QUALIFY rn = 1 ORDER BY id",
        )
        .unwrap();
    assert_eq!(
        q_alias.rows(),
        vec![
            vec![ScalarValue::Int64(2), ScalarValue::Int64(1)],
            vec![ScalarValue::Int64(3), ScalarValue::Int64(1)],
            vec![ScalarValue::Int64(5), ScalarValue::Int64(1)],
        ]
    );

    // Lateral UNNEST with arbitrary expression, LEFT JOIN empty-list NULL emission, and ON predicate.
    let tags_tbl = BatchTableSource::from_rows(
        TableSchema::from_pairs([("id", LogicalType::Int64), ("tags", LogicalType::Utf8)]),
        &[
            vec![ScalarValue::Int64(1), ScalarValue::Utf8("a,b".into())],
            vec![ScalarValue::Int64(2), ScalarValue::Null],
        ],
    )
    .unwrap();
    let tag_eng = QueryEngine::new().with_table("t", Arc::new(tags_tbl));
    let lu = tag_eng
        .query_sql_serial(
            "SELECT t.id, u.tok FROM t LEFT JOIN UNNEST(STRING_SPLIT(t.tags, ',')) AS u(tok) ON TRUE ORDER BY t.id, u.tok",
        )
        .unwrap();
    assert_eq!(
        lu.rows(),
        vec![
            vec![ScalarValue::Int64(1), ScalarValue::Utf8("a".into())],
            vec![ScalarValue::Int64(1), ScalarValue::Utf8("b".into())],
            vec![ScalarValue::Int64(2), ScalarValue::Null],
        ]
    );

    // strict_string_number_cmp across IS DISTINCT FROM, CASE, IN subquery, Quantified.
    assert!(
        eng.compile_sql("SELECT dept IS DISTINCT FROM 1 FROM sales")
            .is_err()
    );
    assert!(
        eng.compile_sql("SELECT CASE dept WHEN 1 THEN 'x' END FROM sales")
            .is_err()
    );
    assert!(
        eng.compile_sql("SELECT * FROM sales WHERE dept IN (SELECT amount FROM sales)")
            .is_err()
    );
    assert!(
        eng.compile_sql("SELECT * FROM sales WHERE dept = ANY (SELECT amount FROM sales)")
            .is_err()
    );

    // SUMMARIZE computes avg for Decimal128.
    let dec_tbl = BatchTableSource::from_rows(
        TableSchema::from_pairs([(
            "price",
            LogicalType::Decimal {
                precision: 10,
                scale: 2,
            },
        )]),
        &[
            vec![ScalarValue::Decimal128 {
                value: 1000,
                precision: 10,
                scale: 2,
            }],
            vec![ScalarValue::Decimal128 {
                value: 2000,
                precision: 10,
                scale: 2,
            }],
        ],
    )
    .unwrap();
    let dec_eng = QueryEngine::new().with_table("d", Arc::new(dec_tbl));
    let sum_res = dec_eng.query_sql_serial("SUMMARIZE d").unwrap();
    assert_eq!(sum_res.rows()[0][5], ScalarValue::Utf8("15.0000".into()));
}

#[test]
fn recursive_cte_limits_and_stdlib_edge_cases() {
    let eng = sample_sales_engine();

    // Infinite recursive CTE returns Err instead of silently truncating.
    let inf = eng.query_sql_serial(
        "WITH RECURSIVE r(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM r) SELECT * FROM r",
    );
    assert!(inf.is_err(), "infinite recursive CTE must error");

    // USING KEY with NaN converges instead of looping.
    let nan_rec = eng
        .query_sql_serial(
            "WITH RECURSIVE r(k, v) USING KEY (k) AS ( \
                SELECT 1, CAST('NaN' AS DOUBLE) \
                UNION ALL \
                SELECT k, CAST('NaN' AS DOUBLE) FROM r \
             ) SELECT k FROM r",
        )
        .unwrap();
    assert_eq!(nan_rec.rows(), vec![vec![ScalarValue::Int64(1)]]);

    // Recursive CTE widens anchor NULL to step Int64.
    let wide = eng
        .query_sql_serial(
            "WITH RECURSIVE r(n, v) AS ( \
                SELECT 1, NULL \
                UNION ALL \
                SELECT n + 1, n * 10 FROM r WHERE n < 3 \
             ) SELECT n, v FROM r ORDER BY n",
        )
        .unwrap();
    assert_eq!(
        wide.rows(),
        vec![
            vec![ScalarValue::Int64(1), ScalarValue::Null],
            vec![ScalarValue::Int64(2), ScalarValue::Int64(10)],
            vec![ScalarValue::Int64(3), ScalarValue::Int64(20)],
        ]
    );

    // Datetime fixes: DATE + INTERVAL '1 hour' -> Timestamp64, DATE_ADD(d, NULL) -> NULL,
    // EXTRACT(EPOCH) on empty table -> Float64, MAKE_TIMESTAMP micro carry & NaN rejection,
    // %W vs %V, STRPTIME trailing garbage rejection + %p/%j/%F/%T/%b/%B/%z.
    let dt = eng
        .query_sql_serial(
            "SELECT STRFTIME(DATE '2025-01-01' + INTERVAL '1 hour', '%Y-%m-%d %H:%M:%S'), \
             DATE_ADD(DATE '2025-01-01', NULL), \
             STRFTIME(MAKE_TIMESTAMP(2025, 1, 1, 0, 0, 5.9999999), '%Y-%m-%d %H:%M:%S.%f'), \
             STRFTIME(DATE '2025-01-01', '%W-%V'), \
             STRFTIME(STRPTIME('2025-07-04 02:30:00 PM +0200', '%F %I:%M:%S %p %z'), '%F %T'), \
             STRFTIME(STRPTIME('2025-060', '%Y-%j'), '%F'), \
             STRFTIME(STRPTIME('Mar 15 2025', '%b %d %Y'), '%F')",
        )
        .unwrap();
    assert_eq!(
        dt.rows(),
        vec![vec![
            ScalarValue::Utf8("2025-01-01 01:00:00".into()),
            ScalarValue::Null,
            ScalarValue::Utf8("2025-01-01 00:00:06.000000".into()),
            ScalarValue::Utf8("00-01".into()),
            ScalarValue::Utf8("2025-07-04 12:30:00".into()),
            ScalarValue::Utf8("2025-03-01".into()),
            ScalarValue::Utf8("2025-03-15".into()),
        ]]
    );
    assert!(
        eng.query_sql_serial("SELECT STRPTIME('2025-01-01garbage', '%Y-%m-%d')")
            .is_err()
    );
    assert!(
        eng.query_sql_serial("SELECT TO_TIMESTAMP(CAST('NaN' AS DOUBLE))")
            .is_err()
    );
    assert!(
        eng.query_sql_serial("SELECT MAKE_TIMESTAMP(2025, 1, 1, 0, 0, CAST('NaN' AS DOUBLE))")
            .is_err()
    );

    let empty_ts =
        BatchTableSource::from_rows(TableSchema::from_pairs([("d", LogicalType::Date32)]), &[])
            .unwrap();
    let empty_eng = QueryEngine::new().with_table("e", Arc::new(empty_ts));
    let ep = empty_eng
        .query_sql_serial("SELECT EXTRACT(EPOCH FROM d) FROM e")
        .unwrap();
    assert_eq!(ep.schema, vec![LogicalType::Float64]);

    // String & math fixes: SUBSTR negative start & i64::MIN, ILIKE uppercase escape, SIMILAR TO,
    // SIGN(u64::MAX), ROUND/TRUNC(..., NaN), NULLIF(NaN, NaN).
    let sm = eng
        .query_sql_serial(
            "SELECT SUBSTR('abc', -5, 3), \
             SUBSTR('abc', 0, -9223372036854775808), \
             'a%b' ILIKE 'AE%B' ESCAPE 'E', \
             'a]b' SIMILAR TO 'a[\\]]b' ESCAPE '\\', \
             'abc' SIMILAR TO 'abc)', \
             ISNAN(ROUND(1.5, CAST('NaN' AS DOUBLE))), \
             ISNAN(TRUNC(1.5, CAST('NaN' AS DOUBLE))), \
             ISNAN(NULLIF(CAST('NaN' AS DOUBLE), CAST('NaN' AS DOUBLE)))",
        )
        .unwrap();
    assert_eq!(
        sm.rows(),
        vec![vec![
            ScalarValue::Utf8("a".into()),
            ScalarValue::Utf8("".into()),
            ScalarValue::Bool(true),
            ScalarValue::Bool(true),
            ScalarValue::Bool(false),
            ScalarValue::Bool(true),
            ScalarValue::Bool(true),
            ScalarValue::Bool(true),
        ]]
    );

    let u_tbl = BatchTableSource::from_rows(
        TableSchema::from_pairs([("u", LogicalType::UInt64)]),
        &[
            vec![ScalarValue::UInt64(u64::MAX)],
            vec![ScalarValue::UInt64(0)],
        ],
    )
    .unwrap();
    let u_eng = QueryEngine::new().with_table("u", Arc::new(u_tbl));
    let sgn = u_eng.query_sql_serial("SELECT SIGN(u) FROM u").unwrap();
    assert_eq!(
        sgn.rows(),
        vec![vec![ScalarValue::Int64(1)], vec![ScalarValue::Int64(0)]]
    );

    // TreeTape escapes + nested object Variant preservation + streaming Limit across batches.
    #[cfg(feature = "fmt-json")]
    {
        let json = br#"[{"k":"a\"b\nc","nested":{"x":42}}]"#;
        let tape = stury::formats::json::build(json).unwrap();
        let src = BatchTableSource::from_tree_tape(&tape).unwrap();
        let j_eng = QueryEngine::new().with_primary(Arc::new(src));
        let jr = j_eng
            .query_sql_serial("SELECT k, nested IS NOT NULL FROM input")
            .unwrap();
        assert_eq!(
            jr.rows(),
            vec![vec![
                ScalarValue::Utf8("a\"b\nc".into()),
                ScalarValue::Bool(true),
            ]]
        );
    }

    // Streaming Limit over multiple batches with offset.
    let lim = eng
        .query_sql_serial("SELECT id FROM sales ORDER BY id LIMIT 2 OFFSET 2")
        .unwrap();
    assert_eq!(
        lim.rows(),
        vec![vec![ScalarValue::Int64(3)], vec![ScalarValue::Int64(4)]]
    );

    // XML xpath embed on NavEmbedProvider.
    #[cfg(feature = "fmt-xml")]
    {
        let x_res = eng.query_sql_serial("SELECT * FROM ~xpath{/root}").unwrap();
        assert_eq!(x_res.row_count(), 1);
    }
}

#[test]
fn dead_project_column_pruning_skips_dead_expressions() {
    let str_tbl = BatchTableSource::from_rows(
        TableSchema::from_pairs([("a", LogicalType::Int64), ("b", LogicalType::Utf8)]),
        &[
            vec![ScalarValue::Int64(1), ScalarValue::Utf8("hi".into())],
            vec![ScalarValue::Int64(2), ScalarValue::Utf8("yo".into())],
        ],
    )
    .unwrap();
    let div_tbl = BatchTableSource::from_rows(
        TableSchema::from_pairs([("a", LogicalType::Int64), ("b", LogicalType::Int64)]),
        &[
            vec![ScalarValue::Int64(0), ScalarValue::Int64(2)],
            vec![ScalarValue::Int64(0), ScalarValue::Int64(5)],
        ],
    )
    .unwrap();
    let eng = QueryEngine::new()
        .with_table("t_str", Arc::new(str_tbl))
        .with_table("t_div", Arc::new(div_tbl));

    // Dead `UPPER(b)` must not be remapped to col 0 (`Int64`), avoiding TypeMismatch.
    let r1 = eng
        .query_sql_serial(
            "SELECT sub.a FROM (SELECT a, UPPER(b) AS ub FROM t_str) sub ORDER BY sub.a",
        )
        .unwrap();
    assert_eq!(
        r1.rows(),
        vec![vec![ScalarValue::Int64(1)], vec![ScalarValue::Int64(2)]]
    );

    // Dead `100 / b` must not be remapped to col 0 (`0`), avoiding DivisionByZero.
    let r2 = eng
        .query_sql_serial("SELECT sub.a FROM (SELECT a, 100 / b AS ratio FROM t_div) sub")
        .unwrap();
    assert_eq!(
        r2.rows(),
        vec![vec![ScalarValue::Int64(0)], vec![ScalarValue::Int64(0)]]
    );
}

#[test]
fn left_join_unnest_uncorrelated_and_correlated_with_on_predicate() {
    let list_ty = LogicalType::List(Box::new(LogicalType::Int64));
    let tbl = BatchTableSource::from_rows(
        TableSchema::from_pairs([("id", LogicalType::Int64), ("arr", list_ty)]),
        &[
            vec![
                ScalarValue::Int64(1),
                ScalarValue::List(vec![ScalarValue::Int64(1), ScalarValue::Int64(2)]),
            ],
            vec![
                ScalarValue::Int64(2),
                ScalarValue::List(vec![ScalarValue::Int64(1), ScalarValue::Int64(10)]),
            ],
            vec![ScalarValue::Int64(3), ScalarValue::List(vec![])],
            vec![ScalarValue::Int64(4), ScalarValue::Null],
            vec![
                ScalarValue::Int64(5),
                ScalarValue::List(vec![ScalarValue::Int64(6), ScalarValue::Int64(8)]),
            ],
        ],
    )
    .unwrap();
    let eng = QueryEngine::new().with_table("t", Arc::new(tbl));

    // Uncorrelated constant UNNEST preserves unmatched left rows.
    let uncorr = eng
        .query_sql_serial(
            "SELECT t.id, u.x FROM t LEFT JOIN UNNEST([1, 2]) AS u(x) ON u.x = t.id ORDER BY t.id",
        )
        .unwrap();
    assert_eq!(
        uncorr.rows(),
        vec![
            vec![ScalarValue::Int64(1), ScalarValue::Int64(1)],
            vec![ScalarValue::Int64(2), ScalarValue::Int64(2)],
            vec![ScalarValue::Int64(3), ScalarValue::Null],
            vec![ScalarValue::Int64(4), ScalarValue::Null],
            vec![ScalarValue::Int64(5), ScalarValue::Null],
        ]
    );

    // Correlated LEFT JOIN UNNEST with ON predicate preserves unmatched left rows with NULLs.
    let corr = eng
        .query_sql_serial(
            "SELECT t.id, u.x FROM t LEFT JOIN UNNEST(t.arr) AS u(x) ON u.x > 5 ORDER BY t.id, u.x",
        )
        .unwrap();
    assert_eq!(
        corr.rows(),
        vec![
            vec![ScalarValue::Int64(1), ScalarValue::Null],
            vec![ScalarValue::Int64(2), ScalarValue::Int64(10)],
            vec![ScalarValue::Int64(3), ScalarValue::Null],
            vec![ScalarValue::Int64(4), ScalarValue::Null],
            vec![ScalarValue::Int64(5), ScalarValue::Int64(6)],
            vec![ScalarValue::Int64(5), ScalarValue::Int64(8)],
        ]
    );

    // Correlated LEFT JOIN UNNEST WITH ORDINALITY preserves original ordinality and NULL-pads misses.
    let corr_ord = eng
        .query_sql_serial(
            "SELECT t.id, u.x, u.ord FROM t \
             LEFT JOIN UNNEST(t.arr) WITH ORDINALITY AS u(x, ord) ON u.x > 5 \
             ORDER BY t.id, u.ord",
        )
        .unwrap();
    assert_eq!(
        corr_ord.rows(),
        vec![
            vec![ScalarValue::Int64(1), ScalarValue::Null, ScalarValue::Null],
            vec![
                ScalarValue::Int64(2),
                ScalarValue::Int64(10),
                ScalarValue::Int64(2)
            ],
            vec![ScalarValue::Int64(3), ScalarValue::Null, ScalarValue::Null],
            vec![ScalarValue::Int64(4), ScalarValue::Null, ScalarValue::Null],
            vec![
                ScalarValue::Int64(5),
                ScalarValue::Int64(6),
                ScalarValue::Int64(1)
            ],
            vec![
                ScalarValue::Int64(5),
                ScalarValue::Int64(8),
                ScalarValue::Int64(2)
            ],
        ]
    );
}

#[cfg(feature = "fmt-json")]
#[test]
fn unnest_variant_arrays_from_json_handles_empty_null_scalars_and_ordinality() {
    let json = br#"[
        {"id": 1, "tags": ["a", "b"]},
        {"id": 2, "tags": []},
        {"id": 3, "tags": null},
        {"id": 4, "tags": "not-an-array"},
        {"id": 5, "tags": [10, "x"]}
    ]"#;
    let tape = stury::formats::json::build(json).unwrap();
    let src = BatchTableSource::from_tree_tape(&tape).unwrap();
    let eng = QueryEngine::new().with_primary(Arc::new(src));

    let inner = eng
        .query_sql_serial("SELECT id, tag FROM _, UNNEST(tags) AS u(tag) ORDER BY id, tag")
        .unwrap();
    assert_eq!(
        inner.rows(),
        vec![
            vec![ScalarValue::Int64(1), ScalarValue::Utf8("a".into())],
            vec![ScalarValue::Int64(1), ScalarValue::Utf8("b".into())],
            vec![ScalarValue::Int64(5), ScalarValue::Int64(10)],
            vec![ScalarValue::Int64(5), ScalarValue::Utf8("x".into())],
        ]
    );

    let left_ord = eng
        .query_sql_serial(
            "SELECT id, tag, ord FROM _ \
             LEFT JOIN UNNEST(tags) WITH ORDINALITY AS u(tag, ord) ON TRUE \
             ORDER BY id, ord",
        )
        .unwrap();
    assert_eq!(
        left_ord.rows(),
        vec![
            vec![
                ScalarValue::Int64(1),
                ScalarValue::Utf8("a".into()),
                ScalarValue::Int64(1),
            ],
            vec![
                ScalarValue::Int64(1),
                ScalarValue::Utf8("b".into()),
                ScalarValue::Int64(2),
            ],
            vec![ScalarValue::Int64(2), ScalarValue::Null, ScalarValue::Null],
            vec![ScalarValue::Int64(3), ScalarValue::Null, ScalarValue::Null],
            vec![ScalarValue::Int64(4), ScalarValue::Null, ScalarValue::Null],
            vec![
                ScalarValue::Int64(5),
                ScalarValue::Int64(10),
                ScalarValue::Int64(1),
            ],
            vec![
                ScalarValue::Int64(5),
                ScalarValue::Utf8("x".into()),
                ScalarValue::Int64(2),
            ],
        ]
    );
}

#[test]
fn set_op_union_intersect_order_limit_and_temporal_dedup() {
    let mk = |vals: &[i64]| {
        let rows: Vec<_> = vals.iter().map(|&v| vec![ScalarValue::Int64(v)]).collect();
        Arc::new(
            BatchTableSource::from_rows(
                TableSchema::from_pairs([("x", LogicalType::Int64)]),
                &rows,
            )
            .unwrap(),
        )
    };
    let eng = QueryEngine::new()
        .with_table("t1", mk(&[5]))
        .with_table("t2", mk(&[1, 2]))
        .with_table("t3", mk(&[1, 2]));

    // Unparenthesized trailing ORDER BY / LIMIT applies to the outer UNION, not INTERSECT RHS.
    let outer = eng
        .query_sql_serial(
            "SELECT x FROM t1 UNION SELECT x FROM t2 INTERSECT SELECT x FROM t3 ORDER BY x LIMIT 1",
        )
        .unwrap();
    assert_eq!(outer.rows(), vec![vec![ScalarValue::Int64(1)]]);

    // Parenthesized RHS keeps its own ORDER BY / LIMIT.
    let paren = eng
        .query_sql_serial(
            "SELECT x FROM t1 UNION SELECT x FROM t2 INTERSECT (SELECT x FROM t3 ORDER BY x DESC LIMIT 1) ORDER BY x",
        )
        .unwrap();
    assert_eq!(
        paren.rows(),
        vec![vec![ScalarValue::Int64(2)], vec![ScalarValue::Int64(5)]]
    );

    // Date32 vs Timestamp64 set-op deduplication and matching.
    let u1 = eng
        .query_sql_serial("SELECT DATE '2024-01-01' UNION SELECT TIMESTAMP '2024-01-01 00:00:00'")
        .unwrap();
    assert_eq!(u1.row_count(), 1);
    let u2 = eng
        .query_sql_serial("SELECT TIMESTAMP '2024-01-01 00:00:00' UNION SELECT DATE '2024-01-01'")
        .unwrap();
    assert_eq!(u2.row_count(), 1);
    let u3 = eng
        .query_sql_serial("SELECT DATE '2024-01-01' UNION SELECT TIMESTAMP '2024-01-01 00:00:01'")
        .unwrap();
    assert_eq!(u3.row_count(), 2);
    let inter = eng
        .query_sql_serial(
            "SELECT DATE '2024-01-01' INTERSECT SELECT TIMESTAMP '2024-01-01 00:00:00'",
        )
        .unwrap();
    assert_eq!(inter.row_count(), 1);
    let exc = eng
        .query_sql_serial("SELECT DATE '2024-01-01' EXCEPT SELECT TIMESTAMP '2024-01-01 00:00:00'")
        .unwrap();
    assert_eq!(exc.row_count(), 0);
}

#[test]
fn distinct_agg_grouping_zero_and_mixed_variant_avg() {
    use stury::engine::{BudgetPool, aggregate_batches};
    use stury::host::{InlineExecutor, NeverCancel};
    use stury::ir::{AggOp, AggregateSpec};

    let mixed_tbl = BatchTableSource::from_rows(
        TableSchema::from_pairs([
            ("g1", LogicalType::Int64),
            ("g2", LogicalType::Int64),
            ("v", LogicalType::Variant),
        ]),
        &[
            vec![
                ScalarValue::Int64(10),
                ScalarValue::Int64(20),
                ScalarValue::Int64(1),
            ],
            vec![
                ScalarValue::Int64(10),
                ScalarValue::Int64(20),
                ScalarValue::Utf8("foo".into()),
            ],
            vec![
                ScalarValue::Int64(10),
                ScalarValue::Int64(20),
                ScalarValue::Int64(1),
            ],
            vec![
                ScalarValue::Int64(10),
                ScalarValue::Int64(20),
                ScalarValue::Int64(3),
            ],
        ],
    )
    .unwrap();
    let str_only_tbl = BatchTableSource::from_rows(
        TableSchema::from_pairs([("v", LogicalType::Variant)]),
        &[
            vec![ScalarValue::Utf8("alpha".into())],
            vec![ScalarValue::Utf8("beta".into())],
        ],
    )
    .unwrap();
    let eng = QueryEngine::new()
        .with_table("mv", Arc::new(mixed_tbl))
        .with_table("sv", Arc::new(str_only_tbl));

    // SQL-level mixed-Variant SUM/AVG(DISTINCT): non-numeric "foo" must be skipped (AVG = 2.0).
    let sql_mv = eng
        .query_sql_serial("SELECT SUM(DISTINCT v), AVG(DISTINCT v) FROM mv")
        .unwrap();
    assert_eq!(
        sql_mv.rows(),
        vec![vec![ScalarValue::Float64(4.0), ScalarValue::Float64(2.0)]]
    );

    // All-non-numeric Variant column yields NULL for SUM/AVG(DISTINCT).
    let sql_sv = eng
        .query_sql_serial("SELECT SUM(DISTINCT v), AVG(DISTINCT v) FROM sv")
        .unwrap();
    assert_eq!(
        sql_sv.rows(),
        vec![vec![ScalarValue::Null, ScalarValue::Null]]
    );

    // Direct distinct-agg fallback with AggOp::Grouping(0) across grouping sets [0, 1], [0], [].
    let raw = eng.query_sql_serial("SELECT g1, g2, v FROM mv").unwrap();
    let schema = [LogicalType::Int64, LogicalType::Int64, LogicalType::Variant];
    let spec = AggregateSpec::with_grouping_sets(
        vec![0, 1],
        vec![
            AggOp::SumDistinct(2),
            AggOp::AvgDistinct(2),
            AggOp::Grouping(0),
        ],
        vec![vec![0, 1], vec![0], vec![]],
    );
    let pool = BudgetPool::new(1 << 20, None);
    let (out, _) = aggregate_batches(
        &raw.batches,
        &schema,
        &spec,
        &pool,
        0,
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(out.len(), 1);
    assert_eq!(out[0].len(), 3);
    let rows: Vec<(ScalarValue, ScalarValue, ScalarValue)> = (0..3)
        .map(|r| {
            (
                out[0].columns[2].slice_row_typed_scalar(r),
                out[0].columns[3].slice_row_typed_scalar(r),
                out[0].columns[4].slice_row_typed_scalar(r),
            )
        })
        .collect();
    let masks: Vec<ScalarValue> = rows.iter().map(|(_, _, g)| g.clone()).collect();
    assert_eq!(
        masks,
        vec![
            ScalarValue::Int64(0),
            ScalarValue::Int64(1),
            ScalarValue::Int64(3)
        ]
    );
    for (s, a, _) in rows {
        assert_eq!(s, ScalarValue::Float64(4.0));
        assert_eq!(a, ScalarValue::Float64(2.0));
    }
}

#[test]
fn correlated_limit_offset_overflow_and_window_over_aggregates() {
    let t = BatchTableSource::from_rows(
        TableSchema::from_pairs([("id", LogicalType::Int64)]),
        &[vec![ScalarValue::Int64(1)]],
    )
    .unwrap();
    let s = BatchTableSource::from_rows(
        TableSchema::from_pairs([("tid", LogicalType::Int64), ("v", LogicalType::Int64)]),
        &[
            vec![ScalarValue::Int64(1), ScalarValue::Int64(10)],
            vec![ScalarValue::Int64(1), ScalarValue::Int64(20)],
            vec![ScalarValue::Int64(1), ScalarValue::Int64(30)],
        ],
    )
    .unwrap();
    let g = BatchTableSource::from_rows(
        TableSchema::from_pairs([("a", LogicalType::Utf8), ("x", LogicalType::Int64)]),
        &[
            vec![ScalarValue::Utf8("lo".into()), ScalarValue::Int64(5)],
            vec![ScalarValue::Utf8("hi".into()), ScalarValue::Int64(20)],
            vec![ScalarValue::Utf8("hi".into()), ScalarValue::Int64(10)],
            vec![ScalarValue::Utf8("mid".into()), ScalarValue::Int64(15)],
        ],
    )
    .unwrap();
    let eng = QueryEngine::new()
        .with_table("t", Arc::new(t))
        .with_table("s", Arc::new(s))
        .with_table("g", Arc::new(g));

    // `offset + limit` overflowing `i64::MAX` must not wrap negative and drop all rows.
    let lim_hi = eng
        .query_sql_serial(
            "SELECT t.id, u.v FROM t \
             LEFT JOIN LATERAL (SELECT s.v FROM s WHERE s.tid = t.id ORDER BY s.v LIMIT 9223372036854775807 OFFSET 1) u \
             ON TRUE ORDER BY u.v",
        )
        .unwrap();
    assert_eq!(
        lim_hi.rows(),
        vec![
            vec![ScalarValue::Int64(1), ScalarValue::Int64(20)],
            vec![ScalarValue::Int64(1), ScalarValue::Int64(30)],
        ]
    );

    // Huge offset >= i64::MAX skips all inner rows without wrapping negative.
    let off_hi = eng
        .query_sql_serial(
            "SELECT t.id, u.v FROM t \
             LEFT JOIN LATERAL (SELECT s.v FROM s WHERE s.tid = t.id ORDER BY s.v LIMIT 5 OFFSET 9223372036854775807) u \
             ON TRUE",
        )
        .unwrap();
    assert_eq!(
        off_hi.rows(),
        vec![vec![ScalarValue::Int64(1), ScalarValue::Null]]
    );

    // Aggregate inside `OVER (ORDER BY ...)` must be collected and rewritten post-aggregation.
    let win_agg = eng
        .query_sql_serial(
            "SELECT a, SUM(x) AS sx, RANK() OVER (ORDER BY SUM(x) DESC) AS rk \
             FROM g GROUP BY a ORDER BY rk",
        )
        .unwrap();
    assert_eq!(
        win_agg.rows(),
        vec![
            vec![
                ScalarValue::Utf8("hi".into()),
                ScalarValue::Decimal128 {
                    value: 30,
                    precision: 38,
                    scale: 0
                },
                ScalarValue::Int64(1),
            ],
            vec![
                ScalarValue::Utf8("mid".into()),
                ScalarValue::Decimal128 {
                    value: 15,
                    precision: 38,
                    scale: 0
                },
                ScalarValue::Int64(2),
            ],
            vec![
                ScalarValue::Utf8("lo".into()),
                ScalarValue::Decimal128 {
                    value: 5,
                    precision: 38,
                    scale: 0
                },
                ScalarValue::Int64(3),
            ],
        ]
    );
}

#[test]
fn recursive_cte_memory_limit_returns_oom() {
    use stury::engine::EngineError;
    use stury::ops::query::QueryError;

    let mut opts = QueryOptions::default();
    opts.engine.memory_limit = 64 * 1024;
    let eng = QueryEngine::new().with_options(opts);
    // Exponential self-join growth must hit EngineError::OutOfMemory cleanly rather than aborting.
    let res = eng.query_sql_serial(
        "WITH RECURSIVE t(x) AS ( \
             SELECT 1 UNION ALL SELECT 2 \
             UNION ALL \
             SELECT a.x FROM t a CROSS JOIN t b \
         ) SELECT COUNT(*) FROM t",
    );
    assert!(
        matches!(res, Err(QueryError::Engine(EngineError::OutOfMemory))),
        "expected OutOfMemory for unbounded recursive CTE growth, got {res:?}"
    );
}

#[test]
fn correlated_scalar_subquery_preserves_matched_null_vs_unmatched_default() {
    let eng = sample_sales_engine();
    // 'eng' and 'sales' match rows in `sales`, so CASE evaluates to genuine NULL (must NOT be
    // overwritten by the empty-group default 99); 'hr' has 0 matching rows -> 99.
    let res = eng
        .query_sql_serial(
            "SELECT d.dept, \
                    (SELECT CASE WHEN COUNT(*) > 0 THEN NULL ELSE 99 END \
                     FROM sales s WHERE s.dept = d.dept) AS v \
             FROM depts d ORDER BY d.dept ASC",
        )
        .unwrap();
    assert_eq!(
        res.rows(),
        vec![
            vec![ScalarValue::Utf8("eng".into()), ScalarValue::Null],
            vec![ScalarValue::Utf8("hr".into()), ScalarValue::Int64(99)],
            vec![ScalarValue::Utf8("sales".into()), ScalarValue::Null],
        ]
    );

    // Verify NULL correlation keys also distinguish matched vs unmatched groups cleanly.
    let outer = BatchTableSource::from_rows(
        TableSchema::from_pairs([("k", LogicalType::Int64)]),
        &[
            vec![ScalarValue::Null],
            vec![ScalarValue::Int64(1)],
            vec![ScalarValue::Int64(2)],
        ],
    )
    .unwrap();
    let inner = BatchTableSource::from_rows(
        TableSchema::from_pairs([("k", LogicalType::Int64)]),
        &[vec![ScalarValue::Int64(1)]],
    )
    .unwrap();
    let eng2 = QueryEngine::new()
        .with_table("o", Arc::new(outer))
        .with_table("i", Arc::new(inner));
    let res2 = eng2
        .query_sql_serial(
            "SELECT o.k, \
                    (SELECT CASE WHEN COUNT(*) > 0 THEN NULL ELSE 7 END \
                     FROM i WHERE i.k = o.k) AS v \
             FROM o ORDER BY o.k ASC NULLS FIRST",
        )
        .unwrap();
    assert_eq!(
        res2.rows(),
        vec![
            vec![ScalarValue::Null, ScalarValue::Int64(7)],
            vec![ScalarValue::Int64(1), ScalarValue::Null],
            vec![ScalarValue::Int64(2), ScalarValue::Int64(7)],
        ]
    );
}

#[cfg(feature = "fmt-parquet")]
#[test]
fn parquet_count_star_uses_zero_io_metadata_fast_path() {
    use std::sync::atomic::{AtomicUsize, Ordering};
    use stury::host::{IoError, ReadAt};

    struct ThriftBuf(Vec<u8>);
    impl ThriftBuf {
        fn uleb(&mut self, mut v: u64) {
            loop {
                let mut b = (v & 0x7F) as u8;
                v >>= 7;
                if v != 0 {
                    b |= 0x80;
                }
                self.0.push(b);
                if v == 0 {
                    break;
                }
            }
        }
        fn zz32(&mut self, v: i32) {
            self.uleb(((v << 1) ^ (v >> 31)) as u32 as u64);
        }
        fn zz64(&mut self, v: i64) {
            self.uleb(((v << 1) ^ (v >> 63)) as u64);
        }
        fn field(&mut self, last: &mut i16, fid: i16, ty: u8) {
            self.0.push((((fid - *last) as u8) << 4) | ty);
            *last = fid;
        }
        fn i32(&mut self, last: &mut i16, fid: i16, v: i32) {
            self.field(last, fid, 5);
            self.zz32(v);
        }
        fn i64(&mut self, last: &mut i16, fid: i16, v: i64) {
            self.field(last, fid, 6);
            self.zz64(v);
        }
        fn bytes(&mut self, last: &mut i16, fid: i16, b: &[u8]) {
            self.field(last, fid, 8);
            self.uleb(b.len() as u64);
            self.0.extend_from_slice(b);
        }
        fn list(&mut self, ty: u8, len: usize) {
            self.0.push(((len as u8) << 4) | ty);
        }
        fn stop(&mut self) {
            self.0.push(0);
        }
    }

    fn build_i64_parquet_with_meta_rows(values: &[i64], declared_num_rows: i64) -> Vec<u8> {
        let mut file = b"PAR1".to_vec();
        let data_offset = file.len() as i64;
        let mut payload = Vec::with_capacity(values.len() * 8);
        for &v in values {
            payload.extend_from_slice(&v.to_le_bytes());
        }
        let mut ph = ThriftBuf(Vec::new());
        let mut last = 0i16;
        ph.i32(&mut last, 1, 0);
        ph.i32(&mut last, 2, payload.len() as i32);
        ph.i32(&mut last, 3, payload.len() as i32);
        ph.field(&mut last, 5, 12);
        {
            let mut dl = 0i16;
            ph.i32(&mut dl, 1, values.len() as i32);
            ph.i32(&mut dl, 2, 0);
            ph.i32(&mut dl, 3, 3);
            ph.i32(&mut dl, 4, 3);
            ph.stop();
        }
        ph.stop();
        file.extend_from_slice(&ph.0);
        file.extend_from_slice(&payload);
        let total_bytes = file.len() as i64 - data_offset;

        let mut fm = ThriftBuf(Vec::new());
        let mut fl = 0i16;
        fm.i32(&mut fl, 1, 2);
        fm.field(&mut fl, 2, 9);
        fm.list(12, 2);
        {
            let mut sl = 0i16;
            fm.bytes(&mut sl, 4, b"schema");
            fm.i32(&mut sl, 5, 1);
            fm.stop();
        }
        {
            let mut sl = 0i16;
            fm.i32(&mut sl, 1, 2); // INT64
            fm.i32(&mut sl, 3, 0); // REQUIRED
            fm.bytes(&mut sl, 4, b"k");
            fm.stop();
        }
        fm.i64(&mut fl, 3, declared_num_rows);
        fm.field(&mut fl, 4, 9);
        fm.list(12, 1);
        {
            let mut rgl = 0i16;
            fm.field(&mut rgl, 1, 9);
            fm.list(12, 1);
            {
                let mut ccl = 0i16;
                fm.i64(&mut ccl, 2, data_offset);
                fm.field(&mut ccl, 3, 12);
                {
                    let mut ml = 0i16;
                    fm.i32(&mut ml, 1, 2);
                    fm.field(&mut ml, 2, 9);
                    fm.list(5, 1);
                    fm.zz32(0);
                    fm.field(&mut ml, 3, 9);
                    fm.list(8, 1);
                    fm.uleb(1);
                    fm.0.push(b'k');
                    fm.i32(&mut ml, 4, 0);
                    fm.i64(&mut ml, 5, values.len() as i64);
                    fm.i64(&mut ml, 6, total_bytes);
                    fm.i64(&mut ml, 7, total_bytes);
                    fm.i64(&mut ml, 9, data_offset);
                    fm.stop();
                }
                fm.stop();
            }
            fm.i64(&mut rgl, 2, total_bytes);
            fm.i64(&mut rgl, 3, values.len() as i64);
            fm.stop();
        }
        fm.stop();
        let footer_len = fm.0.len() as u32;
        file.extend_from_slice(&fm.0);
        file.extend_from_slice(&footer_len.to_le_bytes());
        file.extend_from_slice(b"PAR1");
        file
    }

    fn build_i64_parquet(values: &[i64]) -> Vec<u8> {
        build_i64_parquet_with_meta_rows(values, values.len() as i64)
    }

    // Mismatched or negative file_meta.num_rows must be rejected as corrupt.
    for bad_rows in [-1i64, 999, i64::MAX] {
        let bad = build_i64_parquet_with_meta_rows(&[1, 2, 3], bad_rows);
        let reader = Arc::new(stury::host::OwnedReadAt::from_vec(bad));
        assert!(
            stury::ops::query::ParquetTableSource::from_read_at(reader).is_err(),
            "corrupt file_meta.num_rows={bad_rows} must fail"
        );
    }

    struct CountingReadAt {
        bytes: Vec<u8>,
        reads: Arc<AtomicUsize>,
    }

    impl ReadAt for CountingReadAt {
        fn len(&self) -> u64 {
            self.bytes.len() as u64
        }
        fn read_exact_at(&self, offset: u64, buf: &mut [u8]) -> Result<(), IoError> {
            self.reads.fetch_add(1, Ordering::Relaxed);
            let start = usize::try_from(offset).map_err(|_| IoError::UnexpectedEof)?;
            let end = start.checked_add(buf.len()).ok_or(IoError::UnexpectedEof)?;
            if end > self.bytes.len() {
                return Err(IoError::UnexpectedEof);
            }
            buf.copy_from_slice(&self.bytes[start..end]);
            Ok(())
        }
    }

    let bytes = build_i64_parquet(&[10, 20, 30, 40, 50, 60, 70, 80]);
    let reads = Arc::new(AtomicUsize::new(0));
    let reader = Arc::new(CountingReadAt {
        bytes,
        reads: Arc::clone(&reads),
    });
    let src = ParquetTableSource::from_read_at(reader).unwrap();
    assert!(reads.load(Ordering::Relaxed) > 0);

    // Reset counter after footer load; metadata-only COUNT(*) must perform 0 additional reads.
    reads.store(0, Ordering::Relaxed);
    let eng = QueryEngine::new().with_primary(Arc::new(src));
    let res = eng.query_sql_serial("SELECT COUNT(*) FROM input").unwrap();
    assert_eq!(res.rows(), vec![vec![ScalarValue::Int64(8)]]);
    assert_eq!(
        reads.load(Ordering::Relaxed),
        0,
        "Parquet COUNT(*) must satisfy from cached row count without decoding column pages"
    );

    // Column query still reads pages and returns exact filtered sum.
    let sum_res = eng
        .query_sql_serial("SELECT SUM(k) FROM input WHERE k >= 50")
        .unwrap();
    assert_eq!(
        sum_res.rows(),
        vec![vec![ScalarValue::Decimal128 {
            value: 260,
            precision: 38,
            scale: 0,
        }]]
    );
    assert!(reads.load(Ordering::Relaxed) > 0);
}

#[test]
fn read_at_csv_ndjson_union_all_and_hash_join_dag_execution() {
    use stury::host::MemSpillIo;
    #[cfg(any(feature = "fmt-csv", feature = "fmt-json"))]
    use stury::host::OwnedReadAt;
    #[cfg(feature = "fmt-csv")]
    use stury::host::ThreadPoolExecutor;
    #[cfg(any(feature = "fmt-csv", feature = "fmt-json"))]
    use stury::ops::query::TableSource;

    // 1. CsvTableSource + NdjsonTableSource: row_count_hint + pushed filter + COUNT(*).
    #[cfg(feature = "fmt-csv")]
    {
        use stury::ops::query::CsvTableSource;
        let mut csv = String::from("id,dept,val\n");
        for i in 0..200 {
            let dept = if i % 4 == 0 { "eng" } else { "ops" };
            csv.push_str(&format!("{i},{dept},{}\n", i * 10));
        }
        let reader = Arc::new(OwnedReadAt::from_vec(csv.into_bytes()));
        let csv_src = Arc::new(CsvTableSource::from_read_at(reader).unwrap());
        assert_eq!(csv_src.row_count_hint(), Some(200));

        let dim = Arc::new(
            BatchTableSource::from_rows(
                TableSchema::from_pairs([("id", LogicalType::Int64), ("tag", LogicalType::Utf8)]),
                &[
                    vec![ScalarValue::Int64(4), ScalarValue::Utf8("x".into())],
                    vec![ScalarValue::Int64(8), ScalarValue::Utf8("y".into())],
                    vec![ScalarValue::Int64(12), ScalarValue::Utf8("z".into())],
                ],
            )
            .unwrap(),
        );
        let eng = QueryEngine::new()
            .with_table("facts", csv_src)
            .with_table("dim", dim);

        let cnt = eng.query_sql_serial("SELECT COUNT(*) FROM facts").unwrap();
        assert_eq!(cnt.rows(), vec![vec![ScalarValue::Int64(200)]]);

        // Join with DynamicFilterSlot enabled (small dim build side -> probe CsvReadAtSource).
        let sql = "SELECT f.id, d.tag, f.val FROM facts f \
                   INNER JOIN dim d ON f.id = d.id \
                   ORDER BY f.id ASC";
        let plan = eng.compile_sql(sql).unwrap();
        assert!(plan.optimized.stats.dynamic_filters_enabled >= 1);
        let exec = ThreadPoolExecutor::new(4);
        let res = eng
            .execute(
                &plan,
                &exec,
                &stury::host::NeverCancel,
                &stury::host::NoopClock,
            )
            .unwrap();
        assert_eq!(
            res.rows(),
            vec![
                vec![
                    ScalarValue::Int64(4),
                    ScalarValue::Utf8("x".into()),
                    ScalarValue::Int64(40),
                ],
                vec![
                    ScalarValue::Int64(8),
                    ScalarValue::Utf8("y".into()),
                    ScalarValue::Int64(80),
                ],
                vec![
                    ScalarValue::Int64(12),
                    ScalarValue::Utf8("z".into()),
                    ScalarValue::Int64(120),
                ],
            ]
        );
        assert!(res.profile.ops.iter().any(|op| op.name == "HashJoinBuild"));
        assert!(res.profile.ops.iter().any(|op| op.name == "HashJoinProbe"));
    }

    #[cfg(feature = "fmt-json")]
    {
        let ndjson = b"{\"k\":1,\"v\":\"a\"}\n{\"k\":2,\"v\":\"b\"}\n{\"k\":3,\"v\":\"c\"}\n";
        let reader = Arc::new(OwnedReadAt::from_vec(ndjson.to_vec()));
        let src = Arc::new(NdjsonTableSource::from_read_at(reader).unwrap());
        assert_eq!(src.row_count_hint(), Some(3));
        let eng = QueryEngine::new().with_primary(src);
        let res = eng
            .query_sql_serial("SELECT v FROM input WHERE k >= 2 ORDER BY k ASC")
            .unwrap();
        assert_eq!(
            res.rows(),
            vec![
                vec![ScalarValue::Utf8("b".into())],
                vec![ScalarValue::Utf8("c".into())],
            ]
        );
        let cnt = eng.query_sql_serial("SELECT COUNT(*) FROM input").unwrap();
        assert_eq!(cnt.rows(), vec![vec![ScalarValue::Int64(3)]]);
    }

    // 2. Same-schema UNION ALL batch concat via MultiSpoolSource + LIMIT/OFFSET + Right/Full join.
    let left_t = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([("id", LogicalType::Int64), ("lbl", LogicalType::Utf8)]),
            &[
                vec![ScalarValue::Int64(1), ScalarValue::Utf8("l1".into())],
                vec![ScalarValue::Int64(2), ScalarValue::Utf8("l2".into())],
            ],
        )
        .unwrap(),
    );
    let right_t = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([("id", LogicalType::Int64), ("lbl", LogicalType::Utf8)]),
            &[
                vec![ScalarValue::Int64(2), ScalarValue::Utf8("r2".into())],
                vec![ScalarValue::Int64(3), ScalarValue::Utf8("r3".into())],
            ],
        )
        .unwrap(),
    );
    let eng = QueryEngine::new()
        .with_table("lt", left_t)
        .with_table("rt", right_t);

    let uall = eng
        .query_sql_serial(
            "SELECT id, lbl FROM lt UNION ALL SELECT id, lbl FROM rt \
             ORDER BY id ASC, lbl ASC LIMIT 2 OFFSET 1",
        )
        .unwrap();
    assert_eq!(
        uall.rows(),
        vec![
            vec![ScalarValue::Int64(2), ScalarValue::Utf8("l2".into())],
            vec![ScalarValue::Int64(2), ScalarValue::Utf8("r2".into())],
        ]
    );

    let full_j = eng
        .query_sql_serial(
            "SELECT lt.id, rt.id FROM lt FULL OUTER JOIN rt ON lt.id = rt.id \
             ORDER BY lt.id ASC NULLS LAST, rt.id ASC NULLS LAST",
        )
        .unwrap();
    assert_eq!(
        full_j.rows(),
        vec![
            vec![ScalarValue::Int64(1), ScalarValue::Null],
            vec![ScalarValue::Int64(2), ScalarValue::Int64(2)],
            vec![ScalarValue::Null, ScalarValue::Int64(3)],
        ]
    );

    // 3. Empty join + ungrouped aggregate must preserve post-join schema and emit COUNT(*) = 0.
    let empty_j = eng
        .query_sql_serial(
            "SELECT COUNT(*), MAX(rt.id) FROM lt INNER JOIN rt ON lt.id = rt.id WHERE lt.id > 100",
        )
        .unwrap();
    assert_eq!(
        empty_j.rows(),
        vec![vec![ScalarValue::Int64(0), ScalarValue::Null]]
    );

    // 4. Tight-budget HashJoin with SpillIo falls back cleanly to Grace ProbeAndSpill and reports
    //    real spilled_bytes in QueryProfile.
    let big_rows: Vec<Vec<ScalarValue>> = (0..8_000i64)
        .map(|i| vec![ScalarValue::Int64(i), ScalarValue::Int64(i * 3)])
        .collect();
    let big_l = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([("k", LogicalType::Int64), ("v", LogicalType::Int64)]),
            &big_rows,
        )
        .unwrap(),
    );
    let big_r = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([("k", LogicalType::Int64), ("v", LogicalType::Int64)]),
            &big_rows,
        )
        .unwrap(),
    );
    let spill_io = Arc::new(MemSpillIo::new(16 << 20));
    let mut spill_opts = QueryOptions::default();
    spill_opts.engine.memory_limit = 128 * 1024;
    spill_opts.engine.spill_io = Some(spill_io);
    let spill_eng = QueryEngine::new()
        .with_options(spill_opts)
        .with_table("bl", big_l)
        .with_table("br", big_r);
    let spill_res = spill_eng
        .query_sql_serial("SELECT COUNT(bl.v), COUNT(br.v) FROM bl INNER JOIN br ON bl.k = br.k")
        .unwrap();
    assert_eq!(
        spill_res.rows(),
        vec![vec![ScalarValue::Int64(8_000), ScalarValue::Int64(8_000)]]
    );
    assert!(
        spill_res.profile.ops.iter().any(|op| op.spilled_bytes > 0),
        "expected non-zero spilled_bytes in QueryProfile under tight budget: {:?}",
        spill_res.profile.ops
    );
}

#[test]
fn lag_lead_signed_literal_defaults() {
    let eng = sample_sales_engine();
    let res = eng
        .query_sql_serial(
            "SELECT id, \
                LAG(amount, 1, -1) OVER (PARTITION BY dept ORDER BY id), \
                LEAD(amount, 1, -1) OVER (PARTITION BY dept ORDER BY id), \
                LAG(amount, 1, +5) OVER (PARTITION BY dept ORDER BY id), \
                LEAD(CAST(amount AS DOUBLE), 1, -2.5) OVER (PARTITION BY dept ORDER BY id) \
             FROM sales ORDER BY id",
        )
        .unwrap();
    assert_eq!(
        res.rows(),
        vec![
            vec![
                ScalarValue::Int64(1),
                ScalarValue::Int64(-1),
                ScalarValue::Int64(200),
                ScalarValue::Int64(5),
                ScalarValue::Float64(200.0),
            ],
            vec![
                ScalarValue::Int64(2),
                ScalarValue::Int64(100),
                ScalarValue::Int64(-1),
                ScalarValue::Int64(100),
                ScalarValue::Float64(-2.5),
            ],
            vec![
                ScalarValue::Int64(3),
                ScalarValue::Int64(-1),
                ScalarValue::Int64(50),
                ScalarValue::Int64(5),
                ScalarValue::Float64(50.0),
            ],
            vec![
                ScalarValue::Int64(4),
                ScalarValue::Int64(150),
                ScalarValue::Int64(-1),
                ScalarValue::Int64(150),
                ScalarValue::Float64(-2.5),
            ],
            vec![
                ScalarValue::Int64(5),
                ScalarValue::Int64(-1),
                ScalarValue::Int64(-1),
                ScalarValue::Int64(5),
                ScalarValue::Float64(-2.5),
            ],
        ]
    );
}

#[test]
fn multi_ref_cte_isolation_and_exponential_cte_cap() {
    let eng = sample_sales_engine();
    let res = eng
        .query_sql_serial(
            "WITH t AS (SELECT id, dept FROM sales) \
             SELECT id FROM t WHERE dept = 'eng' \
             UNION ALL \
             SELECT id FROM t WHERE dept = 'sales' \
             ORDER BY id",
        )
        .unwrap();
    assert_eq!(
        res.rows(),
        vec![
            vec![ScalarValue::Int64(1)],
            vec![ScalarValue::Int64(2)],
            vec![ScalarValue::Int64(3)],
            vec![ScalarValue::Int64(4)],
        ]
    );

    let self_join = eng
        .query_sql_serial(
            "WITH t AS (SELECT id, dept, amount FROM sales) \
             SELECT a.id, b.id FROM t a JOIN t b ON a.amount = b.amount \
             WHERE a.dept = 'eng' AND b.dept = 'ops'",
        )
        .unwrap();
    assert_eq!(self_join.rows(), Vec::<Vec<ScalarValue>>::new());

    // With `WithCte` + `SharedCteScan` spooling, a 20-step branching CTE DAG compiles in O(N)
    // nodes with zero exponential cloning blowup (1 `Scan[sales]`, 20 `WithCte`s).
    let mut sql = String::from("WITH c0 AS (SELECT id FROM sales)");
    for i in 1..=20 {
        sql.push_str(&format!(
            ", c{i} AS (SELECT id FROM c{p} UNION ALL SELECT id FROM c{p})",
            p = i - 1
        ));
    }
    sql.push_str(" SELECT id FROM c20");
    let compiled = eng.compile_sql(&sql).unwrap();
    let with_ctes = compiled
        .optimized
        .plan
        .nodes()
        .iter()
        .filter(|n| matches!(n.op, PlanOp::WithCte { .. }))
        .count();
    let scans = compiled
        .optimized
        .plan
        .nodes()
        .iter()
        .filter(|n| matches!(n.op, PlanOp::Scan { .. }))
        .count();
    assert_eq!(with_ctes, 20);
    assert_eq!(scans, 1);

    // Deeper branching CTE chain exceeding `max_depth = 128` still fails cleanly with Depth error.
    let mut deep_sql = String::from("WITH c0 AS (SELECT id FROM sales)");
    for i in 1..=200 {
        deep_sql.push_str(&format!(
            ", c{i} AS (SELECT id FROM c{p} UNION ALL SELECT id FROM c{p})",
            p = i - 1
        ));
    }
    deep_sql.push_str(" SELECT id FROM c200");
    let err = eng.compile_sql(&deep_sql).unwrap_err();
    assert!(
        matches!(
            err,
            stury::ops::query::QueryError::Sql(stury::lang::sql::SqlError {
                kind: stury::lang::CompileErrorKind::Depth,
                ..
            })
        ),
        "expected depth error, got {err:?}"
    );
}

#[test]
fn sql_parser_chain_depth_grouping_sets_cap_and_subquery_arity() {
    let eng = sample_sales_engine();

    // Unbounded Cartesian grouping sets must be rejected without OOM.
    assert!(
        eng.compile_sql(
            "SELECT 1 FROM sales GROUP BY \
             CUBE(id, dept, region, amount), \
             CUBE(id, dept, region, amount), \
             CUBE(id, dept, region, amount), \
             CUBE(id, dept, region, amount)"
        )
        .is_err()
    );
    assert!(
        eng.compile_sql(
            "SELECT 1 FROM sales GROUP BY CUBE(id,id,id,id,id,id,id,id,id,id,id,id,id)"
        )
        .is_err()
    );

    // Deep flat left-associative chains must hit depth limit cleanly.
    let add_chain = format!("SELECT 1{}", " + 1".repeat(300));
    let cast_chain = format!("SELECT 1{}", "::INT".repeat(300));
    let is_null_chain = format!("SELECT 1{}", " IS NULL".repeat(300));
    let mut join_chain = String::from("SELECT s0.id FROM sales s0");
    for i in 1..=200 {
        join_chain.push_str(&format!(" JOIN sales s{i} ON s0.id = s{i}.id"));
    }
    for bad in [&add_chain, &cast_chain, &is_null_chain, &join_chain] {
        let err = eng.compile_sql(bad).unwrap_err();
        assert!(
            matches!(
                err,
                stury::ops::query::QueryError::Sql(stury::lang::sql::SqlError {
                    kind: stury::lang::CompileErrorKind::Depth,
                    ..
                })
            ),
            "expected depth error for {bad:?}, got {err:?}"
        );
    }

    // Multi-column scalar / IN / quantified subqueries must be rejected.
    for bad in [
        "SELECT (SELECT 1, 2)",
        "SELECT 1 WHERE 1 IN (SELECT 1, 2)",
        "SELECT 1 WHERE 1 = ANY (SELECT 1, 2)",
    ] {
        let err = eng.compile_sql(bad).unwrap_err();
        assert!(
            matches!(err, stury::ops::query::QueryError::Sql(_)),
            "expected semantic error for {bad}, got {err:?}"
        );
    }
}

#[test]
fn correlated_scalar_agg_empty_group_with_outer_expr_and_having() {
    let a = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([("id", LogicalType::Int64), ("k", LogicalType::Int64)]),
            &[
                vec![ScalarValue::Int64(10), ScalarValue::Int64(1)],
                vec![ScalarValue::Int64(20), ScalarValue::Int64(2)],
                vec![ScalarValue::Int64(30), ScalarValue::Int64(3)],
            ],
        )
        .unwrap(),
    );
    let b = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([("k", LogicalType::Int64), ("v", LogicalType::Int64)]),
            &[
                vec![ScalarValue::Int64(1), ScalarValue::Int64(5)],
                vec![ScalarValue::Int64(1), ScalarValue::Int64(7)],
            ],
        )
        .unwrap(),
    );
    let eng = QueryEngine::new().with_table("a", a).with_table("b", b);

    let r1 = eng
        .query_sql_serial(
            "SELECT a.id, (SELECT COUNT(*) + a.id FROM b WHERE b.k = a.k) FROM a ORDER BY a.id",
        )
        .unwrap();
    assert_eq!(
        r1.rows(),
        vec![
            vec![ScalarValue::Int64(10), ScalarValue::Int64(12)],
            vec![ScalarValue::Int64(20), ScalarValue::Int64(20)],
            vec![ScalarValue::Int64(30), ScalarValue::Int64(30)],
        ]
    );

    let r2 = eng
        .query_sql_serial(
            "SELECT a.id, (SELECT COALESCE(SUM(b.v), a.id) FROM b WHERE b.k = a.k) FROM a ORDER BY a.id",
        )
        .unwrap();
    let dec = |v: i128| ScalarValue::Decimal128 {
        value: v,
        precision: 38,
        scale: 0,
    };
    assert_eq!(
        r2.rows(),
        vec![
            vec![ScalarValue::Int64(10), dec(12)],
            vec![ScalarValue::Int64(20), dec(20)],
            vec![ScalarValue::Int64(30), dec(30)],
        ]
    );

    let r3 = eng
        .query_sql_serial(
            "SELECT a.id, (SELECT COUNT(*) FROM b WHERE b.k = a.k HAVING COUNT(*) = 0) \
             FROM a ORDER BY a.id",
        )
        .unwrap();
    assert_eq!(
        r3.rows(),
        vec![
            vec![ScalarValue::Int64(10), ScalarValue::Null],
            vec![ScalarValue::Int64(20), ScalarValue::Int64(0)],
            vec![ScalarValue::Int64(30), ScalarValue::Int64(0)],
        ]
    );

    let r4 = eng
        .query_sql_serial(
            "SELECT a.id, (SELECT COUNT(*) FROM b WHERE b.k = a.k HAVING COUNT(*) > 0) \
             FROM a ORDER BY a.id",
        )
        .unwrap();
    assert_eq!(
        r4.rows(),
        vec![
            vec![ScalarValue::Int64(10), ScalarValue::Int64(2)],
            vec![ScalarValue::Int64(20), ScalarValue::Null],
            vec![ScalarValue::Int64(30), ScalarValue::Null],
        ]
    );
}

#[test]
fn using_natural_join_recursive_cte_modifiers_case_insensitive_estimates_and_project_folding() {
    let left = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([("k", LogicalType::Int64), ("va", LogicalType::Utf8)]),
            &[
                vec![ScalarValue::Int64(1), ScalarValue::Utf8("a1".into())],
                vec![ScalarValue::Int64(2), ScalarValue::Utf8("a2".into())],
            ],
        )
        .unwrap(),
    );
    let right = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([("k", LogicalType::Int64), ("vb", LogicalType::Utf8)]),
            &[
                vec![ScalarValue::Int64(2), ScalarValue::Utf8("b2".into())],
                vec![ScalarValue::Int64(3), ScalarValue::Utf8("b3".into())],
            ],
        )
        .unwrap(),
    );
    let eng = QueryEngine::new()
        .with_table("a", left)
        .with_table("b", right);

    let full_using = eng
        .query_sql_serial("SELECT k, va, vb FROM a FULL OUTER JOIN b USING (k) ORDER BY k")
        .unwrap();
    assert_eq!(
        full_using.rows(),
        vec![
            vec![
                ScalarValue::Int64(1),
                ScalarValue::Utf8("a1".into()),
                ScalarValue::Null,
            ],
            vec![
                ScalarValue::Int64(2),
                ScalarValue::Utf8("a2".into()),
                ScalarValue::Utf8("b2".into()),
            ],
            vec![
                ScalarValue::Int64(3),
                ScalarValue::Null,
                ScalarValue::Utf8("b3".into()),
            ],
        ]
    );

    let nat = eng
        .query_sql_serial("SELECT * FROM a NATURAL JOIN b ORDER BY k")
        .unwrap();
    assert_eq!(nat.column_names, vec!["k", "va", "vb"]);
    assert_eq!(
        nat.rows(),
        vec![vec![
            ScalarValue::Int64(2),
            ScalarValue::Utf8("a2".into()),
            ScalarValue::Utf8("b2".into()),
        ]]
    );

    // Recursive CTE with ORDER BY / LIMIT / OFFSET on CTE body.
    let rec = eng
        .query_sql_serial(
            "WITH RECURSIVE r(n) AS (\
                SELECT 1 UNION ALL SELECT n + 1 FROM r WHERE n < 10 \
                ORDER BY n DESC LIMIT 3 OFFSET 1\
             ) SELECT n FROM r",
        )
        .unwrap();
    assert_eq!(
        rec.rows(),
        vec![
            vec![ScalarValue::Int64(9)],
            vec![ScalarValue::Int64(8)],
            vec![ScalarValue::Int64(7)],
        ]
    );

    // Case-insensitive source_row_estimates lookup enables join reorder + dynamic filters.
    let dim = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([("id", LogicalType::Int64), ("tag", LogicalType::Utf8)]),
            &[vec![ScalarValue::Int64(1), ScalarValue::Utf8("x".into())]],
        )
        .unwrap(),
    );
    let fact_rows: Vec<_> = (0..100i64)
        .map(|i| vec![ScalarValue::Int64(i), ScalarValue::Int64(i * 10)])
        .collect();
    let fact = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([("id", LogicalType::Int64), ("val", LogicalType::Int64)]),
            &fact_rows,
        )
        .unwrap(),
    );
    let jeng = QueryEngine::new()
        .with_table("dim", dim)
        .with_table("fact", fact);
    let jplan = jeng
        .compile_sql("SELECT Fact.id, Dim.tag FROM Dim INNER JOIN Fact ON Dim.id = Fact.id")
        .unwrap();
    assert!(jplan.optimized.stats.joins_reordered >= 1);
    assert!(jplan.optimized.stats.dynamic_filters_enabled >= 1);

    // Bare-column pre-agg + identity post-agg projects are folded away completely.
    let agg_plan = jeng
        .compile_sql("SELECT id, SUM(val) AS s FROM fact GROUP BY id")
        .unwrap();
    let explain = agg_plan.format_explain();
    let phys = explain
        .split("== Optimized Physical Plan ==")
        .nth(1)
        .unwrap();
    assert!(
        !phys.contains("Project["),
        "expected redundant projects folded away:\n{phys}"
    );

    // NDJSON multi-line schema sniffing + adaptive numeric + prefilter pushdown.
    #[cfg(feature = "fmt-json")]
    {
        let ndjson = b"{\"id\":1,\"tag\":\"a\"}\n{\"id\":2.5,\"tag\":\"b\",\"extra\":\"ok\"}\n";
        let src = Arc::new(NdjsonTableSource::from_bytes(ndjson.to_vec()).unwrap());
        let neng = QueryEngine::new().with_primary(src);
        let nres = neng
            .query_sql_serial("SELECT id, extra FROM input WHERE tag = 'b'")
            .unwrap();
        assert_eq!(
            nres.rows(),
            vec![vec![
                ScalarValue::Float64(2.5),
                ScalarValue::Utf8("ok".into()),
            ]]
        );
    }
}

#[test]
fn sql_decimal_casts_union_null_schema_using_mixed_keys_and_grouping_sets() {
    // 1. Scaled Decimal casts to Double / BigInt / Varchar + Float64 -> Decimal overflow checks.
    let eng = QueryEngine::new();
    let dec_cast = eng
        .query_sql_serial(
            "SELECT \
                CAST(CAST('12.34' AS DECIMAL(10, 2)) AS DOUBLE), \
                CAST(CAST('12.34' AS DECIMAL(10, 2)) AS BIGINT), \
                CAST(CAST('12.50' AS DECIMAL(10, 2)) AS BIGINT), \
                CAST(CAST('-12.60' AS DECIMAL(10, 2)) AS BIGINT), \
                CAST(CAST('12.34' AS DECIMAL(10, 2)) AS VARCHAR), \
                CAST(CAST('-0.05' AS DECIMAL(10, 2)) AS VARCHAR), \
                TRY_CAST(1e40 AS DECIMAL(10, 2)), \
                TRY_CAST(1000.0 AS DECIMAL(5, 2))",
        )
        .unwrap();
    assert_eq!(
        dec_cast.rows(),
        vec![vec![
            ScalarValue::Float64(12.34),
            ScalarValue::Int64(12),
            ScalarValue::Int64(13),
            ScalarValue::Int64(-13),
            ScalarValue::Utf8("12.34".into()),
            ScalarValue::Utf8("-0.05".into()),
            ScalarValue::Null,
            ScalarValue::Null,
        ]]
    );
    assert!(
        eng.query_sql_serial("SELECT CAST(1e40 AS DECIMAL(10, 2))")
            .is_err()
    );
    assert!(
        eng.query_sql_serial("SELECT CAST(1000.0 AS DECIMAL(5, 2))")
            .is_err()
    );

    // Sparse join on Decimal(10, 2) cast column (FlatI128 payload).
    let sparse_dec = eng
        .query_sql_serial(
            "SELECT a.k, CAST(b.d AS VARCHAR) FROM (VALUES (0), (2000000)) a(k) \
             JOIN (SELECT k, CAST(v AS DECIMAL(10, 2)) AS d FROM (VALUES (0, 1), (2000000, 2)) t(k, v)) b \
             ON a.k = b.k ORDER BY a.k",
        )
        .unwrap();
    assert_eq!(
        sparse_dec.rows(),
        vec![
            vec![ScalarValue::Int64(0), ScalarValue::Utf8("1.00".into())],
            vec![
                ScalarValue::Int64(2_000_000),
                ScalarValue::Utf8("2.00".into()),
            ],
        ]
    );

    // 2. UNION / UNION ALL where branch 1 folds to runtime LogicalType::Null.
    let t = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([
                ("a", LogicalType::Int64),
                ("b", LogicalType::Int64),
                ("c", LogicalType::Int64),
            ]),
            &[
                vec![
                    ScalarValue::Int64(1),
                    ScalarValue::Int64(10),
                    ScalarValue::Int64(100),
                ],
                vec![
                    ScalarValue::Int64(1),
                    ScalarValue::Int64(20),
                    ScalarValue::Int64(200),
                ],
                vec![
                    ScalarValue::Int64(2),
                    ScalarValue::Int64(10),
                    ScalarValue::Int64(300),
                ],
            ],
        )
        .unwrap(),
    );
    let eng_t = QueryEngine::new().with_table("t", t);
    let u_all = eng_t
        .query_sql_serial(
            "SELECT CASE WHEN 1=1 THEN NULL ELSE 1 END AS x \
             UNION ALL SELECT 2 AS x ORDER BY x ASC NULLS LAST",
        )
        .unwrap();
    assert_eq!(
        u_all.rows(),
        vec![vec![ScalarValue::Int64(2)], vec![ScalarValue::Null]]
    );
    let u_dist = eng_t
        .query_sql_serial(
            "SELECT CASE WHEN 1=1 THEN NULL ELSE 1 END AS x \
             UNION SELECT 2 AS x ORDER BY x ASC NULLS LAST",
        )
        .unwrap();
    assert_eq!(
        u_dist.rows(),
        vec![vec![ScalarValue::Int64(2)], vec![ScalarValue::Null]]
    );
    let u_arith = eng_t
        .query_sql_serial(
            "SELECT NULL + a AS x FROM t UNION ALL SELECT a AS x FROM t ORDER BY x ASC NULLS LAST",
        )
        .unwrap();
    assert_eq!(
        u_arith.rows(),
        vec![
            vec![ScalarValue::Int64(1)],
            vec![ScalarValue::Int64(1)],
            vec![ScalarValue::Int64(2)],
            vec![ScalarValue::Null],
            vec![ScalarValue::Null],
            vec![ScalarValue::Null],
        ]
    );

    // 3. JOIN USING / NATURAL JOIN with mixed-type keys and qualified key refs.
    let ja = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([("id", LogicalType::Int64), ("x", LogicalType::Int64)]),
            &[
                vec![ScalarValue::Int64(1), ScalarValue::Int64(10)],
                vec![ScalarValue::Int64(2), ScalarValue::Int64(20)],
            ],
        )
        .unwrap(),
    );
    let jb = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([("id", LogicalType::Float64), ("y", LogicalType::Int64)]),
            &[
                vec![ScalarValue::Float64(2.0), ScalarValue::Int64(200)],
                vec![ScalarValue::Float64(3.0), ScalarValue::Int64(300)],
            ],
        )
        .unwrap(),
    );
    let ti64 = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([("a", LogicalType::Int64)]),
            &[vec![ScalarValue::Int64(1)], vec![ScalarValue::Int64(2)]],
        )
        .unwrap(),
    );
    let ti32 = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([("a", LogicalType::Int32)]),
            &[vec![ScalarValue::Int32(2)], vec![ScalarValue::Int32(3)]],
        )
        .unwrap(),
    );
    let eng_j = QueryEngine::new()
        .with_table("ja", ja)
        .with_table("jb", jb)
        .with_table("ti64", ti64)
        .with_table("ti32", ti32);
    let fj = eng_j
        .query_sql_serial("SELECT * FROM ja FULL JOIN jb USING (id) ORDER BY id")
        .unwrap();
    assert_eq!(
        fj.rows(),
        vec![
            vec![
                ScalarValue::Float64(1.0),
                ScalarValue::Int64(10),
                ScalarValue::Null,
            ],
            vec![
                ScalarValue::Float64(2.0),
                ScalarValue::Int64(20),
                ScalarValue::Int64(200),
            ],
            vec![
                ScalarValue::Float64(3.0),
                ScalarValue::Null,
                ScalarValue::Int64(300),
            ],
        ]
    );
    let fj_int = eng_j
        .query_sql_serial("SELECT * FROM ti64 FULL JOIN ti32 USING (a) ORDER BY a")
        .unwrap();
    assert_eq!(
        fj_int.rows(),
        vec![
            vec![ScalarValue::Int64(1)],
            vec![ScalarValue::Int64(2)],
            vec![ScalarValue::Int64(3)],
        ]
    );
    let qual_using = eng_j
        .query_sql_serial("SELECT ja.id, jb.id, y FROM ja JOIN jb USING (id) ORDER BY ja.id")
        .unwrap();
    assert_eq!(
        qual_using.rows(),
        vec![vec![
            ScalarValue::Float64(2.0),
            ScalarValue::Float64(2.0),
            ScalarValue::Int64(200),
        ]]
    );

    // 4. GROUP BY a, ROLLUP(b) / CUBE(b) / GROUPING SETS(...) + ordered GROUPING(b, a).
    let grp_roll = eng_t
        .query_sql_serial(
            "SELECT a, b, COUNT(*) FROM t GROUP BY a, ROLLUP(b) ORDER BY a ASC NULLS LAST, b ASC NULLS LAST",
        )
        .unwrap();
    assert_eq!(
        grp_roll.rows(),
        vec![
            vec![
                ScalarValue::Int64(1),
                ScalarValue::Int64(10),
                ScalarValue::Int64(1),
            ],
            vec![
                ScalarValue::Int64(1),
                ScalarValue::Int64(20),
                ScalarValue::Int64(1),
            ],
            vec![
                ScalarValue::Int64(1),
                ScalarValue::Null,
                ScalarValue::Int64(2),
            ],
            vec![
                ScalarValue::Int64(2),
                ScalarValue::Int64(10),
                ScalarValue::Int64(1),
            ],
            vec![
                ScalarValue::Int64(2),
                ScalarValue::Null,
                ScalarValue::Int64(1),
            ],
        ]
    );
    let grp_cube = eng_t
        .query_sql_serial(
            "SELECT a, b, COUNT(*) FROM t GROUP BY a, CUBE(b) ORDER BY a ASC NULLS LAST, b ASC NULLS LAST",
        )
        .unwrap();
    assert_eq!(grp_cube.rows(), grp_roll.rows());

    let grp_order = eng_t
        .query_sql_serial(
            "SELECT a, b, GROUPING(a, b) AS gab, GROUPING(b, a) AS gba \
             FROM t GROUP BY ROLLUP(a, b) ORDER BY a ASC NULLS LAST, b ASC NULLS LAST",
        )
        .unwrap();
    assert_eq!(
        grp_order.rows(),
        vec![
            vec![
                ScalarValue::Int64(1),
                ScalarValue::Int64(10),
                ScalarValue::Int64(0),
                ScalarValue::Int64(0),
            ],
            vec![
                ScalarValue::Int64(1),
                ScalarValue::Int64(20),
                ScalarValue::Int64(0),
                ScalarValue::Int64(0),
            ],
            vec![
                ScalarValue::Int64(1),
                ScalarValue::Null,
                ScalarValue::Int64(1),
                ScalarValue::Int64(2),
            ],
            vec![
                ScalarValue::Int64(2),
                ScalarValue::Int64(10),
                ScalarValue::Int64(0),
                ScalarValue::Int64(0),
            ],
            vec![
                ScalarValue::Int64(2),
                ScalarValue::Null,
                ScalarValue::Int64(1),
                ScalarValue::Int64(2),
            ],
            vec![
                ScalarValue::Null,
                ScalarValue::Null,
                ScalarValue::Int64(3),
                ScalarValue::Int64(3),
            ],
        ]
    );
}

#[test]
fn sql_decorrelation_scoping_aliases_pivot_budget_and_xml_embed() {
    use stury::host::{CancelToken, InlineExecutor, NoopClock};
    use stury::ops::query::TableSource;

    struct AlwaysCancel;
    impl CancelToken for AlwaysCancel {
        fn is_cancelled(&self) -> bool {
            true
        }
    }

    let t: Arc<dyn TableSource> = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([
                ("a", LogicalType::Int64),
                ("b", LogicalType::Int64),
                ("c", LogicalType::Int64),
            ]),
            &[
                vec![
                    ScalarValue::Int64(1),
                    ScalarValue::Int64(10),
                    ScalarValue::Int64(100),
                ],
                vec![
                    ScalarValue::Int64(1),
                    ScalarValue::Int64(20),
                    ScalarValue::Int64(200),
                ],
                vec![
                    ScalarValue::Int64(2),
                    ScalarValue::Int64(10),
                    ScalarValue::Int64(300),
                ],
            ],
        )
        .unwrap(),
    );
    let o = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([("id", LogicalType::Int64)]),
            &[vec![ScalarValue::Int64(1)], vec![ScalarValue::Int64(3)]],
        )
        .unwrap(),
    );
    let t_null = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([("k", LogicalType::Int64), ("v", LogicalType::Int64)]),
            &[vec![ScalarValue::Int64(1), ScalarValue::Int64(10)]],
        )
        .unwrap(),
    );
    let eng = QueryEngine::new()
        .with_table("t", Arc::clone(&t))
        .with_table("o", o)
        .with_table("t_null", t_null);

    // 1. ORDER BY unprojected column with null_missing_columns = true.
    let mut nm_opts = QueryOptions::default();
    nm_opts.sql.null_missing_columns = true;
    let eng_nm = QueryEngine::new()
        .with_table("t", Arc::clone(&t))
        .with_options(nm_opts);
    let ord_nm = eng_nm
        .query_sql_serial("SELECT c FROM t ORDER BY b DESC, c DESC")
        .unwrap();
    assert_eq!(
        ord_nm.rows(),
        vec![
            vec![ScalarValue::Int64(200)],
            vec![ScalarValue::Int64(300)],
            vec![ScalarValue::Int64(100)],
        ]
    );

    // 2. Correlated subquery with ROLLUP preserves empty-group grand-total row.
    let corr_roll = eng
        .query_sql_serial(
            "SELECT o.id, \
             (SELECT COUNT(*) FROM t_null WHERE t_null.k = o.id GROUP BY ROLLUP(t_null.v) LIMIT 1) AS cnt \
             FROM o ORDER BY o.id",
        )
        .unwrap();
    assert_eq!(
        corr_roll.rows(),
        vec![
            vec![ScalarValue::Int64(1), ScalarValue::Int64(1)],
            vec![ScalarValue::Int64(3), ScalarValue::Int64(0)],
        ]
    );

    // 3. Identity project folding preserves aliases on TopK, Sort, Distinct, Filter, RecursiveCte.
    let r_topk = eng
        .query_sql_serial("SELECT a AS renamed_a FROM (SELECT a FROM t ORDER BY a LIMIT 2)")
        .unwrap();
    assert_eq!(r_topk.column_names, vec!["renamed_a"]);
    let r_flt = eng
        .query_sql_serial("SELECT a AS renamed_a FROM (SELECT a FROM t WHERE a + 0 > 0)")
        .unwrap();
    assert_eq!(r_flt.column_names, vec!["renamed_a"]);
    let r_dist = eng
        .query_sql_serial("SELECT a AS renamed_a FROM (SELECT DISTINCT a FROM t)")
        .unwrap();
    assert_eq!(r_dist.column_names, vec!["renamed_a"]);
    let r_sort = eng
        .query_sql_serial("SELECT a AS renamed_a FROM (SELECT a FROM t ORDER BY a)")
        .unwrap();
    assert_eq!(r_sort.column_names, vec!["renamed_a"]);
    let r_rec = eng
        .query_sql_serial(
            "WITH RECURSIVE r(n, v) AS (\
                SELECT 1, 2 UNION ALL SELECT n + 1, v + 1 FROM r WHERE n < 3\
             ) SELECT n AS my_n, v AS my_v FROM r",
        )
        .unwrap();
    assert_eq!(r_rec.column_names, vec!["my_n", "my_v"]);

    // 4. JOIN ... ON subquery, nested IN/ANY LHS subquery, and short-circuited / guarded CASE subquery.
    let join_on_sub = eng
        .query_sql_serial(
            "SELECT t1.a FROM t t1 JOIN t t2 ON t1.a = t2.a AND t1.b IN (SELECT b FROM t) ORDER BY t1.a",
        )
        .unwrap();
    assert_eq!(join_on_sub.rows().len(), 5);
    let left_on_sub = eng
        .query_sql_serial(
            "SELECT t1.a, t2.b FROM t t1 LEFT JOIN t t2 ON t1.a = t2.a AND t1.b IN (SELECT b FROM t WHERE b = 20) ORDER BY t1.a, t1.c, t2.b ASC NULLS LAST",
        )
        .unwrap();
    assert_eq!(left_on_sub.rows().len(), 4);

    let nested_in = eng
        .query_sql_serial("SELECT (SELECT 1) IN (SELECT a FROM t)")
        .unwrap();
    assert_eq!(nested_in.rows(), vec![vec![ScalarValue::Bool(true)]]);
    let nested_any = eng
        .query_sql_serial(
            "SELECT a FROM t WHERE (SELECT MIN(a) FROM t) < ANY (SELECT a FROM t) ORDER BY a, b",
        )
        .unwrap();
    assert_eq!(nested_any.rows().len(), 3);

    let case_false = eng
        .query_sql_serial("SELECT CASE WHEN false THEN (SELECT a FROM t) ELSE 0 END")
        .unwrap();
    assert_eq!(case_false.rows(), vec![vec![ScalarValue::Int64(0)]]);
    let case_guard = eng
        .query_sql_serial(
            "SELECT o.id, CASE WHEN o.id = 3 THEN (SELECT a FROM t WHERE t.a = 2) ELSE 0 END \
             FROM o ORDER BY o.id",
        )
        .unwrap();
    assert_eq!(
        case_guard.rows(),
        vec![
            vec![ScalarValue::Int64(1), ScalarValue::Int64(0)],
            vec![ScalarValue::Int64(3), ScalarValue::Int64(2)],
        ]
    );
    let case_guard_multi = eng
        .query_sql_serial(
            "SELECT o.id, CASE WHEN o.id = 3 THEN (SELECT c FROM t WHERE t.a = 2) \
             ELSE (SELECT c FROM t WHERE t.a = 1) END FROM o WHERE o.id = 3",
        )
        .unwrap();
    assert_eq!(
        case_guard_multi.rows(),
        vec![vec![ScalarValue::Int64(3), ScalarValue::Int64(300)]]
    );

    // 5. Scoping: SELECT DISTINCT qualified ORDER BY, DISTINCT ON input scope, QUALIFY agg, ORDER BY window.
    let dist_qual = eng
        .query_sql_serial("SELECT DISTINCT t.a FROM t ORDER BY t.a")
        .unwrap();
    assert_eq!(
        dist_qual.rows(),
        vec![vec![ScalarValue::Int64(1)], vec![ScalarValue::Int64(2)]]
    );
    let dist_on = eng
        .query_sql_serial("SELECT DISTINCT ON (a) b AS a, a AS orig_a FROM t ORDER BY a, orig_a")
        .unwrap();
    assert_eq!(
        dist_on.rows(),
        vec![
            vec![ScalarValue::Int64(10), ScalarValue::Int64(1)],
            vec![ScalarValue::Int64(10), ScalarValue::Int64(2)],
        ]
    );
    let qual_agg = eng
        .query_sql_serial(
            "SELECT a, SUM(b) AS s FROM t GROUP BY a QUALIFY ROW_NUMBER() OVER (ORDER BY SUM(b) DESC) = 1",
        )
        .unwrap();
    assert_eq!(
        qual_agg.rows(),
        vec![vec![
            ScalarValue::Int64(1),
            ScalarValue::Decimal128 {
                value: 30,
                precision: 38,
                scale: 0,
            },
        ]]
    );
    let ord_win = eng
        .query_sql_serial("SELECT a, b FROM t ORDER BY ROW_NUMBER() OVER (ORDER BY c DESC)")
        .unwrap();
    assert_eq!(
        ord_win.rows(),
        vec![
            vec![ScalarValue::Int64(2), ScalarValue::Int64(10)],
            vec![ScalarValue::Int64(1), ScalarValue::Int64(20)],
            vec![ScalarValue::Int64(1), ScalarValue::Int64(10)],
        ]
    );

    // 6. Dynamic PIVOT enforces BudgetPool and CancelToken.
    let mut piv_rows = Vec::with_capacity(400);
    for i in 0..400i64 {
        piv_rows.push(vec![
            ScalarValue::Int64(i),
            ScalarValue::Int64(i),
            ScalarValue::Int64(1),
        ]);
    }
    let piv_tbl = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([
                ("g", LogicalType::Int64),
                ("k", LogicalType::Int64),
                ("v", LogicalType::Int64),
            ]),
            &piv_rows,
        )
        .unwrap(),
    );
    let mut piv_opts = QueryOptions::default();
    piv_opts.engine.memory_limit = 256 * 1024;
    let piv_eng = QueryEngine::new()
        .with_table("p", piv_tbl)
        .with_options(piv_opts);
    let piv_err = piv_eng
        .query_sql_serial("PIVOT p ON k USING SUM(v) GROUP BY g")
        .unwrap_err();
    assert!(
        format!("{piv_err:?}").contains("OutOfMemory"),
        "expected OutOfMemory from budgeted dynamic pivot, got: {piv_err:?}"
    );
    let piv_plan = piv_eng
        .compile_sql("PIVOT p ON k USING SUM(v) GROUP BY g")
        .unwrap();
    assert!(
        piv_eng
            .execute(&piv_plan, &InlineExecutor, &AlwaysCancel, &NoopClock)
            .is_err()
    );

    // 7. Large ORDER BY ordinal beyond u32::MAX fails cleanly without panic.
    assert!(
        eng.query_sql_serial("SELECT a FROM t ORDER BY 4294967296")
            .is_err()
    );

    // 8. Direct zero-CST XML parse in NavEmbedProvider (`~xpath{...}` / `~css{...}`).
    #[cfg(feature = "fmt-xml")]
    {
        use stury::model::columnar::VectorBatch;
        use stury::ops::query::EmbedRegistry;

        let xml_batches = eng
            .query_sql_serial("SELECT '<root><item>alpha</item><item>beta</item></root>'")
            .unwrap()
            .batches;
        let reg = EmbedRegistry::with_builtins();
        let (_, x_batches) = reg
            .get("xpath")
            .unwrap()
            .eval_embed("xpath", "//item/text()", &xml_batches)
            .unwrap();
        let x_vals: Vec<_> = x_batches
            .iter()
            .flat_map(|b| (0..b.len()).map(|r| b.columns[0].slice_row_typed_scalar(r)))
            .collect();
        assert_eq!(
            x_vals,
            vec![
                ScalarValue::Utf8("alpha".into()),
                ScalarValue::Utf8("beta".into()),
            ]
        );
        let (_, c_batches) = reg
            .get("css")
            .unwrap()
            .eval_embed("css", "item", &xml_batches)
            .unwrap();
        let c_len: usize = c_batches.iter().map(VectorBatch::len).sum();
        assert_eq!(c_len, 2);
    }
}

#[test]
fn outer_join_nested_in_case_temporal_cast_and_pivot_aliases() {
    use stury::model::columnar::TimeUnit;

    // 2. Outer JOIN ... ON with nested-LHS IN subquery (Repro A & Repro B) + dead CASE branch.
    let t1 = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([("a", LogicalType::Int64)]),
            &[
                vec![ScalarValue::Int64(1)],
                vec![ScalarValue::Int64(2)],
                vec![ScalarValue::Int64(3)],
            ],
        )
        .unwrap(),
    );
    let t2 = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([("a", LogicalType::Int64), ("b", LogicalType::Int64)]),
            &[
                vec![ScalarValue::Int64(1), ScalarValue::Int64(10)],
                vec![ScalarValue::Int64(2), ScalarValue::Int64(20)],
            ],
        )
        .unwrap(),
    );
    let t3 = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([("k", LogicalType::Int64), ("b", LogicalType::Int64)]),
            &[
                vec![ScalarValue::Int64(10), ScalarValue::Int64(100)],
                vec![ScalarValue::Int64(10), ScalarValue::Int64(105)],
                vec![ScalarValue::Int64(20), ScalarValue::Int64(200)],
            ],
        )
        .unwrap(),
    );
    let t4 = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([("b", LogicalType::Int64)]),
            &[vec![ScalarValue::Int64(105)], vec![ScalarValue::Int64(106)]],
        )
        .unwrap(),
    );
    let eng = QueryEngine::new()
        .with_table("t1", t1)
        .with_table("t2", t2)
        .with_table("t3", t3)
        .with_table("t4", t4);

    // Repro A: right-correlated scalar subquery directly as LHS of IN in LEFT JOIN ON.
    let ra = eng
        .query_sql_serial(
            "SELECT t1.a, t2.a FROM t1 LEFT JOIN t2 \
             ON t1.a = t2.a AND (SELECT MAX(t3.b) FROM t3 WHERE t3.k = t2.b) IN (SELECT b FROM t4) \
             ORDER BY t1.a",
        )
        .unwrap();
    assert_eq!(
        ra.rows(),
        vec![
            vec![ScalarValue::Int64(1), ScalarValue::Int64(1)],
            vec![ScalarValue::Int64(2), ScalarValue::Null],
            vec![ScalarValue::Int64(3), ScalarValue::Null],
        ]
    );

    // Repro B: right-side column + nested right-correlated scalar subquery as LHS of IN.
    // For t2(a=1, b=10): 1 + MAX(100,105) = 106 IN {105, 106} -> match!
    // For t2(a=2, b=20): 2 + 200 = 202 NOT IN {105, 106} -> NULL!
    let rb = eng
        .query_sql_serial(
            "SELECT t1.a, t2.a FROM t1 LEFT JOIN t2 \
             ON t1.a = t2.a AND (t2.a + (SELECT MAX(t3.b) FROM t3 WHERE t3.k = t2.b)) IN (SELECT b FROM t4) \
             ORDER BY t1.a",
        )
        .unwrap();
    assert_eq!(
        rb.rows(),
        vec![
            vec![ScalarValue::Int64(1), ScalarValue::Int64(1)],
            vec![ScalarValue::Int64(2), ScalarValue::Null],
            vec![ScalarValue::Int64(3), ScalarValue::Null],
        ]
    );

    // Dead CASE branch in outer JOIN ON must NOT spuriously throw CardinalityViolation (t3 has 3 rows).
    let rc_left = eng
        .query_sql_serial(
            "SELECT t1.a, t2.a FROM t1 LEFT JOIN t2 \
             ON t1.a = t2.a AND CASE WHEN t1.a > 100 THEN (SELECT b FROM t3) = 1 ELSE true END \
             ORDER BY t1.a",
        )
        .unwrap();
    assert_eq!(
        rc_left.rows(),
        vec![
            vec![ScalarValue::Int64(1), ScalarValue::Int64(1)],
            vec![ScalarValue::Int64(2), ScalarValue::Int64(2)],
            vec![ScalarValue::Int64(3), ScalarValue::Null],
        ]
    );
    let rc_right = eng
        .query_sql_serial(
            "SELECT t1.a, t2.a FROM t1 LEFT JOIN t2 \
             ON t1.a = t2.a AND CASE WHEN t2.a > 100 THEN (SELECT b FROM t3) = 1 ELSE true END \
             ORDER BY t1.a",
        )
        .unwrap();
    assert_eq!(rc_right.rows(), rc_left.rows());

    // 6. CAST(Date32 / Timestamp64 AS VARCHAR) formats ISO-8601 strings (not raw epoch ints).
    let lit_cast = eng
        .query_sql_serial(
            "SELECT CAST(CAST('2024-01-01' AS DATE) AS VARCHAR), \
                    CAST(CAST('2024-01-01T00:00:00' AS TIMESTAMP) AS VARCHAR)",
        )
        .unwrap();
    assert_eq!(
        lit_cast.rows(),
        vec![vec![
            ScalarValue::Utf8("2024-01-01".into()),
            ScalarValue::Utf8("2024-01-01 00:00:00".into()),
        ]]
    );
    let dt_tbl = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([
                ("d", LogicalType::Date32),
                (
                    "ts",
                    LogicalType::Timestamp64 {
                        unit: TimeUnit::Millisecond,
                        tz_id: 0,
                    },
                ),
            ]),
            &[
                vec![
                    ScalarValue::Date32(19723),
                    ScalarValue::Timestamp64 {
                        ticks: 1_704_067_200_000,
                        tz_id: 0,
                        unit: TimeUnit::Millisecond,
                    },
                ],
                vec![ScalarValue::Null, ScalarValue::Null],
            ],
        )
        .unwrap(),
    );
    let dt_eng = QueryEngine::new().with_table("dt", dt_tbl);
    let col_cast = dt_eng
        .query_sql_serial("SELECT CAST(d AS VARCHAR), CAST(ts AS VARCHAR) FROM dt")
        .unwrap();
    assert_eq!(
        col_cast.rows(),
        vec![
            vec![
                ScalarValue::Utf8("2024-01-01".into()),
                ScalarValue::Utf8("2024-01-01 00:00:00".into()),
            ],
            vec![ScalarValue::Null, ScalarValue::Null],
        ]
    );

    // 7. PlanOp::Unpivot and PlanOp::Pivot preserve SELECT output aliases after simplify_projects.
    let unp_tbl = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([
                ("id", LogicalType::Int64),
                ("a", LogicalType::Int64),
                ("b", LogicalType::Int64),
            ]),
            &[vec![
                ScalarValue::Int64(1),
                ScalarValue::Int64(10),
                ScalarValue::Int64(20),
            ]],
        )
        .unwrap(),
    );
    let piv_rows: Vec<Vec<ScalarValue>> = (0..22)
        .map(|i| {
            vec![
                ScalarValue::Int64(1),
                ScalarValue::Utf8(format!("k{i}")),
                ScalarValue::Int64(i as i64),
            ]
        })
        .collect();
    let piv_tbl = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([
                ("g", LogicalType::Int64),
                ("k", LogicalType::Utf8),
                ("v", LogicalType::Int64),
            ]),
            &piv_rows,
        )
        .unwrap(),
    );
    let pu_eng = QueryEngine::new()
        .with_table("t", unp_tbl)
        .with_table("p", piv_tbl);
    let unp_res = pu_eng
        .query_sql_serial(
            "SELECT id AS renamed_id, k AS renamed_k, v AS renamed_v \
             FROM (UNPIVOT t ON a, b INTO NAME k VALUE v)",
        )
        .unwrap();
    assert_eq!(
        unp_res.column_names,
        vec!["renamed_id", "renamed_k", "renamed_v"]
    );
    assert_eq!(unp_res.rows().len(), 2);

    // Static PIVOT with <= 20 IN values (lowered) and > 20 IN values (stays PlanOp::Pivot).
    let in_list_22 = (0..22)
        .map(|i| format!("'k{i}'"))
        .collect::<Vec<_>>()
        .join(", ");
    let sel_list_22 = (0..22)
        .map(|i| format!("\"k{i}\" AS c{i}"))
        .collect::<Vec<_>>()
        .join(", ");
    let piv_res = pu_eng
        .query_sql_serial(&format!(
            "SELECT g AS grp, {sel_list_22} FROM (PIVOT p ON k IN ({in_list_22}) USING SUM(v) GROUP BY g)"
        ))
        .unwrap();
    let mut exp_names = vec![String::from("grp")];
    exp_names.extend((0..22).map(|i| format!("c{i}")));
    assert_eq!(piv_res.column_names, exp_names);
    assert_eq!(piv_res.rows().len(), 1);
}

#[test]
fn sort_nan_struct_order_and_decimal_overflow() {
    use stury::engine::{EngineError, sort_batches, topk_batches};
    use stury::host::{InlineExecutor, NeverCancel};
    use stury::ir::{CmpMode, SortKey};
    use stury::model::columnar::{ColumnData, ColumnVector, ValidityBitmap, VectorBatch};
    use stury::ops::query::QueryError;

    let eng = QueryEngine::new();

    // List sort and TopK with mixed NULL elements must not panic and must agree.
    let list_asc = eng
        .query_sql_serial(
            "SELECT x FROM (VALUES ([1, 2]), ([1, NULL]), ([1, 1])) t(x) ORDER BY x ASC",
        )
        .unwrap();
    assert_eq!(
        list_asc.rows(),
        vec![
            vec![ScalarValue::List(vec![
                ScalarValue::Int64(1),
                ScalarValue::Int64(1),
            ])],
            vec![ScalarValue::List(vec![
                ScalarValue::Int64(1),
                ScalarValue::Int64(2),
            ])],
            vec![ScalarValue::List(vec![
                ScalarValue::Int64(1),
                ScalarValue::Null,
            ])],
        ]
    );
    let list_desc = eng
        .query_sql_serial(
            "SELECT x FROM (VALUES ([1, 2]), ([1, NULL]), ([1, 1])) t(x) ORDER BY x DESC",
        )
        .unwrap();
    let list_desc_top1 = eng
        .query_sql_serial(
            "SELECT x FROM (VALUES ([1, 2]), ([1, NULL]), ([1, 1])) t(x) ORDER BY x DESC LIMIT 1",
        )
        .unwrap();
    let list_desc_top3 = eng
        .query_sql_serial(
            "SELECT x FROM (VALUES ([1, 2]), ([1, NULL]), ([1, 1])) t(x) ORDER BY x DESC LIMIT 3",
        )
        .unwrap();
    assert_eq!(list_desc.rows(), list_desc_top3.rows());
    assert_eq!(list_desc_top1.rows()[0], list_desc.rows()[0]);
    assert_eq!(
        list_desc_top1.rows()[0][0],
        ScalarValue::List(vec![ScalarValue::Int64(1), ScalarValue::Null])
    );

    let dense_batch = |col: ColumnVector<'static>, raw_len: usize| VectorBatch {
        columns: vec![col],
        sel: None,
        raw_len,
        batch_seq: 0,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    };

    // Struct sort and TopK with mixed inner and outer NULLs must preserve child ValidityBitmap.
    let mut b_bm = ValidityBitmap::all_valid(3);
    b_bm.set_null(0);
    let mut outer_bm = ValidityBitmap::all_valid(3);
    outer_bm.set_null(1);
    let st_ty = LogicalType::Struct(Arc::from([
        ("a".into(), LogicalType::Int64),
        ("b".into(), LogicalType::Int64),
    ]));
    let st_col = ColumnVector::with_validity(
        st_ty,
        ColumnData::Struct {
            fields: vec![
                (
                    "a".into(),
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 0, 1])),
                ),
                (
                    "b".into(),
                    ColumnVector::with_validity(
                        LogicalType::Int64,
                        ColumnData::FlatI64(vec![0, 0, 2]),
                        Some(b_bm),
                    ),
                ),
            ],
            len: 3,
        },
        Some(outer_bm),
    );
    let st_batch = dense_batch(st_col, 3);
    for key in [SortKey::asc(0), SortKey::desc(0)] {
        let sorted = sort_batches(
            std::slice::from_ref(&st_batch),
            &[key],
            CmpMode::Sql3vl,
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        let topk =
            topk_batches(std::slice::from_ref(&st_batch), &[key], 3, CmpMode::Sql3vl).unwrap();
        let s_vals: Vec<ScalarValue> = sorted
            .iter()
            .flat_map(|b| (0..b.len()).map(|r| b.columns[0].slice_row_typed_scalar(r)))
            .collect();
        let t_vals: Vec<ScalarValue> = topk
            .iter()
            .flat_map(|b| (0..b.len()).map(|r| b.columns[0].slice_row_typed_scalar(r)))
            .collect();
        assert_eq!(s_vals, t_vals, "Sort vs TopK struct mismatch for {key:?}");
    }

    // Struct comparison uses declaration order under Sql3vl and key order under JqTotalOrder.
    let za_ty = LogicalType::Struct(Arc::from([
        ("z".into(), LogicalType::Int64),
        ("a".into(), LogicalType::Int64),
    ]));
    let za_col = ColumnVector::new(
        za_ty,
        ColumnData::Struct {
            fields: vec![
                (
                    "z".into(),
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2])),
                ),
                (
                    "a".into(),
                    ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![2, 1])),
                ),
            ],
            len: 2,
        },
    );
    let za_batch = dense_batch(za_col, 2);
    let za_sql = sort_batches(
        std::slice::from_ref(&za_batch),
        &[SortKey::asc(0)],
        CmpMode::Sql3vl,
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let za_jq = sort_batches(
        std::slice::from_ref(&za_batch),
        &[SortKey::asc(0)],
        CmpMode::JqTotalOrder,
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(
        za_sql[0].columns[0].slice_row_typed_scalar(0),
        ScalarValue::Struct(vec![
            ("z".into(), ScalarValue::Int64(1)),
            ("a".into(), ScalarValue::Int64(2)),
        ])
    );
    assert_eq!(
        za_jq[0].columns[0].slice_row_typed_scalar(0),
        ScalarValue::Struct(vec![
            ("z".into(), ScalarValue::Int64(2)),
            ("a".into(), ScalarValue::Int64(1)),
        ])
    );

    // Float64(NaN) orders -inf < finite < +inf < NaN under Sql3vl (Sort, TopK, Window),
    // and NaN < -inf < finite < +inf under JqTotalOrder.
    let nan_asc = eng
        .query_sql_serial(
            "SELECT x FROM (VALUES (1.0), (CAST('NaN' AS DOUBLE)), (NULL), \
             (CAST('-Infinity' AS DOUBLE)), (CAST('Infinity' AS DOUBLE))) t(x) \
             ORDER BY x ASC NULLS LAST",
        )
        .unwrap();
    let asc_rows = nan_asc.rows();
    assert_eq!(asc_rows.len(), 5);
    assert_eq!(asc_rows[0][0], ScalarValue::Float64(f64::NEG_INFINITY));
    assert_eq!(asc_rows[1][0], ScalarValue::Float64(1.0));
    assert_eq!(asc_rows[2][0], ScalarValue::Float64(f64::INFINITY));
    assert!(matches!(asc_rows[3][0], ScalarValue::Float64(v) if v.is_nan()));
    assert_eq!(asc_rows[4][0], ScalarValue::Null);

    let nan_top1_desc = eng
        .query_sql_serial(
            "SELECT x FROM (VALUES (1.0), (CAST('NaN' AS DOUBLE)), \
             (CAST('-Infinity' AS DOUBLE)), (CAST('Infinity' AS DOUBLE))) t(x) \
             ORDER BY x DESC LIMIT 1",
        )
        .unwrap();
    assert!(matches!(nan_top1_desc.rows()[0][0], ScalarValue::Float64(v) if v.is_nan()));

    let nan_win = eng
        .query_sql_serial(
            "SELECT x, SUM(x) OVER (ORDER BY x ASC RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) \
             FROM (VALUES (10.0), (20.0), (CAST('NaN' AS DOUBLE))) t(x)",
        )
        .unwrap();
    let wrows = nan_win.rows();
    assert_eq!(
        wrows[0],
        vec![ScalarValue::Float64(10.0), ScalarValue::Float64(10.0)]
    );
    assert_eq!(
        wrows[1],
        vec![ScalarValue::Float64(20.0), ScalarValue::Float64(30.0)]
    );
    assert!(matches!(wrows[2][0], ScalarValue::Float64(v) if v.is_nan()));
    assert!(matches!(wrows[2][1], ScalarValue::Float64(v) if v.is_nan()));

    // JqTotalOrder keeps NaN < -inf < finite < +inf in both sort and TopK.
    let f_batch = dense_batch(
        ColumnVector::new(
            LogicalType::Float64,
            ColumnData::FlatF64(vec![1.0, f64::NAN, f64::NEG_INFINITY, f64::INFINITY]),
        ),
        4,
    );
    let jq_sorted = sort_batches(
        std::slice::from_ref(&f_batch),
        &[SortKey::asc(0)],
        CmpMode::JqTotalOrder,
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let jq_top1 = topk_batches(
        std::slice::from_ref(&f_batch),
        &[SortKey::asc(0)],
        1,
        CmpMode::JqTotalOrder,
    )
    .unwrap();
    assert!(matches!(
        jq_sorted[0].columns[0].slice_row_typed_scalar(0),
        ScalarValue::Float64(v) if v.is_nan()
    ));
    assert!(matches!(
        jq_top1[0].columns[0].slice_row_typed_scalar(0),
        ScalarValue::Float64(v) if v.is_nan()
    ));

    // Decimal(38, 0) SUM/AVG overflow returns EngineError::Overflow across ungrouped,
    // grouped, DISTINCT, and window paths without silent i128 wrap-around.
    for q in [
        "SELECT SUM(x) FROM (VALUES \
            (CAST('99999999999999999999999999999999999999' AS DECIMAL(38,0))), \
            (CAST('99999999999999999999999999999999999999' AS DECIMAL(38,0)))) t(x)",
        "SELECT AVG(x) FROM (VALUES \
            (CAST('99999999999999999999999999999999999999' AS DECIMAL(38,0))), \
            (CAST('99999999999999999999999999999999999999' AS DECIMAL(38,0)))) t(x)",
        "SELECT g, SUM(x) FROM (VALUES \
            (1, CAST('99999999999999999999999999999999999999' AS DECIMAL(38,0))), \
            (1, CAST('99999999999999999999999999999999999999' AS DECIMAL(38,0)))) t(g, x) GROUP BY g",
        "SELECT g, AVG(x) FROM (VALUES \
            (1, CAST('99999999999999999999999999999999999999' AS DECIMAL(38,0))), \
            (1, CAST('99999999999999999999999999999999999999' AS DECIMAL(38,0)))) t(g, x) GROUP BY g",
        "SELECT SUM(DISTINCT x) FROM (VALUES \
            (CAST('99999999999999999999999999999999999999' AS DECIMAL(38,0))), \
            (CAST('99999999999999999999999999999999999998' AS DECIMAL(38,0)))) t(x)",
        "SELECT SUM(x) OVER (ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) FROM (VALUES \
            (1, CAST('99999999999999999999999999999999999999' AS DECIMAL(38,0))), \
            (2, CAST('99999999999999999999999999999999999999' AS DECIMAL(38,0)))) t(id, x)",
        "SELECT AVG(x) OVER (ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) FROM (VALUES \
            (1, CAST('99999999999999999999999999999999999999' AS DECIMAL(38,0))), \
            (2, CAST('99999999999999999999999999999999999999' AS DECIMAL(38,0)))) t(id, x)",
    ] {
        let res = eng.query_sql_serial(q);
        assert!(
            matches!(res, Err(QueryError::Engine(EngineError::Overflow))),
            "expected Overflow for `{q}`, got {res:?}"
        );
    }

    // Narrow window frame whose individual frames do not overflow still succeeds even when the
    // full partition prefix sum exceeds i128::MAX.
    let narrow_win = eng
        .query_sql_serial(
            "SELECT SUM(x) OVER (ORDER BY id ROWS BETWEEN CURRENT ROW AND CURRENT ROW) FROM (VALUES \
                (1, CAST('99999999999999999999999999999999999999' AS DECIMAL(38,0))), \
                (2, CAST('99999999999999999999999999999999999999' AS DECIMAL(38,0)))) t(id, x)",
        )
        .unwrap();
    let max_d38 = 99_999_999_999_999_999_999_999_999_999_999_999_999i128;
    assert_eq!(
        narrow_win.rows(),
        vec![
            vec![ScalarValue::Decimal128 {
                value: max_d38,
                precision: 38,
                scale: 0,
            }],
            vec![ScalarValue::Decimal128 {
                value: max_d38,
                precision: 38,
                scale: 0,
            }],
        ]
    );
}

#[test]
fn partitioned_top1_window_elimination_and_duckdb_parity() {
    use stury::ops::query::QueryError;
    let _ = std::marker::PhantomData::<QueryError>;

    let schema = TableSchema::from_pairs([
        ("k1", LogicalType::Int64),
        ("k2", LogicalType::Utf8),
        ("o", LogicalType::Int64),
        ("payload", LogicalType::Utf8),
    ]);
    let rows = vec![
        // Partition (1, "a"): ties on max o=30 and min o=10, plus a NULL o.
        vec![
            ScalarValue::Int64(1),
            ScalarValue::Utf8("a".into()),
            ScalarValue::Int64(10),
            ScalarValue::Utf8("p1".into()),
        ],
        vec![
            ScalarValue::Int64(1),
            ScalarValue::Utf8("a".into()),
            ScalarValue::Int64(30),
            ScalarValue::Utf8("p2".into()),
        ],
        vec![
            ScalarValue::Int64(1),
            ScalarValue::Utf8("a".into()),
            ScalarValue::Int64(30),
            ScalarValue::Utf8("p3".into()),
        ],
        vec![
            ScalarValue::Int64(1),
            ScalarValue::Utf8("a".into()),
            ScalarValue::Null,
            ScalarValue::Utf8("p_null".into()),
        ],
        // Partition (2, "b"): all NULL o values.
        vec![
            ScalarValue::Int64(2),
            ScalarValue::Utf8("b".into()),
            ScalarValue::Null,
            ScalarValue::Utf8("b_null1".into()),
        ],
        vec![
            ScalarValue::Int64(2),
            ScalarValue::Utf8("b".into()),
            ScalarValue::Null,
            ScalarValue::Utf8("b_null2".into()),
        ],
        // Partition (NULL, "c"): NULL partition key with non-null values.
        vec![
            ScalarValue::Null,
            ScalarValue::Utf8("c".into()),
            ScalarValue::Int64(5),
            ScalarValue::Utf8("c1".into()),
        ],
        vec![
            ScalarValue::Null,
            ScalarValue::Utf8("c".into()),
            ScalarValue::Int64(25),
            ScalarValue::Utf8("c2".into()),
        ],
        // Partition (1, "b"): distinct second key, no NULLs.
        vec![
            ScalarValue::Int64(1),
            ScalarValue::Utf8("b".into()),
            ScalarValue::Int64(7),
            ScalarValue::Utf8("x1".into()),
        ],
        vec![
            ScalarValue::Int64(1),
            ScalarValue::Utf8("b".into()),
            ScalarValue::Int64(19),
            ScalarValue::Utf8("x2".into()),
        ],
    ];
    let src = Arc::new(BatchTableSource::from_rows(schema, &rows).unwrap());
    let eng = QueryEngine::new().with_table("t", src);

    // 1. Verify optimizer actually eliminates the Window into HashAggregate for legal Top-1 forms.
    let elim_queries = [
        "SELECT k1, o FROM (SELECT k1, o, ROW_NUMBER() OVER (PARTITION BY k1 ORDER BY o DESC NULLS LAST) AS rn FROM t) WHERE rn = 1",
        "SELECT k1, k2, o FROM (SELECT *, ROW_NUMBER() OVER (PARTITION BY k1, k2 ORDER BY o ASC NULLS FIRST) AS rn FROM t) WHERE rn <= 1",
        "SELECT k1, o FROM t QUALIFY ROW_NUMBER() OVER (PARTITION BY k1 ORDER BY o DESC NULLS FIRST) = 1",
        "SELECT DISTINCT ON (k1) k1, o FROM t ORDER BY k1, o DESC NULLS LAST",
        "SELECT k1, o, rn FROM (SELECT k1, o, ROW_NUMBER() OVER (PARTITION BY k1 ORDER BY o ASC NULLS LAST) AS rn FROM t) WHERE 1 = rn",
        "SELECT k1 FROM (SELECT *, ROW_NUMBER() OVER (PARTITION BY k1 ORDER BY o DESC, payload ASC) AS rn FROM t) WHERE rn < 2",
    ];
    for q in elim_queries {
        let plan = eng.compile_sql(q).unwrap();
        assert!(
            plan.optimized.stats.top_n_windows_eliminated >= 1,
            "expected partitioned Top-1 elimination for `{q}`"
        );
        let explain = plan.format_explain();
        let phys = explain
            .split("== Optimized Physical Plan ==")
            .nth(1)
            .unwrap_or(&explain);
        assert!(
            phys.contains("HashAggregate") && !phys.contains("Window"),
            "expected HashAggregate without Window for `{q}`, got:\n{explain}"
        );
    }

    // 2. Negative guard: when a non-key, non-order payload column is projected, Window MUST stay.
    let guarded = "SELECT k1, o, payload FROM (SELECT k1, o, payload, ROW_NUMBER() OVER (PARTITION BY k1 ORDER BY o DESC) AS rn FROM t) WHERE rn = 1";
    let guarded_plan = eng.compile_sql(guarded).unwrap();
    assert_eq!(guarded_plan.optimized.stats.top_n_windows_eliminated, 0);
    let guarded_explain = guarded_plan.format_explain();
    let guarded_phys = guarded_explain
        .split("== Optimized Physical Plan ==")
        .nth(1)
        .unwrap_or(&guarded_explain);
    assert!(guarded_phys.contains("Window"));

    // 3. Contradictory `rn = 1 AND rn = 2` must still produce 0 rows.
    let empty = eng
        .query_sql_serial(
            "SELECT k1, o FROM (SELECT k1, o, ROW_NUMBER() OVER (PARTITION BY k1 ORDER BY o DESC) AS rn FROM t) WHERE rn = 1 AND rn = 2",
        )
        .unwrap();
    assert_eq!(empty.row_count(), 0);

    // 4. Differential cross-check against DuckDB covering NULLS FIRST/LAST, ties, NULL keys,
    //    multi-key partitions, residual predicates, QUALIFY, and DISTINCT ON.
    let diff_queries = [
        "SELECT k1, o FROM (SELECT k1, o, ROW_NUMBER() OVER (PARTITION BY k1 ORDER BY o DESC NULLS LAST) AS rn FROM t) WHERE rn = 1 ORDER BY k1 NULLS LAST",
        "SELECT k1, o FROM (SELECT k1, o, ROW_NUMBER() OVER (PARTITION BY k1 ORDER BY o DESC NULLS FIRST) AS rn FROM t) WHERE rn = 1 ORDER BY k1 NULLS LAST",
        "SELECT k1, o FROM (SELECT k1, o, ROW_NUMBER() OVER (PARTITION BY k1 ORDER BY o ASC NULLS LAST) AS rn FROM t) WHERE rn <= 1 ORDER BY k1 NULLS LAST",
        "SELECT k1, o FROM (SELECT k1, o, ROW_NUMBER() OVER (PARTITION BY k1 ORDER BY o ASC NULLS FIRST) AS rn FROM t) WHERE rn < 2 ORDER BY k1 NULLS LAST",
        "SELECT k1, k2, o FROM (SELECT *, ROW_NUMBER() OVER (PARTITION BY k1, k2 ORDER BY o DESC NULLS LAST) AS rn FROM t) WHERE rn = 1 ORDER BY k1 NULLS LAST, k2",
        "SELECT k1, k2, o FROM (SELECT *, ROW_NUMBER() OVER (PARTITION BY k1, k2 ORDER BY o ASC NULLS FIRST) AS rn FROM t) WHERE 1 = rn ORDER BY k1 NULLS LAST, k2",
        "SELECT k1, o FROM t QUALIFY ROW_NUMBER() OVER (PARTITION BY k1 ORDER BY o DESC NULLS LAST) = 1 ORDER BY k1 NULLS LAST",
        "SELECT k1, o FROM t QUALIFY ROW_NUMBER() OVER (PARTITION BY k1 ORDER BY o ASC NULLS FIRST) = 1 ORDER BY k1 NULLS LAST",
        "SELECT k1, o FROM (SELECT k1, o, ROW_NUMBER() OVER (PARTITION BY k1 ORDER BY o DESC NULLS LAST) AS rn FROM t) WHERE rn = 1 AND o >= 20 ORDER BY k1 NULLS LAST",
        "SELECT k1, o, rn FROM (SELECT k1, o, ROW_NUMBER() OVER (PARTITION BY k1 ORDER BY o DESC NULLS LAST) AS rn FROM t) WHERE rn = 1 ORDER BY k1 NULLS LAST",
        "SELECT k1 FROM (SELECT *, ROW_NUMBER() OVER (PARTITION BY k1 ORDER BY o DESC, payload ASC) AS rn FROM t) WHERE rn = 1 ORDER BY k1 NULLS LAST",
    ];

    let require = std::env::var("STURY_REQUIRE_DUCKDB").as_deref() == Ok("1");
    let setup = "\
        CREATE TABLE t(k1 BIGINT, k2 VARCHAR, o BIGINT, payload VARCHAR);
        INSERT INTO t VALUES
            (1, 'a', 10, 'p1'), (1, 'a', 30, 'p2'), (1, 'a', 30, 'p3'), (1, 'a', NULL, 'p_null'),
            (2, 'b', NULL, 'b_null1'), (2, 'b', NULL, 'b_null2'),
            (NULL, 'c', 5, 'c1'), (NULL, 'c', 25, 'c2'),
            (1, 'b', 7, 'x1'), (1, 'b', 19, 'x2');";
    let mut script = String::from(setup);
    for (idx, q) in diff_queries.iter().enumerate() {
        script.push_str(&format!("\nSELECT '__T1_{idx}__';\n{q};"));
    }
    let output = match std::process::Command::new("duckdb")
        .args(["-csv", "-noheader", "-c", &script])
        .output()
    {
        Ok(o) => o,
        Err(e) => {
            if require {
                panic!("STURY_REQUIRE_DUCKDB=1 set but failed to run duckdb: {e}");
            }
            return;
        }
    };
    assert!(
        output.status.success(),
        "duckdb failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let stdout = String::from_utf8_lossy(&output.stdout);
    let mut duck_rows: Vec<Vec<Vec<String>>> = vec![Vec::new(); diff_queries.len()];
    let mut cur = None;
    for line in stdout.lines() {
        let t = line.trim();
        if let Some(rest) = t.strip_prefix("__T1_").and_then(|s| s.strip_suffix("__"))
            && let Ok(i) = rest.parse::<usize>()
        {
            cur = Some(i);
            continue;
        }
        if let Some(i) = cur
            && !t.is_empty()
        {
            duck_rows[i].push(t.split(',').map(|s| s.trim().to_string()).collect());
        }
    }
    for (idx, q) in diff_queries.iter().enumerate() {
        let res = eng.query_sql_serial(q).unwrap();
        let got: Vec<Vec<String>> = res
            .rows()
            .into_iter()
            .map(|r| {
                r.into_iter()
                    .map(|c| match c {
                        ScalarValue::Null => String::from("NULL"),
                        ScalarValue::Int64(n) => n.to_string(),
                        ScalarValue::Utf8(s) => s,
                        other => format!("{other:?}"),
                    })
                    .collect()
            })
            .collect();
        assert_eq!(got, duck_rows[idx], "DuckDB mismatch on query #{idx}: {q}");
    }
}

#[test]
fn query_error_source_and_clean_nav_embed_display() {
    use std::error::Error as _;
    use stury::engine::EngineError;
    use stury::engine::nav::NavError;
    use stury::ops::query::{QueryEngine, QueryError};

    let sql_err = QueryEngine::new().compile_sql("SELECT FROM").unwrap_err();
    assert!(matches!(sql_err, QueryError::Sql(_)));
    assert!(sql_err.source().is_some());

    let eng_err = QueryError::Engine(EngineError::Cancelled);
    assert!(eng_err.source().is_some());

    let nav_err = QueryError::Nav(NavError::StepLimitExceeded);
    assert!(nav_err.source().is_some());
    let disp = format!("{nav_err}");
    assert!(
        !disp.contains("StepLimitExceeded"),
        "Display must not leak Debug variant name: {disp}"
    );
}

#[test]
fn static_pivot_approx_aggregates_and_variant_cast_neg_sql() {
    use stury::lang::sql::TableSchema;
    use stury::model::columnar::LogicalType;
    use stury::ops::query::{BatchTableSource, QueryEngine};

    // SQL CAST & unary negation on Variant column (e.g., from JSON/NDJSON).
    let vtbl = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([("v", LogicalType::Variant)]),
            &[
                vec![ScalarValue::Int64(42)],
                vec![ScalarValue::Utf8("123".into())],
                vec![ScalarValue::Null],
            ],
        )
        .unwrap(),
    );
    let veng = QueryEngine::new().with_table("vt", vtbl);
    let vcast = veng
        .query_sql_serial("SELECT CAST(v AS BIGINT), CAST(v AS VARCHAR) FROM vt")
        .unwrap();
    assert_eq!(
        vcast.rows(),
        vec![
            vec![ScalarValue::Int64(42), ScalarValue::Utf8("42".into())],
            vec![ScalarValue::Int64(123), ScalarValue::Utf8("123".into())],
            vec![ScalarValue::Null, ScalarValue::Null],
        ]
    );
    let vneg_tbl = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([("v", LogicalType::Variant)]),
            &[vec![ScalarValue::Int64(7)], vec![ScalarValue::Null]],
        )
        .unwrap(),
    );
    let vneg = QueryEngine::new()
        .with_table("vn", vneg_tbl)
        .query_sql_serial("SELECT CAST(-v AS BIGINT) FROM vn")
        .unwrap();
    assert_eq!(
        vneg.rows(),
        vec![vec![ScalarValue::Int64(-7)], vec![ScalarValue::Null]]
    );
}

#[test]
fn window_sum_type_filter_distinct_lag_nth_and_diagnostics() {
    let t = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([
                ("id", LogicalType::Int64),
                ("g", LogicalType::Int64),
                ("x", LogicalType::Int64),
            ]),
            &[
                vec![
                    ScalarValue::Int64(1),
                    ScalarValue::Int64(1),
                    ScalarValue::Int64(10),
                ],
                vec![
                    ScalarValue::Int64(2),
                    ScalarValue::Int64(1),
                    ScalarValue::Int64(20),
                ],
                vec![
                    ScalarValue::Int64(3),
                    ScalarValue::Int64(2),
                    ScalarValue::Int64(30),
                ],
                vec![
                    ScalarValue::Int64(4),
                    ScalarValue::Int64(2),
                    ScalarValue::Int64(51),
                ],
            ],
        )
        .unwrap(),
    );
    let u = Arc::new(
        BatchTableSource::from_rows(
            TableSchema::from_pairs([("k", LogicalType::Int64)]),
            &[
                vec![ScalarValue::Int64(1)],
                vec![ScalarValue::Int64(1)],
                vec![ScalarValue::Int64(2)],
            ],
        )
        .unwrap(),
    );
    let eng = QueryEngine::new().with_table("t", t).with_table("u", u);
    let dec = |v: i128| ScalarValue::Decimal128 {
        value: v,
        precision: 38,
        scale: 0,
    };

    // Window SUM() uses Decimal(38, 0) matching window engine — no TopK panic, no NULL.
    let topk = eng
        .query_sql_serial("SELECT id, sum(x) OVER () w FROM t ORDER BY id LIMIT 2")
        .unwrap();
    assert_eq!(
        topk.rows(),
        vec![
            vec![ScalarValue::Int64(1), dec(111)],
            vec![ScalarValue::Int64(2), dec(111)],
        ]
    );
    let max_sum = eng
        .query_sql_serial("SELECT max(w) FROM (SELECT sum(x) OVER (PARTITION BY g) w FROM t)")
        .unwrap();
    assert_eq!(max_sum.rows(), vec![vec![dec(81)]]);

    // FILTER (WHERE ...) and DISTINCT on window calls must error cleanly, never silently drop.
    // Framed window aggregate FILTER (WHERE ...) succeeds; non-aggregate FILTER and DISTINCT still error.
    let flt_sum = eng
        .query_sql_serial("SELECT sum(x) FILTER (WHERE x > 20) OVER () FROM t")
        .unwrap();
    assert_eq!(
        flt_sum.rows(),
        vec![
            vec![ScalarValue::Decimal128 {
                value: 81,
                precision: 38,
                scale: 0,
            }];
            4
        ]
    );
    for (sql, needle) in [
        ("SELECT count(DISTINCT x) OVER () FROM t", "DISTINCT"),
        (
            "SELECT row_number() FILTER (WHERE x > 0) OVER (ORDER BY id) FROM t",
            "FILTER",
        ),
    ] {
        let err = eng.query_sql_serial(sql).unwrap_err().to_string();
        assert!(
            err.contains(needle),
            "expected '{needle}' error for `{sql}`, got: {err}"
        );
    }

    // LAG/LEAD negative offset flips direction (matching DuckDB); non-constant offset/default
    // and non-constant NTH_VALUE position error cleanly.
    let neg_lag = eng
        .query_sql_serial(
            "SELECT id, lag(x, -1) OVER (ORDER BY id), lead(x, -1) OVER (ORDER BY id), nth_value(x, 0) OVER (ORDER BY id), nth_value(x, -1) OVER (ORDER BY id) FROM t ORDER BY id",
        )
        .unwrap();
    assert_eq!(
        neg_lag.rows(),
        vec![
            vec![
                ScalarValue::Int64(1),
                ScalarValue::Int64(20),
                ScalarValue::Null,
                ScalarValue::Null,
                ScalarValue::Null,
            ],
            vec![
                ScalarValue::Int64(2),
                ScalarValue::Int64(30),
                ScalarValue::Int64(10),
                ScalarValue::Null,
                ScalarValue::Null,
            ],
            vec![
                ScalarValue::Int64(3),
                ScalarValue::Int64(51),
                ScalarValue::Int64(20),
                ScalarValue::Null,
                ScalarValue::Null,
            ],
            vec![
                ScalarValue::Int64(4),
                ScalarValue::Null,
                ScalarValue::Int64(30),
                ScalarValue::Null,
                ScalarValue::Null,
            ],
        ]
    );
    for (sql, needle) in [
        (
            "SELECT lag(x, g) OVER (ORDER BY id) FROM t",
            "constant integer",
        ),
        (
            "SELECT nth_value(x, g) OVER (ORDER BY id) FROM t",
            "constant integer",
        ),
        (
            "SELECT lag(x, 1, id) OVER (ORDER BY id) FROM t",
            "constant expression",
        ),
    ] {
        let err = eng.query_sql_serial(sql).unwrap_err().to_string();
        assert!(
            err.contains(needle),
            "expected '{needle}' error for `{sql}`, got: {err}"
        );
    }

    // Correlated subqueries in SELECT and HAVING over GROUP BY resolve table-qualified t.g.
    let corr_sel = eng
        .query_sql_serial(
            "SELECT g, (SELECT count(*) FROM u WHERE u.k = t.g) AS cnt FROM t GROUP BY g ORDER BY g",
        )
        .unwrap();
    assert_eq!(
        corr_sel.rows(),
        vec![
            vec![ScalarValue::Int64(1), ScalarValue::Int64(2)],
            vec![ScalarValue::Int64(2), ScalarValue::Int64(1)],
        ]
    );
    let corr_hav = eng
        .query_sql_serial(
            "SELECT g FROM t GROUP BY g HAVING sum(x) > (SELECT count(*) FROM u WHERE u.k = t.g) * 20 ORDER BY g",
        )
        .unwrap();
    assert_eq!(corr_hav.rows(), vec![vec![ScalarValue::Int64(2)]]);

    // percent_rank()/cume_dist() work cleanly; unsupported ntile() reports unsupported before
    // arg-count check; fractional float RANGE bounds produce a crisp diagnostic.
    let pr = eng
        .query_sql_serial(
            "SELECT id, percent_rank() OVER (ORDER BY g), cume_dist() OVER (ORDER BY g) FROM t ORDER BY id",
        )
        .unwrap();
    assert_eq!(pr.rows().len(), 4);
    assert_eq!(pr.rows()[0][1], ScalarValue::Float64(0.0));
    assert_eq!(pr.rows()[0][2], ScalarValue::Float64(0.5));
    assert_eq!(pr.rows()[2][2], ScalarValue::Float64(1.0));

    let ntile_err = eng
        .query_sql_serial("SELECT ntile() OVER (ORDER BY id) FROM t")
        .unwrap_err()
        .to_string();
    assert!(
        ntile_err.contains("unsupported window function"),
        "expected unsupported window function error, got: {ntile_err}"
    );
    let float_range_err = eng
        .query_sql_serial(
            "SELECT sum(x) OVER (ORDER BY id RANGE BETWEEN 1.5 PRECEDING AND 0.5 FOLLOWING) FROM t",
        )
        .unwrap_err()
        .to_string();
    assert!(
        float_range_err.contains("fractional float window frame bounds are not supported"),
        "expected fractional float frame bound error, got: {float_range_err}"
    );
}

#[test]
fn deep_cte_chain_diamond_and_huge_max_depth_are_bounded_without_stack_overflow() {
    use stury::lang::sql::MAX_SQL_DEPTH;

    let make_cte_chain = |n: usize| -> String {
        let mut s = String::from("WITH c0 AS (SELECT 1 AS a)");
        for i in 1..n {
            use std::fmt::Write as _;
            let _ = write!(s, ", c{i} AS (SELECT a + 1 AS a FROM c{})", i - 1);
        }
        use std::fmt::Write as _;
        let _ = write!(s, " SELECT a FROM c{}", n - 1);
        s
    };

    // Default max_depth (128) cleanly rejects deep CTE chains (cte500, cte3000) without overflow.
    let eng_default = QueryEngine::new();
    for n in [500usize, 3000] {
        let err = eng_default
            .query_sql_serial(&make_cte_chain(n))
            .unwrap_err()
            .to_string();
        assert!(
            err.contains("depth") || err.contains("limit"),
            "expected depth/limit error on cte{n}, got: {err}"
        );
    }

    // Even absurd user-supplied max_depth (100_000) is clamped to MAX_SQL_DEPTH so cte3000,
    // 1000 nested subqueries, and 10_000 chained ORs all error cleanly without stack overflow.
    let mut qo = QueryOptions::default();
    qo.sql.max_depth = 100_000;
    let eng_huge = QueryEngine::new().with_options(qo);

    assert!(eng_huge.query_sql_serial(&make_cte_chain(3000)).is_err());

    let nested_subq = format!(
        "{}SELECT 1{}",
        "SELECT * FROM (".repeat(1000),
        ")".repeat(1000)
    );
    assert!(eng_huge.query_sql_serial(&nested_subq).is_err());

    let scalar_subq = format!("{}1{}", "SELECT (".repeat(1000), ")".repeat(1000));
    assert!(eng_huge.query_sql_serial(&scalar_subq).is_err());

    let mut deep_or = String::from("SELECT 1 WHERE 1 = 0");
    for _ in 0..10_000 {
        deep_or.push_str(" OR 1 = 0");
    }
    assert!(eng_huge.query_sql_serial(&deep_or).is_err());

    // A CTE chain within default max_depth executes cleanly and returns the exact value.
    let chain_n = 64usize;
    let res = eng_default
        .query_sql_serial(&make_cte_chain(chain_n))
        .unwrap();
    assert_eq!(res.rows(), vec![vec![ScalarValue::Int64(chain_n as i64)]]);

    // A deeper CTE chain within MAX_SQL_DEPTH compiles & optimizes cleanly in O(N) time.
    let mut qo_deep = QueryOptions::default();
    qo_deep.sql.max_depth = MAX_SQL_DEPTH;
    let compiled_deep = stury::lang::sql::compile_sql_with_options(
        &make_cte_chain(200),
        &stury::lang::sql::SqlCatalog::default(),
        &qo_deep.sql,
    )
    .unwrap();
    let _opt_deep = optimize_plan(compiled_deep.plan, &OptimizerConfig::default()).unwrap();

    // Multi-reference CTE spooling (`WithCte` + `SharedCteScan`) handles the 10-step diamond
    // DAG in O(N) plan nodes with zero exponential cloning blowup (`2^10 = 1024`).
    let mut dia10 = String::from("WITH c0 AS (SELECT 1 AS a)");
    for i in 1..=10 {
        use std::fmt::Write as _;
        let _ = write!(
            dia10,
            ", c{i} AS (SELECT x.a + y.a AS a FROM c{} x JOIN c{} y ON x.a = y.a)",
            i - 1,
            i - 1
        );
    }
    dia10.push_str(" SELECT a FROM c10");
    let dia_res = eng_default.query_sql_serial(&dia10).unwrap();
    assert_eq!(dia_res.rows(), vec![vec![ScalarValue::Int64(1024)]]);
}

fn range_join_cell(v: ScalarValue) -> String {
    match v {
        ScalarValue::Null => String::from("NULL"),
        ScalarValue::Int64(n) => n.to_string(),
        ScalarValue::Utf8(s) => s,
        other => format!("{other:?}"),
    }
}

fn range_join_rows(eng: &QueryEngine, sql: &str) -> Vec<Vec<String>> {
    eng.query_sql_serial(sql)
        .unwrap_or_else(|e| panic!("`{sql}` failed: {e}"))
        .rows()
        .into_iter()
        .map(|r| r.into_iter().map(range_join_cell).collect())
        .collect()
}

/// `(id, v, f, s)` probe rows and `(id, lo, hi, v, f, s)` build rows with NULLs and duplicates.
type RangeJoinA = (i64, Option<i64>, Option<f64>, Option<&'static str>);
type RangeJoinB = (
    i64,
    Option<i64>,
    Option<i64>,
    Option<i64>,
    Option<f64>,
    Option<&'static str>,
);

const RANGE_JOIN_A: &[RangeJoinA] = &[
    (1, Some(1), Some(1.0), Some("a")),
    (2, Some(3), Some(2.5), Some("c")),
    (3, Some(3), Some(-0.0), Some("c")),
    (4, Some(7), Some(7.25), Some("m")),
    (5, None, None, None),
    (6, Some(10), Some(10.0), Some("z")),
    (7, Some(-4), Some(-4.0), Some("")),
    (8, Some(20), Some(20.0), Some("zz")),
];

const RANGE_JOIN_B: &[RangeJoinB] = &[
    (10, Some(0), Some(2), Some(2), Some(2.0), Some("b")),
    (11, Some(3), Some(3), Some(3), Some(3.0), Some("c")),
    (12, Some(2), Some(8), Some(3), Some(0.0), Some("c")),
    (13, None, Some(5), None, None, None),
    (14, Some(6), None, Some(8), Some(8.0), Some("n")),
    (15, Some(9), Some(4), Some(11), Some(10.5), Some("y")),
    (16, Some(-10), Some(100), Some(-5), Some(-5.0), Some("a")),
    (17, Some(3), Some(3), Some(3), Some(3.0), Some("c")),
];

fn range_join_engine(a: &[RangeJoinA], b: &[RangeJoinB], nan: bool) -> QueryEngine {
    let i = |v: Option<i64>| v.map_or(ScalarValue::Null, ScalarValue::Int64);
    let f = |v: Option<f64>| v.map_or(ScalarValue::Null, ScalarValue::Float64);
    let s = |v: Option<&str>| v.map_or(ScalarValue::Null, |s| ScalarValue::Utf8(s.into()));
    let mut a_rows: Vec<_> = a
        .iter()
        .map(|&(id, v, fl, st)| vec![ScalarValue::Int64(id), i(v), f(fl), s(st)])
        .collect();
    let mut b_rows: Vec<_> = b
        .iter()
        .map(|&(id, lo, hi, v, fl, st)| {
            vec![ScalarValue::Int64(id), i(lo), i(hi), i(v), f(fl), s(st)]
        })
        .collect();
    if nan {
        a_rows.push(vec![
            ScalarValue::Int64(9),
            i(Some(2)),
            f(Some(f64::NAN)),
            s(Some("n")),
        ]);
        b_rows.push(vec![
            ScalarValue::Int64(18),
            i(Some(1)),
            i(Some(9)),
            i(Some(2)),
            f(Some(f64::NAN)),
            s(Some("n")),
        ]);
    }
    let a_schema = TableSchema::from_pairs([
        ("id", LogicalType::Int64),
        ("v", LogicalType::Int64),
        ("f", LogicalType::Float64),
        ("s", LogicalType::Utf8),
    ]);
    let b_schema = TableSchema::from_pairs([
        ("id", LogicalType::Int64),
        ("lo", LogicalType::Int64),
        ("hi", LogicalType::Int64),
        ("v", LogicalType::Int64),
        ("f", LogicalType::Float64),
        ("s", LogicalType::Utf8),
    ]);
    QueryEngine::new()
        .with_table(
            "a",
            Arc::new(BatchTableSource::from_rows(a_schema, &a_rows).unwrap()),
        )
        .with_table(
            "b",
            Arc::new(BatchTableSource::from_rows(b_schema, &b_rows).unwrap()),
        )
}

const RANGE_JOIN_QUERIES: &[&str] = &[
    "SELECT a.id, b.id FROM a JOIN b ON a.v BETWEEN b.lo AND b.hi ORDER BY 1, 2",
    "SELECT a.id, b.id FROM a JOIN b ON a.v BETWEEN b.v - 2 AND b.v + 2 ORDER BY 1, 2",
    "SELECT a.id, b.id FROM a JOIN b ON a.v < b.v ORDER BY 1, 2",
    "SELECT a.id, b.id FROM a JOIN b ON a.v <= b.v ORDER BY 1, 2",
    "SELECT a.id, b.id FROM a JOIN b ON a.v > b.v ORDER BY 1, 2",
    "SELECT a.id, b.id FROM a JOIN b ON a.v >= b.v ORDER BY 1, 2",
    "SELECT a.id, b.id FROM a JOIN b ON b.v >= a.v - 1 AND b.v < a.v + 3 ORDER BY 1, 2",
    "SELECT a.id, b.id FROM a JOIN b ON b.v BETWEEN a.v - 1 AND a.v + 1 ORDER BY 1, 2",
    "SELECT a.id, b.id FROM a JOIN b ON a.v BETWEEN b.v - 3 AND b.v + 3 AND a.id + b.id <> 13 ORDER BY 1, 2",
    "SELECT a.id, b.id FROM a JOIN b ON a.v > b.lo AND a.v < b.hi ORDER BY 1, 2",
    "SELECT a.id, b.id FROM a JOIN b ON a.f BETWEEN b.f - 0.5 AND b.f + 0.5 ORDER BY 1, 2",
    "SELECT a.id, b.id FROM a JOIN b ON a.f >= b.f ORDER BY 1, 2",
    "SELECT a.id, b.id FROM a JOIN b ON a.s < b.s ORDER BY 1, 2",
    "SELECT a.id, b.id FROM a JOIN b ON a.s >= b.s AND a.v <= b.hi ORDER BY 1, 2",
    "SELECT a.id, b.id FROM a JOIN b ON a.v < b.f ORDER BY 1, 2",
    "SELECT a.id, COALESCE(b.id, -1) FROM a LEFT JOIN b ON a.v BETWEEN b.v - 1 AND b.v + 1 ORDER BY 1, 2",
    "SELECT COALESCE(a.id, -1), b.id FROM a RIGHT JOIN b ON a.v BETWEEN b.v - 1 AND b.v + 1 ORDER BY 2, 1",
    "SELECT COALESCE(a.id, -1), COALESCE(b.id, -1) FROM a FULL JOIN b ON a.v BETWEEN b.v - 1 AND b.v + 1 ORDER BY 1, 2",
    "SELECT a.id, COALESCE(b.id, -1) FROM a LEFT JOIN b ON a.v < b.lo AND a.id < 4 ORDER BY 1, 2",
    "SELECT COALESCE(a.id, -1), COALESCE(b.id, -1) FROM a FULL JOIN b ON a.v > b.hi ORDER BY 1, 2",
    "SELECT a.id FROM a WHERE EXISTS (SELECT 1 FROM b WHERE a.v BETWEEN b.v - 1 AND b.v + 1) ORDER BY 1",
    "SELECT a.id FROM a WHERE NOT EXISTS (SELECT 1 FROM b WHERE a.v BETWEEN b.v - 1 AND b.v + 1) ORDER BY 1",
    "SELECT a.id FROM a WHERE EXISTS (SELECT 1 FROM b WHERE a.v < b.lo AND b.id <> 16) ORDER BY 1",
    "SELECT a.id FROM a WHERE NOT EXISTS (SELECT 1 FROM b WHERE a.v >= b.hi) ORDER BY 1",
    "SELECT a.id, b.id FROM a JOIN (SELECT * FROM b WHERE id < 0) b ON a.v < b.v ORDER BY 1, 2",
    "SELECT a.id, COALESCE(b.id, -1) FROM a LEFT JOIN (SELECT * FROM b WHERE id < 0) b ON a.v < b.v ORDER BY 1, 2",
    "SELECT COALESCE(a.id, -1), b.id FROM (SELECT * FROM a WHERE id < 0) a RIGHT JOIN b ON a.v < b.v ORDER BY 2, 1",
    "SELECT a.id FROM a WHERE NOT EXISTS (SELECT 1 FROM (SELECT * FROM b WHERE id < 0) b WHERE a.v < b.v) ORDER BY 1",
];

#[test]
fn keyless_range_band_join_duckdb_parity() {
    let eng = range_join_engine(RANGE_JOIN_A, RANGE_JOIN_B, false);
    let lit = |v: Option<String>| v.unwrap_or_else(|| String::from("NULL"));
    let mut script = String::from(
        "CREATE TABLE a(id BIGINT, v BIGINT, f DOUBLE, s VARCHAR); \
         CREATE TABLE b(id BIGINT, lo BIGINT, hi BIGINT, v BIGINT, f DOUBLE, s VARCHAR);",
    );
    for &(id, v, f, s) in RANGE_JOIN_A {
        script.push_str(&format!(
            "INSERT INTO a VALUES ({id}, {}, {}, {});",
            lit(v.map(|x| x.to_string())),
            lit(f.map(|x| format!("{x:?}"))),
            lit(s.map(|x| format!("'{x}'")))
        ));
    }
    for &(id, lo, hi, v, f, s) in RANGE_JOIN_B {
        script.push_str(&format!(
            "INSERT INTO b VALUES ({id}, {}, {}, {}, {}, {});",
            lit(lo.map(|x| x.to_string())),
            lit(hi.map(|x| x.to_string())),
            lit(v.map(|x| x.to_string())),
            lit(f.map(|x| format!("{x:?}"))),
            lit(s.map(|x| format!("'{x}'")))
        ));
    }
    let got: Vec<_> = RANGE_JOIN_QUERIES
        .iter()
        .map(|q| range_join_rows(&eng, q))
        .collect();
    // Self-consistency against the non-extractable spelling, which keeps the nested-loop path.
    for (q, rows) in RANGE_JOIN_QUERIES.iter().zip(&got) {
        if let Some((head, tail)) = q.split_once(" ON ")
            && let Some((pred, order)) = tail.split_once(" ORDER BY ")
        {
            let slow = format!("{head} ON COALESCE({pred}, FALSE) ORDER BY {order}");
            assert_eq!(
                &range_join_rows(&eng, &slow),
                rows,
                "fallback mismatch: {q}"
            );
        }
    }
    for (idx, q) in RANGE_JOIN_QUERIES.iter().enumerate() {
        script.push_str(&format!("\nSELECT '__RJ_{idx}__';\n{q};"));
    }
    let require = std::env::var("STURY_REQUIRE_DUCKDB").as_deref() == Ok("1");
    let output = match std::process::Command::new("duckdb")
        .args(["-csv", "-noheader", "-c", &script])
        .output()
    {
        Ok(o) => o,
        Err(e) => {
            assert!(
                !require,
                "STURY_REQUIRE_DUCKDB=1 set but failed to run duckdb: {e}"
            );
            return;
        }
    };
    assert!(
        output.status.success(),
        "duckdb failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let mut duck: Vec<Vec<Vec<String>>> = vec![Vec::new(); RANGE_JOIN_QUERIES.len()];
    let mut cur = None;
    for line in String::from_utf8_lossy(&output.stdout).lines() {
        let t = line.trim();
        if let Some(rest) = t.strip_prefix("__RJ_").and_then(|s| s.strip_suffix("__"))
            && let Ok(i) = rest.parse::<usize>()
        {
            cur = Some(i);
        } else if let Some(i) = cur
            && !t.is_empty()
        {
            duck[i].push(t.split(',').map(|s| s.trim().to_string()).collect());
        }
    }
    for (idx, q) in RANGE_JOIN_QUERIES.iter().enumerate() {
        assert_eq!(got[idx], duck[idx], "DuckDB mismatch on #{idx}: {q}");
    }
}

#[test]
fn keyless_range_band_join_nan_matches_fallback() {
    // NaN never satisfies an ordering comparison under SQL 3VL here; the range path must agree
    // with the nested-loop spelling rather than DuckDB's NaN-is-largest order.
    let eng = range_join_engine(RANGE_JOIN_A, RANGE_JOIN_B, true);
    for (pred, sel, join) in [
        ("a.f BETWEEN b.f - 0.5 AND b.f + 0.5", "a.id, b.id", "JOIN"),
        ("a.f < b.f", "a.id, b.id", "JOIN"),
        ("a.f >= b.f - 1", "a.id, COALESCE(b.id, -1)", "LEFT JOIN"),
        (
            "a.f <= b.f",
            "COALESCE(a.id, -1), COALESCE(b.id, -1)",
            "FULL JOIN",
        ),
    ] {
        let fast = format!("SELECT {sel} FROM a {join} b ON {pred} ORDER BY 1, 2");
        let slow = format!("SELECT {sel} FROM a {join} b ON COALESCE({pred}, FALSE) ORDER BY 1, 2");
        assert_eq!(
            range_join_rows(&eng, &fast),
            range_join_rows(&eng, &slow),
            "{fast}"
        );
    }
    for neg in ["", "NOT "] {
        let q = |p: &str| {
            format!("SELECT a.id FROM a WHERE {neg}EXISTS (SELECT 1 FROM b WHERE {p}) ORDER BY 1")
        };
        let p = "a.f BETWEEN b.f - 0.5 AND b.f + 0.5";
        assert_eq!(
            range_join_rows(&eng, &q(p)),
            range_join_rows(&eng, &q(&format!("COALESCE({p}, FALSE)")))
        );
    }
}

#[test]
fn keyless_range_band_join_decimal_temporal_null_and_guards() {
    use stury::host::{CancelToken, InlineExecutor, NoopClock};
    use stury::model::columnar::TimeUnit;

    let dec = |v: i128| ScalarValue::Decimal128 {
        value: v,
        precision: 10,
        scale: 2,
    };
    let dec_ty = LogicalType::Decimal {
        precision: 10,
        scale: 2,
    };
    let ts_ty = LogicalType::Timestamp64 {
        unit: TimeUnit::Microsecond,
        tz_id: 0,
    };
    let ts = |s: i64| ScalarValue::Timestamp64 {
        ticks: s * 1_000_000,
        tz_id: 0,
        unit: TimeUnit::Microsecond,
    };
    let d0 = 20_000i32;
    let schema = TableSchema::from_pairs([
        ("id", LogicalType::Int64),
        ("p", dec_ty.clone()),
        ("d", LogicalType::Date32),
        ("t", ts_ty.clone()),
    ]);
    let a_rows = vec![
        vec![
            ScalarValue::Int64(1),
            dec(1000),
            ScalarValue::Date32(d0),
            ts(100),
        ],
        vec![
            ScalarValue::Int64(2),
            dec(1550),
            ScalarValue::Date32(d0 + 2),
            ts(250),
        ],
        vec![
            ScalarValue::Int64(3),
            ScalarValue::Null,
            ScalarValue::Null,
            ScalarValue::Null,
        ],
        vec![
            ScalarValue::Int64(4),
            dec(2500),
            ScalarValue::Date32(d0 + 5),
            ts(500),
        ],
    ];
    let b_rows = vec![
        vec![
            ScalarValue::Int64(10),
            dec(1100),
            ScalarValue::Date32(d0 + 1),
            ts(150),
        ],
        vec![
            ScalarValue::Int64(11),
            dec(1550),
            ScalarValue::Date32(d0 + 2),
            ts(250),
        ],
        vec![
            ScalarValue::Int64(12),
            ScalarValue::Null,
            ScalarValue::Null,
            ScalarValue::Null,
        ],
        vec![
            ScalarValue::Int64(13),
            dec(3000),
            ScalarValue::Date32(d0 + 6),
            ts(600),
        ],
    ];
    let eng = QueryEngine::new()
        .with_table(
            "a",
            Arc::new(BatchTableSource::from_rows(schema.clone(), &a_rows).unwrap()),
        )
        .with_table(
            "b",
            Arc::new(BatchTableSource::from_rows(schema, &b_rows).unwrap()),
        );

    for q in [
        "SELECT a.id, b.id FROM a JOIN b ON a.p BETWEEN b.p - 5.00 AND b.p + 5.00 ORDER BY 1, 2",
        "SELECT a.id, COALESCE(b.id, -1) FROM a LEFT JOIN b ON a.d < b.d ORDER BY 1, 2",
        "SELECT COALESCE(a.id, -1), b.id FROM a RIGHT JOIN b ON a.t >= b.t ORDER BY 2, 1",
        "SELECT COALESCE(a.id, -1), COALESCE(b.id, -1) FROM a FULL JOIN b ON a.p <= b.p ORDER BY 1, 2",
        "SELECT a.id FROM a WHERE EXISTS (SELECT 1 FROM b WHERE a.t < b.t) ORDER BY 1",
        "SELECT a.id FROM a WHERE NOT EXISTS (SELECT 1 FROM b WHERE a.d >= b.d) ORDER BY 1",
    ] {
        if let Some((head, tail)) = q.split_once(" ON ")
            && let Some((pred, order)) = tail.split_once(" ORDER BY ")
        {
            let slow = format!("{head} ON COALESCE({pred}, FALSE) ORDER BY {order}");
            assert_eq!(
                range_join_rows(&eng, q),
                range_join_rows(&eng, &slow),
                "{q}"
            );
        } else if let Some((head, tail)) = q.rsplit_once("WHERE ")
            && let Some((pred, order)) = tail.split_once(") ORDER BY ")
        {
            let slow = format!("{head}WHERE COALESCE({pred}, FALSE)) ORDER BY {order}");
            assert_eq!(
                range_join_rows(&eng, q),
                range_join_rows(&eng, &slow),
                "{q}"
            );
        }
    }

    // All-NULL build side + Mark (`NOT IN`) fallback parity.
    let all_null_b: &[RangeJoinB] = &[
        (20, None, None, None, None, None),
        (21, None, None, None, None, None),
    ];
    let eng_null = range_join_engine(RANGE_JOIN_A, all_null_b, false);
    for q in [
        "SELECT a.id, b.id FROM a JOIN b ON a.v < b.v ORDER BY 1, 2",
        "SELECT a.id, COALESCE(b.id, -1) FROM a LEFT JOIN b ON a.v < b.v ORDER BY 1, 2",
        "SELECT COALESCE(a.id, -1), b.id FROM a RIGHT JOIN b ON a.v < b.v ORDER BY 2, 1",
        "SELECT COALESCE(a.id, -1), COALESCE(b.id, -1) FROM a FULL JOIN b ON a.v < b.v ORDER BY 1, 2",
        "SELECT a.id FROM a WHERE NOT EXISTS (SELECT 1 FROM b WHERE a.v < b.v) ORDER BY 1",
        "SELECT a.id FROM a WHERE a.v NOT IN (SELECT b.v FROM b) ORDER BY 1",
    ] {
        if let Some((head, tail)) = q.split_once(" ON ")
            && let Some((pred, order)) = tail.split_once(" ORDER BY ")
        {
            let slow = format!("{head} ON COALESCE({pred}, FALSE) ORDER BY {order}");
            assert_eq!(
                range_join_rows(&eng_null, q),
                range_join_rows(&eng_null, &slow),
                "{q}"
            );
        } else if q.contains("NOT IN") {
            // NULL in RHS poisons NOT IN -> 0 rows.
            assert!(range_join_rows(&eng_null, q).is_empty(), "{q}");
        } else {
            assert_eq!(
                range_join_rows(&eng_null, q).len(),
                RANGE_JOIN_A.len(),
                "{q}"
            );
        }
    }

    // BudgetPool memory_limit + CancelToken enforcement on the range-join path.
    let schema =
        || TableSchema::from_pairs([("id", LogicalType::Int64), ("v", LogicalType::Int64)]);
    let rows: Vec<_> = (0..2_000i64)
        .map(|i| vec![ScalarValue::Int64(i), ScalarValue::Int64(i)])
        .collect();
    let src = Arc::new(BatchTableSource::from_rows(schema(), &rows).unwrap());
    let mut tight = QueryOptions::default();
    tight.engine.memory_limit = 16 * 1024;
    let eng_tight = QueryEngine::new()
        .with_options(tight)
        .with_table("a", src.clone())
        .with_table("b", src.clone());
    let mem_err = eng_tight
        .query_sql_serial("SELECT COUNT(*) FROM a JOIN b ON a.v BETWEEN b.v - 5 AND b.v + 5")
        .unwrap_err()
        .to_string();
    assert!(
        mem_err.to_ascii_lowercase().contains("memory") || mem_err.contains("budget"),
        "expected memory-limit error, got: {mem_err}"
    );

    struct PreCancelled;
    impl CancelToken for PreCancelled {
        fn is_cancelled(&self) -> bool {
            true
        }
    }
    let eng_cancel = QueryEngine::new()
        .with_table("a", src.clone())
        .with_table("b", src);
    let cancel_err = eng_cancel
        .query_sql(
            "SELECT COUNT(*) FROM a JOIN b ON a.v BETWEEN b.v - 5 AND b.v + 5",
            &InlineExecutor,
            &PreCancelled,
            &NoopClock,
        )
        .unwrap_err()
        .to_string();
    assert!(
        cancel_err.to_ascii_lowercase().contains("cancel"),
        "expected cancellation error, got: {cancel_err}"
    );
}

#[test]
fn keyless_band_join_scales_past_nested_loop() {
    for n in [5_000i64, 20_000] {
        let schema =
            || TableSchema::from_pairs([("id", LogicalType::Int64), ("v", LogicalType::Int64)]);
        let a: Vec<_> = (0..n)
            .map(|i| vec![ScalarValue::Int64(i), ScalarValue::Int64(i)])
            .collect();
        let b: Vec<_> = (0..n)
            .map(|i| vec![ScalarValue::Int64(i), ScalarValue::Int64((i * 7) % n)])
            .collect();
        let eng = QueryEngine::new()
            .with_table(
                "a",
                Arc::new(BatchTableSource::from_rows(schema(), &a).unwrap()),
            )
            .with_table(
                "b",
                Arc::new(BatchTableSource::from_rows(schema(), &b).unwrap()),
            );
        let expected: i64 = (0..n)
            .map(|v| (v + 5).min(n - 1) - (v - 5).max(0) + 1)
            .sum();
        let t0 = std::time::Instant::now();
        let res = eng
            .query_sql_serial("SELECT COUNT(*) FROM a JOIN b ON a.v BETWEEN b.v - 5 AND b.v + 5")
            .unwrap();
        let elapsed = t0.elapsed();
        eprintln!("keyless band join n={n}: {elapsed:?}");
        assert_eq!(res.rows(), vec![vec![ScalarValue::Int64(expected)]]);
        assert!(elapsed.as_secs() < 2, "band join n={n} took {elapsed:?}");
    }
}

#[test]
fn sql_per_row_scalar_embeds_all_languages_and_guards() {
    let schema = TableSchema::from_pairs([
        ("id", LogicalType::Int64),
        ("payload", LogicalType::Utf8),
        ("line", LogicalType::Utf8),
        ("html", LogicalType::Utf8),
        ("xml", LogicalType::Utf8),
    ]);
    let rows = vec![
        vec![
            ScalarValue::Int64(1),
            ScalarValue::Utf8(r#"{"user":{"name":"ada"},"arr":[1,2]}"#.into()),
            ScalarValue::Utf8("ERR: disk full".into()),
            ScalarValue::Utf8(r#"<div><a href="/a">Ada</a></div>"#.into()),
            ScalarValue::Utf8("<r><v>10</v></r>".into()),
        ],
        vec![
            ScalarValue::Int64(2),
            ScalarValue::Null,
            ScalarValue::Utf8("INFO: started".into()),
            ScalarValue::Utf8(r#"<div><a href="/b">Grace</a></div>"#.into()),
            ScalarValue::Utf8("<r><v>20</v></r>".into()),
        ],
    ];
    let eng = QueryEngine::new().with_primary(Arc::new(
        BatchTableSource::from_rows(schema, &rows).unwrap(),
    ));

    // 1. Per-row ~jq, ~jsonpath, ~css, ~xpath, ~sq, and guarded CASE WHEN
    let res = eng
        .query_sql_serial(
            "SELECT id, \
             CASE WHEN payload IS NOT NULL THEN ~jq(payload){ fromjson | .user.name } ELSE 'none' END AS g, \
             ~css(html){ a text{} } AS name, \
             ~xpath(xml){ string(/r/v) } AS xv, \
             ~sq(id){ input * 10 } AS id10 \
             FROM _ ORDER BY id",
        )
        .unwrap();
    assert_eq!(res.row_count(), 2);
    assert_eq!(res.rows()[0][1], ScalarValue::Utf8("ada".into()));
    assert_eq!(res.rows()[1][1], ScalarValue::Utf8("none".into()));
    assert_eq!(res.rows()[0][2], ScalarValue::Utf8("Ada".into()));
    assert_eq!(res.rows()[0][3], ScalarValue::Utf8("10".into()));
    assert_eq!(res.rows()[0][4], ScalarValue::Int64(10));
    assert_eq!(res.rows()[1][4], ScalarValue::Int64(20));

    // 2. Per-row ~jq parsing JSON string via fromjson, plus ~jsonpath
    let jp = eng
        .query_sql_serial(
            "SELECT id, ~jsonpath(payload){ $.user.name } AS uname, \
             ~jq(payload){ fromjson | .user.name } AS jq_name \
             FROM _ WHERE payload IS NOT NULL ORDER BY id",
        )
        .unwrap();
    assert_eq!(
        jp.rows(),
        vec![vec![
            ScalarValue::Int64(1),
            ScalarValue::Utf8("ada".into()),
            ScalarValue::Utf8("ada".into()),
        ]]
    );

    // 3. Guarded CASE WHEN prevents executing embed on NULL / invalid rows
    let guarded = eng
        .query_sql_serial(
            "SELECT id, CASE WHEN payload IS NOT NULL THEN ~jq(payload){ fromjson | .user.name } ELSE 'missing' END \
             FROM _ ORDER BY id",
        )
        .unwrap();
    assert_eq!(
        guarded.rows(),
        vec![
            vec![ScalarValue::Int64(1), ScalarValue::Utf8("ada".into())],
            vec![ScalarValue::Int64(2), ScalarValue::Utf8("missing".into())],
        ]
    );

    // 4. WHERE ~peg(line){...} IS NOT NULL
    let peg_flt = eng
        .query_sql_serial(
            "SELECT id FROM _ WHERE ~peg(line){ main <- { lvl: 'ERR', ': ', msg: .* } } IS NOT NULL",
        )
        .unwrap();
    assert_eq!(peg_flt.rows(), vec![vec![ScalarValue::Int64(1)]]);

    // 5. Nested ~sq(~jq(payload){...}){...}
    let nested = eng
        .query_sql_serial(
            "SELECT ~sq(~jq(payload){ fromjson | .user }){ upper(input.name) } FROM _ WHERE payload IS NOT NULL",
        )
        .unwrap();
    assert_eq!(nested.rows(), vec![vec![ScalarValue::Utf8("ADA".into())]]);

    // 6. Multi-value scalar embed errors cleanly; :table collects into an array
    let mv_err = eng.query_sql_serial(
        "SELECT ~jq(payload){ fromjson | .arr[] } FROM _ WHERE payload IS NOT NULL",
    );
    assert!(mv_err.is_err(), "expected multi-value scalar embed error");

    let mv_tbl = eng
        .query_sql_serial(
            "SELECT ~jq(payload):table{ fromjson | .arr[] } FROM _ WHERE payload IS NOT NULL",
        )
        .unwrap();
    assert_eq!(mv_tbl.rows().len(), 1);
    assert!(matches!(&mv_tbl.rows()[0][0], ScalarValue::Variant(_)));
    let mv_tbl_json = eng
        .query_sql_serial(
            "SELECT ~jq(~jq(payload):table{ fromjson | .arr[] }){ tojson } FROM _ WHERE payload IS NOT NULL",
        )
        .unwrap();
    assert_eq!(
        mv_tbl_json.rows(),
        vec![vec![ScalarValue::Utf8("[1,2]".into())]]
    );

    // 7. Nested ~sql(...):scalar embed on a JSON array column
    let sub_sql = eng
        .query_sql_serial(
            "SELECT ~sql(~jq(payload){ fromjson | .arr | map({v: .}) }):scalar{ SELECT SUM(v) FROM input } FROM _ WHERE payload IS NOT NULL",
        )
        .unwrap();
    assert_eq!(sub_sql.rows(), vec![vec![ScalarValue::Int64(3)]]);

    // 8. Correlated subquery containing per-row ~jq(outer.col){...}
    let corr = eng
        .query_sql_serial(
            "SELECT a.id, (SELECT ~jq(a.payload){ fromjson | .user.name } FROM _ b WHERE b.id = a.id) AS uname \
             FROM _ a WHERE a.payload IS NOT NULL ORDER BY a.id",
        )
        .unwrap();
    assert_eq!(
        corr.rows(),
        vec![vec![ScalarValue::Int64(1), ScalarValue::Utf8("ada".into())]]
    );

    // 9. SQL FROM ~jsonpath / ~peg nesting depth guardrail (must not reset depth)
    let mut deep_sql = String::from("SELECT 1");
    for i in 0..9 {
        deep_sql = if i % 2 == 0 {
            format!("SELECT * FROM ~sql{{ {deep_sql} }}")
        } else {
            format!("SELECT * FROM ~jq{{ ~sql{{ {deep_sql} }} }}")
        };
    }
    assert!(
        eng.query_sql_serial(&deep_sql).is_err(),
        "deep alternating SQL embed must fail"
    );
    let mut deep_peg = String::from("~peg{ r <- .* ~sql{ SELECT 1 } }");
    for _ in 0..6 {
        deep_peg = format!("SELECT * FROM {deep_peg}");
        deep_peg = format!("~peg{{ r <- .* ~sql{{ {deep_peg} }} }}");
    }
    assert!(
        eng.query_sql_serial(&format!("SELECT * FROM {deep_peg}"))
            .is_err(),
        "deep SQL->PEG->SQL cycle must hit MAX_EMBED_DEPTH"
    );
}

#[test]
fn sql_aggregates_filter_and_column_pruning() {
    let schema = TableSchema::from_pairs([
        ("unused1", LogicalType::Utf8),
        ("grp", LogicalType::Utf8),
        ("unused2", LogicalType::Int64),
        ("val", LogicalType::Utf8),
        ("num", LogicalType::Float64),
        ("ord", LogicalType::Int64),
        ("flag", LogicalType::Bool),
        ("bits", LogicalType::Int64),
        ("sep", LogicalType::Utf8),
    ]);
    let rows = vec![
        vec![
            ScalarValue::Utf8("x".into()),
            ScalarValue::Utf8("a".into()),
            ScalarValue::Int64(99),
            ScalarValue::Utf8("one".into()),
            ScalarValue::Float64(2.0),
            ScalarValue::Int64(10),
            ScalarValue::Bool(true),
            ScalarValue::Int64(0b1101),
            ScalarValue::Utf8(",".into()),
        ],
        vec![
            ScalarValue::Utf8("y".into()),
            ScalarValue::Utf8("a".into()),
            ScalarValue::Int64(88),
            ScalarValue::Null,
            ScalarValue::Float64(4.0),
            ScalarValue::Int64(5),
            ScalarValue::Bool(true),
            ScalarValue::Int64(0b1011),
            ScalarValue::Utf8(",".into()),
        ],
        vec![
            ScalarValue::Utf8("z".into()),
            ScalarValue::Utf8("a".into()),
            ScalarValue::Int64(77),
            ScalarValue::Utf8("filtered".into()),
            ScalarValue::Float64(4.0),
            ScalarValue::Int64(1),
            ScalarValue::Bool(false),
            ScalarValue::Int64(0b0111),
            ScalarValue::Utf8(",".into()),
        ],
        vec![
            ScalarValue::Utf8("w".into()),
            ScalarValue::Utf8("a".into()),
            ScalarValue::Int64(66),
            ScalarValue::Utf8("four".into()),
            ScalarValue::Float64(4.0),
            ScalarValue::Int64(20),
            ScalarValue::Bool(true),
            ScalarValue::Int64(0b1111),
            ScalarValue::Utf8(",".into()),
        ],
        vec![
            ScalarValue::Utf8("q".into()),
            ScalarValue::Utf8("a".into()),
            ScalarValue::Int64(55),
            ScalarValue::Utf8("five".into()),
            ScalarValue::Float64(6.0),
            ScalarValue::Null,
            ScalarValue::Null,
            ScalarValue::Null,
            ScalarValue::Utf8(",".into()),
        ],
    ];
    let eng = QueryEngine::new().with_primary(Arc::new(
        BatchTableSource::from_rows(schema, &rows).unwrap(),
    ));

    // Verify STRING_AGG, ARRAY_AGG with FILTER preserving explicit NULL, ARG_MIN/ARG_MAX with FILTER masking ord,
    // ANY_VALUE, BOOL_AND/BOOL_OR, BIT_AND/BIT_OR/BIT_XOR, STDDEV/VAR, MEDIAN/QUANTILE_CONT/QUANTILE_DISC.
    let res = eng
        .query_sql_serial(
            "SELECT grp, \
                    STRING_AGG(val, sep), \
                    ARRAY_AGG(val) FILTER (WHERE flag = true), \
                    ARG_MIN(val, ord) FILTER (WHERE flag = true), \
                    ARG_MAX(val, ord) FILTER (WHERE flag = true), \
                    ANY_VALUE(val), \
                    BOOL_AND(flag), \
                    BOOL_OR(flag), \
                    BIT_AND(bits), \
                    BIT_OR(bits), \
                    BIT_XOR(bits), \
                    VAR_POP(num), \
                    VAR_SAMP(num), \
                    STDDEV_POP(num), \
                    STDDEV_SAMP(num), \
                    MEDIAN(num), \
                    QUANTILE_CONT(num, 0.25), \
                    QUANTILE_DISC(num, 0.0), \
                    QUANTILE_DISC(num, 1.0) \
             FROM input GROUP BY grp",
        )
        .unwrap();
    let r = &res.rows()[0];
    assert_eq!(r[0], ScalarValue::Utf8("a".into()));
    assert_eq!(r[1], ScalarValue::Utf8("one,filtered,four,five".into()));
    // Explicit NULL kept in ARRAY_AGG even with FILTER!
    assert_eq!(
        r[2],
        ScalarValue::List(vec![
            ScalarValue::Utf8("one".into()),
            ScalarValue::Null,
            ScalarValue::Utf8("four".into()),
        ])
    );
    // Row with ord=1 has flag=false so MUST NOT win ARG_MIN; ord=5 (val=NULL) wins!
    assert_eq!(r[3], ScalarValue::Null);
    assert_eq!(r[4], ScalarValue::Utf8("four".into()));
    assert_eq!(r[5], ScalarValue::Utf8("one".into()));
    assert_eq!(r[6], ScalarValue::Bool(false));
    assert_eq!(r[7], ScalarValue::Bool(true));
    assert_eq!(r[8], ScalarValue::Int64(0b0001));
    assert_eq!(r[9], ScalarValue::Int64(0b1111));
    assert_eq!(r[10], ScalarValue::Int64(0b1101 ^ 0b1011 ^ 0b0111 ^ 0b1111));
    let ScalarValue::Float64(vp) = r[11] else {
        panic!()
    };
    let ScalarValue::Float64(vs) = r[12] else {
        panic!()
    };
    let ScalarValue::Float64(sp) = r[13] else {
        panic!()
    };
    let ScalarValue::Float64(ss) = r[14] else {
        panic!()
    };
    assert!((vp - 1.6).abs() < 1e-9);
    assert!((vs - 2.0).abs() < 1e-9);
    assert!((sp - 1.6f64.sqrt()).abs() < 1e-9);
    assert!((ss - 2.0f64.sqrt()).abs() < 1e-9);
    assert_eq!(r[15], ScalarValue::Float64(4.0));
    assert_eq!(r[16], ScalarValue::Float64(4.0));
    assert_eq!(r[17], ScalarValue::Float64(2.0));
    assert_eq!(r[18], ScalarValue::Float64(6.0));

    // Empty / all-NULL semantics
    let empty_res = eng
        .query_sql_serial(
            "SELECT STRING_AGG(val, ','), ARRAY_AGG(val), BOOL_AND(flag), BOOL_OR(flag), \
                    BIT_AND(bits), STDDEV_SAMP(num), VAR_POP(num), MEDIAN(num), QUANTILE_DISC(num, 0.5) \
             FROM input WHERE ord = 999",
        )
        .unwrap();
    assert!(
        empty_res.rows()[0]
            .iter()
            .all(|v| matches!(v, ScalarValue::Null))
    );

    // Single-row *_SAMP returns NULL
    let one_res = eng
        .query_sql_serial("SELECT STDDEV_SAMP(num), VAR_SAMP(num), STDDEV_POP(num), VAR_POP(num) FROM input WHERE ord = 10")
        .unwrap();
    assert_eq!(
        one_res.rows()[0],
        vec![
            ScalarValue::Null,
            ScalarValue::Null,
            ScalarValue::Float64(0.0),
            ScalarValue::Float64(0.0),
        ]
    );
}

#[test]
fn window_filter_accepts_aggregates_and_rejects_ranking() {
    let eng = sample_sales_engine();
    let res = eng
        .query_sql_serial(
            "SELECT id, \
                    SUM(amount) FILTER (WHERE region = 'us') OVER (ORDER BY id) AS us_sum, \
                    COUNT(*) FILTER (WHERE region = 'eu') OVER (ORDER BY id) AS eu_cnt, \
                    MAX(amount) FILTER (WHERE dept = 'eng') OVER () AS eng_max \
             FROM sales ORDER BY id",
        )
        .unwrap();
    let dec = |v: i128| ScalarValue::Decimal128 {
        value: v,
        precision: 38,
        scale: 0,
    };
    assert_eq!(res.rows().len(), 5);
    assert_eq!(res.rows()[0][1], dec(100));
    assert_eq!(res.rows()[1][1], dec(100));
    assert_eq!(res.rows()[1][2], ScalarValue::Int64(1));
    assert_eq!(res.rows()[4][1], dec(550));
    assert_eq!(res.rows()[4][2], ScalarValue::Int64(2));
    assert_eq!(res.rows()[0][3], ScalarValue::Int64(200));

    for bad in [
        "SELECT ROW_NUMBER() FILTER (WHERE amount > 0) OVER (ORDER BY id) FROM sales",
        "SELECT RANK() FILTER (WHERE amount > 0) OVER (ORDER BY id) FROM sales",
        "SELECT DENSE_RANK() FILTER (WHERE amount > 0) OVER (ORDER BY id) FROM sales",
        "SELECT PERCENT_RANK() FILTER (WHERE amount > 0) OVER (ORDER BY id) FROM sales",
        "SELECT CUME_DIST() FILTER (WHERE amount > 0) OVER (ORDER BY id) FROM sales",
        "SELECT LAG(amount) FILTER (WHERE amount > 0) OVER (ORDER BY id) FROM sales",
        "SELECT LEAD(amount) FILTER (WHERE amount > 0) OVER (ORDER BY id) FROM sales",
        "SELECT FIRST_VALUE(amount) FILTER (WHERE amount > 0) OVER (ORDER BY id) FROM sales",
        "SELECT LAST_VALUE(amount) FILTER (WHERE amount > 0) OVER (ORDER BY id) FROM sales",
        "SELECT NTH_VALUE(amount, 1) FILTER (WHERE amount > 0) OVER (ORDER BY id) FROM sales",
    ] {
        assert!(eng.query_sql_serial(bad).is_err(), "must reject: {bad}");
    }
}

#[test]
fn regexp_and_time_bucket_functions() {
    let schema = TableSchema::from_pairs([
        ("s", LogicalType::Utf8),
        ("pat", LogicalType::Utf8),
        (
            "ts",
            LogicalType::Timestamp64 {
                unit: stury::model::columnar::TimeUnit::Microsecond,
                tz_id: 0,
            },
        ),
    ]);
    let rows = vec![
        vec![
            ScalarValue::Utf8("Hello-123-World-456".into()),
            ScalarValue::Utf8("[0-9]+".into()),
            ScalarValue::Timestamp64 {
                ticks: (10 * 60 + 42) * 1_000_000,
                tz_id: 0,
                unit: stury::model::columnar::TimeUnit::Microsecond,
            },
        ],
        vec![
            ScalarValue::Utf8("abc".into()),
            ScalarValue::Utf8("[0-9]+".into()),
            ScalarValue::Timestamp64 {
                ticks: (14 * 60 + 59) * 1_000_000,
                tz_id: 0,
                unit: stury::model::columnar::TimeUnit::Microsecond,
            },
        ],
    ];
    let eng = QueryEngine::new().with_primary(Arc::new(
        BatchTableSource::from_rows(schema, &rows).unwrap(),
    ));

    let res = eng
        .query_sql_serial(
            "SELECT regexp_matches(s, 'hello', 'i'), \
                    regexp_replace(s, '[0-9]+', 'X'), \
                    regexp_replace(s, '[0-9]+', '[$0]', 'g'), \
                    regexp_extract(s, '([0-9]+)-([A-Za-z]+)', 2), \
                    regexp_split_to_array(s, '-'), \
                    regexp_matches(s, pat), \
                    strftime(time_bucket('5 minutes', ts), '%H:%M:%S') \
             FROM input",
        )
        .unwrap();
    assert_eq!(res.rows()[0][0], ScalarValue::Bool(true));
    assert_eq!(
        res.rows()[0][1],
        ScalarValue::Utf8("Hello-X-World-456".into())
    );
    assert_eq!(
        res.rows()[0][2],
        ScalarValue::Utf8("Hello-[123]-World-[456]".into())
    );
    assert_eq!(res.rows()[0][3], ScalarValue::Utf8("World".into()));
    assert_eq!(
        res.rows()[0][4],
        ScalarValue::List(vec![
            ScalarValue::Utf8("Hello".into()),
            ScalarValue::Utf8("123".into()),
            ScalarValue::Utf8("World".into()),
            ScalarValue::Utf8("456".into()),
        ])
    );
    assert_eq!(res.rows()[0][5], ScalarValue::Bool(true));
    assert_eq!(res.rows()[0][6], ScalarValue::Utf8("00:10:00".into()));
    assert_eq!(res.rows()[1][0], ScalarValue::Bool(false));
    assert_eq!(res.rows()[1][5], ScalarValue::Bool(false));
    assert_eq!(res.rows()[1][6], ScalarValue::Utf8("00:10:00".into()));

    // Month bucket & date_bucket
    let tb = eng
        .query_sql_serial(
            "SELECT strftime(time_bucket('1 month', TIMESTAMP '2024-03-19 12:34:56'), '%Y-%m-%d'), \
                    strftime(time_bucket('1 day', DATE '2024-03-19'), '%Y-%m-%d')",
        )
        .unwrap();
    assert_eq!(
        tb.rows(),
        vec![vec![
            ScalarValue::Utf8("2024-03-01".into()),
            ScalarValue::Utf8("2024-03-19".into()),
        ]]
    );

    // Invalid regex, nest_limit DoS, and invalid time_bucket interval rejected loudly
    assert!(
        eng.query_sql_serial("SELECT regexp_matches('a', '[unclosed')")
            .is_err()
    );
    let deep_re = format!("{}a{}", "(".repeat(40), ")".repeat(40));
    assert!(
        eng.query_sql_serial(&format!("SELECT regexp_matches('a', '{deep_re}')"))
            .is_err()
    );
    assert!(
        eng.query_sql_serial("SELECT time_bucket('0 seconds', DATE '2024-01-01')")
            .is_err()
    );
    assert!(
        eng.query_sql_serial("SELECT time_bucket('-5 minutes', DATE '2024-01-01')")
            .is_err()
    );
}

#[test]
fn generate_series_streaming_bounds_and_temporal() {
    let eng = QueryEngine::new();
    // Positive & negative steps
    let r = eng
        .query_sql_serial("SELECT i FROM generate_series(1, 5, 2) AS g(i)")
        .unwrap();
    assert_eq!(
        r.rows(),
        vec![
            vec![ScalarValue::Int64(1)],
            vec![ScalarValue::Int64(3)],
            vec![ScalarValue::Int64(5)],
        ]
    );
    let rneg = eng
        .query_sql_serial("SELECT i FROM generate_series(5, 1, -2) AS g(i)")
        .unwrap();
    assert_eq!(
        rneg.rows(),
        vec![
            vec![ScalarValue::Int64(5)],
            vec![ScalarValue::Int64(3)],
            vec![ScalarValue::Int64(1)],
        ]
    );
    // i64::MAX boundary without overflow
    let rmax = eng
        .query_sql_serial(&format!(
            "SELECT i FROM generate_series({}, {}, 2) AS g(i)",
            i64::MAX - 2,
            i64::MAX
        ))
        .unwrap();
    assert_eq!(
        rmax.rows(),
        vec![
            vec![ScalarValue::Int64(i64::MAX - 2)],
            vec![ScalarValue::Int64(i64::MAX)],
        ]
    );
    // NULL yields 0 rows
    let rnull = eng
        .query_sql_serial("SELECT i FROM generate_series(1, NULL) AS g(i)")
        .unwrap();
    assert!(rnull.rows().is_empty());
    // Step 0 rejected loudly
    assert!(
        eng.query_sql_serial("SELECT * FROM generate_series(1, 5, 0)")
            .is_err()
    );
    // Streaming > BATCH_SIZE (5000 rows)
    let rbig = eng
        .query_sql_serial("SELECT COUNT(*), MIN(i), MAX(i) FROM generate_series(1, 5000) AS g(i)")
        .unwrap();
    assert_eq!(
        rbig.rows(),
        vec![vec![
            ScalarValue::Int64(5000),
            ScalarValue::Int64(1),
            ScalarValue::Int64(5000),
        ]]
    );
    // Month-anchored calendar stepping (Jan 31 -> Feb 29 -> Mar 31)
    let rdate = eng
        .query_sql_serial(
            "SELECT strftime(d, '%Y-%m-%d') FROM generate_series(DATE '2024-01-31', DATE '2024-03-31', '1 month') AS g(d)",
        )
        .unwrap();
    assert_eq!(
        rdate.rows(),
        vec![
            vec![ScalarValue::Utf8("2024-01-31".into())],
            vec![ScalarValue::Utf8("2024-02-29".into())],
            vec![ScalarValue::Utf8("2024-03-31".into())],
        ]
    );
}

#[test]
fn union_by_name_order_by_all_and_select_rename() {
    let eng = sample_sales_engine();

    // UNION [ALL] BY NAME with case-insensitive alignment & left-then-right-only order & widening
    let u = eng
        .query_sql_serial(
            "SELECT 1 AS a, 2 AS b UNION ALL BY NAME SELECT 3.5 AS A, 9 AS c ORDER BY ALL",
        )
        .unwrap();
    assert_eq!(u.column_names, ["a", "b", "c"]);
    assert_eq!(
        u.rows(),
        vec![
            vec![
                ScalarValue::Float64(1.0),
                ScalarValue::Int64(2),
                ScalarValue::Null,
            ],
            vec![
                ScalarValue::Float64(3.5),
                ScalarValue::Null,
                ScalarValue::Int64(9),
            ],
        ]
    );

    // Duplicate names in UNION BY NAME rejected
    assert!(
        eng.query_sql_serial("SELECT 1 AS a, 2 AS A UNION BY NAME SELECT 3 AS a")
            .is_err()
    );
    assert!(
        eng.query_sql_serial("SELECT 1 AS a UNION BY NAME SELECT 2 AS b, 3 AS B")
            .is_err()
    );

    // strict_string_number_cmp honored in UNION BY NAME
    let strict_opts = QueryOptions {
        sql: SqlOptions {
            strict_string_number_cmp: true,
            ..SqlOptions::default()
        },
        ..QueryOptions::default()
    };
    assert!(
        QueryEngine::new()
            .with_options(strict_opts)
            .query_sql_serial("SELECT 1 AS a UNION ALL BY NAME SELECT 'hi' AS a")
            .is_err()
    );

    // SELECT * EXCLUDE -> REPLACE -> RENAME
    let rn = eng
        .query_sql_serial(
            "SELECT * EXCLUDE (region) REPLACE (amount * 2 AS amount) RENAME (dept AS department, amount AS doubled) \
             FROM sales ORDER BY ALL DESC LIMIT 2",
        )
        .unwrap();
    assert_eq!(rn.column_names, ["id", "department", "doubled"]);
    assert_eq!(
        rn.rows(),
        vec![
            vec![
                ScalarValue::Int64(5),
                ScalarValue::Utf8("ops".into()),
                ScalarValue::Int64(600),
            ],
            vec![
                ScalarValue::Int64(4),
                ScalarValue::Utf8("sales".into()),
                ScalarValue::Int64(100),
            ],
        ]
    );

    // ORDER BY ALL after GROUP BY and with DISTINCT
    let gba = eng
        .query_sql_serial("SELECT dept, SUM(amount) AS total FROM sales GROUP BY dept ORDER BY ALL")
        .unwrap();
    assert_eq!(gba.rows()[0][0], ScalarValue::Utf8("eng".into()));
    assert_eq!(gba.rows()[1][0], ScalarValue::Utf8("ops".into()));
    assert_eq!(gba.rows()[2][0], ScalarValue::Utf8("sales".into()));

    let dist = eng
        .query_sql_serial("SELECT DISTINCT dept FROM sales ORDER BY ALL DESC")
        .unwrap();
    assert_eq!(
        dist.rows(),
        vec![
            vec![ScalarValue::Utf8("sales".into())],
            vec![ScalarValue::Utf8("ops".into())],
            vec![ScalarValue::Utf8("eng".into())],
        ]
    );

    // Reject ORDER BY ALL, x
    assert!(
        eng.query_sql_serial("SELECT id FROM sales ORDER BY ALL, id")
            .is_err()
    );

    // Reject RENAME errors: excluded col, missing col, duplicate old, case-insensitive collision
    assert!(
        eng.query_sql_serial("SELECT * EXCLUDE (region) RENAME (region AS r) FROM sales")
            .is_err()
    );
    assert!(
        eng.query_sql_serial("SELECT * RENAME (nope AS x) FROM sales")
            .is_err()
    );
    assert!(
        eng.query_sql_serial("SELECT * RENAME (dept AS d1, DEPT AS d2) FROM sales")
            .is_err()
    );
    assert!(
        eng.query_sql_serial("SELECT * RENAME (dept AS REGION) FROM sales")
            .is_err()
    );
}

#[test]
fn select_rename_chains_and_agg_edge_cases() {
    use stury::model::columnar::{ColumnData, ColumnVector, DictKeys, TimeUnit, VectorBatch};

    let eng = sample_sales_engine();

    // 1. SELECT * RENAME swaps, chains, and JOIN with untouched duplicate column names
    let swap = eng
        .query_sql_serial(
            "SELECT * EXCLUDE (id, amount) RENAME (dept AS region, region AS dept) \
             FROM sales ORDER BY id LIMIT 1",
        )
        .unwrap();
    assert_eq!(swap.column_names, ["region", "dept"]);
    assert_eq!(
        swap.rows(),
        vec![vec![
            ScalarValue::Utf8("eng".into()),
            ScalarValue::Utf8("us".into()),
        ]]
    );

    let chain = eng
        .query_sql_serial(
            "SELECT * EXCLUDE (id, amount) RENAME (dept AS region, region AS loc) \
             FROM sales ORDER BY id LIMIT 1",
        )
        .unwrap();
    assert_eq!(chain.column_names, ["region", "loc"]);
    assert_eq!(
        chain.rows(),
        vec![vec![
            ScalarValue::Utf8("eng".into()),
            ScalarValue::Utf8("us".into()),
        ]]
    );

    let t1 = BatchTableSource::from_rows(
        TableSchema::from_pairs([("id", LogicalType::Int64), ("a", LogicalType::Int64)]),
        &[vec![ScalarValue::Int64(1), ScalarValue::Int64(10)]],
    )
    .unwrap();
    let t2 = BatchTableSource::from_rows(
        TableSchema::from_pairs([("id", LogicalType::Int64), ("b", LogicalType::Int64)]),
        &[vec![ScalarValue::Int64(1), ScalarValue::Int64(20)]],
    )
    .unwrap();
    let jeng = QueryEngine::new()
        .with_table("t1", Arc::new(t1))
        .with_table("t2", Arc::new(t2));
    let jrn = jeng
        .query_sql_serial("SELECT * RENAME (a AS a2) FROM t1 JOIN t2 ON t1.id = t2.id")
        .unwrap();
    assert_eq!(jrn.column_names, ["id", "a2", "id", "b"]);
    assert_eq!(
        jrn.rows(),
        vec![vec![
            ScalarValue::Int64(1),
            ScalarValue::Int64(10),
            ScalarValue::Int64(1),
            ScalarValue::Int64(20),
        ]]
    );
    assert!(
        jeng.query_sql_serial("SELECT * RENAME (id AS id2) FROM t1 JOIN t2 ON t1.id = t2.id")
            .is_err(),
        "ambiguous RENAME target on JOIN must error"
    );
    assert!(
        jeng.query_sql_serial("SELECT * RENAME (a AS id) FROM t1 JOIN t2 ON t1.id = t2.id")
            .is_err(),
        "RENAME colliding with untouched JOIN column must error"
    );

    // 2. ORDER BY ALL honored inside SELECT DISTINCT ON (...)
    let don_all = eng
        .query_sql_serial("SELECT DISTINCT ON (dept) dept, amount FROM sales ORDER BY ALL DESC")
        .unwrap();
    assert_eq!(
        don_all.rows(),
        vec![
            vec![ScalarValue::Utf8("sales".into()), ScalarValue::Int64(150)],
            vec![ScalarValue::Utf8("ops".into()), ScalarValue::Int64(300)],
            vec![ScalarValue::Utf8("eng".into()), ScalarValue::Int64(200)],
        ]
    );

    // 3. UNION BY NAME rejected inside WITH RECURSIVE
    assert!(
        eng.query_sql_serial(
            "WITH RECURSIVE r(n) AS (SELECT 1 AS n UNION ALL BY NAME SELECT n + 1 AS n FROM r WHERE n < 3) SELECT * FROM r"
        )
        .is_err()
    );

    // 4. MEAN window function with FILTER
    let mean_win = eng
        .query_sql_serial(
            "SELECT id, MEAN(amount) FILTER (WHERE region = 'us') OVER (ORDER BY id) \
             FROM sales ORDER BY id LIMIT 3",
        )
        .unwrap();
    assert_eq!(
        mean_win.rows(),
        vec![
            vec![ScalarValue::Int64(1), ScalarValue::Float64(100.0)],
            vec![ScalarValue::Int64(2), ScalarValue::Float64(100.0)],
            vec![ScalarValue::Int64(3), ScalarValue::Float64(125.0)],
        ]
    );

    // 5. ARRAY_AGG / ARG_MIN / ARG_MAX Variant FILTER + arity / star rejection
    let v_tbl = BatchTableSource::from_rows(
        TableSchema::from_pairs([
            ("v", LogicalType::Int64),
            ("ord", LogicalType::Int64),
            ("vf", LogicalType::Variant),
        ]),
        &[
            vec![
                ScalarValue::Int64(10),
                ScalarValue::Int64(1),
                ScalarValue::Bool(false),
            ],
            vec![
                ScalarValue::Int64(20),
                ScalarValue::Int64(2),
                ScalarValue::Bool(true),
            ],
            vec![
                ScalarValue::Int64(30),
                ScalarValue::Int64(3),
                ScalarValue::Bool(true),
            ],
        ],
    )
    .unwrap();
    let veng = QueryEngine::new().with_table("vt", Arc::new(v_tbl));
    let vres = veng
        .query_sql_serial(
            "SELECT ARRAY_AGG(v) FILTER (WHERE vf), ARG_MIN(v, ord) FILTER (WHERE vf), ARG_MAX(v, ord) FILTER (WHERE vf) FROM vt",
        )
        .unwrap();
    assert_eq!(
        vres.rows(),
        vec![vec![
            ScalarValue::List(vec![ScalarValue::Int64(20), ScalarValue::Int64(30)]),
            ScalarValue::Int64(20),
            ScalarValue::Int64(30),
        ]]
    );
    assert!(
        veng.query_sql_serial("SELECT ARRAY_AGG(*) FROM vt")
            .is_err()
    );
    assert!(
        veng.query_sql_serial("SELECT ARRAY_AGG(v, ord) FROM vt")
            .is_err()
    );
    assert!(veng.query_sql_serial("SELECT SUM(*) FROM vt").is_err());

    // 6. time_bucket with INTERVAL literal, '1 h', '0 hours 1 day', dynamic interval col, Timestamp origin
    let tb_tbl = BatchTableSource::from_rows(
        TableSchema::from_pairs([
            ("iv", LogicalType::Utf8),
            ("d", LogicalType::Date32),
            (
                "ts",
                LogicalType::Timestamp64 {
                    unit: TimeUnit::Microsecond,
                    tz_id: 0,
                },
            ),
        ]),
        &[vec![
            ScalarValue::Utf8("1 day".into()),
            ScalarValue::Date32(19_801), // 2024-03-19
            ScalarValue::Timestamp64 {
                ticks: 19_801 * 86_400_000_000 + (12 * 60 + 7) * 60_000_000,
                tz_id: 0,
                unit: TimeUnit::Microsecond,
            },
        ]],
    )
    .unwrap();
    let tb_eng = QueryEngine::new().with_table("tb", Arc::new(tb_tbl));
    let tb_res = tb_eng
        .query_sql_serial(
            "SELECT strftime(time_bucket(INTERVAL '5 minutes', ts), '%H:%M:%S'), \
                    time_bucket('1 h', d), \
                    time_bucket('0 hours 1 day', d), \
                    time_bucket(iv, d), \
                    time_bucket('1 day', d, TIMESTAMP '2024-03-19 06:00:00') \
             FROM tb",
        )
        .unwrap();
    assert_eq!(
        tb_res.schema,
        vec![
            LogicalType::Utf8,
            LogicalType::Timestamp64 {
                unit: TimeUnit::Microsecond,
                tz_id: 0,
            },
            LogicalType::Date32,
            LogicalType::Timestamp64 {
                unit: TimeUnit::Microsecond,
                tz_id: 0,
            },
            LogicalType::Timestamp64 {
                unit: TimeUnit::Microsecond,
                tz_id: 0,
            },
        ]
    );
    assert_eq!(tb_res.rows()[0][0], ScalarValue::Utf8("12:05:00".into()));
    assert_eq!(tb_res.rows()[0][2], ScalarValue::Date32(19_801));
    assert!(matches!(
        tb_res.rows()[0][1],
        ScalarValue::Timestamp64 { .. }
    ));
    assert!(matches!(
        tb_res.rows()[0][3],
        ScalarValue::Timestamp64 { .. }
    ));
    assert!(matches!(
        tb_res.rows()[0][4],
        ScalarValue::Timestamp64 { .. }
    ));

    // 7. generate_series rejects sub-microsecond, net-zero, and mixed-sign temporal intervals
    for bad_step in [
        "'500 nanoseconds'",
        "'1 day -24 hours'",
        "'1 day -25 hours'",
    ] {
        let q = format!(
            "SELECT * FROM generate_series(TIMESTAMP '2024-01-01 00:00:00', TIMESTAMP '2024-01-02 00:00:00', {bad_step})"
        );
        assert!(
            eng.query_sql_serial(&q).is_err(),
            "must reject step {bad_step}"
        );
    }
    let gs_ts_null = eng
        .query_sql_serial(
            "SELECT * FROM generate_series(TIMESTAMP '2024-01-01 00:00:00', TIMESTAMP '2024-01-02 00:00:00', NULL)",
        )
        .unwrap();
    assert!(gs_ts_null.rows().is_empty());
    assert_eq!(
        gs_ts_null.schema,
        vec![LogicalType::Timestamp64 {
            unit: TimeUnit::Microsecond,
            tz_id: 0,
        }]
    );
    let gs_d_null = eng
        .query_sql_serial(
            "SELECT * FROM generate_series(DATE '2024-01-01', DATE '2024-01-02', NULL)",
        )
        .unwrap();
    assert!(gs_d_null.rows().is_empty());
    assert_eq!(gs_d_null.schema, vec![LogicalType::Date32]);
    let gs_f64_edge = eng
        .query_sql_serial("SELECT x FROM generate_series(1e308, 1e308, 1e308) AS g(x)")
        .unwrap();
    assert_eq!(gs_f64_edge.rows(), vec![vec![ScalarValue::Float64(1e308)]]);

    // 8. regexp_split_to_array empty match after non-empty match & regexp_extract out-of-range group
    let rx = eng
        .query_sql_serial(
            "SELECT regexp_split_to_array('a,b', ',*'), \
                    regexp_split_to_array('abc', ''), \
                    regexp_extract('abc', '(a)(z)?', 2), \
                    regexp_extract('xyz', '(a)(b)', 2)",
        )
        .unwrap();
    assert_eq!(
        rx.rows(),
        vec![vec![
            ScalarValue::List(vec![
                ScalarValue::Utf8("a".into()),
                ScalarValue::Utf8("b".into()),
            ]),
            ScalarValue::List(vec![
                ScalarValue::Utf8("a".into()),
                ScalarValue::Utf8("b".into()),
                ScalarValue::Utf8("c".into()),
            ]),
            ScalarValue::Utf8("".into()),
            ScalarValue::Utf8("".into()),
        ]]
    );
    assert!(
        eng.query_sql_serial("SELECT regexp_extract('abc', '(a)', 2)")
            .is_err(),
        "out-of-range capture group must error"
    );

    // 9. UNION ALL BY NAME with missing List, Struct, Binary, and Dict columns
    let st_ty = LogicalType::Struct(Arc::from(
        vec![(Box::<str>::from("k"), LogicalType::Int64)].into_boxed_slice(),
    ));
    let dict_ty = LogicalType::Dict {
        key_bits: 16,
        value_type: Box::new(LogicalType::Utf8),
    };
    let dict_vals = Arc::new(
        ColumnVector::try_from_scalars(LogicalType::Utf8, &[ScalarValue::Utf8("tag".into())])
            .unwrap(),
    );
    let dict_col = ColumnVector::new(
        dict_ty.clone(),
        ColumnData::Dictionary {
            keys: DictKeys::U16(vec![0]),
            values: dict_vals,
        },
    );
    let complex_batch = VectorBatch::dense(
        vec![
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1])),
            ColumnVector::try_from_scalars(
                LogicalType::List(Box::new(LogicalType::Int64)),
                &[ScalarValue::List(vec![ScalarValue::Int64(7)])],
            )
            .unwrap(),
            ColumnVector::try_from_scalars(
                st_ty.clone(),
                &[ScalarValue::Struct(vec![(
                    Box::from("k"),
                    ScalarValue::Int64(9),
                )])],
            )
            .unwrap(),
            ColumnVector::try_from_scalars(
                LogicalType::Binary,
                &[ScalarValue::Binary(vec![0xDE, 0xAD])],
            )
            .unwrap(),
            dict_col,
        ],
        1,
        0,
    );
    let complex_schema = TableSchema::from_pairs([
        ("id", LogicalType::Int64),
        ("xs", LogicalType::List(Box::new(LogicalType::Int64))),
        ("st", st_ty),
        ("bin", LogicalType::Binary),
        ("d", dict_ty),
    ]);
    let complex_tbl = BatchTableSource::new(complex_schema, vec![complex_batch]);
    let simple_tbl = BatchTableSource::from_rows(
        TableSchema::from_pairs([("id", LogicalType::Int64)]),
        &[vec![ScalarValue::Int64(2)]],
    )
    .unwrap();
    let ueng = QueryEngine::new()
        .with_table("c", Arc::new(complex_tbl))
        .with_table("s", Arc::new(simple_tbl));
    let ures = ueng
        .query_sql_serial("SELECT * FROM c UNION ALL BY NAME SELECT * FROM s ORDER BY id")
        .unwrap();
    assert_eq!(ures.rows().len(), 2);
    assert_eq!(
        ures.rows()[0],
        vec![
            ScalarValue::Int64(1),
            ScalarValue::List(vec![ScalarValue::Int64(7)]),
            ScalarValue::Struct(vec![(Box::from("k"), ScalarValue::Int64(9))]),
            ScalarValue::Binary(vec![0xDE, 0xAD]),
            ScalarValue::Utf8("tag".into()),
        ]
    );
    assert_eq!(
        ures.rows()[1],
        vec![
            ScalarValue::Int64(2),
            ScalarValue::Null,
            ScalarValue::Null,
            ScalarValue::Null,
            ScalarValue::Null,
        ]
    );

    // Also test UNION ALL BY NAME with ARRAY_AGG missing from one branch
    let uarr = eng
        .query_sql_serial(
            "SELECT dept, ARRAY_AGG(id) AS ids FROM sales GROUP BY dept \
             UNION ALL BY NAME \
             SELECT 'empty' AS dept \
             ORDER BY dept",
        )
        .unwrap();
    assert_eq!(uarr.rows()[0][0], ScalarValue::Utf8("empty".into()));
    assert_eq!(uarr.rows()[0][1], ScalarValue::Null);

    // 10. BIT_AND / BIT_OR / BIT_XOR over UInt64 with bit 63 set in SQL
    let hi = 1u64 << 63;
    let u64_tbl = BatchTableSource::from_rows(
        TableSchema::from_pairs([("u", LogicalType::UInt64)]),
        &[
            vec![ScalarValue::UInt64(u64::MAX)],
            vec![ScalarValue::UInt64(hi)],
        ],
    )
    .unwrap();
    let u64_eng = QueryEngine::new().with_table("u64t", Arc::new(u64_tbl));
    let bres = u64_eng
        .query_sql_serial("SELECT BIT_AND(u), BIT_OR(u), BIT_XOR(u) FROM u64t")
        .unwrap();
    assert_eq!(
        bres.rows(),
        vec![vec![
            ScalarValue::UInt64(hi),
            ScalarValue::UInt64(u64::MAX),
            ScalarValue::UInt64(u64::MAX ^ hi),
        ]]
    );
}

#[test]
fn generate_series_try_and_dict_agg_edge_cases() {
    use stury::engine::{EvalErrorCode, eval_expr_arena, eval_expr_arena_capturing};
    use stury::ir::FrameInterval;
    use stury::lang::sql::{SqlCatalog, compile_sql};
    use stury::model::columnar::{
        ColumnData, ColumnVector, DictKeys, TimeUnit, ValidityBitmap, VectorBatch,
    };

    let eng = sample_sales_engine();

    // 1. Float64 generate_series monotonicity guard at precision limits
    let gs_2p53 = eng
        .query_sql_serial(
            "SELECT x FROM generate_series(9007199254740992.0, 9007199254740992.0, 0.5) AS g(x)",
        )
        .unwrap();
    assert_eq!(
        gs_2p53.rows(),
        vec![vec![ScalarValue::Float64(9_007_199_254_740_992.0)]]
    );
    let gs_1e20 = eng
        .query_sql_serial("SELECT x FROM generate_series(1e20, 1e20, 1e-10) AS g(x)")
        .unwrap();
    assert_eq!(gs_1e20.rows(), vec![vec![ScalarValue::Float64(1e20)]]);
    let gs_neg_2p53 = eng
        .query_sql_serial(
            "SELECT x FROM generate_series(-9007199254740992.0, -9007199254740992.0, -0.5) AS g(x)",
        )
        .unwrap();
    assert_eq!(
        gs_neg_2p53.rows(),
        vec![vec![ScalarValue::Float64(-9_007_199_254_740_992.0)]]
    );

    // 2. TRY(...) / ErrorPolicy::Capture & try_peel in regexp_* and time_bucket
    let ts_2024 = ScalarValue::Timestamp64 {
        ticks: 19_723 * 86_400_000_000,
        tz_id: 0,
        unit: TimeUnit::Microsecond,
    };
    let batch_1 = VectorBatch::dense(
        vec![ColumnVector::new(
            LogicalType::Int64,
            ColumnData::FlatI64(vec![1]),
        )],
        1,
        0,
    );
    let mut a = ExprArena::new();
    let null_e = a.lit_expr(ScalarValue::Null);
    let s_abc = a.lit_expr(ScalarValue::Utf8("abc".into()));
    let pat_a = a.lit_expr(ScalarValue::Utf8("(a)".into()));
    let pat_bad = a.lit_expr(ScalarValue::Utf8("[bad".into()));
    let rep_x = a.lit_expr(ScalarValue::Utf8("x".into()));
    let neg_one = a.lit_expr(ScalarValue::Int64(-1));
    let iv_neg_str = a.lit_expr(ScalarValue::Utf8("-1 day".into()));
    let iv_neg_lit = a.interval_expr(FrameInterval::from_days(-1));
    let iv_sub_us = a.lit_expr(ScalarValue::Utf8("1 second 500 nanoseconds".into()));
    let ts_lit = a.lit_expr(ts_2024);

    let re_ext_neg = a.call(BuiltinId::RegexpExtract, &[s_abc, pat_a, neg_one]);
    let try_ext = a.try_catch(re_ext_neg, null_e);
    let re_mat_bad = a.call(BuiltinId::RegexpMatches, &[s_abc, pat_bad]);
    let try_mat = a.try_catch(re_mat_bad, null_e);
    let re_rep_bad = a.call(BuiltinId::RegexpReplace, &[s_abc, pat_bad, rep_x]);
    let try_rep = a.try_catch(re_rep_bad, null_e);
    let re_spl_bad = a.call(BuiltinId::RegexpSplitToArray, &[s_abc, pat_bad]);
    let try_spl = a.try_catch(re_spl_bad, null_e);
    let tb_neg_str = a.call(BuiltinId::TimeBucket, &[iv_neg_str, ts_lit]);
    let try_tb_str = a.try_catch(tb_neg_str, null_e);
    let tb_neg_iv = a.call(BuiltinId::TimeBucket, &[iv_neg_lit, ts_lit]);
    let try_tb_iv = a.try_catch(tb_neg_iv, null_e);
    let tb_sub_us = a.call(BuiltinId::TimeBucket, &[iv_sub_us, ts_lit]);
    let try_tb_sub_us = a.try_catch(tb_sub_us, null_e);

    for expr in [
        try_ext,
        try_mat,
        try_rep,
        try_spl,
        try_tb_str,
        try_tb_iv,
        try_tb_sub_us,
    ] {
        let col = eval_expr_arena(&batch_1, &a, expr, EvalDialect::Sql3vl).unwrap();
        assert_eq!(col.slice_row_typed_scalar(0), ScalarValue::Null);
    }

    // Dynamic column containing valid and invalid regex '[bad' under TRY(...)
    let dyn_batch = VectorBatch::dense(
        vec![
            ColumnVector::try_from_scalars(
                LogicalType::Utf8,
                &[
                    ScalarValue::Utf8("abc".into()),
                    ScalarValue::Utf8("abc".into()),
                ],
            )
            .unwrap(),
            ColumnVector::try_from_scalars(
                LogicalType::Utf8,
                &[
                    ScalarValue::Utf8("(a)".into()),
                    ScalarValue::Utf8("[bad".into()),
                ],
            )
            .unwrap(),
        ],
        2,
        0,
    );
    let c0 = a.col(ColId(0));
    let c1 = a.col(ColId(1));
    let one = a.lit_expr(ScalarValue::Int64(1));

    let dyn_mat_call = a.call(BuiltinId::RegexpMatches, &[c0, c1]);
    let try_dyn_mat = a.try_catch(dyn_mat_call, null_e);
    let out_mat = eval_expr_arena(&dyn_batch, &a, try_dyn_mat, EvalDialect::Sql3vl).unwrap();
    assert_eq!(out_mat.slice_row_typed_scalar(0), ScalarValue::Bool(true));
    assert_eq!(out_mat.slice_row_typed_scalar(1), ScalarValue::Null);

    let dyn_rep_call = a.call(BuiltinId::RegexpReplace, &[c0, c1, rep_x]);
    let try_dyn_rep = a.try_catch(dyn_rep_call, null_e);
    let out_rep = eval_expr_arena(&dyn_batch, &a, try_dyn_rep, EvalDialect::Sql3vl).unwrap();
    assert_eq!(
        out_rep.slice_row_typed_scalar(0),
        ScalarValue::Utf8("xbc".into())
    );
    assert_eq!(out_rep.slice_row_typed_scalar(1), ScalarValue::Null);

    let dyn_ext_call = a.call(BuiltinId::RegexpExtract, &[c0, c1, one]);
    let try_dyn_ext = a.try_catch(dyn_ext_call, null_e);
    let out_ext = eval_expr_arena(&dyn_batch, &a, try_dyn_ext, EvalDialect::Sql3vl).unwrap();
    assert_eq!(
        out_ext.slice_row_typed_scalar(0),
        ScalarValue::Utf8("a".into())
    );
    assert_eq!(out_ext.slice_row_typed_scalar(1), ScalarValue::Null);

    let dyn_spl_call = a.call(BuiltinId::RegexpSplitToArray, &[c0, c1]);
    let (cap_spl, cap_spl_err) =
        eval_expr_arena_capturing(&dyn_batch, &a, dyn_spl_call, EvalDialect::Sql3vl).unwrap();
    assert_eq!(
        cap_spl.slice_row_typed_scalar(0),
        ScalarValue::List(vec![
            ScalarValue::Utf8("".into()),
            ScalarValue::Utf8("bc".into()),
        ])
    );
    assert_eq!(cap_spl.slice_row_typed_scalar(1), ScalarValue::Null);
    assert_eq!(cap_spl_err.code_at(0), None);
    assert_eq!(cap_spl_err.code_at(1), Some(EvalErrorCode::InvalidCast));
    let try_dyn_spl = a.try_catch(dyn_spl_call, null_e);
    let out_spl = eval_expr_arena(&dyn_batch, &a, try_dyn_spl, EvalDialect::Sql3vl).unwrap();
    assert!(out_spl.is_valid(0));
    assert_eq!(out_spl.slice_row_typed_scalar(1), ScalarValue::Null);

    // Dictionary peeling (`try_peel`) with unreferenced poison '[bad' pattern
    let dict_pat_vals = Arc::new(
        ColumnVector::try_from_scalars(
            LogicalType::Utf8,
            &[
                ScalarValue::Utf8("^a".into()),
                ScalarValue::Utf8("[bad".into()),
            ],
        )
        .unwrap(),
    );
    let dict_pat_col = ColumnVector::new(
        LogicalType::Dict {
            key_bits: 16,
            value_type: Box::new(LogicalType::Utf8),
        },
        ColumnData::Dictionary {
            keys: DictKeys::U16(vec![0; 16]),
            values: dict_pat_vals,
        },
    );
    let peel_batch = VectorBatch::dense(vec![dict_pat_col], 16, 0);
    let peel_call = a.call(BuiltinId::RegexpMatches, &[s_abc, c0]);
    let peel_out = eval_expr_arena(&peel_batch, &a, peel_call, EvalDialect::Sql3vl).unwrap();
    assert_eq!(peel_out.slice_row_typed_scalar(0), ScalarValue::Bool(true));

    // SQL-level TRY_CAST around failing regex/time_bucket calls
    let rx_tbl = BatchTableSource::from_rows(
        TableSchema::from_pairs([
            ("id", LogicalType::Int64),
            ("s", LogicalType::Utf8),
            ("pat", LogicalType::Utf8),
        ]),
        &[
            vec![
                ScalarValue::Int64(1),
                ScalarValue::Utf8("abc".into()),
                ScalarValue::Utf8("^a".into()),
            ],
            vec![
                ScalarValue::Int64(2),
                ScalarValue::Utf8("abc".into()),
                ScalarValue::Utf8("[bad".into()),
            ],
        ],
    )
    .unwrap();
    let rx_eng = QueryEngine::new().with_table("rx", Arc::new(rx_tbl));
    let try_sql = rx_eng
        .query_sql_serial(
            "SELECT TRY_CAST(regexp_extract('abc', '(a)', -1) AS VARCHAR), \
                    TRY_CAST(regexp_matches('abc', '[bad') AS BOOLEAN), \
                    TRY_CAST(time_bucket('-1 day', TIMESTAMP '2024-01-01 00:00:00') AS TIMESTAMP), \
                    TRY_CAST(regexp_matches(s, pat) AS BOOLEAN) \
             FROM rx ORDER BY id",
        )
        .unwrap();
    assert_eq!(
        try_sql.rows(),
        vec![
            vec![
                ScalarValue::Null,
                ScalarValue::Null,
                ScalarValue::Null,
                ScalarValue::Bool(true),
            ],
            vec![
                ScalarValue::Null,
                ScalarValue::Null,
                ScalarValue::Null,
                ScalarValue::Null,
            ],
        ]
    );

    // 3 & 5. Bind-time rejection of numeric generate_series with INTERVAL step + checked_neg overflow
    let empty_cat = SqlCatalog::new();
    for bad_gs in [
        "SELECT * FROM generate_series(1, 5, INTERVAL '1 day')",
        "SELECT * FROM generate_series(1, NULL, INTERVAL '1 day')",
        "SELECT * FROM generate_series(1.0, 5.0, INTERVAL '1 day')",
        "SELECT * FROM generate_series(DATE '2024-01-01', DATE '2024-01-02', -INTERVAL '-2147483648 days')",
    ] {
        assert!(
            compile_sql(bad_gs, &empty_cat).is_err(),
            "must reject at bind time: {bad_gs}"
        );
    }
    let gs_neg_iv = eng
        .query_sql_serial(
            "SELECT * FROM generate_series(DATE '2024-01-03', DATE '2024-01-01', -INTERVAL '1 day')",
        )
        .unwrap();
    assert_eq!(gs_neg_iv.rows().len(), 3);

    // 4. Binder unwraps LogicalType::Dict for ARRAY_AGG / ARG_MIN / ARG_MAX / ANY_VALUE / QUANTILE_DISC
    let dict_ty = LogicalType::Dict {
        key_bits: 16,
        value_type: Box::new(LogicalType::Utf8),
    };
    let d_vals = Arc::new(
        ColumnVector::try_from_scalars(
            LogicalType::Utf8,
            &[
                ScalarValue::Utf8("alpha".into()),
                ScalarValue::Utf8("beta".into()),
            ],
        )
        .unwrap(),
    );
    let d_batch = VectorBatch::dense(
        vec![
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2])),
            ColumnVector::new(
                dict_ty.clone(),
                ColumnData::Dictionary {
                    keys: DictKeys::U16(vec![0, 1]),
                    values: d_vals,
                },
            ),
        ],
        2,
        0,
    );
    let dict_tbl = BatchTableSource::new(
        TableSchema::from_pairs([("id", LogicalType::Int64), ("d", dict_ty)]),
        vec![d_batch],
    );
    let plain_tbl = BatchTableSource::from_rows(
        TableSchema::from_pairs([("id", LogicalType::Int64), ("d", LogicalType::Utf8)]),
        &[vec![
            ScalarValue::Int64(3),
            ScalarValue::Utf8("gamma".into()),
        ]],
    )
    .unwrap();
    let deng = QueryEngine::new()
        .with_table("dt", Arc::new(dict_tbl))
        .with_table("pt", Arc::new(plain_tbl));

    let ua = deng
        .query_sql_serial(
            "SELECT ARRAY_AGG(d) AS xs FROM dt UNION ALL SELECT ARRAY_AGG(d) AS xs FROM pt",
        )
        .unwrap();
    assert_eq!(
        ua.schema,
        vec![LogicalType::List(Box::new(LogicalType::Utf8))]
    );
    assert_eq!(
        ua.rows(),
        vec![
            vec![ScalarValue::List(vec![
                ScalarValue::Utf8("alpha".into()),
                ScalarValue::Utf8("beta".into()),
            ])],
            vec![ScalarValue::List(vec![ScalarValue::Utf8("gamma".into())])],
        ]
    );

    let ubn = deng
        .query_sql_serial(
            "SELECT ARRAY_AGG(d) AS xs, ARG_MIN(d, id) AS mn, ARG_MAX(d, id) AS mx, \
                    ANY_VALUE(d) AS av, QUANTILE_DISC(d, 0.5) AS qd \
             FROM dt \
             UNION ALL BY NAME \
             SELECT 'pad' AS tag",
        )
        .unwrap();
    assert_eq!(
        ubn.schema,
        vec![
            LogicalType::List(Box::new(LogicalType::Utf8)),
            LogicalType::Utf8,
            LogicalType::Utf8,
            LogicalType::Utf8,
            LogicalType::Utf8,
            LogicalType::Utf8,
        ]
    );
    assert_eq!(ubn.rows().len(), 2);
    assert_eq!(ubn.rows()[0][1], ScalarValue::Utf8("alpha".into()));
    assert_eq!(ubn.rows()[0][2], ScalarValue::Utf8("beta".into()));
    assert_eq!(ubn.rows()[1][0], ScalarValue::Null);
    assert_eq!(ubn.rows()[1][5], ScalarValue::Utf8("pad".into()));

    // 6. time_bucket rejects sub-microsecond nanoseconds
    assert!(
        eng.query_sql_serial(
            "SELECT time_bucket('1 second 500 nanoseconds', TIMESTAMP '2024-01-01 00:00:00')"
        )
        .is_err()
    );
    assert!(
        eng.query_sql_serial(
            "SELECT time_bucket(INTERVAL '1 second 500 nanoseconds', TIMESTAMP '2024-01-01 00:00:00')"
        )
        .is_err()
    );

    // 7. Cast of Constant(Null) preserves src.absent() bitmap
    let mut abs_bm = ValidityBitmap::all_null(2);
    abs_bm.set_valid(1);
    let const_null_with_abs = ColumnVector::with_validity_and_absent(
        LogicalType::Null,
        ColumnData::Constant {
            value: ScalarValue::Null,
            len: 2,
        },
        Some(ValidityBitmap::all_null(2)),
        Some(Box::new(abs_bm)),
    );
    let abs_batch = VectorBatch::dense(vec![const_null_with_abs], 2, 0);
    let cast_i64 = a.cast(c0, LogicalType::Int64);
    let cast_out = eval_expr_arena(&abs_batch, &a, cast_i64, EvalDialect::Sq).unwrap();
    assert!(!cast_out.is_valid(0) && !cast_out.is_absent(0));
    assert!(!cast_out.is_valid(1) && cast_out.is_absent(1));
}

#[test]
fn sql_under_interval_join_and_null_propagation() {
    let sections_src = BatchTableSource::from_rows(
        TableSchema::from_pairs([
            ("slug", LogicalType::Utf8),
            ("pre", LogicalType::Int32),
            ("post", LogicalType::Int32),
        ]),
        &[
            vec![
                ScalarValue::Utf8(String::from("guide")),
                ScalarValue::Int32(1),
                ScalarValue::Int32(8),
            ],
            vec![
                ScalarValue::Utf8(String::from("install")),
                ScalarValue::Int32(4),
                ScalarValue::Int32(7),
            ],
            vec![
                ScalarValue::Utf8(String::from("faq")),
                ScalarValue::Int32(9),
                ScalarValue::Int32(12),
            ],
        ],
    );
    let code_src = BatchTableSource::from_rows(
        TableSchema::from_pairs([
            ("lang", LogicalType::Utf8),
            ("pre", LogicalType::Int32),
            ("post", LogicalType::Int32),
        ]),
        &[
            vec![
                ScalarValue::Utf8(String::from("rust")),
                ScalarValue::Int32(5),
                ScalarValue::Int32(6),
            ],
            vec![
                ScalarValue::Utf8(String::from("sh")),
                ScalarValue::Int32(10),
                ScalarValue::Int32(11),
            ],
        ],
    );

    let eng = QueryEngine::new()
        .with_table("sections", Arc::new(sections_src.unwrap()))
        .with_table("code", Arc::new(code_src.unwrap()));

    let res = eng
        .query_sql_serial(
            "SELECT s.slug, c.lang FROM sections s JOIN code c ON under(c.pre, c.post, s.pre, s.post) ORDER BY s.pre, c.pre",
        )
        .unwrap();
    let rows = res.rows();
    assert_eq!(rows.len(), 3); // guide->rust, install->rust, faq->sh
    assert_eq!(rows[0][0], ScalarValue::Utf8(String::from("guide")));
    assert_eq!(rows[1][0], ScalarValue::Utf8(String::from("install")));
    assert_eq!(rows[2][0], ScalarValue::Utf8(String::from("faq")));

    // Strict `<` (self is not under self) + Int64 + UInt64::MAX + SQL 3VL NULL propagation.
    let check_res = eng
        .query_sql_serial(
            "SELECT under(5, 6, 1, 8), under(1, 8, 1, 8), under(CAST(5 AS BIGINT), CAST(6 AS BIGINT), 1, 8), under(NULL, 6, 1, 8), under(5, 6, 1, CAST('18446744073709551615' AS UINT64))",
        )
        .unwrap();
    let check = check_res.rows();
    assert_eq!(check[0][0], ScalarValue::Bool(true));
    assert_eq!(check[0][1], ScalarValue::Bool(false));
    assert_eq!(check[0][2], ScalarValue::Bool(true));
    assert_eq!(check[0][3], ScalarValue::Null);
    assert_eq!(check[0][4], ScalarValue::Bool(true));
}
