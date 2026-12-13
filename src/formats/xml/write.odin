package xml

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "core:strings"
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
// text with a control character. Passing `Xml_Options{root = name}` wraps any value (including scalars, arrays, and
// 0- or multi-key objects) in a synthetic `<name>...</name>` element. `sort_keys` and `framing` are `Bad_Option`.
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

// Writes an XML element subtree at `node` under QName `qname` (used internally by XInclude XPointer extraction).
// Unlike public `Xml_Options.root`, accepts namespace-prefixed QNames (`ns:item`) and omits outer sibling comments.
@(private)
write_xpointer_element :: proc(doc: ^tape.Document, node: tape.Node_Index, qname: string, allocator: runtime.Allocator) -> (text: []u8, err: Write_Error) {
	text, _, err = write.to_buffer_raw(doc, u8(Spec.Xml), {node = node, format = tape.Xml_Options{root = qname}}, allocator, write_out_xpointer)
	return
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
// procedure, which `writer_end` returns. `opts.node` and `opts.framing` are `Bad_Option`, and so are options `write`
// refuses (`Xml_Options{root = ...}` is accepted).
@(require_results)
writer_start :: proc(w: ^Writer, spec := Spec.Xml, opts := Write_Options{}, sink := io.Writer{}, allocator := context.allocator) -> Write_Error {
	write_check_flags(u8(spec), opts, {.Indent, .Ascii, .Xml_Format}) or_return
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

@(private = "file")
Frame_Flag :: enum u8 {
	Array,
	Root,
	Synthetic_Root,
	Pretty,
	Text, // the element holds text, so a line end between its children is text
}

@(private = "file")
Frame_Flags :: bit_set[Frame_Flag; u8]

// An open container of the walk: the node whose key names its elements, what it is, and for an element the level its
// tag stands at and whether its children go each on a line of their own.
@(private)
Open_Frame :: struct {
	custom_name: string, // synthetic element name (`Xml_Options.root` or `"item"` for wrapped root arrays)
	level:       int,
	name:        tape.Node_Index,
	flags:       Frame_Flags,
}
when size_of(rawptr) == 8 {
	#assert(size_of(Open_Frame) == 32)
}

// An `@name` object member materialized as an XML attribute. `name_lo`/`name_n` index `write_steps`'s name pool.
@(private)
Xml_Attr :: struct {
	name_lo: u32,
	name_n:  u32,
	node:    tape.Node_Index,
}

@(private)
attr_name :: #force_inline proc "contextless" (names: []u8, a: Xml_Attr) -> string #no_bounds_check {
	return string(names[a.name_lo:][:a.name_n])
}

// Fast raw pre-check: whether object `obj` might hold `@attr` members or (when `check_mixed`) a `#text` array
// that could trigger lossy mixed-content refusal. Held/partial docs and decode-spelled keys return true.
@(private = "file")
obj_might_have_at_or_text :: proc(s: ^Writing, obj: tape.Node_Index, check_mixed: bool) -> bool #no_bounds_check {
	doc := s.doc
	if .Held in doc.flags || doc.partial != nil {
		return true
	}
	end := tape.node_after(doc, obj)
	for k := obj + 1; k < end; {
		kn := doc.nodes[k]
		val := tape.node_after(doc, k)
		if tape.is_text_key(kn) {
			if check_mixed && doc.nodes[val].kind == .Array {
				return true
			}
		} else if kn.n > 0 {
			if (kn.kind != .String && kn.kind != .Plain) || kn.spelling & tape.SPELLING_DECODE != 0 {
				return true
			}
			if kn.lo < u64(len(doc.src)) {
				c := doc.src[kn.lo]
				if c == '@' || (check_mixed && c == '#' && doc.nodes[val].kind == .Array) {
					return true
				}
			}
		}
		k = tape.node_after(doc, val)
	}
	return false
}

// Single-pass scan over object `obj`: collects `@name` members into `names`/`attrs` in source order (refusing
// bare `@` and duplicate `@name`) and, for non-XML without `allow_mixed`, refuses lossy mixed-content projections
// (two or more `#text` runs alongside child elements). Returns `ran = false` when the raw pre-check skipped decoding.
@(private = "file")
scan_elem_object :: proc(s: ^Writing, obj: tape.Node_Index, names: ^[dynamic]u8, attrs: ^[dynamic]Xml_Attr) -> (ran: bool, ok: bool) {
	if obj == tape.NO_NODE || uint(obj) >= uint(len(s.doc.nodes)) || s.doc.nodes[obj].kind != .Object {
		return false, true
	}
	check_mixed := !s.xml && !s.allow_mixed
	if !obj_might_have_at_or_text(s, obj, check_mixed) {
		return false, true
	}
	r := tape.Reader{doc = s.doc}
	it, p, err := tape.children(r, obj, s.w.allocator, .Group)
	if err != nil {
		s.w.err = err
		return true, false
	}
	if p != .Found {
		return true, true
	}
	defer tape.destroy_children(&it)
	pair_start := len(attrs^)
	text_runs, children := 0, 0
	for {
		k, v, kp := tape.next_child(r, &it, .Group)
		if kp != .Found {
			break
		}
		text, tok := write.text_of(s.w, k)
		if !tok {
			fail(s.w, k)
			return true, false
		}
		if text == TEXT_KEY {
			if check_mixed && s.doc.nodes[v].kind == .Array {
				n, np, nerr := tape.length(r, v, s.w.allocator)
				if nerr != nil {
					s.w.err = nerr
					return true, false
				}
				if np == .Found && n > 1 {
					text_runs = max(text_runs, n)
				}
			}
		} else if len(text) > 0 && text[0] == '@' {
			if len(text) < 2 {
				fail(s.w, k)
				return true, false
			}
			name := text[1:]
			// Duplicate `@name` members would emit invalid XML (`<a x="1" x="2"/>`); refuse like other bad attributes.
			for prev in attrs^[pair_start:] {
				if attr_name(names^[:], prev) == name {
					fail(s.w, v)
					return true, false
				}
			}
			if u64(len(names^)) > u64(max(u32)) || u64(len(name)) > u64(max(u32)) {
				s.w.err = .Out_Of_Memory
				return true, false
			}
			lo := len(names^)
			if _, aerr := append(names, ..transmute([]u8)name); aerr != nil {
				s.w.err = aerr
				return true, false
			}
			if _, aerr := append(attrs, Xml_Attr{name_lo = u32(lo), name_n = u32(len(name)), node = v}); aerr != nil {
				s.w.err = aerr
				return true, false
			}
		} else {
			children += 1
		}
	}
	if check_mixed && text_runs > 1 && children > 0 {
		fail(s.w, obj)
		return true, false
	}
	return true, true
}

// The facts XML writes of any document holding them.
@(private = "file")
HELD :: FACTS

// Open-container stack levels kept inline before spilling to the write's allocator.
@(private = "file")
OPEN_INLINE :: 64
#assert(OPEN_INLINE > 0)

// One `xmlns:<prefix>` binding declared on an open non-XML element being written.
@(private)
Write_Ns :: struct {
	prefix: string,
	depth:  int,
}

// The state of a write.
@(private)
Writing :: struct {
	out:             ^write.Out,
	w:               ^write.Tree,
	doc:             ^tape.Document,
	stack:           [^]Open_Frame,
	stack_n:         int,
	stack_held:      int,
	ns_bindings:     [dynamic]Write_Ns,
	emitted_bytes:   [dynamic]u8,
	emitted_spans:   [dynamic][2]u32,
	root_name:       string, // non-empty when `Xml_Options.root` synthesizes a `<root_name>...</root_name>` wrapper
	width:           int, // bytes of indent a level
	fill:            u64, // eight bytes of indent
	xml:             bool, // the document is a real XML read, whose names/texts/attributes/instructions are XML's own
	raw_xml:         bool, // `xml` and `doc.flags` has neither `.Held` nor `.Tolerated`, so decode-free strings copy verbatim
	may_have_pairs:  bool, // non-XML or potentially materialized XML (not tabular), so objects may hold `@attr` or `#text` arrays
	has_misc:        bool, // `doc.present` holds comments or processing instructions
	has_doctype:     bool, // a prolog `<!DOCTYPE ...>` has already been emitted
	open:            bool, // a start tag is written but for its `>`
	wrote:           bool,
	pretty:          bool, // the text is indented
	ascii:           bool, // escape non-ASCII code points as `&#x...;`
	is_doc_root:     bool, // writing from `tape.ROOT` (epilog foot comments go outside `</root>`)
	skip_outer_misc: bool, // omit sibling comments/PIs outside the root element (XPointer subtree write)
	allow_mixed:     bool, // allow the lossy plain-JSON mixed-content projection
}

@(private)
write_ns_bound :: proc "contextless" (s: ^Writing, prefix: string) -> bool {
	for b in s.ns_bindings {
		if b.prefix == prefix {
			return true
		}
	}
	return false
}

@(private = "file")
xmlns_prefix :: proc "contextless" (aname: string) -> (prefix: string, ok: bool) {
	if len(aname) <= 6 || aname[:6] != "xmlns:" {
		return "", false
	}
	prefix = aname[6:]
	if !is_name(prefix) || prefix == "xml" || prefix == "xmlns" {
		return "", false
	}
	return prefix, true
}

@(private = "file")
push_ns_binding :: proc(s: ^Writing, prefix: string, depth: int) -> bool {
	cloned, cerr := strings.clone(prefix, s.w.allocator)
	if cerr != nil {
		s.w.err = cerr
		return false
	}
	if _, aerr := append(&s.ns_bindings, Write_Ns{prefix = cloned, depth = depth}); aerr != nil {
		delete(cloned, s.w.allocator)
		s.w.err = aerr
		return false
	}
	return true
}

@(private = "file")
write_ns_push_facts :: proc(s: ^Writing, facts: []tape.Fact, depth: int, val_buf: ^[dynamic]u8) -> bool {
	if len(facts) == 0 {
		return true
	}
	for f in facts {
		if f.kind != .Attribute {
			continue
		}
		kt, vt := tape.attribute(s.doc, f)
		name_buf: [64]u8 = ---
		aname, aname_own, nst := tape.decode_text(s.doc, kt, name_buf[:], s.w.allocator)
		if nst != .Ok {
			if nst == .Out_Of_Memory {
				s.w.err = .Out_Of_Memory
			}
			return false
		}
		defer delete(aname_own, s.w.allocator)
		prefix, pok := xmlns_prefix(aname)
		if !pok {
			continue
		}
		aval, vst := tape.decode_text_into(s.doc, vt, val_buf)
		if vst != .Ok {
			if vst == .Out_Of_Memory {
				s.w.err = .Out_Of_Memory
			}
			return false
		}
		// XML Namespaces 1.0 forbids binding a prefix to an empty URI.
		if len(aval) == 0 {
			continue
		}
		if !push_ns_binding(s, prefix, depth) {
			return false
		}
	}
	return true
}

// Pushes bindings declared by collected `@xmlns:<prefix>` attribute pairs of the element being written, mirroring
// `write_ns_push_facts` for fact attributes. Plain-JSON round trips carry declarations as `@xmlns:p` members, so
// without this a prefixed element/attribute on the same (or a child) element sees no binding and is refused.
@(private = "file")
write_ns_push_pairs :: proc(s: ^Writing, pairs: []Xml_Attr, names: []u8, depth: int) -> bool {
	for a in pairs {
		prefix, pok := xmlns_prefix(attr_name(names, a))
		if !pok || a.node == tape.NO_NODE || uint(a.node) >= uint(len(s.doc.nodes)) {
			continue
		}
		switch s.doc.nodes[a.node].kind {
		case .String, .Plain:
			text, ok := write.text_of(s.w, a.node)
			if !ok {
				fail(s.w, a.node)
				return false
			}
			if len(text) == 0 {
				continue
			}
		case .Number:
			num_buf: [write.NUMBER_ROOM]u8 = ---
			text, ok := write.number_text(s.w, a.node, &num_buf)
			if !ok {
				fail(s.w, a.node)
				return false
			}
			if len(text) == 0 {
				continue
			}
		case .True, .False:
		case .Null, .Bytes, .Array, .Object, .End:
			continue
		}
		if !push_ns_binding(s, prefix, depth) {
			return false
		}
	}
	return true
}

@(private = "file")
write_ns_pop :: proc(s: ^Writing, depth: int) {
	for len(s.ns_bindings) > 0 && s.ns_bindings[len(s.ns_bindings) - 1].depth >= depth {
		top := pop(&s.ns_bindings)
		delete(top.prefix, s.w.allocator)
	}
}

@(private = "file")
write_ns_destroy :: proc(s: ^Writing) {
	for b in s.ns_bindings {
		delete(b.prefix, s.w.allocator)
	}
	delete(s.ns_bindings)
}

@(private = "file")
write_elem_name_ok :: proc "contextless" (s: ^Writing, name: string) -> bool {
	if is_name(name) {
		return true
	}
	if prefix, ok := qname_prefix(name); ok && prefix != "xml" && prefix != "xmlns" {
		return write_ns_bound(s, prefix)
	}
	return false
}

@(private)
write_out :: proc(out: ^write.Out, doc: ^tape.Document, spec: u8, opts: Write_Options, allocator: runtime.Allocator) -> (tape.Facts, write.Error) {
	return write_out_mode(out, doc, spec, opts, allocator, false, false)
}

@(private = "file")
write_out_materialized :: proc(out: ^write.Out, doc: ^tape.Document, spec: u8, opts: Write_Options, allocator: runtime.Allocator) -> (tape.Facts, write.Error) {
	return write_out_mode(out, doc, spec, opts, allocator, true, false)
}

@(private = "file")
write_out_xpointer :: proc(out: ^write.Out, doc: ^tape.Document, spec: u8, opts: Write_Options, allocator: runtime.Allocator) -> (tape.Facts, write.Error) {
	return write_out_mode(out, doc, spec, opts, allocator, false, true)
}

@(private = "file")
is_qname :: proc "contextless" (s: string) -> bool {
	if is_valid_name(s) {
		return true
	}
	_, ok := qname_prefix(s)
	return ok
}

@(private = "file")
write_out_mode :: proc(out: ^write.Out, doc: ^tape.Document, spec: u8, opts: Write_Options, allocator: runtime.Allocator, force_escaped: bool, xpointer_elem: bool) -> (tape.Facts, write.Error) {
	if xpointer_elem {
		if xo, ok := opts.format.(tape.Xml_Options); !ok || !is_qname(xo.root) {
			return {}, tape.Bad_Option{"root"}
		}
	} else if e := write_check(spec, opts); e != nil {
		return {}, e
	}
	w: write.Tree
	frames: write.Tree_Frames = ---
	x := doc.format == &FORMATS[.Xml]
	if e := write.tree_start(&w, doc, opts, HELD, allocator, frames[:]); e != nil {
		return {}, e
	}
	root_name := ""
	allow_mixed := false
	if xo, ok := opts.format.(tape.Xml_Options); ok {
		root_name = xo.root
		allow_mixed = xo.allow_mixed
	}
	if len(root_name) == 0 && (doc.nodes[opts.node].kind != .Object || tape.child_count(doc, opts.node, doc.nodes[opts.node]) != 1) {
		w.err = write.Refused{opts.node, .No_Spelling}
	} else {
		width, fill := int(opts.indent), u64(0x2020202020202020)
		if opts.tab {
			width, fill = 1, 0x0909090909090909
		}
		inline_stack: [OPEN_INLINE]Open_Frame = ---
		facts, tables := write.tree_facts(&w), write.tree_tables(&w)
		s := Writing{
			out = out, w = &w, doc = doc,
			stack = &inline_stack[0], stack_held = OPEN_INLINE,
			root_name = root_name,
			width = width, fill = fill,
			xml = x, raw_xml = x && !force_escaped && !opts.ascii && doc.flags & {.Held, .Tolerated} == {},
			may_have_pairs = (!x || (.Attribute not_in doc.present && doc.flags & {.Owns_Src, .Borrowed} != {})) && !tables,
			has_misc = doc.present & (tape.COMMENTS + {.Instruction, .Instruction_Foot}) != {},
			pretty = !write.compact(opts),
			ascii = opts.ascii,
			is_doc_root = opts.node == tape.ROOT && !xpointer_elem,
			skip_outer_misc = xpointer_elem,
			allow_mixed = allow_mixed,
		}
		s.ns_bindings.allocator = allocator
		s.emitted_bytes.allocator = allocator
		s.emitted_spans.allocator = allocator
		defer {
			write_ns_destroy(&s)
			delete(s.emitted_bytes)
			delete(s.emitted_spans)
			hook.free_stack(s.stack, s.stack_held, OPEN_INLINE, allocator)
		}
		if force_escaped || opts.ascii || (!x && facts) || (x && facts && .Tolerated in doc.flags) || s.may_have_pairs {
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
	return write_check_flags(spec, opts, {.Indent, .Ascii, .Node, .Xml_Format})
}

@(private = "file")
write_check_flags :: proc "contextless" (spec: u8, opts: Write_Options, allowed: write.Option_Flags) -> Write_Error {
	write.check_options(spec, u8(max(Spec)), opts, allowed) or_return
	if xo, ok := opts.format.(tape.Xml_Options); ok {
		if xo.transcoded {
			return tape.Bad_Option{"format"}
		}
		if len(xo.root) > 0 && !is_valid_name(xo.root) {
			return tape.Bad_Option{"root"}
		}
	}
	return nil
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
put_close_name :: #force_inline proc(out: ^write.Out, w: ^write.Tree, name: string) #no_bounds_check {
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

@(private = "file")
put_close_tag :: #force_inline proc(out: ^write.Out, w: ^write.Tree, name_node: tape.Node_Index, cell := false) #no_bounds_check {
	name: string
	if cell {
		name, _ = write.text_of_token(w, w.cell)
	} else {
		name, _ = write.text_of(w, name_node)
	}
	put_close_name(out, w, name)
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
emit_open_tag :: #force_inline proc(
	s: ^Writing,
	attr_buf: ^[dynamic]u8,
	name: string,
	facts: []tape.Fact,
	pairs: []Xml_Attr,
	attr_names: []u8,
	$SELF_CLOSE, $FACTS, $ESCAPED: bool,
	allow_prolog := false,
) -> bool {
	when ESCAPED {
		if intrinsics.expect(len(pairs) > 0, false) {
			return put_open_and_attrs_escaped(s, attr_buf, name, facts, pairs, attr_names, SELF_CLOSE, s.ascii, allow_prolog)
		}
	} else {
		_ = pairs
		_ = attr_names
	}
	when FACTS {
		when ESCAPED {
			if len(facts) > 0 {
				return put_open_and_attrs_escaped(s, attr_buf, name, facts, nil, nil, SELF_CLOSE, s.ascii, allow_prolog)
			}
		} else {
			_ = attr_buf
			_ = allow_prolog
			if s.xml && len(facts) > 0 {
				put_open_and_attrs(s, name, facts, SELF_CLOSE)
				return true
			}
		}
	} else {
		_ = attr_buf
		_ = facts
		_ = pairs
		_ = attr_names
		_ = allow_prolog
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
	when FACTS {
		attr_buf: [dynamic]u8
		attr_buf.allocator = w.allocator
		defer delete(attr_buf)
		attr_buf_ptr = &attr_buf
	}
	attr_names: [dynamic]u8
	attr_pairs: [dynamic]Xml_Attr
	when ESCAPED {
		attr_names.allocator = w.allocator
		attr_pairs.allocator = w.allocator
	}
	defer when ESCAPED {
		delete(attr_names)
		delete(attr_pairs)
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
			when ESCAPED {
				if intrinsics.expect(len(s.ns_bindings) > 0, false) {
					write_ns_pop(s, s.stack_n + 1)
				}
			}
			is_synth := .Synthetic_Root in top.flags
			if !is_synth {
				if .Root in top.flags {
					if s.has_misc {
						emit_misc(s, step.facts, {.Comment_Foot, .Instruction_Foot}, 0, PRETTY, true, FACTS)
					}
					continue
				}
				if .Array in top.flags {
					continue
				}
			}
			epilog := is_synth && s.is_doc_root
			feet := (!epilog && s.has_misc && has_foot(step.facts)) when FACTS else false
			if s.open && !feet {
				put_str(out, "/>")
				s.open = false
			} else {
				if !epilog && s.has_misc {
					emit_misc(s, step.facts, {.Comment_Foot, .Instruction_Foot}, top.level + 1, .Pretty in top.flags, false, FACTS)
				}
				begin(s, top.level, .Pretty in top.flags, PRETTY)
				if is_synth {
					put_close_name(out, w, s.root_name)
				} else if len(top.custom_name) > 0 {
					put_close_name(out, w, top.custom_name)
				} else {
					put_close_tag(out, w, top.name)
				}
			}
			if s.has_misc {
				if epilog {
					emit_misc(s, step.facts, {.Comment_Foot, .Instruction_Foot}, 0, PRETTY, true, FACTS)
				}
				if !is_synth || !s.skip_outer_misc {
					emit_misc(s, step.facts, {.Comment_Inline}, 0, false, false, FACTS)
				}
			}
			continue
		}
		parent := s.stack[s.stack_n - 1] if s.stack_n > 0 else Open_Frame{}
		name_node := step.key if step.key != tape.NO_NODE else parent.name
		is_array := step.kind == .Open && w.nodes[step.node].kind == .Array
		if s.stack_n == 0 {
			if !s.skip_outer_misc {
				emit_misc(s, step.facts, {.Comment, .Instruction, .Directive, .Doctype}, 0, PRETTY, false, FACTS)
			}
			if len(s.root_name) == 0 {
				flags := Frame_Flags{.Root}
				if PRETTY {
					flags += {.Pretty}
				}
				if !push_open(s, Open_Frame{level = -1, flags = flags}) {
					return
				}
				continue
			}
			begin(s, 0, PRETTY, PRETTY)
			when FACTS && ESCAPED {
				if !s.xml {
					if !write_ns_push_facts(s, step.facts, s.stack_n + 1, attr_buf_ptr) {
						if w.err == nil {
							fail(w, step.node)
						}
						return
					}
				}
			}
			if step.kind == .Scalar {
				feet := (!s.is_doc_root && s.has_misc && has_foot(step.facts)) when FACTS else false
				null := w.nodes[step.node].kind == .Null
				if null && !feet {
					if !emit_open_tag(s, attr_buf_ptr, s.root_name, step.facts, nil, nil, true, FACTS, ESCAPED, allow_prolog = s.is_doc_root) {
						fail(w, step.node)
						return
					}
					s.wrote = true
				} else {
					if !emit_open_tag(s, attr_buf_ptr, s.root_name, step.facts, nil, nil, false, FACTS, ESCAPED, allow_prolog = s.is_doc_root) {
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
					if !s.is_doc_root && s.has_misc {
						emit_misc(s, step.facts, {.Comment_Foot, .Instruction_Foot}, 0, false, false, FACTS)
					}
					put_close_name(out, w, s.root_name)
				}
				when FACTS && ESCAPED {
					if len(s.ns_bindings) > 0 {
						write_ns_pop(s, s.stack_n + 1)
					}
				}
				if s.has_misc {
					if s.is_doc_root {
						emit_misc(s, step.facts, {.Comment_Foot, .Instruction_Foot}, 0, PRETTY, true, FACTS)
					}
					if !s.skip_outer_misc {
						emit_misc(s, step.facts, {.Comment_Inline}, 0, false, false, FACTS)
					}
				}
				continue
			}
			when !TABLES && ESCAPED {
				if !is_array && s.may_have_pairs {
					if _, sok := scan_elem_object(s, step.node, &attr_names, &attr_pairs); !sok {
						return
					}
					if len(attr_pairs) > 0 {
						if !write_ns_push_pairs(s, attr_pairs[:], attr_names[:], s.stack_n + 1) {
							if w.err == nil {
								fail(w, step.node)
							}
							return
						}
					}
				}
			}
			if !emit_open_tag(s, attr_buf_ptr, s.root_name, step.facts, attr_pairs[:], attr_names[:], false, FACTS, ESCAPED, allow_prolog = s.is_doc_root) {
				fail(w, step.node)
				return
			}
			when ESCAPED {
				if len(attr_pairs) > 0 {
					clear(&attr_names)
					clear(&attr_pairs)
				}
			}
			text := false
			if !is_array {
				when PRETTY || FACTS {
					text = write.holds_text(w, step.node, s.xml)
					if w.err != nil {
						return
					}
				}
			}
			item_name := "item" if is_array else ""
			flags := Frame_Flags{.Root, .Synthetic_Root}
			if is_array {
				flags += {.Array}
			}
			if PRETTY && !text {
				flags += {.Pretty}
			}
			if text {
				flags += {.Text}
			}
			if !push_open(s, Open_Frame{
				custom_name = item_name,
				level       = 0,
				name        = tape.NO_NODE,
				flags       = flags,
			}) {
				return
			}
			s.open = true
			continue
		}
		if is_array {
			if .Array in parent.flags || (.Root in parent.flags && .Synthetic_Root not_in parent.flags) || tape.child_count(doc, step.node, w.nodes[step.node]) <= 0 {
				fail(w, step.node)
				return
			}
			aflags := Frame_Flags{.Array} + (parent.flags & {.Pretty})
			if !push_open(s, Open_Frame{level = parent.level, name = name_node, flags = aflags}) {
				return
			}
			continue
		}
		is_cell := step.cell when TABLES else false
		use_custom := !is_cell && .Array in parent.flags && step.key == tape.NO_NODE && len(parent.custom_name) > 0
		name: string
		ok: bool
		if use_custom {
			name, ok = parent.custom_name, true
		} else if is_cell {
			name, ok = write.step_key_text(w, step, parent.name)
		} else {
			name, ok = write.text_of(w, name_node)
		}
		if !ok {
			return
		}
		fail_node := step.node if (is_cell || use_custom) else name_node
		when ESCAPED {
			if len(name) > 0 && name[0] == '@' {
				dematerialized := !TABLES && !is_cell && len(name) >= 2 && step.kind != .Open && .Array not_in parent.flags && (.Root not_in parent.flags || .Synthetic_Root in parent.flags)
				if !dematerialized {
					fail(w, fail_node)
					return
				}
				when FACTS {
					for f in step.facts {
						w.dropped += {f.kind}
					}
				}
				continue
			}
		}
		level := parent.level + 1
		if s.has_misc {
			emit_misc(s, step.facts, {.Comment, .Instruction}, level, .Pretty in parent.flags, !step.first && .Text not_in parent.flags, FACTS)
		}
		if name == TEXT_KEY {
			if .Root in parent.flags && .Synthetic_Root not_in parent.flags {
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
		// Collect `@attr` pairs (and check lossy mixed content) for object elements before the name check so an
		// element's own `@xmlns:<prefix>` binds its prefixed name and attributes. Re-read `name` only when the
		// decoded scan ran and may have overwritten the tree scratch buffer.
		when !TABLES && ESCAPED {
			scanned := false
			if step.kind == .Open && s.may_have_pairs {
				ran, sok := scan_elem_object(s, step.node, &attr_names, &attr_pairs)
				if !sok {
					return
				}
				scanned = ran
				if len(attr_pairs) > 0 {
					if !write_ns_push_pairs(s, attr_pairs[:], attr_names[:], s.stack_n + 1) {
						if w.err == nil {
							fail(w, step.node)
						}
						return
					}
				}
			}
			if scanned && !use_custom && !is_cell {
				name, ok = write.text_of(w, name_node)
				if !ok {
					return
				}
			}
		}
		if !s.xml && !use_custom {
			when FACTS && ESCAPED {
				if !write_ns_push_facts(s, step.facts, s.stack_n + 1, attr_buf_ptr) {
					if w.err == nil {
						fail(w, step.node)
					}
					return
				}
			}
			if !write_elem_name_ok(s, name) {
				when ESCAPED {
					if len(s.ns_bindings) > 0 {
						write_ns_pop(s, s.stack_n + 1)
					}
				}
				fail(w, fail_node)
				return
			}
		}
		begin(s, level, .Pretty in parent.flags, PRETTY)
		when !ESCAPED {
			if step.kind == .Scalar && len(step.facts) == 0 && !write.in_scratch(w, name) && put_leaf(s, name, step.node) {
				continue
			}
		}
		if step.kind == .Scalar {
			feet := (s.has_misc && has_foot(step.facts)) when FACTS else false
			null := w.nodes[step.node].kind == .Null
			if null && !feet {
				if !emit_open_tag(s, attr_buf_ptr, name, step.facts, nil, nil, true, FACTS, ESCAPED) {
					fail(w, step.node)
					return
				}
				s.wrote = true
				if s.has_misc {
					emit_misc(s, step.facts, {.Comment_Inline}, 0, false, false, FACTS)
				}
				when FACTS && ESCAPED {
					if len(s.ns_bindings) > 0 {
						write_ns_pop(s, s.stack_n + 1)
					}
				}
				continue
			}
			if !emit_open_tag(s, attr_buf_ptr, name, step.facts, nil, nil, false, FACTS, ESCAPED) {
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
			if use_custom {
				put_close_name(out, w, name)
			} else {
				put_close_tag(out, w, name_node, is_cell)
			}
			if s.has_misc {
				emit_misc(s, step.facts, {.Comment_Inline}, 0, false, false, FACTS)
			}
			when FACTS && ESCAPED {
				if len(s.ns_bindings) > 0 {
					write_ns_pop(s, s.stack_n + 1)
				}
			}
			continue
		}
		if !emit_open_tag(s, attr_buf_ptr, name, step.facts, attr_pairs[:], attr_names[:], false, FACTS, ESCAPED) {
			fail(w, step.node)
			return
		}
		when ESCAPED {
			if len(attr_pairs) > 0 {
				clear(&attr_names)
				clear(&attr_pairs)
			}
		}
		text := false
		when PRETTY || FACTS {
			if .Pretty in parent.flags || FACTS {
				text = write.holds_text(w, step.node, s.xml)
				if w.err != nil {
					return
				}
			}
		}
		cflags := Frame_Flags{}
		if .Pretty in parent.flags && !text {
			cflags += {.Pretty}
		}
		if text {
			cflags += {.Text}
		}
		if !push_open(s, Open_Frame{custom_name = name if use_custom else "", level = level, name = name_node, flags = cflags}) {
			return
		}
		s.open = true
	}
}
