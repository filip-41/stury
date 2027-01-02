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
    /// Name of an unbound `$param` required during table-function resolution, if any.
    pub missing_param: Option<String>,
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
            missing_param: None,
        }
    }

    /// Constructs a semantic [`SqlError`] for an unbound `$param` required by a table function.
    #[inline]
    #[must_use]
    pub fn missing_param(offset: usize, name: impl Into<String>) -> Self {
        let name = name.into();
        let message = alloc::format!("missing required query parameter '${name}'");
        Self {
            offset,
            kind: CompileErrorKind::Semantic,
            message,
            missing_param: Some(name),
        }
    }
}

impl fmt::Display for SqlError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "SQL {} error at byte {}: {}",
            self.kind.as_str(),
            self.offset,
            self.message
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
        /// When `true`, this is a virtual/hidden metadata column (e.g. `_file`, `_format`):
        /// excluded from `*`, `NATURAL JOIN`, `PIVOT`, `UNPIVOT`, and `DESCRIBE`/`SUMMARIZE`
        /// wildcards, but selectable explicitly by name.
        pub hidden: bool,
    }

    impl ColumnDef {
        /// Creates a new visible [`ColumnDef`].
        #[inline]
        #[must_use]
        pub fn new(name: impl Into<String>, logical_type: LogicalType) -> Self {
            Self {
                name: name.into(),
                logical_type,
                hidden: false,
            }
        }

        /// Creates a new hidden (virtual metadata) [`ColumnDef`].
        #[inline]
        #[must_use]
        pub fn hidden(name: impl Into<String>, logical_type: LogicalType) -> Self {
            Self {
                name: name.into(),
                logical_type,
                hidden: true,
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

    /// Pure metadata catalog mapping relation names and the default primary input (`_`) to their
    /// [`TableSchema`].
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

        /// Registers the primary input relation (addressed as `_`).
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

        /// Resolves a named table directly by ASCII case-insensitive catalog key without treating
        /// the primary input placeholder (`_`) specially.
        #[must_use]
        pub fn resolve_named_table(&self, name: &str) -> Option<&TableSchema> {
            self.tables.get(&name.to_ascii_lowercase())
        }

        /// Returns `true` when a primary input relation (`_`) is registered.
        #[inline]
        #[must_use]
        pub(crate) fn has_primary(&self) -> bool {
            self.primary.is_some() || self.tables.contains_key("input")
        }

        /// Iterates registered named table identifiers in deterministic order (excluding
        /// internal `\0tvf:` table-function entries).
        #[inline]
        pub(crate) fn table_names(&self) -> impl Iterator<Item = &str> {
            self.tables
                .keys()
                .map(String::as_str)
                .filter(|k| !k.starts_with(crate::ir::TVF_KEY_PREFIX))
        }
    }

    /// Returns `true` when `name` is the canonical primary input placeholder (`_`).
    #[inline]
    #[must_use]
    pub(crate) fn is_primary_placeholder(name: &str) -> bool {
        name == "_"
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

    /// Compiles `query` against `catalog` using explicit `options`.
    pub fn compile_sql(
        query: &str,
        catalog: &SqlCatalog,
        options: &SqlOptions,
    ) -> Result<CompiledSql, SqlError> {
        let empty = BTreeMap::new();
        compile_sql_with_options_and_params(query, catalog, options, &empty)
    }

    /// Compiles `query` against `catalog` using explicit `options` and bound `$param` values.
    pub fn compile_sql_with_options_and_params(
        query: &str,
        catalog: &SqlCatalog,
        options: &SqlOptions,
        params: &BTreeMap<String, crate::model::columnar::ScalarValue>,
    ) -> Result<CompiledSql, SqlError> {
        let max_depth = options.max_depth.min(MAX_SQL_DEPTH);
        let tokens = lex::tokenize_with_depth(query, max_depth)?;
        let stmt = parse::parse_statement(&tokens, max_depth)?;
        bind::bind_statement(&stmt, catalog, options, params)
    }
}

#[cfg(feature = "query-core")]
pub use query_api::{
    ColumnDef, CompiledSql, MAX_SQL_DEPTH, SqlCatalog, SqlOptions, TableSchema, compile_sql,
    compile_sql_with_options_and_params,
};
#[cfg(feature = "query-core")]
pub(crate) use query_api::{MAX_SQL_STMT_DEPTH, is_primary_placeholder};

#[cfg(all(test, feature = "query-core"))]
mod tests {
    use super::*;
    use crate::ir::{ExprNode, PlanArena, PlanOp};
    use crate::model::columnar::LogicalType;
    use alloc::format;
    use alloc::vec;
    use alloc::vec::Vec;

    fn has_op(plan: &PlanArena, pred: impl Fn(&PlanOp) -> bool) -> bool {
        plan.nodes().iter().any(|n| pred(&n.op))
    }

    #[test]
    fn sql_error_display_uses_lowercase_kind() {
        use CompileErrorKind as K;
        for (off, kind, lbl, msg) in [
            (7, K::Semantic, "semantic", "unknown column `x`"),
            (0, K::Syntax, "syntax", "expected SELECT"),
            (42, K::Depth, "depth", "too deep"),
        ] {
            assert_eq!(
                format!("{}", SqlError::new(off, kind, msg)),
                format!("SQL {lbl} error at byte {off}: {msg}")
            );
        }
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

        for (q, wants) in [
            (
                "SELECT usre_id FROM _",
                &[
                    "did you mean 'user_id'?",
                    "(+4 more)",
                    "--null-missing-columns",
                ][..],
            ),
            ("SELECT lowre(user_id) FROM _", &["did you mean 'lower'?"]),
            ("SELECT id FROM usrs", &["did you mean 'users'?"]),
            ("SELECT id FROM zzzzz", &["use '_' for the primary input"]),
        ] {
            let msg = compile_sql(q, &cat, &SqlOptions::default())
                .unwrap_err()
                .message;
            for w in wants {
                assert!(msg.contains(w), "{q}: expected {w:?}, got: {msg}");
            }
        }
    }

    #[test]
    fn sql_order_by_limit_offset_lowers_to_topk_plus_limit() {
        let cat = SqlCatalog::new().with_primary(TableSchema::from_pairs([
            ("id", LogicalType::Int64),
            ("v", LogicalType::Int64),
        ]));
        let c = compile_sql(
            "SELECT id FROM _ ORDER BY v DESC LIMIT 5 OFFSET 10",
            &cat,
            &SqlOptions::default(),
        )
        .unwrap();
        assert!(
            has_op(&c.plan, |op| matches!(op, PlanOp::TopK { limit: 15, .. })),
            "expected TopK(15)"
        );
        assert!(
            has_op(&c.plan, |op| matches!(
                op,
                PlanOp::Limit {
                    limit: Some(5),
                    offset: 10,
                    ..
                }
            )),
            "expected Limit(5, offset 10)"
        );
        assert!(
            !has_op(&c.plan, |op| matches!(op, PlanOp::Sort { .. })),
            "should not emit full Sort"
        );
    }

    #[test]
    fn sql_multi_ref_cte_emits_with_cte_and_shared_cte_scans() {
        let cat =
            SqlCatalog::new().with_primary(TableSchema::from_pairs([("id", LogicalType::Int64)]));
        let def = SqlOptions::default();
        let res = compile_sql(
            "WITH c AS (SELECT id FROM _) SELECT a.id FROM c a JOIN c b ON a.id = b.id",
            &cat,
            &def,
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

        let single =
            compile_sql("WITH c AS (SELECT id FROM _) SELECT id FROM c", &cat, &def).unwrap();
        assert!(!has_op(&single.plan, |op| matches!(
            op,
            PlanOp::WithCte { .. } | PlanOp::SharedCteScan { .. }
        )));

        let emb_ok = compile_sql("SELECT ~jq(id){.} FROM _", &cat, &def);
        assert!(
            emb_ok.is_ok(),
            "expected per-row SQL embed target to compile: {emb_ok:?}"
        );
        assert_eq!(
            compile_sql("SELECT ~jq(){.} FROM _", &cat, &def)
                .unwrap_err()
                .kind,
            CompileErrorKind::Syntax
        );
    }

    #[test]
    fn sql_audit_regressions_null_missing_paths_depth_pivot_window_types_and_validators() {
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
            let c = compile_sql(q, &cat, &nopts).unwrap();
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
        assert!(compile_sql(nested_emb, &cat, &dopts).is_err());

        // 3–7. PIVOT GROUP BY, transitive/cyclic WINDOW, CAST types, approx_quantile,
        //      generate_series, and ORDER BY semantic error propagation.
        for (q, want_ok) in [
            ("PIVOT _ ON doc USING count(x) GROUP BY x + 1", false),
            (
                "SELECT sum(x) OVER w2 FROM _ WINDOW w1 AS (PARTITION BY doc), w2 AS (w1 ORDER BY x)",
                true,
            ),
            (
                "SELECT sum(x) OVER w1 FROM _ WINDOW w1 AS (w2), w2 AS (w1)",
                false,
            ),
            ("SELECT CAST(x AS VARCHAR(10) FROM _", false),
            ("SELECT CAST(x AS DECIMAL(10, -2)) FROM _", true),
            ("SELECT CAST(x AS DECIMAL(5, 6)) FROM _", false),
            ("SELECT approx_quantile(x, 1.5) FROM _", false),
            ("SELECT approx_quantile_rel(x, 0.5, 0) FROM _", false),
            ("SELECT * FROM generate_series('a', 'b')", false),
            ("SELECT x FROM _ ORDER BY no_such_func(x)", false),
        ] {
            assert_eq!(
                compile_sql(q, &cat, &SqlOptions::default()).is_ok(),
                want_ok,
                "{q}"
            );
        }
    }

    fn schema_with_hidden_meta(cols: &[(&str, LogicalType)]) -> TableSchema {
        let mut defs: Vec<ColumnDef> = cols
            .iter()
            .map(|(n, ty)| ColumnDef::new(*n, ty.clone()))
            .collect();
        defs.push(ColumnDef::hidden("_file", LogicalType::Utf8));
        defs.push(ColumnDef::hidden("_format", LogicalType::Utf8));
        TableSchema { columns: defs }
    }

    #[test]
    fn sql_table_func_parsing_params_case_sensitivity_and_diagnostics() {
        use crate::ir::{ScanSourceId, canonical_tvf_key};
        use crate::model::columnar::ScalarValue;
        use alloc::collections::BTreeMap;

        let csv_key = canonical_tvf_key(
            "read_csv",
            &[ScalarValue::Utf8(String::from("a.csv"))],
            &[(String::from("header"), ScalarValue::Bool(true))],
        );
        let sheet_upper_key = canonical_tvf_key(
            "read_sheet",
            &[ScalarValue::Utf8(String::from("b.xlsx"))],
            &[(
                String::from("sheet"),
                ScalarValue::Utf8(String::from("Sales")),
            )],
        );
        let sheet_lower_key = canonical_tvf_key(
            "read_sheet",
            &[ScalarValue::Utf8(String::from("b.xlsx"))],
            &[(
                String::from("sheet"),
                ScalarValue::Utf8(String::from("sales")),
            )],
        );
        let list_key = canonical_tvf_key(
            "read_csv",
            &[ScalarValue::List(vec![
                ScalarValue::Utf8(String::from("a.csv")),
                ScalarValue::Utf8(String::from("b.csv")),
            ])],
            &[],
        );

        let cat = SqlCatalog::new()
            .with_table(
                csv_key.clone(),
                schema_with_hidden_meta(&[("id", LogicalType::Int64), ("val", LogicalType::Utf8)]),
            )
            .with_table(
                sheet_upper_key.clone(),
                TableSchema::from_pairs([("upper_col", LogicalType::Int64)]),
            )
            .with_table(
                sheet_lower_key.clone(),
                TableSchema::from_pairs([("lower_col", LogicalType::Int64)]),
            )
            .with_table(
                list_key.clone(),
                TableSchema::from_pairs([("id", LogicalType::Int64)]),
            )
            .with_table(
                "users",
                TableSchema::from_pairs([("id", LogicalType::Int64)]),
            );

        // `table_names()` never leaks internal `\0tvf:` entries.
        let names: Vec<&str> = cat.table_names().collect();
        assert_eq!(names, vec!["users"]);

        // Both `=` and `=>` work, unaliased TVF has `BoundCol.table = None`, aliased + col_aliases work.
        let c1 = compile_sql(
            "SELECT id, _file FROM read_csv('a.csv', header => true)",
            &cat,
            &SqlOptions::default(),
        )
        .unwrap();
        assert_eq!(c1.output_names, vec!["id", "_file"]);
        assert!(has_op(&c1.plan, |op| matches!(
            op,
            PlanOp::Scan { source: ScanSourceId::Named(k), .. } if k == &csv_key
        )));

        // Unaliased TVF columns are NOT qualified by the function name (`read_csv.id` fails).
        assert!(
            compile_sql(
                "SELECT read_csv.id FROM read_csv('a.csv', header = true)",
                &cat,
                &SqlOptions::default()
            )
            .is_err()
        );

        // Aliased TVF with `col_aliases` renames visible columns and preserves hidden `_file`.
        let c_alias = compile_sql(
            "SELECT r.x, r.y, r._file FROM read_csv('a.csv', header = true) AS r(x, y)",
            &cat,
            &SqlOptions::default(),
        )
        .unwrap();
        assert_eq!(c_alias.output_names, vec!["x", "y", "_file"]);

        // Too many `col_aliases` (counting hidden columns as if visible) fails cleanly.
        assert!(
            compile_sql(
                "SELECT * FROM read_csv('a.csv', header = true) AS r(x, y, z)",
                &cat,
                &SqlOptions::default()
            )
            .is_err()
        );

        // Case-sensitive string arguments (`'Sales'` vs `'sales'`) never collide in `SqlCatalog`.
        let c_up = compile_sql(
            "SELECT * FROM read_sheet('b.xlsx', sheet = 'Sales')",
            &cat,
            &SqlOptions::default(),
        )
        .unwrap();
        let c_lo = compile_sql(
            "SELECT * FROM read_sheet('b.xlsx', sheet = 'sales')",
            &cat,
            &SqlOptions::default(),
        )
        .unwrap();
        assert_eq!(c_up.output_names, vec!["upper_col"]);
        assert_eq!(c_lo.output_names, vec!["lower_col"]);

        // `$param` in scalar & `ListLit` args: unbound returns Semantic `missing_param`; bound compiles.
        let err_missing = compile_sql(
            "SELECT * FROM read_csv($p, header = true)",
            &cat,
            &SqlOptions::default(),
        )
        .unwrap_err();
        assert_eq!(err_missing.kind, CompileErrorKind::Semantic);
        assert_eq!(err_missing.missing_param.as_deref(), Some("p"));

        let err_list_missing = compile_sql(
            "SELECT * FROM read_csv([$p1, $p2])",
            &cat,
            &SqlOptions::default(),
        )
        .unwrap_err();
        assert_eq!(err_list_missing.kind, CompileErrorKind::Semantic);
        assert_eq!(err_list_missing.missing_param.as_deref(), Some("p1"));

        let mut params = BTreeMap::new();
        params.insert(String::from("p1"), ScalarValue::Utf8(String::from("a.csv")));
        params.insert(String::from("p2"), ScalarValue::Utf8(String::from("b.csv")));
        let c_param = compile_sql_with_options_and_params(
            "SELECT * FROM read_csv([$p1, $p2])",
            &cat,
            &SqlOptions::default(),
            &params,
        )
        .unwrap();
        assert_eq!(c_param.output_names, vec!["id"]);
        assert_eq!(c_param.param_names, vec!["p1", "p2"]);

        // Syntax & semantic rejections:
        // 1. `==` is NOT parsed as named argument.
        let e_eq2 = compile_sql(
            "SELECT * FROM read_csv('a.csv', header == true)",
            &cat,
            &SqlOptions::default(),
        )
        .unwrap_err();
        assert_eq!(e_eq2.kind, CompileErrorKind::Semantic);
        // 2. Positional arg after named arg rejected at parse time.
        let e_pos = compile_sql(
            "SELECT * FROM read_csv('a.csv', header = true, 'b.csv')",
            &cat,
            &SqlOptions::default(),
        )
        .unwrap_err();
        assert_eq!(e_pos.kind, CompileErrorKind::Syntax);
        // 3. `LATERAL read_yaml(...)` rejected cleanly.
        let e_lat = compile_sql(
            "SELECT * FROM users, LATERAL read_yaml('a.yaml')",
            &cat,
            &SqlOptions::default(),
        )
        .unwrap_err();
        assert_eq!(e_lat.kind, CompileErrorKind::Syntax);
        // 4. Qualified table function `schema.read_csv(...)` rejected cleanly.
        let e_qual = compile_sql(
            "SELECT * FROM s.read_csv('a.csv')",
            &cat,
            &SqlOptions::default(),
        )
        .unwrap_err();
        assert_eq!(e_qual.kind, CompileErrorKind::Syntax);
        assert!(e_qual.message.contains("qualified table functions"));
        // 5. Duplicate named args (case-insensitive) rejected.
        let e_dup = compile_sql(
            "SELECT * FROM read_csv('a.csv', header = true, HEADER = false)",
            &cat,
            &SqlOptions::default(),
        )
        .unwrap_err();
        assert_eq!(e_dup.kind, CompileErrorKind::Semantic);
        assert!(e_dup.message.contains("duplicate named argument"));
        // 6. Unregistered TVF never leaks `\0tvf:`, and typo gets `did you mean`.
        let e_unreg = compile_sql(
            "SELECT * FROM read_yaml('x.yaml')",
            &cat,
            &SqlOptions::default(),
        )
        .unwrap_err();
        assert!(!e_unreg.message.contains('\0'));
        assert!(!e_unreg.message.contains("did you mean"));
        assert!(e_unreg.message.contains("not registered in this catalog"));

        let e_typo = compile_sql(
            "SELECT * FROM read_cvs('a.csv')",
            &cat,
            &SqlOptions::default(),
        )
        .unwrap_err();
        assert!(!e_typo.message.contains('\0'));
        assert!(e_typo.message.contains("did you mean 'read_csv'?"));
    }

    #[test]
    fn sql_hidden_columns_binder_matrix() {
        let t_schema = schema_with_hidden_meta(&[
            ("id", LogicalType::Int64),
            ("name", LogicalType::Utf8),
            ("q1", LogicalType::Int64),
            ("q2", LogicalType::Int64),
        ]);
        let r_schema =
            schema_with_hidden_meta(&[("id", LogicalType::Int64), ("score", LogicalType::Int64)]);
        let vis_file_schema = TableSchema {
            columns: vec![
                ColumnDef::new("id", LogicalType::Int64),
                ColumnDef::new("_file", LogicalType::Utf8),
                ColumnDef::hidden("_format", LogicalType::Utf8),
            ],
        };
        let hidden_only = TableSchema {
            columns: vec![
                ColumnDef::hidden("_file", LogicalType::Utf8),
                ColumnDef::hidden("_format", LogicalType::Utf8),
            ],
        };
        // Hidden columns first (`meta_first = true` layout) for UNPIVOT remap testing.
        let meta_first_schema = TableSchema {
            columns: vec![
                ColumnDef::hidden("_file", LogicalType::Utf8),
                ColumnDef::hidden("_format", LogicalType::Utf8),
                ColumnDef::new("id", LogicalType::Int64),
                ColumnDef::new("q1", LogicalType::Int64),
                ColumnDef::new("q2", LogicalType::Int64),
            ],
        };

        let cat = SqlCatalog::new()
            .with_table("t", t_schema)
            .with_table("r", r_schema)
            .with_table("vf", vis_file_schema)
            .with_table("ho", hidden_only)
            .with_table("mf", meta_first_schema);

        // 1. `SELECT *`, `SELECT t.*`, `EXCLUDE`, `REPLACE`, `RENAME` skip hidden columns.
        assert_eq!(
            compile_sql("SELECT * FROM t", &cat, &SqlOptions::default())
                .unwrap()
                .output_names,
            vec!["id", "name", "q1", "q2"]
        );
        assert_eq!(
            compile_sql("SELECT t.* FROM t", &cat, &SqlOptions::default())
                .unwrap()
                .output_names,
            vec!["id", "name", "q1", "q2"]
        );
        assert_eq!(
            compile_sql("SELECT _file, * FROM t", &cat, &SqlOptions::default())
                .unwrap()
                .output_names,
            vec!["_file", "id", "name", "q1", "q2"]
        );
        assert_eq!(
            compile_sql(
                "SELECT * EXCLUDE (q1, q2) REPLACE (id + 1 AS id) RENAME (name AS nm) FROM t",
                &cat,
                &SqlOptions::default()
            )
            .unwrap()
            .output_names,
            vec!["id", "nm"]
        );

        // 2. Zero visible columns for `*` / `ho.*` errors cleanly; explicit `_file` works.
        assert!(compile_sql("SELECT * FROM ho", &cat, &SqlOptions::default()).is_err());
        assert!(compile_sql("SELECT ho.* FROM ho", &cat, &SqlOptions::default()).is_err());
        assert_eq!(
            compile_sql("SELECT _file FROM ho", &cat, &SqlOptions::default())
                .unwrap()
                .output_names,
            vec!["_file"]
        );

        // 3. `NATURAL JOIN` skips hidden columns on BOTH sides (hidden+hidden, visible+hidden, hidden+visible).
        for q in [
            "SELECT * FROM t NATURAL JOIN r",
            "SELECT * FROM vf NATURAL JOIN r",
            "SELECT * FROM r NATURAL JOIN vf",
        ] {
            let c = compile_sql(q, &cat, &SqlOptions::default()).unwrap();
            let join_node = c
                .plan
                .nodes()
                .iter()
                .find_map(|n| match &n.op {
                    PlanOp::HashJoin { spec, .. } => Some(spec),
                    _ => None,
                })
                .expect("expected HashJoin");
            assert_eq!(
                join_node.left_keys.len(),
                1,
                "{q}: NATURAL JOIN must join ONLY on visible 'id', not hidden '_file'/'_format'"
            );
        }

        // 4. `JOIN ... USING (_file)` is allowed and promotes coalesced `_file` to visible (`hidden = false`).
        let c_using_lr = compile_sql(
            "SELECT * FROM t JOIN r USING (_file)",
            &cat,
            &SqlOptions::default(),
        )
        .unwrap();
        assert_eq!(c_using_lr.output_names[0], "_file");
        let c_using_rl = compile_sql(
            "SELECT * FROM vf JOIN r USING (_file)",
            &cat,
            &SqlOptions::default(),
        )
        .unwrap();
        assert_eq!(c_using_rl.output_names[0], "_file");
        let c_using_rv = compile_sql(
            "SELECT * FROM r JOIN vf USING (_file)",
            &cat,
            &SqlOptions::default(),
        )
        .unwrap();
        assert_eq!(c_using_rv.output_names[0], "_file");

        // 5. Two-pass visible-first `Scope::find_col` for BOTH unqualified and qualified lookups.
        let c_alias_shadow = compile_sql(
            "SELECT _file, a._file FROM t AS a(_file, name, q1, q2)",
            &cat,
            &SqlOptions::default(),
        )
        .unwrap();
        assert_eq!(c_alias_shadow.output_names, vec!["_file", "_file"]);
        assert_eq!(
            c_alias_shadow.output_schema,
            vec![LogicalType::Int64, LogicalType::Int64]
        );
        // Unqualified `_file` across two tables with hidden `_file` is ambiguous; qualified works.
        assert!(
            compile_sql(
                "SELECT _file FROM t JOIN r ON t.id = r.id",
                &cat,
                &SqlOptions::default()
            )
            .unwrap_err()
            .message
            .contains("ambiguous")
        );
        assert!(
            compile_sql(
                "SELECT t._file, r._file FROM t JOIN r ON t.id = r.id",
                &cat,
                &SqlOptions::default()
            )
            .is_ok()
        );
        // Visible `_file` on `vf` takes precedence over hidden `_file` on `r`.
        assert!(
            compile_sql(
                "SELECT _file FROM vf JOIN r ON vf.id = r.id",
                &cat,
                &SqlOptions::default()
            )
            .is_ok()
        );

        // 6. `col_aliases` on `TableFactor::Table` (catalog + CTE) renames only visible cols & bounds check.
        let c_cte = compile_sql(
            "WITH c AS (SELECT id, name FROM t) SELECT x.a, x.b FROM c AS x(a, b)",
            &cat,
            &SqlOptions::default(),
        )
        .unwrap();
        assert_eq!(c_cte.output_names, vec!["a", "b"]);
        assert!(
            compile_sql(
                "SELECT * FROM r AS a(c1, c2, c3)",
                &cat,
                &SqlOptions::default()
            )
            .unwrap_err()
            .message
            .contains("visible column")
        );

        // 7. `expand_select_aliases` checks visible columns only (GROUP BY / HAVING / QUALIFY),
        // binding an `Int64` alias `_format` instead of hidden `Utf8` `_format`.
        let strict_opts = SqlOptions {
            strict_string_number_cmp: true,
            ..Default::default()
        };
        let c_hav = compile_sql(
            "SELECT id + 1 AS _format, COUNT(*) FROM t GROUP BY 1 HAVING _format > 10",
            &cat,
            &strict_opts,
        )
        .unwrap();
        assert_eq!(
            c_hav.output_schema,
            vec![LogicalType::Int64, LogicalType::Int64]
        );
        let c_gb = compile_sql(
            "SELECT id + 1 AS _format, COUNT(*) FROM t GROUP BY _format HAVING _format > 10",
            &cat,
            &strict_opts,
        )
        .unwrap();
        assert_eq!(
            c_gb.output_schema,
            vec![LogicalType::Int64, LogicalType::Int64]
        );
        let c_qual = compile_sql(
            "SELECT id + 1 AS _format FROM t QUALIFY _format > 10",
            &cat,
            &strict_opts,
        )
        .unwrap();
        assert_eq!(c_qual.output_schema, vec![LogicalType::Int64]);

        // 7b. `DISTINCT ON (_format)` prefers a visible SELECT alias over hidden `_format`,
        // while still falling back to hidden `_format` when no alias shadows it.
        let c_don_shadow = compile_sql(
            "SELECT DISTINCT ON (_format) id + 1 AS _format, name FROM t",
            &cat,
            &SqlOptions::default(),
        )
        .unwrap();
        assert_eq!(
            c_don_shadow.output_schema,
            vec![LogicalType::Int64, LogicalType::Utf8]
        );
        let don_win = c_don_shadow
            .plan
            .nodes()
            .iter()
            .find_map(|n| match &n.op {
                PlanOp::Window { spec, .. } => Some(spec.partition_by.clone()),
                _ => None,
            })
            .expect("expected Window for DISTINCT ON");
        assert_eq!(don_win, vec![0]);
        assert!(
            !c_don_shadow.plan.nodes().iter().any(|n| n
                .output_names
                .iter()
                .any(|nm| nm.starts_with("_don_") && nm != "_don_rn")),
            "DISTINCT ON shadowing alias must reuse output col 0 rather than materializing hidden _format"
        );
        let c_don_hidden = compile_sql(
            "SELECT DISTINCT ON (_format) id, name FROM t",
            &cat,
            &SqlOptions::default(),
        )
        .unwrap();
        let don_hidden_win = c_don_hidden
            .plan
            .nodes()
            .iter()
            .find_map(|n| match &n.op {
                PlanOp::Window { spec, .. } => Some(spec.partition_by.clone()),
                _ => None,
            })
            .expect("expected Window for DISTINCT ON");
        assert_eq!(don_hidden_win, vec![2]);
        assert!(
            c_don_hidden
                .plan
                .nodes()
                .iter()
                .any(|n| n.output_names.iter().any(|nm| nm == "_don_2")),
            "DISTINCT ON hidden _format without shadowing alias must materialize _don_2"
        );

        // 8. `resolve_col_ref` hides `_file`/`_format` from `(available: [...])`, but suggests them in `did_you_mean`.
        let e_typo_hid = compile_sql("SELECT _flie FROM r", &cat, &SqlOptions::default())
            .unwrap_err()
            .message;
        assert!(
            e_typo_hid.contains("(available: [id, score]"),
            "hidden cols must not appear in available list: {e_typo_hid}"
        );
        assert!(
            e_typo_hid.contains("did you mean '_file'?"),
            "hidden cols must still be suggested by did_you_mean: {e_typo_hid}"
        );

        // 9. `UNPIVOT` inserts pre-Unpivot Project to drop unused hidden columns and remaps `value_cols`.
        let c_unp = compile_sql(
            "UNPIVOT mf ON q1, q2 INTO NAME quarter VALUE rev",
            &cat,
            &SqlOptions::default(),
        )
        .unwrap();
        assert_eq!(c_unp.output_names, vec!["id", "quarter", "rev"]);
        let unp_node = c_unp
            .plan
            .nodes()
            .iter()
            .find_map(|n| match &n.op {
                PlanOp::Unpivot {
                    input, value_cols, ..
                } => Some((*input, value_cols.clone())),
                _ => None,
            })
            .expect("expected Unpivot");
        assert_eq!(unp_node.1, vec![1, 2]);
        let pre_node = c_unp.plan.node(unp_node.0).unwrap();
        assert!(matches!(pre_node.op, PlanOp::Project { .. }));
        assert_eq!(pre_node.output_names, vec!["id", "q1", "q2"]);

        // 10. `PIVOT` implicit GROUP BY skips hidden columns.
        let c_piv = compile_sql(
            "PIVOT r ON id IN (1, 2) USING sum(score)",
            &cat,
            &SqlOptions::default(),
        )
        .unwrap();
        assert_eq!(c_piv.output_names, vec!["1", "2"]);

        // 11. `DESCRIBE` / `SUMMARIZE` exclude hidden columns via `SELECT *`.
        for q in ["DESCRIBE r", "SUMMARIZE r"] {
            let c = compile_sql(q, &cat, &SqlOptions::default()).unwrap();
            let proj = c
                .plan
                .nodes()
                .iter()
                .find(|n| matches!(n.op, PlanOp::Project { .. }))
                .expect("expected Project under Describe/Summarize");
            assert_eq!(proj.output_names, vec!["id", "score"]);
        }

        // 12. Hidden columns do not cross CTE/subquery boundaries unless explicitly selected.
        assert!(
            compile_sql(
                "WITH c AS (SELECT * FROM r) SELECT _file FROM c",
                &cat,
                &SqlOptions::default()
            )
            .is_err()
        );
        assert_eq!(
            compile_sql(
                "WITH c AS (SELECT _file, id FROM r) SELECT * FROM c",
                &cat,
                &SqlOptions::default()
            )
            .unwrap()
            .output_names,
            vec!["_file", "id"]
        );
    }

    #[test]
    fn sql_audit_batch_a_tvf_joins_from_first_postfix_and_quoted_args() {
        use crate::ir::canonical_tvf_key;
        use crate::model::columnar::ScalarValue;

        let a_key = canonical_tvf_key("read_csv", &[ScalarValue::Utf8(String::from("a.csv"))], &[]);
        let b_key = canonical_tvf_key("read_csv", &[ScalarValue::Utf8(String::from("b.csv"))], &[]);
        let sq_key = canonical_tvf_key(
            "read_sqlite",
            &[ScalarValue::Utf8(String::from("app.db"))],
            &[(
                String::from("table"),
                ScalarValue::Utf8(String::from("users")),
            )],
        );
        let null_opt_key = canonical_tvf_key(
            "read_csv",
            &[ScalarValue::Utf8(String::from("a.csv"))],
            &[(String::from("null"), ScalarValue::Utf8(String::from("NA")))],
        );

        let cat = SqlCatalog::new()
            .with_table(
                a_key,
                schema_with_hidden_meta(&[
                    ("a_id", LogicalType::Int64),
                    ("shared", LogicalType::Utf8),
                    ("b", LogicalType::Int64),
                ]),
            )
            .with_table(
                b_key,
                schema_with_hidden_meta(&[
                    ("b_id", LogicalType::Int64),
                    ("shared", LogicalType::Utf8),
                ]),
            )
            .with_table(
                "a.csv",
                TableSchema::from_pairs([("b", LogicalType::Int64)]),
            )
            .with_table(
                "r",
                TableSchema::from_pairs([
                    ("id", LogicalType::Int64),
                    ("shared", LogicalType::Utf8),
                ]),
            )
            .with_table(
                sq_key,
                TableSchema::from_pairs([("uid", LogicalType::Int64)]),
            )
            .with_table(
                null_opt_key,
                TableSchema::from_pairs([("x", LogicalType::Int64)]),
            )
            .with_table(
                "piv",
                TableSchema::from_pairs([
                    ("k", LogicalType::Utf8),
                    ("q1", LogicalType::Int64),
                    ("q2", LogicalType::Int64),
                ]),
            );

        // 1. Unaliased `SELECT *` across joined TVFs / tables with overlapping column names
        // resolves directly by `BoundColIdx` without false ambiguity.
        let c_using = compile_sql(
            "SELECT * FROM read_csv('a.csv') JOIN read_csv('b.csv') USING (_file)",
            &cat,
            &SqlOptions::default(),
        )
        .unwrap();
        assert_eq!(
            c_using.output_names,
            vec!["_file", "a_id", "shared", "b", "b_id", "shared"]
        );

        let c_join_r = compile_sql(
            "SELECT * FROM read_csv('a.csv') JOIN r ON a_id = r.id",
            &cat,
            &SqlOptions::default(),
        )
        .unwrap();
        assert_eq!(
            c_join_r.output_names,
            vec!["a_id", "shared", "b", "id", "shared"]
        );

        // 2. FROM-first `SELECT` is recognized as a clause keyword, not a table alias.
        let c_ff1 = compile_sql("FROM 'a.csv' SELECT (b)", &cat, &SqlOptions::default()).unwrap();
        assert_eq!(c_ff1.output_names, vec!["b"]);
        let c_ff2 = compile_sql(
            "FROM read_csv('a.csv') SELECT (b)",
            &cat,
            &SqlOptions::default(),
        )
        .unwrap();
        assert_eq!(c_ff2.output_names, vec!["b"]);
        let c_ff3 = compile_sql(
            "FROM read_csv('a.csv') SELECT a_id, b",
            &cat,
            &SqlOptions::default(),
        )
        .unwrap();
        assert_eq!(c_ff3.output_names, vec!["a_id", "b"]);

        // 3. Quoted named args (`"table" => 'users'`) and `null => 'NA'` parse cleanly.
        assert_eq!(
            compile_sql(
                "SELECT * FROM read_sqlite('app.db', \"table\" => 'users')",
                &cat,
                &SqlOptions::default()
            )
            .unwrap()
            .output_names,
            vec!["uid"]
        );
        assert_eq!(
            compile_sql(
                "SELECT * FROM read_sqlite('app.db', \"table\" = 'users')",
                &cat,
                &SqlOptions::default()
            )
            .unwrap()
            .output_names,
            vec!["uid"]
        );
        assert_eq!(
            compile_sql(
                "SELECT * FROM read_csv('a.csv', null => 'NA')",
                &cat,
                &SqlOptions::default()
            )
            .unwrap()
            .output_names,
            vec!["x"]
        );

        // 4. Trailing comma after named arg emits `"expected expression"`, not positional-after-named.
        let e_trail = compile_sql(
            "SELECT * FROM read_csv('a.csv', header = true,)",
            &cat,
            &SqlOptions::default(),
        )
        .unwrap_err();
        assert_eq!(e_trail.kind, CompileErrorKind::Syntax);
        assert!(
            e_trail.message.contains("expected expression"),
            "got: {}",
            e_trail.message
        );

        // 5. Postfix `PIVOT (...) UNPIVOT (...)` chains cleanly without intermediate alias,
        // and deep postfix `UNPIVOT` chains are bounded by `max_depth`.
        let c_chain = compile_sql(
            "SELECT * FROM piv PIVOT (sum(q1) FOR k IN ('a', 'b')) UNPIVOT (v FOR nm IN (a, b))",
            &cat,
            &SqlOptions::default(),
        )
        .unwrap();
        assert_eq!(c_chain.output_names, vec!["q2", "nm", "v"]);

        let mut deep_unp = String::from("SELECT * FROM piv");
        for _ in 0..40 {
            deep_unp.push_str(" UNPIVOT (v FOR nm IN (q1, q2))");
        }
        let e_depth = compile_sql(
            &deep_unp,
            &cat,
            &SqlOptions {
                max_depth: 16,
                ..Default::default()
            },
        )
        .unwrap_err();
        assert_eq!(e_depth.kind, CompileErrorKind::Depth);
    }

    #[test]
    fn sql_audit_batch_d_ungrouped_bound_col_and_str_lit_table_resolution() {
        use crate::ir::{PlanOp, ScanSourceId};

        // 1. Ungrouped `BoundColIdx` from `SELECT *` across a join must error in `rewrite_post`,
        // NEVER silently bind to the other table's grouped column with the same name.
        let join_cat = SqlCatalog::new()
            .with_table("a", TableSchema::from_pairs([("id", LogicalType::Int64)]))
            .with_table("b", TableSchema::from_pairs([("id", LogicalType::Int64)]));
        let err = compile_sql(
            "SELECT * FROM a JOIN b ON a.id = b.id GROUP BY a.id",
            &join_cat,
            &SqlOptions::default(),
        )
        .unwrap_err();
        assert_eq!(err.kind, CompileErrorKind::Semantic);
        assert!(
            err.message.contains("GROUP BY") && err.message.contains("b.id"),
            "unexpected error: {}",
            err.message
        );

        // 2. String-literal `FROM 'input'` / `FROM '_'` bypasses primary placeholder & CTEs,
        // resolves via `resolve_named_table`, and emits `ScanSourceId::Named`.
        let file_cat = SqlCatalog::new()
            .with_primary(TableSchema::from_pairs([("prim_col", LogicalType::Int64)]))
            .with_table(
                "input",
                TableSchema::from_pairs([("f_in", LogicalType::Utf8)]),
            )
            .with_table(
                "_",
                TableSchema::from_pairs([("f_under", LogicalType::Utf8)]),
            );

        let c_in = compile_sql(
            "WITH input AS (SELECT 1 AS cte_col) SELECT * FROM 'input'",
            &file_cat,
            &SqlOptions::default(),
        )
        .unwrap();
        assert_eq!(c_in.output_names, vec!["f_in"]);
        assert!(c_in.plan.nodes().iter().any(|n| matches!(
            &n.op,
            PlanOp::Scan {
                source: ScanSourceId::Named(name),
                ..
            } if name == "input"
        )));

        let c_under = compile_sql("SELECT * FROM '_'", &file_cat, &SqlOptions::default()).unwrap();
        assert_eq!(c_under.output_names, vec!["f_under"]);
        assert!(c_under.plan.nodes().iter().any(|n| matches!(
            &n.op,
            PlanOp::Scan {
                source: ScanSourceId::Named(name),
                ..
            } if name == "_"
        )));

        // Primary-only catalog must NOT resolve `FROM '_'` to `Input(0)`.
        let prim_only =
            SqlCatalog::new().with_primary(TableSchema::from_pairs([("x", LogicalType::Int64)]));
        let err_prim =
            compile_sql("SELECT * FROM '_'", &prim_only, &SqlOptions::default()).unwrap_err();
        assert_eq!(err_prim.kind, CompileErrorKind::Semantic);
        assert!(err_prim.message.contains("not found"));

        // Plain unquoted `FROM _` still emits `ScanSourceId::Input(0)`.
        let c_prim = compile_sql("SELECT * FROM _", &prim_only, &SqlOptions::default()).unwrap();
        assert!(c_prim.plan.nodes().iter().any(|n| matches!(
            &n.op,
            PlanOp::Scan {
                source: ScanSourceId::Input(0),
                ..
            }
        )));
    }

    #[test]
    fn sql_subquery_order_by_prefers_inner_column_over_outer_and_allows_distinct_outer() {
        let cat = SqlCatalog::new()
            .with_table(
                "outer_t",
                TableSchema::from_pairs([
                    ("x", LogicalType::Int64),
                    ("outer_only", LogicalType::Int64),
                ]),
            )
            .with_table(
                "inner_t",
                TableSchema::from_pairs([("x", LogicalType::Int64), ("y", LogicalType::Utf8)]),
            );
        let def = SqlOptions::default();

        // `ORDER BY x` must bind to `inner_t.x` (hidden order column), NOT correlate to `outer_t.x`.
        let inner_ord = compile_sql(
            "SELECT outer_t.x, (SELECT y FROM inner_t ORDER BY x LIMIT 1) FROM outer_t",
            &cat,
            &def,
        )
        .unwrap();
        assert!(
            !inner_ord
                .plan
                .exprs()
                .nodes()
                .iter()
                .any(|n| matches!(n, ExprNode::OuterCol(..))),
            "ORDER BY x unexpectedly correlated to outer_t.x"
        );

        // `SELECT DISTINCT` subquery ordering by an outer-only column must still succeed.
        let dist_outer = compile_sql(
            "SELECT (SELECT DISTINCT y FROM inner_t ORDER BY outer_only LIMIT 1) FROM outer_t",
            &cat,
            &def,
        )
        .unwrap();
        assert!(
            dist_outer
                .plan
                .exprs()
                .nodes()
                .iter()
                .any(|n| matches!(n, ExprNode::OuterCol(..))),
            "expected outer_only to bind as correlated OuterCol"
        );
    }
}
