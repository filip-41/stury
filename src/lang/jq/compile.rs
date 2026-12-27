//! Bytecode compiler lowering jq 1.8.2 AST, lazily-pulled prelude definitions, and linked modules
//! into compact 64-bit [`JqProgram`] instructions with direct field-path fast-path fusions.

use alloc::boxed::Box;
use alloc::collections::{BTreeMap, BTreeSet};
use alloc::string::String;
use alloc::{format, vec, vec::Vec};

use crate::ir::{
    ACC_STEP_BACKTRACK, EMBED_HAS_ARG2, EvalDialect, FACT_ATTR, HALT_WITH_VALUE, Instr, JqBinOp,
    JqEmbedSpec, JqFuncMeta, JqProgram, Op, STEP_OPT,
};
use crate::model::columnar::ScalarValue as SV;

use super::ast::{ExprKind as EK, *};
use super::modules::LinkedModules;
use super::parse::parse_prelude_def;
use super::prelude::{
    all_public_func_names, find_prelude_def, is_known_builtin, known_func_arities,
};
use super::{JqCompileOptions, JqError, JqErrorKind, line_col_of};

/// Compact bytecode emitter DSL keeping multi-instruction sequences readable and concise.
macro_rules! emit {
    ($c:expr;) => {};
    ($c:expr; r $op:ident($r:expr) $(, $($rest:tt)*)?) => {{ $c.op_r(Op::$op, $r); emit!($c; $($($rest)*)?); }};
    ($c:expr; i $op:ident($i:expr) $(, $($rest:tt)*)?) => {{ $c.op_i(Op::$op, $i); emit!($c; $($($rest)*)?); }};
    ($c:expr; f $op:ident($fl:expr, $r:expr, $i:expr) $(, $($rest:tt)*)?) => {{ $c.op_f(Op::$op, $fl, $r, $i); emit!($c; $($($rest)*)?); }};
    ($c:expr; c($v:expr) $(, $($rest:tt)*)?) => {{ $c.emit_const($v); emit!($c; $($($rest)*)?); }};
    ($c:expr; e($e:expr) $(, $($rest:tt)*)?) => {{ $c.compile_expr($e, false)?; emit!($c; $($($rest)*)?); }};
    ($c:expr; p($pc:expr) $(, $($rest:tt)*)?) => {{ $c.patch($pc); emit!($c; $($($rest)*)?); }};
    ($c:expr; $op:ident $(, $($rest:tt)*)?) => {{ $c.op(Op::$op); emit!($c; $($($rest)*)?); }};
}

#[inline]
const fn opt_flag(opt: bool) -> u8 {
    if opt { STEP_OPT } else { 0 }
}

#[derive(Debug, Clone, Default)]
struct ScopeFrame {
    locals: BTreeMap<String, u16>,
    params: BTreeMap<String, u16>,
    defs: BTreeMap<(String, u16), (u32, usize)>,
    labels: BTreeMap<String, u16>,
    next_local: u16,
    next_acc: u16,
}

#[derive(Clone, Default)]
struct UnitCtx {
    file: String,
    src: String,
    own_ns: Option<String>,
    aliases: Vec<(String, String)>,
}

enum PendingBody {
    Decl(DefDecl),
    Expr(Expr),
}

struct PendingUnit {
    func_id: u32,
    body: PendingBody,
    parent_scopes: Vec<ScopeFrame>,
    ctx: UnitCtx,
}

#[derive(Default)]
struct Compiler {
    code: Vec<Instr>,
    consts: Vec<SV>,
    key_consts: Vec<String>,
    key_map: BTreeMap<String, u32>,
    funcs: Vec<JqFuncMeta>,
    globals: Vec<String>,
    global_inits: Vec<Option<(bool, String)>>,
    global_map: BTreeMap<String, u32>,
    embeds: Vec<JqEmbedSpec>,
    scopes: Vec<ScopeFrame>,
    pending: Vec<PendingUnit>,
    pulled_prelude: BTreeMap<(String, u16), u32>,
    used_prelude: BTreeSet<String>,
    ctx: UnitCtx,
    max_depth: usize,
    rec_depth: usize,
}

pub(crate) fn compile_program(
    parsed: &ParsedProgram,
    linked: &LinkedModules,
    src: &str,
    file: &str,
    opts: &JqCompileOptions<'_>,
    max_depth: usize,
) -> Result<(JqProgram, Vec<String>), JqError> {
    let mut c = Compiler {
        code: Vec::with_capacity(64),
        scopes: vec![ScopeFrame::default()],
        ctx: UnitCtx {
            file: String::from(file),
            src: String::from(src),
            own_ns: None,
            aliases: Vec::new(),
        },
        max_depth,
        ..Compiler::default()
    };
    for g in ["ENV", "DOCINDEX", "FILEINDEX", "FILENAME"]
        .into_iter()
        .chain(opts.variables.iter().copied())
    {
        c.intern_global(g, None);
    }
    for d in &linked.data {
        for vn in &d.var_names {
            c.intern_global(vn, Some((d.raw_text, d.content.clone())));
        }
    }
    for ld in &linked.defs {
        let ar = ld.decl.params.len() as u16;
        let fid = c.reserve_func(&ld.qualified_name, ar);
        c.scopes[0]
            .defs
            .insert((ld.qualified_name.clone(), ar), (fid, 0));
    }
    let root_snap = c.scopes.clone();
    for (idx, ld) in linked.defs.iter().enumerate() {
        c.push_pending_with(
            idx as u32,
            PendingBody::Decl(ld.decl.clone()),
            root_snap.clone(),
            UnitCtx {
                file: ld.file.clone(),
                src: ld.src.clone(),
                own_ns: ld.own_ns.clone(),
                aliases: ld.visible_aliases.clone(),
            },
        );
    }
    emit!(c; LoadInput, e(&parsed.body), Ret);
    let (entry_locals, entry_accs) = (c.scopes[0].next_local, c.scopes[0].next_acc);
    while let Some(unit) = c.pending.pop() {
        c.compile_pending(unit)?;
    }
    strip_unused_path_pauses(&mut c.code, &mut c.funcs);
    let mut prog = JqProgram::new(c.code, c.consts, c.key_consts, EvalDialect::Jq2vl);
    (prog.funcs, prog.globals, prog.global_inits, prog.embeds) =
        (c.funcs, c.globals, c.global_inits, c.embeds);
    (prog.module_meta, prog.entry_locals, prog.entry_accs) =
        (linked.module_meta.clone(), entry_locals, entry_accs);
    Ok((prog, c.used_prelude.into_iter().collect()))
}

fn static_obj_key(ent: &ObjEntry) -> Option<&str> {
    match (&ent.key, &ent.value) {
        (ObjKey::Ident(s), _) => Some(s.as_str()),
        (ObjKey::Loc, _) => Some("__loc__"),
        (ObjKey::Var(v), None) => Some(v.rsplit("::").next().unwrap_or(v)),
        _ => None,
    }
}

fn flip_cmp(op: JqBinOp) -> JqBinOp {
    match op {
        JqBinOp::Lt => JqBinOp::Gt,
        JqBinOp::Le => JqBinOp::Ge,
        JqBinOp::Gt => JqBinOp::Lt,
        JqBinOp::Ge => JqBinOp::Le,
        other => other,
    }
}

fn fmt_undef(what: &str, hint: Option<&str>) -> String {
    match hint {
        Some(h) => format!("{what} is not defined (did you mean {h}?)"),
        None => format!("{what} is not defined"),
    }
}

impl Compiler {
    #[inline]
    fn emit(&mut self, ins: Instr) -> usize {
        let pc = self.code.len();
        self.code.push(ins);
        pc
    }
    #[inline]
    fn op(&mut self, op: Op) -> usize {
        self.emit(Instr::new(op, 0))
    }
    #[inline]
    fn op_i(&mut self, op: Op, imm: u32) -> usize {
        self.emit(Instr::new(op, imm))
    }
    #[inline]
    fn op_r(&mut self, op: Op, reg: u16) -> usize {
        self.emit(Instr::with_reg(op, reg, 0))
    }
    #[inline]
    fn op_f(&mut self, op: Op, fl: u8, r: u16, i: u32) -> usize {
        self.emit(Instr::with_flags(op, fl, r, i))
    }
    #[inline]
    fn emit_pick(&mut self, depth: usize) {
        if depth == 0 {
            self.op(Op::Dup);
        } else {
            self.op_r(Op::Pick, depth as u16);
        }
    }
    #[inline]
    fn patch(&mut self, pc: usize) {
        self.code[pc].imm32 = self.code.len() as u32;
    }
    #[inline]
    fn cur_scope_mut(&mut self) -> &mut ScopeFrame {
        self.scopes.last_mut().expect("scope")
    }
    #[inline]
    fn local_slot(&mut self, name: &str) -> u16 {
        *self.cur_scope_mut().locals.get(name).expect("var")
    }
    #[inline]
    fn alloc_local(&mut self) -> u16 {
        let sc = self.cur_scope_mut();
        let s = sc.next_local;
        sc.next_local = s.saturating_add(1);
        s
    }
    #[inline]
    fn alloc_acc(&mut self) -> u16 {
        let sc = self.cur_scope_mut();
        let s = sc.next_acc;
        sc.next_acc = s.saturating_add(1);
        s
    }

    fn push_pending_with(
        &mut self,
        func_id: u32,
        body: PendingBody,
        parent_scopes: Vec<ScopeFrame>,
        ctx: UnitCtx,
    ) {
        self.pending.push(PendingUnit {
            func_id,
            body,
            parent_scopes,
            ctx,
        });
    }

    fn push_pending(&mut self, func_id: u32, body: PendingBody) {
        let (scopes, ctx) = (self.scopes.clone(), self.ctx.clone());
        self.push_pending_with(func_id, body, scopes, ctx);
    }

    fn intern_const(&mut self, val: SV) -> u32 {
        if let Some(pos) = self.consts.iter().position(|c| const_eq(c, &val)) {
            return pos as u32;
        }
        let id = self.consts.len() as u32;
        self.consts.push(val);
        id
    }

    #[inline]
    fn emit_const(&mut self, val: SV) {
        let c = self.intern_const(val);
        self.op_i(Op::PushConst, c);
    }
    #[inline]
    fn emit_lit(&mut self, val: SV) {
        emit!(self; Pop, c(val));
    }
    #[inline]
    fn emit_key_spec(&mut self, path: &[String]) {
        self.emit_const(match path {
            [] => SV::Null,
            [s] => SV::Utf8(s.clone()),
            many => SV::List(many.iter().cloned().map(SV::Utf8).collect()),
        });
    }
    #[inline]
    fn emit_builtin(&mut self, name: &str, arity: u16) {
        if let Some(id) = Op::jq_builtin_id(name) {
            self.emit(Instr::call_builtin_id(arity, id));
        } else {
            let kid = self.intern_key(name);
            self.emit(Instr::with_reg(Op::CallBuiltin, arity, kid));
        }
    }
    #[inline]
    fn emit_paused(
        &mut self,
        f: impl FnOnce(&mut Self) -> Result<(), JqError>,
    ) -> Result<(), JqError> {
        self.op_f(Op::PathBegin, 1, 0, 0);
        let r = f(self);
        self.op_f(Op::PathBegin, 2, 0, 0);
        r
    }

    fn intern_key(&mut self, key: &str) -> u32 {
        if let Some(&id) = self.key_map.get(key) {
            return id;
        }
        let id = self.key_consts.len() as u32;
        self.key_consts.push(String::from(key));
        self.key_map.insert(String::from(key), id);
        id
    }

    fn intern_global(&mut self, name: &str, init: Option<(bool, String)>) -> u32 {
        if let Some(&id) = self.global_map.get(name) {
            if init.is_some() {
                self.global_inits[id as usize] = init;
            }
            return id;
        }
        let id = self.globals.len() as u32;
        self.globals.push(String::from(name));
        self.global_inits.push(init);
        self.global_map.insert(String::from(name), id);
        id
    }

    fn reserve_func(&mut self, name: &str, num_params: u16) -> u32 {
        let id = self.funcs.len() as u32;
        self.funcs.push(JqFuncMeta {
            name: String::from(name),
            entry_pc: 0,
            num_params,
            num_locals: 0,
            num_accs: 0,
            capture_depth: 0,
        });
        id
    }

    fn err(&self, off: usize, kind: JqErrorKind, msg: impl Into<String>) -> JqError {
        JqError::at(&self.ctx.src, &self.ctx.file, off, kind, msg)
    }

    fn loc_const(&self, off: usize) -> SV {
        let (line, _) = line_col_of(&self.ctx.src, off);
        SV::Struct(vec![
            (
                String::from("file").into_boxed_str(),
                SV::Utf8(self.ctx.file.clone()),
            ),
            (
                String::from("line").into_boxed_str(),
                SV::Int64(line as i64),
            ),
        ])
    }

    fn is_unshadowed(&self, name: &str, arity: u16) -> bool {
        let key = (String::from(name), arity);
        self.scopes
            .iter()
            .rev()
            .all(|sc| !(sc.defs.contains_key(&key) || (arity == 0 && sc.params.contains_key(name))))
            && self.ctx.own_ns.as_ref().is_none_or(|ns| {
                !self.scopes[0]
                    .defs
                    .contains_key(&(format!("{ns}::{name}"), arity))
            })
    }

    fn compile_pending(&mut self, u: PendingUnit) -> Result<(), JqError> {
        let saved = (
            core::mem::replace(&mut self.scopes, u.parent_scopes),
            core::mem::replace(&mut self.ctx, u.ctx),
        );
        let entry_pc = self.code.len() as u32;
        let mut frame = ScopeFrame::default();
        let body = match u.body {
            PendingBody::Decl(decl) => {
                for (idx, p) in decl.params.iter().enumerate() {
                    let pname = if p.is_value {
                        format!("__vparam_{idx}")
                    } else {
                        p.name.clone()
                    };
                    frame.params.insert(pname, idx as u16);
                }
                let mut b = *decl.body;
                for (idx, p) in decl.params.iter().enumerate().rev() {
                    if p.is_value {
                        let pcall =
                            Expr::new(decl.offset, EK::Call(format!("__vparam_{idx}"), Vec::new()));
                        b = Expr::new(
                            decl.offset,
                            EK::Bind(Box::new((pcall, vec![Pattern::Var(p.name.clone())], b))),
                        );
                    }
                }
                b
            }
            PendingBody::Expr(e) => e,
        };
        self.scopes.push(frame);
        let res = self.compile_expr(&body, true);
        let fin = self.scopes.pop().expect("func frame");
        self.op(Op::FuncRet);
        let m = &mut self.funcs[u.func_id as usize];
        (m.entry_pc, m.num_locals, m.num_accs) = (entry_pc, fin.next_local, fin.next_acc);
        (self.scopes, self.ctx) = saved;
        res
    }

    fn ensure_prelude_func(&mut self, name: &str, arity: u16) -> Result<Option<u32>, JqError> {
        let key = (String::from(name), arity);
        if let Some(&fid) = self.pulled_prelude.get(&key) {
            return Ok(Some(fid));
        }
        let Some(pdef_src) = find_prelude_def(name, arity as usize) else {
            return Ok(None);
        };
        let decl = parse_prelude_def(pdef_src, self.max_depth)?;
        let fid = self.reserve_func(name, arity);
        self.pulled_prelude.insert(key, fid);
        self.used_prelude.insert(format!("{name}/{arity}"));
        self.push_pending_with(
            fid,
            PendingBody::Decl(decl),
            vec![ScopeFrame::default()],
            UnitCtx {
                file: String::from("<builtin>"),
                src: String::from(pdef_src),
                ..UnitCtx::default()
            },
        );
        Ok(Some(fid))
    }

    fn compile_expr(&mut self, expr: &Expr, tail: bool) -> Result<(), JqError> {
        self.rec_depth += 1;
        if self.rec_depth > self.max_depth {
            return Err(self.err(
                expr.offset,
                JqErrorKind::Depth,
                "compiler recursion depth limit exceeded",
            ));
        }
        let res = self.compile_expr_inner(expr, tail);
        self.rec_depth -= 1;
        res
    }

    fn compile_array_collect_with(
        &mut self,
        f: impl FnOnce(&mut Self) -> Result<(), JqError>,
    ) -> Result<(), JqError> {
        let acc = self.alloc_acc();
        self.emit_paused(|c| {
            emit!(c; c(SV::List(Vec::new())), r AccInit(acc));
            let cpc = c.op(Op::Comma);
            f(c)?;
            emit!(c; r ArrayPush(acc), p(cpc), Pop, r AccLoad(acc));
            Ok(())
        })
    }

    fn compile_select(&mut self, cond: &Expr) -> Result<(), JqError> {
        if let EK::Logic(true, lhs, rhs) = &cond.kind {
            self.compile_select(lhs)?;
            return self.compile_select(rhs);
        }
        if let Some(name) = cond.as_root_field() {
            let kid = self.intern_key(name);
            self.op_f(Op::SelectField, 0xFF, 0, kid);
            return Ok(());
        }
        if let EK::Binary(
            bop @ (JqBinOp::Eq
            | JqBinOp::Ne
            | JqBinOp::Lt
            | JqBinOp::Le
            | JqBinOp::Gt
            | JqBinOp::Ge),
            lhs,
            rhs,
        ) = &cond.kind
            && let Some((name, lit, op)) = lhs
                .as_root_field()
                .zip(rhs.as_const_scalar(true))
                .map(|(n, l)| (n, l, *bop))
                .or_else(|| {
                    rhs.as_root_field()
                        .zip(lhs.as_const_scalar(true))
                        .map(|(n, l)| (n, l, flip_cmp(*bop)))
                })
        {
            let cid = self.intern_const(lit);
            if let Ok(reg_a) = u16::try_from(cid) {
                let kid = self.intern_key(name);
                self.op_f(Op::SelectField, op as u8, reg_a, kid);
                return Ok(());
            }
        }
        self.op(Op::Dup);
        self.emit_paused(|c| c.compile_expr(cond, false))?;
        self.op(Op::Select);
        Ok(())
    }

    fn compile_object(&mut self, entries: &[ObjEntry], off: usize) -> Result<(), JqError> {
        if entries.len() <= u16::MAX as usize
            && let Some(keys) = entries
                .iter()
                .map(static_obj_key)
                .collect::<Option<Vec<_>>>()
        {
            let base_kid = self.key_consts.len() as u32;
            let mut unique = true;
            for (i, &k) in keys.iter().enumerate() {
                unique &= !keys[..i].contains(&k);
                self.key_consts.push(String::from(k));
            }
            return self.emit_paused(|c| {
                for (idx, ent) in entries.iter().enumerate() {
                    c.emit_obj_val(ent, idx, off, true)?;
                }
                c.op_f(
                    Op::MakeObject,
                    u8::from(unique),
                    entries.len() as u16,
                    base_kid,
                );
                Ok(())
            });
        }
        self.emit_paused(|c| {
            c.op(Op::ObjInit);
            for ent in entries {
                if let Some(k) = static_obj_key(ent) {
                    c.emit_const(SV::Utf8(String::from(k)));
                } else if let ObjKey::Var(v) = &ent.key {
                    c.emit_load_var(v, off)?;
                } else if let ObjKey::Expr(ke) = &ent.key {
                    emit!(c; r Pick(1), e(ke));
                }
                c.emit_obj_val(ent, 2, off, false)?;
                c.op(Op::ObjInsert);
            }
            emit!(c; Swap, Pop);
            Ok(())
        })
    }

    fn emit_obj_val(
        &mut self,
        ent: &ObjEntry,
        input_depth: usize,
        off: usize,
        const_opt: bool,
    ) -> Result<(), JqError> {
        match (&ent.key, &ent.value) {
            (_, Some(ve)) => {
                if const_opt && let Some(lit) = ve.as_const_scalar(true) {
                    self.emit_const(lit);
                } else {
                    self.emit_pick(input_depth);
                    self.compile_expr(ve, false)?;
                }
            }
            (ObjKey::Ident(s), None) => {
                let k = self.intern_key(s);
                self.emit_pick(input_depth);
                self.op_i(Op::Field, k);
            }
            (ObjKey::Loc, None) => {
                let loc = self.loc_const(off);
                self.emit_const(loc);
            }
            (ObjKey::Var(v), None) => self.emit_load_var(v, off)?,
            (ObjKey::Expr(_), None) => emit!(self; r Pick(2), r Pick(1), Index),
        }
        Ok(())
    }

    fn compile_expr_inner(&mut self, expr: &Expr, tail: bool) -> Result<(), JqError> {
        if let Some(lit) = expr.as_const_scalar(true) {
            self.emit_lit(lit);
            return Ok(());
        }
        match &expr.kind {
            EK::Identity => {}
            EK::RecurseDot => self.compile_call("recurse", &[], expr.offset, tail)?,
            EK::Num(NumLit::BigInt(s)) => {
                let k = self.intern_key(s);
                emit!(self; Pop, i PushBigInt(k));
            }
            EK::Loc => {
                let loc = self.loc_const(expr.offset);
                self.emit_lit(loc);
            }
            EK::Format(fmt) => emit!(self; i Format(*fmt as u32)),
            EK::Var(name) => {
                self.op(Op::Pop);
                self.emit_load_var(name, expr.offset)?;
            }
            EK::Interp(format, parts) => {
                if parts.is_empty() {
                    self.emit_lit(SV::Utf8(String::new()));
                } else {
                    let s = self.alloc_local();
                    self.op_r(Op::StoreLocal, s);
                    for (idx, part) in parts.iter().enumerate() {
                        match part {
                            InterpPart::Lit(l) => self.emit_const(SV::Utf8(l.clone())),
                            InterpPart::Expr(e) => {
                                emit!(self; r LoadLocal(s), e(e), i Format(*format as u32))
                            }
                        }
                        if idx > 0 {
                            self.op_f(Op::BinOp, JqBinOp::Add as u8, 0, 0);
                        }
                    }
                }
            }
            EK::Array(None) => self.emit_lit(SV::List(Vec::new())),
            EK::Array(Some(inner)) => {
                self.compile_array_collect_with(|c| c.compile_expr(inner, false))?;
            }
            EK::Object(entries) if entries.is_empty() => emit!(self; Pop, ObjInit),
            EK::Object(entries) => self.compile_object(entries, expr.offset)?,
            EK::Field(..) => {
                let (mut chain, mut cur) = (Vec::new(), expr);
                while let EK::Field(target, name, opt) = &cur.kind {
                    chain.push((name.as_str(), *opt));
                    cur = target;
                }
                self.compile_expr(cur, false)?;
                for (name, opt) in chain.into_iter().rev() {
                    let k = self.intern_key(name);
                    self.op_f(Op::Field, opt_flag(opt), 0, k);
                }
            }
            EK::Index(target, index, opt) => {
                self.op(Op::Dup);
                self.emit_paused(|c| c.compile_expr(index, false))?;
                if !target.is_identity() {
                    emit!(self; Swap, e(target), Swap);
                }
                self.op_f(Op::Index, opt_flag(*opt), 0, 0);
            }
            EK::Slice(target, start, end, opt) => {
                let (is, ss, es) = (self.alloc_local(), self.alloc_local(), self.alloc_local());
                self.op_r(Op::StoreLocal, is);
                self.emit_paused(|c| {
                    for (bound, slot) in [(start, ss), (end, es)] {
                        if let Some(b) = bound {
                            emit!(c; r LoadLocal(is), e(b));
                        } else {
                            c.emit_const(SV::Null);
                        }
                        c.op_r(Op::StoreLocal, slot);
                    }
                    Ok(())
                })?;
                emit!(self; r LoadLocal(is), e(target), r LoadLocal(ss), r LoadLocal(es), f Slice(opt_flag(*opt), 0, 0));
            }
            EK::Iter(target, opt) => emit!(self; e(target), f JqIter(opt_flag(*opt), 0, 0)),
            EK::Fact(target, name, is_attr, opt) => {
                let fl = opt_flag(*opt) | if *is_attr { FACT_ATTR } else { 0 };
                match name {
                    FactKey::Static(s) => {
                        let k = self.intern_key(s);
                        emit!(self; e(target), f FactStep(fl, 0, k));
                    }
                    FactKey::Dynamic(ke) => {
                        emit!(self; Dup, e(ke), Swap, e(target), Swap, f FactStep(fl, 0, u32::MAX))
                    }
                }
            }
            EK::Try(body, catch) => self.compile_try(body, catch.as_deref(), tail)?,
            EK::Pipe(_, _) => self.compile_pipe(expr, tail)?,
            EK::Comma(_, _) => {
                let mut items = Vec::new();
                expr.flatten_comma(&mut items);
                let (mut ends, last) = (Vec::with_capacity(items.len() - 1), items.len() - 1);
                for (i, it) in items.into_iter().enumerate() {
                    if i < last {
                        let cpc = self.op(Op::Comma);
                        self.compile_expr(it, false)?;
                        ends.push(self.op(Op::Jump));
                        self.patch(cpc);
                    } else {
                        self.compile_expr(it, tail)?;
                    }
                }
                for j in ends {
                    self.patch(j);
                }
            }
            EK::Alt(a, b) => {
                let acc = self.alloc_acc();
                emit!(self; c(SV::Bool(false)), r AccInit(acc));
                let cpc = self.op(Op::Comma);
                emit!(self; e(a), Dup);
                let fj = self.op(Op::JumpIfFalse);
                emit!(self; c(SV::Bool(true)), r AccStep(acc));
                let e1 = self.op(Op::Jump);
                emit!(self; p(fj), Pop, Empty, p(cpc), r AccLoad(acc));
                let sb = self.op(Op::JumpIfTrue);
                self.compile_expr(b, tail)?;
                let e2 = self.op(Op::Jump);
                emit!(self; p(sb), Pop, Empty, p(e1), p(e2));
            }
            EK::Logic(is_and, lhs, rhs) => self.compile_short_circuit(lhs, rhs, *is_and)?,
            EK::Binary(op, lhs, rhs) => {
                if let Some(rv) = rhs.as_const_scalar(true) {
                    emit!(self; e(lhs), c(rv), f BinOp(*op as u8, 0, 0));
                } else if let Some(lv) = lhs.as_const_scalar(true) {
                    emit!(self; e(rhs), c(lv), Swap, f BinOp(*op as u8, 0, 0));
                } else {
                    emit!(self; Dup, e(rhs), Swap, e(lhs), Swap, f BinOp(*op as u8, 0, 0));
                }
            }
            EK::Neg(inner) => emit!(self; e(inner), Neg),
            EK::Update(op, lhs, rhs) => self.compile_update(*op, lhs, rhs, expr.offset)?,
            EK::If(branches, else_br) => {
                let mut ends = Vec::with_capacity(branches.len());
                for (cond, then_br) in branches {
                    self.op(Op::Dup);
                    self.emit_paused(|c| c.compile_expr(cond, false))?;
                    let jn = self.op(Op::JumpIfFalse);
                    self.compile_expr(then_br, tail)?;
                    ends.push(self.op(Op::Jump));
                    self.patch(jn);
                }
                if let Some(eb) = else_br {
                    self.compile_expr(eb, tail)?;
                }
                for j in ends {
                    self.patch(j);
                }
            }
            EK::Bind(b) => {
                let (source, patterns, body) = b.as_ref();
                let is = self.alloc_local();
                emit!(self; Dup, r StoreLocal(is));
                self.emit_paused(|c| c.compile_expr(source, false))?;
                let saved = self.cur_scope_mut().locals.clone();
                self.compile_patterns_bind(patterns, is)?;
                self.op_r(Op::LoadLocal, is);
                self.compile_expr(body, tail)?;
                self.cur_scope_mut().locals = saved;
            }
            EK::Fold(b) => {
                if b.extract.is_none()
                    && let EK::Iter(target, iopt) = &b.source.kind
                    && target.is_identity()
                    && let [Pattern::Var(vn)] = b.patterns.as_slice()
                    && let EK::Binary(bop @ (JqBinOp::Add | JqBinOp::Sub | JqBinOp::Mul), lhs, rhs) =
                        &b.update.kind
                    && lhs.is_identity()
                    && let Some(path) = extract_field_path(rhs, Some(vn))
                {
                    let code = (*bop as i64) | (i64::from(*iopt) << 8);
                    let is = self.alloc_local();
                    emit!(self; Dup, r StoreLocal(is), c(SV::Int64(code)));
                    self.emit_key_spec(&path);
                    emit!(self; r LoadLocal(is), e(&b.init));
                    self.emit_builtin("_reduce_field_op", 3);
                    return Ok(());
                }
                self.compile_fold(b, tail)?;
            }
            EK::Label(name, body) => {
                let slot = self.alloc_local();
                let saved = self.cur_scope_mut().labels.clone();
                self.cur_scope_mut().labels.insert(name.clone(), slot);
                let lpc = self.op_r(Op::Label, slot);
                self.compile_expr(body, false)?;
                let ej = self.op(Op::Jump);
                emit!(self; p(lpc), Empty, p(ej));
                self.cur_scope_mut().labels = saved;
            }
            EK::Break(name) => {
                let Some((slot, hops)) = self
                    .scopes
                    .iter()
                    .rev()
                    .enumerate()
                    .find_map(|(h, sc)| sc.labels.get(name).map(|&s| (s, h as u32)))
                else {
                    return Err(self.err(
                        expr.offset,
                        JqErrorKind::Semantic,
                        format!("$*{name} is not defined (break label)"),
                    ));
                };
                self.emit(Instr::with_reg(Op::Break, slot, hops));
            }
            EK::Def(..) => {
                let saved = self.cur_scope_mut().defs.clone();
                let (defs, rest) = expr.split_top_defs();
                let dd = self.scopes.len() - 1;
                for decl in defs {
                    let ar = decl.params.len() as u16;
                    let fid = self.reserve_func(&decl.name, ar);
                    self.cur_scope_mut()
                        .defs
                        .insert((decl.name.clone(), ar), (fid, dd));
                    self.push_pending(fid, PendingBody::Decl(decl.clone()));
                }
                self.compile_expr(rest, tail)?;
                self.cur_scope_mut().defs = saved;
            }
            EK::Call(name, args) => self.compile_call(name, args, expr.offset, tail)?,
            EK::Embed(eb) => {
                let eid = self.embeds.len() as u32;
                self.embeds.push(eb.spec.clone());
                match (&eb.target, &eb.arg2) {
                    (None, None) => {
                        self.op_i(Op::Embed, eid);
                    }
                    (None, Some(a2)) => {
                        emit!(self; Dup, e(a2), f Embed(EMBED_HAS_ARG2, 0, eid));
                    }
                    (Some(t), None) => {
                        emit!(self; e(t), i Embed(eid));
                    }
                    (Some(t), Some(a2)) => {
                        emit!(self; Dup, e(t), Swap, e(a2), f Embed(EMBED_HAS_ARG2, 0, eid));
                    }
                }
            }
            EK::Null | EK::Bool(_) | EK::Num(_) | EK::Str(_) => unreachable!(),
        }
        Ok(())
    }

    fn compile_pipe(&mut self, expr: &Expr, tail: bool) -> Result<(), JqError> {
        let mut stages = Vec::new();
        expr.flatten_pipe(&mut stages);
        let (len, mut i) = (stages.len(), 0);
        while i < len {
            if i + 1 < len
                && let EK::Call(name, args) = &stages[i].kind
                && args.len() == 1
            {
                if name == "sort_by"
                    && self.is_unshadowed("sort_by", 1)
                    && let Some(path) = extract_field_path(&args[0], None)
                    && let Some(k) = match_top_k_slice(stages[i + 1])
                {
                    emit!(self; c(SV::Int64(k)));
                    self.emit_key_spec(&path);
                    self.emit_builtin("_sort_field", 2);
                    i += 2;
                    continue;
                }
                if name == "map"
                    && self.is_unshadowed("map", 1)
                    && self.is_unshadowed("add", 0)
                    && let Some(path) = extract_field_path(&args[0], None)
                    && matches!(&stages[i + 1].kind, EK::Call(n2, a2) if n2 == "add" && a2.is_empty())
                {
                    self.emit_key_spec(&path);
                    self.emit_builtin("_map_field_add", 1);
                    i += 2;
                    continue;
                }
            }
            self.compile_expr(stages[i], tail && i + 1 == len)?;
            i += 1;
        }
        Ok(())
    }

    fn compile_fold(&mut self, f: &FoldExpr, tail: bool) -> Result<(), JqError> {
        let (acc, is) = (self.alloc_acc(), self.alloc_local());
        emit!(self; Dup, r StoreLocal(is), Dup, e(&f.init), r AccInit(acc));
        let comma_pc = f.extract.is_none().then(|| self.op(Op::Comma));
        self.emit_paused(|c| c.compile_expr(&f.source, false))?;
        let saved = self.cur_scope_mut().locals.clone();
        self.compile_patterns_bind(&f.patterns, is)?;
        emit!(self; f AccLoad(1, acc, 0), e(&f.update));
        if let Some(ext) = &f.extract {
            emit!(self; Dup, r AccStep(acc));
            if let Some(ex) = ext {
                self.compile_expr(ex, tail)?;
            }
        } else {
            self.op_f(Op::AccStep, ACC_STEP_BACKTRACK, acc, 0);
        }
        self.cur_scope_mut().locals = saved;
        if let Some(cpc) = comma_pc {
            emit!(self; p(cpc), Pop, f AccLoad(1, acc, 0));
        }
        Ok(())
    }

    fn compile_try(
        &mut self,
        body: &Expr,
        catch: Option<&Expr>,
        tail: bool,
    ) -> Result<(), JqError> {
        let tpc = self.op_f(Op::TryBegin, opt_flag(catch.is_none()), 0, 0);
        emit!(self; e(body), TryEnd);
        let ej = self.op(Op::Jump);
        self.patch(tpc);
        if let Some(h) = catch {
            self.compile_expr(h, tail)?;
        } else {
            emit!(self; Pop, Empty);
        }
        self.patch(ej);
        Ok(())
    }

    fn emit_load_var(&mut self, name: &str, off: usize) -> Result<(), JqError> {
        for (hops, sc) in self.scopes.iter().rev().enumerate() {
            if let Some(&slot) = sc.locals.get(name) {
                if hops == 0 {
                    self.op_f(Op::LoadLocal, 1, slot, 0);
                } else {
                    self.op_f(Op::LoadUpLocal, 1, slot, hops as u32);
                }
                return Ok(());
            }
        }
        let gid = self
            .ctx
            .own_ns
            .as_ref()
            .and_then(|ns| self.global_map.get(&format!("{ns}::{name}")).copied())
            .or_else(|| self.global_map.get(name).copied());
        if let Some(gid) = gid {
            self.op_i(Op::LoadGlobal, gid);
            return Ok(());
        }
        let own_pfx = self.ctx.own_ns.as_ref().map(|ns| format!("{ns}::"));
        let cands = self
            .scopes
            .iter()
            .rev()
            .flat_map(|sc| sc.locals.keys().map(String::as_str))
            .filter(|k| !k.starts_with("__") && !k.starts_with("*label-"))
            .chain(self.global_map.keys().filter_map(|k| {
                own_pfx
                    .as_deref()
                    .and_then(|p| k.strip_prefix(p))
                    .or_else(|| (!k.contains("::")).then_some(k.as_str()))
            }));
        let hint = crate::lang::did_you_mean(name, cands).map(|s| format!("${s}"));
        Err(self.err(
            off,
            JqErrorKind::Semantic,
            fmt_undef(&format!("${name}"), hint.as_deref()),
        ))
    }

    fn compile_short_circuit(&mut self, a: &Expr, b: &Expr, is_and: bool) -> Result<(), JqError> {
        let jmp = if is_and {
            Op::JumpIfFalse
        } else {
            Op::JumpIfTrue
        };
        self.op(Op::Dup);
        self.emit_paused(|c| c.compile_expr(a, false))?;
        let j1 = self.op(jmp);
        self.emit_paused(|c| c.compile_expr(b, false))?;
        let j2 = self.op(jmp);
        self.emit_const(SV::Bool(is_and));
        let je = self.op(Op::Jump);
        emit!(self; p(j1), Pop, p(j2), c(SV::Bool(!is_and)), p(je));
        Ok(())
    }

    fn compile_patterns_bind(&mut self, patterns: &[Pattern], is: u16) -> Result<(), JqError> {
        let mut all_vars = Vec::new();
        for p in patterns {
            collect_pattern_vars(p, &mut all_vars);
        }
        let null_c = self.intern_const(SV::Null);
        for v in &all_vars {
            let s = self.alloc_local();
            self.cur_scope_mut().locals.insert(v.clone(), s);
        }
        if patterns.len() == 1 {
            return self.compile_pattern_bind(&patterns[0], is);
        }
        let vs = self.alloc_local();
        self.op_r(Op::StoreLocal, vs);
        let mut ok_jumps = Vec::new();
        for (idx, p) in patterns.iter().enumerate() {
            let tpc = (idx + 1 < patterns.len()).then(|| self.op_f(Op::TryBegin, 2, 0, 0));
            for v in &all_vars {
                let s = self.local_slot(v);
                emit!(self; i PushConst(null_c), r StoreLocal(s));
            }
            self.op_r(Op::LoadLocal, vs);
            self.compile_pattern_bind(p, is)?;
            if let Some(pc) = tpc {
                ok_jumps.push(self.op(Op::Jump));
                emit!(self; p(pc), Pop);
            }
        }
        for j in ok_jumps {
            self.patch(j);
        }
        Ok(())
    }

    fn compile_pattern_bind(&mut self, pat: &Pattern, is: u16) -> Result<(), JqError> {
        match pat {
            Pattern::Var(v) => {
                let s = self.local_slot(v);
                self.op_r(Op::StoreLocal, s);
            }
            Pattern::Array(pats) => {
                let tmp = self.alloc_local();
                self.op_r(Op::StoreLocal, tmp);
                for (i, sub) in pats.iter().enumerate().rev() {
                    emit!(self; r LoadLocal(tmp), c(SV::Int64(i as i64)), Index);
                    self.compile_pattern_bind(sub, is)?;
                }
            }
            Pattern::Object(entries) => {
                let tmp = self.alloc_local();
                self.op_r(Op::StoreLocal, tmp);
                for ent in entries {
                    self.op_r(Op::LoadLocal, tmp);
                    match &ent.key {
                        ObjPatKey::Static(k) => self.emit_const(SV::Utf8(k.clone())),
                        ObjPatKey::Dynamic(ke) => emit!(self; r LoadLocal(is), e(ke)),
                    }
                    self.op(Op::Index);
                    if let Some(vb) = &ent.var_binding {
                        let vs = self.local_slot(vb);
                        emit!(self; Dup, r StoreLocal(vs));
                    }
                    self.compile_pattern_bind(&ent.pat, is)?;
                }
            }
        }
        Ok(())
    }

    fn compile_update(
        &mut self,
        op: UpdateOp,
        lhs: &Expr,
        rhs: &Expr,
        off: usize,
    ) -> Result<(), JqError> {
        match op {
            UpdateOp::Assign => {
                let (vs, acc) = (self.alloc_local(), self.alloc_acc());
                emit!(self; Dup, e(rhs), r StoreLocal(vs), Dup, r AccInit(acc));
                let cpc = self.op(Op::Comma);
                emit!(self; PathBegin, e(lhs), PathEnd, r AccLoad(acc), Swap, r LoadLocal(vs), SetPath,
                      f AccStep(ACC_STEP_BACKTRACK, acc, 0), p(cpc), Pop, r AccLoad(acc));
            }
            UpdateOp::Modify => {
                if let Some(steps) = extract_static_lens(lhs) {
                    return self.emit_paused(|c| c.compile_modify_lens(&steps, rhs));
                }
                let (va, da) = (self.alloc_acc(), self.alloc_acc());
                let (ps, ls, ns) = (self.alloc_local(), self.alloc_local(), self.alloc_local());
                emit!(self; Dup, r AccInit(va), c(SV::List(Vec::new())), r AccInit(da));
                let done_c = self.op(Op::Comma);
                emit!(self; PathBegin, e(lhs), PathEnd, r StoreLocal(ps));
                let lpc = self.op_r(Op::Label, ls);
                let after_rhs = self.op(Op::Comma);
                emit!(self; f AccLoad(2, va, 0), r LoadLocal(ps), GetPath, e(rhs), r StoreLocal(ns),
                      f AccLoad(1, va, 0), r LoadLocal(ps), r LoadLocal(ns), SetPath, r AccStep(va), r Break(ls),
                      p(after_rhs), Pop, r LoadLocal(ps), r ArrayPush(da), p(lpc), Empty,
                      p(done_c), Pop, r AccLoad(va), r AccLoad(da), DelPaths);
            }
            _ => {
                let tmp = format!("__upd_{}", self.cur_scope_mut().next_local);
                let (ve, ie) = (
                    Box::new(Expr::new(off, EK::Var(tmp.clone()))),
                    Box::new(Expr::new(off, EK::Identity)),
                );
                let comb = Expr::new(
                    off,
                    match op.to_bin_op() {
                        Some(bop) => EK::Binary(bop, ie, ve),
                        None => EK::Alt(ie, ve),
                    },
                );
                let upd = Expr::new(
                    off,
                    EK::Update(UpdateOp::Modify, Box::new(lhs.clone()), Box::new(comb)),
                );
                self.compile_expr(
                    &Expr::new(
                        off,
                        EK::Bind(Box::new((rhs.clone(), vec![Pattern::Var(tmp)], upd))),
                    ),
                    false,
                )?;
            }
        }
        Ok(())
    }

    fn compile_call(
        &mut self,
        name: &str,
        args: &[Expr],
        off: usize,
        tail: bool,
    ) -> Result<(), JqError> {
        let (arity, ar_u16, depth) = (args.len(), args.len() as u16, self.scopes.len() - 1);
        if let Some((alias, rest)) = name.split_once("::") {
            for (local, res) in self.ctx.aliases.iter().rev() {
                if local == alias
                    && let Some(&(fid, _)) =
                        self.scopes[0].defs.get(&(format!("{res}::{rest}"), ar_u16))
                {
                    return self.emit_call_def(fid, depth, args, tail);
                }
            }
        }
        let key = (String::from(name), ar_u16);
        for (hops, sc) in self.scopes.iter().rev().enumerate() {
            if let Some(&(fid, dd)) = sc.defs.get(&key) {
                return self.emit_call_def(fid, depth.saturating_sub(dd), args, tail);
            }
            if arity == 0
                && let Some(&pi) = sc.params.get(name)
            {
                self.emit(Instr::with_reg(Op::CallClosure, pi, hops as u32));
                return Ok(());
            }
        }
        if !name.contains("::")
            && let Some(ref ns) = self.ctx.own_ns
            && let Some(&(fid, _)) = self.scopes[0].defs.get(&(format!("{ns}::{name}"), ar_u16))
        {
            return self.emit_call_def(fid, depth, args, tail);
        }
        macro_rules! ret {
            ($($b:tt)*) => {{ $($b)*; return Ok(()); }};
        }
        match (name, arity) {
            ("empty", 0) => ret!(emit!(self; Pop, Empty)),
            ("not", 0) => ret!(self.op(Op::Not)),
            ("error", 0) => ret!(self.op(Op::Throw)),
            ("error", 1) => ret!(emit!(self; e(&args[0]), Throw)),
            ("halt", 0) => ret!(self.op(Op::Halt)),
            ("halt_error", 1) => ret!(emit!(self; Dup, e(&args[0]), f Halt(HALT_WITH_VALUE, 0, 0))),
            ("path", 1) => ret!(emit!(self; PathBegin, e(&args[0]), PathEnd)),
            ("select", 1) => return self.compile_select(&args[0]),
            ("getpath", 1) => ret!(
                self.op(Op::Dup);
                self.emit_paused(|c| c.compile_expr(&args[0], false))?;
                self.op(Op::GetPath)
            ),
            ("delpaths", 1) => ret!(emit!(self; Dup, e(&args[0]), DelPaths)),
            ("setpath", 2) => ret!(
                let s = self.alloc_local();
                emit!(self; Dup, r StoreLocal(s), r LoadLocal(s), e(&args[1]), r LoadLocal(s), e(&args[0]), Swap, SetPath)
            ),
            ("map", 1) => {
                return self.compile_array_collect_with(|c| {
                    emit!(c; f JqIter(0, 0, 0), e(&args[0]));
                    Ok(())
                });
            }
            ("sort_by" | "group_by" | "unique_by" | "min_by" | "max_by", 1) => {
                if let Some(path) = extract_field_path(&args[0], None) {
                    let (bn, extra) = match name {
                        "sort_by" => ("_sort_field", Some(SV::Int64(-1))),
                        "group_by" => ("_group_field", None),
                        "unique_by" => ("_unique_field", None),
                        _ => ("_minmax_field", Some(SV::Bool(name == "max_by"))),
                    };
                    if let Some(c) = extra.clone() {
                        self.emit_const(c);
                    }
                    self.emit_key_spec(&path);
                    self.emit_builtin(bn, 1 + u16::from(extra.is_some()));
                    return Ok(());
                }
            }
            _ => {}
        }
        if is_known_builtin(name, arity) {
            if arity > 0 {
                let s = self.alloc_local();
                emit!(self; Dup, r StoreLocal(s));
                for idx in 0..arity {
                    let a = &args[if name == "range" {
                        idx
                    } else {
                        arity - 1 - idx
                    }];
                    emit!(self; r LoadLocal(s), e(a));
                }
            }
            self.emit_builtin(name, ar_u16);
            return Ok(());
        }
        if let Some(fid) = self.ensure_prelude_func(name, ar_u16)? {
            return self.emit_call_def(fid, depth, args, tail);
        }
        Err(self.err(
            off,
            JqErrorKind::Semantic,
            self.format_undef_call_msg(name, arity),
        ))
    }

    fn collect_scope_arities(&self, target: &str, out: &mut Vec<usize>) {
        for sc in self.scopes.iter().rev() {
            for (n, ar) in sc.defs.keys() {
                if n == target && !out.contains(&usize::from(*ar)) {
                    out.push(usize::from(*ar));
                }
            }
            if sc.params.contains_key(target) && !out.contains(&0) {
                out.push(0);
            }
        }
        known_func_arities(target, out);
    }

    fn format_undef_call_msg(&self, name: &str, arity: usize) -> String {
        let fmt_arities = |fname: &str, ars: &[usize]| -> String {
            let parts: Vec<String> = ars.iter().map(|a| format!("{fname}/{a}")).collect();
            match parts.as_slice() {
                [] => String::new(),
                [a] => a.clone(),
                [a, b] => format!("{a} or {b}"),
                _ => format!(
                    "{}, or {}",
                    parts[..parts.len() - 1].join(", "),
                    parts.last().unwrap()
                ),
            }
        };
        let what = format!("{name}/{arity}");
        let mut ars = Vec::new();
        self.collect_scope_arities(name, &mut ars);
        if !ars.is_empty() {
            return fmt_undef(&what, Some(&fmt_arities(name, &ars)));
        }
        let mut names: Vec<&str> = all_public_func_names().collect();
        for sc in self.scopes.iter().rev() {
            names.extend(
                sc.defs
                    .keys()
                    .map(|(n, _)| n.as_str())
                    .filter(|n| !n.starts_with('_') && !n.contains("::"))
                    .chain(sc.params.keys().map(String::as_str)),
            );
        }
        let hint = crate::lang::did_you_mean(name, names).map(|sug| {
            let mut sug_ars = Vec::new();
            self.collect_scope_arities(sug, &mut sug_ars);
            if sug_ars.contains(&arity) {
                format!("{sug}/{arity}")
            } else if !sug_ars.is_empty() {
                fmt_arities(sug, &sug_ars)
            } else {
                String::from(sug)
            }
        });
        fmt_undef(&what, hint.as_deref())
    }

    fn compile_modify_lens(&mut self, steps: &[StaticLensStep], rhs: &Expr) -> Result<(), JqError> {
        let mut iter_pcs = Vec::with_capacity(steps.len());
        for step in steps {
            let pair = match step {
                StaticLensStep::Field(name) => {
                    let k = self.intern_key(name);
                    self.op_f(Op::ModifyLens, 0, 0, k);
                    None
                }
                StaticLensStep::Index(i) => {
                    let cid = self.intern_const(SV::Int64(*i));
                    self.op_f(Op::ModifyLens, 1, 0, cid);
                    None
                }
                StaticLensStep::Iter => {
                    let enter_pc = self.op_f(Op::ModifyLens, 2, 0, 0);
                    Some((enter_pc, self.code.len()))
                }
            };
            iter_pcs.push(pair);
        }
        let arm_pc = self.op_f(Op::ModifyLens, 3, 0, 0);
        emit!(self; e(rhs), f ModifyLens(4, 0, 0));
        let skip_empty = self.op(Op::Jump);
        emit!(self; p(arm_pc), f ModifyLens(5, 0, 0), p(skip_empty));
        for item in iter_pcs.into_iter().rev() {
            let loop_pc = item.map_or(0, |(_, l)| l as u32);
            self.op_f(Op::ModifyLens, 6, 0, loop_pc);
            if let Some((enter_pc, _)) = item {
                self.patch(enter_pc);
            }
        }
        Ok(())
    }

    fn emit_call_def(
        &mut self,
        fid: u32,
        hops: usize,
        args: &[Expr],
        tail: bool,
    ) -> Result<(), JqError> {
        for arg in args {
            let tid = self.reserve_func("<arg>", 0);
            self.push_pending(tid, PendingBody::Expr(arg.clone()));
            self.op_i(Op::MakeClosure, tid);
        }
        let op = if tail && hops <= u8::MAX as usize {
            Op::TailCallDef
        } else {
            Op::CallDef
        };
        self.op_f(
            op,
            u8::try_from(hops).unwrap_or(u8::MAX),
            args.len() as u16,
            fid,
        );
        Ok(())
    }
}

enum StaticLensStep {
    Field(String),
    Index(i64),
    Iter,
}

fn push_static_lens(expr: &Expr, rev: &mut Vec<StaticLensStep>, depth: usize) -> bool {
    if depth > 64 {
        return false;
    }
    match &expr.kind {
        EK::Identity => true,
        EK::Field(target, name, false) => {
            rev.push(StaticLensStep::Field(name.clone()));
            push_static_lens(target, rev, depth + 1)
        }
        EK::Index(target, index, false) => {
            let EK::Num(NumLit::Int(i)) = index.kind else {
                return false;
            };
            rev.push(StaticLensStep::Index(i));
            push_static_lens(target, rev, depth + 1)
        }
        EK::Iter(target, false) => {
            rev.push(StaticLensStep::Iter);
            push_static_lens(target, rev, depth + 1)
        }
        EK::Pipe(a, b) => {
            push_static_lens(b, rev, depth + 1) && push_static_lens(a, rev, depth + 1)
        }
        _ => false,
    }
}

fn extract_static_lens(expr: &Expr) -> Option<Vec<StaticLensStep>> {
    let mut rev = Vec::new();
    (push_static_lens(expr, &mut rev, 0) && !rev.is_empty() && rev.len() <= 64).then(|| {
        rev.reverse();
        rev
    })
}

fn strip_unused_path_pauses(code: &mut Vec<Instr>, funcs: &mut [JqFuncMeta]) {
    let is_pause = |i: &Instr| i.op == Op::PathBegin && i.flags != 0;
    if code.iter().any(|i| i.op == Op::PathBegin && i.flags == 0) || !code.iter().any(is_pause) {
        return;
    }
    let mut remap = Vec::with_capacity(code.len() + 1);
    let mut new_pc = 0u32;
    for ins in code.iter() {
        remap.push(new_pc);
        new_pc += u32::from(!is_pause(ins));
    }
    remap.push(new_pc);
    code.retain(|ins| !is_pause(ins));
    for ins in code.iter_mut() {
        let is_pc = matches!(
            ins.op,
            Op::Comma
                | Op::Jump
                | Op::JumpIfFalse
                | Op::JumpIfTrue
                | Op::JumpIfAbsent
                | Op::TryBegin
                | Op::Label
        ) || (ins.op == Op::ModifyLens
            && (matches!(ins.flags, 2 | 3) || (ins.flags == 6 && ins.imm32 != 0)));
        if is_pc && let Some(&mapped) = remap.get(ins.imm32 as usize) {
            ins.imm32 = mapped;
        }
    }
    for f in funcs.iter_mut() {
        if let Some(&mapped) = remap.get(f.entry_pc as usize) {
            f.entry_pc = mapped;
        }
    }
}

fn extract_field_path(mut expr: &Expr, base_var: Option<&str>) -> Option<Vec<String>> {
    let mut rev = Vec::new();
    loop {
        match (&expr.kind, base_var) {
            (EK::Identity, None) => break,
            (EK::Var(v), Some(vn)) if v == vn => break,
            (EK::Field(target, name, false), _) => {
                rev.push(name.clone());
                expr = target;
            }
            _ => return None,
        }
    }
    rev.reverse();
    Some(rev)
}

fn match_top_k_slice(expr: &Expr) -> Option<i64> {
    let EK::Slice(target, start, Some(end_e), false) = &expr.kind else {
        return None;
    };
    let ok = target.is_identity()
        && matches!(
            start.as_deref().map(|s| &s.kind),
            None | Some(EK::Num(NumLit::Int(0)))
        );
    match (ok, &end_e.kind) {
        (true, EK::Num(NumLit::Int(k))) if *k >= 0 => Some(*k),
        _ => None,
    }
}

fn collect_pattern_vars(pat: &Pattern, out: &mut Vec<String>) {
    match pat {
        Pattern::Var(v) if !out.contains(v) => out.push(v.clone()),
        Pattern::Array(ps) => ps.iter().for_each(|p| collect_pattern_vars(p, out)),
        Pattern::Object(es) => {
            for e in es {
                if let Some(vb) = &e.var_binding
                    && !out.contains(vb)
                {
                    out.push(vb.clone());
                }
                collect_pattern_vars(&e.pat, out);
            }
        }
        _ => {}
    }
}

fn const_eq(a: &SV, b: &SV) -> bool {
    match (a, b) {
        (SV::Float64(x), SV::Float64(y)) => x.to_bits() == y.to_bits(),
        _ => a == b,
    }
}
