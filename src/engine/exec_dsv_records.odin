package engine

import "base:runtime"
import "core:io"
import "stury:formats/dsv"
import "stury:formats/json"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/query"

// Generic DSV wave runner (`run_dsv_slot_waves`), coarse parallel DSV record execution
// (`exec_dsv_records_coarse_parallel`), and direct CSV/TSV -> JSON serialization (`exec_dsv_fast_json_parallel`).

@(private = "file")
Dsv_Wave_State :: struct {
	win_lo:   u64,
	first_hi: u64,
	first_nc: int,
	wave_idx: int,
}

@(private = "file")
dsv_next_wave :: proc(
	ws: ^Dsv_Wave_State,
	src: []u8,
	runner: ^tape.Runner,
	chunks: []tape.Record_Chunk,
) -> (wave_n: int, win_hi: u64, ok: bool) {
	if ws.wave_idx == 0 {
		return ws.first_nc, ws.first_hi, true
	}
	win_hi = next_delim_wave(src, ws.win_lo, '\n', DSV_WAVE_BYTES)
	wave_n = cut_dsv_wave_chunks(src, ws.win_lo, win_hi, runner, chunks)
	return wave_n, win_hi, wave_n > 0
}

// Resolves split multi-line quoted CSV cells after a speculative unquoted parallel wave pass,
// extending only the split record's chunk to its unquoted LF seam and re-running at most the affected chunks.
@(private = "file")
resolve_csv_splits :: proc(
	src: []u8,
	win_hi: ^u64,
	delim: u8,
	chunks: []tape.Record_Chunk,
	ctx: rawptr,
	$is_bad: proc(ctx: rawptr, k: int) -> (bad: bool, fail_pos: u64),
	$clear_slot: proc(ctx: rawptr, k: int),
	$rerun_slot: proc(ctx: rawptr, k: int),
) {
	wave_n := len(chunks)
	k := 0
	for k < wave_n {
		bad, fail_pos := is_bad(ctx, k)
		if !bad {
			k += 1
			continue
		}
		if fail_pos < chunks[k].lo || fail_pos >= chunks[k].hi {
			break
		}
		line_end := dsv.csv_record_end(src[:win_hi^], int(fail_pos), delim)
		cross_wave := line_end >= int(win_hi^) && win_hi^ < u64(len(src))
		seam: u64
		m: int
		if cross_wave {
			full_end := dsv.csv_record_end(src, int(fail_pos), delim)
			if full_end >= len(src) || u64(full_end + 1) - win_hi^ > DSV_WAVE_BYTES {
				break
			}
			seam = u64(full_end + 1)
			m = wave_n
		} else {
			if line_end < int(chunks[k].hi) || line_end >= int(win_hi^) {
				break
			}
			seam = u64(line_end + 1)
			m = k + 1
			for m < wave_n && seam > chunks[m].hi {
				m += 1
			}
			if m >= wave_n {
				break
			}
		}
		chunks[k].hi = seam
		chunks[k].end_pos = seam
		clear_slot(ctx, k)
		rerun_slot(ctx, k)
		if still_bad, _ := is_bad(ctx, k); still_bad {
			break
		}
		for j in k + 1 ..< m {
			chunks[j].lo, chunks[j].hi, chunks[j].end_pos = seam, seam, seam
			clear_slot(ctx, j)
		}
		if cross_wave {
			win_hi^ = seam
			break
		}
		if seam < chunks[m].hi {
			chunks[m].lo = seam
			clear_slot(ctx, m)
			rerun_slot(ctx, m)
			k = m
		} else {
			chunks[m].lo, chunks[m].hi, chunks[m].end_pos = seam, seam, seam
			clear_slot(ctx, m)
			k = m + 1
		}
	}
}

@(private = "file")
resolve_csv_wave_astray :: proc(
	src: []u8,
	win_hi: ^u64,
	delim: u8,
	ctx: ^Dsv_Wave_Ctx($J),
	$WORKER: proc(arg: rawptr, k: int),
) {
	is_bad :: proc(raw: rawptr, k: int) -> (bool, u64) {
		s := &(^Dsv_Wave_Ctx(J))(raw).slots[k]
		return s.astray || s.err != .None, s.end_pos if s.astray else 0
	}
	clear_slot :: proc(raw: rawptr, k: int) {
		dsv_slot_reset(&(^Dsv_Wave_Ctx(J))(raw).slots[k])
	}
	rerun_slot :: proc(raw: rawptr, k: int) {
		WORKER(raw, k)
	}
	resolve_csv_splits(src, win_hi, delim, ctx.chunks, ctx, is_bad, clear_slot, rerun_slot)
}

@(private)
Dsv_Wave_Ctx :: struct($J: typeid) {
	job:         ^J,
	chunks:      []tape.Record_Chunk,
	slots:       []Dsv_Slot,
	serial:      bool,
	serial_step: int,
}

@(private = "file")
emit_dsv_slot :: #force_inline proc(
	slot: ^Dsv_Slot,
	chunk_lo: u64,
	need_header: bool,
	header_emitted: ^bool,
	hdr_buf: ^[dynamic]u8,
	pr: ^query.Projection_Template,
	hdr_names: []string,
	opts: ^Exec_Options,
	res: ^Exec_Result,
) -> (tail_pos: u64, handled: bool, done: bool) {
	if slot.astray || (slot.first_bom && res.emitted == 0 && !header_emitted^) {
		if res.emitted == 0 {
			return 0, false, true
		}
		return chunk_lo, true, true
	}
	if slot.err != .None {
		res.err, res.read_err, res.write_err = slot.err, slot.rerr, slot.werr
		return 0, true, true
	}
	if len(slot.buf) > 0 {
		if need_header && !header_emitted^ {
			hok, herr := emit_direct_header(need_header, header_emitted, hdr_buf, pr, opts.direct_out, opts.direct_append_nl, opts.emit, &res.emitted, hdr_names)
			if !hok {
				finish_projected_error(res, herr, false)
				return 0, true, true
			}
		}
		if !emit_bytes(opts.emit, slot.buf[:]) {
			res.err = .Stopped
			return 0, true, true
		}
		res.emitted += slot.emitted
		if slot.has_last {
			res.has_last = true
			res.last_falsy = slot.last_falsy
		}
	}
	res.records += slot.records
	return 0, true, false
}

@(private)
run_dsv_slot_waves :: proc(
	src: []u8,
	data_start: u64,
	dspec: dsv.Spec,
	delim: u8,
	runner: ^tape.Runner,
	opts: ^Exec_Options,
	job: ^$J,
	$WORKER: proc(arg: rawptr, k: int),
	need_header: bool,
	pr: ^query.Projection_Template,
	hdr_names: []string,
) -> (res: Exec_Result, tail_pos: u64, handled: bool) {
	if data_start >= u64(len(src)) {
		return {}, 0, true
	}

	hdr_buf: [dynamic]u8
	hdr_buf.allocator = opts.allocator
	defer delete(hdr_buf)
	header_emitted := false

	first_hi := u64(len(src))
	chunks: [tape.MAX_RECORD_CHUNKS]tape.Record_Chunk = ---
	nc := 0
	if runner != nil && runner.threads > 0 && len(src) - int(data_start) >= max(RECORDS_PARALLEL_FROM, 4096) {
		first_hi = next_delim_wave(src, data_start, '\n', DSV_WAVE_BYTES)
		nc = cut_dsv_wave_chunks(src, data_start, first_hi, runner, chunks[:])
	}
	if nc < 2 {
		slots_one: [1]Dsv_Slot
		defer dsv_slot_destroy(&slots_one[0])
		chunks[0] = {lo = data_start, hi = u64(len(src))}
		ctx := Dsv_Wave_Ctx(J){
			job         = job,
			chunks      = chunks[:1],
			slots       = slots_one[:],
			serial      = true,
			serial_step = DSV_SERIAL_CHUNK_BYTES,
		}
		for chunks[0].lo < u64(len(src)) {
			dsv_slot_reset(&slots_one[0])
			WORKER(&ctx, 0)
			if tp, h, done := emit_dsv_slot(&slots_one[0], chunks[0].lo, need_header, &header_emitted, &hdr_buf, pr, hdr_names, opts, &res); done {
				return res if h else {}, tp, h
			}
			if slots_one[0].end_pos <= chunks[0].lo {
				break
			}
			chunks[0].lo = slots_one[0].end_pos
		}
		return res, 0, true
	}

	max_slots := nc if first_hi == u64(len(src)) else tape.MAX_RECORD_CHUNKS
	slots, serr := make([]Dsv_Slot, max_slots, opts.allocator)
	if serr != nil {
		return {err = .No_Memory, read_err = serr}, 0, true
	}
	defer {
		for &s in slots { dsv_slot_destroy(&s) }
		delete(slots, opts.allocator)
	}

	ctx := Dsv_Wave_Ctx(J){job = job, slots = slots}
	ws := Dsv_Wave_State{win_lo = data_start, first_hi = first_hi, first_nc = nc}
	for ws.win_lo < u64(len(src)) {
		wave_n, win_hi, ok := dsv_next_wave(&ws, src, runner, chunks[:])
		if !ok {
			if res.emitted == 0 {
				return {}, 0, false
			}
			return res, ws.win_lo, true
		}
		if ws.wave_idx > 0 {
			for k in 0 ..< wave_n {
				dsv_slot_reset(&slots[k])
			}
		}
		ctx.chunks = chunks[:wave_n]
		tape.fan_each(runner, wave_n, WORKER, &ctx)

		if dspec == .Csv {
			for k in 0 ..< wave_n {
				if slots[k].astray {
					resolve_csv_wave_astray(src, &win_hi, delim, &ctx, WORKER)
					break
				}
			}
		}

		if res.emitted == 0 {
			for k in 0 ..< wave_n {
				if slots[k].astray {
					return {}, 0, false
				}
			}
		}
		for k in 0 ..< wave_n {
			if tp, h, done := emit_dsv_slot(&slots[k], chunks[k].lo, need_header, &header_emitted, &hdr_buf, pr, hdr_names, opts, &res); done {
				return res if h else {}, tp, h
			}
		}
		ws.win_lo = win_hi
		ws.wave_idx += 1
	}
	return res, 0, true
}

@(private)
exec_dsv_records_coarse_parallel :: proc(
	dec: ^Decision,
	src: []u8,
	ro: tape.Options,
	dem: ^tape.Demand,
	clear_partial: bool,
	opts: ^Exec_Options,
) -> (res: Exec_Result, tail_pos: u64, handled: bool) {
	dspec, is_dsv := dec.spec.(dsv.Spec)
	if !is_dsv || ro.runner == nil || ro.runner.threads <= 0 || ro.pieces != nil || ro.dups == .All {
		return {}, 0, false
	}

	// Direct CSV/TSV -> compact/pretty2 JSON for identity `.` (`to_json`), with or without `--infer`.
	if opts.fast_json != .None && !dec.keep_facts && !dec.keep_origins && opts.coalesce_emit && dsv_fast_eligible(dspec, ro, opts, allow_infer = true) {
		if fres, ftail, ok := exec_dsv_fast_json_parallel(src, dspec, ro, opts); ok {
			return fres, ftail, true
		}
	}

	// General coarse parallel DSV chunks with per-chunk `dsv.records_scan` and per-chunk worker.
	if !dsv_fast_eligible(dspec, ro, opts, allow_infer = true) || opts.need_record_index {
		return {}, 0, false
	}
	hdr, hdr_err, empty_done, hdr_ok := parse_dsv_header(src, dspec, ro, opts.allocator)
	if !hdr_ok {
		if hdr_err.err != .None {
			return hdr_err, 0, true
		}
		return {}, 0, false
	}
	if empty_done {
		return {}, 0, true
	}
	defer destroy_dsv_header(&hdr, opts.allocator)
	if hdr.has_dups && (ro.dups == .Default || ro.dups == .Refuse) {
		return {}, 0, false
	}

	first_hi := next_delim_wave(src, hdr.data_start, '\n', DSV_WAVE_BYTES)
	chunks: [tape.MAX_RECORD_CHUNKS]tape.Record_Chunk = ---
	nc := cut_dsv_wave_chunks(src, hdr.data_start, first_hi, ro.runner, chunks[:])
	if nc < 2 {
		return {}, 0, false
	}

	max_slots := nc if first_hi == u64(len(src)) else tape.MAX_RECORD_CHUNKS
	slots, serr := make([]Coarse_Chunk_Slot, max_slots, opts.allocator)
	if serr != nil {
		return {err = .No_Memory, read_err = serr}, 0, true
	}
	defer {
		for &s in slots { coarse_chunk_slot_destroy(&s) }
		delete(slots, opts.allocator)
	}

	Dsv_Gen_Job :: struct {
		src:            []u8,
		dspec:          dsv.Spec,
		ro:             tape.Options,
		dem:            ^tape.Demand,
		clear_partial:  bool,
		opts:           ^Exec_Options,
		chunks:         []tape.Record_Chunk,
		slots:          []Coarse_Chunk_Slot,
		wave_base:      int,
		alloc_wrap:     hook.Locked_Allocator,
		scratch_wrap:   hook.Locked_Allocator,
		locked_scratch: runtime.Allocator,
	}

	job := Dsv_Gen_Job{
		src           = src,
		dspec         = dspec,
		ro            = ro,
		dem           = dem,
		clear_partial = clear_partial,
		opts          = opts,
		slots         = slots,
	}
	hook.locked_allocator_init(&job.alloc_wrap, opts.allocator)
	job.locked_scratch = locked_scratch_init(&job.alloc_wrap, &job.scratch_wrap, ro.scratch)

	Dsv_Emit_Ctx :: struct {
		slot:     ^Coarse_Chunk_Slot,
		coalesce: bool,
	}

	dsv_emit_fn :: proc(data: rawptr, bytes: []u8) -> bool {
		ec := (^Dsv_Emit_Ctx)(data)
		off := len(ec.slot.out_buf)
		if _, aerr := append(&ec.slot.out_buf, ..bytes); aerr != nil {
			ec.slot.err, ec.slot.read_err = .No_Memory, aerr
			return false
		}
		ec.slot.emitted_items += 1
		if !ec.coalesce && !slot_push_slice(ec.slot, off, len(bytes)) {
			resize(&ec.slot.out_buf, off)
			return false
		}
		return true
	}

	run_gen_chunk :: proc(arg: rawptr, k: int) {
		j := (^Dsv_Gen_Job)(arg)
		slot := &j.slots[k]
		c := j.chunks[k]
		if c.lo >= c.hi {
			return
		}
		lalloc := hook.locked_allocator(&j.alloc_wrap)
		chunk_idx := j.wave_base + k
		if slot.out_buf.allocator.procedure == nil { slot.out_buf.allocator = lalloc }
		if slot.offs.allocator.procedure == nil { slot.offs.allocator = lalloc }
		if slot.lens.allocator.procedure == nil { slot.lens.allocator = lalloc }
		want_cap := max(int(c.hi - c.lo), 256)
		if cap(slot.out_buf) < want_cap {
			if rerr := non_zero_reserve(&slot.out_buf, want_cap); rerr != nil {
				slot.err, slot.read_err = .No_Memory, rerr
				return
			}
		}

		chunk_ro := j.ro
		chunk_ro.runner = nil
		if j.locked_scratch.procedure != nil {
			chunk_ro.scratch = j.locked_scratch
		}
		lr := dsv.records_open(j.src[:c.hi], .Lines, j.dspec, chunk_ro)
		defer tape.destroy_records(&lr)
		if lr.err != nil {
			slot.read_err_fallback = true
			return
		}
		lr.pos = c.lo
		lr.at = .Open

		wctx := j.opts.eval_ctx
		has_wctx := false
		defer if has_wctx {
			if j.opts.workers.merge != nil {
				slot.wctx = wctx
				slot.wctx_idx = chunk_idx
			} else if j.opts.workers.fini != nil {
				j.opts.workers.fini(j.opts.eval_ctx, chunk_idx, wctx)
			}
		}

		ec := Dsv_Emit_Ctx{slot = slot, coalesce = j.opts.coalesce_emit}
		out_recs: [RECORD_BATCH_SIZE]tape.Record = ---
		docs: [RECORD_BATCH_SIZE]tape.Document = ---
		for {
			n := dsv.records_scan(&lr, j.dem, out_recs[:], docs[:], {}, lalloc)
			if n == 0 {
				break
			}
			for i in 0 ..< n {
				r_info := out_recs[i]
				if r_info.err != nil {
					slot.item_count = r_info.lo
					slot.read_err_fallback = true
					return
				}
				if !has_wctx {
					if j.opts.workers.init != nil {
						wctx = j.opts.workers.init(j.opts.eval_ctx, chunk_idx, lalloc)
					}
					has_wctx = true
				}
				doc_val := docs[i]
				if j.clear_partial && doc_val.partial != nil {
					doc_val.partial = nil
				}
				raw := record_slice(j.src, r_info)
				slot.records += 1
				eval_err := j.opts.eval(wctx, &doc_val, make_record_meta(j.opts, 0, r_info, raw), Emitter{fn = dsv_emit_fn, data = &ec})
				if slot.err == .No_Memory {
					return
				}
				if eval_err == .Tainted {
					slot.read_err_fallback = true
					return
				}
				if eval_err != .None {
					slot.err = eval_err
					return
				}
			}
		}
		if lr.err != nil {
			slot.item_count = lr.pos
			slot.read_err_fallback = true
		}
	}

	ws := Dsv_Wave_State{win_lo = hdr.data_start, first_hi = first_hi, first_nc = nc}
	wave_base := 0
	for ws.win_lo < u64(len(src)) {
		wave_n, win_hi, ok := dsv_next_wave(&ws, src, ro.runner, chunks[:])
		if !ok {
			if res.emitted == 0 && res.records == 0 {
				return {}, 0, false
			}
			return res, ws.win_lo, true
		}
		if ws.wave_idx > 0 {
			for k in 0 ..< wave_n {
				coarse_chunk_slot_reset(&slots[k])
			}
		}
		job.chunks = chunks[:wave_n]
		job.wave_base = wave_base
		tape.fan_each(ro.runner, wave_n, run_gen_chunk, &job)
		defer release_coarse_slot_workers(slots[:wave_n], opts)

		if dspec == .Csv {
			for s in slots[:wave_n] {
				if s.read_err_fallback {
					is_bad :: proc(raw: rawptr, k: int) -> (bool, u64) {
						s := &(^Dsv_Gen_Job)(raw).slots[k]
						return s.read_err_fallback || s.err != .None, s.item_count if s.read_err_fallback else 0
					}
					clear_slot :: proc(raw: rawptr, k: int) {
						j := (^Dsv_Gen_Job)(raw)
						release_coarse_slot_workers(j.slots[k:k + 1], j.opts)
						coarse_chunk_slot_reset(&j.slots[k])
					}
					resolve_csv_splits(src, &win_hi, hdr.delim, chunks[:wave_n], &job, is_bad, clear_slot, run_gen_chunk)
					break
				}
			}
		}

		if res.emitted == 0 && res.records == 0 {
			for k in 0 ..< wave_n {
				if slots[k].read_err_fallback || (slots[k].err == .Tainted && !clear_partial && (opts.rerun_whole_on_taint || dec.rerun_safe)) {
					notify_worker_fallback(opts, opts.file_index, 0)
					return {}, 0, false
				}
			}
		}
		for k in 0 ..< wave_n {
			slot := &slots[k]
			if slot.read_err_fallback {
				notify_worker_fallback(opts, opts.file_index, chunks[k].lo)
				return res, chunks[k].lo, true
			}
			if slot.err == .No_Memory {
				if k + 1 < wave_n { notify_worker_fallback(opts, opts.file_index, chunks[k + 1].lo) }
				res.err, res.read_err = .No_Memory, slot.read_err
				return res, 0, true
			}
			if !emit_coarse_slot_buf(slot, opts.coalesce_emit, opts.emit, &res) {
				if k + 1 < wave_n { notify_worker_fallback(opts, opts.file_index, chunks[k + 1].lo) }
				return res, 0, true
			}
			res.records += slot.records
			if slot.err != .None {
				if k + 1 < wave_n { notify_worker_fallback(opts, opts.file_index, chunks[k + 1].lo) }
				res.err, res.read_err, res.write_err = slot.err, slot.read_err, slot.write_err
				return res, 0, true
			}
			if opts.workers.merge != nil {
				if merr := merge_coarse_slot_worker(slot, opts); merr != .None {
					if k + 1 < wave_n { notify_worker_fallback(opts, opts.file_index, chunks[k + 1].lo) }
					res.err = merr
					return res, 0, true
				}
			}
		}
		ws.win_lo = win_hi
		wave_base += wave_n
		ws.wave_idx += 1
	}
	return res, 0, true
}

@(private)
exec_dsv_fast_json_parallel :: proc(
	src: []u8,
	dspec: dsv.Spec,
	ro: tape.Options,
	opts: ^Exec_Options,
) -> (res: Exec_Result, tail_pos: u64, handled: bool) {
	if !dsv_fast_eligible(dspec, ro, opts, allow_infer = true) || !opts.coalesce_emit || opts.fast_json == .None {
		return {}, 0, false
	}
	hdr, hdr_err, empty_done, hdr_ok := parse_dsv_header(src, dspec, ro, opts.allocator)
	if !hdr_ok {
		if hdr_err.err != .None {
			return hdr_err, 0, true
		}
		return {}, 0, false
	}
	if empty_done {
		return {}, 0, true
	}
	defer destroy_dsv_header(&hdr, opts.allocator)
	if hdr.has_dups {
		return {}, 0, false
	}

	infer := false
	if dopts, has_d := ro.format.(tape.Dsv_Options); has_d {
		infer = dopts.infer
	}
	pretty := opts.fast_json == .Pretty2
	leads_buf, leads, lerr := build_json_obj_leads(hdr.keys, nil, pretty, opts.allocator)
	if lerr != nil {
		return {err = .No_Memory, read_err = lerr}, 0, true
	}
	defer {
		delete(leads, opts.allocator)
		delete(leads_buf)
	}

	Fast_Json_Job :: struct {
		src:         []u8,
		dspec:       dsv.Spec,
		delim:       u8,
		width:       int,
		leads:       [][]u8,
		leads_total: int,
		pretty:      bool,
		infer:       bool,
		alloc_wrap:  hook.Locked_Allocator,
	}

	job := Fast_Json_Job{
		src         = src,
		dspec       = dspec,
		delim       = hdr.delim,
		width       = hdr.width,
		leads       = leads,
		leads_total = len(leads_buf),
		pretty      = pretty,
		infer       = infer,
	}
	hook.locked_allocator_init(&job.alloc_wrap, opts.allocator)

	run_json_chunk :: proc(arg: rawptr, k: int) #no_bounds_check {
		w := (^Dsv_Wave_Ctx(Fast_Json_Job))(arg)
		j := w.job
		lalloc := j.alloc_wrap.backing if w.serial else hook.locked_allocator(&j.alloc_wrap)
		slot := &w.slots[k]
		c := w.chunks[k]
		if c.lo >= c.hi {
			slot.end_pos = c.lo
			return
		}
		chunk_bytes := min(int(c.hi - c.lo), w.serial_step) if w.serial else int(c.hi - c.lo)
		want_cap := max(chunk_bytes * 4 if j.pretty else chunk_bytes * 5 / 2, 1024)
		stack_cells: [64]dsv.Cell = ---
		cells, prep_ok := dsv_prepare_chunk_slot(slot, want_cap, j.width, stack_cells[:], lalloc)
		if !prep_ok {
			return
		}

		stack_dec: [256]u8 = ---
		pos := int(c.lo)
		end := int(c.hi)
		stop_at := min(pos + w.serial_step, end) if w.serial else end
		cur := dsv.row_cursor_init()
		for pos < stop_at {
			row, ok, astray := dsv.row_cursor_next_plain(&cur, j.src, &pos, end, j.dspec, j.delim, cells)
			if astray {
				slot.end_pos = u64(pos)
				slot.astray = true
				return
			}
			if !ok {
				break
			}
			slot.records += 1
			slot.emitted += 1
			if !append_dsv_row_as_json_obj(slot, j.src, j.dspec, j.leads, j.leads_total, j.pretty, row, cells, stack_dec[:], j.infer) {
				return
			}
		}
		if slot.emitted > 0 {
			slot.has_last, slot.last_falsy = true, false
		}
		slot.end_pos = u64(pos)
		if !dsv.row_cursor_valid_utf8(&cur, j.src[c.lo:pos]) {
			slot.astray = true
		}
	}

	return run_dsv_slot_waves(src, hdr.data_start, dspec, hdr.delim, ro.runner, opts, &job, run_json_chunk, false, nil, nil)
}

// Fast parallel DSV -> NDJSON formatting directly into `sink` without materializing a full DOM.
// Returns `handled = false` when options or malformed/unusual input require the general build+write path.
format_dsv_ndjson_to :: proc(
	sink: io.Writer,
	src: []u8,
	spec: Spec,
	ro: tape.Options,
	alloc: runtime.Allocator,
) -> (handled: bool, err: Format_Error) {
	dspec, is_dsv := spec.(dsv.Spec)
	if !is_dsv || sink.procedure == nil {
		return false, nil
	}
	Sink_Ctx :: struct {
		w:   io.Writer,
		err: io.Error,
	}
	sctx := Sink_Ctx{w = sink}
	emit_sink :: proc(ctx: rawptr, b: []u8) -> bool {
		sc := (^Sink_Ctx)(ctx)
		for left := b; len(left) > 0; {
			n, werr := io.write(sc.w, left)
			if werr != .None || n <= 0 {
				sc.err = werr if werr != .None else .Short_Write
				return false
			}
			left = left[n:]
		}
		return true
	}
	eopts := Exec_Options{
		read          = ro,
		runner        = ro.runner,
		emit          = {fn = emit_sink, data = &sctx},
		fast_json     = .Compact,
		coalesce_emit = true,
		allocator     = alloc,
	}
	res, tail_pos, ok := exec_dsv_fast_json_parallel(src, dspec, ro, &eopts)
	if !ok {
		return false, nil
	}
	if tail_pos == 0 {
		#partial switch res.err {
		case .None:
			return true, nil
		case .No_Memory:
			return true, res.read_err
		case .Read_Error:
			return true, res.read_err
		case .Stopped:
			return true, Write_Error(sctx.err if sctx.err != .None else io.Error.Short_Write)
		}
		return false, nil
	}
	// Earlier waves already emitted to `sink`; finish remaining rows from `tail_pos` via serial `records_open`.
	ro_ser := ro
	ro_ser.runner = nil
	recs, oerr := records_open(src, spec, .Lines, ro_ser, nil, alloc)
	if oerr != nil {
		return true, oerr
	}
	if recs == nil {
		return true, Write_Error(tape.Bad_Option{"spec"})
	}
	defer tape.destroy_records(recs)
	if tail_pos > recs.pos {
		recs.pos, recs.at = tail_pos, .Open
	}
	out_recs: [RECORD_BATCH_SIZE]tape.Record
	docs: [RECORD_BATCH_SIZE]tape.Document
	row_wopts := Write_Options{indent = 0, framing = .Lines}
	for {
		n := tape.records_scan(recs, nil, out_recs[:], docs[:], {}, alloc)
		if n == 0 {
			break
		}
		for i in 0 ..< n {
			if out_recs[i].err != nil {
				for j in i ..< n {
					tape.destroy_document(&docs[j])
				}
				return true, out_recs[i].err
			}
			_, werr := json.write_to(sink, &docs[i], .Json, row_wopts, alloc)
			tape.destroy_document(&docs[i])
			if werr != nil {
				for j in i + 1 ..< n {
					tape.destroy_document(&docs[j])
				}
				return true, werr
			}
		}
	}
	if recs.err != nil {
		return true, recs.err
	}
	return true, nil
}
