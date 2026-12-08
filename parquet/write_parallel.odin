package parquet

import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Parallel RowGroup encoding & compression for `parquet.write` / `parquet.write_to`.

// Encodes and compresses each RowGroup in parallel into private buffers, then stitches sequentially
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
	Par_Write_RG :: struct {
		out: ops_write.Out,
		rg:  Row_Group,
		err: Write_Error,
	}

	locked: hook.Locked_Allocator
	hook.locked_allocator_init(&locked, a)
	w_alloc := hook.locked_allocator(&locked)

	results, rerr := make([]Par_Write_RG, n_rgs, a)
	if rerr != nil { return rerr }
	defer {
		for &rr in results {
			ops_write.out_drop(&rr.out)
			for cc in rr.rg.columns {
				delete(cc.meta_data.statistics.min_value, a)
				delete(cc.meta_data.statistics.max_value, a)
			}
			delete(rr.rg.columns, a)
		}
		delete(results, a)
	}

	Par_Write_Ctx :: struct {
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
		results:     []Par_Write_RG,
		allocator:   runtime.Allocator,
	}

	wctx := Par_Write_Ctx{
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
		results     = results,
		allocator   = w_alloc,
	}

	worker :: proc(raw_ctx: rawptr, rgi: int) {
		c := (^Par_Write_Ctx)(raw_ctx)
		res := &c.results[rgi]
		start := rgi * c.rg_size
		rg_rows := min(c.rg_size, len(c.rows) - start)
		end := start + rg_rows
		ncols := len(c.inferred)

		if serr := ops_write.out_start(&res.out, c.allocator, {}, 4096); serr != nil {
			res.err = serr
			return
		}
		chunks, cerr := make([]Column_Chunk, ncols, c.allocator)
		if cerr != nil {
			res.err = cerr
			return
		}
		res.rg = Row_Group{
			columns  = chunks,
			num_rows = i64(rg_rows),
		}

		page_hint := rg_rows * 8 if rg_rows <= max(int) / 8 else 0
		comp_scratch := make([dynamic]u8, c.allocator)
		defer delete(comp_scratch)
		page_buf, pberr := make([dynamic]u8, 0, page_hint, c.allocator)
		if pberr != nil { res.err = pberr; return }
		defer delete(page_buf)
		def_levels := make([dynamic]u32, c.allocator)
		defer delete(def_levels)
		def_rle := make([dynamic]u8, c.allocator)
		defer delete(def_rle)
		vals_scratch, vserr := make([dynamic]tape.Node_Index, 0, rg_rows, c.allocator)
		if vserr != nil { res.err = vserr; return }
		defer delete(vals_scratch)
		text_scratch, tserr := make([dynamic]u8, 0, 256, c.allocator)
		if tserr != nil { res.err = tserr; return }
		defer delete(text_scratch)
		dict_scratch: Dict_Scratch
		dict_scratch_init(&dict_scratch, c.allocator)
		defer dict_scratch_destroy(&dict_scratch)
		tw: Thrift_Writer
		tw_init(&tw, c.allocator)
		defer tw_destroy(&tw)

		uniform_tab := is_uniform_tab_rg(c.doc, c.rows, start, end, c.has_tab, c.tab_tbl, c.tab_stride)
		r := tape.Reader{doc = c.doc}
		local_pos := i64(0)
		for &inf, ci in c.inferred {
			se := &c.schema[1 + ci]
			tci := c.tab_col_map[ci] if c.has_tab else -1
			cc, werr := write_column_chunk(
				&res.out,
				&local_pos,
				c.doc,
				r,
				c.rows[start:end],
				se,
				inf,
				c.path_names[ci:ci + 1],
				c.enc.codec,
				c.enc.use_dictionary,
				c.enc.use_delta,
				uniform_tab,
				tci,
				c.tab_stride,
				&vals_scratch,
				&dict_scratch,
				&text_scratch,
				&tw,
				&page_buf,
				&comp_scratch,
				&def_levels,
				&def_rle,
				c.allocator,
			)
			if werr != nil {
				res.err = werr
				return
			}
			res.rg.columns[ci] = cc
			res.rg.total_byte_size += cc.meta_data.total_uncompressed_size
			res.rg.total_compressed_size += cc.meta_data.total_compressed_size
			if res.out.err != nil {
				res.err = res.out.err
				return
			}
		}
	}

	tape.fan_each(enc.runner, n_rgs, worker, &wctx)

	for &rr in results {
		if rr.err != nil {
			return rr.err
		}
	}

	for &rr in results {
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
		if _, aerr := append(row_groups, rr.rg); aerr != nil {
			return aerr
		}
		rr.rg.columns = nil // ownership transferred to `row_groups`
	}
	return nil
}
