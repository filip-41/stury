package arrow

import "base:runtime"
import "stury:lib/base/zstd"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Multi-threaded RecordBatch build for flat tables via `opts.runner` (`build.fan_workers`).
// Workers reuse scratch/zstd state while claiming disjoint `nodes` ranges and per-batch slabs.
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
	mem_limit := tape.effective_decomp_limit(opts.budget)
	nodes, nrows, need_counts := build.alloc_flat_table_nodes(info.num_rows, ncols, opts.budget, mem_limit, allocator) or_return
	defer if err != nil {
		free(raw_data(nodes), allocator)
	}
	total_nodes := len(nodes)

	ext_bytes, eok := tape.tabular_ext_bytes(ncols)
	if !eok {
		return {}, tape.Exceeded{at = 0, kind = .Memory}
	}
	need_slab := batches_need_slab(info, 0, len(info.batches))

	names_bytes := sum_field_names(info.schema.fields) if need_slab else u64(0)
	base_mem := u64(total_nodes) * size_of(tape.Node) + u64(need_counts) * size_of(tape.Child_Count) + ext_bytes + names_bytes
	if base_mem > mem_limit {
		return {}, tape.Exceeded{at = 0, kind = .Memory}
	}

	nb := len(info.batches)
	row_starts := tape.alloc_slice(int, nb, allocator) or_return
	defer delete(row_starts, allocator)
	acc := 0
	for &rb, bi in info.batches {
		row_starts[bi] = acc
		acc += int(rb.length)
	}

	Batch_Result :: struct #align(tape.CACHE_LINE) {
		slab:      [dynamic]u8, // populated only when `need_slab`
		tolerated: bool,
		err:       tape.Error,
	}
	results := tape.alloc_slice(Batch_Result, nb, allocator) or_return
	defer {
		for &br in results {
			br.slab.allocator = allocator
			delete(br.slab)
		}
		delete(results, allocator)
	}

	Par_Ctx :: struct {
		claim:      build.Worker_Cursor,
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
		shared_mem: u64,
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
		shared_mem = base_mem,
		allocator  = w_alloc,
	}

	worker :: proc(c: ^Par_Ctx, wid: int) {
		_ = wid
		ncols := len(c.info.schema.fields)
		max_decomp := tape.effective_decomp_limit(c.budget)
		bufs := make([dynamic]Buf_Span, c.allocator)
		defer delete(bufs)
		tmp := make([dynamic]u8, c.allocator)
		defer delete(tmp)
		zdec: zstd.Decoder
		defer zstd.decoder_destroy(&zdec)

		for idx, ok := build.worker_cursor_next(&c.claim, len(c.info.batches)); ok; idx, ok = build.worker_cursor_next(&c.claim, len(c.info.batches)) {
			res := &c.results[idx]
			rb := &c.info.batches[idx]
			if len(rb.buffers) > len(bufs) {
				if rerr := resize(&bufs, len(rb.buffers)); rerr != nil {
					res.err = rerr
					continue
				}
			}
			build.reset_buf_capped(&tmp)
			slab: [dynamic]u8
			slab.allocator = c.allocator
			kept_slab := false
			defer if !kept_slab { delete(slab) }
			bd := Batch_Data{
				length       = rb.length,
				body_offset  = rb.body_offset,
				compression  = rb.compression,
				utf8_checked = !c.lax_utf8,
				nodes        = rb.nodes,
				raw_bufs     = rb.buffers,
				bufs         = bufs[:len(rb.buffers)],
			}
			if perr := prepare_batch_columns(
				c.src, c.info, rb, c.col_offs, nil, c.need_slab, &slab, &tmp, &zdec, &bd,
				c.budget, max_decomp, c.allocator, check_utf8 = !c.lax_utf8, lax_utf8 = c.lax_utf8,
				dups = c.dups, shared_mem = &c.shared_mem if c.budget.memory > 0 else nil,
			); perr != nil {
				res.err = perr
				continue
			}

			backing := slab[:] if c.need_slab else c.src
			start_w := 1 + c.row_starts[idx] * (1 + ncols)
			tol_any, _, ferr := fill_flat_batch_nodes(backing, c.info.schema.fields, c.col_offs, &bd, c.nodes, start_w, c.lax_utf8)
			if ferr != nil {
				res.err = ferr
				continue
			}
			res.tolerated = tol_any
			if c.need_slab && len(slab) > 0 {
				res.slab = slab
				kept_slab = true
			}
		}
	}

	threads, rok := tape.runner_ready(opts.runner)
	workers := min(threads + 1, nb) if rok else 1
	build.fan_workers(opts.runner, workers, &pctx, worker)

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
		total_slab := sum_field_names(info.schema.fields)
		for &br in results {
			total_slab += u64(len(br.slab))
		}
		if total_slab + u64(total_nodes) * size_of(tape.Node) + u64(need_counts) * size_of(tape.Child_Count) + ext_bytes > mem_limit {
			return {}, tape.Exceeded{at = 0, kind = .Memory}
		}
		if total_slab > u64(max(int)) {
			return {}, tape.Exceeded{at = 0, kind = .Memory}
		}
		ns, nserr := tape.alloc_slice(Buf_Span, ncols, allocator)
		if nserr != nil {
			return {}, nserr
		}
		name_spans = ns
		merged, merr := tape.alloc_exact(max(int(total_slab), 1), 8, allocator)
		if merr != nil {
			return {}, merr
		}
		merged_raw = raw_data(merged)
		// Flat schema invariant: `col_offs[ci].node_lo == ci`.
		off := copy_flat_names(merged, info.schema.fields, name_spans)
		for &br, bi in results {
			base := off
			if len(br.slab) > 0 {
				copy(merged[off:], br.slab[:])
				off += u64(len(br.slab))
				br.slab.allocator = allocator
				delete(br.slab)
				br.slab = nil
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

	return finalize_flat_doc(src, backing, need_slab, tolerated, f, info, col_offs, name_spans, nodes, nrows, opts, allocator)
}
