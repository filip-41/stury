package build

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/docbuf"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Allocation, growth, budget backoff, and finalization for `Builder`.

// The unused bytes up to which a document keeps its room whole rather than move its nodes to an exact block.
@(private = "file")
ROOM_SLACK :: 1024

// Maximum room size (bytes) kept whole on Linux's default allocator (`DEFAULT_MMAP_THRESHOLD_MAX` in glibc is 32 MiB):
// shrinking an `mmap`-served block via `mremap` prevents glibc from raising its dynamic `M_MMAP_THRESHOLD`, whereas
// blocks above 32 MiB can never stay in the `brk` heap and genuinely return pages to the OS when trimmed.
@(private = "file")
LINUX_HEAP_TRIM_MAX_BYTES :: 32 << 20

// Reserves the entries of `counts` the containers closed in a room of `room` nodes may need.
@(private)
builder_reserve_counts :: proc(b: ^Builder, room: int) -> runtime.Allocator_Error {
	wide := len(b.counts) + wide_room(room)
	return nil if wide <= cap(b.counts) else builder_counts_grow(b, wide, wide)
}

// Allocates (`old == nil`) or resizes (`old != nil`) an uninitialized buffer of `elem_size`-byte entries from
// `old_len` to `want`, backing off on `.Out_Of_Memory` (first to `mid` when `mid > need && want > mid`, then halving)
// down to `need`.
@(cold)
alloc_backoff :: proc(old: rawptr, old_len, want, need, elem_size, align: int, allocator: runtime.Allocator, mid := 0) -> (raw: []u8, got: int, err: runtime.Allocator_Error) {
	want := want
	for {
		if old != nil {
			raw, err = runtime.non_zero_mem_resize(old, old_len * elem_size, want * elem_size, align, allocator)
		} else {
			raw, err = runtime.mem_alloc_non_zeroed(want * elem_size, align, allocator)
		}
		if err != .Out_Of_Memory || want <= need {
			return raw, want, hook.took(err, raw_data(raw), want)
		}
		want = mid if mid > need && want > mid else need + (want - need) / 2
	}
}

// Clamps a geometric growth target `want` (at least `need`) to half of what `budget` leaves past `held_cap`.
@(private, cold)
budget_grow_cap :: proc "contextless" (budget: ^hook.Memory_Budget, want, need, held_cap, max_items, elem_size: int) -> int {
	if budget == nil {
		return want
	}
	left := int(min(hook.memory_budget_left(budget) / u64(elem_size), u64(max_items - held_cap)))
	return min(want, max(held_cap + max(left / 2, 1), need))
}

// Allocates a slice of `n` elements (zeroed by default), rejecting nil-allocator, short-block, and overflow results.
@(require_results)
try_make :: proc($T: typeid, n: int, allocator: runtime.Allocator, zero := true) -> (out: []T, err: runtime.Allocator_Error) {
	if n == 0 {
		return nil, nil
	}
	if n < 0 {
		return nil, .Out_Of_Memory
	}
	when size_of(T) > 1 {
		if n > max(int) / size_of(T) {
			return nil, .Out_Of_Memory
		}
	}
	raw := tape.alloc_exact(n * size_of(T), align_of(T), allocator, zero) or_return
	return ([^]T)(raw_data(raw))[:n], nil
}

// Appends `elem` to `arr`, returning `.Out_Of_Memory` when a nil/failing allocator leaves `arr` unchanged.
@(require_results)
try_append :: #force_inline proc(arr: ^[dynamic]$T, elem: T) -> runtime.Allocator_Error {
	n, err := append(arr, elem)
	return err if err != nil else (.Out_Of_Memory if n == 0 else nil)
}

// Reserves capacity `need` on `arr` (non-zeroed by default), returning `.Out_Of_Memory` when capacity stays short.
@(private, require_results)
try_reserve :: #force_inline proc(arr: ^[dynamic]$T, need: int, zero := false) -> runtime.Allocator_Error {
	err := reserve(arr, need) if zero else non_zero_reserve(arr, need)
	return err if err != nil else (.Out_Of_Memory if cap(arr) < need else nil)
}

// Fans `count` indexed iterations of typed `task` over `runner`, passing `job` without per-site rawptr wrappers.
fan_job :: #force_inline proc(runner: ^tape.Runner, count: int, job: ^$J, $task: proc(j: ^J, k: int)) {
	run :: proc(arg: rawptr, k: int) {
		task((^J)(arg), k)
	}
	tape.fan_each(runner, count, run, job)
}

// Grows `b.counts` to `want` (backing off down to `need` on OOM), migrating out of a borrowed stack buffer if needed.
@(private = "file", cold)
builder_counts_grow :: proc(b: ^Builder, want, need: int) -> runtime.Allocator_Error {
	if need > MAX_COUNTS || b.counts.allocator.procedure == nil {
		return .Out_Of_Memory
	}
	borrowed := .Counts_Borrowed in b.flags
	rc := (^runtime.Raw_Dynamic_Array)(&b.counts)
	old := nil if borrowed else rc.data
	raw, got, err := alloc_backoff(old, rc.cap, want, need, size_of(tape.Child_Count), align_of(tape.Child_Count), b.counts.allocator)
	if err != nil {
		return err
	}
	if borrowed && rc.len > 0 {
		copy(([^]tape.Child_Count)(raw_data(raw))[:got], b.counts[:])
	}
	rc.data, rc.cap = raw_data(raw), got
	b.flags -= {.Counts_Borrowed}
	return nil
}

// The entries of `counts` a room of `room` nodes may need, one per `MAX_CHILDREN` nodes, rounded up so that a room
// that doubles needs at most twice as many. A room of fewer nodes than `MAX_CHILDREN` needs none.
@(private = "file")
wide_room :: #force_inline proc "contextless" (room: int) -> int {
	return (room + int(tape.MAX_CHILDREN) - 1) / int(tape.MAX_CHILDREN) if room >= int(tape.MAX_CHILDREN) else 0
}

// Whether the budget of `b` lets a room of `have` nodes grow to `room` nodes, counting the entries of `counts` they
// need. True when `b` has no budget.
@(private)
builder_affords :: proc "contextless" (b: ^Builder, have, room: int) -> bool {
	if b.budget == nil {
		return true
	}
	wide := len(b.counts) + wide_room(room)
	counts := (wide if wide > cap(b.counts) else 0) if .Counts_Borrowed in b.flags else max(wide - cap(b.counts), 0)
	return u64(room - have) * size_of(tape.Node) + u64(counts) * size_of(tape.Child_Count) <= hook.memory_budget_left(b.budget)
}

// The largest room, at most `most`, that a room of `have` nodes may grow to within the budget of `b`, and at least one
// node more than `have`, which the budget refuses when it has no place for it.
@(private)
builder_fit :: proc "contextless" (b: ^Builder, have: int) -> int {
	lo, hi := have, int(b.most)
	for lo < hi {
		mid := lo + (hi - lo + 1) / 2
		if builder_affords(b, have, mid) {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	return max(lo, have + 1)
}

// Records the full child count of the partial container at `node`, whose `spelling` saturated. Reserves geometrically
// so the room for containers closed with every child (`wide_room(len(doc.nodes))`) remains past the partial entries,
// clamped by `h.budget` with OOM backoff down to `need`. A refused allocation is kept in `err`.
@(private, cold)
builder_partial_count :: #force_no_inline proc "contextless" (h: ^Builder, node: tape.Node_Index, count: u32) {
	if h.err != nil {
		return
	}
	need := len(h.counts) + 1 + wide_room(min(len(h.doc.nodes), int(h.most)))
	if need > cap(h.counts) {
		context = h.ctx
		have := cap(h.counts)
		want := max(MAX_COUNTS if have > MAX_COUNTS / 2 else max(2 * have, 8), need)
		want = budget_grow_cap(h.budget, want, need, 0 if .Counts_Borrowed in h.flags else have, MAX_COUNTS, size_of(tape.Child_Count))
		if err := builder_counts_grow(h, want, need); err != nil {
			h.err = err
			return
		}
	}
	// `cap(h.counts) >= need > len(h.counts)` is guaranteed above.
	#no_bounds_check {
		rc := (^runtime.Raw_Dynamic_Array)(&h.counts)
		cn := rc.len
		([^]tape.Child_Count)(rc.data)[cn] = {node, count}
		rc.len = cn + 1
	}
}

// Grows the room for nodes, up to `most`, and moves `s.a` with it, for the token at offset `at` that finds the room
// full. The new size is the larger of twice the room and `have * (1 + 1.25 * rest / at)`, where `rest` is the text past
// `at`: the nodes the rest should make at the rate per byte so far, with a quarter more. A read that keeps nodes evenly
// therefore grows once. Under a budget a growth takes at most half of what the budget leaves. A refused size is retried
// with twice the room, then with half the growth, down to one node, so the room grows as far as its allocator gives.
// False, with `err` set, once a growth of one node is refused or the room holds `most`. No later growth clears `err`.
@(private, cold)
builder_grow :: #force_no_inline proc "contextless" (h: ^Builder, s: hook.Regs, at: u64) -> (hook.Regs, bool) {
	have := len(h.doc.nodes)
	if h.err != nil {
		return s, false
	}
	most := int(h.most)
	if have >= most {
		h.err, h.full = .Out_Of_Memory, at + 1
		return s, false
	}
	context = h.ctx
	double := most if have > most / 2 else min(max(2 * have, 1), most)
	want := double
	if at > 0 && at < u64(len(h.doc.src)) {
		rest := f64(u64(len(h.doc.src)) - at)
		want = max(want, int(min(f64(most), f64(have) * (1 + 1.25 * rest / f64(at)))))
	}
	if h.budget != nil {
		// Under a budget a growth takes at most half of what the budget leaves, as the first room does, so that the
		// blocks the read allocates after the nodes find room, whatever the budget is.
		fit := builder_fit(h, have)
		want = min(want, have + max((fit - have) / 2, 1))
	}
	return builder_resize_nodes(h, s, want, double, true)
}

// Commits (`.Mapped`) or resizes `h.doc.nodes` to `want` (backing off via `double` down to `have + 1` when `fatal`),
// rebases `s.a`, reserves `counts`, and updates `h.end`. On a `counts` failure after resizing, keeps `h.doc.nodes` at
// `want` so teardown frees the right size and pins `h.end = s.a` so the walk stops before writing past `counts`.
@(private, cold)
builder_resize_nodes :: proc(h: ^Builder, s: hook.Regs, want, double: int, fatal: bool) -> (hook.Regs, bool) {
	s := s
	have := len(h.doc.nodes)
	want := want
	if .Mapped in h.flags {
		full_buf := ([^]tape.Node)(raw_data(h.doc.nodes))[:int(h.most)]
		ok := tape.nodes_commit(full_buf, &h.committed_bytes, want)
		for fatal && !ok && want > have + 1 {
			want = double if want > double else have + (want - have) / 2
			ok = tape.nodes_commit(full_buf, &h.committed_bytes, want)
		}
		if !ok {
			if fatal {
				h.err = .Out_Of_Memory
			}
			return s, false
		}
		h.doc.nodes = full_buf[:want]
	} else {
		upgraded := false
		when ODIN_OS == .Linux && size_of(uintptr) >= 8 && !ODIN_DEFAULT_TO_NIL_ALLOCATOR && !ODIN_DEFAULT_TO_PANIC_ALLOCATOR {
			LINUX_HEAP_MAX_NODES :: LINUX_HEAP_TRIM_MAX_BYTES / size_of(tape.Node)
			if want > LINUX_HEAP_MAX_NODES && .May_Map in h.flags && .Lent not_in h.flags && h.budget == nil && hook.is_thread_safe_heap(h.doc.allocator) {
				if buf, res, rok := tape.nodes_reserve(int(h.most)); rok {
					comm := 0
					if tape.nodes_commit(buf, &comm, want) {
						old := u64(uintptr(raw_data(h.doc.nodes)))
						written := int((s.a - old) / size_of(tape.Node))
						if written > 0 {
							copy(buf[:written], h.doc.nodes[:written])
						}
						_ = runtime.mem_free_with_size(raw_data(h.doc.nodes), have * size_of(tape.Node), h.doc.allocator)
						h.doc.nodes = buf[:want]
						h.reserved_bytes = res
						h.committed_bytes = comm
						h.flags += {.Mapped}
						s.a = u64(uintptr(raw_data(buf))) + u64(written * size_of(tape.Node))
						upgraded = true
					} else {
						_ = tape.nodes_trim_tail(buf, 0, res, comm)
					}
				}
			}
		}
		if !upgraded {
			old := u64(uintptr(raw_data(h.doc.nodes)))
			need := have + 1 if fatal else want
			raw, got, err := alloc_backoff(raw_data(h.doc.nodes), have, want, need, size_of(tape.Node), align_of(tape.Node), h.doc.allocator, double)
			if err != nil {
				if fatal {
					h.err = err
				}
				return s, false
			}
			want = got
			base := u64(uintptr(raw_data(raw)))
			h.doc.nodes = ([^]tape.Node)(raw_data(raw))[:want]
			s.a = base + (s.a - old)
		}
	}
	if cerr := builder_reserve_counts(h, want); cerr != nil {
		h.err = cerr
		h.end = s.a
		return s, false
	}
	h.end = u64(uintptr(raw_data(h.doc.nodes))) + u64(want * size_of(tape.Node))
	return s, true
}

// Doubles the room for facts (clamped by `h.budget` and `MAX_FACTS`, with OOM backoff down to +1 fact), or sets `err`
// when memory is refused.
@(private, cold)
builder_grow_facts :: proc "contextless" (h: ^Builder) -> bool {
	have := len(h.facts)
	if h.err != nil {
		return false
	}
	if have >= MAX_FACTS {
		h.err = .Out_Of_Memory
		return false
	}
	context = h.ctx
	want := MAX_FACTS if have > MAX_FACTS / 2 else max(2 * have, min(16, MAX_FACTS))
	want = budget_grow_cap(h.budget, want, have + 1, have, MAX_FACTS, size_of(tape.Fact))
	raw, got, err := alloc_backoff(raw_data(h.facts), have, want, have + 1, size_of(tape.Fact), align_of(tape.Fact), h.doc.allocator)
	if h.err = err; h.err != nil {
		return false
	}
	h.facts = ([^]tape.Fact)(raw_data(raw))[:got]
	h.doc.facts = h.facts[:len(h.doc.facts)]
	return true
}

// Grows the open stack to `want` frames, for a walk about to nest past it. When the first growth moves the stack out
// of the caller's frame into the same non-freeing unbudgeted allocator as the node room, the room grows first (as `s`
// and `at` give, which a walk with no room passes nil for) so the stack does not block in-place room growth.
@(private, cold)
builder_deepen :: #force_no_inline proc "contextless" (h: ^Builder, want: int, s: ^hook.Regs, at: u64) -> bool {
	if h.err != nil {
		return false
	}
	if want <= len(h.stack) {
		return true
	}
	if want > MAX_STACK {
		h.err = .Out_Of_Memory
		return false
	}
	context = h.ctx
	scratch := builder_scratch(h)
	if .Borrowed in h.flags && len(h.stack) > 0 && s != nil && h.budget == nil && scratch == h.doc.allocator && !hook.allocator_has_free(h.doc.allocator) && len(h.doc.nodes) < int(h.most) {
		ok: bool
		if s^, ok = builder_grow(h, s^, at); !ok {
			return false
		}
	}
	borrowed := .Borrowed in h.flags
	raw, _, err := alloc_backoff(nil if borrowed else raw_data(h.stack), len(h.stack), want, want, size_of(u64), align_of(u64), scratch)
	if err != nil {
		if h.err == nil {
			h.err = err
		}
		return false
	}
	stack := ([^]u64)(raw_data(raw))[:want]
	if borrowed && len(h.stack) > 0 {
		copy(stack, h.stack)
	}
	h.stack = stack
	h.flags -= {.Borrowed}
	return true
}

// The error that stopped the builder, nil for none.
@(private)
builder_error :: proc "contextless" (h: ^Builder) -> tape.Error {
	if h.full != 0 {
		return tape.Exceeded{at = h.full - 1, kind = .Nodes}
	}
	if h.err != nil {
		return h.err
	}
	return nil
}

// Returns the document the walk built, or the error that ended it with everything freed. `err` is the walk's own error
// and takes precedence over the builder's. `regs` are the hook's registers at the walk's end and `root_close` is the
// end of the root value.
@(require_results)
builder_end :: proc(h: ^Builder, regs: hook.Regs, root_close: u64, err: tape.Error, refuse := false, rules: ^tape.Rules = nil, seed: u64 = 0) -> (doc: tape.Document, e: tape.Error) {
	if intrinsics.expect(err != nil || h.full != 0 || h.err != nil, false) {
		return {}, builder_end_error(h, regs, err, refuse, rules, seed)
	}
	if intrinsics.expect(.Borrowed not_in h.flags, false) {
		builder_free_stack(h)
	}
	count := int(builder_cursor(h, regs))
	if intrinsics.expect(len(h.doc.facts) > 0, false) {
		// A comment past the root value's last node is the root's foot.
		root_end := int(min(u64(tape.node_after(&h.doc, tape.ROOT)), u64(count))) if count > 0 else 0
		docbuf.place_facts(&h.doc, root_end)
	}
	// A lent room is the caller's, kept whole. Trim nodes before copying borrowed counts so a tight budget reclaims
	// excess node room first.
	if .Lent not_in h.flags {
		if intrinsics.expect(.Mapped in h.flags, false) {
			h.doc.nodes = tape.nodes_trim_tail(h.doc.nodes, count, h.reserved_bytes, h.committed_bytes)
			h.reserved_bytes, h.committed_bytes = 0, 0
			h.flags -= {.Mapped}
			if len(h.doc.nodes) > 0 {
				h.doc.flags += {.Mapped_Nodes}
			} else {
				h.doc.flags -= {.Mapped_Nodes}
			}
		} else {
			h.doc.nodes = builder_trim(h, h.doc.nodes, count)
		}
	}
	if intrinsics.expect(len(h.facts) > 0, false) {
		if len(h.doc.facts) == 0 {
			builder_free_facts(h)
		} else {
			h.doc.facts = builder_trim(h, h.facts, len(h.doc.facts))
		}
	}
	if intrinsics.expect(.Tag_Number in h.doc.present, false) {
		if werr := docbuf.resolve_doc_wide_tags(&h.doc); werr != nil {
			return {}, builder_end_fail(h, werr)
		}
	}
	if intrinsics.expect(len(h.counts) > 0, false) {
		cerr: runtime.Allocator_Error
		h.doc.counts, cerr = builder_finish_counts(h)
		if cerr != nil {
			return {}, builder_end_fail(h, cerr)
		}
	} else if intrinsics.expect(.Counts_Borrowed not_in h.flags && cap(h.counts) > 0, false) {
		builder_free_counts(h)
	}
	h.doc.root_close = root_close
	doc = h.doc
	if .Lent in h.flags {
		doc.nodes = h.doc.nodes[:count]
	}
	return doc, nil
}

// Debug check, run after a whole read of a document whose `src` is its input, of the text invariant: a string or key node without `SPELLING_LAX` holds valid UTF-8, as bytes or decoded.
@(private, cold)
builder_assert_text :: proc(doc: ^tape.Document) {
	if .Held in doc.flags {
		return
	}
	buf: []u8
	defer delete(buf)
	for i in 0 ..< len(doc.nodes) {
		t := doc.nodes[i]
		if t.kind != .String && t.kind != .Plain || t.role != .Value && t.role != .Key || t.spelling & tape.SPELLING_LAX != 0 {
			continue
		}
		if t.lo + u64(t.n) > u64(len(doc.src)) {
			continue
		}
		if need := tape.text_room(doc, tape.Node_Index(i)); need > len(buf) {
			delete(buf)
			buf = make([]u8, need)
		}
		if text, ok := tape.node_text(doc, tape.Node_Index(i), buf); ok {
			assert(kernel.utf8_valid(transmute([]u8)text), "a string node without SPELLING_LAX holds ill-formed UTF-8")
		}
	}
}

@(private = "file", cold)
builder_free_stack :: #force_no_inline proc(h: ^Builder) {
	delete(h.stack, builder_scratch(h))
}

@(private = "file", cold)
builder_free_counts :: #force_no_inline proc(h: ^Builder) {
	delete(h.counts)
}

@(private = "file", cold)
builder_free_facts :: #force_no_inline proc(h: ^Builder) {
	delete(h.facts, h.doc.allocator)
	h.facts = nil
	h.doc.facts = nil
}

// Cold error teardown for `builder_end`, keeping the 40-byte `Error` union and `partial_repeat`/`tape.destroy` out of
// the clean success path.
@(private = "file", cold)
builder_end_error :: #force_no_inline proc(h: ^Builder, regs: hook.Regs, err: tape.Error, refuse: bool, rules: ^tape.Rules, seed: u64 = 0) -> tape.Error {
	e := err
	if e == nil {
		e = builder_error(h)
	}
	if fault, is_fault := e.(tape.Fault); is_fault && refuse {
		e = partial_repeat(h, regs, fault, rules, seed)
	}
	if .Borrowed not_in h.flags {
		delete(h.stack, builder_scratch(h))
	}
	h.doc.facts = h.facts
	if .Counts_Borrowed not_in h.flags && cap(h.counts) > 0 {
		delete(h.counts)
	}
	return builder_end_fail(h, e)
}

// Destroys `h.doc` (preserving a lent node room) and returns `e`.
@(private = "file", cold)
builder_end_fail :: #force_no_inline proc(h: ^Builder, e: tape.Error) -> tape.Error {
	if .Lent in h.flags {
		lent := h.doc.nodes
		h.doc.nodes = nil
		tape.destroy(&h.doc)
		h.doc.nodes = lent
	} else {
		if .Mapped in h.flags {
			_ = tape.nodes_trim_tail(h.doc.nodes, 0, h.reserved_bytes, h.committed_bytes)
			h.doc.nodes = nil
			h.doc.flags -= {.Mapped_Nodes}
			h.reserved_bytes, h.committed_bytes = 0, 0
			h.flags -= {.Mapped}
		}
		tape.destroy(&h.doc)
	}
	return e
}

// Sorts and finalizes non-empty `h.counts` into an owned slice for `doc.counts`.
@(private = "file", cold)
builder_finish_counts :: #force_no_inline proc(h: ^Builder) -> (res: []tape.Child_Count, rerr: runtime.Allocator_Error) {
	// Counts are in closing order, an inner container before the one holding it, so they need sorting by node.
	docbuf.sort_counts(h.counts[:])
	if .Counts_Borrowed in h.flags || !hook.same_backing(h.budget, h.counts.allocator, h.doc.allocator) {
		n := len(h.counts)
		tmp: [64]tape.Child_Count = ---
		src := h.counts[:]
		if .Counts_Borrowed not_in h.flags {
			if n <= len(tmp) {
				copy(tmp[:n], src)
				delete(h.counts)
				h.counts = {}
				src = tmp[:n]
			} else if h.counts.allocator.procedure != nil {
				shrink(&h.counts)
				src = h.counts[:]
			}
		}
		defer if .Counts_Borrowed not_in h.flags && len(h.counts) > 0 {
			delete(h.counts)
			h.counts = {}
		}
		out := try_make(tape.Child_Count, n, h.doc.allocator, zero = false) or_return
		copy(out, src)
		return out, nil
	}
	if h.counts.allocator.procedure != nil {
		shrink(&h.counts)
	}
	if h.counts.allocator != h.doc.allocator && h.budget != nil && h.budget.peer != nil {
		bytes := u64(cap(h.counts) * size_of(tape.Child_Count))
		h.budget.peer.held -= min(h.budget.peer.held, bytes)
		h.budget.held += bytes
	}
	return h.counts[:], nil
}

// The first `count` entries of `room`, a room of the builder's nodes or facts, resized to them under a memory budget,
// so the document is charged for what it holds. Otherwise it is resized when more than half of it and more than
// `ROOM_SLACK` bytes are unused, unless it is on a default heap that keeps a freed block's pages (`HEAP_KEEPS_PAGES`),
// where a resize frees none. A room kept whole lets the allocator give its block to the next read of its size. A
// failed resize keeps the whole room. `destroy` frees the room as one block from its start.
@(private = "file")
builder_trim :: #force_inline proc(h: ^Builder, room: []$T, count: int) -> []T {
	unused := len(room) - count
	if intrinsics.expect(h.budget != nil && unused > 0, false) {
		return trim_resize(room, count, h.doc.allocator)
	}
	if intrinsics.expect(unused > count && unused * size_of(T) > ROOM_SLACK, false) {
		keeps_pages := (HEAP_KEEPS_PAGES || (ODIN_OS == .Linux && len(room) * size_of(T) <= LINUX_HEAP_TRIM_MAX_BYTES)) && hook.is_thread_safe_heap(h.doc.allocator)
		if !keeps_pages {
			return trim_resize(room, count, h.doc.allocator)
		}
	}
	return room[:count]
}

@(private, cold)
trim_resize :: #force_no_inline proc(room: []$T, count: int, allocator: runtime.Allocator) -> []T {
	if raw, err := runtime.non_zero_mem_resize(raw_data(room), len(room) * size_of(T), count * size_of(T), align_of(T), allocator); hook.took(err, raw_data(raw), count) == nil {
		return ([^]T)(raw_data(raw))[:count]
	}
	return room[:count]
}
