package query

import "base:intrinsics"
import "core:math/big"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// The values every query language evaluates over: absent, null, booleans, exact integers, doubles, strings, byte
// strings, arrays and objects. A value is 16 bytes. A string, byte string, big integer and built container live in a
// block of the `Heap` with a reference count, so a value is copied by `retain` and given up by `release`, and a
// container held once is changed in place. A value read out of a document stays a node of it, holding the document's
// block, until it is changed.

// How a value is held.
Kind :: enum u8 {
	Absent, // no value: a member or element a read did not find
	Null,
	False,
	True,
	Int, // `i`
	Double, // `f`
	Big, // an integer past `i64`, `p` a `^Big_Block`
	String, // `s[:n]`, in a `Str_Block` when `held`, else borrowed from memory that outlives the run
	Bytes, // `s[:n]`, in a `Str_Block` when `held`, else borrowed from memory that outlives the run
	Array, // `p` a `^Array_Block`
	Object, // `p` a `^Object_Block`
	Node, // node `n` of the document of the `^Doc_Block` at `p`: a number, a string/bytes with no escape, or a container
	Overlay, // handle slot `n` of the `^Overlay_Block` at `p`
}

// What a value is, whatever holds it, in no language's order.
Type :: enum u8 {
	Absent,
	Null,
	False,
	True,
	Number,
	String,
	Bytes,
	Array,
	Object,
}

Value :: struct {
	using _: struct #raw_union {
		i: i64,
		f: f64,
		p: rawptr,
		s: [^]u8,
	},
	n:       u32, // a string's length, a node's index
	kind:    Kind,
	// The value holds a reference on its block, given up by `release`. A value with no block, or whose block outlives
	// the run (a program's constant), holds none.
	held:    bool,
	// A mark the caller may set and the engine carries with the value and never reads.
	mark:    u16,
}

#assert(size_of(Value) == 16)

ABSENT :: Value{}
NULL :: Value{kind = .Null}
TRUE :: Value{kind = .True}
FALSE :: Value{kind = .False}

int_value :: #force_inline proc "contextless" (i: i64) -> Value {
	return {i = i, kind = .Int}
}

double_value :: #force_inline proc "contextless" (f: f64) -> Value {
	return {f = f, kind = .Double}
}

bool_value :: #force_inline proc "contextless" (b: bool) -> Value {
	return TRUE if b else FALSE
}

// A string of bytes the run does not own, which outlive every value made of them.
text_borrowed :: #force_inline proc "contextless" (s: string) -> Value {
	when size_of(int) > 4 {
		if len(s) > int(max(u32)) {
			intrinsics.trap()
		}
	}
	return {s = raw_data(s), n = u32(len(s)), kind = .String}
}

// A byte slice the run does not own, which outlives every value made of it.
bytes_borrowed :: #force_inline proc "contextless" (b: []u8) -> Value {
	when size_of(int) > 4 {
		if len(b) > int(max(u32)) {
			intrinsics.trap()
		}
	}
	return {s = raw_data(b), n = u32(len(b)), kind = .Bytes}
}

@(private)
BLOCK_HAS_HELD :: u8(1)
@(private)
BLOCK_HAS_CONTAINER :: u8(2)
@(private)
BLOCK_HAS_PARTIAL :: u8(4)
@(private)
BLOCK_HAS_DOC :: u8(8) // `Str_Block` carries a retained `^Doc_Block` at its tail and `node` in its header
@(private)
BLOCK_SYNTHETIC :: u8(16) // `Doc_Block` parsed from a synthetic string (e.g. `fromjson`), not an input document

@(private)
BLOCK_GROUPS_NAMES :: u8(32) // `Doc_Block`'s format reads a repeated name as one member holding an array

@(private)
BLOCK_CAN_DETACH :: u8(64) // `Doc_Block` has no partial/facts/ext/style/date metadata; scalars may detach inline

@(private)
BLOCK_HAS_FACT :: u8(128) // `Str_Block` carries a retained `^Doc_Block` at its tail and fact index in `node` (position only)

@(private)
BLOCK_HAS_ORIGIN :: BLOCK_HAS_DOC | BLOCK_HAS_FACT

// The header of every block a value holds.
Block :: struct {
	rc:        u32,
	class:     u8, // its size class in the heap, `DIRECT` for one allocated on its own
	flags:     u8, // `BLOCK_HAS_HELD`, `BLOCK_HAS_CONTAINER`, `BLOCK_HAS_PARTIAL`, `BLOCK_HAS_DOC`, `BLOCK_HAS_FACT`
	slot_log2: u8, // for `Object_Block`: log2(slot_count), 0 when no table
	seeded:    bool, // for `Object_Block`: `seed: u64` follows `slots` when true
}

@(private)
Str_Block :: struct {
	using block: Block,
	cap:         u32, // the bytes after the header (including tail `^Doc_Block` when `BLOCK_HAS_DOC` or `BLOCK_HAS_FACT`)
	node:        u32, // document node index when `BLOCK_HAS_DOC`, or fact index when `BLOCK_HAS_FACT`
}

@(private)
str_doc_slot :: #force_inline proc "contextless" (s: ^Str_Block) -> ^^Doc_Block {
	return (^^Doc_Block)(uintptr(s) + size_of(Str_Block) + uintptr(s.cap) - size_of(^Doc_Block))
}

@(private)
Big_Block :: struct {
	using block: Block,
	value:       big.Int,
}

// A built array's elements follow its header.
@(private)
Array_Block :: struct {
	using block: Block,
	next:        ^Block, // the next block of the heap's list of blocks being freed
	len, cap:    u32,
}

// A built object's entries follow its header, in insertion order, with no key twice. Past `SMALL_ENTRIES` entries a
// table of `slots` finds a key: each slot is an entry's index plus one, 0 for none, at most half full.
// `next_or_slots` holds `[^]u32` (with trailing `seed: u64` when `seeded`) while alive (`slot_log2 > 0`) and `^Block` while on `Heap.dying`.
@(private)
Object_Block :: struct {
	using block:   Block,
	next_or_slots: rawptr,
	len, cap:      u32,
}
#assert(size_of(Object_Block) == 24 when size_of(rawptr) == 8 else size_of(Object_Block) == 20)

@(private)
object_slots :: #force_inline proc "contextless" (o: ^Object_Block) -> [^]u32 {
	return ([^]u32)(o.next_or_slots) if o.slot_log2 != 0 else nil
}

@(private)
object_slot_seed :: #force_inline proc "contextless" (o: ^Object_Block) -> u64 {
	if intrinsics.expect(!o.seeded, true) {
		return 0
	}
	return (^u64)(uintptr(o.next_or_slots) + (uintptr(1) << o.slot_log2) * size_of(u32))^
}

@(private)
object_slot_count :: #force_inline proc "contextless" (o: ^Object_Block) -> u32 {
	return u32(1) << o.slot_log2 if o.slot_log2 != 0 else 0
}

@(private)
free_object_slots :: #force_inline proc(h: ^Heap, o: ^Object_Block) {
	if o.slot_log2 != 0 {
		free(o.next_or_slots, heap_allocator(h))
		o.next_or_slots, o.slot_log2, o.seeded = nil, 0, false
	}
}

@(private)
Entry :: struct {
	key, value: Value,
}

// A document the run's values read. Its nodes, text and index are freed with the block when `owned`.
Doc_Block :: struct {
	using block:     Block,
	doc:             tape.Document,
	index:           tape.Doc_Index,
	owned:           bool,
	may_repeat_keys: bool,
}

// The most entries an object finds a key in by comparing each.
@(private)
SMALL_ENTRIES :: 8

// The block value `v` holds, nil for none.
@(private)
block_of :: #force_inline proc "contextless" (v: Value) -> ^Block {
	if !v.held {
		return nil
	}
	if v.kind == .String || v.kind == .Bytes {
		return (^Block)(uintptr(v.s) - size_of(Str_Block))
	}
	return (^Block)(v.p)
}

// `v` once more, for a copy kept beside it. A count past `max(u32)` would wrap to a free block, so debug builds refuse it.
retain :: #force_inline proc "contextless" (v: Value) -> Value {
	if b := block_of(v); b != nil {
		when ODIN_DEBUG {
			assert_contextless(b.rc < max(u32), "reference count overflow")
		}
		b.rc += 1
	}
	return v
}

// Gives up the reference `v` holds, freeing its block and what only it held once none is left.
release :: #force_inline proc(h: ^Heap, v: Value) {
	if b := block_of(v); b != nil {
		b.rc -= 1
		if b.rc == 0 {
			free_tree(h, v.kind, b)
		}
	}
}

// Whether the block of `v` is held by `v` alone, so an operation may change it in place.
unique :: #force_inline proc "contextless" (v: Value) -> bool {
	b := block_of(v)
	return b != nil && b.rc == 1
}

// Frees block `b` of kind `kind` and every block only it held, with no recursion: containers wait on `Heap.dying`.
@(private = "file")
free_tree :: #force_no_inline proc(h: ^Heap, kind: Kind, b: ^Block) #no_bounds_check {
	if free_flat(h, kind, b) {
		return
	}
	free_one(h, kind, b)
	for h.dying != nil {
		c := h.dying
		if c.class == DYING_ARRAY {
			a := (^Array_Block)(c)
			h.dying = a.next
			for v in array_items(a) {
				drop_child(h, v)
			}
			c.class = a_class(a)
			free_block(h, c, array_size(int(a.cap)))
		} else {
			o := (^Object_Block)(c)
			h.dying = (^Block)(o.next_or_slots)
			for e in object_entries(o) {
				drop_child(h, e.key)
				drop_child(h, e.value)
			}
			c.class = o_class(o)
			free_block(h, c, object_size(int(o.cap)))
		}
	}
}

// A container block waiting on `Heap.dying` keeps its size class in the high bits of its count, which is 0 there.
@(private = "file")
DYING_ARRAY :: u8(0xFE)
@(private = "file")
DYING_OBJECT :: u8(0xFD)

@(private = "file")
a_class :: #force_inline proc "contextless" (a: ^Array_Block) -> u8 {
	return u8(a.rc >> 24)
}

@(private = "file")
o_class :: #force_inline proc "contextless" (o: ^Object_Block) -> u8 {
	return u8(o.rc >> 24)
}

@(private = "file")
drop_child :: #force_inline proc(h: ^Heap, v: Value) {
	if b := block_of(v); b != nil {
		b.rc -= 1
		if b.rc == 0 && !free_flat(h, v.kind, b) {
			free_one(h, v.kind, b)
		}
	}
}

// Frees container block `b` at once when none of its children is a container, false for any other block.
// Containers holding only unheld scalars skip the child loop completely.
@(private = "file")
free_flat :: proc(h: ^Heap, kind: Kind, b: ^Block) -> bool #no_bounds_check {
	#partial switch kind {
	case .Array:
		a := (^Array_Block)(b)
		if b.flags & BLOCK_HAS_HELD == 0 {
			free_block(h, b, array_size(int(a.cap)))
			return true
		}
		if b.flags & BLOCK_HAS_CONTAINER != 0 {
			return false
		}
		for x in array_items(a) {
			drop_scalar(h, x)
		}
		free_block(h, b, array_size(int(a.cap)))
		return true
	case .Object:
		o := (^Object_Block)(b)
		if b.flags & BLOCK_HAS_HELD == 0 {
			free_object_slots(h, o)
			free_block(h, b, object_size(int(o.cap)))
			return true
		}
		if b.flags & BLOCK_HAS_CONTAINER != 0 {
			return false
		}
		for e in object_entries(o) {
			drop_scalar(h, e.key)
			drop_scalar(h, e.value)
		}
		free_object_slots(h, o)
		free_block(h, b, object_size(int(o.cap)))
		return true
	}
	return false
}

// Gives up a string's or a big integer's reference, which holds no other block.
@(private = "file")
drop_scalar :: #force_inline proc(h: ^Heap, v: Value) {
	if b := block_of(v); b != nil {
		b.rc -= 1
		if b.rc == 0 {
			free_one(h, v.kind, b)
		}
	}
}

// Frees a block with no child, or puts a container on `Heap.dying`.
@(private)
free_one :: proc(h: ^Heap, kind: Kind, b: ^Block) {
	#partial switch kind {
	case .String, .Bytes:
		s := (^Str_Block)(b)
		if s.flags & BLOCK_HAS_ORIGIN != 0 {
			d := str_doc_slot(s)^
			d.rc -= 1
			if d.rc == 0 {
				free_one(h, .Node, d)
			}
		}
		free_block(h, b, int(s.cap) + size_of(Str_Block))
	case .Big:
		x := (^Big_Block)(b)
		big.int_destroy(&x.value)
		free_block(h, b, size_of(Big_Block))
	case .Array:
		a := (^Array_Block)(b)
		a.rc = u32(b.class) << 24
		b.class = DYING_ARRAY
		a.next = h.dying
		h.dying = b
	case .Object:
		o := (^Object_Block)(b)
		free_object_slots(h, o)
		o.rc = u32(b.class) << 24
		b.class = DYING_OBJECT
		o.next_or_slots = h.dying
		h.dying = b
	case .Node:
		d := (^Doc_Block)(b)
		tape.destroy_index(&d.index)
		if d.owned {
			tape.destroy_document(&d.doc)
		}
		free_block(h, b, size_of(Doc_Block))
	case .Overlay:
		ob := (^Overlay_Block)(b)
		if len(ob.group_cache) > 0 || cap(ob.group_cache) > 0 {
			alloc := heap_allocator(h)
			for gk, ns in ob.group_cache {
				delete(gk.key, alloc)
				delete(ns, alloc)
			}
			delete(ob.group_cache)
		}
		if ob.owned && ob.ov != nil {
			edit.destroy(ob.ov)
			free(ob.ov, heap_allocator(h))
		}
		if ob.doc_block != nil {
			ob.doc_block.rc -= 1
			if ob.doc_block.rc == 0 {
				free_one(h, .Node, ob.doc_block)
			}
		}
		free_block(h, b, size_of(Overlay_Block))
	}
}

// The value of a document the run reads: its root, holding the document's block, which frees the document with its last
// value when `owned`. `.Absent` for a document with no root, as a partial read that kept none.
@(require_results)
document_value :: proc(h: ^Heap, doc: tape.Document, owned: bool, synthetic := false) -> (res: Value, status: Status) {
	b := alloc_block(h, size_of(Doc_Block)) or_return
	d := (^Doc_Block)(b)
	init_doc_block(h, d, doc, owned)
	if synthetic {
		d.flags |= BLOCK_SYNTHETIC
	}
	whole := Value{p = d, n = u32(tape.ROOT), kind = .Node, held = true}
	root_idx, p := tape.root(reader(d))
	note_presence(h, p)
	if p != .Found {
		release(h, whole)
		return ABSENT, .Ok
	}
	whole.n = u32(root_idx)
	if k := doc.nodes[root_idx].kind; k != .Array && k != .Object {
		// A scalar root is the value it reads as, a text decoded, keeping its document origin.
		v, vs := node_value(h, d, root_idx)
		if vs != .Ok {
			d.owned = false
		}
		release(h, whole)
		return v, vs
	}
	return whole, .Ok
}

// Writes node `at` of document value `doc_val` (obtained from `document_value`) as JSON into `out`,
// decoding escaped strings/bytes via `node_value` and handling non-container roots cleanly.
@(require_results)
write_document_node_json :: proc(h: ^Heap, out: ^[dynamic]u8, doc_val: Value, at: tape.Node_Index, opts: Json_Options = {}) -> Status {
	if doc_val.kind == .Node {
		d := (^Doc_Block)(doc_val.p)
		if at == tape.NO_NODE || uint(at) >= uint(len(d.doc.nodes)) {
			return put_bytes(h, out, "null")
		}
		v := node_value(h, d, at) or_return
		defer release(h, v)
		return write_json(h, out, v, opts)
	}
	if at == tape.ROOT && doc_val.kind != .Absent {
		return write_json(h, out, doc_val, opts)
	}
	return put_bytes(h, out, "null")
}

// Sets the fresh block `d` to hold `doc`.
@(private)
init_doc_block :: proc "contextless" (h: ^Heap, d: ^Doc_Block, doc: tape.Document, owned: bool) {
	d.doc, d.owned, d.index = doc, owned, {allocator = heap_allocator(h), seed = h.seed}
	d.may_repeat_keys = (doc.partial.dups == .Group || doc.partial.dups == .All) if doc.partial != nil else (doc.format == nil || doc.format.dups == .Group || doc.format.dups == .All)
	if doc.format != nil && doc.format.dups == .Group {
		d.flags |= BLOCK_GROUPS_NAMES
	}
	if doc.partial == nil && doc.present == {} && doc.ext == nil && (doc.flags & tape.SPELLED_FLAGS) == {} {
		d.flags |= BLOCK_CAN_DETACH
	}
}

// Sets `Heap.err` and returns `.Error`. The operands are retained, as the error outlives them.
fail :: proc(h: ^Heap, kind: Error_Kind, op: Op, a := ABSENT, b := ABSENT, detail := "") -> Status {
	clear_error(h)
	h.err = {kind = kind, op = op, a = retain(a), b = retain(b), detail = detail}
	return .Error
}

@(cold)
fail_memory :: proc(h: ^Heap) -> Status {
	clear_error(h)
	h.err = {kind = .Memory}
	return .Error
}

// Raises a user-visible string error on `Heap.err` (concatenating `parts`), returning `.Error`.
@(cold)
raise_text :: proc(h: ^Heap, parts: ..string) -> Status {
	total := 0
	for p in parts {
		total += len(p)
	}
	tv, buf, st := make_text(h, total)
	if st != .Ok {
		return st
	}
	off := 0
	for p in parts {
		copy(buf[off:off + len(p)], p)
		off += len(p)
	}
	defer release(h, tv)
	return fail(h, .Raised, .None, tv)
}

// Gives up the error `Heap.err` holds, and leaves none.
clear_error :: proc(h: ^Heap) {
	release(h, h.err.a)
	release(h, h.err.b)
	h.err = {}
}

// The error `Heap.err` holds, which the caller now owns, leaving none.
take_error :: proc(h: ^Heap) -> Error {
	e := h.err
	h.err = {}
	return e
}

destroy_error :: proc(h: ^Heap, e: ^Error) {
	release(h, e.a)
	release(h, e.b)
	e^ = {}
}
