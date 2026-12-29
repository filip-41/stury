//! Integration tests for multi-reference CTE spooling (`WithCte` + `SharedCteScan`),
//! `ASOF [INNER | LEFT] JOIN`, and unified min-heap `RangeJoinSpec` (`BETWEEN`).

use std::sync::Arc;

use stury::host::{InlineExecutor, MemSpillIo, NeverCancel, NoopClock, ThreadPoolExecutor};
use stury::ir::{
    AsofCmp, AsofSpec, AsofTolerance, JoinKind, JoinSpec, PlanArena, PlanOp, RangeJoinSpec,
};
use stury::lang::sql::TableSchema;
use stury::model::columnar::{LogicalType, ScalarValue, TimeUnit};
use stury::ops::query::{BatchTableSource, QueryEngine, QueryOptions};

fn engine_with(tables: Vec<(&str, TableSchema, Vec<Vec<ScalarValue>>)>) -> QueryEngine {
    let mut eng = QueryEngine::new();
    for (name, schema, rows) in tables {
        eng = eng.with_table(
            name,
            Arc::new(BatchTableSource::from_rows(schema, &rows).unwrap()),
        );
    }
    eng
}

fn explain(eng: &QueryEngine, sql: &str) -> String {
    let res = eng
        .query_sql_serial(&format!("EXPLAIN {sql}"))
        .expect("EXPLAIN failed");
    match &res.rows()[0][0] {
        ScalarValue::Utf8(s) => s.clone(),
        other => panic!("expected Utf8 explain output, got {other:?}"),
    }
}

fn explain_optimized(eng: &QueryEngine, sql: &str) -> String {
    let full = explain(eng, sql);
    full.split("== Optimized Physical Plan ==")
        .nth(1)
        .unwrap_or(&full)
        .to_string()
}

#[test]
fn shared_cte_single_scan_isolated_consumer_filters_and_union_pruning() {
    let t_schema = TableSchema::from_pairs([
        ("id", LogicalType::Int64),
        ("x", LogicalType::Int64),
        ("unused_col", LogicalType::Int64),
        ("a_only", LogicalType::Int64),
        ("b_only", LogicalType::Int64),
    ]);
    let rows = vec![
        vec![
            ScalarValue::Int64(1),
            ScalarValue::Int64(5),
            ScalarValue::Int64(999),
            ScalarValue::Int64(11),
            ScalarValue::Int64(111),
        ],
        vec![
            ScalarValue::Int64(2),
            ScalarValue::Int64(50),
            ScalarValue::Int64(999),
            ScalarValue::Int64(22),
            ScalarValue::Int64(222),
        ],
        vec![
            ScalarValue::Int64(3),
            ScalarValue::Int64(150),
            ScalarValue::Int64(999),
            ScalarValue::Int64(33),
            ScalarValue::Int64(333),
        ],
        vec![
            ScalarValue::Int64(4),
            ScalarValue::Int64(200),
            ScalarValue::Int64(999),
            ScalarValue::Int64(44),
            ScalarValue::Int64(444),
        ],
    ];
    let eng = engine_with(vec![("t", t_schema, rows)]);

    // Consumer A filters `x < 10`, consumer B filters `x > 100`.
    // Both must return their own correct rows while `t` is scanned ONCE!
    let sql = "WITH c AS (SELECT * FROM t) \
               SELECT a.id, a.a_only, b.id AS bid, b.b_only \
               FROM (SELECT * FROM c WHERE x < 10) a \
               CROSS JOIN (SELECT * FROM c WHERE x > 100) b \
               ORDER BY b.id";
    let plan_txt = explain_optimized(&eng, sql);
    assert_eq!(
        plan_txt.matches("Scan[t").count(),
        1,
        "expected single scan of t in optimized EXPLAIN:\n{plan_txt}"
    );
    assert!(
        plan_txt.contains("WithCte["),
        "expected WithCte in EXPLAIN:\n{plan_txt}"
    );
    assert_eq!(
        plan_txt.matches("SharedCteScan[").count(),
        2,
        "expected 2 SharedCteScan consumers in EXPLAIN:\n{plan_txt}"
    );
    assert!(
        plan_txt.contains("Scan[t] proj=[id, x, a_only, b_only]"),
        "expected unused_col to be pruned from Scan[t] in shared CTE def:\n{plan_txt}"
    );

    let res = eng.query_sql_serial(sql).unwrap();
    assert_eq!(
        res.rows(),
        vec![
            vec![
                ScalarValue::Int64(1),
                ScalarValue::Int64(11),
                ScalarValue::Int64(3),
                ScalarValue::Int64(333),
            ],
            vec![
                ScalarValue::Int64(1),
                ScalarValue::Int64(11),
                ScalarValue::Int64(4),
                ScalarValue::Int64(444),
            ],
        ]
    );
}

#[test]
fn shared_cte_nested_chained_single_ref_and_recursive_cte() {
    let schema =
        TableSchema::from_pairs([("id", LogicalType::Int64), ("parent", LogicalType::Int64)]);
    let rows = vec![
        vec![ScalarValue::Int64(1), ScalarValue::Null],
        vec![ScalarValue::Int64(2), ScalarValue::Int64(1)],
        vec![ScalarValue::Int64(3), ScalarValue::Int64(2)],
        vec![ScalarValue::Int64(4), ScalarValue::Int64(1)],
    ];
    let eng = engine_with(vec![("nodes", schema, rows)]);

    // Chained single-ref CTEs (`c1 -> c2 -> c3`) must inline cleanly with zero WithCte nodes.
    let chain_sql = "WITH c1 AS (SELECT id FROM nodes), \
                          c2 AS (SELECT id FROM c1), \
                          c3 AS (SELECT id FROM c2) \
                     SELECT id FROM c3 ORDER BY id";
    let chain_plan = explain(&eng, chain_sql);
    assert!(
        !chain_plan.contains("WithCte[") && !chain_plan.contains("SharedCteScan["),
        "single-ref chain should inline:\n{chain_plan}"
    );
    let chain_res = eng.query_sql_serial(chain_sql).unwrap();
    assert_eq!(
        chain_res.rows(),
        vec![
            vec![ScalarValue::Int64(1)],
            vec![ScalarValue::Int64(2)],
            vec![ScalarValue::Int64(3)],
            vec![ScalarValue::Int64(4)],
        ]
    );

    // Nested shared CTEs: c1 used twice in c2, c2 used twice in final join.
    let nested_sql = "WITH c1 AS (SELECT id FROM nodes), \
                           c2 AS (SELECT a.id FROM c1 a JOIN c1 b ON a.id = b.id) \
                      SELECT x.id FROM c2 x JOIN c2 y ON x.id = y.id ORDER BY x.id";
    let nested_plan = explain_optimized(&eng, nested_sql);
    assert_eq!(
        nested_plan.matches("WithCte[").count(),
        2,
        "expected 2 WithCte wrappers:\n{nested_plan}"
    );
    assert_eq!(
        nested_plan.matches("Scan[nodes").count(),
        1,
        "expected single scan of nodes:\n{nested_plan}"
    );
    assert_eq!(eng.query_sql_serial(nested_sql).unwrap().row_count(), 4);

    // Shared non-recursive CTE referenced inside `RecursiveCte::anchor` and `RecursiveCte::step`.
    let rec_sql = "WITH RECURSIVE base AS (SELECT id, parent FROM nodes), \
                        tree AS ( \
                            SELECT id, parent FROM base WHERE parent IS NULL \
                            UNION ALL \
                            SELECT b.id, b.parent FROM tree t JOIN base b ON b.parent = t.id \
                        ) \
                   SELECT id FROM tree ORDER BY id";
    let rec_plan = explain_optimized(&eng, rec_sql);
    let with_pos = rec_plan.find("WithCte[").expect("expected WithCte");
    let rec_pos = rec_plan
        .find("RecursiveCte[")
        .expect("expected RecursiveCte");
    assert!(
        with_pos < rec_pos,
        "WithCte must be hoisted outside RecursiveCte:\n{rec_plan}"
    );
    let rec_res = eng.query_sql_serial(rec_sql).unwrap();
    assert_eq!(
        rec_res.rows(),
        vec![
            vec![ScalarValue::Int64(1)],
            vec![ScalarValue::Int64(2)],
            vec![ScalarValue::Int64(3)],
            vec![ScalarValue::Int64(4)],
        ]
    );
}

#[test]
fn shared_cte_tight_memory_spill_to_disk() {
    let schema = TableSchema::from_pairs([("id", LogicalType::Int64), ("v", LogicalType::Int64)]);
    let rows: Vec<Vec<ScalarValue>> = (0..5_000i64)
        .map(|i| vec![ScalarValue::Int64(i), ScalarValue::Int64(i * 3)])
        .collect();
    let src = Arc::new(BatchTableSource::from_rows(schema, &rows).unwrap());
    let spill_io = Arc::new(MemSpillIo::new(16 << 20));
    let mut opts = QueryOptions::default();
    opts.engine.memory_limit = 64 * 1024;
    opts.engine.spill_io = Some(spill_io);
    let eng = QueryEngine::new().with_options(opts).with_table("t", src);

    let sql = "WITH c AS (SELECT id, v FROM t) \
               SELECT COUNT(*) FROM (SELECT id FROM c WHERE id < 2000) a \
               JOIN (SELECT id FROM c WHERE id >= 1500) b ON a.id = b.id";
    let res = eng.query_sql_serial(sql).unwrap();
    assert_eq!(res.rows(), vec![vec![ScalarValue::Int64(500)]]);
    assert!(
        res.profile.ops.iter().any(|op| op.spilled_bytes > 0),
        "expected spilled_bytes > 0 under tight memory limit: {:?}",
        res.profile.ops
    );
}

#[test]
fn asof_inner_and_left_all_four_comparators_and_keyed() {
    let l_schema = TableSchema::from_pairs([
        ("sym", LogicalType::Utf8),
        ("ts", LogicalType::Int64),
        ("qty", LogicalType::Int64),
    ]);
    let r_schema = TableSchema::from_pairs([
        ("sym", LogicalType::Utf8),
        ("ts", LogicalType::Int64),
        ("px", LogicalType::Int64),
    ]);
    let l_rows = vec![
        vec![
            ScalarValue::Utf8("A".into()),
            ScalarValue::Int64(5),
            ScalarValue::Int64(1),
        ],
        vec![
            ScalarValue::Utf8("A".into()),
            ScalarValue::Int64(10),
            ScalarValue::Int64(2),
        ],
        vec![
            ScalarValue::Utf8("A".into()),
            ScalarValue::Int64(15),
            ScalarValue::Int64(3),
        ],
        vec![
            ScalarValue::Utf8("A".into()),
            ScalarValue::Int64(25),
            ScalarValue::Int64(4),
        ],
        vec![
            ScalarValue::Utf8("Z".into()),
            ScalarValue::Int64(10),
            ScalarValue::Int64(5),
        ],
    ];
    let r_rows = vec![
        vec![
            ScalarValue::Utf8("A".into()),
            ScalarValue::Int64(10),
            ScalarValue::Int64(100),
        ],
        vec![
            ScalarValue::Utf8("A".into()),
            ScalarValue::Int64(20),
            ScalarValue::Int64(200),
        ],
    ];
    let eng = engine_with(vec![("l", l_schema, l_rows), ("r", r_schema, r_rows)]);

    let run = |sql: &str| {
        eng.query_sql_serial(sql)
            .unwrap()
            .rows()
            .iter()
            .map(|r| {
                let q = match r[0] {
                    ScalarValue::Int64(v) => v,
                    _ => -1,
                };
                let p = match r[1] {
                    ScalarValue::Int64(v) => Some(v),
                    ScalarValue::Null => None,
                    _ => panic!(),
                };
                (q, p)
            })
            .collect::<Vec<_>>()
    };

    // Ge: greatest r.ts <= l.ts
    assert_eq!(
        run(
            "SELECT l.qty, r.px FROM l ASOF JOIN r ON l.sym = r.sym AND l.ts >= r.ts ORDER BY l.qty"
        ),
        vec![(2, Some(100)), (3, Some(100)), (4, Some(200))]
    );
    assert_eq!(
        run(
            "SELECT l.qty, r.px FROM l ASOF LEFT JOIN r ON l.sym = r.sym AND l.ts >= r.ts ORDER BY l.qty"
        ),
        vec![
            (1, None),
            (2, Some(100)),
            (3, Some(100)),
            (4, Some(200)),
            (5, None)
        ]
    );
    // Gt: greatest r.ts < l.ts
    assert_eq!(
        run(
            "SELECT l.qty, r.px FROM l ASOF JOIN r ON l.sym = r.sym AND l.ts > r.ts ORDER BY l.qty"
        ),
        vec![(3, Some(100)), (4, Some(200))]
    );
    // Le: least r.ts >= l.ts
    assert_eq!(
        run(
            "SELECT l.qty, r.px FROM l ASOF LEFT JOIN r ON l.sym = r.sym AND l.ts <= r.ts ORDER BY l.qty"
        ),
        vec![
            (1, Some(100)),
            (2, Some(100)),
            (3, Some(200)),
            (4, None),
            (5, None)
        ]
    );
    // Lt: least r.ts > l.ts
    assert_eq!(
        run(
            "SELECT l.qty, r.px FROM l ASOF LEFT JOIN r ON l.sym = r.sym AND l.ts < r.ts ORDER BY l.qty"
        ),
        vec![
            (1, Some(100)),
            (2, Some(200)),
            (3, Some(200)),
            (4, None),
            (5, None)
        ]
    );

    // Flipped operand order (`r.ts <= l.ts` == `l.ts >= r.ts`).
    assert_eq!(
        run(
            "SELECT l.qty, r.px FROM l ASOF JOIN r ON l.sym = r.sym AND r.ts <= l.ts ORDER BY l.qty"
        ),
        vec![(2, Some(100)), (3, Some(100)), (4, Some(200))]
    );
}

#[test]
fn asof_tolerance_null_nan_skipping_tie_break_and_rejections() {
    // 1. Float NaN & NULL skipping (must NOT sort NaN before -inf!).
    let f_schema =
        TableSchema::from_pairs([("id", LogicalType::Int64), ("ts", LogicalType::Float64)]);
    let l_f = vec![
        vec![ScalarValue::Int64(1), ScalarValue::Float64(f64::NAN)],
        vec![ScalarValue::Int64(2), ScalarValue::Null],
        vec![ScalarValue::Int64(3), ScalarValue::Float64(10.0)],
        vec![ScalarValue::Int64(4), ScalarValue::Float64(100.0)],
    ];
    let r_f = vec![
        vec![ScalarValue::Int64(10), ScalarValue::Float64(f64::NAN)],
        vec![ScalarValue::Int64(20), ScalarValue::Null],
        vec![ScalarValue::Int64(30), ScalarValue::Float64(8.0)],
        vec![ScalarValue::Int64(40), ScalarValue::Float64(50.0)],
    ];
    let eng_f = engine_with(vec![("l", f_schema.clone(), l_f), ("r", f_schema, r_f)]);
    let f_res = eng_f
        .query_sql_serial(
            "SELECT l.id, r.id FROM l ASOF LEFT JOIN r ON l.ts >= r.ts TOLERANCE 5.0 ORDER BY l.id",
        )
        .unwrap();
    assert_eq!(
        f_res.rows(),
        vec![
            vec![ScalarValue::Int64(1), ScalarValue::Null],
            vec![ScalarValue::Int64(2), ScalarValue::Null],
            vec![ScalarValue::Int64(3), ScalarValue::Int64(30)],
            vec![ScalarValue::Int64(4), ScalarValue::Null],
        ]
    );

    // 2. Duplicate right timestamps: deterministic tie-breaking with 1t == Nt parity.
    let d_schema =
        TableSchema::from_pairs([("id", LogicalType::Int64), ("ts", LogicalType::Int64)]);
    let l_d = vec![
        vec![ScalarValue::Int64(1), ScalarValue::Int64(10)],
        vec![ScalarValue::Int64(2), ScalarValue::Int64(15)],
    ];
    let r_d = vec![
        vec![ScalarValue::Int64(100), ScalarValue::Int64(10)],
        vec![ScalarValue::Int64(101), ScalarValue::Int64(10)],
        vec![ScalarValue::Int64(102), ScalarValue::Int64(10)],
    ];
    let eng_d = engine_with(vec![("l", d_schema.clone(), l_d), ("r", d_schema, r_d)]);
    let sql_d = "SELECT l.id, r.id FROM l ASOF JOIN r ON l.ts >= r.ts ORDER BY l.id";
    let res_1t = eng_d
        .query_sql(sql_d, &InlineExecutor, &NeverCancel, &NoopClock)
        .unwrap();
    let pool4 = ThreadPoolExecutor::new(4);
    let res_4t = eng_d
        .query_sql(sql_d, &pool4, &NeverCancel, &NoopClock)
        .unwrap();
    assert_eq!(res_1t.rows(), res_4t.rows());

    // 3. Mixed Timestamp64 units (Second vs Millisecond) and Date32 with Interval tolerance.
    let ts_s = TableSchema::from_pairs([
        ("id", LogicalType::Int64),
        (
            "ts",
            LogicalType::Timestamp64 {
                unit: TimeUnit::Second,
                tz_id: 0,
            },
        ),
    ]);
    let ts_ms = TableSchema::from_pairs([
        ("id", LogicalType::Int64),
        (
            "ts",
            LogicalType::Timestamp64 {
                unit: TimeUnit::Millisecond,
                tz_id: 0,
            },
        ),
    ]);
    let eng_ts = engine_with(vec![
        (
            "l",
            ts_s,
            vec![
                vec![
                    ScalarValue::Int64(1),
                    ScalarValue::Timestamp64 {
                        ticks: 100,
                        unit: TimeUnit::Second,
                        tz_id: 0,
                    },
                ],
                vec![
                    ScalarValue::Int64(2),
                    ScalarValue::Timestamp64 {
                        ticks: 200,
                        unit: TimeUnit::Second,
                        tz_id: 0,
                    },
                ],
            ],
        ),
        (
            "r",
            ts_ms,
            vec![vec![
                ScalarValue::Int64(99),
                ScalarValue::Timestamp64 {
                    ticks: 95_000,
                    unit: TimeUnit::Millisecond,
                    tz_id: 0,
                },
            ]],
        ),
    ]);
    let ts_res = eng_ts
        .query_sql_serial(
            "SELECT l.id, r.id FROM l ASOF LEFT JOIN r ON l.ts >= r.ts TOLERANCE INTERVAL '10 seconds' ORDER BY l.id",
        )
        .unwrap();
    assert_eq!(
        ts_res.rows(),
        vec![
            vec![ScalarValue::Int64(1), ScalarValue::Int64(99)],
            vec![ScalarValue::Int64(2), ScalarValue::Null],
        ]
    );

    // 4. Rejections: USING, NATURAL, arbitrary cross-side residual, negative/NaN tolerance, tz mismatch.
    let bad_queries = [
        "SELECT * FROM l ASOF JOIN r USING (ts)",
        "SELECT * FROM l NATURAL ASOF JOIN r",
        "SELECT * FROM l ASOF JOIN r ON l.ts >= r.ts AND l.id != r.id",
        "SELECT * FROM l ASOF JOIN r ON l.ts >= r.ts TOLERANCE -5",
        "SELECT * FROM l ASOF JOIN r ON l.ts >= r.ts TOLERANCE -1.5",
        "SELECT * FROM l ASOF JOIN r ON l.ts >= r.ts TOLERANCE INTERVAL '-5 seconds'",
        "SELECT * FROM l ASOF RIGHT JOIN r ON l.ts >= r.ts",
    ];
    for q in bad_queries {
        assert!(
            eng_d.query_sql_serial(q).is_err(),
            "expected error for: {q}"
        );
    }
    let tz_l = TableSchema::from_pairs([(
        "ts",
        LogicalType::Timestamp64 {
            unit: TimeUnit::Second,
            tz_id: 0,
        },
    )]);
    let tz_r = TableSchema::from_pairs([(
        "ts",
        LogicalType::Timestamp64 {
            unit: TimeUnit::Second,
            tz_id: 1,
        },
    )]);
    let eng_tz = engine_with(vec![("l", tz_l, vec![]), ("r", tz_r, vec![])]);
    assert!(
        eng_tz
            .query_sql_serial("SELECT * FROM l ASOF JOIN r ON l.ts >= r.ts")
            .is_err()
    );
    // NaN tolerance via direct IR JoinSpec must also be rejected loudly.
    let bad_spec = JoinSpec::new(JoinKind::AsofInner, Vec::new(), Vec::new()).with_asof(AsofSpec {
        left_col: 1,
        right_col: 1,
        cmp: AsofCmp::Ge,
        tolerance: Some(AsofTolerance::Float(f64::NAN)),
    });
    let l_b = stury::ops::query::BatchTableSource::from_rows(
        TableSchema::from_pairs([("id", LogicalType::Int64), ("ts", LogicalType::Float64)]),
        &[vec![ScalarValue::Int64(1), ScalarValue::Float64(1.0)]],
    )
    .unwrap();
    let eng_nan = QueryEngine::new().with_table("l", Arc::new(l_b));
    let mut p_nan = PlanArena::new();
    let sc_l = p_nan.add_named_node(
        stury::ir::EvalDialect::Sql3vl,
        PlanOp::Scan {
            source: stury::ir::ScanSourceId::Named("l".into()),
            projection: None,
            pushed_predicates: Vec::new(),
            limit: None,
        },
        vec![LogicalType::Int64, LogicalType::Float64],
        vec!["id".into(), "ts".into()],
    );
    let _jn = p_nan.add_named_node(
        stury::ir::EvalDialect::Sql3vl,
        PlanOp::HashJoin {
            left: sc_l,
            right: sc_l,
            spec: bad_spec,
        },
        vec![
            LogicalType::Int64,
            LogicalType::Float64,
            LogicalType::Int64,
            LogicalType::Float64,
        ],
        vec!["id".into(), "ts".into(), "id".into(), "ts".into()],
    );
    let mut q_nan = eng_nan.compile_sql("SELECT * FROM l").unwrap();
    q_nan.optimized.plan = p_nan;
    assert!(
        eng_nan
            .execute(&q_nan, &InlineExecutor, &NeverCancel, &NoopClock)
            .is_err(),
        "expected NaN tolerance to be rejected loudly"
    );

    // 5. Difference conjunct tolerance (`l.ts - r.ts <= 5`) and Date32 vs Timestamp64 normalization.
    let diff_res = eng_d
        .query_sql_serial(
            "SELECT l.id, r.id FROM l ASOF LEFT JOIN r ON l.ts >= r.ts AND l.ts - r.ts <= 4 ORDER BY l.id",
        )
        .unwrap();
    assert_eq!(diff_res.rows()[0][0], ScalarValue::Int64(1));
    assert!(matches!(diff_res.rows()[0][1], ScalarValue::Int64(102)));
    assert_eq!(
        diff_res.rows()[1],
        vec![ScalarValue::Int64(2), ScalarValue::Null]
    );

    let d_only = TableSchema::from_pairs([("id", LogicalType::Int64), ("ts", LogicalType::Date32)]);
    let ts_only = TableSchema::from_pairs([
        ("id", LogicalType::Int64),
        (
            "ts",
            LogicalType::Timestamp64 {
                unit: TimeUnit::Second,
                tz_id: 0,
            },
        ),
    ]);
    let eng_dt = engine_with(vec![
        (
            "l",
            d_only,
            vec![vec![ScalarValue::Int64(1), ScalarValue::Date32(2)]],
        ),
        (
            "r",
            ts_only,
            vec![
                vec![
                    ScalarValue::Int64(10),
                    ScalarValue::Timestamp64 {
                        ticks: 86_400,
                        unit: TimeUnit::Second,
                        tz_id: 0,
                    },
                ],
                vec![
                    ScalarValue::Int64(20),
                    ScalarValue::Timestamp64 {
                        ticks: 3 * 86_400,
                        unit: TimeUnit::Second,
                        tz_id: 0,
                    },
                ],
            ],
        ),
    ]);
    let dt_res = eng_dt
        .query_sql_serial("SELECT l.id, r.id FROM l ASOF JOIN r ON l.ts >= r.ts")
        .unwrap();
    assert_eq!(
        dt_res.rows(),
        vec![vec![ScalarValue::Int64(1), ScalarValue::Int64(10)]]
    );
}

#[test]
fn asof_on_predicates_and_where_non_pushdown_regression() {
    let l_schema = TableSchema::from_pairs([
        ("id", LogicalType::Int64),
        ("ts", LogicalType::Int64),
        ("active", LogicalType::Bool),
    ]);
    let r_schema = TableSchema::from_pairs([
        ("rid", LogicalType::Int64),
        ("ts", LogicalType::Int64),
        ("valid", LogicalType::Bool),
        ("val", LogicalType::Int64),
    ]);
    let l_rows = vec![
        vec![
            ScalarValue::Int64(1),
            ScalarValue::Int64(10),
            ScalarValue::Bool(true),
        ],
        vec![
            ScalarValue::Int64(2),
            ScalarValue::Int64(10),
            ScalarValue::Bool(false),
        ],
    ];
    let r_rows = vec![
        vec![
            ScalarValue::Int64(10),
            ScalarValue::Int64(5),
            ScalarValue::Bool(true),
            ScalarValue::Int64(100),
        ],
        vec![
            ScalarValue::Int64(11),
            ScalarValue::Int64(8),
            ScalarValue::Bool(true),
            ScalarValue::Int64(1),
        ],
        vec![
            ScalarValue::Int64(12),
            ScalarValue::Int64(9),
            ScalarValue::Bool(false),
            ScalarValue::Int64(500),
        ],
    ];
    let eng = engine_with(vec![("l", l_schema, l_rows), ("r", r_schema, r_rows)]);

    // Right-side ON predicate (`r.valid = true`) filters BEFORE choosing closest match (skips rid=12, picks rid=11).
    // Right-side WHERE predicate (`r.val > 10`) MUST NOT be pushed below ASOF!
    // So closest valid match for l.id=1 is rid=11 (val=1), which then fails WHERE r.val > 10 -> 0 rows!
    let sql =
        "SELECT l.id, r.rid FROM l ASOF JOIN r ON l.ts >= r.ts AND r.valid = true WHERE r.val > 10";
    let plan_txt = explain_optimized(&eng, sql);
    let f_pos = plan_txt
        .find("Filter[")
        .expect("expected Filter above ASOF");
    let j_pos = plan_txt.find("AsofInner").expect("expected AsofInner");
    assert!(
        f_pos < j_pos,
        "right-side WHERE must NOT push below AsofInner:\n{plan_txt}"
    );
    assert_eq!(eng.query_sql_serial(sql).unwrap().row_count(), 0);

    // Same with ASOF LEFT JOIN + single-side left ON predicate (`l.active = true`).
    let sql_l = "SELECT l.id, r.rid FROM l ASOF LEFT JOIN r ON l.ts >= r.ts AND l.active = true AND r.valid = true ORDER BY l.id";
    let res_l = eng.query_sql_serial(sql_l).unwrap();
    assert_eq!(
        res_l.rows(),
        vec![
            vec![ScalarValue::Int64(1), ScalarValue::Int64(11)],
            vec![ScalarValue::Int64(2), ScalarValue::Null],
        ]
    );
}

#[test]
fn between_range_merge_join_wide_overlapping_intervals_and_bnl_fallback() {
    let l_schema =
        TableSchema::from_pairs([("k", LogicalType::Int64), ("x", LogicalType::Float64)]);
    let r_schema = TableSchema::from_pairs([
        ("k", LogicalType::Int64),
        ("lo", LogicalType::Float64),
        ("hi", LogicalType::Float64),
    ]);
    let mut l_rows = Vec::new();
    for k in [0i64, 1, 2] {
        for x in [-5i64, 0, 1, 2, 5, 10, 500, 1_000_000, 1_000_001] {
            l_rows.push(vec![ScalarValue::Int64(k), ScalarValue::Float64(x as f64)]);
        }
        l_rows.push(vec![ScalarValue::Int64(k), ScalarValue::Float64(f64::NAN)]);
        l_rows.push(vec![ScalarValue::Int64(k), ScalarValue::Null]);
    }
    // Wide overlapping interval `[0, 1_000_000]` plus many short intervals `[i, i+1]`.
    let mut r_rows = Vec::new();
    for k in [0i64, 1] {
        r_rows.push(vec![
            ScalarValue::Int64(k),
            ScalarValue::Float64(0.0),
            ScalarValue::Float64(1_000_000.0),
        ]);
        for i in 0..20i64 {
            r_rows.push(vec![
                ScalarValue::Int64(k),
                ScalarValue::Float64(i as f64),
                ScalarValue::Float64((i + 1) as f64),
            ]);
        }
        // Empty reversed interval + NaN + NULL bounds.
        r_rows.push(vec![
            ScalarValue::Int64(k),
            ScalarValue::Float64(50.0),
            ScalarValue::Float64(10.0),
        ]);
        r_rows.push(vec![
            ScalarValue::Int64(k),
            ScalarValue::Float64(f64::NAN),
            ScalarValue::Float64(10.0),
        ]);
        r_rows.push(vec![
            ScalarValue::Int64(k),
            ScalarValue::Null,
            ScalarValue::Float64(10.0),
        ]);
    }

    // Brute-force oracle.
    let oracle_pairs = |keyed: bool| -> Vec<(i64, i64, i64, i64)> {
        let mut out = Vec::new();
        for lr in &l_rows {
            let (ScalarValue::Int64(lk), ScalarValue::Float64(lx)) = (&lr[0], &lr[1]) else {
                continue;
            };
            if lx.is_nan() {
                continue;
            }
            for rr in &r_rows {
                let (ScalarValue::Int64(rk), ScalarValue::Float64(rlo), ScalarValue::Float64(rhi)) =
                    (&rr[0], &rr[1], &rr[2])
                else {
                    continue;
                };
                if rlo.is_nan() || rhi.is_nan() {
                    continue;
                }
                if (!keyed || lk == rk) && *lx >= *rlo && *lx <= *rhi {
                    out.push((*lk, *lx as i64, *rlo as i64, *rhi as i64));
                }
            }
        }
        out.sort_unstable();
        out
    };

    let eng = engine_with(vec![
        ("l", l_schema.clone(), l_rows.clone()),
        ("r", r_schema.clone(), r_rows.clone()),
    ]);
    let extract = |eng: &QueryEngine, sql: &str| {
        let mut out: Vec<(i64, i64, i64, i64)> = eng
            .query_sql_serial(sql)
            .unwrap()
            .rows()
            .iter()
            .map(|r| match (&r[0], &r[1], &r[2], &r[3]) {
                (
                    ScalarValue::Int64(k),
                    ScalarValue::Float64(x),
                    ScalarValue::Float64(lo),
                    ScalarValue::Float64(hi),
                ) => (*k, *x as i64, *lo as i64, *hi as i64),
                other => panic!("unexpected row {other:?}"),
            })
            .collect();
        out.sort_unstable();
        out
    };

    let keyed_sql = "SELECT l.k, l.x, r.lo, r.hi FROM l INNER JOIN r ON l.k = r.k AND l.x BETWEEN r.lo AND r.hi";
    let keyless_sql =
        "SELECT l.k, l.x, r.lo, r.hi FROM l INNER JOIN r ON l.x >= r.lo AND l.x <= r.hi";
    assert_eq!(extract(&eng, keyed_sql), oracle_pairs(true));
    assert_eq!(extract(&eng, keyless_sql), oracle_pairs(false));

    // Confirm plan actually chose RangeJoinSpec::Between (not generic HashJoin fallback).
    let plan_txt = explain(&eng, keyed_sql);
    assert!(
        plan_txt.contains("range="),
        "expected RangeJoinSpec in EXPLAIN:\n{plan_txt}"
    );

    // Outer & Semi/Anti counts must match exact semantics.
    let semi = eng
        .query_sql_serial(
            "SELECT COUNT(*) FROM l SEMI JOIN r ON l.k = r.k AND l.x BETWEEN r.lo AND r.hi",
        )
        .unwrap();
    let anti = eng
        .query_sql_serial(
            "SELECT COUNT(*) FROM l ANTI JOIN r ON l.k = r.k AND l.x BETWEEN r.lo AND r.hi",
        )
        .unwrap();
    let (ScalarValue::Int64(sc), ScalarValue::Int64(ac)) = (&semi.rows()[0][0], &anti.rows()[0][0])
    else {
        panic!();
    };
    assert_eq!(*sc + *ac, l_rows.len() as i64);

    // Left outer join emits unmatched left rows (including NaN / NULL / k=2).
    let left_out = eng
        .query_sql_serial("SELECT COUNT(*) FROM l LEFT JOIN r ON l.k = r.k AND l.x BETWEEN r.lo AND r.hi WHERE r.lo IS NULL")
        .unwrap();
    assert_eq!(left_out.rows()[0][0], ScalarValue::Int64(*ac));

    // Tight BudgetPool triggers chunked-BNL fallback without losing correctness.
    let mut bnl_opts = QueryOptions::default();
    bnl_opts.engine.memory_limit = 64;
    let bnl_eng = QueryEngine::new()
        .with_options(bnl_opts)
        .with_table(
            "l",
            Arc::new(BatchTableSource::from_rows(l_schema.clone(), &l_rows).unwrap()),
        )
        .with_table(
            "r",
            Arc::new(BatchTableSource::from_rows(r_schema.clone(), &r_rows).unwrap()),
        );
    assert!(
        bnl_eng.query_sql_serial(keyed_sql).is_err(),
        "expected honest OutOfMemory when budget cannot hold base RowBlockStores"
    );

    // Budget sized to hold base RowBlockStores + OrderKeys while forcing sweep_res into
    // chunked-BNL fallback (spill_io enables tracked streaming without CollectBatchSink OOM).
    let mut bnl_l = Vec::new();
    let mut bnl_r = Vec::new();
    for i in 0..400i64 {
        bnl_l.push(vec![
            ScalarValue::Int64(0),
            ScalarValue::Float64((i % 20) as f64),
        ]);
        bnl_r.push(vec![
            ScalarValue::Int64(0),
            ScalarValue::Float64((i % 15) as f64),
            ScalarValue::Float64((i % 15 + 3) as f64),
        ]);
    }
    let mut mid_opts = QueryOptions::default();
    mid_opts.engine.memory_limit = 200 * 1024;
    mid_opts.engine.spill_io = Some(Arc::new(MemSpillIo::new(16 << 20)));
    let mid_eng = QueryEngine::new()
        .with_options(mid_opts)
        .with_table(
            "l",
            Arc::new(BatchTableSource::from_rows(l_schema, &bnl_l).unwrap()),
        )
        .with_table(
            "r",
            Arc::new(BatchTableSource::from_rows(r_schema, &bnl_r).unwrap()),
        );
    let got_cnt = mid_eng
        .query_sql_serial(
            "SELECT COUNT(*) FROM l INNER JOIN r ON l.k = r.k AND l.x BETWEEN r.lo AND r.hi",
        )
        .unwrap();
    let mut oracle_cnt = 0i64;
    for lr in &bnl_l {
        let ScalarValue::Float64(x) = lr[1] else {
            unreachable!()
        };
        for rr in &bnl_r {
            let (ScalarValue::Float64(lo), ScalarValue::Float64(hi)) =
                (rr[1].clone(), rr[2].clone())
            else {
                unreachable!()
            };
            if x >= lo && x <= hi {
                oracle_cnt += 1;
            }
        }
    }
    assert_eq!(got_cnt.rows()[0][0], ScalarValue::Int64(oracle_cnt));
}

#[test]
fn shared_cte_drop_col0_and_empty_demand_count_star_pruning() {
    // M1 + S2: col 0 (Int64) is completely unused while col 1 (Utf8) is joined across
    // two SharedCteScans, AND also paired with a COUNT(*) (empty demand) consumer.
    let schema = TableSchema::from_pairs([
        ("unused_id", LogicalType::Int64),
        ("tag", LogicalType::Utf8),
        ("unused_tail", LogicalType::Float64),
    ]);
    let rows = vec![
        vec![
            ScalarValue::Int64(1),
            ScalarValue::Utf8("alpha".into()),
            ScalarValue::Float64(1.5),
        ],
        vec![
            ScalarValue::Int64(2),
            ScalarValue::Utf8("beta".into()),
            ScalarValue::Float64(2.5),
        ],
    ];
    let eng = engine_with(vec![("t", schema, rows)]);

    let join_sql = "WITH c AS (SELECT * FROM t) \
                    SELECT a.tag, b.tag AS btag FROM c a JOIN c b ON a.tag = b.tag ORDER BY a.tag";
    let plan_txt = explain_optimized(&eng, join_sql);
    assert!(
        plan_txt.contains("Scan[t] proj=[tag]"),
        "expected col 0 and col 2 pruned from Scan[t]:\n{plan_txt}"
    );
    let join_res = eng.query_sql_serial(join_sql).unwrap();
    assert_eq!(
        join_res.rows(),
        vec![
            vec![
                ScalarValue::Utf8("alpha".into()),
                ScalarValue::Utf8("alpha".into()),
            ],
            vec![
                ScalarValue::Utf8("beta".into()),
                ScalarValue::Utf8("beta".into()),
            ],
        ]
    );

    // Consumer 1 has empty demand (`COUNT(*)`) paired with consumer 2 demanding col 1 (`tag`).
    let mix_sql = "WITH c AS (SELECT * FROM t) \
                   SELECT a.tag, b.cnt \
                   FROM c a CROSS JOIN (SELECT COUNT(*) AS cnt FROM c) b \
                   ORDER BY a.tag";
    let mix_plan = explain_optimized(&eng, mix_sql);
    assert!(
        mix_plan.contains("Scan[t] proj=[tag]"),
        "expected col 0 pruned when paired with COUNT(*) consumer:\n{mix_plan}"
    );
    let mix_res = eng.query_sql_serial(mix_sql).unwrap();
    assert_eq!(
        mix_res.rows(),
        vec![
            vec![ScalarValue::Utf8("alpha".into()), ScalarValue::Int64(2)],
            vec![ScalarValue::Utf8("beta".into()), ScalarValue::Int64(2)],
        ]
    );

    // S2: Project-backed CTE where col 0 is replaced by LogicalType::Null (def_map = None).
    let proj_sql = "WITH c AS (SELECT unused_id + 1 AS x, tag FROM t) \
                    SELECT a.tag, b.tag AS btag FROM c a JOIN c b ON a.tag = b.tag ORDER BY a.tag";
    let proj_res = eng.query_sql_serial(proj_sql).unwrap();
    assert_eq!(proj_res.rows(), join_res.rows());
}

#[test]
fn shared_cte_32_step_diamond_chain_and_dead_cte_elimination() {
    let schema = TableSchema::from_pairs([("id", LogicalType::Int64)]);
    let rows = vec![vec![ScalarValue::Int64(1)], vec![ScalarValue::Int64(2)]];
    let eng = engine_with(vec![("t", schema, rows)]);

    // M3: 32-step diamond CTE chain (`c0..c31`, each self-joining `c_{k-1}` on `id`).
    // Must compile, optimize, and execute cleanly in milliseconds without exponential blowup.
    let mut parts = vec![String::from("c0 AS (SELECT id FROM t)")];
    for i in 1..32 {
        parts.push(format!(
            "c{i} AS (SELECT a.id FROM c{} a JOIN c{} b ON a.id = b.id)",
            i - 1,
            i - 1
        ));
    }
    let diamond_sql = format!(
        "WITH {} SELECT a.id FROM c31 a JOIN c31 b ON a.id = b.id ORDER BY a.id",
        parts.join(", ")
    );
    let res = eng.query_sql_serial(&diamond_sql).unwrap();
    assert_eq!(
        res.rows(),
        vec![vec![ScalarValue::Int64(1)], vec![ScalarValue::Int64(2)]]
    );

    // S4: Dead CTEs referencing an earlier CTE multiple times must NOT emit dead WithCte
    // wrappers or prevent single-live-ref inlining of earlier CTEs.
    let dead_sql = "WITH c1 AS (SELECT id FROM t), \
                         dead1 AS (SELECT id FROM c1), \
                         dead2 AS (SELECT a.id FROM dead1 a JOIN dead1 b ON a.id = b.id), \
                         dead3 AS (SELECT a.id FROM c1 a JOIN c1 b ON a.id = b.id) \
                    SELECT id FROM c1 ORDER BY id";
    let dead_plan = explain(&eng, dead_sql);
    assert!(
        !dead_plan.contains("WithCte[") && !dead_plan.contains("SharedCteScan["),
        "dead CTEs must not emit WithCte or block single-live-ref inlining:\n{dead_plan}"
    );
    let dead_res = eng.query_sql_serial(dead_sql).unwrap();
    assert_eq!(
        dead_res.rows(),
        vec![vec![ScalarValue::Int64(1)], vec![ScalarValue::Int64(2)]]
    );
}

#[test]
fn correlated_subquery_with_multi_ref_cte_decorrelates_cleanly() {
    let t_schema = TableSchema::from_pairs([("id", LogicalType::Int64)]);
    let u_schema = TableSchema::from_pairs([("id", LogicalType::Int64)]);
    let t_rows = vec![
        vec![ScalarValue::Int64(1)],
        vec![ScalarValue::Int64(2)],
        vec![ScalarValue::Int64(3)],
    ];
    let u_rows = vec![
        vec![ScalarValue::Int64(2)],
        vec![ScalarValue::Int64(3)],
        vec![ScalarValue::Int64(4)],
    ];
    let eng = engine_with(vec![("t", t_schema, t_rows), ("u", u_schema, u_rows)]);

    // M5 (uncorrelated def, correlated body):
    let sql1 = "SELECT t.id FROM t \
                WHERE EXISTS ( \
                    WITH c AS (SELECT id FROM u) \
                    SELECT 1 FROM c a JOIN c b ON a.id = b.id WHERE a.id = t.id \
                ) ORDER BY t.id";
    let res1 = eng.query_sql_serial(sql1).unwrap();
    assert_eq!(
        res1.rows(),
        vec![vec![ScalarValue::Int64(2)], vec![ScalarValue::Int64(3)]]
    );

    // M5 (correlated def referencing outer `t.id` itself):
    let sql2 = "SELECT t.id FROM t \
                WHERE EXISTS ( \
                    WITH c AS (SELECT id FROM u WHERE u.id = t.id) \
                    SELECT 1 FROM c a JOIN c b ON a.id = b.id \
                ) ORDER BY t.id";
    let res2 = eng.query_sql_serial(sql2).unwrap();
    assert_eq!(
        res2.rows(),
        vec![vec![ScalarValue::Int64(2)], vec![ScalarValue::Int64(3)]]
    );
}

#[test]
fn asof_and_range_cross_category_bounds_variant_and_syntax_checks() {
    let s_int = TableSchema::from_pairs([("k", LogicalType::Int64)]);
    let s_str = TableSchema::from_pairs([("k", LogicalType::Utf8)]);
    let s_date = TableSchema::from_pairs([("k", LogicalType::Date32)]);
    let s_ts0 = TableSchema::from_pairs([(
        "k",
        LogicalType::Timestamp64 {
            unit: TimeUnit::Second,
            tz_id: 0,
        },
    )]);
    let s_ts1 = TableSchema::from_pairs([(
        "k",
        LogicalType::Timestamp64 {
            unit: TimeUnit::Second,
            tz_id: 1,
        },
    )]);
    let s_var = TableSchema::from_pairs([("k", LogicalType::Variant)]);
    let s_rng_i = TableSchema::from_pairs([("lo", LogicalType::Int64), ("hi", LogicalType::Int64)]);
    let s_rng_ts1 = TableSchema::from_pairs([
        (
            "lo",
            LogicalType::Timestamp64 {
                unit: TimeUnit::Second,
                tz_id: 1,
            },
        ),
        (
            "hi",
            LogicalType::Timestamp64 {
                unit: TimeUnit::Second,
                tz_id: 1,
            },
        ),
    ]);

    let mut loose_opts = QueryOptions::default();
    loose_opts.sql.strict_string_number_cmp = false;
    let eng = QueryEngine::new()
        .with_options(loose_opts)
        .with_table(
            "ti",
            Arc::new(
                BatchTableSource::from_rows(
                    s_int.clone(),
                    &[vec![ScalarValue::Int64(10)], vec![ScalarValue::Int64(20)]],
                )
                .unwrap(),
            ),
        )
        .with_table(
            "ts",
            Arc::new(
                BatchTableSource::from_rows(
                    s_str.clone(),
                    &[
                        vec![ScalarValue::Utf8("a".into())],
                        vec![ScalarValue::Utf8("c".into())],
                    ],
                )
                .unwrap(),
            ),
        )
        .with_table(
            "td",
            Arc::new(
                BatchTableSource::from_rows(s_date.clone(), &[vec![ScalarValue::Date32(5)]])
                    .unwrap(),
            ),
        )
        .with_table(
            "tt0",
            Arc::new(
                BatchTableSource::from_rows(
                    s_ts0.clone(),
                    &[vec![ScalarValue::Timestamp64 {
                        ticks: 100,
                        unit: TimeUnit::Second,
                        tz_id: 0,
                    }]],
                )
                .unwrap(),
            ),
        )
        .with_table(
            "tt1",
            Arc::new(
                BatchTableSource::from_rows(
                    s_ts1,
                    &[vec![ScalarValue::Timestamp64 {
                        ticks: 100,
                        unit: TimeUnit::Second,
                        tz_id: 1,
                    }]],
                )
                .unwrap(),
            ),
        )
        .with_table(
            "tv_mix",
            Arc::new(
                BatchTableSource::from_rows(
                    s_var,
                    &[
                        vec![ScalarValue::Int64(1)],
                        vec![ScalarValue::Utf8("oops".into())],
                    ],
                )
                .unwrap(),
            ),
        )
        .with_table(
            "ri",
            Arc::new(
                BatchTableSource::from_rows(
                    s_rng_i.clone(),
                    &[vec![ScalarValue::Int64(0), ScalarValue::Int64(100)]],
                )
                .unwrap(),
            ),
        )
        .with_table(
            "rt1",
            Arc::new(
                BatchTableSource::from_rows(
                    s_rng_ts1,
                    &[vec![
                        ScalarValue::Timestamp64 {
                            ticks: 0,
                            unit: TimeUnit::Second,
                            tz_id: 1,
                        },
                        ScalarValue::Timestamp64 {
                            ticks: 200,
                            unit: TimeUnit::Second,
                            tz_id: 1,
                        },
                    ]],
                )
                .unwrap(),
            ),
        );

    // M6: Cross-category ASOF rejections (even when strict_string_number_cmp is false).
    for q in [
        "SELECT * FROM ts ASOF JOIN ti ON ts.k >= ti.k",
        "SELECT * FROM td ASOF JOIN ti ON td.k >= ti.k",
        "SELECT * FROM ts ASOF JOIN td ON ts.k >= td.k",
        "SELECT * FROM ts a ASOF JOIN ts b ON a.k >= b.k TOLERANCE 5",
        "SELECT * FROM ts a ASOF JOIN ts b ON a.k >= b.k TOLERANCE 1.5",
        "SELECT * FROM ti a ASOF JOIN ti b ON a.k >= b.k TOLERANCE INTERVAL '1 second'",
        "SELECT * FROM ts a ASOF JOIN ts b ON a.k >= b.k TOLERANCE INTERVAL '1 second'",
        "SELECT * FROM tv_mix a ASOF JOIN tv_mix b ON a.k >= b.k",
    ] {
        assert!(
            eng.query_sql_serial(q).is_err(),
            "expected cross-category/tolerance ASOF error for: {q}"
        );
    }

    // M6: Pure Utf8 ASOF without tolerance still works cleanly!
    let utf8_ok = eng
        .query_sql_serial("SELECT a.k, b.k FROM ts a ASOF JOIN ts b ON a.k >= b.k ORDER BY a.k")
        .unwrap();
    assert_eq!(utf8_ok.row_count(), 2);

    // M6: Binder must NOT lower cross-category or tz-mismatched BETWEEN into RangeJoinSpec.
    let plan_d_vs_i = explain(
        &eng,
        "SELECT * FROM td JOIN ri ON td.k BETWEEN ri.lo AND ri.hi",
    );
    assert!(
        !plan_d_vs_i.contains("range="),
        "Date32 vs Int64 BETWEEN must not lower to RangeJoinSpec:\n{plan_d_vs_i}"
    );
    let plan_tz_mis = explain(
        &eng,
        "SELECT * FROM tt0 JOIN rt1 ON tt0.k BETWEEN rt1.lo AND rt1.hi",
    );
    assert!(
        !plan_tz_mis.contains("range="),
        "tz-mismatched BETWEEN must not lower to RangeJoinSpec:\n{plan_tz_mis}"
    );

    // M6: Direct IR RangeJoinSpec rejects cross-category types, tz mismatch, runtime Variant
    // mix, and out-of-bounds column indices loudly.
    let run_ir_range = |l_tbl: &str,
                        l_ty: Vec<LogicalType>,
                        r_tbl: &str,
                        r_ty: Vec<LogicalType>,
                        spec: JoinSpec| {
        let mut p = PlanArena::new();
        let l_names: Vec<String> = (0..l_ty.len()).map(|i| format!("l{i}")).collect();
        let r_names: Vec<String> = (0..r_ty.len()).map(|i| format!("r{i}")).collect();
        let sc_l = p.add_named_node(
            stury::ir::EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: stury::ir::ScanSourceId::Named(l_tbl.into()),
                projection: None,
                pushed_predicates: Vec::new(),
                limit: None,
            },
            l_ty.clone(),
            l_names.clone(),
        );
        let sc_r = p.add_named_node(
            stury::ir::EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: stury::ir::ScanSourceId::Named(r_tbl.into()),
                projection: None,
                pushed_predicates: Vec::new(),
                limit: None,
            },
            r_ty.clone(),
            r_names.clone(),
        );
        let mut out_ty = l_ty;
        out_ty.extend(r_ty);
        let mut out_nm = l_names;
        out_nm.extend(r_names);
        let jn = p.add_named_node(
            stury::ir::EvalDialect::Sql3vl,
            PlanOp::HashJoin {
                left: sc_l,
                right: sc_r,
                spec,
            },
            out_ty,
            out_nm,
        );
        p.set_root(jn);
        let mut q = eng.compile_sql("SELECT * FROM ti").unwrap();
        q.optimized.plan = p;
        eng.execute(&q, &InlineExecutor, &NeverCancel, &NoopClock)
    };

    // Out-of-bounds right_hi
    assert!(
        run_ir_range(
            "ti",
            vec![LogicalType::Int64],
            "ri",
            vec![LogicalType::Int64, LogicalType::Int64],
            JoinSpec::new(JoinKind::Inner, Vec::new(), Vec::new()).with_range(
                RangeJoinSpec::Between {
                    left_col: 0,
                    right_lo: 0,
                    right_hi: 99,
                    lo_inclusive: true,
                    hi_inclusive: true,
                }
            ),
        )
        .is_err()
    );
    // Mismatched equality key arity
    assert!(
        run_ir_range(
            "ti",
            vec![LogicalType::Int64],
            "ri",
            vec![LogicalType::Int64, LogicalType::Int64],
            JoinSpec::new(JoinKind::Inner, vec![0], Vec::new()).with_range(
                RangeJoinSpec::Between {
                    left_col: 0,
                    right_lo: 0,
                    right_hi: 1,
                    lo_inclusive: true,
                    hi_inclusive: true,
                }
            ),
        )
        .is_err()
    );
    // Cross-category Date32 vs Int64 in direct IR Between
    assert!(
        run_ir_range(
            "td",
            vec![LogicalType::Date32],
            "ri",
            vec![LogicalType::Int64, LogicalType::Int64],
            JoinSpec::new(JoinKind::Inner, Vec::new(), Vec::new()).with_range(
                RangeJoinSpec::Between {
                    left_col: 0,
                    right_lo: 0,
                    right_hi: 1,
                    lo_inclusive: true,
                    hi_inclusive: true,
                }
            ),
        )
        .is_err()
    );
    // Cross-category Utf8 vs Int64 in direct IR Between
    assert!(
        run_ir_range(
            "ts",
            vec![LogicalType::Utf8],
            "ri",
            vec![LogicalType::Int64, LogicalType::Int64],
            JoinSpec::new(JoinKind::Inner, Vec::new(), Vec::new()).with_range(
                RangeJoinSpec::Between {
                    left_col: 0,
                    right_lo: 0,
                    right_hi: 1,
                    lo_inclusive: true,
                    hi_inclusive: true,
                }
            ),
        )
        .is_err()
    );
    // Runtime Variant category mix in direct IR Inequality
    assert!(
        run_ir_range(
            "tv_mix",
            vec![LogicalType::Variant],
            "tv_mix",
            vec![LogicalType::Variant],
            JoinSpec::new(JoinKind::Inner, Vec::new(), Vec::new()).with_range(
                RangeJoinSpec::Inequality {
                    left_col: 0,
                    right_col: 0,
                    cmp: AsofCmp::Ge,
                }
            ),
        )
        .is_err()
    );

    // Nit 14: LEFT OUTER ASOF JOIN accepted, RIGHT/FULL [OUTER] ASOF JOIN rejected with exact msg.
    let lo_asof = eng
        .query_sql_serial(
            "SELECT a.k, b.k FROM ti a LEFT OUTER ASOF JOIN ti b ON a.k >= b.k ORDER BY a.k",
        )
        .unwrap();
    let al_asof = eng
        .query_sql_serial(
            "SELECT a.k, b.k FROM ti a ASOF LEFT OUTER JOIN ti b ON a.k >= b.k ORDER BY a.k",
        )
        .unwrap();
    assert_eq!(lo_asof.rows(), al_asof.rows());

    for bad in [
        "SELECT * FROM ti a RIGHT ASOF JOIN ti b ON a.k >= b.k",
        "SELECT * FROM ti a RIGHT OUTER ASOF JOIN ti b ON a.k >= b.k",
        "SELECT * FROM ti a FULL ASOF JOIN ti b ON a.k >= b.k",
        "SELECT * FROM ti a FULL OUTER ASOF JOIN ti b ON a.k >= b.k",
    ] {
        let err = eng.query_sql_serial(bad).unwrap_err().to_string();
        assert!(
            err.contains("ASOF JOIN only supports INNER and LEFT variants"),
            "unexpected error for `{bad}`: {err}"
        );
    }
}

#[test]
fn range_join_strict_bounds_outer_residual_bnl_parity_and_inequality() {
    // S5: Strict `<`/`>` range bounds, RIGHT/FULL outer range joins with residual,
    // BNL outer/semi/anti parity, and RangeJoinSpec::Inequality (both sweep and BNL).
    let l_schema = TableSchema::from_pairs([
        ("id", LogicalType::Int64),
        ("x", LogicalType::Int64),
        ("tag", LogicalType::Int64),
    ]);
    let r_schema = TableSchema::from_pairs([
        ("rid", LogicalType::Int64),
        ("lo", LogicalType::Int64),
        ("hi", LogicalType::Int64),
        ("rtag", LogicalType::Int64),
    ]);
    let l_rows = vec![
        vec![
            ScalarValue::Int64(1),
            ScalarValue::Int64(10),
            ScalarValue::Int64(1),
        ],
        vec![
            ScalarValue::Int64(2),
            ScalarValue::Int64(15),
            ScalarValue::Int64(2),
        ],
        vec![
            ScalarValue::Int64(3),
            ScalarValue::Int64(20),
            ScalarValue::Int64(1),
        ],
        vec![
            ScalarValue::Int64(4),
            ScalarValue::Int64(25),
            ScalarValue::Int64(3),
        ],
        vec![
            ScalarValue::Int64(5),
            ScalarValue::Null,
            ScalarValue::Int64(1),
        ],
    ];
    let r_rows = vec![
        vec![
            ScalarValue::Int64(100),
            ScalarValue::Int64(10),
            ScalarValue::Int64(20),
            ScalarValue::Int64(1),
        ],
        vec![
            ScalarValue::Int64(101),
            ScalarValue::Int64(10),
            ScalarValue::Int64(20),
            ScalarValue::Int64(2),
        ],
        vec![
            ScalarValue::Int64(102),
            ScalarValue::Int64(15),
            ScalarValue::Int64(15),
            ScalarValue::Int64(2),
        ],
        vec![
            ScalarValue::Int64(103),
            ScalarValue::Int64(50),
            ScalarValue::Int64(60),
            ScalarValue::Int64(1),
        ],
    ];
    let eng = engine_with(vec![
        ("l", l_schema.clone(), l_rows.clone()),
        ("r", r_schema.clone(), r_rows.clone()),
    ]);

    // 1. Strict `>` and `<` bounds (`l.x > r.lo AND l.x < r.hi`):
    //    Only l.x=15 strictly inside (10, 20) matches rid=100,101 (NOT 10, NOT 20, NOT [15,15]).
    let strict_sql =
        "SELECT l.id, r.rid FROM l INNER JOIN r ON l.x > r.lo AND l.x < r.hi ORDER BY l.id, r.rid";
    assert!(explain(&eng, strict_sql).contains("range="));
    assert_eq!(
        eng.query_sql_serial(strict_sql).unwrap().rows(),
        vec![
            vec![ScalarValue::Int64(2), ScalarValue::Int64(100)],
            vec![ScalarValue::Int64(2), ScalarValue::Int64(101)],
        ]
    );

    // 2. RIGHT and FULL outer range joins with cross-side residual (`l.tag = r.rtag`):
    let right_sql = "SELECT l.id, r.rid FROM l RIGHT JOIN r \
                     ON l.x > r.lo AND l.x <= r.hi AND l.tag + r.rtag = 4 \
                     ORDER BY r.rid, l.id";
    // Pairs with `l.x > r.lo && l.x <= r.hi && l.tag + r.rtag == 4`:
    //   rid=100 (10,20], rtag=1: l.id=2(15,tag=2 -> 3), l.id=3(20,tag=1 -> 2) -> unmatched
    //   rid=101 (10,20], rtag=2: l.id=2(15,tag=2 -> 4 MATCH!), l.id=3(20,tag=1 -> 3)
    //   rid=102 (15,15], rtag=2: empty interval -> unmatched
    //   rid=103 (50,60], rtag=1: unmatched
    assert_eq!(
        eng.query_sql_serial(right_sql).unwrap().rows(),
        vec![
            vec![ScalarValue::Null, ScalarValue::Int64(100)],
            vec![ScalarValue::Int64(2), ScalarValue::Int64(101)],
            vec![ScalarValue::Null, ScalarValue::Int64(102)],
            vec![ScalarValue::Null, ScalarValue::Int64(103)],
        ]
    );

    let full_sql = "SELECT l.id, r.rid FROM l FULL JOIN r \
                    ON l.x >= r.lo AND l.x < r.hi AND l.tag + r.rtag = 4 \
                    ORDER BY l.id NULLS LAST, r.rid NULLS LAST";
    // Pairs with `l.x >= r.lo && l.x < r.hi && l.tag + r.rtag == 4`:
    //   l.id=2(15,tag=2) + rid=101([10,20),rtag=2 -> 4 MATCH!)
    //   All other left rows (1,3,4,5) unmatched; other right rows (100,102,103) unmatched.
    assert_eq!(
        eng.query_sql_serial(full_sql).unwrap().rows(),
        vec![
            vec![ScalarValue::Int64(1), ScalarValue::Null],
            vec![ScalarValue::Int64(2), ScalarValue::Int64(101)],
            vec![ScalarValue::Int64(3), ScalarValue::Null],
            vec![ScalarValue::Int64(4), ScalarValue::Null],
            vec![ScalarValue::Int64(5), ScalarValue::Null],
            vec![ScalarValue::Null, ScalarValue::Int64(100)],
            vec![ScalarValue::Null, ScalarValue::Int64(102)],
            vec![ScalarValue::Null, ScalarValue::Int64(103)],
        ]
    );

    // 3. BNL fallback parity for Inner / Left / Right / Full / Semi / Anti on BETWEEN.
    //    Use a larger dataset so base_bytes fits in budget while sweep_res exceeds budget,
    //    forcing the chunked-BNL path, and verify exact row-set parity with full-budget sweep.
    let bnl_l_schema =
        TableSchema::from_pairs([("id", LogicalType::Int64), ("x", LogicalType::Int64)]);
    let bnl_r_schema = TableSchema::from_pairs([
        ("rid", LogicalType::Int64),
        ("lo", LogicalType::Int64),
        ("hi", LogicalType::Int64),
    ]);
    let bnl_l: Vec<Vec<ScalarValue>> = (0..250i64)
        .map(|i| {
            vec![
                ScalarValue::Int64(i),
                if i % 25 == 0 {
                    ScalarValue::Null
                } else {
                    ScalarValue::Int64(i % 40)
                },
            ]
        })
        .collect();
    let bnl_r: Vec<Vec<ScalarValue>> = (0..250i64)
        .map(|i| {
            vec![
                ScalarValue::Int64(i),
                ScalarValue::Int64((i % 35) + 5),
                ScalarValue::Int64((i % 35) + 7),
            ]
        })
        .collect();
    let full_eng = engine_with(vec![
        ("l", bnl_l_schema.clone(), bnl_l.clone()),
        ("r", bnl_r_schema.clone(), bnl_r.clone()),
    ]);
    // With 250 + 250 keyless rows: base_bytes = 2*64 KiB + 750*32 B = 155,072 B, while
    // sweep_est = 500*16 = 8,000 B (total 163,072 B). A 156 KiB (159,744 B) budget admits
    // base_res yet forces sweep_res into chunked-BNL fallback across every join kind.
    let mut bnl_opts = QueryOptions::default();
    bnl_opts.engine.spill_io = Some(Arc::new(MemSpillIo::new(16 << 20)));
    bnl_opts.engine.memory_limit = 156 * 1024;
    let row_l_src = Arc::new(BatchTableSource::from_rows(bnl_l_schema.clone(), &bnl_l).unwrap());
    let row_r_src = Arc::new(BatchTableSource::from_rows(bnl_r_schema.clone(), &bnl_r).unwrap());
    let bnl_eng = QueryEngine::new()
        .with_options(bnl_opts)
        .with_table("l", row_l_src)
        .with_table("r", row_r_src);
    let sort_rows = |mut rows: Vec<Vec<ScalarValue>>| {
        rows.sort_by(|a, b| format!("{a:?}").cmp(&format!("{b:?}")));
        rows
    };
    for q in [
        "SELECT l.id, r.rid FROM l INNER JOIN r ON l.x BETWEEN r.lo AND r.hi",
        "SELECT l.id, r.rid FROM l LEFT JOIN r ON l.x BETWEEN r.lo AND r.hi",
        "SELECT l.id, r.rid FROM l RIGHT JOIN r ON l.x BETWEEN r.lo AND r.hi",
        "SELECT l.id, r.rid FROM l FULL JOIN r ON l.x BETWEEN r.lo AND r.hi",
        "SELECT l.id FROM l SEMI JOIN r ON l.x BETWEEN r.lo AND r.hi",
        "SELECT l.id FROM l ANTI JOIN r ON l.x BETWEEN r.lo AND r.hi",
    ] {
        assert_eq!(
            sort_rows(bnl_eng.query_sql_serial(q).unwrap().rows()),
            sort_rows(full_eng.query_sql_serial(q).unwrap().rows()),
            "BNL parity mismatch for: {q}"
        );
    }

    // Also test BNL fallback parity specifically for RangeJoinSpec::Inequality (S5).
    // With 250 + 250 keyless rows: base_bytes = 2*64 KiB + 500*32 B = 147,072 B,
    // sweep_est = 8,000 B (total 155,072 B). A 148 KiB (151,552 B) budget forces BNL.
    let mut ineq_bnl_opts = QueryOptions::default();
    ineq_bnl_opts.engine.spill_io = Some(Arc::new(MemSpillIo::new(16 << 20)));
    ineq_bnl_opts.engine.memory_limit = 148 * 1024;
    let ineq_bnl_l: Vec<Vec<ScalarValue>> = (0..250i64)
        .map(|i| vec![ScalarValue::Int64(i), ScalarValue::Int64(i % 20)])
        .collect();
    let ineq_bnl_r: Vec<Vec<ScalarValue>> = (0..250i64)
        .map(|i| vec![ScalarValue::Int64(i), ScalarValue::Int64((i % 20) + 10)])
        .collect();
    let ineq_bnl_schema =
        TableSchema::from_pairs([("id", LogicalType::Int64), ("v", LogicalType::Int64)]);
    let ineq_bnl_eng = QueryEngine::new()
        .with_options(ineq_bnl_opts)
        .with_table(
            "l",
            Arc::new(BatchTableSource::from_rows(ineq_bnl_schema.clone(), &ineq_bnl_l).unwrap()),
        )
        .with_table(
            "r",
            Arc::new(BatchTableSource::from_rows(ineq_bnl_schema.clone(), &ineq_bnl_r).unwrap()),
        );
    let ineq_full_eng = engine_with(vec![
        ("l", ineq_bnl_schema.clone(), ineq_bnl_l),
        ("r", ineq_bnl_schema, ineq_bnl_r),
    ]);
    for kind in [
        JoinKind::Inner,
        JoinKind::Left,
        JoinKind::Semi,
        JoinKind::Anti,
    ] {
        let build_ineq = |eng: &QueryEngine| {
            let mut p = PlanArena::new();
            let sc_l = p.add_named_node(
                stury::ir::EvalDialect::Sql3vl,
                PlanOp::Scan {
                    source: stury::ir::ScanSourceId::Named("l".into()),
                    projection: None,
                    pushed_predicates: Vec::new(),
                    limit: None,
                },
                vec![LogicalType::Int64, LogicalType::Int64],
                vec!["id".into(), "v".into()],
            );
            let sc_r = p.add_named_node(
                stury::ir::EvalDialect::Sql3vl,
                PlanOp::Scan {
                    source: stury::ir::ScanSourceId::Named("r".into()),
                    projection: None,
                    pushed_predicates: Vec::new(),
                    limit: None,
                },
                vec![LogicalType::Int64, LogicalType::Int64],
                vec!["rid".into(), "v".into()],
            );
            let spec =
                JoinSpec::new(kind, Vec::new(), Vec::new()).with_range(RangeJoinSpec::Inequality {
                    left_col: 1,
                    right_col: 1,
                    cmp: AsofCmp::Gt,
                });
            let (out_ty, out_nm) = if matches!(kind, JoinKind::Semi | JoinKind::Anti) {
                (
                    vec![LogicalType::Int64, LogicalType::Int64],
                    vec!["id".into(), "v".into()],
                )
            } else {
                (
                    vec![
                        LogicalType::Int64,
                        LogicalType::Int64,
                        LogicalType::Int64,
                        LogicalType::Int64,
                    ],
                    vec!["id".into(), "lv".into(), "rid".into(), "rv".into()],
                )
            };
            let jn = p.add_named_node(
                stury::ir::EvalDialect::Sql3vl,
                PlanOp::HashJoin {
                    left: sc_l,
                    right: sc_r,
                    spec,
                },
                out_ty,
                out_nm,
            );
            p.set_root(jn);
            let mut q = eng.compile_sql("SELECT * FROM l").unwrap();
            q.optimized.plan = p;
            eng.execute(&q, &InlineExecutor, &NeverCancel, &NoopClock)
                .unwrap()
                .rows()
        };
        assert_eq!(
            sort_rows(build_ineq(&ineq_bnl_eng)),
            sort_rows(build_ineq(&ineq_full_eng)),
            "Inequality BNL parity mismatch for {kind:?}"
        );
    }

    // 4. RangeJoinSpec::Inequality (`Ge`, `Gt`, `Le`, `Lt`) across Inner/Left/Right/Full/Semi/Anti
    //    verified against brute-force oracle (both sweep and BNL fallback).
    let ineq_l_schema =
        TableSchema::from_pairs([("id", LogicalType::Int64), ("v", LogicalType::Int64)]);
    let ineq_r_schema =
        TableSchema::from_pairs([("rid", LogicalType::Int64), ("v", LogicalType::Int64)]);
    let ineq_l = vec![
        vec![ScalarValue::Int64(1), ScalarValue::Int64(10)],
        vec![ScalarValue::Int64(2), ScalarValue::Int64(20)],
        vec![ScalarValue::Int64(3), ScalarValue::Int64(30)],
        vec![ScalarValue::Int64(4), ScalarValue::Null],
    ];
    let ineq_r = vec![
        vec![ScalarValue::Int64(10), ScalarValue::Int64(15)],
        vec![ScalarValue::Int64(20), ScalarValue::Int64(20)],
        vec![ScalarValue::Int64(30), ScalarValue::Int64(35)],
        vec![ScalarValue::Int64(40), ScalarValue::Null],
    ];
    let ineq_eng = engine_with(vec![
        ("l", ineq_l_schema.clone(), ineq_l.clone()),
        ("r", ineq_r_schema.clone(), ineq_r.clone()),
    ]);
    for cmp in [AsofCmp::Ge, AsofCmp::Gt, AsofCmp::Le, AsofCmp::Lt] {
        let pred = |lv: i64, rv: i64| match cmp {
            AsofCmp::Ge => lv >= rv,
            AsofCmp::Gt => lv > rv,
            AsofCmp::Le => lv <= rv,
            AsofCmp::Lt => lv < rv,
        };
        for kind in [
            JoinKind::Inner,
            JoinKind::Left,
            JoinKind::Right,
            JoinKind::Full,
            JoinKind::Semi,
            JoinKind::Anti,
        ] {
            let mut p = PlanArena::new();
            let sc_l = p.add_named_node(
                stury::ir::EvalDialect::Sql3vl,
                PlanOp::Scan {
                    source: stury::ir::ScanSourceId::Named("l".into()),
                    projection: None,
                    pushed_predicates: Vec::new(),
                    limit: None,
                },
                vec![LogicalType::Int64, LogicalType::Int64],
                vec!["id".into(), "v".into()],
            );
            let sc_r = p.add_named_node(
                stury::ir::EvalDialect::Sql3vl,
                PlanOp::Scan {
                    source: stury::ir::ScanSourceId::Named("r".into()),
                    projection: None,
                    pushed_predicates: Vec::new(),
                    limit: None,
                },
                vec![LogicalType::Int64, LogicalType::Int64],
                vec!["rid".into(), "v".into()],
            );
            let spec =
                JoinSpec::new(kind, Vec::new(), Vec::new()).with_range(RangeJoinSpec::Inequality {
                    left_col: 1,
                    right_col: 1,
                    cmp,
                });
            let (out_ty, out_nm) = if matches!(kind, JoinKind::Semi | JoinKind::Anti) {
                (
                    vec![LogicalType::Int64, LogicalType::Int64],
                    vec!["id".into(), "v".into()],
                )
            } else {
                (
                    vec![
                        LogicalType::Int64,
                        LogicalType::Int64,
                        LogicalType::Int64,
                        LogicalType::Int64,
                    ],
                    vec!["id".into(), "lv".into(), "rid".into(), "rv".into()],
                )
            };
            let jn = p.add_named_node(
                stury::ir::EvalDialect::Sql3vl,
                PlanOp::HashJoin {
                    left: sc_l,
                    right: sc_r,
                    spec,
                },
                out_ty,
                out_nm,
            );
            p.set_root(jn);
            let mut q = ineq_eng.compile_sql("SELECT * FROM l").unwrap();
            q.optimized.plan = p;
            let got = ineq_eng
                .execute(&q, &InlineExecutor, &NeverCancel, &NoopClock)
                .unwrap();

            // Compute brute-force expected pairs `(Option<id>, Option<rid>)`.
            let mut expected: Vec<(Option<i64>, Option<i64>)> = Vec::new();
            let mut l_hit = vec![false; ineq_l.len()];
            let mut r_hit = vec![false; ineq_r.len()];
            for (li, lr) in ineq_l.iter().enumerate() {
                let (ScalarValue::Int64(lid), ScalarValue::Int64(lv)) = (&lr[0], &lr[1]) else {
                    continue;
                };
                for (ri, rr) in ineq_r.iter().enumerate() {
                    let (ScalarValue::Int64(rid), ScalarValue::Int64(rv)) = (&rr[0], &rr[1]) else {
                        continue;
                    };
                    if pred(*lv, *rv) {
                        l_hit[li] = true;
                        r_hit[ri] = true;
                        if !matches!(kind, JoinKind::Semi | JoinKind::Anti) {
                            expected.push((Some(*lid), Some(*rid)));
                        }
                    }
                }
            }
            match kind {
                JoinKind::Semi => {
                    for (li, &h) in l_hit.iter().enumerate() {
                        if h && let ScalarValue::Int64(lid) = ineq_l[li][0] {
                            expected.push((Some(lid), None));
                        }
                    }
                }
                JoinKind::Anti => {
                    for (li, &h) in l_hit.iter().enumerate() {
                        if !h && let ScalarValue::Int64(lid) = ineq_l[li][0] {
                            expected.push((Some(lid), None));
                        }
                    }
                }
                JoinKind::Left | JoinKind::Full => {
                    for (li, &h) in l_hit.iter().enumerate() {
                        if !h && let ScalarValue::Int64(lid) = ineq_l[li][0] {
                            expected.push((Some(lid), None));
                        }
                    }
                }
                _ => {}
            }
            if matches!(kind, JoinKind::Right | JoinKind::Full) {
                for (ri, &h) in r_hit.iter().enumerate() {
                    if !h && let ScalarValue::Int64(rid) = ineq_r[ri][0] {
                        expected.push((None, Some(rid)));
                    }
                }
            }
            let mut actual: Vec<(Option<i64>, Option<i64>)> = got
                .rows()
                .iter()
                .map(|r| {
                    let lid = match r[0] {
                        ScalarValue::Int64(v) => Some(v),
                        ScalarValue::Null => None,
                        _ => panic!(),
                    };
                    let rid = if matches!(kind, JoinKind::Semi | JoinKind::Anti) {
                        None
                    } else {
                        match r[2] {
                            ScalarValue::Int64(v) => Some(v),
                            ScalarValue::Null => None,
                            _ => panic!(),
                        }
                    };
                    (lid, rid)
                })
                .collect();
            expected.sort_unstable();
            actual.sort_unstable();
            assert_eq!(actual, expected, "Inequality mismatch for {cmp:?} {kind:?}");
        }
    }
}

#[test]
fn shared_cte_scan_under_limit_does_not_trigger_inlj_unbound_cte() {
    // M4: Joining a DAG-spooled SharedCteScan (with small estimated driving rows via LIMIT 1)
    // against a larger indexed TableSource must bypass INLJ rather than failing with
    // `SharedCteScan referenced unbound cte_id`.
    use stury::engine::{DynMorselSource, EngineError};
    use stury::host::{CancelToken, Executor};
    use stury::model::columnar::{
        BudgetAccount, DynamicFilterSlot, OwnedBatch, ScanPredicate, TableStats,
    };
    use stury::ops::query::{RowLookup, TableSource};

    struct IndexedTable {
        inner: BatchTableSource,
        rows: usize,
    }
    impl RowLookup for IndexedTable {
        fn lookup_rows(
            &self,
            _key_col: usize,
            _key: &ScalarValue,
            _projection: Option<&[usize]>,
            _cancel: &dyn CancelToken,
        ) -> Result<Vec<OwnedBatch>, EngineError> {
            panic!("INLJ must not be selected when driving side contains SharedCteScan");
        }
    }
    impl TableSource for IndexedTable {
        fn table_schema(&self) -> TableSchema {
            self.inner.table_schema()
        }
        fn row_count_hint(&self) -> Option<usize> {
            Some(self.rows)
        }
        fn table_stats(&self) -> Option<TableStats> {
            Some(TableStats {
                row_count: self.rows as u64,
                sorted_prefix: vec![0],
                ..TableStats::default()
            })
        }
        fn row_lookup(&self) -> Option<&dyn RowLookup> {
            Some(self)
        }
        fn open_source(
            &self,
            projection: Option<&[usize]>,
            predicates: &[ScanPredicate],
            dynamic_filter: Option<Arc<DynamicFilterSlot>>,
            budget: Option<Arc<dyn BudgetAccount>>,
            exec: &dyn Executor,
            cancel: &dyn CancelToken,
        ) -> Result<Box<dyn DynMorselSource<'static>>, EngineError> {
            self.inner
                .open_source(projection, predicates, dynamic_filter, budget, exec, cancel)
        }
    }

    let small_schema = TableSchema::from_pairs([("k", LogicalType::Int64)]);
    let big_schema =
        TableSchema::from_pairs([("k", LogicalType::Int64), ("v", LogicalType::Int64)]);
    let small_rows = vec![vec![ScalarValue::Int64(7)], vec![ScalarValue::Int64(8)]];
    let big_rows: Vec<Vec<ScalarValue>> = (0..100i64)
        .map(|i| vec![ScalarValue::Int64(i), ScalarValue::Int64(i * 10)])
        .collect();
    let big_src = Arc::new(IndexedTable {
        inner: BatchTableSource::from_rows(big_schema, &big_rows).unwrap(),
        rows: big_rows.len(),
    });
    let eng = QueryEngine::new()
        .with_table(
            "small",
            Arc::new(BatchTableSource::from_rows(small_schema, &small_rows).unwrap()),
        )
        .with_table("big", big_src);

    let sql = "WITH c AS (SELECT k FROM small) \
               SELECT a.k, b.v FROM (SELECT k FROM c ORDER BY k LIMIT 1) a JOIN big b ON a.k = b.k \
               UNION ALL \
               SELECT a.k, b.v FROM (SELECT k FROM c ORDER BY k DESC LIMIT 1) a JOIN big b ON a.k = b.k \
               ORDER BY k";
    let res = eng.query_sql_serial(sql).unwrap();
    assert_eq!(
        res.rows(),
        vec![
            vec![ScalarValue::Int64(7), ScalarValue::Int64(70)],
            vec![ScalarValue::Int64(8), ScalarValue::Int64(80)],
        ]
    );
}

#[test]
fn asof_inner_right_variant_where_no_path_predicate_pushdown() {
    let l_schema = TableSchema::from_pairs([("ts", LogicalType::Int64)]);
    let r_schema = TableSchema::from_pairs([
        ("ts", LogicalType::Int64),
        ("payload", LogicalType::Variant),
    ]);
    let l_rows = vec![vec![ScalarValue::Int64(10)]];
    let r_rows = vec![
        vec![
            ScalarValue::Int64(5),
            ScalarValue::Struct(vec![("x".into(), ScalarValue::Int64(1))]),
        ],
        vec![
            ScalarValue::Int64(9),
            ScalarValue::Struct(vec![("x".into(), ScalarValue::Int64(2))]),
        ],
    ];
    let eng = engine_with(vec![("l", l_schema, l_rows), ("r", r_schema, r_rows)]);

    // Closest match for l.ts=10 is r.ts=9 (payload={x:2}), which then fails WHERE payload.x = 1.
    // Right-side Variant path predicate MUST NOT be pushed as a `PathPredicate` onto Scan[r].
    let sql = "SELECT l.ts, payload.x FROM l ASOF JOIN r ON l.ts >= r.ts WHERE payload.x = 1";
    let plan = eng.compile_sql(sql).unwrap();
    let explain_txt = plan.format_explain();
    let opt_txt = explain_txt
        .split("== Optimized Physical Plan ==")
        .nth(1)
        .unwrap_or(&explain_txt);
    assert!(
        opt_txt
            .find("Filter[")
            .is_some_and(|f| { opt_txt.find("HashJoin[AsofInner").is_some_and(|j| f < j) }),
        "expected Filter[payload.x = 1] to stay above HashJoin[AsofInner]:\n{explain_txt}"
    );
    assert!(
        !explain_txt.contains("path_preds="),
        "right-side Variant WHERE must not push PathPredicate onto ASOF INNER right scan:\n{explain_txt}"
    );
    assert_eq!(plan.optimized.stats.predicates_pushed, 0);
    assert_eq!(eng.query_sql_serial(sql).unwrap().row_count(), 0);

    // Matching the closest row's Variant field returns that single row without pushing path_preds.
    let sql_hit = "SELECT l.ts, payload.x FROM l ASOF JOIN r ON l.ts >= r.ts WHERE payload.x = 2";
    let plan_hit = eng.compile_sql(sql_hit).unwrap();
    assert!(
        !plan_hit.format_explain().contains("path_preds="),
        "right-side Variant WHERE must not push PathPredicate:\n{}",
        plan_hit.format_explain()
    );
    assert_eq!(
        eng.query_sql_serial(sql_hit).unwrap().rows(),
        vec![vec![ScalarValue::Int64(10), ScalarValue::Int64(2)]]
    );

    // Same invariant for ASOF LEFT JOIN.
    let sql_left =
        "SELECT l.ts, payload.x FROM l ASOF LEFT JOIN r ON l.ts >= r.ts WHERE payload.x = 1";
    let plan_left = eng.compile_sql(sql_left).unwrap();
    assert!(
        !plan_left.format_explain().contains("path_preds="),
        "right-side Variant WHERE must not push PathPredicate onto ASOF LEFT right scan:\n{}",
        plan_left.format_explain()
    );
    assert_eq!(eng.query_sql_serial(sql_left).unwrap().row_count(), 0);
}

#[test]
fn asof_join_rejects_lateral_subquery_and_correlated_unnest() {
    let a_schema = TableSchema::from_pairs([
        ("id", LogicalType::Int64),
        ("ts", LogicalType::Int64),
        ("arr", LogicalType::List(Box::new(LogicalType::Int64))),
    ]);
    let b_schema =
        TableSchema::from_pairs([("id", LogicalType::Int64), ("ts", LogicalType::Int64)]);
    let a_rows = vec![vec![
        ScalarValue::Int64(1),
        ScalarValue::Int64(10),
        ScalarValue::List(vec![ScalarValue::Int64(5), ScalarValue::Int64(8)]),
    ]];
    let b_rows = vec![vec![ScalarValue::Int64(1), ScalarValue::Int64(8)]];
    let eng = engine_with(vec![("a", a_schema, a_rows), ("b", b_schema, b_rows)]);

    for q in [
        "SELECT * FROM a ASOF JOIN LATERAL (SELECT b.ts FROM b WHERE b.id = a.id) r ON a.ts >= r.ts",
        "SELECT * FROM a ASOF LEFT JOIN LATERAL (SELECT b.ts FROM b WHERE b.id = a.id) r ON a.ts >= r.ts",
        "SELECT * FROM a ASOF JOIN UNNEST(a.arr) AS u(ts) ON a.ts >= u.ts",
        "SELECT * FROM a ASOF LEFT JOIN UNNEST(a.arr) AS u(ts) ON a.ts >= u.ts",
    ] {
        let err = eng
            .compile_sql(q)
            .expect_err(&format!("expected bind error for: {q}"));
        let msg = format!("{err}");
        assert!(
            msg.contains("ASOF JOIN does not support LATERAL subqueries or correlated UNNEST"),
            "unexpected error for `{q}`: {msg}"
        );
    }
}
