// `simd` is unused when `kernel.NO_SIMD` is true, where special-byte scans run byte loops.
#+vet !unused-imports
package dsv

import "base:intrinsics"
import "core:simd"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Delimited cell classification tables, verbatim/translate runs, cell quoting/escaping, and 16-byte SIMD special-byte
// scanning.

// How a delimited spec spells a cell's text.
@(private)
Cells :: enum u8 {
	// CSV: a cell is quoted where it must be, and a quote in it doubled.
	Quoted,
	// TSV: a tab, a line end, a backslash and NUL are escaped by a backslash, and no other delimiter can be held.
	Escaped,
	// Plain: no quote and no escape, so a cell cannot hold the delimiter or a line end.
	Bare,
}

when !kernel.NO_SIMD {
	@(private = "file")
	Lanes16 :: #simd[16]u8

	// The most bytes a cell's spec must quote, escape or refuse: TSV's delimiter, line ends, tab, backslash and NUL.
	@(private = "file")
	SPECIAL_MAX :: 6

	@(private = "file")
	Cell_Probes :: [SPECIAL_MAX]Lanes16
} else {
	@(private = "file")
	Cell_Probes :: struct {}
}

// Per-spec cell classification tables kept by value on `Table_Write` and `Table_Writer`.
@(private)
Cell_Tables :: struct {
	special:     [256]bool, // the bytes a cell's spec must quote, escape or refuse
	lead:        [256]bool, // the first bytes that may make a cell read as another value
	typed_plain: bool, // booleans and numbers always write verbatim without quoting or escaping
	probe_count: u8, // active SIMD probe lanes: 4 for CSV/Plain, 5 for default TSV, 6 for custom-delimiter TSV
	probe:       Cell_Probes, // SIMD splats of `special`
}

// Populates the special-byte, leading-byte, typed fast-path, and SIMD probe tables for `cells` and `d`.
@(private)
init_cell_tables :: proc "contextless" (tb: ^Cell_Tables, cells: Cells, d: tape.Dsv_Options) {
	tb.special[d.delimiter], tb.special['\n'], tb.special['\r'] = true, true, true
	switch cells {
	case .Quoted:
		tb.special['"'] = true
		tb.probe_count = 4
		when !kernel.NO_SIMD {
			tb.probe = {Lanes16(d.delimiter), Lanes16('\n'), Lanes16('\r'), Lanes16('"'), Lanes16(d.delimiter), Lanes16(d.delimiter)}
		}
	case .Escaped:
		tb.special['\t'], tb.special['\\'], tb.special[0] = true, true, true
		tb.probe_count = 5 if d.delimiter == '\t' else 6
		when !kernel.NO_SIMD {
			tb.probe = {Lanes16('\t'), Lanes16('\n'), Lanes16('\r'), Lanes16('\\'), Lanes16(0), Lanes16(d.delimiter)}
		}
	case .Bare:
		tb.probe_count = 4
		when !kernel.NO_SIMD {
			tb.probe = {Lanes16(d.delimiter), Lanes16('\n'), Lanes16('\r'), Lanes16(d.delimiter), Lanes16(d.delimiter), Lanes16(d.delimiter)}
		}
	}
	if d.comment != 0 {
		tb.lead[d.comment] = true
	}
	tb.lead[0xEF] = true
	if d.infer {
		INFER_LEADS :: [13]u8{'t', 'f', '-', '0', '1', '2', '3', '4', '5', '6', '7', '8', '9'}
		for c in INFER_LEADS {
			tb.lead[c] = true
		}
	}
	tb.typed_plain = d.comment == 0 && !is_typed_byte(d.delimiter)
}

// Whether byte `c` can appear in a boolean or RFC 8259 number spelling.
@(private = "file", require_results)
is_typed_byte :: proc "contextless" (c: u8) -> bool {
	switch c {
	case '0' ..= '9', 't', 'r', 'u', 'e', 'f', 'a', 'l', 's', '-', '.', '+', 'E':
		return true
	}
	return false
}

// Writes the cell at `at`, the `j`th of its record.
@(private)
put_record_cell :: #force_inline proc(t: ^Table_Write, at: tape.Node_Index, j: int) -> bool {
	if t.verbatim && (j > 0 || t.d.comment == 0) && put_verbatim_run(t, at, 1, 1, j) == 1 {
		return true
	}
	return put_cell_of(t, at, j)
}

// Writes the `cells` cells from node `first` as one record's text, as runs where `put_verbatim_run` takes them.
@(private)
put_verbatim_cells :: proc(t: ^Table_Write, first: tape.Node_Index, cells: int) -> bool {
	// A run that holds a byte the target must spell leaves the rest of the record to `put_cell_of`.
	spelled := false
	for j := 0; j < cells; {
		if j > 0 {
			write.put_byte(t.out, t.d.delimiter)
		}
		at := first + tape.Node_Index(j)
		k := 0
		if !spelled {
			k = put_verbatim_run(t, at, cells - j, cells, j)
			spelled = k < 0
		}
		if k > 0 {
			j += k
			continue
		}
		if !put_cell_of(t, at, j) {
			return false
		}
		j += 1
	}
	return true
}

// Writes the cells from node `first`, at most `left` of them, that can be copied directly from `doc.src` (unquoted
// scalars, multi-cell nulls, verbatim quoted CSV cells, and verbatim escaped TSV cells) and follow one another a
// delimiter byte apart. Under `translate`, copies plain spans and replaces delimiters in place. Returns how many cells
// were written, 0 for none, or -1 under `translate` when the run contains a target-special byte.
// Invariant: `left >= 1` and `first + tape.Node_Index(left) <= tape.Node_Index(len(doc.nodes))`.
@(private = "file")
put_verbatim_run :: proc(t: ^Table_Write, first: tape.Node_Index, left, row_cells, j_start: int) -> int #no_bounds_check {
	when ODIN_ENDIAN != .Little {
		#panic("put_verbatim_run assumes little-endian layout")
	}
	#assert(offset_of(tape.Node, kind) % 4 == 0)
	#assert(offset_of(tape.Node, spelling) == offset_of(tape.Node, kind) + 2)
	SPELLED :: u32(tape.SPELLING_DECODE | tape.SPELLING_QUOTED | tape.SPELLING_LAX)
	SPELLED_HI :: SPELLED << 16

	doc := t.w.doc
	nodes, src, src_len := raw_data(doc.nodes[first:]), raw_data(doc.src), u64(len(doc.src))
	if t.verbatim {
		need_lead := t.d.infer || (j_start == 0 && (t.d.comment != 0 || !t.started))
		lo := nodes[0].lo
		if t.cells == .Quoted && nodes[0].spelling & tape.SPELLING_QUOTED != 0 {
			if lo < 1 {
				return 0
			}
			lo -= 1
		}
		gap := lo - 1
		k := 0
		for ; k < left; k += 1 {
			c := &nodes[k]
			word := (^u32)(&c.kind)^
			kind := word & 0xFF
			// Hot path: unquoted, unescaped non-empty scalar (numbers, booleans, plain strings).
			if intrinsics.expect(word & SPELLED_HI == 0 && kind - u32(tape.Kind.False) <= u32(tape.Kind.Plain) - u32(tape.Kind.False) && kind != u32(tape.Kind.Bytes) && c.n > 0, true) {
				if c.lo != gap + 1 {
					break
				}
				if intrinsics.expect(need_lead, false) && kind >= u32(tape.Kind.String) {
					if (t.d.infer || j_start + k == 0) && (c.lo >= src_len || t.tables.lead[src[c.lo]]) {
						break
					}
				}
				gap = c.lo + u64(c.n)
				continue
			}
			// Cold path: multi-cell nulls, quoted CSV cells (including `""` escapes), and escaped TSV cells.
			spelling := word >> 16
			if kind == u32(tape.Kind.Null) {
				if row_cells <= 1 || spelling != 0 || c.n != 0 || c.lo != gap + 1 {
					break
				}
				gap = c.lo
				continue
			}
			if kind - u32(tape.Kind.False) > u32(tape.Kind.Plain) - u32(tape.Kind.False) || kind == u32(tape.Kind.Bytes) || spelling & u32(tape.SPELLING_LAX) != 0 {
				break
			}
			if t.cells == .Quoted && spelling & u32(tape.SPELLING_QUOTED) != 0 {
				if c.lo < 1 || c.lo - 1 != gap + 1 || c.lo + u64(c.n) + 1 > src_len {
					break
				}
				gap = c.lo + u64(c.n) + 1
				continue
			}
			if t.cells == .Escaped && spelling & u32(tape.SPELLING_QUOTED) == 0 && c.n > 0 && c.lo == gap + 1 {
				if intrinsics.expect(need_lead, false) && kind >= u32(tape.Kind.String) {
					if (t.d.infer || j_start + k == 0) && (c.lo >= src_len || t.tables.lead[src[c.lo]]) {
						break
					}
				}
				gap = c.lo + u64(c.n)
				continue
			}
			break
		}
		if k == 0 || gap > src_len {
			return 0
		}
		write.put(t.out, doc.src[lo:gap])
		return k
	}

	// Translate path (`t.translate && !t.d.infer`): plain non-empty scalars (and multi-cell nulls) with delimiters swapped.
	need_lead := j_start == 0 && (t.d.comment != 0 || !t.started)
	lo := nodes[0].lo
	gap := lo - 1
	k := 0
	for ; k < left; k += 1 {
		c := &nodes[k]
		if c.lo != gap + 1 {
			break
		}
		word := (^u32)(&c.kind)^
		kind := word & 0xFF
		if intrinsics.expect(word & SPELLED_HI == 0 && kind - u32(tape.Kind.False) <= u32(tape.Kind.Plain) - u32(tape.Kind.False) && kind != u32(tape.Kind.Bytes) && c.n > 0, true) {
			if intrinsics.expect(need_lead && k == 0, false) && (c.lo >= src_len || t.tables.lead[src[c.lo]]) {
				break
			}
			if c.lo + u64(c.n) - lo > write.ROOM_MAX {
				break
			}
			gap = c.lo + u64(c.n)
			continue
		}
		if kind == u32(tape.Kind.Null) && row_cells > 1 && word >> 16 == 0 && c.n == 0 && c.lo - lo <= write.ROOM_MAX {
			gap = c.lo
			continue
		}
		break
	}
	if k == 0 || gap > src_len {
		return 0
	}
	run := doc.src[lo:gap]
	// Every cell of the document is one byte apart, so a source separator that is special to the target would make
	// `has_special` reject every multi-cell run; disable `translate` and fall back to cell-by-cell writes.
	if k > 1 && t.tables.special[src[nodes[1].lo - 1]] {
		t.translate = false
		return -1
	}
	n := len(run)
	out := t.out
	p: [^]u8
	if intrinsics.expect(out.err == nil && out.size - out.cursor >= n, true) {
		p = out.buf[out.cursor:]
		if !copy_if_no_special(&t.tables, t.cells, p, raw_data(run), n) {
			return -1
		}
	} else {
		if has_special(t, run) {
			return -1
		}
		p = write.room(out, n)
		if p == nil {
			return k
		}
		intrinsics.mem_copy_non_overlapping(p, raw_data(run), n)
	}
	for c in 1 ..< k {
		p[nodes[c].lo - 1 - lo] = t.d.delimiter
	}
	out.cursor += n
	return k
}

// Writes the cell at `at`, the `j`th of its record, as its kind spells it.
// Invariant: `at` is a valid index in `t.w.doc.nodes`.
@(private)
put_cell_of :: proc(t: ^Table_Write, at: tape.Node_Index, j: int) -> bool #no_bounds_check {
	w := t.w
	node := w.doc.nodes[at]
	s: string
	typed: bool
	buf: [write.NUMBER_ROOM]u8 = ---
	switch node.kind {
	case .Null:
		return true
	case .String, .Plain:
		ok: bool
		s, ok = write.text_of(w, at)
		if !ok {
			if w.err == nil {
				return table_refuse(w, at, .No_Spelling)
			}
			return false
		}
	case .True:
		if t.tables.typed_plain {
			write.put(t.out, transmute([]u8)string("true"))
			return true
		}
		s, typed = "true", true
	case .False:
		if t.tables.typed_plain {
			write.put(t.out, transmute([]u8)string("false"))
			return true
		}
		s, typed = "false", true
	case .Number:
		if t.native {
			s = string(tape.span_bytes(w.doc, node.lo, node.n))
		} else {
			ok: bool
			s, ok = write.number_text(w, at, &buf)
			if !ok {
				if w.err == nil {
					return table_refuse(w, at, .No_Spelling)
				}
				return false
			}
		}
		if t.tables.typed_plain {
			write.put(t.out, transmute([]u8)s)
			return true
		}
		typed = true
	case .Bytes:
		encoded, ok := write.bytes_base64(w, at)
		if !ok {
			if w.err == nil {
				return table_refuse(w, at, .No_Spelling)
			}
			return false
		}
		return write_cell(t, at, encoded, j, false)
	case .Array, .Object, .End:
		return table_refuse(w, at, .Not_A_Table)
	}
	return write_cell(t, at, s, j, typed)
}

// Writes `s` as cell `j` of its record, the text of node `at`, which reads back as a string, or with `typed` as the
// number or boolean it spells. A cell must not read as another value: empty as null, an untyped `true` or number as
// typed under `infer`, a first cell as a comment line, the text's first bytes as a byte order mark. False with `w.err`
// set when the spec cannot hold it. Invariant: `len(b) > 0` dominates `b[0]`, and `t.tables.lead` is `[256]bool`.
@(private)
write_cell :: #force_inline proc(t: ^Table_Write, at: tape.Node_Index, s: string, j: int, typed: bool) -> bool #no_bounds_check {
	b := transmute([]u8)s
	if len(b) == 0 {
		return write_cell_spelled(t, at, b, j, typed, false)
	}
	if !typed && t.tables.lead[b[0]] || typed && j == 0 && t.d.comment != 0 && b[0] == t.d.comment {
		return write_cell_spelled(t, at, b, j, typed, has_special(t, b))
	}
	if has_special(t, b) {
		return write_cell_spelled(t, at, b, j, typed, true)
	}
	write.put(t.out, b)
	return true
}

// `write_cell` for a cell that is empty, holds a byte its spec must quote, escape or refuse, or starts with a byte that
// may make it read as another value. Invariant: every `b[...]` index is dominated by `len(b) > 0`.
@(private = "file", cold)
write_cell_spelled :: #force_no_inline proc(t: ^Table_Write, at: tape.Node_Index, b: []u8, j: int, typed, known_special: bool) -> bool #no_bounds_check {
	if write_cell_spelled_body(t.out, t.cells, t.d, b, j, t.started, t.keys, typed, known_special) {
		return true
	}
	return table_refuse(t.w, at, .No_Spelling)
}

// Writes cell `b` to `out` under `(cells, d)` when `b` is empty, holds a special byte, or starts with a leading trigger
// byte. Returns `false` if `b` has no spelling under `cells`/`d`. Invariant: every `b[...]` index is dominated by `len(b) > 0`.
@(private, cold)
write_cell_spelled_out :: #force_no_inline proc(out: ^write.Out, cells: Cells, d: tape.Dsv_Options, b: []u8, j: int, started: bool, keys: int, typed, known_special: bool) -> bool #no_bounds_check {
	return write_cell_spelled_body(out, cells, d, b, j, started, keys, typed, known_special)
}

@(private = "file")
write_cell_spelled_body :: #force_inline proc(out: ^write.Out, cells: Cells, d: tape.Dsv_Options, b: []u8, j: int, started: bool, keys: int, typed, known_special: bool) -> bool #no_bounds_check {
	// An empty key is a cell of no bytes, but a line of one is a blank line, which a read skips.
	empty := len(b) == 0 && keys < 2
	looks_typed := !typed && keys == 0 && d.infer && (string(b) == "true" || string(b) == "false" || tape.is_json_number(b))
	comment := j == 0 && len(b) > 0 && d.comment != 0 && b[0] == d.comment
	bom := j == 0 && !started && spell.bom_length(b) > 0
	switch cells {
	case .Quoted:
		if !(empty || looks_typed || comment || bom || known_special) {
			write.put(out, b)
			return true
		}
		if typed {
			break
		}
		write.put_byte(out, '"')
		run := 0
		for from := 0; from < len(b); {
			k := kernel.index_byte(b[from:], '"')
			if k < 0 {
				break
			}
			from += k + 1
			write.put(out, b[run:from])
			run = from - 1
		}
		write.put(out, b[run:])
		write.put_byte(out, '"')
		return true
	case .Escaped:
		// A comment byte that is a tab is escaped, so the line does not start with it.
		if empty || looks_typed || bom || comment && d.comment != '\t' {
			break
		}
		if !known_special {
			write.put(out, b)
			return true
		}
		if d.delimiter != '\t' && kernel.index_byte(b, d.delimiter) >= 0 {
			break
		}
		run := 0
		for c, i in b {
			e: u8
			switch c {
			case '\t':
				e = 't'
			case '\n':
				e = 'n'
			case '\r':
				e = 'r'
			case '\\':
				e = '\\'
			case 0:
				e = '0'
			case:
				continue
			}
			write.put(out, b[run:i])
			if p := write.room(out, 2); p != nil {
				p[0], p[1] = '\\', e
				out.cursor += 2
			}
			run = i + 1
		}
		write.put(out, b[run:])
		return true
	case .Bare:
		if empty || looks_typed || bom || comment || known_special {
			break
		}
		write.put(out, b)
		return true
	}
	return false
}

// Whether `b` holds a byte of `tb.special`. A cell of 16 bytes or more is searched a block at a time out of line,
// so a short cell, the common one, takes no call. Invariant: `tb.special` is `[256]bool` indexed by `u8`.
@(private)
has_special_tables :: #force_inline proc "contextless" (tb: ^Cell_Tables, cells: Cells, b: []u8) -> bool #no_bounds_check {
	when !kernel.NO_SIMD {
		if len(b) >= 16 {
			return has_special_tables_long(tb, cells, b)
		}
	}
	for c in b {
		if tb.special[c] {
			return true
		}
	}
	return false
}

@(private = "file")
has_special :: #force_inline proc "contextless" (t: ^Table_Write, b: []u8) -> bool #no_bounds_check {
	return has_special_tables(&t.tables, t.cells, b)
}

when !kernel.NO_SIMD {
	@(private = "file")
	has_special16 :: #force_inline proc "contextless" (v: Lanes16, probe: ^[SPECIAL_MAX]Lanes16, $N: int) -> bool #no_bounds_check {
		hit := simd.lanes_eq(v, probe[0]) | simd.lanes_eq(v, probe[1]) | simd.lanes_eq(v, probe[2]) | simd.lanes_eq(v, probe[3])
		when N >= 5 {
			hit |= simd.lanes_eq(v, probe[4])
		}
		when N >= 6 {
			hit |= simd.lanes_eq(v, probe[5])
		}
		return kernel.any_lane16(hit)
	}

	// Invariant: `len(b) >= 16` so `len(b) - 16 >= 0` and every 16-byte load stays within `b`.
	@(private = "file")
	has_special_long_lanes :: #force_inline proc "contextless" (probe: ^[SPECIAL_MAX]Lanes16, b: []u8, $N: int) -> bool #no_bounds_check {
		p := raw_data(b)
		i := 0
		for ; i + 16 <= len(b); i += 16 {
			if has_special16(kernel.load16(p[i:]), probe, N) {
				return true
			}
		}
		return i < len(b) && has_special16(kernel.load16(p[len(b) - 16:]), probe, N)
	}

	// Invariant: `len(b) >= 16`, satisfying `has_special_long_lanes`.
	@(private = "file")
	has_special_tables_long :: #force_no_inline proc "contextless" (tb: ^Cell_Tables, cells: Cells, b: []u8) -> bool #no_bounds_check {
		if cells == .Escaped {
			if tb.probe_count <= 5 {
				return has_special_long_lanes(&tb.probe, b, 5)
			}
			return has_special_long_lanes(&tb.probe, b, 6)
		}
		return has_special_long_lanes(&tb.probe, b, 4)
	}

	// Single-pass 16-byte SIMD check + copy for `put_verbatim_run`'s translate path; returns false if any byte is special.
	// Invariant: `n >= 16` and `dst`/`src` each cover at least `n` non-overlapping bytes.
	@(private = "file")
	copy_no_special_lanes :: #force_inline proc "contextless" (dst, src: [^]u8, n: int, probe: ^[SPECIAL_MAX]Lanes16, $N: int) -> bool #no_bounds_check {
		step :: #force_inline proc "contextless" (dst, src: [^]u8, probe: ^[SPECIAL_MAX]Lanes16, $N: int) -> bool #no_bounds_check {
			v := kernel.load16(src)
			if intrinsics.expect(has_special16(v, probe, N), false) {
				return false
			}
			kernel.store16(dst, v)
			return true
		}
		i := 0
		for ; i + 16 <= n; i += 16 {
			if !step(dst[i:], src[i:], probe, N) {
				return false
			}
		}
		return i == n || step(dst[n - 16:], src[n - 16:], probe, N)
	}
}

// Copies `src[:n]` to `dst[:n]` in one pass if no byte is in `tb.special`; returns false on a special byte (leaving
// caller cursor unchanged). Invariant: `dst` and `src` do not overlap and each holds at least `n` bytes.
@(private = "file")
copy_if_no_special :: #force_inline proc "contextless" (tb: ^Cell_Tables, cells: Cells, dst, src: [^]u8, n: int) -> bool #no_bounds_check {
	when !kernel.NO_SIMD {
		if n >= 16 {
			if cells == .Escaped {
				if tb.probe_count <= 5 {
					return copy_no_special_lanes(dst, src, n, &tb.probe, 5)
				}
				return copy_no_special_lanes(dst, src, n, &tb.probe, 6)
			}
			return copy_no_special_lanes(dst, src, n, &tb.probe, 4)
		}
	}
	for i in 0 ..< n {
		c := src[i]
		if tb.special[c] {
			return false
		}
		dst[i] = c
	}
	return true
}
