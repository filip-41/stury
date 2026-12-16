package engine

import "base:runtime"
import "stury:formats/json"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/query"

// `.Spine_Parallel` execution: per-element array splitting across worker threads
// for `.Stream`, `.Collect`, `.Reduce`, and `.Length`.

@(private)
spine_fallback_whole :: proc(dec: ^Decision, src: []u8, opts: ^Exec_Options, reran := false) -> Exec_Result {
	notify_worker_fallback(opts, opts.file_index, 0)
	if opts.eval == nil {
		return {err = .Failed}
	}
	wres := exec_whole(dec, src, opts)
	wres.reran_whole ||= reran
	return wres
}

@(private = "file")
spine_fallback :: proc(plan: ^query.Plan, dec: ^Decision, src: []u8, opts: ^Exec_Options) -> Exec_Result {
	if opts.eval == nil {
		return {err = .Failed}
	}
	if dec.demand_mode != .Whole && dec.entry.supports_scan && plan != nil && plan.main.mode == .Partial {
		return exec_scan(plan, dec, src, opts)
	}
	return exec_whole(dec, src, opts)
}

@(private)
finish_spine_length :: proc(total_count: u64, opts: ^Exec_Options, res: ^Exec_Result) {
	g := Guard_Emit{inner = opts.emit}
	cerr := opts.emit_spine_length(opts.eval_ctx, total_count, Emitter{fn = guard_emit_fn, data = &g})
	res.emitted += g.emitted
	if g.stopped && cerr == .None {
		cerr = .Stopped
	}
	res.err = cerr
}

@(private)
spine_gather_cb :: proc "contextless" (kind: query.Split_Kind, opts: ^Exec_Options) -> Spine_Collect_Proc {
	if kind == .Reduce {
		return opts.spine_reduce if opts.spine_reduce != nil else opts.spine_collect
	}
	if kind == .Collect {
		return opts.spine_collect
	}
	return nil
}

@(private)
finish_spine_gather :: proc(dec: ^Decision, src: []u8, item_outputs: [][]u8, cb: Spine_Collect_Proc, opts: ^Exec_Options, res: ^Exec_Result) {
	doc_w: tape.Document
	doc_ptr: ^tape.Document = nil
	has_doc := false
	if opts.spine_collect_needs_doc {
		wdoc, werr := build(src, dec.spec, build_tape_opts(opts, allow_parallel = false), opts.allocator)
		if werr != nil {
			res.err = .No_Memory if is_alloc_err(werr) else .Read_Error
			res.read_err = werr
			return
		}
		doc_w, has_doc, doc_ptr = wdoc, true, &doc_w
	}
	defer if has_doc {
		tape.destroy(&doc_w)
	}
	g := Guard_Emit{inner = opts.emit}
	cerr := cb(opts.eval_ctx, doc_ptr, item_outputs, Emitter{fn = guard_emit_fn, data = &g})
	res.emitted += g.emitted
	if g.stopped && cerr == .None {
		cerr = .Stopped
	}
	res.err = cerr
}

// Splits array elements reached by `prefix` across `opts.runner` in element order
// (`.Stream`, `.Collect`, `.Reduce`, `.Length`).
@(private)
exec_spine_parallel :: proc(plan: ^query.Plan, dec: ^Decision, src: []u8, opts: ^Exec_Options) -> Exec_Result {
	if plan == nil {
		return spine_fallback_whole(dec, src, opts)
	}
	sp := &plan.hints.split
	is_length := sp.kind == .Length
	is_count := is_length && !sp.has_each
	is_gather := sp.kind == .Collect || sp.kind == .Reduce
	gather_cb := spine_gather_cb(sp.kind, opts)
	if dups_needs_build(dec.entry, opts.read.dups) || opts.read.dups == .First || (!is_count && opts.eval_each == nil) {
		return spine_fallback_whole(dec, src, opts)
	}
	if opts.runner == nil || opts.runner.threads <= 0 || len(src) < SPINE_PARALLEL_FROM ||
	   opts.read.budget.nodes != 0 ||
	   (sp.kind == .Collect && gather_cb == nil && !opts.spine_collect_compact) ||
	   (sp.kind == .Reduce && gather_cb == nil) ||
	   (is_length && (opts.emit_spine_length == nil || (!is_count && opts.eval_each_count == nil))) {
		return spine_fallback(plan, dec, src, opts)
	}

	can_par_each := can_parallel_eval(opts.workers.init != nil, opts.eval_each_ctx, true, opts.eval_ctx_thread_safe)
	if .Coarse_Spine_Json in dec.entry.caps && opts.read.pieces == nil && opts.read.tolerate == {} && opts.read.budget == {} &&
	   opts.max_bytes == 0 && len(src) >= max(SPINE_PARALLEL_FROM, 4096) && (can_par_each || is_count) && opts.workers.merge == nil {
		if cres, handled := exec_spine_coarse_parallel(plan, dec, src, opts); handled {
			return cres
		}
	}
	if is_gather && gather_cb == nil {
		return spine_fallback(plan, dec, src, opts)
	}

	recs, open_err_res, open_ok := open_framed_records(src, dec.spec, .Elements, build_tape_opts(opts, false), sp.prefix, opts)
	if !open_ok {
		return open_err_res if open_err_res.err == .No_Memory else spine_fallback_whole(dec, src, opts)
	}
	defer tape.destroy_records(recs)

	if is_count {
		res: Exec_Result
		bad: [1]tape.Record = ---
		t_parse := stats_tick_now() if opts.stats != nil else {}
		nbad := tape.records_validate(recs, bad[:], opts.allocator)
		if opts.stats != nil { opts.stats.parse_ms += stats_tick_ms(t_parse) }
		count := u64(recs.index)
		if nbad > 0 {
			res.err = .No_Memory if is_alloc_err(bad[0].err) else .Read_Error
			res.read_err = bad[0].err
			return res
		}
		if recs.err != nil {
			if bo, is_bo := recs.err.(tape.Bad_Option); is_bo && bo.option == "framing" && count == 0 {
				return spine_fallback_whole(dec, src, opts)
			}
			res.err = .No_Memory if is_alloc_err(recs.err) else .Read_Error
			res.read_err = recs.err
			return res
		}
		if count == 0 {
			if ans, ferr := find(src, sp.prefix, dec.spec, {stop_early = true}, build_tape_opts(opts, false), opts.allocator); ferr != nil || ans.outcome != .Found || ans.kind != .Array {
				return spine_fallback_whole(dec, src, opts)
			}
		}
		res.records = count
		t_eval := stats_tick_now() if opts.stats != nil else {}
		finish_spine_length(count, opts, &res)
		if opts.stats != nil { opts.stats.eval_ms += stats_tick_ms(t_eval) }
		return res
	}

	use_partial := dec.entry.supports_scan && sp.each_demand.mode == .Partial
	dem, dem_owned, derr := prepare_demand(&sp.each_demand if use_partial else nil, dec.keep_facts || !use_partial, opts.allocator)
	if derr != nil {
		return {err = .No_Memory, read_err = derr}
	}
	defer if dem_owned {
		tape.destroy_demand(&dem)
	}

	collected: [dynamic][]u8
	collected.allocator = opts.allocator
	defer if is_gather {
		for item in collected {
			delete(item, opts.allocator)
		}
		delete(collected)
	}

	Collect_Emit :: struct {
		list:  ^[dynamic][]u8,
		alloc: runtime.Allocator,
		oom:   bool,
	}
	collect_emit_fn :: proc(data: rawptr, bytes: []u8) -> bool {
		ce := (^Collect_Emit)(data)
		copy_buf, merr := make([]u8, len(bytes), ce.alloc)
		if merr != nil {
			ce.oom = true
			return false
		}
		copy(copy_buf, bytes)
		if _, aerr := append(ce.list, copy_buf); aerr != nil {
			delete(copy_buf, ce.alloc)
			ce.oom = true
			return false
		}
		return true
	}

	each_opts := opts^
	each_opts.eval, each_opts.eval_ctx = opts.eval_each, opts.eval_each_ctx
	ce := Collect_Emit{list = &collected, alloc = opts.allocator}
	if is_gather {
		each_opts.emit = Emitter{fn = collect_emit_fn, data = &ce}
	}

	out_recs: [RECORD_BATCH_SIZE]tape.Record
	docs: [RECORD_BATCH_SIZE]tape.Document
	res: Exec_Result
	downstream_emitted, length_total := u64(0), u64(0)
	track_stats := opts.stats != nil

	for {
		t_parse := stats_tick_now() if track_stats else {}
		n := tape.records_scan(recs, &dem, out_recs[:], docs[:], {}, opts.allocator)
		if track_stats {
			opts.stats.parse_ms += stats_tick_ms(t_parse)
		}
		if n == 0 {
			break
		}
		err_idx := -1
		for i in 0 ..< n {
			if out_recs[i].err != nil {
				err_idx = i
				break
			}
		}
		valid_n := err_idx if err_idx >= 0 else n
		if valid_n > 0 {
			t_eval := stats_tick_now() if track_stats else {}
			if is_length {
				cnt, csub := eval_spine_count_batch(src, out_recs[:valid_n], docs[:valid_n], !use_partial, res.records, can_par_each, &each_opts)
				if track_stats {
					opts.stats.eval_ms += stats_tick_ms(t_eval)
				}
				res.records += csub.records
				res.tainted ||= csub.tainted
				if csub.err == .Tainted && (opts.rerun_whole_on_taint || dec.rerun_safe) {
					return spine_fallback_whole(dec, src, opts, reran = true)
				}
				if csub.err != .None {
					res.err, res.read_err, res.write_err = csub.err, csub.read_err, csub.write_err
					return res
				}
				length_total += cnt
			} else {
				sub: Exec_Result
				if can_par_each && valid_n > 1 {
					sub = eval_record_batch_parallel(dec, src, out_recs[:valid_n], docs[:valid_n], !use_partial, res.records, downstream_emitted, sp.kind == .Stream, 0, &each_opts)
				} else {
					sub = eval_spine_batch_serial(dec, src, out_recs[:valid_n], docs[:valid_n], !use_partial, res.records, downstream_emitted, sp.kind == .Stream, &each_opts)
				}
				if track_stats {
					opts.stats.eval_ms += stats_tick_ms(t_eval)
				}
				res.records += sub.records
				if sp.kind == .Stream {
					res.emitted += sub.emitted
					downstream_emitted += sub.emitted
				}
				res.tainted ||= sub.tainted
				res.reran_whole ||= sub.reran_whole
				if ce.oom || sub.err == .No_Memory {
					res.err = .No_Memory
					res.read_err = runtime.Allocator_Error.Out_Of_Memory if sub.read_err == nil else sub.read_err
					return res
				}
				if sub.err != .None {
					if sub.err == .Tainted && downstream_emitted == 0 && (opts.rerun_whole_on_taint || dec.rerun_safe) {
						return spine_fallback_whole(dec, src, opts, reran = true)
					}
					res.err, res.read_err, res.write_err = sub.err, sub.read_err, sub.write_err
					return res
				}
			}
		}
		if err_idx >= 0 {
			res.records += 1
			res.bad_records += 1
			res.err = .No_Memory if is_alloc_err(out_recs[err_idx].err) else .Read_Error
			res.read_err = out_recs[err_idx].err
			return res
		}
	}
	if recs.err != nil {
		if bo, is_bo := recs.err.(tape.Bad_Option); is_bo && bo.option == "framing" && res.records == 0 {
			return spine_fallback_whole(dec, src, opts)
		}
		res.err = .No_Memory if is_alloc_err(recs.err) else .Read_Error
		res.read_err = recs.err
		return res
	}
	if res.records == 0 {
		if ans, ferr := find(src, sp.prefix, dec.spec, {stop_early = true}, build_tape_opts(opts, false), opts.allocator); ferr != nil || ans.outcome != .Found || ans.kind != .Array {
			return spine_fallback_whole(dec, src, opts)
		}
	}
	if is_length {
		t_eval := stats_tick_now() if track_stats else {}
		finish_spine_length(length_total, opts, &res)
		if track_stats { opts.stats.eval_ms += stats_tick_ms(t_eval) }
	} else if is_gather && gather_cb != nil {
		t_eval := stats_tick_now() if track_stats else {}
		finish_spine_gather(dec, src, collected[:], gather_cb, opts, &res)
		if track_stats { opts.stats.eval_ms += stats_tick_ms(t_eval) }
	}
	return res
}

@(private = "file")
eval_spine_batch_serial :: proc(
	dec: ^Decision,
	src: []u8,
	out_recs: []tape.Record,
	docs: []tape.Document,
	clear_partial: bool,
	base_rec_idx: u64,
	prior_emitted: u64,
	allow_taint_rerun: bool,
	each_opts: ^Exec_Options,
) -> Exec_Result {
	res: Exec_Result
	for r_info, i in out_recs {
		raw := record_slice(src, r_info)
		meta := make_record_meta(each_opts, base_rec_idx + u64(i), r_info, raw)
		res.records += 1
		doc_val := docs[i]
		if clear_partial && doc_val.partial != nil {
			doc_val.partial = nil
		}
		r := eval_or_emit_doc(&doc_val, meta, each_opts)
		res.emitted += r.emitted
		if r.err == .Tainted {
			if allow_taint_rerun && (prior_emitted + res.emitted) == 0 && (each_opts.rerun_whole_on_taint || dec.rerun_safe) && can_build_single_record(dec, raw) {
				sub := exec_single_record_whole(dec, raw, meta, each_opts)
				merge_result(&res, sub)
				res.reran_whole = true
				if sub.err != .None {
					return res
				}
				continue
			}
			res.err, res.tainted = .Tainted, true
			return res
		}
		if r.err != .None {
			res.err = r.err
			return res
		}
	}
	return res
}

@(private = "file")
eval_spine_count_batch :: proc(
	src: []u8,
	out_recs: []tape.Record,
	docs: []tape.Document,
	clear_partial: bool,
	base_rec_idx: u64,
	can_par_each: bool,
	each_opts: ^Exec_Options,
) -> (total: u64, res: Exec_Result) {
	if !can_par_each || len(out_recs) <= 1 {
		for r_info, i in out_recs {
			res.records += 1
			doc_val := docs[i]
			if clear_partial && doc_val.partial != nil {
				doc_val.partial = nil
			}
			cnt, err := each_opts.eval_each_count(each_opts.eval_ctx, &doc_val, make_record_meta(each_opts, base_rec_idx + u64(i), r_info, record_slice(src, r_info)))
			if err != .None {
				res.err, res.tainted = err, err == .Tainted
				return total, res
			}
			total += cnt
		}
		return total, res
	}

	Count_Slot :: struct #align(tape.CACHE_LINE) {
		count: u64,
		err:   Exec_Error,
	}
	slots, serr := make([]Count_Slot, len(out_recs), each_opts.allocator)
	if serr != nil {
		return 0, {err = .No_Memory, read_err = serr}
	}
	defer delete(slots, each_opts.allocator)

	Count_Job :: struct {
		src:           []u8,
		out_recs:      []tape.Record,
		docs:          []tape.Document,
		clear_partial: bool,
		base_rec_idx:  u64,
		opts:          ^Exec_Options,
		slots:         []Count_Slot,
		alloc_wrap:    hook.Locked_Allocator,
	}
	job := Count_Job{src = src, out_recs = out_recs, docs = docs, clear_partial = clear_partial, base_rec_idx = base_rec_idx, opts = each_opts, slots = slots}
	hook.locked_allocator_init(&job.alloc_wrap, each_opts.allocator)

	worker_fn :: proc(arg: rawptr, k: int) {
		j := (^Count_Job)(arg)
		lalloc := hook.locked_allocator(&j.alloc_wrap)
		wctx := j.opts.workers.init(j.opts.eval_ctx, k, lalloc) if j.opts.workers.init != nil else j.opts.eval_ctx
		defer if j.opts.workers.fini != nil {
			j.opts.workers.fini(j.opts.eval_ctx, k, wctx)
		}
		doc_val := j.docs[k]
		if j.clear_partial && doc_val.partial != nil {
			doc_val.partial = nil
		}
		cnt, err := j.opts.eval_each_count(wctx, &doc_val, make_record_meta(j.opts, j.base_rec_idx + u64(k), j.out_recs[k], record_slice(j.src, j.out_recs[k])))
		j.slots[k] = {count = cnt, err = err}
	}
	tape.fan_each(each_opts.runner, len(out_recs), worker_fn, &job)
	for s in slots {
		res.records += 1
		if s.err != .None {
			res.err, res.tainted = s.err, s.err == .Tainted
			return total, res
		}
		total += s.count
	}
	return total, res
}

// Opens a zero-copy `.Elements` reader positioned directly at `src[lo:hi]` (interior part ending at `,`)
// or `src[lo:hi + 1]` (last part ending at `]`), avoiding full-payload allocation and copy.
@(private = "file", rodata)
SPINE_PRIME_ARRAY := [?]u8{'[', '0', ',', '0', ']'}

@(private)
open_spine_part_records :: proc(
	src: []u8,
	lo, hi: int,
	is_last: bool,
	spec: json.Spec,
	dups: tape.Duplicates,
	alloc: runtime.Allocator,
) -> (lr: json.Records, ok: bool) {
	lr = json.records_open(SPINE_PRIME_ARRAY[:], .Elements, spec, {dups = dups})
	if lr.err != nil {
		tape.destroy_records(&lr)
		return {}, false
	}
	prime_rec: [1]tape.Record = ---
	prime_ans: [1]tape.Span_Answer = ---
	if json.records_find(&lr, nil, prime_rec[:], prime_ans[:], {}, alloc) != 1 || lr.err != nil {
		tape.destroy_records(&lr)
		return {}, false
	}
	lr.src = src[:hi + 1] if is_last else src[:hi]
	lr.pos = u64(lo)
	lr.at = .Open
	lr.index = 0
	lr.err = nil
	lr.frame.record = false
	lr.frame.given = false
	lr.frame.from = u64(lo)
	lr.frame.room[0].passed = 0
	return lr, true
}

@(private = "file")
skip_jsonc_ws_comments :: proc "contextless" (src: []u8, pos, hi: int, json5 := false) -> bool #no_bounds_check {
	p := pos
	for p < hi {
		switch src[p] {
		case ' ', '\t', '\r', '\n':
			p += 1
		case 0x0b, 0x0c:
			if !json5 {
				return false
			}
			p += 1
		case '/':
			if p + 1 >= hi {
				return false
			}
			if src[p + 1] == '/' {
				p += 2
				for p < hi && src[p] != '\n' && src[p] != '\r' {
					if json5 && src[p] == 0xe2 && p + 2 < hi && src[p + 1] == 0x80 && (src[p + 2] | 1) == 0xa9 {
						p += 3
						break
					}
					p += 1
				}
			} else if src[p + 1] == '*' {
				p += 2
				closed := false
				for p + 1 < hi {
					if src[p] == '*' && src[p + 1] == '/' {
						p += 2
						closed = true
						break
					}
					p += 1
				}
				if !closed {
					return false
				}
			} else {
				return false
			}
		case 0xc2:
			if json5 && p + 1 < hi && src[p + 1] == 0xa0 {
				p += 2
			} else {
				return false
			}
		case 0xe1:
			if json5 && p + 2 < hi && src[p + 1] == 0x9a && src[p + 2] == 0x80 {
				p += 3
			} else {
				return false
			}
		case 0xe2:
			if json5 && p + 2 < hi && (src[p + 1] == 0x80 && (src[p + 2] - 0x80 <= 0x0a || src[p + 2] == 0xa8 || src[p + 2] == 0xa9 || src[p + 2] == 0xaf) || src[p + 1] == 0x81 && src[p + 2] == 0x9f) {
				p += 3
			} else {
				return false
			}
		case 0xe3:
			if json5 && p + 2 < hi && src[p + 1] == 0x80 && src[p + 2] == 0x80 {
				p += 3
			} else {
				return false
			}
		case 0xef:
			if json5 && p + 2 < hi && src[p + 1] == 0xbb && src[p + 2] == 0xbf {
				p += 3
			} else {
				return false
			}
		case:
			return false
		}
	}
	return true
}

@(private)
spine_part_ended_cleanly :: proc "contextless" (src: []u8, lr: ^json.Records, hi: int, is_last: bool, records: u64, spec: json.Spec) -> bool #no_bounds_check {
	if records == 0 {
		return is_last && (spec == .Jsonc || spec == .Json5) && lr.err == nil
	}
	if is_last {
		return lr.err == nil
	}
	f, is_fault := lr.err.(tape.Fault)
	if !is_fault || f.kind != .Truncated || f.at != u64(hi) {
		return false
	}
	if lr.pos > u64(hi) {
		return false
	}
	if spec == .Jsonc || spec == .Json5 {
		return skip_jsonc_ws_comments(src, int(lr.pos), hi, spec == .Json5)
	}
	base := raw_data(src)
	return kernel.skip_ws(base[lr.pos:], base[hi:]) == base[hi:]
}
