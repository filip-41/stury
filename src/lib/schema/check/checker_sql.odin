// Runtime evaluation of compiled cross-column DDL `CHECK` constraints (`Sql_Check`).
// Zero overhead on schemas without `Sql_Check`: `Plan.sql_checks` is empty and never entered.
package check

import "base:runtime"
import "core:strconv"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private)
Sql_Check_Plan :: struct {
	lhs_col:  u32,
	rhs_col:  u32,
	op:       rules.Sql_Cmp_Op,
	expected: string,
}

@(private = "file")
Sql_Val_Kind :: enum u8 {
	Unset,
	Null,
	Bool,
	Number,
	String,
	Other,
}

@(private = "file")
Sql_Val :: struct {
	text:     string,
	buf_lo:   int,
	buf_n:    int,
	kind:     Sql_Val_Kind,
	bool_val: bool,
	in_buf:   bool,
}

@(private)
Sql_State :: struct {
	vals:           []Sql_Val,
	vals_buf:       [dynamic]u8,
	depth:          int,
	cur_col:        i32,
	row_open_at:    u64,
	in_row:         bool,
	skip_plain:     bool,
	skip_end_plain: bool,
}

@(private = "file", rodata)
SQL_CMP_SYM := [rules.Sql_Cmp_Op]string {
	.Eq  = " = ",
	.Neq = " != ",
	.Lt  = " < ",
	.Lte = " <= ",
	.Gt  = " > ",
	.Gte = " >= ",
}

@(private, cold)
init_plan_sql_checks :: #force_no_inline proc(b: ^Builder, arena: runtime.Allocator, checks: []rules.Sql_Check, as_array: bool) {
	if len(checks) == 0 { return }
	cols_dyn, cderr := make([dynamic]string, 0, len(checks) * 2, b.tables)
	col_idx, cmerr := make(map[string]u32, max(len(checks) * 2, 4), b.tables)
	if cderr != nil || cmerr != nil {
		refuse_plan(b, .No_Memory)
		return
	}

	intern_col :: proc(b: ^Builder, cols: ^[dynamic]string, idx: ^map[string]u32, arena: runtime.Allocator, name: string) -> (u32, bool) {
		if existing, ok := idx^[name]; ok { return existing, true }
		kept := clone_str(b, arena, name)
		if b.err.kind != .None { return 0, false }
		id := u32(len(cols^))
		if _, aerr := append(cols, kept); aerr != nil {
			refuse_plan(b, .No_Memory)
			return 0, false
		}
		if _, merr := map_insert(idx, kept, id); merr != nil {
			refuse_plan(b, .No_Memory)
			return 0, false
		}
		return id, true
	}

	out, cerr := make([]Sql_Check_Plan, len(checks), arena)
	if cerr != nil {
		refuse_plan(b, .No_Memory)
		return
	}
	for chk, i in checks {
		li, lok := intern_col(b, &cols_dyn, &col_idx, arena, chk.lhs)
		if !lok { return }
		ri, rok := intern_col(b, &cols_dyn, &col_idx, arena, chk.rhs)
		if !rok { return }
		exp, eerr := strings.concatenate({cols_dyn[li], SQL_CMP_SYM[chk.op], cols_dyn[ri]}, arena)
		if eerr != nil {
			refuse_plan(b, .No_Memory)
			return
		}
		out[i] = {lhs_col = li, rhs_col = ri, op = chk.op, expected = exp}
	}
	cols_out, coerr := make([]string, len(cols_dyn), arena)
	if coerr != nil {
		refuse_plan(b, .No_Memory)
		return
	}
	copy(cols_out, cols_dyn[:])
	b.p.sql_cols = cols_out
	b.p.sql_checks = out
	b.p.sql_row_depth = 1 if as_array else 0
}

@(private = "file")
sql_find_col :: proc "contextless" (cols: []string, name: string) -> i32 {
	for c, i in cols {
		if c == name { return i32(i) }
	}
	return -1
}

@(private = "file", cold)
sql_state_ensure :: #force_no_inline proc(h: ^Checker) -> ^Sql_State {
	if h.sql_state != nil { return h.sql_state }
	st, err := new(Sql_State, h.scratch)
	if err != nil {
		h.fatal = .No_Memory
		return nil
	}
	vals, verr := make([]Sql_Val, len(h.plan.sql_cols), h.scratch)
	if verr != nil {
		free(st, h.scratch)
		h.fatal = .No_Memory
		return nil
	}
	st.vals = vals
	st.vals_buf.allocator = h.scratch
	st.cur_col = -1
	h.sql_state = st
	return st
}

@(private = "file")
sql_vals_clear :: proc "contextless" (vals: []Sql_Val, buf: ^[dynamic]u8) {
	for &v in vals { v = {} }
	clear(buf)
}

@(private, cold)
sql_state_destroy :: #force_no_inline proc(h: ^Checker) {
	st := h.sql_state
	if st == nil { return }
	delete(st.vals_buf)
	delete(st.vals, h.scratch)
	free(st, h.scratch)
	h.sql_state = nil
}

@(private = "file")
sql_store_string_token :: #force_inline proc(h: ^Checker, src: []u8, buf: ^[dynamic]u8, dst: ^Sql_Val, t: tape.Token, txt: string, owned: bool) {
	if !owned && t.spelling & tape.SPELLING_DECODE == 0 {
		dst^ = {kind = .String, text = string(src[t.lo:][:t.n])}
	} else {
		sql_store_copy(h, buf, dst, .String, txt)
	}
}

@(private = "file")
sql_val_text :: #force_inline proc "contextless" (v: Sql_Val, buf: []u8) -> string {
	return string(buf[v.buf_lo:][:v.buf_n]) if v.in_buf else v.text
}

@(private = "file")
sql_store_copy :: proc(h: ^Checker, buf: ^[dynamic]u8, dst: ^Sql_Val, kind: Sql_Val_Kind, text: string) {
	lo := len(buf^)
	if _, err := append(buf, ..transmute([]u8)text); err != nil {
		h.fatal = .No_Memory
		return
	}
	dst^ = {buf_lo = lo, buf_n = len(text), kind = kind, in_buf = true}
}

@(private = "file")
format_bin_mode :: #force_inline proc "contextless" (format: ^tape.Format) -> Bin_Mode {
	if format != nil && .Binary in format.caps {
		return .Binary_Typed if .Binary_Typed_Numbers in format.caps else .Binary
	}
	return .Text
}

@(private = "file")
sql_capture_token :: proc(h: ^Checker, src: []u8, format: ^tape.Format, xml_ext: ^tape.Doc_Ext, bin_mode: Bin_Mode, buf: ^[dynamic]u8, dst: ^Sql_Val, t: tape.Token) {
	if h.dups == .First && dst.kind != .Unset { return }
	dst^ = {}
	#partial switch t.kind {
	case .Null:
		dst.kind = .Null
	case .True:
		dst^ = {kind = .Bool, bool_val = true}
	case .False:
		dst^ = {kind = .Bool, bool_val = false}
	case .Number:
		sbuf: [128]u8 = ---
		raw, raw_owned, rok := token_decoded_scalar_src(src, format, xml_ext, bin_mode, h.scratch, t, sbuf[:])
		if !rok {
			if bin_mode == .Text { h.fatal = .No_Memory } else { dst.kind = .Other }
			return
		}
		defer if raw_owned { delete(raw, h.scratch) }
		nbuf: [128]u8 = ---
		norm, norm_owned, nok := normalize_token_number(h, src, format, bin_mode, t, raw, nbuf[:])
		defer if norm_owned { delete(norm, h.scratch) }
		if h.fatal != .None { return }
		if !nok || !spell.valid_decimal_text(norm) {
			dst.kind = .Other
			return
		}
		sql_store_copy(h, buf, dst, .Number, norm)
	case .String:
		if t.spelling & tape.SPELLING_DECODE == 0 {
			dst^ = {kind = .String, text = string(src[t.lo:][:t.n])}
			return
		}
		sbuf: [128]u8 = ---
		txt, owned, ok := token_decoded_scalar_src(src, format, xml_ext, bin_mode, h.scratch, t, sbuf[:])
		if !ok {
			h.fatal = .No_Memory
			return
		}
		sql_store_string_token(h, src, buf, dst, t, txt, owned)
		if owned { delete(txt, h.scratch) }
	case .Plain:
		sbuf: [128]u8 = ---
		txt, owned, ok := token_decoded_scalar_src(src, format, xml_ext, bin_mode, h.scratch, t, sbuf[:])
		if !ok {
			h.fatal = .No_Memory
			return
		}
		defer if owned { delete(txt, h.scratch) }
		pk, _ := infer_plain_scalar_kind(txt)
		#partial switch pk {
		case .Null:
			dst.kind = .Null
		case .True, .False:
			dst^ = {kind = .Bool, bool_val = pk == .True}
		case .Number:
			nbuf: [128]u8 = ---
			norm, norm_owned, nst := spell.normalize_decimal_text(txt, nbuf[:], h.scratch)
			defer if norm_owned { delete(norm, h.scratch) }
			if nst == .Out_Of_Memory {
				h.fatal = .No_Memory
				return
			}
			if nst == .Ok && spell.valid_decimal_text(norm) {
				sql_store_copy(h, buf, dst, .Number, norm)
				return
			}
			dst.kind = .Other
		case:
			sql_store_string_token(h, src, buf, dst, t, txt, owned)
		}
	case:
		dst.kind = .Other
	}
}

@(private = "file")
sql_cmp_passes :: proc "contextless" (op: rules.Sql_Cmp_Op, a, b: Sql_Val, buf: []u8) -> bool {
	if a.kind == .Unset || a.kind == .Null || a.kind == .Other ||
		b.kind == .Unset || b.kind == .Null || b.kind == .Other {
		return true
	}
	cmp: int
	if a.kind == .Number && b.kind == .Number {
		cmp = spell.decimal_compare(spell.decimal_parse(sql_val_text(a, buf)), spell.decimal_parse(sql_val_text(b, buf)))
	} else if a.kind == .String && b.kind == .String {
		cmp = strings.compare(sql_val_text(a, buf), sql_val_text(b, buf))
	} else if a.kind == .Bool && b.kind == .Bool {
		cmp = (1 if a.bool_val else 0) - (1 if b.bool_val else 0)
	} else {
		return true
	}
	switch op {
	case .Eq:  return cmp == 0
	case .Neq: return cmp != 0
	case .Lt:  return cmp < 0
	case .Lte: return cmp <= 0
	case .Gt:  return cmp > 0
	case .Gte: return cmp >= 0
	}
	return true
}

@(private = "file")
sql_resolve_seq_col :: #force_inline proc "contextless" (h: ^Checker, st: ^Sql_State, reg_b: u64) -> i32 #no_bounds_check {
	col := st.cur_col
	st.cur_col = -1
	if col < 0 && h.sp > 0 && .In_Seq in h.frames[h.sp - 1].flags {
		if r := parent_record(reg_b); r != nil {
			col = sql_find_col(h.plan.sql_cols, h.plan.meta[r.meta].name)
		}
	}
	return col
}

@(private = "file")
sql_eval_row_checks :: proc(h: ^Checker, vals: []Sql_Val, buf: []u8, row_at: u64, row_idx: int, row_owner: ^Record = nil, kw_items := false) -> bool {
	kw_step := [1]tape.Step{tape.Name("check")}
	kw_items_step := [2]tape.Step{tape.Name("items"), tape.Name("check")}
	inst_idx := [1]tape.Step{tape.Index(row_idx)}
	inst_steps := inst_idx[:] if row_idx >= 0 else nil
	kw_steps := kw_items_step[:] if (row_idx >= 0 || kw_items) else kw_step[:]
	extra_kw := "items" if kw_items else ""

	for chk in h.plan.sql_checks {
		if !sql_cmp_passes(chk.op, vals[chk.lhs_col], vals[chk.rhs_col], buf) {
			if row_owner != nil {
				emit_or_first(h, .Not_Allowed, row_at, "check", chk.expected, row_owner, extra_kw = extra_kw)
				h.failed = true
				if h.fatal != .None || can_stop_early(h) { return false }
			} else {
				emit_check_error_steps(h, h.sink if !h.quiet else nil, .Not_Allowed, row_at, "check", chk.expected, inst_steps, kw_steps, false)
				h.failed = true
				if h.fatal != .None || h.sink == nil || h.quiet { return false }
			}
		}
	}
	return true
}

@(private, cold)
checker_step_sql :: #force_no_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	if h.repeat_probe != nil { return checker_step_plain(h, s, t) }
	context = h.ctx^
	st := sql_state_ensure(h)
	if st == nil { return s, .Stop }

	if st.skip_end_plain {
		if t.kind == .End {
			st.skip_end_plain = false
			st.skip_plain = false
		}
		return s, .Next
	}
	if st.skip_plain {
		if t.kind == .Object || t.kind == .Array {
			if st.cur_col >= 0 && !(h.dups == .First && st.vals[st.cur_col].kind != .Unset) {
				st.vals[st.cur_col] = {kind = .Other}
			}
			st.cur_col = -1
			st.skip_end_plain = true
			return s, .Skip
		}
		if st.cur_col >= 0 {
			sql_capture_token(h, h.src, h.format, h.xml_ext, h.bin_mode, &st.vals_buf, &st.vals[st.cur_col], t)
			st.cur_col = -1
		}
		st.skip_plain = false
		if h.fatal != .None { return s, .Stop }
		return s, .Next
	}

	row_inner := int(h.plan.sql_row_depth) + 1
	if t.role == .Key {
		if st.in_row && st.depth == row_inner {
			kbuf: [128]u8 = ---
			kstr, owned, ok := token_decoded_scalar(h, t, kbuf[:])
			if !ok {
				h.fatal = .No_Memory
				return s, .Stop
			}
			st.cur_col = sql_find_col(h.plan.sql_cols, kstr)
			if owned { delete(kstr, h.scratch) }
		}
		out, act := checker_step_plain(h, s, t)
		if act == .Skip && st.in_row && st.depth == row_inner && st.cur_col >= 0 {
			st.skip_plain = true
			return out, .Next
		}
		if act == .Skip { st.cur_col = -1 }
		return out, act
	}

	if t.kind == .End {
		closing_row := st.in_row && st.depth == row_inner
		kw_items := h.plan.sql_row_depth == 1 && h.capture_depth > 0
		row_owner := h.frames[h.sp - 1].owner if (closing_row && h.sp > 0) else &h.plan.records[0]
		out, act := checker_step_plain(h, s, t)
		if st.depth > 0 { st.depth -= 1 }
		if closing_row {
			st.in_row = false
			st.cur_col = -1
			stop := false
			if h.fatal == .None && !h.need_reread && (h.sink != nil || !h.failed) {
				stop = !sql_eval_row_checks(h, st.vals, st.vals_buf[:], st.row_open_at, -1, row_owner, kw_items)
			}
			sql_vals_clear(st.vals, &st.vals_buf)
			if stop { return out, .Stop }
		}
		return out, act
	}

	if t.kind == .Object || t.kind == .Array {
		if st.in_row && st.depth == row_inner {
			if col := sql_resolve_seq_col(h, st, s.b); col >= 0 && !(h.dups == .First && st.vals[col].kind != .Unset) {
				st.vals[col] = {kind = .Other}
			}
		}
		if t.kind == .Object && st.depth == int(h.plan.sql_row_depth) {
			st.in_row = true
			st.row_open_at = t.lo
			st.cur_col = -1
			sql_vals_clear(st.vals, &st.vals_buf)
		}
		st.depth += 1
		return checker_step_plain(h, s, t)
	}

	if st.in_row && st.depth == row_inner {
		if col := sql_resolve_seq_col(h, st, s.b); col >= 0 {
			sql_capture_token(h, h.src, h.format, h.xml_ext, h.bin_mode, &st.vals_buf, &st.vals[col], t)
			if h.fatal != .None { return s, .Stop }
		}
	}
	return checker_step_plain(h, s, t)
}

@(private = "file")
sql_check_doc_row :: proc(h: ^Checker, doc: ^tape.Document, row_node: tape.Node_Index, vals: []Sql_Val, buf: ^[dynamic]u8, row_idx: int) -> bool {
	if doc.nodes[row_node].kind != .Object { return true }
	sql_vals_clear(vals, buf)
	defer sql_vals_clear(vals, buf)

	r := tape.Reader{doc = doc}
	it, p, err := tape.children(r, row_node, h.scratch, h.dups)
	if err != nil {
		h.fatal = .No_Memory
		return false
	}
	defer tape.destroy_children(&it)
	if p != .Found { return true }

	doc_bin_mode := format_bin_mode(doc.format)
	for {
		kn, vn, cp := tape.next_child(r, &it, h.dups)
		if cp != .Found { break }
		kt := tape.cell_key(r, it) if (kn == tape.NO_NODE && it.keys_n != 0) else doc.nodes[kn]
		kstr, owned, ok := doc_token_text(doc, kt, h.scratch)
		if !ok {
			h.fatal = .No_Memory
			return false
		}
		ci := sql_find_col(h.plan.sql_cols, kstr)
		if owned { delete(kstr, h.scratch) }
		if ci < 0 { continue }
		if h.dups == .Group && vals[ci].kind != .Unset { vals[ci] = {kind = .Other}; continue }
		vn_node := doc.nodes[vn]
		tok := tape.Token{lo = vn_node.lo, n = vn_node.n, kind = vn_node.kind, role = .Value, spelling = vn_node.spelling}
		sql_capture_token(h, doc.src, doc.format, doc.ext, doc_bin_mode, buf, &vals[ci], tok)
		if h.fatal != .None { return false }
	}
	return sql_eval_row_checks(h, vals, buf[:], doc.nodes[row_node].lo, row_idx)
}

@(private = "file")
sql_check_rows :: proc(h: ^Checker, src: $T) {
	IS_DOC :: T == rules.Node_Ref
	if len(h.plan.sql_checks) == 0 || h.fatal != .None { return }
	vals, verr := make([]Sql_Val, len(h.plan.sql_cols), h.scratch)
	if verr != nil {
		h.fatal = .No_Memory
		return
	}
	defer delete(vals, h.scratch)
	vals_buf := make([dynamic]u8, h.scratch)
	defer delete(vals_buf)

	if h.plan.sql_row_depth == 0 {
		when IS_DOC { _ = sql_check_doc_row(h, src.doc, src.node, vals, &vals_buf, -1) }
		else        { _ = sql_check_val_row(h, src, vals, &vals_buf, -1) }
		return
	}
	when IS_DOC {
		if src.doc.nodes[src.node].kind != .Array { return }
		r := tape.Reader{doc = src.doc}
		it, p, err := tape.children(r, src.node, h.scratch)
		if err != nil { h.fatal = .No_Memory; return }
		defer tape.destroy_children(&it)
		if p != .Found { return }
		for idx := 0; ; idx += 1 {
			_, ch, cp := tape.next_child(r, &it)
			if cp != .Found { break }
			if !sql_check_doc_row(h, src.doc, ch, vals, &vals_buf, idx) && (h.fatal != .None || h.sink == nil || h.quiet) { return }
		}
	} else {
		arr, is_arr := src.([]rules.Value)
		if !is_arr { return }
		for el, i in arr {
			if !sql_check_val_row(h, el, vals, &vals_buf, i) && (h.fatal != .None || h.sink == nil || h.quiet) { return }
		}
	}
}

@(private, cold)
sql_check_document :: #force_no_inline proc(h: ^Checker, doc: ^tape.Document, root_node: tape.Node_Index) {
	sql_check_rows(h, rules.Node_Ref{doc, root_node})
}

@(private = "file")
sql_capture_value :: proc(h: ^Checker, buf: ^[dynamic]u8, dst: ^Sql_Val, v: rules.Value) {
	if h.dups == .First && dst.kind != .Unset { return }
	dst^ = {}
	sbuf: [64]u8 = ---
	#partial switch x in v {
	case nil, rules.Null:
		dst.kind = .Null
	case bool:
		dst^ = {kind = .Bool, bool_val = x}
	case string:
		dst^ = {kind = .String, text = x}
	case i64:
		s := strconv.write_int(sbuf[:], x, 10)
		sql_store_copy(h, buf, dst, .Number, s)
	case u64:
		s := strconv.write_uint(sbuf[:], x, 10)
		sql_store_copy(h, buf, dst, .Number, s)
	case f64:
		s := strconv.write_float(sbuf[:], x, 'g', -1, 64, {})
		if spell.valid_decimal_text(s) {
			sql_store_copy(h, buf, dst, .Number, s)
		} else {
			dst.kind = .Other
		}
	case rules.Number_Text:
		if spell.valid_decimal_text(x.text) {
			sql_store_copy(h, buf, dst, .Number, x.text)
		} else {
			nbuf: [128]u8 = ---
			norm, norm_owned, nst := spell.normalize_decimal_text(x.text, nbuf[:], h.scratch)
			defer if norm_owned { delete(norm, h.scratch) }
			if nst == .Out_Of_Memory {
				h.fatal = .No_Memory
				return
			}
			if nst == .Ok && spell.valid_decimal_text(norm) {
				sql_store_copy(h, buf, dst, .Number, norm)
			} else {
				dst.kind = .Other
			}
		}
	case rules.Node_Ref:
		if x.doc != nil && uint(x.node) < uint(len(x.doc.nodes)) {
			n := x.doc.nodes[x.node]
			sql_capture_token(h, x.doc.src, x.doc.format, x.doc.ext, format_bin_mode(x.doc.format), buf, dst, {lo = n.lo, n = n.n, kind = n.kind, role = .Value, spelling = n.spelling})
		} else {
			dst.kind = .Other
		}
	case:
		dst.kind = .Other
	}
}

@(private = "file")
sql_check_val_row :: proc(h: ^Checker, v: rules.Value, vals: []Sql_Val, buf: ^[dynamic]u8, row_idx: int) -> bool {
	if ref, is_ref := v.(rules.Node_Ref); is_ref && ref.doc != nil && uint(ref.node) < uint(len(ref.doc.nodes)) {
		return sql_check_doc_row(h, ref.doc, ref.node, vals, buf, row_idx)
	}
	mems, is_obj := v.([]rules.Member_Value)
	if !is_obj { return true }
	sql_vals_clear(vals, buf)
	defer sql_vals_clear(vals, buf)

	for m in mems {
		ci := sql_find_col(h.plan.sql_cols, m.key)
		if ci < 0 { continue }
		if h.dups == .Group && vals[ci].kind != .Unset { vals[ci] = {kind = .Other}; continue }
		sql_capture_value(h, buf, &vals[ci], m.value)
		if h.fatal != .None { return false }
	}
	return sql_eval_row_checks(h, vals, buf[:], 0, row_idx)
}

@(private, cold)
sql_check_value :: #force_no_inline proc(h: ^Checker, v: rules.Value) {
	sql_check_rows(h, v)
}
