package engine

import "base:intrinsics"
import "base:runtime"
import "stury:formats/json"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/query"

// Frontend-agnostic execution engine dispatching every `Route_Kind`:
// `.Whole`, `.Scan` (with strict taint guard + opt-in 0-emit rerun), `.Records_Serial`,
// `.Records_Parallel`, `.Spine_Parallel`, `.Projection_Direct`, `.Conditional_Whole`,
// and `.Files_Parallel`.

@(private)
RECORD_BATCH_SIZE :: 256

Exec_Error :: enum u8 {
	None,
	Stopped,
	Failed,
	Halted,
	Tainted,
	Read_Error,
	Write_Error,
	Unsupported,
	No_Memory,
}

Record_Meta :: struct {
	file_index:   int,
	file_path:    string,
	record_index: u64,
	lo, hi:       u64,
	raw_bytes:    []u8,
}

@(private)
Emit_Proc :: #type proc(ctx: rawptr, bytes: []u8) -> bool

Emitter :: struct {
	fn:   Emit_Proc,
	data: rawptr,
}

emit_bytes :: #force_inline proc(e: Emitter, bytes: []u8) -> bool {
	return true if e.fn == nil else e.fn(e.data, bytes)
}

Eval_Doc_Proc :: #type proc(ctx: rawptr, doc: ^tape.Document, meta: Record_Meta, emit: Emitter) -> Exec_Error
@(private) Agg_Batch_Proc :: #type proc(ctx: rawptr, batch: ^tape.Column_Batch) -> Exec_Error
@(private) Pred_Doc_Proc :: #type proc(ctx: rawptr, doc: ^tape.Document, meta: Record_Meta) -> (matched: bool, err: Exec_Error)
@(private) Count_Doc_Proc :: #type proc(ctx: rawptr, doc: ^tape.Document, meta: Record_Meta) -> (count: u64, err: Exec_Error)
@(private) Emit_Total_Proc :: #type proc(ctx: rawptr, total: u64, emit: Emitter) -> Exec_Error
@(private) Spine_Collect_Proc :: #type proc(ctx: rawptr, doc: ^tape.Document, item_outputs: [][]u8, emit: Emitter) -> Exec_Error
Bad_Record_Proc :: #type proc(ctx: rawptr, bad: tape.Bad_Record) -> bool

Fast_Json_Mode :: enum u8 {
	None,
	Compact,
	Pretty2,
}

Worker_Hooks :: struct {
	init:        proc(parent_ctx: rawptr, worker_idx: int, alloc: runtime.Allocator) -> rawptr,
	fini:        proc(parent_ctx: rawptr, worker_idx: int, worker_ctx: rawptr),
	merge:       proc(parent_ctx: rawptr, worker_idx: int, worker_ctx: rawptr) -> Exec_Error, // optional: called on coordinator in strict chunk/file order before `fini`
	on_fallback: proc(parent_ctx: rawptr, discard_file_idx: int, discard_from_lo: u64),
}

Direct_Output :: enum u8 {
	Json,
	Csv,
	Tsv,
	Raw,
}

File_Input :: struct {
	path:    string,
	src:     []u8,
	spec:    Spec,
	framing: Framing,
}

Exec_Options :: struct {
	eval:                    Eval_Doc_Proc,
	eval_ctx:                rawptr,
	eval_each:               Eval_Doc_Proc,
	eval_each_ctx:           rawptr,
	eval_each_count:         Count_Doc_Proc,
	emit_total:              Emit_Total_Proc,
	pred_eval:               Pred_Doc_Proc,
	pred_ctx:                rawptr,
	pred_eval_worker:        Pred_Doc_Proc,
	direct_tabular_cond:     bool,
	spine_collect:           Spine_Collect_Proc,
	agg_batch:               Agg_Batch_Proc,
	on_bad_record:           Bad_Record_Proc,
	bad_ctx:                 rawptr,
	workers:                 Worker_Hooks,
	emit:                    Emitter,
	release_input:           proc(ctx: rawptr, upto: u64),
	release_input_ctx:       rawptr,
	read:                    tape.Options,
	runner:                  ^tape.Runner,
	direct_out:              Direct_Output,
	direct_csv_header:       bool,
	stop_early:              bool,
	skip_bad:                bool,
	skip_budget_errors:      bool,
	fast_json:               Fast_Json_Mode,
	fast_json_each:          Fast_Json_Mode,
	coalesce_emit:           bool,
	direct_append_nl:        bool,
	spine_collect_compact:   bool,
	rerun_whole_on_taint:    bool,
	eval_ctx_thread_safe:    bool,
	need_record_index:       bool,
	cancel:                  ^u32,
	file_index:              int,
	file_path:               string,
	stats:                   ^Exec_Stats,
	allocator:               runtime.Allocator,
}

exec_cancelled :: #force_inline proc "contextless" (c: ^u32) -> bool {
	return c != nil && intrinsics.atomic_load_explicit(c, .Relaxed) != 0
}

Exec_Result :: struct {
	err:            Exec_Error,
	err_file_index: int,
	read_err:       tape.Error,
	write_err:      write.Error,
	emitted:        u64,
	records:        u64,
	nodes:          u64,
	bad_records:    u64,
	tainted:        bool,
	reran_whole:    bool,
	has_last:        bool,
	last_falsy:      bool,
	saw_str_num_cmp: bool,
}

// Executes a single input `src` according to `decision` and `plan`.
execute :: proc(
	plan: ^query.Plan,
	decision: ^Decision,
	src: []u8,
	opts := Exec_Options{},
) -> Exec_Result {
	eff := opts
	eff.allocator = opts.allocator if opts.allocator.procedure != nil else context.allocator
	if eff.runner == nil {
		eff.runner = eff.read.runner
	}
	if decision.kind != .Conditional_Whole && plan != nil && plan.hints.conditional.active {
		eff.fast_json = .None
	}
	if eff.stats != nil {
		eff.stats.bytes_in = u64(len(src))
		if eff.stats.source == "" && eff.file_path != "" {
			eff.stats.source = eff.file_path
		}
	}
	res: Exec_Result
	switch decision.kind {
	case .Whole:             res = exec_whole(decision, src, &eff)
	case .Scan:              res = exec_scan(plan, decision, src, &eff)
	case .Records_Serial:    res = exec_records(plan, decision, src, &eff, parallel = false)
	case .Records_Parallel:  res = exec_records(plan, decision, src, &eff, parallel = true)
	case .Spine_Parallel:    res = exec_spine_parallel(plan, decision, src, &eff)
	case .Projection_Direct: res = exec_projection_direct(plan, decision, src, &eff)
	case .Conditional_Whole: res = exec_conditional_whole(plan, decision, src, &eff)
	case .Fold:              res = exec_fold(plan, decision, src, &eff)
	case .Files_Parallel, .Unsupported: res = {err = .Unsupported}
	}
	if eff.stats != nil {
		if eff.stats.bytes_scanned == 0 && len(src) > 0 {
			eff.stats.bytes_scanned = u64(len(src))
		}
		if eff.stats.records_scanned == 0 && res.records > 0 {
			eff.stats.records_scanned = res.records
		}
		if eff.stats.records_matched == 0 && res.emitted > 0 {
			eff.stats.records_matched = min(res.emitted, eff.stats.records_scanned) if eff.stats.records_scanned > 0 else res.emitted
		}
		if res.reran_whole && eff.stats.fallback_reason == "" {
			eff.stats.fallback_reason = "partial_scan_tainted"
		}
	}
	return res
}

// Executes a batch of input files using `decide` + `execute`, dispatching across `opts.runner` when eligible.
execute_files :: proc(
	plan: ^query.Plan,
	files: []File_Input,
	route_opts := Route_Options{},
	opts := Exec_Options{},
) -> Exec_Result {
	if len(files) == 0 {
		return {}
	}
	alloc := opts.allocator if opts.allocator.procedure != nil else context.allocator
	parallel_eval_ok := can_parallel_eval(opts.workers.init != nil, opts.eval_ctx, opts.eval != nil, opts.eval_ctx_thread_safe) &&
		can_parallel_eval(false, opts.pred_ctx, opts.pred_eval != nil, opts.eval_ctx_thread_safe) &&
		can_parallel_eval(false, opts.eval_each_ctx, opts.eval_each != nil, opts.eval_ctx_thread_safe)

	r_opts := route_opts
	r_opts.file_count = len(files)
	r_opts.serial_eval_ctx = r_opts.serial_eval_ctx || !parallel_eval_ok
	if r_opts.runner == nil {
		r_opts.runner = opts.runner if opts.runner != nil else opts.read.runner
	}
	runner := r_opts.runner
	if _, rok := tape.runner_ready(runner); rok && len(files) > 1 && parallel_eval_ok {
		if first_dec := decide(plan, files[0].spec, files[0].framing, r_opts); first_dec.kind == .Files_Parallel {
			return execute_files_parallel(plan, files, r_opts, opts, runner, alloc)
		}
	}

	total: Exec_Result
	for f, idx in files {
		f_route := r_opts
		f_route.file_count = 1
		f_route.runner = runner
		f_route.input_bytes = len(f.src)
		dec := decide(plan, f.spec, f.framing, f_route)
		f_opts := opts
		f_opts.file_index = idx
		f_opts.file_path = f.path
		f_opts.allocator = alloc
		if f_opts.runner == nil {
			f_opts.runner = runner
		}
		f_stats: Exec_Stats
		if opts.stats != nil {
			f_opts.stats = &f_stats
		}
		sub := execute(plan, &dec, f.src, f_opts)
		if opts.stats != nil {
			stats_merge(opts.stats, f_stats)
		}
		merge_result(&total, sub)
		if sub.err != .None {
			total.err_file_index = idx
			return total
		}
	}
	return total
}

@(private)
notify_worker_fallback :: #force_inline proc(opts: ^Exec_Options, discard_file_idx: int, discard_from_lo: u64) {
	if opts != nil && opts.workers.on_fallback != nil {
		opts.workers.on_fallback(opts.eval_ctx, discard_file_idx, discard_from_lo)
	}
}

@(private)
can_parallel_eval :: proc "contextless" (has_worker_hooks: bool, ctx: rawptr, has_eval, eval_ctx_thread_safe: bool) -> bool {
	return !has_eval || has_worker_hooks || ctx == nil || eval_ctx_thread_safe
}

@(private)
merge_result :: proc "contextless" (dst: ^Exec_Result, src: Exec_Result) {
	dst.emitted += src.emitted
	dst.records += src.records
	dst.nodes += src.nodes
	dst.bad_records += src.bad_records
	dst.tainted ||= src.tainted
	dst.reran_whole ||= src.reran_whole
	dst.saw_str_num_cmp ||= src.saw_str_num_cmp
	if src.has_last {
		dst.has_last = true
		dst.last_falsy = src.last_falsy
	}
	if src.err != .None {
		dst.err = src.err
		dst.err_file_index = src.err_file_index
		dst.read_err = src.read_err
		dst.write_err = src.write_err
	}
}

@(private)
build_tape_opts :: proc "contextless" (opts: ^Exec_Options, allow_parallel: bool) -> tape.Options {
	ro := opts.read
	runner := opts.runner if opts.runner != nil else opts.read.runner
	_, rok := tape.runner_ready(runner)
	ro.runner = runner if (allow_parallel && rok) else nil
	return ro
}

@(private)
Guard_Emit :: struct {
	inner:   Emitter,
	emitted: u64,
	stopped: bool,
}

@(private)
guard_emit_fn :: proc(data: rawptr, bytes: []u8) -> bool {
	g := (^Guard_Emit)(data)
	ok := emit_bytes(g.inner, bytes)
	if ok {
		g.emitted += 1
	} else {
		g.stopped = true
	}
	return ok
}

@(private)
eval_or_emit_doc :: proc(doc: ^tape.Document, meta: Record_Meta, opts: ^Exec_Options) -> Exec_Result {
	dn := u64(len(doc.nodes)) if doc != nil else u64(0)
	if opts.eval == nil {
		r := exec_emit_default_doc(doc, opts.emit, opts.allocator)
		r.nodes = dn
		return r
	}
	g := Guard_Emit{inner = opts.emit}
	e := opts.eval(opts.eval_ctx, doc, meta, Emitter{fn = guard_emit_fn, data = &g})
	if g.stopped && e == .None {
		e = .Stopped
	}
	return {err = e, emitted = g.emitted, nodes = dn}
}

@(private)
adjust_err_offset :: proc "contextless" (err: tape.Error, base_off: u64) -> tape.Error {
	if err == nil || base_off == 0 {
		return err
	}
	if f, ok := err.(tape.Fault); ok && f.at != tape.NO_BYTE {
		f.at += base_off
		return f
	}
	if ex, ok := err.(tape.Exceeded); ok && ex.at != tape.NO_BYTE {
		ex.at += base_off
		return ex
	}
	return err
}

@(private)
adjust_rec_offset :: proc "contextless" (r: tape.Record, base_off: u64) -> tape.Record {
	if base_off == 0 {
		return r
	}
	out := r
	out.lo += base_off
	out.hi += base_off
	out.err = adjust_err_offset(out.err, base_off)
	return out
}

@(private)
chunk_read_opts :: #force_inline proc "contextless" (ro: tape.Options, locked_scratch, chunk_alloc: runtime.Allocator, use_arena: bool) -> tape.Options {
	out := ro
	out.runner = nil
	if locked_scratch.procedure != nil {
		out.scratch = locked_scratch
	} else if use_arena {
		out.scratch = chunk_alloc
	}
	return out
}

// Opens a parallel JSON chunk (`tf` in `{.Lines, .Seq}`) without touching bytes before `c.lo`
// when `k > 0`, so consumed prefixes released via `release_input` are never re-read.
@(private)
open_json_chunk_records :: proc(
	src: []u8,
	c: tape.Record_Chunk,
	k: int,
	tf: tape.Framing,
	jspec: json.Spec,
	ro: tape.Options,
	opts: ^Exec_Options,
) -> (
	lr: json.Records,
	base_off: u64,
	err_kind: Exec_Error,
	err_val: tape.Error,
) {
	chunk_src := src[:c.hi]
	if k > 0 {
		if tf == .Seq {
			base_off = c.lo - 1
			chunk_src = src[base_off:c.hi]
		} else if tf == .Lines {
			base_off = c.lo
			chunk_src = src[base_off:c.hi]
		}
	}
	lr = json.records_open(chunk_src, tf, jspec, ro)
	lr.skip_bad = opts.skip_bad
	// Only chunk 0 may strip a leading UTF-8 BOM; mid-file BOM bytes at `c.lo` must be rejected.
	if tf == .Lines && k > 0 && lr.pos > 0 {
		lr.pos = 0
	}
	if lr.err != nil {
		err_val = adjust_err_offset(lr.err, base_off)
		err_kind = tape_err_kind(err_val)
		tape.destroy_records(&lr)
	}
	return
}

// Opens framed records with `skip_bad` and initial `r.err` validation.
@(private)
open_framed_records :: proc(
	src: []u8,
	spec: Spec,
	tf: tape.Framing,
	ro: tape.Options,
	path: []tape.Step,
	opts: ^Exec_Options,
) -> (
	recs: ^tape.Records,
	err_res: Exec_Result,
	ok: bool,
) {
	r, oerr := records_open(src, spec, tf, ro, path, opts.allocator)
	if oerr != nil {
		return nil, {err = tape_err_kind(oerr), read_err = oerr}, false
	}
	if r == nil {
		return nil, {err = .Unsupported}, false
	}
	r.skip_bad = opts.skip_bad
	if r.err != nil {
		r_err := r.err
		tape.destroy_records(r)
		return nil, {err = tape_err_kind(r_err), read_err = r_err}, false
	}
	return r, {}, true
}

@(private)
is_alloc_err :: proc "contextless" (e: tape.Error) -> bool {
	_, is_a := e.(runtime.Allocator_Error)
	return is_a
}

@(private)
tape_err_kind :: #force_inline proc "contextless" (e: tape.Error) -> Exec_Error {
	return .No_Memory if is_alloc_err(e) else .Read_Error
}

// Per-record error handling: skips syntax faults (`tape.Fault`) under `skip_bad`,
// and record-level budget errors (`tape.Exceeded`) when `skip_budget_errors` is enabled.
@(private)
handle_bad_record :: proc(opts: ^Exec_Options, src: []u8, r_info: tape.Record, res: ^Exec_Result) -> bool {
	raw := record_slice(src, r_info)
	res.records += 1
	res.bad_records += 1
	f, is_fault := r_info.err.(tape.Fault)
	_, is_ex := r_info.err.(tape.Exceeded)
	skippable := (is_fault && f.rules != &tape.RECORDS_RULES) || (is_ex && opts.skip_budget_errors)
	cont := opts.skip_bad && skippable
	if skippable && opts.on_bad_record != nil {
		cont = opts.on_bad_record(opts.bad_ctx, tape.Bad_Record{lo = r_info.lo, hi = r_info.hi, err = r_info.err, text = raw})
	}
	if !cont {
		res.err = tape_err_kind(r_info.err)
		res.read_err = r_info.err
		return false
	}
	return true
}

// Builds a `tape.Demand` with desired `facts` setting if the source demand differs (or returns borrowed `s.demand`).
@(private)
prepare_demand :: proc(s: ^query.Source_Demand, keep_facts: bool, alloc: runtime.Allocator) -> (dem: tape.Demand, owned: bool, err: runtime.Allocator_Error) {
	if s != nil && s.mode == .None {
		if keep_facts {
			root_paths := [1][]tape.Step{{}}
			root_grains := [1]tape.Grain{.Exists}
			d := tape.demand_of(root_paths[:], root_grains[:], nil, true, alloc) or_return
			return d, true, nil
		}
		d := tape.demand_of(nil, nil, nil, false, alloc) or_return
		return d, true, nil
	}
	if s != nil && s.mode == .Partial {
		if !keep_facts || s.demand.facts {
			return s.demand, false, nil
		}
		raw_steps := make([][]tape.Step, len(s.paths), alloc) or_return
		defer delete(raw_steps, alloc)
		grains := make([]tape.Grain, len(s.paths), alloc) or_return
		defer delete(grains, alloc)
		limits := make([]int, len(s.paths), alloc) or_return
		defer delete(limits, alloc)
		for p, i in s.paths {
			raw_steps[i], grains[i], limits[i] = p.steps, p.grain, p.limit
		}
		d := tape.demand_of(raw_steps, grains, limits, true, alloc) or_return
		return d, true, nil
	}
	whole_paths := [1][]tape.Step{{}}
	whole_grains := [1]tape.Grain{.Whole}
	d := tape.demand_of(whole_paths[:], whole_grains[:], nil, keep_facts || (s != nil && s.facts), alloc) or_return
	return d, true, nil
}

// Scans every record of a framed stream in batches of 16, invoking `on_doc(ctx, &doc)` per record
// and destroying all documents in each batch even on error or early stop.
@(private)
scan_all_records :: proc(
	src: []u8,
	spec: Spec,
	tf: tape.Framing,
	opts: tape.Options,
	alloc: runtime.Allocator,
	ctx: rawptr,
	on_doc: proc(ctx: rawptr, doc: ^tape.Document) -> (stop: bool, err: tape.Error),
) -> tape.Error {
	dem, dem_owned, dem_err := prepare_demand(nil, true, alloc)
	if dem_err != nil { return dem_err }
	defer if dem_owned { tape.destroy_demand(&dem) }

	recs, oerr := records_open(src, spec, tf, opts, nil, alloc)
	if oerr != nil { return oerr }
	defer tape.destroy_records(recs)

	batch_r: [16]tape.Record
	batch_d: [16]tape.Document
	for {
		n := tape.records_scan(recs, &dem, batch_r[:], batch_d[:], allocator = alloc)
		for i in 0 ..< n {
			if rerr := batch_r[i].err; rerr != nil {
				for j in i ..< n { tape.destroy_document(&batch_d[j]) }
				return rerr
			}
			stop, cerr := on_doc(ctx, &batch_d[i])
			tape.destroy_document(&batch_d[i])
			if cerr != nil {
				for j in i + 1 ..< n { tape.destroy_document(&batch_d[j]) }
				return cerr
			}
			if stop {
				for j in i + 1 ..< n { tape.destroy_document(&batch_d[j]) }
				return nil
			}
		}
		if recs.err != nil { return recs.err }
		if n == 0 { break }
	}
	return nil
}

@(private)
make_record_meta :: proc "contextless" (opts: ^Exec_Options, idx: u64, r_info: tape.Record, raw: []u8) -> Record_Meta {
	return {
		file_index   = opts.file_index,
		file_path    = opts.file_path,
		record_index = idx,
		lo           = r_info.lo,
		hi           = r_info.hi,
		raw_bytes    = raw,
	}
}

@(private)
dsv_header_end_of :: proc "contextless" (dec: ^Decision, ro: tape.Options, recs: ^tape.Records) -> u64 {
	if .Tabular_Header not_in dec.entry.caps {
		return 0
	}
	if dopts, has_dsv := ro.format.(tape.Dsv_Options); has_dsv && dopts.no_header {
		return 0
	}
	return recs.pos
}

// Wraps `scratch` in `scratch_wrap` when it is a custom non-heap allocator, reusing `alloc_wrap` when both
// share the same backing so workers never guard one allocator with two mutexes. Returns `{}` when no lock is needed.
@(private)
locked_scratch_init :: proc "contextless" (alloc_wrap, scratch_wrap: ^hook.Locked_Allocator, scratch: runtime.Allocator) -> runtime.Allocator {
	if scratch.procedure == nil || hook.is_thread_safe_heap(scratch) {
		return {}
	}
	if hook.same_backing(nil, scratch, alloc_wrap.backing) {
		return hook.locked_allocator(alloc_wrap)
	}
	hook.locked_allocator_init(scratch_wrap, scratch)
	return hook.locked_allocator(scratch_wrap)
}

@(private = "file")
exec_emit_default_doc :: proc(doc: ^tape.Document, emit: Emitter, alloc: runtime.Allocator) -> Exec_Result {
	text, _, werr := json.write(doc, .Json, {}, alloc)
	if werr != nil {
		return {err = .Write_Error, write_err = werr}
	}
	defer delete(text, alloc)
	if !emit_bytes(emit, text) {
		return {err = .Stopped}
	}
	return {emitted = 1}
}

@(private)
finish_emit_total :: proc(total_count: u64, opts: ^Exec_Options, res: ^Exec_Result) {
	t_eval := stats_tick_now() if opts.stats != nil else {}
	g := Guard_Emit{inner = opts.emit}
	cerr := opts.emit_total(opts.eval_ctx, total_count, Emitter{fn = guard_emit_fn, data = &g})
	res.emitted += g.emitted
	res.err = .Stopped if (g.stopped && cerr == .None) else cerr
	if opts.stats != nil {
		opts.stats.eval_ms += stats_tick_ms(t_eval)
	}
}

@(private)
check_prefix_records_end :: proc(
	recs: ^tape.Records,
	dec: ^Decision,
	src: []u8,
	check_array_prefix: bool,
	prefix: []tape.Step,
	opts: ^Exec_Options,
	count: u64,
	res: ^Exec_Result,
) -> (fallback, has_err: bool) {
	if recs.err != nil {
		if check_array_prefix && count == 0 {
			if bo, is_bo := recs.err.(tape.Bad_Option); is_bo && bo.option == "framing" {
				return true, false
			}
		}
		res.err, res.read_err = tape_err_kind(recs.err), recs.err
		return false, true
	}
	if check_array_prefix && count == 0 {
		dem, derr := tape.demand_of({prefix}, {.Exists}, allocator = opts.allocator)
		if derr != nil {
			return true, false
		}
		defer tape.destroy_demand(&dem)
		sdoc, serr := scan(src, &dem, dec.spec, {stop_early = true}, build_tape_opts(opts, false), opts.allocator)
		defer tape.destroy_document(&sdoc)
		if serr != nil {
			return true, false
		}
		node, pres, ok := tape.answer({doc = &sdoc}, 0, 0)
		if !ok || pres != .Found || sdoc.nodes[node].kind != .Array {
			return true, false
		}
	}
	return false, false
}

@(private)
record_slice :: proc "contextless" (src: []u8, r: tape.Record) -> []u8 {
	return src[r.lo:r.hi] if (r.hi > r.lo && int(r.hi) <= len(src)) else nil
}
