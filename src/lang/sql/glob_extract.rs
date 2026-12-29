//! Pure `no_std + alloc` pre-bind AST extractor for string-literal SQL `FROM '<glob>'`
//! table factors and single-table `WHERE` conjuncts eligible for Hive partition pruning.

use alloc::boxed::Box;
use alloc::collections::BTreeMap;
use alloc::string::String;
use alloc::vec::Vec;

use crate::ir::{BinaryOp, UnaryOp};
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
    /// Constant SQL literal.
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
    /// Any expression outside the pure partition-pruning subset (never pruned).
    Unknown,
}

#[derive(Debug, Clone)]
pub(crate) struct RawGlobTarget {
    pub(crate) pattern: String,
    pub(crate) alias: Option<String>,
    pub(crate) where_conjuncts: Vec<RawPartExpr>,
    pub(crate) single_table_prunable: bool,
}

pub(crate) fn extract_raw_glob_targets(sql: &str) -> Result<Vec<RawGlobTarget>, SqlError> {
    let tokens = lex::tokenize(sql)?;
    let stmt = parse::parse_statement(&tokens, MAX_SQL_DEPTH)?;
    let mut state = ExtractState {
        targets: Vec::new(),
        index_by_key: BTreeMap::new(),
    };
    state.visit_stmt(&stmt);
    Ok(state.targets)
}

struct ExtractState {
    targets: Vec<RawGlobTarget>,
    index_by_key: BTreeMap<String, usize>,
}

impl ExtractState {
    fn record_target(
        &mut self,
        pattern: &str,
        alias: Option<&str>,
        conjuncts: Option<Vec<RawPartExpr>>,
    ) {
        let key = pattern.to_ascii_lowercase();
        if let Some(&idx) = self.index_by_key.get(&key) {
            // Pattern referenced multiple times (e.g. self-join or UNION branches):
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
        self.targets.push(RawGlobTarget {
            pattern: String::from(pattern),
            alias: alias.map(String::from),
            where_conjuncts,
            single_table_prunable,
        });
        self.index_by_key.insert(key, idx);
    }

    fn visit_stmt(&mut self, stmt: &Stmt) {
        match stmt {
            Stmt::With { ctes, body, .. } => {
                for c in ctes {
                    self.visit_stmt(&c.body);
                }
                self.visit_stmt(body);
            }
            Stmt::Select(sel) => self.visit_select(sel),
            Stmt::Values(rows) => {
                for row in rows {
                    for e in row {
                        self.visit_expr(e);
                    }
                }
            }
            Stmt::SetOp(so) => {
                self.visit_stmt(&so.left);
                self.visit_stmt(&so.right);
                for ob in &so.order_by {
                    self.visit_expr(&ob.expr);
                }
            }
            Stmt::Pivot(p) => self.visit_pivot(p),
            Stmt::Unpivot(u) => self.visit_table_ref(&u.input),
            Stmt::Describe(inner) | Stmt::Summarize(inner) | Stmt::Explain(_, inner) => {
                self.visit_stmt(inner);
            }
        }
    }

    fn visit_pivot(&mut self, p: &PivotStmt) {
        self.visit_table_ref(&p.input);
        self.visit_expr(&p.on_expr);
        for (e, _) in &p.aggs {
            self.visit_expr(e);
        }
        for e in &p.group_by {
            self.visit_expr(e);
        }
    }

    fn visit_select(&mut self, sel: &SelectStmt) {
        if let Some(TableRef::Factor {
            kind: TableFactor::Table(pattern, path, true),
            alias,
            col_aliases,
            ..
        }) = &sel.from
            && path.is_empty()
        {
            if col_aliases.is_empty() {
                let conjuncts = sel.where_expr.as_ref().map(|w| {
                    let mut out = Vec::new();
                    collect_and_conjuncts(w, &mut out);
                    out
                });
                self.record_target(pattern, alias.as_deref(), conjuncts);
            } else {
                self.record_target(pattern, None, None);
            }
        } else if let Some(from) = &sel.from {
            self.visit_table_ref(from);
        }

        for item in &sel.items {
            match item {
                SelectItem::Expr(e, _) => self.visit_expr(e),
                SelectItem::Wildcard { replace, .. } => {
                    for (e, _) in replace {
                        self.visit_expr(e);
                    }
                }
            }
        }
        if let Some(w) = &sel.where_expr {
            self.visit_expr(w);
        }
        if let GroupByClause::Items(items) = &sel.group_by {
            for item in items {
                match item {
                    GroupByItem::Expr(e) => self.visit_expr(e),
                    GroupByItem::Rollup(es) | GroupByItem::Cube(es) => {
                        for e in es {
                            self.visit_expr(e);
                        }
                    }
                    GroupByItem::GroupingSets(sets) => {
                        for set in sets {
                            for e in set {
                                self.visit_expr(e);
                            }
                        }
                    }
                }
            }
        }
        if let Some(h) = &sel.having {
            self.visit_expr(h);
        }
        for nw in &sel.windows {
            self.visit_window_clause(&nw.spec);
        }
        if let Some(q) = &sel.qualify {
            self.visit_expr(q);
        }
        for ob in &sel.order_by {
            self.visit_expr(&ob.expr);
        }
        if let DistinctClause::On(es) = &sel.distinct {
            for e in es {
                self.visit_expr(e);
            }
        }
    }

    fn visit_window_clause(&mut self, w: &WindowClause) {
        for e in &w.partition_by {
            self.visit_expr(e);
        }
        for ob in &w.order_by {
            self.visit_expr(&ob.expr);
        }
    }

    fn visit_table_ref(&mut self, tr: &TableRef) {
        match tr {
            TableRef::Factor { kind, .. } => match kind {
                TableFactor::Table(pattern, path, true) if path.is_empty() => {
                    self.record_target(pattern, None, None);
                }
                TableFactor::Table(..) => {}
                TableFactor::Subquery(sub, _) => self.visit_stmt(sub),
                TableFactor::Values(rows) => {
                    for row in rows {
                        for e in row {
                            self.visit_expr(e);
                        }
                    }
                }
                TableFactor::GenerateSeries(args) => {
                    for a in args {
                        self.visit_expr(a);
                    }
                }
                TableFactor::Unnest(e, _) => self.visit_expr(e),
                TableFactor::Embed(_, _, target) => {
                    if let Some(t) = target {
                        self.visit_stmt(t);
                    }
                }
                TableFactor::Pivot(p) => self.visit_pivot(p),
                TableFactor::Unpivot(u) => self.visit_table_ref(&u.input),
            },
            TableRef::Join {
                left,
                right,
                on,
                asof_tolerance,
                ..
            } => {
                self.visit_table_ref(left);
                self.visit_table_ref(right);
                if let Some(e) = on {
                    self.visit_expr(e);
                }
                if let Some(t) = asof_tolerance {
                    self.visit_expr(t);
                }
            }
        }
    }

    fn visit_expr(&mut self, expr: &SqlExpr) {
        match &expr.kind {
            ExprKind::Ident(..)
            | ExprKind::CompoundIdent(..)
            | ExprKind::Lit(_)
            | ExprKind::Interval(_)
            | ExprKind::Param(_) => {}
            ExprKind::Unary(_, inner)
            | ExprKind::Extract(_, inner)
            | ExprKind::Cast(inner, _, _) => {
                self.visit_expr(inner);
            }
            ExprKind::Binary(_, l, r)
            | ExprKind::Concat(l, r)
            | ExprKind::IsDistinctFrom(l, r, _) => {
                self.visit_expr(l);
                self.visit_expr(r);
            }
            ExprKind::Between(e, lo, hi, _) => {
                self.visit_expr(e);
                self.visit_expr(lo);
                self.visit_expr(hi);
            }
            ExprKind::InList(e, items, _) => {
                self.visit_expr(e);
                for it in items {
                    self.visit_expr(it);
                }
            }
            ExprKind::InSubquery(e, sub, _) => {
                self.visit_expr(e);
                self.visit_stmt(sub);
            }
            ExprKind::PatternPred(_, a, b, esc, _) => {
                self.visit_expr(a);
                self.visit_expr(b);
                if let Some(c) = esc {
                    self.visit_expr(c);
                }
            }
            ExprKind::Case(operand, arms, els) => {
                if let Some(op) = operand {
                    self.visit_expr(op);
                }
                for (w, t) in arms {
                    self.visit_expr(w);
                    self.visit_expr(t);
                }
                if let Some(e) = els {
                    self.visit_expr(e);
                }
            }
            ExprKind::Call {
                args, filter, over, ..
            } => {
                for a in args {
                    self.visit_expr(a);
                }
                if let Some(f) = filter {
                    self.visit_expr(f);
                }
                if let Some(w) = over {
                    self.visit_window_clause(w);
                }
            }
            ExprKind::Subquery(sub) | ExprKind::Exists(_, sub) => self.visit_stmt(sub),
            ExprKind::Quantified(e, _, _, sub) => {
                self.visit_expr(e);
                self.visit_stmt(sub);
            }
            ExprKind::ListLit(items) => {
                for it in items {
                    self.visit_expr(it);
                }
            }
            ExprKind::Embed(_, _, target) => {
                if let Some(t) = target {
                    self.visit_expr(t);
                }
            }
        }
    }
}

fn collect_and_conjuncts(expr: &SqlExpr, out: &mut Vec<RawPartExpr>) {
    if let ExprKind::Binary(BinaryOp::And, left, right) = &expr.kind {
        collect_and_conjuncts(left, out);
        collect_and_conjuncts(right, out);
    } else {
        out.push(lower_part_expr(expr));
    }
}

fn lower_part_expr(expr: &SqlExpr) -> RawPartExpr {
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
                expr: Box::new(lower_part_expr(inner)),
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
                left: Box::new(lower_part_expr(l)),
                right: Box::new(lower_part_expr(r)),
            },
            _ => RawPartExpr::Unknown,
        },
        ExprKind::IsDistinctFrom(l, r, negated) => RawPartExpr::IsDistinctFrom {
            left: Box::new(lower_part_expr(l)),
            right: Box::new(lower_part_expr(r)),
            negated: *negated,
        },
        ExprKind::Between(e, lo, hi, negated) => RawPartExpr::Between {
            expr: Box::new(lower_part_expr(e)),
            lo: Box::new(lower_part_expr(lo)),
            hi: Box::new(lower_part_expr(hi)),
            negated: *negated,
        },
        ExprKind::InList(e, list, negated) => RawPartExpr::InList {
            expr: Box::new(lower_part_expr(e)),
            list: list.iter().map(lower_part_expr).collect(),
            negated: *negated,
        },
        ExprKind::Cast(inner, ty, _) => RawPartExpr::Cast {
            expr: Box::new(lower_part_expr(inner)),
            ty: ty.clone(),
        },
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

        let mut st_no_cols = ExtractState {
            targets: Vec::new(),
            index_by_key: BTreeMap::new(),
        };
        st_no_cols.visit_select(&make_sel(Vec::new()));
        assert_eq!(st_no_cols.targets.len(), 1);
        assert!(st_no_cols.targets[0].single_table_prunable);
        assert_eq!(st_no_cols.targets[0].where_conjuncts.len(), 1);
        assert_eq!(st_no_cols.targets[0].alias.as_deref(), Some("l"));

        let mut st_with_cols = ExtractState {
            targets: Vec::new(),
            index_by_key: BTreeMap::new(),
        };
        st_with_cols.visit_select(&make_sel(vec![String::from("year"), String::from("val")]));
        assert_eq!(st_with_cols.targets.len(), 1);
        assert!(!st_with_cols.targets[0].single_table_prunable);
        assert!(st_with_cols.targets[0].where_conjuncts.is_empty());
        assert!(st_with_cols.targets[0].alias.is_none());
    }
}
