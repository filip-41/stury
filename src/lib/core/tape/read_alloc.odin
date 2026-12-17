package tape

import "base:runtime"

// Allocating and scratch-growing scalar text readers over parsed documents and tokens.

// Whether `s`'s bytes lie within `buf` (handles right-aligned decoders such as `cbor.integer_text`).
@(require_results)
aliases_buf :: #force_inline proc "contextless" (s: string, buf: []u8) -> bool {
	if len(s) == 0 || len(buf) == 0 {
		return false
	}
	p := uintptr(raw_data(s))
	lo := uintptr(raw_data(buf))
	return p >= lo && p < lo + uintptr(len(buf))
}

Text_Decode_Status :: enum u8 {
	Ok,
	Undecodable,
	Out_Of_Memory,
}

@(private = "file", require_results)
decode_text_token :: #force_inline proc(doc: ^Document, t: Token, buf: []u8, allocator: runtime.Allocator) -> (s: string, owned: []u8, status: Text_Decode_Status) {
	if decoded, ok := node_text_token(doc, t, buf); ok {
		return decoded, nil, .Ok
	}
	return decode_text_alloc(doc, t, len(buf), allocator)
}

@(private = "file", require_results)
decode_text_node :: #force_inline proc(doc: ^Document, at: Node_Index, buf: []u8, allocator: runtime.Allocator) -> (s: string, owned: []u8, status: Text_Decode_Status) #no_bounds_check {
	if doc == nil || uint(at) >= uint(len(doc.nodes)) {
		return "", nil, .Undecodable
	}
	return decode_text_token(doc, doc.nodes[at], buf, allocator)
}

@(private = "file", cold, require_results)
decode_text_alloc :: #force_no_inline proc(doc: ^Document, t: Token, min_room: int, allocator: runtime.Allocator) -> (s: string, owned: []u8, status: Text_Decode_Status) {
	room := text_room_token(doc, t)
	if room <= min_room {
		return "", nil, .Undecodable
	}
	mem_buf, err := alloc_exact(room, 1, allocator)
	if err != nil {
		return "", nil, .Out_Of_Memory
	}
	decoded, ok := node_text_token(doc, t, mem_buf)
	if !ok {
		delete(mem_buf, allocator)
		return "", nil, .Undecodable
	}
	if !aliases_buf(decoded, mem_buf) {
		delete(mem_buf, allocator)
		return decoded if len(decoded) > 0 else "", nil, .Ok
	}
	return decoded, mem_buf, .Ok
}

// Decodes the text of a scalar node or token, using caller scratch `buf` when it fits or allocating in `allocator`.
// When `owned != nil`, the caller owns `owned` and must free it with `delete(owned, allocator)`.
decode_text :: proc {
	decode_text_token,
	decode_text_node,
}

@(private = "file", require_results)
decode_text_into_token :: #force_inline proc(doc: ^Document, t: Token, scratch: ^[dynamic]u8) -> (s: string, status: Text_Decode_Status) {
	if decoded, ok := node_text_token(doc, t, scratch[:]); ok {
		return decoded, .Ok
	}
	return decode_text_into_grow(doc, t, scratch)
}

@(private = "file", require_results)
decode_text_into_node :: #force_inline proc(doc: ^Document, at: Node_Index, scratch: ^[dynamic]u8) -> (s: string, status: Text_Decode_Status) #no_bounds_check {
	if doc == nil || uint(at) >= uint(len(doc.nodes)) {
		return "", .Undecodable
	}
	return decode_text_into_token(doc, doc.nodes[at], scratch)
}

@(private = "file", cold, require_results)
decode_text_into_grow :: #force_no_inline proc(doc: ^Document, t: Token, scratch: ^[dynamic]u8) -> (s: string, status: Text_Decode_Status) {
	room := text_room_token(doc, t)
	if room <= len(scratch^) {
		return "", .Undecodable
	}
	doubled := max(int) if len(scratch^) > max(int) / 2 else len(scratch^) * 2
	grown := max(room, doubled, 256)
	if non_zero_resize(scratch, grown) != nil && non_zero_resize(scratch, room) != nil {
		return "", .Out_Of_Memory
	}
	if len(scratch^) < room {
		return "", .Out_Of_Memory
	}
	if decoded, ok := node_text_token(doc, t, scratch[:]); ok {
		return decoded, .Ok
	}
	return "", .Undecodable
}

// Decodes the text of a scalar node or token, borrowing directly when unescaped, else writing into `scratch`
// (growing `scratch` only when needed; `scratch` must be non-nil and retains its grown length across calls).
decode_text_into :: proc {
	decode_text_into_token,
	decode_text_into_node,
}

// Shrinks an allocated buffer `buf` to exact length `w` (`0 < w <= len(buf)`) so callers can safely free
// the returned string via `delete(s, allocator)` under sized allocators. Frees `buf` on allocation failure.
@(private = "file", require_results)
shrink_string :: proc(buf: []u8, w: int, allocator: runtime.Allocator) -> (string, bool) {
	if w == len(buf) {
		return string(buf), true
	}
	cur := buf
	if shrunk, err := runtime.non_zero_mem_resize(raw_data(buf), len(buf), w, 1, allocator); err == nil {
		if len(shrunk) == w {
			return string(shrunk), true
		}
		if len(shrunk) < w {
			delete(shrunk, allocator)
			return "", false
		}
		cur = shrunk
	}
	out, err := alloc_exact(w, 1, allocator)
	if err != nil {
		delete(cur, allocator)
		return "", false
	}
	copy(out, cur[:w])
	delete(cur, allocator)
	return string(out), true
}

// Allocates and returns the decoded text of scalar token `t` in `src` (freed via `delete`).
// Unlike `node_text`, this also loads standalone format state when needed (e.g. an XML DTD for entity references).
@(require_results)
node_text_read :: proc(f: ^Format, src: []u8, t: Node, allocator := context.allocator) -> (s: string, ok: bool) {
	if t.kind > .Plain || t.kind < .Number && t.role != .Key {
		return "", false
	}
	ext: ^Doc_Ext
	if f != nil && f.text_ext != nil && needs_decode(f, t) {
		ext = f.text_ext(src, allocator) or_return
	}
	defer free(ext, allocator)
	format := &ext.format if ext != nil else nil
	stack: [256]u8 = ---
	need := room_of(f, src, t, format)
	if need < 0 {
		return "", false
	}
	buf := stack[:need] if need <= len(stack) else nil
	heap: []u8
	if need > len(stack) {
		err: runtime.Allocator_Error
		heap, err = alloc_exact(need, 1, allocator)
		if err != nil {
			return "", false
		}
		buf = heap
	}
	text, read := text_of(f, src, t, buf, format)
	if !read || len(text) == 0 {
		delete(heap, allocator)
		return "", read
	}
	if heap != nil {
		if raw_data(text) != raw_data(heap) {
			copy(heap, text)
		}
		return shrink_string(heap, len(text), allocator)
	}
	out, err := alloc_exact(len(text), 1, allocator)
	if err != nil {
		return "", false
	}
	copy(out, text)
	return string(out), true
}

// The string value of the markup element whose value is node `at` of `doc`: the text of each of the scalars in its
// subtree (descending only `.Object` nodes, not `.Array`), in document order, made in `allocator`. Empty for `NO_NODE`,
// an out-of-range index, or a null; false when memory is refused, the total size overflows `int`, or a node's text
// cannot be decoded.
@(require_results)
markup_content :: proc(doc: ^Document, at: Node_Index, allocator: runtime.Allocator) -> (text: string, ok: bool) {
	if doc == nil || uint(at) >= uint(len(doc.nodes)) {
		return "", true
	}
	start := u64(at)
	node := doc.nodes[start]
	end := start + 1
	if node.kind == .Object {
		end = min(start + u64(node.n), u64(len(doc.nodes)))
	}
	nodes := doc.nodes[int(start):int(end)]
	size: u64
	for t in nodes {
		if t.role != .Value || t.kind == .Null || t.kind > .Plain {
			continue
		}
		add := u64(t.n)
		if t.n == 0 && (t.kind == .True || t.kind == .False) {
			add = 4 if t.kind == .True else 5
		} else if needs_decode(doc.format, t) {
			room := text_room_token(doc, t)
			if room < 0 {
				return "", false
			}
			add = u64(room)
		}
		if add > u64(max(int)) - size {
			return "", false
		}
		size += add
	}
	if size == 0 {
		return "", true
	}
	buf, err := alloc_exact(int(size), 1, allocator)
	if err != nil {
		return "", false
	}
	w := 0
	for t in nodes {
		if t.role != .Value || t.kind == .Null || t.kind > .Plain {
			continue
		}
		dst := buf[w:]
		if t.n == 0 && (t.kind == .True || t.kind == .False) {
			w += copy(dst, "true" if t.kind == .True else "false")
		} else if needs_decode(doc.format, t) {
			s, read_ok := node_text_token(doc, t, dst)
			if !read_ok || len(s) > len(dst) {
				delete(buf, allocator)
				return "", false
			}
			if len(s) > 0 && raw_data(s) != raw_data(dst) {
				copy(dst, s)
			}
			w += len(s)
		} else {
			// Undecoded text and inferred booleans/numbers read directly as their source bytes.
			w += copy(dst, span_bytes(doc, t.lo, t.n))
		}
	}
	if w == 0 {
		delete(buf, allocator)
		return "", true
	}
	return shrink_string(buf, w, allocator)
}
