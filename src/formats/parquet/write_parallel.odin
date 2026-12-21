package parquet

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Parallel RowGroup encoding & compression for `parquet.write` / `parquet.write_to` (flat and nested).

@(private = "file")
Par_RG_Result :: struct #align(tape.CACHE_LINE) {
	out: ops_write.Out,
	rg:  Row_Group,
	err: Write_Error,
}

// Fans out RowGroup encoding in bounded waves across `runner` into per-RG buffers using a locked allocator,
// flushing each completed wave sequentially into `out` with rebased file offsets and early error abort.
@(private, require_results)
fan_write_row_groups :: proc(
	out: ^ops_write.Out,
	file_pos: ^i64,
	row_groups: ^[dynamic]Row_Group,
	runner: ^tape.Runner,
	n_rgs: int,
	ctx: ^$C,
	$encode_rg: proc(ctx: ^C, rgi: int, rg_out: ^ops_write.Out, a: runtime.Allocator) -> (Row_Group, Write_Error),
	a: runtime.Allocator,
) -> Write_Error {
	locked: hook.Locked_Allocator
	hook.locked_allocator_init(&locked, a)
	w_alloc := hook.locked_allocator(&locked)

	threads, _ := tape.runner_ready(runner)
	wave_cap := min(max(threads * 2, 4), n_rgs)
	results, rerr := make([]Par_RG_Result, wave_cap, a)
	if rerr != nil { return rerr }
	defer {
		for &rr in results {
			ops_write.out_drop(&rr.out)
			destroy_written_row_group(&rr.rg, a)
		}
		delete(results, a)
	}

	Fan_Ctx :: struct {
		user:      ^C,
		base_rgi:  int,
		results:   []Par_RG_Result,
		has_err:   bool,
		allocator: runtime.Allocator,
	}
	worker :: proc(raw_ctx: rawptr, slot: int) {
		fc := (^Fan_Ctx)(raw_ctx)
		if intrinsics.atomic_load_explicit(&fc.has_err, .Relaxed) { return }
		res := &fc.results[slot]
		if serr := ops_write.out_start(&res.out, fc.allocator, {}, 4096); serr != nil {
			res.err = serr
			intrinsics.atomic_store_explicit(&fc.has_err, true, .Relaxed)
			return
		}
		rg, werr := encode_rg(fc.user, fc.base_rgi + slot, &res.out, fc.allocator)
		res.rg = rg
		if werr != nil {
			res.err = werr
			intrinsics.atomic_store_explicit(&fc.has_err, true, .Relaxed)
		} else if res.out.err != nil {
			res.err = res.out.err
			intrinsics.atomic_store_explicit(&fc.has_err, true, .Relaxed)
		}
	}

	for base := 0; base < n_rgs; base += wave_cap {
		wave := min(wave_cap, n_rgs - base)
		for &rr in results[:wave] { rr = {} }
		fctx := Fan_Ctx{user = ctx, base_rgi = base, results = results[:wave], allocator = w_alloc}
		tape.fan_each(runner, wave, worker, &fctx)
		for &rr in results[:wave] {
			if rr.err != nil { return rr.err }
		}
		for &rr in results[:wave] {
			rg_base := file_pos^
			if rr.out.cursor > 0 {
				ops_write.put(out, rr.out.buf[:rr.out.cursor])
				if out.err != nil { return out.err }
				file_pos^ += i64(rr.out.cursor)
			}
			ops_write.out_drop(&rr.out)
			rr.rg.file_offset = rg_base
			for &cc in rr.rg.columns {
				cc.file_offset += rg_base
				cc.meta_data.data_page_offset += rg_base
				if cc.meta_data.has_dictionary_page {
					cc.meta_data.dictionary_page_offset += rg_base
				}
			}
			if _, aerr := append(row_groups, rr.rg); aerr != nil { return aerr }
			rr.rg.columns = nil // ownership transferred to `row_groups`
		}
	}
	return nil
}

// Encodes and compresses each flat RowGroup in parallel into private buffers, then stitches sequentially
// into `out` with rebased file offsets so output matches serial `write_doc_to_out`.
@(private, require_results)
write_row_groups_parallel :: proc(
	out: ^ops_write.Out,
	file_pos: ^i64,
	row_groups: ^[dynamic]Row_Group,
	doc: ^tape.Document,
	rows: []tape.Node_Index,
	rg_size: int,
	n_rgs: int,
	schema: []Schema_Element,
	inferred: []Col_Infer,
	path_names: []string,
	enc: Encode_Options,
	has_tab: bool,
	tab_tbl: ^tape.Table,
	tab_col_map: []int,
	tab_stride: tape.Node_Index,
	a: runtime.Allocator,
) -> Write_Error {
	Flat_Ctx :: struct {
		doc:         ^tape.Document,
		rows:        []tape.Node_Index,
		rg_size:     int,
		schema:      []Schema_Element,
		inferred:    []Col_Infer,
		path_names:  []string,
		enc:         Encode_Options,
		has_tab:     bool,
		tab_tbl:     ^tape.Table,
		tab_col_map: []int,
		tab_stride:  tape.Node_Index,
	}
	wctx := Flat_Ctx{
		doc         = doc,
		rows        = rows,
		rg_size     = rg_size,
		schema      = schema,
		inferred    = inferred,
		path_names  = path_names,
		enc         = enc,
		has_tab     = has_tab,
		tab_tbl     = tab_tbl,
		tab_col_map = tab_col_map,
		tab_stride  = tab_stride,
	}

	encode_flat :: proc(c: ^Flat_Ctx, rgi: int, rg_out: ^ops_write.Out, wa: runtime.Allocator) -> (rg: Row_Group, err: Write_Error) {
		start := rgi * c.rg_size
		rg_rows := min(c.rg_size, len(c.rows) - start)
		end := start + rg_rows
		fs: Flat_Scratch
		defer flat_scratch_destroy(&fs)
		if ferr := flat_scratch_init(&fs, rg_rows, wa); ferr != nil { return {}, ferr }
		uniform_tab := ops_write.is_uniform_tab_rows(c.doc, c.rows, start, end, c.has_tab, c.tab_tbl, c.tab_stride)
		local_pos := i64(0)
		return encode_flat_row_group(
			rg_out, &local_pos, c.doc, tape.Reader{doc = c.doc}, c.rows[start:end], c.schema, c.inferred, c.path_names,
			c.enc, uniform_tab, c.has_tab, c.tab_col_map, c.tab_stride, &fs, wa,
		)
	}

	return fan_write_row_groups(out, file_pos, row_groups, enc.runner, n_rgs, &wctx, encode_flat, a)
}
