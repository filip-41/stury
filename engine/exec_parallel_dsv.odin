package engine

import "base:intrinsics"
import "base:runtime"
import "stury:dsv"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/query"

// Coarse chunk-level (and bounded-chunk serial) direct execution for delimited tabular streams (`csv`, `tsv`, `plain`),
// built on `dsv.plan_chunks`, `dsv.Row_Cursor`, and `dsv.cell_decode`:
//   1. `Projection_Direct` (CSV/TSV/JSON/raw output directly from scanned cells).
//   2. `Records_Parallel` (fast direct JSON for `.`, plus coarse per-chunk `dsv.records_scan` for general filters).
//   3. `Conditional_Whole` (direct `tonumber` / scalar compare + direct CSV/TSV/JSON emit).

@(private = "file")
DSV_WAVE_BYTES :: 16 << 20

@(private = "file")
DSV_SERIAL_CHUNK_BYTES :: 256 << 10

@(private = "file")
Dsv_Header_Info :: struct {
	data_start: u64,
	width:      int,
	delim:      u8,
	keys:       []string,
	has_dups:   bool,
}

@(private = "file")
Dsv_Slot :: struct {
	buf:         [dynamic]u8,
	scratch:     [dynamic]u8,
	cells:       []dsv.Cell,
	cells_alloc: runtime.Allocator,
	end_pos:     u64,
	records:     u64,
	emitted:     u64,
	astray:      bool,
	first_bom:   bool,
	has_last:    bool,
	last_falsy:  bool,
	err:         Exec_Error,
	rerr:        tape.Error,
	werr:        write.Error,
}

@(private = "file")
dsv_slot_reset :: proc(s: ^Dsv_Slot) {
	clear(&s.buf)
	s.end_pos = 0
	s.records = 0
	s.emitted = 0
	s.astray = false
	s.first_bom = false
	s.has_last = false
	s.last_falsy = false
	s.err = .None
	s.rerr = nil
	s.werr = nil
}

@(private = "file")
dsv_cell_is_null :: #force_inline proc "contextless" (ci: int, cells: []dsv.Cell) -> bool #no_bounds_check {
	return ci < 0 || (cells[ci].lo == cells[ci].hi && !cells[ci].quoted)
}

@(private = "file")
dsv_cell_is_empty_str :: #force_inline proc "contextless" (ci: int, cells: []dsv.Cell) -> bool #no_bounds_check {
	return ci >= 0 && cells[ci].lo == cells[ci].hi && cells[ci].quoted
}

@(private = "file")
dsv_cell_starts_with_bom :: #force_inline proc "contextless" (src: []u8, c: dsv.Cell) -> bool #no_bounds_check {
	return c.hi - c.lo >= 3 && src[c.lo] == 0xEF && src[c.lo + 1] == 0xBB && src[c.lo + 2] == 0xBF
}

@(private = "file")
dsv_slot_destroy :: proc(s: ^Dsv_Slot) {
	delete(s.buf)
	delete(s.scratch)
	if s.cells != nil {
		delete(s.cells, s.cells_alloc)
	}
}

@(private = "file")
dsv_spec_delim :: #force_inline proc "contextless" (spec: dsv.Spec, custom: u8) -> u8 {
	return custom if custom != 0 else ('\t' if spec == .Tsv else ',')
}

@(private = "file")
dsv_fast_eligible :: proc "contextless" (dspec: dsv.Spec, ro: tape.Options, opts: ^Exec_Options, allow_infer := false) -> bool {
	if ro.pieces != nil || ro.tolerate != {} || ro.budget != {} || ro.dups == .All || opts.max_bytes != 0 || opts.skip_bad {
		return false
	}
	if dopts, has_d := ro.format.(tape.Dsv_Options); has_d {
		if dopts.no_header || (!allow_infer && dopts.infer) || dopts.comment != 0 {
			return false
		}
	}
	return dspec == .Csv || dspec == .Tsv || dspec == .Plain
}

// Plans record-boundary chunks over `src[lo_start:hi_end]` via `dsv.plan_chunks`, capped at 4 chunks per worker.
@(private = "file")
plan_dsv_coarse_chunks :: proc(
	src: []u8,
	lo_start, hi_end: u64,
	dspec: dsv.Spec,
	runner: ^tape.Runner,
	chunks: []tape.Record_Chunk,
	partial: bool,
	alloc: runtime.Allocator,
) -> int {
	if hi_end <= lo_start || runner == nil || runner.threads <= 0 || int(hi_end - lo_start) < max(RECORDS_PARALLEL_FROM, 4096) {
		return 0
	}
	want := min(len(chunks), (runner.threads + 1) * 4)
	return dsv.plan_chunks(src[:hi_end], lo_start, dspec, runner, chunks[:want], partial, {}, alloc)
}

@(private = "file")
buf_ensure :: #force_inline proc(buf: ^[dynamic]u8, extra: int) -> runtime.Allocator_Error {
	need := len(buf^) + extra
	if need <= cap(buf^) {
		return nil
	}
	return reserve(buf, max(need, cap(buf^) * 2))
}

@(private = "file")
buf_push_bytes_unchecked :: #force_inline proc "contextless" (dst: [^]u8, cur: ^int, b: []u8) #no_bounds_check {
	n := len(b)
	if n > 0 {
		kernel.copy_short(&dst[cur^], raw_data(b), n)
		cur^ += n
	}
}

// Decodes cell `c` via `dsv.cell_decode` (zero-copy when `!c.has_esc`, else into `stack` or `scratch`).
@(private = "file")
decode_dsv_cell_into :: #force_inline proc(src: []u8, dspec: dsv.Spec, c: dsv.Cell, stack: []u8, scratch: ^[dynamic]u8) -> (text: string, aerr: runtime.Allocator_Error) #no_bounds_check {
	if !c.has_esc {
		return string(src[c.lo:c.hi]), nil
	}
	need := c.hi - c.lo
	out: []u8
	if need <= len(stack) {
		out = stack[:need]
	} else {
		if cap(scratch^) < need {
			reserve(scratch, need) or_return
		}
		resize(scratch, need) or_return
		out = scratch[:need]
	}
	s, _ := dsv.cell_decode(src, dspec, c, out)
	return s, nil
}

// ---- Header parsing & validation via `dsv.records_open` ----

@(private = "file")
parse_dsv_header :: proc(
	src: []u8,
	dspec: dsv.Spec,
	ro: tape.Options,
	alloc: runtime.Allocator,
) -> (hdr: Dsv_Header_Info, err_res: Exec_Result, empty_done: bool, ok: bool) {
	open_ro := ro
	open_ro.runner = nil
	r := dsv.records_open(src, .Lines, dspec, open_ro)
	defer tape.destroy_records(&r)
	if r.err != nil {
		return {}, {err = .No_Memory if is_alloc_err(r.err) else .Read_Error, read_err = r.err}, false, false
	}
	if r.at == .Done || r.width <= 0 {
		return {}, {}, true, true
	}

	dopts, _ := ro.format.(tape.Dsv_Options)
	delim := dsv_spec_delim(dspec, dopts.delimiter)
	width := r.width

	// Scan the already-validated header row from `src[:r.pos]` to obtain exact cell spans for any header width.
	cells, cerr := make([]dsv.Cell, width, alloc)
	if cerr != nil {
		return {}, {err = .No_Memory, read_err = cerr}, false, false
	}
	defer delete(cells, alloc)

	p := spell.bom_length(src)
	hdr_cur := dsv.row_cursor_init()
	_, got, astray := dsv.row_cursor_next(&hdr_cur, src, &p, int(r.pos), dspec, delim, cells)
	if !got || astray {
		return {}, {}, false, false
	}

	keys, kerr := make([]string, width, alloc)
	if kerr != nil {
		return {}, {err = .No_Memory, read_err = kerr}, false, false
	}
	scratch: [dynamic]u8
	scratch.allocator = alloc
	defer delete(scratch)
	stack_buf: [256]u8 = ---
	for i in 0 ..< width {
		s, serr := decode_dsv_cell_into(src, dspec, cells[i], stack_buf[:], &scratch)
		if serr != nil {
			for j in 0 ..< i {
				delete(keys[j], alloc)
			}
			delete(keys, alloc)
			return {}, {err = .No_Memory, read_err = serr}, false, false
		}
		cloned, cl_err := make([]u8, len(s), alloc)
		if cl_err != nil {
			for j in 0 ..< i {
				delete(keys[j], alloc)
			}
			delete(keys, alloc)
			return {}, {err = .No_Memory, read_err = cl_err}, false, false
		}
		copy(cloned, s)
		keys[i] = string(cloned)
	}

	has_dups := false
	if width <= 64 {
		dup_loop: for i in 0 ..< width {
			for j in i + 1 ..< width {
				if keys[i] == keys[j] {
					has_dups = true
					break dup_loop
				}
			}
		}
	} else {
		seen := make(map[string]struct{}, width, alloc)
		defer delete(seen)
		for k in keys {
			if k in seen {
				has_dups = true
				break
			}
			seen[k] = {}
		}
	}

	return Dsv_Header_Info{
		data_start = r.pos,
		width      = width,
		delim      = delim,
		keys       = keys,
		has_dups   = has_dups,
	}, {}, false, true
}

@(private = "file")
destroy_dsv_header :: proc(hdr: ^Dsv_Header_Info, alloc: runtime.Allocator) {
	for k in hdr.keys {
		delete(k, alloc)
	}
	delete(hdr.keys, alloc)
	hdr^ = {}
}

// ---- Direct cell formatting into chunk buffers ----

@(private = "file")
append_dsv_cell_as_csv :: #force_inline proc(
	buf: ^[dynamic]u8,
	src: []u8,
	dspec: dsv.Spec,
	in_delim: u8,
	c: dsv.Cell,
	stack: []u8,
	scratch: ^[dynamic]u8,
	quote_empty_string := false,
) -> runtime.Allocator_Error #no_bounds_check {
	if dspec == .Csv {
		if !c.quoted {
			raw := src[c.lo:c.hi]
			if in_delim == ',' {
				buf_ensure(buf, len(raw)) or_return
				cur := len(buf^)
				buf_push_bytes_unchecked(raw_data(buf^), &cur, raw)
				(^runtime.Raw_Dynamic_Array)(buf).len = cur
				return nil
			}
			return append_dsv_escaped(buf, string(raw), ',')
		}
		inner := src[c.lo:c.hi]
		if len(inner) == 0 {
			if quote_empty_string {
				buf_ensure(buf, 2) or_return
				cur := len(buf^)
				dst := raw_data(buf^)
				dst[cur], dst[cur + 1] = '"', '"'
				(^runtime.Raw_Dynamic_Array)(buf).len = cur + 2
			}
			return nil
		}
		if c.has_esc || find_dsv_special(inner, ',') >= 0 {
			// Original quoted slice is already RFC 4180 canonical with enclosing quotes and `""` escapes.
			full := src[c.lo - 1 : c.hi + 1]
			buf_ensure(buf, len(full)) or_return
			cur := len(buf^)
			buf_push_bytes_unchecked(raw_data(buf^), &cur, full)
			(^runtime.Raw_Dynamic_Array)(buf).len = cur
			return nil
		}
		buf_ensure(buf, len(inner)) or_return
		cur := len(buf^)
		buf_push_bytes_unchecked(raw_data(buf^), &cur, inner)
		(^runtime.Raw_Dynamic_Array)(buf).len = cur
		return nil
	}
	text := decode_dsv_cell_into(src, dspec, c, stack, scratch) or_return
	return append_dsv_escaped(buf, text, ',')
}

@(private = "file")
append_dsv_cell_as_tsv :: #force_inline proc(
	buf: ^[dynamic]u8,
	src: []u8,
	dspec: dsv.Spec,
	in_delim: u8,
	c: dsv.Cell,
	stack: []u8,
	scratch: ^[dynamic]u8,
) -> runtime.Allocator_Error #no_bounds_check {
	if dspec == .Tsv && in_delim == '\t' {
		raw := src[c.lo:c.hi]
		buf_ensure(buf, len(raw)) or_return
		cur := len(buf^)
		buf_push_bytes_unchecked(raw_data(buf^), &cur, raw)
		(^runtime.Raw_Dynamic_Array)(buf).len = cur
		return nil
	}
	text := decode_dsv_cell_into(src, dspec, c, stack, scratch) or_return
	return append_dsv_escaped(buf, text, '\t')
}

@(private = "file")
append_dsv_cell_as_json :: #force_inline proc(
	buf: ^[dynamic]u8,
	src: []u8,
	dspec: dsv.Spec,
	c: dsv.Cell,
	stack: []u8,
	scratch: ^[dynamic]u8,
	infer := false,
) -> runtime.Allocator_Error #no_bounds_check {
	if c.lo == c.hi && !c.quoted {
		buf_ensure(buf, 4) or_return
		cur := len(buf^)
		intrinsics.unaligned_store((^u32le)(&raw_data(buf^)[cur]), 0x6c6c756e) // "null"
		(^runtime.Raw_Dynamic_Array)(buf).len = cur + 4
		return nil
	}
	if infer && !c.quoted && !c.has_esc {
		clen := c.hi - c.lo
		if tape.infer_token(raw_data(src), u64(c.lo), u32(clen)).kind != .String {
			buf_ensure(buf, clen) or_return
			cur := len(buf^)
			buf_push_bytes_unchecked(raw_data(buf^), &cur, src[c.lo:c.hi])
			(^runtime.Raw_Dynamic_Array)(buf).len = cur
			return nil
		}
	}
	if !c.has_esc {
		return append_json_string(buf, string(src[c.lo:c.hi]))
	}
	text := decode_dsv_cell_into(src, dspec, c, stack, scratch) or_return
	return append_json_string(buf, text)
}

@(private = "file")
append_dsv_cell_as_raw :: #force_inline proc(
	buf: ^[dynamic]u8,
	src: []u8,
	dspec: dsv.Spec,
	c: dsv.Cell,
	stack: []u8,
	scratch: ^[dynamic]u8,
) -> runtime.Allocator_Error #no_bounds_check {
	if c.lo == c.hi && !c.quoted {
		buf_ensure(buf, 4) or_return
		cur := len(buf^)
		intrinsics.unaligned_store((^u32le)(&raw_data(buf^)[cur]), 0x6c6c756e) // "null"
		(^runtime.Raw_Dynamic_Array)(buf).len = cur + 4
		return nil
	}
	text := decode_dsv_cell_into(src, dspec, c, stack, scratch) or_return
	raw := transmute([]u8)text
	buf_ensure(buf, len(raw)) or_return
	cur := len(buf^)
	buf_push_bytes_unchecked(raw_data(buf^), &cur, raw)
	(^runtime.Raw_Dynamic_Array)(buf).len = cur
	return nil
}

// ---- Shared parallel DSV worker, JSON-row, and wave-runner helpers ----

@(private = "file")
dsv_prepare_chunk_slot :: #force_inline proc(
	slot: ^Dsv_Slot,
	want_cap: int,
	width: int,
	stack_cells: []dsv.Cell,
	lalloc: runtime.Allocator,
) -> (cells: []dsv.Cell, ok: bool) {
	if slot.buf.allocator.procedure == nil {
		slot.buf.allocator = lalloc
	}
	if slot.scratch.allocator.procedure == nil {
		slot.scratch.allocator = lalloc
	}
	if cap(slot.buf) < want_cap {
		if aerr := reserve(&slot.buf, want_cap); aerr != nil {
			slot.err, slot.rerr = .No_Memory, aerr
			return nil, false
		}
	}
	if width <= len(stack_cells) {
		return stack_cells[:width], true
	}
	if len(slot.cells) < width {
		if slot.cells != nil {
			delete(slot.cells, slot.cells_alloc)
			slot.cells = nil
		}
		buf, cerr := make([]dsv.Cell, width, lalloc)
		if cerr != nil {
			slot.err, slot.rerr = .No_Memory, cerr
			return nil, false
		}
		slot.cells, slot.cells_alloc = buf, lalloc
	}
	return slot.cells[:width], true
}

@(private = "file")
append_dsv_row_as_json_obj :: #force_inline proc(
	slot: ^Dsv_Slot,
	src: []u8,
	dspec: dsv.Spec,
	leads: [][]u8,
	leads_total: int,
	pretty: bool,
	row: dsv.Row,
	cells: []dsv.Cell,
	stack_dec: []u8,
	infer := false,
) -> bool #no_bounds_check {
	width := len(cells)
	if row.plain {
		extra := leads_total + (row.hi - row.lo) + width * 4 + 4
		if aerr := buf_ensure(&slot.buf, extra); aerr != nil {
			slot.err, slot.rerr = .No_Memory, aerr
			return false
		}
		dst := raw_data(slot.buf)
		cur := len(slot.buf)
		raw_src := raw_data(src)
		for ci in 0 ..< width {
			lead := leads[ci]
			ln := len(lead)
			kernel.copy_short(&dst[cur], raw_data(lead), ln)
			cur += ln
			cell := cells[ci]
			clen := cell.hi - cell.lo
			if clen == 0 {
				intrinsics.unaligned_store((^u32le)(&dst[cur]), 0x6c6c756e) // "null"
				cur += 4
			} else if infer && tape.infer_token(raw_src, u64(cell.lo), u32(clen)).kind != .String {
				intrinsics.mem_copy_non_overlapping(&dst[cur], &raw_src[cell.lo], clen)
				cur += clen
			} else {
				dst[cur] = '"'
				cur += 1
				kernel.copy_short(&dst[cur], &raw_src[cell.lo], clen)
				cur += clen
				dst[cur] = '"'
				cur += 1
			}
		}
		if pretty {
			dst[cur], dst[cur + 1], dst[cur + 2] = '\n', '}', '\n'
			cur += 3
		} else {
			dst[cur], dst[cur + 1] = '}', '\n'
			cur += 2
		}
		(^runtime.Raw_Dynamic_Array)(&slot.buf).len = cur
		return true
	}
	close_tail := "\n}\n" if pretty else "}\n"
	for ci in 0 ..< width {
		if _, aerr := append(&slot.buf, ..leads[ci]); aerr != nil {
			slot.err, slot.rerr = .No_Memory, aerr
			return false
		}
		if aerr := append_dsv_cell_as_json(&slot.buf, src, dspec, cells[ci], stack_dec, &slot.scratch, infer); aerr != nil {
			slot.err, slot.rerr = .No_Memory, aerr
			return false
		}
	}
	if _, aerr := append(&slot.buf, close_tail); aerr != nil {
		slot.err, slot.rerr = .No_Memory, aerr
		return false
	}
	return true
}

@(private = "file")
Dsv_Wave_State :: struct {
	win_lo:   u64,
	first_nc: int,
	wave_idx: int,
}

@(private = "file")
dsv_next_wave :: proc(
	ws: ^Dsv_Wave_State,
	src: []u8,
	dspec: dsv.Spec,
	runner: ^tape.Runner,
	chunks: []tape.Record_Chunk,
	alloc: runtime.Allocator,
) -> (wave_n: int, ok: bool) {
	if ws.wave_idx == 0 {
		return ws.first_nc, true
	}
	win_hi := next_delim_wave(src, ws.win_lo, '\n', DSV_WAVE_BYTES)
	wave_n = plan_dsv_coarse_chunks(src, ws.win_lo, win_hi, dspec, runner, chunks, win_hi < u64(len(src)), alloc)
	return wave_n, wave_n > 0
}

@(private = "file")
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

@(private = "file")
run_dsv_slot_waves :: proc(
	src: []u8,
	data_start: u64,
	dspec: dsv.Spec,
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
		nc = plan_dsv_coarse_chunks(src, data_start, first_hi, dspec, runner, chunks[:], first_hi < u64(len(src)), opts.allocator)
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
	ws := Dsv_Wave_State{win_lo = data_start, first_nc = nc}
	for ws.win_lo < u64(len(src)) {
		wave_n, ok := dsv_next_wave(&ws, src, dspec, runner, chunks[:], opts.allocator)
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
		ws.win_lo = chunks[wave_n - 1].hi
		ws.wave_idx += 1
	}
	return res, 0, true
}

// ============================================================================
// 1. Parallel Coarse DSV `Projection_Direct` (`cols_raw`, `cols_quoted_raw`, etc.)
// ============================================================================

@(private = "file")
append_dsv_mapped_cell_json :: #force_inline proc(
	buf: ^[dynamic]u8,
	src: []u8,
	dspec: dsv.Spec,
	ci: int,
	cells: []dsv.Cell,
	stack_dec: []u8,
	scratch: ^[dynamic]u8,
) -> runtime.Allocator_Error #no_bounds_check {
	if ci >= 0 {
		return append_dsv_cell_as_json(buf, src, dspec, cells[ci], stack_dec, scratch)
	}
	_, err := append(buf, "null")
	return err
}

@(private)
exec_dsv_projection_direct_parallel :: proc(
	dec: ^Decision,
	src: []u8,
	ro: tape.Options,
	pr: ^query.Projection_Template,
	need_header: bool,
	opts: ^Exec_Options,
) -> (res: Exec_Result, tail_pos: u64, handled: bool) {
	dspec, is_dsv := dec.spec.(dsv.Spec)
	if !is_dsv || !dsv_fast_eligible(dspec, ro, opts) || !opts.coalesce_emit || !opts.direct_append_nl {
		return {}, 0, false
	}
	// Every projected field must be a single top-level column `tape.Name` (DSV rows are flat objects).
	n_fields := len(pr.fields)
	if n_fields == 0 {
		return {}, 0, false
	}
	for f in pr.fields {
		if len(f.path) != 1 {
			return {}, 0, false
		}
		if _, is_name := f.path[0].(tape.Name); !is_name {
			return {}, 0, false
		}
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

	// Map each projected field to its column index (first-wins under `.First`, last-wins otherwise, -1 if missing).
	col_map, cm_err := make([]int, n_fields, opts.allocator)
	if cm_err != nil {
		return {err = .No_Memory, read_err = cm_err}, 0, true
	}
	defer delete(col_map, opts.allocator)
	keep_first := ro.dups == .First
	for f, fi in pr.fields {
		name := string(f.path[0].(tape.Name))
		idx := -1
		for hk, ci in hdr.keys {
			if hk == name {
				idx = ci
				if keep_first {
					break
				}
			}
		}
		col_map[fi] = idx
	}

	// Precompute JSON member leads when projecting to compact JSON object `{k1:.c1, k2:.c2}`.
	json_leads_buf: [dynamic]u8
	json_leads: [][]u8
	if opts.direct_out == .Json && pr.shape == .Object {
		l_err: runtime.Allocator_Error
		json_leads_buf, json_leads, l_err = build_json_obj_leads(nil, pr.fields, false, opts.allocator)
		if l_err != nil {
			return {err = .No_Memory, read_err = l_err}, 0, true
		}
	}
	defer {
		delete(json_leads, opts.allocator)
		delete(json_leads_buf)
	}

	Proj_Job :: struct {
		src:         []u8,
		dspec:       dsv.Spec,
		delim:       u8,
		width:       int,
		pr:          ^query.Projection_Template,
		col_map:     []int,
		json_leads:  [][]u8,
		out_mode:    Direct_Output,
		need_header: bool,
		alloc_wrap:  hook.Locked_Allocator,
	}

	job := Proj_Job{
		src         = src,
		dspec       = dspec,
		delim       = hdr.delim,
		width       = hdr.width,
		pr          = pr,
		col_map     = col_map,
		json_leads  = json_leads,
		out_mode    = opts.direct_out,
		need_header = need_header,
	}
	hook.locked_allocator_init(&job.alloc_wrap, opts.allocator)

	emit_proj_row_dsv :: #force_inline proc(
		$IS_TSV: bool,
		j: ^Proj_Job,
		slot: ^Dsv_Slot,
		row: dsv.Row,
		cells: []dsv.Cell,
		stack_dec: []u8,
	) -> bool #no_bounds_check {
		n_fields := len(j.col_map)
		if j.pr.shape == .Stream {
			for fi in 0 ..< n_fields {
				ci := j.col_map[fi]
				if dsv_cell_is_null(ci, cells) || (IS_TSV && dsv_cell_is_empty_str(ci, cells)) {
					slot.astray = true
					return false
				}
				if intrinsics.expect(slot.emitted == 0 && !j.need_header, false) && dsv_cell_starts_with_bom(j.src, cells[ci]) {
					slot.first_bom = true
				}
				when IS_TSV {
					aerr := append_dsv_cell_as_tsv(&slot.buf, j.src, j.dspec, j.delim, cells[ci], stack_dec, &slot.scratch)
				} else {
					aerr := append_dsv_cell_as_csv(&slot.buf, j.src, j.dspec, j.delim, cells[ci], stack_dec, &slot.scratch, true)
				}
				if aerr != nil {
					slot.err, slot.rerr = .No_Memory, aerr
					return false
				}
				if _, nl_err := append(&slot.buf, '\n'); nl_err != nil {
					slot.err, slot.rerr = .No_Memory, nl_err
					return false
				}
				slot.emitted += 1
			}
			slot.has_last, slot.last_falsy = true, false
			return true
		}
		if n_fields == 1 && dsv_cell_is_null(j.col_map[0], cells) {
			slot.astray = true
			return false
		}
		if intrinsics.expect(slot.emitted == 0 && !j.need_header, false) {
			if c0 := j.col_map[0]; c0 >= 0 && dsv_cell_starts_with_bom(j.src, cells[c0]) {
				slot.first_bom = true
			}
		}
		when !IS_TSV {
			// Single-reserve zero-escape fast path for unquoted CSV -> CSV rows (`cols_raw`).
			if j.dspec == .Csv && j.delim == ',' && !row.had_quoted {
				if aerr := buf_ensure(&slot.buf, (row.hi - row.lo) + n_fields + 2); aerr != nil {
					slot.err, slot.rerr = .No_Memory, aerr
					return false
				}
				dst := raw_data(slot.buf)
				cur := len(slot.buf)
				raw_src := raw_data(j.src)
				for fi in 0 ..< n_fields {
					if fi > 0 {
						dst[cur] = ','
						cur += 1
					}
					ci := j.col_map[fi]
					if ci >= 0 {
						cell := cells[ci]
						clen := cell.hi - cell.lo
						if clen > 0 {
							kernel.copy_short(&dst[cur], &raw_src[cell.lo], clen)
							cur += clen
						}
					}
				}
				dst[cur] = '\n'
				(^runtime.Raw_Dynamic_Array)(&slot.buf).len = cur + 1
				slot.emitted += 1
				slot.has_last, slot.last_falsy = true, false
				return true
			}
		}
		out_delim := u8('\t') when IS_TSV else u8(',')
		for fi in 0 ..< n_fields {
			if fi > 0 {
				if _, aerr := append(&slot.buf, out_delim); aerr != nil {
					slot.err, slot.rerr = .No_Memory, aerr
					return false
				}
			}
			ci := j.col_map[fi]
			when IS_TSV {
				if dsv_cell_is_empty_str(ci, cells) {
					slot.astray = true
					return false
				}
			}
			if ci >= 0 {
				when IS_TSV {
					aerr := append_dsv_cell_as_tsv(&slot.buf, j.src, j.dspec, j.delim, cells[ci], stack_dec, &slot.scratch)
				} else {
					aerr := append_dsv_cell_as_csv(&slot.buf, j.src, j.dspec, j.delim, cells[ci], stack_dec, &slot.scratch, true)
				}
				if aerr != nil {
					slot.err, slot.rerr = .No_Memory, aerr
					return false
				}
			}
		}
		if _, aerr := append(&slot.buf, '\n'); aerr != nil {
			slot.err, slot.rerr = .No_Memory, aerr
			return false
		}
		slot.emitted += 1
		slot.has_last, slot.last_falsy = true, false
		return true
	}

	emit_proj_row_lines :: #force_inline proc(
		$IS_RAW: bool,
		j: ^Proj_Job,
		slot: ^Dsv_Slot,
		cells: []dsv.Cell,
		stack_dec: []u8,
	) -> bool #no_bounds_check {
		n_fields := len(j.col_map)
		for fi in 0 ..< n_fields {
			ci := j.col_map[fi]
			aerr: runtime.Allocator_Error
			when IS_RAW {
				if ci >= 0 {
					aerr = append_dsv_cell_as_raw(&slot.buf, j.src, j.dspec, cells[ci], stack_dec, &slot.scratch)
				} else {
					_, aerr = append(&slot.buf, "null")
				}
			} else {
				aerr = append_dsv_mapped_cell_json(&slot.buf, j.src, j.dspec, ci, cells, stack_dec, &slot.scratch)
			}
			if aerr != nil {
				slot.err, slot.rerr = .No_Memory, aerr
				return false
			}
			if _, nl_err := append(&slot.buf, '\n'); nl_err != nil {
				slot.err, slot.rerr = .No_Memory, nl_err
				return false
			}
		}
		slot.emitted += u64(n_fields)
		slot.has_last, slot.last_falsy = true, dsv_cell_is_null(j.col_map[n_fields - 1], cells)
		return true
	}

	run_proj_chunk :: proc(arg: rawptr, k: int) #no_bounds_check {
		w := (^Dsv_Wave_Ctx(Proj_Job))(arg)
		j := w.job
		lalloc := j.alloc_wrap.backing if w.serial else hook.locked_allocator(&j.alloc_wrap)
		slot := &w.slots[k]
		c := w.chunks[k]
		chunk_bytes := min(int(c.hi - c.lo), w.serial_step) if w.serial else int(c.hi - c.lo)
		want_cap := max(chunk_bytes * 2, 1024) if j.out_mode == .Json else max(chunk_bytes * (len(j.col_map) + 1) / max(j.width, 1) + 4096, 1024)
		stack_cells: [64]dsv.Cell = ---
		cells, prep_ok := dsv_prepare_chunk_slot(slot, want_cap, j.width, stack_cells[:], lalloc)
		if !prep_ok {
			return
		}

		stack_dec: [256]u8 = ---
		pos := int(c.lo)
		end := int(c.hi)
		stop_at := min(pos + w.serial_step, end) if w.serial else end
		n_fields := len(j.col_map)
		out_mode := j.out_mode
		shape := j.pr.shape
		cur := dsv.row_cursor_init()

		for pos < stop_at {
			row, ok, astray := dsv.row_cursor_next(&cur, j.src, &pos, end, j.dspec, j.delim, cells)
			if astray {
				slot.astray = true
				return
			}
			if !ok {
				break
			}
			slot.records += 1

			switch out_mode {
			case .Csv:
				if !emit_proj_row_dsv(false, j, slot, row, cells, stack_dec[:]) {
					return
				}
			case .Tsv:
				if !emit_proj_row_dsv(true, j, slot, row, cells, stack_dec[:]) {
					return
				}
			case .Raw:
				if !emit_proj_row_lines(true, j, slot, cells, stack_dec[:]) {
					return
				}
			case .Json:
				switch shape {
				case .Single, .Stream:
					if !emit_proj_row_lines(false, j, slot, cells, stack_dec[:]) {
						return
					}
				case .Array:
					if _, aerr := append(&slot.buf, '['); aerr != nil {
						slot.err, slot.rerr = .No_Memory, aerr
						return
					}
					for fi in 0 ..< n_fields {
						if fi > 0 {
							if _, aerr := append(&slot.buf, ','); aerr != nil {
								slot.err, slot.rerr = .No_Memory, aerr
								return
							}
						}
						if aerr := append_dsv_mapped_cell_json(&slot.buf, j.src, j.dspec, j.col_map[fi], cells, stack_dec[:], &slot.scratch); aerr != nil {
							slot.err, slot.rerr = .No_Memory, aerr
							return
						}
					}
					if _, aerr := append(&slot.buf, "]\n"); aerr != nil {
						slot.err, slot.rerr = .No_Memory, aerr
						return
					}
					slot.emitted += 1
					slot.has_last, slot.last_falsy = true, false
				case .Object:
					for fi in 0 ..< n_fields {
						if _, aerr := append(&slot.buf, ..j.json_leads[fi]); aerr != nil {
							slot.err, slot.rerr = .No_Memory, aerr
							return
						}
						if aerr := append_dsv_mapped_cell_json(&slot.buf, j.src, j.dspec, j.col_map[fi], cells, stack_dec[:], &slot.scratch); aerr != nil {
							slot.err, slot.rerr = .No_Memory, aerr
							return
						}
					}
					if _, aerr := append(&slot.buf, "}\n"); aerr != nil {
						slot.err, slot.rerr = .No_Memory, aerr
						return
					}
					slot.emitted += 1
					slot.has_last, slot.last_falsy = true, false
				case .None:
					slot.astray = true
					return
				}
			}
		}
		slot.end_pos = u64(pos)
		if !dsv.row_cursor_valid_utf8(&cur, j.src[c.lo:pos]) {
			slot.astray = true
		}
	}

	return run_dsv_slot_waves(src, hdr.data_start, dspec, ro.runner if dec.parallel else nil, opts, &job, run_proj_chunk, need_header, pr, nil)
}

// ============================================================================
// 2. Parallel Coarse DSV `Records_Parallel` (`to_json` `.` + general DSV filters)
// ============================================================================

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

	// Fast path 2a: direct CSV/TSV -> compact/pretty2 JSON for identity `.` (`to_json`), with or without `--infer`.
	if opts.fast_json != .None && !dec.keep_facts && !dec.keep_origins && opts.coalesce_emit && dsv_fast_eligible(dspec, ro, opts, allow_infer = true) {
		if fres, ftail, ok := exec_dsv_fast_json_parallel(src, dspec, ro, opts); ok {
			return fres, ftail, true
		}
	}

	// General path 2b: coarse parallel DSV chunks with per-chunk `dsv.records_scan` + per-chunk worker.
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

	first_hi := next_delim_wave(src, hdr.data_start, '\n', DSV_WAVE_BYTES)
	chunks: [tape.MAX_RECORD_CHUNKS]tape.Record_Chunk = ---
	nc := plan_dsv_coarse_chunks(src, hdr.data_start, first_hi, dspec, ro.runner, chunks[:], first_hi < u64(len(src)), opts.allocator)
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
		lalloc := hook.locked_allocator(&j.alloc_wrap)
		chunk_idx := j.wave_base + k
		slot := &j.slots[k]
		c := j.chunks[k]
		if slot.out_buf.allocator.procedure == nil { slot.out_buf.allocator = lalloc }
		if slot.offs.allocator.procedure == nil { slot.offs.allocator = lalloc }
		if slot.lens.allocator.procedure == nil { slot.lens.allocator = lalloc }
		want_cap := max(int(c.hi - c.lo), 256)
		if cap(slot.out_buf) < want_cap {
			if rerr := reserve(&slot.out_buf, want_cap); rerr != nil {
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
			slot.read_err_fallback = true
		}
	}

	ws := Dsv_Wave_State{win_lo = hdr.data_start, first_nc = nc}
	wave_base := 0
	for ws.win_lo < u64(len(src)) {
		wave_n, ok := dsv_next_wave(&ws, src, dspec, ro.runner, chunks[:], opts.allocator)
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

		if res.emitted == 0 && res.records == 0 {
			for k in 0 ..< wave_n {
				if slots[k].read_err_fallback {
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
		ws.win_lo = chunks[wave_n - 1].hi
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
		slot.end_pos = u64(pos)
		if !dsv.row_cursor_valid_utf8(&cur, j.src[c.lo:pos]) {
			slot.astray = true
		}
	}

	return run_dsv_slot_waves(src, hdr.data_start, dspec, ro.runner, opts, &job, run_json_chunk, false, nil, nil)
}

// ============================================================================
// 3. Parallel Coarse DSV `Conditional_Whole` (`filter_raw`, `select(...)`)
// ============================================================================

@(private = "file")
eval_dsv_num_pred_cell :: #force_inline proc "contextless" (
	b: []u8,
	pred: Numeric_Pred,
) -> (matched, astray: bool) #no_bounds_check {
	n := len(b)
	if n == 0 {
		return false, true
	}
	// Ultra-fast exact integer parse for canonical JSON integers (e.g. "9402", "-12", "0").
	if pred.rhs_is_int && n <= 18 {
		i := 0
		neg := false
		if b[0] == '-' {
			if n == 1 {
				return false, true
			}
			neg = true
			i = 1
		}
		c0 := b[i]
		if c0 >= '1' && c0 <= '9' {
			val := i64(c0 - '0')
			i += 1
			all_digits := true
			for ; i < n; i += 1 {
				d := b[i] - '0'
				if d > 9 {
					all_digits = false
					break
				}
				val = val * 10 + i64(d)
			}
			if all_digits {
				if neg {
					val = -val
				}
				return compare_ord_op(val, pred.rhs_i64, pred.op), false
			}
		} else if c0 == '0' && i + 1 == n {
			return compare_ord_op(i64(0), pred.rhs_i64, pred.op), false
		}
	}

	// General strict JSON number parse (handles floats, exponents, wide ints).
	num, ok := spell.number_strict(b, 0, u64(n))
	if !ok {
		return false, true
	}
	switch num.kind {
	case .Int:
		v := i64(num.bits)
		if pred.rhs_is_int {
			return compare_ord_op(v, pred.rhs_i64, pred.op), false
		}
		return compare_ord_op(f64(v), pred.rhs_f64, pred.op), false
	case .Uint:
		if pred.rhs_is_int {
			if pred.rhs_i64 < 0 {
				#partial switch pred.op {
				case .Eq, .Lt, .Le: return false, false
				case .Ne, .Gt, .Ge: return true, false
				}
			}
			return compare_ord_op(num.bits, u64(pred.rhs_i64), pred.op), false
		}
		return compare_ord_op(f64(num.bits), pred.rhs_f64, pred.op), false
	case .Float:
		v := transmute(f64)num.bits
		return compare_ord_op(v, pred.rhs_f64, pred.op), false
	case .Wide:
		return false, true
	}
	return false, true
}

@(private = "file")
eval_dsv_cmp_cell :: proc(
	src: []u8,
	dspec: dsv.Spec,
	has_col: bool,
	c: dsv.Cell,
	cmp: query.Simple_Compare,
	stack: []u8,
	scratch: ^[dynamic]u8,
) -> (matched, astray: bool, aerr: runtime.Allocator_Error) {
	lit_type := query.type_of(cmp.literal)
	if nm, slow, nh := compare_null_prologue(!has_col || (c.lo == c.hi && !c.quoted), lit_type, cmp); nh {
		return nm, slow, nil
	}
	if cmp.op == .Eq || cmp.op == .Ne {
		if lit_type != .String {
			return cmp.op == .Ne, false, nil
		}
		text, derr := decode_dsv_cell_into(src, dspec, c, stack, scratch)
		if derr != nil {
			return false, false, derr
		}
		eq := text == query.text_of(cmp.literal)
		return eq if cmp.op == .Eq else !eq, false, nil
	}
	if lit_type == .String {
		text, derr := decode_dsv_cell_into(src, dspec, c, stack, scratch)
		if derr != nil {
			return false, false, derr
		}
		return compare_ord_op(text, query.text_of(cmp.literal), cmp.op), false, nil
	}
	if intrinsics.expect(cmp.sql_nulls, false) {
		return false, false, nil
	}
	return false, true, nil
}

@(private = "file")
append_dsv_full_row_as_tabular :: #force_inline proc(
	buf: ^[dynamic]u8,
	src: []u8,
	dspec: dsv.Spec,
	in_delim: u8,
	out_mode: Direct_Output,
	row: dsv.Row,
	cells: []dsv.Cell,
	stack: []u8,
	scratch: ^[dynamic]u8,
) -> runtime.Allocator_Error #no_bounds_check {
	// Zero-copy raw row shortcut: strict unquoted CSV->CSV or TSV->TSV row is already canonical!
	if !row.had_quoted && ((dspec == .Csv && out_mode == .Csv && in_delim == ',') || (dspec == .Tsv && out_mode == .Tsv && in_delim == '\t')) {
		row_len := row.hi - row.lo
		buf_ensure(buf, row_len + 1) or_return
		dst := raw_data(buf^)
		cur := len(buf^)
		if row_len > 0 {
			kernel.copy_short(&dst[cur], &raw_data(src)[row.lo], row_len)
			cur += row_len
		}
		dst[cur] = '\n'
		(^runtime.Raw_Dynamic_Array)(buf).len = cur + 1
		return nil
	}
	out_delim := u8('\t') if out_mode == .Tsv else u8(',')
	for c, ci in cells {
		if ci > 0 {
			append(buf, out_delim) or_return
		}
		if out_mode == .Csv {
			append_dsv_cell_as_csv(buf, src, dspec, in_delim, c, stack, scratch, quote_empty_string = true) or_return
		} else {
			append_dsv_cell_as_tsv(buf, src, dspec, in_delim, c, stack, scratch) or_return
		}
	}
	append(buf, '\n') or_return
	return nil
}

// Direct (serial 1T or parallel coarse) DSV execution for `.Conditional_Whole` (`select(...)`).
@(private)
exec_dsv_conditional_parallel :: proc(
	dec: ^Decision,
	src: []u8,
	ro: tape.Options,
	cw: ^query.Conditional_Whole,
	opts: ^Exec_Options,
) -> (res: Exec_Result, tail_pos: u64, handled: bool) {
	dspec, is_dsv := dec.spec.(dsv.Spec)
	if !is_dsv || !dsv_fast_eligible(dspec, ro, opts) {
		return {}, 0, false
	}
	if !opts.coalesce_emit {
		return {}, 0, false
	}

	// Determine whether we can emit matching rows directly as CSV/TSV or compact/pretty2 JSON.
	direct_tab := opts.direct_tabular_cond && (opts.direct_out == .Csv || opts.direct_out == .Tsv) && opts.direct_append_nl
	direct_json := !direct_tab && opts.fast_json != .None && !dec.keep_facts && !dec.keep_origins
	if !direct_tab && !direct_json {
		return {}, 0, false
	}

	// Only single-output direct predicates (`Numeric` `tonumber` compare or `Simple_Cmp`) may bypass `eval`
	// and emit matching rows directly; multi-output predicates like `select(true, true)` must run `eval`.
	Pred_Mode :: enum u8 {
		None,
		Numeric,
		Simple_Cmp,
	}
	pmode := Pred_Mode.None
	pred_col_name := ""
	num_pred := opts.direct_num_pred if opts.direct_num_pred.active else cw.num_pred
	if num_pred.active && !num_pred.sql_nulls && num_pred.op != .None && len(num_pred.field) > 0 {
		pmode = .Numeric
		pred_col_name = num_pred.field
	} else if cw.cmp.op != .None && len(cw.cmp.path) == 1 {
		if nm, is_name := cw.cmp.path[0].(tape.Name); is_name {
			pmode = .Simple_Cmp
			pred_col_name = string(nm)
		}
	}
	if pmode == .None {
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

	pred_col := -1
	for k, ci in hdr.keys {
		if k == pred_col_name {
			pred_col = ci
		}
	}
	// If column is missing under `tonumber`, `null | tonumber` raises a jq error -> fall back to serial.
	if pmode == .Numeric && pred_col < 0 {
		return {}, 0, false
	}

	// Precompute JSON leads if emitting matching rows as direct JSON.
	pretty := opts.fast_json == .Pretty2
	leads_buf: [dynamic]u8
	leads: [][]u8
	if direct_json {
		lerr: runtime.Allocator_Error
		leads_buf, leads, lerr = build_json_obj_leads(hdr.keys, nil, pretty, opts.allocator)
		if lerr != nil {
			return {err = .No_Memory, read_err = lerr}, 0, true
		}
	}
	defer {
		delete(leads, opts.allocator)
		delete(leads_buf)
	}

	need_header := direct_tab && opts.direct_csv_header

	Cond_Job :: struct {
		src:         []u8,
		dspec:       dsv.Spec,
		delim:       u8,
		width:       int,
		opts:        ^Exec_Options,
		cw:          ^query.Conditional_Whole,
		num_pred:    Numeric_Pred,
		pmode:       Pred_Mode,
		pred_col:    int,
		direct_tab:  bool,
		need_header: bool,
		out_mode:    Direct_Output,
		leads:       [][]u8,
		leads_total: int,
		pretty:      bool,
		alloc_wrap:  hook.Locked_Allocator,
	}

	job := Cond_Job{
		src         = src,
		dspec       = dspec,
		delim       = hdr.delim,
		width       = hdr.width,
		opts        = opts,
		cw          = cw,
		num_pred    = num_pred,
		pmode       = pmode,
		pred_col    = pred_col,
		direct_tab  = direct_tab,
		need_header = need_header,
		out_mode    = opts.direct_out,
		leads       = leads,
		leads_total = len(leads_buf),
		pretty      = pretty,
	}
	hook.locked_allocator_init(&job.alloc_wrap, opts.allocator)

	emit_matched_row :: proc(
		j: ^Cond_Job,
		slot: ^Dsv_Slot,
		row: dsv.Row,
		cells: []dsv.Cell,
		stack_dec: []u8,
	) -> bool #no_bounds_check {
		if j.direct_tab {
			if j.width == 1 && dsv_cell_is_null(0, cells) {
				slot.astray = true
				return false
			}
			if j.out_mode == .Tsv && row.had_quoted {
				for ci in 0 ..< j.width {
					if dsv_cell_is_empty_str(ci, cells) {
						slot.astray = true
						return false
					}
				}
			}
			if intrinsics.expect(slot.emitted == 0 && !j.need_header, false) && dsv_cell_starts_with_bom(j.src, cells[0]) {
				slot.first_bom = true
			}
			if aerr := append_dsv_full_row_as_tabular(&slot.buf, j.src, j.dspec, j.delim, j.out_mode, row, cells, stack_dec, &slot.scratch); aerr != nil {
				slot.err, slot.rerr = .No_Memory, aerr
				return false
			}
			slot.emitted += 1
			slot.has_last, slot.last_falsy = true, false
			return true
		}
		if !append_dsv_row_as_json_obj(slot, j.src, j.dspec, j.leads, j.leads_total, j.pretty, row, cells, stack_dec) {
			return false
		}
		slot.emitted += 1
		return true
	}

	run_cond_chunk :: proc(arg: rawptr, k: int) #no_bounds_check {
		w := (^Dsv_Wave_Ctx(Cond_Job))(arg)
		j := w.job
		lalloc := j.alloc_wrap.backing if w.serial else hook.locked_allocator(&j.alloc_wrap)
		slot := &w.slots[k]
		c := w.chunks[k]
		chunk_bytes := min(int(c.hi - c.lo), w.serial_step) if w.serial else int(c.hi - c.lo)
		want_cap := max(chunk_bytes / 4, 256)
		stack_cells: [64]dsv.Cell = ---
		cells, prep_ok := dsv_prepare_chunk_slot(slot, want_cap, j.width, stack_cells[:], lalloc)
		if !prep_ok {
			return
		}
		stack_dec: [256]u8 = ---

		// Zero-VM fast loop for `Numeric` (`tonumber` compare) and `Simple_Cmp` (`.col <op> <lit>`).
		pos := int(c.lo)
		end := int(c.hi)
		stop_at := min(pos + w.serial_step, end) if w.serial else end
		pred_col := j.pred_col
		num_pred := j.num_pred
		cmp := j.cw.cmp
		cur := dsv.row_cursor_init()
		for pos < stop_at {
			row: dsv.Row
			ok, astray: bool
			if j.direct_tab {
				row, ok, astray = dsv.row_cursor_next(&cur, j.src, &pos, end, j.dspec, j.delim, cells)
			} else {
				row, ok, astray = dsv.row_cursor_next_plain(&cur, j.src, &pos, end, j.dspec, j.delim, cells)
			}
			if astray {
				slot.astray = true
				return
			}
			if !ok {
				break
			}
			slot.records += 1

			matched := false
			if j.pmode == .Numeric {
				cell := cells[pred_col]
				if cell.lo == cell.hi && !cell.quoted {
					slot.astray = true
					return
				}
				text_b: []u8
				if !cell.has_esc {
					text_b = j.src[cell.lo:cell.hi]
				} else {
					dec_s, derr := decode_dsv_cell_into(j.src, j.dspec, cell, stack_dec[:], &slot.scratch)
					if derr != nil {
						slot.err, slot.rerr = .No_Memory, derr
						return
					}
					text_b = transmute([]u8)dec_s
				}
				m, bad_num := eval_dsv_num_pred_cell(text_b, num_pred)
				if bad_num {
					slot.astray = true
					return
				}
				matched = m
			} else {
				cell := cells[pred_col] if pred_col >= 0 else dsv.Cell{}
				m, bad_cmp, derr := eval_dsv_cmp_cell(j.src, j.dspec, pred_col >= 0, cell, cmp, stack_dec[:], &slot.scratch)
				if derr != nil {
					slot.err, slot.rerr = .No_Memory, derr
					return
				}
				if bad_cmp {
					slot.astray = true
					return
				}
				matched = m
			}

			if !matched {
				continue
			}
			if !emit_matched_row(j, slot, row, cells, stack_dec[:]) {
				return
			}
		}
		slot.end_pos = u64(pos)
		if !dsv.row_cursor_valid_utf8(&cur, j.src[c.lo:pos]) {
			slot.astray = true
		}
	}

	return run_dsv_slot_waves(src, hdr.data_start, dspec, ro.runner if dec.parallel else nil, opts, &job, run_cond_chunk, need_header, nil, hdr.keys)
}
