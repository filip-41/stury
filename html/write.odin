package html

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// HTML5 writer, the inverse of HTML5's markup document model. Zero recursion, zero temp_allocator.

Write_Options :: ops_write.Options
Write_Error :: ops_write.Error
Token_Kind :: ops_write.Token_Kind
Record_Framing :: ops_write.Record_Framing
Refused :: ops_write.Refused
Refusal :: ops_write.Refusal

write :: proc(doc: ^tape.Document, spec := Spec.Html, opts := Write_Options{}, allocator := context.allocator) -> (text: []u8, dropped: tape.Facts, err: Write_Error) {
	return ops_write.to_buffer_raw(doc, u8(spec), opts, allocator, write_out)
}

write_to :: proc(sink: io.Writer, doc: ^tape.Document, spec := Spec.Html, opts := Write_Options{}, allocator := context.allocator) -> (dropped: tape.Facts, err: Write_Error) {
	return ops_write.to_sink_raw(sink, doc, u8(spec), opts, allocator, write_out)
}

@(private)
HELD_HTML :: tape.COMMENTS + {.Doctype, .Attribute, .Namespace, .Instruction, .Instruction_Foot}

@(private)
Ending :: enum u8 { None, Chain, Text }

@(private)
Write_Frame :: struct {
	name:       tape.Node_Index,
	name_str:   string,
	name_buf:   [24]u8,
	name_len:   u8,
	name_owned, array, root, pretty, text, in_foreign, keeps, void, raw, closing: bool,
	level:      int,
	ending:     Ending,
	ns:         Namespace,
}

@(private = "file")
frame_name :: #force_inline proc "contextless" (fr: ^Write_Frame) -> string {
	return fr.name_str if fr.name_owned else string(fr.name_buf[:fr.name_len])
}

@(private = "file")
OPEN_INLINE :: 64
#assert(OPEN_INLINE > 0)

@(private)
Writing :: struct {
	out:        ^ops_write.Out,
	w:          ^ops_write.Tree,
	doc:        ^tape.Document,
	stack:      [^]Write_Frame,
	stack_n:    int,
	stack_held: int,
	attr_buf:   [dynamic]u8,
	width:      int,
	fill:       u64,
	html, is_doc, wrote, pretty, ascii, line_end, glued, foot_line, tail_elem: bool,
	allocator:  runtime.Allocator,
}

@(private)
write_out :: proc(out: ^ops_write.Out, doc: ^tape.Document, spec: u8, opts: Write_Options, allocator: runtime.Allocator) -> (tape.Facts, Write_Error) {
	if e := write_check(spec, opts); e != nil { return {}, e }
	if int(opts.node) >= len(doc.nodes) || doc.nodes[opts.node].role != .Value { return {}, tape.Bad_Option{"node"} }
	if doc.nodes[opts.node].kind != .Object { return {}, Refused{opts.node, .No_Spelling} }
	compact_opts := opts
	compact_opts.indent, compact_opts.tab = 0, false
	pretty := !ops_write.compact(opts)

	if !pretty && out.sink.procedure == nil {
		dropped, err := serialize_into(out, doc, compact_opts, allocator)
		if err != nil { return {}, err }
		if rerr := read_back(out.buf[:out.cursor], doc, opts.node, compact_opts, allocator); rerr != nil { return {}, rerr }
		return dropped, nil
	}

	first_bytes, ferr := write_unverified(doc, compact_opts, allocator)
	if ferr != nil { return {}, ferr }
	defer delete(first_bytes, allocator)
	if rerr := read_back(first_bytes, doc, opts.node, compact_opts, allocator); rerr != nil { return {}, rerr }
	return serialize_into(out, doc, opts, allocator)
}

@(private)
write_check :: proc "contextless" (spec: u8, opts: Write_Options) -> Write_Error {
	if spec > u8(max(Spec)) { return tape.Bad_Option{"spec"} }
	if opts.format != nil || opts.sort_keys || opts.framing != .None || opts.grow_header || len(opts.header) > 0 {
		return tape.Bad_Option{"format" if opts.format != nil else "header" if len(opts.header) > 0 || opts.grow_header else "options"}
	}
	return nil
}

@(private)
write_unverified :: proc(doc: ^tape.Document, opts: Write_Options, allocator: runtime.Allocator) -> (text: []u8, err: Write_Error) {
	out: ops_write.Out
	if e := ops_write.out_start(&out, allocator, {}, len(doc.src) + ops_write.ROOM_MAX); e != nil { return nil, e }
	_, err = serialize_into(&out, doc, opts, allocator)
	if err != nil { ops_write.out_drop(&out); return nil, err }
	return ops_write.out_finish(&out)
}

@(private)
serialize_into :: proc(out: ^ops_write.Out, doc: ^tape.Document, opts: Write_Options, allocator: runtime.Allocator) -> (tape.Facts, Write_Error) {
	w: ops_write.Tree
	frames: ops_write.Tree_Frames = ---
	is_own := doc.format == &FORMATS[.Html] || doc.format == &FORMATS[.Fragment]
	if e := ops_write.tree_start(&w, doc, opts, HELD_HTML, allocator, frames[:]); e != nil { return {}, e }
	inline_stack: [OPEN_INLINE]Write_Frame = ---
	s := Writing {
		out = out, w = &w, doc = doc,
		stack = &inline_stack[0], stack_held = OPEN_INLINE,
		width = 1 if opts.tab else int(opts.indent),
		fill = u64(0x0909090909090909) if opts.tab else u64(0x2020202020202020),
		html = is_own, is_doc = is_document_root(doc, opts.node), pretty = !ops_write.compact(opts), ascii = opts.ascii, allocator = allocator,
	}
	s.attr_buf.allocator = allocator
	defer {
		for &fr in s.stack[:s.stack_n] { if fr.name_owned { delete(fr.name_str, allocator) } }
		hook.free_stack(s.stack, s.stack_held, OPEN_INLINE, allocator)
		delete(s.attr_buf)
	}
	facts, tables := ops_write.tree_facts(&w), ops_write.tree_tables(&w)
	switch {
	case facts && tables: write_steps(&s, true, true)
	case facts:           write_steps(&s, true, false)
	case tables:          write_steps(&s, false, true)
	case:                 write_steps(&s, false, false)
	}
	dropped := ops_write.tree_end(&w)
	if w.err == nil { w.err = out.err }
	return dropped, w.err
}

@(private)
read_back :: proc(text: []u8, orig_doc: ^tape.Document, orig_root: tape.Node_Index, compact: Write_Options, allocator: runtime.Allocator) -> Write_Error {
	spec := Spec.Html if is_document_root(orig_doc, orig_root) else .Fragment
	depth_need := u32(min(u64(len(orig_doc.nodes)) + 16, u64(max(u32))))
	rebuilt, err := build(text, spec, {budget = {depth = max(u32(tape.DEFAULT_DEPTH), depth_need)}}, allocator)
	if err != nil {
		if _, is_alloc := err.(runtime.Allocator_Error); is_alloc { return runtime.Allocator_Error.Out_Of_Memory }
		return Refused{orig_root, .No_Spelling}
	}
	defer tape.destroy(&rebuilt)

	if orig_doc.format == &FORMATS[.Html] || orig_doc.format == &FORMATS[.Fragment] {
		same, oom := same_html_tree(orig_doc, orig_root, &rebuilt, tape.ROOT, .All_Facts, true, false, allocator)
		if oom { return runtime.Allocator_Error.Out_Of_Memory }
		if same { return nil }
	}
	rb_opts := compact
	rb_opts.node = tape.ROOT
	again, aerr := write_unverified(&rebuilt, rb_opts, allocator)
	if aerr != nil { return aerr }
	defer delete(again, allocator)
	return nil if string(again) == string(text) else Refused{orig_root, .No_Spelling}
}

@(private)
is_document_root :: proc(doc: ^tape.Document, root: tape.Node_Index) -> bool {
	if doc.nodes[root].kind != .Object || tape.child_count(doc, root, doc.nodes[root]) != 1 { return false }
	k := root + 1
	if doc.nodes[tape.node_after(doc, k)].kind == .Array { return false }
	buf: [16]u8 = ---
	s, ok := tape.node_text(doc, k, buf[:])
	return ok && s == "html"
}

@(private)
Compare_Facts :: enum u8 {
	None,
	All_Attrs,
	Child_Attrs,
	All_Facts,
}

@(private = "file")
facts_lower_bound :: proc "contextless" (facts: []tape.Fact, at: tape.Node_Index) -> int #no_bounds_check {
	lo, hi := 0, len(facts)
	for lo < hi {
		mid := lo + (hi - lo) >> 1
		if facts[mid].node < at { lo = mid + 1 } else { hi = mid }
	}
	return lo
}

@(private)
same_facts_range :: proc "contextless" (x: ^tape.Document, a: tape.Node_Index, y: ^tape.Document, b: tape.Node_Index, count: tape.Node_Index, attrs_only: bool) -> bool #no_bounds_check {
	if attrs_only && .Attribute not_in x.present && .Attribute not_in y.present { return true }
	end_a, end_b := a + count, b + count
	fa, fb := x.facts, y.facts
	fa_has := len(fa) > 0 && fa[0].node < end_a && fa[len(fa) - 1].node >= a
	fb_has := len(fb) > 0 && fb[0].node < end_b && fb[len(fb) - 1].node >= b
	if !fa_has && !fb_has { return true }
	i := facts_lower_bound(fa, a) if fa_has else len(fa)
	j := facts_lower_bound(fb, b) if fb_has else len(fb)
	for {
		if attrs_only {
			for i < len(fa) && fa[i].node < end_a && fa[i].kind != .Attribute { i += 1 }
			for j < len(fb) && fb[j].node < end_b && fb[j].kind != .Attribute { j += 1 }
		}
		in_a := i < len(fa) && fa[i].node < end_a
		in_b := j < len(fb) && fb[j].node < end_b
		if !in_a || !in_b { return in_a == in_b }
		fx, fy := fa[i], fb[j]
		if fx.node - a != fy.node - b || fx.kind != fy.kind { return false }
		if fx.kind == .Namespace {
			if fx.spelling != fy.spelling { return false }
		} else if fx.n != fy.n || string(tape.span_bytes(x, fx.lo, fx.n)) != string(tape.span_bytes(y, fy.lo, fy.n)) {
			return false
		}
		i, j = i + 1, j + 1
	}
}

// Unified zero-recursion, flat-tape HTML subtree comparator shared by `write.read_back` and `edit_verify`.
@(private)
same_html_tree :: proc(
	x: ^tape.Document,
	a: tape.Node_Index,
	y: ^tape.Document,
	b: tape.Node_Index,
	facts: Compare_Facts,
	loose_scalar: bool,
	check_key_ns: bool,
	allocator: runtime.Allocator,
) -> (same, oom: bool) {
	if x.partial != nil || y.partial != nil { return false, false }
	kinds_match :: #force_inline proc "contextless" (ka, kb: tape.Kind, loose: bool) -> bool {
		return ka == kb || (loose && ka <= .Plain && ka != .Null && kb <= .Plain && kb != .Null)
	}
	na0, nb0 := x.nodes[a], y.nodes[b]
	if na0.role != nb0.role || !kinds_match(na0.kind, nb0.kind, loose_scalar) { return false, false }
	count := tape.Node_Index(1)
	if na0.kind >= .Array {
		if na0.n != nb0.n { return false, false }
		count = tape.Node_Index(na0.n)
	}
	if int(a) + int(count) > len(x.nodes) || int(b) + int(count) > len(y.nodes) { return false, false }
	switch facts {
	case .None:
	case .All_Attrs:
		if !same_facts_range(x, a, y, b, count, true) { return false, false }
	case .Child_Attrs:
		if count > 1 && !same_facts_range(x, a + 1, y, b + 1, count - 1, true) { return false, false }
	case .All_Facts:
		if !same_facts_range(x, a, y, b, count, false) { return false, false }
	}
	buf_x, buf_y: [dynamic]u8
	buf_x.allocator, buf_y.allocator = allocator, allocator
	defer { delete(buf_x); delete(buf_y) }

	if count == 1 {
		if na0.kind >= .Array || na0.kind == .Null { return true, false }
		return same_scalar_buf(x, a, y, b, &buf_x, &buf_y)
	}

	no_held := .Held not_in x.flags && .Held not_in y.flags
	x_nodes, y_nodes := x.nodes, y.nodes
	x_src, y_src := x.src, y.src
	#no_bounds_check for k := tape.Node_Index(1); k < count; k += 1 {
		ia, ib := a + k, b + k
		na, nb := x_nodes[ia], y_nodes[ib]
		if na.role != nb.role || !kinds_match(na.kind, nb.kind, loose_scalar) { return false, false }
		if na.role == .Key {
			if check_key_ns && ((na.n == 0) != (nb.n == 0) || key_namespace(na) != key_namespace(nb)) { return false, false }
			if no_held {
				if na.spelling == nb.spelling && na.n == nb.n {
					if na.n == 0 || string(x_src[na.lo:][:na.n]) == string(y_src[nb.lo:][:nb.n]) { continue }
				}
				if check_key_ns {
					if !same_text(x_src, na, y_src, nb) { return false, false }
					continue
				}
			}
			eq, eoom := same_scalar_buf(x, ia, y, ib, &buf_x, &buf_y)
			if eoom || !eq { return false, eoom }
		} else if na.kind >= .Array {
			if na.n != nb.n { return false, false }
		} else {
			if no_held && na.kind == nb.kind && (na.kind == .Plain || na.kind == .String) && !tape.text_decodes(na) && !tape.text_decodes(nb) {
				if na.n != nb.n || string(x_src[na.lo:][:na.n]) != string(y_src[nb.lo:][:nb.n]) { return false, false }
				continue
			}
			eq, eoom := same_scalar_buf(x, ia, y, ib, &buf_x, &buf_y)
			if eoom || !eq { return false, eoom }
		}
	}
	return true, false
}

@(private)
scalar_temp :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index, buf: []u8 = nil) -> (string, bool) {
	n := doc.nodes[at]
	if n.kind == .True { return "true", true }
	if n.kind == .False { return "false", true }
	if n.kind == .Null { return "", true }
	if n.kind == .Number && .Binary not_in doc.format.caps { return string(tape.span_bytes(doc, n.lo, n.n)), true }
	if (n.kind == .String || n.kind == .Plain) && !tape.text_decodes(n) && .Held not_in doc.flags {
		if n.role == .Key { if fx := table_key_text(doc.src, n); len(fx) > 0 { return fx, true } }
		return string(doc.src[n.lo:][:n.n]), true
	}
	if len(buf) == 0 { return "", false }
	return tape.node_text(doc, at, buf)
}

@(private)
same_scalar_buf :: proc(x: ^tape.Document, ia: tape.Node_Index, y: ^tape.Document, ib: tape.Node_Index, buf_x, buf_y: ^[dynamic]u8) -> (same, oom: bool) {
	na, nb := x.nodes[ia], y.nodes[ib]
	if na.kind == nb.kind {
		if na.kind == .Null || na.kind == .True || na.kind == .False { return true, false }
		if na.role != .Key && nb.role != .Key && .Held not_in x.flags && .Held not_in y.flags {
			if (na.kind == .Number && .Binary not_in x.format.caps && .Binary not_in y.format.caps) ||
				((na.kind == .String || na.kind == .Plain) && !tape.text_decodes(na) && !tape.text_decodes(nb)) {
				return na.n == nb.n && string(x.src[na.lo:][:na.n]) == string(y.src[nb.lo:][:nb.n]), false
			}
		}
	}
	sa_buf, sb_buf: [256]u8 = ---, ---
	sa, ok_a := scalar_temp(x, ia, sa_buf[:])
	sb, ok_b := scalar_temp(y, ib, sb_buf[:])
	if !ok_a {
		room := max(tape.text_room(x, ia), int(na.n), 64)
		if len(buf_x^) < room && resize(buf_x, room) != nil { return false, true }
		sa, _ = tape.node_text(x, ia, buf_x[:])
	}
	if !ok_b {
		room := max(tape.text_room(y, ib), int(nb.n), 64)
		if len(buf_y^) < room && resize(buf_y, room) != nil { return false, true }
		sb, _ = tape.node_text(y, ib, buf_y[:])
	}
	return sa == sb, false
}

@(private)
scalar_string :: proc(doc: ^tape.Document, at: tape.Node_Index, scratch: ^[dynamic]u8) -> string {
	if s, ok := scalar_temp(doc, at); ok { return s }
	room := max(tape.text_room(doc, at), int(doc.nodes[at].n), 64)
	if len(scratch^) < room && resize(scratch, room) != nil { return "" }
	s, ok := tape.node_text(doc, at, scratch[:])
	return s if ok else ""
}

@(private)
fail_node :: #force_inline proc(w: ^ops_write.Tree, at: tape.Node_Index) {
	if w.err == nil { w.err = Refused{at, .No_Spelling} }
}

@(private)
begin_line :: #force_inline proc(s: ^Writing, level: int, pretty: bool) {
	if pretty && s.wrote { ops_write.line_indent(s.out, s.width, s.fill, level) }
	s.wrote = true
}

@(private)
write_misc :: proc(s: ^Writing, facts: []tape.Fact, kinds: tape.Facts, level: int, pretty, lead: bool) -> (wrote_non_doctype: bool) {
	first_lead := lead
	for f in facts {
		if f.kind not_in kinds { continue }
		if f.kind == .Doctype {
			span := tape.span_bytes(s.doc, f.lo, f.n)
			if !s.is_doc || (!s.html && !holds_html_doctype(span)) { s.w.dropped += {.Doctype}; continue }
			begin_line(s, level, pretty)
			if first_lead && !pretty { ops_write.put_byte(s.out, '\n'); first_lead = false }
			ops_write.put(s.out, span)
			s.tail_elem = false
			continue
		}
		if f.kind == .Instruction || f.kind == .Instruction_Foot {
			span := tape.span_bytes(s.doc, f.lo, f.n)
			if !s.html && !holds_html_instruction(span) { s.w.dropped += {f.kind}; continue }
			begin_line(s, level, pretty)
			if first_lead && !pretty { ops_write.put_byte(s.out, '\n'); first_lead = false }
			ops_write.put(s.out, span)
			s.tail_elem, wrote_non_doctype = false, true
			continue
		}
		if s.html && f.n > 0 {
			begin_line(s, level, pretty)
			if first_lead && !pretty { ops_write.put_byte(s.out, '\n'); first_lead = false }
			ops_write.put(s.out, tape.span_bytes(s.doc, f.lo, f.n))
			s.tail_elem, wrote_non_doctype = false, true
			continue
		}
		body, is_line := ops_write.comment_body(s.doc, f)
		if !holds_comment(string(body)) { s.w.dropped += {f.kind}; continue }
		begin_line(s, level, pretty)
		if first_lead && !pretty { ops_write.put_byte(s.out, '\n'); first_lead = false }
		ops_write.put(s.out, transmute([]u8)string("<!--"))
		ops_write.put(s.out, body)
		if is_line && len(body) > 0 && body[0] == ' ' && body[len(body) - 1] != ' ' && body[len(body) - 1] != '\t' { ops_write.put_byte(s.out, ' ') }
		ops_write.put(s.out, transmute([]u8)string("-->"))
		s.tail_elem, wrote_non_doctype = false, true
	}
	return
}

@(private)
valid_html_bytes :: proc "contextless" (b: []u8) -> bool #no_bounds_check {
	p, end := raw_data(b), intrinsics.ptr_offset(raw_data(b), len(b))
	for i := 0; i < len(b); {
		c := b[i]
		if c == 0 { return false }
		if c < 0x80 { i += 1; continue }
		q, kind := spell.utf8_char(p[i:], end)
		if kind != .None { return false }
		i = intrinsics.ptr_sub(q, p)
	}
	return true
}

@(private)
holds_html_doctype :: proc "contextless" (span: []u8) -> bool #no_bounds_check {
	if len(span) < 10 || span[0] != '<' || span[1] != '!' || span[len(span) - 1] != '>' { return false }
	if !fold_equal(raw_data(span)[2:], transmute([]u8)string("doctype")) { return false }
	if !valid_html_bytes(span) { return false }
	body := span[:len(span) - 1]
	for c in body { if c == '>' { return false } }
	i := 9
	if i >= len(body) || !is_space(body[i]) { return false }
	for i < len(body) && is_space(body[i]) { i += 1 }
	name_lo := i
	for i < len(body) && !is_space(body[i]) { i += 1 }
	if i == name_lo { return false }
	for i < len(body) && is_space(body[i]) { i += 1 }
	if i == len(body) { return true }
	if len(body) - i < 6 { return false }
	is_public := fold_equal(raw_data(body)[i:], transmute([]u8)string("public"))
	is_system := !is_public && fold_equal(raw_data(body)[i:], transmute([]u8)string("system"))
	if !is_public && !is_system { return false }
	i += 6
	if i >= len(body) || !is_space(body[i]) { return false }
	for i < len(body) && is_space(body[i]) { i += 1 }
	if i >= len(body) || (body[i] != '"' && body[i] != '\'') { return false }
	q := body[i]
	i += 1
	for i < len(body) && body[i] != q { i += 1 }
	if i >= len(body) { return false }
	i += 1
	ws := false
	for i < len(body) && is_space(body[i]) { ws = true; i += 1 }
	if i == len(body) { return true }
	if !is_public || !ws || (body[i] != '"' && body[i] != '\'') { return false }
	q = body[i]
	i += 1
	for i < len(body) && body[i] != q { i += 1 }
	if i >= len(body) { return false }
	i += 1
	for i < len(body) && is_space(body[i]) { i += 1 }
	return i == len(body)
}

@(private)
holds_html_instruction :: proc "contextless" (span: []u8) -> bool #no_bounds_check {
	if len(span) < 4 || span[0] != '<' || span[1] != '?' || span[len(span) - 1] != '>' { return false }
	if !valid_html_bytes(span) { return false }
	if CLASS[span[2]] & C_ALPHA == 0 && span[2] != '_' { return false }
	i := 3
	for i < len(span) && (CLASS[span[i]] & C_ALNUM != 0 || span[i] == '-' || span[i] == '_') { i += 1 }
	target := span[2:i]
	if (len(target) == 3 && fold_equal(raw_data(target), transmute([]u8)string("xml"))) ||
		(len(target) == 14 && fold_equal(raw_data(target), transmute([]u8)string("xml-stylesheet"))) {
		return false
	}
	if i >= len(span) { return false }
	if span[i] == '?' { return i + 2 == len(span) && span[i + 1] == '>' }
	if span[i] == '>' { return i + 1 == len(span) }
	if !is_space(span[i]) { return false }
	for j := i + 1; j < len(span); j += 1 {
		if span[j] == '>' { return j + 1 == len(span) }
		if span[j] == '?' && j + 1 < len(span) && span[j + 1] == '>' { return j + 2 == len(span) }
	}
	return false
}

@(private)
holds_comment :: proc(body: string) -> bool {
	if strings.has_prefix(body, ">") || strings.has_prefix(body, "->") || strings.has_suffix(body, "<!-") { return false }
	if strings.contains(body, "<!--") || strings.contains(body, "-->") || strings.contains(body, "--!>") { return false }
	b := transmute([]u8)body
	p, end := raw_data(b), intrinsics.ptr_offset(raw_data(b), len(b))
	for i := 0; i < len(b); {
		if b[i] < 0x80 { i += 1; continue }
		q, kind := spell.utf8_char(p[i:], end)
		if kind != .None { return false }
		i = intrinsics.ptr_sub(q, p)
	}
	return true
}

@(private)
apply_end_text :: proc "contextless" (s: ^Writing, text: string) -> string {
	s.glued = true
	if len(text) > 0 && text[len(text) - 1] == '\n' { s.line_end = true; return text[:len(text) - 1] }
	return text
}

@(private = "file")
push_write_frame :: #force_inline proc(s: ^Writing, frame: Write_Frame) -> bool #no_bounds_check {
	if s.stack_n == s.stack_held {
		if err := hook.grow_stack(&s.stack, &s.stack_held, OPEN_INLINE, s.allocator); err != nil {
			s.w.err = err
			return false
		}
	}
	s.stack[s.stack_n] = frame
	s.stack_n += 1
	return true
}

@(private)
write_steps :: proc(s: ^Writing, $FACTS, $TABLES: bool) {
	w, out, doc := s.w, s.out, s.doc
	buf: [ops_write.NUMBER_ROOM]u8 = ---
	name_scratch: [64]u8 = ---
	for w.err == nil {
		step := ops_write.tree_next(w, FACTS, TABLES)
		if step.kind == .Done {
			if s.line_end { ops_write.put_byte(out, '\n'); s.line_end = false }
			return
		}
		if step.kind == .Close {
			s.stack_n -= 1
			top := &s.stack[s.stack_n]
			defer if top.name_owned { delete(top.name_str, s.allocator) }
			if top.root {
				if s.line_end { ops_write.put_byte(out, '\n'); s.line_end = false }
				s.glued = false
				when FACTS { if len(step.facts) != 0 { _ = write_misc(s, step.facts, {.Comment_Inline, .Comment_Foot, .Instruction_Foot}, 0, false, false) } }
				continue
			}
			if top.array {
				when FACTS {
					if len(step.facts) != 0 {
						p_frame := s.stack[s.stack_n - 1]
						s.foot_line = !p_frame.pretty && !p_frame.keeps && !step.first && s.tail_elem
						_ = write_misc(s, step.facts, {.Comment_Foot, .Instruction_Foot}, top.level + 1 if p_frame.closing else 0, p_frame.closing, s.foot_line)
						s.foot_line = false
						_ = write_misc(s, step.facts, {.Comment_Inline}, 0, false, false)
					}
				}
				s.tail_elem = true
				continue
			}
			if !top.void {
				glued := s.glued
				s.foot_line = !top.pretty && !top.keeps && !step.first && s.tail_elem
				when FACTS {
					if len(step.facts) != 0 {
						_ = write_misc(s, step.facts, {.Comment_Foot, .Instruction_Foot}, top.level + 1 if top.closing else 0, top.closing, s.foot_line)
						s.foot_line = false
					}
				}
				if top.closing && !glued { begin_line(s, top.level, top.pretty) }
				ops_write.put(out, transmute([]u8)string("</")); ops_write.put(out, transmute([]u8)frame_name(top)); ops_write.put_byte(out, '>')
			}
			when FACTS { if len(step.facts) != 0 { _ = write_misc(s, step.facts, {.Comment_Inline}, 0, false, false) } }
			s.foot_line, s.tail_elem = false, true
			continue
		}

		if s.stack_n == 0 {
			when FACTS {
				if len(step.facts) != 0 {
					for f in step.facts { if f.kind == .Attribute { w.dropped += {.Attribute} } }
					if write_misc(s, step.facts, {.Doctype, .Comment, .Instruction}, 0, s.pretty, false) && s.is_doc {
						ops_write.put(out, transmute([]u8)string("\n\n")); s.wrote = false
					}
				}
			}
			_ = push_write_frame(s, Write_Frame{root = true, pretty = s.pretty, level = -1, ending = .Chain if s.pretty && s.is_doc else .None})
			continue
		}
		parent_fr := &s.stack[s.stack_n - 1]
		parent := parent_fr^
		is_cell := false
		when TABLES { is_cell = step.cell }
		name_node := parent.name if step.key == tape.NO_NODE && !is_cell else step.key
		if step.kind == .Open && w.nodes[step.node].kind == .Array {
			if parent.array || tape.child_count(doc, step.node, w.nodes[step.node]) <= 0 { fail_node(w, step.node); return }
			arr_name_raw: string
			arr_ok: bool
			if is_cell { arr_name_raw, arr_ok = ops_write.text_of_token(w, w.cell) } else { arr_name_raw, arr_ok = ops_write.text_of(w, name_node) }
			if !arr_ok { return }
			if !s.html && !is_html_name(arr_name_raw, parent.in_foreign) { fail_node(w, name_node if name_node != tape.NO_NODE else step.node); return }
			fr := Write_Frame{name = name_node, array = true, pretty = parent.pretty, level = parent.level, in_foreign = parent.in_foreign, ns = parent.ns}
			if len(arr_name_raw) <= len(fr.name_buf) {
				copy(fr.name_buf[:len(arr_name_raw)], arr_name_raw)
				fr.name_len = u8(len(arr_name_raw))
			} else {
				aerr: runtime.Allocator_Error
				fr.name_str, aerr = strings.clone(arr_name_raw, s.allocator)
				if aerr != nil { w.err = aerr; return }
				fr.name_owned = true
			}
			when FACTS {
				if len(step.facts) != 0 {
					for f in step.facts { if f.kind == .Attribute || f.kind == .Doctype { w.dropped += {f.kind} } }
					_ = write_misc(s, step.facts, {.Comment, .Instruction}, parent.level + 1, parent.pretty && !parent.keeps, !step.first && !parent.text && !parent.keeps)
				}
			}
			if !push_write_frame(s, fr) {
				if fr.name_owned { delete(fr.name_str, s.allocator) }
			}
			continue
		}

		is_last := !parent.array && ops_write.tree_is_last(w, step)
		name_raw: string
		ok: bool
		if is_cell {
			name_raw, ok = ops_write.text_of_token(w, w.cell)
		} else if step.key == tape.NO_NODE && (parent.name_owned || parent.name_len > 0) {
			name_raw, ok = frame_name(parent_fr), true
		} else {
			name_raw, ok = ops_write.text_of(w, name_node)
		}
		if !ok { return }
		level := parent.level + 1
		if name_raw == TEXT_KEY {
			if step.kind == .Open { fail_node(w, step.node); return }
			text, tok := scalar_text(w, step.node, &buf)
			if !tok { fail_node(w, step.node); return }
			when FACTS { for f in step.facts { w.dropped += {f.kind} } }
			if parent.ending == .Text && is_last { text = apply_end_text(s, text) }
			if !parent.in_foreign && parent.raw { ops_write.put(out, transmute([]u8)text) } else if !put_escaped(out, text, false, s.ascii) { fail_node(w, step.node); return }
			s.wrote, s.tail_elem = true, false
			continue
		}

		name: string
		open_name: string
		name_owned := false
		if len(name_raw) <= len(name_scratch) {
			copy(name_scratch[:len(name_raw)], name_raw)
			name = string(name_scratch[:len(name_raw)])
		} else {
			aerr: runtime.Allocator_Error
			open_name, aerr = strings.clone(name_raw, s.allocator)
			if aerr != nil { w.err = aerr; return }
			name, name_owned = open_name, true
		}
		defer if name_owned { delete(open_name, s.allocator) }

		ns := elem_ns(parent.ns, name)
		elem_foreign := ns != .Html
		if !s.html && !is_html_name(name, elem_foreign) { fail_node(w, name_node if name_node != tape.NO_NODE else step.node); return }
		when FACTS {
			if !s.html && .Namespace in doc.present {
				want := tape.KNOWN_NAMESPACES[tape.Known_Namespace(ns)]
				if got, p := tape.namespace(doc, step.node); p == .Found && got != want { w.dropped += {.Namespace} }
				for f in step.facts { if f.kind == .Namespace && f.spelling != u16(ns) { w.dropped += {.Namespace} } }
			}
			if len(step.facts) != 0 {
				for f in step.facts { if f.kind == .Doctype { w.dropped += {.Doctype} } }
				_ = write_misc(s, step.facts, {.Comment, .Instruction}, level, parent.pretty && !parent.keeps, !step.first && !parent.text && !parent.keeps)
			}
		}

		begin_line(s, level, parent.pretty && !parent.keeps)
		ops_write.put_byte(out, '<'); ops_write.put(out, transmute([]u8)name)
		when FACTS { if len(step.facts) != 0 && !put_attributes(s, step.facts, elem_foreign) { fail_node(w, step.node); return } }
		ops_write.put_byte(out, '>')
		s.wrote, s.tail_elem = true, false

		void := !parent.in_foreign && is_void_name(name)
		if step.kind == .Open {
			if void { fail_node(w, step.node); return }
			has_txt := false
			if parent.pretty || FACTS {
				has_txt = ops_write.holds_text(w, step.node, s.html)
				if w.err != nil { return }
			}
			keeps := parent.keeps || keeps_space_name(name)
			child_ending := Ending.None
			if parent.ending == .Chain && is_last {
				if name == "html" { child_ending = .Chain } else if name == "body" { child_ending = .Text }
			}
			next_ns := child_ns(ns, name)
			frame := Write_Frame{
				name = name_node, level = level,
				pretty = parent.pretty && !has_txt && !keeps, text = has_txt,
				in_foreign = next_ns != .Html, keeps = keeps,
				raw = !parent.in_foreign && is_raw_name(name), closing = parent.pretty && !has_txt && !keeps, ending = child_ending,
				ns = next_ns,
			}
			if !name_owned && len(name) <= len(frame.name_buf) {
				copy(frame.name_buf[:len(name)], name)
				frame.name_len = u8(len(name))
			} else if name_owned {
				frame.name_str = open_name
				frame.name_owned = true
			} else {
				aerr: runtime.Allocator_Error
				frame.name_str, aerr = strings.clone(name, s.allocator)
				if aerr != nil { w.err = aerr; return }
				frame.name_owned = true
			}
			if !push_write_frame(s, frame) {
				if frame.name_owned && !name_owned { delete(frame.name_str, s.allocator) }
				return
			}
			name_owned = false
			continue
		}

		if w.nodes[step.node].kind != .Null {
			if void { fail_node(w, step.node); return }
			text, tok := scalar_text(w, step.node, &buf)
			if !tok { fail_node(w, step.node); return }
			if parent.ending == .Chain && is_last && name == "body" { text = apply_end_text(s, text) }
			if keeps_space_name(name) && strings.has_prefix(text, "\n") { ops_write.put_byte(out, '\n') }
			if !parent.in_foreign && is_raw_name(name) { ops_write.put(out, transmute([]u8)text) } else if !put_escaped(out, text, false, s.ascii) { fail_node(w, step.node); return }
		}
		if !void {
			when FACTS { if len(step.facts) != 0 { _ = write_misc(s, step.facts, {.Comment_Foot, .Instruction_Foot}, 0, false, false) } }
			ops_write.put(out, transmute([]u8)string("</")); ops_write.put(out, transmute([]u8)name); ops_write.put_byte(out, '>')
		} else {
			when FACTS { for f in step.facts { if f.kind == .Comment_Foot || f.kind == .Instruction_Foot { w.dropped += {f.kind} } } }
		}
		when FACTS { if len(step.facts) != 0 { _ = write_misc(s, step.facts, {.Comment_Inline}, 0, false, false) } }
		s.tail_elem = true
	}
}

@(private)
put_attributes :: proc(s: ^Writing, facts: []tape.Fact, is_foreign: bool) -> bool {
	out, doc := s.out, s.doc
	for f in facts {
		if f.kind != .Attribute { continue }
		if s.html && !s.ascii { ops_write.put_byte(out, ' '); ops_write.put(out, tape.span_bytes(doc, f.lo, f.n)); continue }
		kt, vt := tape.attribute(doc, f)
		nroom, vroom := max(tape.text_room(doc, kt), int(kt.n)), max(tape.text_room(doc, vt), int(vt.n))
		if len(s.attr_buf) < nroom + vroom {
			if aerr := resize(&s.attr_buf, max(nroom + vroom, 256)); aerr != nil { s.w.err = aerr; return false }
		}
		aname := decode_token_into(doc, kt, s.attr_buf[:nroom])
		aval := decode_token_into(doc, vt, s.attr_buf[nroom:])
		if !s.html && !is_attr_name(aname, is_foreign) { return false }
		ops_write.put_byte(out, ' '); ops_write.put(out, transmute([]u8)aname); ops_write.put(out, transmute([]u8)string(`="`))
		if !put_escaped(out, aval, true, s.ascii) { return false }
		ops_write.put_byte(out, '"')
	}
	return true
}

@(private)
decode_token_into :: proc(doc: ^tape.Document, tok: tape.Token, dst: []u8) -> string {
	if !tape.text_decodes(tok) && .Held not_in doc.flags { return string(doc.src[tok.lo:][:tok.n]) }
	s, ok := tape.node_text(doc, tok, dst)
	return s if ok else ""
}

@(private)
scalar_text :: #force_inline proc(w: ^ops_write.Tree, at: tape.Node_Index, buf: ^[ops_write.NUMBER_ROOM]u8) -> (string, bool) {
	#partial switch w.nodes[at].kind {
	case .True:           return "true", true
	case .False:          return "false", true
	case .Number:         return ops_write.number_text(w, at, buf)
	case .String, .Plain: return ops_write.text_of(w, at)
	}
	return "", false
}

@(private)
put_escaped :: proc(out: ^ops_write.Out, s: string, attr, ascii: bool) -> bool {
	b := transmute([]u8)s
	run := 0
	for i := 0; i < len(b); {
		for i + 8 <= len(b) && !has_html_special(intrinsics.unaligned_load((^u64)(&b[i]))) { i += 8 }
		if i == len(b) { break }
		c := b[i]
		if c < 0x80 && c != '&' && c != '<' && c != '>' && c != '"' { i += 1; continue }
		if i > run { ops_write.put(out, b[run:i]) }
		r, size := rune(c), 1
		if c >= 0x80 {
			r, size = utf8.decode_rune_in_string(s[i:])
			if r == utf8.RUNE_ERROR && size <= 1 { return false }
		}
		switch {
		case c == '&':           ops_write.put(out, transmute([]u8)string("&amp;"))
		case r == 0xA0:          ops_write.put(out, transmute([]u8)string("&nbsp;"))
		case c == '"' && attr:   ops_write.put(out, transmute([]u8)string("&quot;"))
		case c == '<' && !attr:  ops_write.put(out, transmute([]u8)string("&lt;"))
		case c == '>' && !attr:  ops_write.put(out, transmute([]u8)string("&gt;"))
		case c >= 0x80 && ascii:
			digits: [24]u8 = ---
			ds := strconv.write_uint(digits[:], u64(r), 16)
			ops_write.put(out, transmute([]u8)string("&#x")); ops_write.put(out, transmute([]u8)ds); ops_write.put_byte(out, ';')
		case: ops_write.put(out, b[i : i + size])
		}
		i += size; run = i
	}
	if run < len(b) { ops_write.put(out, b[run:]) }
	return true
}

@(private)
has_html_special :: #force_inline proc "contextless" (x: u64) -> bool {
	ONES, HIGH :: u64(0x0101010101010101), u64(0x8080808080808080)
	zero :: #force_inline proc "contextless" (v: u64) -> u64 { return (v - ONES) & ~v & HIGH }
	return (zero(x ~ (ONES * '&')) | zero(x ~ (ONES * '<')) | zero(x ~ (ONES * '>')) | zero(x ~ (ONES * '"')) | (x & HIGH)) != 0
}

@(private)
is_html_name :: proc "contextless" (s: string, is_foreign := false) -> bool {
	if len(s) == 0 { return false }
	if is_foreign {
		if (s[0] | 0x20) - 'a' >= 26 { return false }
	} else if s[0] - 'a' >= 26 {
		return false
	}
	for c in transmute([]u8)s {
		if (!is_foreign && c - 'A' < 26) || is_space(c) || c == '/' || c == '>' || c == 0 || c < 0x20 { return false }
	}
	return true
}

@(private)
is_attr_name :: proc "contextless" (s: string, is_foreign: bool) -> bool {
	if len(s) == 0 { return false }
	for c in transmute([]u8)s {
		if (!is_foreign && c - 'A' < 26) || is_space(c) || c == 0 || c == '"' || c == '\'' || c == '>' || c == '/' || c == '=' || c == '<' || c < 0x20 { return false }
	}
	return true
}

@(private)
elem_ns :: #force_inline proc "contextless" (parent_ns: Namespace, name: string) -> Namespace {
	if parent_ns == .Html {
		if name == "svg" { return .Svg }
		if name == "math" { return .Math }
	}
	return parent_ns
}

@(private)
child_ns :: #force_inline proc "contextless" (ns: Namespace, name: string) -> Namespace {
	if ns == .Svg && (name == "foreignObject" || name == "desc" || name == "title") { return .Html }
	if ns == .Math && (name == "mi" || name == "mo" || name == "mn" || name == "ms" || name == "mtext") { return .Html }
	return ns
}

@(private)
is_void_name :: proc "contextless" (name: string) -> bool {
	switch name {
	case "area", "base", "basefont", "bgsound", "br", "col", "embed", "frame", "hr", "img", "input", "keygen", "link", "meta", "param", "source", "track", "wbr":
		return true
	}
	return false
}

@(private)
is_foreign_root :: #force_inline proc "contextless" (name: string) -> bool { return name == "svg" || name == "math" }

@(private)
is_raw_name :: proc "contextless" (name: string) -> bool {
	switch name {
	case "style", "script", "xmp", "iframe", "noembed", "noframes", "plaintext": return true
	}
	return false
}

@(private)
keeps_space_name :: #force_inline proc "contextless" (name: string) -> bool {
	return name == "pre" || name == "listing" || name == "textarea"
}
