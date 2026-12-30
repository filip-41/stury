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

#[derive(Debug, Clone, PartialEq)]
pub(super) struct SetOpStmt {
    pub kind: SetOpKind,
    pub all: bool,
    pub by_name: bool,
    pub left: Stmt,
    pub right: Stmt,
    pub order_by: Vec<OrderByItem>,
    pub order_by_all: Option<(bool, Option<bool>)>,
    pub limit: Option<usize>,
    pub offset: usize,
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
    pub order_by: Vec<OrderByItem>,
    pub order_by_all: Option<(bool, Option<bool>)>,
    pub limit: Option<usize>,
    pub offset: usize,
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
pub(super) enum TableFactor {
    /// `(name, path, is_str_literal)`.
    Table(String, Vec<String>, bool),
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
        null_treatment: NullTreatment,
        filter: Option<Box<SqlExpr>>,
        over: Option<WindowClause>,
    },
    Extract(String, Box<SqlExpr>),
    Subquery(Box<Stmt>),
    Exists(bool, Box<Stmt>),
    Quantified(Box<SqlExpr>, BinaryOp, bool, Box<Stmt>),
    ListLit(Vec<SqlExpr>),
    Embed(String, String, Option<Box<SqlExpr>>),
}
