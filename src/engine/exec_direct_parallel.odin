package engine

import "base:runtime"
import "stury:formats/json"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/query"

// Coarse chunk-level parallel `.Projection_Direct` over JSON `.Lines` / `.Seq` streams.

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
Direct_Chunk_Slot :: struct {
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
	clear(&s.buf)
	clear(&s.events)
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
	wave, pok := delim_wave_open(src, delim, COARSE_WAVE_BYTES, ro.runner)
	if !pok {
		return {}, false
	}
	max_slots := wave.first_nc if wave.win_hi == u64(len(src)) else tape.MAX_RECORD_CHUNKS
	slots, serr := make([]Direct_Chunk_Slot, max_slots, opts.allocator)
	if serr != nil {
		return {err = .No_Memory, read_err = serr}, true
	}
	defer {
		for &s in slots {
			delete(s.buf)
			delete(s.events)
			delete(s.scratch)
		}
		delete(slots, opts.allocator)
	}

	Direct_Job :: struct {
		src:            []u8,
		tf:             tape.Framing,
		jspec:          json.Spec,
		ro:             tape.Options,
		pr:             ^query.Projection_Template,
		dem:            ^tape.Demand,
		need_header:    bool,
		dsv_infer:      bool,
		dups:           tape.Duplicates,
		obj_prefixes:   [][]u8,
		opts:           ^Exec_Options,
		chunks:         []tape.Record_Chunk,
		slots:          []Direct_Chunk_Slot,
		wave_base:      int,
		alloc_wrap:     hook.Locked_Allocator,
		scratch_wrap:   hook.Locked_Allocator,
		locked_scratch: runtime.Allocator,
	}

	job := Direct_Job{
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
		opts         = opts,
		slots        = slots,
	}
	hook.locked_allocator_init(&job.alloc_wrap, opts.allocator)
	job.locked_scratch = locked_scratch_init(&job.alloc_wrap, &job.scratch_wrap, ro.scratch)

	run_chunk :: proc(arg: rawptr, k: int) {
		j := (^Direct_Job)(arg)
		lalloc := hook.locked_allocator(&j.alloc_wrap)
		chunk_idx := j.wave_base + k
		slot := &j.slots[k]
		c := j.chunks[k]
		if slot.buf.allocator.procedure == nil {
			slot.buf.allocator = lalloc
		}
		if slot.events.allocator.procedure == nil {
			slot.events.allocator = lalloc
		}
		if slot.scratch.allocator.procedure == nil {
			slot.scratch.allocator = lalloc
		}
		want_cap := max(int(c.hi - c.lo) / 2, 256)
		if cap(slot.buf) < want_cap {
			if rerr := non_zero_reserve(&slot.buf, want_cap); rerr != nil {
				slot.err, slot.read_err = .No_Memory, rerr
				return
			}
		}

		chunk_ro := j.ro
		chunk_ro.runner = nil
		if j.locked_scratch.procedure != nil {
			chunk_ro.scratch = j.locked_scratch
		}
		lr, base_off, oerr_k, oerr_v := open_json_chunk_records(j.src, c, chunk_idx, j.tf, j.jspec, chunk_ro, j.opts)
		if oerr_k != .None {
			slot.err, slot.read_err = oerr_k, oerr_v
			return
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
			alloc        = lalloc,
			obj_prefixes = j.obj_prefixes,
		}
		out_recs: [RECORD_BATCH_SIZE]tape.Record = ---
		docs: [RECORD_BATCH_SIZE]tape.Document = ---
		for {
			n := json.records_scan(&lr, j.dem, out_recs[:], docs[:], {}, lalloc)
			if n == 0 {
				break
			}
			for i in 0 ..< n {
				r_info := adjust_rec_offset(out_recs[i], base_off)
				if r_info.err != nil {
					if !flush_pending(slot, &flushed, &pending_rows, &pending_recs, &pending_has_last, &pending_falsy) {
						return
					}
					if _, aerr := append(&slot.events, Direct_Event{kind = .Bad_Record, rec = r_info}); aerr != nil {
						slot.err, slot.read_err = .No_Memory, aerr
						return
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
						return
					}
					if _, aerr := append(&slot.events, Direct_Event{kind = .Wrong_Kind, rec = r_info}); aerr != nil {
						slot.err, slot.read_err = .No_Memory, aerr
						return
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
					return
				}
				if !j.opts.coalesce_emit && !flush_pending(slot, &flushed, &pending_rows, &pending_recs, &pending_has_last, &pending_falsy) {
					return
				}
			}
		}
		if len(slot.events) > 0 && !flush_pending(slot, &flushed, &pending_rows, &pending_recs, &pending_has_last, &pending_falsy) {
			return
		}
		if lr.err != nil {
			err_v := adjust_err_offset(lr.err, base_off)
			slot.err = .No_Memory if is_alloc_err(err_v) else .Read_Error
			slot.read_err = err_v
		}
	}

	hdr_buf: [dynamic]u8
	hdr_buf.allocator = opts.allocator
	defer delete(hdr_buf)
	header_emitted := false

	for wave_chunks, wave_idx, wave_chunk_base in delim_wave_next(&wave) {
		wave_n := len(wave_chunks)
		if wave_idx > 0 {
			for k in 0 ..< wave_n {
				reset_direct_slot(&slots[k])
			}
		}
		job.chunks, job.wave_base = wave_chunks, wave_chunk_base
		tape.fan_each(ro.runner, wave_n, run_chunk, &job)

		for k in 0 ..< wave_n {
			slot := &slots[k]
			if !need_header && (opts.direct_out == .Csv || opts.direct_out == .Tsv) && res.emitted == 0 && wave_chunk_base + k > 0 && len(slot.buf) >= 3 && spell.bom_length(slot.buf[:]) > 0 {
				return {}, false
			}
			if len(slot.events) == 0 {
				if len(slot.buf) > 0 {
					hok, herr := emit_direct_header(need_header, &header_emitted, &hdr_buf, pr, opts.direct_out, opts.direct_append_nl, opts.emit, &res.emitted)
					if !hok {
						finish_projected_error(&res, herr, false)
						return res, true
					}
					if !emit_bytes(opts.emit, slot.buf[:]) {
						res.err = .Stopped
						return res, true
					}
					res.emitted += slot.emitted_rows
					if slot.has_last {
						res.has_last = true
						res.last_falsy = slot.last_falsy
					}
				}
				res.records += slot.records
			} else {
				for ev in slot.events {
					switch ev.kind {
					case .Emit_Slice:
						res.records += ev.recs
						if ev.sz > 0 {
							hok, herr := emit_direct_header(need_header, &header_emitted, &hdr_buf, pr, opts.direct_out, opts.direct_append_nl, opts.emit, &res.emitted)
							if !hok {
								finish_projected_error(&res, herr, false)
								return res, true
							}
							if !emit_bytes(opts.emit, slot.buf[ev.off:][:ev.sz]) {
								res.err = .Stopped
								return res, true
							}
							res.emitted += ev.count
							if ev.has_last {
								res.has_last = true
								res.last_falsy = ev.last_falsy
							}
						}
					case .Bad_Record:
						if !handle_bad_record(opts, src, ev.rec, &res) {
							return res, true
						}
					case .Wrong_Kind:
						raw := record_slice(src, ev.rec)
						rec_idx := res.records
						res.records += 1
						if opts.eval != nil && can_build_single_record(dec, raw) {
							hok, herr := emit_direct_header(need_header, &header_emitted, &hdr_buf, pr, opts.direct_out, opts.direct_append_nl, opts.emit, &res.emitted)
							if !hok {
								finish_projected_error(&res, herr, false)
								return res, true
							}
							sub := exec_single_record_whole(dec, raw, make_record_meta(opts, rec_idx, ev.rec, raw), opts)
							merge_result(&res, sub)
							if sub.err != .None {
								return res, true
							}
							continue
						}
						finish_projected_error(&res, nil, true)
						return res, true
					}
				}
			}
			if slot.err != .None {
				res.err, res.read_err, res.write_err = slot.err, slot.read_err, slot.write_err
				return res, true
			}
		}
	}
	return res, true
}
