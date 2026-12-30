//! Pure `no_std + alloc` compiler for `sq` — Stury's default query, validation (`shape` +
//! `check`), and lossless document-update (`doc update { ... }`) language.
//!
//! Lowers relational queries directly onto [`crate::ir::PlanArena`] (`EvalDialect::Sq`) and
//! dynamic/tree expressions onto [`crate::ir::JqProgram`] (`EvalDialect::Sq`) with zero duplicate
//! execution engine.

#![forbid(unsafe_code)]

/// Constructs a multi-field AST/struct variant cleanly without vertical boilerplate.
macro_rules! mk {
    ($($p:ident)::+, $($f:ident $(: $v:expr)?),* $(,)?) => {
        $($p)::+ { $($f $(: $v)?),* }
    };
    ($($p:ident)::+, $($f:ident $(: $v:expr)?);* $(;)?) => {
        $($p)::+ { $($f $(: $v)?),* }
    };
}

pub(crate) mod ast;
pub(crate) mod check;
pub(crate) mod lex;
pub(crate) mod lower_plan;
pub(crate) mod lower_vm;
pub(crate) mod parse;
pub(crate) mod update;

use alloc::collections::BTreeMap;
use alloc::string::String;
use alloc::vec::Vec;
use core::fmt;

use crate::ir::{JqProgram, PlanArena};
use crate::lang::{DEFAULT_MAX_QUERY_DEPTH, ModuleLoader};

pub use lower_plan::SqTableSchema;

/// Classification of a `sq` compilation error.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum SqErrorKind {
    /// Lexical or grammatical syntax error (including explicit `|>` pipe rejection).
    Syntax,
    /// Static semantic, category (Value vs Sequence), arity, or closed-shape field error.
    Semantic,
    /// Module import / include resolution, cycle, or path-security error.
    Module,
    /// Expression or module nesting depth limit exceeded.
    Depth,
    /// Embedded query language tag or mode error.
    Embed,
}

/// Compilation diagnostic returned by [`compile_sq`] and [`compile_sq_with_options`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SqError {
    /// Zero-based byte offset in the source file.
    pub offset: usize,
    /// One-based line number.
    pub line: usize,
    /// One-based column number.
    pub col: usize,
    /// Source filename (`"<inline>"` when omitted).
    pub file: String,
    /// Error classification.
    pub kind: SqErrorKind,
    /// Human-readable error message.
    pub message: String,
}

impl SqError {
    /// Constructs a [`SqError`] computing 1-based `(line, col)` from `src` and `offset`.
    #[must_use]
    pub fn at(
        src: &str,
        file: &str,
        offset: usize,
        kind: SqErrorKind,
        message: impl Into<String>,
    ) -> Self {
        let (line, col) = line_col(src, offset);
        Self {
            offset,
            line,
            col,
            file: String::from(file),
            kind,
            message: message.into(),
        }
    }
}

impl fmt::Display for SqError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let kind = match self.kind {
            SqErrorKind::Syntax => "syntax",
            SqErrorKind::Semantic => "semantic",
            SqErrorKind::Module => "module",
            SqErrorKind::Depth => "depth",
            SqErrorKind::Embed => "embed",
        };
        write!(
            f,
            "{}:{}:{}: {kind} error: {}",
            self.file, self.line, self.col, self.message
        )
    }
}

impl core::error::Error for SqError {}

/// Non-fatal compiler warning (e.g. builtin shadowing, outer-join bare yield, match binding shadow).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SqWarning {
    /// Zero-based byte offset.
    pub offset: usize,
    /// One-based line number.
    pub line: usize,
    /// One-based column number.
    pub col: usize,
    /// Warning message.
    pub message: String,
}

/// Policy governing local bindings that shadow prelude builtins or contextual keywords.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum ShadowingPolicy {
    /// Warn on builtin shadows and match-arm pattern shadows; silent on contextual keywords.
    #[default]
    Warn,
    /// Suppress all shadowing warnings.
    Disabled,
    /// Compile-time error on builtin shadows; silent on contextual keywords.
    Enforce,
    /// Compile-time error on both builtin and contextual keyword shadows.
    StrictEnforce,
}

/// Top-level implicit wrapping mode (`stury --sq`, `stury edit --sq`, `stury check --sq`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum SqWrapMode {
    /// Standard query mode (explicit `update { ... }` and `check { ... }` still recognized).
    #[default]
    Query,
    /// Edit mode: unwrapped top-level update verbs wrap implicitly into `update { ... }`.
    Edit,
    /// Check mode: shape-only, unwrapped `assert`/`warn`/`for`, or plain bool expressions wrap
    /// implicitly into `check { ... }`.
    Check,
}

/// Top-level execution mode of a compiled `sq` program.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SqProgramMode {
    /// Standard query returning zero, one, or many values.
    Query,
    /// Lossless document update (`update { ... }`).
    Update,
    /// Declarative validation (`check { ... }` or shape-only).
    Check,
}

/// Options controlling [`compile_sq_with_options`].
#[derive(Clone, Default)]
pub struct SqCompileOptions<'a> {
    /// Logical source filename used in diagnostics (`"<inline>"` if empty).
    pub file_name: &'a str,
    /// Relative search directories consulted when resolving `import` / `include` modules.
    pub search_paths: &'a [&'a str],
    /// Explicit capability-driven module loader (zero ambient `std::fs`).
    pub loader: Option<&'a dyn ModuleLoader>,
    /// Maximum expression/pattern nesting depth (0 uses [`DEFAULT_MAX_QUERY_DEPTH`]).
    pub max_depth: usize,
    /// Builtin / contextual-keyword shadowing policy.
    pub shadowing_policy: ShadowingPolicy,
    /// Implicit top-level wrapper mode (`Query`, `Edit`, or `Check`).
    pub wrap_mode: SqWrapMode,
    /// Optional relational table schemas keyed by source name (`"input"`, `"inputs"`, source names)
    /// enabling direct [`PlanArena`] vectorized lowering.
    pub table_schemas: BTreeMap<String, SqTableSchema>,
}

/// Output of compiling a `sq` program.
#[derive(Debug, Clone)]
pub struct CompiledSq {
    /// Program execution mode (`Query`, `Update`, or `Check`).
    pub mode: SqProgramMode,
    /// Lowered vectorized relational [`PlanArena`] (`EvalDialect::Sq`) when the query is
    /// eligible for columnar execution (scan predicate pushdown, `HashJoin`, `HashAggregate`,
    /// `Window`, `TopK`).
    pub plan: Option<PlanArena>,
    /// Concise reason relational [`PlanArena`] lowering was declined when [`Self::plan`] is `None`.
    pub plan_decline_reason: Option<&'static str>,
    /// Lowered [`JqProgram`] (`EvalDialect::Sq`) bytecode for `JqSession` / `JqVm`.
    pub bytecode: Option<JqProgram>,
    /// Non-fatal compiler warnings.
    pub warnings: Vec<SqWarning>,
    /// Resolved transitive module paths / `std/*` imports.
    pub imports: Vec<String>,
    /// `true` iff the program inspects or mutates semantic facts/attributes (`.@`, `.&`, `with`,
    /// `same`, `facts()`, `fact()`, `attr()`, `copy_facts()`). Plain `==`/`!=` NEVER sets this!
    pub uses_facts: bool,
    /// `true` when the lowered relational [`Self::plan`] yields a single scalar expression
    /// (`yield r.id`) rather than an object record (`yield { value: r.value }`).
    pub is_scalar_yield: bool,
    /// Pre-extracted static root `set input.<key> = <const>` pairs for zero-CST fast-path commits
    /// (`None` for non-update programs or updates containing dynamic/nested/non-set verbs).
    #[cfg(feature = "cst")]
    pub(crate) static_root_sets: Option<Vec<(String, crate::model::cst::driver::ValueSpec)>>,
}

impl CompiledSq {
    /// Returns `true` when the lowered relational plan yields a single bare scalar expression
    /// rather than an object record.
    #[inline]
    #[must_use]
    pub const fn is_scalar_yield(&self) -> bool {
        self.is_scalar_yield
    }

    /// Returns pre-extracted static root `set input.<key> = <const>` edits when eligible for the
    /// zero-CST fast-path patcher.
    #[cfg(feature = "cst")]
    #[doc(hidden)]
    #[inline]
    #[must_use]
    pub fn static_root_sets(&self) -> Option<&[(String, crate::model::cst::driver::ValueSpec)]> {
        self.static_root_sets.as_deref()
    }
}

/// Compiles a `sq` source string using default [`SqCompileOptions`].
pub fn compile_sq(src: &str) -> Result<CompiledSq, SqError> {
    compile_sq_with_options(src, &SqCompileOptions::default())
}

/// Compiles a `sq` source string with explicit [`SqCompileOptions`].
pub fn compile_sq_with_options(
    src: &str,
    opts: &SqCompileOptions<'_>,
) -> Result<CompiledSq, SqError> {
    let file = if opts.file_name.is_empty() {
        "<inline>"
    } else {
        opts.file_name
    };
    let max_depth = if opts.max_depth == 0 {
        DEFAULT_MAX_QUERY_DEPTH
    } else {
        opts.max_depth
    };
    let eff_opts = SqCompileOptions {
        file_name: file,
        max_depth,
        ..opts.clone()
    };

    let parsed = parse::parse_program(src, file, max_depth, eff_opts.wrap_mode)?;
    let checked = check::check_and_link(parsed, src, &eff_opts)?;

    let mode = match &checked.program.body {
        ast::ProgramBody::Expr(_) => SqProgramMode::Query,
        ast::ProgramBody::Update(_) => SqProgramMode::Update,
        ast::ProgramBody::Check(_) | ast::ProgramBody::ShapeOnly => SqProgramMode::Check,
    };

    let (plan, is_scalar_yield, plan_decline_reason) = if mode == SqProgramMode::Query {
        match lower_plan::try_lower_to_plan(&checked.program, &eff_opts.table_schemas) {
            Ok((p, scalar)) => (Some(p), scalar, None),
            Err(why) => (None, false, Some(why)),
        }
    } else {
        (None, false, Some("non-query-mode"))
    };

    let bytecode = lower_vm::try_lower_to_vm(
        &checked.program,
        &checked.shapes,
        checked.input_type.as_ref(),
        &checked.std_aliases,
        &checked.def_returns_seq,
    );

    #[cfg(feature = "cst")]
    let static_root_sets = extract_static_root_sets(&checked.program, checked.input_type.is_some());

    Ok(CompiledSq {
        mode,
        plan,
        plan_decline_reason,
        bytecode,
        warnings: checked.warnings,
        imports: checked.imports,
        uses_facts: checked.uses_facts,
        is_scalar_yield,
        #[cfg(feature = "cst")]
        static_root_sets,
    })
}

#[cfg(feature = "cst")]
fn extract_static_root_sets(
    prog: &ast::Program,
    has_input_type: bool,
) -> Option<Vec<(String, crate::model::cst::driver::ValueSpec)>> {
    use ast::{Decl, LValueStep, ProgramBody, UpdateItem};
    if has_input_type
        || prog
            .decls
            .iter()
            .any(|d| matches!(d, Decl::Def(_) | Decl::Let { .. } | Decl::Source(_)))
    {
        return None;
    }
    let ProgramBody::Update(items) = &prog.body else {
        return None;
    };
    if items.is_empty() {
        return None;
    }
    let mut out = Vec::with_capacity(items.len());
    for item in items {
        let UpdateItem::Set {
            optional: false,
            target,
            value,
            ..
        } = item
        else {
            return None;
        };
        if target.root != "input" {
            return None;
        }
        let [LValueStep::Field(key)] = target.steps.as_slice() else {
            return None;
        };
        out.push((key.clone(), expr_to_static_value_spec(value)?));
    }
    Some(out)
}

#[cfg(feature = "cst")]
fn expr_to_static_value_spec(e: &ast::Expr) -> Option<crate::model::cst::driver::ValueSpec> {
    use crate::model::cst::driver::ValueSpec as VS;
    use ast::{ArrayItem, ExprKind as EK, Literal as L, ObjectItem, UnaryOp};
    match &e.kind {
        EK::Lit(L::Null) => Some(VS::Null),
        EK::Lit(L::Bool(b)) => Some(VS::Bool(*b)),
        EK::Lit(L::Int(i)) => Some(VS::Int(*i)),
        EK::Lit(L::Float(f)) if f.is_finite() => Some(VS::Float(*f)),
        EK::Lit(L::Str(s)) => Some(VS::String(s.clone())),
        EK::Unary {
            op: UnaryOp::Neg,
            expr,
        } => match &expr.kind {
            EK::Lit(L::Int(i)) => i.checked_neg().map(VS::Int),
            EK::Lit(L::Float(f)) if f.is_finite() => Some(VS::Float(-*f)),
            _ => None,
        },
        EK::Array(items) => items
            .iter()
            .map(|it| match it {
                ArrayItem::Elem(x) => expr_to_static_value_spec(x),
                ArrayItem::Spread(_) => None,
            })
            .collect::<Option<Vec<_>>>()
            .map(VS::Array),
        EK::Object(items) => items
            .iter()
            .map(|it| match it {
                ObjectItem::KeyVal { key, value } => {
                    Some((key.clone(), expr_to_static_value_spec(value)?))
                }
                ObjectItem::Computed { .. } | ObjectItem::Spread(_) => None,
            })
            .collect::<Option<Vec<_>>>()
            .map(VS::Object),
        _ => None,
    }
}

pub(crate) fn line_col(src: &str, offset: usize) -> (usize, usize) {
    crate::model::offset_to_line_col(src.as_bytes(), offset)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ir::PlanOp;
    use crate::model::columnar::LogicalType;
    use alloc::format;

    #[test]
    fn sq_error_display_uses_lowercase_kind_and_did_you_mean() {
        let err = SqError::at("bad", "<inline>", 0, SqErrorKind::Semantic, "oops");
        assert_eq!(format!("{err}"), "<inline>:1:1: semantic error: oops");
        let syn = SqError::at("bad", "<inline>", 0, SqErrorKind::Syntax, "oops");
        assert_eq!(format!("{syn}"), "<inline>:1:1: syntax error: oops");

        let e_fn = compile_sq("lowre(input)").unwrap_err();
        assert!(
            e_fn.message.contains("did you mean 'lower'?"),
            "got: {}",
            e_fn.message
        );
        let e_id = compile_sq("let user = 1; usre").unwrap_err();
        assert!(
            e_id.message.contains("did you mean 'user'?"),
            "got: {}",
            e_id.message
        );
        let e_std = compile_sq(r#"import "std/crypto" as c; c.sha25(input)"#).unwrap_err();
        assert!(
            e_std.message.contains("did you mean 'sha256'?"),
            "got: {}",
            e_std.message
        );
    }

    #[test]
    fn sq_embed_target_offset_points_into_target_expr() {
        let src = "let x = 1; ~jq(   + ){.}";
        let err = compile_sq(src).unwrap_err();
        assert!(
            err.offset >= 15,
            "expected offset inside target expr, got {} ({err})",
            err.offset
        );
    }

    #[cfg(feature = "cst")]
    #[test]
    fn sq_static_root_sets_extracted_directly_from_ast() {
        use crate::model::cst::driver::ValueSpec as VS;
        let c = compile_sq(r#"update { set input.a = 1; set input.b = "hi"; set input.c = -7 }"#)
            .unwrap();
        assert_eq!(
            c.static_root_sets(),
            Some(
                [
                    (String::from("a"), VS::Int(1)),
                    (String::from("b"), VS::String(String::from("hi"))),
                    (String::from("c"), VS::Int(-7)),
                ]
                .as_slice()
            )
        );
        let nested = compile_sq("update { set input.a.b = 1 }").unwrap();
        assert!(nested.static_root_sets().is_none());
        let opt = compile_sq("update { set? input.a = 1 }").unwrap();
        assert!(opt.static_root_sets().is_none());
    }

    #[test]
    fn sq_relational_lowering_closes_cliffs() {
        let mut schemas = BTreeMap::new();
        schemas.insert(
            String::from("inputs"),
            SqTableSchema::from_pairs([
                ("id", LogicalType::Int64),
                ("k", LogicalType::Utf8),
                ("v", LogicalType::Int64),
                ("msg", LogicalType::Utf8),
                (
                    "tags",
                    LogicalType::List(alloc::boxed::Box::new(LogicalType::Utf8)),
                ),
            ]),
        );
        schemas.insert(
            String::from("other"),
            SqTableSchema::from_pairs([
                ("id", LogicalType::Int64),
                ("amount", LogicalType::Float64),
            ]),
        );
        let opts = SqCompileOptions {
            table_schemas: schemas,
            ..SqCompileOptions::default()
        };

        // 1. Pure top-level let constants + `in` + `matches(~r/.../)` + `limit/offset` -> TopK+Limit.
        let c1 = compile_sq_with_options(
            r#"
            let min_v = 10
            let allowed = ["us", "eu"]
            let pat = ~r/^err/i
            for r in inputs {
                where r.v > min_v and r.k in allowed and matches(r.msg, pat)
                order by r.v desc
                limit 5
                offset 2
                yield r.id
            }
            "#,
            &opts,
        )
        .unwrap();
        let p1 = c1.plan.as_ref().expect("expected columnar plan");
        assert!(
            p1.nodes()
                .iter()
                .any(|n| matches!(n.op, PlanOp::TopK { limit: 7, .. }))
        );
        assert!(p1.nodes().iter().any(|n| matches!(
            n.op,
            PlanOp::Limit {
                limit: Some(5),
                offset: 2,
                ..
            }
        )));

        // 2. Joined-table group aggregate referencing right-side column (both unqualified & qualified).
        for q in [
            "for a in inputs { join b in sources.other on a.id == b.id; group by a.k into rows { yield { k: k, t: sum(rows.amount) } } }",
            "for a in inputs { join b in sources.other on a.id == b.id; group by a.k into rows { yield { k: k, t: sum(rows.b.amount) } } }",
        ] {
            let c2 = compile_sq_with_options(q, &opts).unwrap();
            let p2 = c2.plan.as_ref().expect("joined group must stay vectorized");
            assert!(
                p2.nodes()
                    .iter()
                    .any(|n| matches!(n.op, PlanOp::HashJoin { .. }))
            );
            assert!(
                p2.nodes()
                    .iter()
                    .any(|n| matches!(n.op, PlanOp::HashAggregate { .. }))
            );
        }

        // 3. Post-window `where` stays vectorized.
        let c3 = compile_sq_with_options(
            "for r in inputs { let rn = row_number() over (partition by r.k order by r.v desc); where rn <= 3; yield { k: r.k, rn: rn } }",
            &opts,
        )
        .unwrap();
        let p3 = c3.plan.as_ref().expect("post-window where must lower");
        assert!(
            p3.nodes()
                .iter()
                .any(|n| matches!(n.op, PlanOp::Window { .. }))
        );
        assert!(
            p3.nodes()
                .iter()
                .any(|n| matches!(n.op, PlanOp::Filter { .. }))
        );

        // 4. List `ForTerminal::For` lowers to `PlanOp::Unnest`.
        let c4 = compile_sq_with_options(
            r#"for r in inputs { for t in r.tags { where t == "urgent"; yield { id: r.id, tag: t } } }"#,
            &opts,
        )
        .unwrap();
        let p4 = c4
            .plan
            .as_ref()
            .expect("nested list for must lower to Unnest");
        assert!(
            p4.nodes()
                .iter()
                .any(|n| matches!(n.op, PlanOp::Unnest { .. }))
        );
    }

    #[test]
    fn sq_audit_regressions_plan_builtins_order_group_modules_parser_and_update() {
        use crate::ir::{BuiltinId, ExprNode, PlanOp};
        use crate::lang::ModuleLoader;
        use crate::model::columnar::LogicalType;

        let mut schemas = alloc::collections::BTreeMap::new();
        schemas.insert(
            String::from("inputs"),
            SqTableSchema::from_pairs([
                ("k", LogicalType::Utf8),
                ("v", LogicalType::Float64),
                ("s", LogicalType::Utf8),
            ]),
        );
        let opts = SqCompileOptions {
            table_schemas: schemas,
            ..Default::default()
        };

        // 1. `log(x)` lowers to `BuiltinId::Ln` (NOT `Log10`), `reverse` & 4-arg `replace` decline.
        let c_log = compile_sq_with_options("for r in inputs { yield log(r.v) }", &opts).unwrap();
        let p_log = c_log.plan.as_ref().expect("log(r.v) should lower");
        assert!(
            p_log
                .exprs()
                .nodes()
                .iter()
                .any(|n| matches!(n, ExprNode::Call(BuiltinId::Ln, _, _))),
            "sq log(x) must lower to BuiltinId::Ln"
        );
        let c_rev =
            compile_sq_with_options("for r in inputs { yield reverse(r.s) }", &opts).unwrap();
        assert!(c_rev.plan.is_none(), "sq reverse() must stay on JqVm");
        let c_rep4 = compile_sq_with_options(
            r#"for r in inputs { yield replace(r.s, "a", "b", 1) }"#,
            &opts,
        )
        .unwrap();
        assert!(c_rep4.plan.is_none(), "4-arg replace() must stay on JqVm");
        let c_rep3 =
            compile_sq_with_options(r#"for r in inputs { yield replace(r.s, "a", "b") }"#, &opts)
                .unwrap();
        assert!(c_rep3.plan.is_some(), "3-arg replace() should lower");

        // 2. `for ... order by ... limit 2 { group ... }` applies Limit before HashAggregate.
        let c_og = compile_sq_with_options(
            "for r in inputs { order by r.v desc; limit 2; group by r.k into g { where sum(g.v) > 10; yield { k: k, s: if count(g) > 0 then sum(g.v) else 0 } } }",
            &opts,
        )
        .unwrap();
        let p_og = c_og
            .plan
            .as_ref()
            .expect("ordered group + compound HAVING/If should lower");
        assert!(
            p_og.nodes()
                .iter()
                .any(|n| matches!(n.op, PlanOp::TopK { limit: 2, .. } | PlanOp::Limit { .. }))
        );
        assert!(
            p_og.nodes()
                .iter()
                .any(|n| matches!(n.op, PlanOp::HashAggregate { .. }))
        );

        // 3. `lower_struct_pat` JSON-escapes strings and lowers `Array`/`Or` instead of `Any`.
        let c_pat = compile_sq(r#"matches(input, ~p{ ["a\"b\nc", 1] or [2] })"#).unwrap();
        let spats = &c_pat
            .bytecode
            .as_ref()
            .unwrap()
            .sq_specs
            .as_ref()
            .unwrap()
            .struct_pats;
        assert!(
            spats
                .iter()
                .any(|p| matches!(p, crate::ir::SqStructPat::Array { .. }))
        );
        assert!(
            spats
                .iter()
                .any(|p| matches!(p, crate::ir::SqStructPat::Or(_)))
        );
        assert!(
            spats
                .iter()
                .any(|p| matches!(p, crate::ir::SqStructPat::LitJson(s) if s == r#""a\"b\nc""#))
        );

        // 4. Unary prefix depth limit enforced iteratively, empty `~jq(){.}`, `[^]/]` regex,
        //    and `-9223372036854775808` pattern literal.
        let deep_not = format!("{}true", "not ".repeat(300));
        let err = compile_sq(&deep_not).unwrap_err();
        assert_eq!(err.kind, SqErrorKind::Depth);
        let empty_emb = compile_sq("~jq(){.}").unwrap_err();
        assert_eq!(empty_emb.kind, SqErrorKind::Syntax);
        assert!(compile_sq(r#"matches(input, ~r/[^]/]+/)"#).is_ok());
        assert!(compile_sq("match input { -9223372036854775808 -> 1, _ -> 0 }").is_ok());

        // 5. Module-local import aliases + scoped `std_aliases` + destructuring `let` + forward `def` `returns_seq`.
        struct MapLoader(alloc::collections::BTreeMap<&'static str, &'static str>);
        impl ModuleLoader for MapLoader {
            fn load(&self, path: &str) -> Option<String> {
                self.0.get(path).map(|s| String::from(*s))
            }
        }
        let mut mods = alloc::collections::BTreeMap::new();
        mods.insert(
            "b.sq",
            "let { scale: scale } = { scale: 2 }\ndef twice(x) = x * scale",
        );
        mods.insert(
            "a.sq",
            "import \"b\" as sub\nimport \"std/stats\" as m\ndef compute(x) = sub.twice(m.mean([x, x]))",
        );
        let loader = MapLoader(mods);
        let mopts = SqCompileOptions {
            loader: Some(&loader),
            ..Default::default()
        };
        compile_sq_with_options(
            "import \"a\" as a\ndef wrap() = gen()\ndef gen() = for x in [1, 2] { yield x }\n[a.compute(9), ...wrap()]",
            &mopts,
        )
        .unwrap();
        // Scoped `std_aliases`: `m` imported inside `a.sq` must NOT leak into top-level scope.
        assert!(
            compile_sq_with_options("import \"a\" as a\nm.mean([1, 2])", &mopts).is_err(),
            "module-local std alias must not leak to importer"
        );

        // 6. Windows in `let`/`where`/`order by` + `limit`: `__sq_eval_window` runs BEFORE sort/slice.
        let c_win = compile_sq(
            "for x in input { let rn = row_number() over (order by x.v); where rn <= 3; order by rank() over (order by x.v desc); limit 2; yield { v: x.v, r: row_number() over (order by x.v) } }",
        )
        .unwrap();
        let code = &c_win.bytecode.as_ref().unwrap().code;
        let last_win_pc = code
            .iter()
            .rposition(|i| {
                *i == crate::ir::Instr::call_builtin_id(5, crate::ir::Op::SQ_BI_EVAL_WINDOW)
            })
            .expect("expected __sq_eval_window");
        let sort_pc = code
            .iter()
            .position(|i| {
                *i == crate::ir::Instr::call_builtin_id(3, crate::ir::Op::SQ_BI_SORT_BY_KEYS)
            })
            .expect("expected __sq_sort_by_keys");
        assert!(
            last_win_pc < sort_pc,
            "order_by/yield window columns must evaluate before sort/limit"
        );

        // 7. Scalar shadowing a `seq` local and `...rest` inside `or` patterns compile cleanly.
        assert!(
            compile_sq("let xs = [1, 2][*]\nfor y in [10] { let xs = 42; yield xs + y }").is_ok()
        );
        assert!(compile_sq("match input { [9, ...r] or [1, ...r] -> r, _ -> [] }").is_ok());

        // 8. Diamond module import DoS hits cumulative `MAX_TOTAL_MODULE_LOADS` (512).
        struct DiamondLoader;
        impl ModuleLoader for DiamondLoader {
            fn load(&self, path: &str) -> Option<String> {
                let n: usize = path
                    .trim_end_matches(".sq")
                    .strip_prefix("m")?
                    .parse()
                    .ok()?;
                if n >= 12 {
                    Some(String::from("def f() = 1"))
                } else {
                    Some(alloc::format!(
                        "import \"m{}\" as a\nimport \"m{}\" as b\ndef f() = a.f() + b.f()",
                        n + 1,
                        n + 1
                    ))
                }
            }
        }
        let dloader = DiamondLoader;
        let dopts = SqCompileOptions {
            loader: Some(&dloader),
            ..Default::default()
        };
        let derr = compile_sq_with_options("import \"m0\" as root\nroot.f()", &dopts).unwrap_err();
        assert_eq!(derr.kind, SqErrorKind::Depth);
    }
}
