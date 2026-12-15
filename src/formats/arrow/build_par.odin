package arrow

import "base:runtime"
import "stury:lib/base/zstd"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Multi-threaded RecordBatch build for flat tables via `opts.runner` (`tape.fan_each`).
// Workers decode disjoint `nodes` ranges and per-batch slabs, then merge slabs in document order.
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
	need_counts := (1 if nrows >= int(tape.MAX_CHILDREN) else 0) + (nrows if ncols >= int(tape.MAX_CHILDREN) else 0)
	if total_nodes_u64 * size_of(tape.Node) + u64(need_counts) * size_of(tape.Child_Count) > effective_decomp_limit(opts.budget) {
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
	row_starts, rserr := alloc_slice(int, nb, allocator)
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
	results, res_err := alloc_slice(Batch_Result, nb, allocator)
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

		bufs, berr := alloc_slice(Buf_Span, len(rb.buffers), c.allocator)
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
		row_stride := 1 + ncols
		w := 1 + c.row_starts[idx] * row_stride
		tol_any := false
		blen := int(rb.length)
		#no_bounds_check for r_base := 0; r_base < blen; r_base += FLAT_CHUNK_ROWS {
			r_end := min(r_base + FLAT_CHUNK_ROWS, blen)
			chunk_n := r_end - r_base
			p := raw_data(c.nodes)[w:]
			for _ in 0 ..< chunk_n {
				p[0] = {n = u32(row_stride), kind = .Object, role = .Value, spelling = row_sp}
				p = p[row_stride:]
			}
			for &fld, ci in c.info.schema.fields {
				tol, serr := fill_flat_column(backing, &fld, &bd, c.col_offs[ci].node_lo, c.col_offs[ci].buf_lo, r_base, r_end, raw_data(c.nodes)[w + 1 + ci:], row_stride, c.lax_utf8)
				if serr != nil {
					res.err = serr
					return
				}
				tol_any ||= tol
			}
			w += chunk_n * row_stride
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
		if opts.budget.memory > 0 && total_slab + u64(total_nodes) * size_of(tape.Node) + u64(need_counts) * size_of(tape.Child_Count) > opts.budget.memory {
			return {}, tape.Exceeded{at = 0, kind = .Memory}
		}
		if total_slab > u64(max(int)) {
			return {}, tape.Exceeded{at = 0, kind = .Memory}
		}
		ns, nserr := alloc_slice(Buf_Span, ncols, allocator)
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
		// Flat schema invariant: `col_offs[ci].node_lo == ci`.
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

	ext, eerr := make_tabular_ext(backing, &info.schema, col_offs, name_spans, opts.dups, nrows, allocator, opts.seed)
	if eerr != nil {
		return {}, eerr
	}
	flags: tape.Doc_Flags
	present: tape.Facts
	if need_slab { flags += {.Owns_Src} }
	if tolerated { flags += {.Tolerated} }
	if schema_fields_have_dates(info.schema.fields) {
		flags += {.Dates}
		present += {.Tag}
	}
	doc = {
		src        = backing,
		nodes      = nodes,
		format     = f,
		ext        = ext,
		flags      = flags,
		present    = present,
		counts     = counts,
		root_close = u64(len(backing)) if need_slab else u64(len(src)),
		allocator  = allocator,
	}
	return doc, nil
}
