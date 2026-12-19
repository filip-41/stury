package bstury

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Columnar tabular encoder (`STREAM_TABULAR`) for uniform flat tables (CSV, TSV, flat Arrow/Parquet,
// single-sheet XLSX, including 0-row tables with headers).
//
// Performance design:
// - Single sequential row-major scan verifies uniformity, bounds, and profiles all columns simultaneously.
// - L2-tiled row-major encoding (`SAVE_TILE_ROWS = 2048`) processes all columns together per row tile so
//   `doc.nodes` and `doc.src` are streamed from DRAM ONCE instead of `ncols` times.
// - Direct-placed `.Str`/`.Bytes` columns write 1-byte lengths + raw bytes directly via raw `[^]u8` cursors.
// - Monomorphic numeric loops use pre-spelled `fast_json_number_inline` (`spell.number_int` / `fraction`)
//   without re-scanning digits, widening lazily in-place (`i32` -> `i64`/`u64`, `f32` -> `f64`).
// - Supports direct-into-file assembly (`prefix_bytes > 0`) for single-doc uncompressed saves (zero copy).

@(private = "file")
SAVE_TILE_ROWS :: 2048

@(private)
Tabular_Plan :: struct {
	nrows:  u32,
	ncols:  u32,
	stride: u32,
	table:  tape.Table,
	ext:    ^tape.Tabular_Ext,
}

@(private)
Tabular_Output :: struct {
	payload:        []u8, // exact-size allocation (starts with `prefix_bytes` reserved if requested)
	payload_len:    int,  // length of `STREAM_TABULAR` bytes (starting at `prefix_bytes`)
	arena_bytes:    u64,
	count_overflow: u32,
	has_dates:      bool,
	has_templates:  bool,
	allocator:      runtime.Allocator,
}

@(private)
tabular_output_destroy :: proc(t: ^Tabular_Output) {
	if len(t.payload) > 0 {
		delete(t.payload, t.allocator)
	}
	t^ = {}
}

@(private = "file")
Col_Scan :: struct {
	non_nulls:     u32,
	has_null:      bool,
	seen_kind:     tape.Kind,
	all_same_kind: bool,
	first_date:    tape.Date_Kind,
	dates_uniform: bool,
	all_tmpl:      bool,
	any_tmpl:      bool,
	any_decode:    bool,
	max_str_len:   u32,
	total_str:     u64,
}

// Fast structural check for uniform single-root flat table eligibility (including 0-row tables with headers).
@(private)
can_encode_tabular :: proc "contextless" (doc: ^tape.Document) -> (plan: Tabular_Plan, ok: bool) #no_bounds_check {
	tab := doc_tabular_ext(doc)
	if tab == nil || len(tab.tables) != 1 {
		return {}, false
	}
	tbl := tab.tables[0]
	if tbl.node != tape.ROOT || tbl.keys_n == 0 || u64(tbl.keys_lo) + u64(tbl.keys_n) > u64(len(tab.keys)) {
		return {}, false
	}
	n := len(doc.nodes)
	if n < 1 || doc.nodes[0].kind != .Array || int(doc.nodes[0].n) != n {
		return {}, false
	}
	ncols := tbl.keys_n
	if n == 1 {
		return Tabular_Plan {
			nrows  = 0,
			ncols  = ncols,
			stride = ncols + 1,
			table  = tbl,
			ext    = tab,
		}, true
	}
	if tbl.first_row != 1 || tbl.width != ncols {
		return {}, false
	}
	stride := u64(ncols) + 1
	body := u64(n - 1)
	if body % stride != 0 {
		return {}, false
	}
	nrows := body / stride
	if nrows > u64(max(u32)) {
		return {}, false
	}
	rt0 := doc.nodes[1]
	if rt0.kind != .Object || rt0.role != .Value || u64(rt0.n) != stride {
		return {}, false
	}
	return Tabular_Plan {
		nrows  = u32(nrows),
		ncols  = ncols,
		stride = u32(stride),
		table  = tbl,
		ext    = tab,
	}, true
}

// Single row-major pass: verifies every row is flat with valid spans AND profiles all columns simultaneously.
@(private = "file")
scan_all_columns :: proc(doc: ^tape.Document, plan: Tabular_Plan, scans: []Col_Scan) -> bool #no_bounds_check {
	ncols := int(plan.ncols)
	nrows := int(plan.nrows)
	stride := int(plan.stride)
	nodes := doc.nodes
	src_len := u64(len(doc.src))
	unheld := .Held not_in doc.flags
	has_dates := .Dates in doc.flags
	has_tmpls := .Templates in doc.flags

	for c in 0 ..< ncols {
		scans[c] = Col_Scan {
			seen_kind     = .End,
			all_same_kind = true,
			dates_uniform = true,
			all_tmpl      = true,
		}
	}

	for r in 0 ..< nrows {
		row_idx := 1 + r * stride
		rt := nodes[row_idx]
		if intrinsics.expect(rt.kind != .Object || rt.role != .Value || int(rt.n) != stride, false) {
			return false
		}
		row_cells := nodes[row_idx + 1 : row_idx + 1 + ncols]
		for c in 0 ..< ncols {
			t := row_cells[c]
			if intrinsics.expect(t.role != .Value || t.kind >= .Array, false) {
				return false
			}
			sc := &scans[c]
			if t.kind == .Null {
				sc.has_null = true
				continue
			}
			sc.non_nulls += 1
			k := t.kind
			if k == .False || k == .True {
				k = .True
			}
			if sc.seen_kind == .End {
				sc.seen_kind = k
			} else if sc.seen_kind != k {
				sc.all_same_kind = false
			}
			if k == .String || k == .Plain || k == .Bytes {
				if unheld && t.spelling & tape.SPELLING_DECODE == 0 {
					if intrinsics.expect(t.lo > src_len || u64(t.n) > src_len - t.lo, false) {
						return false
					}
				} else {
					sc.any_decode = true
				}
				sc.total_str += u64(t.n)
				if t.n > sc.max_str_len {
					sc.max_str_len = t.n
				}
				if k != .Bytes {
					if intrinsics.expect(has_dates && t.kind == .String, false) {
						dk := tape.Date_Kind(u16(tape.Date_Kind.Datetime) + (t.spelling >> tape.DATE_SHIFT)) if (t.spelling & tape.TEXT_STYLE == tape.STYLE_DATED) else .None
						if sc.non_nulls == 1 {
							sc.first_date = dk
						} else if dk != sc.first_date {
							sc.dates_uniform = false
						}
					}
					if intrinsics.expect(has_tmpls && t.kind == .String, false) {
						if t.spelling & tape.SPELLING_TEMPLATE != 0 {
							sc.any_tmpl = true
						} else {
							sc.all_tmpl = false
						}
					} else {
						sc.all_tmpl = false
					}
				}
			}
		}
	}
	return true
}

// Quick 256-row cardinality probe before allocating `ids[]` for `.Dict_Str`.
@(private = "file")
column_worth_dict :: proc(doc: ^tape.Document, nodes: []tape.Node, nrows, stride, col: int, dict: ^String_Dict, scratch: ^[dynamic]u8) -> bool #no_bounds_check {
	dict_reset(dict, 256)
	seen := 0
	for r in 0 ..< nrows {
		t := nodes[1 + r * stride + 1 + col]
		if t.kind == .Null { continue }
		raw, rok, room := decode_scalar(doc, t, scratch)
		if room || !rok { return false }
		_, ok_d, doom := dict_intern(dict, raw)
		if doom || !ok_d { return false }
		seen += 1
		if seen == 256 {
			return len(dict.spans) * 5 <= seen * 3
		}
	}
	return seen >= 16 && len(dict.spans) * 2 <= seen
}

@(private = "file")
Col_Work :: struct {
	col_flags:  u8,
	enc:        Col_Encoding,
	date_kind:  tape.Date_Kind,
	non_nulls:  u32,
	key_u:      u64,
	key_bytes:  []u8, // copied into `hdr_arena` or slice into `doc.src`
	has_null:   bool,
	null_bm:    []u8,

	// Bool
	vbm:        []u8,
	k:          int,

	// Numeric (`.I32`/`.I64`/`.U64`/`.F32`/`.F64`)
	num_buf:    []u8,
	num_mode:   Col_Encoding, // `.All_Null` before row 0, then `.I32`/`.I64`/`.U64`/`.F32`/`.F64`
	any_neg:    bool,

	// Direct-placed `.Str`/`.Bytes` (unheld, !any_decode, !has_null, max_str_len < 128)
	direct_str: bool,
	lens_raw:   []u8,
	data_raw:   []u8,
	direct_lp:  [^]u8,
	direct_dp:  [^]u8,

	// Dynamic `.Str`/`.Bytes`
	lens_buf:   [dynamic]u8,
	str_bytes:  [dynamic]u8,

	// `.Dict_Str`
	dict:       String_Dict,
	dict_init:  bool,
	ids:        []u32,

	// `.Mixed`
	bin_bytes:  [dynamic]u8,
	num_bytes:  [dynamic]u8,
	ops_bytes:  [dynamic]u8,
	done:       bool, // true if `.Mixed` already encoded all rows via fallback
}

@(private = "file")
col_work_destroy :: proc(w: ^Col_Work, allocator: runtime.Allocator) {
	if len(w.null_bm) > 0  { delete(w.null_bm, allocator) }
	if len(w.vbm) > 0      { delete(w.vbm, allocator) }
	if len(w.num_buf) > 0  { delete(w.num_buf, allocator) }
	if len(w.lens_raw) > 0 { delete(w.lens_raw, allocator) }
	if len(w.data_raw) > 0 { delete(w.data_raw, allocator) }
	delete(w.lens_buf)
	delete(w.str_bytes)
	if w.dict_init { dict_destroy(&w.dict) }
	if len(w.ids) > 0      { delete(w.ids, allocator) }
	delete(w.bin_bytes)
	delete(w.num_bytes)
	delete(w.ops_bytes)
	w^ = {}
}

// Encodes rows `[r0 ..< r1)` of one numeric column; returns `need_mixed = true` if column must switch to `.Mixed`.
@(private = "file")
encode_num_tile :: proc(
	doc: ^tape.Document,
	nodes: []tape.Node,
	stride, col, r0, r1: int,
	is_bin, fast_json_num, strict_num, exact_numbers: bool,
	w: ^Col_Work,
) -> (need_mixed: bool) #no_bounds_check {
	p_base := raw_data(w.num_buf)
	src := doc.src
	k := w.k
	r := r0

	// Fast monomorphic loops for the two dominant typed-table cases (`.I32` and `.F64`) with pre-spelled JSON/DSV numbers.
	if intrinsics.expect(fast_json_num && !w.has_null && !exact_numbers, true) {
		if w.num_mode == .I32 {
			np := raw_data(nodes)[1 + r * stride + 1 + col:]
			for r < r1 {
				t := np[0]
				if intrinsics.expect(t.spelling & (tape.NUMBER_KIND | ~u16(0x1FF)) != 0, false) {
					break
				}
				int_digits, _ := tape.number_digits(t.spelling)
				num, ok := spell.number_int(src, t.lo, t.lo + u64(t.n), int_digits)
				if intrinsics.expect(!ok || num.kind != .Int, false) {
					break
				}
				v := i64(num.bits)
				if intrinsics.expect(v < i64(min(i32)) || v > i64(max(i32)), false) {
					break
				}
				if v < 0 { w.any_neg = true }
				intrinsics.unaligned_store((^i32le)(p_base[k * 4:]), i32le(i32(v)))
				k += 1
				r += 1
				np = np[stride:]
			}
			if r == r1 {
				w.k = k
				return false
			}
		} else if w.num_mode == .F64 {
			np := raw_data(nodes)[1 + r * stride + 1 + col:]
			for r < r1 {
				t := np[0]
				if intrinsics.expect(t.spelling & tape.NUMBER_KIND != 0 || t.n >= 19, false) {
					break
				}
				sp_hi := t.spelling & ~u16(0x1FF)
				if intrinsics.expect(sp_hi == 0, false) {
					break // integer in float column -> switch to Mixed
				}
				int_digits, frac_digits := tape.number_digits(t.spelling)
				num: spell.Number
				if intrinsics.expect(t.spelling & tape.NUMBER_EXP == 0, true) {
					num = spell.number_fraction(src, t.lo, t.lo + u64(t.n), int_digits, frac_digits)
				} else {
					num = spell.number_exponent(src, t.lo, t.lo + u64(t.n), int_digits, frac_digits)
				}
				if intrinsics.expect(num.kind != .Float, false) {
					break
				}
				intrinsics.unaligned_store((^u64le)(p_base[k * 8:]), u64le(num.bits))
				k += 1
				r += 1
				np = np[stride:]
			}
			if r == r1 {
				w.k = k
				return false
			}
		}
	}

	// General numeric tile path (handles nulls, first-row mode selection, lazy 4B->8B widening, and fallback detection).
	mode := w.num_mode
	any_neg := w.any_neg
	nbm := raw_data(w.null_bm) if w.has_null else nil
	for ; r < r1; r += 1 {
		idx := tape.Node_Index(1 + r * stride + 1 + col)
		t := nodes[idx]
		if t.kind == .Null { continue }
		if nbm != nil {
			nbm[r >> 3] |= u8(1) << u32(r & 7)
		}
		if exact_numbers && (!is_bin || t.spelling & tape.BINARY_NUM_TEXT != 0) {
			return true
		}
		num: spell.Number
		nok: bool
		if intrinsics.expect(fast_json_num, true) {
			num, nok = fast_json_number_inline(doc, src, t)
		} else if strict_num {
			num, nok = strict_number_inline(src, t)
		} else {
			num, nok = doc_node_number(doc, idx)
		}
		if intrinsics.expect(!nok || num.kind == .Wide, false) {
			return true
		}

		switch num.kind {
		case .Int:
			v := i64(num.bits)
			if v < 0 { any_neg = true }
			if mode == .All_Null {
				mode = .I32 if (v >= i64(min(i32)) && v <= i64(max(i32))) else .I64
			}
			switch mode {
			case .I32:
				if v >= i64(min(i32)) && v <= i64(max(i32)) {
					intrinsics.unaligned_store((^i32le)(p_base[k * 4:]), i32le(i32(v)))
				} else {
					for j := k - 1; j >= 0; j -= 1 {
						old := i64(intrinsics.unaligned_load((^i32le)(p_base[j * 4:])))
						intrinsics.unaligned_store((^i64le)(p_base[j * 8:]), i64le(old))
					}
					mode = .I64
					intrinsics.unaligned_store((^i64le)(p_base[k * 8:]), i64le(v))
				}
			case .I64:
				intrinsics.unaligned_store((^i64le)(p_base[k * 8:]), i64le(v))
			case .U64:
				if v < 0 { return true }
				intrinsics.unaligned_store((^u64le)(p_base[k * 8:]), u64le(u64(v)))
			case .F32, .F64, .All_Null, .Bool, .Dict_Str, .Str, .Bytes, .Mixed:
				return true
			}
		case .Uint:
			if any_neg { return true }
			if mode == .All_Null {
				mode = .U64
			}
			switch mode {
			case .U64:
				intrinsics.unaligned_store((^u64le)(p_base[k * 8:]), u64le(num.bits))
			case .I32:
				for j := k - 1; j >= 0; j -= 1 {
					old := i64(intrinsics.unaligned_load((^i32le)(p_base[j * 4:])))
					if old < 0 { return true }
					intrinsics.unaligned_store((^u64le)(p_base[j * 8:]), u64le(u64(old)))
				}
				mode = .U64
				intrinsics.unaligned_store((^u64le)(p_base[k * 8:]), u64le(num.bits))
			case .I64:
				for j in 0 ..< k {
					if intrinsics.unaligned_load((^i64le)(p_base[j * 8:])) < 0 { return true }
				}
				mode = .U64
				intrinsics.unaligned_store((^u64le)(p_base[k * 8:]), u64le(num.bits))
			case .F32, .F64, .All_Null, .Bool, .Dict_Str, .Str, .Bytes, .Mixed:
				return true
			}
		case .Float:
			if intrinsics.expect((is_bin && (t.spelling & tape.BINARY_NUM_TEXT != 0 || t.n >= 9)) || (!is_bin && t.n >= 19), false) {
				if is_bin && t.spelling & tape.BINARY_NUM_TEXT == 0 {
					return true
				}
				raw := tape.span_bytes(doc, t.lo, t.n)
				if (is_bin || needs_exact_decimal(raw)) && tape.is_json_number(raw) {
					return true
				}
			}
			f := transmute(f64)num.bits
			if mode == .All_Null {
				f32v := f32(f)
				mode = .F32 if (transmute(u64)f64(f32v) == num.bits) else .F64
			}
			switch mode {
			case .F32:
				f32v := f32(f)
				if transmute(u64)f64(f32v) == num.bits {
					intrinsics.unaligned_store((^f32le)(p_base[k * 4:]), f32le(f32v))
				} else {
					for j := k - 1; j >= 0; j -= 1 {
						old := f64(intrinsics.unaligned_load((^f32le)(p_base[j * 4:])))
						intrinsics.unaligned_store((^f64le)(p_base[j * 8:]), f64le(old))
					}
					mode = .F64
					intrinsics.unaligned_store((^u64le)(p_base[k * 8:]), u64le(num.bits))
				}
			case .F64:
				intrinsics.unaligned_store((^u64le)(p_base[k * 8:]), u64le(num.bits))
			case .I32, .I64, .U64, .All_Null, .Bool, .Dict_Str, .Str, .Bytes, .Mixed:
				return true
			}
		case .Wide:
			return true
		}
		k += 1
	}
	w.k = k
	w.num_mode = mode
	w.any_neg = any_neg
	return false
}

// Encodes all rows `[0 ..< nrows)` of one `.Mixed` column (cold path, handles arbitrary heterogeneous cells).
@(private = "file", cold)
encode_mixed_column_all :: #force_no_inline proc(
	doc: ^tape.Document,
	nodes: []tape.Node,
	nrows, stride, col: int,
	is_bin, fast_json_num, strict_num, exact_numbers: bool,
	w: ^Col_Work,
	scratch: ^[dynamic]u8,
	out_has_dates, out_has_templates: ^bool,
	allocator: runtime.Allocator,
) -> Error #no_bounds_check {
	w.enc = .Mixed
	w.done = true
	if len(w.num_buf) > 0 {
		delete(w.num_buf, allocator)
		w.num_buf = nil
	}
	w.str_bytes.allocator = allocator
	w.bin_bytes.allocator = allocator
	w.num_bytes.allocator = allocator
	w.ops_bytes.allocator = allocator
	clear(&w.str_bytes)
	clear(&w.bin_bytes)
	clear(&w.num_bytes)
	clear(&w.ops_bytes)
	if w.has_null && len(w.null_bm) > 0 {
		runtime.mem_zero(raw_data(w.null_bm), len(w.null_bm))
	}
	nbm := raw_data(w.null_bm) if w.has_null else nil
	has_dates_doc := .Dates in doc.flags
	has_tmpls_doc := .Templates in doc.flags

	for r in 0 ..< nrows {
		idx := tape.Node_Index(1 + r * stride + 1 + col)
		t := nodes[idx]
		if t.kind == .Null { continue }
		if nbm != nil {
			nbm[r >> 3] |= u8(1) << u32(r & 7)
		}
		#partial switch t.kind {
		case .False:
			if !append_byte(&w.ops_bytes, OP_VAL_FALSE) { return ierr(.Out_Of_Memory, "mixed") }
		case .True:
			if !append_byte(&w.ops_bytes, OP_VAL_TRUE) { return ierr(.Out_Of_Memory, "mixed") }
		case .Number:
			ok_n, oom_n := encode_number_token(doc, idx, t, is_bin, fast_json_num, strict_num, exact_numbers, &w.num_bytes, &w.str_bytes, &w.ops_bytes, scratch)
			if oom_n { return ierr(.Out_Of_Memory, "mixed num") }
			if !ok_n { return ierr(.Bad_Data, "mixed num") }
		case .Bytes:
			raw, rok, room := decode_scalar(doc, t, scratch)
			if room { return ierr(.Out_Of_Memory, "mixed bytes") }
			if !rok { return ierr(.Bad_Data, "mixed bytes") }
			if !append_byte(&w.ops_bytes, OP_VAL_BYTES) || !append_uvarint(&w.ops_bytes, u64(len(raw))) || !append_slice(&w.bin_bytes, raw) {
				return ierr(.Out_Of_Memory, "mixed bytes")
			}
		case .String, .Plain:
			raw, rok, room := decode_scalar(doc, t, scratch)
			if room { return ierr(.Out_Of_Memory, "mixed str") }
			if !rok { return ierr(.Bad_Data, "mixed str") }
			if t.kind == .String && has_dates_doc && t.spelling & tape.TEXT_STYLE == tape.STYLE_DATED {
				dk := u8(t.spelling >> tape.DATE_SHIFT)
				out_has_dates^ = true
				if !append_byte(&w.ops_bytes, OP_VAL_DATE_LO + dk) || !append_uvarint(&w.ops_bytes, u64(len(raw))) || !append_slice(&w.str_bytes, raw) {
					return ierr(.Out_Of_Memory, "mixed date")
				}
			} else if t.kind == .String && has_tmpls_doc && t.spelling & tape.SPELLING_TEMPLATE != 0 {
				out_has_templates^ = true
				if !append_byte(&w.ops_bytes, OP_VAL_STR_TMPL) || !append_uvarint(&w.ops_bytes, u64(len(raw))) || !append_slice(&w.str_bytes, raw) {
					return ierr(.Out_Of_Memory, "mixed tmpl")
				}
			} else if t.kind == .Plain {
				if !append_byte(&w.ops_bytes, OP_VAL_PLAIN_VAR) || !append_uvarint(&w.ops_bytes, u64(len(raw))) || !append_slice(&w.str_bytes, raw) {
					return ierr(.Out_Of_Memory, "mixed plain")
				}
			} else if len(raw) == 0 {
				if !append_byte(&w.ops_bytes, OP_VAL_STR_EMPTY) { return ierr(.Out_Of_Memory, "mixed empty") }
			} else if len(raw) <= 32 {
				if !append_byte(&w.ops_bytes, OP_VAL_STR_LEN_LO + u8(len(raw) - 1)) || !append_slice(&w.str_bytes, raw) {
					return ierr(.Out_Of_Memory, "mixed str")
				}
			} else {
				if !append_byte(&w.ops_bytes, OP_VAL_STR_VAR) || !append_uvarint(&w.ops_bytes, u64(len(raw))) || !append_slice(&w.str_bytes, raw) {
					return ierr(.Out_Of_Memory, "mixed str")
				}
			}
		case:
			return ierr(.Bad_Data, "mixed kind")
		}
	}
	return {}
}

// Converts an in-progress `.Dict_Str` column back to `.Str` without re-reading rows `0..<r`.
@(private = "file", cold)
dict_col_fallback_to_str :: #force_no_inline proc(w: ^Col_Work, est_bytes: u64, allocator: runtime.Allocator) -> Error #no_bounds_check {
	w.lens_buf.allocator = allocator
	w.str_bytes.allocator = allocator
	_ = non_zero_reserve(&w.lens_buf, max(len(w.ids), 64))
	_ = non_zero_reserve(&w.str_bytes, max(int(est_bytes), 64))
	for j in 0 ..< w.k {
		sp := w.dict.spans[w.ids[j]]
		raw := w.dict.bytes[sp.lo:][:sp.n]
		if !append_uvarint(&w.lens_buf, u64(len(raw))) || !append_slice(&w.str_bytes, raw) {
			return ierr(.Out_Of_Memory, "dict fallback str")
		}
	}
	dict_destroy(&w.dict)
	w.dict_init = false
	delete(w.ids, allocator)
	w.ids = nil
	w.enc = .Str
	return {}
}

@(private = "file")
uvarint_len :: #force_inline proc "contextless" (v: u64) -> int {
	x := v
	n := 1
	for x >= 0x80 {
		x >>= 7
		n += 1
	}
	return n
}

// Encodes a uniform flat table into `STREAM_TABULAR`. If `prefix_bytes > 0`, allocates `out.payload`
// with `prefix_bytes` leading bytes + exact 8-byte padded tail (`pad8(prefix_bytes + payload_len)`)
// so single-doc uncompressed `save_document` can patch headers directly into `out.payload` with zero copy!
@(private)
encode_tabular_document :: proc(
	doc: ^tape.Document,
	plan: Tabular_Plan,
	opts: Save_Options,
	allocator: runtime.Allocator,
	prefix_bytes := 0,
) -> (out: Tabular_Output, not_tabular: bool, err: Error) #no_bounds_check {
	nrows := int(plan.nrows)
	ncols := int(plan.ncols)
	stride := int(plan.stride)
	nodes := doc.nodes
	ext := plan.ext
	hdr_keys := ext.keys[plan.table.keys_lo:][:plan.table.keys_n]

	// 1. Single sequential row-major scan: verifies uniformity, span bounds, and profiles all columns.
	scans, scerr := make([]Col_Scan, ncols, allocator)
	if scerr != nil {
		return {}, false, ierr(.Out_Of_Memory, "col scans")
	}
	defer delete(scans, allocator)
	if nrows > 0 && !scan_all_columns(doc, plan, scans) {
		return {}, true, {}
	}

	out.allocator = allocator
	if plan.nrows >= u32(tape.MAX_CHILDREN) {
		out.count_overflow += 1
	}
	if plan.ncols >= u32(tape.MAX_CHILDREN) {
		out.count_overflow += plan.nrows
	}

	works, werr := make([]Col_Work, ncols, allocator)
	if werr != nil {
		return {}, false, ierr(.Out_Of_Memory, "col works")
	}
	defer {
		for &w in works { col_work_destroy(&w, allocator) }
		delete(works, allocator)
	}

	scratch := make([dynamic]u8, 0, 256, allocator)
	hdr_arena := make([dynamic]u8, 0, max(ncols * 16, 64), allocator)
	probe_dict: String_Dict
	probe_dict_ready := false
	defer {
		delete(scratch)
		delete(hdr_arena)
		if probe_dict_ready { dict_destroy(&probe_dict) }
	}

	is_bin := doc.format != nil && .Binary in doc.format.caps
	fast_json_num := tape.has_fast_text_numbers(doc)
	strict_num := .Held not_in doc.flags && doc.format != nil && doc.format.number == tape.number_strict
	unheld := .Held not_in doc.flags

	// 2. Initialize per-column encoding plans & buffers (header keys decoded once).
	key_spans, kserr := make([][2]int, ncols, allocator)
	if kserr != nil {
		return {}, false, ierr(.Out_Of_Memory, "col key spans")
	}
	defer delete(key_spans, allocator)

	for c in 0 ..< ncols {
		sc := scans[c]
		kt := hdr_keys[c]
		w := &works[c]
		w.non_nulls = sc.non_nulls
		w.has_null = sc.has_null
		w.col_flags = COL_FLAG_HAS_NULLS if sc.has_null else u8(0)
		w.enc = .All_Null

		if sc.non_nulls > 0 {
			if !sc.all_same_kind {
				w.enc = .Mixed
			} else {
				#partial switch sc.seen_kind {
				case .True:
					w.enc = .Bool
				case .Number:
					w.enc = .Mixed if (opts.exact_numbers && !is_bin) else .I32
				case .Bytes:
					w.enc = .Bytes
				case .String, .Plain:
					if !sc.dates_uniform || (sc.any_tmpl && !sc.all_tmpl) {
						w.enc = .Mixed
					} else {
						if sc.seen_kind == .Plain { w.col_flags |= COL_FLAG_PLAIN }
						if sc.all_tmpl && sc.any_tmpl {
							w.col_flags |= COL_FLAG_TEMPLATE
							out.has_templates = true
						}
						if sc.first_date != .None {
							w.date_kind = sc.first_date
							out.has_dates = true
						}
						avg := sc.total_str / u64(sc.non_nulls)
						if sc.non_nulls >= 16 && avg <= 64 {
							if !probe_dict_ready {
								if !dict_init(&probe_dict, 256, 512, allocator) {
									return {}, false, ierr(.Out_Of_Memory, "probe dict")
								}
								probe_dict_ready = true
							}
							w.enc = .Dict_Str if column_worth_dict(doc, nodes, nrows, stride, c, &probe_dict, &scratch) else .Str
						} else {
							w.enc = .Str
						}
					}
				case:
					w.enc = .Mixed
				}
			}
		}

		if kt.spelling & tape.SPELLING_PLACED != 0 {
			w.col_flags |= COL_FLAG_PLACED
			w.key_u = kt.lo
		} else {
			kb, kok, koom := decode_scalar(doc, kt, &scratch)
			if koom { return {}, false, ierr(.Out_Of_Memory, "col key") }
			if !kok { return {}, false, ierr(.Bad_Data, "col key") }
			start := len(hdr_arena)
			if !append_slice(&hdr_arena, kb) { return {}, false, ierr(.Out_Of_Memory, "col key arena") }
			key_spans[c] = {start, len(kb)}
			w.key_u = u64(len(kb))
		}

		if sc.has_null && w.enc != .All_Null {
			bm_len := (nrows + 7) / 8
			bm, berr := make([]u8, bm_len, allocator)
			if berr != nil { return {}, false, ierr(.Out_Of_Memory, "col null bm") }
			w.null_bm = bm
		}

		#partial switch w.enc {
		case .Bool:
			vbm, verr := make([]u8, (int(sc.non_nulls) + 7) / 8, allocator)
			if verr != nil { return {}, false, ierr(.Out_Of_Memory, "col bool") }
			w.vbm = vbm
		case .I32:
			nb, nerr := tape.alloc_exact(int(sc.non_nulls) * 8, 8, allocator)
			if nerr != nil { return {}, false, ierr(.Out_Of_Memory, "col num") }
			w.num_buf = nb
			w.num_mode = .All_Null
		case .Dict_Str:
			max_card := u32(min(max(int(sc.non_nulls) / 2, 16), 65535))
			if !dict_init(&w.dict, max_card, 512, allocator) {
				return {}, false, ierr(.Out_Of_Memory, "col dict")
			}
			w.dict_init = true
			raw_ids, ierr_a := tape.alloc_exact(int(sc.non_nulls) * size_of(u32), align_of(u32), allocator)
			if ierr_a != nil { return {}, false, ierr(.Out_Of_Memory, "col dict ids") }
			w.ids = ([^]u32)(raw_data(raw_ids))[:int(sc.non_nulls)]
		case .Str, .Bytes:
			if unheld && !sc.any_decode && !sc.has_null && sc.max_str_len < 128 && sc.total_str <= u64(max(int)) {
				w.direct_str = true
				lr, lerr := tape.alloc_exact(nrows, 8, allocator)
				if lerr != nil { return {}, false, ierr(.Out_Of_Memory, "col direct lens") }
				w.lens_raw = lr
				w.direct_lp = raw_data(lr)
				if sc.total_str > 0 {
					dr, derr := tape.alloc_exact(int(sc.total_str), 8, allocator)
					if derr != nil { return {}, false, ierr(.Out_Of_Memory, "col direct data") }
					w.data_raw = dr
					w.direct_dp = raw_data(dr)
				}
			} else {
				w.lens_buf.allocator = allocator
				w.str_bytes.allocator = allocator
				_ = non_zero_reserve(&w.lens_buf, max(int(sc.non_nulls), 64))
				_ = non_zero_reserve(&w.str_bytes, max(int(sc.total_str), 64))
			}
		case .Mixed:
			merr := encode_mixed_column_all(doc, nodes, nrows, stride, c, is_bin, fast_json_num, strict_num, opts.exact_numbers, w, &scratch, &out.has_dates, &out.has_templates, allocator)
			if merr.kind != .None { return {}, false, merr }
		}
	}

	// 3. L2-tiled row-major encoding pass: streams `doc.nodes` and `doc.src` from DRAM ONCE across all columns!
	src_p := raw_data(doc.src)
	for r0 := 0; r0 < nrows; r0 += SAVE_TILE_ROWS {
		r1 := min(r0 + SAVE_TILE_ROWS, nrows)
		for c in 0 ..< ncols {
			w := &works[c]
			if w.done || w.enc == .All_Null { continue }

			#partial switch w.enc {
			case .I32:
				if encode_num_tile(doc, nodes, stride, c, r0, r1, is_bin, fast_json_num, strict_num, opts.exact_numbers, w) {
					merr := encode_mixed_column_all(doc, nodes, nrows, stride, c, is_bin, fast_json_num, strict_num, opts.exact_numbers, w, &scratch, &out.has_dates, &out.has_templates, allocator)
					if merr.kind != .None { return {}, false, merr }
				}

			case .Bool:
				vbm := raw_data(w.vbm)
				k := w.k
				if !w.has_null {
					np := raw_data(nodes)[1 + r0 * stride + 1 + c:]
					for _ in r0 ..< r1 {
						if np[0].kind == .True {
							vbm[k >> 3] |= u8(1) << u32(k & 7)
						}
						k += 1
						np = np[stride:]
					}
				} else {
					nbm := raw_data(w.null_bm)
					for r in r0 ..< r1 {
						t := nodes[1 + r * stride + 1 + c]
						if t.kind == .Null { continue }
						nbm[r >> 3] |= u8(1) << u32(r & 7)
						if t.kind == .True {
							vbm[k >> 3] |= u8(1) << u32(k & 7)
						}
						k += 1
					}
				}
				w.k = k

			case .Str, .Bytes:
				if intrinsics.expect(w.direct_str, true) {
					lp := w.direct_lp
					dp := w.direct_dp
					np := raw_data(nodes)[1 + r0 * stride + 1 + c:]
					for _ in r0 ..< r1 {
						t := np[0]
						np = np[stride:]
						n := int(t.n)
						lp[0] = u8(n)
						lp = lp[1:]
						if n > 0 {
							if intrinsics.expect(n <= 96, true) {
								copy_short(dp, src_p[t.lo:], n)
							} else {
								intrinsics.mem_copy_non_overlapping(dp, src_p[t.lo:], n)
							}
							dp = dp[n:]
						}
					}
					w.direct_lp = lp
					w.direct_dp = dp
				} else {
					nbm := raw_data(w.null_bm) if w.has_null else nil
					for r in r0 ..< r1 {
						t := nodes[1 + r * stride + 1 + c]
						if t.kind == .Null { continue }
						if nbm != nil { nbm[r >> 3] |= u8(1) << u32(r & 7) }
						raw, rok, room := decode_scalar(doc, t, &scratch)
						if room { return {}, false, ierr(.Out_Of_Memory, "col str") }
						if !rok { return {}, false, ierr(.Bad_Data, "col str") }
						if !append_uvarint(&w.lens_buf, u64(len(raw))) || !append_slice(&w.str_bytes, raw) {
							return {}, false, ierr(.Out_Of_Memory, "col str")
						}
					}
				}

			case .Dict_Str:
				nbm := raw_data(w.null_bm) if w.has_null else nil
				for r in r0 ..< r1 {
					t := nodes[1 + r * stride + 1 + c]
					if t.kind == .Null { continue }
					if nbm != nil { nbm[r >> 3] |= u8(1) << u32(r & 7) }
					raw, rok, room := decode_scalar(doc, t, &scratch)
					if room { return {}, false, ierr(.Out_Of_Memory, "col dict str") }
					if !rok { return {}, false, ierr(.Bad_Data, "col dict str") }
					id, ok_d, doom := dict_intern(&w.dict, raw)
					if doom { return {}, false, ierr(.Out_Of_Memory, "col dict") }
					if !ok_d || (w.k == 4095 && len(w.dict.spans) * 4 > 4096 * 3) {
						ferr := dict_col_fallback_to_str(w, scans[c].total_str, allocator)
						if ferr.kind != .None { return {}, false, ferr }
						// Finish current row + rest of this tile in `.Str` mode.
						if !append_uvarint(&w.lens_buf, u64(len(raw))) || !append_slice(&w.str_bytes, raw) {
							return {}, false, ierr(.Out_Of_Memory, "col str")
						}
						for r2 in r + 1 ..< r1 {
							t2 := nodes[1 + r2 * stride + 1 + c]
							if t2.kind == .Null { continue }
							if nbm != nil { nbm[r2 >> 3] |= u8(1) << u32(r2 & 7) }
							raw2, rok2, room2 := decode_scalar(doc, t2, &scratch)
							if room2 { return {}, false, ierr(.Out_Of_Memory, "col str") }
							if !rok2 { return {}, false, ierr(.Bad_Data, "col str") }
							if !append_uvarint(&w.lens_buf, u64(len(raw2))) || !append_slice(&w.str_bytes, raw2) {
								return {}, false, ierr(.Out_Of_Memory, "col str")
							}
						}
						break
					}
					w.ids[w.k] = id
					w.k += 1
				}
			}
		}
	}

	// 4. Compute exact `STREAM_TABULAR` byte size & `arena_bytes`, then assemble directly into one allocation!
	total_tab := u64(12)
	arena := u64(0)
	for c in 0 ..< ncols {
		w := &works[c]
		if w.enc == .I32 {
			w.enc = w.num_mode
		}
		if w.col_flags & COL_FLAG_PLACED == 0 {
			w.key_bytes = hdr_arena[key_spans[c][0] : key_spans[c][0] + key_spans[c][1]]
			arena += u64(len(w.key_bytes))
		}
		hdr_sz := u64(4 + uvarint_len(w.key_u) + len(w.key_bytes) + 4 + 8)
		body_sz := u64(len(w.null_bm))
		switch w.enc {
		case .All_Null:
		case .Bool:
			body_sz += u64(len(w.vbm))
		case .I32, .F32:
			nb := u64(w.non_nulls) * 4
			body_sz += nb
			arena = pad8(arena) + nb
		case .I64, .U64, .F64:
			nb := u64(w.non_nulls) * 8
			body_sz += nb
			arena = pad8(arena) + nb
		case .Dict_Str:
			dcount := len(w.dict.spans)
			idx_w := u64(1) if dcount <= 256 else (u64(2) if dcount <= 65536 else u64(4))
			dlens := u64(0)
			for sp in w.dict.spans { dlens += u64(uvarint_len(u64(sp.n))) }
			body_sz += 9 + dlens + u64(len(w.dict.bytes)) + u64(len(w.ids)) * idx_w
			arena += u64(len(w.dict.bytes))
		case .Str, .Bytes:
			if w.direct_str {
				body_sz += 8 + u64(len(w.lens_raw)) + u64(len(w.data_raw))
				arena += u64(len(w.data_raw))
			} else {
				body_sz += 8 + u64(len(w.lens_buf)) + u64(len(w.str_bytes))
				arena += u64(len(w.str_bytes))
			}
		case .Mixed:
			body_sz += 32 + u64(len(w.str_bytes)) + u64(len(w.bin_bytes)) + u64(len(w.num_bytes)) + u64(len(w.ops_bytes))
			arena += u64(len(w.str_bytes)) + u64(len(w.bin_bytes))
			arena = pad8(arena) + u64(len(w.num_bytes))
		}
		total_tab += hdr_sz + body_sz
	}

	alloc_size := pad8(u64(prefix_bytes) + total_tab) if prefix_bytes > 0 else total_tab
	if alloc_size > u64(max(int)) {
		return {}, false, ierr(.Limit, "tabular payload exceeds int")
	}
	buf, berr := tape.alloc_exact(int(alloc_size), 8, allocator)
	if berr != nil {
		return {}, false, ierr(.Out_Of_Memory, "tabular payload")
	}

	// Write stream header + all columns sequentially into `buf[prefix_bytes:]`.
	pos := prefix_bytes
	dsv_flags := u8(0)
	if ext.options.no_header { dsv_flags |= 1 << 0 }
	if ext.options.infer     { dsv_flags |= 1 << 1 }
	if ext.options.crlf      { dsv_flags |= 1 << 2 }
	put_u32(buf, pos + 0, plan.nrows)
	put_u32(buf, pos + 4, plan.ncols)
	buf[pos + 8] = u8(ext.dups)
	buf[pos + 9] = ext.options.delimiter
	buf[pos + 10] = ext.options.comment
	buf[pos + 11] = dsv_flags
	pos += 12

	write_uvarint_at :: #force_inline proc "contextless" (dst: []u8, p: ^int, val: u64) #no_bounds_check {
		v := val
		i := p^
		for v >= 0x80 {
			dst[i] = u8(v) | 0x80
			v >>= 7
			i += 1
		}
		dst[i] = u8(v)
		p^ = i + 1
	}

	for c in 0 ..< ncols {
		w := &works[c]
		buf[pos + 0] = w.col_flags
		buf[pos + 1] = u8(w.enc)
		buf[pos + 2] = u8(w.date_kind)
		buf[pos + 3] = 0
		pos += 4
		write_uvarint_at(buf, &pos, w.key_u)
		if len(w.key_bytes) > 0 {
			copy(buf[pos:], w.key_bytes)
			pos += len(w.key_bytes)
		}
		put_u32(buf, pos, w.non_nulls)
		pos += 4
		len_patch := pos
		pos += 8
		body_start := pos

		if len(w.null_bm) > 0 {
			copy(buf[pos:], w.null_bm)
			pos += len(w.null_bm)
		}
		switch w.enc {
		case .All_Null:
		case .Bool:
			if len(w.vbm) > 0 {
				copy(buf[pos:], w.vbm)
				pos += len(w.vbm)
			}
		case .I32, .F32:
			nb := int(w.non_nulls) * 4
			if nb > 0 {
				copy(buf[pos:], w.num_buf[:nb])
				pos += nb
			}
		case .I64, .U64, .F64:
			nb := int(w.non_nulls) * 8
			if nb > 0 {
				copy(buf[pos:], w.num_buf[:nb])
				pos += nb
			}
		case .Dict_Str:
			dcount := u32(len(w.dict.spans))
			idx_w := u8(1) if dcount <= 256 else (u8(2) if dcount <= 65536 else u8(4))
			buf[pos] = idx_w
			put_u32(buf, pos + 1, dcount)
			put_u32(buf, pos + 5, u32(len(w.dict.bytes)))
			pos += 9
			for sp in w.dict.spans {
				write_uvarint_at(buf, &pos, u64(sp.n))
			}
			if len(w.dict.bytes) > 0 {
				copy(buf[pos:], w.dict.bytes[:])
				pos += len(w.dict.bytes)
			}
			p := raw_data(buf)[pos:]
			switch idx_w {
			case 1:
				for id, j in w.ids { p[j] = u8(id) }
				pos += len(w.ids)
			case 2:
				for id, j in w.ids { intrinsics.unaligned_store((^u16le)(p[j * 2:]), u16le(u16(id))) }
				pos += len(w.ids) * 2
			case 4:
				for id, j in w.ids { intrinsics.unaligned_store((^u32le)(p[j * 4:]), u32le(id)) }
				pos += len(w.ids) * 4
			}
		case .Str, .Bytes:
			if w.direct_str {
				put_u64(buf, pos, u64(len(w.data_raw)))
				pos += 8
				if len(w.lens_raw) > 0 {
					copy(buf[pos:], w.lens_raw)
					pos += len(w.lens_raw)
				}
				if len(w.data_raw) > 0 {
					copy(buf[pos:], w.data_raw)
					pos += len(w.data_raw)
				}
			} else {
				put_u64(buf, pos, u64(len(w.str_bytes)))
				pos += 8
				if len(w.lens_buf) > 0 {
					copy(buf[pos:], w.lens_buf[:])
					pos += len(w.lens_buf)
				}
				if len(w.str_bytes) > 0 {
					copy(buf[pos:], w.str_bytes[:])
					pos += len(w.str_bytes)
				}
			}
		case .Mixed:
			put_u64(buf, pos + 0, u64(len(w.str_bytes)))
			put_u64(buf, pos + 8, u64(len(w.bin_bytes)))
			put_u64(buf, pos + 16, u64(len(w.num_bytes)))
			put_u64(buf, pos + 24, u64(len(w.ops_bytes)))
			pos += 32
			if len(w.str_bytes) > 0 { copy(buf[pos:], w.str_bytes[:]); pos += len(w.str_bytes) }
			if len(w.bin_bytes) > 0 { copy(buf[pos:], w.bin_bytes[:]); pos += len(w.bin_bytes) }
			if len(w.num_bytes) > 0 { copy(buf[pos:], w.num_bytes[:]); pos += len(w.num_bytes) }
			if len(w.ops_bytes) > 0 { copy(buf[pos:], w.ops_bytes[:]); pos += len(w.ops_bytes) }
		}
		put_u64(buf, len_patch, u64(pos - body_start))
	}

	if prefix_bytes > 0 && int(alloc_size) > pos {
		runtime.mem_zero(raw_data(buf)[pos:], int(alloc_size) - pos)
	}

	out.payload = buf
	out.payload_len = pos - prefix_bytes
	out.arena_bytes = pad8(arena)
	return out, false, {}
}
