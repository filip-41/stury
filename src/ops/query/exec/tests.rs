use super::*;
use crate::lang::sql::TableSchema;

#[test]
fn explain_and_analyze_render_clean_inner_plan() {
    let s = TableSchema::from_pairs([("d", LogicalType::Utf8), ("a", LogicalType::Int64)]);
    let r = [vec![ScalarValue::Utf8("e".into()), ScalarValue::Int64(250)]];
    let src = Arc::new(super::super::BatchTableSource::from_rows(s, &r).unwrap());
    let eng = QueryEngine::new().with_table("t", src);
    let q = "EXPLAIN ANALYZE SELECT d, a * 2 AS x FROM t WHERE a >= 100";
    let ScalarValue::Utf8(an) = &eng.query_sql_serial(q).unwrap().rows()[0][0] else {
        panic!()
    };
    assert!(!an.contains("Explain[") && an.contains("Project[d, a * 2 AS x]"));
    assert!(an.contains("pushed_preds=[a >= 100]") && an.contains("Execution Profile"));
}

#[test]
fn pure_jq_vm_and_union_distinct_and_scan_limit_stream_in_dag() {
    use crate::ir::{Instr, ScanSourceId};

    let s = TableSchema::from_pairs([("id", LogicalType::Int64), ("v", LogicalType::Int64)]);
    let rows: Vec<Vec<ScalarValue>> = (1..=10)
        .map(|i| vec![ScalarValue::Int64(i), ScalarValue::Int64(i * 10)])
        .collect();
    let src = Arc::new(super::super::BatchTableSource::from_rows(s, &rows).unwrap());
    let eng = QueryEngine::new().with_table("t", src);

    let lim_res = eng.query_sql_serial("SELECT id FROM t LIMIT 3").unwrap();
    assert_eq!(lim_res.row_count(), 3);
    let cnt_res = eng
        .query_sql_serial("SELECT COUNT(*) FROM (SELECT * FROM t LIMIT 4) sub")
        .unwrap();
    assert_eq!(cnt_res.rows()[0][0], ScalarValue::Int64(4));

    let prog = JqProgram::new(
        vec![
            Instr::new(Op::LoadInput, 0),
            Instr::new(Op::PushConst, 0),
            Instr::new(Op::Add, 0),
            Instr::new(Op::Ret, 0),
        ],
        vec![ScalarValue::Int64(1)],
        Vec::new(),
        EvalDialect::Jq2vl,
    );
    let mut plan = PlanArena::new();
    let sc = plan.add_named_node(
        EvalDialect::Sql3vl,
        PlanOp::Scan {
            source: ScanSourceId::Named(String::from("t")),
            projection: None,
            pushed_predicates: Vec::new(),
            limit: Some(3),
        },
        vec![LogicalType::Int64, LogicalType::Int64],
        vec![String::from("id"), String::from("v")],
    );
    let vm = plan.add_named_node(
        EvalDialect::Jq2vl,
        PlanOp::JqVm {
            input: sc,
            program: prog,
            passthrough_cols: vec![0],
            input_col: 1,
        },
        vec![LogicalType::Int64, LogicalType::Int64],
        vec![String::from("id"), String::from("v_plus_1")],
    );
    plan.set_root(vm);
    assert!(can_lower_to_dag(&plan, vm));
    let qplan = QueryPlan {
        logical_plan: plan.clone(),
        optimized: crate::engine::opt::OptimizedPlan {
            plan,
            stats: Default::default(),
        },
        output_names: vec![String::from("id"), String::from("v_plus_1")],
        output_schema: vec![LogicalType::Int64, LogicalType::Int64],
        param_names: Vec::new(),
    };
    let out = execute_plan(
        &eng,
        &qplan,
        &crate::host::InlineExecutor,
        &crate::host::NeverCancel,
        &crate::host::NoopClock,
    )
    .unwrap();
    assert_eq!(out.row_count(), 3);
    assert_eq!(
        out.rows()[0],
        vec![ScalarValue::Int64(1), ScalarValue::Int64(11)]
    );
    assert_eq!(
        out.rows()[2],
        vec![ScalarValue::Int64(3), ScalarValue::Int64(31)]
    );

    let n = if cfg!(miri) { 64i64 } else { 2500i64 };
    let big_list = ScalarValue::List((0..n).map(ScalarValue::Int64).collect());
    let us = TableSchema::from_pairs([("arr", LogicalType::List(Box::new(LogicalType::Int64)))]);
    let usrc = Arc::new(super::super::BatchTableSource::from_rows(us, &[vec![big_list]]).unwrap());
    let ueng = QueryEngine::new().with_table("u", usrc);
    let ures = ueng
        .query_sql_serial(
            "SELECT COUNT(*), MIN(o), MAX(o) FROM u, UNNEST(u.arr) WITH ORDINALITY AS t(x, o)",
        )
        .unwrap();
    assert_eq!(
        ures.rows()[0],
        vec![
            ScalarValue::Int64(n),
            ScalarValue::Int64(1),
            ScalarValue::Int64(n),
        ]
    );
}

#[test]
fn missing_param_multi_df_and_delim_join_dag() {
    let fact_s = TableSchema::from_pairs([
        ("k1", LogicalType::Int64),
        ("k2", LogicalType::Int64),
        ("v", LogicalType::Int64),
    ]);
    let dim_s = TableSchema::from_pairs([("id", LogicalType::Int64)]);
    let fact = Arc::new(
        super::super::BatchTableSource::from_rows(
            fact_s,
            &[
                vec![
                    ScalarValue::Int64(1),
                    ScalarValue::Int64(10),
                    ScalarValue::Int64(100),
                ],
                vec![
                    ScalarValue::Int64(2),
                    ScalarValue::Int64(20),
                    ScalarValue::Int64(200),
                ],
                vec![
                    ScalarValue::Int64(1),
                    ScalarValue::Int64(20),
                    ScalarValue::Int64(300),
                ],
            ],
        )
        .unwrap(),
    );
    let d1 = Arc::new(
        super::super::BatchTableSource::from_rows(dim_s.clone(), &[vec![ScalarValue::Int64(1)]])
            .unwrap(),
    );
    let d2 = Arc::new(
        super::super::BatchTableSource::from_rows(dim_s, &[vec![ScalarValue::Int64(20)]]).unwrap(),
    );
    let eng = QueryEngine::new()
        .with_table("f", fact)
        .with_table("d1", d1)
        .with_table("d2", d2);

    // Missing `$param` returns `QueryError::MissingParam` naming the param.
    let mp = eng
        .query_sql_serial("SELECT v FROM f WHERE k1 = $target_k")
        .unwrap_err();
    assert_eq!(mp, QueryError::MissingParam(String::from("target_k")));
    assert!(alloc::format!("{mp}").contains("$target_k"));

    // 3-way star join pushes BOTH dynamic filters onto `f`.
    let star = eng
        .query_sql_serial("SELECT f.v FROM f JOIN d1 ON f.k1 = d1.id JOIN d2 ON f.k2 = d2.id")
        .unwrap();
    assert_eq!(star.rows(), vec![vec![ScalarValue::Int64(300)]]);

    // Correlated subquery lowers `DelimJoin` directly into `PipelineGraph`.
    let corr_plan = eng
        .compile_sql(
            "SELECT f.v FROM f WHERE f.v > (SELECT AVG(f2.v) FROM f f2 WHERE f2.k1 = f.k1)",
        )
        .unwrap();
    let root = corr_plan.optimized.plan.root().unwrap();
    assert!(can_lower_to_dag(&corr_plan.optimized.plan, root));
    let corr_res = eng
        .execute(
            &corr_plan,
            &InlineExecutor,
            &crate::host::NeverCancel,
            &crate::host::NoopClock,
        )
        .unwrap();
    assert_eq!(corr_res.rows(), vec![vec![ScalarValue::Int64(300)]]);
}

#[test]
fn grace_join_mark_3vl_and_variant_cross_type_and_no_oom_duplicate() {
    use crate::host::{MemSpillIo, NeverCancel, NoopClock};
    use crate::ops::query::QueryOptions;

    let spill = Arc::new(MemSpillIo::new(16 << 20));
    let make_eng = |mem_limit: usize| {
        let mut opts = QueryOptions::default();
        opts.engine.memory_limit = mem_limit;
        opts.engine.spill_io = Some(Arc::clone(&spill) as _);
        QueryEngine::new().with_options(opts)
    };

    // 1. Grace `Mark` 3VL: single-key `NULL IN (non-empty)` -> NULL (even when build rows
    //    land in non-zero partitions), `NULL IN (empty)` -> false, and multi-key partial NULL
    //    `(1, NULL) IN ((1, 2))` -> NULL while `(1, NULL) IN ((9, 2))` -> false.
    let s1 = TableSchema::from_pairs([("k", LogicalType::Int64)]);
    let s2 = TableSchema::from_pairs([("a", LogicalType::Int64), ("b", LogicalType::Int64)]);
    let l1 = Arc::new(
        super::super::BatchTableSource::from_rows(
            s1.clone(),
            &[vec![ScalarValue::Null], vec![ScalarValue::Int64(1)]],
        )
        .unwrap(),
    );
    // Pick keys that land in non-zero partitions with high probability (test multiple values).
    let r_nonempty = Arc::new(
        super::super::BatchTableSource::from_rows(s1.clone(), &[vec![ScalarValue::Int64(42)]])
            .unwrap(),
    );
    let r_empty = Arc::new(super::super::BatchTableSource::from_rows(s1, &[]).unwrap());

    // Force Grace join directly via `ExecState { force_grace_join: true }`.
    let run_forced_grace = |eng: &QueryEngine, sql: &str| -> Vec<Vec<ScalarValue>> {
        let qp = eng.compile_sql(sql).unwrap();
        let mut drv = ExecState {
            engine: eng,
            plan_ref: &qp,
            exec: &InlineExecutor,
            cancel: &NeverCancel,
            clock: &NoopClock,
            budget: resolve_budget(eng),
            delim_tables: BTreeMap::new(),
            cte_tables: BTreeMap::new(),
            shared_cte_tables: BTreeMap::new(),
            profile_ops: Vec::new(),
            embed_depth: 0,
            force_grace_join: true,
        };
        let root = qp.optimized.plan.root().unwrap();
        let (_, _, batches) = drv.eval_node(&qp.optimized.plan, root).unwrap();
        batches_to_rows(&batches)
    };

    let eng_m1 = make_eng(64 << 20)
        .with_table("l", l1)
        .with_table("r", r_nonempty)
        .with_table("e", r_empty);
    let m1 = run_forced_grace(
        &eng_m1,
        "SELECT k, k IN (SELECT k FROM r) FROM l ORDER BY k NULLS FIRST",
    );
    assert_eq!(
        m1,
        vec![
            vec![ScalarValue::Null, ScalarValue::Null],
            vec![ScalarValue::Int64(1), ScalarValue::Bool(false)],
        ]
    );
    let m_empty = run_forced_grace(
        &eng_m1,
        "SELECT k, k IN (SELECT k FROM e) FROM l ORDER BY k NULLS FIRST",
    );
    assert_eq!(
        m_empty,
        vec![
            vec![ScalarValue::Null, ScalarValue::Bool(false)],
            vec![ScalarValue::Int64(1), ScalarValue::Bool(false)],
        ]
    );

    // Multi-key Mark 3VL: `(1, NULL) IN ((1, 2))` -> NULL, `(1, NULL) IN ((9, 2))` -> false.
    let lm = Arc::new(
        super::super::BatchTableSource::from_rows(
            s2.clone(),
            &[vec![ScalarValue::Int64(1), ScalarValue::Null]],
        )
        .unwrap(),
    );
    let rm_match = Arc::new(
        super::super::BatchTableSource::from_rows(
            s2.clone(),
            &[vec![ScalarValue::Int64(1), ScalarValue::Int64(2)]],
        )
        .unwrap(),
    );
    let rm_nomatch = Arc::new(
        super::super::BatchTableSource::from_rows(
            s2,
            &[vec![ScalarValue::Int64(9), ScalarValue::Int64(2)]],
        )
        .unwrap(),
    );
    let eng_mk = make_eng(64 << 20)
        .with_table("lm", lm)
        .with_table("rm1", rm_match)
        .with_table("rm2", rm_nomatch);
    // Multi-key Mark 3VL: `(1, NULL) IN ((1, 2))` -> NULL, `(1, NULL) IN ((9, 2))` -> false.
    let run_multikey_grace_mark = |eng: &QueryEngine, r_name: &str| -> Vec<Vec<ScalarValue>> {
        let mut plan = PlanArena::new();
        let s2_types = vec![LogicalType::Int64, LogicalType::Int64];
        let s2_names = vec![String::from("a"), String::from("b")];
        let l_id = plan.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: crate::ir::ScanSourceId::Named(String::from("lm")),
                projection: None,
                pushed_predicates: Vec::new(),
                limit: None,
            },
            s2_types.clone(),
            s2_names.clone(),
        );
        let r_id = plan.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: crate::ir::ScanSourceId::Named(String::from(r_name)),
                projection: None,
                pushed_predicates: Vec::new(),
                limit: None,
            },
            s2_types,
            s2_names,
        );
        let join_id = plan.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::HashJoin {
                left: l_id,
                right: r_id,
                spec: JoinSpec::new(JoinKind::Mark, vec![0, 1], vec![0, 1]),
            },
            vec![LogicalType::Int64, LogicalType::Int64, LogicalType::Bool],
            vec![String::from("a"), String::from("b"), String::from("mark")],
        );
        plan.set_root(join_id);
        let qp = QueryPlan {
            logical_plan: plan.clone(),
            optimized: crate::engine::opt::OptimizedPlan {
                plan,
                stats: Default::default(),
            },
            output_names: vec![String::from("a"), String::from("b"), String::from("mark")],
            output_schema: vec![LogicalType::Int64, LogicalType::Int64, LogicalType::Bool],
            param_names: Vec::new(),
        };
        let mut drv = ExecState {
            engine: eng,
            plan_ref: &qp,
            exec: &InlineExecutor,
            cancel: &NeverCancel,
            clock: &NoopClock,
            budget: resolve_budget(eng),
            delim_tables: BTreeMap::new(),
            cte_tables: BTreeMap::new(),
            shared_cte_tables: BTreeMap::new(),
            profile_ops: Vec::new(),
            embed_depth: 0,
            force_grace_join: true,
        };
        let (_, _, batches) = drv.eval_node(&qp.optimized.plan, join_id).unwrap();
        batches_to_rows(&batches)
    };
    let mk_null = run_multikey_grace_mark(&eng_mk, "rm1");
    assert_eq!(
        mk_null,
        vec![vec![
            ScalarValue::Int64(1),
            ScalarValue::Null,
            ScalarValue::Null,
        ]]
    );
    let mk_false = run_multikey_grace_mark(&eng_mk, "rm2");
    assert_eq!(
        mk_false,
        vec![vec![
            ScalarValue::Int64(1),
            ScalarValue::Null,
            ScalarValue::Bool(false),
        ]]
    );

    // 2. Grace cross-type `Variant` join: `Int64` joined against `Variant(Int64)` must land
    //    in identical Grace partitions via canonical `hash_batch_key_cols`.
    let ls = TableSchema::from_pairs([("k", LogicalType::Int64)]);
    let rs = TableSchema::from_pairs([("k", LogicalType::Variant)]);
    let l_var = Arc::new(
        super::super::BatchTableSource::from_rows(
            ls,
            &(1..=16i64)
                .map(|i| vec![ScalarValue::Int64(i)])
                .collect::<Vec<_>>(),
        )
        .unwrap(),
    );
    let r_var = Arc::new(
        super::super::BatchTableSource::from_rows(
            rs,
            &(1..=16i64)
                .map(|i| vec![ScalarValue::Int64(i)])
                .collect::<Vec<_>>(),
        )
        .unwrap(),
    );
    let eng_v = make_eng(64 << 20)
        .with_table("lv", l_var)
        .with_table("rv", r_var);
    let v_rows = run_forced_grace(&eng_v, "SELECT COUNT(*) FROM lv JOIN rv ON lv.k = rv.k");
    assert_eq!(v_rows, vec![vec![ScalarValue::Int64(16)]]);

    // 3. `exec_node_into_sink` OOM retry must NOT re-execute when sink already received rows!
    struct OomOnSecondBatchSink {
        batches_seen: usize,
    }
    impl BatchSink for OomOnSecondBatchSink {
        fn push_batch(&mut self, batch: OwnedBatch) -> Result<(), EngineError> {
            if batch.is_empty() {
                return Ok(());
            }
            self.batches_seen += 1;
            if self.batches_seen >= 2 {
                return Err(EngineError::OutOfMemory);
            }
            Ok(())
        }
    }
    let two_batch_l = Arc::new(super::super::BatchTableSource::new(
        TableSchema::from_pairs([("id", LogicalType::Int64)]),
        vec![
            VectorBatch::dense(
                vec![ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![1]),
                )],
                1,
                0,
            ),
            VectorBatch::dense(
                vec![ColumnVector::new(
                    LogicalType::Int64,
                    ColumnData::FlatI64(vec![2]),
                )],
                1,
                1,
            ),
        ],
    ));
    let two_batch_r = Arc::new(
        super::super::BatchTableSource::from_rows(
            TableSchema::from_pairs([("id", LogicalType::Int64)]),
            &[vec![ScalarValue::Int64(1)], vec![ScalarValue::Int64(2)]],
        )
        .unwrap(),
    );
    let eng_oom = make_eng(64 << 20)
        .with_table("tl", two_batch_l)
        .with_table("tr", two_batch_r);
    let qp_oom = eng_oom
        .compile_sql("SELECT tl.id FROM tl JOIN tr ON tl.id = tr.id")
        .unwrap();
    let mut oom_sink = OomOnSecondBatchSink { batches_seen: 0 };
    let err = eng_oom
        .execute_into_sink(
            &qp_oom,
            &InlineExecutor,
            &NeverCancel,
            &NoopClock,
            &mut oom_sink,
        )
        .unwrap_err();
    assert!(matches!(err, QueryError::Engine(EngineError::OutOfMemory)));
    assert_eq!(
        oom_sink.batches_seen, 2,
        "sink must NOT be re-invoked after emitting batch 1"
    );

    // 4. `UnnestOp::execute_list_fast` outer-NULL must NOT leak `ABSENT` from `values[0]`.
    let mut vals_col = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![0, 42]));
    vals_col.set_absent(0);
    let list_col = ColumnVector::new(
        LogicalType::List(Box::new(LogicalType::Int64)),
        ColumnData::List {
            offsets: vec![0, 0, 2],
            values: Box::new(vals_col),
        },
    );
    let in_b = VectorBatch::dense(vec![list_col], 2, 0);
    let mut unnest = UnnestOp {
        col: 0,
        outer: true,
        with_ordinality: false,
        standalone: true,
        out_schema: vec![LogicalType::Int64],
        cur_batch: None,
        cur_items: None,
        cur_row: 0,
        cur_item: 0,
        next_sub_seq: 0,
    };
    let mut out_b = None;
    let _ = unnest.execute(Some(in_b), &mut out_b).unwrap();
    let out_b = out_b.expect("unnest output");
    assert_eq!(out_b.len(), 3);
    assert!(!out_b.columns[0].is_valid(0));
    assert!(
        !out_b.columns[0].is_absent(0),
        "outer-NULL row must be NULL, not ABSENT"
    );
    assert!(out_b.columns[0].is_absent(1), "real element 0 keeps ABSENT");
    assert_eq!(
        out_b.columns[0].slice_row_typed_scalar(2),
        ScalarValue::Int64(42)
    );
}

#[test]
fn sql_search_builtin_and_scan_hint_text_pushdown() {
    use super::super::sources::{BatchTableSource, TableSource};
    use crate::lang::sql::TableSchema;
    use crate::model::columnar::ScanPredicate;

    struct HintCaptureSource {
        inner: BatchTableSource,
        captured: Arc<SyncLock<Vec<ScanHint>>>,
    }
    impl TableSource for HintCaptureSource {
        fn table_schema(&self) -> TableSchema {
            self.inner.table_schema()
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
        fn open_source_with_hint(
            &self,
            projection: Option<&[usize]>,
            predicates: &[ScanPredicate],
            dynamic_filter: Option<Arc<DynamicFilterSlot>>,
            budget: Option<Arc<dyn BudgetAccount>>,
            hint: &ScanHint,
            exec: &dyn Executor,
            cancel: &dyn CancelToken,
        ) -> Result<Box<dyn DynMorselSource<'static>>, EngineError> {
            self.captured.with(|v| v.push(hint.clone()));
            self.open_source(projection, predicates, dynamic_filter, budget, exec, cancel)
        }
    }

    let schema = TableSchema::from_pairs([("id", LogicalType::Int64), ("body", LogicalType::Utf8)]);
    let inner = BatchTableSource::from_rows(
        schema,
        &[
            vec![
                ScalarValue::Int64(1),
                ScalarValue::Utf8(String::from("Rust fast storage engine")),
            ],
            vec![
                ScalarValue::Int64(2),
                ScalarValue::Utf8(String::from("Python slow script")),
            ],
            vec![
                ScalarValue::Int64(3),
                ScalarValue::Utf8(String::from("RUST engine: Über-fast!")),
            ],
            vec![ScalarValue::Int64(4), ScalarValue::Null],
        ],
    )
    .unwrap();
    let captured = Arc::new(SyncLock::new(Vec::new()));
    let eng = QueryEngine::new().with_table(
        "docs",
        Arc::new(HintCaptureSource {
            inner,
            captured: Arc::clone(&captured),
        }),
    );

    let run_ids = |sql: &str| -> Vec<i64> {
        captured.with(Vec::clear);
        let plan = eng.compile_sql(sql).unwrap();
        let res = eng
            .execute(
                &plan,
                &InlineExecutor,
                &crate::host::NeverCancel,
                &crate::host::NoopClock,
            )
            .unwrap();
        res.rows()
            .into_iter()
            .map(|r| match r[0] {
                ScalarValue::Int64(v) => v,
                _ => panic!("expected i64"),
            })
            .collect()
    };

    // 1. SQL `search(body, 'rust engine')` matches rows 1 & 3 (case-folded AND-match; NULL -> NULL).
    assert_eq!(
        run_ids("SELECT id FROM docs WHERE search(body, 'rust engine') ORDER BY id"),
        vec![1, 3]
    );
    let hints = captured.with(|v| v.clone());
    assert_eq!(hints.len(), 1);
    assert_eq!(
        hints[0].text_hints,
        vec![(1, TextSearchHint::FullText(String::from("rust engine")))]
    );

    // 2. Empty query returns 0 rows.
    assert_eq!(
        run_ids("SELECT id FROM docs WHERE search(body, '   ')"),
        Vec::<i64>::new()
    );

    // 3. Compound LIKE + ILIKE + contains pushdown maps original col index 1.
    assert_eq!(
        run_ids(
            "SELECT id FROM docs WHERE body LIKE '%storage%' AND body ILIKE '%rust%' AND contains(body, 'fast')"
        ),
        vec![1]
    );
    let hints = captured.with(|v| v.clone());
    assert_eq!(hints.len(), 1);
    assert_eq!(
        hints[0].text_hints,
        vec![
            (
                1,
                TextSearchHint::Like {
                    pattern: String::from("%storage%"),
                    case_insensitive: false,
                }
            ),
            (
                1,
                TextSearchHint::Like {
                    pattern: String::from("%rust%"),
                    case_insensitive: true,
                }
            ),
            (1, TextSearchHint::Contains(String::from("fast"))),
        ]
    );

    // 4. `BinaryOp::RegexMatch` (both case-sensitive and `REGEX_FLAG_CI`) extracts `TextSearchHint::Regex`.
    captured.with(Vec::clear);
    let mut plan = PlanArena::new();
    let sc = plan.add_named_node(
        EvalDialect::Sql3vl,
        PlanOp::Scan {
            source: crate::ir::ScanSourceId::Named(String::from("docs")),
            projection: Some(vec![0, 1]),
            pushed_predicates: Vec::new(),
            limit: None,
        },
        vec![LogicalType::Int64, LogicalType::Utf8],
        vec![String::from("id"), String::from("body")],
    );
    let c1 = plan.exprs_mut().col(ColId(1));
    let re_cs = plan
        .exprs_mut()
        .lit_expr(ScalarValue::Utf8(BinaryOp::encode_regex_spec(
            BinaryOp::REGEX_FLAG_UNICODE,
            "stor.*eng",
        )));
    let re_ci = plan
        .exprs_mut()
        .lit_expr(ScalarValue::Utf8(BinaryOp::encode_regex_spec(
            BinaryOp::REGEX_FLAG_UNICODE | BinaryOp::REGEX_FLAG_CI,
            "rust",
        )));
    let p1 = plan.exprs_mut().binary(BinaryOp::RegexMatch, c1, re_cs);
    let p2 = plan.exprs_mut().binary(BinaryOp::RegexMatch, c1, re_ci);
    let both = plan.exprs_mut().binary(BinaryOp::And, p1, p2);
    let filt = plan.add_named_node(
        EvalDialect::Sql3vl,
        PlanOp::Filter {
            input: sc,
            predicate: both,
        },
        vec![LogicalType::Int64, LogicalType::Utf8],
        vec![String::from("id"), String::from("body")],
    );
    plan.set_root(filt);
    let qp = QueryPlan {
        logical_plan: plan.clone(),
        optimized: crate::engine::opt::OptimizedPlan {
            plan,
            stats: Default::default(),
        },
        output_names: vec![String::from("id"), String::from("body")],
        output_schema: vec![LogicalType::Int64, LogicalType::Utf8],
        param_names: Vec::new(),
    };
    let out = execute_plan(
        &eng,
        &qp,
        &InlineExecutor,
        &crate::host::NeverCancel,
        &crate::host::NoopClock,
    )
    .unwrap();
    assert_eq!(out.row_count(), 1);
    assert_eq!(out.rows()[0][0], ScalarValue::Int64(1));
    let hints = captured.with(|v| v.clone());
    assert_eq!(
        hints[0].text_hints,
        vec![
            (1, TextSearchHint::Regex(String::from("stor.*eng"))),
            (1, TextSearchHint::Regex(String::from("(?i)rust"))),
        ]
    );
}

#[cfg(feature = "fmt-parquet")]
#[test]
fn parquet_dict_string_join_groupby_left_right_count_star_parity() {
    use crate::formats::parquet::{CompressionCodec, ParquetBatchWriter, ParquetWriteOptions};
    use crate::host::OwnedReadAt;
    use crate::model::write::FormatBatchWriter;
    use crate::ops::query::{ParquetTableSource, TableSource};

    let n_depts = if cfg!(miri) { 8usize } else { 1_200usize };
    let rg_rows = n_depts * 3;
    let total_fact = rg_rows * 2;

    let write_pq = |names: &[&str], tys: &[LogicalType], batches: &[OwnedBatch], rgr: usize| {
        let mut out = Vec::new();
        let mut w = ParquetBatchWriter::with_options(ParquetWriteOptions {
            compression: CompressionCodec::Uncompressed,
            row_group_rows: rgr,
            dictionary_encoding: true,
            ..ParquetWriteOptions::default()
        })
        .unwrap();
        w.begin(names, tys, &mut out).unwrap();
        for b in batches {
            w.write_batch(b, &mut out).unwrap();
        }
        w.finish(&mut out).unwrap();
        Arc::new(ParquetTableSource::from_read_at(Arc::new(OwnedReadAt::from_vec(out))).unwrap())
    };

    let mut fact_batches = Vec::new();
    let mut expected_matched = 0i64;
    let mut expected_sum_amount = 0i64;
    for start in (0..total_fact).step_by(BATCH_SIZE) {
        let len = (total_fact - start).min(BATCH_SIZE);
        let mut depts = Vec::with_capacity(len);
        let mut amts = Vec::with_capacity(len);
        for i in start..start + len {
            if i % 19 == 0 {
                depts.push(ScalarValue::Null);
            } else {
                let d = (i / 2) % n_depts;
                depts.push(ScalarValue::Utf8(alloc::format!("dept_{d:04}")));
                if d < n_depts / 2 {
                    expected_matched += 1;
                    expected_sum_amount += (i % 100) as i64;
                }
            }
            amts.push((i % 100) as i64);
        }
        fact_batches.push(VectorBatch::dense(
            vec![
                ColumnVector::try_from_scalars(LogicalType::Utf8, &depts).unwrap(),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(amts)),
            ],
            len,
            (start / BATCH_SIZE) as u64,
        ));
    }

    // Dimension holds half the fact depts plus 3 unmatched extra depts.
    let dim_n = n_depts / 2 + 3;
    let dim_depts: Vec<ScalarValue> = (0..dim_n)
        .map(|d| {
            if d < n_depts / 2 {
                ScalarValue::Utf8(alloc::format!("dept_{d:04}"))
            } else {
                ScalarValue::Utf8(alloc::format!("extra_{d:04}"))
            }
        })
        .collect();
    let dim_leads: Vec<ScalarValue> = (0..dim_n)
        .map(|d| ScalarValue::Utf8(alloc::format!("lead_{}", d % 5)))
        .collect();
    let dim_budgets: Vec<i64> = (0..dim_n).map(|d| (d as i64 + 1) * 100).collect();
    let dim_batch = VectorBatch::dense(
        vec![
            ColumnVector::try_from_scalars(LogicalType::Utf8, &dim_depts).unwrap(),
            ColumnVector::try_from_scalars(LogicalType::Utf8, &dim_leads).unwrap(),
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(dim_budgets)),
        ],
        dim_n,
        0,
    );

    let fact_src: Arc<dyn TableSource> = write_pq(
        &["dept", "amount"],
        &[LogicalType::Utf8, LogicalType::Int64],
        &fact_batches,
        rg_rows,
    );
    let dim_src: Arc<dyn TableSource> = write_pq(
        &["dept", "lead", "budget"],
        &[LogicalType::Utf8, LogicalType::Utf8, LogicalType::Int64],
        core::slice::from_ref(&dim_batch),
        dim_n,
    );

    let eng = QueryEngine::new()
        .with_table("fact", Arc::clone(&fact_src))
        .with_table("dim", Arc::clone(&dim_src));

    // 1. COUNT(*) prunes all join output columns.
    let cnt = eng
        .query_sql_serial("SELECT COUNT(*) FROM fact i JOIN dim d ON i.dept = d.dept")
        .unwrap();
    assert_eq!(cnt.rows()[0][0], ScalarValue::Int64(expected_matched));

    // 2. GROUP BY i.dept (left dict column) + MAX(d.budget) with dead d.dept pruned.
    let g_left = eng
        .query_sql_serial(
            "SELECT i.dept, SUM(i.amount), MAX(d.budget) FROM fact i JOIN dim d ON i.dept = d.dept GROUP BY i.dept",
        )
        .unwrap();
    assert_eq!(g_left.row_count(), n_depts / 2);
    let sum_left: i64 = g_left
        .rows()
        .iter()
        .map(|r| match r[1] {
            ScalarValue::Int64(x) => x,
            ScalarValue::Decimal128 { value, .. } => value as i64,
            ref other => panic!("unexpected sum {other:?}"),
        })
        .sum();
    assert_eq!(sum_left, expected_sum_amount);

    // 3. GROUP BY d.lead (build-side dict-wrapped string column) with dead i.dept & d.dept pruned.
    let g_right = eng
        .query_sql_serial(
            "SELECT d.lead, SUM(i.amount) FROM fact i JOIN dim d ON i.dept = d.dept GROUP BY d.lead ORDER BY d.lead",
        )
        .unwrap();
    assert_eq!(g_right.row_count(), 5.min(n_depts / 2));
    let sum_right: i64 = g_right
        .rows()
        .iter()
        .map(|r| match r[1] {
            ScalarValue::Int64(x) => x,
            ScalarValue::Decimal128 { value, .. } => value as i64,
            ref other => panic!("unexpected sum {other:?}"),
        })
        .sum();
    assert_eq!(sum_right, expected_sum_amount);

    // 4. LEFT / RIGHT / FULL JOIN exact row counts (verifying unmatched build rows & NULLs).
    let left_cnt = eng
        .query_sql_serial("SELECT COUNT(*) FROM fact i LEFT JOIN dim d ON i.dept = d.dept")
        .unwrap();
    assert_eq!(left_cnt.rows()[0][0], ScalarValue::Int64(total_fact as i64));

    let right_cnt = eng
        .query_sql_serial("SELECT COUNT(*) FROM fact i RIGHT JOIN dim d ON i.dept = d.dept")
        .unwrap();
    assert_eq!(
        right_cnt.rows()[0][0],
        ScalarValue::Int64(expected_matched + 3)
    );

    let full_cnt = eng
        .query_sql_serial("SELECT COUNT(*) FROM fact i FULL JOIN dim d ON i.dept = d.dept")
        .unwrap();
    assert_eq!(
        full_cnt.rows()[0][0],
        ScalarValue::Int64(total_fact as i64 + 3)
    );

    // 5. Dead fallible Project expression referencing a pruned join column must NOT trigger
    //    spurious errors (optimizer replaces dead Project slots with Null).
    let dead_proj = eng
        .query_sql_serial(
            "SELECT amount FROM (SELECT i.amount, CASE WHEN d.dept IS NULL THEN 1 / 0 ELSE 1 END AS guard FROM fact i JOIN dim d ON i.dept = d.dept) sub",
        )
        .unwrap();
    assert_eq!(dead_proj.row_count(), expected_matched as usize);

    // 6. Filtered (`WHERE`) GROUP BY over a dictionary column exercises `sel.is_some()` cache.
    let filtered_grp = eng
        .query_sql_serial(
            "SELECT d.lead, COUNT(*) FROM fact i JOIN dim d ON i.dept = d.dept WHERE i.amount >= 50 GROUP BY d.lead ORDER BY d.lead",
        )
        .unwrap();
    let filtered_sum: i64 = filtered_grp
        .rows()
        .iter()
        .map(|r| match r[1] {
            ScalarValue::Int64(x) => x,
            ref other => panic!("unexpected count {other:?}"),
        })
        .sum();
    let expected_filtered = (0..total_fact)
        .filter(|&i| i % 19 != 0 && ((i / 2) % n_depts) < n_depts / 2 && (i % 100) >= 50)
        .count() as i64;
    assert_eq!(filtered_sum, expected_filtered);

    // 7. RIGHT JOIN projecting build-side dict column with dead build key pruned.
    let right_leads = eng
        .query_sql_serial("SELECT d.lead FROM fact i RIGHT JOIN dim d ON i.dept = d.dept")
        .unwrap();
    assert_eq!(right_leads.row_count(), (expected_matched + 3) as usize);
    assert!(
        right_leads
            .rows()
            .iter()
            .all(|r| matches!(&r[0], ScalarValue::Utf8(s) if s.starts_with("lead_")))
    );

    // 8. Tight-budget spilling ORDER BY over dictionary-encoded Parquet join output
    //    (verifying actual spill AND non-increasing sort order + decoded values).
    if !cfg!(miri) {
        let mut spill_opts = crate::ops::query::QueryOptions::default();
        spill_opts.engine.memory_limit = 256 * 1024;
        spill_opts.engine.spill_io = Some(Arc::new(crate::host::MemSpillIo::new(64 << 20)));
        let spill_eng = QueryEngine::new()
            .with_options(spill_opts)
            .with_table("fact", Arc::clone(&fact_src))
            .with_table("dim", Arc::clone(&dim_src));
        let sorted = spill_eng
            .query_sql_serial(
                "SELECT i.dept, d.lead, i.amount FROM fact i JOIN dim d ON i.dept = d.dept ORDER BY i.amount DESC, i.dept ASC",
            )
            .unwrap();
        assert_eq!(sorted.row_count(), expected_matched as usize);
        let spilled: u64 = sorted.profile.ops.iter().map(|o| o.spilled_bytes).sum();
        assert!(
            spilled > 0,
            "expected tight-budget ORDER BY to spill dict batches"
        );
        let srows = sorted.rows();
        for pair in srows.windows(2) {
            let (a0, a1) = match (&pair[0][2], &pair[1][2]) {
                (ScalarValue::Int64(x), ScalarValue::Int64(y)) => (*x, *y),
                other => panic!("unexpected amount pair {other:?}"),
            };
            assert!(a0 >= a1, "ORDER BY amount DESC violated: {a0} < {a1}");
            if a0 == a1 {
                let (d0, d1) = match (&pair[0][0], &pair[1][0]) {
                    (ScalarValue::Utf8(x), ScalarValue::Utf8(y)) => (x.as_str(), y.as_str()),
                    other => panic!("unexpected dept pair {other:?}"),
                };
                assert!(d0 <= d1, "ORDER BY dept ASC violated: {d0} > {d1}");
            }
        }
    }

    // 9. Parallel execution exercising concurrent Parquet sub-morsels + RgSharedDicts +
    //    parallel HashJoinProbeOp and StringAggTable exact parity with serial execution.
    #[cfg(feature = "std")]
    if !cfg!(miri) {
        let exec = crate::host::ThreadPoolExecutor::new(4);
        let par = eng
            .query_sql(
                "SELECT d.lead, SUM(i.amount) FROM fact i JOIN dim d ON i.dept = d.dept GROUP BY d.lead ORDER BY d.lead",
                &exec,
                &crate::host::NeverCancel,
                &crate::host::NoopClock,
            )
            .unwrap();
        assert_eq!(par.rows(), g_right.rows());
    }
}

#[test]
fn inlj_swapped_fallback_swaps_output_live_bitmaps() {
    use super::super::sources::{BatchTableSource, RowLookup, TableSource};
    use crate::ir::ScanSourceId;
    use crate::lang::sql::TableSchema;
    use crate::model::columnar::TableStats;

    struct UnderEstSource {
        inner: BatchTableSource,
        hint_rows: usize,
        stats: Option<TableStats>,
    }
    impl RowLookup for UnderEstSource {
        fn lookup_rows(
            &self,
            _key_col: usize,
            _key: &ScalarValue,
            _projection: Option<&[usize]>,
            _cancel: &dyn CancelToken,
        ) -> Result<Vec<OwnedBatch>, EngineError> {
            panic!("swapped fallback must not call RowLookup");
        }
    }
    impl TableSource for UnderEstSource {
        fn table_schema(&self) -> TableSchema {
            self.inner.table_schema()
        }
        fn row_count_hint(&self) -> Option<usize> {
            Some(self.hint_rows)
        }
        fn table_stats(&self) -> Option<TableStats> {
            self.stats.clone()
        }
        fn row_lookup(&self) -> Option<&dyn RowLookup> {
            self.stats.is_some().then_some(self as &dyn RowLookup)
        }
        fn open_source(
            &self,
            projection: Option<&[usize]>,
            predicates: &[crate::model::columnar::ScanPredicate],
            dynamic_filter: Option<Arc<DynamicFilterSlot>>,
            budget: Option<Arc<dyn BudgetAccount>>,
            exec: &dyn Executor,
            cancel: &dyn CancelToken,
        ) -> Result<Box<dyn DynMorselSource<'static>>, EngineError> {
            self.inner
                .open_source(projection, predicates, dynamic_filter, budget, exec, cancel)
        }
    }

    let drv_schema = TableSchema::from_pairs([
        (String::from("k"), LogicalType::Int64),
        (String::from("lp"), LogicalType::Int64),
    ]);
    let drv_batch = make_batch(
        vec![
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64((1..=10).collect())),
            ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64((101..=110).collect()),
            ),
        ],
        10,
    );
    let idx_schema = TableSchema::from_pairs([
        (String::from("k"), LogicalType::Int64),
        (String::from("rp"), LogicalType::Int64),
    ]);
    let idx_batch = make_batch(
        vec![
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64((1..=20).collect())),
            ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64((201..=220).collect()),
            ),
        ],
        20,
    );
    let drv_src = Arc::new(UnderEstSource {
        inner: BatchTableSource::new(drv_schema, vec![drv_batch]),
        hint_rows: 1, // 20 >= 8 * 1 enters INLJ, then 20 < 8 * 10 forces swapped fallback!
        stats: None,
    });
    let idx_src = Arc::new(UnderEstSource {
        inner: BatchTableSource::new(idx_schema, vec![idx_batch]),
        hint_rows: 20,
        stats: Some(TableStats {
            row_count: 20,
            sorted_prefix: vec![0],
            ..TableStats::default()
        }),
    });
    let eng = QueryEngine::new()
        .with_table("drv", drv_src)
        .with_table("idx", idx_src);

    let mut plan = PlanArena::new();
    let l_scan = plan.add_named_node(
        EvalDialect::Sql3vl,
        PlanOp::Scan {
            source: ScanSourceId::Named(String::from("drv")),
            projection: None,
            pushed_predicates: Vec::new(),
            limit: None,
        },
        vec![LogicalType::Int64, LogicalType::Int64],
        vec![String::from("k"), String::from("lp")],
    );
    let r_scan = plan.add_named_node(
        EvalDialect::Sql3vl,
        PlanOp::Scan {
            source: ScanSourceId::Named(String::from("idx")),
            projection: None,
            pushed_predicates: Vec::new(),
            limit: None,
        },
        vec![LogicalType::Int64, LogicalType::Int64],
        vec![String::from("k"), String::from("rp")],
    );
    let mut spec = JoinSpec::new(JoinKind::Inner, vec![0], vec![0]);
    spec.left_output_live = Some(vec![false, true]);
    spec.right_output_live = Some(vec![true, false]);
    let join = plan.add_named_node(
        EvalDialect::Sql3vl,
        PlanOp::HashJoin {
            left: l_scan,
            right: r_scan,
            spec,
        },
        vec![LogicalType::Int64; 4],
        vec![
            String::from("lk"),
            String::from("lp"),
            String::from("rk"),
            String::from("rp"),
        ],
    );
    plan.set_root(join);
    let qp = QueryPlan {
        logical_plan: plan.clone(),
        optimized: crate::engine::opt::OptimizedPlan {
            plan,
            stats: crate::engine::opt::OptStats::default(),
        },
        output_names: vec![
            String::from("lk"),
            String::from("lp"),
            String::from("rk"),
            String::from("rp"),
        ],
        output_schema: vec![LogicalType::Int64; 4],
        param_names: Vec::new(),
    };
    let mut rows = eng
        .execute(
            &qp,
            &InlineExecutor,
            &crate::host::NeverCancel,
            &crate::host::NoopClock,
        )
        .unwrap()
        .rows();
    rows.sort_by_key(|r| match r[2] {
        ScalarValue::Int64(v) => v,
        _ => panic!("expected rk Int64"),
    });
    assert_eq!(rows.len(), 10);
    for (i, r) in rows.iter().enumerate() {
        let k = (i + 1) as i64;
        assert_eq!(
            r,
            &vec![
                ScalarValue::Null,
                ScalarValue::Int64(100 + k),
                ScalarValue::Int64(k),
                ScalarValue::Null,
            ]
        );
    }
}

#[test]
fn unnest_generic_caches_variant_array_across_have_more_output_batches() {
    let n = BATCH_SIZE * 2 + 17;
    let arr = ScalarValue::List((0..n).map(|i| ScalarValue::Int64(i as i64)).collect());
    let var_col = ColumnVector::try_from_scalars(LogicalType::Variant, &[arr]).unwrap();
    let in_b = VectorBatch::dense(vec![var_col], 1, 0);
    let mut unnest = UnnestOp {
        col: 0,
        outer: false,
        with_ordinality: true,
        standalone: true,
        out_schema: vec![LogicalType::Variant, LogicalType::Int64],
        cur_batch: None,
        cur_items: None,
        cur_row: 0,
        cur_item: 0,
        next_sub_seq: 0,
    };
    let mut input = Some(in_b);
    let mut collected = Vec::new();
    let mut batch_count = 0usize;
    loop {
        let mut out_b = None;
        let status = unnest.execute(input.take(), &mut out_b).unwrap();
        if let Some(b) = out_b {
            batch_count += 1;
            for r in 0..b.len() {
                collected.push((
                    b.columns[0].slice_row_typed_scalar(r),
                    b.columns[1].slice_row_typed_scalar(r),
                ));
            }
        }
        if matches!(status, OpStatus::NeedMoreInput) {
            break;
        }
    }
    assert_eq!(batch_count, 3);
    assert_eq!(collected.len(), n);
    assert_eq!(collected[0], (ScalarValue::Int64(0), ScalarValue::Int64(1)));
    assert_eq!(
        collected[n - 1],
        (
            ScalarValue::Int64((n - 1) as i64),
            ScalarValue::Int64(n as i64)
        )
    );
    assert!(unnest.cur_items.is_none());
}
