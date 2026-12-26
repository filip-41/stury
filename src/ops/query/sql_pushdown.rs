//! SQL cross-boundary pushdown wiring (`~jq`/`~jsonpath` and Parquet/`.sty` `Variant` hints).

use alloc::string::String;

use crate::engine::opt::OptStats;
use crate::ir::PlanArena;

pub(super) fn apply(plan: &mut PlanArena, stats: &mut OptStats) {
    let cb = plan.optimize_cross_boundary();
    stats.predicates_pushed += cb.embed_predicates_pushed + cb.variant_predicates_pushed;
    stats.scans_pruned += cb.embed_scans_pruned;
}

pub(super) fn explain_section(plan: &PlanArena) -> String {
    let h = plan.format_scan_hints();
    if h.is_empty() {
        String::new()
    } else {
        alloc::format!("\n== Cross-Boundary Pushdown ==\n{h}")
    }
}

#[cfg(test)]
mod tests {
    use alloc::sync::Arc;
    use alloc::vec;
    use alloc::vec::Vec;

    use crate::ir::PlanOp;
    use crate::lang::sql::TableSchema;
    use crate::model::columnar::{ColumnData, ColumnVector, LogicalType, ScalarValue, VectorBatch};
    use crate::ops::query::{BatchTableSource, QueryEngine};

    fn sample_users_source() -> Arc<BatchTableSource> {
        let schema = TableSchema::from_pairs([
            ("a", LogicalType::Int64),
            ("b", LogicalType::Int64),
            ("c", LogicalType::Utf8),
            ("d", LogicalType::Utf8),
        ]);
        let batch = VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![5, 15, 25])),
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2, 3])),
                ColumnVector::try_from_scalars(
                    LogicalType::Utf8,
                    &[
                        ScalarValue::Utf8("x".into()),
                        ScalarValue::Utf8("y".into()),
                        ScalarValue::Utf8("z".into()),
                    ],
                )
                .unwrap(),
                ColumnVector::try_from_scalars(
                    LogicalType::Utf8,
                    &[
                        ScalarValue::Utf8("p".into()),
                        ScalarValue::Utf8("q".into()),
                        ScalarValue::Utf8("r".into()),
                    ],
                )
                .unwrap(),
            ],
            3,
            0,
        );
        Arc::new(BatchTableSource::new(schema, vec![batch]))
    }

    #[test]
    fn sql_compile_and_exec_cross_jq_embed_pushdown_and_explain() {
        let eng = QueryEngine::new().with_table("t", sample_users_source());
        let sql = "SELECT value.a, value.b FROM ~jq(SELECT * FROM t){.} WHERE value.a > 10";
        let plan = eng.compile_sql(sql).unwrap();

        let explain = plan.format_explain();
        assert!(
            explain.contains("pushed_preds=[a > 10]"),
            "explain missing pushed_preds:\n{explain}"
        );
        assert!(
            explain.contains("proj=[a, b]"),
            "explain missing pruned projection:\n{explain}"
        );
        assert!(
            explain.contains("== Cross-Boundary Pushdown =="),
            "explain missing cross-boundary section:\n{explain}"
        );

        let res = eng.query_sql_serial(sql).unwrap();
        assert_eq!(res.row_count(), 2);
        let rows = res.rows();
        assert_eq!(rows[0], vec![ScalarValue::Int64(15), ScalarValue::Int64(2)]);
        assert_eq!(rows[1], vec![ScalarValue::Int64(25), ScalarValue::Int64(3)]);

        // Empty-after-pushdown still produces 0 rows (not a bogus synthetic NULL row).
        let empty = eng
            .query_sql_serial("SELECT value.a FROM ~jq(SELECT * FROM t){.} WHERE value.a > 1000")
            .unwrap();
        assert_eq!(empty.row_count(), 0);
    }

    #[test]
    fn sql_impure_jq_embed_does_not_push_or_alter_semantics() {
        let eng = QueryEngine::new().with_table("t", sample_users_source());
        let sql = "SELECT value FROM ~jq(SELECT * FROM t){.a + 1} WHERE value > 20";
        let plan = eng.compile_sql(sql).unwrap();
        let has_pushed = plan.optimized.plan.nodes().iter().any(|n| match &n.op {
            PlanOp::Scan {
                pushed_predicates,
                projection,
                ..
            } => !pushed_predicates.is_empty() || projection.is_some(),
            _ => false,
        });
        assert!(
            !has_pushed,
            "impure/computed embed must not push predicates"
        );
        let res = eng.query_sql_serial(sql).unwrap();
        assert_eq!(res.row_count(), 1);
        assert_eq!(res.rows()[0][0], ScalarValue::Int64(26));
    }

    #[test]
    fn sql_variant_subpath_pushdown_surfaces_in_explain_for_parquet_and_sty() {
        let schema = TableSchema::from_pairs([
            ("id", LogicalType::Int64),
            ("payload", LogicalType::Variant),
        ]);
        let eng = QueryEngine::new()
            .with_table(
                "events_parquet",
                Arc::new(BatchTableSource::new(schema.clone(), Vec::new())),
            )
            .with_table(
                "events_sty",
                Arc::new(BatchTableSource::new(schema, Vec::new())),
            );
        for tbl in ["events_parquet", "events_sty"] {
            let sql =
                alloc::format!("SELECT payload.user.name FROM {tbl} WHERE payload.price > 500");
            let plan = eng.compile_sql(&sql).unwrap();
            let explain = plan.format_explain();
            assert!(
                explain.contains("variant_paths=[payload.price, payload.user.name]"),
                "missing variant_paths for {tbl}:\n{explain}"
            );
            assert!(
                explain.contains("path_preds=[payload.price > 500]"),
                "missing path_preds for {tbl}:\n{explain}"
            );
        }
    }
}
