package engine

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"

// Canonical fast-JSON serialization for strict JSON documents and subtrees (`Compact` / `Pretty2`)
// without `query.Heap` conversion.

@(private = "file")
Fast_Json_Frame :: struct {
	end_idx:    int,
	key_start:  int,
	key_bloom:  u64,
	is_obj:     bool,
	need_comma: bool,
	expect_val: bool,
}

// Rejects raw JSON bytes containing `\/`, `\uXXXX`, or literal DEL (0x7F) where canonical jq
// formatting normalizes or escapes differently from the authored source bytes.
@(private)
has_noncanonical_json_bytes :: proc "contextless" (b: []u8) -> bool {
	if kernel.index_byte(b, 0x7f) >= 0 {
		return true
	}
	for pos := 0; pos < len(b); {
		rel := kernel.index_byte(b[pos:], '\\')
		if rel < 0 {
			return false
		}
		esc := pos + rel + 1
		if esc >= len(b) || b[esc] == 'u' || b[esc] == '/' {
			return true
		}
		pos = esc + 1
	}
	return false
}

@(private = "file")
fast_json_doc_eligible :: #force_inline proc "contextless" (doc: ^tape.Document) -> bool {
	return doc != nil && doc.format != nil && doc.format.id == tape.FORMAT_ID_JSON &&
		doc.partial == nil && doc.flags & {.Tolerated, .Held, .Stopped, .Cut} == {}
}

@(private)
can_fast_json_doc :: proc "contextless" (dec: ^Decision, doc: ^tape.Document, mode: Fast_Json_Mode, opts: ^Exec_Options) -> bool {
	if mode == .None || .Fast_Json_Emit not_in dec.entry.caps || opts.read.tolerate != {} || opts.read.budget != {} || opts.read.dups == .All {
		return false
	}
	if dec.keep_facts || dec.keep_origins || !fast_json_doc_eligible(doc) || len(doc.nodes) == 0 {
		return false
	}
	root := doc.nodes[0]
	if root.role != .Value || int(root.n) != len(doc.nodes) {
		return false
	}
	lo := root.lo - (1 if root.kind == .String && root.lo > 0 else 0)
	return doc.root_close <= u64(len(doc.src)) && lo <= doc.root_close && !has_noncanonical_json_bytes(doc.src[lo:doc.root_close])
}

@(private = "file")
append_spaces :: #force_inline proc(out: ^[dynamic]u8, n: int) -> runtime.Allocator_Error {
	spaces := "                                                                "
	for rem := n; rem > 0; {
		take := min(rem, len(spaces))
		append(out, spaces[:take]) or_return
		rem -= take
	}
	return nil
}

@(private)
is_canonical_json_str :: #force_inline proc "contextless" (raw: []u8, spelling: u16) -> bool {
	if spelling & tape.SPELLING_DECODE != 0 {
		return !has_noncanonical_json_bytes(raw)
	}
	return kernel.index_byte(raw, 0x7f) < 0
}

@(private)
check_record_obj_key :: #force_inline proc "contextless" (
	src: []u8,
	t: tape.Token,
	obj_keys: []tape.Token,
	key_start: int,
	key_count: ^int,
	key_bloom: ^u64,
) -> (dup: bool) #no_bounds_check {
	h := u32(t.n) * 0x9e3779b1
	if t.n > 0 {
		h ~= u32(src[t.lo]) * 0x85ebca6b ~ u32(src[t.lo + u64(t.n) - 1]) * 0xc2b2ae35
	}
	bit := u64(1) << (h & 63)
	if intrinsics.expect(key_bloom^ & bit != 0, false) {
		kraw := src[t.lo:][:t.n]
		for k in obj_keys[key_start:key_count^] {
			if k.n == t.n && (t.n == 0 || runtime.memory_compare(raw_data(src[k.lo:]), raw_data(kraw), int(t.n)) == 0) {
				return true
			}
		}
	}
	key_bloom^ |= bit
	obj_keys[key_count^] = t
	key_count^ += 1
	return false
}

@(private = "file")
Fast_Json_Check :: enum u8 {
	Prechecked,    // whole strict JSON doc: bloom dedup, strings/numbers already canonical
	Bloom_Subtree, // strict JSON subtree: bloom dedup + canonical string/number checks
	Full_Node,     // arbitrary node: `tape.children` dedup + canonical string/number checks
}

@(private = "file")
append_fast_json_impl :: #force_inline proc(
	buf: ^[dynamic]u8,
	doc: ^tape.Document,
	start_idx, end_idx: int,
	mode: Fast_Json_Mode,
	append_nl: bool,
	index: ^tape.Doc_Index,
	alloc: runtime.Allocator,
	$CHECK: Fast_Json_Check,
) -> bool #no_bounds_check {
	USE_BLOOM :: CHECK != .Full_Node
	CHECK_CANON :: CHECK != .Prechecked
	saved := len(buf)
	frames: [64]Fast_Json_Frame = ---
	depth := 0
	when USE_BLOOM {
		_ = index
		_ = alloc
		obj_keys: [64]tape.Node = ---
		key_count := 0
	} else {
		reader := tape.Reader{doc = doc, index = index}
	}

	nodes := doc.nodes
	src := doc.src
	pretty := mode == .Pretty2
	for idx := start_idx; idx < end_idx; idx += 1 {
		for depth > 0 && idx >= frames[depth - 1].end_idx {
			depth -= 1
			f := &frames[depth]
			when USE_BLOOM {
				if f.is_obj { key_count = f.key_start }
			}
			if pretty {
				if _, aerr := append(buf, '\n'); aerr != nil { resize(buf, saved); return false }
				if serr := append_spaces(buf, depth * 2); serr != nil { resize(buf, saved); return false }
			}
			if _, aerr := append(buf, '}' if f.is_obj else ']'); aerr != nil { resize(buf, saved); return false }
		}
		if depth > 0 {
			top := &frames[depth - 1]
			if top.expect_val {
				top.expect_val = false
			} else {
				if top.need_comma {
					if _, aerr := append(buf, ','); aerr != nil { resize(buf, saved); return false }
				}
				top.need_comma = true
				if pretty {
					if _, aerr := append(buf, '\n'); aerr != nil { resize(buf, saved); return false }
					if serr := append_spaces(buf, depth * 2); serr != nil { resize(buf, saved); return false }
				}
			}
		}

		t := nodes[idx]
		if t.role == .Key {
			if depth <= 0 || !frames[depth - 1].is_obj { resize(buf, saved); return false }
			top := &frames[depth - 1]
			raw := src[t.lo:][:t.n]
			when CHECK_CANON {
				if !is_canonical_json_str(raw, t.spelling) { resize(buf, saved); return false }
			}
			when USE_BLOOM {
				if intrinsics.expect(key_count >= len(obj_keys), false) || check_record_obj_key(src, t, obj_keys[:], top.key_start, &key_count, &top.key_bloom) {
					resize(buf, saved)
					return false
				}
			}
			if _, aerr := append(buf, '"'); aerr != nil { resize(buf, saved); return false }
			if _, aerr := append(buf, ..raw); aerr != nil { resize(buf, saved); return false }
			if _, aerr := append(buf, "\": " if pretty else "\":"); aerr != nil { resize(buf, saved); return false }
			top.expect_val = true
			continue
		}
		if t.role != .Value { resize(buf, saved); return false }
		#partial switch t.kind {
		case .Null:
			if _, aerr := append(buf, "null"); aerr != nil { resize(buf, saved); return false }
		case .False:
			if _, aerr := append(buf, "false"); aerr != nil { resize(buf, saved); return false }
		case .True:
			if _, aerr := append(buf, "true"); aerr != nil { resize(buf, saved); return false }
		case .Number:
			when CHECK_CANON {
				if t.spelling & (tape.SPELLING_DECODE | tape.NUMBER_KIND) != 0 { resize(buf, saved); return false }
			}
			if _, aerr := append(buf, ..src[t.lo:][:t.n]); aerr != nil { resize(buf, saved); return false }
		case .String:
			raw := src[t.lo:][:t.n]
			when CHECK_CANON {
				if !is_canonical_json_str(raw, t.spelling) { resize(buf, saved); return false }
			}
			if _, aerr := append(buf, '"'); aerr != nil { resize(buf, saved); return false }
			if _, aerr := append(buf, ..raw); aerr != nil { resize(buf, saved); return false }
			if _, aerr := append(buf, '"'); aerr != nil { resize(buf, saved); return false }
		case .Array, .Object:
			if t.spelling & tape.CONTAINER_PARTIAL != 0 { resize(buf, saved); return false }
			is_obj := t.kind == .Object
			if t.n <= 1 {
				if _, aerr := append(buf, "{}" if is_obj else "[]"); aerr != nil { resize(buf, saved); return false }
			} else {
				when !USE_BLOOM {
					if is_obj && (t.spelling & tape.MAX_CHILDREN) != 1 {
						c, p, cerr := tape.children(reader, tape.Node_Index(idx), alloc)
						unique := cerr == nil && p == .Found && c.once && c.keys_n == 0
						tape.destroy_children(&c)
						if !unique { resize(buf, saved); return false }
					}
				}
				if depth >= len(frames) { resize(buf, saved); return false }
				if _, aerr := append(buf, '{' if is_obj else '['); aerr != nil { resize(buf, saved); return false }
				frames[depth] = {end_idx = idx + int(t.n), key_start = key_count when USE_BLOOM else 0, is_obj = is_obj}
				depth += 1
			}
		case:
			resize(buf, saved)
			return false
		}
	}
	for depth > 0 {
		depth -= 1
		f := &frames[depth]
		if pretty {
			if _, aerr := append(buf, '\n'); aerr != nil { resize(buf, saved); return false }
			if serr := append_spaces(buf, depth * 2); serr != nil { resize(buf, saved); return false }
		}
		if _, aerr := append(buf, '}' if f.is_obj else ']'); aerr != nil { resize(buf, saved); return false }
	}
	if append_nl {
		if _, aerr := append(buf, '\n'); aerr != nil { resize(buf, saved); return false }
	}
	return true
}

// Directly serializes a strict canonical JSON document (`Compact` or `Pretty2`) into `buf`
// without `query.Heap` conversion. Returns false (restoring `len(buf)`) on partial/dup/OOM edge cases.
@(private)
append_fast_json_doc :: #force_no_inline proc(buf: ^[dynamic]u8, doc: ^tape.Document, mode: Fast_Json_Mode, append_nl: bool) -> bool #no_bounds_check {
	if mode == .None || len(doc.nodes) == 0 {
		return false
	}
	span := int(doc.root_close - doc.nodes[0].lo) if doc.root_close >= doc.nodes[0].lo else 0
	est := span + (len(doc.nodes) * 4 if mode == .Pretty2 else 8)
	if non_zero_reserve(buf, len(buf) + max(est, 16)) != nil {
		return false
	}
	return append_fast_json_impl(buf, doc, 0, len(doc.nodes), mode, append_nl, nil, {}, .Prechecked)
}

// Single-pass compact JSON serializer for a strict-JSON container subtree (stack bloom dedup,
// canonical string/number check, zero extra allocations). Restores `buf` and returns false on fallback.
@(private)
append_fast_json_subtree :: #force_no_inline proc(buf: ^[dynamic]u8, doc: ^tape.Document, root: tape.Node_Index) -> bool #no_bounds_check {
	if doc.format == nil || doc.format.id != tape.FORMAT_ID_JSON || .Held in doc.flags {
		return false
	}
	t0 := doc.nodes[root]
	end_idx := int(root) + int(t0.n)
	if end_idx > len(doc.nodes) || end_idx <= int(root) {
		return false
	}
	return append_fast_json_impl(buf, doc, int(root), end_idx, .Compact, false, nil, {}, .Bloom_Subtree)
}

// Single-pass strict JSON serializer for a document subtree (`Compact` or `Pretty2`) without
// `query.Heap` conversion. Checks non-canonical escapes (`\/`, `\uXXXX`, DEL) per string/key node
// and falls back when any object contains duplicate keys; restores `buf` and returns false on fallback.
append_fast_json_node :: #force_no_inline proc(
	buf: ^[dynamic]u8,
	doc: ^tape.Document,
	root_idx: int,
	mode: Fast_Json_Mode,
	append_nl := false,
	index: ^tape.Doc_Index = nil,
	alloc := context.allocator,
) -> bool #no_bounds_check {
	if mode == .None || !fast_json_doc_eligible(doc) || root_idx < 0 || root_idx >= len(doc.nodes) {
		return false
	}
	root := doc.nodes[root_idx]
	if root.role != .Value {
		return false
	}
	end_idx := root_idx + (int(root.n) if root.kind == .Array || root.kind == .Object else 1)
	if end_idx > len(doc.nodes) || end_idx <= root_idx {
		return false
	}
	return append_fast_json_impl(buf, doc, root_idx, end_idx, mode, append_nl, index, alloc, .Full_Node)
}

@(private)
emit_fast_json_doc :: proc(doc: ^tape.Document, mode: Fast_Json_Mode, emit: Emitter, alloc: runtime.Allocator) -> (res: Exec_Result, ok: bool) {
	if len(doc.nodes) == 0 {
		return {}, false
	}
	buf: [dynamic]u8
	buf.allocator = alloc
	defer delete(buf)
	if !append_fast_json_doc(&buf, doc, mode, true) {
		return {}, false
	}
	if !emit_bytes(emit, buf[:]) {
		return {err = .Stopped}, true
	}
	k := doc.nodes[0].kind
	return {emitted = 1, has_last = true, last_falsy = k == .Null || k == .False}, true
}
