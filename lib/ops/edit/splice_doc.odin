package edit

import "base:runtime"
import "stury:lib/core/docbuf"
import "stury:lib/core/tape"

// `walk_fragment` incremental tape splice (`splice_document`) and fragment shifting (`shift_fragment_tape`).
// Document assembly, offset/count/fact/ext splicing live in `splice_doc_assemble.odin`.

@(private)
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
	// Keep the kinds kept nodes spell without leaking stripped wrapper facts.
	if d.flags & {.Styles, .Dates} != {} {
		for i := 0; i < len(sub) && (d.present & {.Style, .Tag}) - present != {}; i += 1 {
			present += tape.spelled_facts(d, tape.Node_Index(strip_nodes + i)) & d.present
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
		facts      = docbuf.take_slice(&out_facts),
		counts     = docbuf.take_slice(&out_counts),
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
	if base == nil || len(base.nodes) == 0 || res == nil {
		return {}, refuse(.No_Document, "splice_document requires a built base document")
	}
	if base.partial != nil || .Cut in base.flags {
		return {}, refuse(.Partial_Document, "cannot splice a partial document")
	}
	new_src := res.bytes
	defer if err == nil && opts.own_src && .Owns_Src in doc.flags && raw_data(doc.src) == raw_data(res.bytes) {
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

	frags := alloc_exact_uninit(Fragment_Tape, len(res.splices), allocator) or_return
	n_frags := 0
	defer {
		for i in 0 ..< n_frags {
			destroy_fragment_tape(&frags[i])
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
			if opts.own_src && raw_data(full.src) == raw_data(new_src) {
				full.flags += {.Owns_Src}
			}
			return full, nil
		}
		if len(ft.nodes) == 0 {
			destroy_fragment_tape(&ft)
			return fallback_full_build(new_src, opts, full_build, full_data, allocator)
		}
		// Wide `.Tag_Number` facts reference `d.ext.tag_numbers`, which `Fragment_Tape` does not carry.
		if .Tag_Number in ft.present {
			for ff in ft.facts {
				if ff.kind == .Tag_Number && .Wide in ff.marks {
					destroy_fragment_tape(&ft)
					return fallback_full_build(new_src, opts, full_build, full_data, allocator)
				}
			}
		}
		fd, merr := frag_max_depth(ft.nodes, allocator)
		if merr != nil || u64(base_depths[i]) + u64(fd) > u64(eff_max_depth) {
			destroy_fragment_tape(&ft)
			return {}, merr if merr != nil else tape.Exceeded{kind = .Depth, at = sp.dst_lo}
		}
		frags[i] = ft
		n_frags = i + 1
	}

	spliced, need_full, serr := assemble_spliced_document(base, new_src, res.splices, frags, opts, allocator)
	if need_full {
		return fallback_full_build(new_src, opts, full_build, full_data, allocator)
	}
	return spliced, serr
}

@(private = "file")
Node_End_Stack :: struct {
	buf:  [64]tape.Node_Index,
	n:    int,
	heap: [dynamic]tape.Node_Index,
}

@(private = "file")
end_stack_pop_until :: #force_inline proc(s: ^Node_End_Stack, at: tape.Node_Index) {
	if s.heap.allocator.procedure != nil {
		for len(s.heap) > 0 && at >= s.heap[len(s.heap) - 1] {
			pop(&s.heap)
		}
		return
	}
	for s.n > 0 && at >= s.buf[s.n - 1] {
		s.n -= 1
	}
}

@(private = "file")
end_stack_push :: #force_inline proc(s: ^Node_End_Stack, end: tape.Node_Index, allocator: runtime.Allocator) -> runtime.Allocator_Error {
	if s.heap.allocator.procedure == nil && s.n < len(s.buf) {
		s.buf[s.n] = end
		s.n += 1
		return nil
	}
	if s.heap.allocator.procedure == nil {
		s.heap = make([dynamic]tape.Node_Index, 0, len(s.buf) * 2, allocator) or_return
		append(&s.heap, ..s.buf[:s.n]) or_return
		s.n = 0
	}
	_, err := append(&s.heap, end)
	return err
}

@(private = "file")
end_stack_len :: #force_inline proc "contextless" (s: ^Node_End_Stack) -> u32 {
	return u32(len(s.heap)) if s.heap.allocator.procedure != nil else u32(s.n)
}

@(private = "file")
compute_splice_base_depths :: proc(base: ^tape.Document, splices: []Splice_Record, depths: []u32, max_depth: u32, allocator: runtime.Allocator) -> Error {
	ends: Node_End_Stack
	defer delete(ends.heap)
	nodes, cur := base.nodes, tape.Node_Index(0)
	for sp, i in splices {
		for cur < sp.base_node {
			end_stack_pop_until(&ends, cur)
			cn := nodes[cur]
			if cn.kind >= .Array && cn.n > 1 && cur + tape.Node_Index(cn.n) > sp.base_node {
				end_stack_push(&ends, cur + tape.Node_Index(cn.n), allocator) or_return
				cur += 1
			} else {
				cur += tape.Node_Index(cn.n) if cn.kind >= .Array else 1
			}
		}
		end_stack_pop_until(&ends, cur)
		d := end_stack_len(&ends)
		if d > max_depth {
			return tape.Exceeded{kind = .Depth, at = nodes[sp.base_node].lo}
		}
		depths[i] = d
	}
	return nil
}

@(private = "file")
@(require_results)
frag_max_depth :: proc(nodes: []tape.Node, allocator: runtime.Allocator) -> (max_d: u32, err: runtime.Allocator_Error) {
	if len(nodes) == 0 || nodes[0].kind < .Array {
		return 0, nil
	}
	ends: Node_End_Stack
	defer delete(ends.heap)
	for n, i in nodes {
		idx := tape.Node_Index(i)
		end_stack_pop_until(&ends, idx)
		if n.kind >= .Array {
			max_d = max(max_d, end_stack_len(&ends) + 1)
			if n.n > 1 {
				end_stack_push(&ends, idx + tape.Node_Index(n.n), allocator) or_return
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
