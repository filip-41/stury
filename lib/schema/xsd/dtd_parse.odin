package xsd

import "base:runtime"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import "stury:lib/core/tape"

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
	label:   string,
	pattern: string,
}

@(private, rodata)
DTD_ATTR_INFO := [Dtd_Attr_Kind]Dtd_Attr_Info{
	.Cdata       = {label = "CDATA"},
	.Id          = {label = "ID",       pattern = PAT_NCNAME},
	.Idref       = {label = "IDREF",    pattern = PAT_NCNAME},
	.Idrefs      = {label = "IDREFS",   pattern = PAT_NCNAME_LIST},
	.Entity      = {label = "ENTITY",   pattern = PAT_NCNAME},
	.Entities    = {label = "ENTITIES", pattern = PAT_NCNAME_LIST},
	.Nmtoken     = {label = "NMTOKEN",  pattern = PAT_NMTOKEN},
	.Nmtokens    = {label = "NMTOKENS", pattern = PAT_NMTOKEN_LIST},
	.Notation    = {label = "NOTATION"},
	.Enumeration = {label = "ENUM"},
}

@(private)
Dtd_Attr :: struct {
	name:        string,
	default_val: string,
	fixed_val:   string,
	enum_values: []string,
	next:        i32, // next attribute index for same element in `Dtd_Schema.all_attrs`, or -1
	kind:        Dtd_Attr_Kind,
	use:         Attr_Use,
	has_default: bool,
	has_fixed:   bool,
}

@(private)
Dtd_Schema :: struct {
	doctype_root: string,
	elements:     [dynamic]^Dtd_Element,
	elem_map:     map[string]int,
	all_attrs:    [dynamic]Dtd_Attr,
	attlist_span: map[string][2]i32, // element name -> {head, tail} indices into `all_attrs`
}

@(private = "file")
Dtd_Frame :: struct {
	data:       []u8,
	pe_name:    string,
	origin_off: u64,
	pos:        int,
	pad_lead:   bool, // emit one leading space before `data[0]` (zero-copy PE padding per XML 1.0 §4.4.8)
	pad_trail:  bool, // emit one trailing space when `data` ends
}

@(private = "file")
Dtd_Parser :: struct {
	src:             []u8,
	a:               runtime.Allocator,
	err_alloc:       runtime.Allocator,
	budget:          tape.Budget,
	frames:          [dynamic]Dtd_Frame,
	active_pe:       map[string]bool,
	param_entities:  map[string][]u8,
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

@(private = "file")
dp_failed :: proc "contextless" (p: ^Dtd_Parser) -> bool { return p.oom || p.err.kind != .None }

@(private = "file")
dp_offset :: proc "contextless" (p: ^Dtd_Parser) -> u64 {
	if len(p.frames) == 0 { return u64(len(p.src)) }
	top := p.frames[len(p.frames) - 1]
	return u64(top.pos) if top.pe_name == "" else top.origin_off
}

@(private = "file")
dp_fail :: proc(p: ^Dtd_Parser, kind: Error_Kind, msg: string, offset: u64, name := "") {
	if p.err.kind == .None { p.err = make_error(kind, msg, p.err_alloc, p.src, offset, name) }
}

@(private = "file")
dp_final_error :: proc(p: ^Dtd_Parser) -> Error {
	if p.err.kind != .None { return p.err }
	return make_error(.No_Memory, "out of memory", p.err_alloc)
}

@(private = "file")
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
is_dtd_ws :: proc "contextless" (b: u8) -> bool { return b == ' ' || b == '\t' || b == '\r' || b == '\n' }

@(private = "file")
is_dtd_name_start :: proc "contextless" (b: u8) -> bool {
	return (b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z') || b == '_' || b == ':' || b >= 0x80
}

@(private = "file")
is_dtd_name_char :: proc "contextless" (b: u8) -> bool {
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
dp_peek_raw :: #force_inline proc(p: ^Dtd_Parser) -> (u8, bool) { return dp_read_raw(p, false) }

@(private = "file")
dp_next_raw :: #force_inline proc(p: ^Dtd_Parser) -> (u8, bool) { return dp_read_raw(p, true) }

// Peeks the next byte, expanding `%name;` parameter entity references in markup context.
@(private = "file")
dp_peek :: proc(p: ^Dtd_Parser) -> (b: u8, ok: bool) {
	for !dp_failed(p) {
		ch, has := dp_peek_raw(p)
		if !has { return 0, false }
		if ch != '%' { return ch, true }
		f := &p.frames[len(p.frames) - 1]
		if f.pad_lead || f.pos + 1 >= len(f.data) || !is_dtd_name_start(f.data[f.pos + 1]) { return '%', true }
		dp_expand_pe_in_stream(p)
	}
	return 0, false
}

// Reads a `Name;` reference after `%` or `&` has already been consumed; zero-copy within current frame.
@(private = "file")
dp_read_ref_name :: proc(p: ^Dtd_Parser, off: u64, msg_unterm, msg_invalid: string) -> (name: string, ok: bool) {
	if len(p.frames) > 0 {
		f := &p.frames[len(p.frames) - 1]
		if !f.pad_lead && f.pos < len(f.data) && is_dtd_name_start(f.data[f.pos]) {
			start := f.pos
			i := start + 1
			for i < len(f.data) && is_dtd_name_char(f.data[i]) { i += 1 }
			if i < len(f.data) && f.data[i] == ';' {
				f.pos = i + 1
				return string(f.data[start:i]), true
			}
		}
	}
	sb := strings.builder_make(0, 24, p.a)
	first := true
	for {
		ch, has := dp_next_raw(p)
		if !has { dp_fail(p, .Syntax, msg_unterm, off, strings.to_string(sb)); return "", false }
		if ch == ';' { break }
		if first ? !is_dtd_name_start(ch) : !is_dtd_name_char(ch) {
			dp_fail(p, .Syntax, msg_invalid, off, strings.to_string(sb))
			return "", false
		}
		first = false
		if _, err := strings.write_byte(&sb, ch); err != nil { p.oom = true; return "", false }
	}
	name = strings.to_string(sb)
	if name == "" { dp_fail(p, .Syntax, msg_invalid, off); return "", false }
	return name, true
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
	if !dp_charge_expansion(p, u64(len(val)), off) { return }
	if _, err := map_insert(&p.active_pe, name, true); err != nil { p.oom = true; return }
	if _, aerr := append(&p.frames, Dtd_Frame{data = val, pe_name = name, origin_off = off, pad_lead = true, pad_trail = true}); aerr != nil {
		p.oom = true
	}
}

@(private = "file")
dp_skip_ws :: proc(p: ^Dtd_Parser) -> bool {
	skipped := false
	for !dp_failed(p) {
		ch, ok := dp_peek(p)
		if !ok || !is_dtd_ws(ch) { break }
		_, _ = dp_next_raw(p)
		skipped = true
	}
	return skipped
}

@(private = "file")
dp_req_ws :: proc(p: ^Dtd_Parser, off: u64, msg: string, name := "") -> bool {
	if dp_skip_ws(p) { return true }
	dp_fail(p, .Syntax, msg, off, name)
	return false
}

// Zero-copy identifier reader (`require_start = true` for Name, `false` for Nmtoken); falls back to builder on frame edge.
@(private = "file")
dp_read_ident :: proc(p: ^Dtd_Parser, require_start: bool) -> (ident: string, ok: bool) {
	ch, has := dp_peek(p)
	if !has || (require_start ? !is_dtd_name_start(ch) : !is_dtd_name_char(ch)) { return "", false }
	f := &p.frames[len(p.frames) - 1]
	if !f.pad_lead && f.pos < len(f.data) {
		start := f.pos
		i := start + 1
		for i < len(f.data) && is_dtd_name_char(f.data[i]) { i += 1 }
		if i < len(f.data) || f.pad_trail || len(p.frames) == 1 {
			f.pos = i
			return string(f.data[start:i]), true
		}
	}
	sb := strings.builder_make(0, 32, p.a)
	for !dp_failed(p) {
		c, c_ok := dp_peek_raw(p)
		if !c_ok || !is_dtd_name_char(c) { break }
		_, _ = dp_next_raw(p)
		if _, err := strings.write_byte(&sb, c); err != nil { p.oom = true; return "", false }
	}
	return strings.to_string(sb), !dp_failed(p)
}

@(private = "file")
dp_read_name :: #force_inline proc(p: ^Dtd_Parser) -> (string, bool) { return dp_read_ident(p, true) }

@(private = "file")
dp_req_name :: proc(p: ^Dtd_Parser, off: u64, msg: string, ctx_name := "") -> (string, bool) {
	nm, ok := dp_read_name(p)
	if !ok { dp_fail(p, .Syntax, msg, off, ctx_name) }
	return nm, ok
}

@(private = "file")
dp_expect_byte :: proc(p: ^Dtd_Parser, want: u8, msg: string) -> bool {
	off := dp_offset(p)
	ch, ok := dp_peek(p)
	if !ok || ch != want { dp_fail(p, .Syntax, msg, off); return false }
	_, _ = dp_next_raw(p)
	return true
}

@(private = "file")
dp_read_quoted :: proc(p: ^Dtd_Parser, expand_pe: bool) -> (val: string, ok: bool) {
	off := dp_offset(p)
	q, has := dp_peek(p)
	if !has || (q != '"' && q != '\'') {
		dp_fail(p, .Syntax, "expected quoted string in DTD", off)
		return "", false
	}
	_, _ = dp_next_raw(p)

	if len(p.frames) > 0 {
		f := &p.frames[len(p.frames) - 1]
		if !f.pad_lead {
			for i := f.pos; i < len(f.data); i += 1 {
				b := f.data[i]
				if b == q {
					s := string(f.data[f.pos:i])
					f.pos = i + 1
					return s, true
				}
				if b == '&' || (expand_pe && b == '%') { break }
			}
		}
	}

	wb :: proc(p: ^Dtd_Parser, sb: ^strings.Builder, b: u8) -> bool {
		if _, err := strings.write_byte(sb, b); err != nil { p.oom = true; return false }
		return true
	}
	ws :: proc(p: ^Dtd_Parser, sb: ^strings.Builder, s: string) -> bool {
		if _, err := strings.write_string(sb, s); err != nil { p.oom = true; return false }
		return true
	}

	sb := strings.builder_make(0, 64, p.a)
	for !dp_failed(p) {
		ch, c_ok := dp_next_raw(p)
		if !c_ok { dp_fail(p, .Syntax, "unterminated quoted string in DTD", off); return "", false }
		if ch == q { return strings.to_string(sb), true }
		if expand_pe && ch == '%' {
			pe_name, pok := dp_read_ref_name(p, off, "unterminated parameter entity reference in entity value", "invalid character in parameter entity reference")
			if !pok { return "", false }
			if p.active_pe[pe_name] { dp_fail(p, .Cycle, "circular DTD parameter entity reference", off, pe_name); return "", false }
			rep, found := p.param_entities[pe_name]
			if !found { dp_fail(p, .Unresolved_Ref, "unresolved DTD parameter entity in entity value", off, pe_name); return "", false }
			if !dp_charge_expansion(p, u64(len(rep)), off) { return "", false }
			if _, err := strings.write_bytes(&sb, rep); err != nil { p.oom = true; return "", false }
			continue
		}
		if ch == '&' {
			nc, n_ok := dp_peek_raw(p)
			if n_ok && nc == '#' {
				_, _ = dp_next_raw(p)
				r, rok := dp_read_char_ref(p, off)
				if !rok { return "", false }
				if _, err := strings.write_rune(&sb, r); err != nil { p.oom = true; return "", false }
				continue
			}
			if !expand_pe {
				es, eok := dp_read_ref_name(p, off, "unterminated entity reference in DTD literal", "invalid entity reference in DTD literal")
				if !eok { return "", false }
				switch es {
				case "amp":  if !wb(p, &sb, '&') { return "", false }
				case "lt":   if !wb(p, &sb, '<') { return "", false }
				case "gt":   if !wb(p, &sb, '>') { return "", false }
				case "quot": if !wb(p, &sb, '"') { return "", false }
				case "apos": if !wb(p, &sb, '\'') { return "", false }
				case: if !wb(p, &sb, '&') || !ws(p, &sb, es) || !wb(p, &sb, ';') { return "", false }
				}
				continue
			}
		}
		if !wb(p, &sb, ch) { return "", false }
	}
	return "", false
}

@(private = "file")
dp_read_char_ref :: proc(p: ^Dtd_Parser, off: u64) -> (r: rune, ok: bool) {
	hex := false
	c0, has0 := dp_peek_raw(p)
	if !has0 { dp_fail(p, .Syntax, "unterminated character reference in DTD", off); return 0, false }
	if c0 == 'x' { hex = true; _, _ = dp_next_raw(p) }
	digits := strings.builder_make(0, 12, p.a)
	for {
		c, c_ok := dp_next_raw(p)
		if !c_ok { dp_fail(p, .Syntax, "unterminated character reference in DTD", off); return 0, false }
		if c == ';' { break }
		if _, err := strings.write_byte(&digits, c); err != nil { p.oom = true; return 0, false }
	}
	ds := strings.to_string(digits)
	val, vok := strconv.parse_u64_of_base(ds, 16 if hex else 10)
	if !vok || val > 0x10FFFF || !utf8.valid_rune(rune(val)) {
		dp_fail(p, .Syntax, "invalid character reference code point in DTD", off, ds)
		return 0, false
	}
	return rune(val), true
}

@(private = "file")
dp_skip_comment :: proc(p: ^Dtd_Parser, off: u64) {
	for !dp_failed(p) {
		c, ok := dp_next_raw(p)
		if !ok { dp_fail(p, .Syntax, "unterminated DTD comment", off); return }
		if c == '-' {
			if c2, ok2 := dp_peek_raw(p); ok2 && c2 == '-' {
				_, _ = dp_next_raw(p)
				if c3, ok3 := dp_next_raw(p); !ok3 || c3 != '>' {
					dp_fail(p, .Syntax, "'--' is not allowed inside a DTD comment", off)
				}
				return
			}
		}
	}
}

@(private = "file")
dp_skip_pi :: proc(p: ^Dtd_Parser, off: u64) {
	for !dp_failed(p) {
		c, ok := dp_next_raw(p)
		if !ok { dp_fail(p, .Syntax, "unterminated processing instruction in DTD", off); return }
		if c == '?' {
			if c2, ok2 := dp_peek_raw(p); ok2 && c2 == '>' { _, _ = dp_next_raw(p); return }
		}
	}
}

// Skips `<![ IGNORE [ ... ]]>` handling nested `<![ ... ]]>` and runs of 3+ brackets like `]]]>`.
@(private = "file")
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
@(private = "file")
dp_parse_external_id :: proc(p: ^Dtd_Parser, off: u64, allow_public_single: bool, ctx_name: string) -> (kw: string, ok: bool) {
	kw, ok = dp_read_name(p)
	if !ok || (kw != "SYSTEM" && kw != "PUBLIC") {
		dp_fail(p, .Syntax, "expected SYSTEM or PUBLIC in DTD declaration", off, ctx_name)
		return "", false
	}
	dp_skip_ws(p)
	if _, q1 := dp_read_quoted(p, false); !q1 { return "", false }
	dp_skip_ws(p)
	if kw == "PUBLIC" {
		if ch, has := dp_peek(p); !allow_public_single || (has && (ch == '"' || ch == '\'')) {
			if _, q2 := dp_read_quoted(p, false); !q2 { return "", false }
			dp_skip_ws(p)
		}
	}
	return kw, true
}

// Shared `|`-separated list parser (after opening `(` has been consumed).
@(private = "file")
dp_parse_pipe_list :: proc(p: ^Dtd_Parser, off: u64, names_only: bool, msg: string) -> []string {
	vals := make([dynamic]string, p.a)
	for !dp_failed(p) {
		dp_skip_ws(p)
		v, vok := dp_read_ident(p, names_only)
		if !vok { dp_fail(p, .Syntax, msg, dp_offset(p)); return nil }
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

@(private)
parse_dtd :: proc(src: []u8, budget: tape.Budget, scratch, err_alloc: runtime.Allocator) -> (schema: Dtd_Schema, err: Error) {
	if len(src) == 0 { return {}, make_error(.No_Schema, "empty DTD input", err_alloc) }
	start := 3 if (len(src) >= 3 && src[0] == 0xEF && src[1] == 0xBB && src[2] == 0xBF) else 0
	p := Dtd_Parser{
		src = src, a = scratch, err_alloc = err_alloc, budget = budget,
		max_depth       = int(budget.depth) if budget.depth > 0 else DEFAULT_MAX_DEPTH,
		expansion_limit = budget.expansion if budget.expansion > 0 else tape.default_expansion(u64(len(src))),
		frames          = make([dynamic]Dtd_Frame, 0, 8, scratch),
		active_pe       = make(map[string]bool, 8, scratch),
		param_entities  = make(map[string][]u8, 8, scratch),
		big_attr_sets   = make(map[string]map[string]struct{}, 0, scratch),
		schema          = {
			elements     = make([dynamic]^Dtd_Element, scratch),
			elem_map     = make(map[string]int, 16, scratch),
			all_attrs    = make([dynamic]Dtd_Attr, scratch),
			attlist_span = make(map[string][2]i32, 16, scratch),
		},
	}
	if _, aerr := append(&p.frames, Dtd_Frame{data = src, pos = start}); aerr != nil {
		return {}, make_error(.No_Memory, "out of memory", err_alloc)
	}
	dp_parse_decls(&p)
	if dp_failed(&p) { return {}, dp_final_error(&p) }
	if p.in_doctype { return {}, make_error(.Syntax, "unterminated <!DOCTYPE> internal subset in DTD", err_alloc, src, dp_offset(&p)) }
	if p.include_depth != 0 { return {}, make_error(.Syntax, "unterminated INCLUDE conditional section in DTD", err_alloc, src, dp_offset(&p)) }
	return p.schema, {}
}

@(private = "file")
dp_parse_decls :: proc(p: ^Dtd_Parser) {
	for !dp_failed(p) && !p.stop {
		dp_skip_ws(p)
		ch, ok := dp_peek(p)
		if !ok { return }
		off := dp_offset(p)
		if !dp_step(p, off) { return }
		if ch == ']' {
			_, _ = dp_next_raw(p)
			if p.include_depth > 0 {
				if !dp_expect_byte(p, ']', "expected ']]>' to close INCLUDE section") { return }
				if !dp_expect_byte(p, '>', "expected ']]>' to close INCLUDE section") { return }
				p.include_depth -= 1
				continue
			}
			if p.in_doctype {
				dp_skip_ws(p)
				if !dp_expect_byte(p, '>', "expected '>' after internal DTD subset ']'") { return }
				p.in_doctype = false
				return
			}
			dp_fail(p, .Syntax, "unexpected ']' in DTD", off)
			return
		}
		if ch != '<' { dp_fail(p, .Syntax, "expected markup declaration starting with '<' in DTD", off); return }
		_, _ = dp_next_raw(p)
		c2, ok2 := dp_next_raw(p)
		if !ok2 { dp_fail(p, .Syntax, "unexpected end of DTD after '<'", off); return }
		if c2 == '?' { dp_skip_pi(p, off); continue }
		if c2 != '!' { dp_fail(p, .Syntax, "expected '<!' markup declaration in DTD", off); return }
		c3, ok3 := dp_peek_raw(p)
		if !ok3 { dp_fail(p, .Syntax, "unexpected end of DTD after '<!'", off); return }
		if c3 == '-' {
			_, _ = dp_next_raw(p)
			if !dp_expect_byte(p, '-', "expected '<!--' comment opener in DTD") { return }
			dp_skip_comment(p, off)
			continue
		}
		if c3 == '[' { _, _ = dp_next_raw(p); dp_parse_conditional_section(p, off); continue }
		kw, kw_ok := dp_req_name(p, off, "expected DTD declaration keyword after '<!'")
		if !kw_ok { return }
		switch kw {
		case "DOCTYPE":  dp_parse_doctype(p, off)
		case "ELEMENT":  dp_parse_element_decl(p, off)
		case "ATTLIST":  dp_parse_attlist_decl(p, off)
		case "ENTITY":   dp_parse_entity_decl(p, off)
		case "NOTATION": dp_parse_notation_decl(p, off)
		case: dp_fail(p, .Syntax, "unknown DTD declaration keyword", off, kw); return
		}
	}
}

@(private = "file")
dp_parse_doctype :: proc(p: ^Dtd_Parser, off: u64) {
	if p.in_doctype { dp_fail(p, .Syntax, "nested <!DOCTYPE> declaration is not allowed", off); return }
	dp_skip_ws(p)
	root_name, ok := dp_req_name(p, off, "expected root element name in <!DOCTYPE>")
	if !ok { return }
	p.schema.doctype_root = root_name
	dp_skip_ws(p)
	ch, has := dp_peek(p)
	if !has { dp_fail(p, .Syntax, "unterminated <!DOCTYPE> declaration", off); return }
	if ch == 'S' || ch == 'P' {
		if _, eok := dp_parse_external_id(p, off, false, root_name); !eok { return }
		ch, has = dp_peek(p)
		if !has { dp_fail(p, .Syntax, "unterminated <!DOCTYPE> declaration", off); return }
		if ch == '>' {
			dp_fail(p, .Unsupported, "external DTD SYSTEM/PUBLIC subset is not supported without an internal subset", off, root_name)
			return
		}
	}
	if ch == '[' { _, _ = dp_next_raw(p); p.in_doctype = true; return }
	if ch == '>' { _, _ = dp_next_raw(p); p.stop = true; return }
	dp_fail(p, .Syntax, "expected '[' or '>' in <!DOCTYPE>", off)
}

@(private = "file")
dp_parse_conditional_section :: proc(p: ^Dtd_Parser, off: u64) {
	dp_skip_ws(p)
	kw, ok := dp_req_name(p, off, "expected INCLUDE or IGNORE in DTD conditional section")
	if !ok { return }
	dp_skip_ws(p)
	if !dp_expect_byte(p, '[', "expected '[' after conditional section keyword") { return }
	switch kw {
	case "INCLUDE":
		p.include_depth += 1
		if p.include_depth > p.max_depth { dp_fail(p, .Budget_Exceeded, "DTD conditional section nesting depth exceeded", off) }
	case "IGNORE": dp_skip_ignored_section(p, off)
	case: dp_fail(p, .Syntax, "conditional section keyword must be INCLUDE or IGNORE", off, kw)
	}
}

@(private = "file")
dp_parse_element_decl :: proc(p: ^Dtd_Parser, off: u64) {
	if !dp_req_ws(p, off, "expected whitespace after <!ELEMENT") { return }
	name, nok := dp_req_name(p, off, "expected element name in <!ELEMENT>")
	if !nok || !dp_req_ws(p, off, "expected whitespace after element name in <!ELEMENT>", name) { return }
	el, aerr := new(Dtd_Element, p.a)
	if aerr != nil { p.oom = true; return }
	el.name, el.offset = name, off

	ch, has := dp_peek(p)
	if !has { dp_fail(p, .Syntax, "unexpected end of DTD in <!ELEMENT>", off, name); return }
	if ch == '(' {
		_, _ = dp_next_raw(p)
		dp_skip_ws(p)
		c2, has2 := dp_peek(p)
		if !has2 { dp_fail(p, .Syntax, "unterminated content model in <!ELEMENT>", off, name); return }
		if c2 == '#' {
			_, _ = dp_next_raw(p)
			if kw, kw_ok := dp_read_name(p); !kw_ok || kw != "PCDATA" {
				dp_fail(p, .Syntax, "expected #PCDATA in DTD content model", off, name); return
			}
			dp_skip_ws(p)
			mc, mhas := dp_peek(p)
			if !mhas { dp_fail(p, .Syntax, "unterminated mixed content model in <!ELEMENT>", off, name); return }
			mixed: []string
			if mc == ')' {
				_, _ = dp_next_raw(p)
			} else if mc == '|' {
				_, _ = dp_next_raw(p)
				mixed = dp_parse_pipe_list(p, off, true, "expected child element name in mixed content model")
				if dp_failed(p) { return }
			} else {
				dp_fail(p, .Syntax, "expected '|' or ')' in mixed content model", off, name); return
			}
			has_star := false
			if sc, shas := dp_peek(p); shas && sc == '*' { _, _ = dp_next_raw(p); has_star = true }
			if len(mixed) > 0 && !has_star {
				dp_fail(p, .Syntax, "mixed content model with child elements must end with '*'", off, name); return
			}
			el.kind = .Mixed if len(mixed) > 0 else .Pcdata
			el.mixed_names = mixed
		} else {
			el.kind = .Children
			el.model = dp_parse_cp_group(p, off, 1)
			if dp_failed(p) { return }
		}
	} else {
		spec, sok := dp_req_name(p, off, "expected content specification in <!ELEMENT>", name)
		if !sok { return }
		switch spec {
		case "EMPTY": el.kind = .Empty
		case "ANY":   el.kind = .Any
		case: dp_fail(p, .Syntax, "invalid <!ELEMENT> content specification (expected EMPTY, ANY, or group)", off, spec); return
		}
	}
	dp_skip_ws(p)
	if !dp_expect_byte(p, '>', "expected '>' to close <!ELEMENT>") { return }
	if name in p.schema.elem_map { dp_fail(p, .Duplicate_Name, "duplicate <!ELEMENT> declaration", off, name); return }
	idx := len(p.schema.elements)
	if _, err := append(&p.schema.elements, el); err != nil { p.oom = true; return }
	if _, merr := map_insert(&p.schema.elem_map, name, idx); merr != nil { p.oom = true }
}

@(private = "file")
dp_parse_occ :: proc(p: ^Dtd_Parser) -> (min_o, max_o: u64) {
	ch, has := dp_peek(p)
	if !has { return 1, 1 }
	switch ch {
	case '?': _, _ = dp_next_raw(p); return 0, 1
	case '*': _, _ = dp_next_raw(p); return 0, UNBOUNDED
	case '+': _, _ = dp_next_raw(p); return 1, UNBOUNDED
	}
	return 1, 1
}

@(private = "file")
dp_parse_cp_group :: proc(p: ^Dtd_Parser, off: u64, depth: int) -> ^Compiled_Particle {
	if dp_failed(p) { return nil }
	if depth > p.max_depth { dp_fail(p, .Budget_Exceeded, "DTD content model nesting depth exceeded", off); return nil }
	if !dp_step(p, off) { return nil }
	kids := make([dynamic]Compiled_Particle, p.a)
	sep: u8 = 0

	for !dp_failed(p) {
		dp_skip_ws(p)
		ch, has := dp_peek(p)
		if !has { dp_fail(p, .Syntax, "unterminated content model group in <!ELEMENT>", off); return nil }
		item_off := dp_offset(p)
		item: Compiled_Particle
		if ch == '(' {
			_, _ = dp_next_raw(p)
			sub := dp_parse_cp_group(p, item_off, depth + 1)
			if dp_failed(p) || sub == nil { return nil }
			item = sub^
		} else {
			nm, nok := dp_req_name(p, item_off, "expected element name or '(' in DTD content model")
			if !nok { return nil }
			min_o, max_o := dp_parse_occ(p)
			item = {name = nm, min_occ = min_o, max_occ = max_o, offset = item_off, node = -1, kind = .Elem}
		}
		if _, err := append(&kids, item); err != nil { p.oom = true; return nil }
		dp_skip_ws(p)
		nc, nhas := dp_peek(p)
		if !nhas { dp_fail(p, .Syntax, "unterminated content model group in <!ELEMENT>", off); return nil }
		if nc == ')' { _, _ = dp_next_raw(p); break }
		if nc == ',' || nc == '|' {
			if sep != 0 && sep != nc { dp_fail(p, .Syntax, "cannot mix ',' and '|' in the same DTD content group", dp_offset(p)); return nil }
			sep = nc
			_, _ = dp_next_raw(p)
			continue
		}
		dp_fail(p, .Syntax, "expected ',', '|', or ')' in DTD content model", dp_offset(p))
		return nil
	}
	min_o, max_o := dp_parse_occ(p)
	grp, aerr := new(Compiled_Particle, p.a)
	if aerr != nil { p.oom = true; return nil }
	grp^ = {children = kids[:], min_occ = min_o, max_occ = max_o, offset = off, node = -1, kind = .Choice if sep == '|' else .Seq}
	return grp
}

@(private = "file")
dp_parse_attlist_decl :: proc(p: ^Dtd_Parser, off: u64) {
	if !dp_req_ws(p, off, "expected whitespace after <!ATTLIST") { return }
	elem_name, eok := dp_req_name(p, off, "expected element name in <!ATTLIST>")
	if !eok { return }

	span, has_span := p.schema.attlist_span[elem_name]
	span_dirty := false
	set_ptr := &p.big_attr_sets[elem_name]
	defer if span_dirty {
		if _, merr := map_insert(&p.schema.attlist_span, elem_name, span); merr != nil { p.oom = true }
	}

	for !dp_failed(p) {
		dp_skip_ws(p)
		ch, has := dp_peek(p)
		if !has { dp_fail(p, .Syntax, "unterminated <!ATTLIST> declaration", off, elem_name); return }
		if ch == '>' { _, _ = dp_next_raw(p); return }
		a_off := dp_offset(p)
		attr_name, aok := dp_req_name(p, a_off, "expected attribute name in <!ATTLIST>", elem_name)
		if !aok { return }
		dp_skip_ws(p)
		attr := Dtd_Attr{name = attr_name, next = -1, use = .Optional}

		tc, thas := dp_peek(p)
		if !thas { dp_fail(p, .Syntax, "unexpected end of <!ATTLIST>", a_off, attr_name); return }
		if tc == '(' {
			_, _ = dp_next_raw(p)
			attr.kind = .Enumeration
			attr.enum_values = dp_parse_pipe_list(p, a_off, false, "expected enumeration value in <!ATTLIST>")
			if dp_failed(p) { return }
		} else {
			tname, tok := dp_req_name(p, a_off, "expected attribute type in <!ATTLIST>", attr_name)
			if !tok { return }
			matched := false
			for info, k in DTD_ATTR_INFO {
				if k != .Enumeration && info.label == tname { attr.kind, matched = k, true; break }
			}
			if !matched { dp_fail(p, .Syntax, "unknown DTD attribute type", a_off, tname); return }
			if attr.kind == .Notation {
				dp_skip_ws(p)
				if !dp_expect_byte(p, '(', "expected '(' for DTD NOTATION list") { return }
				attr.enum_values = dp_parse_pipe_list(p, a_off, true, "expected notation name in <!ATTLIST>")
				if dp_failed(p) { return }
			}
		}

		dp_skip_ws(p)
		dc, dhas := dp_peek(p)
		if !dhas { dp_fail(p, .Syntax, "missing attribute default declaration in <!ATTLIST>", a_off, attr_name); return }
		if dc == '#' {
			_, _ = dp_next_raw(p)
			dkw, dok := dp_req_name(p, a_off, "expected REQUIRED, IMPLIED, or FIXED after '#' in <!ATTLIST>", attr_name)
			if !dok { return }
			switch dkw {
			case "REQUIRED": attr.use = .Required
			case "IMPLIED":  attr.use = .Optional
			case "FIXED":
				dp_skip_ws(p)
				fval, fok := dp_read_quoted(p, false)
				if !fok { return }
				attr.fixed_val, attr.has_fixed = fval, true
			case: dp_fail(p, .Syntax, "unknown attribute default keyword in <!ATTLIST>", a_off, dkw); return
			}
		} else if dc == '"' || dc == '\'' {
			dval, dok := dp_read_quoted(p, false)
			if !dok { return }
			attr.default_val, attr.has_default = dval, true
		} else {
			dp_fail(p, .Syntax, "expected #REQUIRED, #IMPLIED, #FIXED, or quoted default in <!ATTLIST>", a_off, attr_name); return
		}

		// Per XML 1.0 §3.3, first declaration for a given attribute on an element wins.
		// Scan the linked chain up to 8 attrs; promote to a hash set beyond 8 so large ATTLISTs stay O(1).
		dup := false
		if set_ptr != nil {
			dup = attr.name in set_ptr^
		} else if has_span {
			count := 0
			for cur := span[0]; cur >= 0; cur = p.schema.all_attrs[cur].next {
				count += 1
				if p.schema.all_attrs[cur].name == attr.name { dup = true; break }
			}
			if !dup && count >= 8 {
				s := make(map[string]struct{}, 16, p.a)
				for cur := span[0]; cur >= 0; cur = p.schema.all_attrs[cur].next {
					if _, merr := map_insert(&s, p.schema.all_attrs[cur].name, struct{}{}); merr != nil { p.oom = true; return }
				}
				if _, merr := map_insert(&p.big_attr_sets, elem_name, s); merr != nil { p.oom = true; return }
				set_ptr = &p.big_attr_sets[elem_name]
			}
		}
		if !dup {
			if set_ptr != nil {
				if _, merr := map_insert(set_ptr, attr.name, struct{}{}); merr != nil { p.oom = true; return }
			}
			new_idx := i32(len(p.schema.all_attrs))
			if _, err := append(&p.schema.all_attrs, attr); err != nil { p.oom = true; return }
			if has_span { p.schema.all_attrs[span[1]].next = new_idx; span[1] = new_idx } else { span, has_span = {new_idx, new_idx}, true }
			span_dirty = true
		}
	}
}

@(private = "file")
dp_parse_entity_decl :: proc(p: ^Dtd_Parser, off: u64) {
	if !dp_req_ws(p, off, "expected whitespace after <!ENTITY") { return }
	is_pe := false
	if ch, has := dp_peek_raw(p); has && ch == '%' {
		_, _ = dp_next_raw(p)
		if !dp_req_ws(p, off, "expected whitespace after '%' in parameter entity declaration") { return }
		is_pe = true
	}
	name, nok := dp_req_name(p, off, "expected entity name in <!ENTITY>")
	if !nok || !dp_req_ws(p, off, "expected whitespace after entity name in <!ENTITY>", name) { return }
	ch, has := dp_peek(p)
	if !has { dp_fail(p, .Syntax, "unterminated <!ENTITY> declaration", off, name); return }
	if ch == '"' || ch == '\'' {
		val, vok := dp_read_quoted(p, true)
		if !vok { return }
		dp_skip_ws(p)
		if !dp_expect_byte(p, '>', "expected '>' to close <!ENTITY>") { return }
		if is_pe && name not_in p.param_entities {
			if _, merr := map_insert(&p.param_entities, name, transmute([]u8)val); merr != nil { p.oom = true }
		}
		return
	}
	if is_pe {
		if kw, ok := dp_read_name(p); ok && (kw == "SYSTEM" || kw == "PUBLIC") {
			dp_fail(p, .Unsupported, "external DTD parameter entity is not supported", off, name)
		} else {
			dp_fail(p, .Syntax, "expected entity value or SYSTEM/PUBLIC in <!ENTITY>", off, name)
		}
		return
	}
	if _, ok := dp_parse_external_id(p, off, false, name); !ok { return }
	if nc, nhas := dp_peek(p); nhas && nc == 'N' {
		if nkw, nkok := dp_read_name(p); !nkok || nkw != "NDATA" {
			dp_fail(p, .Syntax, "expected NDATA or '>' in external <!ENTITY>", off, name); return
		}
		dp_skip_ws(p)
		if _, ndok := dp_req_name(p, off, "expected notation name after NDATA in <!ENTITY>", name); !ndok { return }
		dp_skip_ws(p)
	}
	_ = dp_expect_byte(p, '>', "expected '>' to close <!ENTITY>")
}

@(private = "file")
dp_parse_notation_decl :: proc(p: ^Dtd_Parser, off: u64) {
	if !dp_req_ws(p, off, "expected whitespace after <!NOTATION") { return }
	name, nok := dp_req_name(p, off, "expected notation name in <!NOTATION>")
	if !nok { return }
	dp_skip_ws(p)
	if _, ok := dp_parse_external_id(p, off, true, name); !ok { return }
	_ = dp_expect_byte(p, '>', "expected '>' to close <!NOTATION>")
}
