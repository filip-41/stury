package engine

import "base:runtime"
import "core:strconv"
import "stury:json"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/query"

// Hint 2: `.Projection_Direct` directly scans demanded leaf fields and writes compact JSON,
// raw strings (`-r`), CSV, or TSV rows straight to `opts.emit` with zero evaluator invocation.
// Defers CSV/TSV header emission until after the first valid record/document succeeds formatting.
@(private)
exec_projection_direct :: proc(plan: ^query.Plan, dec: ^Decision, src: []u8, opts: ^Exec_Options, start_pos: u64 = 0) -> Exec_Result {
	pr := &plan.hints.projection
	if pr.shape == .None || len(pr.fields) == 0 || dups_needs_build(dec.entry, opts.read.dups) {
		return exec_whole(dec, src, opts) if dec.framing == .Single else exec_records(plan, dec, src, opts, dec.parallel)
	}
	field_paths, fp_err := make([][]tape.Step, len(pr.fields), opts.allocator)
	if fp_err != nil {
		return {err = .No_Memory, read_err = fp_err}
	}
	defer delete(field_paths, opts.allocator)
	for f, i in pr.fields {
		field_paths[i] = f.path
	}
	dem, derr := tape.demand_of(field_paths, nil, nil, false, opts.allocator)
	if derr != nil {
		return {err = .No_Memory, read_err = derr}
	}
	defer tape.destroy_demand(&dem)

	row_buf, rerr := make([dynamic]u8, 0, 256, opts.allocator)
	if rerr != nil {
		return {err = .No_Memory, read_err = rerr}
	}
	defer delete(row_buf)
	hdr_buf: [dynamic]u8
	hdr_buf.allocator = opts.allocator
	defer delete(hdr_buf)
	scratch: [dynamic]u8
	scratch.allocator = opts.allocator
	defer delete(scratch)
	res: Exec_Result
	need_header := opts.direct_csv_header && pr.shape == .Object && (opts.direct_out == .Csv || opts.direct_out == .Tsv)
	header_emitted := false
	dsv_infer := false
	if dopts, has_d := opts.read.format.(tape.Dsv_Options); has_d {
		dsv_infer = dopts.infer
	}
	dups := opts.read.dups

	tf, framed := to_tape_framing(dec.framing)
	obj_prefix_buf: [dynamic]u8
	obj_prefixes: [][]u8
	defer {
		delete(obj_prefixes, opts.allocator)
		delete(obj_prefix_buf)
	}
	if opts.direct_out == .Json && pr.shape == .Object && len(pr.fields) > 0 {
		pb, ps, perr := build_json_obj_leads(nil, pr.fields, false, opts.allocator)
		if perr != nil {
			return {err = .No_Memory, read_err = perr}
		}
		obj_prefix_buf, obj_prefixes = pb, ps
	}
	emit_state := Direct_Emit_State{
		cfg = {
			pr           = pr,
			mode         = opts.direct_out,
			dsv_infer    = dsv_infer,
			dups         = dups,
			append_nl    = opts.direct_append_nl,
			alloc        = opts.allocator,
			obj_prefixes = obj_prefixes,
		},
		need_header    = need_header,
		header_emitted = &header_emitted,
		hdr_buf        = &hdr_buf,
		buf            = &row_buf,
		scratch        = &scratch,
		emit           = opts.emit,
		emitted        = &res.emitted,
		has_last       = &res.has_last,
		last_falsy     = &res.last_falsy,
	}
	if !framed {
		doc, serr := scan(src, &dem, dec.spec, {}, build_tape_opts(opts, allow_parallel = false), opts.allocator)
		if serr != nil {
			return {err = .No_Memory if is_alloc_err(serr) else .Read_Error, read_err = serr}
		}
		defer tape.destroy(&doc)

		ok, wrong, werr := emit_projected_doc(&emit_state, &doc)
		if !ok {
			if wrong && opts.eval != nil {
				return exec_whole(dec, src, opts)
			}
			finish_projected_error(&res, werr, wrong)
			return res
		}
		res.records = 1
		return res
	}

	ro := build_tape_opts(opts, allow_parallel = dec.parallel && opts.runner != nil && opts.runner.threads > 0)
	cur_start := start_pos
	if cur_start == 0 && ro.pieces == nil {
		if dec.parallel && ro.runner != nil && ro.runner.threads > 0 && len(src) >= max(RECORDS_PARALLEL_FROM, 4096) && ((tf == .Lines && .Parallel_Lines in dec.entry.caps && .Tabular_Header not_in dec.entry.caps) || (tf == .Seq && .Parallel_Seq in dec.entry.caps)) {
			if cres, handled := exec_direct_coarse_parallel(dec, src, tf, ro, pr, &dem, need_header, dsv_infer, dups, obj_prefixes, opts); handled {
				return cres
			}
		} else if .Tabular_Header in dec.entry.caps && tf == .Lines && !pr.omit_absent {
			if cres, tail_pos, handled := exec_dsv_projection_direct_parallel(dec, src, ro, pr, need_header, opts); handled {
				if tail_pos == 0 {
					return cres
				}
				res = cres
				header_emitted = need_header && res.emitted > 0
				cur_start = tail_pos
			}
		}
	}
	if cur_start > 0 {
		ro.runner = nil
	}

	recs, open_err_res, open_ok := open_framed_records(src, dec.spec, tf, ro, nil, opts)
	if !open_ok {
		merge_result(&res, open_err_res)
		return res
	}
	defer tape.destroy_records(recs)
	dsv_header_end := dsv_header_end_of(dec, ro, recs)
	if cur_start > recs.pos {
		recs.pos, recs.at = cur_start, .Open
	}
	dsv_reb: Dsv_Row_Rebuilder
	defer dsv_row_rebuilder_destroy(&dsv_reb)

	out_recs: [RECORD_BATCH_SIZE]tape.Record
	docs: [RECORD_BATCH_SIZE]tape.Document
	for {
		n := tape.records_scan(recs, &dem, out_recs[:], docs[:], {}, opts.allocator)
		if n == 0 {
			break
		}
		for i in 0 ..< n {
			r_info := out_recs[i]
			if r_info.err != nil {
				if !handle_bad_record(opts, src, r_info, &res) {
					return res
				}
				continue
			}
			raw := record_slice(src, r_info)
			res.records += 1
			ok, wrong, werr := emit_projected_doc(&emit_state, &docs[i])
			if !ok {
				if wrong {
					if sub, fb_ok := exec_direct_wrong_kind(dec, src, dsv_header_end, &dsv_reb, r_info, raw, &docs[i], res.records - 1, opts); fb_ok {
						merge_result(&res, sub)
						if sub.err != .None {
							return res
						}
						continue
					}
				}
				finish_projected_error(&res, werr, wrong)
				return res
			}
		}
	}
	if recs.err != nil {
		res.err = .No_Memory if is_alloc_err(recs.err) else .Read_Error
		res.read_err = recs.err
	}
	return res
}

@(private = "file")
exec_direct_wrong_kind :: proc(
	dec: ^Decision,
	src: []u8,
	dsv_header_end: u64,
	dsv_reb: ^Dsv_Row_Rebuilder,
	r_info: tape.Record,
	raw: []u8,
	doc: ^tape.Document,
	rec_idx: u64,
	opts: ^Exec_Options,
) -> (sub: Exec_Result, handled: bool) {
	if opts.eval == nil {
		return {}, false
	}
	meta := make_record_meta(opts, rec_idx, r_info, raw)
	if can_build_single_record(dec, raw) {
		return exec_single_record_whole(dec, raw, meta, opts), true
	}
	if .Tabular_Header in dec.entry.caps && len(raw) > 0 && dsv_reb != nil {
		return exec_single_dsv_row_reused(dsv_reb, dec, src, dsv_header_end, r_info, raw, meta, opts), true
	}
	if .Columnar_Buffered_Write in dec.entry.caps && doc != nil {
		return eval_or_emit_doc(doc, meta, opts), true
	}
	return {}, false
}

@(private)
finish_projected_error :: proc "contextless" (res: ^Exec_Result, werr: write.Error, wrong: bool) {
	if werr != nil {
		if aerr, is_a := werr.(runtime.Allocator_Error); is_a {
			res.err = .No_Memory
			res.read_err = aerr
		} else {
			res.err = .Write_Error
			res.write_err = werr
		}
	} else {
		res.err = .Failed if wrong else .Stopped
	}
}

@(private)
emit_direct_header :: proc(
	need_header: bool,
	header_emitted: ^bool,
	hdr_buf: ^[dynamic]u8,
	pr: ^query.Projection_Template,
	mode: Direct_Output,
	append_nl: bool,
	emit: Emitter,
	emitted: ^u64,
	names: []string = nil,
) -> (ok: bool, werr: write.Error) {
	if !need_header || header_emitted^ {
		return true, nil
	}
	delim := u8('\t') if mode == .Tsv else u8(',')
	clear(hdr_buf)
	idx_buf: [24]u8
	n_cols := len(names) if len(names) > 0 else len(pr.fields)
	for i in 0 ..< n_cols {
		if i > 0 {
			if _, err := append(hdr_buf, delim); err != nil {
				return false, err
			}
		}
		name: string
		if len(names) > 0 {
			name = names[i]
		} else {
			f := pr.fields[i]
			name = f.key
			if len(name) == 0 && len(f.path) > 0 {
				#partial switch step in f.path[len(f.path) - 1] {
				case tape.Name:  name = string(step)
				case tape.Index: name = strconv.write_int(idx_buf[:], i64(step), 10)
				}
			}
		}
		flags := Dsv_Cell_Flags{.Is_Hdr} | ({.At_Start} if i == 0 else {}) | ({.Single_Col} if n_cols <= 1 else {})
		if err := append_dsv_text_cell(hdr_buf, name, delim, flags, tape.NO_NODE); err != nil {
			return false, err
		}
	}
	if append_nl {
		if _, err := append(hdr_buf, '\n'); err != nil {
			return false, err
		}
	}
	if !emit_bytes(emit, hdr_buf[:]) {
		return false, nil
	}
	emitted^ += 1
	header_emitted^ = true
	return true, nil
}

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

@(private = "file")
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
			if rerr := reserve(&slot.buf, want_cap); rerr != nil {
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

@(private)
Direct_Row_Cfg :: struct {
	pr:           ^query.Projection_Template,
	mode:         Direct_Output,
	dsv_infer:    bool,
	dups:         tape.Duplicates,
	append_nl:    bool,
	alloc:        runtime.Allocator,
	obj_prefixes: [][]u8,
}

@(private)
build_json_obj_leads :: proc(
	keys: []string,
	fields: []query.Projection_Field,
	pretty: bool,
	alloc: runtime.Allocator,
) -> (
	buf: [dynamic]u8,
	slices: [][]u8,
	err: runtime.Allocator_Error,
) {
	n := len(keys) if len(keys) > 0 else len(fields)
	buf.allocator = alloc
	offs := make([][2]int, n, alloc) or_return
	defer delete(offs, alloc)
	for i in 0 ..< n {
		lo := len(buf)
		prefix := ("{\n  " if i == 0 else ",\n  ") if pretty else ("{" if i == 0 else ",")
		key := keys[i] if len(keys) > 0 else fields[i].key
		if _, e := append(&buf, prefix); e != nil {
			delete(buf)
			return {}, nil, e
		}
		if e := append_json_string(&buf, key); e != nil {
			delete(buf)
			return {}, nil, e
		}
		if _, e := append(&buf, ": " if pretty else ":"); e != nil {
			delete(buf)
			return {}, nil, e
		}
		offs[i] = {lo, len(buf)}
	}
	slices, err = make([][]u8, n, alloc)
	if err != nil {
		delete(buf)
		return {}, nil, err
	}
	for pair, i in offs {
		slices[i] = buf[pair[0]:pair[1]]
	}
	return buf, slices, nil
}

@(private)
Direct_Emit_State :: struct {
	cfg:            Direct_Row_Cfg,
	need_header:    bool,
	header_emitted: ^bool,
	hdr_buf:        ^[dynamic]u8,
	buf:            ^[dynamic]u8,
	scratch:        ^[dynamic]u8,
	emit:           Emitter,
	emitted:        ^u64,
	has_last:       ^bool,
	last_falsy:     ^bool,
}

@(private = "file")
has_wrong_projected_field :: proc "contextless" (r: tape.Reader, n_fields: int) -> bool {
	for i in 0 ..< n_fields {
		if _, p, has := tape.answer(r, i, 0); has && (p == .Wrong_Kind || p == .Not_Loaded) {
			return true
		}
	}
	return false
}

@(private = "file")
node_is_falsy :: #force_inline proc "contextless" (doc: ^tape.Document, node: tape.Node_Index) -> bool {
	if node == tape.NO_NODE || int(node) >= len(doc.nodes) {
		return true
	}
	k := doc.nodes[node].kind
	return k == .Null || k == .False
}

@(private = "file")
answer_node :: #force_inline proc "contextless" (r: tape.Reader, idx: int) -> tape.Node_Index {
	node, p, has := tape.answer(r, idx, 0)
	return node if (has && p == .Found) else tape.NO_NODE
}

// Appends one formatted row (or `.Stream` sequence of rows) directly into `buf` without calling `emit`.
@(private = "file")
format_projected_row :: proc(
	cfg: ^Direct_Row_Cfg,
	doc: ^tape.Document,
	at_start: bool,
	buf: ^[dynamic]u8,
	scratch: ^[dynamic]u8,
	row_count: ^u64,
	last_falsy: ^bool,
) -> (wrong_kind: bool, werr: write.Error) {
	r := tape.Reader{doc = doc}
	pr := cfg.pr
	mode := cfg.mode
	dups := cfg.dups
	alloc := cfg.alloc
	append_nl := cfg.append_nl

	if pr.shape == .Single && mode == .Raw {
		node, p, has := tape.answer(r, 0, 0)
		if has && (p == .Wrong_Kind || p == .Not_Loaded) {
			return true, nil
		}
		if !has || p != .Found {
			if pr.omit_absent {
				row_count^ = 0
				return false, nil
			}
			append(buf, "null\n" if append_nl else "null") or_return
			row_count^ = 1
			last_falsy^ = true
			return false, nil
		}
		append_node_raw(buf, doc, node, scratch, alloc, dups) or_return
		if append_nl {
			append(buf, '\n') or_return
		}
		row_count^ = 1
		k := doc.nodes[node].kind
		last_falsy^ = k == .Null || k == .False
		return false, nil
	}

	n_fields := len(pr.fields)
	nodes_buf: [16]tape.Node_Index = ---
	use_cached := n_fields <= len(nodes_buf)
	if use_cached {
		for i in 0 ..< n_fields {
			node, p, has := tape.answer(r, i, 0)
			if has && (p == .Wrong_Kind || p == .Not_Loaded) {
				return true, nil
			}
			nodes_buf[i] = node if (has && p == .Found) else tape.NO_NODE
		}
	} else if has_wrong_projected_field(r, n_fields) {
		return true, nil
	}
	if mode == .Csv || mode == .Tsv {
		delim := u8('\t') if mode == .Tsv else u8(',')
		if pr.shape == .Single || pr.shape == .Stream {
			base_flags := Dsv_Cell_Flags{.Single_Col} | ({.Infer} if cfg.dsv_infer else {})
			count := 1 if pr.shape == .Single else n_fields
			emitted_here := u64(0)
			for i in 0 ..< count {
				node := nodes_buf[i] if use_cached else answer_node(r, i)
				if pr.omit_absent && node == tape.NO_NODE {
					continue
				}
				field_start := len(buf^)
				flags := base_flags | ({.At_Start} if (at_start && emitted_here == 0) else {})
				if err := append_node_dsv_cell(buf, doc, node, delim, flags, scratch, alloc); err != nil {
					resize(buf, field_start)
					row_count^ = emitted_here
					return false, err
				}
				if append_nl {
					if _, aerr := append(buf, '\n'); aerr != nil {
						resize(buf, field_start)
						row_count^ = emitted_here
						return false, aerr
					}
				}
				emitted_here += 1
				last_falsy^ = node_is_falsy(doc, node)
			}
			row_count^ = emitted_here
			return false, nil
		}
		base_flags := ({.Infer} if cfg.dsv_infer else Dsv_Cell_Flags{}) | ({.Single_Col} if n_fields <= 1 else {})
		for i in 0 ..< n_fields {
			if i > 0 {
				append(buf, delim) or_return
			}
			node := nodes_buf[i] if use_cached else answer_node(r, i)
			flags := base_flags | ({.At_Start} if (at_start && i == 0) else {})
			append_node_dsv_cell(buf, doc, node, delim, flags, scratch, alloc) or_return
		}
		if append_nl {
			append(buf, '\n') or_return
		}
		row_count^ = 1
		last_falsy^ = false
		return false, nil
	}

	is_raw := mode == .Raw
	switch pr.shape {
	case .Single, .Stream:
		count := 1 if pr.shape == .Single else n_fields
		emitted_here := u64(0)
		for i in 0 ..< count {
			node := nodes_buf[i] if use_cached else answer_node(r, i)
			if pr.omit_absent && node == tape.NO_NODE {
				continue
			}
			if is_raw {
				append_node_raw(buf, doc, node, scratch, alloc, dups) or_return
			} else {
				append_node_compact_json(buf, doc, node, scratch, alloc, dups) or_return
			}
			if append_nl {
				append(buf, '\n') or_return
			}
			emitted_here += 1
			last_falsy^ = node_is_falsy(doc, node)
		}
		row_count^ = emitted_here
	case .Array, .Object:
		is_obj := pr.shape == .Object
		if is_obj && len(cfg.obj_prefixes) == n_fields {
			for i in 0 ..< n_fields {
				append(buf, ..cfg.obj_prefixes[i]) or_return
				node := nodes_buf[i] if use_cached else answer_node(r, i)
				append_node_compact_json(buf, doc, node, scratch, alloc, dups) or_return
			}
			append(buf, "}\n" if append_nl else "}") or_return
		} else {
			append(buf, '{' if is_obj else '[') or_return
			for f, i in pr.fields {
				if i > 0 {
					append(buf, ',') or_return
				}
				if is_obj {
					append_json_string(buf, f.key) or_return
					append(buf, ':') or_return
				}
				node := nodes_buf[i] if use_cached else answer_node(r, i)
				append_node_compact_json(buf, doc, node, scratch, alloc, dups) or_return
			}
			append(buf, '}' if is_obj else ']') or_return
			if append_nl {
				append(buf, '\n') or_return
			}
		}
		row_count^ = 1
		last_falsy^ = false
	case .None:
		return true, nil
	}
	return false, nil
}

@(private)
emit_projected_doc :: proc(
	st: ^Direct_Emit_State,
	doc: ^tape.Document,
) -> (ok: bool, wrong_kind: bool, werr: write.Error) {
	pr := st.cfg.pr
	mode := st.cfg.mode
	buf := st.buf
	if pr.shape == .Stream {
		r := tape.Reader{doc = doc}
		n_fields := len(pr.fields)
		if has_wrong_projected_field(r, n_fields) {
			return false, true, nil
		}
		is_raw := mode == .Raw
		is_dsv := mode == .Csv || mode == .Tsv
		delim := u8('\t') if mode == .Tsv else u8(',')
		base_flags := Dsv_Cell_Flags{.Single_Col} | ({.Infer} if st.cfg.dsv_infer else {})
		for i in 0 ..< n_fields {
			node := answer_node(r, i)
			if pr.omit_absent && node == tape.NO_NODE {
				continue
			}
			clear(buf)
			if is_dsv {
				flags := base_flags | ({.At_Start} if (st.emitted^ == 0 && !st.header_emitted^) else {})
				append_node_dsv_cell(buf, doc, node, delim, flags, st.scratch, st.cfg.alloc) or_return
			} else if is_raw {
				append_node_raw(buf, doc, node, st.scratch, st.cfg.alloc, st.cfg.dups) or_return
			} else {
				append_node_compact_json(buf, doc, node, st.scratch, st.cfg.alloc, st.cfg.dups) or_return
			}
			if st.cfg.append_nl {
				if _, aerr := append(buf, '\n'); aerr != nil {
					return false, false, aerr
				}
			}
			if !emit_bytes(st.emit, buf[:]) {
				return false, false, nil
			}
			st.emitted^ += 1
			st.has_last^ = true
			st.last_falsy^ = node_is_falsy(doc, node)
		}
		return true, false, nil
	}

	clear(buf)
	row_cnt: u64
	row_falsy: bool
	at_start := st.emitted^ == 0 && !st.header_emitted^ && !st.need_header
	wrong, rerr := format_projected_row(&st.cfg, doc, at_start, buf, st.scratch, &row_cnt, &row_falsy)
	if wrong || rerr != nil {
		return false, wrong, rerr
	}
	if row_cnt == 0 {
		return true, false, nil
	}
	if mode == .Csv || mode == .Tsv {
		hok, herr := emit_direct_header(st.need_header, st.header_emitted, st.hdr_buf, pr, mode, st.cfg.append_nl, st.emit, st.emitted)
		if !hok {
			return false, false, herr
		}
	}
	if !emit_bytes(st.emit, buf[:]) {
		return false, false, nil
	}
	st.emitted^ += row_cnt
	st.has_last^ = true
	st.last_falsy^ = row_falsy
	return true, false, nil
}
