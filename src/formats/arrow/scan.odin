package arrow

import "base:runtime"
import "stury:lib/core/tape"
import ops_build "stury:lib/ops/build"

// Demand-driven column-pruned and batch-skipping `scan` for Apache Arrow IPC.

@(private = "file")
analyze_demand :: proc(
	demand: ^tape.Demand,
	schema: ^Schema,
	total_rows: i64,
	keep_cols: []bool,
) -> ops_build.Columnar_Demand_Plan {
	match :: proc "contextless" (fields: []Field, ci: int, name: string) -> bool {
		return field_name_equals(&fields[ci], name)
	}
	lax :: proc "contextless" (fields: []Field, ci: int) -> bool {
		return fields[ci].name_invalid_utf8
	}
	return ops_build.analyze_columnar_demand(demand, total_rows, keep_cols, schema.fields, match, lax)
}

// Demand-driven column-pruned scan returning a `tape.Document` with `Partial` metadata.
@(require_results)
scan :: proc(
	src: []u8,
	demand: ^tape.Demand,
	spec := Spec.File,
	read := tape.Read_Options{},
	opts := Options{},
	allocator := context.allocator,
) -> (doc: tape.Document, err: tape.Error) {
	if demand == nil {
		return {}, tape.Bad_Option{"demand"}
	}
	if demand.deep_back {
		return {}, tape.Bad_Option{"path"}
	}
	schema_tolerated := false
	f, info := open_meta(src, spec, opts, allocator, dups_mode = .Path, tolerated = &schema_tolerated) or_return
	defer destroy_file_info(&info)

	ncols := len(info.schema.fields)
	keep_cols, kerr := tape.alloc_slice(bool, ncols, allocator)
	if kerr != nil {
		return {}, kerr
	}
	defer delete(keep_cols, allocator)

	plan := analyze_demand(demand, &info.schema, info.num_rows, keep_cols)
	col_offs := compute_col_offsets(&info.schema, allocator) or_return
	defer delete(col_offs, allocator)

	use_fast := !info.schema.has_nested && ops_build.is_flat_table_demand(demand, tape.read_dups(f, opts.dups), ncols, false)
	if use_fast {
		batch_lo, batch_hi := len(info.batches), 0
		batch_starts: []i64
		if plan.row_lo < plan.row_hi {
			bserr: runtime.Allocator_Error
			batch_starts, bserr = tape.alloc_slice(i64, len(info.batches), allocator)
			if bserr != nil {
				return {}, bserr
			}
			cur_row := i64(0)
			for &rb, bi in info.batches {
				batch_starts[bi] = cur_row
				b_end := cur_row + rb.length
				if b_end > plan.row_lo && cur_row < plan.row_hi {
					if bi < batch_lo { batch_lo = bi }
					if bi + 1 > batch_hi { batch_hi = bi + 1 }
				}
				cur_row = b_end
			}
		}
		defer delete(batch_starts, allocator)
		if batch_lo >= batch_hi {
			batch_lo, batch_hi = 0, 0
		}

		lax_utf8 := .Invalid_Utf8 in opts.tolerate
		steps := u64(0)
		backing, owns_src, bdata, name_spans := prepare_batches(src, &info, col_offs, keep_cols, batch_lo, batch_hi, opts.budget, allocator, check_utf8 = !lax_utf8, lax_utf8 = lax_utf8, dups = opts.dups, steps = &steps) or_return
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
		bstarts := batch_starts[batch_lo:batch_hi] if batch_starts != nil else nil
		return scan_fast_flat(backing, owns_src, f, &info, col_offs, bdata, bstarts, name_spans, demand, plan, opts, schema_tolerated, allocator, steps)
	}

	return scan_via_read_scan(src, demand, f, &info, keep_cols, col_offs, plan, schema_tolerated, read, opts, allocator)
}
