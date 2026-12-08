// `simd` is unused when `kernel.NO_SIMD` is true.
#+vet !unused-imports
package engine

import "base:intrinsics"
import "base:runtime"
import "core:simd"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// SIMD-accelerated JSON and DSV string escaping helpers.

@(private = "file")
V16 :: #simd[16]u8

// Outlined cold buffer growth with overflow check and `nil_allocator` guard.
@(private, cold)
buf_grow_slow :: #force_no_inline proc(buf: ^[dynamic]u8, extra: int) -> runtime.Allocator_Error {
	if extra <= 0 {
		return nil
	}
	cur := len(buf^)
	if extra > max(int) - cur {
		return .Out_Of_Memory
	}
	need := cur + extra
	want := max(need, cap(buf^) * 2) if cap(buf^) <= max(int) / 2 else need
	non_zero_reserve(buf, want) or_return
	if cap(buf^) < need || raw_data(buf^) == nil {
		return .Out_Of_Memory
	}
	return nil
}

// Appends `"raw"` with a single capacity check and fast short copy (safe under `nil_allocator`).
@(private)
append_quoted_raw :: #force_inline proc(buf: ^[dynamic]u8, raw: []u8) -> runtime.Allocator_Error #no_bounds_check {
	n := len(raw)
	cur := len(buf^)
	avail := cap(buf^) - cur
	if intrinsics.expect(avail < 2 || n > avail - 2, false) {
		if n > max(int) - 2 {
			return .Out_Of_Memory
		}
		buf_grow_slow(buf, n + 2) or_return
	}
	dst := raw_data(buf^)
	dst[cur] = '"'
	if n > 0 {
		kernel.copy_short(&dst[cur + 1], raw_data(raw), n)
	}
	dst[cur + 1 + n] = '"'
	(^runtime.Raw_Dynamic_Array)(buf).len = cur + n + 2
	return nil
}

@(private)
find_dsv_special :: #force_inline proc "contextless" (b: []u8, delim: u8) -> int #no_bounds_check {
	n := len(b)
	i := 0
	when !kernel.NO_SIMD {
		for ; i + 64 <= n; i += 64 {
			blk := kernel.load(raw_data(b)[i:])
			hit := kernel.either(
				kernel.either(kernel.eq(blk, delim), kernel.eq(blk, '"')),
				kernel.either(kernel.eq(blk, '\n'), kernel.eq(blk, '\r')),
			)
			if m := kernel.pack(hit); m != 0 {
				return i + int(intrinsics.count_trailing_zeros(m))
			}
		}
		for ; i + 16 <= n; i += 16 {
			v := kernel.load16(raw_data(b)[i:])
			hit := simd.lanes_eq(v, V16(delim)) | simd.lanes_eq(v, V16('"')) | simd.lanes_eq(v, V16('\n')) | simd.lanes_eq(v, V16('\r'))
			if kernel.any_lane16(hit) {
				return i + int(kernel.first_lane16(hit))
			}
		}
	}
	for ; i < n; i += 1 {
		c := b[i]
		if c == delim || c == '"' || c == '\n' || c == '\r' {
			return i
		}
	}
	return -1
}

@(private = "file")
find_tsv_special :: #force_inline proc "contextless" (b: []u8) -> int #no_bounds_check {
	n := len(b)
	i := 0
	when !kernel.NO_SIMD {
		for ; i + 64 <= n; i += 64 {
			blk := kernel.load(raw_data(b)[i:])
			hit := kernel.either(
				kernel.either(kernel.eq(blk, '\t'), kernel.eq(blk, '\n')),
				kernel.either(kernel.eq(blk, '\r'), kernel.either(kernel.eq(blk, '\\'), kernel.eq(blk, 0))),
			)
			if m := kernel.pack(hit); m != 0 {
				return i + int(intrinsics.count_trailing_zeros(m))
			}
		}
		for ; i + 16 <= n; i += 16 {
			v := kernel.load16(raw_data(b)[i:])
			hit := simd.lanes_eq(v, V16('\t')) | simd.lanes_eq(v, V16('\n')) | simd.lanes_eq(v, V16('\r')) | simd.lanes_eq(v, V16('\\')) | simd.lanes_eq(v, V16(0))
			if kernel.any_lane16(hit) {
				return i + int(kernel.first_lane16(hit))
			}
		}
	}
	for ; i < n; i += 1 {
		c := b[i]
		if c == '\t' || c == '\n' || c == '\r' || c == '\\' || c == 0 {
			return i
		}
	}
	return -1
}

@(private = "file")
append_csv_quoted :: #force_no_inline proc(buf: ^[dynamic]u8, b: []u8) -> runtime.Allocator_Error #no_bounds_check {
	append(buf, '"') or_return
	pos := 0
	for pos < len(b) {
		rel := kernel.index_byte(b[pos:], '"')
		if rel < 0 {
			append(buf, ..b[pos:]) or_return
			break
		}
		if rel > 0 {
			append(buf, ..b[pos : pos + rel]) or_return
		}
		append(buf, "\"\"") or_return
		pos += rel + 1
	}
	append(buf, '"') or_return
	return nil
}

@(private = "file", cold)
append_dsv_text_cell_slow :: #force_no_inline proc(buf: ^[dynamic]u8, s: string, delim: u8, flags: Dsv_Cell_Flags, node: tape.Node_Index) -> write.Error #no_bounds_check {
	b := transmute([]u8)s
	empty := len(b) == 0 && (.Is_Hdr not_in flags || .Single_Col in flags)
	bom := .At_Start in flags && spell.bom_length(b) > 0
	looks_typed := .Is_Hdr not_in flags && .Infer in flags && len(b) > 0 && (s == "true" || s == "false" || tape.is_json_number(b))
	if delim == '\t' {
		if empty || bom || looks_typed {
			return write.Refused{node = node, why = .No_Spelling}
		}
		append_dsv_escaped(buf, s, delim) or_return
		return nil
	}
	if empty || bom || looks_typed {
		append_csv_quoted(buf, b) or_return
		return nil
	}
	if find_dsv_special(b, delim) < 0 {
		append(buf, ..b) or_return
		return nil
	}
	append_csv_quoted(buf, b) or_return
	return nil
}

@(private)
append_dsv_text_cell :: #force_inline proc(buf: ^[dynamic]u8, s: string, delim: u8, flags: Dsv_Cell_Flags, node: tape.Node_Index) -> write.Error #no_bounds_check {
	b := transmute([]u8)s
	if intrinsics.expect(len(b) == 0 || flags & {.At_Start, .Infer} != {}, false) {
		return append_dsv_text_cell_slow(buf, s, delim, flags, node)
	}
	if delim != '\t' {
		if find_dsv_special(b, delim) < 0 {
			append(buf, ..b) or_return
			return nil
		}
		append_csv_quoted(buf, b) or_return
		return nil
	}
	append_dsv_escaped(buf, s, delim) or_return
	return nil
}

@(private)
append_dsv_escaped :: proc(buf: ^[dynamic]u8, s: string, delim: u8) -> runtime.Allocator_Error #no_bounds_check {
	b := transmute([]u8)s
	if delim == '\t' {
		pos := 0
		for pos < len(b) {
			rel := find_tsv_special(b[pos:])
			if rel < 0 {
				append(buf, ..b[pos:]) or_return
				break
			}
			if rel > 0 {
				append(buf, ..b[pos : pos + rel]) or_return
			}
			pos += rel
			switch b[pos] {
			case '\t': append(buf, "\\t") or_return
			case '\n': append(buf, "\\n") or_return
			case '\r': append(buf, "\\r") or_return
			case '\\': append(buf, "\\\\") or_return
			case 0:    append(buf, "\\0") or_return
			}
			pos += 1
		}
		return nil
	}
	if find_dsv_special(b, delim) < 0 {
		append(buf, ..b) or_return
		return nil
	}
	return append_csv_quoted(buf, b)
}

// Formats a single CSV/TSV text cell into `buf` with identical quoting/escaping to `dsv.Writer`.
append_dsv_cell_text :: proc(buf: ^[dynamic]u8, s: string, delim: u8, is_hdr := false, at_start := false) -> write.Error {
	flags: Dsv_Cell_Flags
	if is_hdr { flags += {.Is_Hdr} }
	if at_start { flags += {.At_Start} }
	return append_dsv_text_cell(buf, s, delim, flags, tape.NO_NODE)
}

@(private = "file")
find_json_escape :: #force_inline proc "contextless" (b: []u8) -> int #no_bounds_check {
	n := len(b)
	i := 0
	when !kernel.NO_SIMD {
		for ; i + 64 <= n; i += 64 {
			blk := kernel.load(raw_data(b)[i:])
			hit := kernel.either(
				kernel.either(kernel.below(blk, 0x20), kernel.eq(blk, 0x7f)),
				kernel.either(kernel.eq(blk, '"'), kernel.eq(blk, '\\')),
			)
			if m := kernel.pack(hit); m != 0 {
				return i + int(intrinsics.count_trailing_zeros(m))
			}
		}
		for ; i + 16 <= n; i += 16 {
			v := kernel.load16(raw_data(b)[i:])
			hit := simd.lanes_lt(v, V16(0x20)) | simd.lanes_eq(v, V16(0x7f)) | simd.lanes_eq(v, V16('"')) | simd.lanes_eq(v, V16('\\'))
			if kernel.any_lane16(hit) {
				return i + int(kernel.first_lane16(hit))
			}
		}
	}
	for ; i < n; i += 1 {
		c := b[i]
		if c < 0x20 || c == '"' || c == '\\' || c == 0x7f {
			return i
		}
	}
	return -1
}

@(private)
append_json_string :: proc(buf: ^[dynamic]u8, s: string) -> runtime.Allocator_Error #no_bounds_check {
	b := transmute([]u8)s
	first := find_json_escape(b)
	if first < 0 {
		return append_quoted_raw(buf, b)
	}
	append(buf, '"') or_return
	pos := 0
	rel := first
	for {
		if rel > 0 {
			append(buf, ..b[pos : pos + rel]) or_return
		}
		pos += rel
		c := b[pos]
		switch c {
		case '"':  append(buf, "\\\"") or_return
		case '\\': append(buf, "\\\\") or_return
		case '\b': append(buf, "\\b") or_return
		case '\f': append(buf, "\\f") or_return
		case '\n': append(buf, "\\n") or_return
		case '\r': append(buf, "\\r") or_return
		case '\t': append(buf, "\\t") or_return
		case:
			hex := "0123456789abcdef"
			append(buf, "\\u00") or_return
			append(buf, hex[c >> 4], hex[c & 15]) or_return
		}
		pos += 1
		if pos >= len(b) {
			break
		}
		rel = find_json_escape(b[pos:])
		if rel < 0 {
			append(buf, ..b[pos:]) or_return
			break
		}
	}
	append(buf, '"') or_return
	return nil
}
