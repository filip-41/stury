package edit

import "base:runtime"
import "core:bytes"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"

// Format-agnostic sibling style probing (bounded K = 16 scan with dups = .Group),
// trailing-comma detection, contiguous alignment detection, and pure tape item spans.

@(private = "file")
PROBE_SIBLING_LIMIT :: 16
@(private = "file")
ALIGN_WINDOW :: 32

Style_Syntax_Flag :: enum u8 {
	C_Comments,
	Hash_Comments,
	Semi_Comments,
	Quote_Styles,
	Align_Eq,
	Align_Colon,
	Default_No_Indent,
	Trim_Sel_Comma,
	Value_Splice,
	Markup,
	Block_Section,
	Bang_Comments,
	Dash_Comments,
}

Style_Syntax :: bit_set[Style_Syntax_Flag; u16]

Quote_Style :: enum u8 { Default, Double, Single, Plain }

Sibling_Style :: struct {
	eol:            string,
	indent_char:    u8,
	indent_width:   u8,
	compact:        bool,
	quote:          Quote_Style,
	key_quote:      Quote_Style,
	trailing_comma: bool,
	align_col:      int,
}

Style_Item :: struct {
	kn, vn:     tape.Node_Index,
	k_lo, k_hi: u64,
	v_lo, v_hi: u64,
	item_lo:    u64,
	item_hi:    u64,
	is_member:  bool,
}

Style_Spec :: struct {
	syntax:          Style_Syntax,
	json_rules:      bool,
	yaml_rules:      bool,
	toml_rules:      bool,
	hcl_rules:       bool,
	html_rules:      bool,
	trail_comma_all: bool,
	trail_comma_fn:  proc "contextless" (doc: ^tape.Document, vn: tape.Node_Index) -> bool,
	indent_override: u8,
	tab_override:    bool,
}

@(private = "file")
Indent_Sample :: struct {
	tab:   bool,
	width: u8,
	dist:  u64,
}

@(private = "file")
Quote_Votes :: struct {
	double_cnt: int,
	single_cnt: int,
	plain_cnt:  int,
	nearest:    Quote_Style,
	near_dist:  u64,
}

@(private = "file")
is_hws :: #force_inline proc "contextless" (b: u8) -> bool { return b == ' ' || b == '\t' }

utf8_cols :: proc "contextless" (b: []u8) -> int {
	cols, i := 0, 0
	for i < len(b) {
		i += 1
		for i < len(b) && (b[i] & 0xc0) == 0x80 {
			i += 1
		}
		cols += 1
	}
	return cols
}

line_byte_col :: proc "contextless" (src: []u8, pos: u64) -> int {
	return utf8_cols(src[line_start(src, pos):min(pos, u64(len(src)))])
}

has_comment_bytes :: proc "contextless" (b: []u8, syn: Style_Syntax) -> bool {
	has_dash := false
	if .Dash_Comments in syn {
		for i := 0; i + 1 < len(b); i += 1 {
			if b[i] == '-' && b[i + 1] == '-' {
				has_dash = true
				break
			}
		}
	}
	return (.C_Comments in syn && bytes.index_byte(b, '/') >= 0) ||
		(.Hash_Comments in syn && bytes.index_byte(b, '#') >= 0) ||
		(.Semi_Comments in syn && bytes.index_byte(b, ';') >= 0) ||
		(.Bang_Comments in syn && bytes.index_byte(b, '!') >= 0) ||
		has_dash
}

item_span_for_child :: proc(doc: ^tape.Document, spec: Style_Spec, kn, vn: tape.Node_Index) -> (Style_Item, bool) {
	vlo, vhi, vok := node_byte_span(doc, vn)
	if !vok {
		if spec.html_rules && doc.nodes[vn].kind == .Object && tape.child_count(doc, vn, doc.nodes[vn]) > 0 {
			vlo, vhi, vok = 0, u64(len(doc.src)), true
		} else {
			return {}, false
		}
	}
	it := Style_Item{kn = kn, vn = vn, v_lo = vlo, v_hi = vhi, item_lo = vlo, item_hi = vhi, is_member = kn != tape.NO_NODE}
	if kn != tape.NO_NODE && !tape.is_doc_text_key(doc, doc.nodes[kn]) {
		if klo, khi, kok := node_byte_span(doc, kn); kok && khi > klo {
			it.k_lo, it.k_hi, it.item_lo, it.item_hi = klo, khi, min(klo, vlo), max(khi, vhi)
		}
	}
	if .Markup in spec.syntax && it.item_lo > 0 && doc.src[it.item_lo - 1] == '<' {
		it.item_lo -= 1
	}
	if .Block_Section in spec.syntax && doc.nodes[vn].kind == .Object && tape.style(doc, vn) == .Block {
		p := line_start(doc.src, it.item_lo)
		for p < u64(len(doc.src)) && is_hws(doc.src[p]) {
			p += 1
		}
		if p < u64(len(doc.src)) && doc.src[p] == '[' {
			it.item_lo = p
		}
	}
	return it, true
}

// O(tail_bytes) backwards check from `c_hi - 1` without scanning container children.
container_has_trailing_comma :: proc "contextless" (doc: ^tape.Document, spec: Style_Spec, vn: tape.Node_Index) -> (has_comma, valid_sample: bool) {
	src := doc.src
	nd := doc.nodes[vn]
	if nd.kind < .Array || tape.child_count(doc, vn, nd) <= 0 {
		return false, false
	}
	st := tape.style(doc, vn)
	if (spec.yaml_rules && st != .Flow) ||
		(spec.hcl_rules && (st == .Block || st == .Implicit)) ||
		(spec.toml_rules && (st == .Block || st == .Dotted || st == .Implicit)) {
		return false, false
	}
	c_lo, c_hi, cok := node_byte_span(doc, vn)
	if !cok || c_hi <= c_lo + 2 || c_hi > u64(len(src)) || (src[c_hi - 1] != ']' && src[c_hi - 1] != '}') {
		return false, false
	}
	syn := spec.syntax
	p := c_hi - 1
	limit := c_lo + 1
	for p > limit {
		b := src[p - 1]
		if kernel.is_ws(b) {
			p -= 1
			continue
		}
		if b == ',' {
			return true, true
		}
		if p >= limit + 2 && b == ']' && .Dash_Comments in syn {
			// Skip Lua `--[=[...]=]` block comment backwards.
			eq := u64(0)
			q := p - 2
			for q >= limit && src[q] == '=' {
				eq += 1
				q -= 1
			}
			if q >= limit && src[q] == ']' {
				found := false
				for r := q - 1; r >= limit + 2; r -= 1 {
					if src[r] == '[' && src[r - 1] == '-' && src[r - 2] == '-' {
						if r + eq + 1 < p {
							ok_open := true
							for k := u64(0); k < eq; k += 1 {
								if src[r + 1 + k] != '=' { ok_open = false; break }
							}
							if ok_open && src[r + eq + 1] == '[' {
								p = r - 2
								found = true
								break
							}
						}
					}
				}
				if found { continue }
			}
		}
		if p >= limit + 2 && b == '/' && src[p - 2] == '*' && .C_Comments in syn {
			found := false
			for q := p - 2; q > limit; q -= 1 {
				if src[q - 1] == '/' && src[q] == '*' {
					p = q - 1
					found = true
					break
				}
			}
			if found { continue }
		}
		ls := line_start(src, p - 1)
		if ls >= limit && ls < p {
			line := src[ls:p]
			c_at := -1
			if .Hash_Comments in syn {
				c_at = bytes.index_byte(line, '#')
			}
			if c_at < 0 && .Dash_Comments in syn {
				in_q: u8 = 0
				for idx := 0; idx < len(line); idx += 1 {
					ch := line[idx]
					if in_q != 0 {
						if ch == '\\' && idx + 1 < len(line) {
							idx += 1
						} else if ch == in_q {
							in_q = 0
						}
						continue
					}
					if ch == '"' || ch == '\'' {
						in_q = ch
					} else if ch == '-' && idx + 1 < len(line) && line[idx + 1] == '-' {
						c_at = idx
						break
					}
				}
			}
			if c_at < 0 && .C_Comments in syn {
				for idx := 0; idx + 1 < len(line); idx += 1 {
					if line[idx] == '/' && line[idx + 1] == '/' {
						c_at = idx
						break
					}
				}
			}
			if c_at >= 0 {
				p = ls + u64(c_at)
				continue
			}
		}
		break
	}
	return false, true
}

@(private = "file")
record_quote_vote :: proc "contextless" (v: ^Quote_Votes, q: Quote_Style, dist: u64) {
	if q == .Default {
		return
	}
	#partial switch q {
	case .Double: v.double_cnt += 1
	case .Single: v.single_cnt += 1
	case .Plain:  v.plain_cnt += 1
	}
	if v.nearest == .Default || dist < v.near_dist {
		v.nearest = q
		v.near_dist = dist
	}
}

@(private = "file")
pick_quote_vote :: proc "contextless" (v: Quote_Votes) -> Quote_Style {
	best_cnt := 0
	best := Quote_Style.Default
	if v.double_cnt > best_cnt {
		best_cnt = v.double_cnt
		best = .Double
	}
	if v.single_cnt > best_cnt || (v.single_cnt == best_cnt && best_cnt > 0 && v.nearest == .Single) {
		best_cnt = v.single_cnt
		best = .Single
	}
	if v.plain_cnt > best_cnt || (v.plain_cnt == best_cnt && best_cnt > 0 && v.nearest == .Plain) {
		best = .Plain
	}
	return best
}

// Bounded +/- 2 KiB scan around `pos` so minified single-line files never scan O(N).
@(private = "file")
detect_local_eol :: proc "contextless" (src: []u8, pos: u64) -> (string, bool) {
	n := len(src)
	p := int(min(pos, u64(len(src))))
	lo := max(0, p - 2048)
	hi := min(n, p + 2048)
	for i := p; i > lo; i -= 1 {
		if src[i - 1] == '\n' {
			return ("\r\n" if i >= 2 && src[i - 2] == '\r' else "\n"), true
		}
	}
	for i := p; i < hi; i += 1 {
		if src[i] == '\n' {
			return ("\r\n" if i > 0 && src[i - 1] == '\r' else "\n"), true
		}
	}
	return "\n", false
}

@(private = "file")
add_indent_sample :: proc(samples: ^[PROBE_SIBLING_LIMIT]Indent_Sample, count: ^int, parent_ind, child_ind: []u8, spec: Style_Spec, dist: u64) {
	if count^ >= PROBE_SIBLING_LIMIT || len(child_ind) <= len(parent_ind) || !bytes.has_prefix(child_ind, parent_ind) {
		return
	}
	delta := child_ind[len(parent_ind):]
	if delta[0] == '\t' {
		if spec.yaml_rules || len(delta) > 8 {
			return
		}
		for b in delta {
			if b != '\t' { return }
		}
	} else if delta[0] == ' ' && len(delta) <= 16 {
		for b in delta {
			if b != ' ' { return }
		}
	} else {
		return
	}
	samples[count^] = {tab = delta[0] == '\t', width = u8(len(delta)), dist = dist}
	count^ += 1
}

@(private = "file")
allows_trailing_comma :: proc "contextless" (doc: ^tape.Document, spec: Style_Spec, vn: tape.Node_Index) -> bool {
	if spec.trail_comma_fn != nil {
		return spec.trail_comma_fn(doc, vn)
	}
	if spec.trail_comma_all {
		return true
	}
	if spec.yaml_rules || spec.hcl_rules {
		return tape.style(doc, vn) == .Flow
	}
	if spec.toml_rules {
		return doc.nodes[vn].kind == .Array
	}
	return false
}

@(private = "file")
sample_trailing_comma :: proc "contextless" (doc: ^tape.Document, spec: Style_Spec, vn: tape.Node_Index, trail_yes, trail_no: ^int) {
	if allows_trailing_comma(doc, spec, vn) {
		if hc, vs := container_has_trailing_comma(doc, spec, vn); vs {
			if hc { trail_yes^ += 1 } else { trail_no^ += 1 }
		}
	}
}

@(private = "file")
node_quote_style :: proc "contextless" (doc: ^tape.Document, spec: Style_Spec, idx: tape.Node_Index) -> Quote_Style {
	if idx == tape.NO_NODE || uint(idx) >= uint(len(doc.nodes)) || .Quote_Styles not_in spec.syntax {
		return .Default
	}
	nd := doc.nodes[idx]
	if nd.kind != .String && nd.kind != .Plain {
		return .Default
	}
	st := tape.style(doc, idx)
	if spec.json_rules && st != .Plain && st != .Single && st != .Double && nd.lo > 0 && nd.lo <= u64(len(doc.src)) {
		q := doc.src[nd.lo - 1]
		return .Single if q == '\'' else (.Double if q == '"' else (.Plain if nd.kind == .String else .Default))
	}
	#partial switch st {
	case .Plain:  return .Plain
	case .Single: return .Single
	case .Double: return .Double
	case .None:   if spec.yaml_rules && nd.kind == .Plain { return .Plain }
	}
	return .Default
}

@(private = "file")
collect_sibling_window :: proc(doc: ^tape.Document, spec: Style_Spec, container: tape.Node_Index, lo, hi: u64, allocator: runtime.Allocator, before_ring, after_buf: []Style_Item) -> (before_cnt, before_head, after_cnt: int) {
	rd := tape.Reader{doc = doc}
	c, p, cerr := tape.children(rd, container, allocator, .Group)
	if cerr != nil {
		return 0, 0, 0
	}
	defer tape.destroy_children(&c)
	if p != .Found {
		return 0, 0, 0
	}
	b_cap := len(before_ring)
	a_cap := len(after_buf)
	for {
		kn, vn, np := tape.next_child(rd, &c, .Group)
		if np != .Found {
			break
		}
		it, ok := item_span_for_child(doc, spec, kn, vn)
		if !ok || (it.item_lo < hi && it.item_hi > lo) {
			continue
		}
		if it.item_hi <= lo {
			before_ring[before_head] = it
			before_head = (before_head + 1) % b_cap
			if before_cnt < b_cap {
				before_cnt += 1
			}
		} else {
			after_buf[after_cnt] = it
			after_cnt += 1
			if after_cnt >= a_cap {
				break
			}
		}
	}
	return
}

@(private = "file")
probe_container_siblings :: proc(
	doc: ^tape.Document, spec: Style_Spec, container: tape.Node_Index, eff_lo, eff_hi: u64,
	allocator: runtime.Allocator, probed: ^int, ind_samples: ^[PROBE_SIBLING_LIMIT]Indent_Sample, ind_cnt: ^int,
	val_quotes, key_quotes: ^Quote_Votes, trail_yes, trail_no, crlf_cnt, lf_cnt: ^int, is_direct_parent: bool,
) {
	if probed^ >= PROBE_SIBLING_LIMIT || uint(container) >= uint(len(doc.nodes)) || doc.nodes[container].kind < .Array {
		return
	}
	src := doc.src
	p_lo, _, has_p := node_byte_span(doc, container)
	p_ind := transmute([]u8)line_indent(src, p_lo) if has_p else nil

	before_ring: [PROBE_SIBLING_LIMIT]Style_Item
	after_buf: [PROBE_SIBLING_LIMIT]Style_Item
	before_cnt, before_head, after_cnt := collect_sibling_window(doc, spec, container, eff_lo, eff_hi, allocator, before_ring[:], after_buf[:])
	b_rem := before_cnt
	b_idx := (before_head + PROBE_SIBLING_LIMIT - 1) % PROBE_SIBLING_LIMIT
	a_idx := 0
	for probed^ < PROBE_SIBLING_LIMIT && (b_rem > 0 || a_idx < after_cnt) {
		pick: Style_Item
		if b_rem > 0 && (a_idx >= after_cnt || (eff_lo - before_ring[b_idx].item_hi) <= (after_buf[a_idx].item_lo - eff_hi)) {
			pick = before_ring[b_idx]
			b_idx = (b_idx + PROBE_SIBLING_LIMIT - 1) % PROBE_SIBLING_LIMIT
			b_rem -= 1
		} else {
			pick = after_buf[a_idx]
			a_idx += 1
		}
		probed^ += 1
		dist := (eff_lo - pick.item_hi) if pick.item_hi <= eff_lo else ((pick.item_lo - eff_hi) if pick.item_lo >= eff_hi else 0)
		if eol, eok := detect_local_eol(src, pick.item_lo); eok {
			if len(eol) == 2 { crlf_cnt^ += 1 } else { lf_cnt^ += 1 }
		}
		if has_p && (container != tape.ROOT || spec.json_rules) && first_on_line(src, pick.item_lo) && (container == tape.ROOT || line_start(src, pick.item_lo) > line_start(src, p_lo)) {
			add_indent_sample(ind_samples, ind_cnt, p_ind, transmute([]u8)line_indent(src, pick.item_lo), spec, dist)
		}
		if pick.is_member {
			record_quote_vote(key_quotes, node_quote_style(doc, spec, pick.kn), dist)
		}

		vnd := doc.nodes[pick.vn]
		if vnd.kind < .Array {
			record_quote_vote(val_quotes, node_quote_style(doc, spec, pick.vn), dist)
			continue
		}
		sample_trailing_comma(doc, spec, pick.vn, trail_yes, trail_no)
		crd := tape.Reader{doc = doc}
		cc, cp, ccerr := tape.children(crd, pick.vn, allocator, .Group)
		if ccerr != nil {
			continue
		}
		if cp == .Found {
			s_ind := transmute([]u8)line_indent(src, pick.item_lo)
			sampled_ind := false
			for _ in 0 ..< 4 {
				ckn, cvn, cnp := tape.next_child(crd, &cc, .Group)
				if cnp != .Found {
					break
				}
				cit, cok := item_span_for_child(doc, spec, ckn, cvn)
				if !cok {
					continue
				}
				if !sampled_ind && first_on_line(src, cit.item_lo) && line_start(src, cit.item_lo) > line_start(src, pick.item_lo) {
					add_indent_sample(ind_samples, ind_cnt, s_ind, transmute([]u8)line_indent(src, cit.item_lo), spec, dist)
					sampled_ind = true
				}
				if cit.is_member {
					record_quote_vote(key_quotes, node_quote_style(doc, spec, cit.kn), dist)
				}
				if doc.nodes[cvn].kind < .Array {
					record_quote_vote(val_quotes, node_quote_style(doc, spec, cit.vn), dist)
				} else if !sampled_ind && is_direct_parent {
					grd := tape.Reader{doc = doc}
					if gc, gp, gerr := tape.children(grd, cvn, allocator, .Group); gerr == nil {
						if gp == .Found {
							if gkn, gvn, gnp := tape.next_child(grd, &gc, .Group); gnp == .Found {
								if git, gok := item_span_for_child(doc, spec, gkn, gvn); gok && first_on_line(src, git.item_lo) && line_start(src, git.item_lo) > line_start(src, cit.item_lo) {
									add_indent_sample(ind_samples, ind_cnt, transmute([]u8)line_indent(src, cit.item_lo), transmute([]u8)line_indent(src, git.item_lo), spec, dist)
									sampled_ind = true
								}
							}
						}
						tape.destroy_children(&gc)
					}
				}
			}
		}
		tape.destroy_children(&cc)
	}
}

// Bounded +/- 32 sibling window alignment detection around `targets` using `dups = .Group`.
detect_alignment_run :: proc(doc: ^tape.Document, spec: Style_Spec, cur: tape.Node_Index, targets: []Style_Item, allocator: runtime.Allocator) -> int {
	syn := spec.syntax
	if len(targets) == 0 || syn & {.Align_Eq, .Align_Colon} == {} || uint(cur) >= uint(len(doc.nodes)) || doc.nodes[cur].kind != .Object {
		return 0
	}
	is_eq_lang := .Align_Eq in syn
	src := doc.src
	before_ring: [ALIGN_WINDOW]Style_Item
	after_buf: [ALIGN_WINDOW]Style_Item
	before_cnt, before_head, after_cnt := collect_sibling_window(doc, spec, cur, targets[0].item_lo, targets[len(targets) - 1].item_hi, allocator, before_ring[:], after_buf[:])
	if before_cnt == 0 && after_cnt == 0 {
		return 0
	}

	has_blank :: proc "contextless" (s: []u8, a, b: u64) -> bool {
		nls := 0
		for i := int(a); i < int(b); i += 1 {
			if s[i] == '\n' {
				nls += 1
				if nls >= 2 { return true }
			} else if !kernel.is_ws(s[i]) {
				nls = 0
			}
		}
		return false
	}
	Col_Hit :: struct {
		col:       int,
		key_end:   int,
		count:     int,
		extra_ws:  bool,
		diff_keys: bool,
	}
	hits: [16]Col_Hit
	hit_n := 0
	record_sib :: proc "contextless" (src: []u8, syn: Style_Syntax, is_eq_lang: bool, it: Style_Item, hits: ^[16]Col_Hit, hit_n: ^int) {
		if !it.is_member || it.k_hi == 0 || it.k_hi >= it.v_lo || bytes.index_byte(src[it.k_lo:it.v_lo], '\n') >= 0 || has_comment_bytes(src[it.k_hi:it.v_lo], syn) {
			return
		}
		sep := it.k_hi
		want := u8('=') if is_eq_lang else u8(':')
		for sep < it.v_lo && src[sep] != want {
			sep += 1
		}
		if sep >= it.v_lo || src[sep] != want {
			return
		}
		col := line_byte_col(src, sep if is_eq_lang else it.v_lo)
		if col <= 0 {
			return
		}
		key_end := line_byte_col(src, it.k_hi)
		extra_ws := int(sep - it.k_hi) >= 2 if is_eq_lang else int(it.v_lo - sep) >= 3
		for i in 0 ..< hit_n^ {
			if hits[i].col == col {
				hits[i].count += 1
				hits[i].extra_ws ||= extra_ws
				hits[i].diff_keys ||= (key_end != hits[i].key_end)
				return
			}
		}
		if hit_n^ < len(hits^) {
			hits[hit_n^] = {col = col, key_end = key_end, extra_ws = extra_ws, count = 1}
			hit_n^ += 1
		}
	}

	next_lo := targets[0].item_lo
	next_mem := targets[0].is_member
	b_idx := (before_head + ALIGN_WINDOW - 1) % ALIGN_WINDOW
	for _ in 0 ..< before_cnt {
		sib := before_ring[b_idx]
		b_idx = (b_idx + ALIGN_WINDOW - 1) % ALIGN_WINDOW
		if !sib.is_member || !next_mem || has_blank(src, sib.item_hi, next_lo) || line_start(src, sib.item_lo) == line_start(src, next_lo) {
			break
		}
		record_sib(src, syn, is_eq_lang, sib, &hits, &hit_n)
		next_lo = sib.item_lo
		next_mem = sib.is_member
	}
	prev_hi := targets[len(targets) - 1].item_hi
	prev_lo := targets[len(targets) - 1].item_lo
	prev_mem := targets[len(targets) - 1].is_member
	for a_i in 0 ..< after_cnt {
		sib := after_buf[a_i]
		if !sib.is_member || !prev_mem || has_blank(src, prev_hi, sib.item_lo) || line_start(src, prev_lo) == line_start(src, sib.item_lo) {
			break
		}
		record_sib(src, syn, is_eq_lang, sib, &hits, &hit_n)
		prev_hi = sib.item_hi
		prev_lo = sib.item_lo
		prev_mem = sib.is_member
	}
	best_col, best_cnt := 0, 1
	for i in 0 ..< hit_n {
		if h := hits[i]; h.count >= 2 && h.extra_ws && (is_eq_lang || h.diff_keys) && h.count > best_cnt {
			best_cnt = h.count
			best_col = h.col
		}
	}
	return best_col
}

// Probes sibling style (EOL, indentation, quote style, trailing comma, alignment) around `[eff_lo, eff_hi)`.
probe_sibling_style :: proc(
	doc: ^tape.Document, spec: Style_Spec, cur: tape.Node_Index, ancestors: []tape.Node_Index,
	targets: []Style_Item, eff_lo, eff_hi: u64, allocator: runtime.Allocator,
) -> (st: Sibling_Style) {
	st.eol = detect_eol(doc.src)
	probed, ind_cnt, trail_yes, trail_no, crlf_cnt, lf_cnt := 0, 0, 0, 0, 0, 0
	ind_samples: [PROBE_SIBLING_LIMIT]Indent_Sample
	val_quotes, key_quotes: Quote_Votes

	probe_container_siblings(doc, spec, cur, eff_lo, eff_hi, allocator, &probed, &ind_samples, &ind_cnt, &val_quotes, &key_quotes, &trail_yes, &trail_no, &crlf_cnt, &lf_cnt, true)
	for i := len(ancestors) - 1; i >= 0 && probed < PROBE_SIBLING_LIMIT; i -= 1 {
		probe_container_siblings(doc, spec, ancestors[i], eff_lo, eff_hi, allocator, &probed, &ind_samples, &ind_cnt, &val_quotes, &key_quotes, &trail_yes, &trail_no, &crlf_cnt, &lf_cnt, false)
	}
	if crlf_cnt > lf_cnt {
		st.eol = "\r\n"
	} else if lf_cnt > crlf_cnt {
		st.eol = "\n"
	} else if leol, ok := detect_local_eol(doc.src, eff_lo); ok {
		st.eol = leol
	}
	if ind_cnt > 0 {
		best_idx, best_votes := 0, 0
		for i in 0 ..< ind_cnt {
			votes := 0
			for j in 0 ..< ind_cnt {
				if ind_samples[j].tab == ind_samples[i].tab && ind_samples[j].width == ind_samples[i].width {
					votes += 1
				}
			}
			if votes > best_votes || (votes == best_votes && ind_samples[i].dist < ind_samples[best_idx].dist) {
				best_votes = votes
				best_idx = i
			}
		}
		st.indent_char = '\t' if ind_samples[best_idx].tab else ' '
		st.indent_width = ind_samples[best_idx].width
	} else if spec.tab_override && !spec.yaml_rules {
		st.indent_char = '\t'
		st.indent_width = 1
	} else if spec.indent_override > 0 {
		st.indent_char = ' '
		st.indent_width = spec.indent_override
	} else {
		st.indent_char = ' '
		st.indent_width = 0 if .Default_No_Indent in spec.syntax else 2
	}

	if spec.json_rules && ind_cnt == 0 && spec.indent_override == 0 && !spec.tab_override {
		st.compact = true
	}
	st.quote = pick_quote_vote(val_quotes)
	st.key_quote = pick_quote_vote(key_quotes)
	if trail_yes == 0 && trail_no == 0 {
		for it in targets {
			if doc.nodes[it.vn].kind >= .Array {
				sample_trailing_comma(doc, spec, it.vn, &trail_yes, &trail_no)
			}
		}
	}
	if trail_yes > 0 || trail_no > 0 {
		st.trailing_comma = trail_yes >= trail_no
	}
	st.align_col = detect_alignment_run(doc, spec, cur, targets, allocator)
	return st
}
