// `simd` is unused when `kernel.NO_SIMD` is true, where clean-prefix scans run 8-byte SWAR loops.
#+vet !unused-imports
package xml

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "core:simd"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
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
Record_Framing :: write.Record_Framing
Refused :: write.Refused
Refusal :: write.Refusal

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
@(private)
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
			xml = x, raw_xml = x && !opts.ascii && doc.flags & {.Held, .Tolerated} == {},
			has_misc = doc.present & (tape.COMMENTS + {.Instruction, .Instruction_Foot}) != {},
			pretty = !write.compact(opts),
			ascii = opts.ascii,
		}
		defer hook.free_stack(s.stack, s.stack_held, OPEN_INLINE, allocator)
		facts, tables := write.tree_facts(&w), write.tree_tables(&w)
		if opts.ascii || (!x && facts) {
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
	if spec > u8(max(Spec)) {
		return tape.Bad_Option{"spec"}
	}
	if opts.format != nil || opts.sort_keys || opts.framing != .None || opts.grow_header || len(opts.header) > 0 {
		opt := "format" if opts.format != nil else "header" if len(opts.header) > 0 || opts.grow_header else "options"
		return tape.Bad_Option{opt}
	}
	return nil
}

@(private)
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

@(private)
emit_misc :: #force_inline proc(s: ^Writing, facts: []tape.Fact, kinds: tape.Facts, level: int, pretty, lead: bool, $FACTS: bool) {
	when FACTS {
		if len(facts) != 0 {
			put_misc(s, facts, kinds, level, pretty, lead)
		}
	}
}

// Writes `</name>` in a single `room` reservation when `len(name) + 3 <= write.ROOM_MAX`.
@(private)
put_close_tag :: #force_inline proc(out: ^write.Out, w: ^write.Tree, name_node: tape.Node_Index, cell := false) #no_bounds_check {
	name: string
	if cell {
		name, _ = write.text_of_token(w, w.cell)
	} else {
		name, _ = write.text_of(w, name_node)
	}
	n := len(name)
	if n + 3 <= write.ROOM_MAX {
		p := write.room(out, n + 3)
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

// Writes the facts among `facts` of the kinds `kinds`, each on a line at `level` when `pretty`: a comment as XML spells
// it and an instruction or declaration validated/normalized for XML 1.0 when not already read by XML. A comment that
// follows a sibling in compact text would read as the inline comment of that sibling, so `lead` puts it on a line of
// its own.
@(private)
put_misc :: proc(s: ^Writing, facts: []tape.Fact, kinds: tape.Facts, level: int, pretty, lead: bool) {
	for f in facts {
		if f.kind not_in kinds {
			continue
		}
		if f.kind in tape.COMMENTS {
			body, _ := write.comment_body(s.doc, f)
			if !comment_holds(body) {
				s.w.dropped += {f.kind}
				continue
			}
			begin(s, level, pretty, true)
			if lead && !pretty {
				write.put_byte(s.out, '\n')
			}
			put_str(s.out, "<!--")
			write.put(s.out, body)
			put_str(s.out, "-->")
			continue
		}
		span := tape.span_bytes(s.doc, f.lo, f.n)
		if s.xml {
			begin(s, level, pretty, true)
			if lead && !pretty {
				write.put_byte(s.out, '\n')
			}
			write.put(s.out, span)
			if f.kind == .Doctype {
				s.has_doctype = true
			}
			continue
		}
		#partial switch f.kind {
		case .Directive:
			if s.wrote || !valid_xml_declaration(span) {
				s.w.dropped += {.Directive}
				continue
			}
			begin(s, level, pretty, true)
			write.put(s.out, span)
		case .Doctype:
			if s.has_doctype {
				s.w.dropped += {.Doctype}
				continue
			}
			dt := parse_xml_doctype(s, span)
			if !dt.ok {
				s.w.dropped += {.Doctype}
				continue
			}
			s.has_doctype = true
			begin(s, level, pretty, true)
			if lead && !pretty {
				write.put_byte(s.out, '\n')
			}
			if len(dt.verbatim) > 0 {
				write.put(s.out, dt.verbatim)
			} else {
				put_str(s.out, "<!DOCTYPE ")
				write.put(s.out, dt.name)
				if len(dt.kw) > 0 {
					write.put_byte(s.out, ' ')
					put_str(s.out, dt.kw)
					write.put_byte(s.out, ' ')
					write.put(s.out, dt.first)
					if len(dt.second) > 0 {
						write.put_byte(s.out, ' ')
						write.put(s.out, dt.second)
					}
				}
				write.put_byte(s.out, '>')
			}
		case .Instruction, .Instruction_Foot:
			inner, ok := xml_pi_inner(span)
			if !ok {
				s.w.dropped += {f.kind}
				continue
			}
			begin(s, level, pretty, true)
			if lead && !pretty {
				write.put_byte(s.out, '\n')
			}
			put_str(s.out, "<?")
			write.put(s.out, inner)
			put_str(s.out, "?>")
		}
	}
}

@(private = "file")
valid_xml_declaration :: proc "contextless" (span: []u8) -> bool #no_bounds_check {
	if len(span) < 7 {
		return false
	}
	p := raw_data(span)
	end := intrinsics.ptr_offset(p, len(span))
	if !declares(p, end) {
		return false
	}
	next, kind, _, _, _ := declaration(p, end)
	return kind == .None && next == end
}

@(private = "file")
ascii_eq_ci :: proc "contextless" (a: [^]u8, word: string) -> bool #no_bounds_check {
	for i in 0 ..< len(word) {
		if a[i] | 0x20 != word[i] {
			return false
		}
	}
	return true
}

@(private = "file")
Xml_Doctype_Parts :: struct {
	verbatim: []u8,
	name:     []u8,
	kw:       string,
	first:    []u8,
	second:   []u8,
	ok:       bool,
}

@(private = "file")
parse_xml_doctype :: proc(s: ^Writing, span: []u8) -> Xml_Doctype_Parts #no_bounds_check {
	if len(span) < 11 || span[0] != '<' || span[1] != '!' || span[len(span) - 1] != '>' {
		return {}
	}
	base := raw_data(span)
	if !ascii_eq_ci(base[2:], "doctype") {
		return {}
	}
	end := intrinsics.ptr_offset(base, len(span) - 1)
	p := base[9:]
	ws := kernel.skip_ws(p, end)
	if ws == p || ws >= end {
		return {}
	}
	n, nf := name_end(ws, end)
	if nf != .None || n == ws {
		return {}
	}
	name := ws[:intrinsics.ptr_sub(n, ws)]
	q := kernel.skip_ws(n, end)
	if q == end {
		return {name = name, ok = true}
	}
	if q == n && q[0] != '[' {
		return {}
	}
	rem := intrinsics.ptr_sub(end, q)
	if rem >= 6 && (ascii_eq_ci(q, "system") || ascii_eq_ci(q, "public")) {
		is_public := q[0] | 0x20 == 'p'
		q2 := kernel.skip_ws(q[6:], end)
		if q2 == q[6:] || q2 >= end {
			return {}
		}
		after1, k1, _ := literal(q2, end, is_public)
		if k1 != .None {
			return {}
		}
		first := q2[:intrinsics.ptr_sub(after1, q2)]
		if !is_public {
			tail := kernel.skip_ws(after1, end)
			if tail == end {
				return {name = name, kw = "SYSTEM", first = first, ok = true}
			}
		} else {
			q3 := kernel.skip_ws(after1, end)
			if q3 == after1 || q3 >= end {
				return {}
			}
			after2, k2, _ := literal(q3, end, false)
			if k2 != .None {
				return {}
			}
			second := q3[:intrinsics.ptr_sub(after2, q3)]
			tail := kernel.skip_ws(after2, end)
			if tail == end {
				return {name = name, kw = "PUBLIC", first = first, second = second, ok = true}
			}
		}
	}
	// Fallback for DOCTYPE declarations carrying an XML internal subset (`[...]`).
	if string(span[:9]) == "<!DOCTYPE" {
		ctx := context
		w := Walk(hook.No_Hooks, false){base = base, allocator = s.w.allocator, ctx = &ctx, unread = true, expansion = max(u64), dtd_only = true}
		full_end := intrinsics.ptr_offset(base, len(span))
		r, _, kind, _ := doctype(&w, span, base, full_end, false)
		dtd_free(w.dtd)
		if kind == .None && r == full_end {
			return {verbatim = span, ok = true}
		}
	}
	return {}
}

// Extracts and validates the `<target>[<ws><data>]` interior of a non-XML processing instruction (`<?...?>` or HTML `<?...>`).
@(private = "file")
xml_pi_inner :: proc "contextless" (span: []u8) -> (inner: []u8, ok: bool) #no_bounds_check {
	if len(span) < 4 || span[0] != '<' || span[1] != '?' || span[len(span) - 1] != '>' {
		return nil, false
	}
	body_end := len(span) - 2 if span[len(span) - 2] == '?' else len(span) - 1
	inner = span[2:body_end]
	if len(inner) == 0 {
		return nil, false
	}
	p := raw_data(inner)
	end := intrinsics.ptr_offset(p, len(inner))
	t, nf, colon := name_end_colon(p, end)
	if nf != .None || colon || t == p {
		return nil, false
	}
	tlen := intrinsics.ptr_sub(t, p)
	if tlen == 3 && p[0] | 0x20 == 'x' && p[1] | 0x20 == 'm' && p[2] | 0x20 == 'l' {
		return nil, false
	}
	if t == end {
		return inner, true
	}
	if !kernel.is_ws(t[0]) {
		return nil, false
	}
	prev := u8(0)
	for q := t; q < end; {
		c := q[0]
		if c >= 0x80 {
			nq, k := spell.utf8_char(q, end)
			if k != .None || (c == 0xef && non_char(q, end)) {
				return nil, false
			}
			prev = 0
			q = nq
			continue
		}
		if c < 0x20 && c != '\t' && c != '\n' && c != '\r' {
			return nil, false
		}
		if prev == '?' && c == '>' {
			return nil, false
		}
		prev = c
		q = q[1:]
	}
	return inner, true
}

// Whether `body` can stand in an XML comment: valid UTF-8, no U+FFFE/U+FFFF noncharacter, no `--`, no trailing `-`,
// and no control character but tab and the line ends.
@(private)
comment_holds :: proc "contextless" (body: []u8) -> bool #no_bounds_check {
	prev := u8(0)
	p := raw_data(body)
	end := intrinsics.ptr_offset(p, len(body))
	for i := 0; i < len(body); {
		c := body[i]
		if c >= 0x80 {
			q, kind := spell.utf8_char(p[i:], end)
			if kind != .None || c == 0xef && non_char(p[i:], end) {
				return false
			}
			prev = 0
			i = intrinsics.ptr_sub(q, p)
			continue
		}
		if c < 0x20 && c != '\t' && c != '\n' && c != '\r' || c == '-' && prev == '-' {
			return false
		}
		prev = c
		i += 1
	}
	return prev != '-'
}

// Whether `facts` hold a comment or instruction that ends its element.
@(private)
has_foot :: proc "contextless" (facts: []tape.Fact) -> bool {
	for f in facts {
		if f.kind == .Comment_Foot || f.kind == .Instruction_Foot {
			return true
		}
	}
	return false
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

@(private)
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

// Writes `<name/>` in one room reservation when it fits.
@(private = "file")
put_empty_tag :: #force_inline proc(out: ^write.Out, name: string) #no_bounds_check {
	n := len(name)
	if n + 3 <= write.ROOM_MAX {
		p := write.room(out, n + 3)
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

// Extracts `(name, value, quote)` for an XML `.Attribute` fact, avoiding `tape.attribute` and `index_byte` scans on
// direct `name="value"` source spans.
@(private = "file")
attr_write_parts :: #force_inline proc "contextless" (doc: ^tape.Document, src: []u8, f: tape.Fact, raw_src: bool) -> (aname, avalue: []u8, quote: u8) #no_bounds_check {
	quote = '"'
	if raw_src {
		span := src[f.lo:][:f.n]
		sp := int(f.spelling)
		if sp + 3 <= len(span) && span[sp] == '=' {
			q := span[sp + 1]
			if (q == '"' || q == '\'') && span[len(span) - 1] == q {
				aname, avalue = span[:sp], span[sp + 2 : len(span) - 1]
				if q == '\'' && kernel.index_byte(avalue, '"') >= 0 {
					quote = '\''
				}
				return
			}
		}
	}
	name_tok, val_tok := tape.attribute(doc, f)
	aname = tape.span_bytes(doc, name_tok.lo, name_tok.n)
	avalue = tape.span_bytes(doc, val_tok.lo, val_tok.n)
	if kernel.index_byte(avalue, '"') >= 0 {
		quote = '\''
	}
	return
}

// Writes `<name` followed by every `.Attribute` fact in `facts` as ` attr="val"`, and `/>` when `self_close` is true,
// batching output directly into `out.buf` to minimize per-attribute room checks and byte calls.
@(private)
put_open_and_attrs :: proc(s: ^Writing, name: string, facts: []tape.Fact, self_close: bool) #no_bounds_check {
	out, doc := s.out, s.doc
	raw_src, src := s.raw_xml, doc.src
	if len(name) + 1 <= write.ROOM_MAX {
		p := write.room(out, len(name) + 1)
		p[0] = '<'
		intrinsics.mem_copy_non_overlapping(p[1:], raw_data(name), len(name))
		out.cursor += len(name) + 1
	} else {
		write.put_byte(out, '<')
		put_str(out, name)
	}
	cur, cap_n, buf := out.cursor, out.size, out.buf
	for f in facts {
		if f.kind != .Attribute {
			continue
		}
		aname, avalue, quote := attr_write_parts(doc, src, f, raw_src)
		need := 4 + len(aname) + len(avalue)
		if cur + need > cap_n {
			out.cursor = cur
			if need <= write.ROOM_MAX {
				_ = write.room(out, need)
				cur, cap_n, buf = out.cursor, out.size, out.buf
			} else {
				write.put_byte(out, ' ')
				write.put(out, aname)
				write.put_byte(out, '=')
				write.put_byte(out, quote)
				write.put(out, avalue)
				write.put_byte(out, quote)
				cur, cap_n, buf = out.cursor, out.size, out.buf
				continue
			}
		}
		dst := buf[cur:]
		dst[0] = ' '
		intrinsics.mem_copy_non_overlapping(dst[1:], raw_data(aname), len(aname))
		off := 1 + len(aname)
		dst[off], dst[off + 1] = '=', quote
		intrinsics.mem_copy_non_overlapping(dst[off + 2:], raw_data(avalue), len(avalue))
		dst[off + 2 + len(avalue)] = quote
		cur += need
	}
	if self_close {
		if cur + 2 <= cap_n {
			buf[cur], buf[cur + 1] = '/', '>'
			out.cursor = cur + 2
			return
		}
		out.cursor = cur
		put_str(out, "/>")
		return
	}
	out.cursor = cur
}

@(private = "file", cold)
put_xml_hex_ref :: #force_no_inline proc(out: ^write.Out, r: rune) #no_bounds_check {
	buf: [12]u8 = ---
	v := u32(r)
	n := 0
	for {
		d := u8(v & 0xF)
		buf[11 - n] = '0' + d if d < 10 else 'a' + (d - 10)
		n += 1
		v >>= 4
		if v == 0 {
			break
		}
	}
	buf[11 - n] = 'x'; n += 1
	buf[11 - n] = '#'; n += 1
	buf[11 - n] = '&'; n += 1
	p := write.room(out, n + 1)
	if p != nil {
		intrinsics.mem_copy_non_overlapping(p, &buf[12 - n], n)
		p[n] = ';'
		out.cursor += n + 1
	}
}

@(private, cold)
put_xml_escaped :: #force_no_inline proc(out: ^write.Out, text: string, attr: bool, quote: u8, ascii: bool) -> bool {
	b := transmute([]u8)text
	run := 0
	for i := 0; i < len(b); {
		c := b[i]
		if c >= 0x80 {
			r, size := utf8.decode_rune_in_string(text[i:])
			if (r == utf8.RUNE_ERROR && size <= 1) || r == 0xFFFE || r == 0xFFFF {
				return false
			}
			if ascii {
				if i > run {
					write.put(out, b[run:i])
				}
				put_xml_hex_ref(out, r)
				i += size
				run = i
				continue
			}
			i += size
			continue
		}
		ref: string
		switch c {
		case '&':
			ref = "&amp;"
		case '<':
			ref = "&lt;"
		case '>':
			ref = "&gt;"
		case '\r':
			ref = "&#13;"
		case '\t':
			if attr {
				ref = "&#9;"
			} else {
				i += 1
				continue
			}
		case '\n':
			if attr {
				ref = "&#10;"
			} else {
				i += 1
				continue
			}
		case '"':
			if attr && quote == '"' {
				ref = "&quot;"
			} else {
				i += 1
				continue
			}
		case '\'':
			if attr && quote == '\'' {
				ref = "&apos;"
			} else {
				i += 1
				continue
			}
		case:
			if c < 0x20 {
				return false
			}
			i += 1
			continue
		}
		if i > run {
			write.put(out, b[run:i])
		}
		write.put(out, transmute([]u8)ref)
		i += 1
		run = i
	}
	if run < len(b) {
		write.put(out, b[run:])
	}
	return true
}

@(private = "file")
decode_attr_token :: proc(doc: ^tape.Document, tok: tape.Token, dst: []u8) -> (string, bool) {
	if !tape.text_decodes(tok) && .Held not_in doc.flags {
		return string(doc.src[tok.lo:][:tok.n]), true
	}
	return tape.node_text(doc, tok, dst)
}

@(private = "file")
is_attr_name :: proc "contextless" (s: string) -> bool {
	if is_name(s) {
		return true
	}
	if len(s) > 4 && s[:4] == "xml:" {
		return is_name(s[4:])
	}
	if len(s) > 6 && s[:6] == "xmlns:" {
		return is_name(s[6:])
	}
	return false
}

@(private = "file", cold)
put_open_and_attrs_escaped :: #force_no_inline proc(s: ^Writing, attr_buf: ^[dynamic]u8, name: string, facts: []tape.Fact, self_close, ascii: bool) -> bool {
	out, doc := s.out, s.doc
	write.put_byte(out, '<')
	put_str(out, name)
	has_xmlns := false
	xmlns_known: Maybe(tape.Known_Namespace)
	has_ns := false
	ns_val: tape.Known_Namespace
	for f in facts {
		#partial switch f.kind {
		case .Namespace:
			if f.spelling <= u16(max(tape.Known_Namespace)) {
				has_ns = true
				ns_val = tape.Known_Namespace(f.spelling)
			} else {
				s.w.dropped += {.Namespace}
			}
			continue
		case .Doctype, .Directive:
			// Prolog-only facts attached to a non-root element cannot be spelled in XML.
			s.w.dropped += {f.kind}
			continue
		case .Attribute:
		case:
			continue
		}
		kt, vt := tape.attribute(doc, f)
		nroom := max(tape.text_room(doc, kt), int(kt.n))
		vroom := max(tape.text_room(doc, vt), int(vt.n))
		if len(attr_buf^) < nroom + vroom {
			if aerr := resize(attr_buf, max(nroom + vroom, 256)); aerr != nil {
				s.w.err = aerr
				return false
			}
		}
		aname, nok := decode_attr_token(doc, kt, attr_buf[:nroom])
		aval, vok := decode_attr_token(doc, vt, attr_buf[nroom:])
		if !nok || !vok {
			return false
		}
		if !s.xml && !is_attr_name(aname) {
			return false
		}
		if aname == "xmlns" {
			has_xmlns = true
			xmlns_known = nil
			for kn in tape.Known_Namespace {
				if aval == tape.KNOWN_NAMESPACES[kn] {
					xmlns_known = kn
					break
				}
			}
		}
		write.put_byte(out, ' ')
		put_str(out, aname)
		put_str(out, `="`)
		if !put_xml_escaped(out, aval, true, '"', ascii) {
			return false
		}
		write.put_byte(out, '"')
	}
	if has_ns {
		if !has_xmlns {
			put_str(out, ` xmlns="`)
			put_str(out, tape.KNOWN_NAMESPACES[ns_val])
			write.put_byte(out, '"')
		} else if kn, ok := xmlns_known.?; !ok || kn != ns_val {
			s.w.dropped += {.Namespace}
		}
	}
	if self_close {
		put_str(out, "/>")
	}
	return true
}

@(private = "file", cold)
put_text_escaped :: #force_no_inline proc(s: ^Writing, at: tape.Node_Index, ascii: bool) -> bool {
	out, w := s.out, s.w
	s.wrote = true
	buf: [write.NUMBER_ROOM]u8 = ---
	if w.nodes[at].kind == .Bytes {
		encoded, ok := write.bytes_base64(w, at)
		if !ok {
			return false
		}
		write.put(out, transmute([]u8)encoded)
		return true
	}
	text, ok := scalar_text(w, at, &buf)
	if !ok {
		return false
	}
	return put_xml_escaped(out, text, false, 0, ascii)
}

// The text of the scalar at `at` as the walk reads it, in `buf` or the walk's scratch. False for a scalar that is not
// written as text of its own, and with `w.err` set when memory is refused.
@(private)
scalar_text :: #force_inline proc(w: ^write.Tree, at: tape.Node_Index, buf: ^[write.NUMBER_ROOM]u8) -> (s: string, ok: bool) {
	#partial switch w.nodes[at].kind {
	case .True:
		return "true", true
	case .False:
		return "false", true
	case .Number:
		return write.number_text(w, at, buf)
	case .String, .Plain:
		return write.text_of(w, at)
	}
	return "", false
}

// Whether node `at` is an XML text node whose source bytes already passed XML validation with no decoding needed, so
// they hold no `<`, `&`, CR, control byte, `]]>` or U+FFFE/U+FFFF noncharacter and can be copied verbatim.
@(private)
is_raw_xml_text :: #force_inline proc "contextless" (s: ^Writing, node: tape.Node) -> bool {
	return s.raw_xml && node.kind == .String && node.spelling & tape.SPELLING_DECODE == 0
}

// Writes the element `<name>text</name>` whole when the scalar at `at` has a text with nothing to escape that fits one
// room of the output, with one copy per part. Returns false, having written nothing, for any other.
// Invariant: `total + 16 <= write.ROOM_MAX` guarantees `p` has room for `total` bytes.
@(private)
put_leaf :: #force_inline proc(s: ^Writing, name: string, at: tape.Node_Index) -> bool #no_bounds_check {
	buf: [write.NUMBER_ROOM]u8 = ---
	text, ok := scalar_text(s.w, at, &buf)
	n := len(name)
	total := 2 * n + len(text) + 5
	raw := is_raw_xml_text(s, s.w.nodes[at])
	if !ok || total + 16 > write.ROOM_MAX {
		return false
	}
	p := write.room(s.out, total + 16)
	p[0] = '<'
	intrinsics.mem_copy_non_overlapping(p[1:], raw_data(name), n)
	p[1 + n] = '>'
	if raw {
		intrinsics.mem_copy_non_overlapping(p[2 + n:], raw_data(text), len(text))
	} else if !xml_copy_clean(p[2 + n:], transmute([]u8)text) {
		return false
	}
	q := p[2 + n + len(text):]
	q[0], q[1] = '<', '/'
	intrinsics.mem_copy_non_overlapping(q[2:], raw_data(name), n)
	q[2 + n] = '>'
	s.out.cursor += total
	s.wrote = true
	return true
}

// Writes the text of the scalar at `at`, `&`, `<`, `>` and a carriage return as references. False for a number with no
// text, a control character or U+FFFE/U+FFFF noncharacter that XML forbids, or with `w.err` set when memory is refused.
@(private)
put_text :: proc(s: ^Writing, at: tape.Node_Index) -> bool {
	out, w := s.out, s.w
	s.wrote = true
	buf: [write.NUMBER_ROOM]u8 = ---
	node := w.nodes[at]
	if node.kind == .Bytes {
		encoded, ok := write.bytes_base64(w, at)
		if !ok {
			return false
		}
		write.put(out, transmute([]u8)encoded)
		return true
	}
	text, ok := scalar_text(w, at, &buf)
	if !ok {
		return false
	}
	if is_raw_xml_text(s, node) {
		write.put(out, transmute([]u8)text)
		return true
	}
	b := transmute([]u8)text
	for len(b) > 0 {
		clean := xml_clean_prefix(b)
		write.put(out, b[:clean])
		if clean == len(b) {
			break
		}
		c := b[clean]
		if c == 0xef {
			if non_char(raw_data(b[clean:]), intrinsics.ptr_offset(raw_data(b), len(b))) {
				return false
			}
			write.put_byte(out, c)
			b = b[clean + 1:]
			continue
		}
		ref: string
		switch c {
		case '&': ref = "&amp;"
		case '<': ref = "&lt;"
		case '>': ref = "&gt;"
		case '\r': ref = "&#13;"
		case:
			return false
		}
		write.put(out, transmute([]u8)ref)
		b = b[clean + 1:]
	}
	return true
}

// XML text escape table: `&`, `<`, `>`, `0xEF` (U+FFFE/U+FFFF lead), and control bytes other than `\t` and `\n`.
@(private = "file", rodata)
XML_ESCAPED := [256]bool{0 ..< 9 = true, 11 ..< 32 = true, '&' = true, '<' = true, '>' = true, 0xEF = true}

// Conservative 8-byte SWAR check for XML-escaped bytes (also flags `\t`/`\n`, refined by scalar tail).
@(private = "file")
xml_word_hits :: #force_inline proc "contextless" (x: u64) -> bool {
	ONES :: u64(0x0101010101010101)
	HIGH :: u64(0x8080808080808080)
	has_zero :: #force_inline proc "contextless" (x: u64) -> u64 {
		return (x - ONES) & ~x & HIGH
	}
	small := (x - 0x20 * ONES) & ~x & HIGH
	return small | has_zero(x ~ '&' * ONES) | has_zero(x ~ '<' * ONES) | has_zero(x ~ '>' * ONES) | has_zero(x ~ 0xEF * ONES) != 0
}

when !kernel.NO_SIMD {
	@(private = "file")
	Xml_Lanes16 :: #simd[16]u8

	@(private = "file")
	xml_hits :: #force_inline proc "contextless" (v: Xml_Lanes16) -> bool {
		control := simd.lanes_lt(v, Xml_Lanes16(0x20))
		plain := simd.lanes_eq(v, Xml_Lanes16('\t')) | simd.lanes_eq(v, Xml_Lanes16('\n'))
		return kernel.any_lane16(simd.bit_and_not(control, plain) | simd.lanes_eq(v, Xml_Lanes16('&')) | simd.lanes_eq(v, Xml_Lanes16('<')) | simd.lanes_eq(v, Xml_Lanes16('>')) | simd.lanes_eq(v, Xml_Lanes16(0xEF)))
	}
}

// Longest prefix of `b` with no byte in `XML_ESCAPED`. Invariant: all loads stay within `b[0 ..< len(b)]`.
@(private = "file", require_results)
xml_clean_prefix :: proc "contextless" (b: []u8) -> int #no_bounds_check {
	p := raw_data(b)
	i := 0
	when !kernel.NO_SIMD {
		for ; i + 16 <= len(b); i += 16 {
			if xml_hits(kernel.load16(p[i:])) {
				break
			}
		}
		if i < len(b) {
			if len(b) >= 16 {
				if i + 16 > len(b) && !xml_hits(kernel.load16(p[len(b) - 16:])) {
					return len(b)
				}
			} else if len(b) >= 8 {
				if !xml_word_hits(kernel.load8(p)) && !xml_word_hits(kernel.load8(p[len(b) - 8:])) {
					return len(b)
				}
			}
		}
	} else {
		for ; i + 8 <= len(b); i += 8 {
			if xml_word_hits(kernel.load8(p[i:])) {
				break
			}
		}
		if i < len(b) && len(b) >= 8 && i + 8 > len(b) && !xml_word_hits(kernel.load8(p[len(b) - 8:])) {
			return len(b)
		}
	}
	for ; i < len(b); i += 1 {
		if XML_ESCAPED[p[i]] {
			break
		}
	}
	return i
}

// Copies `b` into `dst[0 ..< len(b)]` and returns whether it holds no byte in `XML_ESCAPED`. Invariant: `dst` fits `len(b)`.
@(private = "file", require_results)
xml_copy_clean :: proc "contextless" (dst: [^]u8, b: []u8) -> bool #no_bounds_check {
	p := raw_data(b)
	n := len(b)
	when !kernel.NO_SIMD {
		if n >= 16 {
			i := 0
			for ; i + 16 <= n; i += 16 {
				v := kernel.load16(p[i:])
				kernel.store16(dst[i:], v)
				if xml_hits(v) {
					return false
				}
			}
			if i < n {
				v := kernel.load16(p[n - 16:])
				kernel.store16(dst[n - 16:], v)
				if xml_hits(v) {
					return false
				}
			}
			return true
		}
		if n >= 8 {
			a, z := kernel.load8(p), kernel.load8(p[n - 8:])
			intrinsics.unaligned_store((^u64le)(dst), u64le(a))
			intrinsics.unaligned_store((^u64le)(dst[n - 8:]), u64le(z))
			if !xml_word_hits(a) && !xml_word_hits(z) {
				return true
			}
		}
		for i in 0 ..< n {
			if XML_ESCAPED[p[i]] {
				return false
			}
			dst[i] = p[i]
		}
		return true
	} else {
		i := 0
		if n >= 8 {
			hit := false
			for ; i + 8 <= n; i += 8 {
				w := kernel.load8(p[i:])
				intrinsics.unaligned_store((^u64le)(dst[i:]), u64le(w))
				if xml_word_hits(w) {
					hit = true
					break
				}
			}
			if !hit {
				if i == n {
					return true
				}
				w := kernel.load8(p[n - 8:])
				intrinsics.unaligned_store((^u64le)(dst[n - 8:]), u64le(w))
				if !xml_word_hits(w) {
					return true
				}
			}
		}
		for ; i < n; i += 1 {
			if XML_ESCAPED[p[i]] {
				return false
			}
			dst[i] = p[i]
		}
		return true
	}
}

// Whether `s` is an XML NCName that a non-XML key can spell (valid XML 1.0 Name with no colons/unbound prefixes).
@(private)
is_name :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	p := raw_data(s)
	end := intrinsics.ptr_offset(p, len(s))
	q, fault, colon := name_end_colon(p, end)
	return fault == .None && q == end && !colon
}
