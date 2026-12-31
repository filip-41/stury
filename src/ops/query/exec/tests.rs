use super::*;
use crate::host::{NeverCancel, NoopClock};
use crate::ir::ScanSourceId;
use crate::lang::sql::TableSchema;

fn tbl(
    cols: &[(&str, LogicalType)],
    rows: &[Vec<ScalarValue>],
) -> Arc<super::super::BatchTableSource> {
    Arc::new(
        super::super::BatchTableSource::from_rows(
            TableSchema::from_pairs(cols.iter().cloned()),
            rows,
        )
        .unwrap(),
    )
}

fn mk_scan(
    plan: &mut PlanArena,
    name: &str,
    tys: Vec<LogicalType>,
    names: &[&str],
    proj: Option<Vec<usize>>,
    limit: Option<usize>,
) -> PlanId {
    plan.add_named_node(
        EvalDialect::Sql3vl,
        PlanOp::Scan {
            source: ScanSourceId::Named(name.into()),
            projection: proj,
            pushed_predicates: Vec::new(),
            limit,
        },
        tys,
        names.iter().map(|&s| String::from(s)).collect(),
    )
}

fn mk_plan(plan: PlanArena, names: &[&str], schema: Vec<LogicalType>) -> QueryPlan {
    QueryPlan {
        logical_plan: plan.clone(),
        optimized: crate::engine::opt::OptimizedPlan {
            plan,
            stats: Default::default(),
        },
        output_names: names.iter().map(|&s| String::from(s)).collect(),
        output_schema: schema,
        param_names: Vec::new(),
    }
}

fn run_forced_grace_plan(eng: &QueryEngine, qp: &QueryPlan) -> Vec<Vec<ScalarValue>> {
    let mut drv = ExecState {
        engine: eng,
        plan_ref: qp,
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
}

#[test]
fn explain_and_analyze_render_clean_inner_plan() {
    let src = tbl(
        &[("d", LogicalType::Utf8), ("a", LogicalType::Int64)],
        &[vec![ScalarValue::Utf8("e".into()), ScalarValue::Int64(250)]],
    );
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
    use crate::ir::Instr;

    let rows: Vec<_> = (1..=10)
        .map(|i| vec![ScalarValue::Int64(i), ScalarValue::Int64(i * 10)])
        .collect();
    let eng = QueryEngine::new().with_table(
        "t",
        tbl(
            &[("id", LogicalType::Int64), ("v", LogicalType::Int64)],
            &rows,
        ),
    );
    assert_eq!(
        eng.query_sql_serial("SELECT id FROM t LIMIT 3")
            .unwrap()
            .row_count(),
        3
    );
    assert_eq!(
        eng.query_sql_serial("SELECT COUNT(*) FROM (SELECT * FROM t LIMIT 4) sub")
            .unwrap()
            .rows()[0][0],
        ScalarValue::Int64(4)
    );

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
    let sc = mk_scan(
        &mut plan,
        "t",
        vec![LogicalType::Int64; 2],
        &["id", "v"],
        None,
        Some(3),
    );
    let vm = plan.add_named_node(
        EvalDialect::Jq2vl,
        PlanOp::JqVm {
            input: sc,
            program: prog,
            passthrough_cols: vec![0],
            input_col: 1,
        },
        vec![LogicalType::Int64; 2],
        vec!["id".into(), "v_plus_1".into()],
    );
    plan.set_root(vm);
    assert!(can_lower_to_dag(&plan, vm));
    let qplan = mk_plan(plan, &["id", "v_plus_1"], vec![LogicalType::Int64; 2]);
    let out = execute_plan(&eng, &qplan, &InlineExecutor, &NeverCancel, &NoopClock).unwrap();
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
    let ueng = QueryEngine::new().with_table(
        "u",
        tbl(
            &[("arr", LogicalType::List(Box::new(LogicalType::Int64)))],
            &[vec![big_list]],
        ),
    );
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
            ScalarValue::Int64(n)
        ]
    );
}

#[test]
fn missing_param_multi_df_and_delim_join_dag() {
    let eng = QueryEngine::new()
        .with_table(
            "f",
            tbl(
                &[
                    ("k1", LogicalType::Int64),
                    ("k2", LogicalType::Int64),
                    ("v", LogicalType::Int64),
                ],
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
            ),
        )
        .with_table(
            "d1",
            tbl(
                &[("id", LogicalType::Int64)],
                &[vec![ScalarValue::Int64(1)]],
            ),
        )
        .with_table(
            "d2",
            tbl(
                &[("id", LogicalType::Int64)],
                &[vec![ScalarValue::Int64(20)]],
            ),
        );

    let mp = eng
        .query_sql_serial("SELECT v FROM f WHERE k1 = $target_k")
        .unwrap_err();
    assert_eq!(mp, QueryError::MissingParam("target_k".into()));
    assert!(alloc::format!("{mp}").contains("$target_k"));

    assert_eq!(
        eng.query_sql_serial("SELECT f.v FROM f JOIN d1 ON f.k1 = d1.id JOIN d2 ON f.k2 = d2.id")
            .unwrap()
            .rows(),
        vec![vec![ScalarValue::Int64(300)]]
    );

    let corr_plan = eng
        .compile_sql(
            "SELECT f.v FROM f WHERE f.v > (SELECT AVG(f2.v) FROM f f2 WHERE f2.k1 = f.k1)",
        )
        .unwrap();
    assert!(can_lower_to_dag(
        &corr_plan.optimized.plan,
        corr_plan.optimized.plan.root().unwrap()
    ));
    assert_eq!(
        eng.execute(&corr_plan, &InlineExecutor, &NeverCancel, &NoopClock)
            .unwrap()
            .rows(),
        vec![vec![ScalarValue::Int64(300)]]
    );
}

#[test]
fn grace_join_mark_3vl_and_variant_cross_type_and_no_oom_duplicate() {
    use crate::host::MemSpillIo;
    use crate::ops::query::QueryOptions;

    let spill = Arc::new(MemSpillIo::new(16 << 20));
    let make_eng = |mem_limit: usize| {
        let mut opts = QueryOptions::default();
        opts.engine.memory_limit = mem_limit;
        opts.engine.spill_io = Some(Arc::clone(&spill) as _);
        QueryEngine::new().with_options(opts)
    };
    let run_grace_sql =
        |eng: &QueryEngine, sql: &str| run_forced_grace_plan(eng, &eng.compile_sql(sql).unwrap());

    let s1 = &[("k", LogicalType::Int64)];
    let s2 = &[("a", LogicalType::Int64), ("b", LogicalType::Int64)];
    let eng_m1 = make_eng(64 << 20)
        .with_table(
            "l",
            tbl(s1, &[vec![ScalarValue::Null], vec![ScalarValue::Int64(1)]]),
        )
        .with_table("r", tbl(s1, &[vec![ScalarValue::Int64(42)]]))
        .with_table("e", tbl(s1, &[]));
    assert_eq!(
        run_grace_sql(
            &eng_m1,
            "SELECT k, k IN (SELECT k FROM r) FROM l ORDER BY k NULLS FIRST"
        ),
        vec![
            vec![ScalarValue::Null, ScalarValue::Null],
            vec![ScalarValue::Int64(1), ScalarValue::Bool(false)],
        ]
    );
    assert_eq!(
        run_grace_sql(
            &eng_m1,
            "SELECT k, k IN (SELECT k FROM e) FROM l ORDER BY k NULLS FIRST"
        ),
        vec![
            vec![ScalarValue::Null, ScalarValue::Bool(false)],
            vec![ScalarValue::Int64(1), ScalarValue::Bool(false)],
        ]
    );

    let eng_mk = make_eng(64 << 20)
        .with_table(
            "lm",
            tbl(s2, &[vec![ScalarValue::Int64(1), ScalarValue::Null]]),
        )
        .with_table(
            "rm1",
            tbl(s2, &[vec![ScalarValue::Int64(1), ScalarValue::Int64(2)]]),
        )
        .with_table(
            "rm2",
            tbl(s2, &[vec![ScalarValue::Int64(9), ScalarValue::Int64(2)]]),
        );
    let run_mk = |r_name: &str| {
        let mut plan = PlanArena::new();
        let l_id = mk_scan(
            &mut plan,
            "lm",
            vec![LogicalType::Int64; 2],
            &["a", "b"],
            None,
            None,
        );
        let r_id = mk_scan(
            &mut plan,
            r_name,
            vec![LogicalType::Int64; 2],
            &["a", "b"],
            None,
            None,
        );
        let j = plan.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::HashJoin {
                left: l_id,
                right: r_id,
                spec: JoinSpec::new(JoinKind::Mark, vec![0, 1], vec![0, 1]),
            },
            vec![LogicalType::Int64, LogicalType::Int64, LogicalType::Bool],
            vec!["a".into(), "b".into(), "mark".into()],
        );
        plan.set_root(j);
        run_forced_grace_plan(
            &eng_mk,
            &mk_plan(
                plan,
                &["a", "b", "mark"],
                vec![LogicalType::Int64, LogicalType::Int64, LogicalType::Bool],
            ),
        )
    };
    assert_eq!(
        run_mk("rm1"),
        vec![vec![
            ScalarValue::Int64(1),
            ScalarValue::Null,
            ScalarValue::Null
        ]]
    );
    assert_eq!(
        run_mk("rm2"),
        vec![vec![
            ScalarValue::Int64(1),
            ScalarValue::Null,
            ScalarValue::Bool(false)
        ]]
    );

    let r16: Vec<_> = (1..=16i64).map(|i| vec![ScalarValue::Int64(i)]).collect();
    let eng_v = make_eng(64 << 20)
        .with_table("lv", tbl(&[("k", LogicalType::Int64)], &r16))
        .with_table("rv", tbl(&[("k", LogicalType::Variant)], &r16));
    assert_eq!(
        run_grace_sql(&eng_v, "SELECT COUNT(*) FROM lv JOIN rv ON lv.k = rv.k"),
        vec![vec![ScalarValue::Int64(16)]]
    );

    struct OomOnSecondBatchSink {
        batches_seen: usize,
    }
    impl BatchSink for OomOnSecondBatchSink {
        fn push_batch(&mut self, batch: OwnedBatch) -> Result<(), EngineError> {
            if !batch.is_empty() {
                self.batches_seen += 1;
                if self.batches_seen >= 2 {
                    return Err(EngineError::OutOfMemory);
                }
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
    let eng_oom = make_eng(64 << 20).with_table("tl", two_batch_l).with_table(
        "tr",
        tbl(
            &[("id", LogicalType::Int64)],
            &[vec![ScalarValue::Int64(1)], vec![ScalarValue::Int64(2)]],
        ),
    );
    let qp_oom = eng_oom
        .compile_sql("SELECT tl.id FROM tl JOIN tr ON tl.id = tr.id")
        .unwrap();
    let mut oom_sink = OomOnSecondBatchSink { batches_seen: 0 };
    assert!(matches!(
        eng_oom.execute_into_sink(
            &qp_oom,
            &InlineExecutor,
            &NeverCancel,
            &NoopClock,
            &mut oom_sink
        ),
        Err(QueryError::Engine(EngineError::OutOfMemory))
    ));
    assert_eq!(oom_sink.batches_seen, 2);

    let mut vals_col = ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![0, 42]));
    vals_col.set_absent(0);
    let list_col = ColumnVector::new(
        LogicalType::List(Box::new(LogicalType::Int64)),
        ColumnData::List {
            offsets: vec![0, 0, 2],
            values: Box::new(vals_col),
        },
    );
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
    let _ = unnest
        .execute(Some(VectorBatch::dense(vec![list_col], 2, 0)), &mut out_b)
        .unwrap();
    let out_b = out_b.unwrap();
    assert_eq!(out_b.len(), 3);
    assert!(!out_b.columns[0].is_valid(0) && !out_b.columns[0].is_absent(0));
    assert!(out_b.columns[0].is_absent(1));
    assert_eq!(
        out_b.columns[0].slice_row_typed_scalar(2),
        ScalarValue::Int64(42)
    );
}

#[test]
fn sql_search_builtin_and_scan_hint_text_pushdown() {
    use super::super::sources::{BatchTableSource, TableSource};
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
            p: Option<&[usize]>,
            pr: &[ScanPredicate],
            df: Option<Arc<DynamicFilterSlot>>,
            b: Option<Arc<dyn BudgetAccount>>,
            ex: &dyn Executor,
            c: &dyn CancelToken,
        ) -> Result<Box<dyn DynMorselSource<'static>>, EngineError> {
            self.inner.open_source(p, pr, df, b, ex, c)
        }
        fn open_source_with_hint(
            &self,
            p: Option<&[usize]>,
            pr: &[ScanPredicate],
            df: Option<Arc<DynamicFilterSlot>>,
            b: Option<Arc<dyn BudgetAccount>>,
            hint: &ScanHint,
            ex: &dyn Executor,
            c: &dyn CancelToken,
        ) -> Result<Box<dyn DynMorselSource<'static>>, EngineError> {
            self.captured.with(|v| v.push(hint.clone()));
            self.open_source(p, pr, df, b, ex, c)
        }
    }

    let inner = BatchTableSource::from_rows(
        TableSchema::from_pairs([("id", LogicalType::Int64), ("body", LogicalType::Utf8)]),
        &[
            vec![
                ScalarValue::Int64(1),
                ScalarValue::Utf8("Rust fast storage engine".into()),
            ],
            vec![
                ScalarValue::Int64(2),
                ScalarValue::Utf8("Python slow script".into()),
            ],
            vec![
                ScalarValue::Int64(3),
                ScalarValue::Utf8("RUST engine: Über-fast!".into()),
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
        eng.execute(&plan, &InlineExecutor, &NeverCancel, &NoopClock)
            .unwrap()
            .rows()
            .into_iter()
            .map(|r| match r[0] {
                ScalarValue::Int64(v) => v,
                _ => panic!("expected i64"),
            })
            .collect()
    };

    assert_eq!(
        run_ids("SELECT id FROM docs WHERE search(body, 'rust engine') ORDER BY id"),
        vec![1, 3]
    );
    assert_eq!(
        captured.with(|v| v[0].text_hints.clone()),
        vec![(1, TextSearchHint::FullText("rust engine".into()))]
    );
    assert!(run_ids("SELECT id FROM docs WHERE search(body, '   ')").is_empty());

    assert_eq!(
        run_ids(
            "SELECT id FROM docs WHERE body LIKE '%storage%' AND body ILIKE '%rust%' AND contains(body, 'fast')"
        ),
        vec![1]
    );
    assert_eq!(
        captured.with(|v| v[0].text_hints.clone()),
        vec![
            (
                1,
                TextSearchHint::Like {
                    pattern: "%storage%".into(),
                    case_insensitive: false
                }
            ),
            (
                1,
                TextSearchHint::Like {
                    pattern: "%rust%".into(),
                    case_insensitive: true
                }
            ),
            (1, TextSearchHint::Contains("fast".into())),
        ]
    );

    captured.with(Vec::clear);
    let mut plan = PlanArena::new();
    let sc = mk_scan(
        &mut plan,
        "docs",
        vec![LogicalType::Int64, LogicalType::Utf8],
        &["id", "body"],
        Some(vec![0, 1]),
        None,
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
        vec!["id".into(), "body".into()],
    );
    plan.set_root(filt);
    let qp = mk_plan(
        plan,
        &["id", "body"],
        vec![LogicalType::Int64, LogicalType::Utf8],
    );
    let out = execute_plan(&eng, &qp, &InlineExecutor, &NeverCancel, &NoopClock).unwrap();
    assert_eq!(
        (out.row_count(), &out.rows()[0][0]),
        (1, &ScalarValue::Int64(1))
    );
    assert_eq!(
        captured.with(|v| v[0].text_hints.clone()),
        vec![
            (1, TextSearchHint::Regex("stor.*eng".into())),
            (1, TextSearchHint::Regex("(?i)rust".into())),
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
    let (rg_rows, total_fact) = (n_depts * 3, n_depts * 6);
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

    let (mut fact_batches, mut expected_matched, mut expected_sum_amount) =
        (Vec::new(), 0i64, 0i64);
    for start in (0..total_fact).step_by(BATCH_SIZE) {
        let len = (total_fact - start).min(BATCH_SIZE);
        let (mut depts, mut amts) = (Vec::with_capacity(len), Vec::with_capacity(len));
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

    let dim_n = n_depts / 2 + 3;
    let dim_depts: Vec<_> = (0..dim_n)
        .map(|d| {
            ScalarValue::Utf8(alloc::format!(
                "{}_{d:04}",
                if d < n_depts / 2 { "dept" } else { "extra" }
            ))
        })
        .collect();
    let dim_leads: Vec<_> = (0..dim_n)
        .map(|d| ScalarValue::Utf8(alloc::format!("lead_{}", d % 5)))
        .collect();
    let dim_batch = VectorBatch::dense(
        vec![
            ColumnVector::try_from_scalars(LogicalType::Utf8, &dim_depts).unwrap(),
            ColumnVector::try_from_scalars(LogicalType::Utf8, &dim_leads).unwrap(),
            ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64((0..dim_n).map(|d| (d as i64 + 1) * 100).collect()),
            ),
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
    let sum_col = |rows: &[Vec<ScalarValue>], ci: usize| -> i64 {
        rows.iter()
            .map(|r| match r[ci] {
                ScalarValue::Int64(x) => x,
                ScalarValue::Decimal128 { value, .. } => value as i64,
                ref o => panic!("unexpected sum {o:?}"),
            })
            .sum()
    };

    for (sql, want) in [
        (
            "SELECT COUNT(*) FROM fact i JOIN dim d ON i.dept = d.dept",
            expected_matched,
        ),
        (
            "SELECT COUNT(*) FROM fact i LEFT JOIN dim d ON i.dept = d.dept",
            total_fact as i64,
        ),
        (
            "SELECT COUNT(*) FROM fact i RIGHT JOIN dim d ON i.dept = d.dept",
            expected_matched + 3,
        ),
        (
            "SELECT COUNT(*) FROM fact i FULL JOIN dim d ON i.dept = d.dept",
            total_fact as i64 + 3,
        ),
    ] {
        assert_eq!(
            eng.query_sql_serial(sql).unwrap().rows()[0][0],
            ScalarValue::Int64(want),
            "{sql}"
        );
    }

    let g_left = eng.query_sql_serial("SELECT i.dept, SUM(i.amount), MAX(d.budget) FROM fact i JOIN dim d ON i.dept = d.dept GROUP BY i.dept").unwrap();
    assert_eq!(
        (g_left.row_count(), sum_col(&g_left.rows(), 1)),
        (n_depts / 2, expected_sum_amount)
    );

    let g_right = eng.query_sql_serial("SELECT d.lead, SUM(i.amount) FROM fact i JOIN dim d ON i.dept = d.dept GROUP BY d.lead ORDER BY d.lead").unwrap();
    assert_eq!(
        (g_right.row_count(), sum_col(&g_right.rows(), 1)),
        (5.min(n_depts / 2), expected_sum_amount)
    );

    assert_eq!(
        eng.query_sql_serial("SELECT amount FROM (SELECT i.amount, CASE WHEN d.dept IS NULL THEN 1 / 0 ELSE 1 END AS guard FROM fact i JOIN dim d ON i.dept = d.dept) sub")
            .unwrap()
            .row_count(),
        expected_matched as usize
    );

    let filtered_grp = eng.query_sql_serial("SELECT d.lead, COUNT(*) FROM fact i JOIN dim d ON i.dept = d.dept WHERE i.amount >= 50 GROUP BY d.lead ORDER BY d.lead").unwrap();
    let expected_filtered = (0..total_fact)
        .filter(|&i| i % 19 != 0 && ((i / 2) % n_depts) < n_depts / 2 && (i % 100) >= 50)
        .count() as i64;
    assert_eq!(sum_col(&filtered_grp.rows(), 1), expected_filtered);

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

    if !cfg!(miri) {
        let mut spill_opts = crate::ops::query::QueryOptions::default();
        spill_opts.engine.memory_limit = 256 * 1024;
        spill_opts.engine.spill_io = Some(Arc::new(crate::host::MemSpillIo::new(64 << 20)));
        let spill_eng = QueryEngine::new()
            .with_options(spill_opts)
            .with_table("fact", Arc::clone(&fact_src))
            .with_table("dim", Arc::clone(&dim_src));
        let sorted = spill_eng
            .query_sql_serial("SELECT i.dept, d.lead, i.amount FROM fact i JOIN dim d ON i.dept = d.dept ORDER BY i.amount DESC, i.dept ASC")
            .unwrap();
        assert_eq!(sorted.row_count(), expected_matched as usize);
        assert!(
            sorted
                .profile
                .ops
                .iter()
                .map(|o| o.spilled_bytes)
                .sum::<u64>()
                > 0
        );
        for pair in sorted.rows().windows(2) {
            let (ScalarValue::Int64(a0), ScalarValue::Int64(a1)) = (&pair[0][2], &pair[1][2])
            else {
                panic!()
            };
            assert!(a0 >= a1);
            if a0 == a1 {
                let (ScalarValue::Utf8(d0), ScalarValue::Utf8(d1)) = (&pair[0][0], &pair[1][0])
                else {
                    panic!()
                };
                assert!(d0 <= d1);
            }
        }
    }

    #[cfg(feature = "std")]
    if !cfg!(miri) {
        let exec = crate::host::ThreadPoolExecutor::new(4);
        let par = eng
            .query_sql(
                "SELECT d.lead, SUM(i.amount) FROM fact i JOIN dim d ON i.dept = d.dept GROUP BY d.lead ORDER BY d.lead",
                &exec,
                &NeverCancel,
                &NoopClock,
            )
            .unwrap();
        assert_eq!(par.rows(), g_right.rows());
    }
}

#[test]
fn inlj_swapped_fallback_swaps_output_live_bitmaps() {
    use super::super::sources::{BatchTableSource, RowLookup, TableSource};
    use crate::model::columnar::TableStats;

    struct UnderEstSource {
        inner: BatchTableSource,
        hint_rows: usize,
        stats: Option<TableStats>,
    }
    impl RowLookup for UnderEstSource {
        fn lookup_rows(
            &self,
            _: usize,
            _: &ScalarValue,
            _: Option<&[usize]>,
            _: &dyn CancelToken,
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
            p: Option<&[usize]>,
            pr: &[crate::model::columnar::ScanPredicate],
            df: Option<Arc<DynamicFilterSlot>>,
            b: Option<Arc<dyn BudgetAccount>>,
            ex: &dyn Executor,
            c: &dyn CancelToken,
        ) -> Result<Box<dyn DynMorselSource<'static>>, EngineError> {
            self.inner.open_source(p, pr, df, b, ex, c)
        }
    }

    let mk_src =
        |col2: &str, lo: i64, hi: i64, off: i64, hint: usize, stats: Option<TableStats>| {
            let len = (hi - lo + 1) as usize;
            Arc::new(UnderEstSource {
                inner: BatchTableSource::new(
                    TableSchema::from_pairs([
                        ("k", LogicalType::Int64),
                        (col2, LogicalType::Int64),
                    ]),
                    vec![make_batch(
                        vec![
                            ColumnVector::new(
                                LogicalType::Int64,
                                ColumnData::FlatI64((lo..=hi).collect()),
                            ),
                            ColumnVector::new(
                                LogicalType::Int64,
                                ColumnData::FlatI64((lo + off..=hi + off).collect()),
                            ),
                        ],
                        len,
                    )],
                ),
                hint_rows: hint,
                stats,
            })
        };
    let eng = QueryEngine::new()
        .with_table("drv", mk_src("lp", 1, 10, 100, 1, None))
        .with_table(
            "idx",
            mk_src(
                "rp",
                1,
                20,
                200,
                20,
                Some(TableStats {
                    row_count: 20,
                    sorted_prefix: vec![0],
                    ..TableStats::default()
                }),
            ),
        );

    let mut plan = PlanArena::new();
    let l_scan = mk_scan(
        &mut plan,
        "drv",
        vec![LogicalType::Int64; 2],
        &["k", "lp"],
        None,
        None,
    );
    let r_scan = mk_scan(
        &mut plan,
        "idx",
        vec![LogicalType::Int64; 2],
        &["k", "rp"],
        None,
        None,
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
        vec!["lk".into(), "lp".into(), "rk".into(), "rp".into()],
    );
    plan.set_root(join);
    let qp = mk_plan(plan, &["lk", "lp", "rk", "rp"], vec![LogicalType::Int64; 4]);
    let mut rows = eng
        .execute(&qp, &InlineExecutor, &NeverCancel, &NoopClock)
        .unwrap()
        .rows();
    rows.sort_by_key(|r| match r[2] {
        ScalarValue::Int64(v) => v,
        _ => panic!(),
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
                ScalarValue::Null
            ]
        );
    }
}

#[test]
fn unnest_generic_caches_variant_array_across_have_more_output_batches() {
    let n = BATCH_SIZE * 2 + 17;
    let arr = ScalarValue::List((0..n).map(|i| ScalarValue::Int64(i as i64)).collect());
    let var_col = ColumnVector::try_from_scalars(LogicalType::Variant, &[arr]).unwrap();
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
    let (mut input, mut collected, mut batch_count) = (
        Some(VectorBatch::dense(vec![var_col], 1, 0)),
        Vec::new(),
        0usize,
    );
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
    assert_eq!((batch_count, collected.len()), (3, n));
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
