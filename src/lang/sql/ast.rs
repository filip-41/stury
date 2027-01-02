//! Compact analytical SQL AST lowered by [`super::bind`] into [`crate::ir::PlanArena`].

use alloc::boxed::Box;
use alloc::string::String;
use alloc::vec::Vec;

use crate::ir::{BinaryOp, JoinKind, NullTreatment, SetOpKind, UnaryOp, WindowFrame};
use crate::model::columnar::{LogicalType, ScalarValue};

#[derive(Debug, Clone, PartialEq)]
pub(super) enum Stmt {
    With {
        recursive: bool,
        ctes: Vec<Cte>,
        body: Box<Stmt>,
    },
    Select(Box<SelectStmt>),
    Values(Vec<Vec<SqlExpr>>),
    SetOp(Box<SetOpStmt>),
    Pivot(Box<PivotStmt>),
    Unpivot(Box<UnpivotStmt>),
    Describe(Box<Stmt>),
    Summarize(Box<Stmt>),
    Explain(bool, Box<Stmt>),
}

#[derive(Debug, Clone, Default, PartialEq)]
pub(super) struct OrderLimit {
    pub order_by: Vec<OrderByItem>,
    pub order_by_all: Option<(bool, Option<bool>)>,
    pub limit: Option<usize>,
    pub offset: usize,
}

#[derive(Debug, Clone, PartialEq)]
pub(super) struct SetOpStmt {
    pub kind: SetOpKind,
    pub all: bool,
    pub by_name: bool,
    pub left: Stmt,
    pub right: Stmt,
    pub order_limit: OrderLimit,
}

#[derive(Debug, Clone, PartialEq)]
pub(super) struct Cte {
    pub name: String,
    pub columns: Vec<String>,
    pub using_key: Vec<String>,
    pub body: Stmt,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub(super) enum DistinctClause {
    #[default]
    None,
    All,
    On(Vec<SqlExpr>),
}

#[derive(Debug, Clone, Default, PartialEq)]
pub(super) struct SelectStmt {
    pub distinct: DistinctClause,
    pub items: Vec<SelectItem>,
    pub from: Option<TableRef>,
    pub where_expr: Option<SqlExpr>,
    pub group_by: GroupByClause,
    pub having: Option<SqlExpr>,
    pub windows: Vec<NamedWindow>,
    pub qualify: Option<SqlExpr>,
    pub order_limit: OrderLimit,
}

#[derive(Debug, Clone, PartialEq)]
pub(super) enum SelectItem {
    Expr(SqlExpr, Option<String>),
    Wildcard {
        table: Option<String>,
        exclude: Vec<String>,
        replace: Vec<(SqlExpr, String)>,
        rename: Vec<(String, String, usize)>,
    },
}

impl SelectItem {
    pub(super) fn wildcard(table: Option<String>) -> Self {
        Self::Wildcard {
            table,
            exclude: Vec::new(),
            replace: Vec::new(),
            rename: Vec::new(),
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq)]
pub(super) enum GroupByClause {
    #[default]
    None,
    All,
    Items(Vec<GroupByItem>),
}

#[derive(Debug, Clone, PartialEq)]
pub(super) enum GroupByItem {
    Expr(SqlExpr),
    Rollup(Vec<SqlExpr>),
    Cube(Vec<SqlExpr>),
    GroupingSets(Vec<Vec<SqlExpr>>),
}

#[derive(Debug, Clone, PartialEq)]
pub(super) struct NamedWindow {
    pub name: String,
    pub spec: WindowClause,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub(super) struct WindowClause {
    pub base_name: Option<String>,
    pub partition_by: Vec<SqlExpr>,
    pub order_by: Vec<OrderByItem>,
    pub frame: Option<WindowFrame>,
}

#[derive(Debug, Clone, PartialEq)]
pub(super) struct OrderByItem {
    pub expr: SqlExpr,
    pub descending: bool,
    pub nulls_first: Option<bool>,
}

#[derive(Debug, Clone, PartialEq)]
pub(super) struct TableFuncArg {
    pub name: Option<String>,
    pub value: SqlExpr,
    pub offset: usize,
}

#[derive(Debug, Clone, PartialEq)]
pub(super) enum TableFactor {
    /// `(name, path, is_str_literal)`.
    Table(String, Vec<String>, bool),
    TableFunc {
        name: String,
        args: Vec<TableFuncArg>,
        offset: usize,
    },
    Subquery(Box<Stmt>, bool),
    Values(Vec<Vec<SqlExpr>>),
    GenerateSeries(Vec<SqlExpr>),
    Unnest(SqlExpr, bool),
    Embed(String, String, Option<Box<Stmt>>),
    Pivot(Box<PivotStmt>),
    Unpivot(Box<UnpivotStmt>),
}

#[derive(Debug, Clone, PartialEq)]
pub(super) enum TableRef {
    Factor {
        kind: TableFactor,
        alias: Option<String>,
        col_aliases: Vec<String>,
        offset: usize,
    },
    Join {
        left: Box<TableRef>,
        right: Box<TableRef>,
        kind: JoinKind,
        natural: bool,
        cross: bool,
        on: Option<SqlExpr>,
        using: Vec<String>,
        asof_tolerance: Option<SqlExpr>,
        offset: usize,
    },
}

#[derive(Debug, Clone, PartialEq)]
pub(super) struct PivotStmt {
    pub input: TableRef,
    pub on_expr: SqlExpr,
    pub in_values: Vec<ScalarValue>,
    pub aggs: Vec<(SqlExpr, Option<String>)>,
    pub group_by: Vec<SqlExpr>,
    pub offset: usize,
}

#[derive(Debug, Clone, PartialEq)]
pub(super) struct UnpivotStmt {
    pub input: TableRef,
    pub on_cols: Vec<String>,
    pub name_col: String,
    pub value_col: String,
    pub include_nulls: bool,
    pub offset: usize,
}

#[derive(Debug, Clone, PartialEq)]
pub(super) struct CallOrderBy(pub(super) Vec<OrderByItem>);

#[derive(Debug, Clone, PartialEq)]
pub(super) struct SqlExpr {
    pub kind: ExprKind,
    pub offset: usize,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum PatternKind {
    Like,
    ILike,
    SimilarTo,
}

#[derive(Debug, Clone, PartialEq)]
pub(super) enum ExprKind {
    Ident(String, bool),
    CompoundIdent(Vec<(String, bool)>),
    /// Binder-internal direct column index into the active [`super::bind::Scope`] (emitted by
    /// `SELECT *` expansion so unaliased joined columns never hit false name ambiguity).
    BoundColIdx(usize),
    Lit(ScalarValue),
    Interval(crate::ir::FrameInterval),
    Param(String),
    Unary(UnaryOp, Box<SqlExpr>),
    Binary(BinaryOp, Box<SqlExpr>, Box<SqlExpr>),
    Concat(Box<SqlExpr>, Box<SqlExpr>),
    IsDistinctFrom(Box<SqlExpr>, Box<SqlExpr>, bool),
    Between(Box<SqlExpr>, Box<SqlExpr>, Box<SqlExpr>, bool),
    InList(Box<SqlExpr>, Vec<SqlExpr>, bool),
    InSubquery(Box<SqlExpr>, Box<Stmt>, bool),
    PatternPred(
        PatternKind,
        Box<SqlExpr>,
        Box<SqlExpr>,
        Option<Box<SqlExpr>>,
        bool,
    ),
    Cast(Box<SqlExpr>, LogicalType, bool),
    Case(
        Option<Box<SqlExpr>>,
        Vec<(SqlExpr, SqlExpr)>,
        Option<Box<SqlExpr>>,
    ),
    Call {
        name: String,
        args: Vec<SqlExpr>,
        star: bool,
        distinct: bool,
        order_by: Option<Box<CallOrderBy>>,
        null_treatment: NullTreatment,
        filter: Option<Box<SqlExpr>>,
        over: Option<Box<WindowClause>>,
    },
    Extract(String, Box<SqlExpr>),
    Subquery(Box<Stmt>),
    Exists(bool, Box<Stmt>),
    Quantified(Box<SqlExpr>, BinaryOp, bool, Box<Stmt>),
    ListLit(Vec<SqlExpr>),
    Embed(String, String, Option<Box<SqlExpr>>),
}

macro_rules! walk_expr_children {
    ($kind:expr, $iter:ident, $opt:ident, $b:ident, $oe:ident, $f:expr) => {
        match $kind {
            ExprKind::Unary(_, arg)
            | ExprKind::Cast(arg, ..)
            | ExprKind::Extract(_, arg)
            | ExprKind::InSubquery(arg, _, _)
            | ExprKind::Quantified(arg, _, _, _) => $f(arg.$b()),
            ExprKind::Binary(_, lhs, rhs)
            | ExprKind::Concat(lhs, rhs)
            | ExprKind::IsDistinctFrom(lhs, rhs, _) => {
                $f(lhs.$b());
                $f(rhs.$b());
            }
            ExprKind::Between(arg, lo, hi, _) => {
                for c in [arg.$b(), lo.$b(), hi.$b()] {
                    $f(c);
                }
            }
            ExprKind::InList(arg, list, _) => {
                $f(arg.$b());
                for c in list.$iter() {
                    $f(c);
                }
            }
            ExprKind::PatternPred(_, arg, pattern, escape, _) => {
                $f(arg.$b());
                $f(pattern.$b());
                if let Some(e) = escape.$opt() {
                    $f(e.$b());
                }
            }
            ExprKind::Case(operand, when_then, else_expr) => {
                if let Some(o) = operand.$opt() {
                    $f(o.$b());
                }
                for (w, t) in when_then.$iter() {
                    $f(w);
                    $f(t);
                }
                if let Some(e) = else_expr.$opt() {
                    $f(e.$b());
                }
            }
            ExprKind::Call {
                args,
                order_by,
                filter,
                over,
                ..
            } => {
                for c in args.$iter() {
                    $f(c);
                }
                if let Some(ob) = order_by.$opt() {
                    for o in ob.0.$iter() {
                        $f(o.$oe());
                    }
                }
                if let Some(flt) = filter.$opt() {
                    $f(flt.$b());
                }
                if let Some(ov) = over.$opt() {
                    for c in ov.partition_by.$iter() {
                        $f(c);
                    }
                    for o in ov.order_by.$iter() {
                        $f(o.$oe());
                    }
                }
            }
            ExprKind::ListLit(items) => {
                for c in items.$iter() {
                    $f(c);
                }
            }
            ExprKind::Embed(_, _, Some(target)) => $f(target.$b()),
            _ => {}
        }
    };
}

impl OrderByItem {
    #[inline]
    fn expr_ref(&self) -> &SqlExpr {
        &self.expr
    }
    #[inline]
    fn expr_mut(&mut self) -> &mut SqlExpr {
        &mut self.expr
    }
}

pub(super) fn visit_sql_expr(expr: &SqlExpr, f: &mut impl FnMut(&SqlExpr) -> bool) {
    if f(expr) {
        walk_expr_children!(&expr.kind, iter, as_ref, as_ref, expr_ref, |c| {
            visit_sql_expr(c, f)
        });
    }
}

pub(super) fn visit_sql_expr_mut(expr: &mut SqlExpr, f: &mut impl FnMut(&mut SqlExpr) -> bool) {
    if f(expr) {
        walk_expr_children!(&mut expr.kind, iter_mut, as_mut, as_mut, expr_mut, |c| {
            visit_sql_expr_mut(c, f);
        });
    }
}
