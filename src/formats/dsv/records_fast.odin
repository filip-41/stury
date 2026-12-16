package dsv

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Batched `records_scan` and `records_find` fast paths powered by `Row_Cursor`.
// Avoids per-row `Pass`/`Scanner`/`Finder` restarts, resolves demanded header columns once per batch,
// bump-writes record nodes into `r.block`, and shares one immutable `tape.Partial` per batch.
// Any syntax, width, or UTF-8 fault falls back to `build.records_scan` / `build.records_find`
// so fault byte placement, detail codes, and recovery match row-by-row walks.

@(private = "file")
FAST_STACK_COLS :: 64

@(private = "file")
can_fast_records :: #force_inline proc "contextless" (r: ^Records, read: tape.Read_Options) -> bool {
	return r.opts.pieces == nil &&
		r.opts.budget.memory == 0 &&
		r.opts.budget.nodes == 0 &&
		r.opts.budget.steps == 0 &&
		r.p.limit >= RECORD_DEPTH &&
		r.p.comment == 0 &&
		r.p.tolerate == {} &&
		r.max_bytes == 0 &&
		r.quarantine == nil &&
		!read.stop_early &&
		!r.p.no_header &&
		r.width > 0 &&
		r.width < int(tape.MAX_CHILDREN) &&
		len(r.held) == r.width &&
		r.at != .Done
}

// Builds a scalar value `tape.Node` from a `Row_Cursor` `Cell`, matching `cell_token`.
@(private = "file")
cell_node :: #force_inline proc "contextless" ($S: Spec, base: [^]u8, c: Cell, infer: bool) -> tape.Node #no_bounds_check {
	n := c.hi - c.lo
	when S != .Csv {
		if n == 0 && !c.quoted {
			return {u64(c.lo), 0, .Null, .Value, 0}
		}
	}
	spelling := u16(0)
	if c.has_esc {
		spelling |= tape.SPELLING_DECODE
	}
	when S == .Csv {
		if c.quoted {
			spelling |= tape.SPELLING_QUOTED
		}
	}
	if infer && spelling == 0 {
		when S == .Csv {
			if n == 0 {
				return {u64(c.lo), 0, .Null, .Value, 0}
			}
		}
		ch := base[c.lo]
		if ch - '0' <= 9 || ch == '-' {
			return infer_cell(base, u64(c.lo), u32(n))
		}
		if ch == 't' && n == 4 && intrinsics.unaligned_load((^u32le)(base[c.lo:])) == 0x65757274 {
			return {u64(c.lo), 4, .True, .Value, 0}
		}
		if ch == 'f' && n == 5 && intrinsics.unaligned_load((^u32le)(base[c.lo:])) == 0x736c6166 && base[c.lo + 4] == 'e' {
			return {u64(c.lo), 5, .False, .Value, 0}
		}
	}
	return {u64(c.lo), u32(n), .String, .Value, spelling}
}

// Allocates `n_nodes` uninitialized nodes from `r.block` (inline fast bump with chunk-grow fallback).
@(private = "file", require_results)
alloc_record_nodes :: #force_inline proc(rb: ^tape.Record_Block, block: runtime.Allocator, n_nodes: int) -> ([]tape.Node, runtime.Allocator_Error) #no_bounds_check {
	size := n_nodes * size_of(tape.Node)
	if p := tape.bump_take_fast(rb, size, align_of(tape.Node)); p != nil {
		return ([^]tape.Node)(p)[:n_nodes], nil
	}
	raw, err := runtime.mem_alloc_non_zeroed(size, align_of(tape.Node), block)
	if err != nil || len(raw) < size {
		return nil, err if err != nil else .Out_Of_Memory
	}
	return ([^]tape.Node)(raw_data(raw))[:n_nodes], nil
}

// Fast batched `records_scan` for strict headed DSV under whole-root or flat top-level `Name` demands.
// Returns `(n, fallback)`: when `fallback` is true, `out[:n]` / `docs[:n]` are valid and committed in `r.block`
// and the caller should finish `out[n:]` / `docs[n:]` through `build.records_scan`.
@(private)
records_scan_fast :: #force_no_inline proc(
	r: ^Records,
	demand: ^tape.Demand,
	out: []tape.Record,
	docs: []tape.Document,
	$S: Spec,
	read: tape.Read_Options,
	caller: runtime.Allocator,
	doc_alloc: runtime.Allocator,
	$KEEP_BLOCK: bool,
) -> (n: int, fallback: bool) #no_bounds_check {
	if !can_fast_records(r, read) || demand == nil || demand.facts {
		return 0, true
	}
	whole := build.demand_is_whole(demand)
	n_edges := 0
	if !whole {
		ok_flat: bool
		n_edges, ok_flat = tape.demand_flat_names_count(demand)
		if !ok_flat || n_edges > FAST_STACK_COLS {
			return 0, true
		}
	}
	if refused := build.lines_scan_refused(&FORMATS[S], r.opts, demand); refused != nil {
		r.err, r.at = refused, .Done
		return 0, false
	}
	limit := min(len(out), len(docs))
	if limit == 0 {
		return 0, false
	}

	resolved_dups := tape.read_dups(&FORMATS[S], r.opts.dups)
	width := r.width
	held := r.held
	if whole && (resolved_dups == .First || resolved_dups == .Last) && r.has_dup_headers {
		return 0, true
	}

	// For flat-name demand, match each root `Name` edge against header keys once per batch and sort matched columns
	// into document order. Any duplicate matched header key falls back to `build.records_scan` for exact dup semantics.
	kept_buf: [FAST_STACK_COLS]Col_Edge = ---
	edge_slot: [FAST_STACK_COLS]int = ---
	kept_n := 0
	n_missing := 0
	missing_bytes := 0
	if !whole {
		for ei in 0 ..< n_edges {
			name, _ := tape.demand_flat_name(demand, ei)
			hits := 0
			matched_col := -1
			for col in 0 ..< width {
				if tape.key_names(&FORMATS[S], r.head, held[col], name) {
					hits += 1
					matched_col = col
				}
			}
			if hits > 1 {
				return 0, true
			}
			if hits == 1 {
				// Insertion-sort by column index so emitted nodes stay in document order.
				k := kept_n
				for k > 0 && kept_buf[k - 1].col > matched_col {
					kept_buf[k] = kept_buf[k - 1]
					k -= 1
				}
				kept_buf[k] = {col = matched_col, edge = ei}
				kept_n += 1
			} else {
				edge_slot[ei] = -1
				n_missing += 1
				missing_bytes += len(name)
			}
		}
		for j in 0 ..< kept_n {
			edge_slot[kept_buf[j].edge] = j
		}
	}

	// Acquire scratch cell buffer (stack for <= 64 columns, scratch/caller for wide tables).
	stack_cells: [FAST_STACK_COLS]Cell = ---
	cells: []Cell
	cells_heap: []Cell
	scratch := r.opts.scratch if r.opts.scratch.procedure != nil else caller
	if width <= len(stack_cells) {
		cells = stack_cells[:width]
	} else {
		cerr: runtime.Allocator_Error
		cells_heap, cerr = make([]Cell, width, scratch)
		if cerr = hook.took(cerr, raw_data(cells_heap), width); cerr != nil {
			r.err, r.at = cerr, .Done
			return 0, false
		}
		cells = cells_heap
	}
	defer if cells_heap != nil {
		delete(cells_heap, scratch)
	}

	// Reset or continue `r.block` only once we are committed to running the fast batch.
	block := tape.record_block_allocator(&r.block) when KEEP_BLOCK else tape.record_block_batch(&r.block, caller)
	owner := doc_alloc when KEEP_BLOCK else block

	// Allocate one immutable `tape.Partial` shared by every document in this batch.
	shared_partial: ^tape.Partial
	perr: runtime.Allocator_Error
	if whole {
		shared_partial, perr = tape.partial_block(1, 1, 0, 0, 0, resolved_dups, block)
		if perr != nil {
			r.err, r.at = perr, .Done
			return 0, false
		}
		shared_partial.facts = false
		shared_partial.answers[0] = {0, .Found}
		shared_partial.starts[1] = 1
	} else {
		n_paths := len(demand.paths)
		shared_partial, perr = tape.partial_block(n_paths, n_paths, 0, n_missing, missing_bytes, resolved_dups, block)
		if perr != nil {
			r.err, r.at = perr, .Done
			return 0, false
		}
		shared_partial.facts = false
		for p in 0 ..< n_paths {
			shared_partial.starts[p] = u32(p)
		}
		shared_partial.starts[n_paths] = u32(n_paths)
		mi := 0
		name_off := 0
		for ei in 0 ..< n_edges {
			name, p_list := tape.demand_flat_name(demand, ei)
			slot := edge_slot[ei]
			if slot >= 0 {
				node_idx := tape.Node_Index(2 + 2 * slot)
				for p in p_list {
					shared_partial.answers[p] = {node_idx, .Found}
				}
			} else {
				for p in p_list {
					shared_partial.answers[p] = {0, .Missing}
				}
				shared_partial.missing[mi] = {node = 0, lo = u32(name_off), n = u32(len(name))}
				copy(shared_partial.names[name_off:], name)
				mi += 1
				name_off += len(name)
			}
		}
	}

	return records_scan_fast_loop(r, out[:limit], docs[:limit], cells, kept_buf[:kept_n], whole, shared_partial, block, owner, S)
}

@(private = "file")
Col_Edge :: struct {
	col:  int,
	edge: int,
}

// Hot batch loop kept out of `records_scan_fast` so cold setup doesn't spill loop state on the stack.
@(private = "file")
records_scan_fast_loop :: #force_no_inline proc(
	r: ^Records,
	out: []tape.Record,
	docs: []tape.Document,
	cells: []Cell,
	kept: []Col_Edge,
	whole: bool,
	shared_partial: ^tape.Partial,
	block: runtime.Allocator,
	owner: runtime.Allocator,
	$S: Spec,
) -> (n: int, fallback: bool) #no_bounds_check {
	limit := len(out)
	width := r.width
	held := r.held
	kept_n := len(kept)
	n_kept := width if whole else kept_n
	n_nodes := 1 + 2 * n_kept
	root_spelling := u16(width) if n_kept == width else (tape.CONTAINER_PARTIAL | u16(width))

	src := r.src
	base := raw_data(src)
	end := len(src)
	batch_lo := int(r.pos)
	pos := batch_lo
	delim := r.p.delim
	infer := r.p.infer
	cur := row_cursor_init()
	hit_eof := false
	hit_astray := false
	row_bytes := n_nodes * size_of(tape.Node)
	slab_cap := max(1, 65536 / row_bytes)
	slab: [^]tape.Node
	slab_left := 0

	for n < limit {
		row, ok, astray := scan_row_as(&cur, src, &pos, end, S, delim, cells, false)
		if astray {
			hit_astray = true
			break
		}
		if !ok {
			hit_eof = true
			break
		}
		nodes: []tape.Node
		if intrinsics.expect(slab_left > 0, true) {
			nodes = slab[:n_nodes]
			slab = slab[n_nodes:]
			slab_left -= 1
		} else {
			take := min(limit - n, slab_cap)
			aerr: runtime.Allocator_Error
			nodes, aerr = alloc_record_nodes(&r.block, block, take * n_nodes)
			if intrinsics.expect(aerr != nil, false) {
				nodes, aerr = alloc_record_nodes(&r.block, block, n_nodes)
				if aerr != nil {
					r.err, r.at = aerr, .Done
					// Validate UTF-8 on prior rows before returning OOM so an earlier invalid-UTF-8 fault isn't masked.
					if !row_cursor_valid_utf8(&cur, src[batch_lo:row.lo]) {
						r.err, r.at = nil, .Open
						return 0, true
					}
					r.pos = u64(row.lo)
					r.index += u64(n)
					return n, false
				}
			} else {
				slab = raw_data(nodes)[n_nodes:]
				slab_left = take - 1
				nodes = nodes[:n_nodes]
			}
		}
		nodes[0] = {u64(row.lo), u32(n_nodes), .Object, .Value, root_spelling}
		if whole {
			for col in 0 ..< width {
				nodes[1 + 2 * col] = held[col]
				nodes[2 + 2 * col] = cell_node(S, base, cells[col], infer)
			}
		} else {
			for j in 0 ..< kept_n {
				col := kept[j].col
				nodes[1 + 2 * j] = held[col]
				nodes[2 + 2 * j] = cell_node(S, base, cells[col], infer)
			}
		}
		out[n] = {lo = u64(row.lo), hi = u64(row.hi)}
		docs[n] = {
			src        = src,
			nodes      = nodes,
			format     = &FORMATS[S],
			partial    = shared_partial,
			root_close = u64(row.hi),
			allocator  = owner,
		}
		n += 1
	}

	if !row_cursor_valid_utf8(&cur, src[batch_lo:pos]) {
		// An ill-formed UTF-8 sequence occurred inside this batch; rewind and let `build.records_scan` report the exact row fault.
		return 0, true
	}
	r.pos = u64(pos)
	r.index += u64(n)
	if hit_astray {
		return n, true
	}
	if hit_eof {
		r.at = .Done
	}
	return n, false
}

// Fast batched `records_find` for strict headed DSV with a single top-level `tape.Name` path.
// Returns `(n, fallback)`: when `fallback` is true, `out[:n]` / `answers[:n]` are valid and the caller should finish
// `out[n:]` / `answers[n:]` through `build.records_find`.
@(private)
records_find_fast :: #force_no_inline proc(
	r: ^Records,
	path: []tape.Step,
	out: []tape.Record,
	answers: []tape.Span_Answer,
	$S: Spec,
	read: tape.Read_Options,
	caller: runtime.Allocator,
) -> (n: int, fallback: bool) #no_bounds_check {
	if !can_fast_records(r, read) || len(path) != 1 {
		return 0, true
	}
	name, is_name := path[0].(tape.Name)
	if !is_name {
		return 0, true
	}
	limit := min(len(out), len(answers))
	if limit == 0 {
		return 0, false
	}

	width := r.width
	held := r.held
	resolved_dups := tape.read_dups(&FORMATS[S], r.opts.dups)
	keep_first := resolved_dups == .First
	target_col := -1
	for col in 0 ..< width {
		if tape.key_names(&FORMATS[S], r.head, held[col], string(name)) {
			target_col = col
			if keep_first {
				break
			}
		}
	}

	stack_cells: [FAST_STACK_COLS]Cell = ---
	cells: []Cell
	cells_heap: []Cell
	scratch := r.opts.scratch if r.opts.scratch.procedure != nil else caller
	if width <= len(stack_cells) {
		cells = stack_cells[:width]
	} else {
		cerr: runtime.Allocator_Error
		cells_heap, cerr = make([]Cell, width, scratch)
		if cerr = hook.took(cerr, raw_data(cells_heap), width); cerr != nil {
			r.err, r.at = cerr, .Done
			return 0, false
		}
		cells = cells_heap
	}
	defer if cells_heap != nil {
		delete(cells_heap, scratch)
	}

	src := r.src
	base := raw_data(src)
	end := len(src)
	batch_lo := int(r.pos)
	pos := batch_lo
	delim := r.p.delim
	infer := r.p.infer
	cur := row_cursor_init()
	hit_eof := false
	hit_astray := false

	for n < limit {
		row, ok, astray := scan_row_as(&cur, src, &pos, end, S, delim, cells, false)
		if astray {
			hit_astray = true
			break
		}
		if !ok {
			hit_eof = true
			break
		}
		ans: tape.Span_Answer
		if target_col < 0 {
			ans = {outcome = .Missing}
		} else {
			c := cells[target_col]
			t := cell_node(S, base, c, infer)
			q := u8(1) if (S == .Csv && c.quoted) else u8(0)
			lo := t.lo - u64(q)
			hi := t.lo + u64(t.n) + u64(q)
			sp := t.spelling
			if t.kind == .Number && sp == 0 {
				sp = tape.number_respell(src, lo, hi)
			}
			ans = {lo = lo, hi = hi, kind = t.kind, outcome = .Found, spelling = sp, head = q, tail = q}
		}
		out[n] = {lo = u64(row.lo), hi = u64(row.hi)}
		answers[n] = ans
		n += 1
	}

	if !row_cursor_valid_utf8(&cur, src[batch_lo:pos]) {
		return 0, true
	}
	r.pos = u64(pos)
	r.index += u64(n)
	if hit_astray {
		return n, true
	}
	if hit_eof {
		r.at = .Done
	}
	return n, false
}
