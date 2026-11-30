package write

import "base:intrinsics"
import "base:runtime"
import "core:slice"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Preorder document walker (`Tree`) specialized on `$FACTS` and `$TABLES` so plain documents skip fact and table checks.

Step_Kind :: enum u8 {
	Scalar,
	Open,
	Close,
	Done, // walk finished or stopped with `Tree.err`
}

Step :: struct {
	facts: []tape.Fact,     // facts on `node` (container facts on `.Close`) when `FACTS` is true
	node:  tape.Node_Index,
	key:   tape.Node_Index, // `NO_NODE` for array elements, root, or table cells
	depth: int,             // open containers around this step (0 at written root)
	kind:  Step_Kind,
	first: bool,            // first child of container, or empty container on `.Close`
	cell:  bool,            // table row cell whose key is stored in `Tree.cell`
}

FRAME_ROOM :: 64
#assert(FRAME_ROOM > 0, "the stack doubles as it grows")

Frame :: struct {
	node:     tape.Node_Index,
	end:      tape.Node_Index, // one past subtree
	children: u32,
	facts_lo: u32,
	facts_n:  u32,
	object:   bool,
	sorted:   bool, // members reside in `Tree.pairs[pairs_lo:]`
	pairs_lo: u32,
}

#assert(size_of(Frame) == 28)

// Caller-owned inline frame storage passed to `tree_start` to avoid heap allocation up to `FRAME_ROOM` levels.
Tree_Frames :: [FRAME_ROOM]Frame

@(private = "file")
Pair :: struct {
	cell:  tape.Token, // table cell key when `key == NO_NODE`
	key:   tape.Node_Index,
	value: tape.Node_Index,
}

#assert(size_of(Pair) == 24)

// Walk state; hot fields read on every `tree_next` step are packed into the first 64-byte cache line.
Tree :: struct {
	nodes:         [^]tape.Node,
	frames:        [^]Frame,
	i:             tape.Node_Index,
	end:           tape.Node_Index,
	depth:         int,
	held:          int,
	doc:           ^tape.Document,
	sort_keys:     bool,
	length_first:  bool, // with `sort_keys`, order shorter keys first (CBOR)
	no_dups:       bool, // with `sort_keys`, refuse duplicate keys with `.No_Spelling`
	in_row:        bool, // inside an open table row whose cells stream from `row`
	frames_inline: u32,  // caller inline capacity (0 if none passed)
	holds:         tape.Facts,
	dropped:       tape.Facts,
	facts:         []tape.Fact,
	fact:          int,
	first:         int,
	allocator:     runtime.Allocator,
	scratch:       []u8,
	err:           Error,
	pairs:         [dynamic]Pair,
	key_buf:       [dynamic]u8, // reusable buffer for scratch-decoded keys during `sort_members`
	reader:        tape.Reader,
	cell:          tape.Token,
	row:           tape.Children,
}

when size_of(int) == 8 {
	#assert(offset_of(Tree, facts) == 64)
	#assert(size_of(Tree) <= 360)
}

// Whether `s` points inside `w.scratch` (including tail subslices past byte 0).
@(require_results)
in_scratch :: #force_inline proc "contextless" (w: ^Tree, s: string) -> bool {
	return len(s) > 0 && len(w.scratch) > 0 && uintptr(raw_data(s)) - uintptr(raw_data(w.scratch)) < uintptr(len(w.scratch))
}

// Validates that `node` is a writable root of `doc` (using `u64` bounds so `NO_NODE` never wraps on `wasm32`).
@(require_results)
tree_check_root :: proc "contextless" (doc: ^tape.Document, node: tape.Node_Index, allow_key := false) -> Error {
	if len(doc.nodes) == 0 {
		if .Cut in doc.flags && node == tape.ROOT {
			return Refused{node, .Partial}
		}
		return tape.Bad_Option{"node"}
	}
	if u64(node) >= u64(len(doc.nodes)) {
		return tape.Bad_Option{"node"}
	}
	role := doc.nodes[node].role
	if role != .Value && (!allow_key || role != .Key) {
		return tape.Bad_Option{"node"}
	}
	// A cut text closes every container open at the cut to the root's end; refuse any container reaching that end.
	if .Cut in doc.flags && doc.nodes[node].kind > .Plain && tape.node_after(doc, node) == tape.node_after(doc, tape.ROOT) {
		return Refused{node, .Partial}
	}
	return nil
}

// Initializes `w` over `opts.node` of `doc` for a target supporting `holds`. Pass `Tree_Frames[:]` when driving `tree_next`.
@(require_results)
tree_start :: proc(w: ^Tree, doc: ^tape.Document, opts: Options, holds: tape.Facts, allocator: runtime.Allocator, frames: []Frame = nil, allow_key := false) -> Error {
	tree_check_root(doc, opts.node, allow_key) or_return
	w.doc, w.nodes, w.allocator = doc, raw_data(doc.nodes), allocator
	w.i, w.end, w.depth = opts.node, tape.node_after(doc, opts.node), 0
	if len(frames) > 0 {
		w.frames, w.held, w.frames_inline = raw_data(frames), len(frames), u32(len(frames))
	} else {
		w.frames, w.held, w.frames_inline = nil, 0, 0
	}
	w.facts, w.fact, w.holds = doc.facts, 0, holds
	w.dropped = doc.present - holds
	w.reader = {doc, nil}
	w.in_row, w.scratch, w.err = false, nil, nil
	w.sort_keys, w.length_first, w.no_dups = opts.sort_keys, false, false
	w.pairs = {}
	w.pairs.allocator = allocator
	w.key_buf = {}
	w.key_buf.allocator = allocator
	if opts.node != tape.ROOT {
		w.fact = facts_from(doc.facts, opts.node, 0)
		// A subtree drops only fact kinds present within its own node range.
		seen: tape.Facts
		for k := w.fact; k < len(doc.facts) && doc.facts[k].node < w.end; k += 1 {
			seen += {doc.facts[k].kind}
		}
		if doc.flags & {.Styles, .Dates} != {} {
			for at := opts.node; at < w.end && (doc.present & {.Style, .Tag}) - holds - seen != {}; at += 1 {
				seen += tape.spelled_facts(doc, at) & doc.present
			}
		}
		w.dropped = seen - holds
	}
	w.first = w.fact
	return nil
}

@(require_results)
tree_facts :: #force_inline proc "contextless" (w: ^Tree) -> bool {
	return w.doc.present & w.holds != {}
}

@(require_results)
tree_tables :: #force_inline proc "contextless" (w: ^Tree) -> bool {
	if w.doc.ext == nil {
		return false
	}
	_, tabular := w.doc.ext.format.(tape.Tabular_Ext)
	return tabular
}

// Child count the just-opened container `node` at `at` will emit (or < 0 if partial), accounting for sorted/tabular rows.
// Invariant: `w.depth > 0` guarantees `w.frames[w.depth - 1]` is in bounds.
@(require_results)
tree_open_count :: #force_inline proc(w: ^Tree, at: tape.Node_Index, node: tape.Node) -> int #no_bounds_check {
	count := tape.child_count(w.doc, at, node)
	if count < 0 || node.kind != .Object || w.depth == 0 {
		return count
	}
	f := &w.frames[w.depth - 1]
	if intrinsics.expect(f.sorted, false) {
		return len(w.pairs) - int(f.pairs_lo)
	}
	if intrinsics.expect(w.in_row, false) {
		return row_child_count(w, count)
	}
	return count
}

@(private = "file", cold)
row_child_count :: #force_no_inline proc(w: ^Tree, count: int) -> int {
	if w.row.once {
		return min(count, int(w.row.keys_n))
	}
	rc := w.row
	n := 0
	for {
		_, _, p := tape.next_child(w.reader, &rc, .Group)
		if p != .Found {
			break
		}
		n += 1
	}
	return n
}

// Open container at top of `w`'s stack, or `tape.ROOT` at top level. Invariant: `w.depth > 0` guards `w.frames[w.depth - 1]`.
@(require_results)
tree_parent :: #force_inline proc "contextless" (w: ^Tree) -> tape.Node_Index #no_bounds_check {
	return w.frames[w.depth - 1].node if w.depth > 0 else tape.ROOT
}

// Whether `.Scalar`/`.Open` `step` is the last child of its parent container (false at root or inside a streaming table row).
// Invariant: `w.depth > 0` (`.Scalar`) and `w.depth >= 2` (`.Open`) guard `w.frames` indexing.
@(require_results)
tree_is_last :: #force_inline proc "contextless" (w: ^Tree, step: Step) -> bool #no_bounds_check {
	if w.in_row {
		return false
	}
	if step.kind == .Scalar {
		if w.depth == 0 {
			return false
		}
		f := &w.frames[w.depth - 1]
		if f.sorted {
			return int(f.children) == len(w.pairs) - int(f.pairs_lo)
		}
		return w.i == f.end
	}
	if step.kind == .Open {
		if w.depth < 2 {
			return false
		}
		cf := &w.frames[w.depth - 1]
		pf := &w.frames[w.depth - 2]
		if pf.sorted {
			pairs_end := int(cf.pairs_lo) if cf.sorted else len(w.pairs)
			return int(pf.children) == pairs_end - int(pf.pairs_lo)
		}
		return cf.end == pf.end
	}
	return false
}

// Whether object `at` contains a `#text` key (preventing pretty-print whitespace insertion); sets `w.err` on decode OOM.
@(require_results)
holds_text :: proc(w: ^Tree, at: tape.Node_Index, markup: bool) -> bool {
	if keys, is_row := tape.row_table_keys(w.doc, at); is_row {
		cells := min(int(w.nodes[at].n) - 1, len(keys))
		for k in keys[:cells] {
			if k.spelling & tape.SPELLING_DECODE == 0 && int(k.n) != len(tape.TEXT_KEY) {
				continue
			}
			name, ok := text_of_token(w, k)
			if !ok {
				if w.err != nil {
					return false
				}
			} else if name == tape.TEXT_KEY {
				return true
			}
		}
		return false
	}
	end := tape.node_after(w.doc, at)
	for k := at + 1; k < end; {
		val := tape.node_after(w.doc, k)
		t := w.nodes[k]
		if markup {
			if tape.is_text_key(t) {
				return true
			}
		} else if t.kind <= .Plain {
			if t.spelling & tape.SPELLING_DECODE != 0 || int(t.n) == len(tape.TEXT_KEY) {
				name, ok := text_of(w, k)
				if !ok {
					if w.err != nil {
						return false
					}
				} else if name == tape.TEXT_KEY {
					return true
				}
			}
		}
		k = tape.node_after(w.doc, val)
	}
	return false
}

// Frees walk state and returns all dropped fact kinds (unsupported kinds plus unvisited/key facts).
tree_end :: proc(w: ^Tree) -> tape.Facts {
	hook.free_stack(w.frames, w.held, int(w.frames_inline), w.allocator)
	if w.scratch != nil {
		delete(w.scratch, w.allocator)
	}
	if w.in_row {
		tape.destroy_children(&w.row)
	}
	if cap(w.pairs) > 0 {
		delete(w.pairs)
	}
	if cap(w.key_buf) > 0 {
		delete(w.key_buf)
	}
	if tree_facts(w) && w.fact < len(w.facts) {
		seen: tape.Facts
		if w.sort_keys {
			// Under `sort_keys` every non-key node is visited, so remaining held facts are on keys.
			for k := w.first; k < len(w.facts) && w.facts[k].node < w.end; k += 1 {
				if w.nodes[w.facts[k].node].role == .Key {
					seen += {w.facts[k].kind}
				}
			}
		} else {
			for ; w.fact < len(w.facts) && w.facts[w.fact].node < w.end; w.fact += 1 {
				seen += {w.facts[w.fact].kind}
			}
		}
		w.dropped += seen & w.holds
	}
	return w.dropped
}

// Returns the next walk step (`.Done` repeatedly once complete).
// Invariant: `w.i <= w.end <= len(w.doc.nodes)`, `0 <= w.depth <= w.held`, `f.facts_lo + f.facts_n <= len(w.facts)`,
// and for sorted frames `f.pairs_lo + f.children <= len(w.pairs)`.
@(require_results)
tree_next :: #force_inline proc(w: ^Tree, $FACTS, $TABLES: bool) -> (s: Step) #no_bounds_check {
	at: tape.Node_Index
	if w.depth > 0 {
		f := &w.frames[w.depth - 1]
		when TABLES {
			if w.in_row {
				key, value, p := tape.next_child(w.reader, &w.row, .Group)
				if p == .Found {
					w.cell = tape.cell_key(w.reader, w.row)
					s.first, s.key, s.cell = f.children == 0, key, true
					f.children += 1
					return scalar_step(w, s, value, FACTS)
				}
				tape.destroy_children(&w.row)
				w.in_row = false
				w.i = f.end
			}
		}
		if intrinsics.expect(f.sorted, false) {
			if int(f.children) == len(w.pairs) - int(f.pairs_lo) {
				resize(&w.pairs, int(f.pairs_lo))
				w.i = f.end
				w.depth -= 1
				s = {node = f.node, depth = w.depth, kind = .Close, first = f.children == 0}
				when FACTS {
					s.facts = w.facts[f.facts_lo:][:f.facts_n]
				}
				return
			}
			s.first = f.children == 0
			p := w.pairs[int(f.pairs_lo) + int(f.children)]
			s.key, at = p.key, p.value
			when TABLES {
				if p.key == tape.NO_NODE {
					w.cell, s.cell = p.cell, true
				}
			}
		} else {
			if w.i == f.end {
				w.depth -= 1
				s = {node = f.node, depth = w.depth, kind = .Close, first = f.children == 0}
				when FACTS {
					s.facts = w.facts[f.facts_lo:][:f.facts_n]
				}
				return
			}
			s.first = f.children == 0
			if f.object {
				key_at := w.i
				s.key = key_at
				k := w.nodes[key_at]
				at = key_at + 1
				if intrinsics.expect(k.kind > .Plain, false) {
					at = key_at + tape.Node_Index(k.n)
				}
			} else {
				s.key = tape.NO_NODE
				at = w.i
			}
		}
		f.children += 1
	} else {
		if w.i == w.end || w.err != nil {
			return {kind = .Done, node = tape.NO_NODE, key = tape.NO_NODE}
		}
		s.first, s.key = true, tape.NO_NODE
		at = w.i
	}
	t := w.nodes[at]
	if t.kind < .Array {
		w.i = at + 1
		return scalar_step(w, s, at, FACTS)
	}
	d := w.depth
	s.node, s.depth, s.kind = at, d, .Open
	when FACTS {
		facts_lo := node_facts(w, at)
		s.facts = w.facts[facts_lo:w.fact]
	}
	if intrinsics.expect(t.spelling & tape.CONTAINER_PARTIAL != 0, false) {
		w.err = Refused{at, .Partial}
		w.i, w.depth = w.end, 0
		return {kind = .Done, node = tape.NO_NODE, key = tape.NO_NODE}
	}
	if intrinsics.expect(d == w.held, false) && !grow_frames(w) {
		w.i, w.depth = w.end, 0
		return {kind = .Done, node = tape.NO_NODE, key = tape.NO_NODE}
	}
	is_object := t.kind == .Object
	f := &w.frames[d]
	f^ = {node = at, end = at + tape.Node_Index(t.n), object = is_object}
	when FACTS {
		f.facts_lo, f.facts_n = u32(facts_lo), u32(len(s.facts))
	}
	w.depth = d + 1
	w.i = at + 1
	if intrinsics.expect(is_object && w.sort_keys, false) {
		if !sort_members(w, f) {
			return {kind = .Done, node = tape.NO_NODE, key = tape.NO_NODE}
		}
		return
	}
	when TABLES {
		if is_object && !open_row(w, at) {
			return {kind = .Done, node = tape.NO_NODE, key = tape.NO_NODE}
		}
	}
	return
}

@(private = "file", cold, require_results)
grow_frames :: #force_no_inline proc(w: ^Tree) -> bool {
	if w.held == 0 {
		raw, err := tape.alloc_exact(FRAME_ROOM * size_of(Frame), align_of(Frame), w.allocator)
		if err != nil {
			w.err = err
			return false
		}
		w.frames, w.held = ([^]Frame)(raw_data(raw)), FRAME_ROOM
		return true
	}
	if aerr := hook.grow_stack(&w.frames, &w.held, int(w.frames_inline), w.allocator); aerr != nil {
		w.err = aerr
		return false
	}
	return true
}

// Collects and sorts object members of `f` into `w.pairs[f.pairs_lo:]`; sets `w.err` and halts walk on failure.
// Bytewise `a < b` eight bytes at a time, inline where `runtime.string_cmp` is a call per compare.
@(private = "file", require_results)
name_less :: #force_inline proc "contextless" (a, b: string) -> bool #no_bounds_check {
	n := min(len(a), len(b))
	i := 0
	for ; i + 8 <= n; i += 8 {
		x := intrinsics.unaligned_load((^u64be)(raw_data(a)[i:]))
		y := intrinsics.unaligned_load((^u64be)(raw_data(b)[i:]))
		if x != y {
			return x < y
		}
	}
	for ; i < n; i += 1 {
		if a[i] != b[i] {
			return a[i] < b[i]
		}
	}
	return len(a) < len(b)
}

// A member's place in a sort: the first eight bytes of its name, big-endian and zero-padded, decide most compares.
@(private = "file")
Rank :: struct {
	key:  u64,
	name: string,
	at:   int,
}

@(private = "file")
name_prefix :: #force_inline proc "contextless" (s: string) -> u64 #no_bounds_check {
	if len(s) >= 8 {
		return u64(intrinsics.unaligned_load((^u64be)(raw_data(s))))
	}
	x: u64
	for i in 0 ..< len(s) {
		x |= u64(s[i]) << uint(56 - 8 * i)
	}
	return x
}

@(private = "file")
rank_less :: #force_inline proc "contextless" (a, b: Rank, length_first: bool) -> bool {
	if length_first && len(a.name) != len(b.name) {
		return len(a.name) < len(b.name)
	}
	if a.key != b.key {
		return a.key < b.key
	}
	return name_less(a.name, b.name)
}

@(private = "file")
SORT_INSERTION_MAX :: 200

@(private = "file", cold)
sort_members :: #force_no_inline proc(w: ^Tree, f: ^Frame) -> bool {
	Sort_Entry :: struct {
		pair:   Pair,
		name:   string,
		buf_lo: int, // >= 0: slice in `w.key_buf[buf_lo:][:buf_n]`; < 0: `name` points to stable storage
		buf_n:  int,
	}
	f.sorted, f.pairs_lo = true, u32(len(w.pairs))
	err: runtime.Allocator_Error
	if count := tape.child_count(w.doc, f.node, w.nodes[f.node]); count > 0 {
		err = reserve(&w.pairs, int(f.pairs_lo) + count)
	}
	listed := false
	if err == nil && tree_tables(w) {
		c: tape.Children
		p: tape.Presence
		c, p, err = tape.children(w.reader, f.node, w.allocator, .Group)
		defer tape.destroy_children(&c)
		if err == nil && p == .Found && c.keys_n != 0 {
			listed = true
			for err == nil {
				key, value, q := tape.next_child(w.reader, &c, .Group)
				if q != .Found {
					break
				}
				_, err = append(&w.pairs, Pair{cell = tape.cell_key(w.reader, c), key = key, value = value})
			}
		}
	}
	if !listed && err == nil {
		for k := f.node + 1; err == nil && k < f.end; {
			value := tape.node_after(w.doc, k)
			_, err = append(&w.pairs, Pair{key = k, value = value})
			k = tape.node_after(w.doc, value)
		}
	}
	if err != nil {
		w.err = err
		w.i, w.depth = w.end, 0
		return false
	}
	members := w.pairs[f.pairs_lo:]
	n := len(members)
	if n == 0 {
		return true
	}
	inline_entries: [64]Sort_Entry = ---
	entries := inline_entries[:n] if n <= len(inline_entries) else nil
	if entries == nil {
		if entries, err = make([]Sort_Entry, n, w.allocator); err != nil {
			w.err = err
			w.i, w.depth = w.end, 0
			return false
		}
	}
	defer if n > len(inline_entries) {
		delete(entries, w.allocator)
	}
	clear(&w.key_buf)
	has_buffered := false
	for m, idx in members {
		s: string
		ok: bool
		if m.key == tape.NO_NODE {
			s, ok = text_of_token(w, m.cell)
		} else if w.nodes[m.key].kind > .Plain {
			entries[idx] = {pair = m, buf_lo = -1}
			continue
		} else {
			s, ok = text_of(w, m.key)
		}
		if !ok {
			if w.err == nil {
				w.err = Refused{m.key if m.key != tape.NO_NODE else f.node, .No_Spelling}
			}
			w.i, w.depth = w.end, 0
			return false
		}
		if in_scratch(w, s) {
			lo := len(w.key_buf)
			if _, err = append(&w.key_buf, s); err != nil {
				w.err = err
				w.i, w.depth = w.end, 0
				return false
			}
			entries[idx] = {pair = m, buf_lo = lo, buf_n = len(s)}
			has_buffered = true
		} else {
			entries[idx] = {pair = m, name = s, buf_lo = -1}
		}
	}
	if has_buffered {
		for &e in entries {
			if e.buf_lo >= 0 {
				e.name = string(w.key_buf[e.buf_lo:][:e.buf_n])
			}
		}
	}
	order_inline: [64]Rank = ---
	order := order_inline[:n] if n <= len(order_inline) else nil
	if order == nil {
		if order, err = make([]Rank, n, w.allocator); err != nil {
			w.err = err
			w.i, w.depth = w.end, 0
			return false
		}
	}
	defer if n > len(order_inline) {
		delete(order, w.allocator)
	}
	for &e, idx in entries {
		order[idx] = {key = name_prefix(e.name), name = e.name, at = idx}
	}
	length_first := w.length_first
	if n <= SORT_INSERTION_MAX {
		// The comparator is inlined here, `slice.stable_sort_by` calls it through a pointer per compare.
		for i in 1 ..< n {
			e := order[i]
			j := i
			for ; j > 0; j -= 1 {
				if !rank_less(e, order[j - 1], length_first) {
					break
				}
				order[j] = order[j - 1]
			}
			order[j] = e
		}
	} else if length_first {
		slice.stable_sort_by(order, proc(a, b: Rank) -> bool { return rank_less(a, b, true) })
	} else {
		slice.stable_sort_by(order, proc(a, b: Rank) -> bool { return rank_less(a, b, false) })
	}
	sorted := entries
	for r, idx in order {
		members[idx] = sorted[r.at].pair
	}
	if w.no_dups {
		prev := -1
		for r, idx in order {
			e := sorted[r.at]
			if e.pair.key != tape.NO_NODE && w.nodes[e.pair.key].kind > .Plain {
				continue
			}
			if prev >= 0 && e.name == order[prev].name {
				k := e.pair.key
				w.err = Refused{k if k != tape.NO_NODE else f.node, .No_Spelling}
				w.i, w.depth = w.end, 0
				return false
			}
			prev = idx
		}
	}
	return true
}

@(private = "file")
scalar_step :: #force_inline proc(w: ^Tree, s: Step, at: tape.Node_Index, $FACTS: bool) -> Step {
	s := s
	s.node, s.depth, s.kind = at, w.depth, .Scalar
	when FACTS {
		lo := node_facts(w, at)
		s.facts = w.facts[lo:w.fact]
	}
	return s
}

// Advances `w.fact` past `at`'s facts, marking skipped held facts dropped, and returns the start of `at`'s facts.
// Invariant: `0 <= w.fact <= len(w.facts)`.
node_facts :: #force_inline proc "contextless" (w: ^Tree, at: tape.Node_Index) -> int #no_bounds_check {
	if w.sort_keys {
		w.fact = facts_from(w.facts, at, w.fact)
	} else {
		for w.fact < len(w.facts) && w.facts[w.fact].node < at {
			w.dropped += {w.facts[w.fact].kind} & w.holds
			w.fact += 1
		}
	}
	lo := w.fact
	for w.fact < len(w.facts) && w.facts[w.fact].node == at {
		w.fact += 1
	}
	return lo
}

// Exponential search from `near` for the first fact with `node >= at`. Invariant: `facts` sorted by `node` and `near >= 0`.
@(private = "file", require_results)
facts_from :: proc "contextless" (facts: []tape.Fact, at: tape.Node_Index, near: int) -> int #no_bounds_check {
	f := min(near, len(facts))
	lo, hi := f, f
	step := 1
	if f < len(facts) && facts[f].node < at {
		lo = f + 1
		hi = lo
		for hi < len(facts) && facts[hi].node < at {
			lo = hi + 1
			if step >= len(facts) - lo {
				hi = len(facts)
				break
			}
			hi = lo + step
			step = step * 2 if step <= max(int) / 2 else max(int)
		}
		hi = min(hi, len(facts))
	} else {
		for lo > 0 && facts[lo - 1].node >= at {
			hi = lo - 1
			if step >= hi {
				lo = 0
				break
			}
			lo = hi - step
			step = step * 2 if step <= max(int) / 2 else max(int)
		}
	}
	for lo < hi {
		mid := lo + (hi - lo) >> 1
		if facts[mid].node < at {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

@(private = "file", cold)
open_row :: #force_no_inline proc(w: ^Tree, at: tape.Node_Index) -> bool {
	c, p, err := tape.children(w.reader, at, w.allocator, .Group)
	if err != nil {
		w.err = err
		w.i, w.depth = w.end, 0
		return false
	}
	if p == .Found && c.keys_n != 0 {
		w.row, w.in_row = c, true
		return true
	}
	tape.destroy_children(&c)
	return true
}
