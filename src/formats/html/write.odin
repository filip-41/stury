package html

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// HTML5 writer and streaming token writer, the inverse of HTML5's markup document model. Zero recursion, zero temp_allocator.

Write_Options :: ops_write.Options
Write_Error :: ops_write.Error
Token_Kind :: ops_write.Token_Kind
Refused :: ops_write.Refused

write :: proc(doc: ^tape.Document, spec := Spec.Html, opts := Write_Options{}, allocator := context.allocator) -> (text: []u8, dropped: tape.Facts, err: Write_Error) {
	return ops_write.to_buffer_raw(doc, u8(spec), opts, allocator, write_out)
}

write_to :: proc(sink: io.Writer, doc: ^tape.Document, spec := Spec.Html, opts := Write_Options{}, allocator := context.allocator) -> (dropped: tape.Facts, err: Write_Error) {
	return ops_write.to_sink_raw(sink, doc, u8(spec), opts, allocator, write_out)
}

// Streaming HTML5 token writer over `write.Tape_Writer`.
Writer :: struct {
	tw: ops_write.Tape_Writer,
}

@(require_results)
writer_start :: proc(w: ^Writer, spec := Spec.Html, opts := Write_Options{}, sink := io.Writer{}, allocator := context.allocator) -> Write_Error {
	write_check(u8(spec), opts) or_return
	return ops_write.tape_writer_start(&w.tw, u8(spec), opts, sink, allocator, write_out)
}

@(require_results)
token :: proc(w: ^Writer, kind: Token_Kind, text := "") -> Write_Error {
	return ops_write.token_tape_take(&w.tw.tokens, kind, text)
}

@(require_results)
writer_end :: proc(w: ^Writer) -> (text: []u8, err: Write_Error) {
	return ops_write.tape_writer_end(&w.tw)
}

writer_drop :: proc(w: ^Writer) {
	ops_write.tape_writer_drop(&w.tw)
}

@(private = "file")
HELD_HTML :: tape.COMMENTS + {.Doctype, .Attribute, .Namespace, .Instruction, .Instruction_Foot}

@(private = "file")
Ending :: enum u8 { None, Chain, Text }

@(private = "file")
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

// An `@name` object member dematerialized as an HTML attribute. `name_lo`/`name_n` index `Writing.attr_names`.
@(private)
Html_Pair :: struct {
	name_lo: u32,
	name_n:  u32,
	node:    tape.Node_Index,
}

@(private)
Writing :: struct {
	out:        ^ops_write.Out,
	w:          ^ops_write.Tree,
	doc:        ^tape.Document,
	stack:      [^]Write_Frame,
	stack_n:    int,
	stack_held: int,
	attr_buf:   [dynamic]u8,
	attr_names: [dynamic]u8,
	attr_pairs: [dynamic]Html_Pair,
	width:      int,
	fill:       u64,
	html, has_lead_misc, has_foot_misc, has_inline_comment, has_doctype, synth_doctype, may_have_pairs, escape_attrs, is_doc, wrote, pretty, ascii, line_end, glued, foot_line, tail_elem: bool,
	start_ns:   Namespace,
	allocator:  runtime.Allocator,
}

@(private)
write_out :: proc(out: ^ops_write.Out, doc: ^tape.Document, spec: u8, opts: Write_Options, allocator: runtime.Allocator) -> (tape.Facts, Write_Error) {
	if e := write_check(spec, opts); e != nil { return {}, e }
	if int(opts.node) >= len(doc.nodes) || doc.nodes[opts.node].role != .Value { return {}, tape.Bad_Option{"node"} }
	if doc.nodes[opts.node].kind != .Object { return {}, Refused{opts.node, .No_Spelling} }

	buf_out: ops_write.Out
	dst := out
	if out.sink.procedure != nil {
		if e := ops_write.out_start(&buf_out, allocator, {}, ops_write.size_hint(doc, opts)); e != nil { return {}, e }
		dst = &buf_out
	}
	defer if out.sink.procedure != nil { ops_write.out_drop(&buf_out) }

	dropped, err := serialize_into(dst, doc, opts, allocator, Spec(spec))
	if err != nil { return {}, err }
	if rerr := read_back(dst.buf[:dst.cursor], doc, opts.node, opts, allocator, Spec(spec)); rerr != nil { return {}, rerr }
	if out.sink.procedure != nil {
		ops_write.put(out, buf_out.buf[:buf_out.cursor])
		return dropped, out.err
	}
	return dropped, nil
}

@(private)
write_check :: proc "contextless" (spec: u8, opts: Write_Options) -> Write_Error {
	return ops_write.check_options(spec, u8(max(Spec)), opts, {.Indent, .Ascii, .Node})
}

@(private)
write_unverified :: proc(doc: ^tape.Document, opts: Write_Options, allocator: runtime.Allocator, want := Spec.Fragment, escape_attrs := false, start_ns := Namespace.Html) -> (text: []u8, err: Write_Error) {
	out: ops_write.Out
	if e := ops_write.out_start(&out, allocator, {}, ops_write.size_hint(doc, opts)); e != nil { return nil, e }
	_, err = serialize_into(&out, doc, opts, allocator, want, escape_attrs, start_ns)
	if err != nil { ops_write.out_drop(&out); return nil, err }
	return ops_write.out_finish(&out)
}

@(private = "file")
serialize_into :: proc(out: ^ops_write.Out, doc: ^tape.Document, opts: Write_Options, allocator: runtime.Allocator, want := Spec.Fragment, escape_attrs := false, start_ns := Namespace.Html) -> (tape.Facts, Write_Error) {
	w: ops_write.Tree
	frames: ops_write.Tree_Frames = ---
	is_own := doc.format == &FORMATS[.Html] || doc.format == &FORMATS[.Fragment]
	if e := ops_write.tree_start(&w, doc, opts, HELD_HTML, allocator, frames[:]); e != nil { return {}, e }
	inline_stack: [OPEN_INLINE]Write_Frame = ---
	facts, tables := ops_write.tree_facts(&w), ops_write.tree_tables(&w)
	is_doc := is_document_root(doc, opts.node)
	has_doctype := .Doctype in doc.present
	// A root document written as `.Html` carries a canonical doctype even when the
	// source document had none, so the text passes strict full-document `check`.
	synth_doctype := want == .Html && !has_doctype && (opts.node == tape.ROOT || is_doc)
	// An unmaterialized HTML document spells attributes as facts (or borrows source directly without
	// `materialize_attrs`, which sets `.Owns_Src`); tabular documents store row cells rather than key/value pairs.
	may_have_pairs := (!is_own || (.Attribute not_in doc.present && doc.flags & {.Owns_Src, .Borrowed} != {})) && !tables
	s := Writing {
		out = out, w = &w, doc = doc,
		stack = &inline_stack[0], stack_held = OPEN_INLINE,
		width = 1 if opts.tab else int(opts.indent),
		fill = u64(0x0909090909090909) if opts.tab else u64(0x2020202020202020),
		html = is_own,
		has_lead_misc = doc.present & {.Comment, .Instruction} != {},
		has_foot_misc = doc.present & {.Comment_Foot, .Instruction_Foot} != {},
		has_inline_comment = .Comment_Inline in doc.present,
		has_doctype = has_doctype, synth_doctype = synth_doctype, may_have_pairs = may_have_pairs,
		escape_attrs = escape_attrs, is_doc = is_doc, pretty = !ops_write.compact(opts), ascii = opts.ascii, start_ns = start_ns, allocator = allocator,
	}
	s.attr_buf.allocator = allocator
	s.attr_names.allocator = allocator
	s.attr_pairs.allocator = allocator
	defer {
		for &fr in s.stack[:s.stack_n] { if fr.name_owned { delete(fr.name_str, allocator) } }
		hook.free_stack(s.stack, s.stack_held, OPEN_INLINE, allocator)
		delete(s.attr_buf)
		delete(s.attr_names)
		delete(s.attr_pairs)
	}
	switch {
	case facts && tables:          write_steps(&s, true, true, false)
	case tables:                   write_steps(&s, false, true, false)
	case facts && may_have_pairs:  write_steps(&s, true, false, true)
	case may_have_pairs:           write_steps(&s, false, false, true)
	case facts:                    write_steps(&s, true, false, false)
	case:                          write_steps(&s, false, false, false)
	}
	dropped := ops_write.tree_end(&w)
	if w.err == nil { w.err = out.err }
	return dropped, w.err
}

@(private = "file")
fail_node :: #force_inline proc(w: ^ops_write.Tree, at: tape.Node_Index) {
	if w.err == nil { w.err = Refused{at, .No_Spelling} }
}

@(private)
begin_line :: #force_inline proc(s: ^Writing, level: int, pretty: bool) {
	if pretty && s.wrote { ops_write.line_indent(s.out, s.width, s.fill, level) }
	s.wrote = true
}

@(private = "file")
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

@(private = "file", cold)
drop_facts_mask :: #force_no_inline proc "contextless" (w: ^ops_write.Tree, facts: []tape.Fact, mask: tape.Facts) {
	for &f in facts {
		if f.kind in mask { w.dropped += {f.kind} }
	}
}

@(private = "file")
write_steps :: proc(s: ^Writing, $FACTS, $TABLES, $PAIRS: bool) {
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
			if top.root {
				if s.line_end { ops_write.put_byte(out, '\n'); s.line_end = false }
				s.glued = false
				when FACTS {
					if (s.has_foot_misc || s.has_inline_comment) && len(step.facts) != 0 {
						_ = write_misc(s, step.facts, {.Comment_Inline, .Comment_Foot, .Instruction_Foot}, 0, false, false)
					}
				}
				if top.name_owned { delete(top.name_str, s.allocator) }
				continue
			}
			if top.array {
				when FACTS {
					if (s.has_foot_misc || s.has_inline_comment) && len(step.facts) != 0 {
						p_frame := &s.stack[s.stack_n - 1]
						if s.has_foot_misc {
							s.foot_line = !p_frame.pretty && !p_frame.keeps && !step.first && s.tail_elem
							_ = write_misc(s, step.facts, {.Comment_Foot, .Instruction_Foot}, top.level + 1 if p_frame.closing else 0, p_frame.closing, s.foot_line)
							s.foot_line = false
						}
						if s.has_inline_comment {
							_ = write_misc(s, step.facts, {.Comment_Inline}, 0, false, false)
						}
					}
				}
				s.tail_elem = true
				if top.name_owned { delete(top.name_str, s.allocator) }
				continue
			}
			if !top.void {
				glued := s.glued
				if top.ending == .Chain { s.glued = false }
				s.foot_line = !top.pretty && !top.keeps && !step.first && s.tail_elem && !glued
				when FACTS {
					if s.has_foot_misc && len(step.facts) != 0 {
						foot_pretty := top.closing && !glued
						_ = write_misc(s, step.facts, {.Comment_Foot, .Instruction_Foot}, top.level + 1 if foot_pretty else 0, foot_pretty, s.foot_line)
						s.foot_line = false
					}
				}
				if top.closing && !glued { begin_line(s, top.level, top.pretty) }
				put_wrapped(out, "</", frame_name(top), ">")
			}
			when FACTS {
				if top.void && s.has_foot_misc && len(step.facts) != 0 { drop_facts_mask(w, step.facts, {.Comment_Foot, .Instruction_Foot}) }
				if s.has_inline_comment && len(step.facts) != 0 { _ = write_misc(s, step.facts, {.Comment_Inline}, 0, false, false) }
			}
			s.foot_line, s.tail_elem = false, true
			if top.name_owned { delete(top.name_str, s.allocator) }
			continue
		}

		if s.stack_n == 0 {
			if s.synth_doctype {
				s.synth_doctype = false
				begin_line(s, 0, s.pretty)
				ops_write.put(out, transmute([]u8)string("<!DOCTYPE html>"))
				s.tail_elem = false
			}
			when FACTS {
				if len(step.facts) != 0 {
					drop_facts_mask(w, step.facts, {.Attribute})
					if (s.has_doctype || s.has_lead_misc) && write_misc(s, step.facts, {.Doctype, .Comment, .Instruction}, 0, s.pretty, false) && s.is_doc {
						ops_write.put(out, transmute([]u8)string("\n\n")); s.wrote = false
					}
				}
			}
			_ = push_write_frame(s, Write_Frame{root = true, pretty = s.pretty, level = -1, ending = .Chain if s.is_doc else .None, in_foreign = s.start_ns != .Html, ns = s.start_ns})
			continue
		}
		parent := &s.stack[s.stack_n - 1]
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
					drop_facts_mask(w, step.facts, {.Attribute, .Doctype})
					if s.has_lead_misc {
						_ = write_misc(s, step.facts, {.Comment, .Instruction}, parent.level + 1, parent.pretty && !parent.keeps, !step.first && !parent.text && !parent.keeps)
					}
				}
			}
			if !push_write_frame(s, fr) {
				if fr.name_owned { delete(fr.name_str, s.allocator) }
			}
			continue
		}

		is_last := parent.ending != .None && !parent.array && ops_write.tree_is_last(w, step)
		name_raw: string
		ok: bool
		if is_cell {
			name_raw, ok = ops_write.text_of_token(w, w.cell)
		} else if step.key == tape.NO_NODE && (parent.name_owned || parent.name_len > 0) {
			name_raw, ok = frame_name(parent), true
		} else {
			name_raw, ok = ops_write.text_of(w, name_node)
		}
		if !ok { return }
		level := parent.level + 1
		if name_raw == TEXT_KEY {
			if step.kind == .Open { fail_node(w, step.node); return }
			text, tok := ops_write.scalar_text(w, step.node, &buf)
			if !tok { fail_node(w, step.node); return }
			when FACTS { if len(step.facts) != 0 { drop_facts_mask(w, step.facts, ~tape.Facts{}) } }
			if parent.ending == .Text && is_last {
				if s.pretty { text = apply_end_text(s, text) } else { s.glued = true }
			}
			if !parent.in_foreign && parent.raw { ops_write.put(out, transmute([]u8)text) } else if !put_escaped_text(out, text, s.ascii) { fail_node(w, step.node); return }
			s.wrote, s.tail_elem = true, false
			continue
		}
		when PAIRS {
			if len(name_raw) > 0 && name_raw[0] == '@' && step.key != tape.NO_NODE && !is_cell && !parent.array {
				// `@attr` members were dematerialized into the parent start tag by `collect_pairs`.
				if parent.root { fail_node(w, step.node); return }
				continue
			}
		}

		name := name_raw
		open_name: string
		name_owned := false
		if intrinsics.expect(ops_write.in_scratch(w, name_raw), false) {
			if len(name_raw) <= len(name_scratch) {
				copy(name_scratch[:len(name_raw)], name_raw)
				name = string(name_scratch[:len(name_raw)])
			} else {
				aerr: runtime.Allocator_Error
				open_name, aerr = strings.clone(name_raw, s.allocator)
				if aerr != nil { w.err = aerr; return }
				name, name_owned = open_name, true
			}
		}

		ns := elem_ns(parent.ns, name)
		elem_foreign := ns != .Html
		if !s.html && !is_html_name(name, elem_foreign) {
			if name_owned { delete(open_name, s.allocator) }
			fail_node(w, name_node if name_node != tape.NO_NODE else step.node)
			return
		}
		when FACTS {
			if !s.html && .Namespace in doc.present {
				want := tape.KNOWN_NAMESPACES[tape.Known_Namespace(ns)]
				if got, p := tape.namespace(doc, step.node); p == .Found && got != want { w.dropped += {.Namespace} }
				for &f in step.facts { if f.kind == .Namespace && f.spelling != u16(ns) { w.dropped += {.Namespace} } }
			}
			if (s.has_lead_misc || (!s.html && s.has_doctype)) && len(step.facts) != 0 {
				if !s.html && s.has_doctype { drop_facts_mask(w, step.facts, {.Doctype}) }
				if s.has_lead_misc {
					_ = write_misc(s, step.facts, {.Comment, .Instruction}, level, parent.pretty && !parent.keeps, !step.first && !parent.text && !parent.keeps)
				}
			}
		}

		// Collect `@attr` pairs of an object element before its start tag; the lookahead
		// uses the tree scratch, so `name` above is already copied out of it. Void elements
		// always scan (their content check needs it); other elements take a cheap raw
		// pre-check first so ordinary documents skip the decoded member scan.
		when PAIRS {
			void := !parent.in_foreign && is_void_name(name)
			pair_name_mark := len(s.attr_names)
			pair_mark := len(s.attr_pairs)
			has_non_attr := false
			if step.kind == .Open && (void || obj_might_have_at_pairs(s, step.node)) {
				if !collect_pairs(s, step.node, &has_non_attr) {
					if name_owned { delete(open_name, s.allocator) }
					return
				}
			}
			pairs := s.attr_pairs[pair_mark:]

			begin_line(s, level, parent.pretty && !parent.keeps)
			open_facts := false
			when FACTS { open_facts = len(step.facts) != 0 }
			if len(pairs) > 0 || open_facts {
				put_wrapped(out, "<", name, "")
				when FACTS {
					if open_facts && !put_attributes(s, step.facts, elem_foreign) {
						if name_owned { delete(open_name, s.allocator) }
						fail_node(w, step.node)
						return
					}
				}
				if len(pairs) > 0 && !put_pairs(s, pairs, s.attr_names[:], step.facts, elem_foreign) {
					if name_owned { delete(open_name, s.allocator) }
					fail_node(w, step.node)
					return
				}
				(^runtime.Raw_Dynamic_Array)(&s.attr_names).len = pair_name_mark
				(^runtime.Raw_Dynamic_Array)(&s.attr_pairs).len = pair_mark
				ops_write.put_byte(out, '>')
			} else {
				put_wrapped(out, "<", name, ">")
			}
		} else {
			begin_line(s, level, parent.pretty && !parent.keeps)
			open_facts := false
			when FACTS { open_facts = len(step.facts) != 0 }
			if open_facts {
				put_wrapped(out, "<", name, "")
				when FACTS {
					if !put_attributes(s, step.facts, elem_foreign) {
						if name_owned { delete(open_name, s.allocator) }
						fail_node(w, step.node)
						return
					}
				}
				ops_write.put_byte(out, '>')
			} else {
				put_wrapped(out, "<", name, ">")
			}
		}
		s.wrote, s.tail_elem = true, false

		if step.kind == .Open {
			when PAIRS {
				if void {
					// A void element spelled from an object (materialized `@attr` members) holds
					// attributes only; any content member has no HTML spelling. Its `@` members
					// are consumed by a marked frame whose close emits no end tag.
					if has_non_attr {
						if name_owned { delete(open_name, s.allocator) }
						fail_node(w, step.node)
						return
					}
					if !push_write_frame(s, Write_Frame{name = name_node, level = level, void = true}) {
						if name_owned { delete(open_name, s.allocator) }
						return
					}
					if name_owned { delete(open_name, s.allocator) }
					continue
				}
			} else {
				if !parent.in_foreign && is_void_name(name) {
					if tape.child_count(doc, step.node, w.nodes[step.node]) != 0 {
						if name_owned { delete(open_name, s.allocator) }
						fail_node(w, step.node)
						return
					}
					if !push_write_frame(s, Write_Frame{name = name_node, level = level, void = true}) {
						if name_owned { delete(open_name, s.allocator) }
						return
					}
					if name_owned { delete(open_name, s.allocator) }
					continue
				}
			}
			has_txt := false
			if parent.pretty || (FACTS && (s.has_lead_misc || s.has_foot_misc)) {
				has_txt = ops_write.holds_text(w, step.node, s.html)
				if w.err != nil {
					if name_owned { delete(open_name, s.allocator) }
					return
				}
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
				if frame.name_owned { delete(frame.name_str, s.allocator) }
				return
			}
			continue
		}

		is_void := void when PAIRS else (!parent.in_foreign && is_void_name(name))
		if w.nodes[step.node].kind != .Null {
			if is_void {
				if name_owned { delete(open_name, s.allocator) }
				fail_node(w, step.node)
				return
			}
			text, tok := ops_write.scalar_text(w, step.node, &buf)
			if !tok {
				if name_owned { delete(open_name, s.allocator) }
				fail_node(w, step.node)
				return
			}
			if parent.ending == .Chain && is_last && name == "body" {
				if s.pretty { text = apply_end_text(s, text) } else { s.glued = true }
			}
			if keeps_space_name(name) && strings.has_prefix(text, "\n") { ops_write.put_byte(out, '\n') }
			if !parent.in_foreign && is_raw_name(name) {
				ops_write.put(out, transmute([]u8)text)
			} else if !put_escaped_text(out, text, s.ascii) {
				if name_owned { delete(open_name, s.allocator) }
				fail_node(w, step.node)
				return
			}
		} else if parent.ending == .Chain && is_last && name == "body" {
			s.glued = true
		}
		if !is_void {
			when FACTS { if s.has_foot_misc && len(step.facts) != 0 { _ = write_misc(s, step.facts, {.Comment_Foot, .Instruction_Foot}, 0, false, false) } }
			put_wrapped(out, "</", name, ">")
		} else {
			when FACTS { if s.has_foot_misc && len(step.facts) != 0 { drop_facts_mask(w, step.facts, {.Comment_Foot, .Instruction_Foot}) } }
		}
		when FACTS { if s.has_inline_comment && len(step.facts) != 0 { _ = write_misc(s, step.facts, {.Comment_Inline}, 0, false, false) } }
		s.tail_elem = true
		if name_owned { delete(open_name, s.allocator) }
	}
}

@(private = "file")
put_wrapped :: #force_inline proc(out: ^ops_write.Out, $pre: string, body: string, $suf: string) #no_bounds_check {
	n := len(body)
	total := len(pre) + n + len(suf)
	if intrinsics.expect(total <= ops_write.ROOM_MAX && out.size - out.cursor >= total, true) {
		p := out.buf[out.cursor:]
		when len(pre) == 1 {
			p[0] = pre[0]
		} else when len(pre) == 2 {
			p[0], p[1] = pre[0], pre[1]
		}
		intrinsics.mem_copy_non_overlapping(p[len(pre):], raw_data(body), n)
		when len(suf) == 1 {
			p[len(pre) + n] = suf[0]
		}
		out.cursor += total
		return
	}
	put_wrapped_slow(out, pre, body, suf)
}

@(private = "file", cold)
put_wrapped_slow :: #force_no_inline proc(out: ^ops_write.Out, pre, body, suf: string) {
	if len(pre) > 0 { ops_write.put(out, transmute([]u8)pre) }
	ops_write.put(out, transmute([]u8)body)
	if len(suf) > 0 { ops_write.put(out, transmute([]u8)suf) }
}

@(private = "file")
put_attributes :: #force_inline proc(s: ^Writing, facts: []tape.Fact, is_foreign: bool) -> bool #no_bounds_check {
	if intrinsics.expect(s.html && !s.escape_attrs && !s.ascii, true) {
		out, doc := s.out, s.doc
		no_held := .Held not_in doc.flags
		src := raw_data(doc.src)
		for &f in facts {
			if f.kind != .Attribute { continue }
			n := int(f.n)
			if intrinsics.expect(no_held && n + 1 <= ops_write.ROOM_MAX && out.size - out.cursor >= n + 1, true) {
				p := out.buf[out.cursor:]
				p[0] = ' '
				intrinsics.mem_copy_non_overlapping(p[1:], src[f.lo:], n)
				out.cursor += n + 1
			} else {
				put_wrapped_slow(out, " ", string(tape.span_bytes(doc, f.lo, f.n)), "")
			}
		}
		return true
	}
	return put_attributes_slow(s, facts, is_foreign)
}

// Whether object `obj` might hold `@name` members, by raw key bytes. Held documents and
// decode-spelled keys (whose decoded form may differ from the raw span) report true so the
// caller falls back to the decoded `collect_pairs` scan.
@(private = "file")
obj_might_have_at_pairs :: proc(s: ^Writing, obj: tape.Node_Index) -> bool #no_bounds_check {
	doc := s.doc
	if .Held in doc.flags { return true }
	end := tape.node_after(doc, obj)
	for k := obj + 1; k < end; {
		kn := doc.nodes[k]
		val := tape.node_after(doc, k)
		if kn.n > 0 && !tape.is_text_key(kn) {
			if kn.spelling & tape.SPELLING_DECODE != 0 { return true }
			if kn.lo < u64(len(doc.src)) && doc.src[kn.lo] == '@' { return true }
		}
		k = tape.node_after(doc, val)
	}
	return false
}

// Collects the `@name` members of object `obj` into the writing pools, preserving source order.
// Sets `has_non_attr` when any other member is present. The caller truncates both pools after the
// start tag is written.
@(private = "file")
collect_pairs :: proc(s: ^Writing, obj: tape.Node_Index, has_non_attr: ^bool) -> bool #no_bounds_check {
	w, doc := s.w, s.doc
	start := len(s.attr_pairs)
	end := tape.node_after(doc, obj)
	for k := obj + 1; k < end; {
		val := tape.node_after(doc, k)
		name, tok := ops_write.text_of(w, k)
		if !tok {
			if w.err == nil { fail_node(w, k) }
			return false
		}
		if len(name) == 0 || name[0] != '@' {
			has_non_attr^ = true
		} else {
			aname := name[1:]
			for prev in s.attr_pairs[start:] {
				if string(s.attr_names[prev.name_lo:][:prev.name_n]) == aname {
					fail_node(w, val)
					return false
				}
			}
			if u64(len(s.attr_names)) > u64(max(u32)) || u64(len(aname)) > u64(max(u32)) {
				w.err = .Out_Of_Memory
				return false
			}
			lo := len(s.attr_names)
			if _, aerr := append(&s.attr_names, ..transmute([]u8)aname); aerr != nil { w.err = aerr; return false }
			if _, aerr := append(&s.attr_pairs, Html_Pair{name_lo = u32(lo), name_n = u32(len(aname)), node = val}); aerr != nil { w.err = aerr; return false }
		}
		k = tape.node_after(doc, val)
	}
	return true
}

// Writes collected `@attr` pairs as attributes. A repeat of a fact attribute is refused, as are
// non-scalar values (`.Null` spells an empty value, mirroring the XML writer).
@(private = "file", cold)
put_pairs :: #force_no_inline proc(s: ^Writing, pairs: []Html_Pair, names: []u8, facts: []tape.Fact, is_foreign: bool) -> bool #no_bounds_check {
	out, doc, w := s.out, s.doc, s.w
	buf: [ops_write.NUMBER_ROOM]u8 = ---
	for p in pairs {
		aname := string(names[p.name_lo:][:p.name_n])
		valid_name := (s.html && !s.escape_attrs) || is_attr_name(aname, is_foreign)
		if !valid_name { return false }
		for &f in facts {
			if f.kind != .Attribute { continue }
			kt, _ := tape.attribute(doc, f)
			name_buf: [64]u8 = ---
			fname, fname_own, nst := tape.decode_text(doc, kt, name_buf[:], w.allocator)
			if nst == .Out_Of_Memory { w.err = .Out_Of_Memory; return false }
			dup := fname == aname
			delete(fname_own, w.allocator)
			if dup { return false }
		}
		ops_write.put_byte(out, ' ')
		ops_write.put(out, transmute([]u8)aname)
		ops_write.put(out, transmute([]u8)string(`="`))
		#partial switch doc.nodes[p.node].kind {
		case .Null:
		case .String, .Plain, .Number, .True, .False:
			text, ok := ops_write.scalar_text(w, p.node, &buf)
			if !ok || !put_escaped_slow(out, text, 0, true, s.ascii) { return false }
		case:
			return false
		}
		ops_write.put_byte(out, '"')
	}
	return true
}

@(private = "file", cold)
put_attributes_slow :: #force_no_inline proc(s: ^Writing, facts: []tape.Fact, is_foreign: bool) -> bool {
	out, doc := s.out, s.doc
	for &f in facts {
		if f.kind != .Attribute { continue }
		kt, vt := tape.attribute(doc, f)
		name_buf: [64]u8 = ---
		aname, aname_own, nst := tape.decode_text(doc, kt, name_buf[:], s.w.allocator)
		if nst == .Out_Of_Memory { s.w.err = .Out_Of_Memory; return false }
		aval, vst := tape.decode_text_into(doc, vt, &s.attr_buf)
		if vst == .Out_Of_Memory { delete(aname_own, s.w.allocator); s.w.err = .Out_Of_Memory; return false }
		valid_name := (s.html && !s.escape_attrs) || is_attr_name(aname, is_foreign)
		if !valid_name { delete(aname_own, s.w.allocator); return false }
		ops_write.put_byte(out, ' '); ops_write.put(out, transmute([]u8)aname); ops_write.put(out, transmute([]u8)string(`="`))
		delete(aname_own, s.w.allocator)
		if !put_escaped_slow(out, aval, 0, true, s.ascii) { return false }
		ops_write.put_byte(out, '"')
	}
	return true
}

@(private = "file")
put_escaped_text :: #force_inline proc(out: ^ops_write.Out, s: string, ascii: bool) -> bool #no_bounds_check {
	b := transmute([]u8)s
	i := 0
	for i + 8 <= len(b) {
		if intrinsics.expect(has_html_special(intrinsics.unaligned_load((^u64)(&b[i])), false), false) {
			return put_escaped_slow(out, s, i, false, ascii)
		}
		i += 8
	}
	for i < len(b) {
		c := b[i]
		if intrinsics.expect(c >= 0x80 || c == '&' || c == '<' || c == '>', false) {
			return put_escaped_slow(out, s, i, false, ascii)
		}
		i += 1
	}
	n := len(b)
	if n > 0 {
		if intrinsics.expect(n <= ops_write.ROOM_MAX && out.size - out.cursor >= n, true) {
			intrinsics.mem_copy_non_overlapping(out.buf[out.cursor:], raw_data(b), n)
			out.cursor += n
		} else {
			put_wrapped_slow(out, "", s, "")
		}
	}
	return true
}

@(private = "file", cold)
put_escaped_slow :: #force_no_inline proc(out: ^ops_write.Out, s: string, start: int, attr, ascii: bool) -> bool #no_bounds_check {
	b := transmute([]u8)s
	run := 0
	for i := start; i < len(b); {
		if attr {
			for i + 8 <= len(b) && !has_html_special(intrinsics.unaligned_load((^u64)(&b[i])), true) { i += 8 }
		} else {
			for i + 8 <= len(b) && !has_html_special(intrinsics.unaligned_load((^u64)(&b[i])), false) { i += 8 }
		}
		if i == len(b) { break }
		c := b[i]
		if c < 0x80 && c != '&' && (attr ? c != '"' : (c != '<' && c != '>')) { i += 1; continue }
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

@(private = "file")
has_html_special :: #force_inline proc "contextless" (x: u64, $ATTR: bool) -> bool {
	ONES, HIGH :: u64(0x0101010101010101), u64(0x8080808080808080)
	zero :: #force_inline proc "contextless" (v: u64) -> u64 { return (v - ONES) & ~v & HIGH }
	when ATTR {
		return (zero(x ~ (ONES * '&')) | zero(x ~ (ONES * '"')) | (x & HIGH)) != 0
	} else {
		return (zero(x ~ (ONES * '&')) | zero(x ~ (ONES * '<')) | zero(x ~ (ONES * '>')) | (x & HIGH)) != 0
	}
}
