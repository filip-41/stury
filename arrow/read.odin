package arrow

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/zstd"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Apache Arrow IPC top-level readers: `validate`, serial and parallel RecordBatch `build`, and O(1) zero-copy `find`.

// Validates an Arrow IPC File or Stream (`validate`) without allocating a `tape.Document`.
@(require_results)
validate :: proc(src: []u8, spec := Spec.File, opts := Options{}, allocator := context.allocator) -> tape.Error {
	if spec > max(Spec) {
		return tape.Bad_Option{"spec"}
	}
	f := &FORMATS[spec]
	if e := tape.options_refused(f, opts); e != nil {
		return e
	}
	if !tape.validate_dups(f, opts) {
		return tape.Bad_Option{"dups"}
	}
	if opts.pieces != nil {
		return tape.Bad_Option{"pieces"}
	}
	max_depth := tape.read_depth(opts)
	info := parse_metadata(src, spec, allocator, max_depth, opts.budget) or_return
	defer destroy_file_info(&info)

	lax_utf8 := .Invalid_Utf8 in opts.tolerate
	check_fields_utf8(info.schema.fields, lax_utf8, nil) or_return

	if opts.dups == .Refuse {
		if dup_at, has_dup := find_duplicate_column(&info.schema); has_dup {
			return fault_at(dup_at, .Duplicate_Column)
		}
	}

	col_offs := compute_col_offsets(&info.schema, allocator) or_return
	defer delete(col_offs, allocator)

	steps := u64(0)
	scratch := make([dynamic]u8, allocator)
	defer delete(scratch)
	zdec: zstd.Decoder
	defer zstd.decoder_destroy(&zdec)

	for &rb in info.batches {
		for &fld, ci in info.schema.fields {
			co := col_offs[ci]
			ni := co.node_lo
			bi := co.buf_lo
			validate_field_data(src, &rb, &fld, &ni, &bi, lax_utf8, opts.budget, &steps, 2, &scratch, allocator, &zdec, opts.dups) or_return
		}
	}
	return nil
}

// ============================================================================
// Full Build (`arrow.build`) -> `tape.Document` (Serial + Parallel RecordBatches)
// ============================================================================

@(require_results)
build :: proc(src: []u8, spec := Spec.File, opts := Options{}, allocator := context.allocator) -> (doc: tape.Document, err: tape.Error) {
	if spec > max(Spec) {
		return {}, tape.Bad_Option{"spec"}
	}
	f := &FORMATS[spec]
	if e := tape.options_refused(f, opts); e != nil {
		return {}, e
	}
	if opts.pieces != nil {
		return {}, tape.Bad_Option{"pieces"}
	}
	max_depth := tape.read_depth(opts)
	info := parse_metadata(src, spec, allocator, max_depth, opts.budget) or_return
	defer destroy_file_info(&info)

	lax_utf8 := .Invalid_Utf8 in opts.tolerate
	tolerated := false
	check_fields_utf8(info.schema.fields, lax_utf8, &tolerated) or_return

	if opts.dups == .Refuse {
		if dup_at, has_dup := find_duplicate_column(&info.schema); has_dup {
			return {}, fault_at(dup_at, .Duplicate_Column)
		}
	}

	col_offs := compute_col_offsets(&info.schema, allocator) or_return
	defer delete(col_offs, allocator)

	// Parallel RecordBatch decoding for flat tables with >= 2 batches when a `tape.Runner` is supplied.
	if !info.schema.has_nested && opts.runner != nil && opts.runner.threads > 0 && len(info.batches) >= 2 && opts.budget.steps == 0 {
		return build_flat_parallel(src, f, &info, col_offs, opts, tolerated, allocator)
	}

	steps := u64(0)
	backing, owns_src, bdata, name_spans := prepare_batches(src, &info, col_offs, nil, 0, len(info.batches), opts.budget, allocator, nil, check_utf8 = !lax_utf8, lax_utf8 = lax_utf8, dups = opts.dups, steps = &steps) or_return
	defer {
		for bd in bdata {
			delete(bd.bufs, allocator)
		}
		delete(bdata, allocator)
		delete(name_spans, allocator)
		if err != nil && owns_src && raw_data(backing) != nil {
			free(raw_data(backing), allocator)
		}
	}

	max_nodes := u64(opts.budget.nodes) if opts.budget.nodes != 0 else u64(tape.NO_NODE) - 1

	// Flat scalar table fast path: build compact `Tabular_Ext` (no per-row `.Key` nodes, single allocation).
	if !info.schema.has_nested {
		ncols := len(info.schema.fields)
		if info.num_rows > i64(max(int)) || info.num_rows > max(i64) / i64(1 + ncols) - 1 {
			return {}, tape.Exceeded{at = 0, kind = .Nodes}
		}
		nrows := int(info.num_rows)
		total_nodes_u64 := 1 + u64(nrows) * u64(1 + ncols)
		if total_nodes_u64 > max_nodes || total_nodes_u64 > u64(max(int)) / size_of(tape.Node) {
			return {}, tape.Exceeded{at = 0, kind = .Nodes}
		}
		total_nodes := int(total_nodes_u64)
		if opts.budget.memory > 0 && total_nodes_u64 * size_of(tape.Node) > opts.budget.memory {
			return {}, tape.Exceeded{at = 0, kind = .Memory}
		}
		nodes_raw, nerr := tape.alloc_exact(total_nodes * size_of(tape.Node), align_of(tape.Node), allocator)
		if nerr != nil {
			return {}, nerr
		}
		nodes := ([^]tape.Node)(raw_data(nodes_raw))[:total_nodes]
		defer if err != nil {
			free(raw_data(nodes), allocator)
		}

		root_sp := u16(min(nrows, int(tape.MAX_CHILDREN)))
		nodes[0] = {n = u32(total_nodes), kind = .Array, role = .Value, spelling = root_sp}

		counts: []tape.Child_Count
		need_counts := (1 if nrows >= int(tape.MAX_CHILDREN) else 0) + (nrows if ncols >= int(tape.MAX_CHILDREN) else 0)
		if need_counts > 0 {
			craw, cerr := tape.alloc_exact(need_counts * size_of(tape.Child_Count), align_of(tape.Child_Count), allocator)
			if cerr != nil {
				return {}, cerr
			}
			counts = ([^]tape.Child_Count)(raw_data(craw))[:need_counts]
			ci_w := 0
			if nrows >= int(tape.MAX_CHILDREN) {
				counts[ci_w] = {node = tape.ROOT, count = u32(nrows)}
				ci_w += 1
			}
			if ncols >= int(tape.MAX_CHILDREN) {
				for ri in 0 ..< nrows {
					counts[ci_w] = {node = tape.Node_Index(1 + ri * (1 + ncols)), count = u32(ncols)}
					ci_w += 1
				}
			}
		}
		defer if err != nil && raw_data(counts) != nil {
			free(raw_data(counts), allocator)
		}

		row_sp := u16(min(ncols, int(tape.MAX_CHILDREN)))
		w := 1
		#no_bounds_check for &bd in bdata {
			for r in 0 ..< int(bd.length) {
				if opts.budget.steps > 0 {
					steps += 1
					if steps > opts.budget.steps {
						return {}, tape.Exceeded{at = 0, kind = .Steps}
					}
				}
				nodes[w] = {n = u32(1 + ncols), kind = .Object, role = .Value, spelling = row_sp}
				w += 1
				for &fld, ci in info.schema.fields {
					n, tol, serr := scalar_node_for_cell(backing, &fld, &bd, col_offs[ci].node_lo, col_offs[ci].buf_lo, r, lax_utf8)
					if serr != nil {
						return {}, serr
					}
					tolerated ||= tol
					nodes[w] = n
					w += 1
				}
			}
		}

		ext, eerr := make_tabular_ext(backing, &info.schema, col_offs, name_spans, opts.dups, nrows, allocator)
		if eerr != nil {
			return {}, eerr
		}
		flags: tape.Doc_Flags
		if owns_src { flags += {.Owns_Src} }
		if tolerated { flags += {.Tolerated} }
		doc = {
			src        = backing,
			nodes      = nodes,
			format     = f,
			ext        = ext,
			flags      = flags,
			counts     = counts,
			root_close = u64(len(backing)) if owns_src else u64(len(src)),
			allocator  = allocator,
		}
		return doc, nil
	}

	// Nested table path (`List` / `Large_List` / `Fixed_Size_List` / `Struct` / `Map`):
	// standard `.Object` + `.Key` nodes (since `Tabular_Ext` only supports flat 1-node cells).
	ncols := len(info.schema.fields)
	if info.num_rows > i64(max(int)) || u64(info.num_rows) > max_nodes {
		return {}, tape.Exceeded{at = 0, kind = .Nodes}
	}
	nrows := int(info.num_rows)
	per_row := u64(1) + 2 * u64(ncols)
	est_cap := u64(1 << 20)
	if opts.budget.memory > 0 {
		est_cap = min(est_cap, max(opts.budget.memory / size_of(tape.Node), u64(16)))
	}
	est_u64 := min(max_nodes, est_cap)
	if per_row > 0 && u64(nrows) <= (est_u64 - 1) / per_row {
		est_u64 = 1 + u64(nrows) * per_row
	}
	nodes_dyn, derr := make([dynamic]tape.Node, 0, int(est_u64), allocator)
	if derr != nil {
		return {}, derr
	}
	defer delete(nodes_dyn)
	counts_dyn := make([dynamic]tape.Child_Count, allocator)
	defer delete(counts_dyn)

	root_sp := u16(min(nrows, int(tape.MAX_CHILDREN)))
	if _, aerr := append(&nodes_dyn, tape.Node{kind = .Array, role = .Value, spelling = root_sp}); aerr != nil { return {}, aerr }
	if nrows >= int(tape.MAX_CHILDREN) {
		if _, aerr := append(&counts_dyn, tape.Child_Count{node = tape.ROOT, count = u32(nrows)}); aerr != nil { return {}, aerr }
	}
	row_sp := u16(min(ncols, int(tape.MAX_CHILDREN)))
	for &bd in bdata {
		for r in 0 ..< int(bd.length) {
			row_idx := len(nodes_dyn)
			if u64(row_idx) >= max_nodes {
				return {}, tape.Exceeded{at = 0, kind = .Nodes}
			}
			if _, aerr := append(&nodes_dyn, tape.Node{kind = .Object, role = .Value, spelling = row_sp}); aerr != nil { return {}, aerr }
			if ncols >= int(tape.MAX_CHILDREN) {
				if _, aerr := append(&counts_dyn, tape.Child_Count{node = tape.Node_Index(row_idx), count = u32(ncols)}); aerr != nil { return {}, aerr }
			}
			for &fld, ci in info.schema.fields {
				klo, kn := field_name_span(&fld, name_spans, col_offs[ci].node_lo)
				if _, aerr := append(&nodes_dyn, tape.Node{lo = klo, n = kn, kind = .String, role = .Key, spelling = field_key_spelling(&fld)}); aerr != nil { return {}, aerr }
				emit_value_nodes(&nodes_dyn, &counts_dyn, backing, name_spans, &fld, &bd, col_offs[ci].node_lo, col_offs[ci].buf_lo, r, lax_utf8, &tolerated, max_nodes, 2, max_depth, &steps, opts.budget.steps) or_return
			}
			nodes_dyn[row_idx].n = u32(len(nodes_dyn) - row_idx)
		}
	}
	nodes_dyn[0].n = u32(len(nodes_dyn))
	if opts.budget.memory > 0 && u64(len(nodes_dyn)) * size_of(tape.Node) > opts.budget.memory {
		return {}, tape.Exceeded{at = 0, kind = .Memory}
	}

	nodes_raw, nerr := tape.alloc_exact(len(nodes_dyn) * size_of(tape.Node), align_of(tape.Node), allocator)
	if nerr != nil {
		return {}, nerr
	}
	out_nodes := ([^]tape.Node)(raw_data(nodes_raw))[:len(nodes_dyn)]
	copy(out_nodes, nodes_dyn[:])

	out_counts: []tape.Child_Count
	if len(counts_dyn) > 0 {
		craw, cerr := tape.alloc_exact(len(counts_dyn) * size_of(tape.Child_Count), align_of(tape.Child_Count), allocator)
		if cerr != nil {
			free(raw_data(out_nodes), allocator)
			return {}, cerr
		}
		out_counts = ([^]tape.Child_Count)(raw_data(craw))[:len(counts_dyn)]
		copy(out_counts, counts_dyn[:])
	}

	flags: tape.Doc_Flags
	if owns_src { flags += {.Owns_Src} }
	if tolerated { flags += {.Tolerated} }
	doc = {
		src        = backing,
		nodes      = out_nodes,
		format     = f,
		flags      = flags,
		counts     = out_counts,
		root_close = u64(len(backing)) if owns_src else u64(len(src)),
		allocator  = allocator,
	}
	if derr := build.builder_dups(&doc, opts.dups, nil); derr != nil {
		// `builder_dups` destroys `doc` on error (including `backing` when `.Owns_Src`), so clear `owns_src`.
		owns_src = false
		return {}, derr
	}
	return doc, nil
}

// Multi-threaded RecordBatch build for flat tables using `opts.runner` (`tape.fan_each`).
// Each worker independently decompresses & decodes its RecordBatch into disjoint `nodes` ranges
// and per-batch slabs (merged deterministically), guaranteeing exact parity with serial `build`.
@(private, require_results)
build_flat_parallel :: proc(
	src: []u8,
	f: ^tape.Format,
	info: ^File_Info,
	col_offs: []Col_Offsets,
	opts: Options,
	schema_tolerated: bool,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	ncols := len(info.schema.fields)
	if info.num_rows > i64(max(int)) || info.num_rows > max(i64) / i64(1 + ncols) - 1 {
		return {}, tape.Exceeded{at = 0, kind = .Nodes}
	}
	nrows := int(info.num_rows)
	total_nodes_u64 := 1 + u64(nrows) * u64(1 + ncols)
	max_nodes := u64(opts.budget.nodes) if opts.budget.nodes != 0 else u64(tape.NO_NODE) - 1
	if total_nodes_u64 > max_nodes || total_nodes_u64 > u64(max(int)) / size_of(tape.Node) {
		return {}, tape.Exceeded{at = 0, kind = .Nodes}
	}
	total_nodes := int(total_nodes_u64)
	if opts.budget.memory > 0 && total_nodes_u64 * size_of(tape.Node) > opts.budget.memory {
		return {}, tape.Exceeded{at = 0, kind = .Memory}
	}

	need_slab := info.schema.has_formatted
	if !need_slab {
		for &rb in info.batches {
			if rb.compression != .None {
				need_slab = true
				break
			}
		}
	}

	nb := len(info.batches)
	row_starts, rserr := make([]int, nb, allocator)
	if rserr != nil {
		return {}, rserr
	}
	defer delete(row_starts, allocator)
	acc := 0
	for &rb, bi in info.batches {
		row_starts[bi] = acc
		acc += int(rb.length)
	}

	nodes_raw, nerr := tape.alloc_exact(total_nodes * size_of(tape.Node), align_of(tape.Node), allocator)
	if nerr != nil {
		return {}, nerr
	}
	nodes := ([^]tape.Node)(raw_data(nodes_raw))[:total_nodes]
	defer if err != nil {
		free(raw_data(nodes), allocator)
	}
	root_sp := u16(min(nrows, int(tape.MAX_CHILDREN)))
	nodes[0] = {n = u32(total_nodes), kind = .Array, role = .Value, spelling = root_sp}

	Batch_Result :: struct {
		slab:      []u8, // non-nil only when `need_slab`
		tolerated: bool,
		err:       tape.Error,
	}
	results, res_err := make([]Batch_Result, nb, allocator)
	if res_err != nil {
		return {}, res_err
	}
	defer {
		for &br in results {
			if raw_data(br.slab) != nil {
				free(raw_data(br.slab), allocator)
			}
		}
		delete(results, allocator)
	}

	Par_Ctx :: struct {
		src:        []u8,
		info:       ^File_Info,
		col_offs:   []Col_Offsets,
		row_starts: []int,
		nodes:      []tape.Node,
		results:    []Batch_Result,
		budget:     tape.Budget,
		dups:       tape.Duplicates,
		lax_utf8:   bool,
		need_slab:  bool,
		allocator:  runtime.Allocator,
	}
	locked: hook.Locked_Allocator
	hook.locked_allocator_init(&locked, allocator)
	w_alloc := hook.locked_allocator(&locked)

	pctx := Par_Ctx{
		src        = src,
		info       = info,
		col_offs   = col_offs,
		row_starts = row_starts,
		nodes      = nodes,
		results    = results,
		budget     = opts.budget,
		dups       = opts.dups,
		lax_utf8   = .Invalid_Utf8 in opts.tolerate,
		need_slab  = need_slab,
		allocator  = w_alloc,
	}

	worker :: proc(raw_ctx: rawptr, idx: int) {
		c := (^Par_Ctx)(raw_ctx)
		res := &c.results[idx]
		rb := &c.info.batches[idx]
		ncols := len(c.info.schema.fields)
		max_decomp := effective_decomp_limit(c.budget)

		bufs, berr := make([]Buf_Span, len(rb.buffers), c.allocator)
		if berr != nil {
			res.err = berr
			return
		}
		defer delete(bufs, c.allocator)

		slab: [dynamic]u8
		slab.allocator = c.allocator
		defer delete(slab)

		tmp := make([dynamic]u8, c.allocator)
		defer delete(tmp)
		zdec: zstd.Decoder
		defer zstd.decoder_destroy(&zdec)

		bd := Batch_Data{
			length       = rb.length,
			body_offset  = rb.body_offset,
			compression  = rb.compression,
			utf8_checked = !c.lax_utf8,
			nodes        = rb.nodes,
			raw_bufs     = rb.buffers,
			bufs         = bufs,
		}
		for &fld, ci in c.info.schema.fields {
			co := c.col_offs[ci]
			for k in co.buf_lo ..< co.buf_lo + co.buf_n {
				bdesc := rb.buffers[k]
				if bdesc.length == 0 { continue }
				if !c.need_slab {
					bufs[k] = {lo = rb.body_offset + u64(bdesc.offset), n = u64(bdesc.length)}
				} else {
					raw, lerr := load_buffer_raw(c.src, rb, k, &tmp, max_decomp, c.allocator, &zdec)
					if lerr != nil {
						res.err = lerr
						return
					}
					if c.budget.memory > 0 && u64(len(slab)) + u64(len(raw)) > c.budget.memory {
						res.err = tape.Exceeded{at = rb.body_offset, kind = .Memory}
						return
					}
					lo := u64(len(slab))
					if len(raw) > 0 {
						if _, aerr := append(&slab, ..raw); aerr != nil {
							res.err = aerr
							return
						}
					}
					bufs[k] = {lo = lo, n = u64(len(raw))}
				}
			}
			pre_backing := slab[:] if c.need_slab else c.src
			if verr := validate_prepared_field(pre_backing, &fld, &bd, co.node_lo, co.buf_lo, check_utf8 = !c.lax_utf8, lax_utf8 = c.lax_utf8, dups = c.dups, budget = c.budget, allocator = c.allocator); verr != nil {
				res.err = verr
				return
			}
			if c.need_slab && field_needs_format(&fld) {
				if ferr := format_field_into_slab(&slab, &fld, &bd, co.node_lo, co.buf_lo, c.budget); ferr != nil {
					res.err = ferr
					return
				}
			}
		}

		backing := slab[:] if c.need_slab else c.src
		row_sp := u16(min(ncols, int(tape.MAX_CHILDREN)))
		w := 1 + c.row_starts[idx] * (1 + ncols)
		tol_any := false
		#no_bounds_check for r in 0 ..< int(rb.length) {
			c.nodes[w] = {n = u32(1 + ncols), kind = .Object, role = .Value, spelling = row_sp}
			w += 1
			for &fld, ci in c.info.schema.fields {
				n, tol, serr := scalar_node_for_cell(backing, &fld, &bd, c.col_offs[ci].node_lo, c.col_offs[ci].buf_lo, r, c.lax_utf8)
				if serr != nil {
					res.err = serr
					return
				}
				tol_any ||= tol
				c.nodes[w] = n
				w += 1
			}
		}
		res.tolerated = tol_any

		if c.need_slab && len(slab) > 0 {
			exact, eerr := tape.alloc_exact(len(slab), 8, c.allocator)
			if eerr != nil {
				res.err = eerr
				return
			}
			copy(exact, slab[:])
			res.slab = exact[:len(slab)]
		}
	}

	tape.fan_each(opts.runner, nb, worker, &pctx)

	// Deterministic error check: first batch in document order wins.
	tolerated := schema_tolerated
	for &br in results {
		if br.err != nil {
			return {}, br.err
		}
		tolerated ||= br.tolerated
	}

	// Merge slabs (if needed) in batch order and relocate per-batch `Node.lo` offsets.
	backing: []u8
	merged_raw: rawptr
	defer if err != nil && merged_raw != nil {
		free(merged_raw, allocator)
	}
	name_spans: []Buf_Span
	defer delete(name_spans, allocator)
	if need_slab {
		total_slab := u64(0)
		for &fld in info.schema.fields {
			total_slab += u64(len(fld.name))
		}
		for &br in results {
			total_slab += u64(len(br.slab))
		}
		if opts.budget.memory > 0 && total_slab + u64(total_nodes) * size_of(tape.Node) > opts.budget.memory {
			return {}, tape.Exceeded{at = 0, kind = .Memory}
		}
		if total_slab > u64(max(int)) {
			return {}, tape.Exceeded{at = 0, kind = .Memory}
		}
		ns, nserr := make([]Buf_Span, ncols, allocator)
		if nserr != nil {
			return {}, nserr
		}
		name_spans = ns
		merged, merr := tape.alloc_exact(max(int(total_slab), 1), 8, allocator)
		if merr != nil {
			return {}, merr
		}
		merged_raw = raw_data(merged)
		off := u64(0)
		for &fld, ci in info.schema.fields {
			copy(merged[off:], fld.name)
			name_spans[ci] = {lo = off, n = u64(len(fld.name))}
			off += u64(len(fld.name))
		}
		for &br, bi in results {
			base := off
			if len(br.slab) > 0 {
				copy(merged[off:], br.slab)
				off += u64(len(br.slab))
			}
			// Relocate `lo` for every non-null cell in batch `bi`.
			lo_node := 1 + row_starts[bi] * (1 + ncols)
			hi_node := lo_node + int(info.batches[bi].length) * (1 + ncols)
			#no_bounds_check for k := lo_node; k < hi_node; k += 1 {
				if nodes[k].kind != .Object && nodes[k].kind != .Null {
					nodes[k].lo += base
				}
			}
		}
		backing = merged[:int(total_slab)]
	} else {
		backing = src
	}

	counts: []tape.Child_Count
	need_counts := (1 if nrows >= int(tape.MAX_CHILDREN) else 0) + (nrows if ncols >= int(tape.MAX_CHILDREN) else 0)
	if need_counts > 0 {
		craw, cerr := tape.alloc_exact(need_counts * size_of(tape.Child_Count), align_of(tape.Child_Count), allocator)
		if cerr != nil {
			return {}, cerr
		}
		counts = ([^]tape.Child_Count)(raw_data(craw))[:need_counts]
		ci_w := 0
		if nrows >= int(tape.MAX_CHILDREN) {
			counts[ci_w] = {node = tape.ROOT, count = u32(nrows)}
			ci_w += 1
		}
		if ncols >= int(tape.MAX_CHILDREN) {
			for ri in 0 ..< nrows {
				counts[ci_w] = {node = tape.Node_Index(1 + ri * (1 + ncols)), count = u32(ncols)}
				ci_w += 1
			}
		}
	}
	defer if err != nil && raw_data(counts) != nil {
		free(raw_data(counts), allocator)
	}

	ext, eerr := make_tabular_ext(backing, &info.schema, col_offs, name_spans, opts.dups, nrows, allocator)
	if eerr != nil {
		return {}, eerr
	}
	flags: tape.Doc_Flags
	if need_slab { flags += {.Owns_Src} }
	if tolerated { flags += {.Tolerated} }
	doc = {
		src        = backing,
		nodes      = nodes,
		format     = f,
		ext        = ext,
		flags      = flags,
		counts     = counts,
		root_close = u64(len(backing)) if need_slab else u64(len(src)),
		allocator  = allocator,
	}
	return doc, nil
}

// ============================================================================
// O(1) Random-Access `find` -> zero-copy `tape.Span_Answer`
// ============================================================================

@(require_results)
find :: proc(
	src: []u8,
	path: []tape.Step,
	spec := Spec.File,
	read := tape.Read_Options{},
	opts := Options{},
	allocator := context.allocator,
) -> (ans: tape.Span_Answer, err: tape.Error) {
	_ = read
	if spec > max(Spec) {
		return {}, tape.Bad_Option{"spec"}
	}
	f := &FORMATS[spec]
	if e := tape.options_refused(f, opts); e != nil {
		return {}, e
	}
	if !tape.path_dups(f, opts) {
		return {}, tape.Bad_Option{"dups"}
	}
	if opts.pieces != nil {
		return {}, tape.Bad_Option{"pieces"}
	}

	info := parse_metadata(src, spec, allocator, tape.read_depth(opts), opts.budget) or_return
	defer destroy_file_info(&info)

	check_fields_utf8(info.schema.fields, .Invalid_Utf8 in opts.tolerate, nil) or_return
	if opts.dups == .Refuse {
		if dup_at, has_dup := find_duplicate_column(&info.schema); has_dup {
			return {}, fault_at(dup_at, .Duplicate_Column)
		}
	}

	if len(path) == 0 {
		return {lo = 0, hi = u64(len(src)), kind = .Array, outcome = .Found}, nil
	}

	row_idx: i64
	#partial switch s0 in path[0] {
	case tape.Index:
		resolved, ok := tape.index_in(i64(s0), u64(info.num_rows))
		if !ok {
			return {outcome = .Missing}, nil
		}
		row_idx = i64(resolved)
	case tape.All:
		if info.num_rows == 0 {
			return {outcome = .Missing}, nil
		}
		row_idx = 0
	case tape.Slice:
		lo := i64(s0.lo)
		if lo < 0 { lo = max(info.num_rows + lo, 0) }
		hi := info.num_rows
		if h, ok := s0.hi.?; ok {
			hi = i64(h)
			if hi < 0 { hi = max(info.num_rows + hi, 0) }
		}
		if lo >= min(hi, info.num_rows) {
			return {outcome = .Missing}, nil
		}
		row_idx = lo
	case tape.Name:
		return {kind = .Array, outcome = .Wrong_Kind}, nil
	case:
		return {}, tape.Bad_Option{"path"}
	}

	target_bi := -1
	local_row := 0
	acc := i64(0)
	for &rb, bi in info.batches {
		if row_idx < acc + rb.length {
			if row_idx - acc > i64(max(int)) {
				return {}, tape.Exceeded{at = rb.body_offset, kind = .Nodes}
			}
			target_bi = bi
			local_row = int(row_idx - acc)
			break
		}
		acc += rb.length
	}
	if target_bi < 0 {
		return {outcome = .Missing}, nil
	}
	rb := &info.batches[target_bi]
	if len(path) == 1 {
		return {lo = rb.body_offset, hi = rb.body_offset + rb.body_length, kind = .Object, outcome = .Found}, nil
	}
	if rb.compression != .None {
		return {}, fault_at(rb.body_offset, .Unsupported_Compression)
	}

	col_name, is_name := path[1].(tape.Name)
	if !is_name {
		return {kind = .Object, outcome = .Wrong_Kind}, nil
	}
	dups := tape.read_dups(f, opts.dups)
	col_idx := -1
	for &fld, ci in info.schema.fields {
		if field_name_equals(&fld, string(col_name)) {
			col_idx = ci
			if dups == .First {
				break
			}
		}
	}
	if col_idx < 0 {
		return {outcome = .Missing}, nil
	}

	col_offs := compute_col_offsets(&info.schema, allocator) or_return
	defer delete(col_offs, allocator)

	bufs, berr := make([]Buf_Span, len(rb.buffers), allocator)
	if berr != nil {
		return {}, berr
	}
	defer delete(bufs, allocator)
	co := col_offs[col_idx]
	for k in co.buf_lo ..< co.buf_lo + co.buf_n {
		bdesc := rb.buffers[k]
		if bdesc.length > 0 {
			bufs[k] = {lo = rb.body_offset + u64(bdesc.offset), n = u64(bdesc.length)}
		}
	}
	bd := Batch_Data{
		length      = rb.length,
		body_offset = rb.body_offset,
		compression = rb.compression,
		nodes       = rb.nodes,
		raw_bufs    = rb.buffers,
		bufs        = bufs,
	}
	validate_prepared_field(src, &info.schema.fields[col_idx], &bd, co.node_lo, co.buf_lo, check_utf8 = !(.Invalid_Utf8 in opts.tolerate), lax_utf8 = .Invalid_Utf8 in opts.tolerate, dups = opts.dups, budget = opts.budget, allocator = allocator) or_return

	return find_in_field(src, &info.schema.fields[col_idx], &bd, co.node_lo, co.buf_lo, local_row, path[2:], dups, .Invalid_Utf8 in opts.tolerate)
}

@(private, require_results)
field_name_equals :: proc "contextless" (fld: ^Field, name: string) -> bool {
	if !fld.name_invalid_utf8 {
		return fld.name == name
	}
	t := tape.Token{lo = 0, n = u32(len(fld.name)), kind = .String, spelling = field_key_spelling(fld)}
	o := tape.Token{lo = 0, n = u32(len(name)), kind = .String}
	return same_text(transmute([]u8)fld.name, t, transmute([]u8)name, o)
}

@(private, require_results)
find_in_field :: proc "contextless" (
	src: []u8,
	fld: ^Field,
	bd: ^Batch_Data,
	node_lo, buf_lo: int,
	row: int,
	rest: []tape.Step,
	dups: tape.Duplicates,
	lax_utf8: bool,
) -> (tape.Span_Answer, tape.Error) {
	if row < 0 {
		return {}, fault_at(0, .Bad_Batch)
	}
	if len(rest) == 0 {
		#partial switch fld.kind {
		case .List, .Large_List, .Fixed_Size_List:
			if !bit_is_valid(src, bd.bufs[buf_lo], row) {
				return {kind = .Null, outcome = .Found}, nil
			}
			return {kind = .Array, outcome = .Found}, nil
		case .Struct:
			if !bit_is_valid(src, bd.bufs[buf_lo], row) {
				return {kind = .Null, outcome = .Found}, nil
			}
			return {kind = .Object, outcome = .Found}, nil
		case .Map:
			if !bit_is_valid(src, bd.bufs[buf_lo], row) {
				return {kind = .Null, outcome = .Found}, nil
			}
			is_str_map := len(fld.children) == 1 && fld.children[0].kind == .Struct && len(fld.children[0].children) == 2 &&
				(fld.children[0].children[0].kind == .Utf8 || fld.children[0].children[0].kind == .Large_Utf8)
			return {kind = .Object if is_str_map else .Array, outcome = .Found}, nil
		case .Date, .Time, .Timestamp, .Decimal:
			// Formatted logical types require slab conversion and have no direct in-place span.
			return {}, fault_at(0, .Unsupported_Type)
		case:
			n, tol, serr := scalar_node_for_cell(src, fld, bd, node_lo, buf_lo, row, lax_utf8)
			if serr != nil {
				return {}, serr
			}
			return {
				lo        = n.lo,
				hi        = n.lo + u64(n.n),
				kind      = n.kind,
				outcome   = .Found,
				spelling  = n.spelling,
				tolerated = tol,
			}, nil
		}
	}

	#partial switch fld.kind {
	case .List:
		if !bit_is_valid(src, bd.bufs[buf_lo], row) {
			return {kind = .Null, outcome = .Missing}, nil
		}
		ospan := bd.bufs[buf_lo + 1]
		if ospan.n < 8 || u64(row) > (ospan.n - 8) / 4 {
			return {}, fault_at(ospan.lo, .Bad_Offsets)
		}
		lo := i32(intrinsics.unaligned_load((^i32le)(raw_data(src)[ospan.lo + u64(row) * 4:])))
		hi := i32(intrinsics.unaligned_load((^i32le)(raw_data(src)[ospan.lo + (u64(row) + 1) * 4:])))
		if lo < 0 || hi < lo || len(fld.children) != 1 || i64(hi) > bd.nodes[node_lo + 1].length {
			return {}, fault_at(ospan.lo, .Bad_Offsets)
		}
		idx_step, is_idx := rest[0].(tape.Index)
		if !is_idx {
			return {kind = .Array, outcome = .Wrong_Kind}, nil
		}
		pos, ok := tape.index_in(i64(idx_step), u64(hi - lo))
		if !ok {
			return {outcome = .Missing}, nil
		}
		return find_in_field(src, &fld.children[0], bd, node_lo + 1, buf_lo + 2, int(i64(lo) + i64(pos)), rest[1:], dups, lax_utf8)
	case .Large_List:
		if !bit_is_valid(src, bd.bufs[buf_lo], row) {
			return {kind = .Null, outcome = .Missing}, nil
		}
		ospan := bd.bufs[buf_lo + 1]
		if ospan.n < 16 || u64(row) > (ospan.n - 16) / 8 {
			return {}, fault_at(ospan.lo, .Bad_Offsets)
		}
		lo := i64(intrinsics.unaligned_load((^i64le)(raw_data(src)[ospan.lo + u64(row) * 8:])))
		hi := i64(intrinsics.unaligned_load((^i64le)(raw_data(src)[ospan.lo + (u64(row) + 1) * 8:])))
		if lo < 0 || hi < lo || len(fld.children) != 1 || hi > bd.nodes[node_lo + 1].length || hi > i64(max(int)) {
			return {}, fault_at(ospan.lo, .Bad_Offsets)
		}
		idx_step, is_idx := rest[0].(tape.Index)
		if !is_idx {
			return {kind = .Array, outcome = .Wrong_Kind}, nil
		}
		pos, ok := tape.index_in(i64(idx_step), u64(hi - lo))
		if !ok {
			return {outcome = .Missing}, nil
		}
		return find_in_field(src, &fld.children[0], bd, node_lo + 1, buf_lo + 2, int(lo + i64(pos)), rest[1:], dups, lax_utf8)
	case .Fixed_Size_List:
		if !bit_is_valid(src, bd.bufs[buf_lo], row) {
			return {kind = .Null, outcome = .Missing}, nil
		}
		lsz := i64(fld.bit_width)
		if lsz < 0 || len(fld.children) != 1 || (lsz > 0 && (i64(row) >= max(i64) / lsz || (i64(row) + 1) * lsz > bd.nodes[node_lo + 1].length || (i64(row) + 1) * lsz > i64(max(int)))) {
			return {}, fault_at(0, .Bad_Batch)
		}
		idx_step, is_idx := rest[0].(tape.Index)
		if !is_idx {
			return {kind = .Array, outcome = .Wrong_Kind}, nil
		}
		pos, ok := tape.index_in(i64(idx_step), u64(lsz))
		if !ok {
			return {outcome = .Missing}, nil
		}
		return find_in_field(src, &fld.children[0], bd, node_lo + 1, buf_lo + 1, int(i64(row) * lsz + i64(pos)), rest[1:], dups, lax_utf8)
	case .Map:
		if !bit_is_valid(src, bd.bufs[buf_lo], row) {
			return {kind = .Null, outcome = .Missing}, nil
		}
		ospan := bd.bufs[buf_lo + 1]
		if ospan.n < 8 || u64(row) > (ospan.n - 8) / 4 {
			return {}, fault_at(ospan.lo, .Bad_Offsets)
		}
		lo := i32(intrinsics.unaligned_load((^i32le)(raw_data(src)[ospan.lo + u64(row) * 4:])))
		hi := i32(intrinsics.unaligned_load((^i32le)(raw_data(src)[ospan.lo + (u64(row) + 1) * 4:])))
		if lo < 0 || hi < lo || len(fld.children) != 1 || i64(hi) > bd.nodes[node_lo + 1].length {
			return {}, fault_at(ospan.lo, .Bad_Offsets)
		}
		entries := &fld.children[0]
		if entries.kind == .Struct && len(entries.children) == 2 &&
		   (entries.children[0].kind == .Utf8 || entries.children[0].kind == .Large_Utf8) {
			name_step, is_name := rest[0].(tape.Name)
			if !is_name {
				return {kind = .Object, outcome = .Wrong_Kind}, nil
			}
			key_fld := &entries.children[0]
			val_fld := &entries.children[1]
			k_ni := node_lo + 2
			k_bi := buf_lo + 3
			kn, kb := field_layout_counts(key_fld)
			v_ni := k_ni + kn
			v_bi := k_bi + kb
			found_ei := -1
			q_tok := tape.Token{lo = 0, n = u32(len(string(name_step))), kind = .String}
			for ei := int(lo); ei < int(hi); ei += 1 {
				kn_node, _, kerr := scalar_node_for_cell(src, key_fld, bd, k_ni, k_bi, ei, lax_utf8)
				if kerr != nil {
					return {}, kerr
				}
				if kn_node.kind == .String && same_text(src, kn_node, transmute([]u8)string(name_step), q_tok) {
					found_ei = ei
					if dups == .First {
						break
					}
				}
			}
			if found_ei < 0 {
				return {outcome = .Missing}, nil
			}
			return find_in_field(src, val_fld, bd, v_ni, v_bi, found_ei, rest[1:], dups, lax_utf8)
		}
		idx_step, is_idx := rest[0].(tape.Index)
		if !is_idx {
			return {kind = .Array, outcome = .Wrong_Kind}, nil
		}
		pos, ok := tape.index_in(i64(idx_step), u64(hi - lo))
		if !ok {
			return {outcome = .Missing}, nil
		}
		return find_in_field(src, entries, bd, node_lo + 1, buf_lo + 2, int(i64(lo) + i64(pos)), rest[1:], dups, lax_utf8)
	case .Struct:
		if !bit_is_valid(src, bd.bufs[buf_lo], row) {
			return {kind = .Null, outcome = .Missing}, nil
		}
		name_step, is_name := rest[0].(tape.Name)
		if !is_name {
			return {kind = .Object, outcome = .Wrong_Kind}, nil
		}
		c_ni := node_lo + 1
		c_bi := buf_lo + 1
		found_idx := -1
		found_ni, found_bi := 0, 0
		for &cf, ci in fld.children {
			if field_name_equals(&cf, string(name_step)) {
				found_idx = ci
				found_ni = c_ni
				found_bi = c_bi
				if dups == .First {
					break
				}
			}
			cn, cb := field_layout_counts(&cf)
			c_ni += cn
			c_bi += cb
		}
		if found_idx < 0 {
			return {outcome = .Missing}, nil
		}
		return find_in_field(src, &fld.children[found_idx], bd, found_ni, found_bi, row, rest[1:], dups, lax_utf8)
	case .Null:
		return {kind = .Null, outcome = .Missing}, nil
	case .Date, .Time, .Timestamp, .Decimal:
		if !bit_is_valid(src, bd.bufs[buf_lo], row) {
			return {kind = .Null, outcome = .Missing}, nil
		}
		return {kind = .Number if fld.kind == .Decimal else .String, outcome = .Wrong_Kind}, nil
	case:
		n, _, serr := scalar_node_for_cell(src, fld, bd, node_lo, buf_lo, row, lax_utf8)
		if serr != nil {
			return {}, serr
		}
		if n.kind == .Null {
			return {kind = .Null, outcome = .Missing}, nil
		}
		return {kind = n.kind, outcome = .Wrong_Kind}, nil
	}
}
