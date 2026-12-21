package html

import "base:intrinsics"

// The insertion modes of HTML5 §13.2.6.4: each procedure reads one token and returns whether to reprocess it in the new mode.

@(private)
EOF :: Html_Token_Kind.Error

@(private)
DOCUMENT :: u32(1)

@(private)
HEADINGS :: Tags{.H1, .H2, .H3, .H4, .H5, .H6}

@(private)
on_token :: proc "contextless" (t: ^Html_Tree, tok: ^Html_Token) -> Token_Action {
	context = t.ctx
	if tok.kind == .Error { parse_error(t, tok.detail, tok.lo); return .Next }
	t.at, t.tok, t.action, t.acknowledged = tok.lo, tok, .Next, false
	skip_lf := t.skip_lf
	t.skip_lf = false
	#partial switch tok.kind {
	case .Text:
		if tok.data.mode == .Data {
			tok.data.mode = .Text
		} else if tok.data.mode == .Verbatim {
			tok.data.mode = .Text
			if .Nul in tok.data.flags { cdata_nul(t, tok.data) }
		}
		if skip_lf {
			tok.data = drop_lf(t, tok.data)
			if tok.data.n == 0 { return .Next }
		}
	case .Start_Tag, .End_Tag:
		t.tag = tag_of(t.src, tok.name)
	}
	dispatch(t, tok)
	if t.taken_to > tok.lo { t.tail = 0 } else if t.tail == 0 || t.tail < t.taken_to { t.tail = tok.lo }
	if tok.kind == .Start_Tag && .Self_Closing in tok.flags && !t.acknowledged {
		parse_error(t, .Non_Void_Html_Element_Start_Tag_With_Trailing_Solidus, tok.hi)
	}
	if t.oom || t.too_deep || t.misread { return .Stop }
	if t.foreign_open != 0 || t.in_foreign {
		if outside := in_foreign_content(t); outside != t.in_foreign {
			t.in_foreign = outside
			if t.action == .Next { t.action = .Foreign if outside else .Html }
		}
	}
	if intrinsics.expect(t.close_gen >= t.flush_at, false) { return run_flush(t) }
	return t.action
}

@(private, cold)
run_flush :: #force_no_inline proc "contextless" (t: ^Html_Tree) -> Token_Action {
	if t.flush_cb(t.flush_ctx) {
		return .Stop
	}
	return t.action
}

@(private = "file")
cdata_nul :: proc(t: ^Html_Tree, s: Span) {
	for c, i in t.src[s.lo:][:s.n] { if c == 0 { parse_error(t, .Unexpected_Null_Character, s.lo + u64(i)) } }
}

@(private)
dispatch :: #force_inline proc(t: ^Html_Tree, tok: ^Html_Token) {
	if t.in_foreign && foreign_token(t, tok) && !foreign_rules(t, tok) { return }
	for !t.oom && !t.too_deep && in_mode(t, tok) {}
}

@(private)
in_mode :: proc(t: ^Html_Tree, tok: ^Html_Token) -> bool {
	switch t.mode {
	case .Initial:              return initial(t, tok)
	case .Before_Html:          return before_html(t, tok)
	case .Before_Head:          return before_head(t, tok)
	case .In_Head:              return in_head(t, tok)
	case .In_Head_Noscript:     return in_head_noscript(t, tok)
	case .After_Head:           return after_head(t, tok)
	case .In_Body:              return in_body(t, tok)
	case .Text:                 return in_text(t, tok)
	case .In_Table:             return in_table(t, tok)
	case .In_Table_Text:        return in_table_text(t, tok)
	case .In_Caption:           return in_caption(t, tok)
	case .In_Column_Group:      return in_column_group(t, tok)
	case .In_Table_Body:        return in_table_body(t, tok)
	case .In_Row:               return in_row(t, tok)
	case .In_Cell:              return in_cell(t, tok)
	case .After_Body:           return after_body(t, tok)
	case .In_Frameset:          return in_frameset(t, tok)
	case .After_Frameset:       return after_frameset(t, tok)
	case .After_After_Body:     return after_after_body(t, tok)
	case .After_After_Frameset: return after_after_frameset(t, tok)
	case .In_Template:          return in_template(t, tok)
	}
	return false
}

@(private)
unexpected :: proc(t: ^Html_Tree, tok: ^Html_Token) {
	#partial switch tok.kind {
	case .Text:      parse_error(t, .Unexpected_Text, tok.data.lo)
	case .Start_Tag: misplaced(t, .Unexpected_Start_Tag)
	case .End_Tag:   misplaced(t, .Unexpected_End_Tag)
	case .Doctype:   misplaced(t, .Unexpected_Doctype)
	case EOF:        misplaced(t, .Unclosed_Element)
	}
}

@(private)
Char_Class :: enum u8 { Space, Nul, Other }

@(private)
char_at :: proc "contextless" (t: ^Html_Tree, s: Span, i: u32) -> (Char_Class, u32) #no_bounds_check {
	p := raw_data(t.src)[s.lo + u64(i):]
	c := p[0]
	switch {
	case CLASS[c] & C_WS != 0: return .Space, i + 1
	case c == 0:               return .Nul, i + 1
	case c == '&' && .Ref in s.flags:
		r := read_ref(p, raw_data(t.src)[s.lo + u64(s.n):], false)
		n := u32(intrinsics.ptr_sub(r.q, p))
		if r.n == 1 && CLASS[r.value[0]] & C_WS != 0 { return .Space, i + n }
		return .Other, i + max(n, 1)
	}
	return .Other, i + 1
}

@(private)
space_prefix :: proc "contextless" (t: ^Html_Tree, s: Span) -> u32 #no_bounds_check {
	i := u32(0)
	if .Ref not_in s.flags {
		p := raw_data(t.src)[s.lo:]
		for i < s.n && CLASS[p[i]] & C_WS != 0 { i += 1 }
		return i
	}
	for i < s.n {
		class, next := char_at(t, s, i)
		if class != .Space { break }
		i = next
	}
	return i
}

@(private)
has_text :: proc "contextless" (t: ^Html_Tree, s: Span) -> bool #no_bounds_check {
	if .Ref not_in s.flags {
		p := raw_data(t.src)[s.lo:]
		for i in 0 ..< s.n { if CLASS[p[i]] & C_WS == 0 && p[i] != 0 { return true } }
		return false
	}
	for i := u32(0); i < s.n; {
		class, next := char_at(t, s, i)
		if class == .Other { return true }
		i = next
	}
	return false
}

@(private)
only_nul :: proc "contextless" (t: ^Html_Tree, s: Span) -> bool #no_bounds_check {
	if .Nul not_in s.flags { return false }
	p := raw_data(t.src)[s.lo:]
	for i in 0 ..< s.n { if p[i] != 0 { return false } }
	return true
}

@(private)
head_of :: #force_inline proc "contextless" (s: Span, n: u32) -> Span { return {lo = s.lo, n = n, mode = s.mode, flags = s.flags} }

@(private)
tail_of :: #force_inline proc "contextless" (s: Span, n: u32) -> Span { return {lo = s.lo + u64(n), n = s.n - n, mode = s.mode, flags = s.flags} }

@(private)
drop_lf :: proc "contextless" (t: ^Html_Tree, s: Span) -> Span #no_bounds_check {
	p := raw_data(t.src)[s.lo:]
	switch p[0] {
	case '\n': return tail_of(s, 1)
	case '\r': return tail_of(s, 2 if s.n > 1 && p[1] == '\n' else 1)
	case '&':
		if .Ref in s.flags {
			r := read_ref(p, p[s.n:], false)
			if r.n == 1 && r.value[0] == '\n' { return tail_of(s, u32(intrinsics.ptr_sub(r.q, p))) }
		}
	}
	return s
}

@(private)
skip_spaces :: #force_inline proc(t: ^Html_Tree, tok: ^Html_Token) -> bool {
	n := space_prefix(t, tok.data)
	if n == tok.data.n { return true }
	tok.data = tail_of(tok.data, n)
	return false
}

@(private)
take_space :: proc(t: ^Html_Tree, tok: ^Html_Token, body := false) -> bool {
	n := space_prefix(t, tok.data)
	if n > 0 { insert_spaces_as(t, head_of(tok.data, n), body) }
	tok.data = tail_of(tok.data, n)
	return tok.data.n > 0
}

@(private)
insert_spaces :: proc(t: ^Html_Tree, s: Span, body := false) {
	run_lo, i := u32(0), u32(0)
	reported := false
	for i < s.n {
		class, next := char_at(t, s, i)
		if class != .Space {
			if i > run_lo { insert_spaces_as(t, head_of(tail_of(s, run_lo), i - run_lo), body) }
			if !reported { parse_error(t, .Unexpected_Text, s.lo + u64(i)); reported = true }
			run_lo = next
		} else {
			reported = false
		}
		i = next
	}
	if s.n > run_lo { insert_spaces_as(t, tail_of(s, run_lo), body) }
}

@(private)
insert_spaces_as :: #force_inline proc(t: ^Html_Tree, s: Span, body: bool) {
	if body { body_text(t, s) } else { insert_text(t, s) }
}

@(private)
body_text :: proc(t: ^Html_Tree, s: Span) {
	if only_nul(t, s) { return }
	reconstruct(t)
	insert_text(t, s)
	if t.frameset_ok && has_text(t, s) { clear_frameset_ok(t) }
}

@(private)
acknowledge :: #force_inline proc "contextless" (t: ^Html_Tree) { t.acknowledged = true }

@(private)
insert_void :: #force_inline proc(t: ^Html_Tree, tok: ^Html_Token) -> bool {
	if _, ok := insert_for(t, tok); !ok { return false }
	pop_current(t)
	t.acknowledged = true
	return true
}

@(private)
text_element :: proc(t: ^Html_Tree, tok: ^Html_Token, action: Token_Action) {
	if _, ok := insert_for(t, tok); !ok { return }
	t.action, t.original, t.mode = action, t.mode, .Text
}

@(private)
initial :: proc(t: ^Html_Tree, tok: ^Html_Token) -> bool {
	#partial switch tok.kind {
	case .Text:                 if skip_spaces(t, tok) { return false }
	case .Comment, .Instruction: insert_misc(t, tok, DOCUMENT); return false
	case .Doctype:              doctype(t, tok); t.mode = .Before_Html; return false
	}
	misplaced(t, .Missing_Doctype)
	t.quirks, t.mode = .Quirks, .Before_Html
	return true
}

@(private)
doctype :: proc(t: ^Html_Tree, tok: ^Html_Token) {
	r0, r1, r2 := decode_room_needed(tok.name), decode_room_needed(tok.system_id), decode_room_needed(tok.public_id)
	if r0 < 0 || r1 < 0 || r2 < 0 || r0 > max(int) - r1 || r0 + r1 > max(int) - r2 {
		t.oom = true
		return
	}
	if total := r0 + r1 + r2; total > 0 {
		if err := resize(&t.scratch, total); err != nil {
			t.oom = true
			return
		}
	}
	name, _ := decode(span_src(t, tok.name), tok.name, t.scratch[0:])
	public_missing, system_missing := .Missing in tok.public_id.flags, .Missing in tok.system_id.flags
	system, _ := decode(span_src(t, tok.system_id), tok.system_id, t.scratch[r0:])
	if name != "html" || !public_missing || !system_missing && system != "about:legacy-compat" { misplaced(t, .Bad_Doctype) }
	if n := new_node(t, make_node(.Doctype, tok.lo, tok.hi, tok.name)); n != 0 { link(t, DOCUMENT, n, 0) }
	t.public_id, t.system_id = tok.public_id, tok.system_id
	public, _ := decode(span_src(t, tok.public_id), tok.public_id, t.scratch[r0 + r1:])
	switch {
	case .Force_Quirks in tok.flags || name != "html" || quirks_ids(public, system, system_missing):
		t.quirks = .Quirks
	case has_prefix_in(public, LIMITED_PREFIXES[:]) || !system_missing && has_prefix_in(public, HTML401_PREFIXES[:]):
		t.quirks = .Limited
	}
}

@(private)
quirks_ids :: proc "contextless" (public, system: string, system_missing: bool) -> bool {
	for id in QUIRKS_PUBLIC { if ascii_fold_equal(public, id) { return true } }
	if ascii_fold_equal(system, QUIRKS_SYSTEM) { return true }
	return has_prefix_in(public, QUIRKS_PREFIXES[:]) || system_missing && has_prefix_in(public, HTML401_PREFIXES[:])
}

@(private)
has_prefix_in :: proc "contextless" (s: string, prefixes: []string) -> bool {
	for p in prefixes { if len(s) >= len(p) && ascii_fold_equal(s[:len(p)], p) { return true } }
	return false
}

@(private, rodata)
QUIRKS_PUBLIC := [?]string{"-//w3o//dtd w3 html strict 3.0//en//", "-/w3c/dtd html 4.0 transitional/en", "html"}
@(private)
QUIRKS_SYSTEM :: "http://www.ibm.com/data/dtd/v11/ibmxhtml1-transitional.dtd"
@(private, rodata)
HTML401_PREFIXES := [?]string{"-//w3c//dtd html 4.01 frameset//", "-//w3c//dtd html 4.01 transitional//"}
@(private, rodata)
LIMITED_PREFIXES := [?]string{"-//w3c//dtd xhtml 1.0 frameset//", "-//w3c//dtd xhtml 1.0 transitional//"}
@(private, rodata)
QUIRKS_PREFIXES := [?]string {
	"+//silmaril//dtd html pro v0r11 19970101//", "-//as//dtd html 3.0 aswedit + extensions//", "-//advasoft ltd//dtd html 3.0 aswedit + extensions//",
	"-//ietf//dtd html 2.0 level 1//", "-//ietf//dtd html 2.0 level 2//", "-//ietf//dtd html 2.0 strict level 1//", "-//ietf//dtd html 2.0 strict level 2//",
	"-//ietf//dtd html 2.0 strict//", "-//ietf//dtd html 2.0//", "-//ietf//dtd html 2.1e//", "-//ietf//dtd html 3.0//", "-//ietf//dtd html 3.2 final//",
	"-//ietf//dtd html 3.2//", "-//ietf//dtd html 3//", "-//ietf//dtd html level 0//", "-//ietf//dtd html level 1//", "-//ietf//dtd html level 2//",
	"-//ietf//dtd html level 3//", "-//ietf//dtd html strict level 0//", "-//ietf//dtd html strict level 1//", "-//ietf//dtd html strict level 2//",
	"-//ietf//dtd html strict level 3//", "-//ietf//dtd html strict//", "-//ietf//dtd html//", "-//metrius//dtd metrius presentational//",
	"-//microsoft//dtd internet explorer 2.0 html strict//", "-//microsoft//dtd internet explorer 2.0 html//", "-//microsoft//dtd internet explorer 2.0 tables//",
	"-//microsoft//dtd internet explorer 3.0 html strict//", "-//microsoft//dtd internet explorer 3.0 html//", "-//microsoft//dtd internet explorer 3.0 tables//",
	"-//netscape comm. corp.//dtd html//", "-//netscape comm. corp.//dtd strict html//", "-//o'reilly and associates//dtd html 2.0//",
	"-//o'reilly and associates//dtd html extended 1.0//", "-//o'reilly and associates//dtd html extended relaxed 1.0//",
	"-//sq//dtd html 2.0 hotmetal + extensions//", "-//softquad software//dtd hotmetal pro 6.0::19990601::extensions to html 4.0//",
	"-//softquad//dtd hotmetal pro 4.0::19971010::extensions to html 4.0//", "-//spyglass//dtd html 2.0 extended//",
	"-//sun microsystems corp.//dtd hotjava html//", "-//sun microsystems corp.//dtd hotjava strict html//", "-//w3c//dtd html 3 1995-03-24//",
	"-//w3c//dtd html 3.2 draft//", "-//w3c//dtd html 3.2 final//", "-//w3c//dtd html 3.2//", "-//w3c//dtd html 3.2s draft//",
	"-//w3c//dtd html 4.0 frameset//", "-//w3c//dtd html 4.0 transitional//", "-//w3c//dtd html experimental 19960712//",
	"-//w3c//dtd html experimental 970421//", "-//w3c//dtd w3 html//", "-//w3o//dtd w3 html 3.0//", "-//webtechs//dtd mozilla html 2.0//",
	"-//webtechs//dtd mozilla html//",
}

@(private)
before_html :: proc(t: ^Html_Tree, tok: ^Html_Token) -> bool {
	#partial switch tok.kind {
	case .Doctype:               misplaced(t, .Unexpected_Doctype); return false
	case .Comment, .Instruction: insert_misc(t, tok, DOCUMENT); return false
	case .Text:                  if skip_spaces(t, tok) { return false }
	case .Start_Tag:
		if t.tag == .Html {
			n := element_for(t, tok, .Html)
			if t.oom { return false }
			link(t, DOCUMENT, n, 0)
			_ = push(t, n)
			t.mode = .Before_Head
			return false
		}
	case .End_Tag:
		if t.tag not_in (Tags{.Head, .Body, .Html, .Br}) { misplaced(t, .Unexpected_End_Tag); return false }
	}
	n := implied(t, .Html)
	if t.oom { return false }
	link(t, DOCUMENT, n, 0)
	if !push(t, n) { return false }
	t.mode = .Before_Head
	return true
}

@(private)
before_head :: proc(t: ^Html_Tree, tok: ^Html_Token) -> bool {
	#partial switch tok.kind {
	case .Text:                  if skip_spaces(t, tok) { return false }
	case .Comment, .Instruction: insert_misc(t, tok); return false
	case .Doctype:               misplaced(t, .Unexpected_Doctype); return false
	case .Start_Tag:
		if t.tag == .Html { return in_body(t, tok) }
		if t.tag == .Head {
			if head, ok := insert_for(t, tok); ok { t.head, t.mode = head, .In_Head }
			return false
		}
	case .End_Tag:
		if t.tag not_in (Tags{.Head, .Body, .Html, .Br}) { misplaced(t, .Unexpected_End_Tag); return false }
	}
	head, ok := insert_implied(t, .Head)
	if !ok { return false }
	t.head, t.mode = head, .In_Head
	return true
}

@(private)
in_head :: proc(t: ^Html_Tree, tok: ^Html_Token) -> bool {
	#partial switch tok.kind {
	case .Text:                  if !take_space(t, tok) { return false }
	case .Comment, .Instruction: insert_misc(t, tok); return false
	case .Doctype:               misplaced(t, .Unexpected_Doctype); return false
	case .Start_Tag:
		#partial switch t.tag {
		case .Html: return in_body(t, tok)
		case .Base, .Basefont, .Bgsound, .Link, .Meta:
			if insert_void(t, tok) && t.tag == .Meta && t.tentative { meta_changes_encoding(t, tok.attrs) }
			return false
		case .Title:            text_element(t, tok, .Rcdata); return false
		case .Noframes, .Style: text_element(t, tok, .Rawtext); return false
		case .Script:           text_element(t, tok, .Script_Data); return false
		case .Noscript:
			if t.scripting { text_element(t, tok, .Rawtext) } else if _, ok := insert_for(t, tok); ok { t.mode = .In_Head_Noscript }
			return false
		case .Template:
			if _, ok := insert_for(t, tok); !ok { return false }
			push_marker(t)
			clear_frameset_ok(t)
			t.mode = .In_Template
			if _, err := append(&t.templates, Insertion_Mode.In_Template); err != nil { t.oom = true }
			return false
		case .Head: misplaced(t, .Unexpected_Start_Tag); return false
		}
	case .End_Tag:
		#partial switch t.tag {
		case .Head:             pop_current(t); t.mode = .After_Head; return false
		case .Template:         close_template(t); return false
		case .Body, .Html, .Br:
		case:                   misplaced(t, .Unexpected_End_Tag); return false
		}
	}
	pop_current(t)
	t.mode = .After_Head
	return true
}

@(private)
close_template :: proc(t: ^Html_Tree) {
	if !has_template(t) { misplaced(t, .Unexpected_End_Tag); return }
	pop_closed(t, .Template, class = .Thorough_End)
	clear_to_marker(t)
	pop(&t.templates)
	reset_insertion_mode(t)
}

@(private)
in_head_noscript :: proc(t: ^Html_Tree, tok: ^Html_Token) -> bool {
	#partial switch tok.kind {
	case .Doctype:               misplaced(t, .Unexpected_Doctype); return false
	case .Comment, .Instruction: return in_head(t, tok)
	case .Text:                  if !take_space(t, tok) { return false }
	case .Start_Tag:
		#partial switch t.tag {
		case .Html:                                             return in_body(t, tok)
		case .Basefont, .Bgsound, .Link, .Meta, .Noframes, .Style: return in_head(t, tok)
		case .Head, .Noscript:                                  misplaced(t, .Unexpected_Start_Tag); return false
		}
	case .End_Tag:
		if t.tag == .Noscript { pop_current(t); t.mode = .In_Head; return false }
		if t.tag != .Br { misplaced(t, .Unexpected_End_Tag); return false }
	}
	unexpected(t, tok)
	pop_current(t)
	t.mode = .In_Head
	return true
}

@(private)
after_head :: proc(t: ^Html_Tree, tok: ^Html_Token) -> bool {
	#partial switch tok.kind {
	case .Text:                  if !take_space(t, tok) { return false }
	case .Comment, .Instruction: insert_misc(t, tok); return false
	case .Doctype:               misplaced(t, .Unexpected_Doctype); return false
	case .Start_Tag:
		#partial switch t.tag {
		case .Html: return in_body(t, tok)
		case .Body:
			if _, ok := insert_for(t, tok); ok { t.frameset_ok, t.mode, t.head_done = false, .In_Body, true; t.close_gen += 1; t.reclaim_from = 0 }
			return false
		case .Frameset:
			if _, ok := insert_for(t, tok); ok { t.mode, t.head_done = .In_Frameset, true; t.close_gen += 1; t.reclaim_from = 0 }
			return false
		case .Base, .Basefont, .Bgsound, .Link, .Meta, .Noframes, .Script, .Style, .Template, .Title:
			misplaced(t, .Unexpected_Start_Tag)
			if push(t, t.head) { in_head(t, tok); remove_from_stack(t, t.head) }
			return false
		case .Head: misplaced(t, .Unexpected_Start_Tag); return false
		}
	case .End_Tag:
		if t.tag == .Template { return in_head(t, tok) }
		if t.tag not_in (Tags{.Body, .Html, .Br}) { misplaced(t, .Unexpected_End_Tag); return false }
	}
	if _, ok := insert_implied(t, .Body); !ok { return false }
	t.frameset_ok, t.mode, t.head_done = true, .In_Body, true
	t.close_gen += 1
	return true
}

