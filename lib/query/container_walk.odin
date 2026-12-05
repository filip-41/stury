package query

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "stury:lib/core/tape"

// Container reading, document-node access, cursor traversal, and materialization.

// O(1) element count of a complete, non-overlay, non-grouped container `t`, or false if iteration is required.
fast_container_length :: #force_inline proc(h: ^Heap, t: Value) -> (count: int, ok: bool) #no_bounds_check {
	if t.kind == .Overlay {
		return 0, false
	}
	if t.kind == .Node {
		d := (^Doc_Block)(t.p)
		if d.flags & BLOCK_GROUPS_NAMES != 0 || node_token(t).spelling & tape.CONTAINER_PARTIAL != 0 {
			return 0, false
		}
	}
	cnt := length_of(h, t)
	return cnt, !h.tainted
}

// The number of elements of an array or members of an object, built or a document's, whose distinct keys it counts.
length_of :: proc(h: ^Heap, v: Value) -> int {
	#partial switch v.kind {
	case .Array:
		return int((^Array_Block)(v.p).len)
	case .Object:
		return int((^Object_Block)(v.p).len)
	case .Node:
		d := (^Doc_Block)(v.p)
		n, p, err := tape.length(reader(d), tape.Node_Index(v.n), h.allocator)
		if err != nil {
			// No key table: the member count, which any cursor opened next reports as the same failure.
			_ = fail_memory(h)
			return tape.child_count(&d.doc, tape.Node_Index(v.n), node_token(v))
		}
		note_presence(h, p)
		return n
	case .Overlay:
		return overlay_length(h, v)
	}
	return 0
}

@(private)
reader :: #force_inline proc "contextless" (d: ^Doc_Block) -> tape.Reader {
	return {doc = &d.doc, index = &d.index}
}

// Records that a read reached a value omitted from a partial document.
@(private)
note_presence :: #force_inline proc "contextless" (h: ^Heap, p: tape.Presence) {
	if p == .Not_Loaded {
		h.tainted = true
	}
}

// Whether node `at` of partial document `doc` or any descendant in its subtree is marked `CONTAINER_PARTIAL`.
@(private)
node_has_partial :: #force_inline proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> bool #no_bounds_check {
	if intrinsics.expect(doc.partial == nil, true) {
		return false
	}
	return node_has_partial_slow(doc, at)
}

@(private = "file", cold)
node_has_partial_slow :: #force_no_inline proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> bool #no_bounds_check {
	if int(at) >= len(doc.nodes) {
		return false
	}
	t := doc.nodes[at]
	if t.kind < .Array {
		return false
	}
	if t.spelling & tape.CONTAINER_PARTIAL != 0 {
		return true
	}
	end := min(at + tape.Node_Index(t.n), tape.Node_Index(len(doc.nodes)))
	for i := at + 1; i < end; i += 1 {
		n := doc.nodes[i]
		if n.kind >= .Array && n.spelling & tape.CONTAINER_PARTIAL != 0 {
			return true
		}
	}
	return false
}

// Whether `v` is or contains a partial document container (an unloaded subtree that must not be emitted whole).
value_has_partial :: #force_inline proc "contextless" (v: Value) -> bool {
	if v.kind < .Array {
		return false
	}
	if v.kind == .Node {
		return node_has_partial(&(^Doc_Block)(v.p).doc, tape.Node_Index(v.n))
	}
	b := block_of(v)
	return b != nil && b.flags & BLOCK_HAS_PARTIAL != 0
}

@(private = "file")
token_is_direct_node :: #force_inline proc "contextless" (t: tape.Node) -> bool {
	return t.kind == .Number || t.kind >= .Array || (u8(t.kind) - u8(tape.Kind.Bytes) <= 2 && t.role != .Key && t.spelling & tape.SPELLING_DECODE == 0)
}

@(private = "file")
doc_can_detach :: #force_inline proc "contextless" (d: ^Doc_Block) -> bool {
	return d.flags & BLOCK_CAN_DETACH != 0
}

// Whether JSON decimal text `b` round-trips identically through `f` under shortest-digits formatting
// (preserving `-0`, `-0.0`, `3.0`, `1.50`, exponents, and >15-digit literals as `.Node`).
@(private = "file")
is_canonical_json_double :: proc "contextless" (b: []u8, f: f64) -> bool #no_bounds_check {
	n := len(b)
	if n < 3 || n > 15 || b[n - 1] == '0' {
		return false
	}
	if f == math.trunc(f) || math.is_nan(f) || math.is_inf(f) {
		return false
	}
	af := abs(f)
	if af < 0.0001 || af >= 1e15 {
		return false
	}
	for c in b {
		if c == 'e' || c == 'E' || c == '+' || c == '_' {
			return false
		}
	}
	return true
}

// Materializes a plain scalar node (`null`, `bool`, canonical `i64`/`f64`) into an inline `Value` when
// `h.detach_scalars` is enabled and `d` has no partial/facts/ext metadata, dropping `Doc_Block` retention.
detach_scalar_node :: #force_inline proc "contextless" (h: ^Heap, d: ^Doc_Block, at: tape.Node_Index) -> (res: Value, ok: bool) #no_bounds_check {
	if !h.detach_scalars || !doc_can_detach(d) {
		return {}, false
	}
	t := d.doc.nodes[at]
	#partial switch t.kind {
	case .Null:
		return NULL, true
	case .False:
		return FALSE, true
	case .True:
		return TRUE, true
	case .Number:
		return detach_number_node(d, at, t)
	}
	return {}, false
}

@(private = "file")
detach_number_node :: proc "contextless" (d: ^Doc_Block, at: tape.Node_Index, t: tape.Node) -> (res: Value, ok: bool) #no_bounds_check {
	n, nok := tape.node_number(&d.doc, at)
	if !nok {
		return {}, false
	}
	is_bin := d.doc.format != nil && .Binary in d.doc.format.caps
	#partial switch n.kind {
	case .Int:
		if n.bits == 0 && !is_bin {
			if .Held in d.doc.flags || (t.n > 0 && d.doc.src[t.lo] == '-') {
				return {}, false
			}
		}
		return int_value(i64(n.bits)), true
	case .Float:
		f := transmute(f64)n.bits
		if is_bin {
			if abs(f) >= f64(u64(1) << 53) && f == math.trunc(f) {
				return {}, false
			}
			return double_value(f), true
		}
		if .Held not_in d.doc.flags && is_canonical_json_double(d.doc.src[t.lo:][:t.n], f) {
			return double_value(f), true
		}
	}
	return {}, false
}

// If `x` is a sole-owner `.Node` string keeping an owned `Doc_Block` alive, copies it to a compact `Str_Block`
// and frees the `Doc_Block` immediately. Leaves shared documents (`d.rc > 1`) zero-copy.
@(private)
detach_sole_node_text :: #force_inline proc(h: ^Heap, x: Value) -> Value {
	if intrinsics.expect(h.detach_scalars && x.kind == .Node && x.held, false) {
		return detach_sole_node_text_slow(h, x)
	}
	return x
}

@(private = "file", cold)
detach_sole_node_text_slow :: #force_no_inline proc(h: ^Heap, x: Value) -> Value #no_bounds_check {
	d := (^Doc_Block)(x.p)
	if d.rc != 1 || !d.owned || !doc_can_detach(d) {
		return x
	}
	t := d.doc.nodes[x.n]
	if (t.kind != .String && t.kind != .Plain) || t.spelling & tape.SPELLING_DECODE != 0 {
		return x
	}
	s := string(node_bytes(x))
	doc_bytes := size_of(Doc_Block) + len(d.doc.nodes) * size_of(tape.Node) + (len(d.doc.src) if .Owns_Src in d.doc.flags else 0)
	if len(s) + size_of(Str_Block) + 16 >= doc_bytes {
		return x
	}
	tv, ts := text_value(h, s)
	if ts != .Ok {
		clear_error(h)
		return x
	}
	release(h, x)
	return tv
}

// The value of node `at` of document block `d`. A scalar keeps its document origin when `detach_scalars` is false,
// so every fact and source location of its node reads from it.
@(private, require_results)
node_value :: proc(h: ^Heap, d: ^Doc_Block, at: tape.Node_Index) -> (res: Value, status: Status) #no_bounds_check {
	if dv, ok := detach_scalar_node(h, d, at); ok {
		return dv, .Ok
	}
	t := d.doc.nodes[at]
	if !intrinsics.expect(token_is_direct_node(t), true) {
		keep_doc := !h.detach_scalars || !doc_can_detach(d)
		#partial switch t.kind {
		case .String, .Plain:
			return decoded_text(h, d, at, t.role != .Key && keep_doc)
		case .Bytes:
			if t.role == .Key {
				return decoded_text(h, d, at, false)
			}
			return decoded_bytes(h, d, at, keep_doc)
		}
	}
	d.rc += 1
	return {p = d, n = u32(at), kind = .Node, held = true}, .Ok
}

// Like `node_value`, but always preserves document-origin provenance (used by overlay reads).
@(private, cold, require_results)
node_value_pinned :: #force_no_inline proc(h: ^Heap, d: ^Doc_Block, at: tape.Node_Index) -> (res: Value, status: Status) #no_bounds_check {
	t := d.doc.nodes[at]
	if !intrinsics.expect(token_is_direct_node(t), true) {
		#partial switch t.kind {
		case .String, .Plain:
			return decoded_text(h, d, at, t.role != .Key)
		case .Bytes:
			if t.role == .Key {
				return decoded_text(h, d, at, false)
			}
			return decoded_bytes(h, d, at, true)
		}
	}
	d.rc += 1
	return {p = d, n = u32(at), kind = .Node, held = true}, .Ok
}

// The value of node `at` inside the document of `d`, retaining `d` when a node value is returned.
@(require_results)
node_at :: proc(h: ^Heap, d: ^Doc_Block, at: tape.Node_Index) -> (Value, Status) {
	return node_value(h, d, at)
}

@(private = "file", require_results)
copy_text_maybe_doc :: proc(h: ^Heap, d: ^Doc_Block, origin: tape.Node_Index, s: string, attach_doc: bool) -> (res: Value, status: Status) {
	if !attach_doc {
		return text_value(h, s)
	}
	v, p := make_doc_text(h, d, origin, len(s)) or_return
	runtime.mem_copy_non_overlapping(p, raw_data(s), len(s))
	return v, .Ok
}

// The text of a document token decoded into a string of the heap, optionally retaining `(d, origin)` for facts.
@(private)
token_text_value :: proc(h: ^Heap, d: ^Doc_Block, t: tape.Token, attach_doc := false, origin := tape.NO_NODE) -> (res: Value, status: Status) {
	room := tape.text_room(&d.doc, t)
	if room == 0 {
		return copy_text_maybe_doc(h, d, origin, string(tape.span_bytes(&d.doc, t.lo, t.n)), attach_doc)
	}
	v: Value
	p: [^]u8
	if attach_doc {
		v, p = make_doc_text(h, d, origin, room) or_return
	} else {
		v, p = make_text(h, room) or_return
	}
	s, ok := tape.node_text(&d.doc, t, p[:room])
	if !ok {
		release(h, v)
		return NULL, fail(h, .Parse, .To_Text)
	}
	if raw_data(s) != p {
		if tape.aliases_buf(s, p[:room]) {
			copy(p[:len(s)], s)
			v.n = u32(len(s))
			return v, .Ok
		}
		release(h, v)
		return copy_text_maybe_doc(h, d, origin, s if len(s) > 0 else "", attach_doc)
	}
	v.n = u32(len(s))
	return v, .Ok
}

// Like `token_text_value`, attaching fact origin `(d, fact_idx)` via `BLOCK_HAS_FACT` for `where` provenance.
@(private)
fact_token_text_value :: proc(h: ^Heap, d: ^Doc_Block, t: tape.Token, fact_idx: u32) -> (res: Value, status: Status) {
	copy_fact :: proc(h: ^Heap, d: ^Doc_Block, fact_idx: u32, s: string) -> (res: Value, status: Status) {
		v, p := make_fact_text(h, d, fact_idx, len(s)) or_return
		if len(s) > 0 {
			runtime.mem_copy_non_overlapping(p, raw_data(s), len(s))
		}
		return v, .Ok
	}
	room := tape.text_room(&d.doc, t)
	if room == 0 {
		return copy_fact(h, d, fact_idx, string(tape.span_bytes(&d.doc, t.lo, t.n)))
	}
	v, p := make_fact_text(h, d, fact_idx, room) or_return
	s, ok := tape.node_text(&d.doc, t, p[:room])
	if !ok {
		release(h, v)
		return NULL, fail(h, .Parse, .To_Text)
	}
	if raw_data(s) != p {
		if tape.aliases_buf(s, p[:room]) {
			copy(p[:len(s)], s)
			v.n = u32(len(s))
			return v, .Ok
		}
		release(h, v)
		return copy_fact(h, d, fact_idx, s if len(s) > 0 else "")
	}
	v.n = u32(len(s))
	return v, .Ok
}

// The text of a key or a string node that holds an escape, decoded into a string of the heap.
@(private, cold)
decoded_text :: #force_no_inline proc(h: ^Heap, d: ^Doc_Block, at: tape.Node_Index, attach_doc := false) -> (res: Value, status: Status) #no_bounds_check {
	t := d.doc.nodes[at]
	if t.role == .Key && (t.kind == .String || t.kind == .Plain) && !tape.text_decodes(t) {
		d.rc += 1
		return {p = d, n = u32(at), kind = .Node, held = true}, .Ok
	}
	return token_text_value(h, d, t, attach_doc, at)
}

// The raw bytes of a `.Bytes` value node that requires decoding (e.g. CBOR indefinite byte string or YAML `!!binary`).
@(private, cold)
decoded_bytes :: #force_no_inline proc(h: ^Heap, d: ^Doc_Block, at: tape.Node_Index, attach_doc := false) -> (res: Value, status: Status) #no_bounds_check {
	t := d.doc.nodes[at]
	v := token_text_value(h, d, t, attach_doc, at) or_return
	v.kind = .Bytes
	return v, .Ok
}

// The key of the built object entry or the document member whose key node is `at`, as a string value.
@(require_results)
key_value :: proc(h: ^Heap, d: ^Doc_Block, at: tape.Node_Index) -> (Value, Status) {
	return decoded_text(h, d, at)
}

// Element `i` of an array, from the end when negative, `.Absent` past either end.
@(require_results)
element :: proc(h: ^Heap, v: Value, i: int) -> (res: Value, status: Status) #no_bounds_check {
	if v.kind == .Array {
		items := items_of(v)
		k := i if i >= 0 else len(items) + i
		if k < 0 || k >= len(items) {
			return ABSENT, .Ok
		}
		return retain(items[k]), .Ok
	}
	if intrinsics.expect(v.kind == .Overlay, false) {
		return overlay_element(h, v, i)
	}
	d := (^Doc_Block)(v.p)
	at, p := tape.element(reader(d), tape.Node_Index(v.n), i)
	if p != .Found {
		note_presence(h, p)
		return ABSENT, .Ok
	}
	return node_value(h, d, at)
}

// The value of member `key` of an object, `.Absent` when it has none.
@(require_results)
member :: proc(h: ^Heap, v: Value, key: string) -> (res: Value, status: Status) #no_bounds_check {
	if v.kind == .Object {
		o := (^Object_Block)(v.p)
		k := find_key(o, key)
		return (retain(object_entries(o)[k].value) if k >= 0 else ABSENT), .Ok
	}
	if intrinsics.expect(v.kind == .Overlay, false) {
		return overlay_member(h, v, key)
	}
	d := (^Doc_Block)(v.p)
	if intrinsics.expect(groups_names(d, v.n), false) {
		return group_member(h, d, tape.Node_Index(v.n), key)
	}
	at, p := tape.member(reader(d), tape.Node_Index(v.n), key)
	if p != .Found {
		note_presence(h, p)
		return ABSENT, .Ok
	}
	if dv, ok := detach_scalar_node(h, d, at); ok {
		return dv, .Ok
	}
	if token_is_direct_node(d.doc.nodes[at]) {
		d.rc += 1
		return {p = d, n = u32(at), kind = .Node, held = true}, .Ok
	}
	return node_value(h, d, at)
}

// Whether document object `d`'s node `at` reads its repeated names as one member holding an array, as markup does.
@(private)
groups_names :: #force_inline proc "contextless" (d: ^Doc_Block, at: u32) -> bool #no_bounds_check {
	return d.flags & BLOCK_GROUPS_NAMES != 0 && d.doc.nodes[at].kind == .Object
}

// Member `key` of the markup element at `at` of `d`.
@(private, cold)
group_member :: #force_no_inline proc(h: ^Heap, d: ^Doc_Block, at: tape.Node_Index, key: string) -> (res: Value, status: Status) {
	c, p := tape.named(reader(d), at, key)
	if p != .Found {
		note_presence(h, p)
		return ABSENT, .Ok
	}
	out := ABSENT
	for {
		_, node, q := tape.next_child(reader(d), &c, .Group)
		if q != .Found {
			note_presence(h, q)
			return out, .Ok
		}
		x, s := node_value(h, d, node)
		if s != .Ok {
			release(h, out)
			return ABSENT, s
		}
		out = append_grouped(h, out, x) or_return
	}
}

// Whether an object has member `key`.
has_member :: proc(h: ^Heap, v: Value, key: string) -> bool {
	if v.kind == .Object {
		return find_key((^Object_Block)(v.p), key) >= 0
	}
	if intrinsics.expect(v.kind == .Overlay, false) {
		return overlay_has_member(h, v, key)
	}
	d := (^Doc_Block)(v.p)
	_, p := tape.member(reader(d), tape.Node_Index(v.n), key)
	note_presence(h, p)
	return p == .Found
}

// A walk over the children of an array or object, built or a document's.
Cursor :: struct {
	of:       Value,
	at:       u32,
	h:        ^Heap,
	children: tape.Children,
}

@(require_results)
cursor_open :: proc(h: ^Heap, v: Value) -> (c: Cursor, s: Status) {
	c.of = v
	if v.kind == .Overlay {
		c.of = overlay_built(h, v) or_return
		c.h = h
		return c, .Ok
	}
	if v.kind != .Node {
		return c, .Ok
	}
	d := (^Doc_Block)(v.p)
	p: tape.Presence
	err: runtime.Allocator_Error
	c.children, p, err = tape.children(reader(d), tape.Node_Index(v.n), h.allocator)
	if err != nil {
		return c, fail_memory(h)
	}
	note_presence(h, p)
	if p != .Found {
		c.of = ABSENT
		return c, .Ok
	}
	if groups_names(d, v.n) && !c.children.once {
		tape.destroy_children(&c.children)
		c.of = grouped(h, v) or_return
		c.h = h
	}
	return c, .Ok
}

// The next child: an object's key as a string and its value, an array's element with `.Absent` for its key.
@(require_results)
cursor_next :: proc(h: ^Heap, c: ^Cursor) -> (key, value: Value, more: bool, s: Status) #no_bounds_check {
	#partial switch c.of.kind {
	case .Absent:
		return ABSENT, ABSENT, false, .Ok
	case .Array:
		items := items_of(c.of)
		if int(c.at) >= len(items) {
			return ABSENT, ABSENT, false, .Ok
		}
		c.at += 1
		return ABSENT, retain(items[c.at - 1]), true, .Ok
	case .Object:
		entries := entries_of(c.of)
		if int(c.at) >= len(entries) {
			return ABSENT, ABSENT, false, .Ok
		}
		c.at += 1
		e := entries[c.at - 1]
		return retain(e.key), retain(e.value), true, .Ok
	}
	d := (^Doc_Block)(c.of.p)
	nodes := raw_data(d.doc.nodes)
	cont := nodes[c.children.container]
	if cont.kind == .Array && cont.spelling & tape.CONTAINER_PARTIAL == 0 {
		end := c.children.container + tape.Node_Index(cont.n)
		at := c.children.next
		if at >= end {
			return ABSENT, ABSENT, false, .Ok
		}
		intrinsics.prefetch_read_data(&nodes[at + 64], 3)
		elem := nodes[at]
		c.children.next = at + (tape.Node_Index(elem.n) if elem.kind > .Plain else 1)
		c.children.place += 1
		if v, ok := detach_scalar_node(h, d, at); ok {
			return ABSENT, v, true, .Ok
		}
		if token_is_direct_node(elem) {
			d.rc += 1
			return ABSENT, {p = d, n = u32(at), kind = .Node, held = true}, true, .Ok
		}
		return cursor_next_array_slow(h, d, at)
	}
	if cont.kind == .Object && c.children.once && c.children.keys_n == 0 {
		end := c.children.container + tape.Node_Index(cont.n)
		at := c.children.next
		if at >= end {
			return ABSENT, ABSENT, false, .Ok
		}
		intrinsics.prefetch_read_data(&nodes[at + 64], 3)
		kt, vt := nodes[at], nodes[at + 1]
		val_at := at + 1
		c.children.next = val_at + (tape.Node_Index(vt.n) if vt.kind > .Plain else 1)
		c.children.place += 1
		if kt.role == .Key && u8(kt.kind) - u8(tape.Kind.String) <= 1 && kt.n > 0 && kt.spelling & tape.SPELLING_DECODE == 0 {
			if vv, ok := detach_scalar_node(h, d, val_at); ok {
				d.rc += 1
				return {p = d, n = u32(at), kind = .Node, held = true}, vv, true, .Ok
			}
			if token_is_direct_node(vt) {
				d.rc += 2
				return {p = d, n = u32(at), kind = .Node, held = true}, {p = d, n = u32(val_at), kind = .Node, held = true}, true, .Ok
			}
		}
		return cursor_next_object_slow(h, d, at)
	}
	return cursor_next_node_slow(h, d, &c.children)
}

@(private = "file", cold, require_results)
cursor_next_array_slow :: #force_no_inline proc(h: ^Heap, d: ^Doc_Block, at: tape.Node_Index) -> (key, value: Value, more: bool, s: Status) {
	value = node_value(h, d, at) or_return
	return ABSENT, value, true, .Ok
}

@(private = "file", cold, require_results)
cursor_next_object_slow :: #force_no_inline proc(h: ^Heap, d: ^Doc_Block, at: tape.Node_Index) -> (key, value: Value, more: bool, s: Status) {
	key = key_value(h, d, at) or_return
	value, s = node_value(h, d, at + 1)
	if s != .Ok {
		release(h, key)
		return ABSENT, ABSENT, false, s
	}
	return key, value, true, .Ok
}

@(private = "file", cold, require_results)
cursor_next_node_slow :: #force_no_inline proc(h: ^Heap, d: ^Doc_Block, ch: ^tape.Children) -> (key, value: Value, more: bool, s: Status) #no_bounds_check {
	k, at, p := tape.next_child(reader(d), ch)
	if p != .Found {
		note_presence(h, p)
		return ABSENT, ABSENT, false, .Ok
	}
	if k != tape.NO_NODE {
		key = key_value(h, d, k) or_return
	} else if ch.keys_n != 0 {
		key = token_text_value(h, d, tape.cell_key(reader(d), ch^)) or_return
	}
	value, s = node_value(h, d, at)
	if s != .Ok {
		release(h, key)
		return ABSENT, ABSENT, false, s
	}
	return key, value, true, .Ok
}

cursor_close :: proc(c: ^Cursor) {
	if c.h != nil {
		release(c.h, c.of)
	} else if c.of.kind == .Node {
		tape.destroy_children(&c.children)
	}
	c^ = {}
}

// A built object of the markup element `v`'s children, a repeated name one member that holds an array of its children.
@(private, require_results)
grouped :: #force_no_inline proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	d := (^Doc_Block)(v.p)
	out := make_object(h, length_of(h, v)) or_return
	defer if status != .Ok {
		release(h, out)
	}
	c, p, err := tape.children(reader(d), tape.Node_Index(v.n), h.allocator)
	if err != nil {
		return NULL, fail_memory(h)
	}
	defer tape.destroy_children(&c)
	note_presence(h, p)
	if p != .Found {
		return out, .Ok
	}
	for {
		k, at, q := tape.next_child(reader(d), &c, .Group)
		if q != .Found {
			note_presence(h, q)
			return out, .Ok
		}
		key := key_value(h, d, k) or_return
		x, s := node_value(h, d, at)
		if s != .Ok {
			release(h, key)
			return NULL, s
		}
		i := find_key((^Object_Block)(out.p), text_of(key))
		if i < 0 {
			object_put_fresh(h, &out, key, x) or_return
			continue
		}
		release(h, key)
		ob := (^Object_Block)(out.p)
		entry := &object_entries(ob)[i]
		prev := entry.value
		entry.value = NULL
		merged := append_grouped(h, prev, x) or_return
		entry.value = merged
		ob.flags |= BLOCK_HAS_HELD | BLOCK_HAS_CONTAINER
		if value_has_partial(merged) {
			ob.flags |= BLOCK_HAS_PARTIAL
		}
	}
}

// A built copy of document container `v`'s children, one level.
@(require_results)
built :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	if v.kind == .Overlay {
		return overlay_built(h, v)
	}
	if v.kind != .Node {
		return retain(v), .Ok
	}
	if groups_names((^Doc_Block)(v.p), v.n) {
		return grouped(h, v)
	}
	d := (^Doc_Block)(v.p)
	node := d.doc.nodes[v.n]
	n := length_of(h, v)
	array := node.kind == .Array
	out: Value
	if array {
		out = make_array(h, n) or_return
	} else {
		out = make_object(h, n) or_return
	}
	defer if status != .Ok {
		release(h, out)
	}
	if array && d.doc.ext == nil && node.spelling & tape.CONTAINER_PARTIAL == 0 {
		nodes := raw_data(d.doc.nodes)
		at := tape.Node_Index(v.n) + 1
		end := tape.Node_Index(v.n) + tape.Node_Index(node.n)
		dst := (^Array_Block)(out.p)
		raw_dst := ([^]Value)(uintptr(dst) + size_of(Array_Block))
		k := u32(0)
		direct_refs := u32(0)
		flags := u8(0)
		for at < end {
			elem := nodes[at]
			next := at + (tape.Node_Index(elem.n) if elem.kind > .Plain else 1)
			if token_is_direct_node(elem) {
				raw_dst[k] = {p = d, n = u32(at), kind = .Node, held = true}
				direct_refs += 1
				flags |= BLOCK_HAS_HELD | BLOCK_HAS_CONTAINER
			} else {
				x, s := node_value(h, d, at)
				if s != .Ok {
					d.rc += direct_refs
					dst.len, dst.flags = k, flags
					return NULL, s
				}
				raw_dst[k] = x
				if x.held {
					flags |= BLOCK_HAS_HELD
				}
				if x.kind >= .Array {
					flags |= BLOCK_HAS_CONTAINER
				}
			}
			k += 1
			at = next
		}
		d.rc += direct_refs
		if d.doc.partial != nil {
			for i in 0 ..< k {
				if value_has_partial(raw_dst[i]) {
					flags |= BLOCK_HAS_PARTIAL
					break
				}
			}
		}
		dst.len, dst.flags = k, flags
		return out, .Ok
	}
	c := cursor_open(h, v) or_return
	defer cursor_close(&c)
	for {
		k, x, more := cursor_next(h, &c) or_return
		if !more {
			return out, .Ok
		}
		if array {
			append_owned(h, &out, x) or_return
		} else {
			object_put_fresh(h, &out, k, x) or_return
		}
	}
}

// A copy of `v` that reads no document: every container built, every number and string a value of its own. No recursion.
@(require_results)
built_deep :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	Frame :: struct {
		from, out, key: Value,
		c:              Cursor,
	}
	drop_f :: proc(h: ^Heap, f: ^Frame) {
		cursor_close(&f.c)
		release(h, f.out)
		release(h, f.key)
		release(h, f.from)
	}
	push_f :: proc(h: ^Heap, frames: ^[dynamic]Frame, from, key: Value) -> Status {
		n := length_of(h, from)
		out: Value
		s: Status
		if type_of(from) == .Array {
			out, s = make_array(h, n)
		} else {
			out, s = make_object(h, n)
		}
		c: Cursor
		if s == .Ok {
			c, s = cursor_open(h, from)
		}
		f := Frame{from = from, out = out, key = key, c = c}
		if s != .Ok {
			drop_f(h, &f)
			return s
		}
		if _, aerr := append(frames, f); aerr != nil {
			drop_f(h, &f)
			return fail_memory(h)
		}
		return .Ok
	}
	put_into :: proc(h: ^Heap, f: ^Frame, k, val: Value) -> Status {
		return append_owned(h, &f.out, val) if f.out.kind == .Array else object_put_fresh(h, &f.out, k, val)
	}
	scalar :: proc(h: ^Heap, x: Value) -> (Value, Status) {
		if x.kind == .Node || x.kind == .Overlay {
			#partial switch type_of(x) {
			case .Null:
				return NULL, .Ok
			case .False:
				return FALSE, .Ok
			case .True:
				return TRUE, .Ok
			}
		}
		if is_text(x) {
			return text_value(h, text_of(x))
		}
		if is_bytes(x) {
			return bytes_value(h, bytes_of(x))
		}
		if x.kind == .Big {
			return big_clone(h, x)
		}
		if is_number(x) {
			return number_of(h, x)
		}
		return retain(x), .Ok
	}
	if t := type_of(v); t != .Array && t != .Object {
		return scalar(h, v)
	}
	frames, ferr := make([dynamic]Frame, 0, 8, h.allocator)
	if ferr != nil {
		return NULL, fail_memory(h)
	}
	defer {
		for &f in frames {
			drop_f(h, &f)
		}
		delete(frames)
	}
	push_f(h, &frames, retain(v), ABSENT) or_return
	for {
		f := &frames[len(frames) - 1]
		k, x, more := cursor_next(h, &f.c) or_return
		if !more {
			done := pop(&frames)
			cursor_close(&done.c)
			release(h, done.from)
			if len(frames) == 0 {
				return done.out, .Ok
			}
			put_into(h, &frames[len(frames) - 1], done.key, done.out) or_return
			continue
		}
		if f.out.kind == .Object {
			ck, ks := text_value(h, text_of(k))
			release(h, k)
			if ks != .Ok {
				release(h, x)
				return NULL, ks
			}
			k = ck
		}
		if t := type_of(x); t == .Array || t == .Object {
			if len(frames) > depth_limit(h) {
				release(h, k)
				release(h, x)
				return NULL, fail(h, .Depth, .None)
			}
			push_f(h, &frames, x, k) or_return
			continue
		}
		y, copied := scalar(h, x)
		release(h, x)
		if copied != .Ok {
			release(h, k)
			return NULL, copied
		}
		put_into(h, f, k, y) or_return
	}
}
