package tape

import "base:runtime"

// Compiled path-prefix trie telling `scan` and `query` which nodes to retain and which subtrees to skip.
// Nodes are stored in preorder so every node's subtree is a contiguous index range `[i ..= nodes[i].last]`.
// Key names borrow the caller's `Step` slices.
Demand :: struct {
	nodes:     []Demand_Node,
	edges:     []Demand_Edge,
	ends:      []u32, // path indices terminating at each node, ascending within a node
	paths:     []Demand_Path, // per-path metadata, in the order passed to `demand_of`
	reach:     u64, // greatest depth at which any path can settle (`repeats`, or `takes_back` when limited)
	limited:   bool, // true if any path has a positive answer limit
	deep:      bool, // true if any path contains a `Descend` step
	facts:     bool, // true if kept nodes should retain their metadata facts
	cuts:      bool, // true if every path can settle and at least one path's first repeating step is a limited `All` or forward-bounded `Slice`
	deep_back: bool, // true if any path has a from-end step after `Descend`
	allocator: runtime.Allocator,
}

#assert(size_of(Demand) == (96 when size_of(rawptr) == 8 else 56))

@(private = "file")
Demand_Node_Flag :: enum u8 { Alls, Others, Whole, Keys, Sliced, Deep, Bounded }

@(private = "file")
Demand_Node_Flags :: bit_set[Demand_Node_Flag; u8]

// A prefix of some paths: the steps that go on from it and the paths it ends. Common and object fields fit in the first
// 64 bytes; array-only fields (`neg`, `fills`, `places`) sit in the tail 24 bytes.
// `flags`: `.Alls` has `All`; `.Others` has `All`, non-negative `Index`, or from-start `Slice`; `.Whole`/`.Keys` grain
// of ended paths (`.Whole` wins); `.Sliced` has any `Slice`; `.Deep` reached via `Descend`;
// `.Bounded` has limited `All` or non-universal from-start `Slice`.
// Layout-coupled to `ops/build` and columnar fast paths.
Demand_Node :: struct {
	edges, n_edges: u32, // its edges in `Demand.edges`
	ends, n_ends:   u32, // the paths it ends in `Demand.ends`
	descend, last:  u32, // `descend`: node its `Descend` leads to (0 for none); `last`: its last descendant
	names, indexes: u32, // how many `Name` steps it has, and how many `Index` steps
	lengths:        u64, // a bit per length its `Name` steps have, past 63 counted from 0
	heads:          u64, // a bit per first byte its `Name` steps have, by the byte's low six bits
	tails:          u64, // a bit per last byte its `Name` steps have, by the byte's low six bits
	flags:          Demand_Node_Flags,
	neg:            u64, // the furthest back a negative `Index` or `Slice` end of it reaches, else 0
	fills:          u64, // the fewest elements an array has for each of its `Index` steps to take one
	places:         u64, // a bit per element below 64 one of its `Index` steps takes
}

#assert(size_of(Demand_Node) == 88 && offset_of(Demand_Node, flags) < 64 && offset_of(Demand_Node, neg) == 64)

// A step from a node to the node of the longer prefix (layout-coupled to `ops/build` and columnar fast paths).
Demand_Edge :: struct {
	step: Step,
	to:   u32,
}

// The data a read needs of one path beyond its steps.
@(private)
Demand_Path :: struct {
	alls_end:   u32, // one past its last `All` step, 0 for none
	// The index of its first step that can take more than one child (`All`, negative `Index`, `Slice`, or `Descend`), else its length.
	repeats:    u32,
	named:      u32, // the index of its first `Name` step, else its length
	length:     u32, // its steps
	limit:      u32, // the most answers it keeps, the first in document order, 0 for every one
	// The index of its first step from the end, a negative `Index` or a `Slice` with an end from the end, which takes
	// back the answers of elements it passes, or of a `Descend`, else its length.
	takes_back: u32,
	grain:      Grain, // what it keeps of each value it ends at
}

#assert(align_of(Demand_Node) >= align_of(Demand_Edge) && align_of(Demand_Edge) >= align_of(Demand_Path) && align_of(Demand_Path) >= align_of(u32))
#assert(size_of(Demand_Node) % align_of(Demand_Edge) == 0 && size_of(Demand_Edge) % align_of(Demand_Path) == 0 && size_of(Demand_Path) % align_of(u32) == 0)

// Returns the `i`th root `Name` step and its terminating path indices for a flat-name demand validated by
// `demand_is_flat_row_fields(d, 0, whole_only = false)`. Invariant: `0 <= i < int(d.nodes[0].n_edges)`.
@(require_results)
demand_flat_name :: #force_inline proc "contextless" (d: ^Demand, i: int) -> (name: string, paths: []u32) #no_bounds_check {
	e := d.edges[d.nodes[0].edges + u32(i)]
	to := d.nodes[e.to]
	return string(e.step.(Name)), d.ends[to.ends:][:to.n_ends]
}

// Compiles `paths` into a prefix trie `Demand`.
// `grains[i]` controls retention depth for `paths[i]` (defaults to `.Whole` past `len(grains)`).
// `limits[i]` caps answers per path in document order (`<= 0` or past `len(limits)` means unlimited).
// With `facts = true`, kept nodes retain metadata facts. Shared prefixes merge into one trie node; duplicate paths end
// on the same node twice. Free with `destroy_demand`.
// `#no_bounds_check` invariants: `trie_edges` has `total_steps`, `trie`/`order`/`renumber`/`stack` have `max_nodes = total_steps + 1`,
// 1-based linked-list indices are checked `!= 0`, the tree property bounds DFS `top + k <= n_nodes`, and CSR output lengths match `n_nodes`/`n_edges`/`len(paths)`.
@(require_results)
demand_of :: proc(paths: [][]Step, grains: []Grain = nil, limits: []int = nil, facts := false, allocator := context.allocator) -> (d: Demand, err: runtime.Allocator_Error) #no_bounds_check {
	Trie_Node :: struct {
		head_edge, tail_edge, n_edges: u32,
		head_end, tail_end, n_ends:    u32,
	}
	// On 64-bit, packs `next` into `Demand_Edge`'s 4 tail padding bytes so trie edge scans touch one memory stream.
	Trie_Edge :: struct {
		step: Step,
		to:   u32,
		next: u32,
	}
	#assert(align_of(u64) >= align_of(Trie_Edge) && align_of(Trie_Edge) >= align_of(Trie_Node) && align_of(Trie_Node) >= align_of(u32))
	#assert(size_of(Trie_Edge) % align_of(Trie_Node) == 0 && size_of(Trie_Node) % align_of(u32) == 0)
	when size_of(rawptr) == 8 {
		#assert(size_of(Trie_Edge) == size_of(Demand_Edge))
	}
	total_steps := 0
	for path in paths {
		if len(path) > max(int) - total_steps {
			return {}, .Out_Of_Memory
		}
		total_steps += len(path)
	}
	if u64(total_steps) * 2 >= u64(max(u32)) || u64(len(paths)) >= u64(max(u32)) {
		return {}, .Out_Of_Memory
	}
	max_nodes := total_steps + 1
	if total_steps > max(int) / size_of(Trie_Edge) || max_nodes > max(int) / size_of(Trie_Node) ||
		u64(3) * u64(max_nodes) + u64(len(paths)) > u64(max(int) / size_of(u32)) {
		return {}, .Out_Of_Memory
	}
	ev_bytes := total_steps * size_of(Trie_Edge)
	tn_bytes := max_nodes * size_of(Trie_Node)
	u32_bytes := (3 * max_nodes + len(paths)) * size_of(u32)
	if ev_bytes > max(int) - tn_bytes || ev_bytes + tn_bytes > max(int) - u32_bytes {
		return {}, .Out_Of_Memory
	}
	scratch_need := ev_bytes + tn_bytes + u32_bytes

	// 3.5 KiB stack scratch stays under one 4 KiB page (no stack probe) and covers tries up to ~50 steps with zero heap scratch.
	stack_words: [448]u64 = ---
	scratch_heap: []u8
	defer if scratch_heap != nil {
		runtime.mem_free_bytes(scratch_heap, allocator)
	}
	scratch_base: [^]u8
	if scratch_need <= size_of(stack_words) {
		scratch_base = ([^]u8)(&stack_words[0])
	} else {
		scratch_heap = alloc_exact(scratch_need, align_of(Trie_Edge), allocator) or_return
		scratch_base = raw_data(scratch_heap)
	}

	trie_edges := ([^]Trie_Edge)(scratch_base)[:total_steps]
	trie := ([^]Trie_Node)(scratch_base[ev_bytes:])[:max_nodes]
	u32s := ([^]u32)(scratch_base[ev_bytes + tn_bytes:])
	end_next := u32s[:len(paths)]
	order := u32s[len(paths):][:max_nodes]
	renumber := u32s[len(paths) + max_nodes:][:max_nodes]
	stack := u32s[len(paths) + 2 * max_nodes:][:max_nodes]

	trie[0] = {}
	n_nodes, n_trie_edges, n_edges := 1, 0, 0
	for path, p in paths {
		at := 0
		next: for step in path {
			if head := trie[at].head_edge; head != 0 {
				for ei := head; ei != 0; ei = trie_edges[ei - 1].next {
					if step_eq(trie_edges[ei - 1].step, step) {
						at = int(trie_edges[ei - 1].to)
						continue next
					}
				}
			}
			to := u32(n_nodes)
			n_nodes += 1
			trie[to] = {}
			ei := u32(n_trie_edges)
			n_trie_edges += 1
			trie_edges[ei] = {step, to, 0}
			if trie[at].tail_edge == 0 {
				trie[at].head_edge = ei + 1
			} else {
				trie_edges[trie[at].tail_edge - 1].next = ei + 1
			}
			trie[at].tail_edge = ei + 1
			trie[at].n_edges += 1
			// Each node a `Descend` leads to also gets an `All` edge to itself.
			_, descends := step.(Descend)
			n_edges += 1 + int(descends)
			at = int(to)
		}
		end_next[p] = 0
		if trie[at].tail_end == 0 {
			trie[at].head_end = u32(p) + 1
		} else {
			end_next[trie[at].tail_end - 1] = u32(p) + 1
		}
		trie[at].tail_end = u32(p) + 1
		trie[at].n_ends += 1
	}

	// Preorder numbers, so the nodes under a node follow it. Each child's dead `tail_end` records its parent's
	// preorder index so `last` can be propagated without revisiting `d.edges`.
	top, ord := 1, 0
	stack[0] = 0
	for top > 0 {
		top -= 1
		n := stack[top]
		parent_ord := u32(ord)
		renumber[n], order[ord] = parent_ord, n
		ord += 1
		k := int(trie[n].n_edges)
		pos := top + k
		for ei := trie[n].head_edge; ei != 0; ei = trie_edges[ei - 1].next {
			child := trie_edges[ei - 1].to
			trie[child].tail_end = parent_ord
			pos -= 1
			stack[pos] = child
		}
		top += k
	}
	// Reuse dead `stack[:n_nodes]` for each preorder node's last descendant.
	last := stack[:n_nodes]
	for i in 0 ..< n_nodes {
		last[i] = u32(i)
	}
	for i := n_nodes - 1; i > 0; i -= 1 {
		p := trie[order[i]].tail_end
		if last[i] > last[p] {
			last[p] = last[i]
		}
	}

	// One block holds nodes, edges, paths and ends in descending alignment order (8, 8, 4, 4), freed whole by `destroy_demand`.
	if n_nodes > max(int) / size_of(Demand_Node) || n_edges > max(int) / size_of(Demand_Edge) || len(paths) > max(int) / (size_of(Demand_Path) + size_of(u32)) {
		return {}, .Out_Of_Memory
	}
	nb, eb, pb := n_nodes * size_of(Demand_Node), n_edges * size_of(Demand_Edge), len(paths) * size_of(Demand_Path)
	end_b := len(paths) * size_of(u32)
	if nb > max(int) - eb || nb + eb > max(int) - pb || nb + eb + pb > max(int) - end_b {
		return {}, .Out_Of_Memory
	}
	total := nb + eb + pb + end_b
	raw := alloc_exact(total, align_of(Demand_Node), allocator) or_return
	base := raw_data(raw)
	d = {
		nodes = ([^]Demand_Node)(base)[:n_nodes], edges = ([^]Demand_Edge)(base[nb:])[:n_edges],
		paths = ([^]Demand_Path)(base[nb + eb:])[:len(paths)], ends = ([^]u32)(base[nb + eb + pb:])[:len(paths)],
		facts = facts, allocator = allocator,
	}
	// Reuse dead `tail_edge` to carry `.Deep` (bit 0) and `Descend`-target (bit 1) from parent to child in preorder.
	trie[0].tail_edge = 0
	ne, nd := 0, 0
	for old, i in order[:n_nodes] {
		g := trie[old]
		bits := g.tail_edge
		deep, target := bits & 1 != 0, bits & 2 != 0
		node := Demand_Node{
			edges   = u32(ne),
			n_edges = g.n_edges + u32(target),
			ends    = u32(nd),
			n_ends  = g.n_ends,
			last    = last[i],
			flags   = {.Deep} if deep else {},
		}
		for ei := g.head_edge; ei != 0; ei = trie_edges[ei - 1].next {
			e := trie_edges[ei - 1]
			to := renumber[e.to]
			d.edges[ne] = {e.step, to}
			ne += 1
			child_bits := u32(1) if deep else 0
			switch step in e.step {
			case Name:
				node.names += 1
				node.lengths |= 1 << (uint(len(step)) & 63)
				if len(step) > 0 {
					node.heads |= 1 << (string(step)[0] & 63)
					node.tails |= 1 << (string(step)[len(step) - 1] & 63)
				}
			case Index:
				node.indexes += 1
				if step >= 0 {
					node.flags += {.Others}
					node.fills = max(node.fills, u64(step) + 1)
					if step < 64 {
						node.places |= 1 << uint(step)
					}
				} else {
					reach := 0 - u64(i64(step))
					node.fills = max(node.fills, reach)
					node.neg = max(node.neg, reach)
				}
			case All:
				node.flags += {.Others, .Alls} + ({.Bounded} if step.limit > 0 else {})
			case Slice:
				// A slice from the end takes only elements a ring holds, as a negative `Index` does.
				reach := slice_reach(step)
				node.neg = max(node.neg, reach)
				node.flags += {.Sliced} + ({.Others} if step.lo >= 0 else {}) + ({.Bounded} if reach == 0 && (step.lo > 0 || slice_cut(step) < max(u64)) else {})
			case Descend:
				node.descend = to
				child_bits = 3
			}
			trie[e.to].tail_edge = child_bits
		}
		if target {
			d.edges[ne] = {All{}, u32(i)}
			ne += 1
			node.flags += {.Others, .Alls}
		}
		for ei := g.head_end; ei != 0; ei = end_next[ei - 1] {
			p := ei - 1
			d.ends[nd] = p
			nd += 1
			grain := grains[p] if int(p) < len(grains) else .Whole
			node.flags += {.Whole} if grain == .Whole else {.Keys} if grain == .Keys else {}
		}
		if .Whole in node.flags {
			node.flags -= {.Keys}
		}
		if deep && node.neg > 0 {
			d.deep_back = true
		}
		d.nodes[i] = node
	}
	fill_path_meta(&d, paths, grains, limits)
	return
}

// `#no_bounds_check` invariants: `len(d.paths) == len(paths)`, and `grains[p]` / `limits[p]` are guarded by length checks.
@(private = "file")
fill_path_meta :: #force_inline proc "contextless" (d: ^Demand, paths: [][]Step, grains: []Grain, limits: []int) #no_bounds_check {
	reach := u64(0)
	limited := false
	deep := false
	any_cuts := false
	all_settle := len(paths) > 0
	for path, p in paths {
		plen := u32(len(path))
		path_cuts := false
		x := Demand_Path{
			repeats    = plen,
			named      = plen,
			length     = plen,
			takes_back = plen,
			grain      = grains[p] if p < len(grains) else .Whole,
		}
		for step, i in path {
			ui := u32(i)
			// `repeats` and `takes_back` read a `Name` as `.First` does, which takes one member and none back.
			// `path_settles` and `path_final` add the policy's own reading.
			switch s in step {
			case Name:
				if ui < x.named {
					x.named = ui
				}
			case Index:
				if s < 0 {
					if ui < x.repeats {
						x.repeats = ui
					}
					if ui < x.takes_back {
						x.takes_back = ui
					}
				}
			case All:
				x.alls_end = ui + 1
				if ui < x.repeats {
					x.repeats = ui
					if s.limit > 0 {
						path_cuts = true
					}
				}
			case Slice:
				if ui < x.repeats {
					x.repeats = ui
					if slice_cut(s) < max(u64) {
						path_cuts = true
					}
				}
				hi, bounded := s.hi.?
				if s.lo < 0 || bounded && hi < 0 {
					if ui < x.takes_back {
						x.takes_back = ui
					}
				}
			case Descend:
				// An answer under a `Descend` is final once the walk leaves the value the `Descend` starts at, as a value
				// inside it may come after the answers a limit holds.
				deep = true
				if ui < x.repeats {
					x.repeats = ui
				}
				if ui < x.takes_back {
					x.takes_back = ui
				}
			}
		}
		if u64(x.repeats) > reach {
			reach = u64(x.repeats)
		}
		if p < len(limits) && limits[p] > 0 {
			// A path's limit settles it at any depth its answers are final at.
			x.limit = u32(min(u64(limits[p]), u64(max(u32))))
			limited = true
			if u64(x.takes_back) > reach {
				reach = u64(x.takes_back)
			}
		}
		if path_cuts {
			any_cuts = true
		}
		if x.limit == 0 && x.repeats < plen && !path_cuts {
			all_settle = false
		}
		d.paths[p] = x
	}
	d.reach = reach
	d.limited = limited
	d.deep = deep
	d.cuts = any_cuts && all_settle
}

@(private = "file", require_results)
step_eq :: #force_inline proc "contextless" (a, b: Step) -> bool {
	switch s in b {
	case Name:    y, ok := a.(Name);    return ok && len(y) == len(s) && raw_key_eq(raw_data(y), raw_data(s), len(s))
	case Index:   y, ok := a.(Index);   return ok && y == s
	case All:     y, ok := a.(All);     return ok && y == s
	case Slice:   y, ok := a.(Slice);   return ok && y.lo == s.lo && y.limit == s.limit && y.hi == s.hi
	case Descend: _, ok := a.(Descend); return ok
	}
	return false
}

// True iff `demand.nodes[node_idx]` selects only flat named fields (no nested steps or `Descend`; requires `.Whole` when `whole_only`).
@(require_results)
demand_is_flat_row_fields :: proc "contextless" (demand: ^Demand, node_idx: u32, whole_only := true) -> bool {
	if demand == nil || int(node_idx) >= len(demand.nodes) {
		return false
	}
	rn := &demand.nodes[node_idx]
	if rn.n_ends != 0 || rn.descend != 0 || rn.n_edges == 0 || rn.n_edges != rn.names {
		return false
	}
	for cei in rn.edges ..< rn.edges + rn.n_edges {
		if _, is_name := demand.edges[cei].step.(Name); !is_name {
			return false
		}
		to := &demand.nodes[demand.edges[cei].to]
		if to.n_edges != 0 || to.descend != 0 || to.n_ends == 0 {
			return false
		}
		if whole_only && (.Keys in to.flags || .Whole not_in to.flags) {
			return false
		}
	}
	return true
}

// Reports whether `demand` is a single-level flat-table projection eligible for fast columnar materialization.
@(require_results)
is_flat_table_demand :: proc "contextless" (
	demand: ^Demand,
	dups: Duplicates,
	ncols: int,
	check_ncols: bool,
	allow_facts := false,
	whole_only := true,
) -> bool {
	if demand == nil || demand.deep || demand.deep_back || demand.limited || (!allow_facts && demand.facts) || dups == .Group || dups == .All || (check_ncols && ncols >= int(MAX_CHILDREN)) {
		return false
	}
	if len(demand.nodes) == 0 {
		return false
	}
	root := &demand.nodes[0]
	if root.n_edges != 1 || root.n_ends != 0 || root.descend != 0 {
		return false
	}
	re := demand.edges[root.edges]
	#partial switch _ in re.step {
	case All, Index, Slice:
	case:
		return false
	}
	return demand_is_flat_row_fields(demand, re.to, whole_only)
}

Flat_Pick :: struct {
	name:     string,
	col_idx:  int,
	path_lo:  u32,
	path_n:   u32,
	mname_lo: u32,
}

Flat_Pick_Summary :: struct {
	kept_cols:          int,
	missing_cols:       int,
	missing_name_bytes: int,
	ans_per_row:        int,
	has_dates:          bool,
	row_sp:             u16,
}

@(require_results)
flat_row_partial :: #force_inline proc "contextless" (step: Step, num_rows: i64) -> (row_partial, is_index_step: bool) {
	#partial switch s in step {
	case All:
		return s.limit > 0 && i64(s.limit) < num_rows, false
	case Index:
		return true, true
	case Slice:
		return true, false
	}
	return false, false
}

init_partial_starts :: #force_inline proc "contextless" (
	demand: ^Demand,
	picks: []Flat_Pick,
	ans_rows: u32,
	partial: ^Partial,
	path_counts: []u32,
) {
	for pk in picks {
		for pi in pk.path_lo ..< pk.path_lo + pk.path_n {
			path_counts[demand.ends[pi]] += ans_rows
		}
	}
	acc := u32(0)
	for p in 0 ..< len(path_counts) {
		partial.starts[p] = acc
		acc += path_counts[p]
		path_counts[p] = partial.starts[p]
	}
	partial.starts[len(path_counts)] = acc
}

fill_oob_missing :: proc "contextless" (
	demand: ^Demand,
	picks: []Flat_Pick,
	partial: ^Partial,
	path_counts: []u32,
) {
	for pk in picks {
		for pi in pk.path_lo ..< pk.path_lo + pk.path_n {
			p := demand.ends[pi]
			partial.answers[path_counts[p]] = {node = ROOT, outcome = .Missing}
			path_counts[p] += 1
		}
	}
}

// Populates `partial.names`, `partial.missing`, and `partial.answers` for a single-row flat template.
// When `kept_order` is nil, found answers are emitted in `picks` order; otherwise in `kept_order` (schema order).
fill_flat_row_partial :: #force_inline proc "contextless" (
	demand: ^Demand,
	picks: []Flat_Pick,
	kept_order: []int,
	partial: ^Partial,
	path_counts: []u32,
) {
	mw := 0
	ki := 0
	for pk in picks {
		if pk.col_idx < 0 {
			copy(partial.names[pk.mname_lo:], pk.name)
			partial.missing[mw] = {node = ROOT, lo = pk.mname_lo, n = u32(len(pk.name))}
			mw += 1
			for pi in pk.path_lo ..< pk.path_lo + pk.path_n {
				p := demand.ends[pi]
				partial.answers[path_counts[p]] = {node = ROOT, outcome = .Missing}
				path_counts[p] += 1
			}
			continue
		}
		if kept_order == nil {
			val_node := Node_Index(2 + 2 * ki)
			for pi in pk.path_lo ..< pk.path_lo + pk.path_n {
				p := demand.ends[pi]
				partial.answers[path_counts[p]] = {node = val_node, outcome = .Found}
				path_counts[p] += 1
			}
			ki += 1
		}
	}
	if kept_order != nil {
		for pi, slot in kept_order {
			pk := picks[pi]
			val_node := Node_Index(2 + 2 * slot)
			for epi in pk.path_lo ..< pk.path_lo + pk.path_n {
				p := demand.ends[epi]
				partial.answers[path_counts[p]] = {node = val_node, outcome = .Found}
				path_counts[p] += 1
			}
		}
	}
}

// Frees what `demand_of` allocated and leaves `d` zero.
destroy_demand :: proc(d: ^Demand) {
	if d == nil {
		return
	}
	if p := raw_data(d.nodes); p != nil {
		total := len(d.nodes) * size_of(Demand_Node) + len(d.edges) * size_of(Demand_Edge) + len(d.paths) * size_of(Demand_Path) + len(d.ends) * size_of(u32)
		runtime.mem_free_with_size(p, total, d.allocator)
	}
	d^ = {}
}
