package engine

import "base:intrinsics"
import "base:runtime"
import "stury:formats/dsv"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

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
	werr:        write.Error,
}

@(private)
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

@(private)
dsv_cell_is_null :: #force_inline proc "contextless" (ci: int, cells: []dsv.Cell, dspec := dsv.Spec.Tsv, infer := false) -> bool #no_bounds_check {
	return ci < 0 || ((dspec != .Csv || infer) && cells[ci].lo == cells[ci].hi && !cells[ci].quoted)
}

@(private)
dsv_cell_is_empty_str :: #force_inline proc "contextless" (ci: int, cells: []dsv.Cell, dspec := dsv.Spec.Tsv, infer := false) -> bool #no_bounds_check {
	return ci >= 0 && cells[ci].lo == cells[ci].hi && (cells[ci].quoted || (dspec == .Csv && !infer))
}

@(private)
dsv_cell_starts_with_bom :: #force_inline proc "contextless" (src: []u8, c: dsv.Cell) -> bool #no_bounds_check {
	return c.hi - c.lo >= 3 && src[c.lo] == 0xEF && src[c.lo + 1] == 0xBB && src[c.lo + 2] == 0xBF
}

@(private)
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

@(private)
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

// Cuts LF-aligned wave chunks over `src[lo_start:hi_end]`, capped at 4 chunks per worker (zero body pre-scan).
@(private)
cut_dsv_wave_chunks :: proc "contextless" (
	src: []u8,
	lo_start, hi_end: u64,
	runner: ^tape.Runner,
	chunks: []tape.Record_Chunk,
) -> int {
	if hi_end <= lo_start || runner == nil || runner.threads <= 0 || int(hi_end - lo_start) < max(RECORDS_PARALLEL_FROM, 4096) {
		return 0
	}
	want := min(len(chunks), (runner.threads + 1) * 4)
	return tape.cut_delim_chunks(src[:hi_end], lo_start, '\n', runner, chunks[:want])
}

// Reserves room in `buf` for `extra` more bytes without zeroing the tail (safe under `nil_allocator`).
@(private)
buf_ensure :: #force_inline proc(buf: ^[dynamic]u8, extra: int) -> runtime.Allocator_Error {
	if intrinsics.expect(extra <= cap(buf^) - len(buf^), true) {
		return nil
	}
	return buf_grow_slow(buf, extra)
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

@(private)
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
			return {}, {err = .No_Memory, read_err = serr}, false, false
		}
		cloned, cl_err := make([]u8, len(s), alloc)
		if cl_err != nil {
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
		seen, merr := make(map[string]struct{}, width, alloc)
		if merr != nil {
			return {}, {err = .No_Memory, read_err = merr}, false, false
		}
		defer delete(seen)
		for k in keys {
			if k in seen {
				has_dups = true
				break
			}
			if _, ierr := map_insert(&seen, k, struct{}{}); ierr != nil {
				return {}, {err = .No_Memory, read_err = ierr}, false, false
			}
		}
	}

	free_keys = false
	return Dsv_Header_Info{
		data_start = r.pos,
		width      = width,
		delim      = delim,
		keys       = keys,
		has_dups   = has_dups,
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
	quote_empty_string := false,
) -> runtime.Allocator_Error #no_bounds_check {
	if dspec == .Csv {
		if c.lo == c.hi {
			if quote_empty_string {
				buf_ensure(buf, 2) or_return
				cur := len(buf^)
				dst := raw_data(buf^)
				dst[cur], dst[cur + 1] = '"', '"'
				(^runtime.Raw_Dynamic_Array)(buf).len = cur + 2
			}
			return nil
		}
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
	if c.lo == c.hi && !c.quoted && (dspec != .Csv || infer) {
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
	if c.lo == c.hi && !c.quoted && (dspec != .Csv || infer) {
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

// ---- Parallel DSV worker and JSON-row helpers

@(private)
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
		if aerr := non_zero_reserve(&slot.buf, want_cap); aerr != nil {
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
