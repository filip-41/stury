//! Flat abstract syntax tree for the `sq` query, validation, and document-update language.

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::string::String;
use alloc::vec::Vec;

pub(crate) use crate::ir::{EmbedMode, FrameBound, JoinKind, SqPrimType as PrimType, WindowFrame};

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

/// Shared query tail (`where`, clauses, `order by`, `limit`, `offset`) of `for` and `group` blocks.
#[derive(Debug, Clone, PartialEq, Default)]
pub(crate) struct QueryTail {
    pub(crate) header_where: Option<Expr>,
    pub(crate) clauses: Vec<ForClause>,
    pub(crate) order_by: Vec<OrderKey>,
    pub(crate) limit: Option<Expr>,
    pub(crate) offset: Option<Expr>,
}

/// `for pat in source [where cond] { clauses... [order by ...] [limit ...] [offset ...] terminal }`
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct ForBlock {
    pub(crate) pat: Pattern,
    pub(crate) source: Expr,
    pub(crate) tail: QueryTail,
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

impl GroupByMode {
    #[inline]
    pub(crate) fn keys(&self) -> &[GroupKey] {
        match self {
            Self::Plain(ks)
            | Self::Rollup(ks)
            | Self::Cube(ks)
            | Self::GroupingSets { keys: ks, .. } => ks,
        }
    }

    #[inline]
    pub(crate) fn keys_mut(&mut self) -> &mut [GroupKey] {
        match self {
            Self::Plain(ks)
            | Self::Rollup(ks)
            | Self::Cube(ks)
            | Self::GroupingSets { keys: ks, .. } => ks,
        }
    }

    #[inline]
    pub(crate) fn into_keys(self) -> Vec<GroupKey> {
        match self {
            Self::Plain(ks)
            | Self::Rollup(ks)
            | Self::Cube(ks)
            | Self::GroupingSets { keys: ks, .. } => ks,
        }
    }

    pub(crate) fn to_aggregate_spec(
        &self,
        gcols: Vec<usize>,
        aggs: Vec<crate::ir::AggOp>,
    ) -> crate::ir::AggregateSpec {
        use crate::ir::AggregateSpec;
        match self {
            Self::Plain(_) => AggregateSpec::new(gcols, aggs),
            Self::Rollup(_) => AggregateSpec::rollup(gcols, aggs),
            Self::Cube(_) => AggregateSpec::cube(gcols, aggs),
            Self::GroupingSets { sets, .. } => {
                let gs = sets
                    .iter()
                    .map(|s| s.iter().map(|&i| gcols[i]).collect())
                    .collect();
                AggregateSpec::with_grouping_sets(gcols, aggs, gs)
            }
        }
    }
}

/// `group [pat in source] [by ...] into rows [where cond] { clauses... yield expr }`
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct GroupBlock {
    pub(crate) source: Option<(Pattern, Expr)>,
    pub(crate) nested_item: Option<Expr>,
    pub(crate) by: GroupByMode,
    pub(crate) into_name: String,
    pub(crate) tail: QueryTail,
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
        let is_leaf = |k: &ExprKind| {
            matches!(
                k,
                ExprKind::Lit(_) | ExprKind::Ident(_) | ExprKind::PatternLit(_)
            )
        };
        if is_leaf(&self.kind) {
            return;
        }
        let mut stack = Vec::new();
        let push = |st: &mut Vec<Expr>, e: Expr| {
            if !is_leaf(&e.kind) {
                st.push(e);
            }
        };
        let drain_tail = |st: &mut Vec<Expr>, t: QueryTail| {
            for e in [t.header_where, t.limit, t.offset].into_iter().flatten() {
                push(st, e);
            }
            for cl in t.clauses {
                match cl {
                    ForClause::Let { value: e, .. } | ForClause::Where { cond: e, .. } => {
                        push(st, e);
                    }
                    ForClause::Join { source, on, .. } => {
                        push(st, source);
                        push(st, on);
                    }
                }
            }
            for ok in t.order_by {
                push(st, ok.expr);
            }
        };
        let drain_expr = |cur: &mut Expr, st: &mut Vec<Expr>| {
            cur.for_each_child_mut(&mut |ch| {
                if !is_leaf(&ch.kind) {
                    st.push(core::mem::replace(
                        ch,
                        Expr::new(ExprKind::Lit(Literal::Null), Span::default()),
                    ));
                }
            });
            match core::mem::replace(&mut cur.kind, ExprKind::Lit(Literal::Null)) {
                ExprKind::Lambda { body, .. } => push(st, *body),
                ExprKind::For(fb) => {
                    push(st, fb.source);
                    drain_tail(st, fb.tail);
                    match fb.terminal {
                        ForTerminal::Yield(e) => push(st, e),
                        ForTerminal::For(i) => {
                            push(st, Expr::new(ExprKind::For(i), Span::default()))
                        }
                        ForTerminal::Group(g) => {
                            push(st, Expr::new(ExprKind::Group(g), Span::default()))
                        }
                    }
                }
                ExprKind::Group(gb) => {
                    for e in [gb.source.map(|(_, s)| s), gb.nested_item]
                        .into_iter()
                        .flatten()
                    {
                        push(st, e);
                    }
                    for k in gb.by.into_keys() {
                        push(st, k.expr);
                    }
                    drain_tail(st, gb.tail);
                    push(st, gb.yield_expr);
                }
                ExprKind::Match(m) => {
                    push(st, m.subject);
                    for arm in m.arms {
                        if let Some(g) = arm.guard {
                            push(st, g);
                        }
                        push(st, arm.body);
                    }
                }
                ExprKind::DocUpdate { target, items } => {
                    push(st, *target);
                    drop(items);
                }
                _ => {}
            }
        };
        drain_expr(self, &mut stack);
        while let Some(mut cur) = stack.pop() {
            drain_expr(&mut cur, &mut stack);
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

pub(crate) fn for_each_pat_bind(pat: &Pattern, f: &mut impl FnMut(&str)) {
    match &pat.kind {
        PatternKind::Bind(n) => f(n),
        PatternKind::PatLit(pl) => {
            for n in extract_pat_lit_binds(pl) {
                f(&n);
            }
        }
        PatternKind::Array { items, rest } => {
            items.iter().for_each(|it| for_each_pat_bind(it, f));
            if let Some(Some(r)) = rest {
                f(r);
            }
        }
        PatternKind::Object { fields, rest } => {
            fields.iter().for_each(|(_, p)| for_each_pat_bind(p, f));
            if let Some(Some(r)) = rest {
                f(r);
            }
        }
        PatternKind::Or(alts) => {
            if let Some(first) = alts.first() {
                for_each_pat_bind(first, f);
            }
        }
        _ => {}
    }
}

pub(crate) fn collect_pat_names(pat: &Pattern, out: &mut Vec<String>) {
    for_each_pat_bind(pat, &mut |n| {
        if !out.iter().any(|x| x == n) {
            out.push(String::from(n));
        }
    });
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
