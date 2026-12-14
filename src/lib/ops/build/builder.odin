package build

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

@(private)
Builder_Flag :: enum u8 {
	Borrowed,        // `stack` is the caller's, which `builder_end` does not free
	Lent,            // the room of `doc.nodes` is the caller's, which `builder_end` keeps whole and does not free
	Keep_Facts,      // a scan keeps the facts of the nodes it keeps, which its inner hooks store
	Counts_Borrowed, // `counts` uses a caller-provided stack buffer, which `builder_end` does not free
	Mapped,          // `doc.nodes` is backed by an OS virtual reservation (`tape.nodes_reserve`), committed in place
	May_Map,         // caller allowed OS virtual reservation (`reserve == true`, no budget); may upgrade on grow past 32 MiB
}

// Minimum node bound (`most`) at which OS virtual reservation activates upfront on the default heap: 256 MiB on
// Darwin (libmalloc caches demand-paged blocks up to 256 MiB) and Linux (heap rooms upgrade to OS reservation on
// grow past `LINUX_HEAP_TRIM_MAX_BYTES`), and 1 MiB (65,536 nodes) on Windows and BSDs.
@(private = "file")
OS_RESERVE_MIN_NODES :: 16 << 20 when (ODIN_OS == .Darwin || ODIN_OS == .Linux) else 65_536

@(private)
Builder_Flags :: bit_set[Builder_Flag; u8]

@(private)
MAX_FACTS :: max(int) / size_of(tape.Fact)
@(private)
MAX_COUNTS :: max(int) / size_of(tape.Child_Count)
@(private)
MAX_STACK :: max(int) / size_of(u64)
@(private)
MAX_NODES :: int(min(u64(tape.NO_NODE) - 1, u64(max(int) / size_of(tape.Node))))

// Whether the default heap keeps a freed or shrunk large block's pages resident and gives the block to the next
// allocation of its size, as macOS's does.
@(private)
HEAP_KEEPS_PAGES :: ODIN_OS == .Darwin

// Fact kinds finalized (and added to `doc.present`) by `docbuf.place_comments`.
@(private)
PLACED_LATER_FACTS :: tape.Facts{.Comment, .Instruction, .Doctype}

// The hook that stores a walk's tokens as a document's nodes and, through `builder_hook_facts`, its fact tokens as the
// document's facts. Registers: `a` is the address of the next node, `b` holds the open container's node index in its
// high 32 bits and its child count in its low 32 bits, and `c` is the number of open containers.
//
// Hot per-container and per-token fields (`stack`, `end`, `closed`, `err`, `flags`, `doc.nodes`) are packed into Cache
// Line 0 (0..63 on 64-bit) with explicit padding so the struct has no implicit holes.
Builder :: struct {
	stack:    []u64, // the saved `b` of each open container's parent, with the container counted as a child
	end:      u64, // the address one past the room of `doc.nodes`, where a node written grows the room first
	closed:   tape.Node_Index, // the container closed last, `NO_NODE` before one closes. Kept by `builder_hook_facts`
	err:      runtime.Allocator_Error, // a refused allocation, or `Out_Of_Memory` with `full`
	flags:    Builder_Flags,
	_pad:     [2]u8,
	doc:      tape.Document,
	// The full child counts of the containers whose `spelling` saturated, in the order they closed. `builder_end` sorts
	// them by node. A container closed with every child holds a node per child, so a room of `n` nodes closes at most
	// `n / MAX_CHILDREN` of them. `counts` has room for those past the entries of partial containers, reserved as the
	// room grows, or before the nodes when `builder_start` is given the nodes to reserve for.
	counts:   [dynamic]tape.Child_Count,
	facts:    []tape.Fact, // the facts' buffer, of which `doc.facts` is the part in use
	full:     u64, // one past the offset of the token a room of `most` nodes had no place for, else 0
	// For `builder_hook_stubs`: `stubs` is the open-container count `c` at which a child container is stored as an
	// unread node, and `unstored` counts the container stored so and the containers open inside it.
	stubs:    u32,
	unstored: u32,
	// The budget the builder's allocator counts against, or nil. Under it the room for nodes is never sized past what
	// the budget leaves, so a refusal comes from the nodes the text needs and not from a room sized ahead of them.
	budget:   ^hook.Memory_Budget,
	// Allocator for short-lived `stack` growth freed in `builder_end`; defaults to `doc.allocator`.
	scratch:  runtime.Allocator,
	ctx:             runtime.Context, // the caller's, for the allocations the contextless hook makes
	reserved_bytes:  int, // total bytes reserved via `tape.nodes_reserve` when `.Mapped in flags`
	committed_bytes: int, // bytes committed so far via `tape.nodes_commit` when `.Mapped in flags`
	most:            u32, // the most nodes the room may grow to
	// The first node the walk stores: 0, or in a segment its first past the nodes of the segments before it.
	first:           tape.Node_Index,
	protocol:        hook.Protocol(BUILDER_CAPS, Builder_Levels, Builder_Rooms, hook.Unused),
}

#assert(size_of(Builder) % size_of(u64) == 0)

when size_of(rawptr) == 8 {
	#assert(offset_of(Builder, stack) == 0)
	#assert(offset_of(Builder, end) == 16)
	#assert(offset_of(Builder, closed) == 24)
	#assert(offset_of(Builder, err) == 28)
	#assert(offset_of(Builder, flags) == 29)
	#assert(offset_of(Builder, doc) == 32)
	#assert(offset_of(Builder, doc) + offset_of(tape.Document, nodes) + size_of(tape.Document{}.nodes) == 64)
	#assert(size_of(Builder) == 384)
}

BUILDER_CAPS :: hook.Capabilities{.Levels, .Rooms, .Number_Blocks}
@(private = "file")
Builder_Levels :: hook.Levels(builder_levels_held, builder_levels_grow)
@(private = "file")
Builder_Rooms :: hook.Rooms(builder_rooms_end, builder_rooms_grow)

// The builder of a table's rows, read through `builder_hook_rows`. It is a `Builder` that a walk knows stores no key,
// so the walk's code for a key has no room to make. It has a `Builder`'s size and address.
Rows_Builder :: struct {
	builder:  Builder,
	protocol: hook.Protocol(BUILDER_CAPS + {.Unkeyed}, Builder_Levels, Builder_Rooms, hook.Unused),
}

#assert(size_of(Rows_Builder) == size_of(Builder))

// The builder `b` as a builder of rows.
rows_of :: #force_inline proc "contextless" (b: ^Builder) -> ^Rows_Builder {
	return (^Rows_Builder)(b)
}

#assert(size_of(tape.Node) == 16)

// The open stack of a builder, as `hook.Levels` reads it.
@(private = "file")
builder_levels_held :: #force_inline proc "contextless" (h: rawptr) -> int {
	return len((^Builder)(h).stack)
}

@(private = "file")
builder_levels_grow :: #force_inline proc "contextless" (h: rawptr, want: int, s: ^hook.Regs, at: u64) -> bool {
	return builder_deepen((^Builder)(h), want, s, at)
}

// The room of a builder, as `hook.Rooms` reads it.
@(private = "file")
builder_rooms_end :: #force_inline proc "contextless" (h: rawptr) -> uintptr {
	return uintptr((^Builder)(h).end)
}

@(private = "file")
builder_rooms_grow :: #force_inline proc "contextless" (h: rawptr, s: ^hook.Regs, at: u64) -> bool {
	ok: bool
	s^, ok = builder_grow((^Builder)(h), s^, at)
	return ok
}

// The index of the node `s` writes next.
builder_cursor :: #force_inline proc "contextless" (b: ^Builder, s: hook.Regs) -> tape.Node_Index {
	return builder_cursor_addr(b, s.a)
}

// The node index of the innermost currently open container held in hook register `s`.
builder_open_node :: #force_inline proc "contextless" (s: hook.Regs) -> tape.Node_Index {
	return tape.Node_Index(s.b >> 32)
}

// The index of the node at write pointer `a`.
@(private)
builder_cursor_addr :: #force_inline proc "contextless" (b: ^Builder, a: u64) -> tape.Node_Index {
	return tape.Node_Index((uintptr(a) - uintptr(raw_data(b.doc.nodes))) / size_of(tape.Node))
}

// The allocator for `h.stack` growth.
@(private)
builder_scratch :: #force_inline proc "contextless" (h: ^Builder) -> runtime.Allocator {
	return h.scratch if h.scratch.procedure != nil else h.doc.allocator
}

// Initial hook registers for a walk filling `h`.
builder_regs :: #force_inline proc "contextless" (h: ^Builder) -> hook.Regs {
	return {a = u64(uintptr(raw_data(h.doc.nodes))), b = u64(tape.NO_NODE) << 32, c = 0}
}

// Makes `b` a builder over `src` with room for `nodes` nodes, growing up to `most`, and `frames` for its open stack. A
// refused allocation leaves `err` set. `budget` is the one `allocator` counts against, if any. A `lent` room, from
// `allocator`, is built in instead of a room of `nodes`, and it grows as such a room does. The child counts are
// reserved for the first room, or ahead of the room on a non-freeing allocator (capped by `budget` when set) so it can
// grow the room in place. `counts_buf`, when given, backs `counts` until it overflows or `builder_end` copies
// non-empty counts out. `scratch`, when set, backs `stack` growth past `frames`.
builder_start :: proc(b: ^Builder, src: []u8, format: ^tape.Format, nodes, most: int, frames: []u64, allocator: runtime.Allocator, budget: ^hook.Memory_Budget = nil, lent: []tape.Node = nil, counts := 0, counts_buf: []tape.Child_Count = nil, scratch: runtime.Allocator = {}, reserve := false) {
	b.ctx = context
	b.doc.allocator = allocator
	b.scratch = scratch if scratch.procedure != nil else allocator
	b.first = 0
	builder_again(b, src, format, nodes, most, frames, budget, lent, counts, counts_buf, reserve)
}

// Reserves virtual space for `most` nodes and commits `initial` nodes in place when `allocator` is the OS heap and
// `most >= OS_RESERVE_MIN_NODES`.
@(private = "file")
nodes_reserve_split :: proc "contextless" (most, initial: int, allocator: runtime.Allocator) -> (room: []tape.Node, reserved, committed: int, ok: bool) {
	when size_of(uintptr) >= 8 && !ODIN_DEFAULT_TO_NIL_ALLOCATOR && !ODIN_DEFAULT_TO_PANIC_ALLOCATOR {
		if most >= OS_RESERVE_MIN_NODES && hook.is_thread_safe_heap(allocator) {
			if buf, res, rok := tape.nodes_reserve(most); rok {
				comm := 0
				if tape.nodes_commit(buf, &comm, initial) {
					return buf[:initial], res, comm, true
				}
				_ = tape.nodes_trim_tail(buf, 0, res, comm)
			}
		}
	} else {
		_, _, _ = most, initial, allocator
	}
	return nil, 0, 0, false
}

// Starts `b`, which `builder_start` started and `builder_end` ended, reusing `b.doc.allocator`, `b.scratch`, `b.ctx`,
// and `b.first` (which it does not reset). Resets all other fields, including `b.end` (set to 0 on early failure).
@(private)
builder_again :: proc(b: ^Builder, src: []u8, format: ^tape.Format, nodes, most: int, frames: []u64, budget: ^hook.Memory_Budget = nil, lent: []tape.Node = nil, counts := 0, counts_buf: []tape.Child_Count = nil, reserve := false) {
	most_cap := clamp(most, 0, MAX_NODES)
	b.doc = {src = src, format = format, allocator = b.doc.allocator}
	b.stack, b.end, b.closed, b.err = frames, 0, tape.NO_NODE, nil
	b.flags = {.Borrowed} | ({.Lent} if len(lent) > 0 else {}) | ({.May_Map} if reserve && budget == nil else {})
	b.facts, b.most, b.full, b.stubs, b.unstored, b.budget = nil, u32(most_cap), 0, 0, 0, budget
	b.reserved_bytes, b.committed_bytes = 0, 0
	b.counts = {}
	b.counts.allocator = builder_scratch(b)
	if len(counts_buf) > 0 {
		rc := (^runtime.Raw_Dynamic_Array)(&b.counts)
		rc.data = raw_data(counts_buf)
		rc.cap = len(counts_buf)
		b.flags += {.Counts_Borrowed}
	}
	if .Lent in b.flags {
		b.doc.nodes = lent
		room := min(len(lent), most_cap)
		b.end = u64(uintptr(raw_data(b.doc.nodes))) + u64(room * size_of(tape.Node))
		b.err = builder_reserve_counts(b, max(counts, room))
		return
	}
	if b.doc.allocator.procedure == nil {
		b.err = .Out_Of_Memory
		return
	}
	room := clamp(nodes, 1, most_cap)
	fit := builder_fit(b, 0) if budget != nil else 0
	if budget != nil {
		// The first room takes at most half of what the budget leaves, so the read's other blocks fit beside it, and it
		// grows within the budget as the nodes need.
		room = min(room, max(fit / 2, 1))
	}
	darwin_heap := false
	when HEAP_KEEPS_PAGES {
		if reserve && budget == nil && hook.is_thread_safe_heap(b.doc.allocator) {
			// Darwin's libmalloc backs large blocks with demand-paged vm_allocate and caches freed blocks across
			// calls at constant size; fall back to OS reservation past 256 MiB of nodes.
			DARWIN_HEAP_MAX_NODES :: 16 << 20
			want_room := min(most_cap, max(room, len(src) / 2 + 1024)) if nodes > 0 else most_cap
			if want_room <= DARWIN_HEAP_MAX_NODES {
				if nodes > 0 {
					room = want_room
				}
				darwin_heap = true
			}
		}
	}
	counts_need := room
	// When `counts` shares a non-freeing allocator (such as a bump arena) with `doc.nodes`, pre-reserve the worst-case
	// counts ahead of `doc.nodes` so `doc.nodes` remains the last block and can grow in place. Under a budget, cap by
	// the most nodes that fit in the budget so tiny budgets on huge single-node texts reserve nothing extra.
	if hook.same_backing(b.budget, b.counts.allocator, b.doc.allocator) && !hook.allocator_has_free(b.doc.allocator) {
		counts_cap := counts
		if counts_cap == 0 && (budget != nil || most_cap <= len(src) + 2) {
			counts_cap = most_cap
		}
		if budget != nil {
			counts_cap = min(counts_cap, fit)
		}
		counts_need = max(counts_need, counts_cap)
	}
	if b.err = builder_reserve_counts(b, counts_need); b.err != nil {
		return
	}
	if reserve && budget == nil && !darwin_heap {
		if mapped, reserved_bytes, committed, ok := nodes_reserve_split(most_cap, room, b.doc.allocator); ok {
			b.doc.nodes = mapped
			b.end = u64(uintptr(raw_data(mapped))) + u64(room * size_of(tape.Node))
			b.reserved_bytes = reserved_bytes
			b.committed_bytes = committed
			b.flags += {.Mapped}
			return
		}
	}
	raw, err := runtime.mem_alloc_non_zeroed(room * size_of(tape.Node), align_of(tape.Node), b.doc.allocator)
	if b.err = hook.took(err, raw_data(raw), room); b.err != nil {
		if .Counts_Borrowed not_in b.flags && cap(b.counts) > 0 {
			delete(b.counts)
			b.counts = {}
		}
		return
	}
	b.doc.nodes = ([^]tape.Node)(raw_data(raw))[:room]
	b.end = u64(uintptr(raw_data(raw))) + u64(room * size_of(tape.Node))
}

// Stores `t` as a node. For an end token it writes the container's subtree size and child count into the container's
// node. The walk ends only containers it opened, and gives a node only while the room has place for it.
builder_hook :: #force_inline proc "contextless" (h: ^Builder, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	return builder_step(h, s, t, false, false)
}

// `builder_hook` for a walk that also gives fact tokens (role past `Key`), which it stores as facts.
builder_hook_facts :: #force_inline proc "contextless" (h: ^Builder, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	if t.role > .Key {
		return s, builder_fact(h, s.a, s.b, t)
	}
	return builder_step(h, s, t, true, false)
}

// `builder_hook` for the containers that a hook holding the builder keeps through its `Keeps`. Fact tokens are stored
// when `.Keep_Facts` is set and dropped otherwise.
builder_hook_kept :: #force_inline proc "contextless" (h: ^Builder, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	if t.role > .Key {
		if .Keep_Facts in h.flags {
			return s, builder_fact(h, s.a, s.b, t)
		}
		return s, .Next
	}
	return builder_step(h, s, t, true, false)
}

// `builder_hook_facts` for a table, whose walk gives each cell its column's key: it stores no key, as a table's rows
// name their cells by place through a header the format keeps in its `Tabular_Ext`.
builder_hook_rows :: #force_inline proc "contextless" (h: ^Rows_Builder, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	if t.role > .Key {
		return s, builder_fact(&h.builder, s.a, s.b, t)
	}
	if t.role == .Key {
		return s, .Next
	}
	return builder_step(&h.builder, s, t, true, false)
}

// `builder_hook_kept` that stores each container opened at level `stubs` as a single unread node, without its tokens.
@(private)
builder_hook_stubs :: #force_inline proc "contextless" (h: ^Builder, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	if t.role > .Key {
		if .Keep_Facts in h.flags && h.unstored == 0 {
			return s, builder_fact(h, s.a, s.b, t)
		}
		return s, .Next
	}

	if h.unstored != 0 {
		if t.kind == .End {
			h.unstored -= 1
		} else if t.kind > .Plain {
			h.unstored += 1
		}
		return s, .Next
	}
	if t.kind > .Plain && t.kind != .End && s.c == u64(h.stubs) {
		h.unstored = 1
		kept, ok := builder_unread(h, s, t, false)
		return kept, .Next if ok else .Stop
	}
	return builder_step(h, s, t, true, false)
}

// With `GROWS`, a node that finds the room full grows it first, and a refused growth stops the walk. Without it the
// walk grows the room before a node finds it full, because growing from the inlined hook would cost each of the walk's
// states a stack frame. Container open tokens are always `.Value` (every walk refuses container keys).
//
// `#no_bounds_check` invariants guaranteed by the walk's `Levels`/`Rooms` protocol and `builder_reserve_counts`:
// - `s.a < h.end` whenever writing a node (or grown first when `GROWS`);
// - `s.c < len(h.stack)` on container open and `s.c > 0` on `.End`;
// - `open < len(h.doc.nodes)` on `.End` (saved from an earlier container open in this room);
// - `cap(h.counts) > len(h.counts)` whenever `count >= MAX_CHILDREN` (reserved for `wide_room(len(doc.nodes))`).
@(private)
builder_step :: #force_inline proc "contextless" (h: ^Builder, s: hook.Regs, t: tape.Token, $FACTS, $GROWS: bool) -> (hook.Regs, hook.Action) #no_bounds_check {
	s := s
	if t.kind <= .Plain {
		when GROWS {
			if s.a == h.end {
				ok: bool
				if s, ok = builder_grow(h, s, t.lo); !ok {
					return s, .Stop
				}
			}
		}
		room_check(h, s)
		// Two 8-byte stores, as the token's fields are packed in registers.
		((^[2]u64)(uintptr(s.a)))^ = transmute([2]u64)t
		s.a += size_of(tape.Node)
		// The open container's child count is the low half of `b`, so a member is counted with an add and no node is
		// read or written. A key is not a child.
		s.b += u64(t.role == .Value)
		return s, .Next
	}
	when GROWS {
		if t.kind != .End && s.a == h.end {
			ok: bool
			if s, ok = builder_grow(h, s, t.lo); !ok {
				return s, .Stop
			}
		}
	}
	a := int((uintptr(s.a) - uintptr(raw_data(h.doc.nodes))) / size_of(tape.Node))
	if t.kind != .End {
		room_check(h, s)
		((^[2]u64)(uintptr(s.a)))^ = transmute([2]u64)t
		h.stack[s.c] = s.b + 1
		s.c += 1
		s.a += size_of(tape.Node)
		s.b = u64(a) << 32
		return s, .Next
	}
	open := int(s.b >> 32)
	count := u32(s.b)
	when FACTS {
		h.closed = tape.Node_Index(open)
	}
	n := &h.doc.nodes[open]
	n.n = u32(a - open)
	n.spelling = t.spelling & tape.CONTAINER_STYLE | u16(min(count, u32(tape.MAX_CHILDREN)))
	if intrinsics.expect(count >= u32(tape.MAX_CHILDREN), false) {
		counts := (^runtime.Raw_Dynamic_Array)(&h.counts)
		cn := counts.len
		([^]tape.Child_Count)(counts.data)[cn] = {tape.Node_Index(open), count}
		counts.len = cn + 1
	}
	s.c -= 1
	s.b = h.stack[s.c]
	return s, .Next
}

// Panics in a debug or sanitizer build when the node `s` writes next lies past the room. Every walk prevents that
// through its room checks or through a hook that grows the room itself.
@(private = "file")
room_check :: #force_inline proc "contextless" (h: ^Builder, s: hook.Regs) {
	when ODIN_DEBUG || kernel.SANITIZED {
		if s.a >= h.end {
			runtime.panic_contextless("build: a node past the room")
		}
	}
}

// Stores container token `t` as a single node with none of its children, marked partial with an unknown child count,
// for a walk that passes over the container. False once the room cannot grow.
//
// `#no_bounds_check` invariant: when `GROWS` is false, the walk's `Rooms` check guarantees `s.a < h.end`; when true,
// `builder_grow` runs first when `s.a == h.end`.
@(private)
builder_unread :: proc "contextless" (h: ^Builder, s: hook.Regs, t: tape.Token, $GROWS: bool) -> (hook.Regs, bool) #no_bounds_check {
	s := s
	when GROWS {
		if s.a == h.end {
			ok: bool
			if s, ok = builder_grow(h, s, t.lo); !ok {
				return s, false
			}
		}
	}
	node := tape.Node{lo = t.lo, n = 1, kind = t.kind, role = t.role, spelling = t.spelling & tape.CONTAINER_STYLE | tape.CONTAINER_PARTIAL | tape.MAX_CHILDREN}
	room_check(h, s)
	((^[2]u64)(uintptr(s.a)))^ = transmute([2]u64)node
	s.a += size_of(tape.Node)
	s.b += 1
	return s, true
}

// Sizes the room of `h` for `nodes` nodes, at most `most`, for a walk that knows how many nodes it gives before it
// gives the first, which `s` is to write. Keeps the room when it holds them, when the budget refuses the size or when
// memory is refused, and the walk grows it as it fills.
builder_room :: proc "contextless" (h: ^Builder, s: hook.Regs, nodes: int) -> hook.Regs {
	have := len(h.doc.nodes)
	want := min(nodes, int(h.most))
	if want <= have || h.err != nil || !builder_affords(h, have, want) {
		return s
	}
	context = h.ctx
	grown, _ := builder_resize_nodes(h, s, want, 0, false)
	return grown
}

// Node index an inline comment at write cursor `a` attaches to: the container closed last when no node was
// stored after its subtree, else `a - 1` (or `ROOT` at cursor 0).
// `#no_bounds_check` invariant: `h.closed` is `NO_NODE` or a valid node index in `h.doc.nodes` (including a
// segment's scratch `before` node).
@(private)
builder_inline_target :: #force_inline proc "contextless" (h: ^Builder, a: tape.Node_Index) -> tape.Node_Index #no_bounds_check {
	// `h.closed + Node_Index(nodes[h.closed].n)` intentionally uses wrapping `u32` arithmetic: `segment_start`
	// stores `room[before].n = u32(first) - u32(before)` so `before + n == first` modulo 2^32.
	node := a - 1 if a > 0 else tape.ROOT
	if h.closed != tape.NO_NODE && h.closed + tape.Node_Index(h.doc.nodes[h.closed].n) == a {
		node = h.closed
	}
	return node
}

// Stores fact token `t` as a fact of the node it describes. A comment, an instruction or a document type before a value
// is placed on the node it marks when `builder_end` runs `docbuf.place_facts`, a tag, an attribute or a namespace is
// the next node's, and a directive the root's. An attribute's marks are its token's. A tag number is read from its head
// (`tape.tag_number_fact`), and one its fact cannot hold by `docbuf.resolve_doc_wide_tags`. An inline comment belongs
// to the last value completed, and a foot to the innermost open container, or to the root past the last one, except a
// foot right after a key, which a markup element with no child element holds, and which is its value's. An
// instruction's foot is placed as a comment's. `.Stop` when memory for the facts is refused.
//
// `#no_bounds_check` invariants: `h.closed` is `NO_NODE` or a valid node index in `h.doc.nodes` (including a segment's
// scratch `before` node); `a` is `<= len(h.doc.nodes)` and `a > h.first` guarantees `a - 1 < len(h.doc.nodes)`;
// `builder_grow_facts` guarantees `n < len(h.facts)` and `n + 1 <= len(h.facts)`.
@(private, cold)
builder_fact :: #force_no_inline proc "contextless" (h: ^Builder, a_addr, b: u64, t: tape.Token) -> hook.Action #no_bounds_check {
	a := builder_cursor_addr(h, a_addr)
	node := a
	kind := tape.fact_kind(t.role)
	if intrinsics.expect(kind in tape.Facts{.Comment_Inline, .Comment_Foot, .Instruction_Foot, .Directive}, false) {
		#partial switch kind {
		case .Directive:
			node = tape.ROOT
		case .Comment_Inline:
			node = builder_inline_target(h, a)
		case .Comment_Foot, .Instruction_Foot:
			node = tape.Node_Index(b >> 32)
			// A key before the cursor with no value stored is a member of the innermost open container, when this walk
			// stored it after the container's node. That node lies before its members, or in a segment that opened inside
			// it is a scratch node past every segment's nodes, and the node before the segment's first is another's.
			if a > h.first && node != a - 1 && node != tape.NO_NODE && h.doc.nodes[a - 1].role == .Key && h.doc.nodes[a - 1].kind <= .Plain {
				node = a
				break
			}
			if node == tape.NO_NODE {
				node = tape.ROOT
			}
		}
	} else if intrinsics.expect(u8(kind) > u8(tape.Fact_Kind.Namespace), false) {
		return .Next
	}
	n := len(h.doc.facts)
	if n == len(h.facts) && !builder_grow_facts(h) {
		return .Stop
	}
	facts := h.facts
	marks := tape.token_marks(t) if kind == .Attribute else {}
	dst := &facts[n]
	dst^ = tape.Fact{lo = t.lo, node = node, n = t.n, kind = kind, spelling = t.spelling, marks = marks}
	if intrinsics.expect(kind == .Tag_Number, false) {
		dst^ = tape.tag_number_fact(h.doc.src, h.doc.format, dst^)
	}
	h.doc.facts = facts[:n + 1]
	h.doc.present += {kind} - PLACED_LATER_FACTS
	return .Next
}
