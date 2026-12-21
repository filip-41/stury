package xsd

import "base:runtime"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private)
Dtd_Content_Kind :: enum u8 {
	Empty,
	Any,
	Pcdata,
	Mixed,
	Children,
}

@(private)
Dtd_Element :: struct {
	name:        string,
	mixed_names: []string,
	model:       ^Compiled_Particle,
	offset:      u64,
	kind:        Dtd_Content_Kind,
}

@(private)
Dtd_Attr_Kind :: enum u8 {
	Cdata,
	Id,
	Idref,
	Idrefs,
	Entity,
	Entities,
	Nmtoken,
	Nmtokens,
	Notation,
	Enumeration,
}

@(private)
Dtd_Attr_Info :: struct {
	pattern: string,
	id_role: rules.Xml_Id_Role,
}

@(private, rodata)
DTD_ATTR_INFO := [Dtd_Attr_Kind]Dtd_Attr_Info{
	.Cdata       = {},
	.Id          = {pattern = PAT_NCNAME,      id_role = .Id},
	.Idref       = {pattern = PAT_NCNAME,      id_role = .Idref},
	.Idrefs      = {pattern = PAT_NCNAME_LIST, id_role = .Idrefs},
	.Entity      = {pattern = PAT_NCNAME},
	.Entities    = {pattern = PAT_NCNAME_LIST},
	.Nmtoken     = {pattern = PAT_NMTOKEN},
	.Nmtokens    = {pattern = PAT_NMTOKEN_LIST},
	.Notation    = {},
	.Enumeration = {},
}

@(private)
Dtd_Lit_Mode :: enum u8 {
	Raw,
	Att_Value,
	Entity_Value,
}

@(private)
Dtd_Entity :: struct {
	val:      []u8,
	external: bool,
	unparsed: bool,
}

@(private)
Dtd_Ndata_Ref :: struct {
	notation: string,
	off:      u64,
}

@(private)
Dtd_Attr :: struct {
	name:        string,
	default_val: string,
	fixed_val:   string,
	enum_values: []string,
	next:        i32, // next attribute index for same element in `Dtd_Schema.all_attrs`, or -1
	kind:        Dtd_Attr_Kind,
	required:    bool,
	has_default: bool,
	has_fixed:   bool,
}

@(private)
Dtd_Schema :: struct {
	doctype_root:      string,
	elements:          [dynamic]Dtd_Element,
	elem_map:          map[string]int,
	all_attrs:         [dynamic]Dtd_Attr,
	attlist_span:      map[string][2]i32, // element name -> {head, tail} indices into `all_attrs`
	notations:         map[string]struct{},
	unparsed_entities: map[string]struct{},
}

@(private)
Dtd_Frame :: struct {
	data:       []u8,
	pe_name:    string,
	origin_off: u64,
	pos:        int,
	pad_lead:   bool, // emit one leading space before `data[0]` (PE padding per XML 1.0 §4.4.8)
	pad_trail:  bool, // emit one trailing space when `data` ends
}

@(private)
Dtd_Parser :: struct {
	src:             []u8,
	a:               runtime.Allocator,
	err_alloc:       runtime.Allocator,
	budget:          tape.Budget,
	frames:          [dynamic]Dtd_Frame,
	active_pe:       map[string]bool,
	param_entities:  map[string][]u8,
	active_ge:       map[string]bool,
	general_entities: map[string]Dtd_Entity,
	ndata_refs:      [dynamic]Dtd_Ndata_Ref,
	big_attr_sets:   map[string]map[string]struct{},
	schema:          Dtd_Schema,
	err:             Error,
	expansion_limit: u64,
	expanded_bytes:  u64,
	steps:           u64,
	max_depth:       int,
	include_depth:   int,
	in_doctype:      bool,
	stop:            bool,
	oom:             bool,
}

@(private)
dp_failed :: proc "contextless" (p: ^Dtd_Parser) -> bool { return p.oom || p.err.kind != .None }

@(private)
dp_offset :: proc "contextless" (p: ^Dtd_Parser) -> u64 {
	if len(p.frames) == 0 { return u64(len(p.src)) }
	top := p.frames[len(p.frames) - 1]
	return u64(top.pos) if top.pe_name == "" else top.origin_off
}

@(private)
dp_fail :: proc(p: ^Dtd_Parser, kind: Error_Kind, msg: string, offset: u64, name := "") {
	if p.err.kind == .None { p.err = make_error(kind, msg, p.err_alloc, p.src, offset, name) }
}

@(private)
dp_step :: proc(p: ^Dtd_Parser, off: u64) -> bool {
	if dp_failed(p) { return false }
	p.steps += 1
	if p.budget.steps > 0 && p.steps > p.budget.steps {
		dp_fail(p, .Budget_Exceeded, "DTD step budget exceeded", off)
		return false
	}
	return true
}

@(private = "file")
dp_charge_expansion :: proc(p: ^Dtd_Parser, n, off: u64) -> bool {
	if dp_failed(p) { return false }
	if n > p.expansion_limit || p.expanded_bytes > p.expansion_limit - n {
		dp_fail(p, .Budget_Exceeded, "DTD parameter entity expansion budget exceeded", off)
		return false
	}
	p.expanded_bytes += n
	return true
}

@(private = "file")
is_dtd_ws :: #force_inline proc "contextless" (b: u8) -> bool { return b == ' ' || b == '\t' || b == '\r' || b == '\n' }

@(private = "file")
is_dtd_name_start :: #force_inline proc "contextless" (b: u8) -> bool {
	return (b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z') || b == '_' || b == ':' || b >= 0x80
}

@(private = "file")
is_dtd_name_char :: #force_inline proc "contextless" (b: u8) -> bool {
	return is_dtd_name_start(b) || (b >= '0' && b <= '9') || b == '-' || b == '.'
}

// Unified raw byte reader (peek when `advance == false`, consume when `advance == true`).
@(private = "file")
dp_read_raw :: proc(p: ^Dtd_Parser, advance: bool) -> (b: u8, ok: bool) {
	for len(p.frames) > 0 {
		f := &p.frames[len(p.frames) - 1]
		if f.pad_lead {
			if advance { f.pad_lead = false }
			return ' ', true
		}
		if f.pos < len(f.data) {
			ch := f.data[f.pos]
			if advance { f.pos += 1 }
			return ch, true
		}
		if f.pad_trail {
			if advance { f.pad_trail = false }
			return ' ', true
		}
		if f.pe_name != "" { delete_key(&p.active_pe, f.pe_name) }
		pop(&p.frames)
	}
	return 0, false
}

@(private = "file")
dp_raw :: #force_inline proc(p: ^Dtd_Parser, $ADVANCE: bool) -> (u8, bool) {
	if n := len(p.frames); n > 0 {
		f := &p.frames[n - 1]
		if !f.pad_lead && f.pos < len(f.data) {
			ch := f.data[f.pos]
			when ADVANCE { f.pos += 1 }
			return ch, true
		}
	}
	return dp_read_raw(p, ADVANCE)
}

@(private)
dp_peek_raw :: #force_inline proc(p: ^Dtd_Parser) -> (u8, bool) { return dp_raw(p, false) }

@(private)
dp_next_raw :: #force_inline proc(p: ^Dtd_Parser) -> (u8, bool) { return dp_raw(p, true) }

// Peeks the next byte, expanding `%name;` parameter entity references in markup context.
@(private)
dp_peek :: proc(p: ^Dtd_Parser) -> (b: u8, ok: bool) {
	if !dp_failed(p) {
		if n := len(p.frames); n > 0 {
			f := &p.frames[n - 1]
			if !f.pad_lead && f.pos < len(f.data) {
				ch := f.data[f.pos]
				if ch != '%' { return ch, true }
			}
		}
	}
	for !dp_failed(p) {
		ch, has := dp_read_raw(p, false)
		if !has { return 0, false }
		if ch != '%' { return ch, true }
		f := &p.frames[len(p.frames) - 1]
		if f.pad_lead || f.pos + 1 >= len(f.data) || !is_dtd_name_start(f.data[f.pos + 1]) { return '%', true }
		dp_expand_pe_in_stream(p)
	}
	return 0, false
}

// Scans a `Name;` reference from `data[pos:]` after `%` or `&`.
@(private = "file")
dp_scan_ref_name :: proc(p: ^Dtd_Parser, data: []u8, pos: int, off: u64, msg_unterm, msg_invalid: string) -> (name: string, next_pos: int, ok: bool) {
	if pos >= len(data) { dp_fail(p, .Syntax, msg_unterm, off); return "", pos, false }
	if !is_dtd_name_start(data[pos]) { dp_fail(p, .Syntax, msg_invalid, off); return "", pos, false }
	i := pos + 1
	for i < len(data) && is_dtd_name_char(data[i]) { i += 1 }
	if i >= len(data) { dp_fail(p, .Syntax, msg_unterm, off, string(data[pos:i])); return "", i, false }
	if data[i] != ';' { dp_fail(p, .Syntax, msg_invalid, off, string(data[pos:i])); return "", i, false }
	return string(data[pos:i]), i + 1, true
}

// Reads a `Name;` reference after `%` or `&` has already been consumed from the top frame.
@(private = "file")
dp_read_ref_name :: proc(p: ^Dtd_Parser, off: u64, msg_unterm, msg_invalid: string) -> (name: string, ok: bool) {
	if len(p.frames) == 0 { dp_fail(p, .Syntax, msg_unterm, off); return "", false }
	f := &p.frames[len(p.frames) - 1]
	if f.pad_lead { dp_fail(p, .Syntax, msg_invalid, off); return "", false }
	next_pos: int
	name, next_pos, ok = dp_scan_ref_name(p, f.data, f.pos, off, msg_unterm, msg_invalid)
	if ok { f.pos = next_pos }
	return name, ok
}

@(private = "file")
dp_expand_pe_in_stream :: proc(p: ^Dtd_Parser) {
	off := dp_offset(p)
	_, _ = dp_next_raw(p) // consume '%'
	name, nok := dp_read_ref_name(p, off, "unterminated parameter entity reference", "invalid character in parameter entity reference")
	if !nok { return }
	if p.active_pe[name] { dp_fail(p, .Cycle, "circular DTD parameter entity reference", off, name); return }
	val, found := p.param_entities[name]
	if !found { dp_fail(p, .Unresolved_Ref, "unresolved DTD parameter entity", off, name); return }
	if len(p.frames) >= p.max_depth { dp_fail(p, .Budget_Exceeded, "DTD parameter entity nesting depth exceeded", off, name); return }
	if !dp_step(p, off) || !dp_charge_expansion(p, u64(len(val)), off) { return }
	if _, err := map_insert(&p.active_pe, name, true); err != nil { p.oom = true; return }
	if _, aerr := append(&p.frames, Dtd_Frame{data = val, pe_name = name, origin_off = off, pad_lead = true, pad_trail = true}); aerr != nil {
		p.oom = true
	}
}

@(private)
dp_skip_ws :: proc(p: ^Dtd_Parser) -> bool {
	skipped := false
	for !dp_failed(p) {
		if n := len(p.frames); n > 0 {
			f := &p.frames[n - 1]
			if !f.pad_lead {
				pos := f.pos
				data := f.data
				for pos < len(data) && is_dtd_ws(data[pos]) { pos += 1 }
				if pos != f.pos {
					f.pos = pos
					skipped = true
				}
				if pos < len(data) && data[pos] != '%' { break }
			}
		}
		ch, ok := dp_peek(p)
		if !ok || !is_dtd_ws(ch) { break }
		_, _ = dp_next_raw(p)
		skipped = true
	}
	return skipped
}

@(private)
dp_req_ws :: proc(p: ^Dtd_Parser, off: u64, msg: string, name := "") -> bool {
	if dp_skip_ws(p) { return true }
	dp_fail(p, .Syntax, msg, off, name)
	return false
}

// Identifier reader (`require_start = true` for Name, `false` for Nmtoken); always contiguous within top frame.
@(private)
dp_read_ident :: proc(p: ^Dtd_Parser, require_start: bool) -> (ident: string, ok: bool) {
	ch, has := dp_peek(p)
	if !has || (require_start ? !is_dtd_name_start(ch) : !is_dtd_name_char(ch)) { return "", false }
	f := &p.frames[len(p.frames) - 1]
	start := f.pos
	i := start + 1
	for i < len(f.data) && is_dtd_name_char(f.data[i]) { i += 1 }
	f.pos = i
	return string(f.data[start:i]), true
}

@(private)
dp_read_name :: #force_inline proc(p: ^Dtd_Parser) -> (string, bool) { return dp_read_ident(p, true) }

@(private)
dp_req_name :: proc(p: ^Dtd_Parser, off: u64, msg: string, ctx_name := "") -> (string, bool) {
	nm, ok := dp_read_name(p)
	if !ok { dp_fail(p, .Syntax, msg, off, ctx_name) }
	return nm, ok
}

@(private)
dp_expect_byte :: proc(p: ^Dtd_Parser, want: u8, msg: string) -> bool {
	off := dp_offset(p)
	ch, ok := dp_peek(p)
	if !ok || ch != want { dp_fail(p, .Syntax, msg, off); return false }
	_, _ = dp_next_raw(p)
	return true
}

@(private = "file")
dp_write_byte :: proc(p: ^Dtd_Parser, sb: ^strings.Builder, b: u8) -> bool {
	if _, err := strings.write_byte(sb, b); err != nil { p.oom = true; return false }
	return true
}

@(private = "file")
dp_scan_lit :: proc(p: ^Dtd_Parser, data: []u8, pos: int, q: u8, mode: Dtd_Lit_Mode, off: u64, sb: ^strings.Builder, depth: int) -> (end_pos: int, ok: bool) {
	i := pos
	for i < len(data) && !dp_failed(p) {
		b := data[i]
		if q != 0 && b == q { return i + 1, true }
		if mode == .Att_Value {
			if b == '\r' {
				i += 2 if (i + 1 < len(data) && data[i + 1] == '\n') else 1
				if !dp_write_byte(p, sb, ' ') { return 0, false }
				continue
			}
			if b == '\t' || b == '\n' {
				i += 1
				if !dp_write_byte(p, sb, ' ') { return 0, false }
				continue
			}
		}
		if mode == .Entity_Value && b == '%' {
			pe_name, next_i, pok := dp_scan_ref_name(p, data, i + 1, off, "unterminated parameter entity reference in entity value", "invalid character in parameter entity reference")
			if !pok { return 0, false }
			if p.active_pe[pe_name] { dp_fail(p, .Cycle, "circular DTD parameter entity reference", off, pe_name); return 0, false }
			rep, found := p.param_entities[pe_name]
			if !found { dp_fail(p, .Unresolved_Ref, "unresolved DTD parameter entity in entity value", off, pe_name); return 0, false }
			if !dp_step(p, off) || !dp_charge_expansion(p, u64(len(rep)), off) { return 0, false }
			if _, err := strings.write_bytes(sb, rep); err != nil { p.oom = true; return 0, false }
			i = next_i
			continue
		}
		if mode != .Raw && b == '&' {
			if i + 1 < len(data) && data[i + 1] == '#' {
				n, r, st := spell.xml_char_ref(raw_data(data)[i:], raw_data(data)[len(data):], false)
				switch st {
				case .Ok:
					if _, err := strings.write_rune(sb, r); err != nil { p.oom = true; return 0, false }
					i += n
					continue
				case .Truncated:
					dp_fail(p, .Syntax, "unterminated character reference in DTD", off)
				case .Syntax, .Illegal:
					dp_fail(p, .Syntax, "invalid character reference code point in DTD", off)
				}
				return 0, false
			}
			es, next_i, eok := dp_scan_ref_name(p, data, i + 1, off, "unterminated entity reference in DTD literal", "invalid entity reference in DTD literal")
			if !eok { return 0, false }
			if mode == .Entity_Value {
				if _, err := strings.write_string(sb, string(data[i:next_i])); err != nil { p.oom = true; return 0, false }
				i = next_i
				continue
			}
			if pr, pok := spell.xml_predefined_entity(transmute([]u8)es); pok {
				if !dp_write_byte(p, sb, u8(pr)) { return 0, false }
				i = next_i
				continue
			}
			ent, found := p.general_entities[es]
			if !found { dp_fail(p, .Unresolved_Ref, "unresolved DTD general entity in attribute value", off, es); return 0, false }
			if ent.external { dp_fail(p, .Syntax, "external entity reference not allowed in DTD attribute value", off, es); return 0, false }
			if p.active_ge[es] { dp_fail(p, .Cycle, "circular DTD general entity reference", off, es); return 0, false }
			if depth + 1 > p.max_depth { dp_fail(p, .Budget_Exceeded, "DTD entity nesting depth exceeded", off, es); return 0, false }
			if !dp_step(p, off) || !dp_charge_expansion(p, u64(len(ent.val)), off) { return 0, false }
			if p.active_ge == nil { p.active_ge = make(map[string]bool, 4, p.a) }
			if _, merr := map_insert(&p.active_ge, es, true); merr != nil { p.oom = true; return 0, false }
			_, sok := dp_scan_lit(p, ent.val, 0, 0, .Att_Value, off, sb, depth + 1)
			delete_key(&p.active_ge, es)
			if !sok { return 0, false }
			i = next_i
			continue
		}
		if !dp_write_byte(p, sb, b) { return 0, false }
		i += 1
	}
	if q == 0 && !dp_failed(p) { return i, true }
	if !dp_failed(p) { dp_fail(p, .Syntax, "unterminated quoted string in DTD", off) }
	return 0, false
}

@(private)
dp_read_quoted :: proc(p: ^Dtd_Parser, mode: Dtd_Lit_Mode) -> (val: string, ok: bool) {
	off := dp_offset(p)
	q, has := dp_peek(p)
	if !has || (q != '"' && q != '\'') {
		dp_fail(p, .Syntax, "expected quoted string in DTD", off)
		return "", false
	}
	_, _ = dp_next_raw(p)
	f := &p.frames[len(p.frames) - 1]
	for i := f.pos; i < len(f.data); i += 1 {
		b := f.data[i]
		if b == q {
			s := string(f.data[f.pos:i])
			f.pos = i + 1
			return s, true
		}
		if (mode != .Raw && b == '&') || (mode == .Entity_Value && b == '%') || (mode == .Att_Value && (b == '\t' || b == '\r' || b == '\n')) {
			break
		}
	}
	sb := strings.builder_make(0, 64, p.a)
	end_pos, sok := dp_scan_lit(p, f.data, f.pos, q, mode, off, &sb, 0)
	if !sok { return "", false }
	f.pos = end_pos
	return strings.to_string(sb), true
}

@(private)
dp_skip_delim :: proc(p: ^Dtd_Parser, off: u64, mark: u8, unterm_msg: string, is_comment: bool) {
	for !dp_failed(p) {
		c, ok := dp_next_raw(p)
		if !ok { dp_fail(p, .Syntax, unterm_msg, off); return }
		if c != mark { continue }
		c2, ok2 := dp_peek_raw(p)
		if !ok2 { continue }
		if is_comment && c2 == '-' {
			_, _ = dp_next_raw(p)
			if c3, ok3 := dp_next_raw(p); !ok3 || c3 != '>' {
				dp_fail(p, .Syntax, "'--' is not allowed inside a DTD comment", off)
			}
			return
		}
		if !is_comment && c2 == '>' { _, _ = dp_next_raw(p); return }
	}
}

// Skips `<![ IGNORE [ ... ]]>` handling nested `<![ ... ]]>` and runs of 3+ brackets like `]]]>`.
@(private)
dp_skip_ignored_section :: proc(p: ^Dtd_Parser, off: u64) {
	depth, brackets := 1, 0
	for !dp_failed(p) && depth > 0 {
		c, ok := dp_next_raw(p)
		if !ok { dp_fail(p, .Syntax, "unterminated IGNORE conditional section in DTD", off); return }
		if c == ']' { brackets += 1; continue }
		if c == '>' && brackets >= 2 { depth -= 1; brackets = 0; continue }
		brackets = 0
		if c == '<' {
			if c2, ok2 := dp_peek_raw(p); ok2 && c2 == '!' {
				_, _ = dp_next_raw(p)
				if c3, ok3 := dp_peek_raw(p); ok3 && c3 == '[' {
					_, _ = dp_next_raw(p)
					depth += 1
					if depth > p.max_depth { dp_fail(p, .Budget_Exceeded, "DTD conditional section depth exceeded", off); return }
				}
			}
		}
	}
}

// Shared `SYSTEM "lit"` / `PUBLIC "pub" "sys"` external ID parser (used by DOCTYPE, ENTITY, and NOTATION).
@(private)
dp_parse_external_id :: proc(p: ^Dtd_Parser, off: u64, allow_public_single: bool, ctx_name: string) -> (had_ws: bool, ok: bool) {
	kw: string
	kw, ok = dp_read_name(p)
	if !ok || (kw != "SYSTEM" && kw != "PUBLIC") {
		dp_fail(p, .Syntax, "expected SYSTEM or PUBLIC in DTD declaration", off, ctx_name)
		return false, false
	}
	if !dp_req_ws(p, off, "expected whitespace after SYSTEM/PUBLIC in DTD", ctx_name) { return false, false }
	if _, q1 := dp_read_quoted(p, .Raw); !q1 { return false, false }
	had_ws = dp_skip_ws(p)
	if kw == "PUBLIC" {
		if ch, has := dp_peek(p); !allow_public_single || (has && (ch == '"' || ch == '\'')) {
			if !had_ws { dp_fail(p, .Syntax, "expected whitespace between PUBLIC literals in DTD", off, ctx_name); return false, false }
			if _, q2 := dp_read_quoted(p, .Raw); !q2 { return false, false }
			had_ws = dp_skip_ws(p)
		}
	}
	return had_ws, true
}

// Shared `|`-separated list parser (after opening `(` has been consumed); rejects duplicate entries per XML 1.0.
@(private)
dp_parse_pipe_list :: proc(p: ^Dtd_Parser, off: u64, names_only: bool, msg: string) -> []string {
	vals := make([dynamic]string, 0, 4, p.a)
	seen: map[string]struct{}
	for !dp_failed(p) {
		dp_skip_ws(p)
		item_off := dp_offset(p)
		if !dp_step(p, item_off) { return nil }
		v, vok := dp_read_ident(p, names_only)
		if !vok { dp_fail(p, .Syntax, msg, item_off); return nil }
		if seen != nil {
			if v in seen { dp_fail(p, .Syntax, "duplicate entry in DTD '|' list", item_off, v); return nil }
			if _, merr := map_insert(&seen, v, struct{}{}); merr != nil { p.oom = true; return nil }
		} else {
			for prev in vals {
				if prev == v { dp_fail(p, .Syntax, "duplicate entry in DTD '|' list", item_off, v); return nil }
			}
			if len(vals) >= 8 {
				seen = make(map[string]struct{}, 16, p.a)
				for prev in vals {
					if _, merr := map_insert(&seen, prev, struct{}{}); merr != nil { p.oom = true; return nil }
				}
				if _, merr := map_insert(&seen, v, struct{}{}); merr != nil { p.oom = true; return nil }
			}
		}
		if _, err := append(&vals, v); err != nil { p.oom = true; return nil }
		dp_skip_ws(p)
		ch, has := dp_peek(p)
		if !has { dp_fail(p, .Syntax, "unterminated '|' list in DTD", off); return nil }
		if ch == ')' { _, _ = dp_next_raw(p); return vals[:] }
		if ch == '|' { _, _ = dp_next_raw(p); continue }
		dp_fail(p, .Syntax, "expected '|' or ')' in DTD list", dp_offset(p))
		return nil
	}
	return nil
}

// Collapses leading, trailing, and runs of ASCII `' '` in non-CDATA DTD attribute defaults (XML 1.0 §3.3.3).
@(private)
dp_collapse_spaces :: proc(p: ^Dtd_Parser, s: string) -> string {
	if len(s) == 0 { return s }
	needs := s[0] == ' ' || s[len(s) - 1] == ' '
	if !needs {
		for i := 1; i < len(s); i += 1 {
			if s[i] == ' ' && s[i - 1] == ' ' { needs = true; break }
		}
	}
	if !needs { return s }
	trimmed := strings.trim(s, " ")
	sb := strings.builder_make(0, len(trimmed), p.a)
	prev_sp := false
	for i in 0 ..< len(trimmed) {
		b := trimmed[i]
		if b == ' ' {
			if prev_sp { continue }
			prev_sp = true
		} else {
			prev_sp = false
		}
		if !dp_write_byte(p, &sb, b) { return "" }
	}
	return strings.to_string(sb)
}

@(private)
dp_valid_name_token :: proc "contextless" (s: string, require_start: bool) -> bool {
	if len(s) == 0 || (require_start ? !is_dtd_name_start(s[0]) : !is_dtd_name_char(s[0])) { return false }
	for i in 1 ..< len(s) {
		if !is_dtd_name_char(s[i]) { return false }
	}
	return true
}

@(private)
dp_valid_attr_value :: proc(schema: ^Dtd_Schema, a: Dtd_Attr, val: string) -> bool {
	#partial switch a.kind {
	case .Enumeration, .Notation:
		for ev in a.enum_values { if ev == val { return true } }
		return false
	case .Idref:    return dp_valid_name_token(val, true)
	case .Nmtoken:  return dp_valid_name_token(val, false)
	case .Entity:   return dp_valid_name_token(val, true) && val in schema.unparsed_entities
	case .Idrefs, .Nmtokens, .Entities:
		if len(val) == 0 { return false }
		req_start := a.kind != .Nmtokens
		for i := 0; i < len(val); {
			start := i
			for i < len(val) && val[i] != ' ' { i += 1 }
			tok := val[start:i]
			if !dp_valid_name_token(tok, req_start) { return false }
			if a.kind == .Entities && tok not_in schema.unparsed_entities { return false }
			if i < len(val) { i += 1; if i == len(val) { return false } }
		}
		return true
	}
	return true
}
