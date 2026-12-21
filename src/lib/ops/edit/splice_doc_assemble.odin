package edit

import "base:runtime"
import "stury:lib/core/docbuf"
import "stury:lib/core/tape"

// Incremental spliced document assembly: merges base nodes, fragment tapes, ancestor counts,
// facts, saturated child counts, and shifted format extensions.

@(private = "file")
Splice_Meta :: struct {
	old_start, old_end, new_start: tape.Node_Index,
	src_lo, src_hi:                u64,
	node_delta:                    i64,
	prefix_byte_delta:             i64,
	prefix_node_delta:             i64,
}

@(private, require_results)
assemble_spliced_document :: proc(
	base: ^tape.Document,
	new_src: []u8,
	splices: []Splice_Record,
	frags: []Fragment_Tape,
	opts: Options,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, need_full: bool, err: Error) {
	old_nodes := base.nodes
	total_node_delta: i64
	any_node_delta := false
	for sp, i in splices {
		bn := old_nodes[sp.base_node]
		nd := i64(len(frags[i].nodes)) - (i64(bn.n) if bn.kind >= .Array else 1)
		total_node_delta += nd
		if nd != 0 {
			any_node_delta = true
		}
	}

	total_nodes_i64 := i64(len(old_nodes)) + total_node_delta
	if total_nodes_i64 <= 0 || u64(total_nodes_i64) >= u64(tape.NO_NODE) || total_nodes_i64 > i64(max(int)) {
		return {}, false, refuse(.Invalid_Result, "spliced node count out of range")
	}
	if opts.budget.nodes > 0 && u64(total_nodes_i64) > u64(opts.budget.nodes) {
		return {}, false, tape.Exceeded{kind = .Nodes, at = tape.NO_BYTE}
	}
	new_node_count := int(total_nodes_i64)
	new_nodes := tape.alloc_slice(tape.Node, new_node_count, allocator, zero = false) or_return
	defer if err != nil || need_full {
		delete(new_nodes, allocator)
	}

	metas := tape.alloc_slice(Splice_Meta, len(splices), allocator, zero = false) or_return
	defer delete(metas, allocator)

	has_placed := false
	if base.ext != nil {
		_, has_placed = base.ext.format.(tape.Tabular_Ext)
	}

	old_pos, new_pos, running_byte_delta, running_node_delta := 0, 0, i64(0), i64(0)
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
		nd := i64(new_sub) - i64(old_sub)
		running_byte_delta += bd
		running_node_delta += nd
		metas[i] = {
			old_start         = sp.base_node,
			old_end           = sp.base_node + tape.Node_Index(old_sub),
			new_start         = tape.Node_Index(new_pos),
			src_lo            = sp.src_lo,
			src_hi            = sp.src_hi,
			node_delta        = nd,
			prefix_byte_delta = running_byte_delta,
			prefix_node_delta = running_node_delta,
		}
		copy(new_nodes[new_pos : new_pos + new_sub], frags[i].nodes)
		new_nodes[new_pos].role = bn.role
		new_pos += new_sub
		old_pos = start + old_sub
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
		root_close = shift_byte_offset(base.root_close, metas),
		present    = present,
		flags      = flags,
		allocator  = allocator,
	}
	// The kinds surviving nodes spell, so removing the last carrier clears the kind.
	if flags & tape.SPELLED_FLAGS != {} {
		out_doc.present += spelled_facts_in(&out_doc, 0, tape.Node_Index(len(new_nodes)), (base.present & tape.SPELLED_FACTS) - out_doc.present)
	}
	return out_doc, false, nil
}

// Caller invariant: `prev_metas` is sorted ascending by `src_hi` with cumulative `prefix_byte_delta`.
@(private = "file")
shift_byte_offset :: #force_inline proc "contextless" (old_lo: u64, prev_metas: []Splice_Meta) -> u64 #no_bounds_check {
	n := len(prev_metas)
	if n == 0 || old_lo < prev_metas[0].src_hi {
		return old_lo
	}
	if old_lo >= prev_metas[n - 1].src_hi {
		return u64(i64(old_lo) + prev_metas[n - 1].prefix_byte_delta)
	}
	lo, hi := 0, n
	for lo < hi {
		mid := lo + (hi - lo) >> 1
		if prev_metas[mid].src_hi <= old_lo {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return u64(i64(old_lo) + prev_metas[lo - 1].prefix_byte_delta)
}

// Caller invariant: `prev_metas` is non-empty, sorted ascending by `src_hi`, and `last_hi == prev_metas[len(prev_metas) - 1].src_hi`.
@(private = "file")
shift_lo_fast :: #force_inline proc "contextless" (lo, last_hi: u64, prev_metas: []Splice_Meta, running_byte_delta: i64) -> u64 #no_bounds_check {
	return u64(i64(lo) + running_byte_delta) if lo >= last_hi else shift_byte_offset(lo, prev_metas)
}

// Caller invariant: `prev_metas` is sorted ascending by `src_hi` and `total_delta == prev_metas[len(prev_metas) - 1].prefix_byte_delta`.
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

// Caller invariant: `metas` is sorted ascending by `old_start`/`new_start`, every splice stays within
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
			// Binary search for the first splice at or past `old_end` so deep ancestors run in O(log S).
			lo, hi := mi, n_metas
			for lo < hi {
				mid := lo + (hi - lo) >> 1
				if metas[mid].old_start < old_end {
					lo = mid + 1
				} else {
					hi = mid
				}
			}
			before := metas[mi - 1].prefix_node_delta if mi > 0 else i64(0)
			delta := metas[lo - 1].prefix_node_delta - before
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
	buf: [dynamic]tape.Fact
	buf.allocator = allocator
	non_zero_reserve(&buf, est) or_return
	defer delete(buf)
	after_buf: [dynamic]tape.Fact
	after_buf.allocator = allocator
	defer delete(after_buf)

	fi, running_node_delta := 0, i64(0)
	for m, si in metas {
		copy_facts_before(old_facts, &fi, m.old_start, metas, running_node_delta, &buf, &present) or_return
		clear(&after_buf)
		for fi < len(old_facts) && old_facts[fi].node < m.old_end {
			f := old_facts[fi]
			fi += 1
			if f.node != m.old_start || (f.n > 0 && f.lo >= m.src_lo && f.lo < m.src_hi) {
				facts_spliced = true
				continue
			}
			before := f.lo < m.src_lo || (f.n == 0 && f.lo == m.src_lo)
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
		ff_list := frags[si].facts
		fk := 0
		for fk < len(ff_list) && ff_list[fk].node == 0 {
			f := ff_list[fk]
			f.node = m.new_start
			append(&buf, f) or_return
			present += {f.kind}
			fk += 1
		}
		for af in after_buf {
			append(&buf, af) or_return
			present += {af.kind}
		}
		for ; fk < len(ff_list); fk += 1 {
			f := ff_list[fk]
			f.node += m.new_start
			append(&buf, f) or_return
			present += {f.kind}
		}
		present += frags[si].present
		running_node_delta += m.node_delta
	}
	copy_facts_before(old_facts, &fi, tape.NO_NODE, metas, running_node_delta, &buf, &present) or_return
	return docbuf.take_slice(&buf), present, facts_spliced, nil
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
	buf: [dynamic]tape.Child_Count
	buf.allocator = allocator
	non_zero_reserve(&buf, est) or_return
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
	return docbuf.take_slice(&buf), nil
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
		if len(metas) > 0 {
			for sc in f.scopes {
				lo := lower_bound_old_end(metas, sc.node)
				if lo < len(metas) && sc.node >= metas[lo].old_start {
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
		if len(metas) > 0 {
			min_src_lo := metas[0].src_lo
			for k in f.keys {
				if is_placed_key(k) {
					continue
				}
				if min_src_lo < k.lo + u64(k.n) {
					return nil, false, nil
				}
			}
		}
	case tape.Html_Ext:
		return nil, false, nil
	case nil:
	}
	ext = tape.clone_ext(old_ext, allocator) or_return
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
lower_bound_old_end :: #force_inline proc "contextless" (metas: []Splice_Meta, idx: tape.Node_Index) -> int #no_bounds_check {
	lo, hi := 0, len(metas)
	for lo < hi {
		mid := lo + (hi - lo) >> 1
		if metas[mid].old_end <= idx {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

// Caller invariant: `metas` is sorted ascending by `old_end` with cumulative `prefix_node_delta`.
@(private = "file")
shift_node_idx :: proc "contextless" (idx: tape.Node_Index, metas: []Splice_Meta) -> tape.Node_Index #no_bounds_check {
	n := len(metas)
	if n == 0 || idx < metas[0].old_end {
		return idx
	}
	if idx >= metas[n - 1].old_end {
		return tape.Node_Index(i64(idx) + metas[n - 1].prefix_node_delta)
	}
	lo := lower_bound_old_end(metas, idx)
	return tape.Node_Index(i64(idx) + metas[lo - 1].prefix_node_delta)
}
