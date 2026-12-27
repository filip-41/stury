//! Compact AST definitions for the jq 1.8.2 frontend.

use alloc::boxed::Box;
use alloc::string::String;
use alloc::{vec, vec::Vec};

use crate::ir::{EmbedSpec, JqBinOp, JqFormatKind};
use crate::model::columnar::ScalarValue;

#[derive(Debug, Clone, PartialEq)]
pub(crate) enum NumLit {
    Int(i64),
    BigInt(String),
    Float(f64),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum UpdateOp {
    Assign,
    Modify,
    Add,
    Sub,
    Mul,
    Div,
    Mod,
    Alt,
}

impl UpdateOp {
    pub(crate) fn to_bin_op(self) -> Option<JqBinOp> {
        Some(match self {
            Self::Add => JqBinOp::Add,
            Self::Sub => JqBinOp::Sub,
            Self::Mul => JqBinOp::Mul,
            Self::Div => JqBinOp::Div,
            Self::Mod => JqBinOp::Mod,
            _ => return None,
        })
    }
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) enum Pattern {
    Var(String),
    Array(Vec<Pattern>),
    Object(Vec<ObjPatEntry>),
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) struct ObjPatEntry {
    pub key: ObjPatKey,
    pub var_binding: Option<String>,
    pub pat: Pattern,
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) enum ObjPatKey {
    Static(String),
    Dynamic(Box<Expr>),
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) struct ObjEntry {
    pub key: ObjKey,
    pub value: Option<Expr>,
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) enum ObjKey {
    Ident(String),
    Var(String),
    Loc,
    Expr(Expr),
}

impl ObjKey {
    #[inline]
    pub(crate) fn as_static_str(&self) -> Option<&str> {
        match self {
            Self::Ident(s)
            | Self::Expr(Expr {
                kind: ExprKind::Str(s),
                ..
            }) => Some(s.as_str()),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct DefParam {
    pub name: String,
    pub is_value: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) struct DefDecl {
    pub name: String,
    pub params: Vec<DefParam>,
    pub body: Box<Expr>,
    pub offset: usize,
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) struct ImportDecl {
    pub path: String,
    pub alias: Option<String>,
    pub is_data: bool,
    pub meta: Option<Expr>,
    pub offset: usize,
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) struct ParsedProgram {
    pub module_meta_json: Option<String>,
    pub imports: Vec<ImportDecl>,
    pub body: Expr,
    pub is_library_only: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Expr {
    pub offset: usize,
    pub kind: ExprKind,
}

fn flatten_bin<'a>(
    root: &'a Expr,
    out: &mut Vec<&'a Expr>,
    split: impl Fn(&'a ExprKind) -> Option<(&'a Expr, &'a Expr)>,
) {
    let mut stack = vec![root];
    while let Some(e) = stack.pop() {
        if let Some((a, b)) = split(&e.kind) {
            stack.push(b);
            stack.push(a);
        } else {
            out.push(e);
        }
    }
}

impl Expr {
    #[inline]
    pub(crate) fn new(offset: usize, kind: ExprKind) -> Self {
        Self { offset, kind }
    }

    #[inline]
    pub(crate) fn is_identity(&self) -> bool {
        matches!(self.kind, ExprKind::Identity)
    }

    #[inline]
    pub(crate) fn as_root_field(&self) -> Option<&str> {
        match &self.kind {
            ExprKind::Field(target, name, false) if target.is_identity() => Some(name.as_str()),
            _ => None,
        }
    }

    #[inline]
    pub(crate) fn as_const_scalar(&self, allow_nan: bool) -> Option<ScalarValue> {
        match &self.kind {
            ExprKind::Null => Some(ScalarValue::Null),
            ExprKind::Bool(b) => Some(ScalarValue::Bool(*b)),
            ExprKind::Num(NumLit::Int(n)) => Some(ScalarValue::Int64(*n)),
            ExprKind::Num(NumLit::Float(f)) if allow_nan || !f.is_nan() => {
                Some(ScalarValue::Float64(*f))
            }
            ExprKind::Str(s) => Some(ScalarValue::Utf8(s.clone())),
            _ => None,
        }
    }

    pub(crate) fn flatten_pipe<'a>(&'a self, out: &mut Vec<&'a Expr>) {
        flatten_bin(self, out, |k| match k {
            ExprKind::Pipe(a, b) => Some((a, b)),
            _ => None,
        });
    }

    pub(crate) fn flatten_comma<'a>(&'a self, out: &mut Vec<&'a Expr>) {
        flatten_bin(self, out, |k| match k {
            ExprKind::Comma(a, b) => Some((a, b)),
            _ => None,
        });
    }

    pub(crate) fn split_top_defs(&self) -> (Vec<&DefDecl>, &Expr) {
        let (mut defs, mut cur) = (Vec::new(), self);
        while let ExprKind::Def(decl, rest) = &cur.kind {
            defs.push(decl.as_ref());
            cur = rest;
        }
        (defs, cur)
    }
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) enum ExprKind {
    Identity,
    RecurseDot,
    Null,
    Bool(bool),
    Num(NumLit),
    Str(String),
    Interp(JqFormatKind, Vec<InterpPart>),
    Format(JqFormatKind),
    Var(String),
    Loc,
    Array(Option<Box<Expr>>),
    Object(Vec<ObjEntry>),
    Field(Box<Expr>, String, bool),
    Index(Box<Expr>, Box<Expr>, bool),
    Slice(Box<Expr>, Option<Box<Expr>>, Option<Box<Expr>>, bool),
    Iter(Box<Expr>, bool),
    Fact(Box<Expr>, FactKey, bool, bool),
    Pipe(Box<Expr>, Box<Expr>),
    Comma(Box<Expr>, Box<Expr>),
    Alt(Box<Expr>, Box<Expr>),
    Logic(bool, Box<Expr>, Box<Expr>),
    Binary(JqBinOp, Box<Expr>, Box<Expr>),
    Neg(Box<Expr>),
    Update(UpdateOp, Box<Expr>, Box<Expr>),
    If(Vec<(Expr, Expr)>, Option<Box<Expr>>),
    Try(Box<Expr>, Option<Box<Expr>>),
    Bind(Box<(Expr, Vec<Pattern>, Expr)>),
    /// Unified `reduce` (`extract: None`) and `foreach` (`extract: Some(opt_expr)`).
    Fold(Box<FoldExpr>),
    Label(String, Box<Expr>),
    Break(String),
    Def(Box<DefDecl>, Box<Expr>),
    Call(String, Vec<Expr>),
    Embed(Box<EmbedExpr>),
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) struct FoldExpr {
    pub source: Expr,
    pub patterns: Vec<Pattern>,
    pub init: Expr,
    pub update: Expr,
    /// `None` for `reduce`; `Some(opt)` for `foreach` (2-arg or 3-arg).
    pub extract: Option<Option<Expr>>,
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) struct EmbedExpr {
    pub spec: EmbedSpec,
    pub target: Option<Expr>,
    pub arg2: Option<Expr>,
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) enum FactKey {
    Static(String),
    Dynamic(Box<Expr>),
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) enum InterpPart {
    Lit(String),
    Expr(Expr),
}

impl Drop for Expr {
    fn drop(&mut self) {
        let mut stack = Vec::new();
        drain_kind(
            core::mem::replace(&mut self.kind, ExprKind::Null),
            &mut stack,
        );
        while let Some(mut child) = stack.pop() {
            drain_kind(
                core::mem::replace(&mut child.kind, ExprKind::Null),
                &mut stack,
            );
        }
    }
}

fn drain_pats(mut pstack: Vec<Pattern>, out: &mut Vec<Expr>) {
    while let Some(p) = pstack.pop() {
        match p {
            Pattern::Var(_) => {}
            Pattern::Array(ps) => pstack.extend(ps),
            Pattern::Object(es) => {
                for ent in es {
                    if let ObjPatKey::Dynamic(ke) = ent.key {
                        out.push(*ke);
                    }
                    pstack.push(ent.pat);
                }
            }
        }
    }
}

fn drain_kind(kind: ExprKind, out: &mut Vec<Expr>) {
    match kind {
        ExprKind::Interp(_, parts) => out.extend(parts.into_iter().filter_map(|p| match p {
            InterpPart::Expr(e) => Some(e),
            InterpPart::Lit(_) => None,
        })),
        ExprKind::Array(Some(e))
        | ExprKind::Field(e, ..)
        | ExprKind::Iter(e, _)
        | ExprKind::Neg(e)
        | ExprKind::Label(_, e) => out.push(*e),
        ExprKind::Object(es) => {
            for ent in es {
                if let ObjKey::Expr(e) = ent.key {
                    out.push(e);
                }
                out.extend(ent.value);
            }
        }
        ExprKind::Index(a, b, _)
        | ExprKind::Pipe(a, b)
        | ExprKind::Comma(a, b)
        | ExprKind::Alt(a, b)
        | ExprKind::Logic(_, a, b)
        | ExprKind::Binary(_, a, b)
        | ExprKind::Update(_, a, b) => out.extend([*a, *b]),
        ExprKind::Slice(target, start, end, _) => {
            out.push(*target);
            out.extend(start.map(|b| *b));
            out.extend(end.map(|b| *b));
        }
        ExprKind::Fact(target, name, ..) => {
            out.push(*target);
            if let FactKey::Dynamic(ke) = name {
                out.push(*ke);
            }
        }
        ExprKind::If(branches, else_br) => {
            for (c, t) in branches {
                out.extend([c, t]);
            }
            out.extend(else_br.map(|b| *b));
        }
        ExprKind::Try(body, catch) => {
            out.push(*body);
            out.extend(catch.map(|b| *b));
        }
        ExprKind::Bind(b) => {
            let (s, ps, body) = *b;
            drain_pats(ps, out);
            out.extend([s, body]);
        }
        ExprKind::Fold(b) => {
            let FoldExpr {
                source,
                patterns,
                init,
                update,
                extract,
            } = *b;
            drain_pats(patterns, out);
            out.extend([source, init, update]);
            out.extend(extract.flatten());
        }
        ExprKind::Def(decl, rest) => out.extend([*decl.body, *rest]),
        ExprKind::Call(_, args) => out.extend(args),
        ExprKind::Embed(e) => {
            out.extend(e.target);
            out.extend(e.arg2);
        }
        _ => {}
    }
}
