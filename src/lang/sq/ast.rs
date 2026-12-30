//! Flat abstract syntax tree for the `sq` query, validation, and document-update language.

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::collections::BTreeSet;
use alloc::string::String;
use alloc::vec::Vec;

pub(crate) use crate::ir::{EmbedMode, FrameBound, FrameExclude, FrameKind, JoinKind, WindowFrame};

/// Byte span `(start, end)` in the source file.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub(crate) struct Span {
    pub(crate) start: usize,
    pub(crate) end: usize,
}

impl Span {
    #[inline]
    #[must_use]
    pub(crate) const fn new(start: usize, end: usize) -> Self {
        Self { start, end }
    }
}

/// Top-level `sq` program parsed from source.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Program {
    pub(crate) decls: Vec<Decl>,
    pub(crate) body: ProgramBody,
}

/// Top-level body kind of a `sq` program.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum ProgramBody {
    Expr(Expr),
    Update(Vec<UpdateItem>),
    Check(Vec<CheckItem>),
    ShapeOnly,
}

/// Top-level declaration (`import`, `include`, `shape`, `input:`, `source`, `let`, `def`).
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum Decl {
    Import {
        path: String,
        alias: String,
        span: Span,
    },
    Include {
        path: String,
        span: Span,
    },
    Shape(ShapeDecl),
    InputType {
        ty: TypeExpr,
        span: Span,
    },
    Source(SourceDecl),
    Let {
        pat: Pattern,
        ty: Option<TypeExpr>,
        value: Expr,
        span: Span,
    },
    Def(DefDecl),
}

/// Named structural `shape` declaration.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct ShapeDecl {
    pub(crate) name: String,
    pub(crate) fields: Vec<ShapeField>,
    pub(crate) open: bool,
    pub(crate) span: Span,
}

/// Single field in a `shape` or inline object type.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct ShapeField {
    pub(crate) name: String,
    pub(crate) optional: bool,
    pub(crate) ty: TypeExpr,
    pub(crate) span: Span,
}

/// External `source` declaration.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct SourceDecl {
    pub(crate) name: String,
    pub(crate) ty: Option<TypeExpr>,
    pub(crate) init: SourceInit,
    pub(crate) span: Span,
}

/// Initializer for a `source` declaration.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum SourceInit {
    Path(String),
    Provider { name: String, args: Vec<Expr> },
}

/// Function definition (`def name(params...)[: ret_ty] = body`).
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct DefDecl {
    pub(crate) name: String,
    pub(crate) params: Vec<DefParam>,
    pub(crate) ret_ty: Option<TypeExpr>,
    pub(crate) body: Expr,
    pub(crate) span: Span,
}

/// Parameter of a `def` function.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct DefParam {
    pub(crate) name: String,
    pub(crate) ty: Option<TypeExpr>,
    pub(crate) span: Span,
}

/// Type expression for `shape`, `input:`, `source`, `let`, and `def`.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum TypeExpr {
    Prim(PrimType),
    Any,
    Seq,
    Named { alias: Option<String>, name: String },
    List(Box<TypeExpr>),
    Map(Box<TypeExpr>),
    InlineObj { fields: Vec<ShapeField>, open: bool },
    Nullable(Box<TypeExpr>),
    Union(Vec<TypeExpr>),
}

/// Primitive scalar type keywords in `sq`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub(crate) enum PrimType {
    Bool,
    Int,
    Float,
    Number,
    String,
    Bytes,
    Date,
    Time,
    DateTime,
}

/// Literal scalar value in the AST.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum Literal {
    Null,
    Absent,
    Bool(bool),
    Int(i64),
    BigInt(String),
    Float(f64),
    Str(String),
}

impl Literal {
    #[inline]
    pub(crate) fn to_scalar(&self) -> Option<crate::model::columnar::ScalarValue> {
        use crate::model::columnar::ScalarValue;
        Some(match self {
            Self::Null => ScalarValue::Null,
            Self::Absent => ScalarValue::Absent,
            Self::Bool(b) => ScalarValue::Bool(*b),
            Self::Int(v) => ScalarValue::Int64(*v),
            Self::Float(f) => ScalarValue::Float64(*f),
            Self::Str(s) => ScalarValue::Utf8(s.clone()),
            Self::BigInt(_) => return None,
        })
    }
}

/// Pattern literal kind (`~r`, `~g`, `~p`, `~peg`).
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum PatternLit {
    Regex {
        source: String,
        flags: String,
        typed_captures: Vec<(String, String)>,
    },
    Glob(String),
    Struct(Box<Pattern>),
    Peg {
        source: String,
        raw: bool,
    },
}

/// Unified pattern used across `match`, `~p{...}`, `let`, and `for`/`join` destructuring.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Pattern {
    pub(crate) kind: PatternKind,
    pub(crate) span: Span,
}

/// Pattern variants.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum PatternKind {
    Wildcard,
    Absent,
    Bind(String),
    Lit(Literal),
    Array {
        items: Vec<Pattern>,
        rest: Option<Option<String>>,
    },
    Object {
        fields: Vec<(String, Pattern)>,
        rest: Option<Option<String>>,
    },
    PatLit(PatternLit),
    Or(Vec<Pattern>),
}

/// Part of an interpolated `f"..."` / `f'...'` string literal.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum FStrPart {
    Lit(String),
    Expr(Expr),
}

/// Unary operator (`-x`, `not x`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub(crate) enum UnaryOp {
    Neg,
    Not,
}

/// Binary operator.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub(crate) enum BinOp {
    Add,
    Sub,
    Mul,
    Div,
    Mod,
    Coalesce,
    Eq,
    Ne,
    Lt,
    Le,
    Gt,
    Ge,
    In,
    NotIn,
    Same,
    Is,
    And,
    Or,
}

/// Element inside an array literal `[a, ...seq]`.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum ArrayItem {
    Elem(Expr),
    Spread(Expr),
}

/// Entry inside an object literal `{ k: v, [dyn]: v, shorthand, ...spread }`.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum ObjectItem {
    KeyVal { key: String, value: Expr },
    Computed { key: Expr, value: Expr },
    Spread(Expr),
}

/// Single entry inside `with { @fact: v, &attr: v }`.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct FactEntry {
    pub(crate) name: String,
    pub(crate) is_attr: bool,
    pub(crate) value: Expr,
    pub(crate) span: Span,
}

/// Sort key clause in `order by`.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct OrderKey {
    pub(crate) expr: Expr,
    pub(crate) desc: bool,
    pub(crate) nulls_first: Option<bool>,
}

/// Body clause inside a `for` block.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum ForClause {
    Let {
        pat: Pattern,
        ty: Option<TypeExpr>,
        value: Expr,
        span: Span,
    },
    Where {
        cond: Expr,
        span: Span,
    },
    Join {
        kind: JoinKind,
        pat: Pattern,
        source: Expr,
        on: Expr,
        span: Span,
    },
}

/// Terminal of a `for` block.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum ForTerminal {
    Yield(Expr),
    For(Box<ForBlock>),
    Group(Box<GroupBlock>),
}

/// `for pat in source [where cond] { clauses... [order by ...] [limit ...] [offset ...] terminal }`
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct ForBlock {
    pub(crate) pat: Pattern,
    pub(crate) source: Expr,
    pub(crate) header_where: Option<Expr>,
    pub(crate) clauses: Vec<ForClause>,
    pub(crate) order_by: Vec<OrderKey>,
    pub(crate) limit: Option<Expr>,
    pub(crate) offset: Option<Expr>,
    pub(crate) terminal: ForTerminal,
    pub(crate) span: Span,
}

/// Single key in a `group ... by` clause.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct GroupKey {
    pub(crate) alias: Option<String>,
    pub(crate) expr: Expr,
    pub(crate) span: Span,
}

/// Grouping specification (`by`, `rollup`, `cube`, `grouping_sets`).
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum GroupByMode {
    Plain(Vec<GroupKey>),
    Rollup(Vec<GroupKey>),
    Cube(Vec<GroupKey>),
    GroupingSets {
        keys: Vec<GroupKey>,
        sets: Vec<Vec<usize>>,
    },
}

/// `group [pat in source] [by ...] into rows [where cond] { clauses... yield expr }`
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct GroupBlock {
    pub(crate) source: Option<(Pattern, Expr)>,
    pub(crate) nested_item: Option<Expr>,
    pub(crate) by: GroupByMode,
    pub(crate) into_name: String,
    pub(crate) header_where: Option<Expr>,
    pub(crate) clauses: Vec<ForClause>,
    pub(crate) order_by: Vec<OrderKey>,
    pub(crate) limit: Option<Expr>,
    pub(crate) offset: Option<Expr>,
    pub(crate) yield_expr: Expr,
    pub(crate) span: Span,
}

/// Single arm in a `match` expression.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct MatchArm {
    pub(crate) pat: Pattern,
    pub(crate) guard: Option<Expr>,
    pub(crate) body: Expr,
    pub(crate) span: Span,
}

/// `match subject { arm, ... }`
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct MatchExpr {
    pub(crate) subject: Expr,
    pub(crate) arms: Vec<MatchArm>,
    pub(crate) span: Span,
}

/// Declarative `over (...)` window expression.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct WindowExpr {
    pub(crate) func: String,
    pub(crate) args: Vec<Expr>,
    pub(crate) ignore_nulls: bool,
    pub(crate) partition_by: Vec<Expr>,
    pub(crate) order_by: Vec<OrderKey>,
    pub(crate) frame: Option<WindowFrame>,
    pub(crate) span: Span,
}

/// Cross-language embedded query `~lang[(target)][:mode][#...]{...}[#...]`.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct EmbedExpr {
    pub(crate) lang: String,
    pub(crate) target: Option<Box<Expr>>,
    pub(crate) mode: EmbedMode,
    pub(crate) raw: bool,
    pub(crate) body: String,
    pub(crate) span: Span,
}

/// Expression AST node.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Expr {
    pub(crate) kind: ExprKind,
    pub(crate) span: Span,
}

impl FactEntry {
    #[inline]
    fn value_ref(&self) -> &Expr {
        &self.value
    }
    #[inline]
    fn value_mut(&mut self) -> &mut Expr {
        &mut self.value
    }
}

impl OrderKey {
    #[inline]
    fn expr_ref(&self) -> &Expr {
        &self.expr
    }
    #[inline]
    fn expr_mut(&mut self) -> &mut Expr {
        &mut self.expr
    }
}

macro_rules! walk_sq_expr_children {
    ($kind:expr, $iter:ident, $opt:ident, $b:ident, $fe:ident, $oe:ident, $f:expr) => {
        match $kind {
            ExprKind::Unary { expr, .. }
            | ExprKind::ProjectAll(expr)
            | ExprKind::Field { base: expr, .. }
            | ExprKind::FactStep { base: expr, .. } => $f(expr.$b()),
            ExprKind::Binary { lhs, rhs, .. }
            | ExprKind::Index {
                base: lhs,
                index: rhs,
                ..
            } => {
                $f(lhs.$b());
                $f(rhs.$b());
            }
            ExprKind::Slice { base, lo, hi, .. } => {
                $f(base.$b());
                if let Some(e) = lo.$opt() {
                    $f(e.$b());
                }
                if let Some(e) = hi.$opt() {
                    $f(e.$b());
                }
            }
            ExprKind::If { branches, else_br } => {
                for (c, b) in branches.$iter() {
                    $f(c);
                    $f(b);
                }
                if let Some(eb) = else_br.$opt() {
                    $f(eb.$b());
                }
            }
            ExprKind::Array(xs) => {
                for ArrayItem::Elem(x) | ArrayItem::Spread(x) in xs.$iter() {
                    $f(x);
                }
            }
            ExprKind::Object(xs) => {
                for it in xs.$iter() {
                    match it {
                        ObjectItem::KeyVal { value, .. } | ObjectItem::Spread(value) => $f(value),
                        ObjectItem::Computed { key, value } => {
                            $f(key);
                            $f(value);
                        }
                    }
                }
            }
            ExprKind::Call { callee, args } => {
                $f(callee.$b());
                for a in args.$iter() {
                    $f(a);
                }
            }
            ExprKind::FStr(parts) => {
                for p in parts.$iter() {
                    if let FStrPart::Expr(x) = p {
                        $f(x);
                    }
                }
            }
            ExprKind::WithFacts { base, entries } => {
                $f(base.$b());
                for fe in entries.$iter() {
                    $f(fe.$fe());
                }
            }
            ExprKind::Embed(em) => {
                if let Some(t) = em.target.$opt() {
                    $f(t.$b());
                }
            }
            ExprKind::Window(w) => {
                for a in w.args.$iter() {
                    $f(a);
                }
                for p in w.partition_by.$iter() {
                    $f(p);
                }
                for ok in w.order_by.$iter() {
                    $f(ok.$oe());
                }
            }
            _ => {}
        }
    };
}

impl Expr {
    #[inline]
    #[must_use]
    pub(crate) const fn new(kind: ExprKind, span: Span) -> Self {
        Self { kind, span }
    }

    /// Visits every direct sub-expression child of this expression node (shallow — does not cross
    /// into nested `For`/`Group`/`Match`/`Lambda`/`DocUpdate` scopes).
    pub(crate) fn for_each_child<'a>(&'a self, f: &mut impl FnMut(&'a Expr)) {
        walk_sq_expr_children!(&self.kind, iter, as_ref, as_ref, value_ref, expr_ref, f);
    }

    /// Mutably visits every direct sub-expression child of this expression node (shallow — does
    /// not cross into nested `For`/`Group`/`Match`/`Lambda`/`DocUpdate` scopes).
    pub(crate) fn for_each_child_mut(&mut self, f: &mut impl FnMut(&mut Expr)) {
        walk_sq_expr_children!(
            &mut self.kind,
            iter_mut,
            as_mut,
            as_mut,
            value_mut,
            expr_mut,
            f
        );
    }
}

/// Expression variants.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum ExprKind {
    Lit(Literal),
    Ident(String),
    FStr(Vec<FStrPart>),
    Array(Vec<ArrayItem>),
    Object(Vec<ObjectItem>),
    Unary {
        op: UnaryOp,
        expr: Box<Expr>,
    },
    Binary {
        op: BinOp,
        lhs: Box<Expr>,
        rhs: Box<Expr>,
    },
    If {
        branches: Vec<(Expr, Expr)>,
        else_br: Option<Box<Expr>>,
    },
    Field {
        base: Box<Expr>,
        name: String,
        optional: bool,
    },
    Index {
        base: Box<Expr>,
        index: Box<Expr>,
        optional: bool,
    },
    Slice {
        base: Box<Expr>,
        lo: Option<Box<Expr>>,
        hi: Option<Box<Expr>>,
        optional: bool,
    },
    ProjectAll(Box<Expr>),
    FactStep {
        base: Box<Expr>,
        name: String,
        is_attr: bool,
    },
    WithFacts {
        base: Box<Expr>,
        entries: Vec<FactEntry>,
    },
    Call {
        callee: Box<Expr>,
        args: Vec<Expr>,
    },
    Lambda {
        params: Vec<String>,
        body: Box<Expr>,
    },
    For(Box<ForBlock>),
    Group(Box<GroupBlock>),
    Match(Box<MatchExpr>),
    PatternLit(PatternLit),
    Embed(EmbedExpr),
    Window(Box<WindowExpr>),
    DocUpdate {
        target: Box<Expr>,
        items: Vec<UpdateItem>,
    },
}

impl Drop for Expr {
    fn drop(&mut self) {
        let mut stack = Vec::new();
        let push_expr = |stack: &mut Vec<Expr>, e: Expr| {
            if !matches!(e.kind, ExprKind::Lit(_) | ExprKind::Ident(_)) {
                stack.push(e);
            }
        };
        let drain_kind = |kind: ExprKind, stack: &mut Vec<Expr>| match kind {
            ExprKind::Lit(_) | ExprKind::Ident(_) | ExprKind::PatternLit(_) => {}
            ExprKind::FStr(parts) => {
                for p in parts {
                    if let FStrPart::Expr(e) = p {
                        push_expr(stack, e);
                    }
                }
            }
            ExprKind::Array(items) => {
                for it in items {
                    match it {
                        ArrayItem::Elem(e) | ArrayItem::Spread(e) => push_expr(stack, e),
                    }
                }
            }
            ExprKind::Object(items) => {
                for it in items {
                    match it {
                        ObjectItem::KeyVal { value, .. } | ObjectItem::Spread(value) => {
                            push_expr(stack, value);
                        }
                        ObjectItem::Computed { key, value } => {
                            push_expr(stack, key);
                            push_expr(stack, value);
                        }
                    }
                }
            }
            ExprKind::Unary { expr, .. }
            | ExprKind::Field { base: expr, .. }
            | ExprKind::ProjectAll(expr)
            | ExprKind::FactStep { base: expr, .. }
            | ExprKind::Lambda { body: expr, .. } => push_expr(stack, *expr),
            ExprKind::Binary { lhs, rhs, .. }
            | ExprKind::Index {
                base: lhs,
                index: rhs,
                ..
            } => {
                push_expr(stack, *lhs);
                push_expr(stack, *rhs);
            }
            ExprKind::Slice { base, lo, hi, .. } => {
                push_expr(stack, *base);
                if let Some(e) = lo {
                    push_expr(stack, *e);
                }
                if let Some(e) = hi {
                    push_expr(stack, *e);
                }
            }
            ExprKind::If { branches, else_br } => {
                for (c, b) in branches {
                    push_expr(stack, c);
                    push_expr(stack, b);
                }
                if let Some(e) = else_br {
                    push_expr(stack, *e);
                }
            }
            ExprKind::WithFacts { base, entries } => {
                push_expr(stack, *base);
                for ent in entries {
                    push_expr(stack, ent.value);
                }
            }
            ExprKind::Call { callee, args } => {
                push_expr(stack, *callee);
                for a in args {
                    push_expr(stack, a);
                }
            }
            ExprKind::Embed(em) => {
                if let Some(t) = em.target {
                    push_expr(stack, *t);
                }
            }
            ExprKind::Window(w) => {
                for a in w.args {
                    push_expr(stack, a);
                }
                for p in w.partition_by {
                    push_expr(stack, p);
                }
                for ok in w.order_by {
                    push_expr(stack, ok.expr);
                }
            }
            ExprKind::For(fb) => {
                push_expr(stack, fb.source);
                if let Some(w) = fb.header_where {
                    push_expr(stack, w);
                }
                for cl in fb.clauses {
                    match cl {
                        ForClause::Let { value, .. } => push_expr(stack, value),
                        ForClause::Where { cond, .. } => push_expr(stack, cond),
                        ForClause::Join { source, on, .. } => {
                            push_expr(stack, source);
                            push_expr(stack, on);
                        }
                    }
                }
                for ok in fb.order_by {
                    push_expr(stack, ok.expr);
                }
                if let Some(l) = fb.limit {
                    push_expr(stack, l);
                }
                if let Some(o) = fb.offset {
                    push_expr(stack, o);
                }
                match fb.terminal {
                    ForTerminal::Yield(e) => push_expr(stack, e),
                    ForTerminal::For(inner) => {
                        push_expr(stack, Expr::new(ExprKind::For(inner), Span::new(0, 0)))
                    }
                    ForTerminal::Group(gb) => {
                        push_expr(stack, Expr::new(ExprKind::Group(gb), Span::new(0, 0)))
                    }
                }
            }
            ExprKind::Group(gb) => {
                if let Some((_, src)) = gb.source {
                    push_expr(stack, src);
                }
                if let Some(ni) = gb.nested_item {
                    push_expr(stack, ni);
                }
                match gb.by {
                    GroupByMode::Plain(ks)
                    | GroupByMode::Rollup(ks)
                    | GroupByMode::Cube(ks)
                    | GroupByMode::GroupingSets { keys: ks, .. } => {
                        for k in ks {
                            push_expr(stack, k.expr);
                        }
                    }
                }
                if let Some(hw) = gb.header_where {
                    push_expr(stack, hw);
                }
                for cl in gb.clauses {
                    match cl {
                        ForClause::Let { value, .. } => push_expr(stack, value),
                        ForClause::Where { cond, .. } => push_expr(stack, cond),
                        ForClause::Join { source, on, .. } => {
                            push_expr(stack, source);
                            push_expr(stack, on);
                        }
                    }
                }
                for ok in gb.order_by {
                    push_expr(stack, ok.expr);
                }
                if let Some(l) = gb.limit {
                    push_expr(stack, l);
                }
                if let Some(o) = gb.offset {
                    push_expr(stack, o);
                }
                push_expr(stack, gb.yield_expr);
            }
            ExprKind::Match(m) => {
                push_expr(stack, m.subject);
                for arm in m.arms {
                    if let Some(g) = arm.guard {
                        push_expr(stack, g);
                    }
                    push_expr(stack, arm.body);
                }
            }
            ExprKind::DocUpdate { target, items } => {
                push_expr(stack, *target);
                drop(items);
            }
        };
        let first = core::mem::replace(&mut self.kind, ExprKind::Lit(Literal::Null));
        drain_kind(first, &mut stack);
        while let Some(mut cur) = stack.pop() {
            let k = core::mem::replace(&mut cur.kind, ExprKind::Lit(Literal::Null));
            drain_kind(k, &mut stack);
        }
    }
}

/// Step in an update lvalue path (`input.a[0].@comment`).
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum LValueStep {
    Field(String),
    Index(Expr),
    Fact(String),
    Attr(String),
}

/// Target lvalue for `update { ... }` verbs.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct LValue {
    pub(crate) root: String,
    pub(crate) steps: Vec<LValueStep>,
    pub(crate) span: Span,
}

/// Insert/move relative placement (`before` / `after`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub(crate) enum RelPos {
    Before,
    After,
}

/// Statement inside `update { ... }` or `doc update { ... }`.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum UpdateItem {
    Let {
        pat: Pattern,
        ty: Option<TypeExpr>,
        value: Expr,
        span: Span,
    },
    Where {
        cond: Expr,
        span: Span,
    },
    For {
        pat: Pattern,
        source: Expr,
        header_where: Option<Expr>,
        items: Vec<UpdateItem>,
        span: Span,
    },
    Set {
        optional: bool,
        target: LValue,
        value: Expr,
        span: Span,
    },
    Drop {
        target: LValue,
        span: Span,
    },
    Rename {
        target: LValue,
        new_key: String,
        span: Span,
    },
    Insert {
        key: Option<String>,
        value: Expr,
        pos: RelPos,
        anchor: LValue,
        span: Span,
    },
    Move {
        target: LValue,
        pos: RelPos,
        anchor: LValue,
        span: Span,
    },
    Append {
        target: LValue,
        value: Expr,
        span: Span,
    },
    Prepend {
        target: LValue,
        value: Expr,
        span: Span,
    },
    Merge {
        target: LValue,
        value: Expr,
        span: Span,
    },
}

/// Statement inside a `check { ... }` block.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum CheckItem {
    Let {
        pat: Pattern,
        ty: Option<TypeExpr>,
        value: Expr,
        span: Span,
    },
    Where {
        cond: Expr,
        span: Span,
    },
    Rule {
        is_warn: bool,
        on_view: Option<Expr>,
        cond: Expr,
        message: Option<Expr>,
        span: Span,
    },
    For {
        pat: Pattern,
        source: Expr,
        header_where: Option<Expr>,
        items: Vec<CheckItem>,
        span: Span,
    },
}

// ---------------------------------------------------------------------------
// Shared pattern-binding extraction helpers (used by both `check` and `lower_vm`)
// ---------------------------------------------------------------------------

pub(crate) fn collect_pat_vars(pat: &Pattern) -> BTreeSet<String> {
    let mut out = Vec::new();
    collect_pat_names(pat, &mut out);
    out.into_iter().collect()
}

pub(crate) fn collect_pat_vars_into(pat: &Pattern, out: &mut BTreeSet<String>) {
    let mut names = Vec::new();
    collect_pat_names(pat, &mut names);
    out.extend(names);
}

pub(crate) fn collect_pat_names(pat: &Pattern, out: &mut Vec<String>) {
    let push = |out: &mut Vec<String>, n: &str| {
        if !out.iter().any(|x| x == n) {
            out.push(String::from(n));
        }
    };
    match &pat.kind {
        PatternKind::Bind(n) => push(out, n),
        PatternKind::PatLit(pl) => {
            for n in extract_pat_lit_binds(pl) {
                push(out, &n);
            }
        }
        PatternKind::Array { items, rest } => {
            for it in items {
                collect_pat_names(it, out);
            }
            if let Some(Some(r)) = rest {
                push(out, r);
            }
        }
        PatternKind::Object { fields, rest } => {
            for (_, p) in fields {
                collect_pat_names(p, out);
            }
            if let Some(Some(r)) = rest {
                push(out, r);
            }
        }
        PatternKind::Or(alts) => {
            if let Some(first) = alts.first() {
                collect_pat_names(first, out);
            }
        }
        _ => {}
    }
}

pub(crate) fn extract_pat_lit_binds(pl: &PatternLit) -> Vec<String> {
    match pl {
        PatternLit::Regex {
            source,
            typed_captures,
            ..
        } => {
            let mut out = extract_regex_named_groups(source);
            for (n, _) in typed_captures {
                if !out.contains(n) {
                    out.push(n.clone());
                }
            }
            out
        }
        PatternLit::Struct(inner) => {
            let mut out = Vec::new();
            collect_pat_names(inner, &mut out);
            out
        }
        PatternLit::Peg { source, .. } => crate::lang::peg::entry_field_names(source),
        PatternLit::Glob(_) => Vec::new(),
    }
}

fn extract_regex_named_groups(pat: &str) -> Vec<String> {
    let (b, mut out, mut i) = (pat.as_bytes(), Vec::new(), 0usize);
    while i + 3 < b.len() {
        if b[i] == b'\\' {
            i += 2;
            continue;
        }
        let s = if b.get(i..i + 3) == Some(b"(?<") && !matches!(b.get(i + 3), Some(b'=' | b'!')) {
            i + 3
        } else if b.get(i..i + 4) == Some(b"(?P<") {
            i + 4
        } else {
            i += 1;
            continue;
        };
        if let Some(rel) = pat[s..].find('>') {
            let n = &pat[s..s + rel];
            if !n.is_empty() && !out.iter().any(|x| x == n) {
                out.push(String::from(n));
            }
            i = s + rel + 1;
            continue;
        }
        i += 1;
    }
    out
}
