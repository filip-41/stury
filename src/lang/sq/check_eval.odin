package sq

import "base:runtime"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/query"

// Declarative `check { ... }` evaluator: evaluates assert/warn rules against the input snapshot and
// emits findings carrying view provenance from `on <view>`, the innermost enclosing `for` binding,
// or the input root.

Check_Severity :: enum u8 {
	Error,
	Warning,
}

Check_Finding :: struct {
	severity: Check_Severity,
	message:  string,
	path:     string,
	has_loc:  bool,
	offset:   int,
	length:   int,
	line:     int,
	col:      int,
	format:   string,
	file:     string,
}

@(private)
destroy_finding_fields :: proc(f: Check_Finding, alloc: runtime.Allocator) {
	if len(f.message) > 0 { delete(f.message, alloc) }
	if len(f.path) > 0 { delete(f.path, alloc) }
	if len(f.format) > 0 { delete(f.format, alloc) }
	if len(f.file) > 0 { delete(f.file, alloc) }
}

@(private = "file")
destroy_findings_dyn :: proc(items: ^[dynamic]Check_Finding, alloc: runtime.Allocator) {
	for f in items^ {
		destroy_finding_fields(f, alloc)
	}
	delete(items^)
}

@(private = "file")
finish_findings :: proc(items: ^[dynamic]Check_Finding, h: ^query.Heap, alloc: runtime.Allocator) -> ([]Check_Finding, query.Status) {
	n := len(items^)
	if n == 0 {
		delete(items^)
		return nil, .Ok
	}
	out, err := make([]Check_Finding, n, alloc)
	if err != nil {
		destroy_findings_dyn(items, alloc)
		return nil, query.fail_memory(h)
	}
	copy(out, items^[:])
	delete(items^)
	return out, .Ok
}

// Frees a findings slice and its owned message/format/file strings.
destroy_findings :: proc(findings: []Check_Finding, alloc: runtime.Allocator) {
	for f in findings {
		destroy_finding_fields(f, alloc)
	}
	if raw_data(findings) != nil {
		delete(findings, alloc)
	}
}

@(private)
Finding_Sink :: #type proc(user: rawptr, f: ^Check_Finding) -> (keep: bool, status: query.Status)

@(private)
Check_Run :: struct {
	ctx:  ^Eval_Ctx,
	sink: Finding_Sink,
	user: rawptr,
}

@(private)
check_loc_length :: proc(doc: ^tape.Document, at: tape.Node_Index) -> int {
	if doc == nil || uint(at) >= uint(len(doc.nodes)) {
		return 0
	}
	t := doc.nodes[at]
	if t.kind < .Array {
		return int(t.n)
	}
	end := tape_node_end(doc, at)
	if end < t.lo || end > u64(len(doc.src)) {
		return 0
	}
	return int(end - t.lo)
}

@(private = "file")
Check_Loc_Keep :: struct {
	format_val: query.Value,
	file_val:   query.Value,
	path_val:   query.Value,
	path_owned: string,
	path_alloc: runtime.Allocator,
}

@(private = "file")
check_loc_keep_release :: proc(h: ^query.Heap, keep: ^Check_Loc_Keep) {
	if keep.format_val.kind != .Absent { query.release(h, keep.format_val) }
	if keep.file_val.kind != .Absent { query.release(h, keep.file_val) }
	if keep.path_val.kind != .Absent { query.release(h, keep.path_val) }
	if len(keep.path_owned) > 0 && keep.path_alloc.procedure != nil {
		delete(keep.path_owned, keep.path_alloc)
		keep.path_owned = ""
	}
}

@(private = "file")
origin_json_pointer :: proc(h: ^query.Heap, target: query.Value, alloc: runtime.Allocator) -> string {
	np: tape.Node_Path
	defer tape.destroy_node_path(&np)
	if pok, err := query.value_origin_path(h, target, &np); err != nil || !pok || len(np.segs) == 0 {
		return ""
	}
	buf, aerr := make([dynamic]u8, 0, len(np.segs) * 8, alloc)
	if aerr != nil {
		return ""
	}
	ok := false
	defer if !ok { delete(buf) }
	for seg in np.segs {
		switch seg.kind {
		case .Index:
			num_buf: [32]u8
			num_buf[0] = '/'
			n := spell.put_i64(&num_buf[1], i64(seg.index))
			if _, e := append(&buf, ..num_buf[:1 + n]); e != nil { return "" }
		case .Key, .Text:
			if tape.append_pointer_seg(&buf, tape.node_path_seg_key(&np, seg)) != nil { return "" }
		case .Attribute:
			if _, e1 := append(&buf, "/@"); e1 != nil { return "" }
			if tape.append_pointer_token(&buf, tape.node_path_seg_key(&np, seg)) != nil { return "" }
		}
	}
	ok = true
	return string(buf[:])
}

@(private = "file")
read_obj_str_keep :: proc(h: ^query.Heap, obj: query.Value, key: string, dst: ^string, slot: ^query.Value) {
	v, st := query.member(h, obj, key)
	if st != .Ok { return }
	if v.kind != .Absent && query.type_of(v) == .String && len(query.text_of(v)) > 0 {
		slot^ = v
		dst^ = query.text_of(v)
	} else {
		query.release(h, v)
	}
}

@(private = "file")
read_obj_int :: proc(h: ^query.Heap, obj: query.Value, key: string) -> (int, bool) {
	v, st := query.member(h, obj, key)
	if st != .Ok || v.kind == .Absent {
		if st == .Ok { query.release(h, v) }
		return 0, false
	}
	defer query.release(h, v)
	if !query.is_number(v) { return 0, false }
	if iv, ok := query.as_i64(v); ok { return int(iv), true }
	return int(query.as_f64(v)), true
}

@(private = "file")
fill_loc_from_origin :: proc(ctx: ^Eval_Ctx, f: ^Check_Finding, target: query.Value, keep: ^Check_Loc_Keep = nil) -> bool {
	h := ctx.h
	place, ok := query.value_place(h, target)
	if !ok {
		return false
	}
	f.has_loc = true
	f.offset = int(place.byte)
	f.line = int(place.line)
	f.col = int(place.col)
	doc, at, dok := query.value_origin_doc(target)
	if dok && doc != nil {
		f.length = check_loc_length(doc, at)
		if doc.format != nil && len(doc.format.name) > 0 {
			f.format = doc.format.name
		}
	}
	if file := resolve_doc_file(ctx, doc if dok else nil); len(file) > 0 {
		f.file = file
	}
	if keep != nil && len(f.path) == 0 {
		alloc := query.heap_allocator(h)
		if ptr := origin_json_pointer(h, target, alloc); len(ptr) > 0 {
			keep.path_owned = ptr
			keep.path_alloc = alloc
			f.path = ptr
		}
	}
	return true
}

@(private = "file")
fill_loc_from_record :: proc(ctx: ^Eval_Ctx, f: ^Check_Finding, target: query.Value, keep: ^Check_Loc_Keep) -> bool {
	if target.kind == .Absent || query.type_of(target) != .Object {
		return false
	}
	h := ctx.h
	loc_v, lst := query.member(h, target, "loc")
	if lst == .Ok {
		defer query.release(h, loc_v)
		if loc_v.kind != .Absent && query.type_of(loc_v) == .Object {
			if off, ook := read_obj_int(h, loc_v, "offset"); ook {
				f.has_loc = true
				f.offset = off
				if l, lok := read_obj_int(h, loc_v, "length"); lok {
					f.length = l
				} else if l2, lok2 := read_obj_int(h, target, "length"); lok2 {
					f.length = l2
				}
				if line, liok := read_obj_int(h, loc_v, "line"); liok {
					f.line = line
				}
				if col, cok := read_obj_int(h, loc_v, "column"); cok {
					f.col = col
				}
				read_obj_str_keep(h, loc_v, "format", &f.format, &keep.format_val)
				read_obj_str_keep(h, loc_v, "file", &f.file, &keep.file_val)
				if len(f.path) == 0 {
					read_obj_str_keep(h, target, "path", &f.path, &keep.path_val)
				}
				return true
			}
		}
	}
	node_v, nst := query.member(h, target, "node")
	if nst == .Ok {
		defer query.release(h, node_v)
		if node_v.kind != .Absent && fill_loc_from_origin(ctx, f, node_v, keep) {
			return true
		}
	}
	return false
}

// Populates location fields with borrowed `format` and `file` views valid across the sink call.
@(private)
fill_loc_from_target :: proc(ctx: ^Eval_Ctx, f: ^Check_Finding, target: query.Value, keep: ^Check_Loc_Keep = nil) -> bool {
	if fill_loc_from_origin(ctx, f, target, keep) {
		return true
	}
	if keep != nil {
		return fill_loc_from_record(ctx, f, target, keep)
	}
	return false
}

@(private)
check_target_loc :: proc(ctx: ^Eval_Ctx, f: ^Check_Finding, target: query.Value, explicit: bool, keep: ^Check_Loc_Keep) {
	if explicit && fill_loc_from_target(ctx, f, target, keep) {
		return
	}
	_ = fill_loc_from_target(ctx, f, ctx.check_default_target, keep)
}

@(private)
check_message_text :: proc(ctx: ^Eval_Ctx, e: ^Expr, fallback: string) -> (string, query.Value, query.Status) {
	if e == nil {
		return fallback, query.ABSENT, .Ok
	}
	v, st := eval_value_expr(ctx, e)
	if st != .Ok {
		return "", query.ABSENT, st
	}
	if v.kind == .Absent || query.type_of(v) == .Null {
		query.release(ctx.h, v)
		return fallback, query.ABSENT, .Ok
	}
	if query.type_of(v) != .String {
		query.release(ctx.h, v)
		return "", query.ABSENT, ctx_raise(ctx, "check message must be a string")
	}
	return query.text_of(v), v, .Ok
}

@(private = "file")
is_fatal_query_err :: #force_inline proc "contextless" (h: ^query.Heap) -> bool {
	return h.err.kind == .Memory || h.err.kind == .Budget || h.err.kind == .Depth
}

@(private)
run_check_item :: proc(run: ^Check_Run, item: ^Check_Item, depth: int) -> (bool, query.Status) {
	if item == nil { return true, .Ok }
	ctx := run.ctx
	prev_off := ctx.cur_offset
	ctx.cur_offset = item.offset
	defer ctx.cur_offset = prev_off
	if depth > ctx.max_depth {
		return false, query.fail(ctx.h, .Depth, .None)
	}
	switch item.kind {
	case .Assert, .Warn:
		if st := ctx_step(ctx); st != .Ok { return false, st }
		passed, st := eval_condition_value(ctx, item.cond)
		if st != .Ok {
			if ctx.check_had_type_err && !is_fatal_query_err(ctx.h) {
				query.clear_error(ctx.h)
				return true, .Ok
			}
			return false, st
		}
		if passed { return true, .Ok }
		fallback := "assertion failed" if item.kind == .Assert else "warning"
		msg, msg_val, mst := check_message_text(ctx, item.message if item.has_else else nil, fallback)
		if mst != .Ok {
			if ctx.check_had_type_err && !is_fatal_query_err(ctx.h) {
				query.clear_error(ctx.h)
				return true, .Ok
			}
			return false, mst
		}
		defer if msg_val.kind != .Absent { query.release(ctx.h, msg_val) }

		f := Check_Finding{
			severity = .Error if item.kind == .Assert else .Warning,
			message  = msg,
		}
		target := ctx.check_default_target
		explicit := false
		if item.has_on && item.target != nil {
			tv, tst := eval_value_expr(ctx, item.target)
			if tst != .Ok {
				if ctx.check_had_type_err && !is_fatal_query_err(ctx.h) {
					query.clear_error(ctx.h)
					return true, .Ok
				}
				return false, tst
			}
			if tv.kind != .Absent {
				target = tv
				explicit = true
			} else {
				query.release(ctx.h, tv)
			}
		}
		defer if explicit { query.release(ctx.h, target) }
		loc_keep: Check_Loc_Keep
		defer check_loc_keep_release(ctx.h, &loc_keep)
		check_target_loc(ctx, &f, target, explicit, &loc_keep)
		keep, sst := run.sink(run.user, &f)
		if sst != .Ok { return false, sst }
		return keep, .Ok

	case .For:
		if item.is_let {
			if st := ctx_step(ctx); st != .Ok { return false, st }
			if len(item.clauses) > 0 {
				if lst := eval_let_clause(ctx, &item.clauses[0]); lst != .Ok { return false, lst }
			}
			return true, .Ok
		}
		if st := ctx_step(ctx); st != .Ok { return false, st }
		fc := Check_For_Ctx{run = run, item = item, depth = depth + 1}
		keep, sst := eval_source_seq(ctx, item.source, check_for_elem_cb, &fc)
		if sst != .Ok && ctx.check_had_type_err && !is_fatal_query_err(ctx.h) {
			query.clear_error(ctx.h)
			return true, .Ok
		}
		return keep && sst == .Ok, sst
	}
	return true, .Ok
}

@(private)
Check_For_Ctx :: struct {
	run:   ^Check_Run,
	item:  ^Check_Item,
	depth: int,
}

@(private)
check_for_elem_cb :: proc(raw: rawptr, elem: query.Value) -> (bool, query.Status) {
	cc := (^Check_For_Ctx)(raw)
	run := cc.run
	ctx := run.ctx
	item := cc.item
	if cc.depth > ctx.max_depth {
		return false, query.fail(ctx.h, .Depth, .None)
	}
	if st := ctx_step(ctx); st != .Ok { return false, st }
	ok, mst := match_pattern(ctx, item.pattern, elem, 0, true)
	if mst != .Ok { return false, mst }
	if !ok {
		if ctx.check_had_type_err { return true, .Ok }
		return false, ctx_raise(ctx, "check pattern did not match row value")
	}
	for &cl in item.clauses {
		if st := ctx_step(ctx); st != .Ok { return false, st }
		#partial switch cl.kind {
		case .Let:
			if lst := eval_let_clause(ctx, &cl); lst != .Ok { return false, lst }
		case .Where:
			cond, cst := eval_condition_value(ctx, cl.expr)
			if cst != .Ok {
				if ctx.check_had_type_err && !is_fatal_query_err(ctx.h) {
					query.clear_error(ctx.h)
					return true, .Ok
				}
				return false, cst
			}
			if !cond { return true, .Ok }
		case:
		}
	}
	old_default := ctx.check_default_target
	new_default := query.retain(elem)
	ctx.check_default_target = new_default
	defer {
		ctx.check_default_target = old_default
		query.release(ctx.h, new_default)
	}
	for &sub in item.items {
		keep, rst := run_check_item(run, &sub, cc.depth)
		if rst != .Ok { return false, rst }
		if !keep { return false, .Ok }
	}
	return true, .Ok
}

@(private)
run_check_block :: proc(run: ^Check_Run, cb: ^Check_Block) -> query.Status {
	if cb == nil { return .Ok }
	for &item in cb.items {
		keep, st := run_check_item(run, &item, 0)
		if st != .Ok { return st }
		if !keep { return .Ok }
	}
	return .Ok
}

@(private)
Findings_Collect :: struct {
	h:      ^query.Heap,
	alloc:  runtime.Allocator,
	items:  [dynamic]Check_Finding,
	failed: bool,
}

@(private = "file")
clone_into :: proc(dst: ^string, src: string, alloc: runtime.Allocator) -> bool {
	if len(src) == 0 { return true }
	cl, err := strings.clone(src, alloc)
	if err != nil { return false }
	dst^ = cl
	return true
}

@(private)
findings_collect_sink :: proc(user: rawptr, f: ^Check_Finding) -> (bool, query.Status) {
	fc := (^Findings_Collect)(user)
	item := f^
	item.message, item.path, item.format, item.file = "", "", "", ""
	if !clone_into(&item.message, f.message, fc.alloc) ||
	   !clone_into(&item.path, f.path, fc.alloc) ||
	   !clone_into(&item.format, f.format, fc.alloc) ||
	   !clone_into(&item.file, f.file, fc.alloc) {
		destroy_finding_fields(item, fc.alloc)
		fc.failed = true
		return false, query.fail_memory(fc.h)
	}
	if _, aerr := append(&fc.items, item); aerr != nil {
		destroy_finding_fields(item, fc.alloc)
		fc.failed = true
		return false, query.fail_memory(fc.h)
	}
	return true, .Ok
}

// Evaluates a compiled `check { ... }` program and returns its findings allocated from `findings_alloc`.
// Free the returned slice with destroy_findings.
@(require_results)
eval_check :: proc(
	prog: ^Program,
	h: ^query.Heap,
	opts: Eval_Options,
	findings_alloc: runtime.Allocator,
) -> (findings: []Check_Finding, status: query.Status) {
	if prog == nil || h == nil {
		return nil, .Error
	}
	eval_run: Run
	if !run_init(&eval_run, prog, query.heap_allocator(h)) {
		return nil, query.fail_memory(h)
	}
	defer run_destroy(&eval_run)
	return eval_check_with_run(&eval_run, h, opts, findings_alloc)
}

// Evaluates a compiled `check { ... }` program reusing persistent `run` state (slots, regex/PEG scratch).
// Free the returned slice with destroy_findings.
@(require_results)
eval_check_with_run :: proc(
	eval_run: ^Run,
	h: ^query.Heap,
	opts: Eval_Options,
	findings_alloc: runtime.Allocator,
) -> (findings: []Check_Finding, status: query.Status) {
	if eval_run == nil || eval_run.prog == nil || h == nil {
		return nil, .Error
	}
	prog := eval_run.prog
	alloc := findings_alloc if findings_alloc.procedure != nil else query.heap_allocator(h)
	if prog.body_kind != .Check {
		return nil, query.raise_text(h, "program is not a check block")
	}

	fc := Findings_Collect{h = h, alloc = alloc}
	fc.items.allocator = alloc

	ctx: Eval_Ctx
	if st := ctx_prepare_run(&ctx, eval_run, h, opts, &fc); st != .Ok {
		destroy_findings_dyn(&fc.items, alloc)
		return nil, st
	}
	defer ctx_destroy(&ctx)
	if fc.failed {
		destroy_findings_dyn(&fc.items, alloc)
		return nil, .Error
	}

	if ctx.check_default_target.kind == .Absent {
		ctx.check_default_target = query.retain(opts.input)
	}

	run := Check_Run{
		ctx  = &ctx,
		sink = findings_collect_sink,
		user = &fc,
	}
	st := run_check_block(&run, prog.check)
	if st != .Ok || fc.failed {
		destroy_findings_dyn(&fc.items, alloc)
		if st == .Ok { st = .Error }
		return nil, st
	}
	return finish_findings(&fc.items, h, alloc)
}

// Emits each finding as a clean object `{ severity, message, loc }` for plain `eval`.
@(private)
Check_Emit_Ctx :: struct {
	ctx:  ^Eval_Ctx,
	emit: Emit_Proc,
	user: rawptr,
}

@(private)
check_emit_sink :: proc(raw: rawptr, f: ^Check_Finding) -> (keep: bool, status: query.Status) {
	ce := (^Check_Emit_Ctx)(raw)
	ctx := ce.ctx
	h := ctx.h
	obj, ost := query.make_object(h, 4 if len(f.path) > 0 else 3)
	if ost != .Ok { return false, ost }
	handed_off := false
	defer if status != .Ok && !handed_off { query.release(h, obj) }
	sev_str := "error" if f.severity == .Error else "warning"
	if ps := query.object_put_fresh(h, &obj, query.text_borrowed("severity"), query.text_borrowed(sev_str)); ps != .Ok { return false, ps }
	msg_val, mst := query.text_value(h, f.message)
	if mst != .Ok { return false, mst }
	if ps := query.object_put_fresh(h, &obj, query.text_borrowed("message"), msg_val); ps != .Ok { return false, ps }
	if len(f.path) > 0 {
		path_val, pst := query.text_value(h, f.path)
		if pst != .Ok { return false, pst }
		if ps := query.object_put_fresh(h, &obj, query.text_borrowed("path"), path_val); ps != .Ok { return false, ps }
	}
	loc_val: query.Value = query.NULL
	if f.has_loc {
		lo, lst := loc_object(ctx, f.offset, f.line, f.col, f.format, f.file, has_length = true, length = f.length)
		if lst != .Ok { return false, lst }
		loc_val = lo
	}
	if ps := query.object_put_fresh(h, &obj, query.text_borrowed("loc"), loc_val); ps != .Ok { return false, ps }
	if ce.emit == nil {
		query.release(h, obj)
		handed_off = true
		return true, .Ok
	}
	handed_off = true
	return ce.emit(ce.user, obj)
}

@(private)
eval_check_body :: proc(ctx: ^Eval_Ctx, cb: ^Check_Block, emit: Emit_Proc, user: rawptr) -> query.Status {
	if ctx.check_default_target.kind == .Absent {
		ctx.check_default_target = query.retain(ctx.opts.input)
	}
	ce := Check_Emit_Ctx{ctx = ctx, emit = emit, user = user}
	run := Check_Run{
		ctx  = ctx,
		sink = check_emit_sink,
		user = &ce,
	}
	return run_check_block(&run, cb)
}
