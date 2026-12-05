package yaml

import "base:intrinsics"
import "base:runtime"
import "core:bytes"
import "core:io"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// YAML 1.2 writer: writes any `tape.Document` as block YAML (when indented) or compact flow YAML.

Write_Options :: write.Options
Write_Error :: write.Error
Token_Kind :: write.Token_Kind
Record_Framing :: write.Record_Framing
Refused :: write.Refused
Refusal :: write.Refusal

@(private)
HELD :: FACTS + {.Tag_Number}

write :: proc(doc: ^tape.Document, spec := Spec.Yaml_1_2, opts := Write_Options{}, allocator := context.allocator) -> (text: []u8, dropped: tape.Facts, err: Write_Error) {
	return write.to_buffer(doc, u8(spec), opts, allocator, write_out)
}

write_to :: proc(sink: io.Writer, doc: ^tape.Document, spec := Spec.Yaml_1_2, opts := Write_Options{}, allocator := context.allocator) -> (dropped: tape.Facts, err: Write_Error) {
	return write.to_sink(sink, doc, u8(spec), opts, allocator, write_out)
}

@(private)
write_dialect :: #force_inline proc "contextless" (opts: Write_Options) -> tape.Yaml_Dialect {
	y, _ := opts.format.(tape.Yaml_Options)
	return y.dialect
}

@(private)
write_check :: proc "contextless" (spec: u8, opts: Write_Options) -> Write_Error {
	if spec > u8(max(Spec)) { return tape.Bad_Option{"spec"} }
	if opts.format != nil {
		if y, ok := opts.format.(tape.Yaml_Options); !ok || y.dialect > max(tape.Yaml_Dialect) { return tape.Bad_Option{"format"} }
	}
	if opts.grow_header || len(opts.header) > 0 { return tape.Bad_Option{"header" if len(opts.header) > 0 else "options"} }
	if opts.framing != .None { return tape.Bad_Option{"framing"} }
	return nil
}

@(private)
Member :: struct { key, value: tape.Node_Index, name: string }

@(private)
Properties :: struct { tag, anchor, alias: string, spelled: bool, epoch_ts_len: u8 }

@(private)
Context :: enum u8 { Root, Key, Dash }

@(private)
Members :: struct {
	Direct: struct { c: tape.Children, scalar: bool },
	Sorted: struct { lo, hi, at: int },
	direct: bool,
}

@(private)
Put_Open :: struct {
	members:     Members,
	elements:    tape.Children,
	node:        tape.Node_Index,
	ind:         int,
	object:      bool,
	flow:        bool,
	first:       bool,
	compact:     bool,
	tail:        bool,
	elem_scalar: bool,
}

@(private = "file")
OPEN_INLINE :: 64
#assert(OPEN_INLINE > 0)

@(private)
Layout :: struct {
	w:         write.Tree,
	out:       ^write.Out,
	opts:      Write_Options,
	dialect:   tape.Yaml_Dialect,
	pretty, own, plain_fast, fast_core, whole, commented, styled, tagged, sort, foreign_key_facts: bool,
	step:      int,
	skipped:   tape.Facts,
	members:   [dynamic]Member,
	defined:   map[string]struct{},
	opens:     [^]Put_Open,
	open_n:    int,
	open_held:  int,
	epoch_ts:   [32]u8,
	cell_key:   tape.Token,
	cell_name:  string,
	cell_at:    tape.Node_Index,
	cell_named: bool,
}

@(private)
write_out :: proc(out: ^write.Out, doc: ^tape.Document, spec: u8, opts: Write_Options, allocator: runtime.Allocator) -> (tape.Facts, write.Error) {
	if e := write_check(spec, opts); e != nil { return {}, e }
	inline_opens: [OPEN_INLINE]Put_Open = ---
	l := Layout {
		out       = out,
		opts      = opts,
		dialect   = write_dialect(opts),
		pretty    = !write.compact(opts),
		step      = int(opts.indent) if opts.indent > 0 else 2,
		sort      = opts.sort_keys,
		whole     = .Held not_in doc.flags,
		own       = doc.format == &FORMATS[.Yaml_1_2] || doc.format == &FORMATS[.Yaml_Merge],
		opens     = &inline_opens[0],
		open_held = OPEN_INLINE,
	}
	if e := write.tree_start(&l.w, doc, opts, HELD, allocator); e != nil { return {}, e }
	l.members.allocator, l.defined.allocator = allocator, allocator
	defer {
		release_members(&l, 0)
		delete(l.members)
		delete(l.defined)
		for l.open_n > 0 { o := pop_open(&l); close_open(&o) }
		hook.free_stack(l.opens, l.open_held, OPEN_INLINE, allocator)
	}
	l.commented = len(doc.facts) > 0
	l.styled = .Style in doc.present
	l.tagged = doc.present & {.Tag, .Tag_Number, .Anchor, .Alias, .Directive} != {} || .Dates in doc.flags
	l.foreign_key_facts = !l.own && l.commented
	l.plain_fast = l.own && l.dialect != .Yaml_1_1
	l.fast_core = l.own && l.dialect == .Core && .Dates not_in doc.flags

	put_root(&l, opts.node)
	l.w.fact = len(l.w.facts)
	dropped := write.tree_end(&l.w) + l.skipped
	if l.w.err == nil { l.w.err = out.err }
	if l.w.err != nil { return {}, l.w.err }
	return dropped, nil
}

@(private)
release_members :: proc(l: ^Layout, lo: int) {
	for m in l.members[lo:] { if len(m.name) > 0 { delete(m.name, l.members.allocator) } }
	resize(&l.members, lo)
}

@(private)
close_open :: #force_inline proc(o: ^Put_Open) {
	if o.object && o.members.direct && !o.members.Direct.scalar { tape.destroy_children(&o.members.Direct.c) } else if !o.object && !o.elem_scalar { tape.destroy_children(&o.elements) }
}

@(private)
refuse :: proc(l: ^Layout, at: tape.Node_Index, why := write.Refusal.No_Spelling) -> bool {
	if l.w.err == nil { l.w.err = write.Refused{at, why} }
	return false
}

@(private)
put_root :: proc(l: ^Layout, node: tape.Node_Index) -> bool {
	if len(l.w.doc.nodes) == 0 { return true }
	pr := props_of(l, node) or_return
	before := l.out.cursor
	put_comments(l, node, .Comment, 0)
	wrote_comment := l.out.cursor != before
	directives := node == tape.ROOT && put_directives(l)
	n := l.w.nodes[node]
	if n.kind >= .Array && n.spelling & tape.CONTAINER_PARTIAL != 0 { return refuse(l, node, .Partial) }
	non_empty := (n.kind == .Object || n.kind == .Array) && container_non_empty(l, node, n)
	block := non_empty && l.pretty && !kept_flow(l, node)
	if block && wrote_comment && !directives { write.put_byte(l.out, '\n') }
	if directives || (block && (pr.tag != "" || pr.anchor != "")) {
		if !directives { put_str(l.out, "---") }
		put_node(l, node, .Key, 0) or_return
	} else {
		put_node(l, node, .Root, 0) or_return
	}
	if node == tape.ROOT && ends_explicitly(l) { put_str(l.out, "...\n" if l.pretty else "\n...") }
	return true
}

@(private)
container_non_empty :: #force_inline proc(l: ^Layout, node: tape.Node_Index, n: tape.Node) -> bool {
	return n.n > 1 if l.whole else tape.child_count(l.w.doc, node, n) > 0
}

@(private)
put_directives :: proc(l: ^Layout) -> bool {
	start := false
	for f in tape.facts_of(l.w.doc, tape.ROOT) {
		if f.kind != .Directive { continue }
		body := string(tape.span_bytes(l.w.doc, f.lo, f.n))
		if l.own {
			if len(body) > 0 && body[0] == '%' { put_str(l.out, body); write.put_byte(l.out, '\n') }
			start ||= len(body) > 0 && body[0] != '.'
			continue
		}
		if body == "..." { continue }
		if body == "---" { start = true; continue }
		if yaml_directive_valid(body) {
			put_str(l.out, body)
			write.put_byte(l.out, '\n')
			start = true
		} else {
			l.skipped += {.Directive}
		}
	}
	if start { put_str(l.out, "---") }
	return start
}

@(private)
ends_explicitly :: proc(l: ^Layout) -> bool {
	for f in tape.facts_of(l.w.doc, tape.ROOT) {
		if f.kind == .Directive {
			body := string(tape.span_bytes(l.w.doc, f.lo, f.n))
			if l.own {
				if len(body) > 0 && body[0] == '.' { return true }
			} else if body == "..." {
				return true
			}
		}
	}
	return false
}

@(private)
props_of :: #force_inline proc(l: ^Layout, node: tape.Node_Index) -> (pr: Properties, ok: bool) {
	if !l.tagged { return {}, true }
	return props_read(l, node)
}

@(private = "file")
bare_ts_11 :: #force_inline proc(l: ^Layout, node: tape.Node_Index, s: string) -> bool {
	if l.dialect != .Yaml_1_1 || bytes.index_byte(transmute([]u8)s, '\t') >= 0 { return false }
	st := kept_style(l, node)
	return st == .None || st == .Plain
}

@(private)
props_read :: proc(l: ^Layout, node: tape.Node_Index) -> (pr: Properties, ok: bool) {
	doc := l.w.doc
	dated := false
	if dk := tape.date_kind(doc, node); dk != .None {
		if l.w.nodes[node].kind == .String || l.w.nodes[node].kind == .Plain {
			s := write.text_of(&l.w, node) or_return
			if dt := timestamp_tag_kind(s, dk); dt != "" {
				if bare_ts_11(l, node, s) {
					pr.spelled, dated = true, true
				} else {
					pr.tag, pr.spelled, dated = dt, true, true
				}
			}
		}
		if !dated { l.skipped += {.Tag} }
	}
	for f in tape.facts_of(doc, node) {
		body := tape.span_bytes(doc, f.lo, f.n)
		#partial switch f.kind {
		case .Tag:
			if pr.tag != "" {
				if !l.own { l.skipped += {.Tag} }
				continue
			}
			if l.own {
				pr.tag = string(body)
				continue
			}
			if len(body) > 0 && (l.w.nodes[node].kind == .String || l.w.nodes[node].kind == .Plain) {
				s := write.text_of(&l.w, node) or_return
				if dt := timestamp_tag(s, string(body)); dt != "" {
					if bare_ts_11(l, node, s) {
						pr.spelled = true
					} else {
						pr.tag, pr.spelled = dt, true
					}
					continue
				}
			}
			if yaml_tag_valid(doc, body) { pr.tag = string(body) } else { l.skipped += {.Tag} }
		case .Tag_Number:
			num, fok := tape.fact_number(doc, f)
			if !fok {
				l.skipped += {.Tag_Number}
				continue
			}
			if dated && num.kind == .Int && i64(num.bits) == -1 {
				continue
			}
			if pr.tag != "" || (num.kind != .Uint && (num.kind != .Int || i64(num.bits) < 0)) {
				l.skipped += {.Tag_Number}
				continue
			}
			switch num.bits {
			case 0:
				if l.w.nodes[node].kind == .String || l.w.nodes[node].kind == .Plain {
					s := write.text_of(&l.w, node) or_return
					if _, _, dt_ok := spell.date_time_utc(s); dt_ok && timestamp_kind(s) == .Datetime {
						if bare_ts_11(l, node, s) {
							pr.spelled = true
						} else {
							pr.tag, pr.spelled = "!!timestamp", true
						}
						continue
					}
				}
			case 1004:
				if l.w.nodes[node].kind == .String || l.w.nodes[node].kind == .Plain {
					s := write.text_of(&l.w, node) or_return
					if timestamp_kind(s) == .Local_Date && spell.is_full_date(s) {
						if bare_ts_11(l, node, s) {
							pr.spelled = true
						} else {
							pr.tag, pr.spelled = "!!timestamp", true
						}
						continue
					}
				}
			case 1:
				if l.w.nodes[node].kind == .Number {
					if nv, nok := tape.node_number(doc, node); nok {
						if sec, nsec, eok := spell.epoch_to_sec_nsec(nv); eok {
							if n, fok2 := spell.put_rfc3339_utc_sec(l.epoch_ts[:], sec, nsec); fok2 {
								if l.dialect == .Yaml_1_1 {
									pr.spelled, pr.epoch_ts_len = true, u8(n)
								} else {
									pr.tag, pr.spelled, pr.epoch_ts_len = "!!timestamp", true, u8(n)
								}
								continue
							}
						}
					}
				}
			}
			l.skipped += {.Tag_Number}
		case .Anchor:
			name := string(body[1:]) if len(body) > 0 && body[0] == '&' else string(body)
			if pr.anchor == "" && (l.own || anchor_name_valid(name)) {
				pr.anchor = name
			} else if !l.own {
				l.skipped += {.Anchor}
			}
		case .Alias:
			name := string(body[1:]) if len(body) > 0 && body[0] == '*' else string(body)
			if pr.alias == "" && (l.own || anchor_name_valid(name)) {
				pr.alias = name
			} else if !l.own {
				l.skipped += {.Alias}
			}
		case .Directive:
			if node != tape.ROOT || l.opts.node != tape.ROOT {
				l.skipped += {.Directive}
			}
		}
	}
	return pr, true
}

@(private = "file")
yaml_directive_valid :: proc "contextless" (s: string) -> bool #no_bounds_check {
	if len(s) < 2 || s[0] != '%' || s[1] <= ' ' || s[1] == 0x7f { return false }
	high: u8 = 0
	for c in transmute([]u8)s {
		high |= c
		if (c < 0x20 && c != '\t') || c == 0x7f { return false }
	}
	return high < 0x80 || utf8.valid_string(s)
}

@(private = "file")
uri_char_step :: proc "contextless" (b: []u8, i: ^int) -> bool #no_bounds_check {
	c := b[i^]
	if c == '%' {
		if i^ + 2 >= len(b) || spell.HEX_NIBBLE[b[i^ + 1]] | spell.HEX_NIBBLE[b[i^ + 2]] >= 16 { return false }
		i^ += 3
		return true
	}
	if is_word(c) {
		i^ += 1
		return true
	}
	switch c {
	case '#', ';', '/', '?', ':', '@', '&', '=', '+', '$', ',', '_', '.', '!', '~', '*', '\'', '(', ')', '[', ']':
		i^ += 1
		return true
	}
	return false
}

@(private = "file")
tag_handle_declared :: proc "contextless" (doc: ^tape.Document, handle: string) -> bool {
	for f in tape.facts_of(doc, tape.ROOT) {
		if f.kind != .Directive { continue }
		body := string(tape.span_bytes(doc, f.lo, f.n))
		if len(body) < 4 || body[:4] != "%TAG" { continue }
		i := 4
		if i >= len(body) || (body[i] != ' ' && body[i] != '\t') { continue }
		for i < len(body) && (body[i] == ' ' || body[i] == '\t') { i += 1 }
		lo := i
		for i < len(body) && body[i] != ' ' && body[i] != '\t' { i += 1 }
		if body[lo:i] == handle { return true }
	}
	return false
}

@(private = "file")
yaml_tag_valid :: proc "contextless" (doc: ^tape.Document, b: []u8) -> bool #no_bounds_check {
	if len(b) == 0 || b[0] != '!' { return false }
	if len(b) >= 2 && b[1] == '<' {
		if len(b) < 4 || b[len(b) - 1] != '>' { return false }
		for i := 2; i < len(b) - 1; {
			if !uri_char_step(b, &i) { return false }
		}
		return true
	}
	bang := 0
	for i := 1; i < len(b); {
		if b[i] == '!' {
			if bang != 0 { return false }
			bang = i
			i += 1
		} else if is_flow_indicator(b[i]) || !uri_char_step(b, &i) {
			return false
		}
	}
	if bang != 0 {
		if bang + 1 >= len(b) { return false }
		for k in 1 ..< bang {
			if !is_word(b[k]) { return false }
		}
		if bang > 1 && !tag_handle_declared(doc, string(b[:bang + 1])) { return false }
	}
	return true
}

@(private = "file")
anchor_name_valid :: proc "contextless" (s: string) -> bool #no_bounds_check {
	if len(s) == 0 { return false }
	for i := 0; i < len(s); {
		c := s[i]
		if c < 0x80 {
			if c <= ' ' || c == 0x7f || is_flow_indicator(c) { return false }
			i += 1
		} else {
			r, w := utf8.decode_rune_in_string(s[i:])
			if (r == utf8.RUNE_ERROR && w <= 1) || r == 0x85 || r == 0x2028 || r == 0x2029 || r == 0xfeff { return false }
			i += w
		}
	}
	return true
}

@(private)
timestamp_tag_kind :: proc "contextless" (text: string, dk: tape.Date_Kind) -> string {
	#partial switch dk {
	case .Datetime:       return "!!timestamp" if timestamp_kind(text) == .Datetime else ""
	case .Local_Date:     return "!!timestamp" if timestamp_kind(text) == .Local_Date else ""
	case .Local_Datetime: return "!!timestamp" if timestamp_kind(text) == .Local_Datetime else ""
	}
	return ""
}

@(private)
timestamp_tag :: proc(text, name: string) -> string {
	switch name {
	case "datetime", "date-time", "offset-date-time":          return "!!timestamp" if timestamp_kind(text) == .Datetime else ""
	case "date-local", "local-date", "date":                   return "!!timestamp" if timestamp_kind(text) == .Local_Date else ""
	case "datetime-local", "local-date-time", "local-datetime": return "!!timestamp" if timestamp_kind(text) == .Local_Datetime else ""
	}
	return ""
}

@(private)
put_token :: proc(l: ^Layout, space: ^bool, text: string) {
	if space^ { write.put_byte(l.out, ' ') }
	put_str(l.out, text)
	space^ = true
}

@(private)
put_props :: proc(l: ^Layout, space: ^bool, pr: Properties) -> bool {
	if pr.tag != "" { put_token(l, space, pr.tag) }
	if pr.anchor != "" {
		put_token(l, space, "&")
		put_str(l.out, pr.anchor)
		if _, err := map_insert(&l.defined, pr.anchor, struct{}{}); err != nil { l.w.err = err; return false }
	}
	return true
}

@(private)
open_top :: #force_inline proc "contextless" (l: ^Layout) -> ^Put_Open #no_bounds_check {
	return &l.opens[l.open_n - 1]
}

@(private)
pop_open :: #force_inline proc "contextless" (l: ^Layout) -> Put_Open #no_bounds_check {
	l.open_n -= 1
	return l.opens[l.open_n]
}

@(private)
push_open_ptr :: #force_inline proc(l: ^Layout) -> (^Put_Open, bool) #no_bounds_check {
	if l.open_n == l.open_held {
		if err := hook.grow_stack(&l.opens, &l.open_held, OPEN_INLINE, l.w.allocator); err != nil {
			l.w.err = err
			return nil, false
		}
	}
	o := &l.opens[l.open_n]
	l.open_n += 1
	return o, true
}

@(private = "file")
yaml_children :: proc(l: ^Layout, node: tape.Node_Index) -> (c: tape.Children, ok: bool) {
	if l.w.nodes[node].kind >= .Array && l.w.nodes[node].spelling & tape.CONTAINER_PARTIAL != 0 {
		return {}, refuse(l, node, .Partial)
	}
	p: tape.Presence
	aerr: runtime.Allocator_Error
	c, p, aerr = tape.children(l.w.reader, node, l.w.allocator, .Group)
	if aerr != nil {
		l.w.err = aerr
		return {}, false
	}
	if p != .Found {
		tape.destroy_children(&c)
		if p == .Not_Loaded {
			return {}, refuse(l, node, .Partial)
		}
		return {}, false
	}
	return c, true
}

@(private)
open_container :: proc(l: ^Layout, node: tape.Node_Index, flow: bool, ind: int, compact, tail: bool) -> bool {
	o := push_open_ptr(l) or_return
	o^ = {node = node, ind = ind, flow = flow, first = true, compact = compact, tail = tail}
	if l.w.nodes[node].kind == .Object {
		if flow { write.put_byte(l.out, '{') }
		o.object = true
		m, mok := members_of(l, node)
		if !mok { o.object, o.elem_scalar = false, true; l.open_n -= 1; return false }
		o.members = m
	} else {
		if flow { write.put_byte(l.out, '[') }
		if !write.tree_tables(&l.w) && l.w.nodes[node].spelling & tape.CONTAINER_PARTIAL == 0 {
			o.elem_scalar = true
			o.elements = {container = node, next = node + 1}
		} else {
			elems, ok := yaml_children(l, node)
			if !ok { o.elem_scalar = true; l.open_n -= 1; return false }
			o.elements = elems
		}
	}
	return true
}

@(private)
next_element :: #force_inline proc(l: ^Layout, o: ^Put_Open) -> (tape.Node_Index, bool) {
	if o.elem_scalar {
		if o.elements.next >= o.node + tape.Node_Index(l.w.nodes[o.node].n) { return 0, false }
		elem := o.elements.next
		o.elements.next = tape.node_after(l.w.doc, elem)
		return elem, true
	}
	_, elem, p := tape.next_child(l.w.reader, &o.elements, .Group)
	return elem, p == .Found
}

@(private)
put_node :: proc(l: ^Layout, node: tape.Node_Index, ctx: Context, ind: int) -> bool {
	put_node_start(l, node, ctx, ind) or_return
	for l.open_n > 0 && l.w.err == nil {
		if open_top(l).flow { put_flow_next(l) or_return } else { put_block_next(l) or_return }
	}
	return l.w.err == nil
}

@(private)
put_node_start :: proc(l: ^Layout, node: tape.Node_Index, ctx: Context, ind: int) -> bool {
	pr := props_of(l, node) or_return
	space := ctx != .Root
	if pr.alias != "" {
		if !l.sort && (pr.alias in l.defined) {
			put_token(l, &space, "*")
			put_str(l.out, pr.alias)
			put_inline_comment(l, node)
			put_line_end(l)
			return true
		}
		if !l.own { l.skipped += {.Alias} }
	}
	n := l.w.nodes[node]
	k := n.kind
	#partial switch k {
	case .Object, .Array:
		if n.spelling & tape.CONTAINER_PARTIAL != 0 { return refuse(l, node, .Partial) }
		non_empty := l.pretty && container_non_empty(l, node, n)
		if non_empty && !kept_flow(l, node) { return put_block_open(l, node, pr, ctx, ind) }
		put_props(l, &space, pr) or_return
		if space { write.put_byte(l.out, ' ') }
		if l.pretty && l.commented && !non_empty && has_fact(l, node, .Comment_Foot) {
			put_empty_foot(l, node, k == .Object, ind)
			return true
		}
		return put_flow_open(l, node, true)
	case .Null:
		if (l.dialect == .Core || l.dialect == .Yaml_1_1) && ctx != .Root && l.own && pr.tag == "" && pr.anchor == "" && n.n == 0 && (n.spelling & tape.TEXT_STYLE) == 0 {
			put_inline_comment(l, node)
			put_line_end(l)
			return true
		}
	}
	put_props(l, &space, pr) or_return
	if space { write.put_byte(l.out, ' ') }
	if intrinsics.expect(l.tagged && pr.epoch_ts_len > 0, false) {
		put_str(l.out, string(l.epoch_ts[:pr.epoch_ts_len]))
	} else if put_leaf(l, node, k, false, false, ind, pr.tag != "" || pr.spelled) or_return {
		return true
	}
	if ctx == .Root { put_flow_inline(l, node) }
	put_inline_comment(l, node)
	put_line_end(l)
	return true
}

@(private)
put_line_end :: #force_inline proc(l: ^Layout) {
	if l.pretty { write.put_byte(l.out, '\n') }
}

@(private)
put_block_open :: proc(l: ^Layout, node: tape.Node_Index, pr: Properties, ctx: Context, ind: int) -> bool {
	space := ctx != .Root
	compact := ctx == .Dash && pr.tag == "" && pr.anchor == "" && !has_fact(l, node, .Comment_Inline) && !first_headed(l, node)
	if compact {
		write.put_byte(l.out, ' ')
	} else {
		put_props(l, &space, pr) or_return
		put_inline_comment(l, node)
		if ctx != .Root { write.put_byte(l.out, '\n') }
	}
	return open_container(l, node, false, ind, compact, false)
}

@(private = "file", cold)
skip_foreign_key_facts :: #force_no_inline proc(l: ^Layout, key: tape.Node_Index) {
	if key == tape.NO_NODE { return }
	for f in tape.facts_of(l.w.doc, key) {
		if f.kind != .Style { l.skipped += {f.kind} }
	}
}

@(private)
put_block_next :: proc(l: ^Layout) -> bool {
	o := open_top(l)
	ind := o.ind
	if o.object {
		m, more := members_next(l, o)
		if !more { return put_block_close(l) }
		if !(o.first && o.compact) { put_comments(l, m.value, .Comment, ind); put_run(l.out, ind, ' ') }
		o.first = false
		if intrinsics.expect(l.foreign_key_facts, false) { skip_foreign_key_facts(l, m.key) }
		if put_key(l, m.key, false) or_return { write.put_byte(l.out, '\n'); put_run(l.out, ind, ' ') }
		write.put_byte(l.out, ':')
		return put_node_start(l, m.value, .Key, ind + l.step)
	}
	element, more := next_element(l, o)
	if !more { return put_block_close(l) }
	if !(o.first && o.compact) { put_comments(l, element, .Comment, ind); put_run(l.out, ind, ' ') }
	o.first = false
	write.put_byte(l.out, '-')
	return put_node_start(l, element, .Dash, ind + 2)
}

@(private)
put_block_close :: proc(l: ^Layout) -> bool {
	o := pop_open(l)
	put_comments(l, o.node, .Comment_Foot, o.ind)
	close_open(&o)
	return true
}

@(private)
first_headed :: proc(l: ^Layout, node: tape.Node_Index) -> bool {
	if !l.commented { return false }
	if l.w.nodes[node].kind == .Object {
		c, ok := yaml_children(l, node)
		if !ok { return false }
		defer tape.destroy_children(&c)
		_, first, p := tape.next_child(l.w.reader, &c, .Group)
		return p == .Found && has_fact(l, first, .Comment)
	}
	return node + 1 < tape.Node_Index(len(l.w.doc.nodes)) && has_fact(l, node + 1, .Comment)
}

@(private)
has_fact :: proc(l: ^Layout, node: tape.Node_Index, kind: tape.Fact_Kind) -> bool {
	if !l.commented { return false }
	for f in tape.facts_of(l.w.doc, node) { if f.kind == kind { return true } }
	return false
}

@(private)
put_empty_foot :: proc(l: ^Layout, node: tape.Node_Index, object: bool, ind: int) {
	put_str(l.out, "{\n" if object else "[\n")
	put_comments(l, node, .Comment_Foot, ind)
	put_run(l.out, ind, ' ')
	write.put_byte(l.out, '}' if object else ']')
	put_inline_comment(l, node)
	put_line_end(l)
}

@(private)
put_flow_open :: proc(l: ^Layout, node: tape.Node_Index, tail: bool) -> bool {
	if l.w.nodes[node].spelling & tape.CONTAINER_PARTIAL != 0 { return refuse(l, node, .Partial) }
	return open_container(l, node, true, 0, false, tail)
}

@(private)
put_flow_next :: proc(l: ^Layout) -> bool {
	o := open_top(l)
	if o.object {
		m, more := members_next(l, o)
		if !more {
			put_flow_comments(l, o.node, .Comment_Foot)
			write.put_byte(l.out, '}')
			return put_flow_close(l)
		}
		if !o.first { put_str(l.out, ", ") }
		o.first = false
		put_flow_comments(l, m.value, .Comment)
		if intrinsics.expect(l.foreign_key_facts, false) { skip_foreign_key_facts(l, m.key) }
		explicit := put_key(l, m.key, true) or_return
		put_str(l.out, " : " if explicit else ": ")
		return put_flow_start(l, m.value)
	}
	element, more := next_element(l, o)
	if !more {
		put_flow_comments(l, o.node, .Comment_Foot)
		write.put_byte(l.out, ']')
		return put_flow_close(l)
	}
	if !o.first { put_str(l.out, ", ") }
	o.first = false
	put_flow_comments(l, element, .Comment)
	return put_flow_start(l, element)
}

@(private)
put_flow_close :: proc(l: ^Layout) -> bool {
	o := pop_open(l)
	if !o.tail { put_flow_inline(l, o.node) } else { put_inline_comment(l, o.node); put_line_end(l) }
	close_open(&o)
	return true
}

@(private)
put_flow_start :: proc(l: ^Layout, node: tape.Node_Index) -> bool {
	pr := props_of(l, node) or_return
	if pr.alias != "" {
		if !l.sort && (pr.alias in l.defined) {
			write.put_byte(l.out, '*')
			put_str(l.out, pr.alias)
			return true
		}
		if !l.own { l.skipped += {.Alias} }
	}
	space := false
	put_props(l, &space, pr) or_return
	if space { write.put_byte(l.out, ' ') }
	k := l.w.nodes[node].kind
	if k == .Object || k == .Array { return put_flow_open(l, node, false) }
	if intrinsics.expect(l.tagged && pr.epoch_ts_len > 0, false) {
		put_str(l.out, string(l.epoch_ts[:pr.epoch_ts_len]))
	} else {
		put_leaf(l, node, k, true, false, 0, pr.tag != "" || pr.spelled) or_return
	}
	put_flow_inline(l, node)
	return true
}

@(private)
members_of :: proc(l: ^Layout, node: tape.Node_Index) -> (m: Members, ok: bool) {
	if !l.sort {
		if !write.tree_tables(&l.w) && l.w.nodes[node].spelling & tape.CONTAINER_PARTIAL == 0 {
			return Members{direct = true, Direct = {c = {container = node, next = node + 1}, scalar = true}}, true
		}
		c := yaml_children(l, node) or_return
		return Members{direct = true, Direct = {c = c}}, true
	}
	c := yaml_children(l, node) or_return
	defer tape.destroy_children(&c)
	if intrinsics.expect(c.keys_n != 0, false) {
		return members_of_tabular(l, node, &c)
	}
	lo := len(l.members)
	for {
		key, val, p := tape.next_child(l.w.reader, &c, .Group)
		if p != .Found { break }
		if key == tape.NO_NODE || l.w.nodes[key].kind > .Plain {
			release_members(l, lo)
			return {}, refuse(l, node if key == tape.NO_NODE else key, .No_Spelling)
		}
		raw_name, tok := write.text_of(&l.w, key)
		if !tok { release_members(l, lo); return {}, false }
		name, err := strings.clone(raw_name, l.members.allocator)
		if err != nil { l.w.err = err; release_members(l, lo); return {}, false }
		if _, aerr := append(&l.members, Member{key, val, name}); aerr != nil {
			delete(name, l.members.allocator); l.w.err = aerr; release_members(l, lo); return {}, false
		}
	}
	hi := len(l.members)
	slice.stable_sort_by(l.members[lo:hi], proc(a, b: Member) -> bool { return a.name < b.name })
	return Members{direct = false, Sorted = {lo = lo, hi = hi, at = lo}}, true
}

@(private, cold)
members_of_tabular :: #force_no_inline proc(l: ^Layout, node: tape.Node_Index, c: ^tape.Children) -> (m: Members, ok: bool) {
	lo := len(l.members)
	for {
		key, val, p := tape.next_child(l.w.reader, c, .Group)
		if p != .Found { break }
		raw_name: string
		tok: bool
		if key == tape.NO_NODE {
			raw_name, tok = write.text_of_token(&l.w, tape.cell_key(l.w.reader, c^))
		} else {
			if l.w.nodes[key].kind > .Plain {
				release_members(l, lo)
				return {}, refuse(l, key, .No_Spelling)
			}
			raw_name, tok = write.text_of(&l.w, key)
		}
		if !tok { release_members(l, lo); return {}, false }
		name, err := strings.clone(raw_name, l.members.allocator)
		if err != nil { l.w.err = err; release_members(l, lo); return {}, false }
		if _, aerr := append(&l.members, Member{key, val, name}); aerr != nil {
			delete(name, l.members.allocator); l.w.err = aerr; release_members(l, lo); return {}, false
		}
	}
	hi := len(l.members)
	slice.stable_sort_by(l.members[lo:hi], proc(a, b: Member) -> bool { return a.name < b.name })
	return Members{direct = false, Sorted = {lo = lo, hi = hi, at = lo}}, true
}

@(private)
members_next :: proc(l: ^Layout, o: ^Put_Open) -> (Member, bool) {
	mem := &o.members
	if mem.direct {
		if mem.Direct.scalar {
			k := mem.Direct.c.next
			if k >= o.node + tape.Node_Index(l.w.nodes[o.node].n) { return {}, false }
			val := tape.node_after(l.w.doc, k)
			mem.Direct.c.next = tape.node_after(l.w.doc, val)
			return {key = k, value = val}, true
		}
		key, val, p := tape.next_child(l.w.reader, &mem.Direct.c, .Group)
		if p != .Found { return {}, false }
		if key == tape.NO_NODE {
			if mem.Direct.c.keys_n == 0 { _ = refuse(l, val, .No_Spelling); return {}, false }
			l.cell_key = tape.cell_key(l.w.reader, mem.Direct.c)
			l.cell_at = val
			l.cell_named = false
			return {key = tape.NO_NODE, value = val}, true
		}
		return {key = key, value = val}, true
	}
	if mem.Sorted.at >= mem.Sorted.hi { release_members(l, mem.Sorted.lo); return {}, false }
	item := l.members[mem.Sorted.at]
	mem.Sorted.at += 1
	if intrinsics.expect(item.key == tape.NO_NODE, false) {
		l.cell_name = item.name
		l.cell_at = item.value
		l.cell_named = true
	}
	return item, true
}

@(private)
comment_valid :: proc "contextless" (body: []u8) -> bool #no_bounds_check {
	high: u8 = 0
	for c in body {
		high |= c
		if c < 0x20 && c != '\t' && c != '\n' && c != '\r' || c == 0x7f { return false }
	}
	return high < 0x80 || utf8.valid_string(string(body))
}

@(private)
put_comments :: proc(l: ^Layout, node: tape.Node_Index, kind: tape.Fact_Kind, ind: int) {
	if !l.commented { return }
	for f in tape.facts_of(l.w.doc, node) {
		if f.kind != kind { continue }
		body, _ := write.comment_body(l.w.doc, f)
		if !comment_valid(body) { l.skipped += {kind}; continue }
		rest := string(body)
		if len(rest) == 0 { put_run(l.out, ind, ' '); put_str(l.out, "#\n"); continue }
		for line in strings.split_lines_iterator(&rest) {
			put_run(l.out, ind, ' '); write.put_byte(l.out, '#'); put_str(l.out, line); write.put_byte(l.out, '\n')
		}
	}
}

@(private)
put_inline_comment :: proc(l: ^Layout, node: tape.Node_Index) -> bool {
	return l.commented && l.pretty && emit_inline_comments(l, node)
}

@(private)
emit_inline_comments :: proc(l: ^Layout, node: tape.Node_Index) -> bool {
	wrote := false
	for f in tape.facts_of(l.w.doc, node) {
		if f.kind != .Comment_Inline { continue }
		body, _ := write.comment_body(l.w.doc, f)
		if !comment_valid(body) { l.skipped += {.Comment_Inline}; continue }
		put_str(l.out, " #" if !wrote else " ")
		for c in body { write.put_byte(l.out, ' ' if c == '\n' || c == '\r' else c) }
		wrote = true
	}
	return wrote
}

@(private)
put_flow_comments :: proc(l: ^Layout, node: tape.Node_Index, kind: tape.Fact_Kind) {
	if !l.commented || l.pretty || !has_fact(l, node, kind) { return }
	if l.out.cursor > 0 && l.out.buf[l.out.cursor - 1] == ' ' { l.out.cursor -= 1 }
	if l.out.cursor > 0 && l.out.buf[l.out.cursor - 1] != '\n' { write.put_byte(l.out, '\n') }
	put_comments(l, node, kind, 0)
}

@(private)
put_flow_inline :: proc(l: ^Layout, node: tape.Node_Index) {
	if l.commented && !l.pretty && emit_inline_comments(l, node) { write.put_byte(l.out, '\n') }
}
