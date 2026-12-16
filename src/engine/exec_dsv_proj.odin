package engine

import "base:intrinsics"
import "base:runtime"
import "stury:formats/dsv"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/query"

// Parallel coarse (and bounded-chunk serial) DSV `Projection_Direct` execution:
// emits CSV/TSV/JSON/raw output directly from scanned cells without building per-row documents.

@(private = "file")
append_dsv_mapped_cell_json :: #force_inline proc(
	buf: ^[dynamic]u8,
	src: []u8,
	dspec: dsv.Spec,
	ci: int,
	cells: []dsv.Cell,
	stack_dec: []u8,
	scratch: ^[dynamic]u8,
) -> runtime.Allocator_Error #no_bounds_check {
	if ci >= 0 {
		return append_dsv_cell_as_json(buf, src, dspec, cells[ci], stack_dec, scratch)
	}
	_, err := append(buf, "null")
	return err
}

@(private)
exec_dsv_projection_direct_parallel :: proc(
	dec: ^Decision,
	src: []u8,
	ro: tape.Options,
	pr: ^query.Projection_Template,
	need_header: bool,
	opts: ^Exec_Options,
) -> (res: Exec_Result, tail_pos: u64, handled: bool) {
	dspec, is_dsv := dec.spec.(dsv.Spec)
	if !is_dsv || !dsv_fast_eligible(dspec, ro, opts) || !opts.coalesce_emit || !opts.direct_append_nl {
		return {}, 0, false
	}
	// Every projected field must be a single top-level column `tape.Name` (DSV rows are flat objects).
	n_fields := len(pr.fields)
	if n_fields == 0 {
		return {}, 0, false
	}
	for f in pr.fields {
		if len(f.path) != 1 {
			return {}, 0, false
		}
		if _, is_name := f.path[0].(tape.Name); !is_name {
			return {}, 0, false
		}
	}

	hdr, hdr_err, empty_done, hdr_ok := parse_dsv_header(src, dspec, ro, opts.allocator)
	if !hdr_ok {
		if hdr_err.err != .None {
			return hdr_err, 0, true
		}
		return {}, 0, false
	}
	if empty_done {
		return {}, 0, true
	}
	defer destroy_dsv_header(&hdr, opts.allocator)
	if hdr.has_dups && (ro.dups == .Default || ro.dups == .Refuse) {
		return {}, 0, false
	}

	// Map each projected field to its column index (first-wins under `.First`, last-wins otherwise, -1 if missing).
	col_map, cm_err := make([]int, n_fields, opts.allocator)
	if cm_err != nil {
		return {err = .No_Memory, read_err = cm_err}, 0, true
	}
	defer delete(col_map, opts.allocator)
	keep_first := ro.dups == .First
	has_dup_cols := false
	for f, fi in pr.fields {
		name := string(f.path[0].(tape.Name))
		idx := -1
		for hk, ci in hdr.keys {
			if hk == name {
				idx = ci
				if keep_first {
					break
				}
			}
		}
		if idx < 0 && f.ci {
			for hk, ci in hdr.keys {
				if ascii_eq_fold(hk, name) {
					idx = ci
					if keep_first {
						break
					}
				}
			}
		}
		if idx < 0 && pr.strict_columns {
			return {}, 0, false
		}
		if idx >= 0 {
			for prev in 0 ..< fi {
				if col_map[prev] == idx {
					has_dup_cols = true
					break
				}
			}
		}
		col_map[fi] = idx
	}

	// Precompute JSON member leads when projecting to compact JSON object `{k1:.c1, k2:.c2}`.
	json_leads_buf: [dynamic]u8
	json_leads: [][]u8
	if opts.direct_out == .Json && pr.shape == .Object {
		l_err: runtime.Allocator_Error
		json_leads_buf, json_leads, l_err = build_json_obj_leads(nil, pr.fields, false, opts.allocator)
		if l_err != nil {
			return {err = .No_Memory, read_err = l_err}, 0, true
		}
	}
	defer {
		delete(json_leads, opts.allocator)
		delete(json_leads_buf)
	}

	Proj_Job :: struct {
		src:         []u8,
		dspec:       dsv.Spec,
		delim:       u8,
		width:       int,
		pr:          ^query.Projection_Template,
		col_map:      []int,
		has_dup_cols: bool,
		json_leads:   [][]u8,
		leads_total: int,
		out_mode:    Direct_Output,
		need_header: bool,
		alloc_wrap:  hook.Locked_Allocator,
	}

	job := Proj_Job{
		src         = src,
		dspec       = dspec,
		delim       = hdr.delim,
		width       = hdr.width,
		pr          = pr,
		col_map      = col_map,
		has_dup_cols = has_dup_cols,
		json_leads   = json_leads,
		leads_total = len(json_leads_buf),
		out_mode    = opts.direct_out,
		need_header = need_header,
	}
	hook.locked_allocator_init(&job.alloc_wrap, opts.allocator)

	emit_proj_row_dsv :: #force_inline proc(
		$IS_TSV: bool,
		j: ^Proj_Job,
		slot: ^Dsv_Slot,
		row: dsv.Row,
		cells: []dsv.Cell,
		stack_dec: []u8,
	) -> bool #no_bounds_check {
		n_fields := len(j.col_map)
		if j.pr.shape == .Stream {
			for fi in 0 ..< n_fields {
				ci := j.col_map[fi]
				if dsv_cell_is_null(ci, cells, j.dspec) || (IS_TSV && dsv_cell_is_empty_str(ci, cells, j.dspec)) {
					slot.astray = true
					return false
				}
				if intrinsics.expect(slot.emitted == 0 && !j.need_header, false) && dsv_cell_starts_with_bom(j.src, cells[ci]) {
					slot.first_bom = true
				}
				when IS_TSV {
					aerr := append_dsv_cell_as_tsv(&slot.buf, j.src, j.dspec, j.delim, cells[ci], stack_dec, &slot.scratch)
				} else {
					aerr := append_dsv_cell_as_csv(&slot.buf, j.src, j.dspec, j.delim, cells[ci], stack_dec, &slot.scratch, true)
				}
				if aerr != nil {
					slot.err, slot.rerr = .No_Memory, aerr
					return false
				}
				if _, nl_err := append(&slot.buf, '\n'); nl_err != nil {
					slot.err, slot.rerr = .No_Memory, nl_err
					return false
				}
				slot.emitted += 1
			}
			slot.has_last, slot.last_falsy = true, false
			return true
		}
		if n_fields == 1 && dsv_cell_is_null(j.col_map[0], cells, j.dspec) {
			slot.astray = true
			return false
		}
		if intrinsics.expect(slot.emitted == 0 && !j.need_header, false) {
			if c0 := j.col_map[0]; c0 >= 0 && dsv_cell_starts_with_bom(j.src, cells[c0]) {
				slot.first_bom = true
			}
		}
		when !IS_TSV {
			// Single-reserve zero-escape fast path for unquoted CSV -> CSV rows (`cols_raw`).
			if j.dspec == .Csv && j.delim == ',' && !row.had_quoted {
				need := (row.hi - row.lo) + n_fields * 2 + 2
				if intrinsics.expect(j.has_dup_cols, false) {
					need_u := u64(n_fields) * 3 + 2
					for fi in 0 ..< n_fields {
						if ci := j.col_map[fi]; ci >= 0 {
							need_u += u64(cells[ci].hi - cells[ci].lo)
						}
					}
					if need_u > u64(max(int)) {
						slot.err, slot.rerr = .No_Memory, .Out_Of_Memory
						return false
					}
					need = int(need_u)
				}
				if aerr := buf_ensure(&slot.buf, need); aerr != nil {
					slot.err, slot.rerr = .No_Memory, aerr
					return false
				}
				dst := raw_data(slot.buf)
				cur := len(slot.buf)
				raw_src := raw_data(j.src)
				for fi in 0 ..< n_fields {
					if fi > 0 {
						dst[cur] = ','
						cur += 1
					}
					ci := j.col_map[fi]
					if ci >= 0 {
						cell := cells[ci]
						clen := cell.hi - cell.lo
						if clen > 0 {
							kernel.copy_short(&dst[cur], &raw_src[cell.lo], clen)
							cur += clen
						} else {
							dst[cur], dst[cur + 1] = '"', '"'
							cur += 2
						}
					}
				}
				dst[cur] = '\n'
				(^runtime.Raw_Dynamic_Array)(&slot.buf).len = cur + 1
				slot.emitted += 1
				slot.has_last, slot.last_falsy = true, false
				return true
			}
		}
		out_delim := u8('\t') when IS_TSV else u8(',')
		for fi in 0 ..< n_fields {
			if fi > 0 {
				if _, aerr := append(&slot.buf, out_delim); aerr != nil {
					slot.err, slot.rerr = .No_Memory, aerr
					return false
				}
			}
			ci := j.col_map[fi]
			when IS_TSV {
				if dsv_cell_is_empty_str(ci, cells, j.dspec) {
					slot.astray = true
					return false
				}
			}
			if ci >= 0 {
				when IS_TSV {
					aerr := append_dsv_cell_as_tsv(&slot.buf, j.src, j.dspec, j.delim, cells[ci], stack_dec, &slot.scratch)
				} else {
					aerr := append_dsv_cell_as_csv(&slot.buf, j.src, j.dspec, j.delim, cells[ci], stack_dec, &slot.scratch, true)
				}
				if aerr != nil {
					slot.err, slot.rerr = .No_Memory, aerr
					return false
				}
			}
		}
		if _, aerr := append(&slot.buf, '\n'); aerr != nil {
			slot.err, slot.rerr = .No_Memory, aerr
			return false
		}
		slot.emitted += 1
		slot.has_last, slot.last_falsy = true, false
		return true
	}

	emit_proj_row_lines :: #force_inline proc(
		$IS_RAW: bool,
		j: ^Proj_Job,
		slot: ^Dsv_Slot,
		cells: []dsv.Cell,
		stack_dec: []u8,
	) -> bool #no_bounds_check {
		n_fields := len(j.col_map)
		for fi in 0 ..< n_fields {
			ci := j.col_map[fi]
			aerr: runtime.Allocator_Error
			when IS_RAW {
				if ci >= 0 {
					aerr = append_dsv_cell_as_raw(&slot.buf, j.src, j.dspec, cells[ci], stack_dec, &slot.scratch)
				} else {
					_, aerr = append(&slot.buf, "null")
				}
			} else {
				aerr = append_dsv_mapped_cell_json(&slot.buf, j.src, j.dspec, ci, cells, stack_dec, &slot.scratch)
			}
			if aerr != nil {
				slot.err, slot.rerr = .No_Memory, aerr
				return false
			}
			if _, nl_err := append(&slot.buf, '\n'); nl_err != nil {
				slot.err, slot.rerr = .No_Memory, nl_err
				return false
			}
		}
		slot.emitted += u64(n_fields)
		slot.has_last, slot.last_falsy = true, dsv_cell_is_null(j.col_map[n_fields - 1], cells, j.dspec)
		return true
	}

	run_proj_json_obj_loop :: #force_no_inline proc(
		j: ^Proj_Job,
		slot: ^Dsv_Slot,
		cells: []dsv.Cell,
		c_lo: u64,
		pos: ^int,
		stop_at, end: int,
		stack_dec: []u8,
	) #no_bounds_check {
		n_fields := len(j.col_map)
		cur := dsv.row_cursor_init()
		for pos^ < stop_at {
			row, ok, astray := dsv.row_cursor_next_plain(&cur, j.src, pos, end, j.dspec, j.delim, cells)
			if astray {
				slot.end_pos = u64(pos^)
				slot.astray = true
				return
			}
			if !ok {
				break
			}
			slot.records += 1
			if intrinsics.expect(row.plain, true) {
				extra_u := u64(j.leads_total) + 2
				for fi in 0 ..< n_fields {
					ci := j.col_map[fi]
					extra_u += u64(cells[ci].hi - cells[ci].lo) + 4 if ci >= 0 else 4
				}
				if extra_u > u64(max(int)) {
					slot.err, slot.rerr = .No_Memory, .Out_Of_Memory
					return
				}
				if aerr := buf_ensure(&slot.buf, int(extra_u)); aerr != nil {
					slot.err, slot.rerr = .No_Memory, aerr
					return
				}
				dst := raw_data(slot.buf)
				cur_len := len(slot.buf)
				raw_src := raw_data(j.src)
				for fi in 0 ..< n_fields {
					lead := j.json_leads[fi]
					ln := len(lead)
					kernel.copy_short(&dst[cur_len], raw_data(lead), ln)
					cur_len += ln
					ci := j.col_map[fi]
					if ci < 0 || (j.dspec != .Csv && cells[ci].lo == cells[ci].hi) {
						intrinsics.unaligned_store((^u32le)(&dst[cur_len]), 0x6c6c756e) // "null"
						cur_len += 4
					} else {
						cell := cells[ci]
						clen := cell.hi - cell.lo
						dst[cur_len] = '"'
						cur_len += 1
						if clen > 0 {
							kernel.copy_short(&dst[cur_len], &raw_src[cell.lo], clen)
							cur_len += clen
						}
						dst[cur_len] = '"'
						cur_len += 1
					}
				}
				dst[cur_len], dst[cur_len + 1] = '}', '\n'
				(^runtime.Raw_Dynamic_Array)(&slot.buf).len = cur_len + 2
				slot.emitted += 1
				slot.has_last, slot.last_falsy = true, false
				continue
			}
			for fi in 0 ..< n_fields {
				if _, aerr := append(&slot.buf, ..j.json_leads[fi]); aerr != nil {
					slot.err, slot.rerr = .No_Memory, aerr
					return
				}
				if aerr := append_dsv_mapped_cell_json(&slot.buf, j.src, j.dspec, j.col_map[fi], cells, stack_dec, &slot.scratch); aerr != nil {
					slot.err, slot.rerr = .No_Memory, aerr
					return
				}
			}
			if _, aerr := append(&slot.buf, "}\n"); aerr != nil {
				slot.err, slot.rerr = .No_Memory, aerr
				return
			}
			slot.emitted += 1
			slot.has_last, slot.last_falsy = true, false
		}
		slot.end_pos = u64(pos^)
		if !dsv.row_cursor_valid_utf8(&cur, j.src[c_lo:pos^]) {
			slot.astray = true
		}
	}

	run_proj_chunk :: proc(arg: rawptr, k: int) #no_bounds_check {
		w := (^Dsv_Wave_Ctx(Proj_Job))(arg)
		j := w.job
		lalloc := j.alloc_wrap.backing if w.serial else hook.locked_allocator(&j.alloc_wrap)
		slot := &w.slots[k]
		c := w.chunks[k]
		if c.lo >= c.hi {
			slot.end_pos = c.lo
			return
		}
		chunk_bytes := min(int(c.hi - c.lo), w.serial_step) if w.serial else int(c.hi - c.lo)
		want_cap := max(chunk_bytes * 2, 1024) if j.out_mode == .Json else max(chunk_bytes * (len(j.col_map) + 1) / max(j.width, 1) + 4096, 1024)
		stack_cells: [64]dsv.Cell = ---
		cells, prep_ok := dsv_prepare_chunk_slot(slot, want_cap, j.width, stack_cells[:], lalloc)
		if !prep_ok {
			return
		}
		stack_dec: [256]u8 = ---
		pos := int(c.lo)
		end := int(c.hi)
		stop_at := min(pos + w.serial_step, end) if w.serial else end
		n_fields := len(j.col_map)
		out_mode := j.out_mode
		shape := j.pr.shape
		if out_mode == .Json && shape == .Object {
			run_proj_json_obj_loop(j, slot, cells, c.lo, &pos, stop_at, end, stack_dec[:])
			return
		}
		cur := dsv.row_cursor_init()
		for pos < stop_at {
			row, ok, astray := dsv.row_cursor_next(&cur, j.src, &pos, end, j.dspec, j.delim, cells)
			if astray {
				slot.end_pos = u64(pos)
				slot.astray = true
				return
			}
			if !ok {
				break
			}
			slot.records += 1

			switch out_mode {
			case .Csv:
				if !emit_proj_row_dsv(false, j, slot, row, cells, stack_dec[:]) {
					return
				}
			case .Tsv:
				if !emit_proj_row_dsv(true, j, slot, row, cells, stack_dec[:]) {
					return
				}
			case .Raw:
				if !emit_proj_row_lines(true, j, slot, cells, stack_dec[:]) {
					return
				}
			case .Json:
				switch shape {
				case .Single, .Stream:
					if !emit_proj_row_lines(false, j, slot, cells, stack_dec[:]) {
						return
					}
				case .Array:
					if _, aerr := append(&slot.buf, '['); aerr != nil {
						slot.err, slot.rerr = .No_Memory, aerr
						return
					}
					for fi in 0 ..< n_fields {
						if fi > 0 {
							if _, aerr := append(&slot.buf, ','); aerr != nil {
								slot.err, slot.rerr = .No_Memory, aerr
								return
							}
						}
						if aerr := append_dsv_mapped_cell_json(&slot.buf, j.src, j.dspec, j.col_map[fi], cells, stack_dec[:], &slot.scratch); aerr != nil {
							slot.err, slot.rerr = .No_Memory, aerr
							return
						}
					}
					if _, aerr := append(&slot.buf, "]\n"); aerr != nil {
						slot.err, slot.rerr = .No_Memory, aerr
						return
					}
					slot.emitted += 1
					slot.has_last, slot.last_falsy = true, false
				case .Object, .None:
					slot.astray = true
					return
				}
			}
		}
		slot.end_pos = u64(pos)
		if !dsv.row_cursor_valid_utf8(&cur, j.src[c.lo:pos]) {
			slot.astray = true
		}
	}

	return run_dsv_slot_waves(src, hdr.data_start, dspec, hdr.delim, ro.runner if dec.parallel else nil, opts, &job, run_proj_chunk, need_header, pr, nil)
}
