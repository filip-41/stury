package yaml

import "base:runtime"
import "core:bytes"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// YAML flow container deltas, inline formatting, comment scanning, and subtree reflow.

@(private)
has_yaml_comment :: proc "contextless" (t: []u8) -> bool #no_bounds_check {
	in_single, in_double := false, false
	for i := 0; i < len(t); i += 1 {
		c := t[i]
		if in_single {
			if c == '\'' {
				if i + 1 < len(t) && t[i + 1] == '\'' {
					i += 1
				} else {
					in_single = false
				}
			}
			continue
		}
		if in_double {
			if c == '\\' && i + 1 < len(t) {
				i += 1
			} else if c == '"' {
				in_double = false
			}
			continue
		}
		switch c {
		case '\'', '"':
			if i == 0 || kernel.is_ws(t[i - 1]) || is_flow_indicator(t[i - 1]) || t[i - 1] == ':' {
				if c == '\'' { in_single = true } else { in_double = true }
			}
		case '#':
			if i == 0 || kernel.is_ws(t[i - 1]) {
				return true
			}
		}
	}
	return false
}

@(private)
rewrite_flow_fragment :: proc(cx: ^Cx, t: []u8, sh: Text_Shape, spell_string := false, trim_cutset := " \t") -> (out: []u8, rewritten: bool, err: edit.Error) {
	parse_src := t
	if sh.head > 0 {
		pb := make([dynamic]u8, 0, len(t) + 4, cx.a) or_return
		append(&pb, "--- ") or_return
		append(&pb, ..t) or_return
		parse_src = pb[:]
	}
	doc, berr := build(parse_src, cx.spec, {format = cx.yaml_opts}, cx.a)
	orig_facts := doc.facts
	defer {
		doc.facts = orig_facts
		tape.destroy_document(&doc)
	}
	if berr != nil {
		if berr == runtime.Allocator_Error.Out_Of_Memory { return nil, false, runtime.Allocator_Error.Out_Of_Memory }
		return t, false, nil
	}
	if sh.head > 0 && len(orig_facts) > 0 {
		w := 0
		for f in orig_facts {
			if f.node == tape.ROOT && f.kind == .Directive { continue }
			orig_facts[w] = f
			w += 1
		}
		doc.facts = orig_facts[:w]
	}
	if spell_string {
		if root := doc.nodes[tape.ROOT]; root.kind == .String && len(doc.facts) == 0 {
			tk_tmp := edit.decode_node_text_tmp(&doc, tape.ROOT, cx.a) or_return
			spelled, ok, serr := spell_scalar_bytes(tk_tmp.text, Place{flow = true}, cx.a)
			if serr != nil { return nil, false, serr }
			if ok { return spelled, false, nil }
		}
	}
	text, dropped, werr := write(&doc, cx.spec, {format = cx.yaml_opts}, cx.a)
	if werr != nil {
		if werr == runtime.Allocator_Error.Out_Of_Memory { return nil, false, runtime.Allocator_Error.Out_Of_Memory }
		return t, false, nil
	}
	cx.dropped += dropped
	return bytes.trim_right(text, transmute([]u8)trim_cutset), true, nil
}

@(private)
flow_text :: proc(cx: ^Cx, at: u32, t: []u8, sh: Text_Shape) -> (out: []u8, err: edit.Error) {
	if (sh.form == .Inline || sh.form == .Lines) &&
		!has_yaml_comment(t) &&
		(len(t) == 0 || bytes.index_byte(transmute([]u8)string("\"'[{*"), t[0]) >= 0 || bytes.index_any(t, transmute([]u8)string(",[]{}")) < 0) {
		return t, nil
	}
	text, wrote := rewrite_flow_fragment(cx, t, sh, spell_string = true) or_return
	if !wrote || bytes.index_byte(text, '\n') < 0 { return text, nil }
	top := at
	for p := cx.parent[top]; p != u32(tape.NO_NODE) && (.Flow in cx.flags[p]); p = cx.parent[p] { top = p }
	from := yaml_line_start(cx.src, cx.lo[top])
	ind := 0
	for from + u64(ind) < u64(len(cx.src)) && cx.src[from + u64(ind)] == ' ' { ind += 1 }
	b := make([dynamic]u8, 0, len(text) + 16, cx.a) or_return
	put_lines(cx, &b, text, ind + 2) or_return
	if text[len(text) - 1] == '\n' { put_spaces_to(&b, ind + 2) or_return }
	return b[:], nil
}

@(private)
pair_text :: proc(cx: ^Cx, v: u32, t: []u8) -> (inner_out: []u8, ok: bool, err: edit.Error) {
	if cx.doc.nodes[v].kind != .Object || cx.flags[v] & {.Flow, .Bracket} != {.Flow} || has_yaml_comment(t) { return nil, false, nil }
	pair, perr := build(t, cx.spec, {format = cx.yaml_opts}, cx.a)
	defer tape.destroy_document(&pair)
	if perr == runtime.Allocator_Error.Out_Of_Memory { return nil, false, runtime.Allocator_Error.Out_Of_Memory }
	if perr != nil || pair.nodes[tape.ROOT].kind != .Object || tape.child_count(&pair, tape.ROOT, pair.nodes[tape.ROOT]) != 1 {
		return nil, false, nil
	}
	inner := bytes.trim_space(t[1:len(t) - 1]) if len(t) >= 2 && t[0] == '{' && t[len(t) - 1] == '}' else t
	wrapped := make([dynamic]u8, 0, len(inner) + 2, cx.a) or_return
	append(&wrapped, '[') or_return; append(&wrapped, ..inner) or_return; append(&wrapped, ']') or_return
	seq, serr := build(wrapped[:], cx.spec, {format = cx.yaml_opts}, cx.a)
	defer tape.destroy_document(&seq)
	if serr == runtime.Allocator_Error.Out_Of_Memory { return nil, false, runtime.Allocator_Error.Out_Of_Memory }
	if serr != nil || tape.child_count(&seq, tape.ROOT, seq.nodes[tape.ROOT]) != 1 { return nil, false, nil }
	first, _ := tape.element(tape.Reader{doc = &seq}, tape.ROOT, 0)
	pa, _, ea := write(&pair, cx.spec, {format = cx.yaml_opts}, cx.a)
	if ea == runtime.Allocator_Error.Out_Of_Memory { return nil, false, runtime.Allocator_Error.Out_Of_Memory }
	pb, _, eb := write(&seq, cx.spec, {node = first, format = cx.yaml_opts}, cx.a)
	if eb == runtime.Allocator_Error.Out_Of_Memory { return nil, false, runtime.Allocator_Error.Out_Of_Memory }
	return inner, ea == nil && eb == nil && string(pa) == string(pb), nil
}

@(private = "file")
flow_eol_comment_end :: proc(cx: ^Cx, h: edit.Handle, n: ^edit.Edit_Node, c: u32, from, bound: u64, allow_eol: bool) -> (end_pos: u64, reflowed: bool, err: edit.Error) {
	src := cx.src
	q := from
	for q < bound && (src[q] == ' ' || src[q] == '\t') { q += 1 }
	if q >= bound || src[q] != '#' { return 0, false, nil }
	if !allow_eol {
		if !cx.opts.reflow { return 0, false, edit.refuse(.Layout_Reflow_Needed, "flow collection comment conflicts with reorder", q) }
		emit_yaml_reflow(cx, h, c) or_return
		return 0, true, nil
	}
	end_c := q + 1
	for end_c < bound && src[end_c] != '\n' && src[end_c] != '\r' { end_c += 1 }
	return end_c, false, nil
}

@(private)
regroup_flow :: proc(cx: ^Cx, h: edit.Handle, n: ^edit.Edit_Node, c: u32, items: []Item, removed: []bool, d: ^edit.Container_Delta, has_order: bool) -> edit.Error {
	src, c_lo, c_hi := cx.src, cx.lo[c], cx.hi[c]
	if c_hi < c_lo + 2 { return edit.refuse(.Bad_Handle, "cannot locate flow container bounds", c_lo) }
	is_obj, num_base := cx.doc.nodes[c].kind == .Object, len(items)
	inner_lo, inner_hi := c_lo + 1, c_hi - 1

	ins_n := len(d.inserted_members) if is_obj else len(d.inserted_elems)
	ins_texts := make([][]u8, ins_n, cx.a) or_return
	ins_ats := make([]int, ins_n, cx.a) or_return
	probed: edit.Sibling_Style
	have_probed := false
	for i in 0 ..< ins_n {
		raw_val := d.inserted_members[i].value if is_obj else d.inserted_elems[i].value
		raw_at := d.inserted_members[i].at if is_obj else d.inserted_elems[i].at
		if inserted_has_comment(cx, raw_val) {
			return edit.refuse(.Unspellable_Value, "a comment on an inserted value cannot be spelled inside a YAML flow collection")
		}
		if cn, cok := edit.get_node(cx.ov, raw_val); cok && cn.state == .Replaced && cn.val.kind == .String {
			if st, _ := edit.explicit_style(cn); st == .None && !have_probed {
				probed = yaml_probe_style(cx, c, num_base == 0)
				have_probed = true
			}
		}
		t := trim_break(spell_inserted_value(cx, raw_val, yaml_quote_to_style(probed.quote) if have_probed else .None) or_return)
		ft := flow_text(cx, c, t, shape_text(cx, t)) or_return
		if is_obj {
			k := spell_key(d.inserted_members[i].key, true, cx.a) or_return
			b := make([dynamic]u8, 0, len(k) + len(ft) + 2, cx.a) or_return
			append(&b, ..k) or_return; append(&b, ": ") or_return; append(&b, ..ft) or_return
			ins_texts[i] = b[:]
		} else {
			ins_texts[i] = ft
		}
		ins_ats[i] = num_base if raw_at < 0 || raw_at > num_base else raw_at
	}

	multiline := bytes.index_byte(src[c_lo:c_hi], '\n') >= 0
	last_surv := -1
	for r, k in removed { if !r { last_surv = k } }
	if last_surv < 0 && ins_n == 0 {
		has_comment := false
		if num_base == 0 {
			has_comment = scan_hash_comment(src, inner_lo, inner_hi) >= 0
		} else {
			has_comment = scan_hash_comment(src, inner_lo, items[0].start) >= 0
			for k := 0; !has_comment && k < num_base; k += 1 {
				next_lo := items[k + 1].start if k + 1 < num_base else inner_hi
				has_comment = scan_hash_comment(src, items[k].end, next_lo) >= 0
			}
		}
		if has_comment {
			if !cx.opts.reflow { return edit.refuse(.Layout_Reflow_Needed, "clearing commented flow collection requires reflow", c_lo) }
			return emit_yaml_reflow(cx, h, c)
		}
		edit.push_splice(cx.splices, inner_lo, inner_hi, nil, tape.Node_Index(c)) or_return; return nil
	}

	if num_base == 0 {
		if scan_hash_comment(src, inner_lo, inner_hi) >= 0 {
			if !cx.opts.reflow { return edit.refuse(.Layout_Reflow_Needed, "inserting into commented flow collection requires reflow", c_lo) }
			return emit_yaml_reflow(cx, h, c)
		}
		emit_texts := ins_texts
		if has_order {
			ordered := make([][]u8, len(d.order), cx.a) or_return
			for raw, pos in d.order { ordered[pos] = ins_texts[int(raw)] }
			emit_texts = ordered
		}
		close_indent := yaml_line_indent(src, c_lo)
		b := make([dynamic]u8, 0, 64, cx.a) or_return
		for txt, i in emit_texts {
			if i > 0 {
				if multiline { append(&b, ',') or_return } else { append(&b, ", ") or_return }
			}
			if multiline { append(&b, cx.eol) or_return; append(&b, close_indent) or_return; append(&b, "  ") or_return }
			append(&b, ..txt) or_return
		}
		if multiline { append(&b, cx.eol) or_return; append(&b, close_indent) or_return }
		edit.push_splice(cx.splices, inner_lo, inner_hi, b[:], tape.Node_Index(c)) or_return; return nil
	}

	sep := detect_flow_sep(src, items)
	item_lines := yaml_first_on_line(src, items[0].start)
	item_indent := yaml_line_indent(src, items[0].start)

	if has_order {
		item_lo := make([]u64, num_base, cx.a) or_return
		item_hi := make([]u64, num_base, cx.a) or_return
		on_own_line := make([]bool, num_base, cx.a) or_return
		item_has_eol_cmt := make([]bool, num_base, cx.a) or_return
		one_per_line := multiline && item_lines && yaml_first_on_line(src, inner_hi)
		eol_indent := item_indent
		for it, k in items {
			own := multiline && yaml_first_on_line(src, it.start)
			on_own_line[k] = own
			if !own {
				one_per_line = false
			} else if len(eol_indent) == 0 {
				eol_indent = yaml_line_indent(src, it.start)
			}
		}
		if multiline && len(eol_indent) == 0 {
			eol_indent = string(yaml_line_indent(src, c_lo))
		}
		open_next := edit.next_line(src, c_lo)
		for it, k in items {
			if !on_own_line[k] {
				item_lo[k] = it.start
				continue
			}
			bound := edit.next_line(src, items[k - 1].end) if k > 0 else open_next
			head_lo, _ := edit.comment_head(src, yaml_line_start(src, it.start), bound)
			item_lo[k] = head_lo
		}
		for it, k in items {
			ilo, ihi := item_lo[k], it.end
			next_bound := item_lo[k + 1] if k + 1 < num_base else inner_hi
			comma_pos := scan_flow_comma(src, ihi, next_bound)
			allow_eol := edit.line_start(src, next_bound) > edit.line_start(src, ihi)
			if comma_pos >= 0 || !removed[k] || allow_eol {
				start_c := u64(comma_pos) + 1 if comma_pos >= 0 else ihi
				if end_c, ref := flow_eol_comment_end(cx, h, n, c, start_c, next_bound, allow_eol) or_return; ref {
					return nil
				} else if end_c > 0 {
					ihi = end_c
					item_has_eol_cmt[k] = true
				}
			}
			prev_end := item_hi[k - 1] if k > 0 else inner_lo
			if scan_hash_comment(src, prev_end, ilo) >= 0 || scan_hash_comment(src, ihi, next_bound) >= 0 {
				if !cx.opts.reflow { return edit.refuse(.Layout_Reflow_Needed, "flow collection comment conflicts with reorder", ilo) }
				return emit_yaml_reflow(cx, h, c)
			}
			item_hi[k] = ihi
		}

		moves := make([dynamic]edit.Move, 0, len(d.order) * 3, cx.a) or_return
		comma_slice := transmute([]u8)string(",")
		for raw, pos in d.order {
			k := int(raw)
			if pos > 0 {
				prev_k := int(d.order[pos - 1])
				prev_has_eol := prev_k < num_base && item_has_eol_cmt[prev_k]
				cur_has_own_indent := k < num_base && on_own_line[k]
				sb := make([dynamic]u8, 0, 16, cx.a) or_return
				if one_per_line {
					append(&sb, cx.eol) or_return
				} else if prev_has_eol || item_lines {
					append(&sb, cx.eol) or_return
					if !cur_has_own_indent {
						append(&sb, eol_indent) or_return
					}
				} else if ins_n == 0 && pos < num_base {
					sp := scan_flow_comma(src, items[pos - 1].end, items[pos].start)
					gap := src[u64(sp) + 1 : items[pos].start] if sp >= 0 else nil
					if sp >= 0 && bytes.index_any(gap, {'\n', '\r'}) < 0 && scan_hash_comment(src, u64(sp) + 1, items[pos].start) < 0 {
						append(&sb, ..gap) or_return
					} else {
						append(&sb, ' ') or_return
					}
				} else if ci := bytes.index_byte(transmute([]u8)sep, ','); ci >= 0 {
					append(&sb, sep[ci + 1:]) or_return
				} else {
					append(&sb, ' ') or_return
				}
				append(&moves, edit.Move{text = sb[:], written = true}) or_return
			} else if item_lines && !one_per_line && k < num_base && !on_own_line[k] && len(eol_indent) > 0 {
				// First slot starts at line start (`item_lo[0]`); keep moved mid-line items indented.
				edit.push_move_str(&moves, eol_indent, cx.a) or_return
			}
			want_comma := pos + 1 < len(d.order)
			if k < num_base {
				it := items[k]
				move_lo := item_lo[k]
				// Strip leading line-indent when moving a commentless own-line item onto an inline slot (pos == 0 or after `, `).
				prev_k := int(d.order[pos - 1]) if pos > 0 else -1
				prev_eol := prev_k >= 0 && prev_k < num_base && item_has_eol_cmt[prev_k]
				inline_dest := !one_per_line && ((pos == 0 && !item_lines) || (pos > 0 && !item_lines && !prev_eol))
				if inline_dest && on_own_line[k] && move_lo == yaml_line_start(src, it.start) {
					move_lo = it.start
				}
				cp := scan_flow_comma(src, it.end, item_hi[k])
				if cp >= 0 && !want_comma {
					append(&moves, edit.Move{lo = move_lo, hi = u64(cp)}) or_return
					if u64(cp) + 1 < item_hi[k] { append(&moves, edit.Move{lo = u64(cp) + 1, hi = item_hi[k]}) or_return }
				} else if cp < 0 && want_comma {
					append(&moves, edit.Move{lo = move_lo, hi = it.end}) or_return
					append(&moves, edit.Move{text = comma_slice, written = true}) or_return
					if it.end < item_hi[k] { append(&moves, edit.Move{lo = it.end, hi = item_hi[k]}) or_return }
				} else {
					append(&moves, edit.Move{lo = move_lo, hi = item_hi[k]}) or_return
				}
			} else {
				txt := ins_texts[k - num_base]
				tb := make([dynamic]u8, 0, len(txt) + len(item_indent) + 1, cx.a) or_return
				if one_per_line { append(&tb, item_indent) or_return }
				append(&tb, ..txt) or_return
				if want_comma { append(&tb, ',') or_return }
				append(&moves, edit.Move{text = tb[:], written = true}) or_return
			}
		}
		span_hi := item_hi[num_base - 1]
		if tc := scan_flow_comma(src, span_hi, inner_hi); tc >= 0 { span_hi = u64(tc) + 1 }
		last_k := int(d.order[len(d.order) - 1])
		if last_k < num_base && item_has_eol_cmt[last_k] && span_hi < u64(len(src)) && src[span_hi] != '\n' && src[span_hi] != '\r' {
			eb := make([dynamic]u8, 0, len(cx.eol) + len(eol_indent), cx.a) or_return
			append(&eb, cx.eol) or_return
			append(&eb, eol_indent) or_return
			append(&moves, edit.Move{text = eb[:], written = true}) or_return
		}
		append(cx.splices, edit.Splice{lo = item_lo[0], hi = span_hi, moves = moves[:], seq = len(cx.splices), base_node = tape.Node_Index(c)}) or_return
		return nil
	}

	slots := make([][dynamic]int, num_base + 1, cx.a) or_return
	for ins_i in 0 ..< ins_n {
		slot := num_base
		for k := ins_ats[ins_i]; k < num_base; k += 1 {
			if !removed[k] { slot = k; break }
		}
		if slots[slot].allocator.procedure == nil { slots[slot] = make([dynamic]int, 0, 2, cx.a) or_return }
		append(&slots[slot], ins_i) or_return
	}
	has_tail_ins := len(slots[num_base]) > 0

	for k in 0 ..< num_base {
		if !removed[k] { continue }
		it := items[k]
		prev_bound := items[k - 1].end if k > 0 else inner_lo
		bound := items[k + 1].start if k + 1 < num_base else inner_hi
		is_after_last := k == last_surv + 1 && !has_tail_ins
		if is_after_last {
			if cp := scan_flow_comma(src, items[last_surv].end, it.start); cp >= 0 {
				edit.push_splice(cx.splices, u64(cp), u64(cp) + 1, nil, tape.Node_Index(c)) or_return
			}
		}
		del_lo, del_hi := it.start, it.end
		on_own := multiline && yaml_first_on_line(src, del_lo)
		if last_surv >= 0 && on_own {
			head_lo, head_hash := edit.comment_head(src, yaml_line_start(src, del_lo), prev_bound)
			if head_lo < yaml_line_start(src, del_lo) { del_lo = head_hash }
		}
		if k < last_surv || has_tail_ins || (!has_tail_ins && last_surv >= 0 && k > last_surv && k < num_base - 1) {
			if cp := scan_flow_comma(src, del_hi, bound); cp >= 0 {
				if scan_hash_comment(src, del_hi, u64(cp)) >= 0 {
					if !cx.opts.reflow { return edit.refuse(.Layout_Reflow_Needed, "flow deletion hits comment before comma", del_hi) }
					return emit_yaml_reflow(cx, h, c)
				}
				del_hi = u64(cp) + 1
			}
		}
		if on_own {
			q := del_hi
			for q < bound && (src[q] == ' ' || src[q] == '\t') { q += 1 }
			if q < bound && src[q] == '#' {
				for q < bound && src[q] != '\n' && src[q] != '\r' { q += 1 }
			}
			for q < bound && (src[q] == ' ' || src[q] == '\t' || src[q] == '\r') { q += 1 }
			if q < bound && src[q] == '\n' { del_lo, del_hi = yaml_line_start(src, del_lo), q + 1 }
		} else {
			for del_hi < bound && (src[del_hi] == ' ' || src[del_hi] == '\t') { del_hi += 1 }
			if del_hi < bound && src[del_hi] == '#' {
				if bytes.index_any(src[it.end:del_hi], {'\n', '\r'}) < 0 {
					for del_hi < bound && src[del_hi] != '\n' && src[del_hi] != '\r' { del_hi += 1 }
				} else {
					if !cx.opts.reflow { return edit.refuse(.Layout_Reflow_Needed, "flow deletion hits comment", del_hi) }
					return emit_yaml_reflow(cx, h, c)
				}
			}
			if is_after_last && last_surv >= 0 {
				if cp := scan_flow_comma(src, items[last_surv].end, it.start); cp >= 0 && u64(cp) + 1 <= del_lo && scan_hash_comment(src, u64(cp) + 1, del_lo) < 0 {
					del_lo = u64(cp) + 1
				}
			}
		}
		edit.push_splice(cx.splices, del_lo, del_hi, nil, tape.Node_Index(c)) or_return
	}

	for k in 0 ..< num_base {
		if len(slots[k]) == 0 { continue }
		b := make([dynamic]u8, 0, 64, cx.a) or_return
		for ins_i in slots[k] {
			append(&b, ..ins_texts[ins_i]) or_return
			if item_lines { append(&b, ',') or_return; append(&b, cx.eol) or_return; append(&b, item_indent) or_return } else { append(&b, sep) or_return }
		}
		edit.push_splice(cx.splices, items[k].start, items[k].start, b[:], tape.Node_Index(c)) or_return
	}

	if has_tail_ins {
		b := make([dynamic]u8, 0, 64, cx.a) or_return
		ins_pos := inner_hi
		use_lines := item_lines
		lead_comma := false
		first_sep := sep
		trail_eol := false
		if last_surv >= 0 {
			ls := items[last_surv]
			next_bound := items[last_surv + 1].start if last_surv + 1 < num_base else inner_hi
			existing_comma := scan_flow_comma(src, ls.end, next_bound)
			if existing_comma >= 0 {
				if item_lines {
					next_nl := edit.next_line(src, u64(existing_comma) + 1)
					if next_nl <= inner_hi {
						ins_pos = next_nl
						trail_eol = true
					} else {
						use_lines = false
						ins_pos = u64(existing_comma) + 1
						first_sep = " "
					}
				} else {
					ins_pos = u64(existing_comma) + 1
					first_sep = " "
				}
			} else if item_lines && scan_hash_comment(src, ls.end, next_bound) >= 0 {
				next_nl := edit.next_line(src, ls.end)
				if next_nl <= inner_hi {
					edit.push_splice(cx.splices, ls.end, ls.end, transmute([]u8)string(","), tape.Node_Index(c)) or_return
					ins_pos = next_nl
					trail_eol = true
				} else {
					if !cx.opts.reflow { return edit.refuse(.Layout_Reflow_Needed, "flow tail insert hits inline comment", ls.end) }
					return emit_yaml_reflow(cx, h, c)
				}
			} else {
				ins_pos = ls.end
				lead_comma = true
			}
		} else {
			use_lines = item_lines && yaml_first_on_line(src, inner_hi)
			ins_pos = yaml_line_start(src, inner_hi) if use_lines else inner_hi
			first_sep = ""
			trail_eol = use_lines
		}
		for ins_i, idx in slots[num_base] {
			if use_lines {
				if lead_comma {
					append(&b, ',') or_return; append(&b, cx.eol) or_return
				} else if idx > 0 {
					append(&b, ',') or_return; append(&b, cx.eol) or_return
				}
				append(&b, item_indent) or_return
			} else {
				if lead_comma {
					append(&b, sep) or_return
				} else if idx > 0 {
					append(&b, sep) or_return
				} else if len(first_sep) > 0 {
					append(&b, first_sep) or_return
				}
			}
			append(&b, ..ins_texts[ins_i]) or_return
		}
		if trail_eol { append(&b, cx.eol) or_return }
		edit.push_splice(cx.splices, ins_pos, ins_pos, b[:], tape.Node_Index(c)) or_return
	}
	return nil
}

@(private = "file")
detect_flow_sep :: proc(src: []u8, items: []Item) -> string {
	if len(items) >= 2 {
		gap := src[items[0].end:items[1].start]
		if bytes.index_byte(gap, '#') < 0 && bytes.index_byte(gap, '\n') < 0 && bytes.index_byte(gap, ',') >= 0 { return string(gap) }
	}
	return ", "
}

@(private = "file")
scan_flow_comma :: proc "contextless" (src: []u8, lo, hi: u64) -> i64 #no_bounds_check {
	for p := lo; p < hi; {
		if src[p] == ',' { return i64(p) }
		if src[p] == '#' && (p == 0 || kernel.is_ws(src[p - 1])) {
			for p < hi && src[p] != '\n' { p += 1 }
		} else {
			p += 1
		}
	}
	return -1
}

@(private)
scan_hash_comment :: proc "contextless" (src: []u8, lo, hi: u64) -> i64 #no_bounds_check {
	for p := lo; p < hi; p += 1 {
		if src[p] == '#' && (p == lo || p == 0 || kernel.is_ws(src[p - 1])) { return i64(p) }
	}
	return -1
}

@(private)
emit_yaml_reflow :: proc(cx: ^Cx, h: edit.Handle, c: u32, keep_flow := false) -> edit.Error {
	if _, merr := map_insert(&cx.reflowed, c, struct{}{}); merr != nil { return merr }
	mark_dead_subtree(cx, c)
	tmp_doc := edit.materialize_subtree(cx.ov, h, tape.NO_NODE, {flags = {.Dedup_Keys, .Include_Root_Comments} if (c == u32(tape.ROOT)) else {.Dedup_Keys}}, cx.a) or_return
	orig_facts := tmp_doc.facts
	defer {
		tmp_doc.facts = orig_facts
		tape.destroy_document(&tmp_doc)
	}
	if c != u32(tape.ROOT) && (.Alias not_in cx.flags[c]) && len(orig_facts) > 0 {
		strip_anchor, strip_tag := false, false
		for bf in tape.facts_of(cx.doc, tape.Node_Index(c)) {
			if bf.kind == .Anchor { strip_anchor = true }
			if bf.kind == .Tag { strip_tag = true }
		}
		if strip_anchor || strip_tag {
			w := 0
			for f in orig_facts {
				if f.node == tape.ROOT && ((strip_anchor && f.kind == .Anchor) || (strip_tag && f.kind == .Tag)) { continue }
				orig_facts[w] = f
				w += 1
			}
			tmp_doc.facts = orig_facts[:w]
		}
	}

	step_ind := u8(0) if keep_flow else (u8(cx.opts.indent) if cx.opts.indent > 0 else 2)
	encoded, dropped, werr := write(&tmp_doc, cx.spec, {indent = step_ind, format = cx.yaml_opts}, cx.a)
	if werr != nil { return convert_write_error(werr) }
	cx.dropped += dropped

	if c == u32(tape.ROOT) && cx.parent[c] == u32(tape.NO_NODE) {
		edit.push_splice(cx.splices, 0, u64(len(cx.src)), encoded, tape.ROOT, full_rewalk = true, rewritten = true) or_return; return nil
	}
	t := trim_break(encoded)
	if len(t) >= 4 && string(t[:3]) == "---" && (t[3] == ' ' || t[3] == '\n') {
		t = t[4:]
	}
	before_len := len(cx.splices)
	place(cx, c, t, shape_text(cx, t), false) or_return
	mark_splices_rewritten(cx, before_len, clear_subtree = true)
	return nil
}

