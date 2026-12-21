package yaml

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// YAML 1.2 writer: writes any `tape.Document` as block YAML (when indented) or compact flow YAML.

Write_Options :: write.Options
Write_Error :: write.Error
Refused :: write.Refused

@(private = "file")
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
	return write.check_options(spec, u8(max(Spec)), opts, {.Indent, .Sort_Keys, .Ascii, .Yaml_Format, .Node})
}

@(private)
Member :: struct { key, value: tape.Node_Index, name: string, owned: bool }

@(private)
Properties :: struct { tag, anchor, alias: string, spelled: bool, epoch_ts_len: u8 }

@(private = "file")
Context :: enum u8 { Root, Key, Dash }

@(private)
Members :: struct {
	using _: struct #raw_union {
		Direct: struct { c: tape.Children, scalar: bool },
		Sorted: struct { lo, hi, at: int },
	},
	direct: bool,
}

@(private)
Put_Open :: struct {
	using _: struct #raw_union {
		members:  Members,
		elements: tape.Children,
	},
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

	ok := put_root(&l, opts.node)
	l.w.fact = len(l.w.facts)
	dropped := write.tree_end(&l.w) + l.skipped
	if l.w.err == nil { l.w.err = out.err }
	if !ok && l.w.err == nil { l.w.err = write.Refused{opts.node, .Malformed} }
	if l.w.err != nil { return {}, l.w.err }
	return dropped, nil
}

@(private = "file")
close_open :: #force_inline proc(o: ^Put_Open) {
	if o.object && o.members.direct && !o.members.Direct.scalar { tape.destroy_children(&o.members.Direct.c) } else if !o.object && !o.elem_scalar { tape.destroy_children(&o.elements) }
}

@(private)
refuse :: proc(l: ^Layout, at: tape.Node_Index, why := write.Refusal.No_Spelling) -> bool {
	if l.w.err == nil { l.w.err = write.Refused{at, why} }
	return false
}

@(private = "file")
put_root :: proc(l: ^Layout, node: tape.Node_Index) -> bool {
	pr := props_of(l, node) or_return
	before := l.out.cursor
	put_comments(l, node, .Comment, 0)
	wrote_comment := l.out.cursor != before
	directives, explicit := false, false
	if node == tape.ROOT { directives, explicit = put_directives(l) }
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
		// A root block container has no header line to hold `.Comment_Inline` (e.g. JSONC `{"a":1} // foot`);
		// emit it as a standalone trailing comment line so it never comments out the first key.
		if block && has_fact(l, node, .Comment_Inline) {
			put_comments(l, node, .Comment_Inline, 0)
		}
	}
	if explicit { put_str(l.out, "...\n" if l.pretty else "\n...") }
	return true
}

@(private = "file")
container_non_empty :: #force_inline proc(l: ^Layout, node: tape.Node_Index, n: tape.Node) -> bool {
	return n.n > 1 if l.whole else tape.child_count(l.w.doc, node, n) > 0
}

@(private = "file")
open_top :: #force_inline proc "contextless" (l: ^Layout) -> ^Put_Open #no_bounds_check {
	return &l.opens[l.open_n - 1]
}

@(private = "file")
pop_open :: #force_inline proc "contextless" (l: ^Layout) -> Put_Open #no_bounds_check {
	l.open_n -= 1
	return l.opens[l.open_n]
}

@(private = "file")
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

@(private)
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

@(private = "file")
open_container :: proc(l: ^Layout, node: tape.Node_Index, flow: bool, ind: int, compact, tail: bool) -> bool {
	o := push_open_ptr(l) or_return
	o^ = {node = node, ind = ind, flow = flow, first = true, compact = compact, tail = tail}
	if l.w.nodes[node].kind == .Object {
		if flow { write.put_byte(l.out, '{') }
		o.object = true
		m: Members
		mok: bool
		if !l.sort {
			if !write.tree_tables(&l.w) && l.w.nodes[node].spelling & tape.CONTAINER_PARTIAL == 0 {
				m, mok = Members{direct = true, Direct = {c = {container = node, next = node + 1}, scalar = true}}, true
			} else {
				c: tape.Children
				c, mok = yaml_children(l, node)
				m = Members{direct = true, Direct = {c = c}}
			}
		} else {
			m, mok = members_of(l, node)
		}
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

@(private = "file")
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

@(private = "file")
put_node :: proc(l: ^Layout, node: tape.Node_Index, ctx: Context, ind: int) -> bool {
	put_node_start(l, node, ctx, ind) or_return
	for l.open_n > 0 && l.w.err == nil {
		if open_top(l).flow { put_flow_next(l) or_return } else { put_block_next(l) or_return }
	}
	return l.w.err == nil
}

@(private = "file", cold)
put_alias :: #force_no_inline proc(l: ^Layout, node: tape.Node_Index, pr: Properties, space: ^bool, flow: bool) -> bool {
	if !l.sort && (pr.alias in l.defined) {
		if flow { write.put_byte(l.out, '*') } else { put_token(l, space, "*") }
		put_str(l.out, pr.alias)
		if !flow {
			put_inline_comment(l, node)
			put_line_end(l)
		}
		return true
	}
	l.skipped += {.Alias}
	return false
}

@(private = "file")
put_node_start :: #force_no_inline proc(l: ^Layout, node: tape.Node_Index, ctx: Context, ind: int) -> bool {
	pr := props_of(l, node) or_return
	space := ctx != .Root
	if pr.alias != "" && put_alias(l, node, pr, &space, false) { return true }
	n := l.w.nodes[node]
	k := n.kind
	#partial switch k {
	case .Object, .Array:
		if n.spelling & tape.CONTAINER_PARTIAL != 0 { return refuse(l, node, .Partial) }
		non_empty := l.pretty && container_non_empty(l, node, n)
		if non_empty && !kept_flow(l, node) {
			can_compact := ctx == .Dash && pr.tag == "" && pr.anchor == "" && !has_fact(l, node, .Comment_Inline)
			if intrinsics.expect(can_compact && l.sort && l.commented && k == .Object, false) {
				return put_block_open_sorted_dash(l, node, pr, ind)
			}
			compact := can_compact && !first_headed(l, node)
			if compact {
				write.put_byte(l.out, ' ')
			} else {
				put_props(l, &space, pr) or_return
				if ctx != .Root {
					put_inline_comment(l, node)
					write.put_byte(l.out, '\n')
				}
			}
			return open_container(l, node, false, ind, compact, false)
		}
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
	} else if put_leaf(l, node, k, false, ind, pr.tag != "" || pr.spelled) or_return {
		return true
	}
	if ctx == .Root && !l.pretty {
		put_flow_inline(l, node)
	} else {
		put_inline_comment(l, node)
	}
	put_line_end(l)
	return true
}

@(private)
put_line_end :: #force_inline proc(l: ^Layout) {
	if l.pretty { write.put_byte(l.out, '\n') }
}

@(private = "file", cold)
put_block_open_sorted_dash :: #force_no_inline proc(l: ^Layout, node: tape.Node_Index, pr: Properties, ind: int) -> bool {
	space := true
	m := members_of(l, node) or_return
	compact := m.direct || m.Sorted.at >= m.Sorted.hi || !has_fact(l, l.members[m.Sorted.at].value, .Comment)
	if compact {
		write.put_byte(l.out, ' ')
	} else {
		put_props(l, &space, pr) or_return
		put_inline_comment(l, node)
		write.put_byte(l.out, '\n')
	}
	o, ok := push_open_ptr(l)
	if !ok { release_members(l, m.Sorted.lo); return false }
	o^ = {node = node, ind = ind, flow = false, first = true, compact = compact, tail = false, object = true, members = m}
	return true
}

@(private = "file")
put_block_next :: proc(l: ^Layout) -> bool {
	o := open_top(l)
	ind := o.ind
	if o.object {
		m, more := members_next(l, o)
		if !more { return put_block_close(l) }
		if !(o.first && o.compact) { put_comments(l, m.value, .Comment, ind); put_spaces(l.out, ind) }
		o.first = false
		if intrinsics.expect(l.foreign_key_facts, false) { skip_foreign_key_facts(l, m.key) }
		if put_key(l, m.key, m.value, false) or_return { write.put_byte(l.out, '\n'); put_spaces(l.out, ind) }
		write.put_byte(l.out, ':')
		return put_node_start(l, m.value, .Key, ind + l.step)
	}
	element, more := next_element(l, o)
	if !more { return put_block_close(l) }
	if !(o.first && o.compact) { put_comments(l, element, .Comment, ind); put_spaces(l.out, ind) }
	o.first = false
	write.put_byte(l.out, '-')
	return put_node_start(l, element, .Dash, ind + 2)
}

@(private = "file")
put_block_close :: proc(l: ^Layout) -> bool {
	o := pop_open(l)
	put_comments(l, o.node, .Comment_Foot, o.ind)
	close_open(&o)
	return true
}

@(private = "file")
put_flow_open :: proc(l: ^Layout, node: tape.Node_Index, tail: bool) -> bool {
	return open_container(l, node, true, 0, false, tail)
}

@(private = "file")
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
		explicit := put_key(l, m.key, m.value, true) or_return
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

@(private = "file")
put_flow_close :: proc(l: ^Layout) -> bool {
	o := pop_open(l)
	if !o.tail || !l.pretty { put_flow_inline(l, o.node) } else { put_inline_comment(l, o.node); put_line_end(l) }
	close_open(&o)
	return true
}

@(private = "file")
put_flow_start :: proc(l: ^Layout, node: tape.Node_Index) -> bool {
	pr := props_of(l, node) or_return
	space := false
	if pr.alias != "" && put_alias(l, node, pr, &space, true) { return true }
	put_props(l, &space, pr) or_return
	if space { write.put_byte(l.out, ' ') }
	k := l.w.nodes[node].kind
	if k == .Object || k == .Array { return put_flow_open(l, node, false) }
	if intrinsics.expect(l.tagged && pr.epoch_ts_len > 0, false) {
		put_str(l.out, string(l.epoch_ts[:pr.epoch_ts_len]))
	} else {
		put_leaf(l, node, k, true, 0, pr.tag != "" || pr.spelled) or_return
	}
	put_flow_inline(l, node)
	return true
}
