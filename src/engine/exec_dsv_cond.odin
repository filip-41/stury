package engine

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "stury:formats/dsv"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/query"

// Direct (serial 1T or parallel coarse) DSV execution for `.Conditional_Whole` (`select(...)`):
// direct `tonumber` / scalar comparison predicates and zero-VM CSV/TSV/JSON row emission.

@(private = "file")
eval_dsv_num_pred_cell :: #force_inline proc "contextless" (
	b: []u8,
	pred: Numeric_Pred,
) -> (matched, astray: bool) #no_bounds_check {
	n := len(b)
	if n == 0 {
		return false, true
	}
	// Fast exact integer parse for canonical JSON integers (e.g. "9402", "-12", "0").
	if pred.rhs_is_int && n <= 18 {
		i := 0
		neg := false
		if b[0] == '-' {
			if n == 1 {
				return false, true
			}
			neg = true
			i = 1
		}
		c0 := b[i]
		if c0 >= '1' && c0 <= '9' {
			val := i64(c0 - '0')
			i += 1
			all_digits := true
			for ; i < n; i += 1 {
				d := b[i] - '0'
				if d > 9 {
					all_digits = false
					break
				}
				val = val * 10 + i64(d)
			}
			if all_digits {
				if neg {
					val = -val
				}
				return compare_ord_op(val, pred.rhs_i64, pred.op), false
			}
		} else if c0 == '0' && i + 1 == n {
			return compare_ord_op(i64(0), pred.rhs_i64, pred.op), false
		}
	}

	// General strict JSON number parse (handles floats, exponents, wide ints).
	num, ok := spell.number_strict(b, 0, u64(n))
	if !ok {
		return false, true
	}
	switch num.kind {
	case .Int:
		v := i64(num.bits)
		if pred.rhs_is_int {
			return compare_ord_op(v, pred.rhs_i64, pred.op), false
		}
		// Fall back past 2^53 so `f64(v)` rounding cannot miscompare against a float literal.
		if v < -(1 << 53) || v > (1 << 53) {
			return false, true
		}
		return compare_ord_op(f64(v), pred.rhs_f64, pred.op), false
	case .Uint:
		if pred.rhs_is_int {
			if pred.rhs_i64 < 0 {
				#partial switch pred.op {
				case .Eq, .Lt, .Le: return false, false
				case .Ne, .Gt, .Ge: return true, false
				}
			}
			return compare_ord_op(num.bits, u64(pred.rhs_i64), pred.op), false
		}
		if num.bits > (1 << 53) {
			return false, true
		}
		return compare_ord_op(f64(num.bits), pred.rhs_f64, pred.op), false
	case .Float:
		v := transmute(f64)num.bits
		return compare_ord_op(v, pred.rhs_f64, pred.op), false
	case .Wide:
		return false, true
	}
	return false, true
}

@(private = "file")
eval_dsv_cmp_cell :: proc(
	src: []u8,
	dspec: dsv.Spec,
	has_col: bool,
	c: dsv.Cell,
	cmp: query.Simple_Compare,
	infer: bool,
	cmp_num_pred: Numeric_Pred,
	stack: []u8,
	scratch: ^[dynamic]u8,
) -> (matched, astray: bool, aerr: runtime.Allocator_Error) {
	lit_type := query.type_of(cmp.literal)
	if nm, slow, nh := compare_null_prologue(!has_col || ((dspec != .Csv || infer) && c.lo == c.hi && !c.quoted), lit_type, cmp); nh {
		return nm, slow, nil
	}
	if infer && !c.quoted && !c.has_esc {
		tok := tape.infer_token(raw_data(src), u64(c.lo), u32(c.hi - c.lo))
		#partial switch tok.kind {
		case .True, .False:
			if cmp.op == .Eq || cmp.op == .Ne {
				eq := (tok.kind == .True && lit_type == .True) || (tok.kind == .False && lit_type == .False)
				return eq if cmp.op == .Eq else !eq, false, nil
			}
			if intrinsics.expect(cmp.sql_nulls, false) && lit_type != .True && lit_type != .False {
				return false, false, nil
			}
			return false, true, nil
		case .Number:
			if lit_type != .Number {
				if cmp.op == .Eq || cmp.op == .Ne {
					return cmp.op == .Ne, false, nil
				}
				if intrinsics.expect(cmp.sql_nulls, false) {
					return false, false, nil
				}
				return false, true, nil
			}
			if !cmp_num_pred.active {
				return false, true, nil
			}
			m, bad := eval_dsv_num_pred_cell(src[c.lo:c.hi], cmp_num_pred)
			return m, bad, nil
		}
	}
	if cmp.op == .Eq || cmp.op == .Ne {
		if lit_type != .String {
			return cmp.op == .Ne, false, nil
		}
		text, derr := decode_dsv_cell_into(src, dspec, c, stack, scratch)
		if derr != nil {
			return false, false, derr
		}
		eq := text == query.text_of(cmp.literal)
		return eq if cmp.op == .Eq else !eq, false, nil
	}
	if lit_type == .String {
		text, derr := decode_dsv_cell_into(src, dspec, c, stack, scratch)
		if derr != nil {
			return false, false, derr
		}
		return compare_ord_op(text, query.text_of(cmp.literal), cmp.op), false, nil
	}
	if intrinsics.expect(cmp.sql_nulls, false) {
		return false, false, nil
	}
	return false, true, nil
}

@(private = "file")
dsv_row_has_empty :: #force_inline proc "contextless" (cells: []dsv.Cell) -> bool #no_bounds_check {
	for c in cells {
		if c.lo == c.hi {
			return true
		}
	}
	return false
}

@(private = "file")
append_dsv_full_row_as_tabular :: #force_inline proc(
	buf: ^[dynamic]u8,
	src: []u8,
	dspec: dsv.Spec,
	in_delim: u8,
	out_mode: Direct_Output,
	row: dsv.Row,
	cells: []dsv.Cell,
	stack: []u8,
	scratch: ^[dynamic]u8,
) -> runtime.Allocator_Error #no_bounds_check {
	// Zero-copy raw row shortcut: strict unquoted CSV->CSV or TSV->TSV row is already canonical,
	// except CSV empty cells without `--infer` are `""` which `dsv.Writer` quotes as `""`.
	if !row.had_quoted && ((dspec == .Csv && out_mode == .Csv && in_delim == ',' && !dsv_row_has_empty(cells)) || (dspec == .Tsv && out_mode == .Tsv && in_delim == '\t')) {
		row_len := row.hi - row.lo
		buf_ensure(buf, row_len + 1) or_return
		dst := raw_data(buf^)
		cur := len(buf^)
		if row_len > 0 {
			kernel.copy_short(&dst[cur], &raw_data(src)[row.lo], row_len)
			cur += row_len
		}
		dst[cur] = '\n'
		(^runtime.Raw_Dynamic_Array)(buf).len = cur + 1
		return nil
	}
	out_delim := u8('\t') if out_mode == .Tsv else u8(',')
	for c, ci in cells {
		if ci > 0 {
			append(buf, out_delim) or_return
		}
		if out_mode == .Csv {
			append_dsv_cell_as_csv(buf, src, dspec, in_delim, c, stack, scratch, quote_empty_string = true) or_return
		} else {
			append_dsv_cell_as_tsv(buf, src, dspec, in_delim, c, stack, scratch) or_return
		}
	}
	append(buf, '\n') or_return
	return nil
}

// Direct (serial 1T or parallel coarse) DSV execution for `.Conditional_Whole` (`select(...)`).
@(private)
exec_dsv_conditional_parallel :: proc(
	dec: ^Decision,
	src: []u8,
	ro: tape.Options,
	cw: ^query.Conditional_Whole,
	opts: ^Exec_Options,
) -> (res: Exec_Result, tail_pos: u64, handled: bool) {
	dspec, is_dsv := dec.spec.(dsv.Spec)
	if !is_dsv || !dsv_fast_eligible(dspec, ro, opts, allow_infer = true) {
		return {}, 0, false
	}
	if !opts.coalesce_emit {
		return {}, 0, false
	}
	infer := false
	if dopts, has_d := ro.format.(tape.Dsv_Options); has_d {
		infer = dopts.infer
	}

	// Determine whether we can emit matching rows directly as CSV/TSV or compact/pretty2 JSON.
	direct_tab := !infer && opts.direct_tabular_cond && (opts.direct_out == .Csv || opts.direct_out == .Tsv) && opts.direct_append_nl
	direct_json := !direct_tab && opts.fast_json != .None && !dec.keep_facts && !dec.keep_origins
	if !direct_tab && !direct_json {
		return {}, 0, false
	}

	// Only single-output direct predicates (`Numeric` `tonumber` compare or `Simple_Cmp`) may bypass `eval`
	// and emit matching rows directly; multi-output predicates like `select(true, true)` must run `eval`.
	Pred_Mode :: enum u8 {
		None,
		Numeric,
		Simple_Cmp,
	}
	pmode := Pred_Mode.None
	pred_col_name := ""
	num_pred := opts.direct_num_pred if opts.direct_num_pred.active else cw.num_pred
	if num_pred.active && !num_pred.sql_nulls && num_pred.op != .None && len(num_pred.field) > 0 {
		pmode = .Numeric
		pred_col_name = num_pred.field
	} else if cw.cmp.op != .None && len(cw.cmp.path) == 1 {
		if nm, is_name := cw.cmp.path[0].(tape.Name); is_name {
			pmode = .Simple_Cmp
			pred_col_name = string(nm)
		}
	}
	if pmode == .None {
		return {}, 0, false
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
	if hdr.has_dups {
		return {}, 0, false
	}

	pred_ci := cw.num_pred.ci if pmode == .Numeric else cw.cmp.ci
	pred_strict := cw.num_pred.strict_columns if pmode == .Numeric else cw.cmp.strict_columns
	pred_col := -1
	for k, ci in hdr.keys {
		if k == pred_col_name {
			pred_col = ci
		}
	}
	if pred_col < 0 && pred_ci {
		for k, ci in hdr.keys {
			if ascii_eq_fold(k, pred_col_name) {
				pred_col = ci
			}
		}
	}
	// If column is missing under `tonumber` or strict SQL columns, fall back to evaluator.
	if pred_col < 0 && (pmode == .Numeric || pred_strict) {
		return {}, 0, false
	}

	// Precompute JSON leads if emitting matching rows as direct JSON.
	pretty := opts.fast_json == .Pretty2
	leads_buf: [dynamic]u8
	leads: [][]u8
	if direct_json {
		lerr: runtime.Allocator_Error
		leads_buf, leads, lerr = build_json_obj_leads(hdr.keys, nil, pretty, opts.allocator)
		if lerr != nil {
			return {err = .No_Memory, read_err = lerr}, 0, true
		}
	}
	defer {
		delete(leads, opts.allocator)
		delete(leads_buf)
	}

	need_header := direct_tab && opts.direct_csv_header

	cmp_num_pred: Numeric_Pred
	if pmode == .Simple_Cmp && infer && query.type_of(cw.cmp.literal) == .Number {
		if lit_i, ok_i := query.as_i64(cw.cmp.literal); ok_i {
			cmp_num_pred = {active = true, op = cw.cmp.op, rhs_is_int = true, rhs_i64 = lit_i}
		} else {
			lit_f := query.as_f64(cw.cmp.literal)
			if !math.is_nan(lit_f) {
				cmp_num_pred = {active = true, op = cw.cmp.op, rhs_is_int = false, rhs_f64 = lit_f}
			}
		}
	}

	Cond_Job :: struct {
		src:          []u8,
		dspec:        dsv.Spec,
		delim:        u8,
		width:        int,
		opts:         ^Exec_Options,
		cw:           ^query.Conditional_Whole,
		num_pred:     Numeric_Pred,
		cmp_num_pred: Numeric_Pred,
		pmode:        Pred_Mode,
		pred_col:     int,
		direct_tab:   bool,
		need_header:  bool,
		out_mode:     Direct_Output,
		leads:        [][]u8,
		leads_total:  int,
		pretty:       bool,
		infer:        bool,
		alloc_wrap:   hook.Locked_Allocator,
	}

	job := Cond_Job{
		src          = src,
		dspec        = dspec,
		delim        = hdr.delim,
		width        = hdr.width,
		opts         = opts,
		cw           = cw,
		num_pred     = num_pred,
		cmp_num_pred = cmp_num_pred,
		pmode        = pmode,
		pred_col     = pred_col,
		direct_tab   = direct_tab,
		need_header  = need_header,
		out_mode     = opts.direct_out,
		leads        = leads,
		leads_total  = len(leads_buf),
		pretty       = pretty,
		infer        = infer,
	}
	hook.locked_allocator_init(&job.alloc_wrap, opts.allocator)

	emit_matched_row :: proc(
		j: ^Cond_Job,
		slot: ^Dsv_Slot,
		row: dsv.Row,
		cells: []dsv.Cell,
		stack_dec: []u8,
	) -> bool #no_bounds_check {
		if j.direct_tab {
			if j.width == 1 && dsv_cell_is_null(0, cells, j.dspec, j.infer) {
				slot.astray = true
				return false
			}
			if j.out_mode == .Tsv && (row.had_quoted || (j.dspec == .Csv && !j.infer)) {
				for ci in 0 ..< j.width {
					if dsv_cell_is_empty_str(ci, cells, j.dspec, j.infer) {
						slot.astray = true
						return false
					}
				}
			}
			if intrinsics.expect(slot.emitted == 0 && !j.need_header, false) && dsv_cell_starts_with_bom(j.src, cells[0]) {
				slot.first_bom = true
			}
			if aerr := append_dsv_full_row_as_tabular(&slot.buf, j.src, j.dspec, j.delim, j.out_mode, row, cells, stack_dec, &slot.scratch); aerr != nil {
				slot.err, slot.rerr = .No_Memory, aerr
				return false
			}
			slot.emitted += 1
			slot.has_last, slot.last_falsy = true, false
			return true
		}
		if !append_dsv_row_as_json_obj(slot, j.src, j.dspec, j.leads, j.leads_total, j.pretty, row, cells, stack_dec, j.infer) {
			return false
		}
		slot.emitted += 1
		slot.has_last, slot.last_falsy = true, false
		return true
	}

	run_cond_chunk :: proc(arg: rawptr, k: int) #no_bounds_check {
		w := (^Dsv_Wave_Ctx(Cond_Job))(arg)
		j := w.job
		lalloc := j.alloc_wrap.backing if w.serial else hook.locked_allocator(&j.alloc_wrap)
		slot := &w.slots[k]
		c := w.chunks[k]
		if c.lo >= c.hi {
			slot.end_pos = c.lo
			return
		}
		chunk_bytes := min(int(c.hi - c.lo), w.serial_step) if w.serial else int(c.hi - c.lo)
		want_cap := max(chunk_bytes / 4, 256)
		stack_cells: [64]dsv.Cell = ---
		cells, prep_ok := dsv_prepare_chunk_slot(slot, want_cap, j.width, stack_cells[:], lalloc)
		if !prep_ok {
			return
		}
		stack_dec: [256]u8 = ---

		// Zero-VM fast loop for `Numeric` (`tonumber` compare) and `Simple_Cmp` (`.col <op> <lit>`).
		pos := int(c.lo)
		end := int(c.hi)
		stop_at := min(pos + w.serial_step, end) if w.serial else end
		pred_col := j.pred_col
		num_pred := j.num_pred
		cmp := j.cw.cmp
		cur := dsv.row_cursor_init()
		for pos < stop_at {
			row: dsv.Row
			ok, astray: bool
			if j.direct_tab {
				row, ok, astray = dsv.row_cursor_next(&cur, j.src, &pos, end, j.dspec, j.delim, cells)
			} else {
				row, ok, astray = dsv.row_cursor_next_plain(&cur, j.src, &pos, end, j.dspec, j.delim, cells)
			}
			if astray {
				slot.end_pos = u64(pos)
				slot.astray = true
				return
			}
			if !ok {
				break
			}
			slot.records += 1

			matched := false
			if j.pmode == .Numeric {
				cell := cells[pred_col]
				if cell.lo == cell.hi && !cell.quoted {
					slot.astray = true
					return
				}
				text_b: []u8
				if !cell.has_esc {
					text_b = j.src[cell.lo:cell.hi]
				} else {
					dec_s, derr := decode_dsv_cell_into(j.src, j.dspec, cell, stack_dec[:], &slot.scratch)
					if derr != nil {
						slot.err, slot.rerr = .No_Memory, derr
						return
					}
					text_b = transmute([]u8)dec_s
				}
				m, bad_num := eval_dsv_num_pred_cell(text_b, num_pred)
				if bad_num {
					slot.astray = true
					return
				}
				matched = m
			} else {
				cell := cells[pred_col] if pred_col >= 0 else dsv.Cell{}
				m, bad_cmp, derr := eval_dsv_cmp_cell(j.src, j.dspec, pred_col >= 0, cell, cmp, j.infer, j.cmp_num_pred, stack_dec[:], &slot.scratch)
				if derr != nil {
					slot.err, slot.rerr = .No_Memory, derr
					return
				}
				if bad_cmp {
					slot.astray = true
					return
				}
				matched = m
			}

			if !matched {
				continue
			}
			if !emit_matched_row(j, slot, row, cells, stack_dec[:]) {
				return
			}
		}
		slot.end_pos = u64(pos)
		if !dsv.row_cursor_valid_utf8(&cur, j.src[c.lo:pos]) {
			slot.astray = true
		}
	}

	return run_dsv_slot_waves(src, hdr.data_start, dspec, hdr.delim, ro.runner if dec.parallel else nil, opts, &job, run_cond_chunk, need_header, nil, hdr.keys)
}
