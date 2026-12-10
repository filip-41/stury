package html

import "base:intrinsics"
import "stury:lib/base/kernel"
import "stury:lib/core/docbuf"
import "stury:lib/core/tape"

// Zero-tree, zero-allocation fast-path HTML5 write verifier (`fast_verify_html_tree`).
//
// Reads emitted bytes directly and verifies them in lockstep against `orig_doc` under canonical
// well-nested HTML5 rules (explicit tags, strict LIFO closing, no foster parenting, no adoption
// agency, no implied tags, no parse errors). Any construct outside this provably-exact subset
// fails closed (`return false`), handing off to `stream_verify_html_tree` (the full WHATWG parser).

@(private = "file")
FAST_STACK_MAX :: 64
@(private = "file")
FAST_ATTRS_MAX :: 16

@(private = "file")
Fast_Mode :: enum u8 {
	Before_Html,
	Before_Head,
	In_Head,
	After_Head,
	In_Body,
	In_Table,
	In_Table_Body,
	In_Row,
	In_Cell,
	After_Body,
	After_After_Body,
	In_Foreign,
}

@(private = "file")
Fast_Content :: enum u8 {
	Normal,
	Rcdata,
	Rawtext,
	Script,
}

@(private = "file")
Fast_Frame :: struct {
	name:         string,
	expected_end: tape.Node_Index,
	fact_cur:     int,
	fact_end:     int,
	saved_active: Tags,
	tag:          Tag,
	ns:           Namespace,
	foreign_kind: u8, // 0 = normal foreign, 1 = Svg_Integration, 2 = Math_Text
	prev_mode:    Fast_Mode,
	is_marker:    bool,
	seen_elem:    bool,
	prev_elem:    bool,
	text_seen:    bool,
	next_line:    bool,
	ws_seen:      bool,
}

@(private = "file")
Fast_Attr_Name :: struct {
	lo: u64,
	n:  u32,
}

@(private = "file")
FAST_BAIL_BODY_TAGS :: Tags {
	.Html, .Body, .Frameset, .Template, .Noscript, .Plaintext, .Image,
	.Select, .Option, .Optgroup, .Selectedcontent,
	.Rb, .Rp, .Rt, .Rtc,
	.Caption, .Col, .Colgroup, .Frame, .Head, .Tbody, .Td, .Tfoot, .Th, .Thead, .Tr,
}

@(private = "file")
FAST_P_CLOSERS :: Tags {
	.Address, .Article, .Aside, .Blockquote, .Center, .Details, .Dialog, .Dir,
	.Div, .Dl, .Fieldset, .Figcaption, .Figure, .Footer, .Header, .Hgroup,
	.Main, .Menu, .Nav, .Ol, .P, .Search, .Section, .Summary, .Ul,
	.H1, .H2, .H3, .H4, .H5, .H6, .Pre, .Listing, .Form, .Li, .Dd, .Dt,
	.Table, .Hr, .Xmp,
}

@(private = "file")
FAST_VOID_BODY_TAGS :: Tags {
	.Area, .Base, .Basefont, .Bgsound, .Br, .Embed, .Hr, .Img, .Input,
	.Keygen, .Link, .Meta, .Param, .Source, .Track, .Wbr,
}

@(private = "file")
fast_classes :: #force_inline proc "contextless" (fr: ^Fast_Frame) -> Tag_Classes {
	if fr.ns == .Html { return TAG_CLASSES[fr.tag] }
	return {.Scope, .Special} if fr.foreign_kind != 0 else {}
}

@(private = "file")
in_fast_scope :: proc "contextless" (stack: []Fast_Frame, target: Tag, bound: Tag_Classes) -> bool {
	#reverse for &fr in stack {
		if fr.tag == target && fr.ns == .Html { return true }
		if fast_classes(&fr) & bound != {} { return false }
	}
	return false
}

@(private = "file")
in_fast_list_item :: proc "contextless" (stack: []Fast_Frame, tags: Tags) -> bool {
	#reverse for &fr in stack {
		if fr.tag in tags && fr.ns == .Html { return true }
		if .Special in fast_classes(&fr) && (fr.ns != .Html || fr.tag not_in Tags{.Address, .Div, .P}) { return false }
	}
	return false
}

@(private = "file")
fast_is_html_ws :: #force_inline proc "contextless" (c: u8) -> bool {
	return c == ' ' || c == '\n' || c == '\t' || c == '\f'
}

// Validates a non-ASCII UTF-8 sequence starting at `p`, rejecting ill-formed UTF-8 and C1 controls (`U+0080..U+009F`).
@(private = "file")
fast_utf8_step :: #force_inline proc "contextless" (p, end: [^]u8) -> (next: [^]u8, ok: bool) #no_bounds_check {
	q, step := kernel.utf8_step(p, end)
	if step != .Ok { return p, false }
	// Reject C1 controls (`U+0080..U+009F`, UTF-8 `C2 80..9F`) and noncharacters (`EF BF BE/BF`, `EF B7 90..AF`).
	if p[0] == 0xC2 && p[1] <= 0x9F { return p, false }
	if p[0] == 0xEF {
		if p[1] == 0xBF && p[2] >= 0xBE { return p, false }
		if p[1] == 0xB7 && p[2] >= 0x90 && p[2] <= 0xAF { return p, false }
	}
	return q, true
}

@(private = "file")
fast_match_end_tag :: #force_inline proc "contextless" (p: [^]u8, pos, end_pos: int, name: string) -> (new_pos: int, ok: bool) #no_bounds_check {
	n := len(name)
	if pos + 2 + n >= end_pos { return pos, false }
	if p[pos] != '<' || p[pos + 1] != '/' || p[pos + 2 + n] != '>' { return pos, false }
	if !bytes_eq_fast(p[pos + 2:], raw_data(name), u32(n)) { return pos, false }
	return pos + 3 + n, true
}

@(private = "file")
fast_compare_text :: proc "contextless" (
	orig_doc: ^tape.Document,
	orig_src: [^]u8,
	ia: tape.Node_Index,
	na: tape.Node,
	text: []u8,
	text_ptr: [^]u8,
	lo: u64,
	n: u32,
	has_ref: bool,
	mode: Mode,
) -> bool #no_bounds_check {
	tok_sp := (tape.SPELLING_DECODE | tape.SPELLING_LAX | u16(mode) << TEXT_MODE_SHIFT) if has_ref else u16(0)
	if intrinsics.expect(na.kind == .Plain && na.spelling & TEXT_PIECES == 0 && (na.spelling & ~TEXT_FROZEN) == tok_sp, true) {
		if intrinsics.expect(na.n == n && bytes_eq_fast(orig_src[na.lo:], text_ptr[lo:], n), true) {
			return true
		}
		if tok_sp == 0 { return false }
	}
	sa_buf, sb_buf: [256]u8 = ---, ---
	sa, ok_a := scalar_temp(orig_doc, ia, sa_buf[:])
	if !ok_a { return false }
	sb: string
	if !has_ref {
		sb = string(text_ptr[lo:][:n])
	} else {
		ok_b: bool
		sb, ok_b = decode(text, Span{lo = lo, n = n, mode = mode, flags = DECODED}, sb_buf[:])
		if !ok_b { return false }
	}
	return sa == sb
}

@(private = "file")
fast_compare_key :: #force_inline proc "contextless" (
	orig_doc: ^tape.Document,
	orig_src: [^]u8,
	ia: tape.Node_Index,
	na: tape.Node,
	text_ptr: [^]u8,
	lo: u64,
	n: u32,
	ns: Namespace,
) -> bool #no_bounds_check {
	if intrinsics.expect(na.n == n && key_namespace(na) == ns && bytes_eq_fast(orig_src[na.lo:], text_ptr[lo:], n), true) {
		return true
	}
	buf: [256]u8 = ---
	sa, ok := scalar_temp(orig_doc, ia, buf[:])
	return ok && sa == string(text_ptr[lo:][:n])
}

// Single-pass, zero-allocation fast-path verifier for canonical HTML5 output.
// Returns `true` ONLY when `text` is provably equivalent to `orig_doc[orig_root]` under full HTML5
// parsing (`same_html_tree(..., .All_Facts, true, false)`); returns `false` on any mismatch OR any
// HTML5 construct outside the clean subset (caller falls back to `stream_verify_html_tree`).
@(private)
fast_verify_html_tree :: #force_no_inline proc(
	text: []u8,
	orig_doc: ^tape.Document,
	orig_root: tape.Node_Index,
	spec: Spec,
) -> bool #no_bounds_check {
	if len(text) == 0 || u64(len(text)) > u64(max(u32)) || orig_doc.partial != nil || .Held in orig_doc.flags { return false }
	if int(orig_root) >= len(orig_doc.nodes) { return false }
	na0 := orig_doc.nodes[orig_root]
	if na0.role != .Value || na0.kind != .Object { return false }
	count := tape.Node_Index(na0.n)
	if count == 0 || int(orig_root) + int(count) > len(orig_doc.nodes) { return false }

	tentative := false
	if spec == .Html {
		enc, _, from, found := sniffed(text[:min(len(text), PRESCAN_BYTES)])
		if from != 0 || (found && enc != .Utf_8) { return false }
		tentative = !found
	}

	fa := orig_doc.facts
	f_cur, f_end := len(fa), len(fa)
	if len(fa) > 0 {
		end_a := orig_root + count
		if orig_root == 0 && int(count) == len(orig_doc.nodes) {
			f_cur, f_end = 0, len(fa)
		} else if fa[0].node < end_a && fa[len(fa) - 1].node >= orig_root {
			f_cur = docbuf.facts_from(fa, orig_root)
			f_end = docbuf.facts_from(fa, end_a)
		}
	}

	orig_nodes := raw_data(orig_doc.nodes)
	orig_src := raw_data(orig_doc.src)
	orig_facts := raw_data(fa)
	has_close := orig_doc.present & CLOSE_FACT_KINDS != {}

	p := raw_data(text)
	end_p := intrinsics.ptr_offset(p, len(text))
	n_text := len(text)
	pos := 0

	mode := Fast_Mode.Before_Html if spec == .Html else .In_Body
	if spec == .Html {
		for pos < n_text && fast_is_html_ws(p[pos]) { pos += 1 }
		// Optional canonical `<!DOCTYPE html>` (no PUBLIC/SYSTEM ids).
		if pos + 15 <= n_text && p[pos] == '<' && p[pos + 1] == '!' && (p[pos + 2] | 0x20) == 'd' {
			dt_lo := pos
			pos += 2
			if pos + 7 >= n_text || !fold_equal(p[pos:], transmute([]u8)string("doctype")) { return false }
			pos += 7
			if pos >= n_text || !fast_is_html_ws(p[pos]) { return false }
			for pos < n_text && fast_is_html_ws(p[pos]) { pos += 1 }
			if pos + 4 >= n_text || !fold_equal(p[pos:], transmute([]u8)string("html")) { return false }
			pos += 4
			for pos < n_text && fast_is_html_ws(p[pos]) { pos += 1 }
			if pos >= n_text || p[pos] != '>' { return false }
			pos += 1
			dt_n := u32(pos - dt_lo)
			if f_cur >= f_end { return false }
			fx := orig_facts[f_cur]
			if fx.node != orig_root || fx.kind != .Doctype || fx.n != dt_n || !bytes_eq_fast(orig_src[fx.lo:], p[dt_lo:], dt_n) {
				return false
			}
			f_cur += 1
			for pos < n_text && fast_is_html_ws(p[pos]) { pos += 1 }
		}
	}

	// Bail on root-level leading/trailing comments or PIs (`head_end` `\n\n` rules handled by fallback).
	if f_cur < f_end && orig_facts[f_cur].node == orig_root { return false }

	cursor := tape.Node_Index(1)
	pending_cur, pending_end := 0, 0
	stack: [FAST_STACK_MAX]Fast_Frame = ---
	stack_n := 0

	active_fmt: Tags
	form_open := false
	body_was_obj := false
	has_p, has_button, has_li, has_dd_dt, has_nobr := 0, 0, 0, 0, 0

	attr_names: [FAST_ATTRS_MAX]Fast_Attr_Name = ---

	for pos < n_text {
		// 1. Text run inside current container (or inter-tag whitespace).
		if p[pos] != '<' {
			t_lo := pos
			has_non_ws := false
			has_literal_char := false
			has_nl := false
			has_ref := false
			for pos < n_text {
				c := p[pos]
				if c == '<' { break }
				if c < 0x80 {
					if c < 0x20 {
						if c == '\n' {
							has_nl = true
						} else if c != '\t' && c != '\f' {
							return false
						}
					} else if c == ' ' {
						// ASCII space
					} else {
						if c == 0x7F { return false }
						if c == '&' {
							has_ref = true
						} else if !has_ref || (c != '#' && c != ';' && c - '0' >= 10 && (c | 0x20) - 'a' >= 26) {
							has_literal_char = true
						}
						has_non_ws = true
					}
					pos += 1
				} else {
					q, uok := fast_utf8_step(p[pos:], end_p)
					if !uok { return false }
					has_non_ws = true
					has_literal_char = true
					pos = int(intrinsics.ptr_sub(q, p))
				}
			}

			if !has_non_ws {
				// Pure ASCII whitespace (no `&`).
				if mode == .After_Body || mode == .After_After_Body {
					if !body_was_obj { return false }
				} else if stack_n > 0 {
					pf := &stack[stack_n - 1]
					pf.ws_seen = true
					if has_nl { pf.next_line = true }
				}
				continue
			}

			// Non-whitespace text inside an open container (`#text` member).
			if mode != .In_Body && mode != .In_Cell && mode != .In_Foreign { return false }
			if stack_n == 0 && spec == .Html { return false }
			// Bail if preceding whitespace was separated by an inline comment (multi-piece text merge).
			if stack_n > 0 && stack[stack_n - 1].ws_seen { return false }
			// Bail if followed immediately by `<!--` (multi-piece text merging across comment).
			if pos + 3 < n_text && p[pos] == '<' && p[pos + 1] == '!' { return false }
			if pending_cur != pending_end { return false }
			if cursor + 1 >= count { return false }

			// When every non-space byte could belong to a character reference, confirm decoded text isn't whitespace-only (e.g. `&#32;`).
			t_n := u32(pos - t_lo)
			text_mode := Mode.Rcdata if (stack_n > 0 && stack[stack_n - 1].ns != .Html && stack[stack_n - 1].foreign_kind == 0) else .Text
			if has_ref && !has_literal_char {
				dbuf: [256]u8 = ---
				dec, dok := decode(text, Span{lo = u64(t_lo), n = t_n, mode = text_mode, flags = DECODED}, dbuf[:])
				if !dok { return false }
				any_char := false
				for ch in transmute([]u8)dec {
					if !is_space(ch) { any_char = true; break }
				}
				if !any_char { return false }
			}

			ka := orig_nodes[orig_root + cursor]
			if ka.role != .Key || !tape.is_text_key(ka) { return false }
			cursor += 1

			ia := orig_root + cursor
			na := orig_nodes[ia]
			if na.role != .Value || na.kind > .Plain || na.kind == .Null { return false }
			if !fast_compare_text(orig_doc, orig_src, ia, na, text, p, u64(t_lo), t_n, has_ref, text_mode) { return false }
			if f_cur < f_end && orig_facts[f_cur].node == ia { return false }
			cursor += 1
			if stack_n > 0 { stack[stack_n - 1].text_seen = true }
			continue
		}

		// `p[pos] == '<'`: dispatch End Tag, Comment, or Start Tag.
		if pos + 1 >= n_text { return false }
		next_c := p[pos + 1]

		// 2. End Tag (`</name>`).
		if next_c == '/' {
			if stack_n == 0 || pending_cur != pending_end { return false }
			top := &stack[stack_n - 1]
			if !top.seen_elem { return false }
			after_end, end_ok := fast_match_end_tag(p, pos, n_text, top.name)
			if !end_ok || cursor != top.expected_end { return false }
			pos = after_end

			// Restore mode & HTML5 scope/active-formatting state.
			closed_tag := top.tag
			closed_ns := top.ns
			prev_mode := top.prev_mode
			if top.is_marker { active_fmt = top.saved_active }
			if closed_ns == .Html {
				if .Formatting in TAG_CLASSES[closed_tag] { active_fmt -= {closed_tag} }
				#partial switch closed_tag {
				case .P:      has_p -= 1
				case .Button: has_button -= 1
				case .Li:     has_li -= 1
				case .Dd, .Dt: has_dd_dt -= 1
				case .Nobr:   has_nobr -= 1
				case .Form:   form_open = false
				case .Head:   prev_mode = .After_Head
				case .Body:
					if top.text_seen { body_was_obj = false }
					prev_mode = .After_Body
				case .Html:
					if mode != .After_Body { return false }
					prev_mode = .After_After_Body
				}
			}
			mode = prev_mode
			pending_cur, pending_end = top.fact_cur, top.fact_end
			stack_n -= 1
			if stack_n > 0 {
				pf := &stack[stack_n - 1]
				pf.seen_elem = true
				pf.prev_elem = true
				pf.text_seen = false
				pf.next_line = false
				pf.ws_seen = false
			}
			continue
		}

		// 3. Comment (`<!--...-->`) — single-line clean comments inside open containers.
		if next_c == '!' {
			if stack_n == 0 || mode == .After_Body || mode == .After_After_Body { return false }
			if pos + 6 >= n_text || p[pos + 2] != '-' || p[pos + 3] != '-' { return false }
			c_lo := pos
			pos += 4
			body_lo := pos
			found_end := false
			for pos + 2 < n_text {
				ch := p[pos]
				if ch == '-' && p[pos + 1] == '-' && p[pos + 2] == '>' {
					found_end = true
					break
				}
				if ch < 0x20 {
					if ch != '\t' && ch != '\f' { return false } // bail on \n, \r, \0, controls
				} else if ch == 0x7F {
					return false
				} else if ch >= 0x80 {
					q, uok := fast_utf8_step(p[pos:], end_p)
					if !uok { return false }
					pos = int(intrinsics.ptr_sub(q, p))
					continue
				}
				pos += 1
			}
			if !found_end { return false }
			body := string(p[body_lo:pos])
			if !holds_comment(body) { return false }
			pos += 3
			c_n := u32(pos - c_lo)

			pf := &stack[stack_n - 1]
			if pf.prev_elem && !pf.text_seen && !pf.next_line {
				if pending_cur >= pending_end { return false }
				fx := orig_facts[pending_cur]
				if fx.kind != .Comment_Inline || fx.n != c_n || !bytes_eq_fast(orig_src[fx.lo:], p[c_lo:], c_n) {
					return false
				}
				pending_cur += 1
				continue
			}
			if pending_cur != pending_end { return false }
			peek := pos
			for peek < n_text && fast_is_html_ws(p[peek]) { peek += 1 }
			if peek + 1 >= n_text || p[peek] != '<' { return false }
			if p[peek + 1] == '/' {
				if pf.fact_cur >= pf.fact_end { return false }
				fx := orig_facts[pf.fact_cur]
				if fx.kind != .Comment_Foot || fx.n != c_n || !bytes_eq_fast(orig_src[fx.lo:], p[c_lo:], c_n) {
					return false
				}
				pf.fact_cur += 1
			} else if p[peek + 1] != '!' && p[peek + 1] != '?' {
				if cursor >= count || orig_nodes[orig_root + cursor].role != .Key { return false }
				if f_cur >= f_end { return false }
				fx := orig_facts[f_cur]
				if fx.node != orig_root + cursor + 1 || fx.kind != .Comment || fx.n != c_n || !bytes_eq_fast(orig_src[fx.lo:], p[c_lo:], c_n) {
					return false
				}
				f_cur += 1
			} else {
				return false
			}
			continue
		}

		// Reject `<?pi?>` or anything not starting a clean ASCII start tag name.
		if next_c == '?' { return false }

		// 4. Start Tag (`<name ...>`).
		if pending_cur != pending_end { return false }

		// Determine whether HTML5 dispatches this start tag under foreign or HTML rules.
		in_foreign_dispatch := false
		parent_ns := Namespace.Html
		if stack_n > 0 {
			pf := &stack[stack_n - 1]
			parent_ns = pf.ns
			if pf.ns != .Html && pf.foreign_kind == 0 {
				in_foreign_dispatch = true
			}
		}

		name_lo := pos + 1
		pos = name_lo
		has_upper := false
		has_colon := false
		c0 := p[pos]
		if c0 - 'a' < 26 {
			pos += 1
		} else if in_foreign_dispatch && parent_ns == .Svg && c0 - 'A' < 26 {
			has_upper = true
			pos += 1
		} else {
			return false
		}
		for pos < n_text {
			ch := p[pos]
			if ch - 'a' < 26 || ch - '0' < 10 || ch == '-' || ch == '_' {
				pos += 1
			} else if ch == ':' {
				has_colon = true
				pos += 1
			} else if in_foreign_dispatch && parent_ns == .Svg && ch - 'A' < 26 {
				has_upper = true
				pos += 1
			} else {
				break
			}
		}
		name_n := u32(pos - name_lo)
		name_str := string(p[name_lo:pos])
		if pos >= n_text || (p[pos] != '>' && !fast_is_html_ws(p[pos])) { return false }

		tag := tag_of(text, Span{lo = u64(name_lo), n = name_n})

		// MathML text integration (`mi`/`mo`/`mn`/`ms`/`mtext`) dispatches `mglyph`/`malignmark` to foreign.
		if !in_foreign_dispatch && stack_n > 0 && stack[stack_n - 1].foreign_kind == 2 && (tag == .Mglyph || tag == .Malignmark) {
			return false
		}

		// Determine element namespace, insertion-mode validity, void/content kind, and next mode.
		elem_ns := Namespace.Html
		next_mode := mode
		child_fk := u8(0)
		is_void := false
		content_kind := Fast_Content.Normal
		skip_lf := false
		is_marker := false
		is_formatting := false
		push_form := false

		if in_foreign_dispatch {
			if .Breakout in TAG_CLASSES[tag] || tag == .Font { return false }
			elem_ns = parent_ns
			next_mode = .In_Foreign
			fi := foreign_of(p[name_lo:], name_n)
			if elem_ns == .Svg {
				if fi != 0 && .Svg_Element in FOREIGN_NAMES[fi].kinds && FOREIGN_NAMES[fi].name != name_str {
					return false
				}
				if has_upper && (fi == 0 || .Svg_Element not_in FOREIGN_NAMES[fi].kinds) {
					return false
				}
				if fi != 0 && .Svg_Integration in FOREIGN_NAMES[fi].kinds {
					child_fk = 1
				}
			} else if fi != 0 { // .Math
				if .Math_Annotation in FOREIGN_NAMES[fi].kinds { return false }
				if .Math_Text in FOREIGN_NAMES[fi].kinds { child_fk = 2 }
			}
		} else {
			switch mode {
			case .Before_Html:
				if tag != .Html { return false }
				next_mode = .Before_Head
			case .Before_Head:
				if tag != .Head { return false }
				next_mode = .In_Head
			case .In_Head:
				#partial switch tag {
				case .Base, .Basefont, .Bgsound, .Link, .Meta:
					is_void = true
				case .Title:
					content_kind = .Rcdata
				case .Style, .Noframes:
					content_kind = .Rawtext
				case .Script:
					content_kind = .Script
				case:
					return false
				}
			case .After_Head:
				if tag != .Body { return false }
				next_mode = .In_Body
			case .In_Table:
				if tag != .Tbody && tag != .Thead && tag != .Tfoot { return false }
				next_mode = .In_Table_Body
			case .In_Table_Body:
				if tag != .Tr { return false }
				next_mode = .In_Row
			case .In_Row:
				if tag != .Td && tag != .Th { return false }
				next_mode = .In_Cell
				is_marker = true
			case .In_Body, .In_Cell, .In_Foreign:
				// Note: `.In_Foreign` reaches here only from an HTML/MathML integration point (`foreign_kind != 0`).
				if tag in FAST_BAIL_BODY_TAGS { return false }
				if has_p != 0 && tag in FAST_P_CLOSERS && in_fast_scope(stack[:stack_n], .P, BUTTON_SCOPE) {
					return false
				}
				if tag in FAST_VOID_BODY_TAGS {
					is_void = true
				} else if .Formatting in TAG_CLASSES[tag] {
					if tag in active_fmt || (tag == .Nobr && has_nobr != 0) { return false }
					is_formatting = true
				} else {
					#partial switch tag {
					case .H1, .H2, .H3, .H4, .H5, .H6:
						if stack_n > 0 && stack[stack_n - 1].ns == .Html && .Heading in TAG_CLASSES[stack[stack_n - 1].tag] {
							return false
						}
					case .Pre, .Listing:
						skip_lf = true
					case .Textarea:
						content_kind = .Rcdata
						skip_lf = true
					case .Title:
						content_kind = .Rcdata
					case .Style, .Noframes, .Xmp, .Iframe, .Noembed:
						content_kind = .Rawtext
					case .Script:
						content_kind = .Script
					case .Form:
						if form_open { return false }
						push_form = true
					case .Li:
						if has_li != 0 && in_fast_list_item(stack[:stack_n], {.Li}) { return false }
					case .Dd, .Dt:
						if has_dd_dt != 0 && in_fast_list_item(stack[:stack_n], {.Dd, .Dt}) { return false }
					case .Button:
						if has_button != 0 && in_fast_scope(stack[:stack_n], .Button, SCOPE) { return false }
					case .Applet, .Marquee, .Object:
						is_marker = true
					case .Table:
						next_mode = .In_Table
					case .Svg:
						elem_ns = .Svg
						next_mode = .In_Foreign
					case .Math:
						elem_ns = .Math
						next_mode = .In_Foreign
					}
				}
			case .After_Body, .After_After_Body:
				return false
			}
		}

		// Verify `.Key` node in `orig_doc`.
		if cursor + 1 >= count { return false }
		ka := orig_nodes[orig_root + cursor]
		if ka.role != .Key || ka.kind != .String { return false }
		if !fast_compare_key(orig_doc, orig_src, orig_root + cursor, ka, p, u64(name_lo), name_n, elem_ns) {
			return false
		}
		cursor += 1
		val_idx := orig_root + cursor

		// Scan & verify attributes against `orig_facts` on `val_idx`.
		has_xmlns := false
		attr_count := 0
		allow_upper_attr := elem_ns != .Html
		for pos < n_text && p[pos] != '>' {
			if !fast_is_html_ws(p[pos]) { return false }
			for pos < n_text && fast_is_html_ws(p[pos]) { pos += 1 }
			if pos >= n_text { return false }
			if p[pos] == '>' { break }
			if p[pos] == '/' { return false } // bail on self-closing `/>`

			aname_lo := pos
			for pos < n_text {
				ch := p[pos]
				if ch - 'a' < 26 || ch - '0' < 10 || ch == '-' || ch == '_' || ch == ':' || ch == '.' {
					pos += 1
				} else if allow_upper_attr && ch - 'A' < 26 {
					pos += 1
				} else {
					break
				}
			}
			aname_n := u32(pos - aname_lo)
			if aname_n == 0 || aname_n > tape.ATTRIBUTE_NAME_MAX || attr_count >= FAST_ATTRS_MAX { return false }

			// Duplicate attribute check (HTML5 drops duplicates).
			for ai in 0 ..< attr_count {
				prev := attr_names[ai]
				if prev.n == aname_n {
					if allow_upper_attr {
						if fold_equal(p[prev.lo:], p[aname_lo:pos]) { return false }
					} else if bytes_eq_fast(p[prev.lo:], p[aname_lo:], aname_n) {
						return false
					}
				}
			}
			attr_names[attr_count] = {lo = u64(aname_lo), n = aname_n}
			attr_count += 1
			if !has_xmlns && aname_n == 5 && p[aname_lo] == 'x' && string(p[aname_lo:][:5]) == "xmlns" {
				has_xmlns = true
			}

			val_lo, val_hi := pos, pos
			span_hi := pos
			if pos < n_text && p[pos] == '=' {
				pos += 1
				if pos >= n_text { return false }
				q := p[pos]
				if q == '"' || q == '\'' {
					pos += 1
					val_lo = pos
					for pos < n_text {
						ch := p[pos]
						if ch == q { break }
						if ch < 0x20 {
							if ch != '\n' && ch != '\t' && ch != '\f' { return false }
						} else if ch == 0x7F {
							return false
						} else if ch >= 0x80 {
							qu, uok := fast_utf8_step(p[pos:], end_p)
							if !uok { return false }
							pos = int(intrinsics.ptr_sub(qu, p))
							continue
						}
						pos += 1
					}
					if pos >= n_text || p[pos] != q { return false }
					val_hi = pos
					pos += 1
					span_hi = pos
				} else {
					val_lo = pos
					for pos < n_text {
						ch := p[pos]
						if ch == '>' || fast_is_html_ws(ch) { break }
						if ch < 0x20 || ch == '"' || ch == '\'' || ch == '<' || ch == '=' || ch == '`' || ch == 0x7F {
							return false
						}
						if ch >= 0x80 {
							qu, uok := fast_utf8_step(p[pos:], end_p)
							if !uok { return false }
							pos = int(intrinsics.ptr_sub(qu, p))
							continue
						}
						pos += 1
					}
					if pos == val_lo { return false }
					val_hi = pos
					span_hi = pos
				}
			}

			// Guard tentative encoding on `<meta>` inside `<head>` / `<body>`.
			if tentative && tag == .Meta && !in_foreign_dispatch {
				aname_s := string(p[aname_lo : aname_lo + int(aname_n)])
				if aname_s == "http-equiv" { return false }
				if aname_s == "charset" {
					if val_hi - val_lo != 5 || !fold_equal(p[val_lo:], transmute([]u8)string("utf-8")) {
						return false
					}
					tentative = false
				}
			}

			span_n := u32(span_hi - aname_lo)
			if f_cur >= f_end { return false }
			fx := orig_facts[f_cur]
			if fx.node != val_idx || fx.kind != .Attribute || fx.n != span_n || !bytes_eq_fast(orig_src[fx.lo:], p[aname_lo:], span_n) {
				return false
			}
			f_cur += 1
		}
		if pos >= n_text || p[pos] != '>' { return false }
		pos += 1

		// Verify `.Namespace` fact if HTML5 emits one here.
		if stack_n == 0 || elem_ns != parent_ns || has_xmlns || (tag == .Other && has_colon) {
			if f_cur >= f_end { return false }
			fx := orig_facts[f_cur]
			if fx.node != val_idx || fx.kind != .Namespace || fx.spelling != u16(elem_ns) {
				return false
			}
			f_cur += 1
		}

		// Inspect expected value node in `orig_doc`: Void, Null leaf, Scalar leaf, or Object container.
		na := orig_nodes[val_idx]
		if na.role != .Value { return false }

		// 4a. Void element (`<meta>`, `<link>`, `<br>`, `<img>`, `<input>`, ...).
		if is_void {
			if na.kind != .Null { return false }
			pending_cur = f_cur
			if intrinsics.expect(f_cur < f_end && orig_facts[f_cur].node == val_idx, false) {
				if !has_close { return false }
				for f_cur < f_end && orig_facts[f_cur].node == val_idx { f_cur += 1 }
			}
			pending_end = f_cur
			cursor += 1
			if stack_n > 0 {
				pf := &stack[stack_n - 1]
				pf.seen_elem = true
				pf.prev_elem = true
				pf.text_seen = false
				pf.next_line = false
				pf.ws_seen = false
			}
			continue
		}

		// 4b. Non-void `.Null` leaf (e.g., `<head></head>`, `<div></div>`, `<circle ...></circle>`).
		if na.kind == .Null {
			if !in_foreign_dispatch && tag == .Html { return false }
			after_end, end_ok := fast_match_end_tag(p, pos, n_text, name_str)
			if !end_ok { return false }
			pos = after_end
			if !in_foreign_dispatch {
				if tag == .Head {
					mode = .After_Head
				} else if tag == .Body {
					mode = .After_Body
					body_was_obj = false
				}
			}
			pending_cur = f_cur
			if intrinsics.expect(f_cur < f_end && orig_facts[f_cur].node == val_idx, false) {
				if !has_close { return false }
				for f_cur < f_end && orig_facts[f_cur].node == val_idx { f_cur += 1 }
			}
			pending_end = f_cur
			cursor += 1
			if stack_n > 0 {
				pf := &stack[stack_n - 1]
				pf.seen_elem = true
				pf.prev_elem = true
				pf.text_seen = false
				pf.next_line = false
				pf.ws_seen = false
			}
			continue
		}

		// 4c. Scalar leaf (`<td>text</td>`, `<p>text</p>`, `<title>...</title>`, `<script>...</script>`, ...).
		if na.kind <= .Plain {
			if !in_foreign_dispatch && content_kind == .Normal && next_mode != .In_Body && next_mode != .In_Cell && next_mode != .In_Foreign {
				return false
			}
			if skip_lf {
				if pos < n_text {
					if p[pos] == '\n' {
						pos += 1
					} else if p[pos] == '\r' || p[pos] == '&' {
						return false
					}
				}
			}

			t_lo := pos
			has_ref := false
			decode_mode := Mode.Text

			switch content_kind {
			case .Normal, .Rcdata:
				decode_mode = .Rcdata if (content_kind == .Rcdata || (elem_ns != .Html && child_fk == 0)) else .Text
				for pos < n_text {
					c := p[pos]
					if c == '<' { break }
					if c < 0x80 {
						if c < 0x20 {
							if c != '\n' && c != '\t' && c != '\f' { return false }
						} else if c == 0x7F {
							return false
						} else if c == '&' {
							has_ref = true
						}
						pos += 1
					} else {
						q, uok := fast_utf8_step(p[pos:], end_p)
						if !uok { return false }
						pos = int(intrinsics.ptr_sub(q, p))
					}
				}
			case .Rawtext, .Script:
				decode_mode = .Raw
				for pos < n_text {
					c := p[pos]
					if c == '<' {
						if pos + 2 + int(name_n) < n_text && p[pos + 1] == '/' && fold_equal(p[pos + 2:], p[name_lo : name_lo + int(name_n)]) {
							after := p[pos + 2 + int(name_n)]
							if after == '>' { break }
							if after == '/' || fast_is_html_ws(after) { return false }
						}
						if content_kind == .Script && pos + 3 < n_text && p[pos + 1] == '!' && p[pos + 2] == '-' && p[pos + 3] == '-' {
							return false
						}
						pos += 1
					} else if c < 0x80 {
						if c < 0x20 {
							if c != '\n' && c != '\t' && c != '\f' { return false }
						} else if c == 0x7F {
							return false
						}
						pos += 1
					} else {
						q, uok := fast_utf8_step(p[pos:], end_p)
						if !uok { return false }
						pos = int(intrinsics.ptr_sub(q, p))
					}
				}
			}

			t_n := u32(pos - t_lo)
			if t_n == 0 { return false }
			after_end, end_ok := fast_match_end_tag(p, pos, n_text, name_str)
			if !end_ok { return false }
			pos = after_end

			if !fast_compare_text(orig_doc, orig_src, val_idx, na, text, p, u64(t_lo), t_n, has_ref, decode_mode) {
				return false
			}

			if !in_foreign_dispatch && tag == .Body {
				mode = .After_Body
				body_was_obj = false
			}
			pending_cur = f_cur
			if intrinsics.expect(f_cur < f_end && orig_facts[f_cur].node == val_idx, false) {
				if !has_close { return false }
				for f_cur < f_end && orig_facts[f_cur].node == val_idx { f_cur += 1 }
			}
			pending_end = f_cur
			cursor += 1
			if stack_n > 0 {
				pf := &stack[stack_n - 1]
				pf.seen_elem = true
				pf.prev_elem = true
				pf.text_seen = false
				pf.next_line = false
				pf.ws_seen = false
			}
			continue
		}

		// 4d. Container `.Object` element.
		if na.kind != .Object || content_kind != .Normal || stack_n >= FAST_STACK_MAX { return false }

		f_lo := f_cur
		if intrinsics.expect(f_cur < f_end && orig_facts[f_cur].node == val_idx, false) {
			if !has_close { return false }
			for f_cur < f_end && orig_facts[f_cur].node == val_idx { f_cur += 1 }
		}
		saved_active := active_fmt
		if is_marker { active_fmt = {} }
		if is_formatting { active_fmt += {tag} }
		if !in_foreign_dispatch {
			if push_form { form_open = true }
			if tag == .Body { body_was_obj = true }
			#partial switch tag {
			case .P:      has_p += 1
			case .Button: has_button += 1
			case .Li:     has_li += 1
			case .Dd, .Dt: has_dd_dt += 1
			case .Nobr:   has_nobr += 1
			}
		}

		stack[stack_n] = Fast_Frame {
			name         = name_str,
			expected_end = cursor + tape.Node_Index(na.n),
			fact_cur     = f_lo,
			fact_end     = f_cur,
			saved_active = saved_active,
			tag          = tag,
			ns           = elem_ns,
			foreign_kind = child_fk,
			prev_mode    = mode,
			is_marker    = is_marker,
		}
		stack_n += 1
		cursor += 1
		mode = next_mode
		if skip_lf && pos < n_text {
			if p[pos] == '\n' {
				pos += 1
			} else if p[pos] == '\r' || p[pos] == '&' {
				return false
			}
		}
	}

	if stack_n != 0 || pending_cur != pending_end || cursor != count || f_cur != f_end {
		return false
	}
	if spec == .Html && mode != .After_After_Body {
		return false
	}
	return true
}
