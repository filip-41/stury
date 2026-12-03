package css

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"

// Matching walks the elements of a markup document in preorder using an explicit level stack (`levels`) and open-chain
// frame stack (`frames`), so document depth costs no native stack. Each element is tested against the selector from
// its last compound leftward through the frames its combinators reach; `.Child` loops iteratively and total recursion
// across nested selectors is bounded by `MAX_COMPOUNDS`. An element is a member of an element's value, or of the
// document's root, whose key is not `#text`.

// Default step cap when `Options.budget.steps` is 0, preventing exponential backtracking on adversarial selectors.
DEFAULT_MAX_STEPS :: u64(10_000_000)

// What a select needs beside the selector and the document.
Options :: struct {
	// Element and attribute names compare ASCII case-insensitively, as HTML's do. An attribute value compares as
	// written unless the selector's `i` flag says otherwise.
	fold:      bool,
	// Skip computing and storing relative path steps in `Found.steps` when only matched value nodes are needed.
	no_paths:  bool,
	// Resource limits for the select (`budget.steps`, 0 uses `DEFAULT_MAX_STEPS`).
	budget:    tape.Budget,
	// Optional cross-thread cancellation flag checked via relaxed atomic load (non-zero aborts cleanly with `.Steps`).
	cancel:    ^u32,
}

// One step of the path from the element a select starts at to an element it found: the key of the member, and for a
// name its parent repeats the place among the members of that name, from 0, else -1.
Step :: struct {
	key:   tape.Node_Index,
	index: i32,
}

// An element a select found: the node of its value, and its steps in `Found.steps` (empty when `Options.no_paths` is set).
Match :: struct {
	value: tape.Node_Index,
	lo, n: u32,
}

// What a select found, in document order. `destroy_found` frees it.
// `partial` is true when the document holds only part of its values and could not be selected from.
Found :: struct {
	matches: [dynamic]Match,
	steps:   [dynamic]Step,
	partial: bool,
}

// The steps from the element the select started at to the one `m` found.
@(require_results)
steps_of :: proc "contextless" (found: ^Found, m: Match) -> []Step {
	return found.steps[m.lo:][:m.n]
}

destroy_found :: proc(found: ^Found) {
	delete(found.matches)
	delete(found.steps)
	found^ = {}
}

// Lightweight cursor over a whole, non-tabular `.Object` container's direct members (`[next, end)`).
@(private = "file")
Child_Range :: struct {
	next, end: tape.Node_Index,
}

// An element the match can reach: its key and value nodes, its preceding sibling element (`NO_NODE` when first or
// uncached on a temporary chained-`+` frame), its parent's frame (-1 for a member of the document's root), its place
// among its parent's elements from 1, and its depth below the root from 0.
@(private = "file")
Frame :: struct {
	key, value:           tape.Node_Index,
	prev_key, prev_value: tape.Node_Index,
	parent:               i32,
	index:                u32,
	depth:                u32,
}

// An element being walked: its child range, the last element child yielded, its frame, the children walked so far, and
// the frame count its children's frames start at.
@(private = "file")
Level :: struct {
	children:   Child_Range,
	prev_key:   tape.Node_Index,
	prev_value: tape.Node_Index,
	frame:      i32,
	count:      u32,
	top:        u32,
}

#assert(size_of(Level) == 28)

// The place of the last element a level gave a path step to, so that the next one of the same name in the same parent
// counts from it rather than from the first, and a shared ancestor hits in O(1).
@(private = "file")
Group_Run :: struct {
	parent, key, value: tape.Node_Index,
	index, count:       i32,
}

@(private = "file")
Matcher :: struct {
	doc:         ^tape.Document,
	sel:         ^Selector,
	opts:        Options,
	frames:      [dynamic]Frame,
	levels:      [dynamic]Level,
	runs:        [dynamic]Group_Run, // by depth
	scratch:     [dynamic]u8,
	steps_rem:   u64,
	steps_left:  u64,
	match_depth: int,
	err:         tape.Error,
}

// The elements of `doc` below node `from` that `sel` matches, in document order, in `allocator`. `from` is the root,
// or the value of an element, which `:root`, the combinators and the positions still read in the document's whole
// tree. Any other node, and a document that holds only part of its values, have no matches. The walk reads each element
// once and allocates only for its frames and the answer. `:has` walks the element's subtree (or direct children for
// 1-compound `>`), or its following siblings for `+` and `~`, `~` and the counts of `:nth-*` read the element's
// siblings; element and attribute names decode into a 64-byte stack buffer, attribute values and `:empty` text into a
// 256-byte stack buffer, and anything longer into one growing scratch buffer.
@(require_results)
select :: proc(doc: ^tape.Document, from: tape.Node_Index, sel: ^Selector, opts: Options, allocator := context.allocator) -> (found: Found, err: tape.Error) {
	max_steps := opts.budget.steps if opts.budget.steps != 0 else DEFAULT_MAX_STEPS
	first_chunk := min(max_steps, u64(1024)) if opts.cancel != nil else max_steps
	m := Matcher {
		doc        = doc,
		sel        = sel,
		opts       = opts,
		frames     = make([dynamic]Frame, allocator),
		levels     = make([dynamic]Level, allocator),
		runs       = make([dynamic]Group_Run, allocator),
		scratch    = make([dynamic]u8, allocator),
		steps_rem  = first_chunk,
		steps_left = max_steps - first_chunk,
	}
	defer delete(m.frames)
	defer delete(m.levels)
	defer delete(m.runs)
	defer delete(m.scratch)
	found = {
		matches = make([dynamic]Match, allocator),
		steps   = make([dynamic]Step, allocator),
	}
	if .Cut in doc.flags || (doc.partial != nil && (.Borrowed not_in doc.flags || subtree_has_partial(doc, from) || ancestors_have_partial(doc, from))) {
		found.partial = true
		return found, nil
	}
	if doc.ext != nil {
		if _, tabular := doc.ext.format.(tape.Tabular_Ext); tabular {
			return found, nil
		}
	}
	if opts.cancel != nil && intrinsics.atomic_load_explicit(opts.cancel, .Relaxed) != 0 {
		destroy_found(&found)
		return {}, tape.Exceeded{at = tape.NO_BYTE, kind = .Steps}
	}
	if len(doc.nodes) > 0 && from < tape.Node_Index(len(doc.nodes)) {
		base := start(&m, from)
		for f in walk_next(&m, 0) {
			if !match_list(&m, sel.list, f, -1) {
				if m.err != nil {
					break
				}
				continue
			}
			if m.err != nil {
				break
			}
			if opts.no_paths {
				if _, aerr := append(&found.matches, Match{value = m.frames[f].value}); aerr != nil {
					m.err = aerr
					break
				}
			} else {
				record(&m, &found, f, base)
				if m.err != nil {
					break
				}
			}
		}
	}
	if m.err != nil {
		destroy_found(&found)
		return {}, m.err
	}
	return found, nil
}

// Opens the walk below node `from` with the frames of the elements above it, and returns the frame of its element, -1
// for the root. A `from` that is no element's value and not the root opens none.
@(private = "file")
start :: proc(m: ^Matcher, from: tape.Node_Index) -> (base: i32) {
	base = -1
	at := tape.ROOT
	for at != from {
		if m.doc.nodes[at].kind != .Object {
			return -1
		}
		it := children_at(m.doc, at)
		count: u32
		prev_k, prev_v := tape.NO_NODE, tape.NO_NODE
		found := false
		for g in next_element(m.doc, &it) {
			count += 1
			if from >= g.value && from < tape.node_after(m.doc, g.value) {
				if !push_frame(m, {key = g.key, value = g.value, prev_key = prev_k, prev_value = prev_v, parent = base, index = count, depth = 0 if base < 0 else m.frames[base].depth + 1}) {
					return -1
				}
				base, at, found = i32(len(m.frames) - 1), g.value, true
				break
			}
			prev_k, prev_v = g.key, g.value
		}
		if !found {
			return -1
		}
	}
	if m.doc.nodes[from].kind == .Object {
		if _, err := append(&m.levels, Level{children = children_at(m.doc, from), prev_key = tape.NO_NODE, prev_value = tape.NO_NODE, frame = base, top = u32(len(m.frames))}); err != nil {
			m.err = err
			return -1
		}
	}
	return base
}

// Adds the path to frame `f`'s element, from the element at frame `base`, to `found`.
@(private = "file")
record :: proc(m: ^Matcher, found: ^Found, f, base: i32) {
	if f != base {
		base_depth := -1 if base < 0 else int(m.frames[base].depth)
		if steps_needed := u64(int(m.frames[f].depth) - base_depth); !take_steps(m, steps_needed) {
			return
		}
	}
	lo := len(found.steps)
	for g := f; g != base; g = m.frames[g].parent {
		idx := group_index(m, g)
		if m.err != nil {
			return
		}
		if _, err := append(&found.steps, Step{key = m.frames[g].key, index = idx}); err != nil {
			m.err = err
			return
		}
	}
	steps := found.steps[lo:]
	if u64(lo) > u64(max(u32)) || u64(len(steps)) > u64(max(u32)) {
		m.err = runtime.Allocator_Error.Out_Of_Memory
		return
	}
	for i in 0 ..< len(steps) / 2 {
		steps[i], steps[len(steps) - 1 - i] = steps[len(steps) - 1 - i], steps[i]
	}
	if _, err := append(&found.matches, Match{value = m.frames[f].value, lo = u32(lo), n = u32(len(steps))}); err != nil {
		m.err = err
	}
}

// The place of frame `g`'s element among its parent's members of its name, from 0, -1 when it is the only one. A
// shared ancestor hits the cached run in O(1); a later sibling of the same name advances from where the last left off.
@(private = "file")
group_index :: proc(m: ^Matcher, g: i32) -> i32 {
	at := m.frames[g]
	parent := parent_node(m, at)
	for len(m.runs) <= int(at.depth) {
		if _, err := append(&m.runs, Group_Run{parent = tape.NO_NODE}); err != nil {
			m.err = err
			return -1
		}
	}
	run := &m.runs[at.depth]
	if run.parent == parent && at.value == run.value {
		return run.index if run.count > 1 else -1
	}
	if run.parent == parent && at.value > run.value && same_type(m, run.key, at.key) {
		index := run.index
		it := children_from(m.doc, parent, run.value)
		for elem in next_element(m.doc, &it) {
			if !take_step(m) {
				return -1
			}
			if elem.value == at.value {
				break
			}
			if same_type(m, elem.key, at.key) {
				index += 1
			}
			if m.err != nil {
				return -1
			}
		}
		run.index, run.key, run.value = index + 1, at.key, at.value
		return run.index if run.count > 1 else -1
	}
	if m.err != nil {
		return -1
	}
	index, count := i32(0), i32(0)
	it := children_at(m.doc, parent)
	for elem in next_element(m.doc, &it) {
		if !take_step(m) {
			return -1
		}
		if !same_type(m, elem.key, at.key) {
			if m.err != nil {
				return -1
			}
			continue
		}
		if elem.value == at.value {
			index = count
		}
		count += 1
	}
	run^ = {parent = parent, key = at.key, value = at.value, index = index, count = count}
	return index if count > 1 else -1
}

// Whether `from` or any container inside its subtree was kept only in part by a path read.
// Invariant: `doc.nodes` is a valid preorder tape where every container's `node_after` is `<= len(doc.nodes)`.
@(private = "file")
subtree_has_partial :: proc "contextless" (doc: ^tape.Document, from: tape.Node_Index) -> bool #no_bounds_check {
	if doc.partial == nil || len(doc.nodes) == 0 || from >= tape.Node_Index(len(doc.nodes)) {
		return false
	}
	end := tape.node_after(doc, from)
	for i := from; i < end; i += 1 {
		if t := doc.nodes[i]; t.kind > .Plain && t.spelling & tape.CONTAINER_PARTIAL != 0 {
			return true
		}
	}
	return false
}

// Whether any container strictly enclosing `from` was kept only in part by a path read.
// Invariant: `doc.nodes` is a valid preorder tape where every container's `node_after` is `<= len(doc.nodes)`.
@(private = "file")
ancestors_have_partial :: proc "contextless" (doc: ^tape.Document, from: tape.Node_Index) -> bool #no_bounds_check {
	if len(doc.nodes) == 0 || from == tape.ROOT || from >= tape.Node_Index(len(doc.nodes)) {
		return false
	}
	at := tape.ROOT
	for at < from {
		t := doc.nodes[at]
		if t.kind <= .Plain {
			return false
		}
		if t.spelling & tape.CONTAINER_PARTIAL != 0 {
			return true
		}
		end := at + tape.Node_Index(t.n)
		child := at + 1
		found := false
		for child < end {
			if t.kind == .Object {
				val := tape.node_after(doc, child)
				if val < end {
					val_end := tape.node_after(doc, val)
					if from >= val && from < val_end {
						at, found = val, true
						break
					}
					child = val_end
					continue
				}
			}
			val_end := tape.node_after(doc, child)
			if from >= child && from < val_end {
				at, found = child, true
				break
			}
			child = val_end
		}
		if !found {
			return false
		}
	}
	return false
}

// Whether keys `a` and `b` have the same element type name, folding ASCII case when `m.opts.fold` is set.
@(private = "file")
same_type :: proc(m: ^Matcher, a, b: tape.Node_Index) -> bool #no_bounds_check {
	ta, tb := m.doc.nodes[a], m.doc.nodes[b]
	if sa, oka := node_string_plain(m, ta); oka {
		if sb, okb := node_string_plain(m, tb); okb {
			return names_equal(m.opts.fold, sa, sb)
		}
	}
	if !m.opts.fold && .Held not_in m.doc.flags && m.doc.format != nil && m.doc.format.same_text != nil {
		return m.doc.format.same_text(m.doc.src, ta, m.doc.src, tb)
	}
	abuf, bbuf: [64]u8 = ---, ---
	sa, aok := tape.node_text(m.doc, ta, abuf[:])
	sb, bok := tape.node_text(m.doc, tb, bbuf[:])
	if !aok || !bok {
		ra := tape.text_room(m.doc, ta)
		rb := tape.text_room(m.doc, tb)
		if err := non_zero_resize(&m.scratch, ra + rb); err != nil {
			m.err = err
			return false
		}
		sa, _ = tape.node_text(m.doc, ta, m.scratch[:ra])
		sb, _ = tape.node_text(m.doc, tb, m.scratch[ra:ra + rb])
	}
	return names_equal(m.opts.fold, sa, sb)
}

// The members of the whole, non-tabular `.Object` container at `at`, as written.
// Invariant: `at < len(doc.nodes)` and `doc.nodes[at].kind == .Object`.
@(private = "file")
children_at :: #force_inline proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> Child_Range #no_bounds_check {
	return {next = at + 1, end = at + tape.Node_Index(doc.nodes[at].n)}
}

// The members of `parent` strictly following the direct child whose value sits at `after_value`.
// Invariant: `parent < len(doc.nodes)`, `doc.nodes[parent].kind == .Object`, and `after_value` lies inside it.
@(private = "file")
children_from :: #force_inline proc "contextless" (doc: ^tape.Document, parent, after_value: tape.Node_Index) -> Child_Range #no_bounds_check {
	return {next = tape.node_after(doc, after_value), end = parent + tape.Node_Index(doc.nodes[parent].n)}
}

@(private = "file", cold)
skip_non_scalar_key :: #force_no_inline proc "contextless" (doc: ^tape.Document, key, end: tape.Node_Index) -> tape.Node_Index #no_bounds_check {
	kn := doc.nodes[key]
	val := key + (tape.Node_Index(kn.n) if kn.kind > .Plain else 1)
	return tape.node_after(doc, val) if val < end else end
}

// The next element of `r`, its parent, prev, index and depth unset.
// Invariant: `r.next <= r.end <= len(doc.nodes)` and each member in `[r.next, r.end)` is a key followed by its value.
@(private = "file")
next_element :: #force_inline proc "contextless" (doc: ^tape.Document, r: ^Child_Range) -> (Frame, bool) #no_bounds_check {
	for r.next + 1 < r.end {
		key := r.next
		kn := doc.nodes[key]
		// Combine `role == .Key` and `kind <= .Plain` into one range check (`0x0100..=0x0106`), keeping container keys
		// and non-key tokens off the hot scalar element loop.
		kr := u16(kn.kind) | (u16(kn.role) << 8)
		if intrinsics.expect(kr - (u16(tape.Role.Key) << 8) <= u16(tape.Kind.Plain), true) {
			value := key + 1
			r.next = tape.node_after(doc, value)
			if !tape.is_text_key(kn) {
				return {key = key, value = value}, true
			}
			continue
		}
		r.next = skip_non_scalar_key(doc, key, r.end)
	}
	return {}, false
}

// The node of the value of frame `f`'s parent, the root for a member of it.
@(private = "file")
parent_node :: #force_inline proc "contextless" (m: ^Matcher, f: Frame) -> tape.Node_Index {
	return m.frames[f.parent].value if f.parent >= 0 else tape.ROOT
}

@(private = "file")
push_frame :: #force_inline proc(m: ^Matcher, f: Frame) -> bool {
	if _, err := append(&m.frames, f); err != nil {
		m.err = err
		return false
	}
	return true
}

@(private = "file")
take_step :: #force_inline proc "contextless" (m: ^Matcher) -> bool {
	if intrinsics.expect(m.steps_rem == 0, false) {
		return step_refill(m)
	}
	m.steps_rem -= 1
	return true
}

@(private = "file")
take_steps :: #force_inline proc "contextless" (m: ^Matcher, n: u64) -> bool {
	if intrinsics.expect(m.steps_rem >= n, true) {
		m.steps_rem -= n
		return true
	}
	return step_refill_n(m, n)
}

@(private = "file", cold)
step_refill_n :: #force_no_inline proc "contextless" (m: ^Matcher, n: u64) -> bool {
	if m.opts.cancel != nil && intrinsics.atomic_load_explicit(m.opts.cancel, .Relaxed) != 0 {
		m.err = tape.Exceeded{at = tape.NO_BYTE, kind = .Steps}
		return false
	}
	need := n - m.steps_rem
	if m.steps_left < need {
		m.steps_rem, m.steps_left = 0, 0
		m.err = tape.Exceeded{at = tape.NO_BYTE, kind = .Steps}
		return false
	}
	m.steps_left -= need
	chunk := min(m.steps_left, u64(1024)) if m.opts.cancel != nil else m.steps_left
	m.steps_left -= chunk
	m.steps_rem = chunk
	return true
}

@(private = "file", cold)
step_refill :: #force_no_inline proc "contextless" (m: ^Matcher) -> bool {
	if m.opts.cancel != nil && intrinsics.atomic_load_explicit(m.opts.cancel, .Relaxed) != 0 {
		m.err = tape.Exceeded{at = tape.NO_BYTE, kind = .Steps}
		return false
	}
	if m.steps_left == 0 {
		m.err = tape.Exceeded{at = tape.NO_BYTE, kind = .Steps}
		return false
	}
	chunk := min(m.steps_left, u64(1024)) if m.opts.cancel != nil else m.steps_left
	m.steps_left -= chunk
	m.steps_rem = chunk - 1
	return true
}

// The frame of the next element in preorder of the levels past `base`, which it leaves when they are walked.
@(private = "file")
walk_next :: proc(m: ^Matcher, base: int) -> (frame: i32, ok: bool) {
	for len(m.levels) > base && m.err == nil {
		lv := &m.levels[len(m.levels) - 1]
		f, more := next_element(m.doc, &lv.children)
		if !more {
			pop(&m.levels)
			continue
		}
		lv.count += 1
		f.prev_key, f.prev_value = lv.prev_key, lv.prev_value
		lv.prev_key, lv.prev_value = f.key, f.value
		f.parent, f.index = lv.frame, lv.count
		f.depth = 0 if lv.frame < 0 else m.frames[lv.frame].depth + 1
		resize(&m.frames, int(lv.top))
		push_frame(m, f) or_break
		frame = i32(len(m.frames) - 1)
		if m.doc.nodes[f.value].kind == .Object {
			if _, err := append(&m.levels, Level{children = children_at(m.doc, f.value), prev_key = tape.NO_NODE, prev_value = tape.NO_NODE, frame = frame, top = u32(len(m.frames))}); err != nil {
				m.err = err
				break
			}
		}
		return frame, true
	}
	return -1, false
}

@(private = "file")
match_list :: proc(m: ^Matcher, list: Run, f: i32, anchor: i32) -> bool {
	for c in m.sel.complexes[list.lo:][:list.n] {
		if match_at(m, c, int(c.compounds.n) - 1, f, anchor) {
			return true
		}
		if m.err != nil {
			return false
		}
	}
	return false
}

// Whether compound `start_j` of `c` matches frame `start_f` and what stands left of it matches the frames its
// combinators reach. `anchor` is the frame of the element `:has` tests, which the first compound of a relative
// selector relates to, or -1.
@(private = "file")
match_at :: proc(m: ^Matcher, c: Complex, start_j: int, start_f: i32, anchor: i32) -> bool {
	if m.err != nil {
		return false
	}
	if m.match_depth >= MAX_COMPOUNDS {
		m.err = tape.Exceeded{at = tape.NO_BYTE, kind = .Depth}
		return false
	}
	m.match_depth += 1
	defer m.match_depth -= 1

	j, f := start_j, start_f
	for {
		if !take_step(m) {
			return false
		}
		compound := m.sel.compounds[int(c.compounds.lo) + j]
		for &t in m.sel.tests[compound.tests.lo:][:compound.tests.n] {
			if !test(m, &t, f) {
				return false
			}
		}
		if j == 0 && !c.relative {
			return true
		}
		switch compound.combinator {
		case .Child:
			parent := m.frames[f].parent
			if parent < 0 {
				return false
			}
			if j == 0 {
				return anchor >= 0 && m.frames[parent].parent == m.frames[anchor].parent && m.frames[parent].index == m.frames[anchor].index
			}
			j -= 1
			f = parent
			continue
		case .Descendant:
			for up := m.frames[f].parent; up >= 0; up = m.frames[up].parent {
				if left_of(m, c, j, up, anchor) {
					return true
				}
				if m.err != nil {
					return false
				}
			}
			return false
		case .Next:
			at := m.frames[f]
			if at.index <= 1 {
				return false
			}
			if at.prev_key != tape.NO_NODE {
				before := Frame {
					key        = at.prev_key,
					value      = at.prev_value,
					prev_key   = tape.NO_NODE,
					prev_value = tape.NO_NODE,
					parent     = at.parent,
					index      = at.index - 1,
					depth      = at.depth,
				}
				return sibling_left_of(m, c, j, before, anchor)
			}
			// Fallback for chained `+` (`a + b + c`) where `at` is a temporary sibling frame without a cached predecessor.
			it := children_at(m.doc, parent_node(m, at))
			before := Frame{prev_key = tape.NO_NODE, prev_value = tape.NO_NODE, parent = at.parent, depth = at.depth}
			prev_k, prev_v := tape.NO_NODE, tape.NO_NODE
			for g in next_element(m.doc, &it) {
				if !take_step(m) {
					return false
				}
				if before.index + 1 == at.index {
					break
				}
				before = {key = g.key, value = g.value, prev_key = prev_k, prev_value = prev_v, parent = at.parent, index = before.index + 1, depth = at.depth}
				prev_k, prev_v = g.key, g.value
			}
			return before.index > 0 && sibling_left_of(m, c, j, before, anchor)
		case .Subsequent:
			at := m.frames[f]
			if at.index <= 1 {
				return false
			}
			it := children_at(m.doc, parent_node(m, at))
			before := Frame{prev_key = tape.NO_NODE, prev_value = tape.NO_NODE, parent = at.parent, depth = at.depth}
			prev_k, prev_v := tape.NO_NODE, tape.NO_NODE
			for g in next_element(m.doc, &it) {
				if !take_step(m) {
					return false
				}
				if before.index + 1 == at.index {
					break
				}
				before = {key = g.key, value = g.value, prev_key = prev_k, prev_value = prev_v, parent = at.parent, index = before.index + 1, depth = at.depth}
				prev_k, prev_v = g.key, g.value
				if sibling_left_of(m, c, j, before, anchor) {
					return true
				}
				if m.err != nil {
					return false
				}
			}
			return false
		}
		return false
	}
}

// Whether frame `g` matches what stands left of compound `j`: compound `j - 1`, or for the first compound of a
// relative selector the anchor, the element with the anchor's parent and place.
@(private = "file")
left_of :: proc(m: ^Matcher, c: Complex, j: int, g: i32, anchor: i32) -> bool {
	if j == 0 {
		return anchor >= 0 && m.frames[g].parent == m.frames[anchor].parent && m.frames[g].index == m.frames[anchor].index
	}
	return match_at(m, c, j - 1, g, anchor)
}

// `left_of` for a sibling, which has a frame only while it is tested.
@(private = "file")
sibling_left_of :: proc(m: ^Matcher, c: Complex, j: int, sibling: Frame, anchor: i32) -> bool {
	n := len(m.frames)
	push_frame(m, sibling) or_return
	ok := left_of(m, c, j, i32(n), anchor)
	resize(&m.frames, n)
	return ok
}

@(private = "file")
test :: proc(m: ^Matcher, t: ^Test, f: i32) -> bool {
	if t.kind == .Type {
		tok := m.doc.nodes[m.frames[f].key]
		if s, ok := node_string_plain(m, tok); ok {
			return type_named(m, t, tok, s)
		}
		buf: [64]u8 = ---
		s := node_string(m, tok, buf[:])
		return m.err == nil && names_equal(m.opts.fold, s, text(m, t.payload.named.name))
	}
	at := m.frames[f]
	#partial switch t.kind {
	case .Attribute:
		return attribute(m, t^, at)
	case .Is:
		return match_list(m, t.list, f, -1)
	case .Not:
		ok := match_list(m, t.list, f, -1)
		return !ok && m.err == nil
	case .Has:
		return has(m, t.list, f)
	case .Root:
		if at.parent >= 0 || at.index != 1 {
			return false
		}
		it := children_from(m.doc, tape.ROOT, at.value)
		_, more := next_element(m.doc, &it)
		return !more
	case .Empty:
		return is_empty(m, m.doc.nodes[at.value])
	case .Nth:
		return nth(t.payload.nth.a, t.payload.nth.b, position(m, t^, f))
	}
	return false
}

// Whether the plain element name `s`, the text of `tok`, is the name of `.Type` test `t`: its length, then its first
// eight bytes as one word when they lie inside the source, and the rest.
@(private = "file")
type_named :: #force_inline proc(m: ^Matcher, t: ^Test, tok: tape.Token, s: string) -> bool #no_bounds_check {
	when ODIN_ENDIAN != .Little {
		#panic("type_named assumes a little-endian word")
	}
	name := t.payload.named.name
	if len(s) != int(name.n) {
		return false
	}
	if m.opts.fold {
		return fold_equal(s, text(m, name))
	}
	if tok.lo + 8 > u64(len(m.doc.src)) {
		return s == text(m, name)
	}
	mask := ~u64(0) if name.n >= 8 else 1 << (8 * u64(name.n)) - 1
	if (kernel.load8(raw_data(m.doc.src[tok.lo:])) ~ t.payload.named.word) & mask != 0 {
		return false
	}
	return name.n <= 8 || s == text(m, name)
}

// Whether the element whose value is `v` holds no child element and no text.
@(private = "file")
is_empty :: proc(m: ^Matcher, v: tape.Node) -> bool {
	#partial switch v.kind {
	case .Null:
		return true
	case .String, .Plain:
		if v.spelling & tape.SPELLING_DECODE == 0 {
			return v.n == 0
		}
		buf: [256]u8 = ---
		s := node_string(m, v, buf[:])
		return m.err == nil && len(s) == 0
	}
	return false
}

@(private = "file")
text :: #force_inline proc "contextless" (m: ^Matcher, r: Run) -> string {
	return string(m.sel.text[r.lo:][:r.n])
}

// Fast-path slice for an unescaped, unheld `.String`/`.Plain` token directly in `m.doc.src`.
@(private = "file")
node_string_plain :: #force_inline proc "contextless" (m: ^Matcher, t: tape.Token) -> (string, bool) #no_bounds_check {
	if u8(t.kind) - u8(tape.Kind.String) <= 1 && t.spelling & tape.SPELLING_DECODE == 0 && .Held not_in m.doc.flags {
		return string(m.doc.src[t.lo:][:t.n]), true
	}
	return "", false
}

// The text of token `t` of the document: its span, or its decode into `buf`, or into the matcher's buffer when `buf` is
// short, which the next call may overwrite.
@(private = "file")
node_string :: proc(m: ^Matcher, t: tape.Token, buf: []u8) -> string {
	s, ok := tape.node_text(m.doc, t, buf)
	if ok {
		return s
	}
	if err := non_zero_resize(&m.scratch, tape.text_room(m.doc, t)); err != nil {
		m.err = err
		return ""
	}
	s, _ = tape.node_text(m.doc, t, m.scratch[:])
	return s
}

@(private = "file")
names_equal :: #force_inline proc "contextless" (fold_case: bool, a, b: string) -> bool {
	return fold_equal(a, b) if fold_case else a == b
}

// Whether the element at frame `at` has the attribute `t` names with a value its operator takes.
@(private = "file")
attribute :: proc(m: ^Matcher, t: Test, at: Frame) -> bool {
	want := text(m, t.payload.match.name)
	for fact in tape.facts_of(m.doc, at.value) {
		if fact.kind != .Attribute {
			continue
		}
		name, value := tape.attribute(m.doc, fact)
		name_s, plain_n := node_string_plain(m, name)
		if !plain_n {
			name_buf: [64]u8 = ---
			name_s = node_string(m, name, name_buf[:])
			if m.err != nil {
				return false
			}
		}
		if !names_equal(m.opts.fold, name_s, want) {
			continue
		}
		if t.op == .Exists {
			return true
		}
		val_s, plain_v := node_string_plain(m, value)
		if !plain_v {
			value_buf: [256]u8 = ---
			val_s = node_string(m, value, value_buf[:])
			if m.err != nil {
				return false
			}
		}
		return value_matches(t, val_s, text(m, t.payload.match.value))
	}
	return false
}

@(private = "file")
value_matches :: proc "contextless" (t: Test, have, want: string) -> bool {
	fold := .Fold in t.flags
	switch t.op {
	case .Exists:
		return true
	case .Equals:
		return names_equal(fold, have, want)
	case .Dash:
		return names_equal(fold, have, want) || len(have) > len(want) && have[len(want)] == '-' && names_equal(fold, have[:len(want)], want)
	case .Prefix:
		return len(want) > 0 && len(have) >= len(want) && names_equal(fold, have[:len(want)], want)
	case .Suffix:
		return len(want) > 0 && len(have) >= len(want) && names_equal(fold, have[len(have) - len(want):], want)
	case .Substring:
		if len(want) == 0 || len(have) < len(want) {
			return false
		}
		if !fold {
			return kernel.index_bytes(transmute([]u8)have, transmute([]u8)want) >= 0
		}
		for i in 0 ..= len(have) - len(want) {
			if fold_equal(have[i:][:len(want)], want) {
				return true
			}
		}
		return false
	case .Includes:
		if len(want) == 0 {
			return false
		}
		for i := 0; i < len(have); {
			for i < len(have) && kernel.is_markup_ws(have[i]) {
				i += 1
			}
			j := i
			for j < len(have) && !kernel.is_markup_ws(have[j]) {
				j += 1
			}
			if j > i && names_equal(fold, have[i:j], want) {
				return true
			}
			i = j
		}
		return false
	}
	return false
}

// Whether `p = a*n + b` for some `n >= 0`, with `p >= 1`.
@(private = "file")
nth :: proc "contextless" (a, b, p: i64) -> bool {
	if p <= 0 {
		return false
	}
	if a == 0 {
		return p == b
	}
	return (p - b) % a == 0 && (p - b) / a >= 0
}

// The position of frame `f`'s element among its siblings as `:nth` test `t` counts them, from 1: from the first or
// the last, among those of its name or those that match `t.list`. An element `t.list` does not match has none (0). The
// count stops past `b` when no larger position can match.
@(private = "file")
position :: proc(m: ^Matcher, t: Test, f: i32) -> i64 {
	a, b := t.payload.nth.a, t.payload.nth.b
	if a <= 0 && b <= 0 {
		return 0
	}
	at := m.frames[f]
	last := .Last in t.flags
	of_type := .Of_Type in t.flags
	if !last && !of_type && t.list.n == 0 {
		return i64(at.index)
	}
	if t.list.n > 0 && !match_list(m, t.list, f, -1) {
		return 0
	}
	parent := parent_node(m, at)
	p := i64(1)
	it := children_from(m.doc, parent, at.value) if last else children_at(m.doc, parent)
	index := at.index if last else u32(0)
	prev_k := at.key if last else tape.NO_NODE
	prev_v := at.value if last else tape.NO_NODE
	for g in next_element(m.doc, &it) {
		if !take_step(m) {
			return 0
		}
		index += 1
		if !last && index == at.index {
			break
		}
		sib := Frame{key = g.key, value = g.value, prev_key = prev_k, prev_value = prev_v, parent = at.parent, index = index, depth = at.depth}
		prev_k, prev_v = g.key, g.value
		if of_type && !same_type(m, at.key, g.key) {
			if m.err != nil {
				return 0
			}
			continue
		}
		if t.list.n > 0 && !sibling_matches(m, t.list, sib) {
			if m.err != nil {
				return 0
			}
			continue
		}
		p += 1
		if a <= 0 && p > b {
			break
		}
	}
	return p
}

@(private = "file")
sibling_matches :: proc(m: ^Matcher, list: Run, sibling: Frame) -> bool {
	n := len(m.frames)
	push_frame(m, sibling) or_return
	ok := match_list(m, list, i32(n), -1)
	resize(&m.frames, n)
	return ok
}

// Whether a relative selector of `list` matches from frame `f`'s element: an element of its subtree (or a direct child
// for 1-compound `>`), or for one that starts with `+` or `~`, a following sibling or an element of their subtrees.
@(private = "file")
has :: proc(m: ^Matcher, list: Run, f: i32) -> bool {
	at := m.frames[f]
	for c in m.sel.complexes[list.lo:][:list.n] {
		first_comb := m.sel.compounds[c.compounds.lo].combinator
		switch first_comb {
		case .Child:
			if c.compounds.n == 1 {
				if m.doc.nodes[at.value].kind != .Object {
					continue
				}
				it := children_at(m.doc, at.value)
				index := u32(0)
				prev_k, prev_v := tape.NO_NODE, tape.NO_NODE
				for g in next_element(m.doc, &it) {
					if !take_step(m) {
						return false
					}
					index += 1
					n := len(m.frames)
					push_frame(m, {key = g.key, value = g.value, prev_key = prev_k, prev_value = prev_v, parent = f, index = index, depth = at.depth + 1}) or_return
					prev_k, prev_v = g.key, g.value
					ok := match_at(m, c, 0, i32(n), f)
					resize(&m.frames, n)
					if ok {
						return true
					}
					if m.err != nil {
						return false
					}
				}
				continue
			}
			if subtree_matches(m, c, f, f) {
				return true
			}
		case .Descendant:
			if subtree_matches(m, c, f, f) {
				return true
			}
		case .Next, .Subsequent:
			need_subtree := false
			for k in 1 ..< int(c.compounds.n) {
				if m.sel.compounds[int(c.compounds.lo) + k].combinator <= .Child {
					need_subtree = true
					break
				}
			}
			// For `+`, only break after the first following sibling when every subsequent compound stays inside it.
			stop_after_first := first_comb == .Next && (c.compounds.n == 1 || m.sel.compounds[c.compounds.lo + 1].combinator <= .Child)
			it := children_from(m.doc, parent_node(m, at), at.value)
			index := at.index
			prev_k, prev_v := at.key, at.value
			for g in next_element(m.doc, &it) {
				if !take_step(m) {
					return false
				}
				index += 1
				n := len(m.frames)
				push_frame(m, {key = g.key, value = g.value, prev_key = prev_k, prev_value = prev_v, parent = at.parent, index = index, depth = at.depth}) or_return
				prev_k, prev_v = g.key, g.value
				ok := match_at(m, c, int(c.compounds.n) - 1, i32(n), f) || (need_subtree && m.err == nil && subtree_matches(m, c, i32(n), f))
				resize(&m.frames, n)
				if ok {
					return true
				}
				if m.err != nil {
					return false
				}
				if stop_after_first {
					break
				}
			}
		}
		if m.err != nil {
			return false
		}
	}
	return false
}

// Whether relative selector `c` matches an element in the subtree of frame `g`'s element, walked past the levels
// open now.
@(private = "file")
subtree_matches :: proc(m: ^Matcher, c: Complex, g: i32, anchor: i32) -> bool {
	if m.doc.nodes[m.frames[g].value].kind != .Object {
		return false
	}
	base, frames := len(m.levels), len(m.frames)
	if _, err := append(&m.levels, Level{children = children_at(m.doc, m.frames[g].value), prev_key = tape.NO_NODE, prev_value = tape.NO_NODE, frame = g, top = u32(frames)}); err != nil {
		m.err = err
		return false
	}
	found := false
	for d in walk_next(m, base) {
		if match_at(m, c, int(c.compounds.n) - 1, d, anchor) {
			found = true
			break
		}
		if m.err != nil {
			break
		}
	}
	resize(&m.levels, base)
	resize(&m.frames, frames)
	return found
}
