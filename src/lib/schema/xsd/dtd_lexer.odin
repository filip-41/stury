package xsd

import "base:runtime"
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
dp_final_error :: proc(p: ^Dtd_Parser) -> Error {
	if p.err.kind != .None { return p.err }
	return make_error(.No_Memory, "out of memory", p.err_alloc)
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

@(private)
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

@(private)
dp_peek_raw :: #force_inline proc(p: ^Dtd_Parser) -> (u8, bool) {
	if n := len(p.frames); n > 0 {
		f := &p.frames[n - 1]
		if !f.pad_lead && f.pos < len(f.data) { return f.data[f.pos], true }
	}
	return dp_read_raw(p, false)
}

@(private)
dp_next_raw :: #force_inline proc(p: ^Dtd_Parser) -> (u8, bool) {
	if n := len(p.frames); n > 0 {
		f := &p.frames[n - 1]
		if !f.pad_lead && f.pos < len(f.data) {
			ch := f.data[f.pos]
			f.pos += 1
			return ch, true
		}
	}
	return dp_read_raw(p, true)
}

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

// Reads a `Name;` reference after `%` or `&` has already been consumed; borrows current frame when contiguous.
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

// Identifier reader (`require_start = true` for Name, `false` for Nmtoken); borrows current frame and falls back to builder on frame edge.
@(private)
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
	if !dp_failed(p) {
		if n := len(p.frames); n > 0 {
			f := &p.frames[n - 1]
			if !f.pad_lead && f.pos < len(f.data) && f.data[f.pos] == want {
				f.pos += 1
				return true
			}
		}
	}
	off := dp_offset(p)
	ch, ok := dp_peek(p)
	if !ok || ch != want { dp_fail(p, .Syntax, msg, off); return false }
	_, _ = dp_next_raw(p)
	return true
}

@(private)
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

// Parses strict XML 1.0 decimal (`&#ddd;`) or hex (`&#xhhh;`) character reference without scratch allocation.
@(private = "file")
dp_read_char_ref :: proc(p: ^Dtd_Parser, off: u64) -> (r: rune, ok: bool) {
	c0, has0 := dp_peek_raw(p)
	if !has0 { dp_fail(p, .Syntax, "unterminated character reference in DTD", off); return 0, false }
	hex := c0 == 'x'
	if hex { _, _ = dp_next_raw(p) }
	base := u32(16) if hex else u32(10)
	val: u32
	digits, bad := 0, false
	for {
		c, c_ok := dp_next_raw(p)
		if !c_ok { dp_fail(p, .Syntax, "unterminated character reference in DTD", off); return 0, false }
		if c == ';' { break }
		d: u32 = 16
		if c >= '0' && c <= '9' { d = u32(c - '0') } else if hex && (c | 0x20) >= 'a' && (c | 0x20) <= 'f' { d = u32((c | 0x20) - 'a' + 10) }
		if d >= base || val > 0x10FFFF / base || val * base > 0x10FFFF - d { bad = true } else { val = val * base + d }
		digits += 1
	}
	if bad || digits == 0 || val == 0 || !utf8.valid_rune(rune(val)) {
		dp_fail(p, .Syntax, "invalid character reference code point in DTD", off)
		return 0, false
	}
	return rune(val), true
}

@(private)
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

@(private)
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
@(private)
dp_parse_pipe_list :: proc(p: ^Dtd_Parser, off: u64, names_only: bool, msg: string) -> []string {
	vals := make([dynamic]string, p.a)
	for !dp_failed(p) {
		dp_skip_ws(p)
		item_off := dp_offset(p)
		if !dp_step(p, item_off) { return nil }
		v, vok := dp_read_ident(p, names_only)
		if !vok { dp_fail(p, .Syntax, msg, item_off); return nil }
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
