//! Pure `no_std + alloc` analytical SQL compiler targeting the dialect-neutral
//! [`crate::ir::PlanArena`] + [`crate::ir::ExprArena`] IR (zero `engine`, `formats`, or `host`
//! dependencies).

#![forbid(unsafe_code)]

#[cfg(feature = "query-core")]
mod ast;
#[cfg(feature = "query-core")]
mod bind;
#[cfg(feature = "query-core")]
pub(crate) mod glob_extract;
pub(crate) mod lex;
#[cfg(feature = "query-core")]
mod parse;

use alloc::string::String;
use core::fmt;

use crate::lang::CompileErrorKind;

/// Detailed SQL compilation error carrying byte offset, category, and human-readable message.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SqlError {
    /// Zero-based byte offset in the SQL source text.
    pub offset: usize,
    /// Classification (`Syntax`, `Semantic`, `Depth`).
    pub kind: CompileErrorKind,
    /// Human-readable diagnostic message.
    pub message: String,
}

impl SqlError {
    /// Constructs a new [`SqlError`].
    #[inline]
    #[must_use]
    pub fn new(offset: usize, kind: CompileErrorKind, message: impl Into<String>) -> Self {
        Self {
            offset,
            kind,
            message: message.into(),
        }
    }
}

impl fmt::Display for SqlError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let kind = match self.kind {
            CompileErrorKind::Syntax => "syntax",
            CompileErrorKind::Semantic => "semantic",
            CompileErrorKind::Depth => "depth",
        };
        write!(
            f,
            "SQL {kind} error at byte {}: {}",
            self.offset, self.message
        )
    }
}

impl core::error::Error for SqlError {}

#[cfg(feature = "query-core")]
mod query_api {
    use alloc::collections::BTreeMap;
    use alloc::string::String;
    use alloc::vec::Vec;

    use crate::ir::{EvalDialect, PlanArena};
    use crate::lang::DEFAULT_MAX_QUERY_DEPTH;
    use crate::model::columnar::LogicalType;

    use super::{SqlError, bind, lex, parse};

    /// Hard stack-safety ceiling enforced on [`SqlOptions::max_depth`] for parsing, binding, and
    /// CTE/plan chain depth.
    pub const MAX_SQL_DEPTH: usize = 256;

    /// Stack-safety ceiling on nested SQL statement/subquery recursion (`SELECT ... (SELECT ...)`).
    pub(crate) const MAX_SQL_STMT_DEPTH: usize = 24;

    /// Options controlling SQL parsing, resolution, and diagnostics.
    #[derive(Debug, Clone, PartialEq, Eq)]
    pub struct SqlOptions {
        /// When `true`, unresolved column references evaluate to `NULL` instead of returning a
        /// strict missing-column error (corresponds to CLI `--null-missing-columns`).
        pub null_missing_columns: bool,
        /// When `true`, comparing or performing arithmetic between a statically known `Utf8` column/
        /// literal and a numeric column/literal raises a loud semantic type error advising explicit
        /// `CAST`.
        pub strict_string_number_cmp: bool,
        /// Maximum AST/subquery nesting depth.
        pub max_depth: usize,
        /// Target evaluation dialect attached to generated plan nodes (defaults to
        /// [`EvalDialect::Sql3vl`]).
        pub dialect: EvalDialect,
    }

    impl Default for SqlOptions {
        #[inline]
        fn default() -> Self {
            Self {
                null_missing_columns: false,
                strict_string_number_cmp: true,
                max_depth: DEFAULT_MAX_QUERY_DEPTH,
                dialect: EvalDialect::Sql3vl,
            }
        }
    }

    /// Column definition inside a [`TableSchema`].
    #[derive(Debug, Clone, PartialEq, Eq)]
    pub struct ColumnDef {
        /// Column name.
        pub name: String,
        /// Logical columnar type.
        pub logical_type: LogicalType,
    }

    impl ColumnDef {
        /// Creates a new [`ColumnDef`].
        #[inline]
        #[must_use]
        pub fn new(name: impl Into<String>, logical_type: LogicalType) -> Self {
            Self {
                name: name.into(),
                logical_type,
            }
        }
    }

    /// Named table schema registered in a [`SqlCatalog`].
    #[derive(Debug, Clone, Default, PartialEq, Eq)]
    pub struct TableSchema {
        /// Ordered column definitions.
        pub columns: Vec<ColumnDef>,
    }

    impl TableSchema {
        /// Creates a [`TableSchema`] from `(name, LogicalType)` pairs.
        #[must_use]
        pub fn from_pairs<I, S>(iter: I) -> Self
        where
            I: IntoIterator<Item = (S, LogicalType)>,
            S: Into<String>,
        {
            Self {
                columns: iter
                    .into_iter()
                    .map(|(n, ty)| ColumnDef::new(n, ty))
                    .collect(),
            }
        }

        /// Returns column names in schema order.
        #[must_use]
        pub fn column_names(&self) -> Vec<String> {
            self.columns.iter().map(|c| c.name.clone()).collect()
        }
    }

    /// Pure metadata catalog mapping relation names and the default primary input (`input` / `_` /
    /// `$` / `self`) to their [`TableSchema`].
    #[derive(Debug, Clone, Default)]
    pub struct SqlCatalog {
        primary: Option<TableSchema>,
        tables: BTreeMap<String, TableSchema>,
    }

    impl SqlCatalog {
        /// Creates an empty [`SqlCatalog`].
        #[must_use]
        pub const fn new() -> Self {
            Self {
                primary: None,
                tables: BTreeMap::new(),
            }
        }

        /// Registers the primary input relation (addressed as `input`, `_`, `$`, or `self`).
        pub fn with_primary(mut self, schema: TableSchema) -> Self {
            self.primary = Some(schema);
            self
        }

        /// Registers a named table or `--with` binding (matched case-insensitively).
        pub fn with_table(mut self, name: impl Into<String>, schema: TableSchema) -> Self {
            self.add_table(name, schema);
            self
        }

        /// Registers a named table in place.
        pub fn add_table(&mut self, name: impl Into<String>, schema: TableSchema) {
            self.tables.insert(name.into().to_ascii_lowercase(), schema);
        }

        /// Resolves a table name (or primary input placeholder) to its [`TableSchema`].
        #[must_use]
        pub fn resolve_table(&self, name: &str) -> Option<&TableSchema> {
            if is_primary_placeholder(name) {
                return self.primary.as_ref().or_else(|| self.tables.get("input"));
            }
            self.tables.get(&name.to_ascii_lowercase())
        }

        /// Returns `true` when a primary input relation (`_` / `input`) is registered.
        #[inline]
        #[must_use]
        pub(crate) fn has_primary(&self) -> bool {
            self.primary.is_some() || self.tables.contains_key("input")
        }

        /// Iterates registered named table identifiers in deterministic order.
        #[inline]
        pub(crate) fn table_names(&self) -> impl Iterator<Item = &str> {
            self.tables.keys().map(String::as_str)
        }
    }

    /// Returns `true` when `name` is one of the primary input placeholders (`_`, `$`, `input`, `self`).
    #[inline]
    #[must_use]
    pub(crate) fn is_primary_placeholder(name: &str) -> bool {
        name == "_"
            || name == "$"
            || name.eq_ignore_ascii_case("input")
            || name.eq_ignore_ascii_case("self")
    }

    /// Output of compiling a SQL query string into the dialect-neutral [`PlanArena`].
    #[derive(Debug, Clone)]
    pub struct CompiledSql {
        /// Logical query plan DAG paired with its companion [`crate::ir::ExprArena`].
        pub plan: PlanArena,
        /// Ordered output column names.
        pub output_names: Vec<String>,
        /// Ordered output logical types.
        pub output_schema: Vec<LogicalType>,
        /// Distinct `$param` parameter names referenced by the query.
        pub param_names: Vec<String>,
    }

    /// Compiles `query` against `catalog` using default [`SqlOptions`].
    pub fn compile_sql(query: &str, catalog: &SqlCatalog) -> Result<CompiledSql, SqlError> {
        compile_sql_with_options(query, catalog, &SqlOptions::default())
    }

    /// Compiles `query` against `catalog` using explicit `options`.
    pub fn compile_sql_with_options(
        query: &str,
        catalog: &SqlCatalog,
        options: &SqlOptions,
    ) -> Result<CompiledSql, SqlError> {
        let max_depth = options.max_depth.min(MAX_SQL_DEPTH);
        let tokens = lex::tokenize_with_depth(query, max_depth)?;
        let stmt = parse::parse_statement(&tokens, max_depth)?;
        bind::bind_statement(&stmt, catalog, options)
    }
}

#[cfg(feature = "query-core")]
pub use query_api::{
    ColumnDef, CompiledSql, MAX_SQL_DEPTH, SqlCatalog, SqlOptions, TableSchema, compile_sql,
    compile_sql_with_options,
};
#[cfg(feature = "query-core")]
#[allow(unused_imports)]
pub(crate) use query_api::{MAX_SQL_STMT_DEPTH, is_primary_placeholder};

#[cfg(all(test, feature = "query-core"))]
mod tests {
    use super::*;
    use crate::ir::PlanOp;
    use crate::model::columnar::LogicalType;
    use alloc::format;
    use alloc::vec;
    use alloc::vec::Vec;

    #[test]
    fn sql_error_display_uses_lowercase_kind() {
        let err = SqlError::new(7, CompileErrorKind::Semantic, "unknown column `x`");
        assert_eq!(
            format!("{err}"),
            "SQL semantic error at byte 7: unknown column `x`"
        );
        let syn = SqlError::new(0, CompileErrorKind::Syntax, "expected SELECT");
        assert_eq!(
            format!("{syn}"),
            "SQL syntax error at byte 0: expected SELECT"
        );
        let dep = SqlError::new(42, CompileErrorKind::Depth, "too deep");
        assert_eq!(format!("{dep}"), "SQL depth error at byte 42: too deep");
    }

    #[test]
    fn sql_did_you_mean_and_wide_available_truncation() {
        let cols: Vec<(String, LogicalType)> = (0..15)
            .map(|i| (format!("col_{i}"), LogicalType::Int64))
            .chain(core::iter::once((
                String::from("user_id"),
                LogicalType::Int64,
            )))
            .collect();
        let cat = SqlCatalog::new()
            .with_primary(TableSchema::from_pairs(cols))
            .with_table(
                "users",
                TableSchema::from_pairs([("id", LogicalType::Int64)]),
            );

        let col_err = compile_sql("SELECT usre_id FROM _", &cat).unwrap_err();
        assert!(
            col_err.message.contains("did you mean 'user_id'?"),
            "got: {}",
            col_err.message
        );
        assert!(
            col_err.message.contains("(+4 more)"),
            "expected truncation, got: {}",
            col_err.message
        );
        assert!(
            col_err.message.contains("--null-missing-columns"),
            "expected CLI flag spelling, got: {}",
            col_err.message
        );

        let fn_err = compile_sql("SELECT lowre(user_id) FROM _", &cat).unwrap_err();
        assert!(
            fn_err.message.contains("did you mean 'lower'?"),
            "got: {}",
            fn_err.message
        );

        let tbl_err = compile_sql("SELECT id FROM usrs", &cat).unwrap_err();
        assert!(
            tbl_err.message.contains("did you mean 'users'?"),
            "got: {}",
            tbl_err.message
        );

        let prim_err = compile_sql("SELECT id FROM zzzzz", &cat).unwrap_err();
        assert!(
            prim_err.message.contains("'_' or 'input'"),
            "got: {}",
            prim_err.message
        );
    }

    #[test]
    fn sql_order_by_limit_offset_lowers_to_topk_plus_limit() {
        let cat = SqlCatalog::new().with_primary(TableSchema::from_pairs([
            ("id", LogicalType::Int64),
            ("v", LogicalType::Int64),
        ]));
        let c = compile_sql("SELECT id FROM _ ORDER BY v DESC LIMIT 5 OFFSET 10", &cat).unwrap();
        assert!(
            c.plan
                .nodes()
                .iter()
                .any(|n| matches!(n.op, PlanOp::TopK { limit: 15, .. })),
            "expected TopK(15)"
        );
        assert!(
            c.plan.nodes().iter().any(|n| matches!(
                n.op,
                PlanOp::Limit {
                    limit: Some(5),
                    offset: 10,
                    ..
                }
            )),
            "expected Limit(5, offset 10)"
        );
        assert!(
            !c.plan
                .nodes()
                .iter()
                .any(|n| matches!(n.op, PlanOp::Sort { .. })),
            "should not emit full Sort"
        );
    }

    #[test]
    fn sql_multi_ref_cte_emits_with_cte_and_shared_cte_scans() {
        let cat =
            SqlCatalog::new().with_primary(TableSchema::from_pairs([("id", LogicalType::Int64)]));
        let res = compile_sql(
            "WITH c AS (SELECT id FROM _) SELECT a.id FROM c a JOIN c b ON a.id = b.id",
            &cat,
        )
        .unwrap();
        let with_ctes: Vec<_> = res
            .plan
            .nodes()
            .iter()
            .filter_map(|n| match n.op {
                PlanOp::WithCte { cte_id, .. } => Some(cte_id),
                _ => None,
            })
            .collect();
        let shared_scans: Vec<_> = res
            .plan
            .nodes()
            .iter()
            .filter_map(|n| match n.op {
                PlanOp::SharedCteScan { cte_id } => Some(cte_id),
                _ => None,
            })
            .collect();
        assert_eq!(with_ctes.len(), 1);
        assert_eq!(shared_scans, vec![with_ctes[0], with_ctes[0]]);

        let single = compile_sql("WITH c AS (SELECT id FROM _) SELECT id FROM c", &cat).unwrap();
        assert!(
            !single
                .plan
                .nodes()
                .iter()
                .any(|n| matches!(n.op, PlanOp::WithCte { .. } | PlanOp::SharedCteScan { .. }))
        );

        let emb_ok = compile_sql("SELECT ~jq(id){.} FROM _", &cat);
        assert!(
            emb_ok.is_ok(),
            "expected per-row SQL embed target to compile: {emb_ok:?}"
        );
        let empty_emb = compile_sql("SELECT ~jq(){.} FROM _", &cat).unwrap_err();
        assert_eq!(empty_emb.kind, CompileErrorKind::Syntax);
    }

    #[test]
    fn sql_audit_regressions_null_missing_paths_depth_pivot_window_types_and_validators() {
        use crate::ir::ExprNode;

        // 1. `--null-missing-columns` preserves 2-part `doc.field` and 3-part `t.doc.field` PathGet.
        let cat = SqlCatalog::new().with_primary(TableSchema::from_pairs([
            ("doc", LogicalType::Variant),
            ("x", LogicalType::Int64),
        ]));
        let nopts = SqlOptions {
            null_missing_columns: true,
            ..Default::default()
        };
        for q in ["SELECT doc.a FROM _", "SELECT t.doc.a FROM _ t"] {
            let c = compile_sql_with_options(q, &cat, &nopts).unwrap();
            assert!(
                c.plan
                    .exprs()
                    .nodes()
                    .iter()
                    .any(|n| matches!(n, ExprNode::PathGet(..))),
                "expected PathGet for '{q}' under --null-missing-columns"
            );
        }

        // 2. Embed parsing preserves depth without clamping up to 4.
        let dopts = SqlOptions {
            max_depth: 6,
            ..Default::default()
        };
        let nested_emb =
            "SELECT ~jq(SELECT ~jq(SELECT ~jq(SELECT ~jq(SELECT 1){.}){.}){.}){.} FROM _";
        assert!(compile_sql_with_options(nested_emb, &cat, &dopts).is_err());

        // 3. `PIVOT ... GROUP BY` rejects non-column expressions.
        assert!(
            compile_sql("PIVOT _ ON doc USING count(x) GROUP BY x + 1", &cat).is_err(),
            "non-column PIVOT GROUP BY must fail"
        );

        // 4. Transitive `WINDOW` inheritance works and cyclic `WINDOW` errors cleanly.
        assert!(
            compile_sql(
                "SELECT sum(x) OVER w2 FROM _ WINDOW w1 AS (PARTITION BY doc), w2 AS (w1 ORDER BY x)",
                &cat
            )
            .is_ok()
        );
        assert!(
            compile_sql(
                "SELECT sum(x) OVER w1 FROM _ WINDOW w1 AS (w2), w2 AS (w1)",
                &cat
            )
            .is_err()
        );

        // 5. `VARCHAR(10` missing `)` fails; `DECIMAL(10, -2)` succeeds; `DECIMAL(5, 6)` fails.
        assert!(compile_sql("SELECT CAST(x AS VARCHAR(10) FROM _", &cat).is_err());
        assert!(compile_sql("SELECT CAST(x AS DECIMAL(10, -2)) FROM _", &cat).is_ok());
        assert!(compile_sql("SELECT CAST(x AS DECIMAL(5, 6)) FROM _", &cat).is_err());

        // 6. `approx_quantile` validates q in [0,1] and alpha > 0; numeric `generate_series` rejects strings.
        assert!(compile_sql("SELECT approx_quantile(x, 1.5) FROM _", &cat).is_err());
        assert!(compile_sql("SELECT approx_quantile_rel(x, 0.5, 0) FROM _", &cat).is_err());
        assert!(compile_sql("SELECT * FROM generate_series('a', 'b')", &cat).is_err());

        // 7. `ORDER BY` does not swallow non-missing-column semantic errors.
        assert!(compile_sql("SELECT x FROM _ ORDER BY no_such_func(x)", &cat).is_err());
    }
}
