package xml

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// XML's writer, the inverse of the reader's model: a document is an object of one member, the root element. An
// element is a member under its name, whose value is its text or null for none, or an object of its child elements and
// its `#text` runs, with its attributes as facts of that value. An array under a name is that many elements of the name
// in order, and an empty one has no element to stand for it, so it is refused, as is an array in an array. The text is
// compact: an element has the whitespace its `#text` runs hold and no other.

Write_Options :: write.Options
Write_Error :: write.Error
Token_Kind :: write.Token_Kind
Refused :: write.Refused

// Writes value `opts.node` of `doc`, a document of any format, as a text of `spec` in a buffer from `allocator` that
// the caller owns. Returns the kinds of the facts `doc` holds that the text does not: every markup fact present that
// has an XML spelling (comments, attributes, namespaces, processing instructions, doctype, and XML declarations) is
// preserved, and any other fact kind is reported in `dropped`. `indent` and `tab` put each element on a line of its
// own, but for those that hold text of their own. `ascii` escapes non-ASCII code points in text and attribute values as
// lowercase hexadecimal character references (`&#x...;`). A value with no XML spelling is `Refused` with its node: a root
// that is no object of one member, a key that is no name, an empty or nested array, a number with no decimal text and a
// text with a control character. `sort_keys` and `framing` are `Bad_Option`.
write :: proc(doc: ^tape.Document, spec := Spec.Xml, opts := Write_Options{}, allocator := context.allocator) -> (text: []u8, dropped: tape.Facts, err: Write_Error) {
	return write.to_buffer_raw(doc, u8(spec), opts, allocator, write_out)
}

// `write` into `sink`, through a buffer of `write.SINK_BYTES` from `allocator`. A sink with no procedure is
// `Bad_Option{"sink"}`. On a refusal or a failed sink the sink may hold a prefix of the text.
write_to :: proc(sink: io.Writer, doc: ^tape.Document, spec := Spec.Xml, opts := Write_Options{}, allocator := context.allocator) -> (dropped: tape.Facts, err: Write_Error) {
	return write.to_sink_raw(sink, doc, u8(spec), opts, allocator, write_out)
}

// Writes a materialized XML document (from `edit.materialize_subtree`) where element/attribute names allow QNames
// (`s.xml = true`) but attribute and text values hold decoded UTF-8 that must be XML-escaped (`ESCAPED = true`).
@(private)
write_materialized :: proc(doc: ^tape.Document, allocator: runtime.Allocator) -> (text: []u8, dropped: tape.Facts, err: Write_Error) {
	return write.to_buffer_raw(doc, u8(Spec.Xml), {}, allocator, write_out_materialized)
}

// The token writer: a caller writes an XML text one token at a time, the tokens of an object of one member, the root
// element, as `write` takes it. An element is laid out by all its children, so the tokens are held as a document, the
// whole text, and `write` lays it out at `writer_end`. A refusal of `token` and of an unfinished text counts every
// token from 0, closes too. A refusal of `write` at the end names a node of the document, which counts every token but
// a close.

// A text being written token by token. It points into itself, so it is not copied once `writer_start` returns.
Writer :: struct {
	tw: write.Tape_Writer,
}

// Starts `w` to write a text of `spec` under `opts` into `sink`, or into a buffer from `allocator` when `sink` has no
// procedure, which `writer_end` returns. `opts.node`, `opts.framing` and `opts.format` are `Bad_Option`, and so are
// options `write` refuses.
@(require_results)
writer_start :: proc(w: ^Writer, spec := Spec.Xml, opts := Write_Options{}, sink := io.Writer{}, allocator := context.allocator) -> Write_Error {
	write_check(u8(spec), opts) or_return
	return write.tape_writer_start(&w.tw, u8(spec), opts, sink, allocator, write_out)
}

// Writes `kind` with its `text`: the decoded text of a `.Key` or `.String`, which must be UTF-8, and the decimal text of a
// `.Number`, which must be a JSON number. The other kinds take none. A token the sequence cannot take here is
// `Refused{index, .Malformed}`, and a text with no spelling `Refused{index, .No_Spelling}`; neither is taken, and the
// writer takes the next token.
@(require_results)
token :: proc(w: ^Writer, kind: Token_Kind, text := "") -> Write_Error {
	return write.token_tape_take(&w.tw.tokens, kind, text)
}

// Ends the text and writes it. The bytes of a buffer writer are returned, which the caller owns and frees with its
// allocator, and a sink writer returns none. A text that is no whole sequence is `Refused{index, .Malformed}`, and a
// value with no XML spelling is refused as `write` refuses it. `w` is not used again.
@(require_results)
writer_end :: proc(w: ^Writer) -> (text: []u8, err: Write_Error) {
	return write.tape_writer_end(&w.tw)
}

// Aborts `w` and frees its buffers without writing text. `w` is not used again.
writer_drop :: proc(w: ^Writer) {
	write.tape_writer_drop(&w.tw)
}

// An open container of the walk: the node whose key names its elements, what it is, and for an element the level its
// tag stands at and whether its children go each on a line of their own.
@(private)
Open_Frame :: struct {
	name:   tape.Node_Index,
	level:  int,
	array:  bool,
	root:   bool,
	pretty: bool,
	text:   bool, // the element holds text, so a line end between its children is text
}

// The facts XML writes of any document holding them.
@(private = "file")
HELD :: FACTS

// Open-container stack levels kept inline before spilling to the write's allocator.
@(private = "file")
OPEN_INLINE :: 64
#assert(OPEN_INLINE > 0)

// The state of a write.
@(private)
Writing :: struct {
	out:         ^write.Out,
	w:           ^write.Tree,
	doc:         ^tape.Document,
	stack:       [^]Open_Frame,
	stack_n:     int,
	stack_held:  int,
	width:       int, // bytes of indent a level
	fill:        u64, // eight bytes of indent
	xml:         bool, // the document is a real XML read, whose names/texts/attributes/instructions are XML's own
	raw_xml:     bool, // `xml` and `doc.flags` has neither `.Held` nor `.Tolerated`, so decode-free strings copy verbatim
	has_misc:    bool, // `doc.present` holds comments or processing instructions
	has_doctype: bool, // a prolog `<!DOCTYPE ...>` has already been emitted
	open:        bool, // a start tag is written but for its `>`
	wrote:       bool,
	pretty:      bool, // the text is indented
	ascii:       bool, // escape non-ASCII code points as `&#x...;`
}

@(private)
write_out :: proc(out: ^write.Out, doc: ^tape.Document, spec: u8, opts: Write_Options, allocator: runtime.Allocator) -> (tape.Facts, write.Error) {
	return write_out_mode(out, doc, spec, opts, allocator, false)
}

@(private = "file")
write_out_materialized :: proc(out: ^write.Out, doc: ^tape.Document, spec: u8, opts: Write_Options, allocator: runtime.Allocator) -> (tape.Facts, write.Error) {
	return write_out_mode(out, doc, spec, opts, allocator, true)
}

@(private = "file")
write_out_mode :: proc(out: ^write.Out, doc: ^tape.Document, spec: u8, opts: Write_Options, allocator: runtime.Allocator, force_escaped: bool) -> (tape.Facts, write.Error) {
	if e := write_check(spec, opts); e != nil {
		return {}, e
	}
	w: write.Tree
	frames: write.Tree_Frames = ---
	x := doc.format == &FORMATS[.Xml]
	if e := write.tree_start(&w, doc, opts, HELD, allocator, frames[:]); e != nil {
		return {}, e
	}
	if doc.nodes[opts.node].kind != .Object || tape.child_count(doc, opts.node, doc.nodes[opts.node]) != 1 {
		w.err = write.Refused{opts.node, .No_Spelling}
	} else {
		width, fill := int(opts.indent), u64(0x2020202020202020)
		if opts.tab {
			width, fill = 1, 0x0909090909090909
		}
		inline_stack: [OPEN_INLINE]Open_Frame = ---
		s := Writing{
			out = out, w = &w, doc = doc,
			stack = &inline_stack[0], stack_held = OPEN_INLINE,
			width = width, fill = fill,
			xml = x, raw_xml = x && !force_escaped && !opts.ascii && doc.flags & {.Held, .Tolerated} == {},
			has_misc = doc.present & (tape.COMMENTS + {.Instruction, .Instruction_Foot}) != {},
			pretty = !write.compact(opts),
			ascii = opts.ascii,
		}
		defer hook.free_stack(s.stack, s.stack_held, OPEN_INLINE, allocator)
		facts, tables := write.tree_facts(&w), write.tree_tables(&w)
		if force_escaped || opts.ascii || (!x && facts) {
			if s.pretty {
				write_steps_for(&s, facts, tables, true, true)
			} else {
				write_steps_for(&s, facts, tables, false, true)
			}
		} else if s.pretty {
			write_steps_for(&s, facts, tables, true, false)
		} else {
			write_steps_for(&s, facts, tables, false, false)
		}
	}
	dropped := write.tree_end(&w)
	if w.err == nil {
		w.err = out.err
	}
	return dropped, w.err
}

@(private = "file")
write_steps_for :: proc(s: ^Writing, facts, tables: bool, $PRETTY, $ESCAPED: bool) {
	switch {
	case facts && tables: write_steps(s, true, true, PRETTY, ESCAPED)
	case facts:           write_steps(s, true, false, PRETTY, ESCAPED)
	case tables:          write_steps(s, false, true, PRETTY, ESCAPED)
	case:                 write_steps(s, false, false, PRETTY, ESCAPED)
	}
}

@(private = "file")
push_open :: #force_inline proc(s: ^Writing, frame: Open_Frame) -> bool #no_bounds_check {
	if s.stack_n == s.stack_held {
		if err := hook.grow_stack(&s.stack, &s.stack_held, OPEN_INLINE, s.w.allocator); err != nil {
			s.w.err = err
			return false
		}
	}
	s.stack[s.stack_n] = frame
	s.stack_n += 1
	return true
}

// Refuses a `spec` XML does not have and the options XML writes no text under.
@(private)
write_check :: proc "contextless" (spec: u8, opts: Write_Options) -> Write_Error {
	return write.check_options(spec, u8(max(Spec)), opts, {.Indent, .Ascii, .Node})
}

@(private = "file")
fail :: proc(w: ^write.Tree, at: tape.Node_Index) {
	if w.err == nil {
		w.err = write.Refused{at, .No_Spelling}
	}
}

// Closes a start tag still open and, in indented text, starts a line at `level`.
@(private)
begin :: #force_inline proc(s: ^Writing, level: int, pretty: bool, $MAY_PRETTY: bool) {
	if s.open {
		write.put_byte(s.out, '>')
		s.open = false
	}
	when MAY_PRETTY {
		if pretty && s.wrote {
			write.line_indent(s.out, s.width, s.fill, level)
		}
	}
	s.wrote = true
}

@(private)
put_str :: #force_inline proc(out: ^write.Out, s: string) {
	write.put(out, transmute([]u8)s)
}

// Reserves `n <= write.ROOM_MAX` contiguous bytes in `out`. The `p == nil` check stays off the fast path so
// OOM and sink errors are handled safely without adding a branch per leaf or close tag.
@(private)
xml_room :: #force_inline proc(out: ^write.Out, n: int) -> (p: [^]u8, ok: bool) #no_bounds_check {
	if intrinsics.expect(out.size - out.cursor >= n, true) {
		return out.buf[out.cursor:], true
	}
	p = write.room(out, n)
	return p, p != nil
}

// Writes `</name>` in a single `room` reservation when `len(name) + 3 <= write.ROOM_MAX`.
@(private = "file")
put_close_tag :: #force_inline proc(out: ^write.Out, w: ^write.Tree, name_node: tape.Node_Index, cell := false) #no_bounds_check {
	name: string
	if cell {
		name, _ = write.text_of_token(w, w.cell)
	} else {
		name, _ = write.text_of(w, name_node)
	}
	n := len(name)
	if n + 3 <= write.ROOM_MAX {
		p, ok := xml_room(out, n + 3)
		if !ok {
			w.err = out.err
			return
		}
		p[0], p[1] = '<', '/'
		intrinsics.mem_copy_non_overlapping(p[2:], raw_data(name), n)
		p[2 + n] = '>'
		out.cursor += n + 3
		return
	}
	put_str(out, "</")
	put_str(out, name)
	write.put_byte(out, '>')
}

// Writes `<name/>` in one room reservation when it fits.
@(private = "file")
put_empty_tag :: #force_inline proc(out: ^write.Out, name: string) #no_bounds_check {
	n := len(name)
	if n + 3 <= write.ROOM_MAX {
		p, ok := xml_room(out, n + 3)
		if !ok {
			return
		}
		p[0] = '<'
		intrinsics.mem_copy_non_overlapping(p[1:], raw_data(name), n)
		p[1 + n], p[2 + n] = '/', '>'
		out.cursor += n + 3
		return
	}
	write.put_byte(out, '<')
	put_str(out, name)
	put_str(out, "/>")
}

@(private = "file")
emit_open_tag :: #force_inline proc(s: ^Writing, attr_buf: ^[dynamic]u8, name: string, facts: []tape.Fact, $SELF_CLOSE, $FACTS, $ESCAPED: bool) -> bool {
	when FACTS {
		when ESCAPED {
			if len(facts) > 0 {
				return put_open_and_attrs_escaped(s, attr_buf, name, facts, SELF_CLOSE, s.ascii)
			}
		} else {
			_ = attr_buf
			if s.xml && len(facts) > 0 {
				put_open_and_attrs(s, name, facts, SELF_CLOSE)
				return true
			}
		}
	} else {
		_ = attr_buf
		_ = facts
	}
	when SELF_CLOSE {
		put_empty_tag(s.out, name)
	} else {
		write.put_byte(s.out, '<')
		put_str(s.out, name)
	}
	return true
}

@(private = "file")
write_steps :: proc(s: ^Writing, $FACTS, $TABLES, $PRETTY, $ESCAPED: bool) {
	w, out, doc := s.w, s.out, s.doc
	attr_buf_ptr: ^[dynamic]u8
	when ESCAPED && FACTS {
		attr_buf: [dynamic]u8
		attr_buf.allocator = w.allocator
		defer delete(attr_buf)
		attr_buf_ptr = &attr_buf
	}
	for w.err == nil {
		step := write.tree_next(w, FACTS, TABLES)
		if step.kind == .Done {
			when PRETTY {
				if s.wrote && w.err == nil {
					write.put_byte(out, '\n')
				}
			}
			return
		}
		if step.kind == .Close {
			s.stack_n -= 1
			top := s.stack[s.stack_n]
			if top.root {
				if s.has_misc {
					emit_misc(s, step.facts, {.Comment_Foot, .Instruction_Foot}, 0, PRETTY, true, FACTS)
				}
				continue
			}
			if top.array {
				continue
			}
			feet := (s.has_misc && has_foot(step.facts)) when FACTS else false
			if s.open && !feet {
				put_str(out, "/>")
				s.open = false
			} else {
				if s.has_misc {
					emit_misc(s, step.facts, {.Comment_Foot, .Instruction_Foot}, top.level + 1, top.pretty, false, FACTS)
				}
				begin(s, top.level, top.pretty, PRETTY)
				put_close_tag(out, w, top.name)
			}
			if s.has_misc {
				emit_misc(s, step.facts, {.Comment_Inline}, 0, false, false, FACTS)
			}
			continue
		}
		parent := s.stack[s.stack_n - 1] if s.stack_n > 0 else Open_Frame{}
		name_node := step.key if step.key != tape.NO_NODE else parent.name
		is_array := step.kind == .Open && w.nodes[step.node].kind == .Array
		if s.stack_n == 0 {
			emit_misc(s, step.facts, {.Comment, .Instruction, .Directive, .Doctype}, 0, PRETTY, false, FACTS)
			_ = push_open(s, Open_Frame{root = true, pretty = PRETTY, level = -1})
			continue
		}
		if is_array {
			if parent.array || parent.root || tape.child_count(doc, step.node, w.nodes[step.node]) <= 0 {
				fail(w, step.node)
				return
			}
			_ = push_open(s, Open_Frame{name = name_node, array = true, pretty = parent.pretty, level = parent.level})
			continue
		}
		is_cell := step.cell when TABLES else false
		name: string
		ok: bool
		if is_cell {
			name, ok = write.step_key_text(w, step, parent.name)
		} else {
			name, ok = write.text_of(w, name_node)
		}
		if !ok {
			return
		}
		fail_node := step.node if is_cell else name_node
		level := parent.level + 1
		if s.has_misc {
			emit_misc(s, step.facts, {.Comment, .Instruction}, level, parent.pretty, !step.first && !parent.text, FACTS)
		}
		if name == TEXT_KEY {
			if parent.root {
				fail(w, fail_node)
				return
			}
			begin(s, 0, false, false)
			text_ok := put_text_escaped(s, step.node, s.ascii) when ESCAPED else put_text(s, step.node)
			if step.kind == .Open || !text_ok {
				fail(w, step.node)
				return
			}
			continue
		}
		if !s.xml && !is_name(name) {
			fail(w, fail_node)
			return
		}
		begin(s, level, parent.pretty, PRETTY)
		when !ESCAPED {
			if step.kind == .Scalar && len(step.facts) == 0 && !write.in_scratch(w, name) && put_leaf(s, name, step.node) {
				continue
			}
		}
		if step.kind == .Scalar {
			feet := (s.has_misc && has_foot(step.facts)) when FACTS else false
			null := w.nodes[step.node].kind == .Null
			if null && !feet {
				if !emit_open_tag(s, attr_buf_ptr, name, step.facts, true, FACTS, ESCAPED) {
					fail(w, step.node)
					return
				}
				s.wrote = true
				if s.has_misc {
					emit_misc(s, step.facts, {.Comment_Inline}, 0, false, false, FACTS)
				}
				continue
			}
			if !emit_open_tag(s, attr_buf_ptr, name, step.facts, false, FACTS, ESCAPED) {
				fail(w, step.node)
				return
			}
			write.put_byte(out, '>')
			if !null {
				text_ok := put_text_escaped(s, step.node, s.ascii) when ESCAPED else put_text(s, step.node)
				if !text_ok {
					fail(w, step.node)
					return
				}
			}
			if s.has_misc {
				emit_misc(s, step.facts, {.Comment_Foot, .Instruction_Foot}, 0, false, false, FACTS)
			}
			put_close_tag(out, w, name_node, is_cell)
			if s.has_misc {
				emit_misc(s, step.facts, {.Comment_Inline}, 0, false, false, FACTS)
			}
			continue
		}
		if !emit_open_tag(s, attr_buf_ptr, name, step.facts, false, FACTS, ESCAPED) {
			fail(w, step.node)
			return
		}
		text := false
		when PRETTY || FACTS {
			if parent.pretty || FACTS {
				text = write.holds_text(w, step.node, s.xml)
				if w.err != nil {
					return
				}
			}
		}
		if !push_open(s, Open_Frame{name = name_node, level = level, pretty = parent.pretty && !text, text = text}) {
			return
		}
		s.open = true
	}
}
