package engine

import "base:runtime"
import "stury:formats/json"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/query"

// Coarse 3-wave JSON/JSONC/JSON5 spine parallelization: parallel quote/depth scan, parallel top-level
// comma partitioning, and wave-bounded zero-copy chunk evaluation with deterministic ordered output.

@(private = "file")
Spine_Quote_Chunk :: struct #align(tape.CACHE_LINE) {
	lo, hi:          int,
	q:               Spine_Quotes,
	js:              Spine_Jsonc_Summary,
	entry_state:     Spine_Lex_State,
	entry_depth:     int,
	comma_rel:       int,
	trailing_commas: u64,
}

@(private = "file")
Spine_Part :: struct {
	lo, hi:   int,
	base_idx: u64,
}

// Coarse 3-wave `.Spine_Parallel` execution for strict JSON, JSONC, and JSON5 arrays.
@(private)
exec_spine_coarse_parallel :: proc(
	plan: ^query.Plan,
	dec: ^Decision,
	src: []u8,
	opts: ^Exec_Options,
	is_length, is_count, is_gather: bool,
	gather_cb: Spine_Collect_Proc,
) -> (res: Exec_Result, handled: bool) {
	if dec.keep_origins {
		return {}, false
	}
	jspec, is_json := dec.spec.(json.Spec)
	if !is_json {
		return {}, false
	}
	is_commented := jspec == .Jsonc || jspec == .Json5
	is_json5 := jspec == .Json5
	sp := &plan.hints.split
	at, _, sok := json.spine(src, jspec)
	if !sok || int(at) + 1 >= len(src) {
		return {}, false
	}
	inner := src[at + 1:]
	n_inner := len(inner)
	threads, rok := tape.runner_ready(opts.runner)
	if !rok {
		return {}, false
	}
	workers := threads + 1
	wave_parts := clamp(workers * 6, 16, tape.MAX_RECORD_CHUNKS)
	chunk_min := max(min(SPINE_PARALLEL_FROM / 16, 16384), 2048)
	want: int
	if !is_gather && n_inner > COARSE_WAVE_BYTES + COARSE_WAVE_BYTES / 2 {
		n_waves := max(n_inner / COARSE_WAVE_BYTES, 2)
		want = min(n_waves * wave_parts, n_inner / chunk_min, 1024)
	} else {
		want = min(wave_parts, n_inner / chunk_min)
	}
	if want < 2 {
		return {}, false
	}

	stack_qchunks: [tape.MAX_RECORD_CHUNKS]Spine_Quote_Chunk
	qchunks, qchunks_heap, qerr := stack_or_heap_slice(stack_qchunks[:], want, opts.allocator)
	if qerr != nil {
		return {err = .No_Memory, read_err = qerr}, true
	}
	defer if qchunks_heap != nil {
		delete(qchunks_heap, opts.allocator)
	}
	qnc, lo := 0, 0
	for k in 0 ..< want {
		hi := n_inner if k == want - 1 else max(lo, n_inner * (k + 1) / want)
		if k < want - 1 && hi < n_inner && hi > lo {
			if is_commented {
				if nl := kernel.index_byte(inner[hi:min(hi + 4096, n_inner)], '\n'); nl >= 0 {
					hi += nl + 1
				} else {
					for hi < n_inner && hi > lo && (inner[hi - 1] == '\\' || inner[hi - 1] == '/' || inner[hi - 1] == '*') {
						hi += 1
					}
					if is_json5 {
						for hi < n_inner && (inner[hi] & 0xc0) == 0x80 {
							hi += 1
						}
					}
				}
			} else {
				for hi < n_inner && hi > lo && inner[hi - 1] == '\\' {
					hi += 1
				}
			}
		}
		if hi > lo {
			qchunks[qnc] = {lo = lo, hi = hi}
			qnc += 1
			lo = hi
		}
		if lo >= n_inner {
			break
		}
	}
	if qnc < 2 {
		return {}, false
	}

	tier := kernel.tier()

	Quote_Job :: struct {
		inner:        []u8,
		chunks:       []Spine_Quote_Chunk,
		tier:         kernel.Tier,
		is_commented: bool,
		is_json5:     bool,
	}
	qjob := Quote_Job{inner = inner, chunks = qchunks[:qnc], tier = tier, is_commented = is_commented, is_json5 = is_json5}
	tape.fan_each(opts.runner, qnc, proc(arg: rawptr, k: int) {
		j := (^Quote_Job)(arg)
		c := &j.chunks[k]
		if j.is_json5 {
			c.js = spine_jsonc_scan(j.tier, j.inner[c.lo:c.hi], .Out, true)
		} else if j.is_commented {
			c.js = spine_jsonc_scan(j.tier, j.inner[c.lo:c.hi], .Out, false)
		} else {
			c.q = spine_quote_run(j.tier, j.inner[c.lo:c.hi])
		}
	}, &qjob)

	close_chunk := -1
	if is_commented {
		state := Spine_Lex_State.Out
		depth := 0
		for k in 0 ..< qnc {
			c := &qchunks[k]
			c.entry_state, c.entry_depth = state, depth
			if state != .Out {
				c.js = spine_jsonc_scan(tier, inner[c.lo:c.hi], state, true) if is_json5 else spine_jsonc_scan(tier, inner[c.lo:c.hi], state, false)
			}
			if depth + c.js.low < 0 {
				close_chunk = k
				break
			}
			depth += c.js.depth
			state = c.js.end_state
			if k < qnc - 1 && c.hi < n_inner {
				last := inner[c.hi - 1]
				if last == '\\' || last == '/' || last == '*' ||
				   (is_json5 && (last == 0xe2 || (c.hi >= c.lo + 2 && inner[c.hi - 2] == 0xe2 && last == 0x80))) {
					return {}, false
				}
			}
		}
	} else {
		quoted, depth := false, 0
		for k in 0 ..< qnc {
			c := &qchunks[k]
			c.entry_state, c.entry_depth = .Quoted if quoted else .Out, depth
			g := 1 if quoted else 0
			if depth + c.q.low[g] < 0 {
				close_chunk = k
				break
			}
			depth += c.q.depth[g]
			quoted = quoted != c.q.quoted
			if k < qnc - 1 && c.q.odd {
				return {}, false
			}
		}
	}
	if close_chunk < 0 {
		return {}, false
	}
	cc := qchunks[close_chunk]
	close_rel: int
	is_arr_close: bool
	if is_json5 {
		close_rel, is_arr_close = find_spine_close(inner[cc.lo:cc.hi], cc.entry_depth, cc.entry_state, true, true)
	} else if is_commented {
		close_rel, is_arr_close = find_spine_close(inner[cc.lo:cc.hi], cc.entry_depth, cc.entry_state, true, false)
	} else {
		close_rel, is_arr_close = find_spine_close(inner[cc.lo:cc.hi], cc.entry_depth, cc.entry_state, false, false)
	}
	if close_rel < 0 || !is_arr_close {
		return {}, false
	}
	close_inner_off := cc.lo + close_rel
	abs_close := int(at + 1) + close_inner_off

	shell_len := int(at) + 2 + len(src) - (abs_close + 1)
	if shell_len > max(len(src) / 2, 1 << 20) {
		return {}, false
	}
	shell, sh_err := make([]u8, shell_len, opts.allocator)
	if sh_err != nil {
		return {err = .No_Memory, read_err = sh_err}, true
	}
	defer delete(shell, opts.allocator)
	copy(shell, src[:at])
	shell[at], shell[at + 1] = '[', ']'
	copy(shell[at + 2:], src[abs_close + 1:])

	v_opts := json.Options{dups = opts.read.dups, runner = opts.runner}
	if json.validate(shell, jspec, v_opts) != nil {
		return {}, false
	}
	prefix_dem, prefix_derr := tape.demand_of({sp.prefix}, {.Exists}, allocator = opts.allocator)
	if prefix_derr != nil {
		return {}, false
	}
	defer tape.destroy_demand(&prefix_dem)
	prefix_doc, prefix_serr := json.scan(shell, &prefix_dem, jspec, {stop_early = true}, v_opts, opts.allocator)
	defer tape.destroy_document(&prefix_doc)
	if prefix_serr != nil {
		return {}, false
	}
	if node, pres, ok := tape.answer({doc = &prefix_doc}, 0, 0); !ok || pres != .Found || prefix_doc.nodes[node].kind != .Array || prefix_doc.nodes[node].lo != at {
		return {}, false
	}

	Comma_Job :: struct {
		inner:           []u8,
		chunks:          []Spine_Quote_Chunk,
		close_inner_off: int,
		tier:            kernel.Tier,
		is_commented:    bool,
		is_json5:        bool,
	}
	cjob := Comma_Job{inner = inner, chunks = qchunks[:close_chunk + 1], close_inner_off = close_inner_off, tier = tier, is_commented = is_commented, is_json5 = is_json5}
	tape.fan_each(opts.runner, close_chunk + 1, proc(arg: rawptr, k: int) {
		j := (^Comma_Job)(arg)
		c := &j.chunks[k]
		hi := j.close_inner_off if k == len(j.chunks) - 1 else c.hi
		if hi <= c.lo {
			c.comma_rel, c.trailing_commas = -1, 0
			return
		}
		if j.is_json5 {
			c.comma_rel, c.trailing_commas = spine_jsonc_commas(j.tier, j.inner[c.lo:hi], c.entry_state, c.entry_depth, true)
		} else if j.is_commented {
			c.comma_rel, c.trailing_commas = spine_jsonc_commas(j.tier, j.inner[c.lo:hi], c.entry_state, c.entry_depth, false)
		} else {
			c.comma_rel, c.trailing_commas = spine_scan_commas(j.tier, j.inner[c.lo:hi], c.entry_state == .Quoted, c.entry_depth)
		}
	}, &cjob)

	stack_parts: [tape.MAX_RECORD_CHUNKS + 1]Spine_Part
	parts, parts_heap, perr := stack_or_heap_slice(stack_parts[:], close_chunk + 2, opts.allocator)
	if perr != nil {
		return {err = .No_Memory, read_err = perr}, true
	}
	defer if parts_heap != nil {
		delete(parts_heap, opts.allocator)
	}
	np, prev := 0, int(at) + 1
	acc, pending_elem := u64(0), u64(0)
	for k in 0 ..= close_chunk {
		if crel := qchunks[k].comma_rel; crel >= 0 {
			cabs := int(at + 1) + qchunks[k].lo + crel
			parts[np] = {lo = prev, hi = cabs, base_idx = acc}
			acc += pending_elem + 1
			np += 1
			prev = cabs + 1
			pending_elem = qchunks[k].trailing_commas
		}
	}
	parts[np] = {lo = prev, hi = abs_close, base_idx = acc}
	np += 1
	if np < 2 {
		return {}, false
	}

	use_partial := false
	dem: tape.Demand
	dem_owned := false
	if !is_count {
		use_partial = dec.entry.supports_scan && sp.each_demand.mode == .Partial
		derr: runtime.Allocator_Error
		dem, dem_owned, derr = prepare_demand(&sp.each_demand if use_partial else nil, dec.keep_facts || !use_partial, opts.allocator)
		if derr != nil {
			return {err = .No_Memory, read_err = derr}, true
		}
	}
	defer if dem_owned {
		tape.destroy_demand(&dem)
	}

	collect_compact := sp.kind == .Collect && opts.spine_collect_compact && !sp.has_tail
	if is_gather && !collect_compact && gather_cb == nil {
		return {}, false
	}
	// Stream balanced waves incrementally for `.Stream` and `.Length` to bound peak RSS while keeping full per-wave parallelism.
	use_waves := !is_gather
	max_wave_parts := wave_parts + wave_parts / 2
	slot_count := min(np, max_wave_parts) if use_waves else np

	slots, serr := coarse_slots_make(slot_count, opts.allocator, {})
	if serr != nil {
		return {err = .No_Memory, read_err = serr}, true
	}
	defer coarse_slots_destroy(slots, opts.allocator)

	Spine_Eval_Job :: struct {
		dec:             ^Decision,
		sp:              ^query.Per_Element_Split,
		src:             []u8,
		jspec:           json.Spec,
		dem:             ^tape.Demand,
		clear_partial:   bool,
		opts:            ^Exec_Options,
		parts:           []Spine_Part,
		slots:           []Coarse_Chunk_Slot,
		wave_base:       int,
		total_parts:     int,
		is_length:       bool,
		is_count:        bool,
		is_gather:       bool,
		collect_compact: bool,
		alloc_wrap:      hook.Locked_Allocator,
	}

	job := Spine_Eval_Job{
		dec             = dec,
		sp              = sp,
		src             = src,
		jspec           = jspec,
		dem             = &dem,
		clear_partial   = !use_partial,
		opts            = opts,
		parts           = parts[:np],
		slots           = slots,
		total_parts     = np,
		is_length       = is_length,
		is_count        = is_count,
		is_gather       = is_gather,
		collect_compact = collect_compact,
	}
	hook.locked_allocator_init(&job.alloc_wrap, opts.allocator)
	lalloc_init := hook.locked_allocator(&job.alloc_wrap)
	for &s in slots {
		coarse_chunk_slot_init_alloc(&s, lalloc_init)
	}

	Spine_Emit_Ctx :: struct {
		slot:            ^Coarse_Chunk_Slot,
		collect_compact: bool,
		store_slices:    bool,
	}

	spine_chunk_emit_fn :: proc(data: rawptr, bytes: []u8) -> bool {
		sc := (^Spine_Emit_Ctx)(data)
		slot := sc.slot
		if sc.collect_compact {
			trimmed := bytes[:len(bytes) - 1] if (len(bytes) > 0 && bytes[len(bytes) - 1] == '\n') else bytes
			if slot.item_count > 0 {
				if _, aerr := append(&slot.out_buf, ','); aerr != nil {
					slot.err, slot.read_err = .No_Memory, aerr
					return false
				}
			}
			if _, aerr := append(&slot.out_buf, ..trimmed); aerr != nil {
				slot.err, slot.read_err = .No_Memory, aerr
				return false
			}
			slot.item_count += 1
			slot.emitted_items += 1
			return true
		}
		off := len(slot.out_buf)
		if _, aerr := append(&slot.out_buf, ..bytes); aerr != nil {
			slot.err, slot.read_err = .No_Memory, aerr
			return false
		}
		if sc.store_slices && !slot_push_slice(slot, off, len(bytes)) {
			return false
		}
		slot.emitted_items += 1
		return true
	}

	run_part :: proc(arg: rawptr, k: int) {
		j := (^Spine_Eval_Job)(arg)
		lalloc := hook.locked_allocator(&j.alloc_wrap)
		part_idx := j.wave_base + k
		slot := &j.slots[k]
		p := j.parts[part_idx]
		plen := p.hi - p.lo
		is_last := part_idx == j.total_parts - 1
		store_slices := (j.is_gather && !j.collect_compact) || (!j.is_length && !j.is_gather && !j.opts.coalesce_emit)
		if !j.is_length {
			want_cap := max(plen * (2 if j.opts.fast_json_each == .Pretty2 else 1), 256)
			if !reserve_slot_buf(&slot.out_buf, want_cap, &slot.err, &slot.read_err) {
				return
			}
		}

		lr, open_ok := open_spine_part_records(j.src, p.lo, p.hi, is_last, j.jspec, j.opts.read.dups, lalloc)
		if !open_ok {
			slot.read_err_fallback = true
			slot.read_err = tape.Fault{at = u64(p.lo), kind = .Bad_Char}
			return
		}
		defer tape.destroy_records(&lr)

		if j.is_count {
			bad: [1]tape.Record = ---
			nbad := json.records_validate(&lr, bad[:], lalloc)
			count := u64(lr.index)
			slot.records = count
			slot.item_count = count
			if nbad > 0 {
				slot.read_err_fallback = true
				slot.read_err = bad[0].err
				return
			}
			if !spine_part_ended_cleanly(j.src, &lr, p.hi, is_last, count, j.jspec) {
				slot.read_err_fallback = true
				slot.read_err = lr.err if lr.err != nil else tape.Fault{at = u64(p.hi), kind = .Bad_Char}
			}
			return
		}

		wctx := j.opts.eval_each_ctx
		has_wctx := false
		defer if has_wctx && j.opts.workers.init != nil && j.opts.workers.fini != nil {
			j.opts.workers.fini(j.opts.eval_each_ctx, part_idx, wctx)
		}

		sc := Spine_Emit_Ctx{slot = slot, collect_compact = j.collect_compact, store_slices = store_slices}
		track_stats := j.opts.stats != nil
		local_idx := u64(0)
		out_recs: [RECORD_BATCH_SIZE]tape.Record = ---
		docs: [RECORD_BATCH_SIZE]tape.Document = ---
		for {
			t_parse := stats_tick_now() if track_stats else {}
			n := json.records_scan(&lr, j.dem, out_recs[:], docs[:], {}, lalloc)
			if track_stats {
				slot.parse_ms += stats_tick_ms(t_parse)
			}
			if n == 0 {
				break
			}
			for i in 0 ..< n {
				r_info := out_recs[i]
				if r_info.err != nil {
					if tape_err_kind(r_info.err) == .No_Memory {
						slot.err, slot.read_err = .No_Memory, r_info.err
					} else {
						slot.read_err_fallback = true
						slot.read_err = r_info.err
					}
					return
				}
				slot.records += 1
				if track_stats {
					slot.nodes_built += u64(len(docs[i].nodes))
				}
				raw := record_slice(j.src, r_info)
				rec_idx := p.base_idx + local_idx
				local_idx += 1

				if !j.is_length && !j.sp.has_each && can_fast_json_doc(j.dec, &docs[i], j.opts.fast_json_each, j.opts) {
					off := len(slot.out_buf)
					if j.collect_compact && slot.item_count > 0 {
						if _, aerr := append(&slot.out_buf, ','); aerr != nil {
							slot.err, slot.read_err = .No_Memory, aerr
							return
						}
					}
					t_fast := stats_tick_now() if track_stats else {}
					if append_fast_json_doc(&slot.out_buf, &docs[i], .Compact if j.is_gather else j.opts.fast_json_each, !j.is_gather) {
						if track_stats {
							slot.eval_ms += stats_tick_ms(t_fast)
							slot.matched += 1
						}
						if j.collect_compact {
							slot.item_count += 1
						} else if store_slices && !slot_push_slice(slot, off, len(slot.out_buf) - off) {
							return
						}
						slot.emitted_items += 1
						k := docs[i].nodes[0].kind if len(docs[i].nodes) > 0 else tape.Kind.Null
						slot.has_last, slot.last_falsy = true, k == .Null || k == .False
						continue
					}
					resize(&slot.out_buf, off)
				}

				if !has_wctx {
					if j.opts.workers.init != nil {
						wctx = j.opts.workers.init(j.opts.eval_each_ctx, part_idx, lalloc)
					}
					has_wctx = true
				}
				doc_val := docs[i]
				if j.clear_partial && doc_val.partial != nil {
					doc_val.partial = nil
				}
				meta := make_record_meta(j.opts, rec_idx, r_info, raw)
				if j.is_length {
					t_eval := stats_tick_now() if track_stats else {}
					cnt, cerr := j.opts.eval_each_count(wctx, &doc_val, meta)
					if track_stats {
						slot.eval_ms += stats_tick_ms(t_eval)
					}
					if cerr != .None {
						slot.err, slot.tainted = cerr, cerr == .Tainted
						return
					}
					slot.item_count += cnt
					if track_stats && cnt > 0 {
						slot.matched += 1
					}
					continue
				}
				slot.has_last = false
				before_emitted := slot.emitted_items if track_stats else 0
				t_eval := stats_tick_now() if track_stats else {}
				eval_err := j.opts.eval_each(wctx, &doc_val, meta, Emitter{fn = spine_chunk_emit_fn, data = &sc})
				if track_stats {
					slot.eval_ms += stats_tick_ms(t_eval)
				}
				if slot.err == .No_Memory {
					return
				}
				if eval_err != .None {
					slot.err, slot.tainted = eval_err, eval_err == .Tainted
					return
				}
				if track_stats && slot.emitted_items > before_emitted {
					slot.matched += 1
				}
			}
		}
		if !spine_part_ended_cleanly(j.src, &lr, p.hi, is_last, slot.records, j.jspec) {
			slot.read_err_fallback = true
			if slot.read_err == nil {
				slot.read_err = lr.err if lr.err != nil else tape.Fault{at = u64(p.hi), kind = .Bad_Char}
			}
		}
	}

	wave_max := max_wave_parts if use_waves else np
	wave_step := wave_parts if use_waves else np
	total_count := u64(0)
	total_items := 0
	for wave_base := 0; wave_base < np; {
		rem := np - wave_base
		wave_n := rem if rem <= wave_max else wave_step
		if wave_base > 0 {
			for k in 0 ..< wave_n {
				coarse_chunk_slot_reset(&slots[k])
			}
		}
		job.wave_base = wave_base
		tape.fan_each(opts.runner, wave_n, run_part, &job)
		wave_base += wave_n

		for k in 0 ..< wave_n {
			slot := &slots[k]
			if slot.err == .No_Memory {
				if k + 1 < wave_n { notify_worker_fallback(opts, opts.file_index, u64(parts[job.wave_base + k + 1].lo)) }
				res.err, res.read_err = .No_Memory, slot.read_err
				return res, true
			}
			if slot.read_err_fallback && res.emitted == 0 {
				notify_worker_fallback(opts, opts.file_index, 0)
				return {}, false
			}
		}

		for k in 0 ..< wave_n {
			slot := &slots[k]
			res.records += slot.records
			flush_coarse_slot_stats(opts, slot)
			if !is_length && !is_gather {
				if !emit_coarse_slot_buf(slot, opts.coalesce_emit, opts.emit, &res) {
					if k + 1 < wave_n { notify_worker_fallback(opts, opts.file_index, u64(parts[job.wave_base + k + 1].lo)) }
					return res, true
				}
				if slot.read_err_fallback {
					if k + 1 < wave_n { notify_worker_fallback(opts, opts.file_index, u64(parts[job.wave_base + k + 1].lo)) }
					res.records += 1
					res.bad_records += 1
					res.err, res.read_err = tape_err_kind(slot.read_err), slot.read_err
					return res, true
				}
			}
			if slot.err != .None {
				if slot.err == .Tainted && res.emitted == 0 && (opts.rerun_whole_on_taint || dec.rerun_safe) {
					return spine_fallback_whole(dec, src, opts, reran = true), true
				}
				if k + 1 < wave_n { notify_worker_fallback(opts, opts.file_index, u64(parts[job.wave_base + k + 1].lo)) }
				res.err, res.read_err, res.write_err = slot.err, slot.read_err, slot.write_err
				res.tainted ||= slot.tainted
				return res, true
			}
			if is_length {
				total_count += slot.item_count
			} else if is_gather && !collect_compact {
				total_items += len(slot.offs)
			}
		}
	}

	if is_length {
		finish_emit_total(total_count, opts, &res)
		return res, true
	}
	if !is_gather {
		return res, true
	}
	if collect_compact {
		open_b, comma_b, close_nl := [1]u8{'['}, [1]u8{','}, [2]u8{']', '\n'}
		if !emit_bytes(opts.emit, open_b[:]) {
			res.err = .Stopped
			return res, true
		}
		need_sep := false
		for &slot in slots {
			if slot.item_count == 0 {
				continue
			}
			if (need_sep && !emit_bytes(opts.emit, comma_b[:])) || (len(slot.out_buf) > 0 && !emit_bytes(opts.emit, slot.out_buf[:])) {
				res.err = .Stopped
				return res, true
			}
			need_sep = true
		}
		if !emit_bytes(opts.emit, close_nl[:]) {
			res.err = .Stopped
			return res, true
		}
		res.emitted = 1
		res.has_last, res.last_falsy = true, false
		return res, true
	}

	item_outputs, io_err := make([][]u8, total_items, opts.allocator)
	if io_err != nil {
		res.err, res.read_err = .No_Memory, io_err
		return res, true
	}
	defer delete(item_outputs, opts.allocator)
	idx := 0
	for &slot in slots {
		for k in 0 ..< len(slot.offs) {
			item_outputs[idx] = slot.out_buf[slot.offs[k]:][:slot.lens[k]]
			idx += 1
		}
	}
	finish_spine_gather(item_outputs, gather_cb, opts, &res)
	return res, true
}

// Opens a zero-copy `.Elements` reader positioned directly at `src[lo:hi]` (interior part ending at `,`)
// or `src[lo:hi + 1]` (last part ending at `]`), avoiding full-payload allocation and copy.
@(private = "file", rodata)
SPINE_PRIME_ARRAY := [?]u8{'[', '0', ',', '0', ']'}

@(private = "file")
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
	if json.records_next(&lr, prime_rec[:], alloc) != 1 || lr.err != nil {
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
spine_part_ended_cleanly :: proc "contextless" (src: []u8, lr: ^json.Records, hi: int, is_last: bool, records: u64, spec: json.Spec) -> bool #no_bounds_check {
	if records == 0 {
		return is_last && (spec == .Jsonc || spec == .Json5) && lr.err == nil
	}
	if is_last {
		return lr.err == nil
	}
	f, is_fault := lr.err.(tape.Fault)
	if !is_fault || f.kind != .Truncated || f.at != u64(hi) || lr.pos > u64(hi) {
		return false
	}
	return json.is_trivia_only(src[lr.pos:hi], spec)
}
