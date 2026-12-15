package engine

import "base:runtime"
import "stury:formats/json"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import ops_build "stury:lib/ops/build"
import "stury:lib/ops/write"
import "stury:lib/query"

// Coarse chunk-level pipelined parallel `.Projection_Direct` over JSON `.Lines` / `.Seq` streams.

@(private = "file")
Direct_Event_Kind :: enum u8 {
	Emit_Slice,
	Wrong_Kind,
	Bad_Record,
}

@(private = "file")
Direct_Event :: struct {
	kind:       Direct_Event_Kind,
	off, sz:    int,
	count:      u64,
	recs:       u64,
	has_last:   bool,
	last_falsy: bool,
	rec:        tape.Record,
}

@(private = "file")
Direct_Chunk_Slot :: struct #align(tape.CACHE_LINE) {
	buf:          [dynamic]u8,
	events:       [dynamic]Direct_Event,
	scratch:      [dynamic]u8,
	records:      u64,
	emitted_rows: u64,
	has_last:     bool,
	last_falsy:   bool,
	err:          Exec_Error,
	read_err:     tape.Error,
	write_err:    write.Error,
}

@(private = "file")
reset_direct_slot :: proc(s: ^Direct_Chunk_Slot) {
	ops_build.reset_buf_capped(&s.buf)
	clear(&s.events)
	ops_build.reset_buf_capped(&s.scratch)
	s.records = 0
	s.emitted_rows = 0
	s.has_last = false
	s.last_falsy = false
	s.err = .None
	s.read_err = nil
	s.write_err = nil
}

@(private)
exec_direct_coarse_parallel :: proc(
	dec: ^Decision,
	src: []u8,
	tf: tape.Framing,
	ro: tape.Options,
	pr: ^query.Projection_Template,
	dem: ^tape.Demand,
	need_header: bool,
	dsv_infer: bool,
	dups: tape.Duplicates,
	obj_prefixes: [][]u8,
	opts: ^Exec_Options,
) -> (res: Exec_Result, handled: bool) {
	jspec, is_json := dec.spec.(json.Spec)
	if !is_json {
		return {}, false
	}
	delim := u8('\n') if tf == .Lines else 0x1e
	release_minus := u64(1) if tf == .Seq else 0
	pipe: Pipeline
	if !pipeline_open(&pipe, src, delim, ro.runner, opts.release_input, opts.release_input_ctx, release_minus) {
		return {}, false
	}
	use_arena := ro.budget.memory == 0 && hook.allocator_has_free(opts.allocator)

	Direct_Job :: struct {
		dec:             ^Decision,
		src:             []u8,
		tf:              tape.Framing,
		jspec:           json.Spec,
		ro:              tape.Options,
		pr:              ^query.Projection_Template,
		dem:             ^tape.Demand,
		need_header:     bool,
		dsv_infer:       bool,
		dups:            tape.Duplicates,
		obj_prefixes:    [][]u8,
		use_arena:       bool,
		opts:            ^Exec_Options,
		slots:           []Direct_Chunk_Slot,
		alloc_wrap:      hook.Locked_Allocator,
		scratch_wrap:    hook.Locked_Allocator,
		locked_scratch:  runtime.Allocator,
		hdr_buf:         [dynamic]u8,
		header_emitted:  bool,
		fallback_serial: bool,
		res:             Exec_Result,
	}

	job := Direct_Job{
		dec          = dec,
		src          = src,
		tf           = tf,
		jspec        = jspec,
		ro           = ro,
		pr           = pr,
		dem          = dem,
		need_header  = need_header,
		dsv_infer    = dsv_infer,
		dups         = dups,
		obj_prefixes = obj_prefixes,
		use_arena    = use_arena,
		opts         = opts,
	}
	hook.locked_allocator_init(&job.alloc_wrap, opts.allocator)
	job.locked_scratch = locked_scratch_init(&job.alloc_wrap, &job.scratch_wrap, ro.scratch)
	lalloc := hook.locked_allocator(&job.alloc_wrap)

	slots, serr := make([]Direct_Chunk_Slot, pipe.window, opts.allocator)
	if serr != nil {
		return {err = .No_Memory, read_err = serr}, true
	}
	for &s in slots {
		s.buf.allocator = lalloc
		s.events.allocator = lalloc
		s.scratch.allocator = lalloc
	}
	defer {
		for &s in slots {
			delete(s.buf)
			delete(s.events)
			delete(s.scratch)
		}
		delete(slots, opts.allocator)
	}
	job.slots = slots
	job.hdr_buf.allocator = opts.allocator
	defer delete(job.hdr_buf)

	process_chunk :: proc(ctx: rawptr, slot_idx, chunk_idx: int, c: tape.Record_Chunk, chunk_alloc: runtime.Allocator) -> bool {
		j := (^Direct_Job)(ctx)
		slot := &j.slots[slot_idx]
		want_cap := max(int(c.hi - c.lo) / 2, 256)
		if cap(slot.buf) < want_cap {
			if rerr := non_zero_reserve(&slot.buf, want_cap); rerr != nil {
				slot.err, slot.read_err = .No_Memory, rerr
				return true
			}
		}

		chunk_ro := chunk_read_opts(j.ro, j.locked_scratch, chunk_alloc, j.use_arena)
		lr, base_off, oerr_k, oerr_v := open_json_chunk_records(j.src, c, chunk_idx, j.tf, j.jspec, chunk_ro, j.opts)
		if oerr_k != .None {
			slot.err, slot.read_err = oerr_k, oerr_v
			return true
		}
		defer tape.destroy_records(&lr)

		flushed := 0
		pending_rows, pending_recs := u64(0), u64(0)
		pending_has_last, pending_falsy := false, false
		flush_pending :: proc(slot: ^Direct_Chunk_Slot, flushed: ^int, rows, recs: ^u64, p_has, p_falsy: ^bool) -> bool {
			if len(slot.buf) > flushed^ || recs^ > 0 {
				if _, aerr := append(&slot.events, Direct_Event{
					kind       = .Emit_Slice,
					off        = flushed^,
					sz         = len(slot.buf) - flushed^,
					count      = rows^,
					recs       = recs^,
					has_last   = p_has^,
					last_falsy = p_falsy^,
				}); aerr != nil {
					slot.err, slot.read_err = .No_Memory, aerr
					return false
				}
				flushed^, rows^, recs^ = len(slot.buf), 0, 0
				p_has^, p_falsy^ = false, false
			}
			return true
		}

		row_cfg := Direct_Row_Cfg{
			pr           = j.pr,
			mode         = j.opts.direct_out,
			dsv_infer    = j.dsv_infer,
			dups         = j.dups,
			append_nl    = j.opts.direct_append_nl,
			alloc        = chunk_alloc,
			obj_prefixes = j.obj_prefixes,
		}
		out_recs: [RECORD_BATCH_SIZE]tape.Record = ---
		docs: [RECORD_BATCH_SIZE]tape.Document = ---
		for {
			n := json.records_scan(&lr, j.dem, out_recs[:], docs[:], {}, chunk_alloc)
			if n == 0 {
				break
			}
			for i in 0 ..< n {
				r_info := adjust_rec_offset(out_recs[i], base_off)
				if r_info.err != nil {
					if !flush_pending(slot, &flushed, &pending_rows, &pending_recs, &pending_has_last, &pending_falsy) {
						return slot.err != .None
					}
					if _, aerr := append(&slot.events, Direct_Event{kind = .Bad_Record, rec = r_info}); aerr != nil {
						slot.err, slot.read_err = .No_Memory, aerr
						return true
					}
					continue
				}
				row_start := len(slot.buf)
				row_count := u64(0)
				row_falsy := false
				at_start := chunk_idx == 0 && slot.records == 0 && !j.need_header
				wrong, werr := format_projected_row(&row_cfg, &docs[i], at_start, &slot.buf, &slot.scratch, &row_count, &row_falsy)
				if wrong {
					resize(&slot.buf, row_start)
					if !flush_pending(slot, &flushed, &pending_rows, &pending_recs, &pending_has_last, &pending_falsy) {
						return slot.err != .None
					}
					if _, aerr := append(&slot.events, Direct_Event{kind = .Wrong_Kind, rec = r_info}); aerr != nil {
						slot.err, slot.read_err = .No_Memory, aerr
						return true
					}
					continue
				}
				slot.records += 1
				pending_recs += 1
				if row_count > 0 {
					slot.emitted_rows += row_count
					pending_rows += row_count
					slot.has_last, slot.last_falsy = true, row_falsy
					pending_has_last, pending_falsy = true, row_falsy
				}
				if werr != nil {
					if row_count == 0 {
						resize(&slot.buf, row_start)
					}
					if len(slot.events) > 0 {
						_ = flush_pending(slot, &flushed, &pending_rows, &pending_recs, &pending_has_last, &pending_falsy)
					}
					if aerr, is_a := werr.(runtime.Allocator_Error); is_a {
						slot.err, slot.read_err = .No_Memory, aerr
					} else {
						slot.err, slot.write_err = .Write_Error, werr
					}
					return true
				}
				if !j.opts.coalesce_emit && !flush_pending(slot, &flushed, &pending_rows, &pending_recs, &pending_has_last, &pending_falsy) {
					return slot.err != .None
				}
			}
		}
		if len(slot.events) > 0 && !flush_pending(slot, &flushed, &pending_rows, &pending_recs, &pending_has_last, &pending_falsy) {
			return slot.err != .None
		}
		if lr.err != nil {
			err_v := adjust_err_offset(lr.err, base_off)
			slot.err = .No_Memory if is_alloc_err(err_v) else .Read_Error
			slot.read_err = err_v
		}
		return slot.err != .None
	}

	drain_chunk :: proc(ctx: rawptr, slot_idx, chunk_idx: int, _: tape.Record_Chunk) -> (cont: bool, allow_release: bool) {
		j := (^Direct_Job)(ctx)
		slot := &j.slots[slot_idx]
		o := j.opts
		r := &j.res
		if !j.need_header && (o.direct_out == .Csv || o.direct_out == .Tsv) && r.emitted == 0 && chunk_idx > 0 && len(slot.buf) >= 3 && spell.bom_length(slot.buf[:]) > 0 {
			j.fallback_serial = true
			return false, false
		}
		if len(slot.events) == 0 {
			if len(slot.buf) > 0 {
				hok, herr := emit_direct_header(j.need_header, &j.header_emitted, &j.hdr_buf, j.pr, o.direct_out, o.direct_append_nl, o.emit, &r.emitted)
				if !hok {
					finish_projected_error(r, herr, false)
					return false, false
				}
				if !emit_bytes(o.emit, slot.buf[:]) {
					r.err = .Stopped
					return false, false
				}
				r.emitted += slot.emitted_rows
				if slot.has_last {
					r.has_last = true
					r.last_falsy = slot.last_falsy
				}
			}
			r.records += slot.records
		} else {
			for ev in slot.events {
				switch ev.kind {
				case .Emit_Slice:
					r.records += ev.recs
					if ev.sz > 0 {
						hok, herr := emit_direct_header(j.need_header, &j.header_emitted, &j.hdr_buf, j.pr, o.direct_out, o.direct_append_nl, o.emit, &r.emitted)
						if !hok {
							finish_projected_error(r, herr, false)
							return false, false
						}
						if !emit_bytes(o.emit, slot.buf[ev.off:][:ev.sz]) {
							r.err = .Stopped
							return false, false
						}
						r.emitted += ev.count
						if ev.has_last {
							r.has_last = true
							r.last_falsy = ev.last_falsy
						}
					}
				case .Bad_Record:
					if !handle_bad_record(o, j.src, ev.rec, r) {
						return false, false
					}
				case .Wrong_Kind:
					raw := record_slice(j.src, ev.rec)
					rec_idx := r.records
					r.records += 1
					if o.eval != nil && can_build_single_record(j.dec, raw) {
						hok, herr := emit_direct_header(j.need_header, &j.header_emitted, &j.hdr_buf, j.pr, o.direct_out, o.direct_append_nl, o.emit, &r.emitted)
						if !hok {
							finish_projected_error(r, herr, false)
							return false, false
						}
						sub := exec_single_record_whole(j.dec, raw, make_record_meta(o, rec_idx, ev.rec, raw), o)
						merge_result(r, sub)
						if sub.err != .None {
							return false, false
						}
						continue
					}
					finish_projected_error(r, nil, true)
					return false, false
				}
			}
		}
		if slot.err != .None {
			r.err, r.read_err, r.write_err = slot.err, slot.read_err, slot.write_err
			return false, false
		}
		reset_direct_slot(slot)
		can_rel := r.emitted > 0 || j.need_header || (o.direct_out != .Csv && o.direct_out != .Tsv)
		return true, can_rel
	}

	pipeline_run(&pipe, ro.runner, &job, lalloc, use_arena, process_chunk, drain_chunk)
	if job.fallback_serial {
		return {}, false
	}
	return job.res, true
}
