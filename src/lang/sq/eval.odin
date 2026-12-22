package sq

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:unicode/utf8"
import "stury:lib/base/peg"
import "stury:lib/base/regex"
import "stury:lib/core/tape"
import "stury:lib/query"
import schema_check "stury:lib/schema/check"

// The sq evaluator: public run API, lexical slot environment, declarations, calls, and the
// single dispatch point between value expressions and streaming sequence expressions.

Emit_Proc :: #type proc(user: rawptr, v: query.Value) -> (keep_going: bool, status: query.Status)

Eval_Options :: struct {
	input:          query.Value,
	inputs:         query.Value,
	args:           query.Value,
	sources:        map[string]query.Value,
	source_files:   map[string]string,
	store_join:     ^query.Store_Join_Provider,
	host:           ^query.Embed_Host,
	steps:          ^query.Step_Budget,
	max_depth:       int,
	raw_source:      string,
	source_file:     string,
	max_nodes:       u32,
	has_raw_source:  bool,
	need_provenance: bool,
}

// Persistent per-worker evaluation state reused across records for the same program.
// Transient slot values and sequence bindings are reset between runs; cached heap objects,
// regex state, and join indexes stay alive until `run_destroy`. Callers reusing a `Run`
// across `eval_with_run` calls must keep `opts.args` and `opts.sources` constant for the
// lifetime of that `Run`.
Run :: struct {
	prog:                ^Program,
	allocator:           runtime.Allocator,
	h:                   ^query.Heap,
	slots:               []query.Value,
	seq_exprs:           []^Expr,
	regex_scratch_ready: bool,
	regex_scratch:       regex.Scratch,
	peg_scratch:         peg.Scratch,
	origin_lines:        tape.Line_Index,
	origin_src_ptr:      rawptr,
	origin_src_len:      int,
	regex_cache_ready:   bool,
	regex_cache:         query.Regex_Cache,
	empty_args:          query.Value,
	empty_args_ready:    bool,
	empty_sources:          query.Value,
	empty_sources_ready:    bool,
	lazy_sources:           map[string]query.Value,
	lazy_all_sources:       query.Value,
	lazy_all_sources_ready: bool,
	decls_slots:            []query.Value,
	decls_seq:           []^Expr,
	decls_checked:       bool,
	decls_pure:          bool,
	decls_cached:        bool,
	join_caches:         [dynamic]^Join_Cache,
}

@(private)
Eval_Ctx :: struct {
	prog:          ^Program,
	h:             ^query.Heap,
	opts:          Eval_Options,
	steps:         ^query.Step_Budget,
	local_budget:  query.Step_Budget,
	slots:         []query.Value,
	seq_exprs:     []^Expr,
	max_depth:     int,
	depth:         int,
	sources_value: query.Value,
	args_value:    query.Value,
	run:           ^Run,

	// Algebraic group aggregate interception (see eval_flow.odin).
	alg_engine: ^Group_Engine,
	alg_group:  ^Group_State,

	// Check-block evaluation state.
	check_default_target: query.Value,
	check_findings:       ^Findings_Collect,
	check_had_type_err:   bool,

	// Active def calls (for re-entrant frame preservation).
	active_defs: [dynamic]int,

	// Non-zero while a streaming caller holds a cached regex pointer across callbacks.
	regex_cache_pinned: int,

	// Current AST byte offset and source file id for runtime error `line:col` reporting (-1 when unset).
	cur_offset:  int,
	cur_file_id: u32,

	// Active source filename override while validating a `source` declaration.
	cur_source_file: string,

	// Cumulative PEG VM steps spent across `search()` calls when no explicit step budget is active.
	peg_steps_used: u64,
}

@(private = "file")
has_line_col_prefix :: proc(s: string) -> bool {
	i := 0
	for i < len(s) {
		j := i
		for j < len(s) && s[j] >= '0' && s[j] <= '9' { j += 1 }
		if j > i && j < len(s) && s[j] == ':' {
			k := j + 1
			for k < len(s) && s[k] >= '0' && s[k] <= '9' { k += 1 }
			if k > j + 1 && k + 1 < len(s) && s[k] == ':' && s[k + 1] == ' ' {
				return true
			}
		}
		// Allow one leading `filename:` prefix before `line:col: `.
		if i > 0 { break }
		col := strings.index_byte(s, ':')
		if col < 0 { break }
		if sp := strings.index_byte(s, ' '); sp >= 0 && sp < col { break }
		i = col + 1
	}
	return false
}

// Attaches `line:col: ` from `offset` to raw `lib/query` errors (e.g. `.Zero_Divisor`, `.Parse`,
// `.Range`, `.Pattern`, `.Types`, or unprefixed `.Raised`) without altering `.Memory`, `.Budget`,
// `.Depth`, or tainted heap states.
@(private)
ctx_wrap_query_err :: proc(ctx: ^Eval_Ctx, offset: int) -> query.Status {
	h := ctx.h
	if h == nil || h.tainted { return .Error }
	if ctx.prog == nil || offset < 0 { return .Error }
	if sf, ok := program_source_for(ctx.prog, Span{file_id = ctx.cur_file_id, lo = offset}); !ok || len(sf.text) == 0 {
		return .Error
	}
	#partial switch h.err.kind {
	case .None, .Memory, .Budget, .Depth:
		return .Error
	case .Raised:
		if query.type_of(h.err.a) == .String {
			s := query.text_of(h.err.a)
			if has_line_col_prefix(s) { return .Error }
			if len(s) > 0 {
				e := query.take_error(h)
				defer query.destroy_error(h, &e)
				return ctx_raise_at(ctx, offset, query.text_of(e.a))
			}
		}
		return .Error
	}
	e := query.take_error(h)
	defer query.destroy_error(h, &e)
	return ctx_raise_at(ctx, offset, query.error_summary(&e, "runtime error"))
}

@(private)
resolve_doc_file :: proc(ctx: ^Eval_Ctx, doc: ^tape.Document) -> string {
	file := ctx.cur_source_file if len(ctx.cur_source_file) > 0 else ctx.opts.source_file
	if len(ctx.cur_source_file) == 0 && doc != nil && len(ctx.opts.sources) > 0 {
		if inp_doc, _, idok := query.value_origin_doc(ctx.opts.input); !idok || inp_doc != doc {
			for name, sv in ctx.opts.sources {
				sdoc, _, sdok := query.value_origin_doc(sv)
				hit := sdok && sdoc == doc
				if !hit && sv.kind == .Array {
					for elem in query.items_of(sv) {
						if edoc, _, edok := query.value_origin_doc(elem); edok && edoc == doc { hit = true; break }
					}
				}
				if hit {
					sf := ctx.opts.source_files[name]
					file = sf if len(sf) > 0 else name
					break
				}
			}
		}
	}
	return "" if file == "<null>" else file
}

@(private)
ctx_raise_at :: proc(ctx: ^Eval_Ctx, offset: int, parts: ..string) -> query.Status {
	if ctx.prog != nil && offset >= 0 {
		if sf, ok := program_source_for(ctx.prog, Span{file_id = ctx.cur_file_id, lo = offset}); ok && len(sf.text) > 0 {
			line, col := peg.offset_to_line_col(sf.text, offset)
			buf: [512]u8
			prefix: string
			if ctx.cur_file_id > 0 && len(sf.name) > 0 && len(sf.name) + 32 < len(buf) {
				prefix = fmt.bprintf(buf[:], "%s:%d:%d: ", sf.name, line, col)
			} else {
				prefix = fmt.bprintf(buf[:], "%d:%d: ", line, col)
			}
			if len(parts) < 16 {
				all: [16]string
				all[0] = prefix
				copy(all[1:], parts)
				return query.raise_text(ctx.h, ..all[:len(parts) + 1])
			}
			if all_dyn, err := make([]string, len(parts) + 1, query.heap_allocator(ctx.h)); err == nil {
				defer delete(all_dyn, query.heap_allocator(ctx.h))
				all_dyn[0] = prefix
				copy(all_dyn[1:], parts)
				return query.raise_text(ctx.h, ..all_dyn)
			}
		}
	}
	return query.raise_text(ctx.h, ..parts)
}

@(private)
ctx_raise :: proc(ctx: ^Eval_Ctx, parts: ..string) -> query.Status {
	return ctx_raise_at(ctx, ctx.cur_offset, ..parts)
}

@(private)
ctx_fail_type :: proc(ctx: ^Eval_Ctx, a := query.ABSENT, b := query.ABSENT) -> query.Status {
	if b.kind != .Absent {
		return ctx_raise(ctx, "type error: incompatible types ", type_name_of(ctx, a), " and ", type_name_of(ctx, b))
	}
	if a.kind != .Absent {
		return ctx_raise(ctx, "type error: unexpected ", type_name_of(ctx, a))
	}
	return ctx_raise(ctx, "type error")
}

@(private)
ctx_step :: #force_inline proc(ctx: ^Eval_Ctx) -> query.Status {
	if ctx.steps == nil { return .Ok }
	#partial switch query.step_budget_take(ctx.steps) {
	case .Ok:
		return .Ok
	case .Stopped, .Exceeded:
		_ = query.fail(ctx.h, .Budget, .None)
		ctx.h.err.budget = .Steps
		return .Error
	}
	return .Ok
}

@(private)
ctx_enter :: #force_inline proc(ctx: ^Eval_Ctx) -> query.Status {
	if ctx.depth >= ctx.max_depth {
		return query.fail(ctx.h, .Depth, .None)
	}
	ctx.depth += 1
	return .Ok
}

@(private)
ctx_scratch :: proc(ctx: ^Eval_Ctx) -> (^regex.Scratch, query.Status) {
	run := ctx.run
	if run.regex_scratch_ready {
		return &run.regex_scratch, .Ok
	}
	scratch, rerr := regex.scratch_make(query.heap_allocator(ctx.h))
	if rerr.kind != .None {
		return nil, query.fail_memory(ctx.h)
	}
	run.regex_scratch = scratch
	run.regex_scratch_ready = true
	return &run.regex_scratch, .Ok
}

@(private)
ensure_peg_scratch :: proc(ctx: ^Eval_Ctx) -> (^peg.Scratch, query.Status) {
	run := ctx.run
	if !run.peg_scratch.initialized {
		if !peg.scratch_init(&run.peg_scratch, query.heap_allocator(ctx.h)) {
			return nil, query.fail_memory(ctx.h)
		}
	}
	return &run.peg_scratch, .Ok
}

@(private)
ctx_regex_cache :: proc(ctx: ^Eval_Ctx) -> ^query.Regex_Cache {
	run := ctx.run
	if !run.regex_cache_ready {
		run.regex_cache.entries.allocator = query.heap_allocator(ctx.h)
		run.regex_cache.message.allocator = query.heap_allocator(ctx.h)
		run.regex_cache_ready = true
	}
	return &run.regex_cache
}

run_init :: proc(run: ^Run, prog: ^Program, allocator := context.allocator) -> bool {
	if run == nil || prog == nil { return false }
	run^ = {}
	run.prog = prog
	run.allocator = allocator
	run.join_caches.allocator = allocator
	n := prog.slot_count
	if n > 0 {
		slots, aerr := make([]query.Value, n, allocator)
		if aerr != nil {
			run^ = {}
			return false
		}
		seqs, serr := make([]^Expr, n, allocator)
		if serr != nil {
			delete(slots, allocator)
			run^ = {}
			return false
		}
		run.slots = slots
		run.seq_exprs = seqs
	}
	return true
}

@(private)
run_release_heap_state :: proc(run: ^Run) {
	if run == nil || run.h == nil { return }
	h := run.h
	for &v in run.slots {
		if v.kind != .Absent {
			query.release(h, v)
			v = query.ABSENT
		}
	}
	for &s in run.seq_exprs {
		s = nil
	}
	if run.regex_scratch_ready {
		regex.scratch_destroy(&run.regex_scratch)
		run.regex_scratch_ready = false
	}
	if run.peg_scratch.initialized {
		peg.scratch_destroy(&run.peg_scratch)
	}
	tape.destroy_line_index(&run.origin_lines)
	run.origin_src_ptr = nil
	run.origin_src_len = 0
	if run.regex_cache_ready {
		query.regex_cache_destroy(&run.regex_cache)
		run.regex_cache_ready = false
	}
	if run.empty_args_ready {
		query.release(h, run.empty_args)
		run.empty_args = query.ABSENT
		run.empty_args_ready = false
	}
	if run.empty_sources_ready {
		query.release(h, run.empty_sources)
		run.empty_sources = query.ABSENT
		run.empty_sources_ready = false
	}
	if len(run.lazy_sources) > 0 {
		h_alloc := query.heap_allocator(h)
		for k, v in run.lazy_sources {
			query.release(h, v)
			delete(k, h_alloc)
		}
		delete(run.lazy_sources)
		run.lazy_sources = nil
	}
	if run.lazy_all_sources_ready {
		query.release(h, run.lazy_all_sources)
		run.lazy_all_sources = query.ABSENT
		run.lazy_all_sources_ready = false
	}
	for &v in run.decls_slots {
		if v.kind != .Absent { query.release(h, v); v = query.ABSENT }
	}
	if run.decls_slots != nil { delete(run.decls_slots, run.allocator); run.decls_slots = nil }
	if run.decls_seq != nil { delete(run.decls_seq, run.allocator); run.decls_seq = nil }
	run.decls_cached = false
	for c in run.join_caches {
		join_cache_destroy(c)
	}
	clear(&run.join_caches)
	run.h = nil
}

run_destroy :: proc(run: ^Run) {
	if run == nil { return }
	run_release_heap_state(run)
	if run.slots != nil {
		delete(run.slots, run.allocator)
	}
	if run.seq_exprs != nil {
		delete(run.seq_exprs, run.allocator)
	}
	delete(run.join_caches)
	run^ = {}
}

@(private)
run_bind_heap :: proc(run: ^Run, h: ^query.Heap) {
	if run == nil || h == nil { return }
	if run.h != nil && run.h != h {
		run_release_heap_state(run)
	}
	run.h = h
}

@(private)
run_empty_object :: proc(run: ^Run, h: ^query.Heap, is_args: bool) -> (query.Value, query.Status) {
	val_ptr := &run.empty_args if is_args else &run.empty_sources
	ready_ptr := &run.empty_args_ready if is_args else &run.empty_sources_ready
	if !ready_ptr^ {
		v, st := query.make_object(h, 0)
		if st != .Ok { return query.NULL, st }
		val_ptr^ = v
		ready_ptr^ = true
	}
	return query.retain(val_ptr^), .Ok
}

@(private)
ctx_build_sources_value :: proc(ctx: ^Eval_Ctx, h: ^query.Heap, opts: Eval_Options) -> query.Status {
	alloc := query.heap_allocator(h)
	src_obj, sst := query.make_object(h, len(opts.sources))
	if sst != .Ok { return sst }
	ctx.sources_value = src_obj
	if len(opts.sources) > 0 {
		keys, kerr := make([]string, len(opts.sources), alloc)
		if kerr != nil { return query.fail_memory(h) }
		defer delete(keys, alloc)
		i := 0
		for k in opts.sources {
			keys[i] = k
			i += 1
		}
		for a in 1 ..< len(keys) {
			cur := keys[a]
			b := a
			for b > 0 && keys[b - 1] > cur {
				keys[b] = keys[b - 1]
				b -= 1
			}
			keys[b] = cur
		}
		for k in keys {
			val := opts.sources[k]
			kv, kst := query.text_value(h, k)
			if kst != .Ok { return kst }
			if s := query.object_put_fresh(h, &ctx.sources_value, kv, query.retain(val)); s != .Ok {
				return s
			}
		}
	}
	return .Ok
}

// Lazily loads a single catalog entry from `ctx.opts.store_join` and caches it in `ctx.run.lazy_sources`.
@(private)
ctx_load_store_source :: proc(ctx: ^Eval_Ctx, name: string) -> (val: query.Value, found: bool, status: query.Status) {
	if sv, sok := ctx.opts.sources[name]; sok {
		return query.retain(sv), true, .Ok
	}
	if ctx.run != nil {
		if lv, lok := ctx.run.lazy_sources[name]; lok {
			return query.retain(lv), true, .Ok
		}
	}
	sp := ctx.opts.store_join
	if sp == nil || sp.load_table == nil || len(name) == 0 {
		return query.ABSENT, false, .Ok
	}
	lv, lok, st := sp.load_table(sp.ctx, name, .Sq, ctx.h)
	if st != .Ok {
		return query.ABSENT, false, st
	}
	if !lok {
		return query.ABSENT, false, .Ok
	}
	if ctx.run != nil {
		alloc := query.heap_allocator(ctx.h)
		if ctx.run.lazy_sources == nil {
			m, merr := make(map[string]query.Value, 8, alloc)
			if merr != nil {
				query.release(ctx.h, lv)
				return query.ABSENT, false, query.fail_memory(ctx.h)
			}
			ctx.run.lazy_sources = m
		}
		cl, cerr := strings.clone(name, alloc)
		if cerr != nil {
			query.release(ctx.h, lv)
			return query.ABSENT, false, query.fail_memory(ctx.h)
		}
		ctx.run.lazy_sources[cl] = lv
		return query.retain(lv), true, .Ok
	}
	return lv, true, .Ok
}

// Lazily materializes the full catalog object when bare `sources` is referenced dynamically.
@(private)
ctx_load_all_store_sources :: proc(ctx: ^Eval_Ctx) -> (val: query.Value, status: query.Status) {
	if ctx.run != nil && ctx.run.lazy_all_sources_ready {
		return query.retain(ctx.run.lazy_all_sources), .Ok
	}
	sp := ctx.opts.store_join
	if sp == nil || sp.load_table == nil {
		return run_empty_object(ctx.run, ctx.h, false)
	}
	lv, lok, st := sp.load_table(sp.ctx, "", .Sq, ctx.h)
	if st != .Ok {
		return query.ABSENT, st
	}
	if !lok {
		return run_empty_object(ctx.run, ctx.h, false)
	}
	if ctx.run != nil {
		ctx.run.lazy_all_sources = lv
		ctx.run.lazy_all_sources_ready = true
		return query.retain(lv), .Ok
	}
	return lv, .Ok
}

@(private = "file", cold)
mark_raw_string_input :: proc(ctx: ^Eval_Ctx) {
	if ctx.opts.input.mark == 0 && ctx.opts.source_file != "<null>" {
		if _, _, has_doc := query.value_origin_doc(ctx.opts.input, allow_synthetic = true); !has_doc {
			ctx.opts.input.mark = SQ_RAW_INPUT_MARK
		}
	}
}

@(private)
ctx_init_run :: proc(ctx: ^Eval_Ctx, run: ^Run, h: ^query.Heap, opts: Eval_Options) -> query.Status {
	if run == nil || run.prog == nil || h == nil { return .Error }
	run_bind_heap(run, h)
	prog := run.prog
	if prog.slot_count > 0 && (len(run.slots) < prog.slot_count || len(run.seq_exprs) < prog.slot_count) {
		ctx^ = {}
		return query.fail_memory(h)
	}
	max_d := opts.max_depth
	if max_d <= 0 {
		max_d = prog.max_depth if prog.max_depth > 0 else DEFAULT_MAX_DEPTH
	}
	ctx^ = {
		prog       = prog,
		h          = h,
		opts       = opts,
		slots      = run.slots[:prog.slot_count],
		seq_exprs  = run.seq_exprs[:prog.slot_count],
		max_depth  = max_d,
		run        = run,
		cur_offset = -1,
	}
	if intrinsics.expect(ctx.opts.input.kind == .String, false) {
		mark_raw_string_input(ctx)
	}
	ctx.steps = opts.steps if opts.steps != nil else &ctx.local_budget
	if prog.uses_args {
		if opts.args.kind == .Absent {
			av, ast := run_empty_object(run, h, true)
			if ast != .Ok {
				ctx_destroy(ctx)
				return ast
			}
			ctx.args_value = av
		} else {
			ctx.args_value = query.retain(opts.args)
		}
	}
	if prog.uses_sources {
		if len(opts.sources) == 0 {
			if opts.store_join != nil && opts.store_join.load_table != nil {
				// Leave `sources_value` as `.Absent` so `sources.<name>` / `sources["path"]` resolve
				// lazily via `ctx_load_store_source` and bare `sources` loads on demand.
				ctx.sources_value = query.ABSENT
			} else {
				sv, sst := run_empty_object(run, h, false)
				if sst != .Ok {
					ctx_destroy(ctx)
					return sst
				}
				ctx.sources_value = sv
			}
		} else {
			if sst := ctx_build_sources_value(ctx, h, opts); sst != .Ok {
				ctx_destroy(ctx)
				return sst
			}
		}
	}
	return .Ok
}

@(private)
ctx_destroy :: proc(ctx: ^Eval_Ctx) {
	if ctx.h == nil { return }
	h := ctx.h
	// Keep `run.slots` and `run.seq_exprs` clean on exit so `ctx_init_run` skips clearing them.
	for &v in ctx.slots {
		if v.kind != .Absent {
			query.release(h, v)
			v = query.ABSENT
		}
	}
	for &s in ctx.seq_exprs {
		if s != nil { s = nil }
	}
	if ctx.sources_value.kind != .Absent { query.release(h, ctx.sources_value) }
	if ctx.args_value.kind != .Absent { query.release(h, ctx.args_value) }
	if ctx.check_default_target.kind != .Absent { query.release(h, ctx.check_default_target) }
	if ctx.active_defs != nil {
		delete(ctx.active_defs)
	}
	ctx^ = {}
}

@(private)
ctx_set_slot :: #force_inline proc(ctx: ^Eval_Ctx, slot: int, v: query.Value) {
	if slot < 0 || slot >= len(ctx.slots) {
		query.release(ctx.h, v)
		return
	}
	if ctx.slots[slot].kind != .Absent {
		query.release(ctx.h, ctx.slots[slot])
	}
	ctx.slots[slot] = v
	ctx.seq_exprs[slot] = nil
}

@(private)
ctx_bind_slot_absent :: #force_inline proc(ctx: ^Eval_Ctx, slot: int) {
	if slot < 0 || slot >= len(ctx.slots) { return }
	if ctx.slots[slot].kind != .Absent {
		query.release(ctx.h, ctx.slots[slot])
		ctx.slots[slot] = query.ABSENT
	}
	ctx.seq_exprs[slot] = nil
}

@(private)
expr_is_seq_runtime :: proc(ctx: ^Eval_Ctx, e: ^Expr) -> bool {
	if e == nil { return false }
	if e.cat == .Sequence { return true }
	max_d := ctx.max_depth if ctx.max_depth > 0 else DEFAULT_MAX_DEPTH
	cur := e
	for _ in 0 ..< max_d {
		if cur == nil { return false }
		if cur.cat == .Sequence { return true }
		#partial switch cur.kind {
		case .Ident:
			return !cur.is_builtin && cur.slot >= 0 && cur.slot < len(ctx.seq_exprs) && ctx.seq_exprs[cur.slot] != nil
		case .Member, .Opt_Member, .Index, .Opt_Index, .Slice, .Opt_Slice, .Fact, .Attr:
			cur = cur.base
		case:
			return false
		}
	}
	return false
}

// Frees arguments evaluated for a call.
@(private)
release_args :: proc(h: ^query.Heap, args: []query.Value) {
	for a in args { query.release(h, a) }
}

// Evaluates a `let` binding for either a top-level declaration or a block clause.
@(private = "file")
eval_let_binding :: proc(
	ctx: ^Eval_Ctx,
	name: string,
	pattern: ^Pattern,
	expr: ^Expr,
	has_type: bool,
	type_expr: ^Type_Expr,
	offset: int,
	slot: int,
	fallback_label: string,
	emit_findings: bool,
) -> query.Status {
	is_destruct := pattern != nil && pattern.kind != .Bind
	if expr_is_seq_runtime(ctx, expr) {
		if is_destruct {
			return ctx_raise_at(ctx, offset, "cannot destructure a sequence in let")
		}
		if slot >= 0 && slot < len(ctx.seq_exprs) {
			ctx.seq_exprs[slot] = expr
			if slot < len(ctx.slots) && ctx.slots[slot].kind != .Absent {
				query.release(ctx.h, ctx.slots[slot])
				ctx.slots[slot] = query.ABSENT
			}
		}
		return .Ok
	}
	v, vst := eval_value_expr(ctx, expr)
	if vst != .Ok { return vst }
	if has_type {
		label := name if len(name) > 0 else fallback_label
		if tst := check_typed_value(ctx, v, type_expr, offset, label, emit_findings = emit_findings); tst != .Ok {
			query.release(ctx.h, v)
			return tst
		}
	}
	if is_destruct {
		mi: Mismatch_Info
		mi.steps.allocator = query.heap_allocator(ctx.h)
		defer delete(mi.steps)
		ok, mst := match_pattern(ctx, pattern, v, 0, true, mismatch = &mi)
		if mst != .Ok {
			query.release(ctx.h, v)
			return mst
		}
		if !ok {
			reason := format_mismatch_info(query.heap_allocator(ctx.h), &mi)
			query.release(ctx.h, v)
			defer if len(reason) > 0 { delete(reason, query.heap_allocator(ctx.h)) }
			if len(reason) > 0 {
				return ctx_raise_at(ctx, offset, "let pattern did not match value: ", reason)
			}
			return ctx_raise_at(ctx, offset, "let pattern did not match value")
		}
		query.release(ctx.h, v)
		return .Ok
	}
	ctx_set_slot(ctx, slot, v)
	return .Ok
}

// Evaluates a `let` clause inside a `for`, `group`, `check`, or residual block.
@(private)
eval_let_clause :: proc(ctx: ^Eval_Ctx, cl: ^Clause) -> query.Status {
	if cl == nil { return .Ok }
	prev_off := ctx.cur_offset
	ctx.cur_offset = cl.offset
	defer ctx.cur_offset = prev_off
	return eval_let_binding(ctx, cl.name, cl.pattern, cl.expr, cl.has_type, cl.type_expr, cl.offset, cl.slot, "let clause", emit_findings = ctx.check_findings != nil)
}

// ---------------------------------------------------------------------------
// Public run API
// ---------------------------------------------------------------------------

@(require_results)
eval :: proc(
	prog: ^Program,
	h: ^query.Heap,
	opts: Eval_Options,
	emit: Emit_Proc,
	user: rawptr,
) -> query.Status {
	if prog == nil || h == nil {
		return .Error
	}
	run: Run
	if !run_init(&run, prog, query.heap_allocator(h)) {
		_ = query.fail_memory(h)
		return .Error
	}
	defer run_destroy(&run)
	return eval_with_run(&run, h, opts, emit, user)
}

@(private)
ctx_prepare_run :: proc(ctx: ^Eval_Ctx, run: ^Run, h: ^query.Heap, opts: Eval_Options, check_findings: ^Findings_Collect = nil) -> query.Status {
	if st := ctx_init_run(ctx, run, h, opts); st != .Ok { return st }
	ctx.check_findings = check_findings
	prog := run.prog
	if prog.input_type != nil {
		if st := check_typed_value(ctx, opts.input, prog.input_type, prog.input_type.offset, "input", emit_findings = check_findings != nil); st != .Ok {
			ctx_destroy(ctx)
			return st
		}
	}
	if len(prog.decls) > 0 {
		if st := eval_declarations(ctx); st != .Ok {
			ctx_destroy(ctx)
			return st
		}
	}
	return .Ok
}

@(require_results)
eval_with_run :: proc(
	run: ^Run,
	h: ^query.Heap,
	opts: Eval_Options,
	emit: Emit_Proc,
	user: rawptr,
) -> query.Status {
	if run == nil || run.prog == nil || h == nil {
		return .Error
	}
	prog := run.prog
	ctx: Eval_Ctx
	if st := ctx_prepare_run(&ctx, run, h, opts); st != .Ok {
		return st
	}
	defer ctx_destroy(&ctx)

	switch prog.body_kind {
	case .Expr:
		return eval_root_expr(&ctx, prog.body, emit, user)
	case .Update:
		return eval_update_block(&ctx, prog.update, emit, user)
	case .Check:
		return eval_check_body(&ctx, prog.check, emit, user)
	}
	return ctx_raise(&ctx, "unsupported program body")
}

@(private)
Top_Emit_Ctx :: struct {
	emit: Emit_Proc,
	user: rawptr,
}

@(private)
top_emit_sink :: proc(raw: rawptr, v: query.Value) -> (bool, query.Status) {
	te := (^Top_Emit_Ctx)(raw)
	if te.emit == nil { return true, .Ok }
	owned := query.retain(v)
	keep, st := te.emit(te.user, owned)
	if st != .Ok {
		return false, st
	}
	return keep, st
}

// Consumes `v` and emits it to `sink`, skipping `.Absent` and rejecting pattern values.
// Transfers ownership directly when `sink == top_emit_sink` to avoid redundant retain+release.
@(private)
emit_single_value :: proc(ctx: ^Eval_Ctx, v: query.Value, sink: Emit_Proc, user: rawptr, check_pattern := true) -> (bool, query.Status) {
	if v.kind == .Absent {
		return true, .Ok
	}
	if check_pattern {
		if is_pattern_marker(v) {
			query.release(ctx.h, v)
			return false, ctx_raise(ctx, "pattern values cannot be emitted")
		}
	}
	if sink == top_emit_sink {
		te := (^Top_Emit_Ctx)(user)
		if te.emit == nil {
			query.release(ctx.h, v)
			return true, .Ok
		}
		keep, st := te.emit(te.user, v)
		if st != .Ok { return false, st }
		return keep, .Ok
	}
	keep, st := sink(user, v)
	query.release(ctx.h, v)
	return keep, st
}

// Resolves linear node-index bounds `[start_at, end_at)` for a complete `.Node` array
// (including tabular CSV/TSV tables via `Tabular_Ext.first_row`), or `ok = false` otherwise.
@(private)
tape_array_bounds :: #force_inline proc "contextless" (v: query.Value) -> (d: ^query.Doc_Block, start_at, end_at: tape.Node_Index, ok: bool) #no_bounds_check {
	if v.kind != .Node { return nil, 0, 0, false }
	d = (^query.Doc_Block)(v.p)
	arr_at := tape.Node_Index(v.n)
	arr_node := d.doc.nodes[arr_at]
	if arr_node.kind != .Array || arr_node.spelling & tape.CONTAINER_PARTIAL != 0 {
		return nil, 0, 0, false
	}
	start_at = arr_at + 1
	end_at = arr_at + tape.Node_Index(arr_node.n)
	if d.doc.ext != nil {
		if tab_ext, is_tab := &d.doc.ext.format.(tape.Tabular_Ext); is_tab {
			for tbl in tab_ext.tables {
				if tbl.node == arr_at {
					start_at = tbl.first_row
					break
				}
			}
		}
	}
	return d, start_at, end_at, true
}

// Iterates elements of an array `v`, passing each non-absent element borrowed to `sink`.
// Uses direct slice access for `.Array`, linear node walk for complete `.Node` arrays (including
// tabular CSV/TSV), and cursor iteration for partial/overlay arrays.
@(private)
eval_array_items :: proc(ctx: ^Eval_Ctx, v: query.Value, sink: Emit_Proc, user: rawptr) -> (bool, query.Status) {
	if v.kind == .Array {
		for elem in query.items_of(v) {
			if st := ctx_step(ctx); st != .Ok { return false, st }
			if elem.kind == .Absent { continue }
			keep, sst := sink(user, elem)
			if sst != .Ok { return false, sst }
			if !keep { return false, .Ok }
		}
		return true, .Ok
	}
	h := ctx.h
	if d, start_at, end_at, ok := tape_array_bounds(v); ok {
		nodes := raw_data(d.doc.nodes)
		for at := start_at; at < end_at; {
			if st := ctx_step(ctx); st != .Ok { return false, st }
			elem_node := nodes[at]
			next_at := at + (tape.Node_Index(elem_node.n) if elem_node.kind > .Plain else 1)
			keep: bool
			sst: query.Status
			if elem_node.kind >= .Array {
				// Container node: `v` keeps `d` alive for the loop; `held = true` ensures any retain bumps `d.rc`.
				elem := query.Value{p = d, n = u32(at), kind = .Node, held = true}
				keep, sst = sink(user, elem)
			} else {
				elem, est := query.node_at(h, d, at)
				if est != .Ok { return false, est }
				if elem.kind != .Absent {
					keep, sst = sink(user, elem)
				} else {
					keep, sst = true, .Ok
				}
				query.release(h, elem)
			}
			if sst != .Ok { return false, sst }
			if !keep { return false, .Ok }
			at = next_at
		}
		return true, .Ok
	}
	c, cst := query.cursor_open(h, v)
	if cst != .Ok { return false, cst }
	defer query.cursor_close(&c)
	for {
		if st := ctx_step(ctx); st != .Ok { return false, st }
		k, elem, more, nst := query.cursor_next(h, &c)
		query.release(h, k)
		if nst != .Ok {
			query.release(h, elem)
			return false, nst
		}
		if !more {
			query.release(h, elem)
			break
		}
		if elem.kind == .Absent {
			query.release(h, elem)
			continue
		}
		keep, sst := sink(user, elem)
		query.release(h, elem)
		if sst != .Ok { return false, sst }
		if !keep { return false, .Ok }
	}
	return true, .Ok
}

@(private)
eval_root_expr :: proc(ctx: ^Eval_Ctx, e: ^Expr, emit: Emit_Proc, user: rawptr) -> query.Status {
	if e == nil { return .Ok }
	if expr_is_seq_runtime(ctx, e) ||
	   (e.kind == .For && e.for_block != nil && e.for_block.cat == .Sequence) ||
	   (e.kind == .Group && e.group_block != nil && e.group_block.cat == .Sequence) {
		te := Top_Emit_Ctx{emit = emit, user = user}
		_, st := eval_seq_expr(ctx, e, top_emit_sink, &te)
		return st
	}
	v, st := eval_value_expr(ctx, e)
	if st != .Ok { return st }
	te := Top_Emit_Ctx{emit = emit, user = user}
	_, est := emit_single_value(ctx, v, top_emit_sink, &te)
	return est
}

// ---------------------------------------------------------------------------
// Declarations
// ---------------------------------------------------------------------------

@(private)
eval_declarations :: proc(ctx: ^Eval_Ctx) -> query.Status {
	prev_off := ctx.cur_offset
	prev_fid := ctx.cur_file_id
	defer {
		ctx.cur_offset = prev_off
		ctx.cur_file_id = prev_fid
	}
	for &decl in ctx.prog.decls {
		ctx.cur_offset = decl.offset
		ctx.cur_file_id = decl.span.file_id
		#partial switch decl.kind {
		case .Shape, .Input, .Def, .Include:
			continue
		case .Let:
			is_destruct := decl.pattern != nil && decl.pattern.kind != .Bind
			if !is_destruct && (decl.slot < 0 || decl.slot >= len(ctx.slots)) { continue }
			if st := eval_let_binding(ctx, decl.name, decl.pattern, decl.expr, decl.has_type, decl.type_expr, decl.offset, decl.slot, "let", emit_findings = ctx.check_findings != nil); st != .Ok {
				return st
			}
		case .Source:
			val := query.ABSENT
			found := false
			src_file := ""
			if sf, sfok := ctx.opts.source_files[decl.name]; sfok && len(sf) > 0 {
				src_file = sf
			}
			if sv, sok := ctx.opts.sources[decl.name]; sok {
				val = query.retain(sv)
				found = true
			} else if decl.source_spec.kind == .Text {
				if sv2, sok2 := ctx.opts.sources[decl.source_spec.text]; sok2 {
					val = query.retain(sv2)
					found = true
					if src_file == "" {
						if sf2, sfok2 := ctx.opts.source_files[decl.source_spec.text]; sfok2 && len(sf2) > 0 {
							src_file = sf2
						}
					}
				}
			} else if decl.source_spec.kind == .Call && len(decl.source_spec.args) >= 1 {
				if lit, lok := sq_static_literal_value(decl.source_spec.args[0]); lok && lit.kind == .String {
					lit_s := query.text_of(lit)
					if sv2, sok2 := ctx.opts.sources[lit_s]; sok2 {
						val = query.retain(sv2)
						found = true
						if src_file == "" {
							if sf2, sfok2 := ctx.opts.source_files[lit_s]; sfok2 && len(sf2) > 0 {
								src_file = sf2
							}
						}
					}
				}
			}
			if !found && ctx.opts.store_join != nil && ctx.opts.store_join.load_table != nil {
				if lv, lfound, lst := ctx_load_store_source(ctx, decl.name); lst != .Ok {
					return lst
				} else if lfound {
					val, found = lv, true
				} else if decl.source_spec.kind == .Text && len(decl.source_spec.text) > 0 {
					if lv2, lf2, lst2 := ctx_load_store_source(ctx, decl.source_spec.text); lst2 != .Ok {
						return lst2
					} else if lf2 {
						val, found = lv2, true
					}
				} else if decl.source_spec.kind == .Call && len(decl.source_spec.args) >= 1 {
					if lit, lok := sq_static_literal_value(decl.source_spec.args[0]); lok && lit.kind == .String {
						if lv2, lf2, lst2 := ctx_load_store_source(ctx, query.text_of(lit)); lst2 != .Ok {
							return lst2
						} else if lf2 {
							val, found = lv2, true
						}
					}
				}
			}
			if !found {
				return ctx_raise_at(ctx, decl.offset, "source '", decl.name, "' was not provided by the host")
			}
			explicit_src_file := src_file
			if src_file == "" {
				if decl.source_spec.kind == .Text && len(decl.source_spec.text) > 0 {
					src_file = decl.source_spec.text
					explicit_src_file = src_file
				} else if decl.source_spec.kind == .Call && len(decl.source_spec.args) >= 1 {
					if lit, lok := sq_static_literal_value(decl.source_spec.args[0]); lok && lit.kind == .String && len(query.text_of(lit)) > 0 {
						src_file = query.text_of(lit)
						explicit_src_file = src_file
					}
				}
				if src_file == "" { src_file = decl.name }
			}
			if decl.has_type {
				alloc := query.heap_allocator(ctx.h)
				var_label_buf: [256]u8
				src_label := fmt.bprintf(var_label_buf[:], "source '%s'", decl.name)
				owned_label := ""
				if ctx.check_findings == nil && len(explicit_src_file) > 0 && explicit_src_file != decl.name {
					if lbl, lerr := strings.concatenate({"source '", decl.name, "' (", explicit_src_file, ")"}, alloc); lerr == nil {
						owned_label = lbl
						src_label = lbl
					}
				}
				prev_sf := ctx.cur_source_file
				ctx.cur_source_file = src_file
				tst := check_typed_value(ctx, val, decl.type_expr, decl.offset, src_label, emit_findings = ctx.check_findings != nil)
				ctx.cur_source_file = prev_sf
				if len(owned_label) > 0 { delete(owned_label, alloc) }
				if tst != .Ok {
					query.release(ctx.h, val)
					return tst
				}
			}
			ctx_set_slot(ctx, decl.slot, val)
		}
	}
	return .Ok
}

// ---------------------------------------------------------------------------
// Expression evaluation
// ---------------------------------------------------------------------------

// Returns the borrowed value of a non-sequence slot or `input` identifier without retaining.
@(private)
eval_borrowed_ident :: #force_inline proc "contextless" (ctx: ^Eval_Ctx, e: ^Expr) -> (query.Value, bool) #no_bounds_check {
	if e == nil || e.kind != .Ident { return query.ABSENT, false }
	if e.is_builtin {
		if e.host == .Input { return ctx.opts.input, true }
		return query.ABSENT, false
	}
	if e.slot >= 0 && e.slot < len(ctx.slots) && ctx.seq_exprs[e.slot] == nil {
		return ctx.slots[e.slot], true
	}
	return query.ABSENT, false
}

@(private)
eval_value_expr :: proc(ctx: ^Eval_Ctx, e: ^Expr) -> (res_val: query.Value, res_status: query.Status) #no_bounds_check {
	if e == nil { return query.ABSENT, .Ok }
	if st := ctx_step(ctx); st != .Ok { return query.ABSENT, st }
	// Fast path for infallible leaf expressions and direct local-slot member reads:
	// skip depth tracking, cur_offset save/restore, and error-wrapping defers.
	#partial switch e.kind {
	case .Absent:
		return query.ABSENT, .Ok
	case .Null:
		return query.NULL, .Ok
	case .Bool:
		return query.bool_value(e.bool_val), .Ok
	case .Int:
		return query.int_value(e.int_val), .Ok
	case .Float:
		return query.double_value(e.float_val), .Ok
	case .String:
		return query.text_borrowed(e.text), .Ok
	case .Ident:
		if e.is_builtin {
			#partial switch e.host {
			case .Input:  return query.retain(ctx.opts.input), .Ok
			case .Inputs: return query.retain(ctx.opts.inputs), .Ok
			case .Args:
				if ctx.args_value.kind != .Absent { return query.retain(ctx.args_value), .Ok }
			case .Sources:
				if ctx.sources_value.kind != .Absent { return query.retain(ctx.sources_value), .Ok }
			}
		} else if e.slot >= 0 && e.slot < len(ctx.slots) && ctx.seq_exprs[e.slot] == nil {
			return query.retain(ctx.slots[e.slot]), .Ok
		}
	case .Member, .Opt_Member:
		if base, ok := eval_borrowed_ident(ctx, e.base); ok {
			if base.kind == .Absent || base.kind == .Null {
				return query.ABSENT, .Ok
			}
			if (base.kind == .Node && (^query.Doc_Block)(base.p).doc.nodes[base.n].kind == .Object) || base.kind == .Object {
				mv, mst := query.member(ctx.h, base, e.name)
				if mst != .Ok {
					_ = ctx_wrap_query_err(ctx, e.offset)
				}
				return mv, mst
			}
		}
	}
	if st := ctx_enter(ctx); st != .Ok { return query.ABSENT, st }
	defer ctx.depth -= 1
	prev_off := ctx.cur_offset
	prev_fid := ctx.cur_file_id
	ctx.cur_offset = e.offset
	ctx.cur_file_id = e.span.file_id
	defer {
		if res_status != .Ok {
			_ = ctx_wrap_query_err(ctx, e.offset)
		}
		ctx.cur_offset = prev_off
		ctx.cur_file_id = prev_fid
	}

	#partial switch e.kind {
	case .Interp:
		return eval_interp_value(ctx, e)
	case .Pattern_Literal:
		return eval_pattern_literal_value(ctx, e)
	case .Array:
		return eval_array_literal(ctx, e)
	case .Object:
		return eval_object_literal(ctx, e)
	case .Ident:
		return eval_ident_value(ctx, e)
	case .Call:
		return eval_call_value(ctx, e)
	case .Member, .Opt_Member:
		if base, ok := eval_borrowed_ident(ctx, e.base); ok {
			if val_is_absent(base) || val_is_null(base) {
				return query.ABSENT, .Ok
			}
			if query.type_of(base) != .Object {
				if e.kind == .Opt_Member { return query.ABSENT, .Ok }
				return query.ABSENT, ctx_raise(ctx, "cannot access member '", e.name, "' of ", type_name_of(ctx, base))
			}
			return query.member(ctx.h, base, e.name)
		}
		return eval_access_value(ctx, e)
	case .Fact, .Attr, .Index, .Opt_Index, .Slice, .Opt_Slice:
		return eval_access_value(ctx, e)
	case .Projection:
		return query.ABSENT, ctx_raise(ctx, "element projection is a sequence, not a value")
	case .Unary:
		return eval_unary(ctx, e)
	case .Binary:
		return eval_binary(ctx, e)
	case .With:
		return eval_with(ctx, e)
	case .If:
		return eval_if(ctx, e)
	case .Match:
		return eval_match_value(ctx, e)
	case .For, .Group:
		return query.ABSENT, ctx_raise(ctx, "sequence used where a single value is required")
	}
	return query.ABSENT, ctx_raise(ctx, "unsupported expression")
}

@(private)
eval_seq_expr :: proc(ctx: ^Eval_Ctx, e: ^Expr, sink: Emit_Proc, user: rawptr) -> (res_keep: bool, res_status: query.Status) {
	if e == nil { return true, .Ok }
	if st := ctx_enter(ctx); st != .Ok { return false, st }
	defer ctx.depth -= 1
	if st := ctx_step(ctx); st != .Ok { return false, st }
	prev_off := ctx.cur_offset
	prev_fid := ctx.cur_file_id
	ctx.cur_offset = e.offset
	ctx.cur_file_id = e.span.file_id
	defer {
		if res_status != .Ok {
			_ = ctx_wrap_query_err(ctx, e.offset)
		}
		ctx.cur_offset = prev_off
		ctx.cur_file_id = prev_fid
	}

	#partial switch e.kind {
	case .For:
		if e.for_block == nil { return true, .Ok }
		return eval_for_stream(ctx, e.for_block, sink, user)
	case .Group:
		if e.group_block == nil { return true, .Ok }
		return eval_group_stream(ctx, e.group_block, sink, user)
	case .Projection:
		return eval_projection_seq(ctx, e, sink, user)
	case .Ident:
		if e.is_builtin && e.host == .Inputs {
			inputs := ctx.opts.inputs
			if inputs.kind == .Absent || query.type_of(inputs) == .Null {
				return true, .Ok
			}
			if query.type_of(inputs) != .Array {
				return false, ctx_raise(ctx, "inputs is not a sequence")
			}
			return eval_array_items(ctx, inputs, sink, user)
		}
		if !e.is_builtin && e.slot >= 0 && e.slot < len(ctx.seq_exprs) {
			if seq_e := ctx.seq_exprs[e.slot]; seq_e != nil {
				return eval_seq_expr(ctx, seq_e, sink, user)
			}
			// A group's materialized `rows` binding is statically a Sequence stored as an array.
			if e.slot < len(ctx.slots) && query.type_of(ctx.slots[e.slot]) == .Array {
				return eval_array_items(ctx, ctx.slots[e.slot], sink, user)
			}
			return false, ctx_raise(ctx, "binding is not a sequence")
		}
		return false, ctx_raise(ctx, "expression is not a sequence")
	case .Call:
		return eval_seq_call(ctx, e, sink, user)
	case .Member, .Opt_Member, .Fact, .Attr, .Index, .Opt_Index, .Slice, .Opt_Slice:
		if e.cat == .Sequence || expr_is_seq_runtime(ctx, e.base) {
			return eval_postfix_on_sequence(ctx, e, sink, user)
		}
		v, st := eval_value_expr(ctx, e)
		if st != .Ok { return false, st }
		return emit_single_value(ctx, v, sink, user, check_pattern = false)
	case .Array, .Object, .Interp, .If, .Match, .Binary, .Unary, .With, .String, .Int, .Float, .Bool, .Null, .Absent, .Pattern_Literal:
		v, st := eval_value_expr(ctx, e)
		if st != .Ok { return false, st }
		return emit_single_value(ctx, v, sink, user)
	}
	return false, ctx_raise(ctx, "expression is not a sequence")
}

// Evaluates an array/sequence source expression, passing each element borrowed to `sink`.
@(private)
eval_source_seq :: proc(ctx: ^Eval_Ctx, e: ^Expr, sink: Emit_Proc, user: rawptr) -> (bool, query.Status) {
	if e == nil { return true, .Ok }
	if expr_is_seq_runtime(ctx, e) {
		return eval_seq_expr(ctx, e, sink, user)
	}
	// Single-item non-spread, non-sequence array literal `[expr]` (e.g. `for r in [input]`):
	// avoid allocating a 1-element array while preserving `eval_array_literal` checks.
	if e.kind == .Array && len(e.items) == 1 && !e.items[0].spread && !expr_is_seq_runtime(ctx, e.items[0].expr) {
		if step_st := ctx_step(ctx); step_st != .Ok { return false, step_st }
		elem, est := eval_value_expr(ctx, e.items[0].expr)
		if est != .Ok { return false, est }
		if elem.kind == .Absent {
			query.release(ctx.h, elem)
			return false, ctx_raise(ctx, "array literal cannot contain absent")
		}
		if is_pattern_marker(elem) {
			query.release(ctx.h, elem)
			return false, ctx_raise(ctx, "array literal cannot contain a pattern value")
		}
		keep, sst := sink(user, elem)
		query.release(ctx.h, elem)
		return keep, sst
	}
	v, st := eval_value_expr(ctx, e)
	if st != .Ok { return false, st }
	defer query.release(ctx.h, v)
	if v.kind == .Absent || query.type_of(v) == .Null {
		return true, .Ok
	}
	if query.type_of(v) != .Array {
		return false, ctx_raise(ctx, "cannot iterate value: expected an array or sequence")
	}
	return eval_array_items(ctx, v, sink, user)
}

@(private)
Collect_Seq_Ctx :: struct {
	ctx:   ^Eval_Ctx,
	array: query.Value,
}

@(private)
collect_seq_sink :: proc(raw: rawptr, v: query.Value) -> (bool, query.Status) {
	cs := (^Collect_Seq_Ctx)(raw)
	if st := query.append_owned(cs.ctx.h, &cs.array, query.retain(v)); st != .Ok {
		return false, st
	}
	return true, .Ok
}

@(private)
collect_seq_value :: proc(ctx: ^Eval_Ctx, e: ^Expr) -> (query.Value, query.Status) {
	arr, st := query.make_array(ctx.h, 0)
	if st != .Ok { return query.NULL, st }
	cs := Collect_Seq_Ctx{ctx = ctx, array = arr}
	_, sst := eval_seq_expr(ctx, e, collect_seq_sink, &cs)
	if sst != .Ok {
		query.release(ctx.h, cs.array)
		return query.NULL, sst
	}
	return cs.array, .Ok
}

@(private)
eval_ident_value :: proc(ctx: ^Eval_Ctx, e: ^Expr) -> (query.Value, query.Status) {
	if e.is_builtin {
		#partial switch e.host {
		case .Input:
			return query.retain(ctx.opts.input), .Ok
		case .Inputs:
			return query.retain(ctx.opts.inputs), .Ok
		case .Args:
			if ctx.args_value.kind == .Absent {
				return run_empty_object(ctx.run, ctx.h, true)
			}
			return query.retain(ctx.args_value), .Ok
		case .Sources:
			if ctx.sources_value.kind == .Absent {
				if ctx.opts.store_join != nil && ctx.opts.store_join.load_table != nil {
					return ctx_load_all_store_sources(ctx)
				}
				return run_empty_object(ctx.run, ctx.h, false)
			}
			return query.retain(ctx.sources_value), .Ok
		}
	}
	if e.slot < 0 || e.slot >= len(ctx.slots) {
		return query.ABSENT, ctx_raise(ctx, "unknown binding '", e.name, "'")
	}
	if ctx.seq_exprs[e.slot] != nil {
		return query.ABSENT, ctx_raise(ctx, "sequence binding '", e.name, "' used as a single value")
	}
	return query.retain(ctx.slots[e.slot]), .Ok
}

@(private)
eval_call_value :: proc(ctx: ^Eval_Ctx, e: ^Expr) -> (query.Value, query.Status) {
	if e.map_arg_idx >= 0 {
		return query.ABSENT, ctx_raise_at(ctx, e.offset, "sequence used where a single value is required")
	}
	if e.call_is_builtin {
		return eval_builtin_call(ctx, e)
	}
	v, _, st := eval_def_call(ctx, e, nil, nil, false)
	return v, st
}

@(private = "file")
scratch_slice :: proc(count: int, stack: []$T, alloc: runtime.Allocator) -> (out, heap: []T, ok: bool) {
	if count <= len(stack) { return stack[:count], nil, true }
	arr, err := make([]T, count, alloc)
	if err != nil { return nil, nil, false }
	return arr, arr, true
}

@(private)
eval_def_args :: proc(
	ctx: ^Eval_Ctx,
	decl: ^Decl,
	call: ^Expr,
	old_vals: []query.Value,
	old_seqs: []^Expr,
	bound: ^int,
	override_idx := -1,
	override_val := query.ABSENT,
) -> query.Status {
	count := len(old_vals)
	if count == 0 { return .Ok }
	alloc := query.heap_allocator(ctx.h)
	new_vals_stack: [32]query.Value
	new_seqs_stack: [32]^Expr
	new_vals, new_vals_heap, vok := scratch_slice(count, new_vals_stack[:], alloc)
	if !vok { return query.fail_memory(ctx.h) }
	defer if new_vals_heap != nil { delete(new_vals_heap, alloc) }
	new_seqs, new_seqs_heap, sok := scratch_slice(count, new_seqs_stack[:], alloc)
	if !sok { return query.fail_memory(ctx.h) }
	defer if new_seqs_heap != nil { delete(new_seqs_heap, alloc) }
	// Phase 1: evaluate every call argument in the caller's environment before mutating any param slot.
	for i in 0 ..< count {
		arg := call.args[i]
		slot := decl.param_slots[i] if i < len(decl.param_slots) else -1
		if slot < 0 || slot >= len(ctx.slots) { continue }
		param := decl.params[i]
		val: query.Value
		if i == override_idx {
			val = query.retain(override_val)
		} else {
			if param.is_seq && expr_is_seq_runtime(ctx, arg) {
				seq_e := arg
				if arg.kind == .Ident && !arg.is_builtin && arg.slot >= 0 && arg.slot < len(ctx.seq_exprs) && ctx.seq_exprs[arg.slot] != nil {
					seq_e = ctx.seq_exprs[arg.slot]
				}
				new_seqs[i] = seq_e
				continue
			}
			vst: query.Status
			if val, vst = eval_value_expr(ctx, arg); vst != .Ok {
				for k in 0 ..< i { query.release(ctx.h, new_vals[k]) }
				return vst
			}
		}
		// A `seq` parameter given a value takes an array's elements; the slot keeps the array.
		st: query.Status
		if param.is_seq && query.type_of(val) != .Array {
			st = ctx_raise_at(ctx, arg.offset, "single value passed to sequence ", param.label, " (got ", type_name_of(ctx, val), ")")
		} else if param.type_expr != nil {
			st = check_typed_value(ctx, val, param.type_expr, arg.offset, param.label, emit_findings = ctx.check_findings != nil)
		}
		if st != .Ok {
			query.release(ctx.h, val)
			for k in 0 ..< i { query.release(ctx.h, new_vals[k]) }
			return st
		}
		new_vals[i] = val
	}
	// Phase 2: save previous bindings and install all evaluated parameters together.
	for i in 0 ..< count {
		slot := decl.param_slots[i] if i < len(decl.param_slots) else -1
		if slot >= 0 && slot < len(ctx.slots) {
			old_vals[i] = ctx.slots[slot]
			old_seqs[i] = ctx.seq_exprs[slot]
			ctx.slots[slot] = new_vals[i]
			ctx.seq_exprs[slot] = new_seqs[i]
		}
		bound^ = i + 1
	}
	return .Ok
}

@(private)
restore_def_args :: proc(ctx: ^Eval_Ctx, decl: ^Decl, old_vals: []query.Value, old_seqs: []^Expr, bound: int) {
	for i in 0 ..< bound {
		slot := decl.param_slots[i] if i < len(decl.param_slots) else -1
		if slot < 0 || slot >= len(ctx.slots) { continue }
		query.release(ctx.h, ctx.slots[slot])
		ctx.slots[slot] = old_vals[i]
		ctx.seq_exprs[slot] = old_seqs[i]
	}
}

@(private)
Ctx_Slots_Frame :: struct {
	slots: []query.Value,
	seqs:  []^Expr,
}

@(private)
ctx_frame_save :: proc(ctx: ^Eval_Ctx, frame: ^Ctx_Slots_Frame, save_seqs := true) -> query.Status {
	alloc := query.heap_allocator(ctx.h)
	frame^ = {}
	if len(ctx.slots) > 0 {
		slots, serr := make([]query.Value, len(ctx.slots), alloc)
		if serr != nil { return query.fail_memory(ctx.h) }
		frame.slots = slots
		for v, i in ctx.slots {
			frame.slots[i] = query.retain(v)
		}
	}
	if len(ctx.seq_exprs) > 0 {
		need_seqs := save_seqs
		if !need_seqs {
			for s in ctx.seq_exprs {
				if s != nil { need_seqs = true; break }
			}
		}
		if need_seqs {
			seqs, qerr := make([]^Expr, len(ctx.seq_exprs), alloc)
			if qerr != nil {
				ctx_frame_destroy(ctx, frame)
				return query.fail_memory(ctx.h)
			}
			frame.seqs = seqs
			copy(frame.seqs, ctx.seq_exprs)
		}
	}
	return .Ok
}

@(private)
ctx_frame_restore :: proc(ctx: ^Eval_Ctx, frame: ^Ctx_Slots_Frame) {
	for i in 0 ..< len(ctx.slots) {
		query.release(ctx.h, ctx.slots[i])
		if i < len(frame.slots) {
			ctx.slots[i] = frame.slots[i]
			frame.slots[i] = query.ABSENT
		} else {
			ctx.slots[i] = query.ABSENT
		}
	}
	for i in 0 ..< len(ctx.seq_exprs) {
		ctx.seq_exprs[i] = frame.seqs[i] if i < len(frame.seqs) else nil
	}
}

@(private)
ctx_frame_destroy :: proc(ctx: ^Eval_Ctx, frame: ^Ctx_Slots_Frame) {
	alloc := query.heap_allocator(ctx.h)
	for &v in frame.slots {
		if v.kind != .Absent {
			query.release(ctx.h, v)
			v = query.ABSENT
		}
	}
	if frame.slots != nil { delete(frame.slots, alloc) }
	if frame.seqs != nil { delete(frame.seqs, alloc) }
	frame^ = {}
}

@(private)
def_is_active :: proc(ctx: ^Eval_Ctx, def_index: int) -> bool {
	for d in ctx.active_defs {
		if d == def_index { return true }
	}
	return false
}

@(private)
def_push_active :: proc(ctx: ^Eval_Ctx, def_index: int) -> query.Status {
	ctx.active_defs.allocator = query.heap_allocator(ctx.h)
	if _, err := append(&ctx.active_defs, def_index); err != nil {
		return query.fail_memory(ctx.h)
	}
	return .Ok
}

@(private)
def_pop_active :: proc(ctx: ^Eval_Ctx) {
	if len(ctx.active_defs) > 0 { _ = pop(&ctx.active_defs) }
}

@(private = "file")
Def_Sink_Swap :: struct {
	ctx:   ^Eval_Ctx,
	frame: ^Ctx_Slots_Frame,
	sink:  Emit_Proc,
	user:  rawptr,
}

@(private = "file")
ctx_frame_swap :: proc(ctx: ^Eval_Ctx, frame: ^Ctx_Slots_Frame) {
	n_slots := min(len(ctx.slots), len(frame.slots))
	for i in 0 ..< n_slots {
		ctx.slots[i], frame.slots[i] = frame.slots[i], ctx.slots[i]
	}
	n_seqs := min(len(ctx.seq_exprs), len(frame.seqs))
	for i in 0 ..< n_seqs {
		ctx.seq_exprs[i], frame.seqs[i] = frame.seqs[i], ctx.seq_exprs[i]
	}
}

@(private = "file")
def_sink_swap_cb :: proc(raw: rawptr, v: query.Value) -> (bool, query.Status) {
	sw := (^Def_Sink_Swap)(raw)
	ctx_frame_swap(sw.ctx, sw.frame)
	keep, st := sw.sink(sw.user, v)
	ctx_frame_swap(sw.ctx, sw.frame)
	return keep, st
}

@(private)
eval_def_call :: proc(
	ctx: ^Eval_Ctx,
	e: ^Expr,
	sink: Emit_Proc,
	user: rawptr,
	stream: bool,
	override_idx := -1,
	override_val := query.ABSENT,
) -> (val: query.Value, keep: bool, status: query.Status) {
	decl := sq_find_def_decl(ctx.prog, e.call_def)
	if decl == nil {
		return query.ABSENT, false, ctx_raise(ctx, "unknown function '", e.call_name, "'")
	}
	var_frame: Ctx_Slots_Frame
	reentrant := def_is_active(ctx, decl.def_index)
	if reentrant {
		if st := ctx_frame_save(ctx, &var_frame); st != .Ok { return query.ABSENT, false, st }
	}
	defer if reentrant {
		ctx_frame_restore(ctx, &var_frame)
		ctx_frame_destroy(ctx, &var_frame)
	}
	if st := def_push_active(ctx, decl.def_index); st != .Ok { return query.ABSENT, false, st }
	defer def_pop_active(ctx)
	count := min(len(decl.params), len(e.args))
	alloc := query.heap_allocator(ctx.h)
	old_vals_stack: [32]query.Value
	old_seqs_stack: [32]^Expr
	old_vals, old_vals_heap, vok := scratch_slice(count, old_vals_stack[:], alloc)
	if !vok { return query.ABSENT, false, query.fail_memory(ctx.h) }
	defer if old_vals_heap != nil { delete(old_vals_heap, alloc) }
	old_seqs, old_seqs_heap, sok := scratch_slice(count, old_seqs_stack[:], alloc)
	if !sok { return query.ABSENT, false, query.fail_memory(ctx.h) }
	defer if old_seqs_heap != nil { delete(old_seqs_heap, alloc) }
	bound := 0
	if st := eval_def_args(ctx, decl, e, old_vals, old_seqs, &bound, override_idx, override_val); st != .Ok {
		restore_def_args(ctx, decl, old_vals, old_seqs, bound)
		return query.ABSENT, false, st
	}
	if expr_is_seq_runtime(ctx, decl.expr) {
		if !stream {
			restore_def_args(ctx, decl, old_vals, old_seqs, bound)
			return query.ABSENT, false, ctx_raise(ctx, "sequence function '", e.call_name, "' used as a value")
		}
		k: bool
		st: query.Status
		if reentrant && sink != nil {
			sw := Def_Sink_Swap{ctx = ctx, frame = &var_frame, sink = sink, user = user}
			k, st = eval_seq_expr(ctx, decl.expr, def_sink_swap_cb, &sw)
		} else {
			k, st = eval_seq_expr(ctx, decl.expr, sink, user)
		}
		restore_def_args(ctx, decl, old_vals, old_seqs, bound)
		return query.ABSENT, k, st
	}
	v, st := eval_value_expr(ctx, decl.expr)
	restore_def_args(ctx, decl, old_vals, old_seqs, bound)
	if st == .Ok && decl.has_type && decl.type_expr != nil {
		var_buf: [128]u8
		lbl := fmt.bprintf(var_buf[:], "return value of '%s'", decl.name)
		if tst := check_typed_value(ctx, v, decl.type_expr, decl.offset, lbl, emit_findings = ctx.check_findings != nil); tst != .Ok {
			query.release(ctx.h, v)
			return query.ABSENT, false, tst
		}
	}
	if !stream {
		return v, true, st
	}
	if st != .Ok { return query.ABSENT, false, st }
	if reentrant && sink != nil {
		sw := Def_Sink_Swap{ctx = ctx, frame = &var_frame, sink = sink, user = user}
		k, sst := emit_single_value(ctx, v, def_sink_swap_cb, &sw)
		return query.ABSENT, k, sst
	}
	k, sst := emit_single_value(ctx, v, sink, user)
	return query.ABSENT, k, sst
}

@(private = "file")
Call_Map_Ctx :: struct {
	ctx:  ^Eval_Ctx,
	e:    ^Expr,
	sink: Emit_Proc,
	user: rawptr,
}

@(private = "file")
call_map_cb :: proc(raw: rawptr, elem: query.Value) -> (bool, query.Status) {
	cm := (^Call_Map_Ctx)(raw)
	ctx := cm.ctx
	e := cm.e
	map_idx := e.map_arg_idx
	if st := ctx_step(ctx); st != .Ok { return false, st }
	if !e.call_is_builtin {
		_, keep, st := eval_def_call(ctx, e, cm.sink, cm.user, true, override_idx = map_idx, override_val = elem)
		return keep, st
	}
	#partial switch e.call_builtin {
	case .Raw:
		res, st := raw_builtin(ctx, elem)
		if st != .Ok { return false, st }
		return emit_single_value(ctx, res, cm.sink, cm.user)
	case .Search:
		return eval_search_sequence(ctx, e, cm.sink, cm.user, override_idx = map_idx, override_val = elem)
	case .Css, .Xpath, .Jsonpath:
		return false, ctx_raise(ctx, "selector builtin is not available without a host selector provider")
	}
	n := len(e.args)
	args_stack: [8]query.Value
	alloc := query.heap_allocator(ctx.h)
	args, args_heap, aok := scratch_slice(n, args_stack[:], alloc)
	if !aok { return false, query.fail_memory(ctx.h) }
	defer if args_heap != nil { delete(args_heap, alloc) }
	if st := eval_builtin_args_with_override(ctx, e, args, map_idx, elem); st != .Ok {
		return false, st
	}
	res, st := builtin_dispatch(ctx, e.call_builtin, args)
	release_args(ctx.h, args)
	if st != .Ok { return false, st }
	return emit_single_value(ctx, res, cm.sink, cm.user)
}

@(private)
eval_call_map_seq :: proc(ctx: ^Eval_Ctx, e: ^Expr, sink: Emit_Proc, user: rawptr) -> (bool, query.Status) {
	if e.map_arg_idx < 0 || e.map_arg_idx >= len(e.args) { return true, .Ok }
	cm := Call_Map_Ctx{ctx = ctx, e = e, sink = sink, user = user}
	return eval_seq_expr(ctx, e.args[e.map_arg_idx], call_map_cb, &cm)
}

@(private)
eval_seq_call :: proc(ctx: ^Eval_Ctx, e: ^Expr, sink: Emit_Proc, user: rawptr) -> (bool, query.Status) {
	if e.map_arg_idx >= 0 {
		return eval_call_map_seq(ctx, e, sink, user)
	}
	if !e.call_is_builtin {
		_, keep, st := eval_def_call(ctx, e, sink, user, true)
		return keep, st
	}
	if st := ctx_step(ctx); st != .Ok { return false, st }
	#partial switch e.call_builtin {
	case .Zip, .Search, .Css, .Xpath, .Jsonpath:
		return eval_seq_builtin_call(ctx, e, sink, user)
	case:
		v, st := eval_builtin_call(ctx, e)
		if st != .Ok { return false, st }
		return emit_single_value(ctx, v, sink, user)
	}
}

// Evaluates the arguments of a builtin call, substituting `override_val` at `override_idx` when
// auto-mapping over a sequence argument. Sequence arguments are collected as arrays when accepted.
@(private)
eval_builtin_args_with_override :: proc(
	ctx: ^Eval_Ctx,
	e: ^Expr,
	out: []query.Value,
	override_idx := -1,
	override_val := query.ABSENT,
) -> query.Status {
	meta := builtin_meta(e.call_builtin)
	for i := 0; i < len(e.args); i += 1 {
		if i == override_idx {
			out[i] = query.retain(override_val)
			continue
		}
		arg := e.args[i]
		if st := ctx_step(ctx); st != .Ok {
			for k in 0 ..< i { query.release(ctx.h, out[k]) }
			return st
		}
		accepts_seq := builtin_arg_accepts_seq(meta, i)
		if expr_is_seq_runtime(ctx, arg) {
			if !accepts_seq {
				for k in 0 ..< i { query.release(ctx.h, out[k]) }
				return ctx_raise(ctx, "sequence passed to a single-value argument of '", e.call_name, "'")
			}
			v, st := collect_seq_value(ctx, arg)
			if st != .Ok {
				for k in 0 ..< i { query.release(ctx.h, out[k]) }
				return st
			}
			out[i] = v
		} else {
			v, st := eval_value_expr(ctx, arg)
			if st != .Ok {
				for k in 0 ..< i { query.release(ctx.h, out[k]) }
				return st
			}
			if is_pattern_marker(v) {
				allowed := e.call_builtin == .Matches || e.call_builtin == .Parse || e.call_builtin == .Try_Parse || e.call_builtin == .Regex_Match || e.call_builtin == .Regex_Capture || e.call_builtin == .Regex_Replace || e.call_builtin == .Regex_Replace_All || e.call_builtin == .Type_Of
				if !allowed {
					query.release(ctx.h, v)
					for k in 0 ..< i { query.release(ctx.h, out[k]) }
					return ctx_raise(ctx, "pattern values cannot be used as values")
				}
			}
			out[i] = v
		}
	}
	return .Ok
}

@(private)
eval_builtin_args :: proc(ctx: ^Eval_Ctx, e: ^Expr, out: []query.Value) -> query.Status {
	return eval_builtin_args_with_override(ctx, e, out)
}

@(private)
Seq_Agg_Sink :: struct {
	ctx: ^Eval_Ctx,
	acc: Sq_Agg_State,
	op:  Agg_Op,
}

@(private)
seq_agg_sink :: proc(raw: rawptr, v: query.Value) -> (bool, query.Status) {
	sa := (^Seq_Agg_Sink)(raw)
	if ust := sq_agg_update(sa.ctx, &sa.acc, v); ust != .Ok {
		return false, ust
	}
	#partial switch sa.op {
	case .First:
		if sa.acc.has_value { return false, .Ok }
	case .Any:
		if sa.acc.any_true { return false, .Ok }
	case .All:
		if !sa.acc.all_true { return false, .Ok }
	}
	return true, .Ok
}

@(private)
eval_stream_aggregate :: proc(ctx: ^Eval_Ctx, e: ^Expr, op: Agg_Op) -> (query.Value, query.Status) {
	sa := Seq_Agg_Sink{ctx = ctx, op = op}
	sq_agg_init(&sa.acc, op)
	defer sq_agg_destroy(ctx.h, &sa.acc)
	_, st := eval_seq_expr(ctx, e.args[0], seq_agg_sink, &sa)
	if st != .Ok {
		return query.ABSENT, st
	}
	return sq_agg_value(ctx, &sa.acc)
}

@(private)
eval_builtin_call :: proc(ctx: ^Eval_Ctx, e: ^Expr) -> (query.Value, query.Status) {
	// Algebraic group aggregate interception.
	if ctx.alg_engine != nil && ctx.alg_group != nil {
		if val, handled, st := alg_try_intercept(ctx, e); handled {
			return val, st
		}
	}
	// Direct `raw(input)` handles host-provided raw source even when `input` is a scalar or null.
	if e.call_builtin == .Raw && len(e.args) == 1 && sq_is_input_ident(e.args[0]) {
		return raw_input_builtin(ctx)
	}
	// Stream single sequence arguments into aggregates without materializing them.
	if len(e.args) == 1 && expr_is_seq_runtime(ctx, e.args[0]) {
		if op, ok := alg_op_for_call(e.call_builtin); ok {
			return eval_stream_aggregate(ctx, e, op)
		}
	}
	n := len(e.args)
	args_stack: [8]query.Value
	alloc := query.heap_allocator(ctx.h)
	args, args_heap, aok := scratch_slice(n, args_stack[:], alloc)
	if !aok { return query.ABSENT, query.fail_memory(ctx.h) }
	defer if args_heap != nil { delete(args_heap, alloc) }
	if st := eval_builtin_args(ctx, e, args); st != .Ok {
		return query.ABSENT, st
	}
	res, st := builtin_dispatch(ctx, e.call_builtin, args)
	release_args(ctx.h, args)
	return res, st
}

// ---------------------------------------------------------------------------
// Type validation (input/let/source annotations)
// ---------------------------------------------------------------------------

@(private = "file")
MAX_TYPE_ERRORS :: 64

@(private = "file")
fill_finding_loc :: proc(ctx: ^Eval_Ctx, f: ^Check_Finding, target, root_v: query.Value, ce_at: u64 = tape.NO_BYTE) {
	if target.kind != .Absent && fill_loc_from_target(ctx, f, target) { return }
	if ce_at != tape.NO_BYTE {
		if doc, idx, _, dok := value_doc_and_index(root_v); dok {
			pl := tape.place_at(doc, idx, min(ce_at, u64(len(doc.src))))
			if pl.ok {
				f.has_loc, f.offset, f.line, f.col = true, int(pl.byte), int(pl.line), int(pl.col)
				if doc.format != nil && len(doc.format.name) > 0 { f.format = doc.format.name }
				if file := resolve_doc_file(ctx, doc); len(file) > 0 { f.file = file }
				return
			}
		}
	}
	if root_v.kind != .Absent { _ = fill_loc_from_target(ctx, f, root_v) }
}

@(private = "file")
report_type_failure :: proc(
	ctx: ^Eval_Ctx,
	f: ^Check_Finding,
	offset: int,
	label: string,
	emit_findings: bool,
	more_count := 0,
) -> query.Status {
	if emit_findings && ctx.check_findings != nil {
		ctx.check_had_type_err = true
		alloc := query.heap_allocator(ctx.h)
		out := f^
		prefixed := ""
		if label != "" && label != "input" {
			if pm, perr := strings.concatenate({label, ": ", f.message}, alloc); perr == nil {
				prefixed = pm
				out.message = pm
			}
		}
		defer if len(prefixed) > 0 { delete(prefixed, alloc) }
		if len(out.file) == 0 { out.file = ctx.cur_source_file }
		_, sst := findings_collect_sink(ctx.check_findings, &out)
		return sst
	}
	loc_buf: [64]u8
	loc_part := fmt.bprintf(loc_buf[:], " (line %d, col %d)", f.line, f.col) if (f.has_loc && f.line > 0) else ""
	more_buf: [32]u8
	more_part := fmt.bprintf(more_buf[:], " (+%d more)", more_count) if more_count > 0 else ""
	path_part := f.path if len(f.path) > 0 else "/"
	return ctx_raise_at(ctx, offset, label, " validation failed at ", path_part, loc_part, ": ", f.message, more_part)
}

@(private = "file")
report_scalar_mismatch :: proc(ctx: ^Eval_Ctx, v: query.Value, te: ^Type_Expr, offset: int, label: string, emit_findings: bool) -> query.Status {
	exp := "value"
	switch te.kind {
	case .Bool:     exp = "boolean"
	case .Int:      exp = "integer"
	case .Float:    exp = "float"
	case .Number:   exp = "number"
	case .String:   exp = "string"
	case .Bytes:    exp = "bytes"
	case .Date:     exp = "date"
	case .Time:     exp = "time"
	case .Datetime: exp = "datetime"
	case .Any:      exp = "any"
	case .Array:    exp = "array"
	case .Map:      exp = "object"
	case .Named:    exp = te.name if len(te.name) > 0 else "object"
	}
	alloc := query.heap_allocator(ctx.h)
	msg, merr := strings.concatenate({"expected ", exp, ", got ", type_name_of(ctx, v)}, alloc)
	if merr != nil { return query.fail_memory(ctx.h) }
	defer delete(msg, alloc)
	f := Check_Finding{severity = .Error, message = msg, path = "/"}
	fill_finding_loc(ctx, &f, v, v)
	return report_type_failure(ctx, &f, offset, label, emit_findings)
}

// Validates `v` against `te`. When `emit_findings` is true (inside `eval_check`), every schema
// failure is emitted into `ctx.check_findings` and `.Ok` is returned; otherwise raises a rich
// runtime error naming the exact field path, expected/actual type, and document line:col.
@(private)
check_typed_value :: proc(
	ctx: ^Eval_Ctx,
	v: query.Value,
	te: ^Type_Expr,
	offset: int,
	label: string,
	emit_findings: bool,
) -> query.Status {
	if te == nil { return .Ok }
	if te.nullable && query.type_of(v) == .Null { return .Ok }
	if v.kind == .Absent { return report_scalar_mismatch(ctx, v, te, offset, label, emit_findings) }
	// Inline scalar fast path (zero schema-check overhead for simple annotations).
	#partial switch te.kind {
	case .Any:            return .Ok
	case .Bool:           if t := query.type_of(v); t == .True || t == .False { return .Ok }; return report_scalar_mismatch(ctx, v, te, offset, label, emit_findings)
	case .Int:            if query.is_number(v) && query.is_integer(v) && !query.is_nan_value(v) { return .Ok }; return report_scalar_mismatch(ctx, v, te, offset, label, emit_findings)
	case .Float, .Number: if query.is_number(v) { return .Ok }; return report_scalar_mismatch(ctx, v, te, offset, label, emit_findings)
	case .String:         if query.type_of(v) == .String { return .Ok }; return report_scalar_mismatch(ctx, v, te, offset, label, emit_findings)
	case .Bytes:          if query.type_of(v) == .Bytes { return .Ok }; return report_scalar_mismatch(ctx, v, te, offset, label, emit_findings)
	}
	plan := te.compiled_plan
	if plan == nil && te.has_plan && te.plan_idx >= 0 && te.plan_idx < len(ctx.prog.shapes) {
		plan = &ctx.prog.shapes[te.plan_idx].plan
	}
	if plan == nil { return report_scalar_mismatch(ctx, v, te, offset, label, emit_findings) }

	alloc := query.heap_allocator(ctx.h)
	sink: schema_check.Sink
	schema_check.sink_init(&sink, alloc)
	defer schema_check.sink_destroy(&sink)
	res, rst := query.check_query_value(ctx.h, v, plan, {best_match = true}, &sink, ctx.steps)
	valid := res.valid
	schema_check.result_destroy(&res)
	if rst != .Ok { return rst }
	if valid { return .Ok }
	if len(sink.entries) == 0 {
		return report_scalar_mismatch(ctx, v, te, offset, label, emit_findings)
	}
	limit := min(len(sink.entries), MAX_TYPE_ERRORS if emit_findings else 1)
	more_n := len(sink.entries) - 1
	for ce in sink.entries[:limit] {
		actual_v, has_actual := query.walk_value_steps(ctx.h, v, ce.path) or_return
		defer if has_actual { query.release(ctx.h, actual_v) }
		actual_t := type_name_of(ctx, actual_v) if has_actual else ""
		msg, merr := schema_check.error_message(ce, alloc, actual_t)
		if merr != nil { return query.fail_memory(ctx.h) }
		defer delete(msg, alloc)
		f := Check_Finding{
			severity = .Error,
			message  = msg,
			path     = ce.instance_location if len(ce.instance_location) > 0 else "/",
		}
		fill_finding_loc(ctx, &f, actual_v if has_actual else query.ABSENT, v, ce.at)
		if st := report_type_failure(ctx, &f, offset, label, emit_findings, more_n); st != .Ok {
			return st
		}
	}
	return .Ok
}

// Helpers for pretty JSON scalar text used in conversions and interpolation.
@(private)
append_text_raw :: proc(out: ^[dynamic]u8, s: string) -> bool {
	_, err := append(out, s)
	return err == nil
}

@(private)
scalar_text_to_buffer :: proc(ctx: ^Eval_Ctx, out: ^[dynamic]u8, v: query.Value) -> (bool, query.Status) {
	#partial switch query.type_of(v) {
	case .String:
		return append_text_raw(out, query.text_of(v)), .Ok
	case .Bytes:
		s := string(query.bytes_of(v))
		if !utf8.valid_string(s) {
			return false, ctx_raise(ctx, "bytes are not valid UTF-8")
		}
		return append_text_raw(out, s), .Ok
	case .Null:
		return append_text_raw(out, "null"), .Ok
	case .True:
		return append_text_raw(out, "true"), .Ok
	case .False:
		return append_text_raw(out, "false"), .Ok
	case .Number:
		if is_pattern_marker(v) {
			return false, ctx_raise(ctx, "pattern values cannot be formatted as scalar text")
		}
		if st := query.write_json(ctx.h, out, v, {}); st != .Ok {
			return false, st
		}
		return true, .Ok
	case:
	}
	return false, ctx_raise(ctx, "value cannot be formatted as scalar text")
}
