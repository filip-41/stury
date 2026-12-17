package engine

import "base:intrinsics"
import "base:runtime"
import "stury:formats/json"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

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
Decode_Sink_Mode :: enum u8 {
	Raw,
	Json,
	Dsv,
}

@(private = "file")
append_node_decoded :: #force_no_inline proc(
	$MODE: Decode_Sink_Mode,
	buf: ^[dynamic]u8,
	doc: ^tape.Document,
	node: tape.Node_Index,
	scratch: ^[dynamic]u8,
	delim: u8 = 0,
	flags: Dsv_Cell_Flags = {},
) -> (ok: bool, err: write.Error) {
	stack_buf: [256]u8 = ---
	text, dok, aerr := decode_scalar_text(doc, node, stack_buf[:], scratch)
	if aerr != nil {
		return false, aerr
	}
	if !dok {
		when MODE == .Json {
			return false, nil
		} else {
			return false, write.Refused{node = node, why = .No_Spelling}
		}
	}
	when MODE == .Raw {
		append(buf, text) or_return
	} else when MODE == .Json {
		append_json_string(buf, text) or_return
	} else {
		append_dsv_text_cell(buf, text, delim, flags, node) or_return
	}
	return true, nil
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
				ks, kst := tape.decode_text_into(doc, kt, scratch)
				if kst == .Out_Of_Memory { return runtime.Allocator_Error.Out_Of_Memory }
				if kst != .Ok { return write.Refused{node = top.c.container, why = .No_Spelling} }
				append_json_string(buf, ks) or_return
			} else {
				kn := doc.nodes[key]
				if kn.kind == .String || kn.kind == .Plain {
					if doc.format != nil && .Binary in doc.format.caps {
						ok, derr := append_node_decoded(.Json, buf, doc, key, scratch)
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
		_, derr := append_node_decoded(.Raw, buf, doc, node, scratch)
		return derr
	}
	return append_node_compact_json(buf, doc, node, scratch, alloc, dups)
}

@(private = "file", cold)
append_node_json_fallback :: #force_no_inline proc(buf: ^[dynamic]u8, doc: ^tape.Document, node: tape.Node_Index, alloc: runtime.Allocator, escape_delim: u8 = 0) -> write.Error {
	text, _, err := json.write(doc, .Json, {node = node}, alloc)
	if err != nil {
		return err
	}
	defer delete(text, alloc)
	if escape_delim != 0 && escape_delim != ',' && escape_delim != '\t' {
		append_dsv_escaped(buf, string(text), escape_delim) or_return
		return nil
	}
	append(buf, ..text) or_return
	return nil
}

@(private)
buf_put_u32le :: #force_inline proc(buf: ^[dynamic]u8, word: u32le) -> runtime.Allocator_Error #no_bounds_check {
	buf_ensure(buf, 4) or_return
	cur := len(buf^)
	intrinsics.unaligned_store((^u32le)(&raw_data(buf^)[cur]), word)
	(^runtime.Raw_Dynamic_Array)(buf).len = cur + 4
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

@(private = "file")
can_copy_raw_number :: #force_inline proc "contextless" (doc: ^tape.Document, t: tape.Node) -> bool {
	return doc.format != nil && .Json_Numbers in doc.format.caps && !is_toml_format_id(doc.format.id) &&
		(t.spelling & (tape.SPELLING_DECODE | tape.NUMBER_KIND)) == 0
}

@(private)
append_node_compact_json :: proc(buf: ^[dynamic]u8, doc: ^tape.Document, node: tape.Node_Index, scratch: ^[dynamic]u8, alloc: runtime.Allocator, dups := tape.Duplicates.Default) -> write.Error #no_bounds_check {
	if intrinsics.expect(node == tape.NO_NODE || int(node) >= len(doc.nodes), false) {
		buf_put_u32le(buf, 0x6c6c756e) or_return // "null"
		return nil
	}
	t := doc.nodes[node]
	#partial switch t.kind {
	case .Null:
		buf_put_u32le(buf, 0x6c6c756e) or_return
		return nil
	case .False:
		append(buf, "false") or_return
		return nil
	case .True:
		buf_put_u32le(buf, 0x65757274) or_return // "true"
		return nil
	}
	if intrinsics.expect(doc.format == nil || .Binary not_in doc.format.caps, true) {
		#partial switch t.kind {
		case .String, .Plain:
			raw := tape.span_bytes(doc, t.lo, t.n)
			if doc.format != nil && doc.format.id == tape.FORMAT_ID_JSON {
				if intrinsics.expect(is_canonical_json_str(raw, t.spelling), true) {
					append_quoted_raw(buf, raw) or_return
					return nil
				}
			} else if t.spelling & tape.SPELLING_DECODE == 0 {
				append_json_string(buf, string(raw)) or_return
				return nil
			}
			if ok, derr := append_node_decoded(.Json, buf, doc, node, scratch); derr != nil || ok {
				return derr
			}
		case .Number:
			if can_copy_raw_number(doc, t) {
				buf_put_short(buf, tape.span_bytes(doc, t.lo, t.n)) or_return
				return nil
			}
		case .Object, .Array:
			if append_fast_json_subtree(buf, doc, node) {
				return nil
			}
			return append_node_dedup_json(buf, doc, node, dups, scratch, alloc)
		}
	} else {
		#partial switch t.kind {
		case .Number:
			if ok, nerr := append_binary_number(buf, doc, t); nerr != nil || ok {
				return nerr
			}
		case .String, .Plain:
			if ok, derr := append_node_decoded(.Json, buf, doc, node, scratch); derr != nil || ok {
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
		_, derr := append_node_decoded(.Dsv, buf, doc, node, scratch, delim, flags)
		return derr
	}
	if t.kind == .Number && can_copy_raw_number(doc, t) && (delim == ',' || delim == '\t') {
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
		if doc.format != nil && .Binary in doc.format.caps {
			if delim == ',' || delim == '\t' {
				if ok, nerr := append_binary_number(buf, doc, t); nerr != nil || ok {
					return nerr
				}
			}
		} else if can_copy_raw_number(doc, t) {
			append_dsv_escaped(buf, string(tape.span_bytes(doc, t.lo, t.n)), delim) or_return
			return nil
		}
		return append_node_json_fallback(buf, doc, node, alloc, escape_delim = delim)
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
	pretty: bool,
	alloc: runtime.Allocator,
) -> (
	buf: [dynamic]u8,
	slices: [][]u8,
	err: runtime.Allocator_Error,
) {
	n := len(keys)
	buf.allocator = alloc
	offs := make([][2]int, n, alloc) or_return
	defer delete(offs, alloc)
	for key, i in keys {
		lo := len(buf)
		prefix := ("{\n  " if i == 0 else ",\n  ") if pretty else ("{" if i == 0 else ",")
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
