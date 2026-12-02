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

// ---- Shared parallel DSV worker, JSON-row, and wave-runner helpers ----

@(private = "file")
dsv_prepare_chunk_slot :: #force_inline proc(
	src: []u8,
	c: tape.Record_Chunk,
	slot: ^Dsv_Slot,
	want_cap: int,
	width: int,
	stack_cells: []Dsv_Cell,
	lalloc: runtime.Allocator,
) -> (cells: []Dsv_Cell, heap_cells: []Dsv_Cell, ok: bool) {
	if !dsv_chunk_valid_utf8(src[c.lo:c.hi]) {
		slot.astray = true
		return nil, nil, false
	}
	if slot.buf.allocator.procedure == nil {
		slot.buf.allocator = lalloc
	}
	if slot.scratch.allocator.procedure == nil {
		slot.scratch.allocator = lalloc
	}
	if cap(slot.buf) < want_cap {
		if aerr := reserve(&slot.buf, want_cap); aerr != nil {
			slot.err, slot.rerr = .No_Memory, aerr
			return nil, nil, false
		}
	}
	cerr: runtime.Allocator_Error
	cells, heap_cells, cerr = stack_or_heap_slice(stack_cells, width, lalloc)
	if cerr != nil {
		slot.err, slot.rerr = .No_Memory, cerr
		return nil, nil, false
	}
	return cells, heap_cells, true
}

@(private = "file")
append_dsv_row_as_json_obj :: #force_inline proc(
	slot: ^Dsv_Slot,
	src: []u8,
	dspec: dsv.Spec,
	leads: [][]u8,
	leads_total: int,
	pretty: bool,
	row_lo, row_hi: int,
	had_quoted, needs_esc: bool,
	cells: []Dsv_Cell,
	stack_dec: []u8,
) -> bool #no_bounds_check {
	width := len(cells)
	if !had_quoted && !needs_esc {
		extra := leads_total + (row_hi - row_lo) + width * 4 + 4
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
		if aerr := append_dsv_cell_as_json(&slot.buf, src, dspec, cells[ci], stack_dec, &slot.scratch); aerr != nil {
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
) -> (wave_n: int, ok: bool) {
	if ws.wave_idx == 0 {
		return ws.first_nc, true
	}
	win_hi := next_delim_wave(src, ws.win_lo, '\n', DSV_WAVE_BYTES)
	wave_n = plan_dsv_coarse_chunks(src, ws.win_lo, win_hi, dspec, runner, chunks, win_hi < u64(len(src)))
	return wave_n, wave_n > 0
}

@(private = "file")
Dsv_Wave_Ctx :: struct($J: typeid) {
	job:    ^J,
	chunks: []tape.Record_Chunk,
	slots:  []Dsv_Slot,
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
	first_hi := next_delim_wave(src, data_start, '\n', DSV_WAVE_BYTES)
	chunks: [tape.MAX_RECORD_CHUNKS]tape.Record_Chunk = ---
	nc := plan_dsv_coarse_chunks(src, data_start, first_hi, dspec, runner, chunks[:], first_hi < u64(len(src)))
	if nc < 2 {
		return {}, 0, false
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

	hdr_buf: [dynamic]u8
	hdr_buf.allocator = opts.allocator
	defer delete(hdr_buf)
	header_emitted := false

	ctx := Dsv_Wave_Ctx(J){job = job, slots = slots}
	ws := Dsv_Wave_State{win_lo = data_start, first_nc = nc}
	for ws.win_lo < u64(len(src)) {
		wave_n, ok := dsv_next_wave(&ws, src, dspec, runner, chunks[:])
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
			slot := &slots[k]
			if slot.astray || (slot.first_bom && res.emitted == 0 && !header_emitted) {
				if res.emitted == 0 {
					return {}, 0, false
				}
				return res, chunks[k].lo, true
			}
			if slot.err != .None {
				res.err, res.read_err, res.write_err = slot.err, slot.rerr, slot.werr
				return res, 0, true
			}
			if len(slot.buf) > 0 {
				if need_header && !header_emitted {
					hok, herr := emit_direct_header(need_header, &header_emitted, &hdr_buf, pr, opts.direct_out, opts.direct_append_nl, opts.emit, &res.emitted, hdr_names)
					if !hok {
						finish_projected_error(&res, herr, false)
						return res, 0, true
					}
				}
				if !emit_bytes(opts.emit, slot.buf[:]) {
					res.err = .Stopped
					return res, 0, true
				}
				res.emitted += slot.emitted
				if slot.has_last {
					res.has_last = true
					res.last_falsy = slot.last_falsy
				}
			}
			res.records += slot.records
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
	cells: []Dsv_Cell,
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
		row_lo, row_hi: int,
		had_quoted: bool,
		cells: []Dsv_Cell,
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
			if j.dspec == .Csv && j.delim == ',' && !had_quoted {
				if aerr := buf_ensure(&slot.buf, (row_hi - row_lo) + n_fields + 2); aerr != nil {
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
							intrinsics.mem_copy_non_overlapping(&dst[cur], &raw_src[cell.lo], clen)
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
		cells: []Dsv_Cell,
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
		lalloc := hook.locked_allocator(&j.alloc_wrap)
		slot := &w.slots[k]
		c := w.chunks[k]
		chunk_bytes := int(c.hi - c.lo)
		want_cap := max(chunk_bytes * 2, 1024) if j.out_mode == .Json else max(chunk_bytes * (len(j.col_map) + 1) / max(j.width, 1) + 4096, 1024)
		stack_cells: [64]Dsv_Cell = ---
		cells, heap_cells, prep_ok := dsv_prepare_chunk_slot(j.src, c, slot, want_cap, j.width, stack_cells[:], lalloc)
		if !prep_ok {
			return
		}
		defer if heap_cells != nil { delete(heap_cells, lalloc) }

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
				if !emit_proj_row_dsv(false, j, slot, row_lo, row_hi, had_quoted, cells, stack_dec[:]) {
					return
				}
			case .Tsv:
				if !emit_proj_row_dsv(true, j, slot, row_lo, row_hi, had_quoted, cells, stack_dec[:]) {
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
	}

	return run_dsv_slot_waves(src, hdr.data_start, dspec, ro.runner, opts, &job, run_proj_chunk, need_header, pr, nil)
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

	// Fast path 2a: direct CSV/TSV -> compact/pretty2 JSON for identity `.` (`to_json`).
	if opts.fast_json != .None && !dec.keep_facts && !dec.keep_origins && opts.coalesce_emit && dsv_fast_eligible(dspec, ro, opts) {
		if fres, ftail, ok := exec_dsv_fast_json_parallel(src, dspec, ro, opts); ok {
			return fres, ftail, true
		}
	}

	// General path 2b: coarse parallel DSV chunks with per-chunk `dsv.records_scan` + per-chunk worker.
	if !dsv_fast_eligible(dspec, ro, opts) || opts.need_record_index {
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
	nc := plan_dsv_coarse_chunks(src, hdr.data_start, first_hi, dspec, ro.runner, chunks[:], first_hi < u64(len(src)))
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

	ws := Dsv_Wave_State{win_lo = hdr.data_start, first_nc = nc}
	wave_base := 0
	for ws.win_lo < u64(len(src)) {
		wave_n, ok := dsv_next_wave(&ws, src, dspec, ro.runner, chunks[:])
		if !ok {
			if res.emitted == 0 {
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

		if res.emitted == 0 {
			for k in 0 ..< wave_n {
				if slots[k].read_err_fallback {
					return {}, 0, false
				}
			}
		}
		for k in 0 ..< wave_n {
			slot := &slots[k]
			if slot.read_err_fallback {
				return res, chunks[k].lo, true
			}
			if slot.err == .No_Memory {
				res.err, res.read_err = .No_Memory, slot.read_err
				return res, 0, true
			}
			if !emit_coarse_slot_buf(slot, opts.coalesce_emit, opts.emit, &res) {
				return res, 0, true
			}
			res.records += slot.records
			if slot.err != .None {
				res.err, res.read_err, res.write_err = slot.err, slot.read_err, slot.write_err
				return res, 0, true
			}
		}
		ws.win_lo = chunks[wave_n - 1].hi
		wave_base += wave_n
		ws.wave_idx += 1
	}
	return res, 0, true
}

@(private = "file")
exec_dsv_fast_json_parallel :: proc(
	src: []u8,
	dspec: dsv.Spec,
	ro: tape.Options,
	opts: ^Exec_Options,
) -> (res: Exec_Result, tail_pos: u64, handled: bool) {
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
	}
	hook.locked_allocator_init(&job.alloc_wrap, opts.allocator)

	run_json_chunk :: proc(arg: rawptr, k: int) #no_bounds_check {
		w := (^Dsv_Wave_Ctx(Fast_Json_Job))(arg)
		j := w.job
		lalloc := hook.locked_allocator(&j.alloc_wrap)
		slot := &w.slots[k]
		c := w.chunks[k]
		chunk_bytes := int(c.hi - c.lo)
		want_cap := max(chunk_bytes * 4 if j.pretty else chunk_bytes * 5 / 2, 1024)
		stack_cells: [64]Dsv_Cell = ---
		cells, heap_cells, prep_ok := dsv_prepare_chunk_slot(j.src, c, slot, want_cap, j.width, stack_cells[:], lalloc)
		if !prep_ok {
			return
		}
		defer if heap_cells != nil { delete(heap_cells, lalloc) }

		stack_dec: [256]u8 = ---
		pos := int(c.lo)
		end := int(c.hi)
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
			if !append_dsv_row_as_json_obj(slot, j.src, j.dspec, j.leads, j.leads_total, j.pretty, row_lo, row_hi, had_quoted, needs_esc, cells, stack_dec[:]) {
				return
			}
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
compare_ord_op :: #force_inline proc "contextless" (a, b: $T, op: query.Compare_Op) -> bool {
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
		return compare_ord_op(text, query.text_of(cmp.literal), cmp.op), false, nil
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
	opts: ^Exec_Options,
) -> (res: Exec_Result, tail_pos: u64, handled: bool) {
	dspec, is_dsv := dec.spec.(dsv.Spec)
	if !is_dsv || !dsv_fast_eligible(dspec, ro, opts) || ro.runner == nil || ro.runner.threads <= 0 {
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
		if !append_dsv_row_as_json_obj(slot, j.src, j.dspec, j.leads, j.leads_total, j.pretty, row_lo, row_hi, had_quoted, needs_esc, cells, stack_dec) {
			return false
		}
		slot.emitted += 1
		return true
	}

	run_cond_chunk :: proc(arg: rawptr, k: int) #no_bounds_check {
		w := (^Dsv_Wave_Ctx(Cond_Job))(arg)
		j := w.job
		lalloc := hook.locked_allocator(&j.alloc_wrap)
		slot := &w.slots[k]
		c := w.chunks[k]
		want_cap := max(int(c.hi - c.lo) / 4, 256)
		stack_cells: [64]Dsv_Cell = ---
		cells, heap_cells, prep_ok := dsv_prepare_chunk_slot(j.src, c, slot, want_cap, j.width, stack_cells[:], lalloc)
		if !prep_ok {
			return
		}
		defer if heap_cells != nil { delete(heap_cells, lalloc) }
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

	return run_dsv_slot_waves(src, hdr.data_start, dspec, ro.runner, opts, &job, run_cond_chunk, need_header, nil, hdr.keys)
}
