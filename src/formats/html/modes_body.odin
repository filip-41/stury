package html

// HTML5 tree-construction body, text, table, frameset, and template insertion modes.

@(private)
in_body :: proc(t: ^Html_Tree, tok: ^Html_Token) -> bool {
	switch tok.kind {
	case .Text:                  body_text(t, tok.data)
	case .Comment, .Instruction: insert_misc(t, tok)
	case .Doctype:               misplaced(t, .Unexpected_Doctype)
	case .Start_Tag:             return body_start_tag(t, tok)
	case .End_Tag:               return body_end_tag(t, tok)
	case EOF:
		if len(t.templates) > 0 { return in_template(t, tok) }
		check_open_at_end(t)
	}
	return false
}

@(private)
body_start_tag :: proc(t: ^Html_Tree, tok: ^Html_Token) -> bool {
	#partial switch t.tag {
	case .Html:
		misplaced(t, .Unexpected_Start_Tag)
		if !has_template(t) { merge_attrs(t, t.stack[0], tok) }
	case .Base, .Basefont, .Bgsound, .Link, .Meta, .Noframes, .Script, .Style, .Template, .Title:
		return in_head(t, tok)
	case .Body:
		misplaced(t, .Unexpected_Start_Tag)
		if len(t.stack) > 1 && is_html(tree_node(t, t.stack[1]), .Body) && !has_template(t) {
			clear_frameset_ok(t)
			merge_attrs(t, t.stack[1], tok)
		}
	case .Frameset:
		misplaced(t, .Unexpected_Start_Tag)
		if len(t.stack) > 1 && is_html(tree_node(t, t.stack[1]), .Body) && t.frameset_ok {
			unlink(t, t.stack[1]); pop_to(t, 1); insert_for(t, tok); t.mode = .In_Frameset
		}
	case .Address, .Article, .Aside, .Blockquote, .Center, .Details, .Dialog, .Dir, .Div, .Dl, .Fieldset, .Figcaption, .Figure, .Footer, .Header, .Hgroup, .Main, .Menu, .Nav, .Ol, .P, .Search, .Section, .Summary, .Ul:
		close_open_p(t); insert_for(t, tok)
	case .H1, .H2, .H3, .H4, .H5, .H6:
		close_open_p(t)
		if .Heading in classes(current_node(t)) { misplaced(t, .Unexpected_Start_Tag); pop_current(t) }
		insert_for(t, tok)
	case .Pre, .Listing:
		close_open_p(t); insert_for(t, tok); t.skip_lf = true; clear_frameset_ok(t)
	case .Form:
		template := in_template_contents(t)
		if t.form != 0 && !template { misplaced(t, .Unexpected_Start_Tag); return false }
		close_open_p(t)
		form := insert_for(t, tok)
		if !template { t.form = form }
	case .Li, .Dd, .Dt:
		clear_frameset_ok(t)
		close_list_item(t, {.Li} if t.tag == .Li else {.Dd, .Dt})
		close_open_p(t)
		insert_for(t, tok)
	case .Plaintext:
		close_open_p(t); insert_for(t, tok); t.action = .Plaintext
	case .Button:
		if in_scope(t, {.Button}) { misplaced(t, .Unexpected_Start_Tag); close_implied(t); pop_until(t, {.Button}) }
		reconstruct(t); insert_for(t, tok); clear_frameset_ok(t)
	case .A:
		if i := active_after_marker(t, .A); i >= 0 {
			misplaced(t, .Misnested_Tag)
			a := t.active[i]
			if adoption_agency(t, .A) { any_other_end_tag(t, tok) }
			if j := active_index(t, a); j >= 0 { active_remove(t, j) }
			if .Open in tree_node(t, a).flags { remove_from_stack(t, a) }
		}
		reconstruct(t); push_active(t, insert_for(t, tok))
	case .B, .Big, .Code, .Em, .Font, .I, .S, .Small, .Strike, .Strong, .Tt, .U:
		reconstruct(t); push_active(t, insert_for(t, tok))
	case .Nobr:
		reconstruct(t)
		if in_scope(t, {.Nobr}) {
			misplaced(t, .Misnested_Tag)
			if adoption_agency(t, .Nobr) { any_other_end_tag(t, tok) }
			reconstruct(t)
		}
		push_active(t, insert_for(t, tok))
	case .Applet, .Marquee, .Object:
		reconstruct(t)
		if _, ok := insert_for(t, tok); ok { push_marker(t); clear_frameset_ok(t) }
	case .Table:
		if t.quirks != .Quirks { close_open_p(t) }
		if _, ok := insert_for(t, tok); ok { clear_frameset_ok(t); t.mode = .In_Table }
	case .Image:
		misplaced(t, .Unexpected_Start_Tag); t.tag = .Img; return body_start_tag(t, tok)
	case .Area, .Br, .Embed, .Img, .Keygen, .Wbr:
		reconstruct(t)
		if insert_void(t, tok) { clear_frameset_ok(t) }
	case .Input:
		if in_select_context(t) { misplaced(t, .Unexpected_Start_Tag); return false }
		if in_scope(t, {.Select}) { misplaced(t, .Unexpected_Start_Tag); pop_until(t, {.Select}) }
		reconstruct(t)
		if !insert_void(t, tok) { return false }
		if found, hidden := attr_value_is(t, tok.attrs, "type", "hidden"); !found || !hidden { clear_frameset_ok(t) }
	case .Param, .Source, .Track:
		insert_void(t, tok)
	case .Hr:
		close_open_p(t)
		if in_scope(t, {.Select}) {
			close_implied(t)
			if in_scope(t, {.Option, .Optgroup}) { misplaced(t, .Unexpected_Start_Tag) }
		}
		if insert_void(t, tok) { clear_frameset_ok(t) }
	case .Textarea:
		if _, ok := insert_for(t, tok); ok {
			t.skip_lf, t.action, t.original, t.mode = true, .Rcdata, t.mode, .Text
			clear_frameset_ok(t)
		}
	case .Xmp:
		close_open_p(t); reconstruct(t); clear_frameset_ok(t); text_element(t, tok, .Rawtext)
	case .Iframe:
		clear_frameset_ok(t); text_element(t, tok, .Rawtext)
	case .Noembed:
		text_element(t, tok, .Rawtext)
	case .Noscript:
		if t.scripting { text_element(t, tok, .Rawtext) } else { reconstruct(t); insert_for(t, tok) }
	case .Selectedcontent:
		reconstruct(t); insert_for(t, tok); t.selected = true; t.sel_cache.sel = 0
	case .Select:
		if in_select_context(t) { misplaced(t, .Unexpected_Start_Tag); return false }
		if in_scope(t, {.Select}) { misplaced(t, .Unexpected_Start_Tag); pop_until(t, {.Select}); return false }
		reconstruct(t); insert_for(t, tok); clear_frameset_ok(t)
	case .Option, .Optgroup:
		if in_scope(t, {.Select}) {
			if t.tag == .Option {
				close_implied(t, .Optgroup)
				if in_scope(t, {.Option}) { misplaced(t, .Unexpected_Start_Tag) }
			} else {
				close_implied(t)
				if in_scope(t, {.Option, .Optgroup}) { misplaced(t, .Unexpected_Start_Tag) }
			}
		} else if is_html(current_node(t), .Option) {
			pop_current(t)
		}
		reconstruct(t); insert_for(t, tok)
	case .Rb, .Rtc:
		if in_scope(t, {.Ruby}) {
			close_implied(t)
			if !is_html(current_node(t), .Ruby) { misplaced(t, .Unexpected_Start_Tag) }
		}
		insert_for(t, tok)
	case .Rp, .Rt:
		if in_scope(t, {.Ruby}) {
			close_implied(t, .Rtc)
			if n := current_node(t); !is_html(n, .Rtc) && !is_html(n, .Ruby) { misplaced(t, .Unexpected_Start_Tag) }
		}
		insert_for(t, tok)
	case .Math, .Svg:
		reconstruct(t)
		if insert_foreign(t, tok, .Math if t.tag == .Math else .Svg) && .Self_Closing in tok.flags { pop_current(t); t.acknowledged = true }
	case .Caption, .Col, .Colgroup, .Frame, .Head, .Tbody, .Td, .Tfoot, .Th, .Thead, .Tr:
		misplaced(t, .Unexpected_Start_Tag)
	case:
		reconstruct(t); insert_for(t, tok)
	}
	return false
}

@(private)
close_list_item :: proc(t: ^Html_Tree, tags: Tags) {
	#reverse for m in t.stack {
		n := tree_node(t, m)
		if n.tag in tags && n.ns == .Html { pop_closed(t, n.tag, except = n.tag); return }
		if .Special in classes(n) && n.tag not_in (Tags{.Address, .Div, .P}) { return }
	}
}

@(private)
body_end_tag :: proc(t: ^Html_Tree, tok: ^Html_Token) -> bool {
	tag := t.tag
	#partial switch tag {
	case .Body, .Html:
		if !in_scope(t, {.Body}) { misplaced(t, .Unexpected_End_Tag); return false }
		check_open_at_end(t)
		t.mode = .After_Body
		if t.body_end.n == 0 { t.body_end = {lo = tok.lo, n = u32(tok.hi - tok.lo)} }
		return tag == .Html
	case .Address, .Article, .Aside, .Blockquote, .Button, .Center, .Details, .Dialog, .Dir, .Div, .Dl, .Fieldset, .Figcaption, .Figure, .Footer, .Header, .Hgroup, .Listing, .Main, .Menu, .Nav, .Ol, .Pre, .Search, .Section, .Select, .Summary, .Ul, .Dd, .Dt:
		close_element(t, tag, SCOPE)
	case .Li: close_element(t, .Li, LIST_SCOPE)
	case .Form:
		if in_template_contents(t) { close_element(t, .Form, SCOPE); return false }
		node := t.form
		t.form = 0
		if node == 0 || !node_in_scope(t, node) { misplaced(t, .Unexpected_End_Tag); return false }
		close_implied(t)
		if current(t) != node { misplaced(t, .Unclosed_Element) }
		remove_from_stack(t, node)
	case .P:
		if !in_scope(t, {.P}, BUTTON_SCOPE) { misplaced(t, .Unexpected_End_Tag); insert_implied(t, .P) }
		close_p(t)
	case .H1, .H2, .H3, .H4, .H5, .H6:
		if !in_scope(t, HEADINGS) { misplaced(t, .Unexpected_End_Tag); return false }
		pop_closed(t, tag, HEADINGS)
	case .A, .B, .Big, .Code, .Em, .Font, .I, .Nobr, .S, .Small, .Strike, .Strong, .Tt, .U:
		if adoption_agency(t, tag) { any_other_end_tag(t, tok) }
	case .Applet, .Marquee, .Object:
		if close_element(t, tag, SCOPE) { clear_to_marker(t) }
	case .Br:
		misplaced(t, .Unexpected_End_Tag)
		reconstruct(t)
		if _, ok := insert_implied(t, .Br); ok { pop_current(t); clear_frameset_ok(t) }
	case .Template: return in_head(t, tok)
	case:           any_other_end_tag(t, tok)
	}
	return false
}

@(private)
close_element :: proc(t: ^Html_Tree, tag: Tag, bound: Tag_Classes) -> bool {
	if !in_scope(t, {tag}, bound) { misplaced(t, .Unexpected_End_Tag); return false }
	pop_closed(t, tag, except = tag if tag == .Li || tag == .Dd || tag == .Dt else .Other)
	return true
}

@(private)
any_other_end_tag :: proc(t: ^Html_Tree, tok: ^Html_Token) {
	#reverse for m, i in t.stack {
		n := tree_node(t, m)
		if n.ns == .Html && n.tag == t.tag && (t.tag != .Other || names_equal_tree(t, node_name(n), tok.name)) {
			close_implied(t, t.tag)
			if m != current(t) { misplaced(t, .Unclosed_Element) }
			pop_to(t, i)
			return
		}
		if .Special in classes(n) { misplaced(t, .Unexpected_End_Tag); return }
	}
}

@(private)
in_text :: proc(t: ^Html_Tree, tok: ^Html_Token) -> bool {
	#partial switch tok.kind {
	case .Text:    insert_text(t, tok.data)
	case EOF:      misplaced(t, .Unclosed_Element); pop_current(t); t.mode = t.original; return true
	case .End_Tag: pop_current(t); t.mode = t.original
	}
	return false
}

@(private)
in_table :: proc(t: ^Html_Tree, tok: ^Html_Token) -> (again: bool) {
	switch tok.kind {
	case .Text:
		if n := current_node(t); .Foster in classes(n) || is_html(n, .Template) {
			clear(&t.pending)
			t.pending_text = has_text(t, tok.data)
			if _, err := append(&t.pending, tok.data); err != nil { t.oom = true }
			t.original, t.mode = t.mode, .In_Table_Text
			return false
		}
	case .Comment, .Instruction: insert_misc(t, tok); return false
	case .Doctype:               misplaced(t, .Unexpected_Doctype); return false
	case .Start_Tag:
		#partial switch t.tag {
		case .Caption:
			clear_to(t, .Table_Scope); push_marker(t)
			if _, ok := insert_for(t, tok); ok { t.mode = .In_Caption }
			return false
		case .Colgroup:
			clear_to(t, .Table_Scope)
			if _, ok := insert_for(t, tok); ok { t.mode = .In_Column_Group }
			return false
		case .Col:
			clear_to(t, .Table_Scope)
			if _, ok := insert_implied(t, .Colgroup); !ok { return false }
			t.mode = .In_Column_Group; return true
		case .Tbody, .Tfoot, .Thead:
			clear_to(t, .Table_Scope)
			if _, ok := insert_for(t, tok); ok { t.mode = .In_Table_Body }
			return false
		case .Td, .Th, .Tr:
			clear_to(t, .Table_Scope)
			if _, ok := insert_implied(t, .Tbody); !ok { return false }
			t.mode = .In_Table_Body; return true
		case .Table:
			misplaced(t, .Unexpected_Start_Tag)
			if !in_scope(t, {.Table}, TABLE_SCOPE) { return false }
			pop_until(t, {.Table}); reset_insertion_mode(t); return true
		case .Style, .Script, .Template: return in_head(t, tok)
		case .Input:
			if _, hidden := attr_value_is(t, tok.attrs, "type", "hidden"); hidden {
				misplaced(t, .Unexpected_Start_Tag); insert_void(t, tok); return false
			}
		case .Form:
			misplaced(t, .Unexpected_Start_Tag)
			template := in_template_contents(t)
			if t.form != 0 && !template { return false }
			form, ok := insert_for(t, tok)
			if !ok { return false }
			if !template { t.form = form }
			pop_current(t); return false
		}
	case .End_Tag:
		#partial switch t.tag {
		case .Table:
			if !in_scope(t, {.Table}, TABLE_SCOPE) { misplaced(t, .Unexpected_End_Tag); return false }
			pop_until(t, {.Table}); reset_insertion_mode(t); return false
		case .Body, .Caption, .Col, .Colgroup, .Html, .Tbody, .Td, .Tfoot, .Th, .Thead, .Tr:
			misplaced(t, .Unexpected_End_Tag); return false
		case .Template: return in_head(t, tok)
		}
	case EOF: return in_body(t, tok)
	}
	unexpected(t, tok)
	t.foster = true
	again = in_body(t, tok)
	t.foster = false
	return
}

@(private = "file")
TABLE_CHILD_TAGS :: Tags{.Caption, .Colgroup, .Col, .Tbody, .Tfoot, .Thead, .Tr, .Td, .Th}

// Streaming-only optimization (`t.flush_cb != nil`): whitespace inside a table container that already
// has (or is opening) a child element emits no token, so skip creating throwaway `.Text` nodes/pieces.
@(private = "file")
skip_table_ws :: #force_inline proc(t: ^Html_Tree, tok: ^Html_Token) -> bool {
	if t.flush_cb == nil || len(t.pending) != 1 || t.pending[0].flags & {.Nul, .Ref} != {} { return false }
	cur := current_node(t)
	if is_html(cur, .Template) { return false }
	if .Has_Elem in cur.flags { return true }
	if tok.kind != .Start_Tag { return false }
	#partial switch t.original {
	case .In_Row:        return t.tag == .Td || t.tag == .Th
	case .In_Table_Body: return t.tag == .Tr || t.tag == .Td || t.tag == .Th
	case .In_Table:      return t.tag in TABLE_CHILD_TAGS
	}
	return false
}

@(private)
in_table_text :: proc(t: ^Html_Tree, tok: ^Html_Token) -> bool {
	if tok.kind == .Text {
		t.pending_text ||= has_text(t, tok.data)
		if _, err := append(&t.pending, tok.data); err != nil { t.oom = true }
		return false
	}
	if t.pending_text {
		parse_error(t, .Unexpected_Text, t.pending[0].lo)
		t.foster = true
		for s in t.pending { body_text(t, s) }
		t.foster = false
	} else if skip_table_ws(t, tok) {
		if t.tail == 0 { s := t.pending[0]; t.taken_to = max(t.taken_to, s.lo + u64(s.n)) }
	} else {
		for s in t.pending { insert_text(t, s) }
	}
	clear(&t.pending)
	t.mode = t.original
	return true
}

@(private)
close_caption :: proc(t: ^Html_Tree) -> bool {
	if !in_scope(t, {.Caption}, TABLE_SCOPE) { misplaced(t, .Unexpected_End_Tag); return false }
	pop_closed(t, .Caption); clear_to_marker(t); t.mode = .In_Table
	return true
}

@(private)
in_caption :: proc(t: ^Html_Tree, tok: ^Html_Token) -> bool {
	#partial switch tok.kind {
	case .End_Tag:
		#partial switch t.tag {
		case .Caption: close_caption(t); return false
		case .Table:   return close_caption(t)
		case .Body, .Col, .Colgroup, .Html, .Tbody, .Td, .Tfoot, .Th, .Thead, .Tr: misplaced(t, .Unexpected_End_Tag); return false
		}
	case .Start_Tag:
		if t.tag in TABLE_CHILD_TAGS { return close_caption(t) }
	}
	return in_body(t, tok)
}

@(private)
in_column_group :: proc(t: ^Html_Tree, tok: ^Html_Token) -> bool {
	switch tok.kind {
	case .Text:                  if !take_space(t, tok) { return false }
	case .Comment, .Instruction: insert_misc(t, tok); return false
	case .Doctype:               misplaced(t, .Unexpected_Doctype); return false
	case .Start_Tag:
		#partial switch t.tag {
		case .Html:     return in_body(t, tok)
		case .Col:      insert_void(t, tok); return false
		case .Template: return in_head(t, tok)
		}
	case .End_Tag:
		#partial switch t.tag {
		case .Template: return in_head(t, tok)
		case .Colgroup:
			if !is_html(current_node(t), .Colgroup) { misplaced(t, .Unexpected_End_Tag); return false }
			pop_current(t); t.mode = .In_Table; return false
		case .Col: misplaced(t, .Unexpected_End_Tag); return false
		}
	case EOF: return in_body(t, tok)
	}
	if !is_html(current_node(t), .Colgroup) { unexpected(t, tok); return false }
	pop_current(t); t.mode = .In_Table
	return true
}

@(private)
close_table_ctx :: proc(t: ^Html_Tree, tags: Tags, ctx: Tag_Class, next: Insertion_Mode) -> bool {
	if !in_scope(t, tags, TABLE_SCOPE) { misplaced(t, .Unexpected_End_Tag); return false }
	clear_to(t, ctx); pop_current(t); t.mode = next
	return true
}

@(private)
in_table_body :: proc(t: ^Html_Tree, tok: ^Html_Token) -> bool {
	#partial switch tok.kind {
	case .Start_Tag:
		#partial switch t.tag {
		case .Tr:
			clear_to(t, .Body_Context)
			if _, ok := insert_for(t, tok); ok { t.mode = .In_Row }
			return false
		case .Th, .Td:
			misplaced(t, .Unexpected_Start_Tag); clear_to(t, .Body_Context)
			if _, ok := insert_implied(t, .Tr); !ok { return false }
			t.mode = .In_Row; return true
		case .Caption, .Col, .Colgroup, .Tbody, .Tfoot, .Thead:
			return close_table_ctx(t, {.Tbody, .Thead, .Tfoot}, .Body_Context, .In_Table)
		}
	case .End_Tag:
		#partial switch t.tag {
		case .Tbody, .Tfoot, .Thead:
			close_table_ctx(t, {t.tag}, .Body_Context, .In_Table); return false
		case .Table:
			return close_table_ctx(t, {.Tbody, .Thead, .Tfoot}, .Body_Context, .In_Table)
		case .Body, .Caption, .Col, .Colgroup, .Html, .Td, .Th, .Tr:
			misplaced(t, .Unexpected_End_Tag); return false
		}
	}
	return in_table(t, tok)
}

@(private)
in_row :: proc(t: ^Html_Tree, tok: ^Html_Token) -> bool {
	#partial switch tok.kind {
	case .Start_Tag:
		#partial switch t.tag {
		case .Th, .Td:
			clear_to(t, .Row_Context)
			if _, ok := insert_for(t, tok); ok { t.mode = .In_Cell; push_marker(t) }
			return false
		case .Caption, .Col, .Colgroup, .Tbody, .Tfoot, .Thead, .Tr:
			return close_table_ctx(t, {.Tr}, .Row_Context, .In_Table_Body)
		}
	case .End_Tag:
		#partial switch t.tag {
		case .Tr:    close_table_ctx(t, {.Tr}, .Row_Context, .In_Table_Body); return false
		case .Table: return close_table_ctx(t, {.Tr}, .Row_Context, .In_Table_Body)
		case .Tbody, .Tfoot, .Thead:
			if !in_scope(t, {t.tag}, TABLE_SCOPE) { misplaced(t, .Unexpected_End_Tag); return false }
			return in_scope(t, {.Tr}, TABLE_SCOPE) && close_table_ctx(t, {.Tr}, .Row_Context, .In_Table_Body)
		case .Body, .Caption, .Col, .Colgroup, .Html, .Td, .Th:
			misplaced(t, .Unexpected_End_Tag); return false
		}
	}
	return in_table(t, tok)
}

@(private)
close_cell :: proc(t: ^Html_Tree) {
	close_implied(t)
	if n := current_node(t); !is_html(n, .Td) && !is_html(n, .Th) { misplaced(t, .Unclosed_Element) }
	pop_until(t, {.Td, .Th}); clear_to_marker(t); t.mode = .In_Row
}

@(private)
in_cell :: proc(t: ^Html_Tree, tok: ^Html_Token) -> bool {
	#partial switch tok.kind {
	case .End_Tag:
		#partial switch t.tag {
		case .Td, .Th:
			if !in_scope(t, {t.tag}, TABLE_SCOPE) { misplaced(t, .Unexpected_End_Tag); return false }
			pop_closed(t, t.tag); clear_to_marker(t); t.mode = .In_Row; return false
		case .Body, .Caption, .Col, .Colgroup, .Html:
			misplaced(t, .Unexpected_End_Tag); return false
		case .Table, .Tbody, .Tfoot, .Thead, .Tr:
			if !in_scope(t, {t.tag}, TABLE_SCOPE) { misplaced(t, .Unexpected_End_Tag); return false }
			close_cell(t); return true
		}
	case .Start_Tag:
		if t.tag in TABLE_CHILD_TAGS { close_cell(t); return true }
	}
	return in_body(t, tok)
}

@(private)
reread_in_body :: proc(t: ^Html_Tree, tok: ^Html_Token) -> bool {
	unexpected(t, tok)
	t.mode = .In_Body
	if tok.kind != .End_Tag || t.tag != .Body && t.tag != .Html { t.body_end, t.html_hi = {}, 0 }
	return true
}

@(private)
after_body :: proc(t: ^Html_Tree, tok: ^Html_Token) -> bool {
	switch tok.kind {
	case .Text:                  if !take_space(t, tok, body = true) { return false }
	case .Comment, .Instruction: insert_misc(t, tok, t.stack[0]); return false
	case .Doctype:               misplaced(t, .Unexpected_Doctype); return false
	case .Start_Tag:             if t.tag == .Html { return in_body(t, tok) }
	case .End_Tag:
		if t.tag == .Html {
			if t.context_element != 0 { misplaced(t, .Unexpected_End_Tag); return false }
			t.mode = .After_After_Body
			if t.html_hi == 0 { t.html_hi = tok.hi }
			return false
		}
	case EOF: return false
	}
	return reread_in_body(t, tok)
}

@(private)
in_frameset :: proc(t: ^Html_Tree, tok: ^Html_Token) -> bool {
	switch tok.kind {
	case .Text:                  insert_spaces(t, tok.data); return false
	case .Comment, .Instruction: insert_misc(t, tok); return false
	case .Doctype:
	case .Start_Tag:
		#partial switch t.tag {
		case .Html:     return in_body(t, tok)
		case .Frameset: insert_for(t, tok); return false
		case .Frame:    insert_void(t, tok); return false
		case .Noframes: return in_head(t, tok)
		}
	case .End_Tag:
		if t.tag == .Frameset {
			if len(t.stack) == 1 { misplaced(t, .Unexpected_End_Tag); return false }
			pop_current(t)
			if t.context_element == 0 && !is_html(current_node(t), .Frameset) { t.mode = .After_Frameset }
			return false
		}
	case EOF:
		if len(t.stack) > 1 { misplaced(t, .Unclosed_Element) }
		return false
	}
	unexpected(t, tok)
	return false
}

@(private)
after_frameset :: proc(t: ^Html_Tree, tok: ^Html_Token) -> bool {
	switch tok.kind {
	case .Text:                  insert_spaces(t, tok.data); return false
	case .Comment, .Instruction: insert_misc(t, tok); return false
	case .Doctype:
	case .Start_Tag:
		if t.tag == .Html { return in_body(t, tok) }
		if t.tag == .Noframes { return in_head(t, tok) }
	case .End_Tag: if t.tag == .Html { t.mode = .After_After_Frameset; return false }
	case EOF:      return false
	}
	unexpected(t, tok)
	return false
}

@(private)
after_after_body :: proc(t: ^Html_Tree, tok: ^Html_Token) -> bool {
	switch tok.kind {
	case .Comment, .Instruction: insert_misc(t, tok, DOCUMENT); return false
	case .Doctype:               return in_body(t, tok)
	case .Text:                  if !take_space(t, tok, body = true) { return false }
	case .Start_Tag:             if t.tag == .Html { return in_body(t, tok) }
	case .End_Tag:
	case EOF:                    return false
	}
	return reread_in_body(t, tok)
}

@(private)
after_after_frameset :: proc(t: ^Html_Tree, tok: ^Html_Token) -> bool {
	switch tok.kind {
	case .Comment, .Instruction: insert_misc(t, tok, DOCUMENT); return false
	case .Doctype:               return in_body(t, tok)
	case .Text:                  insert_spaces(t, tok.data, body = true); return false
	case .Start_Tag:
		if t.tag == .Html { return in_body(t, tok) }
		if t.tag == .Noframes { return in_head(t, tok) }
	case .End_Tag:
	case EOF: return false
	}
	unexpected(t, tok)
	return false
}

@(private)
in_template :: proc(t: ^Html_Tree, tok: ^Html_Token) -> bool {
	switch tok.kind {
	case .Text, .Comment, .Instruction, .Doctype: return in_body(t, tok)
	case .Start_Tag:
		#partial switch t.tag {
		case .Base, .Basefont, .Bgsound, .Link, .Meta, .Noframes, .Script, .Style, .Template, .Title: return in_head(t, tok)
		case .Caption, .Colgroup, .Tbody, .Tfoot, .Thead: return template_mode(t, .In_Table)
		case .Col:     return template_mode(t, .In_Column_Group)
		case .Tr:      return template_mode(t, .In_Table_Body)
		case .Td, .Th: return template_mode(t, .In_Row)
		}
		return template_mode(t, .In_Body)
	case .End_Tag:
		if t.tag == .Template { return in_head(t, tok) }
		misplaced(t, .Unexpected_End_Tag)
	case EOF:
		if !has_template(t) { return false }
		misplaced(t, .Unclosed_Element)
		pop_until(t, {.Template}); clear_to_marker(t); pop(&t.templates); reset_insertion_mode(t)
		return true
	}
	return false
}

@(private)
template_mode :: proc(t: ^Html_Tree, mode: Insertion_Mode) -> bool {
	t.templates[len(t.templates) - 1] = mode
	t.mode = mode
	return true
}
