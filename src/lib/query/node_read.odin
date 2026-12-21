package query

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "stury:lib/core/tape"

// Document-node reading, detachment, length, element, and member accessors.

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
		n, p, err := tape.length(reader(d), tape.Node_Index(v.n), heap_allocator(h))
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

// Whether a tape token can be returned directly as a `.Node` value without decoding or detaching.
token_is_direct_node :: #force_inline proc "contextless" (t: tape.Node) -> bool {
	return t.kind <= .Number || t.kind >= .Array || (u8(t.kind) - u8(tape.Kind.Bytes) <= 2 && t.role != .Key && t.spelling & tape.SPELLING_DECODE == 0)
}

@(private)
is_plain_key_token :: #force_inline proc "contextless" (kt: tape.Token) -> bool {
	return kt.role == .Key && u8(kt.kind) - u8(tape.Kind.String) <= 1 && kt.n > 0 && kt.spelling & tape.SPELLING_DECODE == 0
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

// Materializes a plain scalar node (`null`, `bool`, `i64`, `f64`) into an inline `Value` when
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
			if math.is_nan(f) || math.is_inf(f) || (abs(f) >= f64(u64(1) << 53) && f == math.trunc(f)) {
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
// and frees the `Doc_Block` immediately. Leaves shared documents (`d.rc > 1`) borrowed.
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
	if h.err.kind != .None || d.rc != 1 || !d.owned || !doc_can_detach(d) {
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

@(private = "file", require_results)
node_value_raw :: #force_inline proc(h: ^Heap, d: ^Doc_Block, at: tape.Node_Index, keep_doc: bool) -> (res: Value, status: Status) #no_bounds_check {
	t := d.doc.nodes[at]
	if !intrinsics.expect(token_is_direct_node(t), true) {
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

// The value of node `at` of document block `d`, retaining `d` when a node value is returned.
// A scalar keeps its document origin when `detach_scalars` is false, so every fact and source location reads from it.
@(require_results)
node_at :: proc(h: ^Heap, d: ^Doc_Block, at: tape.Node_Index) -> (res: Value, status: Status) #no_bounds_check {
	if dv, ok := detach_scalar_node(h, d, at); ok {
		return dv, .Ok
	}
	return node_value_raw(h, d, at, !h.detach_scalars || !doc_can_detach(d))
}

// Like `node_at`, but always preserves document-origin provenance (used by overlay reads).
@(private, cold, require_results)
node_value_pinned :: #force_no_inline proc(h: ^Heap, d: ^Doc_Block, at: tape.Node_Index) -> (res: Value, status: Status) #no_bounds_check {
	return node_value_raw(h, d, at, true)
}

// A copy of `s` owned by `h`, retaining document-node origin `(d, at)` for `--where` and `--path-out`
// provenance when `d != nil` and `at` is a valid node index (unless `h.detach_scalars && doc_can_detach(d)`).
@(require_results)
copy_text_origin :: proc(h: ^Heap, d: ^Doc_Block, at: tape.Node_Index, s: string) -> (res: Value, status: Status) {
	if d == nil || at == tape.NO_NODE || uint(at) >= uint(len(d.doc.nodes)) || (h.detach_scalars && doc_can_detach(d)) {
		return text_value(h, s)
	}
	return copy_text_with_origin(h, d, u32(at), s, BLOCK_HAS_DOC)
}

@(private = "file", require_results)
copy_text_with_origin :: proc(h: ^Heap, d: ^Doc_Block, idx: u32, s: string, origin_flag: u8) -> (res: Value, status: Status) {
	if origin_flag == 0 {
		return text_value(h, s)
	}
	v, p := make_origin_text(h, d, idx, len(s), origin_flag) or_return
	if len(s) > 0 {
		runtime.mem_copy_non_overlapping(p, raw_data(s), len(s))
	}
	return v, .Ok
}

@(private = "file", require_results)
token_text_origin :: proc(h: ^Heap, d: ^Doc_Block, t: tape.Token, origin_flag: u8, origin_idx: u32) -> (res: Value, status: Status) {
	room := tape.text_room(&d.doc, t)
	if room == 0 {
		return copy_text_with_origin(h, d, origin_idx, string(tape.span_bytes(&d.doc, t.lo, t.n)), origin_flag)
	}
	v: Value
	p: [^]u8
	if origin_flag != 0 {
		v, p = make_origin_text(h, d, origin_idx, room, origin_flag) or_return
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
		return copy_text_with_origin(h, d, origin_idx, s, origin_flag)
	}
	v.n = u32(len(s))
	return v, .Ok
}

// The text of a document token decoded into a string of the heap, optionally retaining `(d, origin)` for facts.
@(private)
token_text_value :: proc(h: ^Heap, d: ^Doc_Block, t: tape.Token, attach_doc := false, origin := tape.NO_NODE) -> (Value, Status) {
	return token_text_origin(h, d, t, BLOCK_HAS_DOC if attach_doc else 0, u32(origin))
}

// Like `token_text_value`, attaching fact origin `(d, fact_idx)` via `BLOCK_HAS_FACT` for `where` provenance.
fact_token_text_value :: proc(h: ^Heap, d: ^Doc_Block, t: tape.Token, fact_idx: u32) -> (Value, Status) {
	return token_text_origin(h, d, t, BLOCK_HAS_FACT, fact_idx)
}

// The text of a key or a string node that holds an escape, decoded into a string of the heap.
@(private = "file", cold)
decoded_text :: #force_no_inline proc(h: ^Heap, d: ^Doc_Block, at: tape.Node_Index, attach_doc := false) -> (res: Value, status: Status) #no_bounds_check {
	t := d.doc.nodes[at]
	if t.role == .Key && (t.kind == .String || t.kind == .Plain) && !tape.text_decodes(t) {
		d.rc += 1
		return {p = d, n = u32(at), kind = .Node, held = true}, .Ok
	}
	return token_text_value(h, d, t, attach_doc, at)
}

// The raw bytes of a `.Bytes` value node that requires decoding (e.g. CBOR indefinite byte string or YAML `!!binary`).
@(private = "file", cold)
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
	return node_at(h, d, at)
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
	return node_at(h, d, at)
}

// Hot-path object-member lookup parameterized by `$retain_node`. When `$retain_node == false`,
// returns a borrowed `.Node` (or inline scalar / borrowed built-object entry) with zero refcount traffic;
// callers must release `val` iff `owned` is true.
@(require_results)
member_fast :: #force_inline proc(
	h: ^Heap,
	base: Value,
	key: string,
	$retain_node: bool,
) -> (val: Value, owned: bool, st: Status) #no_bounds_check {
	if base.kind == .Object {
		o := (^Object_Block)(base.p)
		k := find_key(o, key)
		if k < 0 {
			return ABSENT, false, .Ok
		}
		v := object_entries(o)[k].value
		when retain_node {
			return retain(v), true, .Ok
		} else {
			return v, false, .Ok
		}
	}
	if intrinsics.expect(base.kind == .Overlay, false) {
		v, s := overlay_member(h, base, key)
		return v, v.kind != .Absent && s == .Ok, s
	}
	d := (^Doc_Block)(base.p)
	if intrinsics.expect(groups_names(d, base.n), false) {
		v, s := group_member(h, d, tape.Node_Index(base.n), key)
		return v, v.kind != .Absent && s == .Ok, s
	}
	at, p := tape.member(reader(d), tape.Node_Index(base.n), key)
	if p != .Found {
		note_presence(h, p)
		return ABSENT, false, .Ok
	}
	t := d.doc.nodes[at]
	when retain_node {
		if dv, ok := detach_scalar_node(h, d, at); ok {
			return dv, true, .Ok
		}
		if token_is_direct_node(t) {
			d.rc += 1
			return {p = d, n = u32(at), kind = .Node, held = true}, true, .Ok
		}
		v, s := node_at(h, d, at)
		return v, s == .Ok, s
	} else {
		if token_is_direct_node(t) {
			return {p = d, n = u32(at), kind = .Node}, false, .Ok
		}
		#partial switch t.kind {
		case .Null:  return NULL, false, .Ok
		case .False: return FALSE, false, .Ok
		case .True:  return TRUE, false, .Ok
		}
		v, s := node_at(h, d, at)
		return v, s == .Ok, s
	}
}

// Whether document object `d`'s node `at` reads its repeated names as one member holding an array, as markup does.
@(private)
groups_names :: #force_inline proc "contextless" (d: ^Doc_Block, at: u32) -> bool #no_bounds_check {
	return d.flags & BLOCK_GROUPS_NAMES != 0 && d.doc.nodes[at].kind == .Object
}

@(private)
walk_group_member :: proc(
	h: ^Heap,
	d: ^Doc_Block,
	at: tape.Node_Index,
	key: string,
	ctx: $C,
	on_node: proc(h: ^Heap, ctx: C, node: tape.Node_Index, out: Value) -> (val: Value, done: bool, status: Status),
) -> (res: Value, status: Status) {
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
		x, done, s := on_node(h, ctx, node, out)
		if s != .Ok {
			release(h, out)
			return ABSENT, s
		}
		if done {
			return x, .Ok
		}
		out = append_grouped(h, out, x) or_return
	}
}

// Member `key` of the markup element at `at` of `d`.
@(private = "file", cold)
group_member :: #force_no_inline proc(h: ^Heap, d: ^Doc_Block, at: tape.Node_Index, key: string) -> (res: Value, status: Status) {
	return walk_group_member(h, d, at, key, d, proc(h: ^Heap, d: ^Doc_Block, node: tape.Node_Index, _: Value) -> (Value, bool, Status) {
		x, s := node_at(h, d, node)
		return x, false, s
	})
}

// Whether an object has member `key`.
has_member :: proc(h: ^Heap, v: Value, key: string) -> bool {
	if v.kind == .Object {
		return find_key((^Object_Block)(v.p), key) >= 0
	}
	if intrinsics.expect(v.kind == .Overlay, false) {
		return overlay_has_member(v, key)
	}
	d := (^Doc_Block)(v.p)
	_, p := tape.member(reader(d), tape.Node_Index(v.n), key)
	note_presence(h, p)
	return p == .Found
}
