package edit

import "base:runtime"
import "stury:lib/core/tape"

// `walk_fragment` incremental tape splice (`splice_document`).

@(private = "file")
is_placed_key :: #force_inline proc "contextless" (nd: tape.Node) -> bool {
	return nd.kind < .Array && nd.kind != .Number && (nd.spelling & tape.SPELLING_PLACED) != 0
}

// Consumes and zeroes `d`, shifting its offsets by `base_lo - strip_bytes` and dropping `strip_nodes`
// wrapper prefix nodes. When `strip_nodes == 0 && strip_bytes == 0` and `d` owns heap slices from
// `allocator` (neither `.Mapped_Nodes` nor `.Borrowed`), transfers `d`'s buffers directly.
// Offsets strictly below `strip_bytes` are intentionally left unshifted for synthetic wrapper nodes.
@(require_results)
shift_fragment_tape :: proc(
	d: ^tape.Document,
	base_lo: u64,
	strip_nodes: int,
	strip_bytes: u64,
	allocator: runtime.Allocator,
) -> (ft: Fragment_Tape, err: runtime.Allocator_Error) {
	if d == nil {
		return {}, nil
	}
	if strip_nodes < 0 {
		tape.destroy_document(d)
		return {}, nil
	}
	can_steal := strip_nodes == 0 && strip_bytes == 0 &&
		.Mapped_Nodes not_in d.flags &&
		.Borrowed not_in d.flags &&
		d.allocator == allocator
	if can_steal {
		for &n in d.nodes {
			if !is_placed_key(n) {
				n.lo += base_lo
			}
		}
		for &f in d.facts {
			f.lo += base_lo
		}
		ft = {
			nodes      = d.nodes,
			facts      = d.facts,
			counts     = d.counts,
			present    = d.present,
			root_close = d.root_close + base_lo,
			allocator  = allocator,
		}
		if .Owns_Src in d.flags {
			delete(d.src, d.allocator)
		}
		if d.ext != nil {
			free(d.ext, d.allocator)
		}
		free(d.partial, d.allocator)
		d^ = {}
		return ft, nil
	}

	defer tape.destroy_document(d)
	if len(d.nodes) <= strip_nodes {
		return {}, nil
	}
	sub := d.nodes[strip_nodes:]
	out_nodes := alloc_exact_uninit(tape.Node, len(sub), allocator) or_return
	defer if err != nil {
		delete(out_nodes, allocator)
	}
	for n, i in sub {
		shifted := n
		if !is_placed_key(shifted) && shifted.lo >= strip_bytes {
			shifted.lo = shifted.lo - strip_bytes + base_lo
		}
		out_nodes[i] = shifted
	}

	out_facts := make([dynamic]tape.Fact, 0, len(d.facts), allocator) or_return
	defer delete(out_facts)
	present: tape.Facts
	for f in d.facts {
		if uint(f.node) >= uint(strip_nodes) {
			sf := f
			sf.node -= tape.Node_Index(strip_nodes)
			if sf.lo >= strip_bytes {
				sf.lo = sf.lo - strip_bytes + base_lo
			}
			append(&out_facts, sf) or_return
			present += {sf.kind}
		}
	}
	// Preserve spelling-encoded non-span fact kinds present on kept nodes without leaking stripped wrapper facts.
	if d.format != nil && d.format.fact_name != nil {
		if extra := (d.present & {.Style, .Tag, .Name, .Namespace, .Content}) - present; extra != {} {
			for _, i in sub {
				at := tape.Node_Index(strip_nodes + i)
				for kind in extra {
					if _, ok := d.format.fact_name(d, at, kind); ok {
						present += {kind}
						extra -= {kind}
					}
				}
				if extra == {} {
					break
				}
			}
		}
	}

	out_counts := make([dynamic]tape.Child_Count, 0, len(d.counts), allocator) or_return
	defer delete(out_counts)
	for cc in d.counts {
		if uint(cc.node) >= uint(strip_nodes) {
			sc := cc
			sc.node -= tape.Node_Index(strip_nodes)
			append(&out_counts, sc) or_return
		}
	}

	return Fragment_Tape{
		nodes      = out_nodes,
		facts      = take_slice(&out_facts),
		counts     = take_slice(&out_counts),
		present    = present,
		root_close = (d.root_close - strip_bytes + base_lo) if d.root_close >= strip_bytes else base_lo,
		allocator  = allocator,
	}, nil
}

@(private = "file")
check_depth_budget :: proc(nodes: []tape.Node, max_depth: u32, at: u64, allocator: runtime.Allocator) -> Error {
	if max_depth == 0 {
		return nil
	}
	if (frag_max_depth(nodes, allocator) or_return) > max_depth {
		return tape.Exceeded{kind = .Depth, at = at}
	}
	return nil
}

// Produces a `tape.Document` matching `res.bytes` by incrementally re-walking each `res.splices`
// region via `walker`, or falling back to `full_build` when structural/root edits require it.
// When `opts.own_src` is true, `res.allocator` must match `allocator`; on success, ownership of
// `res.bytes` transfers to the returned `Document` and `res.bytes` is cleared to `nil`.
@(require_results)
splice_document :: proc(
	base: ^tape.Document,
	res: ^Commit_Result,
	opts: Options,
	walker: Fragment_Walker,
	walker_data: rawptr,
	full_build: Full_Builder,
	full_data: rawptr,
	allocator := context.allocator,
) -> (doc: tape.Document, err: Error) {
	if base == nil || len(base.nodes) == 0 {
		return {}, refuse(.No_Document, "splice_document requires a built base document")
	}
	if base.partial != nil {
		return {}, refuse(.Partial_Document, "cannot splice a partial document")
	}
	new_src := res.bytes
	defer if err == nil && opts.own_src && .Owns_Src in doc.flags {
		res.bytes = nil
	}

	if len(res.splices) == 0 {
		if opts.target != nil && opts.target != base.format {
			return fallback_full_build(new_src, opts, full_build, full_data, allocator)
		}
		// Borrow `base.src` during clone so `clone_document` does not duplicate and immediately free `base.src`.
		src_borrowed := base^
		src_borrowed.flags -= {.Owns_Src}
		cloned := tape.clone_document(&src_borrowed, allocator) or_return
		cloned.flags -= {.Owns_Src, .Mapped_Nodes, .Borrowed}
		cloned.src = new_src
		if opts.own_src {
			cloned.flags += {.Owns_Src}
		}
		return cloned, nil
	}

	can_incremental := walker != nil && .Held not_in base.flags && (opts.target == nil || opts.target == base.format)
	if can_incremental {
		prev_end, prev_src_hi := tape.Node_Index(0), u64(0)
		for sp in res.splices {
			if sp.full_rewalk || !sp.subtree_only ||
				sp.base_node == tape.NO_NODE || sp.base_node == tape.ROOT ||
				u64(sp.base_node) >= u64(len(base.nodes)) ||
				sp.base_node < prev_end ||
				sp.src_lo < prev_src_hi || sp.src_lo > sp.src_hi || sp.src_hi > u64(len(base.src)) ||
				sp.dst_lo > sp.dst_hi || sp.dst_hi > u64(len(new_src)) {
				can_incremental = false
				break
			}
			bn := base.nodes[sp.base_node]
			if bn.role != .Value {
				can_incremental = false
				break
			}
			prev_end = sp.base_node + (tape.Node_Index(bn.n) if bn.kind >= .Array else 1)
			prev_src_hi = sp.src_hi
		}
	}
	if !can_incremental {
		return fallback_full_build(new_src, opts, full_build, full_data, allocator)
	}

	eff_max_depth := opts.budget.depth if opts.budget.depth > 0 else u32(tape.DEFAULT_DEPTH)
	base_depths := alloc_exact_uninit(u32, len(res.splices), allocator) or_return
	defer delete(base_depths, allocator)
	compute_splice_base_depths(base, res.splices, base_depths, eff_max_depth, allocator) or_return

	frags := make([]Fragment_Tape, len(res.splices), allocator) or_return
	if len(res.splices) > 0 && len(frags) < len(res.splices) {
		return {}, .Out_Of_Memory
	}
	defer {
		for &ft in frags {
			destroy_fragment_tape(&ft)
		}
		delete(frags, allocator)
	}

	for sp, i in res.splices {
		ft, ferr := walker(walker_data, new_src, Byte_Range{sp.dst_lo, sp.dst_hi}, Fragment_Context{base, sp.base_node, base_depths[i], opts.budget}, allocator)
		if ferr != nil {
			#partial switch _ in ferr {
			case tape.Exceeded, runtime.Allocator_Error:
				return {}, convert_tape_error(ferr)
			}
			return fallback_full_build(new_src, opts, full_build, full_data, allocator)
		}
		if full, has_full := ft.full_doc.?; has_full {
			ft.full_doc = nil
			destroy_fragment_tape(&ft)
			if derr := check_depth_budget(full.nodes, opts.budget.depth, sp.dst_lo, allocator); derr != nil {
				tape.destroy_document(&full)
				return {}, derr
			}
			if opts.budget.nodes > 0 && u64(len(full.nodes)) > u64(opts.budget.nodes) {
				tape.destroy_document(&full)
				return {}, tape.Exceeded{kind = .Nodes, at = sp.dst_lo}
			}
			if opts.own_src {
				full.flags += {.Owns_Src}
			}
			return full, nil
		}
		if len(ft.nodes) == 0 {
			destroy_fragment_tape(&ft)
			return fallback_full_build(new_src, opts, full_build, full_data, allocator)
		}
		fd, merr := frag_max_depth(ft.nodes, allocator)
		if merr != nil || u64(base_depths[i]) + u64(fd) > u64(eff_max_depth) {
			destroy_fragment_tape(&ft)
			return {}, merr if merr != nil else tape.Exceeded{kind = .Depth, at = sp.dst_lo}
		}
		frags[i] = ft
	}

	spliced, need_full, serr := assemble_spliced_document(base, new_src, res.splices, frags, opts, allocator)
	if need_full {
		return fallback_full_build(new_src, opts, full_build, full_data, allocator)
	}
	return spliced, serr
}

@(private = "file")
compute_splice_base_depths :: proc(base: ^tape.Document, splices: []Splice_Record, depths: []u32, max_depth: u32, allocator: runtime.Allocator) -> Error {
	ends := make([dynamic]tape.Node_Index, 0, 32, allocator) or_return
	defer delete(ends)
	nodes, cur := base.nodes, tape.Node_Index(0)
	for sp, i in splices {
		for cur < sp.base_node {
			for len(ends) > 0 && cur >= ends[len(ends) - 1] {
				pop(&ends)
			}
			cn := nodes[cur]
			if cn.kind >= .Array && cn.n > 1 && cur + tape.Node_Index(cn.n) > sp.base_node {
				append(&ends, cur + tape.Node_Index(cn.n)) or_return
				cur += 1
			} else {
				cur += tape.Node_Index(cn.n) if cn.kind >= .Array else 1
			}
		}
		for len(ends) > 0 && cur >= ends[len(ends) - 1] {
			pop(&ends)
		}
		if u32(len(ends)) > max_depth {
			return tape.Exceeded{kind = .Depth, at = nodes[sp.base_node].lo}
		}
		depths[i] = u32(len(ends))
	}
	return nil
}

@(private = "file")
@(require_results)
frag_max_depth :: proc(nodes: []tape.Node, allocator: runtime.Allocator) -> (max_d: u32, err: runtime.Allocator_Error) {
	ends := make([dynamic]tape.Node_Index, 0, 16, allocator) or_return
	defer delete(ends)
	for n, i in nodes {
		idx := tape.Node_Index(i)
		for len(ends) > 0 && idx >= ends[len(ends) - 1] {
			pop(&ends)
		}
		if n.kind >= .Array {
			max_d = max(max_d, u32(len(ends) + 1))
			if n.n > 1 {
				append(&ends, idx + tape.Node_Index(n.n)) or_return
			}
		}
	}
	return max_d, nil
}

@(private = "file")
fallback_full_build :: proc(new_src: []u8, opts: Options, full_build: Full_Builder, full_data: rawptr, allocator: runtime.Allocator) -> (tape.Document, Error) {
	if full_build == nil {
		return {}, refuse(.Invalid_Result, "full builder required for non-incremental splice")
	}
	built, berr := full_build(full_data, new_src, allocator)
	if berr != nil {
		return {}, convert_tape_error(berr)
	}
	if derr := check_depth_budget(built.nodes, opts.budget.depth, tape.NO_BYTE, allocator); derr != nil {
		tape.destroy_document(&built)
		return {}, derr
	}
	if opts.budget.nodes > 0 && u64(len(built.nodes)) > u64(opts.budget.nodes) {
		tape.destroy_document(&built)
		return {}, tape.Exceeded{kind = .Nodes, at = tape.NO_BYTE}
	}
	if opts.own_src {
		built.flags += {.Owns_Src}
	}
	return built, nil
}

@(private = "file")
Splice_Meta :: struct {
	old_start, old_end, new_start: tape.Node_Index,
	src_lo, src_hi:                u64,
	node_delta, byte_delta:        i64,
}

@(private = "file")
@(require_results)
assemble_spliced_document :: proc(
	base: ^tape.Document,
	new_src: []u8,
	splices: []Splice_Record,
	frags: []Fragment_Tape,
	opts: Options,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, need_full: bool, err: Error) {
	old_nodes := base.nodes
	total_node_delta, total_byte_delta: i64
	any_node_delta := false
	for sp, i in splices {
		bn := old_nodes[sp.base_node]
		nd := i64(len(frags[i].nodes)) - (i64(bn.n) if bn.kind >= .Array else 1)
		total_node_delta += nd
		if nd != 0 {
			any_node_delta = true
		}
		total_byte_delta += i64(sp.dst_hi - sp.dst_lo) - i64(sp.src_hi - sp.src_lo)
	}

	total_nodes_i64 := i64(len(old_nodes)) + total_node_delta
	if total_nodes_i64 <= 0 || u64(total_nodes_i64) >= u64(tape.NO_NODE) || total_nodes_i64 > i64(max(int)) {
		return {}, false, refuse(.Invalid_Result, "spliced node count out of range")
	}
	if opts.budget.nodes > 0 && u64(total_nodes_i64) > u64(opts.budget.nodes) {
		return {}, false, tape.Exceeded{kind = .Nodes, at = tape.NO_BYTE}
	}
	new_node_count := int(total_nodes_i64)
	new_nodes := alloc_exact_uninit(tape.Node, new_node_count, allocator) or_return
	defer if err != nil || need_full {
		delete(new_nodes, allocator)
	}

	metas := alloc_exact_uninit(Splice_Meta, len(splices), allocator) or_return
	defer delete(metas, allocator)

	has_placed := false
	if base.ext != nil {
		_, has_placed = base.ext.format.(tape.Tabular_Ext)
	}

	old_pos, new_pos, running_byte_delta := 0, 0, i64(0)
	any_byte_delta := false
	for sp, i in splices {
		start := int(sp.base_node)
		bn := old_nodes[start]
		old_sub, new_sub := int(bn.n) if bn.kind >= .Array else 1, len(frags[i].nodes)
		if prefix_len := start - old_pos; prefix_len > 0 {
			copy(new_nodes[new_pos : new_pos + prefix_len], old_nodes[old_pos:start])
			if any_byte_delta {
				shift_node_offsets(new_nodes[new_pos : new_pos + prefix_len], metas[:i], running_byte_delta, has_placed)
			}
			new_pos += prefix_len
		}
		bd := i64(sp.dst_hi - sp.dst_lo) - i64(sp.src_hi - sp.src_lo)
		metas[i] = {
			old_start  = sp.base_node,
			old_end    = sp.base_node + tape.Node_Index(old_sub),
			new_start  = tape.Node_Index(new_pos),
			src_lo     = sp.src_lo,
			src_hi     = sp.src_hi,
			node_delta = i64(new_sub) - i64(old_sub),
			byte_delta = bd,
		}
		copy(new_nodes[new_pos : new_pos + new_sub], frags[i].nodes)
		new_nodes[new_pos].role = bn.role
		new_pos += new_sub
		old_pos = start + old_sub
		running_byte_delta += bd
		if bd != 0 {
			any_byte_delta = true
		}
	}
	if tail_len := len(old_nodes) - old_pos; tail_len > 0 {
		copy(new_nodes[new_pos : new_pos + tail_len], old_nodes[old_pos:])
		if any_byte_delta {
			shift_node_offsets(new_nodes[new_pos : new_pos + tail_len], metas, running_byte_delta, has_placed)
		}
	}
	if any_node_delta {
		patch_ancestor_counts(new_nodes, metas)
	}

	new_facts, present, facts_spliced := assemble_spliced_facts(base.facts, frags, metas, allocator) or_return
	defer if (err != nil || need_full) && new_facts != nil {
		delete(new_facts, allocator)
	}

	new_counts := assemble_spliced_counts(base.counts, frags, metas, allocator) or_return
	defer if (err != nil || need_full) && new_counts != nil {
		delete(new_counts, allocator)
	}

	new_ext: ^tape.Doc_Ext
	if base.ext != nil {
		ext_ok: bool
		new_ext, ext_ok = clone_shifted_ext(base.ext, metas, facts_spliced, allocator) or_return
		if !ext_ok {
			return {}, true, nil
		}
	}

	flags := base.flags - {.Owns_Src, .Mapped_Nodes, .Borrowed}
	if opts.own_src {
		flags += {.Owns_Src}
	}
	out_doc := tape.Document{
		src        = new_src,
		nodes      = new_nodes,
		facts      = new_facts,
		counts     = new_counts,
		format     = opts.target if opts.target != nil else base.format,
		ext        = new_ext,
		root_close = u64(i64(base.root_close) + total_byte_delta),
		present    = present,
		flags      = flags,
		allocator  = allocator,
	}
	// Recompute spelling-encoded non-span fact bits from surviving nodes so removing the last carrier clears the bit.
	if out_doc.format != nil && out_doc.format.fact_name != nil {
		if extra := (base.present & {.Style, .Tag, .Name, .Namespace, .Content}) - present; extra != {} {
			for i := 0; i < len(new_nodes) && extra != {}; i += 1 {
				at := tape.Node_Index(i)
				for kind in extra {
					if _, ok := out_doc.format.fact_name(&out_doc, at, kind); ok {
						out_doc.present += {kind}
						extra -= {kind}
					}
				}
			}
		}
	}
	return out_doc, false, nil
}

// Caller invariant: `prev_metas` is sorted ascending by `src_hi`.
@(private = "file")
shift_byte_offset :: #force_inline proc "contextless" (old_lo: u64, prev_metas: []Splice_Meta) -> u64 #no_bounds_check {
	delta := i64(0)
	for m in prev_metas {
		if m.src_hi <= old_lo {
			delta += m.byte_delta
		} else {
			break
		}
	}
	return u64(i64(old_lo) + delta)
}

// Caller invariant: `prev_metas` is non-empty, sorted ascending by `src_hi`, and `last_hi == prev_metas[len(prev_metas) - 1].src_hi`.
@(private = "file")
shift_lo_fast :: #force_inline proc "contextless" (lo, last_hi: u64, prev_metas: []Splice_Meta, running_byte_delta: i64) -> u64 #no_bounds_check {
	return u64(i64(lo) + running_byte_delta) if lo >= last_hi else shift_byte_offset(lo, prev_metas)
}

// Caller invariant: `prev_metas` is sorted ascending by `src_hi` and `total_delta == sum(m.byte_delta)`.
// Only `Tabular_Ext` documents can carry `SPELLING_PLACED` keys, so the common non-tabular loop stays branchless.
@(private = "file")
shift_node_offsets :: proc "contextless" (nodes: []tape.Node, prev_metas: []Splice_Meta, total_delta: i64, has_placed: bool) #no_bounds_check {
	if len(prev_metas) == 0 {
		return
	}
	last_hi := prev_metas[len(prev_metas) - 1].src_hi
	if !has_placed {
		for &nd in nodes {
			nd.lo = shift_lo_fast(nd.lo, last_hi, prev_metas, total_delta)
		}
		return
	}
	for &nd in nodes {
		if !is_placed_key(nd) {
			nd.lo = shift_lo_fast(nd.lo, last_hi, prev_metas, total_delta)
		}
	}
}

// Caller invariant: `metas` is sorted ascending by `old_start`/`new_start`, every splice stays strictly within
// `new_nodes`, and every container `nd.n` in `new_nodes` bounds a well-formed subtree.
@(private = "file")
patch_ancestor_counts :: proc "contextless" (new_nodes: []tape.Node, metas: []Splice_Meta) #no_bounds_check {
	n_metas, old_idx, new_idx, mi := len(metas), tape.Node_Index(0), tape.Node_Index(0), 0
	for int(new_idx) < len(new_nodes) {
		if mi < n_metas && new_idx == metas[mi].new_start {
			old_idx = metas[mi].old_end
			new_idx += tape.Node_Index(i64(metas[mi].old_end - metas[mi].old_start) + metas[mi].node_delta)
			mi += 1
			continue
		}
		nd := &new_nodes[new_idx]
		if nd.kind >= .Array && nd.n > 1 {
			old_end := old_idx + tape.Node_Index(nd.n)
			if mi >= n_metas || old_end <= metas[mi].old_start {
				old_idx, new_idx = old_end, new_idx + tape.Node_Index(nd.n)
				continue
			}
			delta := i64(0)
			for j := mi; j < n_metas && metas[j].old_start < old_end; j += 1 {
				delta += metas[j].node_delta
			}
			nd.n = u32(i64(nd.n) + delta)
		}
		old_idx += 1
		new_idx += 1
	}
}

@(private = "file")
copy_facts_before :: proc(
	old_facts: []tape.Fact,
	fi: ^int,
	stop: tape.Node_Index,
	all_metas: []Splice_Meta,
	nd: i64,
	buf: ^[dynamic]tape.Fact,
	present: ^tape.Facts,
) -> runtime.Allocator_Error {
	for fi^ < len(old_facts) && old_facts[fi^].node < stop {
		f := old_facts[fi^]
		f.node = tape.Node_Index(i64(f.node) + nd)
		f.lo = shift_byte_offset(f.lo, all_metas)
		append(buf, f) or_return
		present^ += {f.kind}
		fi^ += 1
	}
	return nil
}

@(private = "file")
assemble_spliced_facts :: proc(
	old_facts: []tape.Fact,
	frags: []Fragment_Tape,
	metas: []Splice_Meta,
	allocator: runtime.Allocator,
) -> (out: []tape.Fact, present: tape.Facts, facts_spliced: bool, err: runtime.Allocator_Error) {
	est := len(old_facts)
	for ft in frags {
		est += len(ft.facts)
	}
	if est == 0 {
		for ft in frags {
			present += ft.present
		}
		return nil, present, false, nil
	}
	buf := make([dynamic]tape.Fact, 0, est, allocator) or_return
	defer delete(buf)
	after_buf := make([dynamic]tape.Fact, 0, 4, allocator) or_return
	defer delete(after_buf)

	fi, running_node_delta := 0, i64(0)
	for m, si in metas {
		copy_facts_before(old_facts, &fi, m.old_start, metas, running_node_delta, &buf, &present) or_return
		clear(&after_buf)
		for fi < len(old_facts) && old_facts[fi].node < m.old_end {
			f := old_facts[fi]
			fi += 1
			if f.node != m.old_start || (f.lo >= m.src_lo && f.lo < m.src_hi) {
				facts_spliced = true
				continue
			}
			before := f.lo < m.src_lo
			f.node = m.new_start
			f.lo = shift_byte_offset(f.lo, metas)
			if before {
				append(&buf, f) or_return
				present += {f.kind}
			} else {
				append(&after_buf, f) or_return
			}
		}
		if len(frags[si].facts) > 0 {
			facts_spliced = true
		}
		for ff in frags[si].facts {
			f := ff
			f.node += m.new_start
			append(&buf, f) or_return
			present += {f.kind}
		}
		for af in after_buf {
			append(&buf, af) or_return
			present += {af.kind}
		}
		present += frags[si].present
		running_node_delta += m.node_delta
	}
	copy_facts_before(old_facts, &fi, tape.NO_NODE, metas, running_node_delta, &buf, &present) or_return
	return take_slice(&buf), present, facts_spliced, nil
}

@(private = "file")
copy_counts_before :: proc(
	old_counts: []tape.Child_Count,
	ci: ^int,
	stop: tape.Node_Index,
	nd: i64,
	buf: ^[dynamic]tape.Child_Count,
) -> runtime.Allocator_Error {
	for ci^ < len(old_counts) && old_counts[ci^].node < stop {
		cc := old_counts[ci^]
		cc.node = tape.Node_Index(i64(cc.node) + nd)
		append(buf, cc) or_return
		ci^ += 1
	}
	return nil
}

// Ancestor child counts never change because incremental `subtree_only` splices replace one value with one value.
@(private = "file")
assemble_spliced_counts :: proc(
	old_counts: []tape.Child_Count,
	frags: []Fragment_Tape,
	metas: []Splice_Meta,
	allocator: runtime.Allocator,
) -> (out: []tape.Child_Count, err: runtime.Allocator_Error) {
	est := len(old_counts)
	for ft in frags {
		est += len(ft.counts)
	}
	if est == 0 {
		return nil, nil
	}
	buf := make([dynamic]tape.Child_Count, 0, est, allocator) or_return
	defer delete(buf)
	ci, running_node_delta := 0, i64(0)
	for m, si in metas {
		copy_counts_before(old_counts, &ci, m.old_start, running_node_delta, &buf) or_return
		for ci < len(old_counts) && old_counts[ci].node < m.old_end {
			ci += 1
		}
		for fc in frags[si].counts {
			cc := fc
			cc.node += m.new_start
			append(&buf, cc) or_return
		}
		running_node_delta += m.node_delta
	}
	copy_counts_before(old_counts, &ci, tape.NO_NODE, running_node_delta, &buf) or_return
	return take_slice(&buf), nil
}

@(private = "file")
@(require_results)
clone_shifted_ext :: proc(
	old_ext: ^tape.Doc_Ext,
	metas: []Splice_Meta,
	facts_spliced: bool,
	allocator: runtime.Allocator,
) -> (ext: ^tape.Doc_Ext, ok: bool, err: runtime.Allocator_Error) {
	switch f in old_ext.format {
	case tape.Markup_Ext:
		if (len(f.uris) > 0 && facts_spliced) || .In_Place in f.dtd.flags {
			return nil, false, nil
		}
		for sc in f.scopes {
			for m in metas {
				if sc.node >= m.old_start && sc.node < m.old_end {
					return nil, false, nil
				}
			}
		}
	case tape.Tabular_Ext:
		for m in metas {
			if m.node_delta != 0 {
				return nil, false, nil
			}
		}
		for k in f.keys {
			for m in metas {
				if m.src_lo < k.lo + u64(k.n) {
					return nil, false, nil
				}
			}
		}
	case tape.Html_Ext:
		return nil, false, nil
	case nil:
	}
	ext = tape.ext_make(old_ext.held, old_ext.format, allocator, old_ext.origin) or_return
	switch &f in ext.format {
	case tape.Markup_Ext:
		for &sc in f.scopes {
			sc.node = shift_node_idx(sc.node, metas)
			sc.end = shift_node_idx(sc.end, metas)
		}
	case tape.Tabular_Ext:
		for &t in f.tables {
			t.node = shift_node_idx(t.node, metas)
			t.first_row = shift_node_idx(t.first_row, metas)
		}
	case tape.Html_Ext:
	case nil:
	}
	return ext, true, nil
}

@(private = "file")
shift_node_idx :: proc "contextless" (idx: tape.Node_Index, metas: []Splice_Meta) -> tape.Node_Index {
	delta := i64(0)
	for m in metas {
		if idx >= m.old_end {
			delta += m.node_delta
		} else {
			break
		}
	}
	return tape.Node_Index(i64(idx) + delta)
}
