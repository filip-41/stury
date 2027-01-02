//! Pure `no_std + alloc` pre-bind AST extractor for string-literal SQL `FROM '<glob>'`
//! and parameterized table-function (`read_*`) table factors, plus single-table `WHERE`
//! conjuncts eligible for Hive partition and metadata pruning.

use alloc::boxed::Box;
use alloc::collections::{BTreeMap, BTreeSet};
use alloc::format;
use alloc::string::String;
use alloc::vec::Vec;

use crate::ir::{BinaryOp, SetOpKind, UnaryOp, canonical_tvf_arg_name, canonical_tvf_key};
use crate::lang::CompileErrorKind;
use crate::model::columnar::{LogicalType, ScalarValue};

use super::ast::*;
use super::{MAX_SQL_DEPTH, SqlError, lex, parse};

/// Unary operator inside a pre-bind partition-pruning expression.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RawPartUnaryOp {
    /// Arithmetic negation (`-x`).
    Neg,
    /// Logical negation (`NOT x`).
    Not,
    /// `x IS NULL`.
    IsNull,
    /// `x IS NOT NULL`.
    IsNotNull,
}

/// Pattern-matching predicate kind inside a pre-bind partition-pruning expression.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum RawPartPatternKind {
    /// SQL `LIKE`.
    Like,
    /// Case-insensitive `ILIKE`.
    ILike,
    /// SQL `SIMILAR TO`.
    SimilarTo,
}

/// Pure `no_std + alloc` subset of SQL expressions evaluated by the strict 3VL Hive partition
/// pruner before opening any data file.
#[derive(Debug, Clone)]
pub enum RawPartExpr {
    /// Column reference `(optional_qualifier, column_name)`.
    Col {
        /// Optional table qualifier/alias from `alias.col`.
        table: Option<String>,
        /// Unqualified column name.
        name: String,
    },
    /// Constant SQL literal (or resolved `$param`).
    Lit(ScalarValue),
    /// Unary operation (`-`, `NOT`, `IS NULL`, `IS NOT NULL`).
    Unary {
        /// Operator kind.
        op: RawPartUnaryOp,
        /// Operand expression.
        expr: Box<RawPartExpr>,
    },
    /// Binary comparison or logical connective (`=`, `!=`, `<`, `<=`, `>`, `>=`, `AND`, `OR`).
    Binary {
        /// Operator kind.
        op: BinaryOp,
        /// Left operand.
        left: Box<RawPartExpr>,
        /// Right operand.
        right: Box<RawPartExpr>,
    },
    /// Null-safe equality (`IS [NOT] DISTINCT FROM`).
    IsDistinctFrom {
        /// Left operand.
        left: Box<RawPartExpr>,
        /// Right operand.
        right: Box<RawPartExpr>,
        /// `true` for `IS NOT DISTINCT FROM`, `false` for `IS DISTINCT FROM`.
        negated: bool,
    },
    /// Range check (`expr [NOT] BETWEEN lo AND hi`).
    Between {
        /// Tested expression.
        expr: Box<RawPartExpr>,
        /// Inclusive lower bound.
        lo: Box<RawPartExpr>,
        /// Inclusive upper bound.
        hi: Box<RawPartExpr>,
        /// `true` for `NOT BETWEEN`.
        negated: bool,
    },
    /// Membership test (`expr [NOT] IN (list...)`).
    InList {
        /// Tested expression.
        expr: Box<RawPartExpr>,
        /// Candidate expressions.
        list: Vec<RawPartExpr>,
        /// `true` for `NOT IN`.
        negated: bool,
    },
    /// Explicit cast (`CAST(expr AS ty)` or typed literal like `DATE '2024-01-01'`).
    Cast {
        /// Inner expression.
        expr: Box<RawPartExpr>,
        /// Target logical type.
        ty: LogicalType,
    },
    /// Pattern predicate (`expr [NOT] LIKE|ILIKE|SIMILAR TO pattern [ESCAPE escape]`).
    Pattern {
        /// Pattern operator kind.
        kind: RawPartPatternKind,
        /// Tested expression.
        expr: Box<RawPartExpr>,
        /// Pattern expression.
        pattern: Box<RawPartExpr>,
        /// Optional `ESCAPE` expression.
        escape: Option<Box<RawPartExpr>>,
        /// `true` for `NOT LIKE` / `NOT ILIKE` / `NOT SIMILAR TO`.
        negated: bool,
    },
    /// Any expression outside the pure partition-pruning subset (never pruned).
    Unknown,
}

/// Source kind extracted from a SQL `FROM` / `JOIN` clause before binding.
#[derive(Debug, Clone)]
#[non_exhaustive]
pub enum RawSourceKind {
    /// String-literal glob or file path (`FROM 'data/*.parquet'`).
    LiteralGlob(String),
    /// Parameterized table function call (`FROM read_csv('a.csv', header = true)`).
    TableFunc {
        /// Function name as written in SQL.
        name: String,
        /// Evaluated constant positional arguments.
        positional: Vec<ScalarValue>,
        /// Evaluated constant named arguments `(raw_name, value)`.
        named: Vec<(String, ScalarValue)>,
        /// Source byte offset of the function call.
        offset: usize,
    },
}

/// Pre-bind SQL file/table-function source target paired with single-table pruning metadata.
#[derive(Debug, Clone)]
pub struct RawTableSourceTarget {
    /// Canonical lowercased catalog registration key (`pattern.to_ascii_lowercase()` for
    /// [`RawSourceKind::LiteralGlob`], [`canonical_tvf_key`] for [`RawSourceKind::TableFunc`]).
    pub catalog_key: String,
    /// Extracted source kind.
    pub kind: RawSourceKind,
    /// Optional table alias (only populated when `single_table_prunable` is `true`).
    pub alias: Option<String>,
    /// Top-level `WHERE` conjuncts split on `AND` only (empty when not single-table prunable).
    pub where_conjuncts: Vec<RawPartExpr>,
    /// `true` iff this source appeared once as a standalone `SELECT ... FROM <source>` without
    /// column aliases.
    pub single_table_prunable: bool,
}

/// Result of pre-bind SQL table-source extraction.
#[derive(Debug, Clone)]
pub struct RawTableExtraction {
    /// Extracted literal-glob and table-function targets.
    pub targets: Vec<RawTableSourceTarget>,
    /// `true` iff the SQL query references an unshadowed primary input placeholder
    /// (`_`, `$`, `input`, or `self`).
    pub references_primary: bool,
}

/// Error produced during pre-bind SQL table-source extraction.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum TableExtractError {
    /// Lexer, parser, or nesting-depth error.
    Syntax(SqlError),
    /// Semantic error while evaluating table-function arguments (e.g. non-constant expression or
    /// duplicate named key).
    Semantic(SqlError),
    /// Table-function argument referenced an unbound `$param`.
    MissingParam {
        /// Unbound parameter name (without leading `$`).
        name: String,
        /// Source byte offset of the `$param` token.
        offset: usize,
    },
}

impl core::fmt::Display for TableExtractError {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        match self {
            Self::Syntax(e) | Self::Semantic(e) => core::fmt::Display::fmt(e, f),
            Self::MissingParam { name, offset } => write!(
                f,
                "SQL semantic error at byte {offset}: missing required query parameter '${name}'"
            ),
        }
    }
}

impl core::error::Error for TableExtractError {
    fn source(&self) -> Option<&(dyn core::error::Error + 'static)> {
        match self {
            Self::Syntax(e) | Self::Semantic(e) => Some(e),
            Self::MissingParam { .. } => None,
        }
    }
}

/// Maximum number of arguments allowed in a single table-function call.
const MAX_TVF_ARGS: usize = 64;
/// Maximum number of elements allowed inside a single table-function list argument.
const MAX_TVF_LIST_ITEMS: usize = 64;
/// Maximum cumulative byte budget for evaluated arguments of a single table-function call.
const MAX_TVF_ARG_BYTES: usize = 65_536;

fn check_tvf_list_bounds(
    func_name: &str,
    len: usize,
    offset: usize,
    list_depth: usize,
) -> Result<(), TableExtractError> {
    if list_depth >= 1 {
        return Err(TableExtractError::Semantic(SqlError::new(
            offset,
            CompileErrorKind::Semantic,
            format!("nested list arguments are not supported in table function '{func_name}'"),
        )));
    }
    if len > MAX_TVF_LIST_ITEMS {
        return Err(TableExtractError::Semantic(SqlError::new(
            offset,
            CompileErrorKind::Semantic,
            format!(
                "list argument in table function '{func_name}' exceeds maximum of {MAX_TVF_LIST_ITEMS} items"
            ),
        )));
    }
    Ok(())
}

fn charge_tvf_bytes(
    func_name: &str,
    bytes: usize,
    offset: usize,
    budget: &mut usize,
) -> Result<(), TableExtractError> {
    let next = budget.saturating_add(bytes);
    if next > MAX_TVF_ARG_BYTES {
        return Err(TableExtractError::Semantic(SqlError::new(
            offset,
            CompileErrorKind::Semantic,
            format!(
                "arguments to table function '{func_name}' exceed maximum size of {MAX_TVF_ARG_BYTES} bytes"
            ),
        )));
    }
    *budget = next;
    Ok(())
}

fn charge_tvf_value(
    func_name: &str,
    val: &ScalarValue,
    offset: usize,
    budget: &mut usize,
    list_depth: usize,
) -> Result<(), TableExtractError> {
    match val {
        ScalarValue::Utf8(s) => {
            charge_tvf_bytes(func_name, s.len().saturating_add(8), offset, budget)
        }
        ScalarValue::Binary(b) | ScalarValue::Variant(b) => {
            charge_tvf_bytes(func_name, b.len().saturating_add(8), offset, budget)
        }
        ScalarValue::List(items) => {
            charge_tvf_bytes(func_name, 8, offset, budget)?;
            check_tvf_list_bounds(func_name, items.len(), offset, list_depth)?;
            for item in items {
                charge_tvf_value(func_name, item, offset, budget, list_depth + 1)?;
            }
            Ok(())
        }
        ScalarValue::Struct(_) => Err(TableExtractError::Semantic(SqlError::new(
            offset,
            CompileErrorKind::Semantic,
            format!("struct arguments are not supported in table function '{func_name}'"),
        ))),
        _ => charge_tvf_bytes(func_name, 8, offset, budget),
    }
}

/// Negates a constant scalar value with caller-selectable `NULL` and `Int32` widening semantics.
pub(super) enum NegateError {
    IntOverflow,
    DecimalOverflow,
    InvalidType,
}

pub(super) fn negate_scalar(
    val: ScalarValue,
    allow_null: bool,
    widen_i32: bool,
) -> Result<ScalarValue, NegateError> {
    match val {
        ScalarValue::Int64(x) => x
            .checked_neg()
            .map(ScalarValue::Int64)
            .ok_or(NegateError::IntOverflow),
        ScalarValue::Int32(x) => {
            if widen_i32 {
                Ok(ScalarValue::Int64(-i64::from(x)))
            } else {
                Ok(x.checked_neg()
                    .map(ScalarValue::Int32)
                    .unwrap_or_else(|| ScalarValue::Int64(-i64::from(x))))
            }
        }
        ScalarValue::Int128(x) => x
            .checked_neg()
            .map(ScalarValue::Int128)
            .ok_or(NegateError::IntOverflow),
        ScalarValue::Float64(x) => Ok(ScalarValue::Float64(-x)),
        ScalarValue::Decimal128 {
            value,
            precision,
            scale,
        } => Ok(ScalarValue::Decimal128 {
            value: value.checked_neg().ok_or(NegateError::DecimalOverflow)?,
            precision,
            scale,
        }),
        ScalarValue::Null if allow_null => Ok(ScalarValue::Null),
        _ => Err(NegateError::InvalidType),
    }
}

fn eval_tf_const_expr(
    func_name: &str,
    expr: &SqlExpr,
    params: &BTreeMap<String, ScalarValue>,
    budget: &mut usize,
    list_depth: usize,
    mut param_out: Option<&mut Vec<String>>,
) -> Result<ScalarValue, TableExtractError> {
    match &expr.kind {
        ExprKind::Lit(v) => {
            charge_tvf_value(func_name, v, expr.offset, budget, list_depth)?;
            Ok(v.clone())
        }
        ExprKind::Param(name) => {
            if let Some(out) = param_out.as_deref_mut() {
                out.push(name.clone());
            }
            let val = params
                .get(name)
                .ok_or_else(|| TableExtractError::MissingParam {
                    name: name.clone(),
                    offset: expr.offset,
                })?;
            charge_tvf_value(func_name, val, expr.offset, budget, list_depth)?;
            Ok(val.clone())
        }
        ExprKind::Unary(UnaryOp::Neg, inner) => {
            let v = eval_tf_const_expr(func_name, inner, params, budget, list_depth, param_out)?;
            match v {
                ScalarValue::Int128(_) | ScalarValue::Decimal128 { .. } => {
                    Err(TableExtractError::Semantic(SqlError::new(
                        expr.offset,
                        CompileErrorKind::Semantic,
                        format!(
                            "unary '-' in table function '{func_name}' requires a numeric constant"
                        ),
                    )))
                }
                other => negate_scalar(other, true, true).map_err(|err| {
                    let msg = match err {
                        NegateError::IntOverflow | NegateError::DecimalOverflow => {
                            format!("integer overflow in table function '{func_name}' argument")
                        }
                        NegateError::InvalidType => format!(
                            "unary '-' in table function '{func_name}' requires a numeric constant"
                        ),
                    };
                    TableExtractError::Semantic(SqlError::new(
                        expr.offset,
                        CompileErrorKind::Semantic,
                        msg,
                    ))
                }),
            }
        }
        ExprKind::ListLit(items) => {
            charge_tvf_bytes(func_name, 8, expr.offset, budget)?;
            check_tvf_list_bounds(func_name, items.len(), expr.offset, list_depth)?;
            let mut out = Vec::with_capacity(items.len());
            for item in items {
                out.push(eval_tf_const_expr(
                    func_name,
                    item,
                    params,
                    budget,
                    list_depth + 1,
                    param_out.as_deref_mut(),
                )?);
            }
            Ok(ScalarValue::List(out))
        }
        _ => Err(TableExtractError::Semantic(SqlError::new(
            expr.offset,
            CompileErrorKind::Semantic,
            format!(
                "table function '{func_name}' arguments must be constant literals, lists, or $param"
            ),
        ))),
    }
}

/// Evaluated `(positional, named)` arguments for a SQL table-function call.
pub(super) type EvalTableFuncArgs = (Vec<ScalarValue>, Vec<(String, ScalarValue)>);

/// Evaluates constant positional and named arguments of a SQL table function call (`read_*`),
/// resolving `$param` references (including inside `ListLit`), rejecting canonical duplicate named
/// keys (including option aliases), enforcing size/depth bounds, and flagging unbound `$param`s as
/// [`TableExtractError::MissingParam`].
pub(super) fn eval_table_func_args(
    func_name: &str,
    args: &[TableFuncArg],
    params: &BTreeMap<String, ScalarValue>,
    mut param_out: Option<&mut Vec<String>>,
) -> Result<EvalTableFuncArgs, TableExtractError> {
    if args.len() > MAX_TVF_ARGS {
        let offset = args.get(MAX_TVF_ARGS).map_or(0, |a| a.offset);
        return Err(TableExtractError::Semantic(SqlError::new(
            offset,
            CompileErrorKind::Semantic,
            format!("table function '{func_name}' exceeds maximum of {MAX_TVF_ARGS} arguments"),
        )));
    }
    let mut positional = Vec::new();
    let mut named: Vec<(String, ScalarValue)> = Vec::new();
    let mut seen_canon: BTreeSet<alloc::borrow::Cow<'_, str>> = BTreeSet::new();
    let mut budget = 0usize;
    for arg in args {
        charge_tvf_bytes(func_name, 8, arg.offset, &mut budget)?;
        if let Some(raw_name) = &arg.name {
            charge_tvf_bytes(
                func_name,
                raw_name.len().saturating_add(8),
                arg.offset,
                &mut budget,
            )?;
            let canon = canonical_tvf_arg_name(func_name, raw_name);
            if !seen_canon.insert(canon) {
                let canon = canonical_tvf_arg_name(func_name, raw_name);
                return Err(TableExtractError::Semantic(SqlError::new(
                    arg.offset,
                    CompileErrorKind::Semantic,
                    format!(
                        "duplicate named argument '{raw_name}' (canonical: '{canon}') in table function '{func_name}'"
                    ),
                )));
            }
            let val = eval_tf_const_expr(
                func_name,
                &arg.value,
                params,
                &mut budget,
                0,
                param_out.as_deref_mut(),
            )?;
            named.push((raw_name.clone(), val));
        } else {
            let val = eval_tf_const_expr(
                func_name,
                &arg.value,
                params,
                &mut budget,
                0,
                param_out.as_deref_mut(),
            )?;
            positional.push(val);
        }
    }
    Ok((positional, named))
}

/// Parses `sql` and extracts all string-literal `FROM '<glob>'` and table-function (`read_*`)
/// targets along with single-table `WHERE` conjuncts (resolving `$param` from `params`) and
/// whether the query references an unshadowed primary input placeholder.
pub(crate) fn extract_raw_table_sources_ex(
    sql: &str,
    params: &BTreeMap<String, ScalarValue>,
) -> Result<RawTableExtraction, TableExtractError> {
    let tokens = lex::tokenize(sql).map_err(TableExtractError::Syntax)?;
    let stmt = parse::parse_statement(&tokens, MAX_SQL_DEPTH).map_err(TableExtractError::Syntax)?;
    let mut state = ExtractState {
        params,
        targets: Vec::new(),
        index_by_key: BTreeMap::new(),
        cte_stack: Vec::new(),
        references_primary: false,
    };
    state.visit_stmt(&stmt)?;
    Ok(RawTableExtraction {
        targets: state.targets,
        references_primary: state.references_primary,
    })
}

struct ExtractState<'a> {
    params: &'a BTreeMap<String, ScalarValue>,
    targets: Vec<RawTableSourceTarget>,
    index_by_key: BTreeMap<String, usize>,
    cte_stack: Vec<String>,
    pub references_primary: bool,
}

impl<'a> ExtractState<'a> {
    fn record_target(
        &mut self,
        catalog_key: String,
        kind: RawSourceKind,
        alias: Option<&str>,
        conjuncts: Option<Vec<RawPartExpr>>,
    ) {
        if let Some(&idx) = self.index_by_key.get(&catalog_key) {
            // Source referenced multiple times (e.g. self-join or UNION branches):
            // disable pre-bind pruning so no file needed by any reference can be dropped.
            let t = &mut self.targets[idx];
            t.single_table_prunable = false;
            t.where_conjuncts.clear();
            t.alias = None;
            return;
        }
        let idx = self.targets.len();
        let (single_table_prunable, where_conjuncts) = match conjuncts {
            Some(cs) => (true, cs),
            None => (false, Vec::new()),
        };
        self.targets.push(RawTableSourceTarget {
            catalog_key: catalog_key.clone(),
            kind,
            alias: if single_table_prunable {
                alias.map(String::from)
            } else {
                None
            },
            where_conjuncts,
            single_table_prunable,
        });
        self.index_by_key.insert(catalog_key, idx);
    }

    fn visit_exprs<'b>(
        &mut self,
        iter: impl IntoIterator<Item = &'b SqlExpr>,
    ) -> Result<(), TableExtractError> {
        for e in iter {
            self.visit_expr(e)?;
        }
        Ok(())
    }

    fn visit_stmt(&mut self, stmt: &Stmt) -> Result<(), TableExtractError> {
        match stmt {
            Stmt::With {
                recursive,
                ctes,
                body,
            } => {
                let saved = self.cte_stack.len();
                for c in ctes {
                    if *recursive
                        && let Stmt::SetOp(so) = &c.body
                        && so.kind == SetOpKind::Union
                    {
                        self.visit_stmt(&so.left)?;
                        self.cte_stack.push(c.name.clone());
                        let right_res = self.visit_stmt(&so.right);
                        self.cte_stack.pop();
                        right_res?;
                        self.visit_exprs(so.order_limit.order_by.iter().map(|ob| &ob.expr))?;
                        self.cte_stack.push(c.name.clone());
                    } else {
                        self.visit_stmt(&c.body)?;
                        self.cte_stack.push(c.name.clone());
                    }
                }
                let res = self.visit_stmt(body);
                self.cte_stack.truncate(saved);
                res
            }
            Stmt::Select(sel) => self.visit_select(sel),
            Stmt::Values(rows) => self.visit_exprs(rows.iter().flatten()),
            Stmt::SetOp(so) => {
                self.visit_stmt(&so.left)?;
                self.visit_stmt(&so.right)?;
                self.visit_exprs(so.order_limit.order_by.iter().map(|ob| &ob.expr))
            }
            Stmt::Pivot(p) => self.visit_pivot(p),
            Stmt::Unpivot(u) => self.visit_table_ref(&u.input),
            Stmt::Describe(inner) | Stmt::Summarize(inner) | Stmt::Explain(_, inner) => {
                self.visit_stmt(inner)
            }
        }
    }

    fn visit_pivot(&mut self, p: &PivotStmt) -> Result<(), TableExtractError> {
        self.visit_table_ref(&p.input)?;
        self.visit_expr(&p.on_expr)?;
        self.visit_exprs(p.aggs.iter().map(|(e, _)| e).chain(&p.group_by))
    }

    fn visit_source_factor(
        &mut self,
        kind: &TableFactor,
        alias: Option<&str>,
        where_expr: Option<&SqlExpr>,
    ) -> Result<bool, TableExtractError> {
        let (key, src_kind) = match kind {
            TableFactor::Table(pattern, path, true) if path.is_empty() => (
                pattern.to_ascii_lowercase(),
                RawSourceKind::LiteralGlob(pattern.clone()),
            ),
            TableFactor::TableFunc { name, args, offset } => {
                let (positional, named) = eval_table_func_args(name, args, self.params, None)?;
                (
                    canonical_tvf_key(name, &positional, &named),
                    RawSourceKind::TableFunc {
                        name: name.clone(),
                        positional,
                        named,
                        offset: *offset,
                    },
                )
            }
            _ => return Ok(false),
        };
        let conjuncts = where_expr.map(|w| {
            let mut out = Vec::new();
            collect_and_conjuncts(w, self.params, &mut out);
            out
        });
        self.record_target(key, src_kind, alias, conjuncts);
        Ok(true)
    }

    fn visit_select(&mut self, sel: &SelectStmt) -> Result<(), TableExtractError> {
        if let Some(from) = &sel.from {
            let handled = match from {
                TableRef::Factor {
                    kind,
                    alias,
                    col_aliases,
                    ..
                } => {
                    let prunable_where = col_aliases
                        .is_empty()
                        .then_some(sel.where_expr.as_ref())
                        .flatten();
                    self.visit_source_factor(
                        kind,
                        prunable_where.and(alias.as_deref()),
                        prunable_where,
                    )?
                }
                TableRef::Join { .. } => false,
            };
            if !handled {
                self.visit_table_ref(from)?;
            }
        }

        for item in &sel.items {
            match item {
                SelectItem::Expr(e, _) => self.visit_expr(e)?,
                SelectItem::Wildcard { replace, .. } => {
                    self.visit_exprs(replace.iter().map(|(e, _)| e))?;
                }
            }
        }
        self.visit_exprs(
            [
                sel.where_expr.as_ref(),
                sel.having.as_ref(),
                sel.qualify.as_ref(),
            ]
            .into_iter()
            .flatten(),
        )?;
        if let GroupByClause::Items(items) = &sel.group_by {
            for item in items {
                match item {
                    GroupByItem::Expr(e) => self.visit_expr(e)?,
                    GroupByItem::Rollup(es) | GroupByItem::Cube(es) => self.visit_exprs(es)?,
                    GroupByItem::GroupingSets(sets) => self.visit_exprs(sets.iter().flatten())?,
                }
            }
        }
        for nw in &sel.windows {
            self.visit_exprs(
                nw.spec
                    .partition_by
                    .iter()
                    .chain(nw.spec.order_by.iter().map(|ob| &ob.expr)),
            )?;
        }
        self.visit_exprs(sel.order_limit.order_by.iter().map(|ob| &ob.expr))?;
        if let DistinctClause::On(es) = &sel.distinct {
            self.visit_exprs(es)?;
        }
        Ok(())
    }

    fn visit_table_ref(&mut self, tr: &TableRef) -> Result<(), TableExtractError> {
        match tr {
            TableRef::Factor { kind, .. } => {
                if self.visit_source_factor(kind, None, None)? {
                    return Ok(());
                }
                match kind {
                    TableFactor::Table(name, path, false) if path.is_empty() => {
                        if super::is_primary_placeholder(name)
                            && !self.cte_stack.iter().any(|c| c.eq_ignore_ascii_case(name))
                        {
                            self.references_primary = true;
                        }
                        Ok(())
                    }
                    TableFactor::Table(..) | TableFactor::TableFunc { .. } => Ok(()),
                    TableFactor::Subquery(sub, _) => self.visit_stmt(sub),
                    TableFactor::Values(rows) => self.visit_exprs(rows.iter().flatten()),
                    TableFactor::GenerateSeries(args) => self.visit_exprs(args),
                    TableFactor::Unnest(e, _) => self.visit_expr(e),
                    TableFactor::Embed(_, _, target) => {
                        if let Some(t) = target {
                            self.visit_stmt(t)?;
                        }
                        Ok(())
                    }
                    TableFactor::Pivot(p) => self.visit_pivot(p),
                    TableFactor::Unpivot(u) => self.visit_table_ref(&u.input),
                }
            }
            TableRef::Join {
                left,
                right,
                on,
                asof_tolerance,
                ..
            } => {
                self.visit_table_ref(left)?;
                self.visit_table_ref(right)?;
                self.visit_exprs(on.iter().chain(asof_tolerance))
            }
        }
    }

    fn visit_expr(&mut self, expr: &SqlExpr) -> Result<(), TableExtractError> {
        let mut first_err: Option<TableExtractError> = None;
        visit_sql_expr(expr, &mut |e| {
            if first_err.is_some() {
                return false;
            }
            match &e.kind {
                ExprKind::Subquery(sub)
                | ExprKind::Exists(_, sub)
                | ExprKind::InSubquery(_, sub, _)
                | ExprKind::Quantified(_, _, _, sub) => {
                    if let Err(err) = self.visit_stmt(sub) {
                        first_err = Some(err);
                        return false;
                    }
                }
                _ => {}
            }
            true
        });
        match first_err {
            Some(err) => Err(err),
            None => Ok(()),
        }
    }
}

fn collect_and_conjuncts(
    expr: &SqlExpr,
    params: &BTreeMap<String, ScalarValue>,
    out: &mut Vec<RawPartExpr>,
) {
    if let ExprKind::Binary(BinaryOp::And, left, right) = &expr.kind {
        collect_and_conjuncts(left, params, out);
        collect_and_conjuncts(right, params, out);
    } else {
        out.push(lower_part_expr(expr, params));
    }
}

fn lower_part_expr(expr: &SqlExpr, params: &BTreeMap<String, ScalarValue>) -> RawPartExpr {
    match &expr.kind {
        ExprKind::Ident(name, _) => RawPartExpr::Col {
            table: None,
            name: name.clone(),
        },
        ExprKind::CompoundIdent(parts) if parts.len() == 2 => RawPartExpr::Col {
            table: Some(parts[0].0.clone()),
            name: parts[1].0.clone(),
        },
        ExprKind::Lit(v) => RawPartExpr::Lit(v.clone()),
        ExprKind::Param(name) => params
            .get(name)
            .cloned()
            .map_or(RawPartExpr::Unknown, RawPartExpr::Lit),
        ExprKind::Unary(op, inner) => {
            let uop = match op {
                UnaryOp::Neg => RawPartUnaryOp::Neg,
                UnaryOp::Not => RawPartUnaryOp::Not,
                UnaryOp::IsNull => RawPartUnaryOp::IsNull,
                UnaryOp::IsNotNull => RawPartUnaryOp::IsNotNull,
                _ => return RawPartExpr::Unknown,
            };
            RawPartExpr::Unary {
                op: uop,
                expr: Box::new(lower_part_expr(inner, params)),
            }
        }
        ExprKind::Binary(op, l, r) => match op {
            BinaryOp::Eq
            | BinaryOp::Ne
            | BinaryOp::Lt
            | BinaryOp::Le
            | BinaryOp::Gt
            | BinaryOp::Ge
            | BinaryOp::And
            | BinaryOp::Or => RawPartExpr::Binary {
                op: *op,
                left: Box::new(lower_part_expr(l, params)),
                right: Box::new(lower_part_expr(r, params)),
            },
            _ => RawPartExpr::Unknown,
        },
        ExprKind::IsDistinctFrom(l, r, negated) => RawPartExpr::IsDistinctFrom {
            left: Box::new(lower_part_expr(l, params)),
            right: Box::new(lower_part_expr(r, params)),
            negated: *negated,
        },
        ExprKind::Between(e, lo, hi, negated) => RawPartExpr::Between {
            expr: Box::new(lower_part_expr(e, params)),
            lo: Box::new(lower_part_expr(lo, params)),
            hi: Box::new(lower_part_expr(hi, params)),
            negated: *negated,
        },
        ExprKind::InList(e, list, negated) => RawPartExpr::InList {
            expr: Box::new(lower_part_expr(e, params)),
            list: list.iter().map(|x| lower_part_expr(x, params)).collect(),
            negated: *negated,
        },
        ExprKind::Cast(inner, ty, _) => RawPartExpr::Cast {
            expr: Box::new(lower_part_expr(inner, params)),
            ty: ty.clone(),
        },
        ExprKind::PatternPred(kind, e, pat, esc, negated) => {
            let pk = match kind {
                PatternKind::Like => RawPartPatternKind::Like,
                PatternKind::ILike => RawPartPatternKind::ILike,
                PatternKind::SimilarTo => RawPartPatternKind::SimilarTo,
            };
            RawPartExpr::Pattern {
                kind: pk,
                expr: Box::new(lower_part_expr(e, params)),
                pattern: Box::new(lower_part_expr(pat, params)),
                escape: esc.as_ref().map(|x| Box::new(lower_part_expr(x, params))),
                negated: *negated,
            }
        }
        _ => RawPartExpr::Unknown,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use alloc::vec;

    #[test]
    fn col_aliases_on_table_factor_disable_single_table_pruning() {
        let make_sel = |col_aliases: Vec<String>| SelectStmt {
            from: Some(TableRef::Factor {
                kind: TableFactor::Table(String::from("logs/*.parquet"), Vec::new(), true),
                alias: Some(String::from("l")),
                col_aliases,
                offset: 0,
            }),
            where_expr: Some(SqlExpr {
                kind: ExprKind::Binary(
                    BinaryOp::Eq,
                    Box::new(SqlExpr {
                        kind: ExprKind::Ident(String::from("year"), false),
                        offset: 0,
                    }),
                    Box::new(SqlExpr {
                        kind: ExprKind::Lit(ScalarValue::Int64(2024)),
                        offset: 0,
                    }),
                ),
                offset: 0,
            }),
            ..SelectStmt::default()
        };

        let empty = BTreeMap::new();
        let mut st_no_cols = ExtractState {
            params: &empty,
            targets: Vec::new(),
            index_by_key: BTreeMap::new(),
            cte_stack: Vec::new(),
            references_primary: false,
        };
        st_no_cols.visit_select(&make_sel(Vec::new())).unwrap();
        assert_eq!(st_no_cols.targets.len(), 1);
        assert!(st_no_cols.targets[0].single_table_prunable);
        assert_eq!(st_no_cols.targets[0].where_conjuncts.len(), 1);
        assert_eq!(st_no_cols.targets[0].alias.as_deref(), Some("l"));

        let mut st_with_cols = ExtractState {
            params: &empty,
            targets: Vec::new(),
            index_by_key: BTreeMap::new(),
            cte_stack: Vec::new(),
            references_primary: false,
        };
        st_with_cols
            .visit_select(&make_sel(vec![String::from("year"), String::from("val")]))
            .unwrap();
        assert_eq!(st_with_cols.targets.len(), 1);
        assert!(!st_with_cols.targets[0].single_table_prunable);
        assert!(st_with_cols.targets[0].where_conjuncts.is_empty());
        assert!(st_with_cols.targets[0].alias.is_none());
    }

    #[test]
    fn extract_table_sources_handles_tvf_params_patterns_and_dedup() {
        let mut params = BTreeMap::new();
        params.insert(String::from("p1"), ScalarValue::Utf8(String::from("a.csv")));
        params.insert(String::from("p2"), ScalarValue::Utf8(String::from("b.csv")));
        params.insert(String::from("yr"), ScalarValue::Int64(2025));

        let targets = extract_raw_table_sources_ex(
            "SELECT * FROM read_csv([$p1, $p2], header => true, delimiter = ';') AS c \
             WHERE year = $yr AND _file LIKE 'prod/%' ESCAPE '!' AND _format ILIKE 'csv'",
            &params,
        )
        .unwrap()
        .targets;
        assert_eq!(targets.len(), 1);
        let t = &targets[0];
        assert!(t.catalog_key.starts_with(crate::ir::TVF_KEY_PREFIX));
        assert!(matches!(
            &t.kind,
            RawSourceKind::TableFunc {
                name,
                positional,
                named,
                offset,
            } if name == "read_csv" && positional.len() == 1 && named.len() == 2 && *offset > 0
        ));
        assert!(t.single_table_prunable);
        assert_eq!(t.alias.as_deref(), Some("c"));
        assert_eq!(t.where_conjuncts.len(), 3);
        assert!(matches!(
            &t.where_conjuncts[0],
            RawPartExpr::Binary {
                op: BinaryOp::Eq,
                right,
                ..
            } if matches!(right.as_ref(), RawPartExpr::Lit(ScalarValue::Int64(2025)))
        ));
        assert!(matches!(
            &t.where_conjuncts[1],
            RawPartExpr::Pattern {
                kind: RawPartPatternKind::Like,
                escape: Some(_),
                negated: false,
                ..
            }
        ));
        assert!(matches!(
            &t.where_conjuncts[2],
            RawPartExpr::Pattern {
                kind: RawPartPatternKind::ILike,
                escape: None,
                negated: false,
                ..
            }
        ));

        // Duplicate canonical TVF refs (even via alias `with_filename` vs `filename`) deduplicate
        // and disable single-table pruning.
        let dup = extract_raw_table_sources_ex(
            "SELECT * FROM read_csv('a.csv', with_filename = true) WHERE year = 2024 \
             UNION ALL \
             SELECT * FROM read_csv('a.csv', filename => true)",
            &params,
        )
        .unwrap()
        .targets;
        assert_eq!(dup.len(), 1);
        assert!(!dup[0].single_table_prunable);
        assert!(dup[0].where_conjuncts.is_empty());

        // Missing `$param` inside scalar or ListLit reports `MissingParam`.
        let err = extract_raw_table_sources_ex("SELECT * FROM read_csv([$p1, $missing])", &params)
            .unwrap_err();
        assert!(matches!(
            err,
            TableExtractError::MissingParam { ref name, .. } if name == "missing"
        ));

        // Duplicate case-insensitive named argument reports `Semantic`.
        let err = extract_raw_table_sources_ex(
            "SELECT * FROM read_csv('a.csv', header = true, HEADER = false)",
            &params,
        )
        .unwrap_err();
        assert!(matches!(err, TableExtractError::Semantic(_)));

        // Non-constant expression (including `header == true`) reports `Semantic`.
        let err = extract_raw_table_sources_ex(
            "SELECT * FROM read_csv('a.csv', header == true)",
            &params,
        )
        .unwrap_err();
        assert!(matches!(err, TableExtractError::Semantic(_)));
        assert!(!format!("{err}").is_empty());
        assert!(core::error::Error::source(&err).is_some());

        // Canonical alias duplicates are rejected immediately in pre-bind extraction.
        for sql in [
            "SELECT * FROM read_csv('a.csv', filename = true, with_filename = false)",
            "SELECT * FROM read_csv('a.csv', union_by_name = true, null_missing_columns = false)",
            "SELECT * FROM read_sqlite('db.sqlite', table = 'a', sheet = 'b')",
        ] {
            let err = extract_raw_table_sources_ex(sql, &params).unwrap_err();
            assert!(
                matches!(err, TableExtractError::Semantic(ref se) if se.message.contains("duplicate named argument")),
                "sql={sql}: got {err:?}"
            );
        }
    }

    #[test]
    fn tvf_param_amplification_nested_lists_and_item_caps_are_rejected() {
        let mut params = BTreeMap::new();
        params.insert(String::from("big"), ScalarValue::Utf8("x".repeat(40_000)));
        // Repeated `$big` exceeds 64 KiB byte budget before cloning the second copy.
        let err = extract_raw_table_sources_ex("SELECT * FROM read_csv([$big, $big])", &params)
            .unwrap_err();
        assert!(matches!(
            err,
            TableExtractError::Semantic(ref se) if se.message.contains("maximum size")
        ));

        // Nested list literals and nested `$param` lists are rejected.
        let err_nest = extract_raw_table_sources_ex("SELECT * FROM read_csv([['a.csv']])", &params)
            .unwrap_err();
        assert!(matches!(
            err_nest,
            TableExtractError::Semantic(ref se) if se.message.contains("nested list")
        ));

        params.insert(
            String::from("nested"),
            ScalarValue::List(vec![ScalarValue::List(vec![ScalarValue::Utf8(
                String::from("a.csv"),
            )])]),
        );
        let err_pnest =
            extract_raw_table_sources_ex("SELECT * FROM read_csv($nested)", &params).unwrap_err();
        assert!(matches!(
            err_pnest,
            TableExtractError::Semantic(ref se) if se.message.contains("nested list")
        ));

        // > 64 list items rejected.
        let items: Vec<String> = (0..65).map(|i| format!("'f{i}.csv'")).collect();
        let sql_many = format!("SELECT * FROM read_csv([{}])", items.join(", "));
        let err_many = extract_raw_table_sources_ex(&sql_many, &params).unwrap_err();
        assert!(matches!(
            err_many,
            TableExtractError::Semantic(ref se) if se.message.contains("64 items")
        ));

        // > MAX_TVF_ARGS (64) empty-list arguments rejected up front.
        let empty_lists: Vec<&str> = (0..65).map(|_| "[]").collect();
        let sql_many_args = format!("SELECT * FROM read_csv({})", empty_lists.join(", "));
        let err_args = extract_raw_table_sources_ex(&sql_many_args, &params).unwrap_err();
        assert!(matches!(
            err_args,
            TableExtractError::Semantic(ref se) if se.message.contains("64 arguments")
        ));

        // Struct `$param` rejected cleanly.
        params.insert(
            String::from("st"),
            ScalarValue::Struct(vec![(Box::from("k"), ScalarValue::Int64(1))]),
        );
        let err_struct =
            extract_raw_table_sources_ex("SELECT * FROM read_csv($st)", &params).unwrap_err();
        assert!(matches!(
            err_struct,
            TableExtractError::Semantic(ref se) if se.message.contains("struct")
        ));
    }

    #[test]
    fn extract_raw_table_sources_ex_tracks_unshadowed_primary_references() {
        let empty = BTreeMap::new();
        for (sql, want_primary) in [
            ("SELECT * FROM read_csv('a.csv')", false),
            ("SELECT * FROM 'a.csv'", false),
            ("SELECT * FROM 'input'", false),
            ("SELECT * FROM _", true),
            ("SELECT * FROM read_csv('a.csv') JOIN _ ON a = b", true),
            (
                "SELECT * FROM read_csv('a.csv') WHERE id IN (SELECT id FROM _)",
                true,
            ),
            (
                "WITH _ AS (SELECT * FROM read_csv('a.csv')) SELECT * FROM _",
                false,
            ),
            (
                "WITH input AS (SELECT * FROM read_csv('a.csv')) SELECT * FROM input",
                false,
            ),
            ("WITH input AS (SELECT * FROM _) SELECT * FROM input", true),
            ("WITH t AS (SELECT 1) SELECT * FROM t, _", true),
            ("SELECT * FROM input", false),
            // WITH RECURSIVE UNION: anchor runs before CTE name is in scope; recursive branch
            // sees the CTE name; ORDER BY on the CTE runs after popping the recursive ref.
            (
                "WITH RECURSIVE _ AS (SELECT 1 AS n UNION ALL SELECT n + 1 FROM _ WHERE n < 3) SELECT * FROM _",
                false,
            ),
            (
                "WITH RECURSIVE _ AS (SELECT * FROM _ UNION ALL SELECT * FROM _) SELECT * FROM _",
                true,
            ),
            (
                "WITH RECURSIVE _ AS (SELECT * FROM _) SELECT * FROM _",
                true,
            ),
            (
                "WITH RECURSIVE _ AS (SELECT 1 AS n UNION ALL SELECT n + 1 FROM _ WHERE n < 3 ORDER BY (SELECT count(*) FROM _)) SELECT * FROM _",
                true,
            ),
        ] {
            let ex = extract_raw_table_sources_ex(sql, &empty).unwrap();
            assert_eq!(ex.references_primary, want_primary, "sql={sql}");
        }
    }
}
