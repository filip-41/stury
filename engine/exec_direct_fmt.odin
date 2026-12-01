// `simd` is unused when `kernel.NO_SIMD` is true.
#+vet !unused-imports
package engine

import "base:intrinsics"
import "base:runtime"
import "core:encoding/base64"
import "core:simd"
import "stury:json"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Leaf value serialization and SIMD-accelerated JSON/DSV escaping for `exec_direct.odin`.

@(private = "file")
is_toml_format_id :: #force_inline proc "contextless" (id: tape.Format_Id) -> bool {
	return id == tape.FORMAT_ID_TOML || id == tape.FORMAT_ID_TOML + 1
}

// Appends `"raw"` with a single capacity check and copy.
@(private)
append_quoted_raw :: #force_inline proc(buf: ^[dynamic]u8, raw: []u8) -> runtime.Allocator_Error #no_bounds_check {
	n := len(raw)
	cur := len(buf^)
	need := cur + n + 2
	if need > cap(buf^) {
		reserve(buf, max(need, cap(buf^) * 2)) or_return
	}
	dst := raw_data(buf^)
	dst[cur] = '"'
	if n > 0 {
		intrinsics.mem_copy_non_overlapping(&dst[cur + 1], raw_data(raw), n)
	}
	dst[cur + 1 + n] = '"'
	(^runtime.Raw_Dynamic_Array)(buf).len = need
	return nil
}

// Decodes a `.String` or `.Plain` node into a stack buffer when small, or reusable `scratch`.
@(private = "file")
decode_scalar_text :: proc(doc: ^tape.Document, node: tape.Node_Index, stack_buf: []u8, scratch: ^[dynamic]u8) -> (text: string, ok: bool, aerr: runtime.Allocator_Error) {
	t := doc.nodes[node]
	room := tape.text_room(doc, node)
	if room == 0 && (doc.format == nil || .Binary not_in doc.format.caps) {
		return string(tape.span_bytes(doc, t.lo, t.n)), true, nil
	}
	need := max(room, int(t.n), 64)
	if need <= len(stack_buf) {
		s, dok := tape.node_text(doc, node, stack_buf)
		return s, dok, nil
	}
	if cap(scratch^) < need {
		reserve(scratch, need) or_return
	}
	resize(scratch, need) or_return
	s, dok := tape.node_text(doc, node, scratch[:need])
	return s, dok, nil
}

@(private = "file")
append_node_raw_decoded :: #force_no_inline proc(buf: ^[dynamic]u8, doc: ^tape.Document, node: tape.Node_Index, scratch: ^[dynamic]u8) -> write.Error {
	stack_buf: [256]u8 = ---
	text, dok, aerr := decode_scalar_text(doc, node, stack_buf[:], scratch)
	if aerr != nil {
		return aerr
	}
	if dok {
		append(buf, text) or_return
		return nil
	}
	return write.Refused{node = node, why = .No_Spelling}
}

@(private = "file")
append_node_json_decoded :: #force_no_inline proc(buf: ^[dynamic]u8, doc: ^tape.Document, node: tape.Node_Index, scratch: ^[dynamic]u8) -> (ok: bool, err: write.Error) {
	stack_buf: [256]u8 = ---
	text, dok, aerr := decode_scalar_text(doc, node, stack_buf[:], scratch)
	if aerr != nil {
		return false, aerr
	}
	if !dok {
		return false, nil
	}
	append_json_string(buf, text) or_return
	return true, nil
}

@(private = "file")
append_node_dsv_decoded :: #force_no_inline proc(buf: ^[dynamic]u8, doc: ^tape.Document, node: tape.Node_Index, delim: u8, scratch: ^[dynamic]u8) -> write.Error {
	stack_buf: [256]u8 = ---
	text, dok, aerr := decode_scalar_text(doc, node, stack_buf[:], scratch)
	if aerr != nil {
		return aerr
	}
	if dok {
		append_dsv_escaped(buf, text, delim) or_return
		return nil
	}
	return write.Refused{node = node, why = .No_Spelling}
}

@(private)
append_node_raw :: proc(buf: ^[dynamic]u8, doc: ^tape.Document, node: tape.Node_Index, scratch: ^[dynamic]u8, alloc: runtime.Allocator) -> write.Error {
	if node == tape.NO_NODE || int(node) >= len(doc.nodes) {
		append(buf, "null") or_return
		return nil
	}
	t := doc.nodes[node]
	if t.kind == .String || t.kind == .Plain {
		if t.spelling & tape.SPELLING_DECODE == 0 && (doc.format == nil || .Binary not_in doc.format.caps) {
			append(buf, ..tape.span_bytes(doc, t.lo, t.n)) or_return
			return nil
		}
		return append_node_raw_decoded(buf, doc, node, scratch)
	}
	return append_node_compact_json(buf, doc, node, scratch, alloc)
}

@(private)
append_node_compact_json :: proc(buf: ^[dynamic]u8, doc: ^tape.Document, node: tape.Node_Index, scratch: ^[dynamic]u8, alloc: runtime.Allocator) -> write.Error {
	if node == tape.NO_NODE || int(node) >= len(doc.nodes) {
		append(buf, "null") or_return
		return nil
	}
	t := doc.nodes[node]
	if doc.format == nil || .Binary not_in doc.format.caps {
		#partial switch t.kind {
		case .Null:  append(buf, "null") or_return; return nil
		case .False: append(buf, "false") or_return; return nil
		case .True:  append(buf, "true") or_return; return nil
		case .String, .Plain:
			raw := tape.span_bytes(doc, t.lo, t.n)
			if doc.format != nil && doc.format.id == tape.FORMAT_ID_JSON {
				if t.spelling & tape.SPELLING_DECODE == 0 || !has_noncanonical_json_bytes(raw) {
					append_quoted_raw(buf, raw) or_return
					return nil
				}
			} else if t.spelling & tape.SPELLING_DECODE == 0 {
				append_json_string(buf, string(raw)) or_return
				return nil
			}
			if ok, derr := append_node_json_decoded(buf, doc, node, scratch); derr != nil || ok {
				return derr
			}
		case .Number:
			if doc.format != nil && .Json_Numbers in doc.format.caps && !is_toml_format_id(doc.format.id) && (t.spelling & (tape.SPELLING_DECODE | tape.NUMBER_KIND)) == 0 {
				append(buf, ..tape.span_bytes(doc, t.lo, t.n)) or_return
				return nil
			}
		}
	}
	text, _, err := json.write(doc, .Json, {node = node}, alloc)
	if err != nil {
		return err
	}
	defer delete(text, alloc)
	append(buf, ..text) or_return
	return nil
}

@(private)
append_node_dsv_cell :: proc(buf: ^[dynamic]u8, doc: ^tape.Document, node: tape.Node_Index, delim: u8, scratch: ^[dynamic]u8, alloc: runtime.Allocator) -> write.Error {
	if node == tape.NO_NODE || int(node) >= len(doc.nodes) {
		return nil
	}
	t := doc.nodes[node]
	#partial switch t.kind {
	case .Null:  return nil
	case .True:  append(buf, "true") or_return; return nil
	case .False: append(buf, "false") or_return; return nil
	case .Number:
		is_binary := doc.format != nil && .Binary in doc.format.caps
		if !is_binary && (t.spelling & tape.NUMBER_KIND) == 0 && doc.format != nil && !is_toml_format_id(doc.format.id) {
			raw := tape.span_bytes(doc, t.lo, t.n)
			if delim == ',' || delim == '\t' {
				append(buf, ..raw) or_return
				return nil
			}
			append_dsv_escaped(buf, string(raw), delim) or_return
			return nil
		}
		text, _, err := json.write(doc, .Json, {node = node}, alloc)
		if err != nil {
			return err
		}
		defer delete(text, alloc)
		if delim == ',' || delim == '\t' {
			append(buf, ..text) or_return
			return nil
		}
		append_dsv_escaped(buf, string(text), delim) or_return
		return nil
	case .Bytes:
		raw: []u8
		stack_buf: [256]u8 = ---
		if t.spelling & tape.SPELLING_DECODE != 0 {
			text, dok, aerr := decode_scalar_text(doc, node, stack_buf[:], scratch)
			if aerr != nil { return aerr }
			if !dok { return write.Refused{node = node, why = .No_Spelling} }
			raw = transmute([]u8)text
		} else {
			raw = tape.span_bytes(doc, t.lo, t.n)
		}
		enc_len := base64.encoded_len(raw, base64.Encode_Options{})
		if enc_len == 0 {
			append_dsv_escaped(buf, "", delim) or_return
			return nil
		}
		b64, berr := make([]u8, enc_len, alloc)
		if berr != nil { return berr }
		defer delete(b64, alloc)
		if _, eerr := base64.encode_into_buf(b64, raw, options = base64.Encode_Options{}); eerr != nil {
			return write.Refused{node = node, why = .No_Spelling}
		}
		append_dsv_escaped(buf, string(b64), delim) or_return
		return nil
	case .String, .Plain:
		if t.spelling & tape.SPELLING_DECODE == 0 && (doc.format == nil || .Binary not_in doc.format.caps) {
			append_dsv_escaped(buf, string(tape.span_bytes(doc, t.lo, t.n)), delim) or_return
			return nil
		}
		return append_node_dsv_decoded(buf, doc, node, delim, scratch)
	}
	return write.Refused{node = node, why = .No_Spelling}
}

@(private = "file")
V16 :: #simd[16]u8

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

@(private)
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
