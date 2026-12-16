package engine

import "base:runtime"
import "core:bytes"
import "core:unicode/utf8"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_write "stury:lib/ops/write"

// Sibling style probing (bounded K = 16 scan with dups = .Group), contiguous alignment
// detection, and compact post-`write()` quote / trailing-comma / inline-wrap passes.

@(private)
PROBE_SIBLING_LIMIT :: 16
@(private = "file")
ALIGN_WINDOW :: 32

@(private)
Range_Syntax_Flag :: enum u8 {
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
}

@(private)
Range_Syntax :: bit_set[Range_Syntax_Flag; u16]

@(private, rodata)
RANGE_SYNTAX := #partial [Family]Range_Syntax{
	.Json   = {.C_Comments, .Quote_Styles, .Align_Colon, .Trim_Sel_Comma, .Value_Splice},
	.Yaml   = {.Hash_Comments, .Quote_Styles, .Align_Colon, .Value_Splice},
	.Toml   = {.Hash_Comments, .Quote_Styles, .Align_Eq, .Default_No_Indent, .Trim_Sel_Comma, .Block_Section},
	.Hcl    = {.C_Comments, .Hash_Comments, .Align_Eq, .Trim_Sel_Comma},
	.Ini    = {.Hash_Comments, .Semi_Comments, .Align_Eq, .Default_No_Indent, .Block_Section},
	.Dotenv = {.Hash_Comments, .Default_No_Indent},
	.Xml    = {.Markup},
	.Html   = {.Markup},
}

@(private)
Range_Quote_Style :: enum u8 { Default, Double, Single, Plain }

@(private)
Range_Style :: struct {
	eol:            string,
	indent_char:    u8,
	indent_width:   u8,
	has_indent:     bool,
	compact:        bool,
	quote:          Range_Quote_Style,
	has_quote:      bool,
	key_quote:      Range_Quote_Style,
	has_key_quote:  bool,
	trailing_comma: bool,
	has_trailing:   bool,
	align_col:      int,
	align_is_op:    bool,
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
	nearest:    Range_Quote_Style,
	near_dist:  u64,
}

@(private)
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

@(private)
line_byte_col :: proc "contextless" (src: []u8, pos: u64) -> int {
	return utf8_cols(src[edit.line_start(src, pos):min(pos, u64(len(src)))])
}

// Advances past a quoted token at `pos` (`src[pos]` is `"` or `'`), returning the index of the closing quote (or `len(src)`).
@(private)
scan_quote_close :: proc "contextless" (src: []u8, pos: int, fam: Family, interp_depth := 0) -> int {
	q := src[pos]
	j := pos + 1
	for j < len(src) {
		if src[j] == '\\' && (q == '"' || fam == .Json) && j + 1 < len(src) {
			j += 2
			continue
		}
		if q == '\'' && fam == .Yaml && j + 1 < len(src) && src[j] == '\'' && src[j + 1] == '\'' {
			j += 2
			continue
		}
		if fam == .Hcl && q == '"' && interp_depth < 128 && (src[j] == '$' || src[j] == '%') && j + 1 < len(src) {
			if src[j + 1] == src[j] && j + 2 < len(src) && src[j + 2] == '{' {
				j += 2
				continue
			}
			if src[j + 1] == '{' {
				j += 2
				depth := 1
				for j < len(src) && depth > 0 {
					if nxt, sk := skip_comment_in_buf(src, j, .Hcl); sk {
						j = nxt
						continue
					}
					if src[j] == '"' {
						end := scan_quote_close(src, j, .Hcl, interp_depth + 1)
						j = min(len(src), end + 1)
						continue
					}
					if src[j] == '{' {
						depth += 1
					} else if src[j] == '}' {
						depth -= 1
					}
					j += 1
				}
				continue
			}
		}
		if src[j] == q {
			return j
		}
		j += 1
	}
	return len(src)
}

// Advances past a TOML `"""..."""` or `'''...'''` multiline literal (handling 4/5-quote closing runs).
@(private)
scan_toml_multiline_close :: proc "contextless" (src: []u8, pos: int) -> int {
	q := src[pos]
	j := pos + 3
	for j < len(src) {
		if q == '"' && src[j] == '\\' && j + 1 < len(src) {
			j += 2
			continue
		}
		if j + 2 < len(src) && src[j] == q && src[j + 1] == q && src[j + 2] == q {
			j += 3
			extra := 0
			for extra < 2 && j < len(src) && src[j] == q {
				j += 1
				extra += 1
			}
			return j
		}
		j += 1
	}
	return len(src)
}

@(private = "file")
can_start_quote :: proc "contextless" (src: []u8, pos: int, fam: Family, in_flow: bool) -> bool {
	if pos == 0 {
		return true
	}
	prev := src[pos - 1]
	if fam == .Yaml {
		if prev == '\n' || prev == '\r' {
			return true
		}
		if is_hws(prev) {
			k := pos - 1
			for k > 0 && is_hws(src[k - 1]) {
				k -= 1
			}
			if k == 0 || src[k - 1] == '\n' || src[k - 1] == '\r' {
				return true
			}
			ch := src[k - 1]
			if ch == ':' || ch == ',' || ch == '[' || ch == '{' || ch == '?' {
				return true
			}
			if ch == '-' {
				return k == 1 || is_ascii_ws(src[k - 2]) || src[k - 2] == '[' || src[k - 2] == ',' || src[k - 2] == '?' || src[k - 2] == ':'
			}
			// Allow YAML `&anchor` / `!tag` property tokens before a quoted scalar.
			t := k - 1
			for t > 0 && !is_ascii_ws(src[t - 1]) && src[t - 1] != '[' && src[t - 1] != '{' && src[t - 1] != ',' {
				t -= 1
			}
			tok := src[t:k]
			if (tok[0] == '&' && len(tok) >= 2) || tok[0] == '!' {
				return t == 0 || is_ascii_ws(src[t - 1]) || src[t - 1] == '[' || src[t - 1] == '{' || src[t - 1] == ',' || src[t - 1] == ':'
			}
			return false
		}
		if !in_flow {
			return false
		}
		return prev == '[' || prev == '{' || prev == ',' || prev == ':'
	}
	if is_ascii_ws(prev) {
		return true
	}
	return prev == '[' || prev == '{' || prev == ',' || prev == ':' || (fam == .Toml && (prev == '=' || prev == '.'))
}

@(private = "file")
skip_comment_in_buf :: proc "contextless" (src: []u8, i: int, fam: Family) -> (next: int, skipped: bool) {
	syn := RANGE_SYNTAX[fam]
	b := src[i]
	if .C_Comments in syn && i + 1 < len(src) && b == '/' {
		if src[i + 1] == '/' {
			nl := bytes.index_byte(src[i:], '\n')
			return (i + nl) if nl >= 0 else len(src), true
		}
		if src[i + 1] == '*' {
			for j := i + 2; j + 1 < len(src); j += 1 {
				if src[j] == '*' && src[j + 1] == '/' {
					return j + 2, true
				}
			}
			return len(src), true
		}
	}
	if .Hash_Comments in syn && b == '#' {
		nl := bytes.index_byte(src[i:], '\n')
		return (i + nl) if nl >= 0 else len(src), true
	}
	return i, false
}

// Skips an HCL2 `<<EOF` / `<<-EOF` heredoc through its closing marker line (including trailing newline).
@(private)
skip_hcl_heredoc :: proc "contextless" (src: []u8, i: int) -> (next: int, matched: bool) {
	if i + 2 >= len(src) || src[i] != '<' || src[i + 1] != '<' {
		return i, false
	}
	p := i + 2
	indented := false
	if src[p] == '-' {
		indented = true
		p += 1
	}
	m_lo := p
	for p < len(src) {
		c := src[p]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-' {
			p += 1
		} else {
			break
		}
	}
	if p == m_lo {
		return i, false
	}
	marker := src[m_lo:p]
	for p < len(src) && is_hws(src[p]) {
		p += 1
	}
	if p >= len(src) {
		return i, false
	}
	if src[p] == '\r' && p + 1 < len(src) && src[p + 1] == '\n' {
		p += 2
	} else if src[p] == '\n' {
		p += 1
	} else {
		return i, false
	}
	for p < len(src) {
		ls := p
		le := ls
		for le < len(src) && src[le] != '\n' {
			le += 1
		}
		ce := le - 1 if (le > ls && src[le - 1] == '\r') else le
		line := src[ls:ce]
		if indented {
			s := 0
			for s < len(line) && is_hws(line[s]) {
				s += 1
			}
			line = line[s:]
		}
		next_pos := (le + 1) if le < len(src) else le
		if len(line) == len(marker) && string(line) == string(marker) {
			return next_pos, true
		}
		p = next_pos
	}
	return len(src), true
}

// Skips a YAML `|` / `>` block scalar header and its entire indented body cleanly.
@(private = "file")
skip_yaml_block_scalar :: proc "contextless" (src: []u8, i: int) -> (next: int, matched: bool) {
	if i > 0 && !is_ascii_ws(src[i - 1]) {
		return i, false
	}
	nl := bytes.index_byte(src[i:], '\n')
	if nl < 0 {
		return i, false
	}
	hdr_end := i + nl
	ce := hdr_end - 1 if (hdr_end > i && src[hdr_end - 1] == '\r') else hdr_end
	p := i + 1
	for p < ce && ((src[p] >= '0' && src[p] <= '9') || src[p] == '+' || src[p] == '-') {
		p += 1
	}
	for p < ce && is_hws(src[p]) {
		p += 1
	}
	if p < ce && src[p] != '#' {
		return i, false
	}
	if i == 0 {
		return len(src), true
	}
	hdr_ind := len(edit.line_indent(src, u64(i)))
	last_end := hdr_end + 1
	pos := hdr_end + 1
	for pos < len(src) {
		nl2 := bytes.index_byte(src[pos:], '\n')
		le := (pos + nl2) if nl2 >= 0 else len(src)
		ce2 := le - 1 if (le > pos && src[le - 1] == '\r') else le
		sp := 0
		for pos + sp < ce2 && src[pos + sp] == ' ' {
			sp += 1
		}
		if pos + sp < ce2 {
			if sp <= hdr_ind {
				break
			}
			last_end = (le + 1) if nl2 >= 0 else le
		}
		if nl2 < 0 {
			break
		}
		pos = le + 1
	}
	return last_end, true
}

@(private = "file")
record_quote_vote :: proc "contextless" (v: ^Quote_Votes, q: Range_Quote_Style, dist: u64) {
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
pick_quote_vote :: proc "contextless" (v: Quote_Votes) -> (Range_Quote_Style, bool) {
	best_cnt := 0
	best := Range_Quote_Style.Default
	if v.double_cnt > best_cnt {
		best_cnt = v.double_cnt
		best = .Double
	}
	if v.single_cnt > best_cnt || (v.single_cnt == best_cnt && best_cnt > 0 && v.nearest == .Single) {
		best_cnt = v.single_cnt
		best = .Single
	}
	if v.plain_cnt > best_cnt || (v.plain_cnt == best_cnt && best_cnt > 0 && v.nearest == .Plain) {
		best_cnt = v.plain_cnt
		best = .Plain
	}
	return best, best_cnt > 0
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
add_indent_sample :: proc(samples: ^[PROBE_SIBLING_LIMIT]Indent_Sample, count: ^int, parent_ind, child_ind: []u8, fam: Family, dist: u64) {
	if count^ >= PROBE_SIBLING_LIMIT || len(child_ind) <= len(parent_ind) || !bytes.has_prefix(child_ind, parent_ind) {
		return
	}
	delta := child_ind[len(parent_ind):]
	if delta[0] == '\t' {
		if fam == .Yaml || len(delta) > 8 {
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

@(private)
node_allows_trailing_comma :: proc "contextless" (doc: ^tape.Document, id: Format_Id, fam: Family, node: tape.Node_Index) -> bool {
	nd := doc.nodes[node]
	st := tape.style(doc, node)
	#partial switch fam {
	case .Json: return id == .Jsonc || id == .Json5
	case .Yaml: return st == .Flow
	case .Toml: return nd.kind == .Array || id == .Toml_1_1
	case .Hcl:  return st == .Flow
	}
	return false
}

@(private = "file")
sample_trailing_comma :: proc "contextless" (doc: ^tape.Document, id: Format_Id, fam: Family, vn: tape.Node_Index, trail_yes, trail_no: ^int) {
	if node_allows_trailing_comma(doc, id, fam, vn) {
		if hc, vs := container_has_trailing_comma(doc, fam, vn); vs {
			if hc { trail_yes^ += 1 } else { trail_no^ += 1 }
		}
	}
}

// O(tail_bytes) backwards check from `c_hi - 1` without scanning container children.
@(private)
container_has_trailing_comma :: proc "contextless" (doc: ^tape.Document, fam: Family, vn: tape.Node_Index) -> (has_comma, valid_sample: bool) {
	src := doc.src
	nd := doc.nodes[vn]
	if nd.kind < .Array || tape.child_count(doc, vn, nd) <= 0 {
		return false, false
	}
	st := tape.style(doc, vn)
	if (fam == .Yaml && st != .Flow) || (fam == .Hcl && (st == .Block || st == .Implicit)) || (fam == .Toml && (st == .Block || st == .Dotted || st == .Implicit)) {
		return false, false
	}
	c_lo, c_hi, cok := edit.node_byte_span(doc, vn)
	if !cok || c_hi <= c_lo + 2 || c_hi > u64(len(src)) || (src[c_hi - 1] != ']' && src[c_hi - 1] != '}') {
		return false, false
	}
	syn := RANGE_SYNTAX[fam]
	p := c_hi - 1
	limit := c_lo + 1
	for p > limit {
		b := src[p - 1]
		if is_ascii_ws(b) {
			p -= 1
			continue
		}
		if b == ',' {
			return true, true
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
		ls := edit.line_start(src, p - 1)
		if ls >= limit && ls < p {
			line := src[ls:p]
			c_at := -1
			if .Hash_Comments in syn {
				c_at = bytes.index_byte(line, '#')
			}
			if c_at < 0 && .C_Comments in syn {
				for idx := 0; idx + 1 < len(line); idx += 1 {
					if line[idx] == '/' && line[idx + 1] == '/' { c_at = idx; break }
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
node_quote_style :: proc "contextless" (doc: ^tape.Document, fam: Family, idx: tape.Node_Index) -> Range_Quote_Style {
	if idx == tape.NO_NODE || uint(idx) >= uint(len(doc.nodes)) || .Quote_Styles not_in RANGE_SYNTAX[fam] {
		return .Default
	}
	nd := doc.nodes[idx]
	if nd.kind != .String && nd.kind != .Plain {
		return .Default
	}
	st := tape.style(doc, idx)
	if fam == .Json && st != .Plain && st != .Single && st != .Double && nd.lo > 0 && nd.lo <= u64(len(doc.src)) {
		q := doc.src[nd.lo - 1]
		return .Single if q == '\'' else (.Double if q == '"' else (.Plain if nd.kind == .String else .Default))
	}
	#partial switch st {
	case .Plain:  return .Plain
	case .Single: return .Single
	case .Double: return .Double
	case .None:   if fam == .Yaml && nd.kind == .Plain { return .Plain }
	}
	return .Default
}

@(private = "file")
collect_sibling_window :: proc(doc: ^tape.Document, fam: Family, container: tape.Node_Index, lo, hi: u64, allocator: runtime.Allocator, before_ring, after_buf: []Range_Item) -> (before_cnt, before_head, after_cnt: int) {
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
		it, ok := item_span_for_child(doc, fam, kn, vn)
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
	doc: ^tape.Document, id: Format_Id, fam: Family, container: tape.Node_Index, eff_lo, eff_hi: u64,
	allocator: runtime.Allocator, probed: ^int, ind_samples: ^[PROBE_SIBLING_LIMIT]Indent_Sample, ind_cnt: ^int,
	val_quotes, key_quotes: ^Quote_Votes, trail_yes, trail_no, crlf_cnt, lf_cnt: ^int, is_direct_parent: bool,
) {
	if probed^ >= PROBE_SIBLING_LIMIT || uint(container) >= uint(len(doc.nodes)) || doc.nodes[container].kind < .Array {
		return
	}
	src := doc.src
	p_lo, _, has_p := edit.node_byte_span(doc, container)
	p_ind := transmute([]u8)edit.line_indent(src, p_lo) if has_p else nil

	before_ring: [PROBE_SIBLING_LIMIT]Range_Item
	after_buf: [PROBE_SIBLING_LIMIT]Range_Item
	before_cnt, before_head, after_cnt := collect_sibling_window(doc, fam, container, eff_lo, eff_hi, allocator, before_ring[:], after_buf[:])
	b_rem := before_cnt
	b_idx := (before_head + PROBE_SIBLING_LIMIT - 1) % PROBE_SIBLING_LIMIT
	a_idx := 0
	for probed^ < PROBE_SIBLING_LIMIT && (b_rem > 0 || a_idx < after_cnt) {
		pick: Range_Item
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
		if has_p && (container != tape.ROOT || fam == .Json) && edit.first_on_line(src, pick.item_lo) && (container == tape.ROOT || edit.line_start(src, pick.item_lo) > edit.line_start(src, p_lo)) {
			add_indent_sample(ind_samples, ind_cnt, p_ind, transmute([]u8)edit.line_indent(src, pick.item_lo), fam, dist)
		}
		if pick.is_member {
			record_quote_vote(key_quotes, node_quote_style(doc, fam, pick.kn), dist)
		}

		vnd := doc.nodes[pick.vn]
		if vnd.kind < .Array {
			record_quote_vote(val_quotes, node_quote_style(doc, fam, pick.vn), dist)
			continue
		}
		sample_trailing_comma(doc, id, fam, pick.vn, trail_yes, trail_no)
		crd := tape.Reader{doc = doc}
		cc, cp, ccerr := tape.children(crd, pick.vn, allocator, .Group)
		if ccerr != nil {
			continue
		}
		if cp == .Found {
			s_ind := transmute([]u8)edit.line_indent(src, pick.item_lo)
			sampled_ind := false
			for _ in 0 ..< 4 {
				ckn, cvn, cnp := tape.next_child(crd, &cc, .Group)
				if cnp != .Found {
					break
				}
				cit, cok := item_span_for_child(doc, fam, ckn, cvn)
				if !cok {
					continue
				}
				if !sampled_ind && edit.first_on_line(src, cit.item_lo) && edit.line_start(src, cit.item_lo) > edit.line_start(src, pick.item_lo) {
					add_indent_sample(ind_samples, ind_cnt, s_ind, transmute([]u8)edit.line_indent(src, cit.item_lo), fam, dist)
					sampled_ind = true
				}
				if cit.is_member {
					record_quote_vote(key_quotes, node_quote_style(doc, fam, cit.kn), dist)
				}
				if doc.nodes[cvn].kind < .Array {
					record_quote_vote(val_quotes, node_quote_style(doc, fam, cit.vn), dist)
				} else if !sampled_ind && is_direct_parent {
					grd := tape.Reader{doc = doc}
					if gc, gp, gerr := tape.children(grd, cvn, allocator, .Group); gerr == nil {
						if gp == .Found {
							if gkn, gvn, gnp := tape.next_child(grd, &gc, .Group); gnp == .Found {
								if git, gok := item_span_for_child(doc, fam, gkn, gvn); gok && edit.first_on_line(src, git.item_lo) && edit.line_start(src, git.item_lo) > edit.line_start(src, cit.item_lo) {
									add_indent_sample(ind_samples, ind_cnt, transmute([]u8)edit.line_indent(src, cit.item_lo), transmute([]u8)edit.line_indent(src, git.item_lo), fam, dist)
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
@(private = "file")
detect_alignment_run :: proc(doc: ^tape.Document, fam: Family, cur: tape.Node_Index, targets: []Range_Item, allocator: runtime.Allocator) -> (int, bool) {
	syn := RANGE_SYNTAX[fam]
	if len(targets) == 0 || syn & {.Align_Eq, .Align_Colon} == {} || uint(cur) >= uint(len(doc.nodes)) || doc.nodes[cur].kind != .Object {
		return 0, false
	}
	is_eq_lang := .Align_Eq in syn
	src := doc.src
	before_ring: [ALIGN_WINDOW]Range_Item
	after_buf: [ALIGN_WINDOW]Range_Item
	before_cnt, before_head, after_cnt := collect_sibling_window(doc, fam, cur, targets[0].item_lo, targets[len(targets) - 1].item_hi, allocator, before_ring[:], after_buf[:])
	if before_cnt == 0 && after_cnt == 0 {
		return 0, false
	}

	has_blank :: proc "contextless" (s: []u8, a, b: u64) -> bool {
		nls := 0
		for i := int(a); i < int(b); i += 1 {
			if s[i] == '\n' {
				nls += 1
				if nls >= 2 { return true }
			} else if !is_ascii_ws(s[i]) {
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
	record_sib :: proc "contextless" (src: []u8, fam: Family, is_eq_lang: bool, it: Range_Item, hits: ^[16]Col_Hit, hit_n: ^int) {
		if !it.is_member || it.k_hi == 0 || it.k_hi >= it.v_lo || bytes.index_byte(src[it.k_lo:it.v_lo], '\n') >= 0 || has_comment_bytes(src[it.k_hi:it.v_lo], fam) {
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
		if !sib.is_member || !next_mem || has_blank(src, sib.item_hi, next_lo) || edit.line_start(src, sib.item_lo) == edit.line_start(src, next_lo) {
			break
		}
		record_sib(src, fam, is_eq_lang, sib, &hits, &hit_n)
		next_lo = sib.item_lo
		next_mem = sib.is_member
	}
	prev_hi := targets[len(targets) - 1].item_hi
	prev_lo := targets[len(targets) - 1].item_lo
	prev_mem := targets[len(targets) - 1].is_member
	for a_i in 0 ..< after_cnt {
		sib := after_buf[a_i]
		if !sib.is_member || !prev_mem || has_blank(src, prev_hi, sib.item_lo) || edit.line_start(src, prev_lo) == edit.line_start(src, sib.item_lo) {
			break
		}
		record_sib(src, fam, is_eq_lang, sib, &hits, &hit_n)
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
	return best_col, best_col > 0 && is_eq_lang
}

@(private)
probe_sibling_style :: proc(
	doc: ^tape.Document, id: Format_Id, fam: Family, cur: tape.Node_Index, ancestors: []tape.Node_Index,
	targets: []Range_Item, eff_lo, eff_hi: u64, wopts: ops_write.Options, allocator: runtime.Allocator,
) -> (st: Range_Style) {
	st.eol = edit.detect_eol(doc.src)
	probed, ind_cnt, trail_yes, trail_no, crlf_cnt, lf_cnt := 0, 0, 0, 0, 0, 0
	ind_samples: [PROBE_SIBLING_LIMIT]Indent_Sample
	val_quotes, key_quotes: Quote_Votes

	probe_container_siblings(doc, id, fam, cur, eff_lo, eff_hi, allocator, &probed, &ind_samples, &ind_cnt, &val_quotes, &key_quotes, &trail_yes, &trail_no, &crlf_cnt, &lf_cnt, true)
	for i := len(ancestors) - 1; i >= 0 && probed < PROBE_SIBLING_LIMIT; i -= 1 {
		probe_container_siblings(doc, id, fam, ancestors[i], eff_lo, eff_hi, allocator, &probed, &ind_samples, &ind_cnt, &val_quotes, &key_quotes, &trail_yes, &trail_no, &crlf_cnt, &lf_cnt, false)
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
		st.has_indent = true
		st.indent_char = '\t' if ind_samples[best_idx].tab else ' '
		st.indent_width = ind_samples[best_idx].width
	} else if wopts.tab && fam != .Yaml {
		st.indent_char = '\t'
		st.indent_width = 1
	} else if wopts.indent > 0 {
		st.indent_char = ' '
		st.indent_width = wopts.indent
	} else {
		st.indent_char = ' '
		st.indent_width = 0 if .Default_No_Indent in RANGE_SYNTAX[fam] else 2
	}

	if fam == .Json && !st.has_indent && wopts.indent == 0 && !wopts.tab {
		st.compact = true
	}
	if q, qok := pick_quote_vote(val_quotes); qok {
		st.quote = q
		st.has_quote = true
	}
	if kq, kok := pick_quote_vote(key_quotes); kok {
		st.key_quote = kq
		st.has_key_quote = true
	}
	if trail_yes == 0 && trail_no == 0 {
		for it in targets {
			if doc.nodes[it.vn].kind >= .Array {
				sample_trailing_comma(doc, id, fam, it.vn, &trail_yes, &trail_no)
			}
		}
	}
	if trail_yes > 0 || trail_no > 0 {
		st.has_trailing = true
		st.trailing_comma = trail_yes >= trail_no
	}
	st.align_col, st.align_is_op = detect_alignment_run(doc, fam, cur, targets, allocator)
	return st
}

// ============================================================================
// Post-`write()` style transforms (trailing commas, safe quotes, wrap, alignment)
// ============================================================================

@(private = "file")
yaml_text_printable :: proc "contextless" (s: []u8, ascii: bool) -> bool #no_bounds_check {
	for i := 0; i < len(s); {
		b := s[i]
		if b < 0x80 {
			if b < 0x20 || b == 0x7f {
				return false
			}
			i += 1
		} else {
			if ascii {
				return false
			}
			r, w := utf8.decode_rune_in_bytes(s[i:])
			if (r == utf8.RUNE_ERROR && w <= 1) || r < 0xa0 || r == 0x2028 || r == 0x2029 || r == 0xfeff {
				return false
			}
			i += w
		}
	}
	return true
}

@(private = "file")
yaml_plain_safe_bytes :: proc "contextless" (s: []u8, flow, is_key, ascii: bool) -> bool #no_bounds_check {
	if len(s) == 0 || (is_key && len(s) > 1024) || s[0] == ' ' || s[len(s) - 1] == ' ' || s[len(s) - 1] == ':' {
		return false
	}
	if len(s) <= 5 {
		low: [5]u8
		for c, i in s {
			low[i] = c | 0x20 if (c >= 'A' && c <= 'Z') else c
		}
		switch string(low[:len(s)]) {
		case "y", "n", "yes", "no", "on", "off", "true", "false", "null", "~", "=", "<<", ".inf", "+.inf", "-.inf", ".nan":
			return false
		}
	}
	if (s[0] >= '0' && s[0] <= '9') || s[0] == '+' || s[0] == '-' || s[0] == '.' {
		if (s[0] != '-' && s[0] != '.') || len(s) == 1 || (s[1] >= '0' && s[1] <= '9') || (s[0] == '-' && s[1] == '.') {
			return false
		}
	}
	switch s[0] {
	case ',', '[', ']', '{', '}', '#', '&', '*', '!', '|', '>', '\'', '"', '%', '@', '`':
		return false
	case '-', '?', ':':
		if len(s) == 1 || s[1] == ' ' || (flow && (s[1] == ',' || s[1] == '[' || s[1] == ']' || s[1] == '{' || s[1] == '}')) {
			return false
		}
	}
	if len(s) >= 3 && (string(s[:3]) == "---" || string(s[:3]) == "...") {
		return false
	}
	if !yaml_text_printable(s, ascii) {
		return false
	}
	for b, idx in s {
		if b == ':' && idx + 1 < len(s) && (s[idx + 1] == ' ' || (flow && (s[idx + 1] == ',' || s[idx + 1] == '[' || s[idx + 1] == ']' || s[idx + 1] == '{' || s[idx + 1] == '}'))) {
			return false
		}
		if b == '#' && idx > 0 && s[idx - 1] == ' ' {
			return false
		}
		if flow && (b == ',' || b == '[' || b == ']' || b == '{' || b == '}') {
			return false
		}
	}
	return true
}

@(private = "file")
is_bare_ident :: proc "contextless" (s: []u8, allow_dollar: bool) -> bool #no_bounds_check {
	if len(s) == 0 {
		return false
	}
	for b, idx in s {
		if !((b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || b == '_' || (allow_dollar && b == '$') || (idx > 0 && b >= '0' && b <= '9')) {
			return false
		}
	}
	return true
}

@(private)
apply_trailing_commas :: proc(buf: ^[dynamic]u8, id: Format_Id, fam: Family, allocator: runtime.Allocator) -> runtime.Allocator_Error {
	src := buf^[:]
	if bytes.index_byte(src, '\n') < 0 {
		return nil
	}
	Frame :: struct {
		kind:         u8,
		is_hcl_block: bool,
	}
	stack := make([dynamic]Frame, 0, 16, allocator) or_return
	defer delete(stack)
	out := make([dynamic]u8, 0, len(src) + 16, allocator) or_return
	defer delete(out)

	last_tok_end := -1
	last_tok_ch := u8(0)
	copied := 0
	i := 0
	for i < len(src) {
		b := src[i]
		if fam == .Hcl && b == '<' {
			if nxt, matched := skip_hcl_heredoc(src, i); matched {
				last_tok_end = nxt
				last_tok_ch = ',' // Never append `,` directly after a heredoc closing `EOF` marker.
				i = nxt
				continue
			}
		}
		if (b == '"' || b == '\'') && can_start_quote(src, i, fam, len(stack) > 0) {
			if fam == .Toml && i + 2 < len(src) && src[i + 1] == b && src[i + 2] == b {
				stop := scan_toml_multiline_close(src, i)
				last_tok_end = stop
				last_tok_ch = b
				i = stop
				continue
			}
			end := scan_quote_close(src, i, fam)
			if end >= len(src) {
				break
			}
			last_tok_end = end + 1
			last_tok_ch = b
			i = end + 1
			continue
		}
		if nxt, sk := skip_comment_in_buf(src, i, fam); sk {
			i = nxt
			continue
		}
		if is_ascii_ws(b) {
			i += 1
			continue
		}
		if b == '[' || b == '{' {
			is_blk := fam == .Hcl && b == '{' && last_tok_ch != '=' && last_tok_ch != '[' && last_tok_ch != ',' && last_tok_ch != ':'
			append(&stack, Frame{kind = b, is_hcl_block = is_blk}) or_return
		} else if b == ']' || b == '}' {
			allow := len(stack) > 0
			if allow {
				top := pop(&stack)
				if b == '}' && (top.is_hcl_block || id == .Toml_1_0) {
					allow = false
				}
			}
			if allow && last_tok_end > copied && last_tok_ch != ',' && last_tok_ch != '[' && last_tok_ch != '{' && bytes.index_byte(src[last_tok_end:i], '\n') >= 0 {
				append(&out, ..src[copied:last_tok_end]) or_return
				append(&out, ',') or_return
				copied = last_tok_end
			}
		}
		last_tok_end = i + 1
		last_tok_ch = b
		i += 1
	}
	if copied == 0 {
		return nil
	}
	append(&out, ..src[copied:]) or_return
	resize(buf, len(out)) or_return
	copy(buf^[:], out[:])
	return nil
}

@(private)
normalize_quotes :: proc(buf: ^[dynamic]u8, id: Format_Id, fam: Family, style: Range_Style, ascii, root_in_flow: bool, allocator: runtime.Allocator) -> runtime.Allocator_Error {
	if (!style.has_quote && !style.has_key_quote) || (fam == .Json && id != .Json5) || .Quote_Styles not_in RANGE_SYNTAX[fam] {
		return nil
	}
	src := buf^[:]
	out := make([dynamic]u8, 0, len(src) + 16, allocator) or_return
	defer delete(out)

	flow_depth := 1 if root_in_flow else 0
	i := 0
	for i < len(src) {
		b := src[i]
		if nxt, sk := skip_comment_in_buf(src, i, fam); sk {
			append(&out, ..src[i:nxt]) or_return
			i = nxt
			continue
		}
		if fam == .Yaml && flow_depth == 0 && (b == '|' || b == '>') {
			if nxt, matched := skip_yaml_block_scalar(src, i); matched {
				append(&out, ..src[i:nxt]) or_return
				i = nxt
				continue
			}
		}
		if b == '[' || b == '{' {
			flow_depth += 1
		} else if (b == ']' || b == '}') && flow_depth > 0 {
			flow_depth -= 1
		}
		if (b != '"' && b != '\'') || !can_start_quote(src, i, fam, flow_depth > 0) {
			append(&out, b) or_return
			i += 1
			continue
		}
		if fam == .Toml && i + 2 < len(src) && src[i + 1] == b && src[i + 2] == b {
			stop := scan_toml_multiline_close(src, i)
			append(&out, ..src[i:stop]) or_return
			i = stop
			continue
		}
		j := scan_quote_close(src, i, fam)
		if j >= len(src) {
			append(&out, ..src[i:]) or_return
			break
		}
		inner := src[i + 1 : j]
		q := b
		k := j + 1
		for k < len(src) && is_hws(src[k]) {
			k += 1
		}
		is_key := k < len(src) && src[k] == (u8('=') if fam == .Toml else u8(':'))
		want := style.key_quote if (is_key && style.has_key_quote) else (style.quote if (!is_key && style.has_quote) else .Default)
		has_bs := bytes.index_byte(inner, '\\') >= 0
		handled := true
		if fam == .Json {
			if is_key && want == .Plain && is_bare_ident(inner, true) {
				append(&out, ..inner) or_return
			} else if want == .Single || want == .Double {
				tq := u8('\'') if want == .Single else u8('"')
				append(&out, tq) or_return
				for p := 0; p < len(inner); {
					if inner[p] == '\\' && p + 1 < len(inner) {
						if inner[p + 1] == q && q != tq {
							append(&out, inner[p + 1]) or_return
						} else {
							append(&out, '\\', inner[p + 1]) or_return
						}
						p += 2
					} else if inner[p] == tq {
						append(&out, '\\', tq) or_return
						p += 1
					} else {
						append(&out, inner[p]) or_return
						p += 1
					}
				}
				append(&out, tq) or_return
			} else {
				handled = false
			}
		} else if fam == .Yaml {
			if want == .Plain && !has_bs && yaml_plain_safe_bytes(inner, flow_depth > 0, is_key, ascii) {
				for p := 0; p < len(inner); p += 1 {
					append(&out, inner[p]) or_return
					if q == '\'' && inner[p] == '\'' && p + 1 < len(inner) && inner[p + 1] == '\'' {
						p += 1
					}
				}
			} else if want == .Single && q == '"' && !has_bs && yaml_text_printable(inner, ascii) {
				append(&out, '\'') or_return
				for c in inner {
					if c == '\'' { append(&out, `''`) or_return } else { append(&out, c) or_return }
				}
				append(&out, '\'') or_return
			} else if want == .Double && q == '\'' {
				append(&out, '"') or_return
				for p := 0; p < len(inner); p += 1 {
					c := inner[p]
					if c == '\'' && p + 1 < len(inner) && inner[p + 1] == '\'' {
						append(&out, '\'') or_return
						p += 1
					} else if c == '"' || c == '\\' {
						append(&out, '\\', c) or_return
					} else {
						append(&out, c) or_return
					}
				}
				append(&out, '"') or_return
			} else {
				handled = false
			}
		} else {
			if want == .Single && q == '"' && !has_bs {
				can_s := true
				for c in inner {
					if c == '\'' || c == '\r' || c == '\n' || (c < 0x20 && c != '\t') || c == 0x7f || (ascii && c >= 0x80) {
						can_s = false
						break
					}
				}
				if can_s {
					append(&out, '\'') or_return
					append(&out, ..inner) or_return
					append(&out, '\'') or_return
				} else {
					handled = false
				}
			} else if want == .Double && q == '\'' {
				append(&out, '"') or_return
				for c in inner {
					if c == '"' || c == '\\' {
						append(&out, '\\', c) or_return
					} else if c == '\t' {
						append(&out, `\t`) or_return
					} else {
						append(&out, c) or_return
					}
				}
				append(&out, '"') or_return
			} else {
				handled = false
			}
		}
		if !handled {
			append(&out, ..src[i : j + 1]) or_return
		}
		i = j + 1
	}
	resize(buf, len(out)) or_return
	copy(buf^[:], out[:])
	return nil
}

@(private)
break_inline_container :: proc(buf: ^[dynamic]u8, fam: Family, indent_char, indent_width: u8, eol: string, trailing_comma: bool, allocator: runtime.Allocator) -> runtime.Allocator_Error {
	src := buf^[:]
	if len(src) < 2 || bytes.index_byte(src, '\n') >= 0 {
		return nil
	}
	open_b := src[0]
	close_b := src[len(src) - 1]
	if !((open_b == '[' && close_b == ']') || (open_b == '{' && close_b == '}')) {
		return nil
	}
	inner := bytes.trim_space(src[1 : len(src) - 1])
	if len(inner) == 0 {
		return nil
	}

	step := int(indent_width) if indent_width > 0 else (1 if indent_char == '\t' else 2)
	out := make([dynamic]u8, 0, len(src) + 32, allocator) or_return
	defer delete(out)
	append(&out, open_b) or_return
	append(&out, eol) or_return
	for _ in 0 ..< step {
		append(&out, indent_char) or_return
	}

	depth := 0
	i := 0
	for i < len(inner) {
		b := inner[i]
		if (b == '"' || b == '\'') && can_start_quote(inner, i, fam, true) {
			stop := min(len(inner), scan_quote_close(inner, i, fam) + 1)
			append(&out, ..inner[i:stop]) or_return
			i = stop
			continue
		}
		if b == '[' || b == '{' {
			depth += 1
		} else if b == ']' || b == '}' {
			depth -= 1
		}
		if b == ',' && depth == 0 {
			append(&out, ',') or_return
			append(&out, eol) or_return
			for _ in 0 ..< step {
				append(&out, indent_char) or_return
			}
			i += 1
			for i < len(inner) && is_hws(inner[i]) {
				i += 1
			}
			continue
		}
		append(&out, b) or_return
		i += 1
	}
	if trailing_comma {
		append(&out, ',') or_return
	}
	append(&out, eol) or_return
	append(&out, close_b) or_return
	resize(buf, len(out)) or_return
	copy(buf^[:], out[:])
	return nil
}

@(private)
apply_member_alignment :: proc(buf: ^[dynamic]u8, base_indent: []u8, align_col: int, align_is_op: bool, allocator: runtime.Allocator) -> runtime.Allocator_Error {
	if align_col <= 0 || len(buf^) == 0 || bytes.index_byte(buf^[:], '\n') >= 0 {
		return nil
	}
	s := buf^[:]
	i := 0
	for i < len(s) && is_hws(s[i]) {
		i += 1
	}
	key_start := i
	for i < len(s) && !is_hws(s[i]) && s[i] != '=' && s[i] != ':' {
		i = min(len(s), scan_quote_close(s, i, .Yaml) + 1) if (s[i] == '"' || s[i] == '\'') else (i + 1)
	}
	key_end := i
	for i < len(s) && is_hws(s[i]) {
		i += 1
	}
	if i >= len(s) || s[i] != (u8('=') if align_is_op else u8(':')) {
		return nil
	}
	val_start := i + 1
	for val_start < len(s) && is_hws(s[val_start]) {
		val_start += 1
	}
	key_cols := utf8_cols(base_indent) + utf8_cols(s[key_start:key_end])
	out := make([dynamic]u8, 0, len(s) + 16, allocator) or_return
	defer delete(out)
	append(&out, ..s[:key_end]) or_return
	if align_is_op {
		for _ in 0 ..< max(1, align_col - key_cols) {
			append(&out, ' ') or_return
		}
		append(&out, "= ") or_return
	} else {
		append(&out, ':') or_return
		for _ in 0 ..< max(1, align_col - (key_cols + 1)) {
			append(&out, ' ') or_return
		}
	}
	append(&out, ..s[val_start:]) or_return
	resize(buf, len(out)) or_return
	copy(buf^[:], out[:])
	return nil
}
