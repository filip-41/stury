package engine

import "base:intrinsics"
import "base:runtime"
import "stury:formats/dsv"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/docbuf"
import "stury:lib/core/tape"
import ops_build "stury:lib/ops/build"

// Shared DSV chunk slot, header parser, chunk planner, and direct cell/row formatters.

@(private)
DSV_WAVE_BYTES :: 16 << 20

@(private)
DSV_SERIAL_CHUNK_BYTES :: 256 << 10

@(private)
Dsv_Header_Info :: struct {
	data_start: u64,
	width:      int,
	delim:      u8,
	keys:       []string,
	has_dups:   bool,
}

@(private)
Dsv_Slot :: struct #align(tape.CACHE_LINE) {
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
}

@(private)
dsv_slot_reset :: proc(s: ^Dsv_Slot) {
	clear(&s.buf)
	ops_build.reset_buf_capped(&s.scratch)
	s.end_pos = 0
	s.records = 0
	s.emitted = 0
	s.astray = false
	s.first_bom = false
	s.has_last = false
	s.last_falsy = false
	s.err = .None
	s.rerr = nil
}

@(private)
dsv_is_null_cell :: #force_inline proc "contextless" (c: dsv.Cell, dspec: dsv.Spec, infer: bool) -> bool {
	return c.lo == c.hi && !c.quoted && (dspec != .Csv || infer)
}

@(private)
dsv_infer_opt :: #force_inline proc "contextless" (ro: tape.Options) -> bool {
	dopts, has_d := ro.format.(tape.Dsv_Options)
	return has_d && dopts.infer
}

@(private)
dsv_chunk_finish :: #force_inline proc "contextless" (slot: ^Dsv_Slot, cur: ^dsv.Row_Cursor, src: []u8, lo: u64, pos: int) {
	slot.end_pos = u64(pos)
	if !dsv.row_cursor_valid_utf8(cur, src[lo:pos]) {
		slot.astray = true
	}
}

@(private)
dsv_cell_is_null :: #force_inline proc "contextless" (ci: int, cells: []dsv.Cell, dspec := dsv.Spec.Tsv, infer := false) -> bool #no_bounds_check {
	return ci < 0 || dsv_is_null_cell(cells[ci], dspec, infer)
}

@(private)
dsv_cell_is_empty_str :: #force_inline proc "contextless" (ci: int, cells: []dsv.Cell, dspec := dsv.Spec.Tsv, infer := false) -> bool #no_bounds_check {
	return ci >= 0 && cells[ci].lo == cells[ci].hi && (cells[ci].quoted || (dspec == .Csv && !infer))
}

@(private)
dsv_cell_starts_with_bom :: #force_inline proc "contextless" (src: []u8, c: dsv.Cell) -> bool #no_bounds_check {
	return spell.bom_length(src[c.lo:c.hi]) > 0
}

@(private)
dsv_slot_destroy :: proc(s: ^Dsv_Slot) {
	delete(s.buf)
	delete(s.scratch)
	if s.cells != nil {
		delete(s.cells, s.cells_alloc)
	}
}

@(private)
dsv_fast_eligible :: proc "contextless" (dspec: dsv.Spec, ro: tape.Options, opts: ^Exec_Options, allow_infer := false) -> bool {
	if ro.pieces != nil || ro.tolerate != {} || ro.budget != {} || ro.dups == .All || opts.skip_bad {
		return false
	}
	if dopts, has_d := ro.format.(tape.Dsv_Options); has_d {
		if dopts.no_header || (!allow_infer && dopts.infer) || dopts.comment != 0 {
			return false
		}
	}
	return dspec == .Csv || dspec == .Tsv || dspec == .Plain
}

// Reserves room in `buf` for `extra` more bytes without zeroing the tail (safe under `nil_allocator`).
@(private)
buf_ensure :: #force_inline proc(buf: ^[dynamic]u8, extra: int) -> runtime.Allocator_Error {
	if intrinsics.expect(extra <= cap(buf^) - len(buf^), true) {
		return nil
	}
	return docbuf.grow_for(buf, extra)
}

@(private)
buf_put_short :: #force_inline proc(buf: ^[dynamic]u8, b: []u8) -> runtime.Allocator_Error #no_bounds_check {
	buf_ensure(buf, len(b)) or_return
	cur := len(buf^)
	if len(b) > 0 {
		kernel.copy_short(&raw_data(buf^)[cur], raw_data(b), len(b))
		(^runtime.Raw_Dynamic_Array)(buf).len = cur + len(b)
	}
	return nil
}

@(private)
dsv_find_header_col :: proc "contextless" (keys: []string, name: string, ci, keep_first: bool) -> int {
	idx := -1
	for hk, i in keys {
		if hk == name {
			idx = i
			if keep_first { return idx }
		}
	}
	if idx < 0 && ci {
		for hk, i in keys {
			if spell.ascii_eq_fold(hk, name) {
				idx = i
				if keep_first { return idx }
			}
		}
	}
	return idx
}

@(private)
dsv_chunk_begin :: proc(
	slot: ^Dsv_Slot,
	c: tape.Record_Chunk,
	serial: bool,
	serial_step: int,
	want_cap: int,
	width: int,
	stack_cells: []dsv.Cell,
	lalloc: runtime.Allocator,
) -> (cells: []dsv.Cell, pos, stop_at, end: int, ok: bool) {
	if c.lo >= c.hi {
		slot.end_pos = c.lo
		return nil, 0, 0, 0, false
	}
	if slot.buf.allocator.procedure == nil { slot.buf.allocator = lalloc }
	if slot.scratch.allocator.procedure == nil { slot.scratch.allocator = lalloc }
	if !reserve_slot_buf(&slot.buf, want_cap, &slot.err, &slot.rerr) {
		return nil, 0, 0, 0, false
	}
	if width <= len(stack_cells) {
		cells = stack_cells[:width]
	} else {
		if len(slot.cells) < width {
			if slot.cells != nil {
				delete(slot.cells, slot.cells_alloc)
				slot.cells = nil
			}
			buf, cerr := make([]dsv.Cell, width, lalloc)
			if cerr != nil {
				slot.err, slot.rerr = .No_Memory, cerr
				return nil, 0, 0, 0, false
			}
			slot.cells, slot.cells_alloc = buf, lalloc
		}
		cells = slot.cells[:width]
	}
	pos = int(c.lo)
	end = int(c.hi)
	stop_at = min(pos + serial_step, end) if serial else end
	return cells, pos, stop_at, end, true
}

// Decodes cell `c` via `dsv.cell_decode` (zero-copy when `!c.has_esc`, else into `stack` or `scratch`).
@(private)
decode_dsv_cell_into :: #force_inline proc(src: []u8, dspec: dsv.Spec, c: dsv.Cell, stack: []u8, scratch: ^[dynamic]u8) -> (text: string, aerr: runtime.Allocator_Error) #no_bounds_check {
	if !c.has_esc {
		return string(src[c.lo:c.hi]), nil
	}
	need := c.hi - c.lo
	out: []u8
	if need <= len(stack) {
		out = stack[:need]
	} else {
		non_zero_resize(scratch, need) or_return
		out = scratch[:need]
	}
	s, _ := dsv.cell_decode(src, dspec, c, out)
	return s, nil
}

// ---- Header parsing and validation

// Parses a DSV header for a direct fast path.
// `handled = true`: caller should return `err_res` directly (empty input or parse/OOM error).
// `handled = false && !ok`: caller should fall back to the general evaluator.
@(private)
open_dsv_fast_header :: proc(
	src: []u8,
	dspec: dsv.Spec,
	ro: tape.Options,
	allow_dups: bool,
	alloc: runtime.Allocator,
) -> (hdr: Dsv_Header_Info, err_res: Exec_Result, handled: bool, ok: bool) {
	open_ro := ro
	open_ro.runner = nil
	r := dsv.records_open(src, .Lines, dspec, open_ro)
	defer tape.destroy_records(&r)
	if r.err != nil {
		return {}, {err = tape_err_kind(r.err), read_err = r.err}, true, false
	}
	if r.at == .Done || r.width <= 0 {
		return {}, {}, true, false
	}
	if !allow_dups && r.has_dup_headers {
		return {}, {}, false, false
	}

	dopts, _ := ro.format.(tape.Dsv_Options)
	delim := dopts.delimiter if dopts.delimiter != 0 else u8('\t' if dspec == .Tsv else ',')
	width := r.width

	// Scan the already-validated header row from `src[:r.pos]` to obtain exact cell spans for any header width.
	cells, cerr := make([]dsv.Cell, width, alloc)
	if cerr != nil {
		return {}, {err = .No_Memory, read_err = cerr}, true, false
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
		return {}, {err = .No_Memory, read_err = kerr}, true, false
	}
	free_keys := true
	defer if free_keys {
		for k in keys {
			delete(k, alloc)
		}
		delete(keys, alloc)
	}
	scratch: [dynamic]u8
	scratch.allocator = alloc
	defer delete(scratch)
	stack_buf: [256]u8 = ---
	for i in 0 ..< width {
		s, serr := decode_dsv_cell_into(src, dspec, cells[i], stack_buf[:], &scratch)
		if serr != nil {
			return {}, {err = .No_Memory, read_err = serr}, true, false
		}
		cloned, cl_err := make([]u8, len(s), alloc)
		if cl_err != nil {
			return {}, {err = .No_Memory, read_err = cl_err}, true, false
		}
		copy(cloned, s)
		keys[i] = string(cloned)
	}

	free_keys = false
	return Dsv_Header_Info{
		data_start = r.pos,
		width      = width,
		delim      = delim,
		keys       = keys,
		has_dups   = r.has_dup_headers,
	}, {}, false, true
}

@(private)
destroy_dsv_header :: proc(hdr: ^Dsv_Header_Info, alloc: runtime.Allocator) {
	for k in hdr.keys {
		delete(k, alloc)
	}
	delete(hdr.keys, alloc)
	hdr^ = {}
}

// ---- Direct cell formatting

@(private)
append_dsv_cell_as_csv :: #force_inline proc(
	buf: ^[dynamic]u8,
	src: []u8,
	dspec: dsv.Spec,
	in_delim: u8,
	c: dsv.Cell,
	stack: []u8,
	scratch: ^[dynamic]u8,
) -> runtime.Allocator_Error #no_bounds_check {
	if dspec == .Csv {
		if c.lo == c.hi {
			buf_ensure(buf, 2) or_return
			cur := len(buf^)
			dst := raw_data(buf^)
			dst[cur], dst[cur + 1] = '"', '"'
			(^runtime.Raw_Dynamic_Array)(buf).len = cur + 2
			return nil
		}
		if !c.quoted {
			raw := src[c.lo:c.hi]
			if in_delim == ',' {
				return buf_put_short(buf, raw)
			}
			return append_dsv_escaped(buf, string(raw), ',')
		}
		inner := src[c.lo:c.hi]
		if c.has_esc || find_dsv_special(inner, ',') >= 0 {
			// Original quoted slice is already RFC 4180 canonical with enclosing quotes and `""` escapes.
			return buf_put_short(buf, src[c.lo - 1 : c.hi + 1])
		}
		return buf_put_short(buf, inner)
	}
	text := decode_dsv_cell_into(src, dspec, c, stack, scratch) or_return
	return append_dsv_escaped(buf, text, ',')
}

@(private)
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
		return buf_put_short(buf, src[c.lo:c.hi])
	}
	text := decode_dsv_cell_into(src, dspec, c, stack, scratch) or_return
	return append_dsv_escaped(buf, text, '\t')
}

@(private)
append_dsv_cell_as_json :: #force_inline proc(
	buf: ^[dynamic]u8,
	src: []u8,
	dspec: dsv.Spec,
	c: dsv.Cell,
	stack: []u8,
	scratch: ^[dynamic]u8,
	infer := false,
) -> runtime.Allocator_Error #no_bounds_check {
	if dsv_is_null_cell(c, dspec, infer) {
		return buf_put_u32le(buf, 0x6c6c756e) // "null"
	}
	if infer && !c.quoted && !c.has_esc {
		if tape.infer_token(raw_data(src), u64(c.lo), u32(c.hi - c.lo)).kind != .String {
			return buf_put_short(buf, src[c.lo:c.hi])
		}
	}
	if !c.has_esc {
		return append_json_string(buf, string(src[c.lo:c.hi]))
	}
	text := decode_dsv_cell_into(src, dspec, c, stack, scratch) or_return
	return append_json_string(buf, text)
}

@(private)
append_dsv_cell_as_raw :: #force_inline proc(
	buf: ^[dynamic]u8,
	src: []u8,
	dspec: dsv.Spec,
	c: dsv.Cell,
	stack: []u8,
	scratch: ^[dynamic]u8,
	infer := false,
) -> runtime.Allocator_Error #no_bounds_check {
	if dsv_is_null_cell(c, dspec, infer) {
		return buf_put_u32le(buf, 0x6c6c756e) // "null"
	}
	text := decode_dsv_cell_into(src, dspec, c, stack, scratch) or_return
	return buf_put_short(buf, transmute([]u8)text)
}

// ---- Parallel DSV JSON-row helper

@(private)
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
	infer: bool,
	$HAS_COL_MAP: bool,
	col_map: []int = nil,
) -> bool #no_bounds_check {
	n_fields := len(col_map) if HAS_COL_MAP else len(cells)
	if intrinsics.expect(row.plain, true) {
		extra: int
		when HAS_COL_MAP {
			extra_u := u64(leads_total) + (3 if pretty else 2)
			for fi in 0 ..< n_fields {
				ci := col_map[fi]
				extra_u += u64(cells[ci].hi - cells[ci].lo) + 4 if ci >= 0 else 4
			}
			if extra_u > u64(max(int)) {
				slot.err, slot.rerr = .No_Memory, .Out_Of_Memory
				return false
			}
			extra = int(extra_u)
		} else {
			extra = leads_total + (row.hi - row.lo) + n_fields * 4 + 4
		}
		if aerr := buf_ensure(&slot.buf, extra); aerr != nil {
			slot.err, slot.rerr = .No_Memory, aerr
			return false
		}
		dst := raw_data(slot.buf)
		cur := len(slot.buf)
		raw_src := raw_data(src)
		for fi in 0 ..< n_fields {
			lead := leads[fi]
			ln := len(lead)
			kernel.copy_short(&dst[cur], raw_data(lead), ln)
			cur += ln
			ci := col_map[fi] if HAS_COL_MAP else fi
			when HAS_COL_MAP {
				if ci < 0 {
					intrinsics.unaligned_store((^u32le)(&dst[cur]), 0x6c6c756e) // "null"
					cur += 4
					continue
				}
			}
			cell := cells[ci]
			clen := cell.hi - cell.lo
			if clen == 0 && (dspec != .Csv || infer) {
				intrinsics.unaligned_store((^u32le)(&dst[cur]), 0x6c6c756e) // "null"
				cur += 4
			} else if infer && tape.infer_token(raw_src, u64(cell.lo), u32(clen)).kind != .String {
				intrinsics.mem_copy_non_overlapping(&dst[cur], &raw_src[cell.lo], clen)
				cur += clen
			} else {
				dst[cur] = '"'
				cur += 1
				if clen > 0 {
					kernel.copy_short(&dst[cur], &raw_src[cell.lo], clen)
					cur += clen
				}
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
	for fi in 0 ..< n_fields {
		if _, aerr := append(&slot.buf, ..leads[fi]); aerr != nil {
			slot.err, slot.rerr = .No_Memory, aerr
			return false
		}
		ci := col_map[fi] if HAS_COL_MAP else fi
		aerr: runtime.Allocator_Error
		if HAS_COL_MAP && ci < 0 {
			_, aerr = append(&slot.buf, "null")
		} else {
			aerr = append_dsv_cell_as_json(&slot.buf, src, dspec, cells[ci], stack_dec, &slot.scratch, infer)
		}
		if aerr != nil {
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
