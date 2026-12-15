package query

import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Strings and byte strings: predicates, raw accessors, block constructors, concatenation, append, and hashing.

is_text :: #force_inline proc "contextless" (v: Value) -> bool {
	if v.kind == .String {
		return true
	}
	if v.kind == .Node {
		return node_is_text(node_token(v))
	}
	return v.kind == .Overlay && overlay_type(v) == .String
}

@(private)
node_is_text :: #force_inline proc "contextless" (t: tape.Node) -> bool {
	return t.kind == .String || t.kind == .Plain
}

is_bytes :: #force_inline proc "contextless" (v: Value) -> bool {
	if v.kind == .Bytes {
		return true
	}
	if v.kind == .Node {
		return node_token(v).kind == .Bytes
	}
	return v.kind == .Overlay && overlay_type(v) == .Bytes
}

// The raw bytes of byte string `v`, which live as long as `v`.
bytes_of :: #force_inline proc "contextless" (v: Value) -> []u8 {
	if v.kind == .Bytes {
		return v.s[:v.n]
	}
	if v.kind == .Overlay {
		u := overlay_unwrap_scalar(v)
		if u.kind == .Bytes {
			return u.s[:u.n]
		}
		if u.kind == .Node {
			return node_bytes(u)
		}
		return nil
	}
	if v.kind != .Node || v.p == nil {
		return nil
	}
	return node_bytes(v)
}

// The bytes of string `v`, which live as long as `v`.
text_of :: #force_inline proc "contextless" (v: Value) -> string {
	if v.kind == .String {
		return string(v.s[:v.n])
	}
	if v.kind == .Overlay {
		u := overlay_unwrap_scalar(v)
		if u.kind == .String {
			return string(u.s[:u.n])
		}
		if u.kind == .Node {
			return string(node_bytes(u))
		}
		return ""
	}
	if v.kind != .Node || v.p == nil {
		return ""
	}
	return string(node_bytes(v))
}

// The raw UTF-8 bytes of `v` when it is a plain, undecoded string value (not an object key or escaped node).
plain_text_of :: #force_inline proc "contextless" (v: Value) -> (string, bool) #no_bounds_check {
	if v.kind == .String {
		return string(v.s[:v.n]), true
	}
	if v.kind == .Node && v.p != nil {
		t := node_token(v)
		if (t.kind == .String || t.kind == .Plain) && t.role != .Key && (t.spelling & tape.SPELLING_DECODE) == 0 {
			return string(node_bytes(v)), true
		}
	}
	return "", false
}

// The token of node value `v`. Read where the node is in hand: the reader that gave it reached it.
@(private)
node_token :: #force_inline proc "contextless" (v: Value) -> tape.Node #no_bounds_check {
	d := (^Doc_Block)(v.p)
	return d.doc.nodes[v.n]
}

// The bytes of scalar node `v` in its text: a number's literal, a string's text when it holds no escape.
@(private)
node_bytes :: #force_inline proc "contextless" (v: Value) -> []u8 {
	d := (^Doc_Block)(v.p)
	t := node_token(v)
	return tape.span_bytes(&d.doc, t.lo, t.n)
}

// A string of `n` bytes the caller fills at the pointer returned, in a block of at least `room` bytes.
@(require_results)
make_text :: proc(h: ^Heap, n: int, room := 0) -> (Value, [^]u8, Status) {
	want := max(n, room)
	if n < 0 || u64(n) > u64(max(u32)) || want > max(int) - size_of(Str_Block) - 7 {
		return NULL, nil, fail(h, .Range, .To_Text)
	}
	raw_size := (size_of(Str_Block) + want + 7) & ~int(7)
	size := block_room(raw_size)
	b, s := alloc_block(h, size)
	if s != .Ok {
		return NULL, nil, s
	}
	x := (^Str_Block)(b)
	x.cap = u32(size - size_of(Str_Block))
	bytes := ([^]u8)(uintptr(x) + size_of(Str_Block))
	return {s = bytes, n = u32(n), kind = .String, held = true}, bytes, .Ok
}

// Allocates a `Str_Block` of `n` bytes with a retained tail `^Doc_Block` slot tagged by `origin_flag`.
@(private, require_results)
make_origin_text :: proc(h: ^Heap, d: ^Doc_Block, idx: u32, n: int, origin_flag: u8) -> (Value, [^]u8, Status) {
	if n < 0 || n > max(int) - size_of(^Doc_Block) - 7 {
		return NULL, nil, fail(h, .Range, .To_Text)
	}
	room := ((n + 7) & ~int(7)) + size_of(^Doc_Block)
	v, p, s := make_text(h, n, room)
	if s != .Ok {
		return NULL, nil, s
	}
	sb := (^Str_Block)(block_of(v))
	sb.flags |= origin_flag
	sb.node = idx
	d.rc += 1
	str_doc_slot(sb)^ = d
	return v, p, .Ok
}

// A copy of `s` the run owns.
@(require_results)
text_value :: proc(h: ^Heap, s: string) -> (res: Value, status: Status) {
	v, p, st := make_text(h, len(s))
	if st != .Ok {
		return NULL, st
	}
	runtime.mem_copy_non_overlapping(p, raw_data(s), len(s))
	return v, .Ok
}

// A byte string of `n` bytes the caller fills at the pointer returned, in a block of at least `room` bytes.
@(require_results)
make_bytes :: proc(h: ^Heap, n: int, room := 0) -> (Value, [^]u8, Status) {
	v, p, st := make_text(h, n, room)
	if st != .Ok {
		return NULL, nil, st
	}
	v.kind = .Bytes
	return v, p, .Ok
}

// A copy of byte slice `b` the run owns.
@(require_results)
bytes_value :: proc(h: ^Heap, b: []u8) -> (res: Value, status: Status) {
	v, p, st := make_bytes(h, len(b))
	if st != .Ok {
		return NULL, st
	}
	if len(b) > 0 {
		runtime.mem_copy_non_overlapping(p, raw_data(b), len(b))
	}
	return v, .Ok
}

@(private = "file", require_results)
concat_raw :: proc(h: ^Heap, a, b: Value, x, y: []u8, kind: Kind) -> (res: Value, status: Status) {
	if len(y) == 0 {
		return retain(a), .Ok
	}
	if len(x) == 0 {
		return retain(b), .Ok
	}
	v, p, st := make_text(h, len(x) + len(y))
	if st != .Ok {
		return NULL, st
	}
	v.kind = kind
	runtime.mem_copy_non_overlapping(p, raw_data(x), len(x))
	runtime.mem_copy_non_overlapping(p[len(x):], raw_data(y), len(y))
	return v, .Ok
}

// `a` followed by `b`, both byte strings.
@(require_results)
bytes_concat :: proc(h: ^Heap, a, b: Value) -> (Value, Status) {
	return concat_raw(h, a, b, bytes_of(a), bytes_of(b), .Bytes)
}

// `a` followed by `b`, both strings.
@(require_results)
text_concat :: proc(h: ^Heap, a, b: Value) -> (Value, Status) {
	return concat_raw(h, a, b, transmute([]u8)text_of(a), transmute([]u8)text_of(b), .String)
}

// Appends the bytes `b` to the string `acc^` owns, in place when it holds its block alone and the block has room,
// growing it by doubling when alone, else into a new string that replaces it.
@(require_results)
text_append :: proc(h: ^Heap, acc: ^Value, b: string) -> Status {
	if len(b) == 0 {
		return .Ok
	}
	v := acc^
	n := int(v.n)
	if v.kind == .String && unique(v) {
		x := (^Str_Block)(block_of(v))
		if x.flags & BLOCK_HAS_ORIGIN == 0 && n + len(b) <= int(x.cap) {
			runtime.mem_copy_non_overlapping(v.s[n:], raw_data(b), len(b))
			acc.n = u32(n + len(b))
			return .Ok
		}
	}
	a := text_of(v)
	w, p, s := make_text(h, len(a) + len(b), 2 * (len(a) + len(b)) if v.kind == .String && unique(v) else 0)
	if s != .Ok {
		return s
	}
	runtime.mem_copy_non_overlapping(p, raw_data(a), len(a))
	runtime.mem_copy_non_overlapping(p[len(a):], raw_data(b), len(b))
	release(h, v)
	acc^ = w
	return .Ok
}

// Keyed 64-bit hash of the bytes of `s`, FNV-1a widened by a final mix.
@(private)
hash_text :: proc "contextless" (s: string, seed: u64 = 0) -> u64 {
	x := u64(0xCBF29CE484222325) ~ seed
	for c in transmute([]u8)s {
		x = (x ~ u64(c)) * 0x100000001B3
	}
	return spell.mix64(x)
}

// Keyed 64-bit hash of raw byte string `b`, domain-separated from `hash_text`.
@(private)
hash_bytes :: proc "contextless" (b: []u8, seed: u64 = 0) -> u64 {
	x := u64(0xCBF29CE484222325) ~ 0x9E3779B97F4A7C15 ~ seed
	for c in b {
		x = (x ~ u64(c)) * 0x100000001B3
	}
	return spell.mix64(x)
}
