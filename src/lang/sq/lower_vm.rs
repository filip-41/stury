//! Unified bytecode compiler lowering ALL `sq` programs (`Query`, `Check`, `Update`, `ShapeOnly`)
//! directly into [`JqProgram`] (`EvalDialect::Sq`) for execution on `JqSession` / `JqVm`.

#![forbid(unsafe_code)]

use alloc::collections::BTreeMap;
use alloc::string::{String, ToString};
use alloc::{vec, vec::Vec};

use crate::ir::{
    EvalDialect, FACT_ATTR, FrameBound as IrFrameBound, FrameExclude as IrFrameExclude,
    FrameKind as IrFrameKind, Instr, JqBinOp, JqEmbedSpec, JqFuncMeta, JqProgram, Op, STEP_OPT,
    SqFastCheckSpec, SqFastMsgPart, SqGroupSpec, SqPatternKind, SqPatternSpec, SqPrimType,
    SqSortDir, SqSpecs, SqStructPat, SqTypeSpec, SqWindowSpec, WindowFrame as IrWindowFrame,
};
use crate::model::columnar::ScalarValue;

use super::ast::*;
use super::check::lookup_builtin_sig;

/// Lowers any checked `sq` program directly into [`JqProgram`] (`EvalDialect::Sq`).
pub(crate) fn try_lower_to_vm(
    prog: &Program,
    shapes: &[ShapeDecl],
    input_type: Option<&TypeExpr>,
    std_aliases: &BTreeMap<String, String>,
) -> Option<JqProgram> {
    let mut c = VmCompiler::new(shapes, std_aliases);

    // Pre-register all `def` function ids so forward & mutual recursion work cleanly.
    for decl in &prog.decls {
        if let Decl::Def(dd) = decl {
            let fid = c.push_func_meta(dd.name.clone(), dd.params.len() as u16);
            c.def_ids.insert(dd.name.clone(), fid);
            c.def_meta.insert(dd.name.clone(), dd.clone());
        }
    }

    let jump_main = c.op(Op::Jump);

    for decl in &prog.decls {
        if let Decl::Def(dd) = decl {
            let fid = c.def_ids[&dd.name];
            c.compile_func(fid, dd.params.len() as u16, |c| {
                for (i, p) in dd.params.iter().enumerate() {
                    c.bind_local(p.name.clone(), i as u16);
                    if matches!(p.ty, Some(TypeExpr::Seq)) {
                        c.mark_seq_local(p.name.clone());
                    } else if let Some(ref ty) = p.ty
                        && !matches!(ty, TypeExpr::Any)
                    {
                        c.load(i as u16);
                        c.validate_ty(
                            ty,
                            &alloc::format!(
                                "parameter '{}' of '{}' validation failed",
                                p.name,
                                dd.name
                            ),
                        );
                        c.op(Op::Pop);
                    }
                }
                c.compile_expr(&dd.body);
                if let Some(ref rty) = dd.ret_ty
                    && !matches!(rty, TypeExpr::Any)
                {
                    c.validate_ty(
                        rty,
                        &alloc::format!("return value of '{}' validation failed", dd.name),
                    );
                }
            });
        }
    }

    c.patch_here(jump_main);

    if let Some(ty) = input_type
        && matches!(prog.body, ProgramBody::Expr(_))
    {
        c.op(Op::LoadInput);
        c.validate_ty(ty, "input validation failed");
        c.op(Op::Pop);
    }

    for decl in &prog.decls {
        match decl {
            Decl::Source(sd) => {
                c.load_global("sources");
                c.field(&sd.name, true);
                if let Some(ref ty) = sd.ty {
                    c.validate_ty(
                        ty,
                        &alloc::format!("source '{}' validation failed", sd.name),
                    );
                }
                c.store_local(sd.name.clone());
            }
            Decl::Let { pat, ty, value, .. } => {
                let is_seq = c.is_seq_expr(value);
                c.emit_let(pat, ty.as_ref(), value, is_seq);
            }
            _ => {}
        }
    }

    match &prog.body {
        ProgramBody::Expr(body) => {
            c.compile_expr(body);
            c.op(Op::Ret);
        }
        ProgramBody::Check(items) => c.emit_check_program(input_type, Some(items)),
        ProgramBody::ShapeOnly => match input_type {
            Some(ty) => c.emit_check_program(Some(ty), None),
            None => {
                c.op(Op::Empty);
            }
        },
        ProgramBody::Update(items) => {
            c.compile_update_items(items, &mut BTreeMap::new());
            c.k(ScalarValue::Bool(true));
            c.op(Op::Ret);
        }
    }

    if c.failed {
        return None;
    }
    let mut program = JqProgram::new(c.code, c.consts, c.key_consts, EvalDialect::Sq);
    program.funcs = c.funcs;
    program.globals = c.globals;
    program.embeds = c.embeds;
    program.patterns = c.patterns;
    program.sq_specs = (!c.sq_specs.is_empty()).then(|| alloc::boxed::Box::new(c.sq_specs));
    program.entry_locals = c.frames[0].next_local;
    program.entry_accs = c.frames[0].next_acc;
    Some(program)
}

fn intern<T: PartialEq>(list: &mut Vec<T>, val: T) -> u32 {
    if let Some(p) = list.iter().position(|x| x == &val) {
        return p as u32;
    }
    let id = list.len() as u32;
    list.push(val);
    id
}

fn def_arg_is_seq(dd: &DefDecl, i: usize) -> bool {
    dd.params
        .get(i)
        .is_some_and(|p| matches!(p.ty, Some(TypeExpr::Seq)))
}

fn builtin_arg_is_seq(seq_mask: u32, i: usize) -> bool {
    (seq_mask & (1 << 31)) != 0 || (i < 31 && ((seq_mask >> i) & 1) != 0)
}

struct Frame {
    locals: Vec<BTreeMap<String, (u16, bool)>>,
    next_local: u16,
    next_acc: u16,
}

impl Frame {
    fn new(n: u16) -> Self {
        Self {
            locals: vec![BTreeMap::new()],
            next_local: n,
            next_acc: 0,
        }
    }
}

struct VmCompiler<'a> {
    code: Vec<Instr>,
    consts: Vec<ScalarValue>,
    key_consts: Vec<String>,
    funcs: Vec<JqFuncMeta>,
    globals: Vec<String>,
    embeds: Vec<JqEmbedSpec>,
    patterns: Vec<SqPatternSpec>,
    sq_specs: SqSpecs,
    def_ids: BTreeMap<String, u32>,
    def_meta: BTreeMap<String, DefDecl>,
    std_aliases: &'a BTreeMap<String, String>,
    frames: Vec<Frame>,
    win_slots: BTreeMap<usize, u16>,
    failed: bool,
}

impl<'a> VmCompiler<'a> {
    fn new(shapes: &[ShapeDecl], std_aliases: &'a BTreeMap<String, String>) -> Self {
        let mut sq_specs = SqSpecs::default();
        for sd in shapes {
            let tid = lower_fields(&sd.fields, sd.open, &mut sq_specs.types);
            sq_specs.shapes.push((sd.name.clone(), tid));
        }
        Self {
            code: Vec::new(),
            consts: Vec::new(),
            key_consts: Vec::new(),
            funcs: Vec::new(),
            globals: Vec::new(),
            embeds: Vec::new(),
            patterns: Vec::new(),
            sq_specs,
            def_ids: BTreeMap::new(),
            def_meta: BTreeMap::new(),
            std_aliases,
            frames: vec![Frame::new(0)],
            win_slots: BTreeMap::new(),
            failed: false,
        }
    }

    fn push_func_meta(&mut self, name: String, num_params: u16) -> u32 {
        let fid = self.funcs.len() as u32;
        self.funcs.push(JqFuncMeta {
            name,
            entry_pc: 0,
            num_params,
            num_locals: num_params,
            num_accs: 0,
            capture_depth: 0,
        });
        fid
    }

    fn compile_func(&mut self, fid: u32, num_params: u16, body: impl FnOnce(&mut Self)) {
        let entry_pc = self.code.len() as u32;
        self.frames.push(Frame::new(num_params));
        body(self);
        self.op(Op::FuncRet);
        let f = self.frames.pop().unwrap();
        let fm = &mut self.funcs[fid as usize];
        (fm.entry_pc, fm.num_locals, fm.num_accs) = (entry_pc, f.next_local, f.next_acc);
    }

    fn in_block(&mut self, f: impl FnOnce(&mut Self)) {
        self.frames.last_mut().unwrap().locals.push(BTreeMap::new());
        f(self);
        let frame = self.frames.last_mut().unwrap();
        if frame.locals.len() > 1 {
            frame.locals.pop();
        }
    }

    fn bind_local(&mut self, name: String, slot: u16) {
        self.frames
            .last_mut()
            .unwrap()
            .locals
            .last_mut()
            .unwrap()
            .insert(name, (slot, false));
    }

    fn cur_block_slot(&mut self, name: &str) -> u16 {
        self.frames
            .last()
            .unwrap()
            .locals
            .last()
            .unwrap()
            .get(name)
            .map(|&(s, _)| s)
            .unwrap_or_else(|| self.alloc_local(String::from(name)))
    }

    fn mark_seq_local(&mut self, name: String) {
        if let Some(entry) = self
            .frames
            .last_mut()
            .unwrap()
            .locals
            .last_mut()
            .unwrap()
            .get_mut(&name)
        {
            entry.1 = true;
            return;
        }
        let s = self.alloc_temp();
        self.frames
            .last_mut()
            .unwrap()
            .locals
            .last_mut()
            .unwrap()
            .insert(name, (s, true));
    }

    fn is_seq_local(&self, name: &str) -> bool {
        self.lookup_local_info(name)
            .is_some_and(|(_, _, is_seq)| is_seq)
    }

    fn alloc_local(&mut self, name: String) -> u16 {
        let s = self.alloc_temp();
        self.bind_local(name, s);
        s
    }

    fn alloc_temp(&mut self) -> u16 {
        let f = self.frames.last_mut().unwrap();
        let s = f.next_local;
        f.next_local += 1;
        s
    }

    fn lookup_local_info(&self, name: &str) -> Option<(usize, u16, bool)> {
        self.frames.iter().rev().enumerate().find_map(|(h, f)| {
            f.locals
                .iter()
                .rev()
                .find_map(|s| s.get(name).copied())
                .map(|(s, is_seq)| (h, s, is_seq))
        })
    }

    fn lookup_local(&self, name: &str) -> Option<(usize, u16)> {
        self.lookup_local_info(name).map(|(h, s, _)| (h, s))
    }

    fn emit(&mut self, i: Instr) -> usize {
        let idx = self.code.len();
        self.code.push(i);
        idx
    }
    fn op(&mut self, o: Op) -> usize {
        self.emit(Instr::new(o, 0))
    }
    fn op_r(&mut self, o: Op, r: u16) -> usize {
        self.emit(Instr::with_reg(o, r, 0))
    }
    fn op_f(&mut self, o: Op, f: u8, imm: u32) -> usize {
        self.emit(Instr::with_flags(o, f, 0, imm))
    }
    fn bop(&mut self, b: JqBinOp) {
        self.op_f(Op::BinOp, b as u8, 0);
    }
    fn j_if_absent(&mut self) -> usize {
        self.op_f(Op::JumpIfAbsent, STEP_OPT, 0)
    }
    fn patch_here(&mut self, idx: usize) {
        self.code[idx].imm32 = self.code.len() as u32;
    }
    fn patch_all(&mut self, jumps: &[usize]) {
        let pc = self.code.len() as u32;
        for &j in jumps {
            self.code[j].imm32 = pc;
        }
    }
    fn load(&mut self, s: u16) {
        self.op_r(Op::LoadLocal, s);
    }
    fn store(&mut self, s: u16) {
        self.op_r(Op::StoreLocal, s);
    }
    fn store_temp(&mut self) -> u16 {
        let s = self.alloc_temp();
        self.store(s);
        s
    }
    fn eval_temp(&mut self, expr: &Expr) -> u16 {
        self.compile_expr(expr);
        self.store_temp()
    }
    fn eval_opt_temp(&mut self, expr: Option<&Expr>) -> Option<u16> {
        Some(self.eval_temp(expr?))
    }
    fn store_local(&mut self, name: String) -> u16 {
        let s = self.alloc_local(name);
        self.store(s);
        s
    }
    fn load_var(&mut self, hops: usize, s: u16) {
        if hops == 0 {
            self.load(s);
        } else {
            self.emit(Instr::with_reg(Op::LoadUpLocal, s, hops as u32));
        }
    }
    fn load_global(&mut self, name: &str) {
        let g = intern(&mut self.globals, String::from(name));
        self.emit(Instr::new(Op::LoadGlobal, g));
    }
    fn field(&mut self, name: &str, opt: bool) {
        let k = intern(&mut self.key_consts, String::from(name));
        self.op_f(Op::Field, if opt { STEP_OPT } else { 0 }, k);
    }
    fn builtin(&mut self, name: &str, arity: u16) {
        if let Some(id) = Op::sq_builtin_id(name) {
            self.emit(Instr::call_builtin_id(arity, id));
        } else {
            let k = intern(&mut self.key_consts, String::from(name));
            self.emit(Instr::with_reg(Op::CallBuiltin, arity, k));
        }
    }
    fn iter_arr(&mut self) {
        self.builtin("__sq_iter_arr", 1);
    }
    fn select_expr(&mut self, cond: &Expr) {
        self.compile_expr(cond);
        self.op(Op::Select);
    }
    fn k(&mut self, v: ScalarValue) {
        let c = intern(&mut self.consts, v);
        self.emit(Instr::new(Op::PushConst, c));
    }
    fn k_str(&mut self, s: &str) {
        self.k(ScalarValue::Utf8(String::from(s)));
    }
    fn k_opt_str(&mut self, s: Option<&str>) {
        match s {
            Some(x) => self.k_str(x),
            None => self.k(ScalarValue::Null),
        }
    }
    fn k_i64(&mut self, n: i64) {
        self.k(ScalarValue::Int64(n));
    }
    fn load_index(&mut self, arr: u16, idx: i64) {
        self.load(arr);
        self.k_i64(idx);
        self.op(Op::Index);
    }

    fn begin_fork(&mut self) -> usize {
        self.k(ScalarValue::Null);
        let j = self.op(Op::Comma);
        self.op(Op::Pop);
        j
    }
    fn end_fork(&mut self, j: usize) {
        self.patch_here(j);
        self.op(Op::Pop);
    }
    fn fork_push(&mut self, acc: u16, body: impl FnOnce(&mut Self)) {
        let j = self.begin_fork();
        body(self);
        self.op_r(Op::ArrayPush, acc);
        self.end_fork(j);
    }
    fn fork_push_present(&mut self, acc: u16, body: impl FnOnce(&mut Self)) {
        let j = self.begin_fork();
        body(self);
        let j_skip = self.j_if_absent();
        self.op_r(Op::ArrayPush, acc);
        self.patch_here(j_skip);
        self.op(Op::Empty);
        self.end_fork(j);
    }
    fn fork_block(&mut self, body: impl FnOnce(&mut Self)) {
        let j = self.begin_fork();
        self.in_block(body);
        self.op(Op::Empty);
        self.end_fork(j);
    }
    fn acc_init(&mut self, v: ScalarValue) -> u16 {
        let f = self.frames.last_mut().unwrap();
        let a = f.next_acc;
        f.next_acc += 1;
        self.k(v);
        self.op_r(Op::AccInit, a);
        a
    }
    fn acc_list(&mut self) -> u16 {
        self.acc_init(ScalarValue::List(Vec::new()))
    }
    fn inc_acc(&mut self, acc: u16) -> u16 {
        self.op_r(Op::AccLoad, acc);
        let i = self.store_temp();
        self.load(i);
        self.k_i64(1);
        self.bop(JqBinOp::Add);
        self.op_r(Op::AccStep, acc);
        i
    }
    fn emit_finding(
        &mut self,
        acc: u16,
        sev: &str,
        msg: impl FnOnce(&mut Self),
        view: impl FnOnce(&mut Self),
    ) {
        self.fork_push(acc, |c| {
            c.k_str(sev);
            msg(c);
            view(c);
            c.builtin("__sq_finding", 3);
        });
    }

    fn emit_let(&mut self, pat: &Pattern, ty: Option<&TypeExpr>, value: &Expr, is_seq: bool) {
        if is_seq {
            self.compile_collect_array(value);
        } else {
            self.compile_expr(value);
        }
        if let Some(t) = ty {
            self.validate_ty(t, "let validation failed");
        }
        if let PatternKind::Bind(name) = &pat.kind {
            self.store_local(name.clone());
            if is_seq {
                self.mark_seq_local(name.clone());
            }
            return;
        }
        let subj = self.store_temp();
        self.emit_pat_or(pat, subj, |c| c.builtin("__sq_let_fail", 0));
    }

    fn emit_pat_or(&mut self, pat: &Pattern, subj: u16, on_fail: impl FnOnce(&mut Self)) {
        let mut fail = Vec::new();
        self.compile_pat_match(pat, subj, &mut fail);
        let j_ok = self.op(Op::Jump);
        self.patch_all(&fail);
        on_fail(self);
        self.patch_here(j_ok);
    }

    fn pat_or_empty(&mut self, pat: &Pattern, subj: u16) {
        self.emit_pat_or(pat, subj, |c| {
            c.op(Op::Empty);
        });
    }

    fn emit_fast_or_arr_iter(&mut self) {
        self.op(Op::Dup);
        self.builtin("__sq_can_fast_iter", 1);
        let j_fast = self.op(Op::JumpIfTrue);
        self.iter_arr();
        let j_done = self.op(Op::Jump);
        self.patch_here(j_fast);
        self.op(Op::Iter);
        self.patch_here(j_done);
    }

    fn bind_non_absent(&mut self, name: &str) -> u16 {
        let j_abs = self.j_if_absent();
        let s = self.cur_block_slot(name);
        self.store(s);
        let j_ok = self.op(Op::Jump);
        self.patch_here(j_abs);
        self.op(Op::Empty);
        self.patch_here(j_ok);
        s
    }

    fn emit_for_step(&mut self, pat: &Pattern, source: &Expr, hw: Option<&Expr>) -> u16 {
        self.compile_iter_source(source);
        let item = if let PatternKind::Bind(name) = &pat.kind {
            self.bind_non_absent(name)
        } else {
            let item = self.store_temp();
            self.pat_or_empty(pat, item);
            item
        };
        if let Some(cond) = hw {
            self.select_expr(cond);
        }
        item
    }

    fn emit_exists_flag(&mut self, body: impl FnOnce(&mut Self)) -> u16 {
        let matched = self.acc_init(ScalarValue::Bool(false));
        let lbl = self.alloc_temp();
        let j_after = self.begin_fork();
        let j_lbl = self.op_r(Op::Label, lbl);
        self.in_block(body);
        self.k(ScalarValue::Bool(true));
        self.op_r(Op::AccStep, matched);
        self.op_r(Op::Break, lbl);
        self.patch_here(j_lbl);
        self.op(Op::Empty);
        self.end_fork(j_after);
        matched
    }

    fn select_acc_flag(&mut self, flag_acc: u16, negate: bool) {
        self.op_r(Op::AccLoad, flag_acc);
        if negate {
            self.op(Op::Not);
        }
        self.op(Op::Select);
    }

    fn iter_rows(&mut self, rows_slot: u16, vars: &[String]) -> u16 {
        self.load(rows_slot);
        self.op(Op::Iter);
        let rs = self.store_temp();
        for v in vars {
            self.load(rs);
            self.field(v, true);
            self.store_local(v.clone());
        }
        rs
    }

    fn pack_row_obj(&mut self, vars: &[String]) {
        self.op(Op::ObjInit);
        for v in vars {
            if let Some((hops, slot)) = self.lookup_local(v) {
                self.k_str(v);
                self.load_var(hops, slot);
                self.op(Op::ObjInsert);
            }
        }
    }

    fn validate_ty(&mut self, ty: &TypeExpr, label: &str) {
        let tid = lower_type_expr(ty, &mut self.sq_specs.types);
        self.k_i64(i64::from(tid));
        self.k_str(label);
        self.builtin("__sq_validate_type", 3);
    }

    fn collect_fork_into(&mut self, dst: u16, body: impl FnOnce(&mut Self)) {
        let acc = self.acc_list();
        self.fork_push(acc, |c| c.in_block(body));
        self.op_r(Op::AccLoad, acc);
        self.store(dst);
    }

    fn collect_fork(&mut self, body: impl FnOnce(&mut Self)) -> u16 {
        let dst = self.alloc_temp();
        self.collect_fork_into(dst, body);
        dst
    }

    fn emit_check_program(&mut self, input_type: Option<&TypeExpr>, items: Option<&[CheckItem]>) {
        let acc = self.acc_list();
        if let Some(ty) = input_type {
            let j_ok = self.op(Op::TryBegin);
            self.op(Op::LoadInput);
            self.validate_ty(ty, "input validation failed");
            self.op(Op::Pop);
            self.op(Op::TryEnd);
            let j_done = self.op(Op::Jump);
            self.patch_here(j_ok);
            let err_s = self.store_temp();
            self.emit_finding(
                acc,
                "error",
                |c| c.load(err_s),
                |c| {
                    c.op(Op::LoadInput);
                },
            );
            self.patch_here(j_done);
        }
        if let Some(items) = items {
            self.op(Op::LoadInput);
            let root = self.store_temp();
            self.compile_check_items(items, root, acc);
        }
        self.op_r(Op::AccLoad, acc);
        self.iter_arr();
        self.op(Op::Ret);
    }

    fn is_seq_expr(&self, expr: &Expr) -> bool {
        self.is_seq_inner(expr, &mut Vec::new())
    }

    fn is_seq_inner<'b>(&'b self, expr: &'b Expr, vis: &mut Vec<&'b str>) -> bool {
        match &expr.kind {
            ExprKind::ProjectAll(_) | ExprKind::For(_) | ExprKind::Group(_) => true,
            ExprKind::Ident(n) => n == "inputs" || self.is_seq_local(n),
            ExprKind::Field { base, .. }
            | ExprKind::Index { base, .. }
            | ExprKind::Slice { base, .. }
            | ExprKind::FactStep { base, .. } => self.is_seq_inner(base, vis),
            ExprKind::Call { callee, args } => {
                if let Some(name) = self.resolve_static_call_name(callee) {
                    if matches!(name.as_str(), "search" | "zip") {
                        return true;
                    }
                    if let Some(dd) = self.def_meta.get(&name) {
                        if args
                            .iter()
                            .enumerate()
                            .any(|(i, a)| self.is_seq_inner(a, vis) && !def_arg_is_seq(dd, i))
                        {
                            return true;
                        }
                        if vis.contains(&dd.name.as_str()) {
                            return false;
                        }
                        vis.push(dd.name.as_str());
                        let r = self.is_seq_inner(&dd.body, vis);
                        vis.pop();
                        return r;
                    }
                    if let Some(sig) = lookup_builtin_sig(&name) {
                        return sig.returns_seq
                            || args.iter().enumerate().any(|(i, a)| {
                                self.is_seq_inner(a, vis) && !builtin_arg_is_seq(sig.seq_mask, i)
                            });
                    }
                }
                args.iter().any(|a| self.is_seq_inner(a, vis))
            }
            _ => false,
        }
    }

    fn resolve_static_call_name(&self, callee: &Expr) -> Option<String> {
        match &callee.kind {
            ExprKind::Ident(n) if self.lookup_local(n).is_none() => Some(n.clone()),
            ExprKind::Field {
                base,
                name,
                optional: false,
            } => {
                let ExprKind::Ident(alias) = &base.kind else {
                    return None;
                };
                if self.std_aliases.contains_key(alias) {
                    return Some(name.clone());
                }
                let qn = alloc::format!("{alias}.{name}");
                self.def_ids.contains_key(&qn).then_some(qn)
            }
            _ => None,
        }
    }

    fn compile_collect_array(&mut self, expr: &Expr) {
        if !self.is_seq_expr(expr) {
            self.compile_expr(expr);
            return;
        }
        let acc = self.acc_list();
        self.fork_push_present(acc, |c| c.compile_expr(expr));
        self.op_r(Op::AccLoad, acc);
    }

    fn compile_iter_source(&mut self, expr: &Expr) {
        self.compile_expr(expr);
        if !self.is_seq_expr(expr) {
            // Preserve exact `[LoadInput, CallBuiltin("__sq_iter_arr")]` bytecode prefix for
            // bare `for x in input` so CLI NDJSON table-row detection matches unchanged.
            if matches!(&expr.kind, ExprKind::Ident(n) if n == "input") {
                self.iter_arr();
            } else {
                self.emit_fast_or_arr_iter();
            }
        }
    }

    // -----------------------------------------------------------------------
    // Expressions
    // -----------------------------------------------------------------------

    fn compile_expr(&mut self, expr: &Expr) {
        match &expr.kind {
            ExprKind::Lit(Literal::BigInt(s)) => {
                let k = intern(&mut self.key_consts, s.clone());
                self.emit(Instr::new(Op::PushBigInt, k));
            }
            ExprKind::Lit(lit) => self.k(lit_to_scalar(lit).unwrap()),
            ExprKind::Ident(name) => {
                if name == "input" {
                    if let Some((h, s)) = self.lookup_local("input") {
                        self.load_var(h, s);
                    } else {
                        self.op(Op::LoadInput);
                    }
                } else if name == "inputs" {
                    self.builtin("__sq_inputs", 0);
                } else if name == "args" || name == "sources" {
                    self.load_global(name);
                } else if let Some((h, s, is_seq)) = self.lookup_local_info(name) {
                    self.load_var(h, s);
                    if is_seq {
                        self.iter_arr();
                    }
                } else if let Some(&fid) = self.def_ids.get(name) {
                    self.emit(Instr::new(Op::MakeValClosure, fid));
                } else {
                    self.failed = true;
                }
            }
            ExprKind::FStr(parts) => {
                for p in parts {
                    match p {
                        FStrPart::Lit(s) => self.k_str(s),
                        FStrPart::Expr(e) => self.compile_expr(e),
                    }
                }
                self.builtin("__sq_fstr", parts.len() as u16);
            }
            ExprKind::Array(items) => {
                if let [ArrayItem::Elem(e)] = items.as_slice()
                    && self.is_seq_expr(e)
                {
                    self.compile_collect_array(e);
                    return;
                }
                let acc = self.acc_list();
                for item in items {
                    match item {
                        ArrayItem::Elem(e) => self.fork_push(acc, |c| c.compile_expr(e)),
                        ArrayItem::Spread(e) => {
                            self.fork_push_present(acc, |c| c.compile_iter_source(e))
                        }
                    }
                }
                self.op_r(Op::AccLoad, acc);
            }
            ExprKind::Object(items) => {
                self.op(Op::ObjInit);
                for it in items {
                    match it {
                        ObjectItem::KeyVal { key, value } => {
                            self.k_str(key);
                            self.compile_expr(value);
                            self.op(Op::ObjInsert);
                        }
                        ObjectItem::Computed { key, value } => {
                            self.compile_expr(key);
                            self.compile_expr(value);
                            self.op(Op::ObjInsert);
                        }
                        ObjectItem::Spread(e) => {
                            self.compile_expr(e);
                            self.builtin("__sq_obj_spread", 2);
                        }
                    }
                }
            }
            ExprKind::Unary { op, expr: inner } => {
                self.compile_expr(inner);
                self.op(match op {
                    UnaryOp::Neg => Op::Neg,
                    UnaryOp::Not => Op::Not,
                });
            }
            ExprKind::Binary { op, lhs, rhs } => self.compile_binary(*op, lhs, rhs),
            ExprKind::If { branches, else_br } => {
                let mut ends = Vec::with_capacity(branches.len());
                for (cond, br) in branches {
                    self.compile_expr(cond);
                    let j_next = self.op(Op::JumpIfFalse);
                    self.compile_expr(br);
                    ends.push(self.op(Op::Jump));
                    self.patch_here(j_next);
                }
                match else_br {
                    Some(eb) => self.compile_expr(eb),
                    None => self.k(ScalarValue::Absent),
                }
                self.patch_all(&ends);
            }
            ExprKind::Field {
                base,
                name,
                optional,
            } => {
                if !*optional && let ExprKind::Ident(alias) = &base.kind {
                    let qn = alloc::format!("{alias}.{name}");
                    if let Some((h, s)) = self.lookup_local(&qn) {
                        self.load_var(h, s);
                        return;
                    }
                }
                self.compile_expr(base);
                self.field(name, *optional);
            }
            ExprKind::Index {
                base,
                index,
                optional,
            } => {
                self.compile_expr(base);
                self.compile_expr(index);
                self.op_f(Op::Index, if *optional { STEP_OPT } else { 0 }, 0);
            }
            ExprKind::Slice {
                base,
                lo,
                hi,
                optional,
            } => {
                self.compile_expr(base);
                for bound in [lo.as_deref(), hi.as_deref()] {
                    match bound {
                        Some(e) => self.compile_expr(e),
                        None => self.k(ScalarValue::Null),
                    }
                }
                self.op_f(Op::Slice, if *optional { STEP_OPT } else { 0 }, 0);
            }
            ExprKind::ProjectAll(base) => {
                self.compile_expr(base);
                if !matches!(&base.kind, ExprKind::Ident(n) if n == "inputs" || self.is_seq_local(n))
                {
                    self.iter_arr();
                }
            }
            ExprKind::FactStep {
                base,
                name,
                is_attr,
            } => {
                self.compile_expr(base);
                let k = intern(&mut self.key_consts, name.clone());
                self.op_f(Op::FactStep, if *is_attr { FACT_ATTR } else { 0 }, k);
            }
            ExprKind::WithFacts { base, entries } => {
                self.compile_expr(base);
                for ent in entries {
                    let prefix = if ent.is_attr { "&" } else { "@" };
                    self.k_str(&alloc::format!("{prefix}{}", ent.name));
                    self.compile_expr(&ent.value);
                }
                self.op_r(Op::WithFacts, entries.len() as u16);
            }
            ExprKind::Lambda { params, body } => {
                let fid = self.funcs.len() as u32;
                let j_skip = self.op(Op::Jump);
                let fid =
                    self.push_func_meta(alloc::format!("<lambda#{fid}>"), params.len() as u16);
                self.compile_func(fid, params.len() as u16, |c| {
                    for (i, p) in params.iter().enumerate() {
                        c.bind_local(p.clone(), i as u16);
                    }
                    c.compile_expr(body);
                });
                self.patch_here(j_skip);
                self.emit(Instr::new(Op::MakeValClosure, fid));
            }
            ExprKind::Call { callee, args } => self.compile_call(callee, args),
            ExprKind::PatternLit(pl) => {
                let slot = self.intern_pattern_lit(pl);
                self.k_i64(i64::from(slot));
                self.builtin("__sq_pat_lit", 1);
            }
            ExprKind::Embed(em) => {
                match &em.target {
                    Some(t) => self.compile_expr(t),
                    None => {
                        self.op(Op::LoadInput);
                    }
                }
                let eid = self.embeds.len() as u32;
                self.embeds.push(JqEmbedSpec {
                    lang: em.lang.clone(),
                    body: em.body.trim().to_string(),
                    mode: em.mode,
                    raw: em.raw,
                });
                self.emit(Instr::new(Op::Embed, eid));
            }
            ExprKind::Match(mx) => self.compile_match(mx),
            ExprKind::For(fb) => self.compile_for(fb),
            ExprKind::Group(gb) => self.compile_group(gb, None),
            ExprKind::DocUpdate { target, items } => {
                let ts = self.eval_temp(target);
                self.builtin("__sq_begin_doc_update", 0);
                let ms = self.store_temp();
                self.in_block(|c| {
                    c.bind_local(String::from("input"), ts);
                    c.compile_update_items(items, &mut BTreeMap::new());
                });
                self.load(ts);
                self.load(ms);
                self.builtin("__sq_finish_doc_update", 2);
            }
            ExprKind::Window(_) => match self.win_slots.get(&expr.span.start).copied() {
                Some(s) => self.load(s),
                None => self.failed = true,
            },
        }
    }

    fn compile_binary(&mut self, op: BinOp, lhs: &Expr, rhs: &Expr) {
        self.compile_expr(lhs);
        match op {
            BinOp::Coalesce => {
                let j_rhs = self.op_f(Op::JumpIfAbsent, STEP_OPT | 2, 0);
                let j_end = self.op(Op::Jump);
                self.patch_here(j_rhs);
                self.compile_expr(rhs);
                self.patch_here(j_end);
            }
            BinOp::And | BinOp::Or => {
                let is_and = op == BinOp::And;
                let j_short = self.op(if is_and {
                    Op::JumpIfFalse
                } else {
                    Op::JumpIfTrue
                });
                self.compile_expr(rhs);
                self.op(Op::Not);
                self.op(Op::Not);
                let j_end = self.op(Op::Jump);
                self.patch_here(j_short);
                self.k(ScalarValue::Bool(!is_and));
                self.patch_here(j_end);
            }
            BinOp::NotIn => {
                self.compile_expr(rhs);
                self.bop(JqBinOp::In);
                self.op(Op::Not);
            }
            _ => {
                self.compile_expr(rhs);
                self.bop(binop_to_jq(op).unwrap());
            }
        }
    }

    fn compile_call_args(&mut self, args: &[Expr], is_seq: impl Fn(usize) -> bool) {
        for (i, a) in args.iter().enumerate() {
            if is_seq(i) {
                self.compile_collect_array(a);
            } else {
                self.compile_expr(a);
            }
        }
    }

    fn compile_call(&mut self, callee: &Expr, args: &[Expr]) {
        if let Some(name) = self.resolve_static_call_name(callee) {
            if name == "first" && args.len() == 1 {
                let (acc, lbl) = (self.acc_init(ScalarValue::Absent), self.alloc_temp());
                let j_after = self.begin_fork();
                let j_lbl = self.op_r(Op::Label, lbl);
                self.compile_iter_source(&args[0]);
                let j_skip = self.j_if_absent();
                self.op_r(Op::AccStep, acc);
                self.op_r(Op::Break, lbl);
                self.patch_here(j_skip);
                self.op(Op::Empty);
                self.patch_here(j_lbl);
                self.op(Op::Empty);
                self.end_fork(j_after);
                self.op_r(Op::AccLoad, acc);
                return;
            }
            if name == "last" && args.len() == 1 {
                let acc = self.acc_init(ScalarValue::Absent);
                let j_after = self.begin_fork();
                self.compile_iter_source(&args[0]);
                let j_skip = self.j_if_absent();
                self.op_r(Op::AccStep, acc);
                self.patch_here(j_skip);
                self.op(Op::Empty);
                self.end_fork(j_after);
                self.op_r(Op::AccLoad, acc);
                return;
            }
            if name == "count" && args.len() == 1 {
                let acc = self.acc_init(ScalarValue::Int64(0));
                let j_after = self.begin_fork();
                self.compile_iter_source(&args[0]);
                let j_skip = self.j_if_absent();
                self.op(Op::Pop);
                let _ = self.inc_acc(acc);
                self.patch_here(j_skip);
                self.op(Op::Empty);
                self.end_fork(j_after);
                self.op_r(Op::AccLoad, acc);
                return;
            }
            if name == "sum" && args.len() == 1 {
                let acc = self.acc_init(ScalarValue::Absent);
                let j_after = self.begin_fork();
                self.compile_iter_source(&args[0]);
                let j_skip = self.j_if_absent();
                let item = self.store_temp();
                self.op_r(Op::AccLoad, acc);
                self.load(item);
                self.builtin("__sq_sum_step", 2);
                self.op_r(Op::AccStep, acc);
                self.patch_here(j_skip);
                self.op(Op::Empty);
                self.end_fork(j_after);
                self.op_r(Op::AccLoad, acc);
                self.builtin("__sq_sum_fin", 1);
                return;
            }
            if matches!(name.as_str(), "min" | "max") && args.len() == 1 {
                let acc = self.acc_init(ScalarValue::Null);
                let j_after = self.begin_fork();
                self.compile_iter_source(&args[0]);
                let j_skip = self.j_if_absent();
                let item = self.store_temp();
                self.op_r(Op::AccLoad, acc);
                self.load(item);
                let step = if name == "min" {
                    "__sq_min_step"
                } else {
                    "__sq_max_step"
                };
                self.builtin(step, 2);
                self.op_r(Op::AccStep, acc);
                self.patch_here(j_skip);
                self.op(Op::Empty);
                self.end_fork(j_after);
                self.op_r(Op::AccLoad, acc);
                return;
            }
            if matches!(name.as_str(), "avg" | "mean") && args.len() == 1 {
                let sum_acc = self.acc_init(ScalarValue::Float64(0.0));
                let cnt_acc = self.acc_init(ScalarValue::Int64(0));
                let j_after = self.begin_fork();
                self.compile_iter_source(&args[0]);
                let j_skip1 = self.j_if_absent();
                let item = self.store_temp();
                self.op_r(Op::AccLoad, sum_acc);
                self.load(item);
                self.k_str(&name);
                self.builtin("__sq_avg_step", 3);
                let j_skip2 = self.j_if_absent();
                self.op_r(Op::AccStep, sum_acc);
                let _ = self.inc_acc(cnt_acc);
                self.patch_here(j_skip1);
                self.patch_here(j_skip2);
                self.op(Op::Empty);
                self.end_fork(j_after);
                self.op_r(Op::AccLoad, sum_acc);
                self.op_r(Op::AccLoad, cnt_acc);
                self.builtin("__sq_avg_fin", 2);
                return;
            }
            if matches!(name.as_str(), "any" | "all") && args.len() == 1 {
                let is_any = name == "any";
                let (acc, lbl) = (self.acc_init(ScalarValue::Bool(!is_any)), self.alloc_temp());
                let j_after = self.begin_fork();
                let j_lbl = self.op_r(Op::Label, lbl);
                self.compile_iter_source(&args[0]);
                let j_skip1 = self.j_if_absent();
                self.builtin("__sq_bool_elem", 1);
                if !is_any {
                    self.op(Op::Not);
                }
                let j_skip2 = self.op(Op::JumpIfFalse);
                self.k(ScalarValue::Bool(is_any));
                self.op_r(Op::AccStep, acc);
                self.op_r(Op::Break, lbl);
                self.patch_here(j_skip1);
                self.patch_here(j_skip2);
                self.op(Op::Empty);
                self.patch_here(j_lbl);
                self.op(Op::Empty);
                self.end_fork(j_after);
                self.op_r(Op::AccLoad, acc);
                return;
            }
            if let Some(&fid) = self.def_ids.get(&name) {
                let dd = self.def_meta[&name].clone();
                self.emit(Instr::new(Op::MakeValClosure, fid));
                self.compile_call_args(args, |i| def_arg_is_seq(&dd, i));
                self.op_r(Op::CallValClosure, args.len() as u16);
                return;
            }
            if let Some(sig) = lookup_builtin_sig(&name) {
                self.compile_call_args(args, |i| builtin_arg_is_seq(sig.seq_mask, i));
                self.builtin(&name, args.len() as u16);
                return;
            }
        }
        self.compile_expr(callee);
        self.compile_call_args(args, |_| false);
        self.op_r(Op::CallValClosure, args.len() as u16);
    }

    // -----------------------------------------------------------------------
    // Patterns (`let`, `match`, `for`, `~p{...}`)
    // -----------------------------------------------------------------------

    fn intern_pattern_lit(&mut self, pl: &PatternLit) -> u32 {
        let mut spec = SqPatternSpec {
            kind: SqPatternKind::Glob,
            source: String::new(),
            flags: String::new(),
            typed_captures: Vec::new(),
            struct_pat: None,
        };
        match pl {
            PatternLit::Regex {
                source,
                flags,
                typed_captures,
            } => {
                spec.kind = SqPatternKind::Regex;
                spec.source = source.clone();
                spec.flags = flags.clone();
                spec.typed_captures = typed_captures.clone();
            }
            PatternLit::Glob(g) => spec.source = g.clone(),
            PatternLit::Peg { source, .. } => {
                spec.kind = SqPatternKind::Peg;
                spec.source = source.clone();
            }
            PatternLit::Struct(pat) => {
                spec.kind = SqPatternKind::Struct;
                spec.struct_pat = Some(lower_struct_pat(pat, &mut self.sq_specs.struct_pats));
            }
        }
        let slot = self.patterns.len() as u32;
        self.patterns.push(spec);
        slot
    }

    fn compile_match(&mut self, mx: &MatchExpr) {
        let subj = self.eval_temp(&mx.subject);
        let mut ends = Vec::with_capacity(mx.arms.len());
        for arm in &mx.arms {
            let mut fail = Vec::new();
            self.in_block(|c| {
                c.compile_pat_match(&arm.pat, subj, &mut fail);
                if let Some(ref g) = arm.guard {
                    c.compile_expr(g);
                    fail.push(c.op(Op::JumpIfFalse));
                }
                c.compile_expr(&arm.body);
            });
            ends.push(self.op(Op::Jump));
            self.patch_all(&fail);
        }
        self.load(subj);
        self.builtin("__sq_match_fail", 1);
        self.patch_all(&ends);
    }

    fn compile_pat_match(&mut self, pat: &Pattern, subj: u16, fail: &mut Vec<usize>) {
        match &pat.kind {
            PatternKind::Wildcard => {
                self.load(subj);
                fail.push(self.op(Op::JumpIfAbsent));
            }
            PatternKind::Absent => {
                self.load(subj);
                let j_ok = self.op(Op::JumpIfAbsent);
                fail.push(self.op(Op::Jump));
                self.patch_here(j_ok);
            }
            PatternKind::Bind(name) => {
                self.load(subj);
                fail.push(self.j_if_absent());
                let s = self.cur_block_slot(name);
                self.store(s);
            }
            PatternKind::Lit(lit) => {
                self.load(subj);
                self.compile_expr(&Expr::new(ExprKind::Lit(lit.clone()), pat.span));
                self.bop(JqBinOp::Eq);
                fail.push(self.op(Op::JumpIfFalse));
            }
            PatternKind::PatLit(pl) => {
                let (slot, caps) = (self.intern_pattern_lit(pl), extract_pat_lit_binds(pl));
                self.load(subj);
                self.k_i64(i64::from(slot));
                self.builtin("__sq_match_pat", 2);
                fail.push(self.j_if_absent());
                let cs = self.store_temp();
                for cname in caps {
                    self.load(cs);
                    self.field(&cname, true);
                    let vs = self.cur_block_slot(&cname);
                    self.store(vs);
                }
            }
            PatternKind::Array { items, rest } => {
                self.emit_pat_destr(
                    subj,
                    "__sq_pat_arr",
                    items.len() as i64,
                    items.iter(),
                    rest,
                    fail,
                );
            }
            PatternKind::Object { fields, rest } => {
                let keys: Vec<String> = fields.iter().map(|(k, _)| k.clone()).collect();
                let kid = intern(&mut self.sq_specs.obj_pat_keys, keys);
                self.emit_pat_destr(
                    subj,
                    "__sq_pat_obj",
                    i64::from(kid),
                    fields.iter().map(|(_, p)| p),
                    rest,
                    fail,
                );
            }
            PatternKind::Or(alts) => {
                let mut names = Vec::new();
                if let Some(first) = alts.first() {
                    collect_pat_names(first, &mut names);
                }
                for n in names {
                    let _ = self.alloc_local(n);
                }
                let mut oks = Vec::with_capacity(alts.len());
                for (idx, alt) in alts.iter().enumerate() {
                    let mut af = Vec::new();
                    self.compile_pat_match(alt, subj, &mut af);
                    oks.push(self.op(Op::Jump));
                    if idx + 1 == alts.len() {
                        fail.extend(af);
                    } else {
                        self.patch_all(&af);
                    }
                }
                self.patch_all(&oks);
            }
        }
    }

    fn emit_pat_destr<'p>(
        &mut self,
        subj: u16,
        builtin: &str,
        arg: i64,
        subs: impl ExactSizeIterator<Item = &'p Pattern>,
        rest: &Option<Option<String>>,
        fail: &mut Vec<usize>,
    ) {
        let len = subs.len();
        self.load(subj);
        self.k_i64(arg);
        self.k_i64(i64::from(rest.is_some()));
        self.builtin(builtin, 3);
        fail.push(self.j_if_absent());
        let arr_s = self.store_temp();
        for (i, sub) in subs.enumerate() {
            self.load_index(arr_s, i as i64);
            let es = self.store_temp();
            self.compile_pat_match(sub, es, fail);
        }
        if let Some(Some(rn)) = rest {
            self.load_index(arr_s, len as i64);
            let rs = self.cur_block_slot(rn);
            self.store(rs);
        }
    }

    // -----------------------------------------------------------------------
    // `for` blocks (streaming + materialized joins/windows/order/group)
    // -----------------------------------------------------------------------

    fn compile_for_terminal(&mut self, terminal: &ForTerminal) {
        match terminal {
            ForTerminal::Yield(y) => self.compile_expr(y),
            ForTerminal::For(inner) => self.compile_for(inner),
            ForTerminal::Group(_) => unreachable!(),
        }
    }

    fn compile_for(&mut self, fb: &ForBlock) {
        let mut clause_has_wins = false;
        for cl in &fb.clauses {
            let mut cw = Vec::new();
            collect_clause_windows(cl, &mut cw);
            clause_has_wins |= !cw.is_empty();
        }
        let mut post_wins = Vec::new();
        for ok in &fb.order_by {
            collect_window_exprs(&ok.expr, &mut post_wins);
        }
        if let ForTerminal::Yield(y) = &fb.terminal {
            collect_window_exprs(y, &mut post_wins);
        }
        let needs_mat = !fb.order_by.is_empty()
            || fb.limit.is_some()
            || fb.offset.is_some()
            || clause_has_wins
            || !post_wins.is_empty()
            || matches!(fb.terminal, ForTerminal::Group(_))
            || fb.clauses.iter().any(|c| {
                matches!(
                    c,
                    ForClause::Join {
                        kind: JoinKind::Right | JoinKind::Full,
                        ..
                    }
                )
            });

        if !needs_mat {
            self.in_block(|c| {
                c.emit_for_step(&fb.pat, &fb.source, fb.header_where.as_ref());
                for cl in &fb.clauses {
                    c.compile_streaming_clause(cl);
                }
                c.compile_for_terminal(&fb.terminal);
            });
            return;
        }

        let lim_s = self.eval_opt_temp(fb.limit.as_ref());
        let off_s = self.eval_opt_temp(fb.offset.as_ref());
        let mut vars = Vec::new();
        collect_pat_names(&fb.pat, &mut vars);
        let rows = self.collect_fork(|c| {
            c.emit_for_step(&fb.pat, &fb.source, fb.header_where.as_ref());
            c.pack_row_obj(&vars);
        });

        for cl in &fb.clauses {
            self.compile_materialized_clause(cl, rows, &mut vars);
        }
        let user_vars = vars.clone();
        // Evaluate `order_by` / `yield` window columns BEFORE `finalize_rows` and attach them to
        // each row object so sorting and `limit`/`offset` preserve exact per-row window alignment.
        let mut win_fields: Vec<(usize, String)> = Vec::new();
        if !post_wins.is_empty() {
            let mut wcols = Vec::with_capacity(post_wins.len());
            for (sp, w) in &post_wins {
                if !win_fields.iter().any(|(s, _)| s == sp) {
                    let warr = self.compile_window_col(rows, &vars, w);
                    let wname = alloc::format!("__win_{sp}");
                    win_fields.push((*sp, wname.clone()));
                    wcols.push((wname, warr));
                }
            }
            for (wname, _) in &wcols {
                vars.push(wname.clone());
            }
            let idx_acc = self.acc_init(ScalarValue::Int64(0));
            self.collect_fork_into(rows, |c| {
                c.iter_rows(rows, &user_vars);
                let i_slot = c.inc_acc(idx_acc);
                for (wname, warr) in &wcols {
                    c.load(*warr);
                    c.load(i_slot);
                    c.op(Op::Index);
                    c.store_local(wname.clone());
                }
                c.pack_row_obj(&vars);
            });
        }
        self.finalize_rows_with_wins(rows, &vars, &win_fields, &fb.order_by, off_s, lim_s);

        if let ForTerminal::Group(gb) = &fb.terminal {
            self.compile_group(gb, Some((rows, user_vars)));
            return;
        }
        self.in_block(|c| {
            c.iter_rows(rows, &vars);
            let saved = (!win_fields.is_empty()).then(|| {
                let s = core::mem::take(&mut c.win_slots);
                for (sp, wname) in &win_fields {
                    if let Some((_, slot)) = c.lookup_local(wname) {
                        c.win_slots.insert(*sp, slot);
                    }
                }
                s
            });
            c.compile_for_terminal(&fb.terminal);
            if let Some(s) = saved {
                c.win_slots = s;
            }
        });
    }

    fn finalize_rows(
        &mut self,
        rows: u16,
        vars: &[String],
        order_by: &[OrderKey],
        off: Option<u16>,
        lim: Option<u16>,
    ) {
        self.finalize_rows_with_wins(rows, vars, &[], order_by, off, lim);
    }

    fn finalize_rows_with_wins(
        &mut self,
        rows: u16,
        vars: &[String],
        win_fields: &[(usize, String)],
        order_by: &[OrderKey],
        off: Option<u16>,
        lim: Option<u16>,
    ) {
        if !order_by.is_empty() {
            let keys_s = self.eval_row_array(rows, vars, |c| {
                let saved = (!win_fields.is_empty()).then(|| {
                    let s = core::mem::take(&mut c.win_slots);
                    for (sp, wname) in win_fields {
                        if let Some((_, slot)) = c.lookup_local(wname) {
                            c.win_slots.insert(*sp, slot);
                        }
                    }
                    s
                });
                c.emit_pack_exprs(order_by.iter().map(|ok| &ok.expr));
                if let Some(s) = saved {
                    c.win_slots = s;
                }
            });
            let sid = intern(&mut self.sq_specs.sort_dirs, lower_sort_dirs(order_by));
            self.load(rows);
            self.load(keys_s);
            self.k_i64(i64::from(sid));
            self.builtin("__sq_sort_by_keys", 3);
            self.store(rows);
        }
        for (lo, hi) in [
            off.map(|os| (Some(os), None)),
            lim.map(|ls| (None, Some(ls))),
        ]
        .into_iter()
        .flatten()
        {
            self.load(rows);
            match lo {
                Some(os) => self.load(os),
                None => self.k_i64(0),
            }
            match hi {
                Some(ls) => self.load(ls),
                None => self.k(ScalarValue::Null),
            }
            self.op(Op::Slice);
            self.store(rows);
        }
    }

    fn compile_streaming_clause(&mut self, cl: &ForClause) {
        match cl {
            ForClause::Let { pat, ty, value, .. } => self.emit_let(pat, ty.as_ref(), value, false),
            ForClause::Where { cond, .. } => self.select_expr(cond),
            ForClause::Join {
                kind,
                pat,
                source,
                on,
                ..
            } => match kind {
                JoinKind::Inner => {
                    self.emit_for_step(pat, source, Some(on));
                }
                JoinKind::Left => {
                    let mut rnames = Vec::new();
                    collect_pat_names(pat, &mut rnames);
                    let matched = self.acc_init(ScalarValue::Bool(false));
                    let slots: Vec<u16> =
                        rnames.iter().map(|n| self.alloc_local(n.clone())).collect();
                    let j_unm = self.begin_fork();
                    self.emit_for_step(pat, source, Some(on));
                    self.k(ScalarValue::Bool(true));
                    self.op_r(Op::AccStep, matched);
                    let j_done = self.op(Op::Jump);
                    self.end_fork(j_unm);
                    self.select_acc_flag(matched, true);
                    for s in slots {
                        self.k(ScalarValue::Absent);
                        self.store(s);
                    }
                    self.patch_here(j_done);
                }
                JoinKind::Semi | JoinKind::Anti => {
                    let matched = self.emit_exists_flag(|c| {
                        c.emit_for_step(pat, source, Some(on));
                    });
                    self.select_acc_flag(matched, *kind == JoinKind::Anti);
                }
                _ => unreachable!(),
            },
        }
    }

    fn compile_materialized_clause(&mut self, cl: &ForClause, rows: u16, vars: &mut Vec<String>) {
        if let ForClause::Join {
            kind: kind @ (JoinKind::Right | JoinKind::Full),
            pat,
            source,
            on,
            ..
        } = cl
        {
            let acc = self.acc_list();
            self.compile_collect_array(source);
            let r_arr = self.store_temp();
            let lvars = vars.clone();
            let mut rnames = Vec::new();
            collect_pat_names(pat, &mut rnames);
            collect_pat_names(pat, vars);
            let is_full = *kind == JoinKind::Full;
            // Iterate the already-materialized `r_arr` rather than re-evaluating `source` N+1 times.
            self.fork_push(acc, |c| {
                c.in_block(|c| {
                    c.iter_rows(rows, &lvars);
                    if is_full {
                        let matched = c.acc_init(ScalarValue::Bool(false));
                        let slots: Vec<u16> =
                            rnames.iter().map(|n| c.alloc_local(n.clone())).collect();
                        let j_unm = c.begin_fork();
                        c.load(r_arr);
                        c.iter_arr();
                        let ri = c.store_temp();
                        c.pat_or_empty(pat, ri);
                        c.select_expr(on);
                        c.k(ScalarValue::Bool(true));
                        c.op_r(Op::AccStep, matched);
                        let j_done = c.op(Op::Jump);
                        c.end_fork(j_unm);
                        c.select_acc_flag(matched, true);
                        for s in slots {
                            c.k(ScalarValue::Absent);
                            c.store(s);
                        }
                        c.patch_here(j_done);
                    } else {
                        c.load(r_arr);
                        c.iter_arr();
                        let ri = c.store_temp();
                        c.pat_or_empty(pat, ri);
                        c.select_expr(on);
                    }
                    c.pack_row_obj(vars);
                });
            });
            self.fork_push(acc, |c| {
                c.in_block(|c| {
                    c.load(r_arr);
                    c.iter_arr();
                    let ri = c.store_temp();
                    c.pat_or_empty(pat, ri);
                    let matched = c.emit_exists_flag(|c| {
                        c.iter_rows(rows, &lvars);
                        c.select_expr(on);
                    });
                    c.select_acc_flag(matched, true);
                    for lv in &lvars {
                        c.k(ScalarValue::Absent);
                        c.store_local(lv.clone());
                    }
                    c.pack_row_obj(vars);
                });
            });
            self.op_r(Op::AccLoad, acc);
            self.store(rows);
            return;
        }
        let mut cl_wins = Vec::new();
        collect_clause_windows(cl, &mut cl_wins);
        let wcols: Vec<(usize, u16)> = cl_wins
            .iter()
            .map(|(sp, w)| (*sp, self.compile_window_col(rows, vars, w)))
            .collect();
        let idx_acc = (!wcols.is_empty()).then(|| self.acc_init(ScalarValue::Int64(0)));
        self.collect_fork_into(rows, |c| {
            c.iter_rows(rows, vars);
            let saved = idx_acc.map(|ia| {
                let i_slot = c.inc_acc(ia);
                let s = core::mem::take(&mut c.win_slots);
                for &(sp, warr) in &wcols {
                    c.load(warr);
                    c.load(i_slot);
                    c.op(Op::Index);
                    let ws = c.store_temp();
                    c.win_slots.insert(sp, ws);
                }
                s
            });
            c.compile_streaming_clause(cl);
            if let Some(s) = saved {
                c.win_slots = s;
            }
            match cl {
                ForClause::Let { pat, .. }
                | ForClause::Join {
                    kind: JoinKind::Inner | JoinKind::Left,
                    pat,
                    ..
                } => collect_pat_names(pat, vars),
                _ => {}
            }
            c.pack_row_obj(vars);
        });
    }

    fn emit_pack_exprs<'e>(&mut self, exprs: impl IntoIterator<Item = &'e Expr>) {
        let mut n = 0u16;
        for e in exprs {
            self.compile_expr(e);
            n += 1;
        }
        if n == 0 {
            self.k(ScalarValue::List(Vec::new()));
        } else {
            self.builtin("__sq_pack", n);
        }
    }

    fn eval_row_array(&mut self, rows: u16, vars: &[String], body: impl FnOnce(&mut Self)) -> u16 {
        self.collect_fork(|c| {
            c.iter_rows(rows, vars);
            body(c);
        })
    }

    fn compile_window_col(&mut self, rows: u16, vars: &[String], w: &WindowExpr) -> u16 {
        let part_s = self.eval_row_array(rows, vars, |c| c.emit_pack_exprs(w.partition_by.iter()));
        let ord_s = self.eval_row_array(rows, vars, |c| {
            c.emit_pack_exprs(w.order_by.iter().map(|ok| &ok.expr));
        });
        let arg0_s = match w.args.first() {
            Some(a0) => self.eval_row_array(rows, vars, |c| c.compile_expr(a0)),
            None => {
                self.k(ScalarValue::List(Vec::new()));
                self.store_temp()
            }
        };
        self.emit_pack_exprs(w.args.iter().skip(1));
        let extra_s = self.store_temp();

        let wid = intern(&mut self.sq_specs.windows, lower_window_spec(w));
        self.k_i64(i64::from(wid));
        for s in [part_s, ord_s, arg0_s, extra_s] {
            self.load(s);
        }
        self.builtin("__sq_eval_window", 5);
        self.store_temp()
    }

    // -----------------------------------------------------------------------
    // `group` blocks (`plain` / `rollup` / `cube` / `grouping_sets`)
    // -----------------------------------------------------------------------

    fn compile_group(&mut self, gb: &GroupBlock, nested: Option<(u16, Vec<String>)>) {
        let lim_s = self.eval_opt_temp(gb.limit.as_ref());
        let off_s = self.eval_opt_temp(gb.offset.as_ref());
        let (keys, group_spec) = lower_group_spec(&gb.by);
        let knames = group_spec.0.clone();
        let gid = intern(&mut self.sq_specs.groups, group_spec);
        let (items_acc, keys_acc) = (self.acc_list(), self.acc_list());

        let j_g = self.begin_fork();
        let mut item_val = 0u16;
        let mut k_slot = 0u16;
        self.in_block(|c| {
            item_val = if let Some((rows_slot, ref outer_vars)) = nested {
                let rs = c.iter_rows(rows_slot, outer_vars);
                match &gb.nested_item {
                    Some(ne) => c.compile_expr(ne),
                    None if outer_vars.len() == 1 => {
                        if let Some((h, s)) = c.lookup_local(&outer_vars[0]) {
                            c.load_var(h, s);
                        } else {
                            c.load(rs);
                        }
                    }
                    None => c.load(rs),
                }
                c.store_temp()
            } else if let Some((ref pat, ref src)) = gb.source {
                c.emit_for_step(pat, src, None)
            } else {
                c.alloc_temp()
            };
            c.emit_pack_exprs(keys.iter().map(|k| &k.expr));
            k_slot = c.store_temp();
        });
        self.fork_push(items_acc, |c| c.load(item_val));
        self.load(k_slot);
        self.op_r(Op::ArrayPush, keys_acc);
        self.end_fork(j_g);

        self.op_r(Op::AccLoad, items_acc);
        self.op_r(Op::AccLoad, keys_acc);
        self.k_i64(i64::from(gid));
        self.builtin("__sq_group_by_keys", 3);
        let buckets = self.store_temp();

        let mut g_vars = knames.clone();
        g_vars.push(String::from("grouping"));
        g_vars.push(gb.into_name.clone());

        let grows = self.collect_fork(|c| {
            c.load(buckets);
            c.iter_arr();
            let bs = c.store_temp();
            c.load(bs);
            c.field("keys", true);
            let k_arr = c.store_temp();
            for (ki, kn) in knames.into_iter().enumerate() {
                c.load_index(k_arr, ki as i64);
                c.store_local(kn);
            }
            for (f, ln, is_seq) in [
                ("grouping", "grouping", false),
                ("rows", gb.into_name.as_str(), true),
            ] {
                c.load(bs);
                c.field(f, true);
                c.store_local(String::from(ln));
                if is_seq {
                    c.mark_seq_local(String::from(ln));
                }
            }
            if let Some(ref hw) = gb.header_where {
                c.select_expr(hw);
            }
            for cl in &gb.clauses {
                c.compile_streaming_clause(cl);
                if let ForClause::Let { pat, .. } = cl {
                    collect_pat_names(pat, &mut g_vars);
                }
            }
            c.pack_row_obj(&g_vars);
        });

        self.finalize_rows(grows, &g_vars, &gb.order_by, off_s, lim_s);

        self.in_block(|c| {
            c.iter_rows(grows, &g_vars);
            c.mark_seq_local(gb.into_name.clone());
            c.compile_expr(&gb.yield_expr);
        });
    }

    // -----------------------------------------------------------------------
    // `check { ... }` & `update { ... }`
    // -----------------------------------------------------------------------

    fn compile_check_items(&mut self, items: &[CheckItem], def_view: u16, acc: u16) {
        for item in items {
            match item {
                CheckItem::Let { pat, ty, value, .. } => {
                    self.emit_let(pat, ty.as_ref(), value, false);
                }
                CheckItem::Where { cond, .. } => self.select_expr(cond),
                CheckItem::Rule {
                    is_warn,
                    on_view,
                    cond,
                    message,
                    ..
                } => {
                    self.compile_expr(cond);
                    let j_pass = self.op(Op::JumpIfTrue);
                    let (sev, def_msg) = if *is_warn {
                        ("warning", "warning check failed")
                    } else {
                        ("error", "assertion failed")
                    };
                    self.emit_finding(
                        acc,
                        sev,
                        |c| match message {
                            Some(m) => c.compile_expr(m),
                            None => c.k_str(def_msg),
                        },
                        |c| match on_view {
                            Some(ov) => c.compile_expr(ov),
                            None => c.load(def_view),
                        },
                    );
                    self.patch_here(j_pass);
                }
                CheckItem::For {
                    pat,
                    source,
                    header_where,
                    items: body,
                    ..
                } => {
                    if header_where.is_none()
                        && let PatternKind::Bind(var) = &pat.kind
                        && !self.is_seq_expr(source)
                        && !matches!(&source.kind, ExprKind::Ident(n) if n == "input")
                        && let Some(spec) = try_lower_fast_check_for(var, body)
                    {
                        let cid = intern(&mut self.sq_specs.fast_checks, spec);
                        let src_slot = self.eval_temp(source);
                        self.load(src_slot);
                        self.k_i64(i64::from(cid));
                        self.builtin("__sq_check_tree_for", 2);
                        let j_done = self.op(Op::JumpIfTrue);
                        self.fork_block(|c| {
                            c.load(src_slot);
                            c.emit_fast_or_arr_iter();
                            let es = c.bind_non_absent(var);
                            c.compile_check_items(body, es, acc);
                        });
                        self.patch_here(j_done);
                        continue;
                    }
                    self.fork_block(|c| {
                        let es = c.emit_for_step(pat, source, header_where.as_ref());
                        c.compile_check_items(body, es, acc);
                    });
                }
            }
        }
    }

    fn compile_update_items(
        &mut self,
        items: &[UpdateItem],
        lval_paths: &mut BTreeMap<String, u16>,
    ) {
        for item in items {
            match item {
                UpdateItem::Let { pat, ty, value, .. } => {
                    let vp = self.try_compile_expr_path(value, lval_paths, false);
                    self.emit_let(pat, ty.as_ref(), value, false);
                    if let PatternKind::Bind(ref bname) = pat.kind {
                        if let Some(p) = vp {
                            lval_paths.insert(bname.clone(), p);
                        } else {
                            lval_paths.remove(bname);
                        }
                    }
                }
                UpdateItem::Where { cond, .. } => self.select_expr(cond),
                UpdateItem::For {
                    pat,
                    source,
                    header_where,
                    items: body,
                    ..
                } => {
                    self.fork_block(|c| {
                        let base_p = c.try_compile_expr_path(source, lval_paths, true);
                        let idx_acc = c.acc_init(ScalarValue::Int64(0));
                        c.compile_iter_source(source);
                        let es = c.store_temp();
                        let i_slot = c.inc_acc(idx_acc);
                        c.pat_or_empty(pat, es);
                        if let Some(hw) = header_where {
                            c.select_expr(hw);
                        }
                        let mut child_paths = lval_paths.clone();
                        if let PatternKind::Bind(ref bname) = pat.kind
                            && let Some(bp) = base_p
                        {
                            let p_acc = c.acc_list();
                            c.fork_push(p_acc, |c| {
                                c.load(bp);
                                c.iter_arr();
                            });
                            c.fork_push(p_acc, |c| c.load(i_slot));
                            c.op_r(Op::AccLoad, p_acc);
                            child_paths.insert(bname.clone(), c.store_temp());
                        }
                        c.compile_update_items(body, &mut child_paths);
                    });
                }
                _ => self.emit_update_verb(item, lval_paths),
            }
        }
    }

    fn emit_update_verb(&mut self, item: &UpdateItem, lval_paths: &BTreeMap<String, u16>) {
        let j = self.begin_fork();
        let (op_code, target, value_expr, extra_str, move_src) = match item {
            UpdateItem::Set {
                optional,
                target,
                value,
                ..
            } => (i64::from(*optional), target, Some(value), None, None),
            UpdateItem::Drop { target, .. } => (2, target, None, None, None),
            UpdateItem::Rename {
                target, new_key, ..
            } => (3, target, None, Some(new_key.as_str()), None),
            UpdateItem::Insert {
                key,
                value,
                pos,
                anchor,
                ..
            } => (
                if *pos == RelPos::Before { 4 } else { 5 },
                anchor,
                Some(value),
                key.as_deref(),
                None,
            ),
            UpdateItem::Move {
                target,
                pos,
                anchor,
                ..
            } => (
                if *pos == RelPos::Before { 6 } else { 7 },
                anchor,
                None,
                None,
                Some(target),
            ),
            UpdateItem::Append { target, value, .. } => (8, target, Some(value), None, None),
            UpdateItem::Prepend { target, value, .. } => (9, target, Some(value), None, None),
            UpdateItem::Merge { target, value, .. } => (10, target, Some(value), None, None),
            _ => unreachable!(),
        };
        let (ps, ns, facet) = self.compile_lvalue_path(target, lval_paths);
        let src_slots = move_src.map(|s| {
            let (sp, sn, _) = self.compile_lvalue_path(s, lval_paths);
            (sp, sn)
        });
        self.k_i64(op_code);
        self.load(ps);
        self.load(ns);
        self.k_opt_str(facet.as_deref());
        match value_expr {
            Some(v) => self.compile_expr(v),
            None => self.k(ScalarValue::Absent),
        }
        self.k_opt_str(extra_str);
        match src_slots {
            Some((sp, sn)) => {
                self.load(sp);
                self.load(sn);
            }
            None => {
                self.k(ScalarValue::Null);
                self.k(ScalarValue::Null);
            }
        }
        self.builtin("__sq_emit_intent", 8);
        self.end_fork(j);
    }

    fn try_compile_expr_path(
        &mut self,
        expr: &Expr,
        lval_paths: &BTreeMap<String, u16>,
        unwrap_project_all: bool,
    ) -> Option<u16> {
        let mut cur = match &expr.kind {
            ExprKind::ProjectAll(inner) if unwrap_project_all => inner.as_ref(),
            _ => expr,
        };
        let mut steps = Vec::new();
        loop {
            match &cur.kind {
                ExprKind::Field { base, name, .. } => {
                    steps.push(LValueStep::Field(name.clone()));
                    cur = base;
                }
                ExprKind::Index { base, index, .. } => {
                    steps.push(LValueStep::Index((**index).clone()));
                    cur = base;
                }
                ExprKind::Ident(root) if root == "input" || lval_paths.contains_key(root) => {
                    steps.reverse();
                    let lv = LValue {
                        root: root.clone(),
                        steps,
                        span: expr.span,
                    };
                    return Some(self.compile_lvalue_path(&lv, lval_paths).0);
                }
                _ => return None,
            }
        }
    }

    fn compile_lvalue_path(
        &mut self,
        lv: &LValue,
        lval_paths: &BTreeMap<String, u16>,
    ) -> (u16, u16, Option<String>) {
        let static_fields = !lval_paths.contains_key(&lv.root)
            && lv.root == "input"
            && lv.steps.iter().all(|s| !matches!(s, LValueStep::Index(_)));
        let (mut facet, p_acc) = (None, (!static_fields).then(|| self.acc_list()));
        let ps_static = if static_fields {
            let ks = lv
                .steps
                .iter()
                .filter_map(|s| match s {
                    LValueStep::Field(f) => Some(ScalarValue::Utf8(f.clone())),
                    _ => None,
                })
                .collect();
            self.k(ScalarValue::List(ks));
            Some(self.store_temp())
        } else {
            if let Some(&bp) = lval_paths.get(&lv.root) {
                self.fork_push(p_acc.unwrap(), |c| {
                    c.load(bp);
                    c.iter_arr();
                });
            }
            None
        };
        let cur_val = self.eval_temp(&Expr::new(ExprKind::Ident(lv.root.clone()), lv.span));
        for step in &lv.steps {
            match step {
                LValueStep::Field(f) => {
                    if let Some(pa) = p_acc {
                        self.fork_push(pa, |c| c.k_str(f));
                    }
                    self.load(cur_val);
                    self.field(f, true);
                    self.store(cur_val);
                }
                LValueStep::Index(ix) => {
                    let is = self.eval_temp(ix);
                    self.fork_push(p_acc.unwrap(), |c| c.load(is));
                    self.load(cur_val);
                    self.load(is);
                    self.op_f(Op::Index, STEP_OPT, 0);
                    self.store(cur_val);
                }
                LValueStep::Fact(f) => facet = Some(alloc::format!("@{f}")),
                LValueStep::Attr(a) => facet = Some(alloc::format!("&{a}")),
            }
        }
        let ps = ps_static.unwrap_or_else(|| {
            self.op_r(Op::AccLoad, p_acc.unwrap());
            self.store_temp()
        });
        self.load(cur_val);
        self.builtin("__sq_tree_node_idx", 1);
        (ps, self.store_temp(), facet)
    }
}

// ---------------------------------------------------------------------------
// Typed spec lowering & window-extraction helpers
// ---------------------------------------------------------------------------

fn lit_to_scalar(lit: &Literal) -> Option<ScalarValue> {
    Some(match lit {
        Literal::Null => ScalarValue::Null,
        Literal::Absent => ScalarValue::Absent,
        Literal::Bool(b) => ScalarValue::Bool(*b),
        Literal::Int(v) => ScalarValue::Int64(*v),
        Literal::Float(f) => ScalarValue::Float64(*f),
        Literal::Str(s) => ScalarValue::Utf8(s.clone()),
        Literal::BigInt(_) => return None,
    })
}

fn binop_to_jq(op: BinOp) -> Option<JqBinOp> {
    Some(match op {
        BinOp::Add => JqBinOp::Add,
        BinOp::Sub => JqBinOp::Sub,
        BinOp::Mul => JqBinOp::Mul,
        BinOp::Div => JqBinOp::Div,
        BinOp::Mod => JqBinOp::Mod,
        BinOp::Eq => JqBinOp::Eq,
        BinOp::Ne => JqBinOp::Ne,
        BinOp::Lt => JqBinOp::Lt,
        BinOp::Le => JqBinOp::Le,
        BinOp::Gt => JqBinOp::Gt,
        BinOp::Ge => JqBinOp::Ge,
        BinOp::Same => JqBinOp::Same,
        BinOp::Is => JqBinOp::Is,
        BinOp::In => JqBinOp::In,
        _ => return None,
    })
}

fn lower_struct_pat(pat: &Pattern, pool: &mut Vec<SqStructPat>) -> u32 {
    let node = match &pat.kind {
        PatternKind::Wildcard | PatternKind::Bind(_) => SqStructPat::Any,
        PatternKind::Absent | PatternKind::Lit(Literal::Absent) => SqStructPat::Absent,
        PatternKind::Lit(l) => SqStructPat::LitJson(match l {
            Literal::Null => String::from("null"),
            Literal::Bool(b) => b.to_string(),
            Literal::Int(i) => i.to_string(),
            Literal::BigInt(s) => s.clone(),
            Literal::Float(f) if f.is_finite() => f.to_string(),
            Literal::Float(_) => String::from("null"),
            Literal::Str(s) => {
                let mut out = String::with_capacity(s.len() + 2);
                crate::lang::jq::write_json_escaped(s, &mut out);
                out
            }
            Literal::Absent => unreachable!(),
        }),
        PatternKind::PatLit(PatternLit::Glob(g)) => SqStructPat::Glob(g.clone()),
        PatternKind::PatLit(PatternLit::Regex { source, flags, .. }) => SqStructPat::Regex {
            source: source.clone(),
            flags: flags.clone(),
        },
        PatternKind::PatLit(PatternLit::Struct(inner)) => return lower_struct_pat(inner, pool),
        PatternKind::PatLit(PatternLit::Peg { .. }) => SqStructPat::Any,
        PatternKind::Object { fields, .. } => SqStructPat::Object(
            fields
                .iter()
                .map(|(k, p)| (k.clone(), lower_struct_pat(p, pool)))
                .collect(),
        ),
        PatternKind::Array { items, rest } => SqStructPat::Array {
            items: items.iter().map(|p| lower_struct_pat(p, pool)).collect(),
            open: rest.is_some(),
        },
        PatternKind::Or(alts) => {
            SqStructPat::Or(alts.iter().map(|p| lower_struct_pat(p, pool)).collect())
        }
    };
    intern(pool, node)
}

fn lower_fields(fields: &[ShapeField], open: bool, pool: &mut Vec<SqTypeSpec>) -> u32 {
    let fs = fields
        .iter()
        .map(|f| (f.name.clone(), f.optional, lower_type_expr(&f.ty, pool)))
        .collect();
    intern(pool, SqTypeSpec::Object(fs, open))
}

fn lower_type_expr(ty: &TypeExpr, pool: &mut Vec<SqTypeSpec>) -> u32 {
    let spec = match ty {
        TypeExpr::Prim(p) => SqTypeSpec::Prim(match p {
            PrimType::Bool => SqPrimType::Bool,
            PrimType::Int => SqPrimType::Int,
            PrimType::Float => SqPrimType::Float,
            PrimType::Number => SqPrimType::Number,
            PrimType::String => SqPrimType::String,
            PrimType::Bytes => SqPrimType::Bytes,
            PrimType::Date => SqPrimType::Date,
            PrimType::Time => SqPrimType::Time,
            PrimType::DateTime => SqPrimType::DateTime,
        }),
        TypeExpr::Any | TypeExpr::Seq => SqTypeSpec::Any,
        TypeExpr::Named { alias, name } => SqTypeSpec::Named(
            alias
                .as_ref()
                .map_or_else(|| name.clone(), |a| alloc::format!("{a}.{name}")),
        ),
        TypeExpr::List(e) => SqTypeSpec::List(lower_type_expr(e, pool)),
        TypeExpr::Map(v) => SqTypeSpec::Map(lower_type_expr(v, pool)),
        TypeExpr::InlineObj { fields, open } => return lower_fields(fields, *open, pool),
        TypeExpr::Nullable(e) => SqTypeSpec::Nullable(lower_type_expr(e, pool)),
        TypeExpr::Union(ts) => {
            SqTypeSpec::Union(ts.iter().map(|t| lower_type_expr(t, pool)).collect())
        }
    };
    intern(pool, spec)
}

fn lower_sort_dirs(order_by: &[OrderKey]) -> Vec<SqSortDir> {
    order_by
        .iter()
        .map(|ok| (ok.desc, ok.nulls_first))
        .collect()
}

fn lower_window_spec(w: &WindowExpr) -> SqWindowSpec {
    let bound = |b: FrameBound| match b {
        FrameBound::UnboundedPreceding => IrFrameBound::UnboundedPreceding,
        FrameBound::UnboundedFollowing => IrFrameBound::UnboundedFollowing,
        FrameBound::Preceding(n) => IrFrameBound::Preceding(n),
        FrameBound::Following(n) => IrFrameBound::Following(n),
        FrameBound::CurrentRow
        | FrameBound::PrecedingInterval(_)
        | FrameBound::FollowingInterval(_) => IrFrameBound::CurrentRow,
    };
    SqWindowSpec {
        func: w.func.clone(),
        dirs: lower_sort_dirs(&w.order_by),
        ignore_nulls: w.ignore_nulls,
        frame: w.frame.map(|f| IrWindowFrame {
            kind: match f.kind {
                FrameKind::Rows => IrFrameKind::Rows,
                FrameKind::Range => IrFrameKind::Range,
                FrameKind::Groups => IrFrameKind::Groups,
            },
            start: bound(f.start),
            end: bound(f.end),
            exclude: match f.exclude {
                FrameExclude::NoOthers => IrFrameExclude::NoOthers,
                FrameExclude::CurrentRow => IrFrameExclude::CurrentRow,
                FrameExclude::Group => IrFrameExclude::Group,
                FrameExclude::Ties => IrFrameExclude::Ties,
            },
        }),
    }
}

fn lower_group_spec(by: &GroupByMode) -> (&[GroupKey], SqGroupSpec) {
    let (keys, sets): (&[GroupKey], Vec<Vec<usize>>) = match by {
        GroupByMode::Plain(ks) => (ks, vec![(0..ks.len()).collect()]),
        GroupByMode::Rollup(ks) => (ks, (0..=ks.len()).rev().map(|k| (0..k).collect()).collect()),
        GroupByMode::Cube(ks) => {
            let n = ks.len();
            let all = (0..(1usize << n))
                .rev()
                .map(|m| {
                    (0..n)
                        .filter(|&i| (m & (1usize << (n - 1 - i))) != 0)
                        .collect()
                })
                .collect();
            (ks, all)
        }
        GroupByMode::GroupingSets { keys, sets } => (keys, sets.clone()),
    };
    let key_names = keys
        .iter()
        .enumerate()
        .map(|(i, k)| {
            k.alias
                .clone()
                .unwrap_or_else(|| alloc::format!("__gk_{i}"))
        })
        .collect();
    (keys, (key_names, sets))
}

fn collect_clause_windows<'e>(cl: &'e ForClause, out: &mut Vec<(usize, &'e WindowExpr)>) {
    match cl {
        ForClause::Let { value, .. } => collect_window_exprs(value, out),
        ForClause::Where { cond, .. } => collect_window_exprs(cond, out),
        ForClause::Join { on, .. } => collect_window_exprs(on, out),
    }
}

pub(super) fn collect_window_exprs<'e>(e: &'e Expr, out: &mut Vec<(usize, &'e WindowExpr)>) {
    match &e.kind {
        ExprKind::Window(w) => out.push((e.span.start, w)),
        ExprKind::Unary { expr, .. }
        | ExprKind::ProjectAll(expr)
        | ExprKind::Field { base: expr, .. }
        | ExprKind::FactStep { base: expr, .. } => collect_window_exprs(expr, out),
        ExprKind::Binary { lhs: a, rhs: b, .. }
        | ExprKind::Index {
            base: a, index: b, ..
        } => {
            collect_window_exprs(a, out);
            collect_window_exprs(b, out);
        }
        ExprKind::If { branches, else_br } => {
            for (c, b) in branches {
                collect_window_exprs(c, out);
                collect_window_exprs(b, out);
            }
            if let Some(eb) = else_br {
                collect_window_exprs(eb, out);
            }
        }
        ExprKind::Array(xs) => {
            for ArrayItem::Elem(x) | ArrayItem::Spread(x) in xs {
                collect_window_exprs(x, out);
            }
        }
        ExprKind::Object(xs) => {
            for it in xs {
                if let ObjectItem::Computed { key, .. } = it {
                    collect_window_exprs(key, out);
                }
                let (ObjectItem::KeyVal { value, .. }
                | ObjectItem::Spread(value)
                | ObjectItem::Computed { value, .. }) = it;
                collect_window_exprs(value, out);
            }
        }
        ExprKind::Call { callee, args } => {
            collect_window_exprs(callee, out);
            for a in args {
                collect_window_exprs(a, out);
            }
        }
        ExprKind::FStr(parts) => {
            for p in parts {
                if let FStrPart::Expr(x) = p {
                    collect_window_exprs(x, out);
                }
            }
        }
        _ => {}
    }
}

/// Lowers a simple `for <var> in <arr> { assert/warn ... }` check loop into a typed
/// [`SqFastCheckSpec`] executed directly over [`crate::model::TreeTape`] without per-element VM
/// dispatch. Returns `None` for any complex expression (falling back cleanly to VM).
fn try_lower_fast_check_for(var: &str, items: &[CheckItem]) -> Option<SqFastCheckSpec> {
    if items.is_empty() {
        return None;
    }
    let mut fields: Vec<String> = Vec::new();
    let mut intern_field = |e: &Expr| -> Option<u8> {
        let ExprKind::Field {
            base,
            name,
            optional: false,
        } = &e.kind
        else {
            return None;
        };
        if !matches!(&base.kind, ExprKind::Ident(id) if id == var) {
            return None;
        }
        if let Some(pos) = fields.iter().position(|f| f == name) {
            return Some(pos as u8);
        }
        (fields.len() < 16).then(|| {
            fields.push(name.clone());
            (fields.len() - 1) as u8
        })
    };

    let mut rules = Vec::with_capacity(items.len());
    for item in items {
        let CheckItem::Rule {
            is_warn,
            on_view,
            cond,
            message,
            ..
        } = item
        else {
            return None;
        };
        let ExprKind::Binary { op, lhs, rhs } = &cond.kind else {
            return None;
        };
        if !matches!(
            op,
            BinOp::Lt | BinOp::Le | BinOp::Gt | BinOp::Ge | BinOp::Eq | BinOp::Ne
        ) {
            return None;
        }
        let cond_field = intern_field(lhs)?;
        let rhs_val = match &rhs.kind {
            ExprKind::Lit(l @ Literal::Int(_)) => lit_to_scalar(l)?,
            ExprKind::Lit(l @ (Literal::Str(_) | Literal::Bool(_)))
                if matches!(op, BinOp::Eq | BinOp::Ne) =>
            {
                lit_to_scalar(l)?
            }
            _ => return None,
        };
        let on_field = match on_view {
            None => None,
            Some(e) if matches!(&e.kind, ExprKind::Ident(id) if id == var) => None,
            Some(e) => Some(intern_field(e)?),
        };
        let msg = match message {
            None => vec![SqFastMsgPart::Lit(String::from(if *is_warn {
                "warning check failed"
            } else {
                "assertion failed"
            }))],
            Some(e) => match &e.kind {
                ExprKind::Lit(Literal::Str(s)) => vec![SqFastMsgPart::Lit(s.clone())],
                ExprKind::FStr(ps) => ps
                    .iter()
                    .map(|p| match p {
                        FStrPart::Lit(s) => Some(SqFastMsgPart::Lit(s.clone())),
                        FStrPart::Expr(fe) => Some(SqFastMsgPart::Field(intern_field(fe)?)),
                    })
                    .collect::<Option<Vec<_>>>()?,
                _ => return None,
            },
        };
        rules.push((
            *is_warn,
            cond_field,
            binop_to_jq(*op)?,
            rhs_val,
            on_field,
            msg,
        ));
    }
    Some((fields, rules))
}
