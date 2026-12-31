//! Shared SQL test engine, table builder, EXPLAIN, and table-driven assertion helpers.

#![allow(dead_code, unused_imports)]

use std::sync::Arc;

pub use crate::common::columnar::{bval, dec38, fval, i32v, int, nil, txt};
use stury::lang::sql::TableSchema;
use stury::model::columnar::{LogicalType, ScalarValue};
use stury::ops::query::{BatchTableSource, QueryEngine};

pub fn mk_table<I, S>(cols: I, rows: &[Vec<ScalarValue>]) -> BatchTableSource
where
    I: IntoIterator<Item = (S, LogicalType)>,
    S: Into<String>,
{
    BatchTableSource::from_rows(TableSchema::from_pairs(cols), rows).unwrap()
}

pub fn engine_one<I, S>(name: &str, cols: I, rows: &[Vec<ScalarValue>]) -> QueryEngine
where
    I: IntoIterator<Item = (S, LogicalType)>,
    S: Into<String>,
{
    QueryEngine::new().with_table(name, Arc::new(mk_table(cols, rows)))
}

pub fn engine_primary<I, S>(cols: I, rows: &[Vec<ScalarValue>]) -> QueryEngine
where
    I: IntoIterator<Item = (S, LogicalType)>,
    S: Into<String>,
{
    QueryEngine::new().with_primary(Arc::new(mk_table(cols, rows)))
}

pub fn engine_with(tables: Vec<(&str, TableSchema, Vec<Vec<ScalarValue>>)>) -> QueryEngine {
    let mut eng = QueryEngine::new();
    for (name, schema, rows) in tables {
        eng = eng.with_table(
            name,
            Arc::new(BatchTableSource::from_rows(schema, &rows).unwrap()),
        );
    }
    eng
}

#[track_caller]
pub fn assert_rows(eng: &QueryEngine, sql: &str, expected: &[Vec<ScalarValue>]) {
    let res = eng
        .query_sql_serial(sql)
        .unwrap_or_else(|e| panic!("SQL failed: {sql}\nerror: {e}"));
    assert_eq!(res.rows(), expected, "SQL: {sql}");
}

#[track_caller]
pub fn assert_sql_cases(eng: &QueryEngine, cases: &[(&str, Vec<Vec<ScalarValue>>)]) {
    for (sql, expected) in cases {
        assert_rows(eng, sql, expected);
    }
}

#[track_caller]
pub fn assert_compile_err_all(eng: &QueryEngine, queries: &[&str]) {
    for &sql in queries {
        assert!(
            eng.compile_sql(sql).is_err(),
            "expected compile error for: {sql}"
        );
    }
}

#[track_caller]
pub fn assert_exec_err_all(eng: &QueryEngine, queries: &[&str]) {
    for &sql in queries {
        assert!(
            eng.query_sql_serial(sql).is_err(),
            "expected execution error for: {sql}"
        );
    }
}

pub fn explain(eng: &QueryEngine, sql: &str) -> String {
    let res = eng
        .query_sql_serial(&format!("EXPLAIN {sql}"))
        .expect("EXPLAIN failed");
    match &res.rows()[0][0] {
        ScalarValue::Utf8(s) => s.clone(),
        other => panic!("expected Utf8 explain output, got {other:?}"),
    }
}

pub fn explain_optimized(eng: &QueryEngine, sql: &str) -> String {
    let full = explain(eng, sql);
    full.split("== Optimized Physical Plan ==")
        .nth(1)
        .unwrap_or(&full)
        .to_string()
}
