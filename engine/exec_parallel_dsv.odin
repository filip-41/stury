// `simd` is unused when `kernel.NO_SIMD` is true.
#+vet !unused-imports
package engine

import "base:intrinsics"
import "base:runtime"
import "core:simd"
import "stury:dsv"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/query"

// Coarse chunk-level parallel execution for delimited tabular streams (`csv`, `tsv`, `plain`):
//   1. Quote-parity-safe SIMD chunk planning (never splits a multi-line quoted CSV cell).
//   2. Parallel `Projection_Direct` (CSV/TSV/JSON/raw output directly from scanned cells).
//   3. Parallel `Records_Parallel` (fast direct JSON for `.`, plus coarse per-chunk `dsv.records_scan` for general filters).
//   4. Parallel `Conditional_Whole` (direct `tonumber` / scalar compare / per-chunk worker predicate + direct CSV/TSV/JSON emit).

@(private = "file")
DSV_WAVE_BYTES :: 16 << 20

@(private = "file")
Dsv_Csv_Place :: enum u8 {
	Line,
	Quoted,
}

@(private = "file")
Dsv_Seam_Reading :: struct {
	seam:     int,
	line_lo:  int,
	in_quote: u64,
}

@(private)
Dsv_Seam_Chunk :: struct {
	lo, hi: int,
	runs:   [Dsv_Csv_Place]Dsv_Seam_Reading,
}

@(private = "file")
Dsv_Header_Info :: struct {
	data_start: u64,
	width:      int,
	delim:      u8,
	keys:       []string,
	has_dups:   bool,
}

@(private = "file")
Dsv_Cell :: struct {
	lo, hi:  int,
	quoted:  bool,
	has_esc: bool,
}

@(private = "file")
Dsv_Slot :: struct {
	buf:        [dynamic]u8,
	scratch:    [dynamic]u8,
	records:    u64,
	emitted:    u64,
	astray:     bool,
	first_bom:  bool,
	has_last:   bool,
	last_falsy: bool,
	err:        Exec_Error,
	rerr:       tape.Error,
	werr:       write.Error,
}

@(private = "file")
dsv_slot_reset :: proc(s: ^Dsv_Slot) {
	clear(&s.buf)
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
dsv_cell_is_null :: #force_inline proc "contextless" (ci: int, cells: []Dsv_Cell) -> bool #no_bounds_check {
	return ci < 0 || (cells[ci].lo == cells[ci].hi && !cells[ci].quoted)
}

@(private = "file")
dsv_cell_is_empty_str :: #force_inline proc "contextless" (ci: int, cells: []Dsv_Cell) -> bool #no_bounds_check {
	return ci >= 0 && cells[ci].lo == cells[ci].hi && cells[ci].quoted
}

@(private = "file")
dsv_cell_starts_with_bom :: #force_inline proc "contextless" (src: []u8, c: Dsv_Cell) -> bool #no_bounds_check {
	return c.hi - c.lo >= 3 && src[c.lo] == 0xEF && src[c.lo + 1] == 0xBB && src[c.lo + 2] == 0xBF
}

@(private = "file")
dsv_slot_destroy :: proc(s: ^Dsv_Slot) {
	delete(s.buf)
	delete(s.scratch)
}

@(private = "file")
dsv_spec_delim :: #force_inline proc "contextless" (spec: dsv.Spec, custom: u8) -> u8 {
	return custom if custom != 0 else ('\t' if spec == .Tsv else ',')
}

@(private = "file")
dsv_fast_eligible :: proc "contextless" (dspec: dsv.Spec, ro: tape.Options, opts: ^Exec_Options) -> bool {
	if ro.pieces != nil || ro.tolerate != {} || ro.budget != {} || ro.dups == .All || opts.max_bytes != 0 || opts.skip_bad {
		return false
	}
	if dopts, has_d := ro.format.(tape.Dsv_Options); has_d {
		if dopts.no_header || dopts.infer || dopts.comment != 0 {
			return false
		}
	}
	return dspec == .Csv || dspec == .Tsv || dspec == .Plain
}

// ---- SIMD quote-parity CSV chunk planning ----

@(private = "file")
dsv_xor_block :: #force_inline proc "contextless" (a, b: kernel.Block) -> kernel.Block {
	when ODIN_ARCH == .arm64 || ODIN_ARCH == .wasm32 || ODIN_ARCH == .wasm64p32 {
		return {simd.bit_xor(a[0], b[0]), simd.bit_xor(a[1], b[1]), simd.bit_xor(a[2], b[2]), simd.bit_xor(a[3], b[3])}
	} else {
		W :: #simd[64]u8
		return transmute(kernel.Block)simd.bit_xor(transmute(W)a, transmute(W)b)
	}
}

@(private = "file")
dsv_find_seam_bits :: #force_inline proc "contextless" (r: ^Dsv_Seam_Reading, src: []u8, base: int, lfs: u64) #no_bounds_check {
	for m := lfs; m != 0; m &= m - 1 {
		k := uint(intrinsics.count_trailing_zeros(m))
		at := base + int(k)
		lo := r.line_lo
		r.line_lo = at + 1
		if lo < 0 || (at > lo && !(at == lo + 1 && src[lo] == '\r')) {
			r.seam = at + 1
			return
		}
	}
}

@(private)
dsv_scan_csv_seam_impl :: #force_inline proc "contextless" ($T: kernel.Tier, src: []u8, c: ^Dsv_Seam_Chunk, both: bool) #no_bounds_check {
	r0 := Dsv_Seam_Reading{seam = -1, line_lo = c.lo, in_quote = 0}
	r1 := Dsv_Seam_Reading{seam = -1, line_lo = -1, in_quote = ~u64(0)}
	text := src[:c.hi]
	raw := raw_data(src)
	for base := c.lo; base < c.hi; base += 64 {
		if r0.seam >= 0 && (!both || r1.seam >= 0) {
			pos := base
			p0, p1: kernel.Block
			for ; pos + 256 <= c.hi; pos += 256 {
				q0 := kernel.eq(kernel.load(raw[pos:]), '"')
				q1 := kernel.eq(kernel.load(raw[pos + 64:]), '"')
				q2 := kernel.eq(kernel.load(raw[pos + 128:]), '"')
				q3 := kernel.eq(kernel.load(raw[pos + 192:]), '"')
				p0 = dsv_xor_block(p0, dsv_xor_block(q0, q2))
				p1 = dsv_xor_block(p1, dsv_xor_block(q1, q3))
			}
			p0 = dsv_xor_block(p0, p1)
			for ; pos < c.hi; pos += 64 {
				p0 = dsv_xor_block(p0, kernel.eq(kernel.load_block(text, pos), '"'))
			}
			flip := u64(0) - (intrinsics.count_ones(kernel.pack(p0)) & 1)
			r0.in_quote ~= flip
			if both {
				r1.in_quote ~= flip
			}
			break
		}
		b := kernel.load_block(text, base)
		m := kernel.pack_n([2]kernel.Block{kernel.eq(b, '"'), kernel.eq(b, '\n')})
		q, nl := m[0], m[1]
		if intrinsics.expect(q == 0, true) {
			if r0.in_quote == 0 && r0.seam < 0 && nl != 0 {
				dsv_find_seam_bits(&r0, src, base, nl)
			}
			if both && r1.in_quote == 0 && r1.seam < 0 && nl != 0 {
				dsv_find_seam_bits(&r1, src, base, nl)
			}
		} else {
			px := kernel.prefix_xor(T, q)
			out0 := ~(px ~ r0.in_quote)
			r0.in_quote = u64(0) - (~out0 >> 63)
			if r0.seam < 0 {
				if lfs := nl & out0; lfs != 0 {
					dsv_find_seam_bits(&r0, src, base, lfs)
				}
			}
			if both {
				out1 := ~(px ~ r1.in_quote)
				r1.in_quote = u64(0) - (~out1 >> 63)
				if r1.seam < 0 {
					if lfs := nl & out1; lfs != 0 {
						dsv_find_seam_bits(&r1, src, base, lfs)
					}
				}
			}
		}
	}
	c.runs[.Line] = r0
	c.runs[.Quoted] = r1
}

@(private = "file")
dsv_scan_csv_seam_base :: #force_no_inline proc "contextless" (src: []u8, c: ^Dsv_Seam_Chunk, both: bool) {
	dsv_scan_csv_seam_impl(kernel.Tier(0), src, c, both)
}

@(private = "file")
dsv_scan_csv_seam :: #force_inline proc "contextless" (tier: kernel.Tier, src: []u8, c: ^Dsv_Seam_Chunk, both: bool) {
	when ODIN_ARCH == .amd64 && !kernel.NO_SIMD {
		if tier == .V3 {
			dsv_scan_csv_seam_v3(src, c, both)
			return
		}
	}
	dsv_scan_csv_seam_base(src, c, both)
}

// Plans record-boundary chunks over `src[lo_start:hi_end]`. For CSV, tracks quote parity in parallel
// so no chunk boundary ever splits a quoted cell containing embedded newlines.
@(private = "file")
plan_dsv_coarse_chunks :: proc(
	src: []u8,
	lo_start, hi_end: u64,
	dspec: dsv.Spec,
	runner: ^tape.Runner,
	chunks: []tape.Record_Chunk,
	partial: bool,
) -> int {
	if hi_end <= lo_start || runner == nil || runner.threads <= 0 {
		return 0
	}
	rem := int(hi_end - lo_start)
	if rem < max(RECORDS_PARALLEL_FROM, 4096) {
		return 0
	}
	if dspec != .Csv {
		return tape.cut_delim_chunks(src[:hi_end], lo_start, '\n', runner, chunks)
	}
	want := min(len(chunks), max(tape.chunk_count(runner, rem), (runner.threads + 1) * 4))
	want = min(want, max(rem / (32 * 1024), 2))
	if want < 2 {
		return 0
	}

	raw_buf: [tape.MAX_RECORD_CHUNKS]Dsv_Seam_Chunk = ---
	raw := raw_buf[:want]
	lo := int(lo_start)
	end := int(hi_end)
	for &c, k in raw {
		hi := end
		if k < want - 1 {
			at := int(lo_start) + int(u64(rem) * u64(k + 1) / u64(want))
			next := int(lo_start) + int(u64(rem) * u64(k + 2) / u64(want))
			hi = lo
			from := max(at - 1, lo)
			if from < next {
				if rel := kernel.index_byte(src[from:next], '\n'); rel >= 0 {
					hi = from + rel + 1
				}
			}
		}
		c.lo, c.hi = lo, hi
		lo = hi
	}

	Seam_Job :: struct {
		src:  []u8,
		raw:  []Dsv_Seam_Chunk,
		tier: kernel.Tier,
	}
	sj := Seam_Job{src = src, raw = raw, tier = kernel.tier()}
	tape.fan_each(runner, want, proc(arg: rawptr, idx: int) {
		j := (^Seam_Job)(arg)
		// Reverse order schedules dual-state chunks first for even worker completion.
		k := len(j.raw) - 1 - idx
		dsv_scan_csv_seam(j.tier, j.src, &j.raw[k], k > 0)
	}, &sj)

	nc := 0
	cur_lo := lo_start
	place := Dsv_Csv_Place.Line
	for &c, k in raw {
		r := &c.runs[place]
		if k > 0 && r.seam > int(cur_lo) && r.seam < end && nc + 1 < len(chunks) {
			chunks[nc] = {lo = cur_lo, hi = u64(r.seam), end_pos = u64(r.seam)}
			nc += 1
			cur_lo = u64(r.seam)
		}
		place = .Quoted if r.in_quote != 0 else .Line
	}
	if cur_lo < hi_end && nc < len(chunks) && (!partial || place == .Line) {
		chunks[nc] = {lo = cur_lo, hi = hi_end, end_pos = hi_end}
		nc += 1
	}
	return nc
}

// ---- Strict UTF-8 & cell decoding helpers ----

@(private = "file")
dsv_chunk_valid_utf8 :: proc "contextless" (b: []u8) -> bool #no_bounds_check {
	n := len(b)
	raw := raw_data(b)
	i := 0
	for i < n {
		i += kernel.ascii_prefix(b[i:])
		if i >= n {
			return true
		}
		q, k := spell.utf8_char(raw[i:], raw[n:])
		if k != .None {
			return false
		}
		i = int(intrinsics.ptr_sub(q, raw))
	}
	return true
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
		intrinsics.mem_copy_non_overlapping(&dst[cur^], raw_data(b), n)
		cur^ += n
	}
}

@(private = "file")
decode_csv_cell_into :: proc(src: []u8, c: Dsv_Cell, stack: []u8, scratch: ^[dynamic]u8) -> (text: string, aerr: runtime.Allocator_Error) #no_bounds_check {
	raw := src[c.lo:c.hi]
	if !c.has_esc {
		return string(raw), nil
	}
	need := len(raw)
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
	w := 0
	for i := 0; i < len(raw); {
		rel := kernel.index_byte(raw[i:], '"')
		if rel < 0 {
			rem := len(raw) - i
			intrinsics.mem_copy_non_overlapping(&out[w], &raw[i], rem)
			w += rem
			break
		}
		if rel > 0 {
			intrinsics.mem_copy_non_overlapping(&out[w], &raw[i], rel)
			w += rel
		}
		out[w] = '"'
		w += 1
		i += rel + 2
	}
	return string(out[:w]), nil
}

@(private = "file")
decode_tsv_cell_into :: proc(src: []u8, c: Dsv_Cell, stack: []u8, scratch: ^[dynamic]u8) -> (text: string, aerr: runtime.Allocator_Error) #no_bounds_check {
	raw := src[c.lo:c.hi]
	if !c.has_esc {
		return string(raw), nil
	}
	need := len(raw)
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
	w := 0
	for i := 0; i < len(raw); {
		rel := kernel.index_byte(raw[i:], '\\')
		if rel < 0 {
			rem := len(raw) - i
			intrinsics.mem_copy_non_overlapping(&out[w], &raw[i], rem)
			w += rem
			break
		}
		if rel > 0 {
			intrinsics.mem_copy_non_overlapping(&out[w], &raw[i], rel)
			w += rel
		}
		i += rel + 1
		if i >= len(raw) {
			break
		}
		switch raw[i] {
		case 't':  out[w] = '\t'
		case 'n':  out[w] = '\n'
		case 'r':  out[w] = '\r'
		case '0':  out[w] = 0
		case '\\': out[w] = '\\'
		case:      out[w] = raw[i]
		}
		w += 1
		i += 1
	}
	return string(out[:w]), nil
}

@(private = "file")
decode_dsv_cell_into :: #force_inline proc(src: []u8, dspec: dsv.Spec, c: Dsv_Cell, stack: []u8, scratch: ^[dynamic]u8) -> (string, runtime.Allocator_Error) {
	if dspec == .Csv {
		return decode_csv_cell_into(src, c, stack, scratch)
	}
	if dspec == .Tsv {
		return decode_tsv_cell_into(src, c, stack, scratch)
	}
	return string(src[c.lo:c.hi]), nil
}

// ---- Strict single-row DSV scanner ----

// Scans the next non-empty DSV row in `src[pos^:end]`, filling `cells[:width]`.
// Returns `ok = false` with `astray = false` at EOF; `astray = true` on any syntax/width fault.
@(private = "file")
scan_dsv_row_as :: #force_inline proc "contextless" (
	src: []u8,
	pos: ^int,
	end: int,
	$S: dsv.Spec,
	delim: u8,
	cells: []Dsv_Cell,
) -> (row_lo, row_hi: int, had_quoted, needs_json_esc, ok, astray: bool) #no_bounds_check {
	base := raw_data(src)
	width := len(cells)
	p := pos^
	for p < end {
		c := base[p]
		if c == '\n' {
			p += 1
			continue
		}
		if c == '\r' && p + 1 < end && base[p + 1] == '\n' {
			p += 2
			continue
		}
		break
	}
	if p >= end {
		pos^ = p
		return 0, 0, false, false, false, false
	}

	row_lo = p
	col := 0
	row_loop: for {
		when S == .Csv {
			if p < end && base[p] == '"' {
				had_quoted = true
				content_lo := p + 1
				p += 1
				has_esc := false
				for {
					rel := kernel.index_byte(src[p:end], '"')
					if rel < 0 {
						return 0, 0, false, false, false, true
					}
					p += rel
					if p + 1 < end && base[p + 1] == '"' {
						has_esc = true
						p += 2
						continue
					}
					break
				}
				content_hi := p
				p += 1 // past closing quote
				cells[col] = {lo = content_lo, hi = content_hi, quoted = true, has_esc = has_esc}
				col += 1
				if p == end {
					row_hi = p
					break
				}
				c := base[p]
				if c == delim {
					p += 1
					if col >= width {
						return 0, 0, false, false, false, true
					}
					continue
				}
				if c == '\n' {
					row_hi = p
					p += 1
					break
				}
				if c == '\r' && p + 1 < end && base[p + 1] == '\n' {
					row_hi = p
					p += 2
					break
				}
				return 0, 0, false, false, false, true
			}
		}

		// Unquoted cell (or TSV / Plain).
		field_lo := p
		has_esc := false
		for p < end {
			c := base[p]
			if c == delim {
				cells[col] = {lo = field_lo, hi = p, quoted = false, has_esc = has_esc}
				col += 1
				p += 1
				if col >= width {
					return 0, 0, false, false, false, true
				}
				continue row_loop
			}
			if c == '\n' {
				cells[col] = {lo = field_lo, hi = p, quoted = false, has_esc = has_esc}
				col += 1
				row_hi = p
				p += 1
				break row_loop
			}
			if c == '\r' {
				if p + 1 < end && base[p + 1] == '\n' {
					cells[col] = {lo = field_lo, hi = p, quoted = false, has_esc = has_esc}
					col += 1
					row_hi = p
					p += 2
					break row_loop
				}
				return 0, 0, false, false, false, true
			}
			when S == .Csv {
				if c == '"' {
					return 0, 0, false, false, false, true
				}
				if c < 0x20 || c == '\\' || c == 0x7f {
					needs_json_esc = true
				}
			} else when S == .Tsv {
				if c == '\\' {
					if p + 1 >= end {
						return 0, 0, false, false, false, true
					}
					nx := base[p + 1]
					if nx != 't' && nx != 'n' && nx != 'r' && nx != '0' && nx != '\\' {
						return 0, 0, false, false, false, true
					}
					has_esc = true
					needs_json_esc = true
					p += 2
					continue
				}
				if c < 0x20 || c == '"' || c == 0x7f {
					needs_json_esc = true
				}
			} else {
				if c < 0x20 || c == '"' || c == '\\' || c == 0x7f {
					needs_json_esc = true
				}
			}
			p += 1
		}
		// Reached end of chunk without trailing LF.
		cells[col] = {lo = field_lo, hi = p, quoted = false, has_esc = has_esc}
		col += 1
		row_hi = p
		break
	}
	if col != width {
		return 0, 0, false, false, false, true
	}
	pos^ = p
	return row_lo, row_hi, had_quoted, needs_json_esc, true, false
}

@(private = "file")
scan_dsv_row_fast :: #force_inline proc "contextless" (
	src: []u8,
	pos: ^int,
	end: int,
	dspec: dsv.Spec,
	delim: u8,
	cells: []Dsv_Cell,
) -> (row_lo, row_hi: int, had_quoted, needs_json_esc, ok, astray: bool) #no_bounds_check {
	switch dspec {
	case .Csv:   return scan_dsv_row_as(src, pos, end, .Csv, delim, cells)
	case .Tsv:   return scan_dsv_row_as(src, pos, end, .Tsv, delim, cells)
	case .Plain: return scan_dsv_row_as(src, pos, end, .Plain, delim, cells)
	}
	return 0, 0, false, false, false, true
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
	cells, cerr := make([]Dsv_Cell, width, alloc)
	if cerr != nil {
		return {}, {err = .No_Memory, read_err = cerr}, false, false
	}
	defer delete(cells, alloc)

	p := spell.bom_length(src)
	_, _, _, _, got, astray := scan_dsv_row_fast(src, &p, int(r.pos), dspec, delim, cells)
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
	c: Dsv_Cell,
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
	c: Dsv_Cell,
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
	c: Dsv_Cell,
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
	c: Dsv_Cell,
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

// Formats a single CSV/TSV header line from `names` into `hdr_buf`.
@(private = "file")
emit_dsv_header_names :: proc(
	need_header: bool,
	header_emitted: ^bool,
	hdr_buf: ^[dynamic]u8,
	names: []string,
	mode: Direct_Output,
	append_nl: bool,
	emit: Emitter,
	emitted: ^u64,
) -> (ok: bool, werr: write.Error) {
	if !need_header || header_emitted^ {
		return true, nil
	}
	delim := u8('\t') if mode == .Tsv else u8(',')
	clear(hdr_buf)
	n_cols := len(names)
	for name, i in names {
		if i > 0 {
			if _, err := append(hdr_buf, delim); err != nil {
				return false, err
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

// ============================================================================
// 1. Parallel Coarse DSV `Projection_Direct` (`cols_raw`, `cols_quoted_raw`, etc.)
// ============================================================================

@(private)
exec_dsv_projection_direct_parallel :: proc(
	dec: ^Decision,
	src: []u8,
	ro: tape.Options,
	pr: ^query.Projection_Template,
	need_header: bool,
	opts: ^Exec_Options,
) -> (res: Exec_Result, handled: bool) {
	dspec, is_dsv := dec.spec.(dsv.Spec)
	if !is_dsv || !dsv_fast_eligible(dspec, ro, opts) || !opts.coalesce_emit || !opts.direct_append_nl {
		return {}, false
	}
	// Every projected field must be a single top-level column `tape.Name` (DSV rows are flat objects).
	n_fields := len(pr.fields)
	if n_fields == 0 {
		return {}, false
	}
	for f in pr.fields {
		if len(f.path) != 1 {
			return {}, false
		}
		if _, is_name := f.path[0].(tape.Name); !is_name {
			return {}, false
		}
	}

	hdr, hdr_err, empty_done, hdr_ok := parse_dsv_header(src, dspec, ro, opts.allocator)
	if !hdr_ok {
		if hdr_err.err != .None {
			return hdr_err, true
		}
		return {}, false
	}
	if empty_done {
		return {}, true
	}
	defer destroy_dsv_header(&hdr, opts.allocator)

	// Map each projected field to its column index (first-wins under `.First`, last-wins otherwise, -1 if missing).
	col_map, cm_err := make([]int, n_fields, opts.allocator)
	if cm_err != nil {
		return {err = .No_Memory, read_err = cm_err}, true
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
	json_leads: []string
	if opts.direct_out == .Json && pr.shape == .Object {
		l_err: runtime.Allocator_Error
		json_leads, l_err = make([]string, n_fields, opts.allocator)
		if l_err != nil {
			return {err = .No_Memory, read_err = l_err}, true
		}
		lb: [dynamic]u8
		lb.allocator = opts.allocator
		defer delete(lb)
		for f, i in pr.fields {
			clear(&lb)
			if _, e1 := append(&lb, '{' if i == 0 else ','); e1 != nil {
				for j in 0 ..< i { delete(json_leads[j], opts.allocator) }
				delete(json_leads, opts.allocator)
				return {err = .No_Memory, read_err = e1}, true
			}
			if e2 := append_json_string(&lb, f.key); e2 != nil {
				for j in 0 ..< i { delete(json_leads[j], opts.allocator) }
				delete(json_leads, opts.allocator)
				return {err = .No_Memory, read_err = e2}, true
			}
			if _, e3 := append(&lb, ':'); e3 != nil {
				for j in 0 ..< i { delete(json_leads[j], opts.allocator) }
				delete(json_leads, opts.allocator)
				return {err = .No_Memory, read_err = e3}, true
			}
			dup, e4 := make([]u8, len(lb), opts.allocator)
			if e4 != nil {
				for j in 0 ..< i { delete(json_leads[j], opts.allocator) }
				delete(json_leads, opts.allocator)
				return {err = .No_Memory, read_err = e4}, true
			}
			copy(dup, lb[:])
			json_leads[i] = string(dup)
		}
	}
	defer if len(json_leads) > 0 {
		for s in json_leads { delete(s, opts.allocator) }
		delete(json_leads, opts.allocator)
	}

	// Plan first wave of chunks; fall back if input too small for >= 2 chunks.
	first_hi := next_delim_wave(src, hdr.data_start, '\n', DSV_WAVE_BYTES)
	chunks: [tape.MAX_RECORD_CHUNKS]tape.Record_Chunk = ---
	nc := plan_dsv_coarse_chunks(src, hdr.data_start, first_hi, dspec, ro.runner, chunks[:], first_hi < u64(len(src)))
	if nc < 2 {
		return {}, false
	}

	max_slots := nc if first_hi == u64(len(src)) else tape.MAX_RECORD_CHUNKS
	slots, serr := make([]Dsv_Slot, max_slots, opts.allocator)
	if serr != nil {
		return {err = .No_Memory, read_err = serr}, true
	}
	defer {
		for &s in slots { dsv_slot_destroy(&s) }
		delete(slots, opts.allocator)
	}

	Proj_Job :: struct {
		src:         []u8,
		dspec:       dsv.Spec,
		delim:       u8,
		width:       int,
		pr:          ^query.Projection_Template,
		col_map:     []int,
		json_leads:  []string,
		out_mode:    Direct_Output,
		need_header: bool,
		chunks:      []tape.Record_Chunk,
		slots:       []Dsv_Slot,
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
		chunks      = chunks[:nc],
		slots       = slots,
	}
	hook.locked_allocator_init(&job.alloc_wrap, opts.allocator)

	run_proj_chunk :: proc(arg: rawptr, k: int) #no_bounds_check {
		j := (^Proj_Job)(arg)
		lalloc := hook.locked_allocator(&j.alloc_wrap)
		slot := &j.slots[k]
		c := j.chunks[k]
		if !dsv_chunk_valid_utf8(j.src[c.lo:c.hi]) {
			slot.astray = true
			return
		}
		if slot.buf.allocator.procedure == nil {
			slot.buf.allocator = lalloc
		}
		if slot.scratch.allocator.procedure == nil {
			slot.scratch.allocator = lalloc
		}
		chunk_bytes := int(c.hi - c.lo)
		want_cap := max(chunk_bytes * (len(j.col_map) + 1) / max(j.width, 1) + 4096, 1024)
		if j.out_mode == .Json {
			want_cap = max(chunk_bytes * 2, 1024)
		}
		if cap(slot.buf) < want_cap {
			if aerr := reserve(&slot.buf, want_cap); aerr != nil {
				slot.err, slot.rerr = .No_Memory, aerr
				return
			}
		}

		stack_cells: [64]Dsv_Cell = ---
		cells: []Dsv_Cell
		heap_cells := false
		if j.width <= len(stack_cells) {
			cells = stack_cells[:j.width]
		} else {
			cerr: runtime.Allocator_Error
			cells, cerr = make([]Dsv_Cell, j.width, lalloc)
			if cerr != nil {
				slot.err, slot.rerr = .No_Memory, cerr
				return
			}
			heap_cells = true
		}
		defer if heap_cells { delete(cells, lalloc) }

		stack_dec: [256]u8 = ---
		pos := int(c.lo)
		end := int(c.hi)
		n_fields := len(j.col_map)
		out_mode := j.out_mode
		shape := j.pr.shape

		for pos < end {
			row_lo, row_hi, had_quoted, _, ok, astray := scan_dsv_row_fast(j.src, &pos, end, j.dspec, j.delim, cells)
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
				if shape == .Stream {
					for fi in 0 ..< n_fields {
						ci := j.col_map[fi]
						if dsv_cell_is_null(ci, cells) {
							slot.astray = true
							return
						}
						if intrinsics.expect(slot.emitted == 0 && !j.need_header, false) && dsv_cell_starts_with_bom(j.src, cells[ci]) {
							slot.first_bom = true
						}
						if aerr := append_dsv_cell_as_csv(&slot.buf, j.src, j.dspec, j.delim, cells[ci], stack_dec[:], &slot.scratch, true); aerr != nil {
							slot.err, slot.rerr = .No_Memory, aerr
							return
						}
						if _, aerr := append(&slot.buf, '\n'); aerr != nil {
							slot.err, slot.rerr = .No_Memory, aerr
							return
						}
						slot.emitted += 1
					}
					slot.has_last, slot.last_falsy = true, false
					break
				}
				if n_fields == 1 && dsv_cell_is_null(j.col_map[0], cells) {
					slot.astray = true
					return
				}
				if intrinsics.expect(slot.emitted == 0 && !j.need_header, false) {
					if c0 := j.col_map[0]; c0 >= 0 && dsv_cell_starts_with_bom(j.src, cells[c0]) {
						slot.first_bom = true
					}
				}
				// Single-reserve zero-escape fast path for unquoted CSV -> CSV rows (`cols_raw`).
				if j.dspec == .Csv && j.delim == ',' && !had_quoted {
					if aerr := buf_ensure(&slot.buf, (row_hi - row_lo) + n_fields + 2); aerr != nil {
						slot.err, slot.rerr = .No_Memory, aerr
						return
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
								intrinsics.mem_copy_non_overlapping(&dst[cur], &raw_src[cell.lo], clen)
								cur += clen
							}
						}
					}
					dst[cur] = '\n'
					(^runtime.Raw_Dynamic_Array)(&slot.buf).len = cur + 1
					slot.emitted += 1
				} else {
					for fi in 0 ..< n_fields {
						if fi > 0 {
							if _, aerr := append(&slot.buf, ','); aerr != nil {
								slot.err, slot.rerr = .No_Memory, aerr
								return
							}
						}
						ci := j.col_map[fi]
						if ci >= 0 {
							if aerr := append_dsv_cell_as_csv(&slot.buf, j.src, j.dspec, j.delim, cells[ci], stack_dec[:], &slot.scratch, true); aerr != nil {
								slot.err, slot.rerr = .No_Memory, aerr
								return
							}
						}
					}
					if _, aerr := append(&slot.buf, '\n'); aerr != nil {
						slot.err, slot.rerr = .No_Memory, aerr
						return
					}
					slot.emitted += 1
				}
				slot.has_last, slot.last_falsy = true, false
			case .Tsv:
				if shape == .Stream {
					for fi in 0 ..< n_fields {
						ci := j.col_map[fi]
						if dsv_cell_is_null(ci, cells) || dsv_cell_is_empty_str(ci, cells) {
							slot.astray = true
							return
						}
						if intrinsics.expect(slot.emitted == 0 && !j.need_header, false) && dsv_cell_starts_with_bom(j.src, cells[ci]) {
							slot.first_bom = true
						}
						if aerr := append_dsv_cell_as_tsv(&slot.buf, j.src, j.dspec, j.delim, cells[ci], stack_dec[:], &slot.scratch); aerr != nil {
							slot.err, slot.rerr = .No_Memory, aerr
							return
						}
						if _, aerr := append(&slot.buf, '\n'); aerr != nil {
							slot.err, slot.rerr = .No_Memory, aerr
							return
						}
						slot.emitted += 1
					}
					slot.has_last, slot.last_falsy = true, false
					break
				}
				if n_fields == 1 && dsv_cell_is_null(j.col_map[0], cells) {
					slot.astray = true
					return
				}
				if intrinsics.expect(slot.emitted == 0 && !j.need_header, false) {
					if c0 := j.col_map[0]; c0 >= 0 && dsv_cell_starts_with_bom(j.src, cells[c0]) {
						slot.first_bom = true
					}
				}
				for fi in 0 ..< n_fields {
					if fi > 0 {
						if _, aerr := append(&slot.buf, '\t'); aerr != nil {
							slot.err, slot.rerr = .No_Memory, aerr
							return
						}
					}
					ci := j.col_map[fi]
					if dsv_cell_is_empty_str(ci, cells) {
						slot.astray = true
						return
					}
					if ci >= 0 {
						if aerr := append_dsv_cell_as_tsv(&slot.buf, j.src, j.dspec, j.delim, cells[ci], stack_dec[:], &slot.scratch); aerr != nil {
							slot.err, slot.rerr = .No_Memory, aerr
							return
						}
					}
				}
				if _, aerr := append(&slot.buf, '\n'); aerr != nil {
					slot.err, slot.rerr = .No_Memory, aerr
					return
				}
				slot.emitted += 1
				slot.has_last, slot.last_falsy = true, false
			case .Raw:
				for fi in 0 ..< n_fields {
					ci := j.col_map[fi]
					if ci >= 0 {
						if aerr := append_dsv_cell_as_raw(&slot.buf, j.src, j.dspec, cells[ci], stack_dec[:], &slot.scratch); aerr != nil {
							slot.err, slot.rerr = .No_Memory, aerr
							return
						}
					} else {
						if _, aerr := append(&slot.buf, "null"); aerr != nil {
							slot.err, slot.rerr = .No_Memory, aerr
							return
						}
					}
					if _, aerr := append(&slot.buf, '\n'); aerr != nil {
						slot.err, slot.rerr = .No_Memory, aerr
						return
					}
				}
				slot.emitted += u64(n_fields)
				slot.has_last, slot.last_falsy = true, dsv_cell_is_null(j.col_map[n_fields - 1], cells)
			case .Json:
				switch shape {
				case .Single, .Stream:
					for fi in 0 ..< n_fields {
						ci := j.col_map[fi]
						if ci >= 0 {
							if aerr := append_dsv_cell_as_json(&slot.buf, j.src, j.dspec, cells[ci], stack_dec[:], &slot.scratch); aerr != nil {
								slot.err, slot.rerr = .No_Memory, aerr
								return
							}
						} else {
							if _, aerr := append(&slot.buf, "null"); aerr != nil {
								slot.err, slot.rerr = .No_Memory, aerr
								return
							}
						}
						if _, aerr := append(&slot.buf, '\n'); aerr != nil {
							slot.err, slot.rerr = .No_Memory, aerr
							return
						}
					}
					slot.emitted += u64(n_fields)
					slot.has_last, slot.last_falsy = true, dsv_cell_is_null(j.col_map[n_fields - 1], cells)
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
						ci := j.col_map[fi]
						if ci >= 0 {
							if aerr := append_dsv_cell_as_json(&slot.buf, j.src, j.dspec, cells[ci], stack_dec[:], &slot.scratch); aerr != nil {
								slot.err, slot.rerr = .No_Memory, aerr
								return
							}
						} else {
							if _, aerr := append(&slot.buf, "null"); aerr != nil {
								slot.err, slot.rerr = .No_Memory, aerr
								return
							}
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
						if _, aerr := append(&slot.buf, j.json_leads[fi]); aerr != nil {
							slot.err, slot.rerr = .No_Memory, aerr
							return
						}
						ci := j.col_map[fi]
						if ci >= 0 {
							if aerr := append_dsv_cell_as_json(&slot.buf, j.src, j.dspec, cells[ci], stack_dec[:], &slot.scratch); aerr != nil {
								slot.err, slot.rerr = .No_Memory, aerr
								return
							}
						} else {
							if _, aerr := append(&slot.buf, "null"); aerr != nil {
								slot.err, slot.rerr = .No_Memory, aerr
								return
							}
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
	}

	hdr_buf: [dynamic]u8
	hdr_buf.allocator = opts.allocator
	defer delete(hdr_buf)
	header_emitted := false

	win_lo := hdr.data_start
	win_hi := first_hi
	wave_idx := 0
	for win_lo < u64(len(src)) {
		wave_n := nc
		if wave_idx > 0 {
			win_hi = next_delim_wave(src, win_lo, '\n', DSV_WAVE_BYTES)
			wave_n = plan_dsv_coarse_chunks(src, win_lo, win_hi, dspec, ro.runner, chunks[:], win_hi < u64(len(src)))
			if wave_n == 0 {
				if res.emitted == 0 {
					return {}, false
				}
				return finish_dsv_proj_serial_tail(dec, src, dspec, win_lo, ro, pr, need_header, &header_emitted, &hdr_buf, opts, &res), true
			}
			for k in 0 ..< wave_n {
				dsv_slot_reset(&slots[k])
			}
		}
		job.chunks = chunks[:wave_n]
		tape.fan_each(ro.runner, wave_n, run_proj_chunk, &job)

		if res.emitted == 0 {
			for k in 0 ..< wave_n {
				if slots[k].astray {
					return {}, false
				}
			}
		}

		for k in 0 ..< wave_n {
			slot := &slots[k]
			if slot.astray || (slot.first_bom && res.emitted == 0 && !header_emitted) {
				if res.emitted == 0 {
					return {}, false
				}
				return finish_dsv_proj_serial_tail(dec, src, dspec, chunks[k].lo, ro, pr, need_header, &header_emitted, &hdr_buf, opts, &res), true
			}
			if slot.err != .None {
				res.err, res.read_err, res.write_err = slot.err, slot.rerr, slot.werr
				return res, true
			}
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
				res.emitted += slot.emitted
				if slot.has_last {
					res.has_last = true
					res.last_falsy = slot.last_falsy
				}
			}
			res.records += slot.records
		}
		win_lo = chunks[wave_n - 1].hi
		wave_idx += 1
	}
	return res, true
}

@(private = "file")
finish_dsv_proj_serial_tail :: proc(
	dec: ^Decision,
	src: []u8,
	dspec: dsv.Spec,
	start_pos: u64,
	ro: tape.Options,
	pr: ^query.Projection_Template,
	need_header: bool,
	header_emitted: ^bool,
	hdr_buf: ^[dynamic]u8,
	opts: ^Exec_Options,
	res: ^Exec_Result,
) -> Exec_Result {
	field_paths, fp_err := make([][]tape.Step, len(pr.fields), opts.allocator)
	if fp_err != nil {
		res.err, res.read_err = .No_Memory, fp_err
		return res^
	}
	defer delete(field_paths, opts.allocator)
	for f, i in pr.fields {
		field_paths[i] = f.path
	}
	dem, derr := tape.demand_of(field_paths, nil, nil, false, opts.allocator)
	if derr != nil {
		res.err, res.read_err = .No_Memory, derr
		return res^
	}
	defer tape.destroy_demand(&dem)

	tail_ro := ro
	tail_ro.runner = nil
	r := dsv.records_open(src, .Lines, dspec, tail_ro)
	defer tape.destroy_records(&r)
	if r.err != nil {
		res.err = .No_Memory if is_alloc_err(r.err) else .Read_Error
		res.read_err = r.err
		return res^
	}
	r.skip_bad = opts.skip_bad
	r.max_bytes = opts.max_bytes
	if start_pos > r.pos {
		r.pos, r.at = start_pos, .Open
	}

	row_buf, scratch: [dynamic]u8
	row_buf.allocator, scratch.allocator = opts.allocator, opts.allocator
	defer { delete(row_buf); delete(scratch) }
	emit_state := Direct_Emit_State{
		cfg = {
			pr        = pr,
			mode      = opts.direct_out,
			dups      = ro.dups,
			append_nl = opts.direct_append_nl,
			alloc     = opts.allocator,
		},
		need_header    = need_header,
		header_emitted = header_emitted,
		hdr_buf        = hdr_buf,
		buf            = &row_buf,
		scratch        = &scratch,
		emit           = opts.emit,
		emitted        = &res.emitted,
		has_last       = &res.has_last,
		last_falsy     = &res.last_falsy,
	}

	out_recs: [RECORD_BATCH_SIZE]tape.Record
	docs: [RECORD_BATCH_SIZE]tape.Document
	for {
		n := dsv.records_scan(&r, &dem, out_recs[:], docs[:], {}, opts.allocator)
		if n == 0 {
			break
		}
		for i in 0 ..< n {
			r_info := out_recs[i]
			if r_info.err != nil {
				if !handle_bad_record(opts, src, r_info, res) {
					return res^
				}
				continue
			}
			res.records += 1
			ok, wrong, werr := emit_projected_doc(&emit_state, &docs[i])
			if !ok {
				finish_projected_error(res, werr, wrong)
				return res^
			}
		}
	}
	if r.err != nil {
		res.err = .No_Memory if is_alloc_err(r.err) else .Read_Error
		res.read_err = r.err
	}
	return res^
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
) -> (res: Exec_Result, handled: bool) {
	dspec, is_dsv := dec.spec.(dsv.Spec)
	if !is_dsv || ro.runner == nil || ro.runner.threads <= 0 || ro.pieces != nil || ro.dups == .All {
		return {}, false
	}

	// Fast path 2a: direct CSV/TSV -> compact/pretty2 JSON for identity `.` (`to_json`).
	if opts.fast_json != .None && !dec.keep_facts && !dec.keep_origins && opts.coalesce_emit && dsv_fast_eligible(dspec, ro, opts) {
		if fres, ok := exec_dsv_fast_json_parallel(dec, src, dspec, ro, opts); ok {
			return fres, true
		}
	}

	// General path 2b: coarse parallel DSV chunks with per-chunk `dsv.records_scan` + per-chunk worker.
	if !dsv_fast_eligible(dspec, ro, opts) || opts.need_record_index {
		return {}, false
	}
	hdr, hdr_err, empty_done, hdr_ok := parse_dsv_header(src, dspec, ro, opts.allocator)
	if !hdr_ok {
		if hdr_err.err != .None {
			return hdr_err, true
		}
		return {}, false
	}
	if empty_done {
		return {}, true
	}
	defer destroy_dsv_header(&hdr, opts.allocator)

	first_hi := next_delim_wave(src, hdr.data_start, '\n', DSV_WAVE_BYTES)
	chunks: [tape.MAX_RECORD_CHUNKS]tape.Record_Chunk = ---
	nc := plan_dsv_coarse_chunks(src, hdr.data_start, first_hi, dspec, ro.runner, chunks[:], first_hi < u64(len(src)))
	if nc < 2 {
		return {}, false
	}

	max_slots := nc if first_hi == u64(len(src)) else tape.MAX_RECORD_CHUNKS
	slots, serr := make([]Coarse_Chunk_Slot, max_slots, opts.allocator)
	if serr != nil {
		return {err = .No_Memory, read_err = serr}, true
	}
	defer {
		for &s in slots { coarse_chunk_slot_destroy(&s) }
		delete(slots, opts.allocator)
	}

	Dsv_Gen_Job :: struct {
		dec:            ^Decision,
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
		dec           = dec,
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
		defer if has_wctx && j.opts.workers.fini != nil {
			j.opts.workers.fini(j.opts.eval_ctx, chunk_idx, wctx)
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

	win_lo := hdr.data_start
	win_hi := first_hi
	wave_idx := 0
	wave_base := 0
	for win_lo < u64(len(src)) {
		wave_n := nc
		if wave_idx > 0 {
			win_hi = next_delim_wave(src, win_lo, '\n', DSV_WAVE_BYTES)
			wave_n = plan_dsv_coarse_chunks(src, win_lo, win_hi, dspec, ro.runner, chunks[:], win_hi < u64(len(src)))
			if wave_n == 0 {
				if res.emitted == 0 {
					return {}, false
				}
				return finish_dsv_records_serial_tail(dec, src, dspec, win_lo, hdr.data_start, ro, dem, clear_partial, opts, &res), true
			}
			for k in 0 ..< wave_n {
				s := &slots[k]
				clear(&s.out_buf); clear(&s.offs); clear(&s.lens)
				s.records, s.emitted_items, s.err, s.read_err, s.write_err, s.read_err_fallback = 0, 0, .None, nil, nil, false
			}
		}
		job.chunks = chunks[:wave_n]
		job.wave_base = wave_base
		tape.fan_each(ro.runner, wave_n, run_gen_chunk, &job)

		if res.emitted == 0 {
			for k in 0 ..< wave_n {
				if slots[k].read_err_fallback {
					return {}, false
				}
			}
		}
		for k in 0 ..< wave_n {
			slot := &slots[k]
			if slot.read_err_fallback {
				return finish_dsv_records_serial_tail(dec, src, dspec, chunks[k].lo, hdr.data_start, ro, dem, clear_partial, opts, &res), true
			}
			if slot.err == .No_Memory {
				res.err, res.read_err = .No_Memory, slot.read_err
				return res, true
			}
			if opts.coalesce_emit {
				if len(slot.out_buf) > 0 {
					if !emit_bytes(opts.emit, slot.out_buf[:]) {
						res.err = .Stopped
						return res, true
					}
					res.emitted += slot.emitted_items
				}
			} else {
				for idx in 0 ..< len(slot.offs) {
					if !emit_bytes(opts.emit, slot.out_buf[slot.offs[idx]:][:slot.lens[idx]]) {
						res.err = .Stopped
						return res, true
					}
					res.emitted += 1
				}
			}
			res.records += slot.records
			if slot.err != .None {
				res.err, res.read_err, res.write_err = slot.err, slot.read_err, slot.write_err
				return res, true
			}
		}
		win_lo = chunks[wave_n - 1].hi
		wave_base += wave_n
		wave_idx += 1
	}
	return res, true
}

@(private = "file")
exec_dsv_fast_json_parallel :: proc(
	dec: ^Decision,
	src: []u8,
	dspec: dsv.Spec,
	ro: tape.Options,
	opts: ^Exec_Options,
) -> (res: Exec_Result, handled: bool) {
	hdr, hdr_err, empty_done, hdr_ok := parse_dsv_header(src, dspec, ro, opts.allocator)
	if !hdr_ok {
		if hdr_err.err != .None {
			return hdr_err, true
		}
		return {}, false
	}
	if empty_done {
		return {}, true
	}
	defer destroy_dsv_header(&hdr, opts.allocator)
	if hdr.has_dups {
		return {}, false
	}

	pretty := opts.fast_json == .Pretty2
	leads, lerr := make([]string, hdr.width, opts.allocator)
	if lerr != nil {
		return {err = .No_Memory, read_err = lerr}, true
	}
	defer {
		for s in leads { delete(s, opts.allocator) }
		delete(leads, opts.allocator)
	}
	lb: [dynamic]u8
	lb.allocator = opts.allocator
	defer delete(lb)
	leads_total := 0
	for k, i in hdr.keys {
		clear(&lb)
		prefix := ("{\n  " if i == 0 else ",\n  ") if pretty else ("{" if i == 0 else ",")
		suffix := ": " if pretty else ":"
		if _, e1 := append(&lb, prefix); e1 != nil { return {err = .No_Memory, read_err = e1}, true }
		if e2 := append_json_string(&lb, k); e2 != nil { return {err = .No_Memory, read_err = e2}, true }
		if _, e3 := append(&lb, suffix); e3 != nil { return {err = .No_Memory, read_err = e3}, true }
		dup, e4 := make([]u8, len(lb), opts.allocator)
		if e4 != nil { return {err = .No_Memory, read_err = e4}, true }
		copy(dup, lb[:])
		leads[i] = string(dup)
		leads_total += len(dup)
	}

	first_hi := next_delim_wave(src, hdr.data_start, '\n', DSV_WAVE_BYTES)
	chunks: [tape.MAX_RECORD_CHUNKS]tape.Record_Chunk = ---
	nc := plan_dsv_coarse_chunks(src, hdr.data_start, first_hi, dspec, ro.runner, chunks[:], first_hi < u64(len(src)))
	if nc < 2 {
		return {}, false
	}

	max_slots := nc if first_hi == u64(len(src)) else tape.MAX_RECORD_CHUNKS
	slots, serr := make([]Dsv_Slot, max_slots, opts.allocator)
	if serr != nil {
		return {err = .No_Memory, read_err = serr}, true
	}
	defer {
		for &s in slots { dsv_slot_destroy(&s) }
		delete(slots, opts.allocator)
	}

	Fast_Json_Job :: struct {
		src:         []u8,
		dspec:       dsv.Spec,
		delim:       u8,
		width:       int,
		leads:       []string,
		leads_total: int,
		pretty:      bool,
		chunks:      []tape.Record_Chunk,
		slots:       []Dsv_Slot,
		alloc_wrap:  hook.Locked_Allocator,
	}

	job := Fast_Json_Job{
		src         = src,
		dspec       = dspec,
		delim       = hdr.delim,
		width       = hdr.width,
		leads       = leads,
		leads_total = leads_total,
		pretty      = pretty,
		chunks      = chunks[:nc],
		slots       = slots,
	}
	hook.locked_allocator_init(&job.alloc_wrap, opts.allocator)

	run_json_chunk :: proc(arg: rawptr, k: int) #no_bounds_check {
		j := (^Fast_Json_Job)(arg)
		lalloc := hook.locked_allocator(&j.alloc_wrap)
		slot := &j.slots[k]
		c := j.chunks[k]
		if !dsv_chunk_valid_utf8(j.src[c.lo:c.hi]) {
			slot.astray = true
			return
		}
		if slot.buf.allocator.procedure == nil { slot.buf.allocator = lalloc }
		if slot.scratch.allocator.procedure == nil { slot.scratch.allocator = lalloc }
		chunk_bytes := int(c.hi - c.lo)
		want_cap := max(chunk_bytes * 4 if j.pretty else chunk_bytes * 5 / 2, 1024)
		if cap(slot.buf) < want_cap {
			if aerr := reserve(&slot.buf, want_cap); aerr != nil {
				slot.err, slot.rerr = .No_Memory, aerr
				return
			}
		}

		stack_cells: [64]Dsv_Cell = ---
		cells: []Dsv_Cell
		heap_cells := false
		if j.width <= len(stack_cells) {
			cells = stack_cells[:j.width]
		} else {
			cerr: runtime.Allocator_Error
			cells, cerr = make([]Dsv_Cell, j.width, lalloc)
			if cerr != nil {
				slot.err, slot.rerr = .No_Memory, cerr
				return
			}
			heap_cells = true
		}
		defer if heap_cells { delete(cells, lalloc) }

		stack_dec: [256]u8 = ---
		pos := int(c.lo)
		end := int(c.hi)
		width := j.width
		leads := j.leads
		leads_total := j.leads_total
		close_tail := "\n}\n" if j.pretty else "}\n"

		for pos < end {
			row_lo, row_hi, had_quoted, needs_esc, ok, astray := scan_dsv_row_fast(j.src, &pos, end, j.dspec, j.delim, cells)
			if astray {
				slot.astray = true
				return
			}
			if !ok {
				break
			}
			slot.records += 1
			slot.emitted += 1

			// Zero-escape single-reserve fast path when all cells are plain unquoted ASCII/UTF-8 (100% of `table.csv`).
			if !had_quoted && !needs_esc {
				extra := leads_total + (row_hi - row_lo) + width * 4 + 4
				if aerr := buf_ensure(&slot.buf, extra); aerr != nil {
					slot.err, slot.rerr = .No_Memory, aerr
					return
				}
				dst := raw_data(slot.buf)
				cur := len(slot.buf)
				raw_src := raw_data(j.src)
				for ci in 0 ..< width {
					lead := leads[ci]
					ln := len(lead)
					intrinsics.mem_copy_non_overlapping(&dst[cur], raw_data(lead), ln)
					cur += ln
					cell := cells[ci]
					clen := cell.hi - cell.lo
					if clen == 0 {
						intrinsics.unaligned_store((^u32le)(&dst[cur]), 0x6c6c756e) // "null"
						cur += 4
					} else {
						dst[cur] = '"'
						cur += 1
						intrinsics.mem_copy_non_overlapping(&dst[cur], &raw_src[cell.lo], clen)
						cur += clen
						dst[cur] = '"'
						cur += 1
					}
				}
				if j.pretty {
					dst[cur] = '\n'
					dst[cur + 1] = '}'
					dst[cur + 2] = '\n'
					cur += 3
				} else {
					dst[cur] = '}'
					dst[cur + 1] = '\n'
					cur += 2
				}
				(^runtime.Raw_Dynamic_Array)(&slot.buf).len = cur
				continue
			}

			for ci in 0 ..< width {
				if _, aerr := append(&slot.buf, leads[ci]); aerr != nil {
					slot.err, slot.rerr = .No_Memory, aerr
					return
				}
				if aerr := append_dsv_cell_as_json(&slot.buf, j.src, j.dspec, cells[ci], stack_dec[:], &slot.scratch); aerr != nil {
					slot.err, slot.rerr = .No_Memory, aerr
					return
				}
			}
			if _, aerr := append(&slot.buf, close_tail); aerr != nil {
				slot.err, slot.rerr = .No_Memory, aerr
				return
			}
		}
	}

	win_lo := hdr.data_start
	win_hi := first_hi
	wave_idx := 0
	for win_lo < u64(len(src)) {
		wave_n := nc
		if wave_idx > 0 {
			win_hi = next_delim_wave(src, win_lo, '\n', DSV_WAVE_BYTES)
			wave_n = plan_dsv_coarse_chunks(src, win_lo, win_hi, dspec, ro.runner, chunks[:], win_hi < u64(len(src)))
			if wave_n == 0 {
				if res.emitted == 0 {
					return {}, false
				}
				wd, _, werr := prepare_demand(nil, false, opts.allocator)
				if werr != nil {
					res.err, res.read_err = .No_Memory, werr
					return res, true
				}
				defer tape.destroy_demand(&wd)
				return finish_dsv_records_serial_tail(dec, src, dspec, win_lo, hdr.data_start, ro, &wd, true, opts, &res), true
			}
			for k in 0 ..< wave_n {
				dsv_slot_reset(&slots[k])
			}
		}
		job.chunks = chunks[:wave_n]
		tape.fan_each(ro.runner, wave_n, run_json_chunk, &job)

		if res.emitted == 0 {
			for k in 0 ..< wave_n {
				if slots[k].astray {
					return {}, false
				}
			}
		}
		for k in 0 ..< wave_n {
			slot := &slots[k]
			if slot.astray {
				wd, _, werr := prepare_demand(nil, false, opts.allocator)
				if werr != nil {
					res.err, res.read_err = .No_Memory, werr
					return res, true
				}
				defer tape.destroy_demand(&wd)
				return finish_dsv_records_serial_tail(dec, src, dspec, chunks[k].lo, hdr.data_start, ro, &wd, true, opts, &res), true
			}
			if slot.err != .None {
				res.err, res.read_err, res.write_err = slot.err, slot.rerr, slot.werr
				return res, true
			}
			if len(slot.buf) > 0 {
				if !emit_bytes(opts.emit, slot.buf[:]) {
					res.err = .Stopped
					return res, true
				}
				res.emitted += slot.emitted
			}
			res.records += slot.records
		}
		win_lo = chunks[wave_n - 1].hi
		wave_idx += 1
	}
	return res, true
}

@(private = "file")
finish_dsv_records_serial_tail :: proc(
	dec: ^Decision,
	src: []u8,
	dspec: dsv.Spec,
	start_pos, dsv_header_end: u64,
	ro: tape.Options,
	dem: ^tape.Demand,
	clear_partial: bool,
	opts: ^Exec_Options,
	res: ^Exec_Result,
) -> Exec_Result {
	tail_ro := ro
	tail_ro.runner = nil
	r := dsv.records_open(src, .Lines, dspec, tail_ro)
	defer tape.destroy_records(&r)
	if r.err != nil {
		res.err = .No_Memory if is_alloc_err(r.err) else .Read_Error
		res.read_err = r.err
		return res^
	}
	r.skip_bad = opts.skip_bad
	r.max_bytes = opts.max_bytes
	if start_pos > r.pos {
		r.pos, r.at = start_pos, .Open
	}
	dsv_row_buf, fast_buf: [dynamic]u8
	dsv_row_buf.allocator, fast_buf.allocator = opts.allocator, opts.allocator
	defer { delete(dsv_row_buf); delete(fast_buf) }
	out_recs: [RECORD_BATCH_SIZE]tape.Record
	docs: [RECORD_BATCH_SIZE]tape.Document
	for {
		n := dsv.records_scan(&r, dem, out_recs[:], docs[:], {}, opts.allocator)
		if n == 0 {
			break
		}
		if !eval_serial_batch(dec, src, out_recs[:n], docs[:n], clear_partial, 0, dsv_header_end, false, &dsv_row_buf, &fast_buf, opts, res) {
			return res^
		}
	}
	if r.err != nil {
		res.err = .No_Memory if is_alloc_err(r.err) else .Read_Error
		res.read_err = r.err
	}
	return res^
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
				return compare_i64_op(val, pred.rhs_i64, pred.op), false
			}
		} else if c0 == '0' && i + 1 == n {
			return compare_i64_op(0, pred.rhs_i64, pred.op), false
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
			return compare_i64_op(v, pred.rhs_i64, pred.op), false
		}
		return compare_f64_op(f64(v), pred.rhs_f64, pred.op), false
	case .Uint:
		if pred.rhs_is_int {
			if pred.rhs_i64 < 0 {
				#partial switch pred.op {
				case .Eq, .Lt, .Le: return false, false
				case .Ne, .Gt, .Ge: return true, false
				}
			}
			return compare_u64_op(num.bits, u64(pred.rhs_i64), pred.op), false
		}
		return compare_f64_op(f64(num.bits), pred.rhs_f64, pred.op), false
	case .Float:
		v := transmute(f64)num.bits
		return compare_f64_op(v, pred.rhs_f64, pred.op), false
	case .Wide:
		return false, true
	}
	return false, true
}

@(private = "file")
compare_i64_op :: #force_inline proc "contextless" (a, b: i64, op: query.Compare_Op) -> bool {
	#partial switch op {
	case .Eq: return a == b
	case .Ne: return a != b
	case .Lt: return a < b
	case .Le: return a <= b
	case .Gt: return a > b
	case .Ge: return a >= b
	}
	return false
}

@(private = "file")
compare_u64_op :: #force_inline proc "contextless" (a, b: u64, op: query.Compare_Op) -> bool {
	#partial switch op {
	case .Eq: return a == b
	case .Ne: return a != b
	case .Lt: return a < b
	case .Le: return a <= b
	case .Gt: return a > b
	case .Ge: return a >= b
	}
	return false
}

@(private = "file")
compare_f64_op :: #force_inline proc "contextless" (a, b: f64, op: query.Compare_Op) -> bool {
	#partial switch op {
	case .Eq: return a == b
	case .Ne: return a != b
	case .Lt: return a < b
	case .Le: return a <= b
	case .Gt: return a > b
	case .Ge: return a >= b
	}
	return false
}

@(private = "file")
eval_dsv_cmp_cell :: proc(
	src: []u8,
	dspec: dsv.Spec,
	has_col: bool,
	c: Dsv_Cell,
	cmp: query.Simple_Compare,
	stack: []u8,
	scratch: ^[dynamic]u8,
) -> (matched, astray: bool, aerr: runtime.Allocator_Error) {
	lit_type := query.type_of(cmp.literal)
	is_null := !has_col || (c.lo == c.hi && !c.quoted)
	if is_null {
		if cmp.op == .Eq || cmp.op == .Ne {
			eq := lit_type == .Null
			return eq if cmp.op == .Eq else !eq, false, nil
		}
		return false, true, nil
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
		lit := query.text_of(cmp.literal)
		#partial switch cmp.op {
		case .Lt: return text < lit, false, nil
		case .Le: return text <= lit, false, nil
		case .Gt: return text > lit, false, nil
		case .Ge: return text >= lit, false, nil
		}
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
	row_lo, row_hi: int,
	had_quoted: bool,
	cells: []Dsv_Cell,
	stack: []u8,
	scratch: ^[dynamic]u8,
) -> runtime.Allocator_Error #no_bounds_check {
	// Zero-copy raw row shortcut: strict unquoted CSV->CSV or TSV->TSV row is already canonical!
	if !had_quoted && ((dspec == .Csv && out_mode == .Csv && in_delim == ',') || (dspec == .Tsv && out_mode == .Tsv && in_delim == '\t')) {
		row_len := row_hi - row_lo
		buf_ensure(buf, row_len + 1) or_return
		dst := raw_data(buf^)
		cur := len(buf^)
		if row_len > 0 {
			intrinsics.mem_copy_non_overlapping(&dst[cur], &raw_data(src)[row_lo], row_len)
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

// Parallel coarse DSV execution for `.Conditional_Whole` (`select(...)`).
@(private)
exec_dsv_conditional_parallel :: proc(
	dec: ^Decision,
	src: []u8,
	ro: tape.Options,
	cw: ^query.Conditional_Whole,
	dem: ^tape.Demand,
	opts: ^Exec_Options,
) -> (res: Exec_Result, handled: bool) {
	dspec, is_dsv := dec.spec.(dsv.Spec)
	if !is_dsv || !dsv_fast_eligible(dspec, ro, opts) || ro.runner == nil || ro.runner.threads <= 0 {
		return {}, false
	}
	if !opts.coalesce_emit {
		return {}, false
	}

	// Determine whether we can emit matching rows directly as CSV/TSV or compact/pretty2 JSON.
	direct_tab := opts.direct_tabular_cond && (opts.direct_out == .Csv || opts.direct_out == .Tsv) && opts.direct_append_nl
	direct_json := !direct_tab && opts.fast_json != .None && !dec.keep_facts && !dec.keep_origins
	if !direct_tab && !direct_json {
		return {}, false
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
	if opts.direct_num_pred.active && opts.direct_num_pred.op != .None && len(opts.direct_num_pred.field) > 0 {
		pmode = .Numeric
		pred_col_name = opts.direct_num_pred.field
	} else if cw.cmp.op != .None && len(cw.cmp.path) == 1 {
		if nm, is_name := cw.cmp.path[0].(tape.Name); is_name {
			pmode = .Simple_Cmp
			pred_col_name = string(nm)
		}
	}
	if pmode == .None {
		return {}, false
	}

	hdr, hdr_err, empty_done, hdr_ok := parse_dsv_header(src, dspec, ro, opts.allocator)
	if !hdr_ok {
		if hdr_err.err != .None {
			return hdr_err, true
		}
		return {}, false
	}
	if empty_done {
		return {}, true
	}
	defer destroy_dsv_header(&hdr, opts.allocator)
	if hdr.has_dups {
		return {}, false
	}

	pred_col := -1
	if pmode == .Numeric || pmode == .Simple_Cmp {
		for k, ci in hdr.keys {
			if k == pred_col_name {
				pred_col = ci
			}
		}
		// If column is missing under `tonumber`, `null | tonumber` raises a jq error -> fall back to serial.
		if pmode == .Numeric && pred_col < 0 {
			return {}, false
		}
	}

	// Precompute JSON leads if emitting matching rows as direct JSON.
	pretty := opts.fast_json == .Pretty2
	leads: []string
	leads_total := 0
	if direct_json {
		lerr: runtime.Allocator_Error
		leads, lerr = make([]string, hdr.width, opts.allocator)
		if lerr != nil {
			return {err = .No_Memory, read_err = lerr}, true
		}
		lb: [dynamic]u8
		lb.allocator = opts.allocator
		defer delete(lb)
		for k, i in hdr.keys {
			clear(&lb)
			prefix := ("{\n  " if i == 0 else ",\n  ") if pretty else ("{" if i == 0 else ",")
			suffix := ": " if pretty else ":"
			if _, e1 := append(&lb, prefix); e1 != nil {
				for j in 0 ..< i { delete(leads[j], opts.allocator) }
				delete(leads, opts.allocator)
				return {err = .No_Memory, read_err = e1}, true
			}
			if e2 := append_json_string(&lb, k); e2 != nil {
				for j in 0 ..< i { delete(leads[j], opts.allocator) }
				delete(leads, opts.allocator)
				return {err = .No_Memory, read_err = e2}, true
			}
			if _, e3 := append(&lb, suffix); e3 != nil {
				for j in 0 ..< i { delete(leads[j], opts.allocator) }
				delete(leads, opts.allocator)
				return {err = .No_Memory, read_err = e3}, true
			}
			dup, e4 := make([]u8, len(lb), opts.allocator)
			if e4 != nil {
				for j in 0 ..< i { delete(leads[j], opts.allocator) }
				delete(leads, opts.allocator)
				return {err = .No_Memory, read_err = e4}, true
			}
			copy(dup, lb[:])
			leads[i] = string(dup)
			leads_total += len(dup)
		}
	}
	defer if len(leads) > 0 {
		for s in leads { delete(s, opts.allocator) }
		delete(leads, opts.allocator)
	}

	first_hi := next_delim_wave(src, hdr.data_start, '\n', DSV_WAVE_BYTES)
	chunks: [tape.MAX_RECORD_CHUNKS]tape.Record_Chunk = ---
	nc := plan_dsv_coarse_chunks(src, hdr.data_start, first_hi, dspec, ro.runner, chunks[:], first_hi < u64(len(src)))
	if nc < 2 {
		return {}, false
	}

	max_slots := nc if first_hi == u64(len(src)) else tape.MAX_RECORD_CHUNKS
	slots, serr := make([]Dsv_Slot, max_slots, opts.allocator)
	if serr != nil {
		return {err = .No_Memory, read_err = serr}, true
	}
	defer {
		for &s in slots { dsv_slot_destroy(&s) }
		delete(slots, opts.allocator)
	}

	need_header := direct_tab && opts.direct_csv_header

	Cond_Job :: struct {
		src:         []u8,
		dspec:       dsv.Spec,
		delim:       u8,
		width:       int,
		opts:        ^Exec_Options,
		cw:          ^query.Conditional_Whole,
		pmode:       Pred_Mode,
		pred_col:    int,
		direct_tab:  bool,
		need_header: bool,
		out_mode:    Direct_Output,
		leads:       []string,
		leads_total: int,
		pretty:      bool,
		chunks:      []tape.Record_Chunk,
		slots:       []Dsv_Slot,
		alloc_wrap:  hook.Locked_Allocator,
	}

	job := Cond_Job{
		src         = src,
		dspec       = dspec,
		delim       = hdr.delim,
		width       = hdr.width,
		opts        = opts,
		cw          = cw,
		pmode       = pmode,
		pred_col    = pred_col,
		direct_tab  = direct_tab,
		need_header = need_header,
		out_mode    = opts.direct_out,
		leads       = leads,
		leads_total = leads_total,
		pretty      = pretty,
		chunks      = chunks[:nc],
		slots       = slots,
	}
	hook.locked_allocator_init(&job.alloc_wrap, opts.allocator)

	emit_matched_row :: proc(
		j: ^Cond_Job,
		slot: ^Dsv_Slot,
		row_lo, row_hi: int,
		had_quoted, needs_esc: bool,
		cells: []Dsv_Cell,
		stack_dec: []u8,
	) -> bool #no_bounds_check {
		if j.direct_tab {
			if j.width == 1 && dsv_cell_is_null(0, cells) {
				slot.astray = true
				return false
			}
			if j.out_mode == .Tsv && had_quoted {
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
			if aerr := append_dsv_full_row_as_tabular(&slot.buf, j.src, j.dspec, j.delim, j.out_mode, row_lo, row_hi, had_quoted, cells, stack_dec, &slot.scratch); aerr != nil {
				slot.err, slot.rerr = .No_Memory, aerr
				return false
			}
			slot.emitted += 1
			slot.has_last, slot.last_falsy = true, false
			return true
		}
		if !had_quoted && !needs_esc {
			extra := j.leads_total + (row_hi - row_lo) + j.width * 4 + 4
			if aerr := buf_ensure(&slot.buf, extra); aerr != nil {
				slot.err, slot.rerr = .No_Memory, aerr
				return false
			}
			dst := raw_data(slot.buf)
			cur := len(slot.buf)
			raw_src := raw_data(j.src)
			for ci in 0 ..< j.width {
				lead := j.leads[ci]
				ln := len(lead)
				intrinsics.mem_copy_non_overlapping(&dst[cur], raw_data(lead), ln)
				cur += ln
				cell := cells[ci]
				clen := cell.hi - cell.lo
				if clen == 0 {
					intrinsics.unaligned_store((^u32le)(&dst[cur]), 0x6c6c756e)
					cur += 4
				} else {
					dst[cur] = '"'
					cur += 1
					intrinsics.mem_copy_non_overlapping(&dst[cur], &raw_src[cell.lo], clen)
					cur += clen
					dst[cur] = '"'
					cur += 1
				}
			}
			if j.pretty {
				dst[cur] = '\n'; dst[cur + 1] = '}'; dst[cur + 2] = '\n'
				cur += 3
			} else {
				dst[cur] = '}'; dst[cur + 1] = '\n'
				cur += 2
			}
			(^runtime.Raw_Dynamic_Array)(&slot.buf).len = cur
			slot.emitted += 1
			return true
		}
		close_tail := "\n}\n" if j.pretty else "}\n"
		for ci in 0 ..< j.width {
			if _, aerr := append(&slot.buf, j.leads[ci]); aerr != nil {
				slot.err, slot.rerr = .No_Memory, aerr
				return false
			}
			if aerr := append_dsv_cell_as_json(&slot.buf, j.src, j.dspec, cells[ci], stack_dec, &slot.scratch); aerr != nil {
				slot.err, slot.rerr = .No_Memory, aerr
				return false
			}
		}
		if _, aerr := append(&slot.buf, close_tail); aerr != nil {
			slot.err, slot.rerr = .No_Memory, aerr
			return false
		}
		slot.emitted += 1
		return true
	}

	run_cond_chunk :: proc(arg: rawptr, k: int) #no_bounds_check {
		j := (^Cond_Job)(arg)
		lalloc := hook.locked_allocator(&j.alloc_wrap)
		slot := &j.slots[k]
		c := j.chunks[k]
		if !dsv_chunk_valid_utf8(j.src[c.lo:c.hi]) {
			slot.astray = true
			return
		}
		if slot.buf.allocator.procedure == nil { slot.buf.allocator = lalloc }
		if slot.scratch.allocator.procedure == nil { slot.scratch.allocator = lalloc }
		want_cap := max(int(c.hi - c.lo) / 4, 256)
		if cap(slot.buf) < want_cap {
			if aerr := reserve(&slot.buf, want_cap); aerr != nil {
				slot.err, slot.rerr = .No_Memory, aerr
				return
			}
		}

		stack_cells: [64]Dsv_Cell = ---
		cells: []Dsv_Cell
		heap_cells := false
		if j.width <= len(stack_cells) {
			cells = stack_cells[:j.width]
		} else {
			cerr: runtime.Allocator_Error
			cells, cerr = make([]Dsv_Cell, j.width, lalloc)
			if cerr != nil {
				slot.err, slot.rerr = .No_Memory, cerr
				return
			}
			heap_cells = true
		}
		defer if heap_cells { delete(cells, lalloc) }
		stack_dec: [256]u8 = ---

		// Zero-VM fast loop for `Numeric` (`tonumber` compare) and `Simple_Cmp` (`.col <op> <lit>`).
		pos := int(c.lo)
		end := int(c.hi)
		pred_col := j.pred_col
		num_pred := j.opts.direct_num_pred
		cmp := j.cw.cmp
		for pos < end {
			row_lo, row_hi, had_q, needs_e, ok, astray := scan_dsv_row_fast(j.src, &pos, end, j.dspec, j.delim, cells)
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
				cell := cells[pred_col] if pred_col >= 0 else Dsv_Cell{}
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
			if !emit_matched_row(j, slot, row_lo, row_hi, had_q, needs_e, cells, stack_dec[:]) {
				return
			}
		}
	}

	hdr_buf: [dynamic]u8
	hdr_buf.allocator = opts.allocator
	defer delete(hdr_buf)
	header_emitted := false

	win_lo := hdr.data_start
	win_hi := first_hi
	wave_idx := 0
	for win_lo < u64(len(src)) {
		wave_n := nc
		if wave_idx > 0 {
			win_hi = next_delim_wave(src, win_lo, '\n', DSV_WAVE_BYTES)
			wave_n = plan_dsv_coarse_chunks(src, win_lo, win_hi, dspec, ro.runner, chunks[:], win_hi < u64(len(src)))
			if wave_n == 0 {
				if res.emitted == 0 {
					return {}, false
				}
				return finish_dsv_cond_serial_tail(dec, src, dspec, win_lo, hdr.data_start, ro, cw, dem, opts, &res), true
			}
			for k in 0 ..< wave_n {
				dsv_slot_reset(&slots[k])
			}
		}
		job.chunks = chunks[:wave_n]
		tape.fan_each(ro.runner, wave_n, run_cond_chunk, &job)

		if res.emitted == 0 {
			for k in 0 ..< wave_n {
				if slots[k].astray {
					return {}, false
				}
			}
		}
		for k in 0 ..< wave_n {
			slot := &slots[k]
			if slot.astray || (direct_tab && slot.first_bom && res.emitted == 0 && !header_emitted) {
				if res.emitted == 0 {
					return {}, false
				}
				return finish_dsv_cond_serial_tail(dec, src, dspec, chunks[k].lo, hdr.data_start, ro, cw, dem, opts, &res), true
			}
			if slot.err != .None {
				res.err, res.read_err, res.write_err = slot.err, slot.rerr, slot.werr
				return res, true
			}
			if len(slot.buf) > 0 {
				if direct_tab {
					hok, herr := emit_dsv_header_names(need_header, &header_emitted, &hdr_buf, hdr.keys, opts.direct_out, opts.direct_append_nl, opts.emit, &res.emitted)
					if !hok {
						finish_projected_error(&res, herr, false)
						return res, true
					}
				}
				if !emit_bytes(opts.emit, slot.buf[:]) {
					res.err = .Stopped
					return res, true
				}
				res.emitted += slot.emitted
				if slot.has_last {
					res.has_last = true
					res.last_falsy = slot.last_falsy
				}
			}
			res.records += slot.records
		}
		win_lo = chunks[wave_n - 1].hi
		wave_idx += 1
	}
	return res, true
}

@(private = "file")
finish_dsv_cond_serial_tail :: proc(
	dec: ^Decision,
	src: []u8,
	dspec: dsv.Spec,
	start_pos, dsv_header_end: u64,
	ro: tape.Options,
	cw: ^query.Conditional_Whole,
	dem: ^tape.Demand,
	opts: ^Exec_Options,
	res: ^Exec_Result,
) -> Exec_Result {
	tail_ro := ro
	tail_ro.runner = nil
	r := dsv.records_open(src, .Lines, dspec, tail_ro)
	defer tape.destroy_records(&r)
	if r.err != nil {
		res.err = .No_Memory if is_alloc_err(r.err) else .Read_Error
		res.read_err = r.err
		return res^
	}
	r.skip_bad = opts.skip_bad
	r.max_bytes = opts.max_bytes
	if start_pos > r.pos {
		r.pos, r.at = start_pos, .Open
	}

	pred_heap: query.Heap
	pred_heap_ready := false
	defer if pred_heap_ready { query.heap_destroy(&pred_heap) }

	whole_dem: tape.Demand
	has_whole_dem := false
	defer if has_whole_dem { tape.destroy_demand(&whole_dem) }

	dsv_row_buf: [dynamic]u8
	dsv_row_buf.allocator = opts.allocator
	defer delete(dsv_row_buf)

	out_recs: [RECORD_BATCH_SIZE]tape.Record
	docs: [RECORD_BATCH_SIZE]tape.Document
	for {
		n := dsv.records_scan(&r, dem, out_recs[:], docs[:], {}, opts.allocator)
		if n == 0 {
			break
		}
		for i in 0 ..< n {
			r_info := out_recs[i]
			if r_info.err != nil {
				if !handle_bad_record(opts, src, r_info, res) {
					return res^
				}
				continue
			}
			raw := record_slice(src, r_info)
			meta := make_record_meta(opts, res.records, r_info, raw)
			res.records += 1
			matched, wrong, perr := eval_predicate_doc(&docs[i], cw, meta, opts, &pred_heap, &pred_heap_ready)
			is_tainted := perr == .Tainted
			if wrong || is_tainted {
				if is_tainted && (res.emitted > 0 || (!opts.rerun_whole_on_taint && !dec.rerun_safe)) {
					res.err, res.tainted = .Tainted, true
					return res^
				}
				if opts.eval == nil {
					res.err = .Failed
					return res^
				}
			} else if perr != .None {
				res.err = perr
				return res^
			} else if !matched {
				continue
			}

			if !has_whole_dem {
				wd, _, werr := prepare_demand(nil, dec.keep_facts, opts.allocator)
				if werr != nil {
					res.err, res.read_err = .No_Memory, werr
					return res^
				}
				whole_dem = wd
				has_whole_dem = true
			}
			sub, ok := rerun_record_whole(dec, src, dsv_header_end, raw, &dsv_row_buf, meta, opts, &whole_dem)
			if !ok {
				res.err = .Failed if (wrong || is_tainted) else .Unsupported
				return res^
			}
			merge_result(res, sub)
			if is_tainted {
				res.reran_whole = true
			}
			if sub.err != .None {
				return res^
			}
		}
	}
	if r.err != nil {
		res.err = .No_Memory if is_alloc_err(r.err) else .Read_Error
		res.read_err = r.err
	}
	return res^
}
