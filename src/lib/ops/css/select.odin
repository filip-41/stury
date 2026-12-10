package css

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/tape"

// Preorder document walk, step-budget/cancellation accounting, partial-document guards, path-step recording, and
// token-text helpers for CSS selector matching.

// Default step cap when `Options.budget.steps` is 0, preventing exponential backtracking on adversarial selectors.
DEFAULT_MAX_STEPS :: u64(10_000_000)

// An explicit prefix-to-URI namespace binding for CSS namespace selectors (`p|local`, `[p|attr]`).
Namespace_Binding :: struct {
	prefix: string,
	uri:    string,
}

// What a select needs beside the selector and the document.
Options :: struct {
	// Element and attribute names compare ASCII case-insensitively in HTML elements, as HTML's do. Foreign elements
	// (SVG/MathML) stay case-sensitive; enumerated HTML attribute values fold unless the selector's `s` flag forbids it.
	fold:       bool,
	// Skip computing and storing relative path steps in `Found.steps` when only matched value nodes are needed.
	no_paths:   bool,
	// Resource limits for the select (`budget.steps`, 0 uses `DEFAULT_MAX_STEPS`).
	budget:     tape.Budget,
	// Optional cross-thread cancellation flag checked via relaxed atomic load (non-zero aborts cleanly with `.Steps`).
	cancel:     ^u32,
	// Optional prefix -> namespace URI map for namespace selectors (`p|local`, `p|*`, `[p|attr]`).
	namespaces: []Namespace_Binding,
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
@(private)
Child_Range :: struct {
	next, end: tape.Node_Index,
}

// An element the match can reach: its key and value nodes, its preceding sibling element (`NO_NODE` when first or
// uncached on a temporary chained-`+` frame), its parent's frame (-1 for a member of the document's root), its place
// among its parent's elements from 1, and its depth below the root from 0.
@(private)
Frame :: struct {
	key, value:           tape.Node_Index,
	prev_key, prev_value: tape.Node_Index,
	parent:               i32,
	index:                u32,
	depth:                u32,
}

#assert(size_of(Frame) == 28)

// An element being walked: its child range, the last element child yielded, its frame, the children walked so far, and
// the frame count its children's frames start at.
@(private)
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

// Backtracking state for `.Descendant` and `.Subsequent` combinators in iterative `match_at`.
@(private)
Match_Choice :: struct {
	it:         Child_Range,
	prev_key:   tape.Node_Index,
	prev_value: tape.Node_Index,
	frame_mark: i32,
	next_up:    i32, // next ancestor frame for `.Descendant`, or -1 for `.Subsequent`
	parent:     i32,
	cur_index:  u32,
	at_index:   u32,
	depth:      u32,
	j:          u16,
}

@(private)
Matcher :: struct {
	doc:         ^tape.Document,
	sel:         ^Selector,
	opts:        Options,
	frames:      [dynamic]Frame,
	levels:      [dynamic]Level,
	choices:     [dynamic]Match_Choice,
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
		choices    = make([dynamic]Match_Choice, allocator),
		runs       = make([dynamic]Group_Run, allocator),
		scratch    = make([dynamic]u8, allocator),
		steps_rem  = first_chunk,
		steps_left = max_steps - first_chunk,
	}
	defer delete(m.frames)
	defer delete(m.levels)
	defer delete(m.choices)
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
			if !take_step(m) {
				return -1
			}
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
	fold_state := i8(-1) if m.opts.fold else i8(0)
	if run.parent == parent && at.value > run.value && same_group_key(m, run.key, at, &fold_state) {
		index := run.index
		it := children_from(m.doc, parent, run.value)
		for elem in next_element(m.doc, &it) {
			if !take_step(m) {
				return -1
			}
			if elem.value == at.value {
				break
			}
			if same_group_key(m, elem.key, at, &fold_state) {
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
		if !same_group_key(m, elem.key, at, &fold_state) {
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

// Compares sibling key `a` against `at.key` for `group_index`, resolving HTML vs foreign case-folding lazily in
// `fold_state` (`-1` unresolved, `0` exact, `1` ASCII-fold) only when a case-only difference is actually encountered.
@(private = "file")
same_group_key :: #force_inline proc(m: ^Matcher, a: tape.Node_Index, at: Frame, fold_state: ^i8) -> bool #no_bounds_check {
	ta, tb := m.doc.nodes[a], m.doc.nodes[at.key]
	if sa, oka := node_string_plain(m, ta); oka {
		if sb, okb := node_string_plain(m, tb); okb {
			if sa == sb {
				return true
			}
			if fold_state^ == 0 || !fold_equal(sa, sb) {
				return false
			}
			if fold_state^ < 0 {
				fold_state^ = 1 if frame_known_ns(m, at) == 0 else 0
			}
			return fold_state^ != 0
		}
	}
	return same_group_key_slow(m, ta, tb, at, fold_state)
}

@(private = "file", cold)
same_group_key_slow :: #force_no_inline proc(m: ^Matcher, ta, tb: tape.Token, at: Frame, fold_state: ^i8) -> bool {
	if same_type_slow(m, ta, tb, false) {
		return true
	}
	if m.err != nil || fold_state^ == 0 || !same_type_slow(m, ta, tb, true) {
		return false
	}
	if fold_state^ < 0 {
		fold_state^ = 1 if frame_known_ns(m, at) == 0 else 0
	}
	return fold_state^ != 0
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

// Whether any container enclosing `from` was kept only in part by a path read.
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

// Resolves the inherited/overridden HTML/foreign namespace (`0` HTML/none, `1` SVG, `2` MathML) for `at` by walking
// up its ancestor frames only when `.Namespace` facts are present. Called lazily only on case-mismatched names,
// HTML case-insensitive attributes, foreign `xlink:`, or `:nth-of-type`.
@(private, cold)
frame_known_ns :: #force_no_inline proc "contextless" (m: ^Matcher, at: Frame) -> u8 {
	if .Namespace not_in m.doc.present || len(m.doc.facts) == 0 {
		return 0
	}
	cur := at
	for {
		for f in tape.facts_of(m.doc, cur.value) {
			if f.kind == .Namespace {
				if f.spelling <= u16(max(tape.Known_Namespace)) {
					return u8(f.spelling)
				}
				break
			}
		}
		if cur.parent < 0 {
			return 0
		}
		cur = m.frames[cur.parent]
	}
}

// Whether two sibling frames `a` and `b` have the same element type (matching namespace and local/tag name).
@(private)
same_element_type :: proc(m: ^Matcher, a, b: Frame) -> bool {
	if .Namespace in m.doc.present {
		if m.opts.fold {
			nsa := frame_known_ns(m, a)
			nsb := frame_known_ns(m, b)
			if nsa != nsb {
				return false
			}
			return same_type(m, a.key, b.key, nsa == 0)
		}
		ua, pa := tape.namespace(m.doc, a.value)
		ub, pb := tape.namespace(m.doc, b.value)
		if pa != pb || ua != ub {
			return false
		}
		if pa == .Found {
			ta, tb := m.doc.nodes[a.key], m.doc.nodes[b.key]
			abuf, bbuf: [64]u8 = ---, ---
			sa, oka := node_string_plain(m, ta)
			if !oka {
				sa = node_string(m, ta, abuf[:])
				if m.err != nil { return false }
			}
			sb, okb := node_string_plain(m, tb)
			if !okb {
				sb = node_string(m, tb, bbuf[:])
				if m.err != nil { return false }
			}
			_, la := split_qname(sa)
			_, lb := split_qname(sb)
			return la == lb
		}
	}
	return same_type(m, a.key, b.key, m.opts.fold)
}

// Whether keys `a` and `b` have the same element type name, folding ASCII case when `fold_case` is set.
@(private)
same_type :: #force_inline proc(m: ^Matcher, a, b: tape.Node_Index, fold_case: bool) -> bool #no_bounds_check {
	ta, tb := m.doc.nodes[a], m.doc.nodes[b]
	if sa, oka := node_string_plain(m, ta); oka {
		if sb, okb := node_string_plain(m, tb); okb {
			return names_equal(fold_case, sa, sb)
		}
	}
	return same_type_slow(m, ta, tb, fold_case)
}

@(private = "file", cold)
same_type_slow :: #force_no_inline proc(m: ^Matcher, ta, tb: tape.Token, fold_case: bool) -> bool {
	if !fold_case && .Held not_in m.doc.flags && m.doc.format != nil && m.doc.format.same_text != nil {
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
	return names_equal(fold_case, sa, sb)
}

// The members of the whole, non-tabular `.Object` container at `at`, as written.
// Invariant: `at < len(doc.nodes)` and `doc.nodes[at].kind == .Object`.
@(private)
children_at :: #force_inline proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> Child_Range #no_bounds_check {
	return {next = at + 1, end = at + tape.Node_Index(doc.nodes[at].n)}
}

// The members of `parent` following the direct child whose value sits at `after_value`.
// Invariant: `parent < len(doc.nodes)`, `doc.nodes[parent].kind == .Object`, and `after_value` lies inside it.
@(private)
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
@(private)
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
			if kn.spelling & tape.SPELLING_TEXT_KEY == 0 {
				return {key = key, value = value}, true
			}
			continue
		}
		r.next = skip_non_scalar_key(doc, key, r.end)
	}
	return {}, false
}

// The node of the value of frame `f`'s parent, the root for a member of it.
@(private)
parent_node :: #force_inline proc "contextless" (m: ^Matcher, f: Frame) -> tape.Node_Index {
	return m.frames[f.parent].value if f.parent >= 0 else tape.ROOT
}

@(private)
push_frame :: #force_inline proc(m: ^Matcher, f: Frame) -> bool {
	if _, err := append(&m.frames, f); err != nil {
		m.err = err
		return false
	}
	return true
}

@(private)
take_step :: #force_inline proc "contextless" (m: ^Matcher) -> bool {
	if intrinsics.expect(m.steps_rem == 0, false) {
		return step_refill(m, 1)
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
	return step_refill(m, n)
}

@(private = "file", cold)
step_refill :: #force_no_inline proc "contextless" (m: ^Matcher, n: u64) -> bool {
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

// The frame of the next element in preorder of the levels past `base`, which it leaves when they are walked.
@(private)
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
		shrink_to(&m.frames, int(lv.top))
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

@(private)
text :: #force_inline proc "contextless" (m: ^Matcher, r: Run) -> string {
	return string(m.sel.text[r.lo:][:r.n])
}

// Fast-path slice for an unescaped, unheld `.String`/`.Plain` token directly in `m.doc.src`.
@(private)
node_string_plain :: #force_inline proc "contextless" (m: ^Matcher, t: tape.Token) -> (string, bool) #no_bounds_check {
	if u8(t.kind) - u8(tape.Kind.String) <= 1 && t.spelling & tape.SPELLING_DECODE == 0 && .Held not_in m.doc.flags {
		return string(m.doc.src[t.lo:][:t.n]), true
	}
	return "", false
}

// The text of token `t` of the document: its span, or its decode into `buf`, or into the matcher's buffer when `buf` is
// short, which the next call may overwrite.
@(private)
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

@(private)
names_equal :: #force_inline proc "contextless" (fold_case: bool, a, b: string) -> bool {
	return fold_equal(a, b) if fold_case else a == b
}
