package engine

import "base:intrinsics"
import "base:runtime"
import "stury:formats/json"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/query"

// Leaf and subtree value serialization (compact JSON, raw, DSV cells) for direct projection.

@(private)
Dsv_Cell_Flag :: enum u8 {
	At_Start,
	Infer,
	Is_Hdr,
	Single_Col,
}

@(private)
Dsv_Cell_Flags :: bit_set[Dsv_Cell_Flag; u8]

@(private = "file")
is_toml_format_id :: #force_inline proc "contextless" (id: tape.Format_Id) -> bool {
	return id == tape.FORMAT_ID_TOML || id == tape.FORMAT_ID_TOML + 1
}

// Decodes a `.String` or `.Plain` node into a stack buffer when small, or reusable `scratch`.
@(private = "file")
decode_scalar_text :: proc(doc: ^tape.Document, node: tape.Node_Index, stack_buf: []u8, scratch: ^[dynamic]u8) -> (text: string, ok: bool, aerr: runtime.Allocator_Error) {
	if s, dok := tape.node_text(doc, node, stack_buf); dok {
		return s, true, nil
	}
	s, st := tape.decode_text_into(doc, node, scratch)
	if st == .Out_Of_Memory {
		return "", false, .Out_Of_Memory
	}
	return s, st == .Ok, nil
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
append_node_dsv_decoded :: #force_no_inline proc(buf: ^[dynamic]u8, doc: ^tape.Document, node: tape.Node_Index, delim: u8, flags: Dsv_Cell_Flags, scratch: ^[dynamic]u8) -> write.Error {
	stack_buf: [256]u8 = ---
	text, dok, aerr := decode_scalar_text(doc, node, stack_buf[:], scratch)
	if aerr != nil {
		return aerr
	}
	if dok {
		return append_dsv_text_cell(buf, text, delim, flags, node)
	}
	return write.Refused{node = node, why = .No_Spelling}
}

@(private = "file")
subtree_needs_dedup_json :: proc "contextless" (doc: ^tape.Document, root: tape.Node_Index) -> bool #no_bounds_check {
	t0 := doc.nodes[root]
	if t0.kind != .Object && t0.kind != .Array {
		return false
	}
	end := int(root) + int(t0.n)
	if end > len(doc.nodes) {
		return true
	}
	if doc.format == nil || doc.format.id != tape.FORMAT_ID_JSON || .Held in doc.flags {
		return true
	}
	Frame :: struct {
		end_idx:   int,
		key_start: int,
		key_bloom: u64,
		is_obj:    bool,
	}
	frames: [64]Frame = ---
	obj_keys: [64]tape.Node = ---
	depth := 0
	key_count := 0
	nodes := doc.nodes
	src := doc.src
	for idx := int(root); idx < end; idx += 1 {
		for depth > 0 && idx >= frames[depth - 1].end_idx {
			depth -= 1
			if frames[depth].is_obj {
				key_count = frames[depth].key_start
			}
		}
		t := nodes[idx]
		if t.role == .Key {
			if depth <= 0 || !frames[depth - 1].is_obj || key_count >= len(obj_keys) {
				return true
			}
			raw := src[t.lo:][:t.n]
			if t.spelling & tape.SPELLING_DECODE != 0 && has_noncanonical_json_bytes(raw) {
				return true
			}
			if kernel.index_byte(raw, 0x7f) >= 0 {
				return true
			}
			top := &frames[depth - 1]
			h := u32(t.n) * 0x9e3779b1
			if t.n > 0 {
				h ~= u32(src[t.lo]) * 0x85ebca6b ~ u32(src[t.lo + u64(t.n) - 1]) * 0xc2b2ae35
			}
			bit := u64(1) << (h & 63)
			if top.key_bloom & bit != 0 {
				for k in obj_keys[top.key_start:key_count] {
					if k.n == t.n && (t.n == 0 || runtime.memory_compare(raw_data(src[k.lo:]), raw_data(raw), int(t.n)) == 0) {
						return true
					}
				}
			}
			top.key_bloom |= bit
			obj_keys[key_count] = t
			key_count += 1
			continue
		}
		#partial switch t.kind {
		case .String, .Plain:
			raw := src[t.lo:][:t.n]
			if kernel.index_byte(raw, 0x7f) >= 0 {
				return true
			}
			if t.spelling & tape.SPELLING_DECODE != 0 && has_noncanonical_json_bytes(raw) {
				return true
			}
		case .Array, .Object:
			if t.spelling & tape.CONTAINER_PARTIAL != 0 {
				return true
			}
			if t.n > 1 {
				if depth >= len(frames) {
					return true
				}
				frames[depth] = {end_idx = idx + int(t.n), key_start = key_count, is_obj = t.kind == .Object}
				depth += 1
			}
		}
	}
	return false
}

@(private = "file")
append_node_dedup_json :: #force_no_inline proc(buf: ^[dynamic]u8, doc: ^tape.Document, root: tape.Node_Index, dups: tape.Duplicates, scratch: ^[dynamic]u8, alloc: runtime.Allocator) -> write.Error {
	Frame :: struct {
		c:      tape.Children,
		is_obj: bool,
		first:  bool,
	}
	r := tape.Reader{doc = doc}
	stack := make([dynamic]Frame, 0, 16, alloc) or_return
	defer {
		for &f in stack {
			tape.destroy_children(&f.c)
		}
		delete(stack)
	}

	push_val :: proc(buf: ^[dynamic]u8, stack: ^[dynamic]Frame, doc: ^tape.Document, r: tape.Reader, node: tape.Node_Index, dups: tape.Duplicates, scratch: ^[dynamic]u8, alloc: runtime.Allocator) -> write.Error {
		if node == tape.NO_NODE || int(node) >= len(doc.nodes) {
			append(buf, "null") or_return
			return nil
		}
		t := doc.nodes[node]
		if t.kind == .Object || t.kind == .Array {
			if t.spelling & tape.CONTAINER_PARTIAL != 0 {
				return write.Refused{node = node, why = .Partial}
			}
			c, p, cerr := tape.children(r, node, alloc, dups)
			if cerr != nil {
				return cerr
			}
			if p != .Found {
				tape.destroy_children(&c)
				return write.Refused{node = node, why = .Partial}
			}
			is_obj := t.kind == .Object
			append(buf, '{' if is_obj else '[') or_return
			if _, aerr := append(stack, Frame{c = c, is_obj = is_obj, first = true}); aerr != nil {
				tape.destroy_children(&c)
				return aerr
			}
			return nil
		}
		return append_node_compact_json(buf, doc, node, scratch, alloc, dups)
	}

	push_val(buf, &stack, doc, r, root, dups, scratch, alloc) or_return
	key_stack_buf: [256]u8 = ---
	for len(stack) > 0 {
		top := &stack[len(stack) - 1]
		key, val, p := tape.next_child(r, &top.c, dups)
		if p == .Not_Loaded {
			return write.Refused{node = top.c.container, why = .Partial}
		}
		if p != .Found {
			is_obj := top.is_obj
			tape.destroy_children(&top.c)
			pop(&stack)
			append(buf, '}' if is_obj else ']') or_return
			continue
		}
		if !top.first {
			append(buf, ',') or_return
		}
		top.first = false
		if top.is_obj {
			if key == tape.NO_NODE {
				// Tabular cell key stored in header tokens.
				kt := tape.cell_key(r, top.c)
				if kt.spelling & tape.SPELLING_DECODE == 0 && (doc.format == nil || .Binary not_in doc.format.caps) {
					append_json_string(buf, string(tape.span_bytes(doc, kt.lo, kt.n))) or_return
				} else {
					fext := &doc.ext.format if doc.ext != nil else nil
					room := doc.format.room(doc.src, kt, fext) if doc.format != nil && doc.format.room != nil else int(kt.n)
					need := max(room, int(kt.n), 64)
					if need <= len(key_stack_buf) {
						s, ok := doc.format.decode(doc.src, kt, key_stack_buf[:], fext)
						if !ok { return write.Refused{node = top.c.container, why = .No_Spelling} }
						append_json_string(buf, s) or_return
					} else {
						non_zero_resize(scratch, need) or_return
						s, ok := doc.format.decode(doc.src, kt, scratch[:need], fext)
						if !ok { return write.Refused{node = top.c.container, why = .No_Spelling} }
						append_json_string(buf, s) or_return
					}
				}
			} else {
				kn := doc.nodes[key]
				if kn.kind == .String || kn.kind == .Plain {
					if doc.format != nil && .Binary in doc.format.caps {
						ok, derr := append_node_json_decoded(buf, doc, key, scratch)
						if derr != nil {
							return derr
						}
						if !ok {
							return write.Refused{node = key, why = .No_Spelling}
						}
					} else {
						append_node_compact_json(buf, doc, key, scratch, alloc, dups) or_return
					}
				} else {
					return write.Refused{node = key, why = .No_Spelling}
				}
			}
			append(buf, ':') or_return
		}
		push_val(buf, &stack, doc, r, val, dups, scratch, alloc) or_return
	}
	return nil
}

@(private)
append_node_raw :: proc(buf: ^[dynamic]u8, doc: ^tape.Document, node: tape.Node_Index, scratch: ^[dynamic]u8, alloc: runtime.Allocator, dups := tape.Duplicates.Default) -> write.Error {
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
	return append_node_compact_json(buf, doc, node, scratch, alloc, dups)
}

@(private = "file", cold)
append_node_json_fallback :: #force_no_inline proc(buf: ^[dynamic]u8, doc: ^tape.Document, node: tape.Node_Index, alloc: runtime.Allocator) -> write.Error {
	text, _, err := json.write(doc, .Json, {node = node}, alloc)
	if err != nil {
		return err
	}
	defer delete(text, alloc)
	append(buf, ..text) or_return
	return nil
}

@(private = "file")
append_binary_number :: #force_inline proc(buf: ^[dynamic]u8, doc: ^tape.Document, t: tape.Node) -> (ok: bool, err: write.Error) #no_bounds_check {
	room := tape.text_room(doc, t)
	if room <= 0 || room > 64 {
		return false, nil
	}
	nbuf: [64]u8 = ---
	s, dok := tape.node_text(doc, t, nbuf[:])
	if !dok || len(s) == 0 {
		return false, nil
	}
	append(buf, s) or_return
	return true, nil
}

@(private)
append_node_compact_json :: proc(buf: ^[dynamic]u8, doc: ^tape.Document, node: tape.Node_Index, scratch: ^[dynamic]u8, alloc: runtime.Allocator, dups := tape.Duplicates.Default) -> write.Error #no_bounds_check {
	if intrinsics.expect(node == tape.NO_NODE || int(node) >= len(doc.nodes), false) {
		buf_ensure(buf, 4) or_return
		cur := len(buf^)
		intrinsics.unaligned_store((^u32le)(&raw_data(buf^)[cur]), 0x6c6c756e) // "null"
		(^runtime.Raw_Dynamic_Array)(buf).len = cur + 4
		return nil
	}
	t := doc.nodes[node]
	#partial switch t.kind {
	case .Null:
		buf_ensure(buf, 4) or_return
		cur := len(buf^)
		intrinsics.unaligned_store((^u32le)(&raw_data(buf^)[cur]), 0x6c6c756e)
		(^runtime.Raw_Dynamic_Array)(buf).len = cur + 4
		return nil
	case .False:
		append(buf, "false") or_return
		return nil
	case .True:
		buf_ensure(buf, 4) or_return
		cur := len(buf^)
		intrinsics.unaligned_store((^u32le)(&raw_data(buf^)[cur]), 0x65757274) // "true"
		(^runtime.Raw_Dynamic_Array)(buf).len = cur + 4
		return nil
	}
	if intrinsics.expect(doc.format == nil || .Binary not_in doc.format.caps, true) {
		#partial switch t.kind {
		case .String, .Plain:
			raw := tape.span_bytes(doc, t.lo, t.n)
			if doc.format != nil && doc.format.id == tape.FORMAT_ID_JSON {
				if t.spelling & tape.SPELLING_DECODE == 0 {
					if intrinsics.expect(kernel.index_byte(raw, 0x7f) < 0, true) {
						append_quoted_raw(buf, raw) or_return
						return nil
					}
				} else if !has_noncanonical_json_bytes(raw) {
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
				raw := tape.span_bytes(doc, t.lo, t.n)
				n := len(raw)
				buf_ensure(buf, n) or_return
				cur := len(buf^)
				if n > 0 {
					kernel.copy_short(&raw_data(buf^)[cur], raw_data(raw), n)
				}
				(^runtime.Raw_Dynamic_Array)(buf).len = cur + n
				return nil
			}
		case .Object, .Array:
			if subtree_needs_dedup_json(doc, node) {
				return append_node_dedup_json(buf, doc, node, dups, scratch, alloc)
			}
		}
	} else {
		#partial switch t.kind {
		case .Number:
			if ok, nerr := append_binary_number(buf, doc, t); nerr != nil || ok {
				return nerr
			}
		case .String, .Plain:
			if ok, derr := append_node_json_decoded(buf, doc, node, scratch); derr != nil || ok {
				return derr
			}
		case .Object, .Array:
			return append_node_dedup_json(buf, doc, node, dups, scratch, alloc)
		}
	}
	return append_node_json_fallback(buf, doc, node, alloc)
}

@(private)
append_node_dsv_cell :: #force_inline proc(buf: ^[dynamic]u8, doc: ^tape.Document, node: tape.Node_Index, delim: u8, flags: Dsv_Cell_Flags, scratch: ^[dynamic]u8, alloc: runtime.Allocator) -> write.Error #no_bounds_check {
	if intrinsics.expect(node == tape.NO_NODE || int(node) >= len(doc.nodes), false) {
		if .Single_Col in flags {
			return write.Refused{node = tape.NO_NODE, why = .No_Spelling}
		}
		return nil
	}
	t := doc.nodes[node]
	if t.kind == .String || t.kind == .Plain {
		if intrinsics.expect(t.spelling & tape.SPELLING_DECODE == 0 && (doc.format == nil || .Binary not_in doc.format.caps), true) {
			return append_dsv_text_cell(buf, string(tape.span_bytes(doc, t.lo, t.n)), delim, flags, node)
		}
		return append_node_dsv_decoded(buf, doc, node, delim, flags, scratch)
	}
	if t.kind == .Number && (doc.format == nil || .Binary not_in doc.format.caps) && (t.spelling & tape.NUMBER_KIND) == 0 && doc.format != nil && !is_toml_format_id(doc.format.id) && (delim == ',' || delim == '\t') {
		append(buf, ..tape.span_bytes(doc, t.lo, t.n)) or_return
		return nil
	}
	return append_node_dsv_cell_slow(buf, doc, node, delim, flags, scratch, alloc)
}

@(private = "file", cold)
append_node_dsv_cell_slow :: #force_no_inline proc(buf: ^[dynamic]u8, doc: ^tape.Document, node: tape.Node_Index, delim: u8, flags: Dsv_Cell_Flags, scratch: ^[dynamic]u8, alloc: runtime.Allocator) -> write.Error {
	t := doc.nodes[node]
	#partial switch t.kind {
	case .Null:
		if .Single_Col in flags {
			return write.Refused{node = node, why = .No_Spelling}
		}
		return nil
	case .True:  append(buf, "true") or_return; return nil
	case .False: append(buf, "false") or_return; return nil
	case .Number:
		is_binary := doc.format != nil && .Binary in doc.format.caps
		if is_binary && (delim == ',' || delim == '\t') {
			if ok, nerr := append_binary_number(buf, doc, t); nerr != nil || ok {
				return nerr
			}
		}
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
		enc_len, rok := spell.base64_room(len(raw))
		if !rok { return runtime.Allocator_Error.Out_Of_Memory }
		if enc_len == 0 {
			return append_dsv_text_cell(buf, "", delim, flags, node)
		}
		b64, berr := make([]u8, enc_len, alloc)
		if berr != nil { return berr }
		defer delete(b64, alloc)
		encoded := spell.base64_encode(b64, raw)
		return append_dsv_text_cell(buf, string(encoded), delim, flags, node)
	}
	return write.Refused{node = node, why = .Not_A_Table}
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
