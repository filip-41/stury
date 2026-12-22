package arrow

import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// General nested/complex Arrow IPC demand scan routed through `build.read_scan` (`Scanner`).

@(private = "file")
arrow_scan_bound :: proc "contextless" (src: []u8, depth: u64) -> u64 {
	_, _ = src, depth
	return u64(tape.NO_NODE) - 1
}

@(private = "file")
Scan_Walk_Ctx :: struct {
	info:             ^File_Info,
	keep_cols:        []bool,
	col_offs:         []Col_Offsets,
	demand:           ^tape.Demand,
	plan:             build.Columnar_Demand_Plan,
	schema_tolerated: bool,
}

@(private, require_results)
scan_via_read_scan :: proc(
	src: []u8,
	demand: ^tape.Demand,
	f: ^tape.Format,
	info: ^File_Info,
	keep_cols: []bool,
	col_offs: []Col_Offsets,
	plan: build.Columnar_Demand_Plan,
	schema_tolerated: bool,
	read: tape.Read_Options,
	opts: Options,
	allocator: runtime.Allocator,
) -> (tape.Document, tape.Error) {
	walk :: proc "contextless" (
		src: []u8,
		opts: Options,
		h: ^build.Scanner,
		regs: ^hook.Regs,
		a: runtime.Allocator,
		ctx: ^runtime.Context,
	) -> (u64, tape.Error, bool) {
		context = ctx^
		sctx := (^Scan_Walk_Ctx)(context.user_ptr)
		info := sctx.info
		keep_cols := sctx.keep_cols
		col_offs := sctx.col_offs
		lax_utf8 := .Invalid_Utf8 in opts.tolerate
		tolerated := sctx.schema_tolerated

		batch_hi := len(info.batches)
		if !sctx.demand.deep && sctx.plan.row_hi < info.num_rows {
			cur_row := i64(0)
			batch_hi = 0
			for &rb, bi in info.batches {
				batch_hi = bi + 1
				cur_row += rb.length
				if cur_row > sctx.plan.row_hi {
					break
				}
			}
		}

		steps := u64(0)
		max_steps := opts.budget.steps
		backing, owns_src, bdata, name_spans, berr := prepare_batches(src, info, col_offs, keep_cols, 0, batch_hi, opts.budget, a, check_utf8 = !lax_utf8, lax_utf8 = lax_utf8, dups = opts.dups, steps = &steps)
		if berr != nil {
			return 0, berr, false
		}
		defer {
			destroy_bdata(bdata, a)
			delete(name_spans, a)
		}

		if owns_src {
			h.b.doc.src = backing
			h.b.doc.flags += {.Owns_Src}
			h.key_text = backing
		}
		if info.schema.has_dates {
			for &fld, ci in info.schema.fields {
				if keep_cols[ci] && field_has_dates(&fld) {
					set_doc_date_flags(&h.b.doc.flags, &h.b.doc.present, true)
					break
				}
			}
		}

		werr: tape.Error
		act: hook.Action
		r := regs^
		root_mode, root_emit, root_scan_end, root_act := scan_open_container(h, &r, {kind = .Array, role = .Value}, .Scan)
		act = root_act
		if root_emit {
			row_loop: for &bd in bdata {
				for row in 0 ..< int(bd.length) {
					if max_steps > 0 {
						steps += 1
						if steps > max_steps {
							werr = tape.Exceeded{at = bd.body_offset, kind = .Steps}
							break row_loop
						}
					}
					row_mode, row_emit, row_scan_end, row_act := scan_open_container(h, &r, {kind = .Object, role = .Value}, root_mode)
					act = row_act
					if act == .Stop || act == .Rest { break row_loop }
					if !row_emit { continue }
					for &fld, ci in info.schema.fields {
						klo, kn := field_name_span(&fld, name_spans, col_offs[ci].node_lo)
						act = scan_emit_token(h, &r, {lo = klo, n = kn, kind = .String, role = .Key, spelling = field_key_spelling(&fld)}, row_mode)
						if act == .Stop || act == .Rest { break row_loop }
						if !keep_cols[ci] {
							// Unloaded column: `scan_pass` counts the member and drops the dummy `.Null` when `act == .Next`.
							if row_mode == .Scan && act != .Skip {
								act = scan_emit_token(h, &r, {kind = .Null, role = .Value}, .Scan)
								if act == .Stop || act == .Rest { break row_loop }
							}
							continue
						}
						if row_mode == .Scan && act == .Skip { continue }
						werr = feed_scanner_value(h, &r, &act, row_mode, backing, name_spans, &fld, &bd, col_offs[ci].node_lo, col_offs[ci].buf_lo, row, lax_utf8, &tolerated, &steps, max_steps)
						if werr != nil || act == .Stop || act == .Rest { break row_loop }
					}
					act = scan_close_container(h, &r, row_mode, row_scan_end)
					if act == .Stop || act == .Rest { break row_loop }
				}
			}
			if werr == nil && act != .Stop && act != .Rest {
				_ = scan_close_container(h, &r, root_mode, root_scan_end)
			}
		}
		regs^ = r
		return u64(len(backing)), werr, tolerated
	}
	sctx := Scan_Walk_Ctx{
		info             = info,
		keep_cols        = keep_cols,
		col_offs         = col_offs,
		demand           = demand,
		plan             = plan,
		schema_tolerated = schema_tolerated,
	}
	prev_user := context.user_ptr
	context.user_ptr = &sctx
	defer context.user_ptr = prev_user
	return build.read_scan(src, demand, f, read, opts, allocator, nil, arrow_scan_bound, walk)
}

@(private = "file")
Scan_Mode :: enum u8 {
	Scan,
	Keep,
	Keep_Stubs,
}

@(private = "file", require_results)
scan_emit_token :: proc "contextless" (h: ^build.Scanner, regs: ^hook.Regs, tok: tape.Token, mode: Scan_Mode) -> hook.Action {
	opens := tok.role == .Value && (tok.kind == .Array || tok.kind == .Object)
	if mode == .Scan {
		if opens && int(regs.c) >= hook.levels_held(h) {
			if !hook.levels_grow(h, int(regs.c) + 1, regs, tok.lo) {
				return .Stop
			}
		}
		r, act := build.scanner_key_skip_hook(h, regs^, tok)
		regs^ = r
		return act
	}
	inner := &h.b
	if opens && int(regs.c) >= hook.levels_held(inner) {
		if !hook.levels_grow(inner, int(regs.c) + 1, regs, tok.lo) {
			return .Stop
		}
	}
	act, _ := hook.kept_emit(h, regs, tok, mode == .Keep_Stubs)
	return act
}

@(private = "file", require_results)
scan_open_container :: proc "contextless" (
	h: ^build.Scanner,
	regs: ^hook.Regs,
	open_tok: tape.Token,
	mode: Scan_Mode,
) -> (child_mode: Scan_Mode, emit_children: bool, send_scan_end: bool, act: hook.Action) {
	if mode != .Scan {
		act = scan_emit_token(h, regs, open_tok, mode)
		if act == .Stop {
			return mode, false, false, .Stop
		}
		return mode, true, false, .Next
	}
	act = scan_emit_token(h, regs, open_tok, .Scan)
	#partial switch act {
	case .Stop, .Rest:
		return .Scan, false, false, act
	case .Skip:
		end_act := scan_emit_token(h, regs, {kind = .End, role = .Value}, .Scan)
		return .Scan, false, false, end_act
	case .Keep, .Keep_Stubs:
		cm := Scan_Mode.Keep_Stubs if act == .Keep_Stubs else Scan_Mode.Keep
		kact := scan_emit_token(h, regs, open_tok, cm)
		if kact == .Stop {
			return cm, false, false, .Stop
		}
		return cm, true, true, .Next
	}
	return .Scan, true, false, .Next
}

@(private = "file", require_results)
scan_close_container :: proc "contextless" (
	h: ^build.Scanner,
	regs: ^hook.Regs,
	child_mode: Scan_Mode,
	send_scan_end: bool,
) -> hook.Action {
	end_tok := tape.Token{kind = .End, role = .Value}
	if child_mode == .Scan {
		return scan_emit_token(h, regs, end_tok, .Scan)
	}
	kact := scan_emit_token(h, regs, end_tok, child_mode)
	if kact == .Stop {
		return .Stop
	}
	if send_scan_end {
		return scan_emit_token(h, regs, end_tok, .Scan)
	}
	return .Next
}

@(private = "file", require_results)
feed_scanner_value :: proc(
	h: ^build.Scanner,
	regs: ^hook.Regs,
	act: ^hook.Action,
	mode: Scan_Mode,
	backing: []u8,
	name_spans: []Buf_Span,
	fld: ^Field,
	bd: ^Batch_Data,
	node_lo, buf_lo: int,
	row: int,
	lax_utf8: bool,
	tolerated: ^bool,
	steps: ^u64,
	max_steps: u64,
) -> tape.Error {
	if max_steps > 0 {
		steps^ += 1
		if steps^ > max_steps {
			return tape.Exceeded{at = bd.body_offset, kind = .Steps}
		}
	}
	if fld.has_dict {
		if row < 0 { return fault_at(bd.body_offset, .Bad_Batch) }
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			act^ = scan_emit_token(h, regs, {kind = .Null, role = .Value}, mode)
			return nil
		}
		didx, iok := read_dict_index(backing, fld, bd.bufs[buf_lo + 1], row)
		if !iok || didx < 0 {
			return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Batch)
		}
		pd, dok := find_prepared_dict(bd.dicts, fld.dict_id)
		if !dok || didx >= pd.bd.length {
			return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Batch)
		}
		return feed_scanner_value(h, regs, act, mode, backing, pd.name_spans, &pd.val_fld, &pd.bd, 0, 0, int(didx), lax_utf8, tolerated, steps, max_steps)
	}
	#partial switch fld.kind {
	case .List, .Large_List:
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			act^ = scan_emit_token(h, regs, {kind = .Null, role = .Value}, mode)
			return nil
		}
		lo, hi: i64
		ook: bool
		if fld.kind == .Large_List {
			lo, hi, ook = read_list_offsets(backing, bd, fld, node_lo, buf_lo, row, true)
		} else {
			lo, hi, ook = read_list_offsets(backing, bd, fld, node_lo, buf_lo, row, false)
		}
		if !ook { return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets) }
		cm, emit, send_end, oact := scan_open_container(h, regs, {kind = .Array, role = .Value}, mode)
		act^ = oact
		if !emit { return nil }
		for ei := int(lo); ei < int(hi); ei += 1 {
			feed_scanner_value(h, regs, act, cm, backing, name_spans, &fld.children[0], bd, node_lo + 1, buf_lo + 2, ei, lax_utf8, tolerated, steps, max_steps) or_return
			if act^ == .Stop || act^ == .Rest { return nil }
		}
		act^ = scan_close_container(h, regs, cm, send_end)
		return nil
	case .Fixed_Size_List:
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			act^ = scan_emit_token(h, regs, {kind = .Null, role = .Value}, mode)
			return nil
		}
		base, end_i, fok := read_fixed_list_range(fld, bd, node_lo, row)
		if !fok {
			return fault_at(batch_buf_src_off(bd, buf_lo), .Bad_Batch)
		}
		cm, emit, send_end, oact := scan_open_container(h, regs, {kind = .Array, role = .Value}, mode)
		act^ = oact
		if !emit { return nil }
		for ei in base ..< end_i {
			feed_scanner_value(h, regs, act, cm, backing, name_spans, &fld.children[0], bd, node_lo + 1, buf_lo + 1, ei, lax_utf8, tolerated, steps, max_steps) or_return
			if act^ == .Stop || act^ == .Rest { return nil }
		}
		act^ = scan_close_container(h, regs, cm, send_end)
		return nil
	case .Map:
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			act^ = scan_emit_token(h, regs, {kind = .Null, role = .Value}, mode)
			return nil
		}
		lo, hi, ook := read_list_offsets(backing, bd, fld, node_lo, buf_lo, row, false)
		if !ook { return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets) }
		entries := &fld.children[0]
		if map_is_string_keyed(fld) {
			key_fld := &entries.children[0]
			val_fld := &entries.children[1]
			k_ni := node_lo + 2
			k_bi := buf_lo + 3
			kn, kb := field_layout_counts_fast(key_fld)
			v_ni := k_ni + kn
			v_bi := k_bi + kb
			cm, emit, send_end, oact := scan_open_container(h, regs, {kind = .Object, role = .Value}, mode)
			act^ = oact
			if !emit { return nil }
			for ei := int(lo); ei < int(hi); ei += 1 {
				kn_node, ktol, kerr := scalar_node_for_cell(backing, key_fld, bd, k_ni, k_bi, ei, lax_utf8)
				if kerr != nil { return kerr }
				tolerated^ ||= ktol
				kn_node.role = .Key
				kn_node.kind = .String
				act^ = scan_emit_token(h, regs, kn_node, cm)
				if act^ == .Stop || act^ == .Rest { return nil }
				if cm != .Scan || act^ != .Skip {
					feed_scanner_value(h, regs, act, cm, backing, name_spans, val_fld, bd, v_ni, v_bi, ei, lax_utf8, tolerated, steps, max_steps) or_return
					if act^ == .Stop || act^ == .Rest { return nil }
				}
			}
			act^ = scan_close_container(h, regs, cm, send_end)
			return nil
		}
		cm, emit, send_end, oact := scan_open_container(h, regs, {kind = .Array, role = .Value}, mode)
		act^ = oact
		if !emit { return nil }
		for ei := int(lo); ei < int(hi); ei += 1 {
			feed_scanner_value(h, regs, act, cm, backing, name_spans, entries, bd, node_lo + 1, buf_lo + 2, ei, lax_utf8, tolerated, steps, max_steps) or_return
			if act^ == .Stop || act^ == .Rest { return nil }
		}
		act^ = scan_close_container(h, regs, cm, send_end)
		return nil
	case .Struct:
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			act^ = scan_emit_token(h, regs, {kind = .Null, role = .Value}, mode)
			return nil
		}
		cm, emit, send_end, oact := scan_open_container(h, regs, {kind = .Object, role = .Value}, mode)
		act^ = oact
		if !emit { return nil }
		c_ni := node_lo + 1
		c_bi := buf_lo + 1
		for &cf in fld.children {
			klo, kn := field_name_span(&cf, name_spans, c_ni)
			act^ = scan_emit_token(h, regs, {lo = klo, n = kn, kind = .String, role = .Key, spelling = field_key_spelling(&cf)}, cm)
			if act^ == .Stop || act^ == .Rest { return nil }
			if cm != .Scan || act^ != .Skip {
				feed_scanner_value(h, regs, act, cm, backing, name_spans, &cf, bd, c_ni, c_bi, row, lax_utf8, tolerated, steps, max_steps) or_return
				if act^ == .Stop || act^ == .Rest { return nil }
			}
			cn, cb := field_layout_counts_fast(&cf)
			c_ni += cn
			c_bi += cb
		}
		act^ = scan_close_container(h, regs, cm, send_end)
		return nil
	case:
		n, tol, serr := scalar_node_for_cell(backing, fld, bd, node_lo, buf_lo, row, lax_utf8)
		if serr != nil { return serr }
		tolerated^ ||= tol
		act^ = scan_emit_token(h, regs, n, mode)
		return nil
	}
}
