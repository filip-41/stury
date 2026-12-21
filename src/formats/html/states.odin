package html

// The tokenizer's states (HTML5 §13.2.5): hot loops share `#force_inline` templates inside thin `#force_no_inline`
// state wrappers to keep `#must_tail` signatures identical; cold multi-state chains
// (script-escaped, comments, doctypes, CDATA, PIs) run iteratively and `#must_tail` back to hot states.

@(private, enable_target_feature = STATE_FEATURES)
st_data :: #force_no_inline proc "contextless" (p, end: [^]u8, t: ^Tokenizer($H, $STREAM), $on: proc "contextless" (h: ^H, t: ^Html_Token) -> Token_Action) -> u64 {
	q, act, res := text_loop(p, end, t, on, .Data)
	if act == 1 { return #must_tail st_tag_open(q, end, t, on) }
	if act == 2 { return #must_tail st_char_ref(q, end, t, on) }
	return res
}
@(private, enable_target_feature = STATE_FEATURES)
st_rcdata :: #force_no_inline proc "contextless" (p, end: [^]u8, t: ^Tokenizer($H, $STREAM), $on: proc "contextless" (h: ^H, t: ^Html_Token) -> Token_Action) -> u64 {
	q, act, res := text_loop(p, end, t, on, .Rcdata)
	if act == 1 { return #must_tail st_text_end_open(q, end, t, on) }
	if act == 2 { return #must_tail st_char_ref(q, end, t, on) }
	return res
}
@(private, enable_target_feature = STATE_FEATURES)
st_rawtext :: #force_no_inline proc "contextless" (p, end: [^]u8, t: ^Tokenizer($H, $STREAM), $on: proc "contextless" (h: ^H, t: ^Html_Token) -> Token_Action) -> u64 {
	q, act, res := text_loop(p, end, t, on, .Rawtext)
	if act == 1 { return #must_tail st_text_end_open(q, end, t, on) }
	return res
}
@(private, enable_target_feature = STATE_FEATURES)
st_script :: #force_no_inline proc "contextless" (p, end: [^]u8, t: ^Tokenizer($H, $STREAM), $on: proc "contextless" (h: ^H, t: ^Html_Token) -> Token_Action) -> u64 {
	q, act, res := text_loop(p, end, t, on, .Script_Data)
	if act == 1 { return #must_tail st_script_lt(q, end, t, on) }
	return res
}
@(private, enable_target_feature = STATE_FEATURES)
st_plaintext :: #force_no_inline proc "contextless" (p, end: [^]u8, t: ^Tokenizer($H, $STREAM), $on: proc "contextless" (h: ^H, t: ^Html_Token) -> Token_Action) -> u64 {
	_, _, res := text_loop(p, end, t, on, .Plaintext)
	return res
}

@(private = "file", enable_target_feature = STATE_FEATURES)
text_loop :: #force_inline proc "contextless" (p, end: [^]u8, t: ^Tokenizer($H, $STREAM), $on: proc "contextless" (h: ^H, t: ^Html_Token) -> Token_Action, $K: Content) -> ([^]u8, u8, u64) {
	q := p
	for {
		when K == .Data || K == .Rcdata {
			q = stop_at(q, end, STOP_DATA, t.tier)
		} else when K == .Rawtext || K == .Script_Data {
			q = stop_at(q, end, STOP_RAW, t.tier)
		} else {
			q = stop_at(q, end, STOP_PLAIN, t.tier)
		}
		if q >= end {
			when STREAM {
				safe_hi := at(t, end)
				if safe_hi > t.text_lo && t.base[safe_hi - 1] == '\r' {
					safe_hi -= 1
				}
				return nil, 0, stream_pause_at_text(t, on, safe_hi)
			}
			return nil, 0, finish(t, on, end, at(t, end))
		}
		switch q[0] {
		case '<':
			when K == .Data {
				t.text_hi = at(t, q)
				when STREAM {
					t.text_err_len = stream_err_len(t.h)
					t.text_judged = t.judged
				}
				return q[1:], 1, 0
			} else when K == .Rcdata || K == .Rawtext {
				t.text_hi = at(t, q)
				when STREAM {
					t.text_err_len = stream_err_len(t.h)
					t.text_judged = t.judged
				}
				q = q[1:]
				when STREAM {
					if q >= end { return nil, 0, stream_pause_tag(t) }
				}
				if q < end && q[0] == '/' {
					t.back = .Rcdata when K == .Rcdata else .Rawtext
					return q[1:], 1, 0
				}
				continue
			} else when K == .Script_Data {
				t.text_hi = at(t, q)
				when STREAM {
					t.text_err_len = stream_err_len(t.h)
					t.text_judged = t.judged
				}
				return q[1:], 1, 0
			}
		case '&':
			when K == .Data || K == .Rcdata {
				t.ret = .Data when K == .Data else .Rcdata
				return q, 2, 0
			}
		case 0:
			t.text_flags += {.Nul}
			if report(t, on, q, .Unexpected_Null_Character) { return nil, 0, halt(t, q) }
			q = q[1:]
			continue
		}
		n, stop := judge(t, on, q, end, &t.text_flags)
		if stop {
			when STREAM {
				if t.need_more { return nil, 0, stream_pause_at_text(t, on, at(t, q)) }
			}
			return nil, 0, halt(t, q)
		}
		q = q[n:]
	}
}

@(private, enable_target_feature = STATE_FEATURES)
st_tag_open :: #force_no_inline proc "contextless" (p, end: [^]u8, t: ^Tokenizer($H, $STREAM), $on: proc "contextless" (h: ^H, t: ^Html_Token) -> Token_Action) -> u64 {
	if p >= end { return eof_error(t, on, end, .Eof_Before_Tag_Name) }
	c := p[0]
	switch {
	case c == '!': return #must_tail st_markup_open(p[1:], end, t, on)
	case c == '/': return #must_tail st_end_tag_open(p[1:], end, t, on)
	case CLASS[c] & C_ALPHA != 0:
		open_tag(t, .Start_Tag, at(t, p) - 1, p)
		return #must_tail st_tag_name(p, end, t, on)
	case c == '?':
		t.tok = Html_Token{kind = .Instruction, lo = at(t, p) - 1}
		t.mark = at(t, p)
		return #must_tail st_pi(p[1:], end, t, on)
	}
	if judge_first(t, on, p, end) || report(t, on, p, .Invalid_First_Character_Of_Tag_Name) { return halt(t, p) }
	return #must_tail st_data(p, end, t, on)
}

@(private, enable_target_feature = STATE_FEATURES)
st_end_tag_open :: #force_no_inline proc "contextless" (p, end: [^]u8, t: ^Tokenizer($H, $STREAM), $on: proc "contextless" (h: ^H, t: ^Html_Token) -> Token_Action) -> u64 {
	if p >= end { return eof_error(t, on, end, .Eof_Before_Tag_Name) }
	c := p[0]
	if CLASS[c] & C_ALPHA != 0 {
		open_tag(t, .End_Tag, at(t, p) - 2, p)
		return #must_tail st_tag_name(p, end, t, on)
	}
	if c == '>' {
		if report(t, on, p, .Missing_End_Tag_Name) || flush(t, on, t.text_hi, at(t, p) + 1) { return halt(t, p[1:]) }
		return #must_tail st_data(p[1:], end, t, on)
	}
	if judge_first(t, on, p, end) || report(t, on, p, .Invalid_First_Character_Of_Tag_Name) { return halt(t, p) }
	open_comment(t, at(t, p) - 2, p)
	return #must_tail st_bogus_comment(p, end, t, on)
}

@(private, enable_target_feature = STATE_FEATURES)
st_tag_name :: #force_no_inline proc "contextless" (p, end: [^]u8, t: ^Tokenizer($H, $STREAM), $on: proc "contextless" (h: ^H, t: ^Html_Token) -> Token_Action) -> u64 {
	q := p
	for {
		for q < end && CLASS[q[0]] & (C_WS | C_UPPER | C_JUDGE | C_TAG_END) == 0 { q = q[1:] }
		if q >= end { return eof_error(t, on, end, .Eof_In_Tag) }
		c := q[0]
		switch {
		case CLASS[c] & C_WS != 0:
			end_name(t, q)
			return #must_tail st_before_attr_name(q[1:], end, t, on)
		case c == '/':
			end_name(t, q)
			return #must_tail st_self_closing(q[1:], end, t, on)
		case c == '>':
			end_name(t, q)
			if emit_tag(t, on, q) { return halt(t, q[1:]) }
			if t.content == .Data { return #must_tail st_data(q[1:], end, t, on) }
			return #must_tail st_content(q[1:], end, t, on)
		case c == 0:
			t.flags += {.Nul}
			if report(t, on, q, .Unexpected_Null_Character) { return halt(t, q) }
			q = q[1:]
		case CLASS[c] & C_UPPER != 0:
			t.flags += {.Upper}
			q = q[1:]
		case:
			n, stop := judge(t, on, q, end, &t.flags)
			if stop { return halt(t, q) }
			q = q[n:]
		}
	}
}

@(private, enable_target_feature = STATE_FEATURES)
st_text_end_open :: #force_no_inline proc "contextless" (p, end: [^]u8, t: ^Tokenizer($H, $STREAM), $on: proc "contextless" (h: ^H, t: ^Html_Token) -> Token_Action) -> u64 {
	when STREAM {
		if p >= end { return stream_pause_tag(t) }
	}
	if p >= end || CLASS[p[0]] & C_ALPHA == 0 { return #must_tail st_back(p, end, t, on) }
	open_tag(t, .End_Tag, at(t, p) - 2, p)
	q := p
	for q < end && CLASS[q[0]] & C_ALPHA != 0 {
		if CLASS[q[0]] & C_UPPER != 0 { t.flags += {.Upper} }
		q = q[1:]
	}
	when STREAM {
		if q >= end { return stream_pause_tag(t) }
	}
	if q < end && appropriate(t, q) {
		c := q[0]
		switch {
		case CLASS[c] & C_WS != 0:
			end_name(t, q)
			return #must_tail st_before_attr_name(q[1:], end, t, on)
		case c == '/':
			end_name(t, q)
			return #must_tail st_self_closing(q[1:], end, t, on)
		case c == '>':
			end_name(t, q)
			if emit_tag(t, on, q) { return halt(t, q[1:]) }
			if t.content == .Data { return #must_tail st_data(q[1:], end, t, on) }
			return #must_tail st_content(q[1:], end, t, on)
		}
	}
	return #must_tail st_back(q, end, t, on)
}

@(private, enable_target_feature = STATE_FEATURES)
st_script_lt :: #force_no_inline proc "contextless" (p, end: [^]u8, t: ^Tokenizer($H, $STREAM), $on: proc "contextless" (h: ^H, t: ^Html_Token) -> Token_Action) -> u64 {
	when STREAM {
		if p >= end { return stream_pause_tag(t) }
	}
	if p < end {
		if p[0] == '/' {
			t.back = .Script
			return #must_tail st_text_end_open(p[1:], end, t, on)
		}
		if p[0] == '!' {
			q := p[1:]
			when STREAM {
				if q >= end { return stream_pause_tag(t) }
			}
			if q < end && q[0] == '-' {
				q = q[1:]
				when STREAM {
					if q >= end { return stream_pause_tag(t) }
				}
				if q < end && q[0] == '-' {
					q = q[1:]
					for q < end && q[0] == '-' { q = q[1:] }
					if q >= end { return eof_error(t, on, end, .Eof_In_Script_Html_Comment_Like_Text) }
					if q[0] == '>' { return #must_tail st_script(q[1:], end, t, on) }
					when STREAM {
						t.esc_lo = t.text_hi
						t.esc_err_len = t.text_err_len
						t.esc_judged = t.text_judged
					}
					return #must_tail st_script_escaped(q, end, t, on)
				}
			}
			return #must_tail st_script(q, end, t, on)
		}
	}
	return #must_tail st_script(p, end, t, on)
}

@(private, enable_target_feature = STATE_FEATURES)
st_script_escaped :: #force_no_inline proc "contextless" (p, end: [^]u8, t: ^Tokenizer($H, $STREAM), $on: proc "contextless" (h: ^H, t: ^Html_Token) -> Token_Action) -> u64 {
	q := p
	dbl := false
	for {
		q = stop_at(q, end, STOP_DASH, t.tier)
		if q >= end { return eof_error(t, on, end, .Eof_In_Script_Html_Comment_Like_Text) }
		switch q[0] {
		case '-':
			q = q[1:]
			if q >= end { return eof_error(t, on, end, .Eof_In_Script_Html_Comment_Like_Text) }
			if q[0] == '-' {
				for q < end && q[0] == '-' { q = q[1:] }
				if q >= end { return eof_error(t, on, end, .Eof_In_Script_Html_Comment_Like_Text) }
				if q[0] == '>' {
					when STREAM { t.esc_lo = max(u64) }
					return #must_tail st_script(q[1:], end, t, on)
				}
			}
		case '<':
			if !dbl {
				t.text_hi = at(t, q)
				q = q[1:]
				when STREAM {
					if q >= end { return stream_pause_tag(t) }
				}
				if q < end && q[0] == '/' {
					t.back = .Escaped
					return #must_tail st_text_end_open(q[1:], end, t, on)
				}
				if q < end && CLASS[q[0]] & C_ALPHA != 0 {
					t.mark = at(t, q)
					for q < end && CLASS[q[0]] & C_ALPHA != 0 { q = q[1:] }
					when STREAM {
						if q >= end { return stream_pause_tag(t) }
					}
					if q < end && (CLASS[q[0]] & C_WS != 0 || q[0] == '/' || q[0] == '>') {
						if q[0] == '\r' { t.text_flags += {.Cr} }
						if is_script(t, q) { dbl = true }
						q = q[1:]
					}
				}
			} else {
				q = q[1:]
				when STREAM {
					if q >= end { return stream_pause_tag(t) }
				}
				if q < end && q[0] == '/' {
					q = q[1:]
					when STREAM {
						if q >= end { return stream_pause_tag(t) }
					}
					t.mark = at(t, q)
					for q < end && CLASS[q[0]] & C_ALPHA != 0 { q = q[1:] }
					when STREAM {
						if q >= end { return stream_pause_tag(t) }
					}
					if q < end && (CLASS[q[0]] & C_WS != 0 || q[0] == '/' || q[0] == '>') {
						if q[0] == '\r' { t.text_flags += {.Cr} }
						if is_script(t, q) { dbl = false }
						q = q[1:]
					}
				}
			}
		case 0:
			t.text_flags += {.Nul}
			if report(t, on, q, .Unexpected_Null_Character) { return halt(t, q) }
			q = q[1:]
		case:
			n, stop := judge(t, on, q, end, &t.text_flags)
			if stop { return halt(t, q) }
			q = q[n:]
		}
	}
}

@(private, enable_target_feature = STATE_FEATURES)
st_before_attr_name :: #force_no_inline proc "contextless" (p, end: [^]u8, t: ^Tokenizer($H, $STREAM), $on: proc "contextless" (h: ^H, t: ^Html_Token) -> Token_Action) -> u64 {
	q := skip_ws(p, end)
	if q >= end || q[0] == '/' || q[0] == '>' { return #must_tail st_after_attr_name(q, end, t, on) }
	open_attr(t, q)
	if q[0] == '=' {
		if report(t, on, q, .Unexpected_Equals_Sign_Before_Attribute_Name) { return halt(t, q) }
		return #must_tail st_attr_name(q[1:], end, t, on)
	}
	return #must_tail st_attr_name(q, end, t, on)
}

@(private, enable_target_feature = STATE_FEATURES)
st_attr_name :: #force_no_inline proc "contextless" (p, end: [^]u8, t: ^Tokenizer($H, $STREAM), $on: proc "contextless" (h: ^H, t: ^Html_Token) -> Token_Action) -> u64 {
	q := p
	for {
		for q < end && CLASS[q[0]] & (C_WS | C_UPPER | C_JUDGE | C_TAG_END | C_ATTR_END) == 0 { q = q[1:] }
		c := q[0] if q < end else '>'
		switch {
		case q >= end || CLASS[c] & C_WS != 0 || c == '/' || c == '>':
			if end_attr_name(t, on, q) { return halt(t, q) }
			return #must_tail st_after_attr_name(q, end, t, on)
		case c == '=':
			if end_attr_name(t, on, q) { return halt(t, q) }
			if q[1:] < end && q[1] == '"' {
				open_attr(t, q[2:])
				return #must_tail st_attr_value_double(q[2:], end, t, on)
			}
			return #must_tail st_before_attr_value(q[1:], end, t, on)
		case CLASS[c] & C_UPPER != 0:
			t.flags += {.Upper}
			q = q[1:]
		case c == 0:
			t.flags += {.Nul}
			if report(t, on, q, .Unexpected_Null_Character) { return halt(t, q) }
			q = q[1:]
		case c == '"' || c == '\'' || c == '<':
			if report(t, on, q, .Unexpected_Character_In_Attribute_Name) { return halt(t, q) }
			q = q[1:]
		case:
			n, stop := judge(t, on, q, end, &t.flags)
			if stop { return halt(t, q) }
			q = q[n:]
		}
	}
}

@(private, enable_target_feature = STATE_FEATURES)
st_after_attr_name :: #force_no_inline proc "contextless" (p, end: [^]u8, t: ^Tokenizer($H, $STREAM), $on: proc "contextless" (h: ^H, t: ^Html_Token) -> Token_Action) -> u64 {
	q := skip_ws(p, end)
	if q >= end { return eof_error(t, on, end, .Eof_In_Tag) }
	switch q[0] {
	case '/': return #must_tail st_self_closing(q[1:], end, t, on)
	case '=': return #must_tail st_before_attr_value(q[1:], end, t, on)
	case '>':
		if emit_tag(t, on, q) { return halt(t, q[1:]) }
		return #must_tail st_content(q[1:], end, t, on)
	}
	open_attr(t, q)
	return #must_tail st_attr_name(q, end, t, on)
}

@(private, enable_target_feature = STATE_FEATURES)
st_before_attr_value :: #force_no_inline proc "contextless" (p, end: [^]u8, t: ^Tokenizer($H, $STREAM), $on: proc "contextless" (h: ^H, t: ^Html_Token) -> Token_Action) -> u64 {
	q := skip_ws(p, end)
	if q < end {
		switch q[0] {
		case '"':
			open_attr(t, q[1:])
			return #must_tail st_attr_value_double(q[1:], end, t, on)
		case '\'':
			open_attr(t, q[1:])
			return #must_tail st_attr_value_single(q[1:], end, t, on)
		case '>':
			if report(t, on, q, .Missing_Attribute_Value) || emit_tag(t, on, q) { return halt(t, q[1:]) }
			return #must_tail st_content(q[1:], end, t, on)
		}
	}
	open_attr(t, q)
	return #must_tail st_attr_value_unquoted(q, end, t, on)
}

@(private, enable_target_feature = STATE_FEATURES)
st_attr_value_double :: #force_no_inline proc "contextless" (p, end: [^]u8, t: ^Tokenizer($H, $STREAM), $on: proc "contextless" (h: ^H, t: ^Html_Token) -> Token_Action) -> u64 {
	q, act, res := attr_quoted_loop(p, end, t, on, '"')
	if act == 1 {
		if q < end {
			if q[0] == '>' {
				if emit_tag(t, on, q) { return halt(t, q[1:]) }
				if t.content == .Data { return #must_tail st_data(q[1:], end, t, on) }
				return #must_tail st_content(q[1:], end, t, on)
			}
			if CLASS[q[0]] & C_WS != 0 {
				return #must_tail st_before_attr_name(q[1:], end, t, on)
			}
		}
		return #must_tail st_after_attr_value(q, end, t, on)
	}
	if act == 2 { return #must_tail st_char_ref(q, end, t, on) }
	return res
}
@(private, enable_target_feature = STATE_FEATURES)
st_attr_value_single :: #force_no_inline proc "contextless" (p, end: [^]u8, t: ^Tokenizer($H, $STREAM), $on: proc "contextless" (h: ^H, t: ^Html_Token) -> Token_Action) -> u64 {
	q, act, res := attr_quoted_loop(p, end, t, on, '\'')
	if act == 1 { return #must_tail st_after_attr_value(q, end, t, on) }
	if act == 2 { return #must_tail st_char_ref(q, end, t, on) }
	return res
}

@(private = "file", enable_target_feature = STATE_FEATURES)
attr_quoted_loop :: #force_inline proc "contextless" (p, end: [^]u8, t: ^Tokenizer($H, $STREAM), $on: proc "contextless" (h: ^H, t: ^Html_Token) -> Token_Action, $Q: u8) -> ([^]u8, u8, u64) {
	q := p
	for {
		q = stop_at(q, end, STOP_DOUBLE when Q == '"' else STOP_SINGLE, t.tier)
		if q >= end { return nil, 0, eof_error(t, on, end, .Eof_In_Tag) }
		switch q[0] {
		case Q:
			end_value(t, q)
			return q[1:], 1, 0
		case '&':
			t.ret = .Double when Q == '"' else .Single
			return q, 2, 0
		case 0:
			t.flags += {.Nul}
			if report(t, on, q, .Unexpected_Null_Character) { return nil, 0, halt(t, q) }
			q = q[1:]
		case:
			n, stop := judge(t, on, q, end, &t.flags)
			if stop { return nil, 0, halt(t, q) }
			q = q[n:]
		}
	}
}

@(private, enable_target_feature = STATE_FEATURES)
st_attr_value_unquoted :: #force_no_inline proc "contextless" (p, end: [^]u8, t: ^Tokenizer($H, $STREAM), $on: proc "contextless" (h: ^H, t: ^Html_Token) -> Token_Action) -> u64 {
	q := p
	for {
		if q >= end { return eof_error(t, on, end, .Eof_In_Tag) }
		c := q[0]
		switch {
		case CLASS[c] & C_WS != 0:
			end_value(t, q)
			return #must_tail st_before_attr_name(q[1:], end, t, on)
		case c == '&':
			t.ret = .Unquoted
			return #must_tail st_char_ref(q, end, t, on)
		case c == '>':
			end_value(t, q)
			if emit_tag(t, on, q) { return halt(t, q[1:]) }
			return #must_tail st_content(q[1:], end, t, on)
		case c == 0:
			t.flags += {.Nul}
			if report(t, on, q, .Unexpected_Null_Character) { return halt(t, q) }
			q = q[1:]
		case c == '"' || c == '\'' || c == '<' || c == '=' || c == '`':
			if report(t, on, q, .Unexpected_Character_In_Unquoted_Attribute_Value) { return halt(t, q) }
			q = q[1:]
		case CLASS[c] & C_JUDGE != 0:
			n, stop := judge(t, on, q, end, &t.flags)
			if stop { return halt(t, q) }
			q = q[n:]
		case:
			q = q[1:]
		}
	}
}

@(private, enable_target_feature = STATE_FEATURES)
st_after_attr_value :: #force_no_inline proc "contextless" (p, end: [^]u8, t: ^Tokenizer($H, $STREAM), $on: proc "contextless" (h: ^H, t: ^Html_Token) -> Token_Action) -> u64 {
	if p >= end { return eof_error(t, on, end, .Eof_In_Tag) }
	switch {
	case CLASS[p[0]] & C_WS != 0: return #must_tail st_before_attr_name(p[1:], end, t, on)
	case p[0] == '/':             return #must_tail st_self_closing(p[1:], end, t, on)
	case p[0] == '>':
		if emit_tag(t, on, p) { return halt(t, p[1:]) }
		return #must_tail st_content(p[1:], end, t, on)
	}
	if judge_first(t, on, p, end) || report(t, on, p, .Missing_Whitespace_Between_Attributes) { return halt(t, p) }
	return #must_tail st_before_attr_name(p, end, t, on)
}

@(private, enable_target_feature = STATE_FEATURES)
st_self_closing :: #force_no_inline proc "contextless" (p, end: [^]u8, t: ^Tokenizer($H, $STREAM), $on: proc "contextless" (h: ^H, t: ^Html_Token) -> Token_Action) -> u64 {
	if p >= end { return eof_error(t, on, end, .Eof_In_Tag) }
	if p[0] == '>' {
		t.tok.flags += {.Self_Closing}
		if emit_tag(t, on, p) { return halt(t, p[1:]) }
		return #must_tail st_content(p[1:], end, t, on)
	}
	if judge_first(t, on, p, end) || report(t, on, p, .Unexpected_Solidus_In_Tag) { return halt(t, p) }
	return #must_tail st_before_attr_name(p, end, t, on)
}

