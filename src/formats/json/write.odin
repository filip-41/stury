package json

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "core:unicode/utf8"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// JSON's writer: the layout of a document's values as a JSON, JSONC or JSON5 text, and the spelling of its scalars.
// A string of a JSON, JSONC or JSON5 text is written as it was, escapes included, and respelled only where the target
// cannot hold it: a JSON5 string's own quote, escape or raw control byte in JSON, or a byte past ASCII under `ascii`. A
// string of any other format is written by its text with the fewest escapes. A number is written as written when its
// text is one of the target's, and a key of any scalar kind as a string of its text, as the readers name it.

Write_Options :: write.Options
Write_Error :: write.Error
Record_Framing :: write.Record_Framing
Refused :: write.Refused

// Writes value `opts.node` of `doc`, a document of any format, as a text of `spec`, in a buffer from `allocator` that
// the caller owns. Returns the kinds of the facts `doc` holds that the text does not: every fact for `.Json`, and the
// facts other than comments, and comments with no place, for `.Jsonc` and `.Json5`. A value JSON cannot spell is
// `Refused` with its node, and no text: a non-finite number, a key that is a container, a number with no decimal text,
// a container a path read kept part of. A byte string is a string of its payload's base64, and a number of a binary
// format is written by its value in decimal, exactly.
write :: proc(doc: ^tape.Document, spec := Spec.Json, opts := Write_Options{}, allocator := context.allocator) -> (text: []u8, dropped: tape.Facts, err: Write_Error) {
	return write.to_buffer(doc, u8(spec), opts, allocator, write_out)
}

// `write` into `sink`, through a buffer of `write.SINK_BYTES` from `allocator`. A sink with no procedure is
// `Bad_Option{"sink"}`. On a refusal or a failed sink the sink may hold a prefix of the text.
write_to :: proc(sink: io.Writer, doc: ^tape.Document, spec := Spec.Json, opts := Write_Options{}, allocator := context.allocator) -> (dropped: tape.Facts, err: Write_Error) {
	return write.to_sink(sink, doc, u8(spec), opts, allocator, write_out)
}

// Writes every top-level element of an array document into `sink` as `.Lines` / `.Seq` records,
// reusing a single `write.SINK_BYTES` buffer across all elements instead of reallocating per row.
write_array_records_to :: proc(sink: io.Writer, doc: ^tape.Document, spec := Spec.Json, opts := Write_Options{}, allocator := context.allocator) -> (dropped: tape.Facts, err: Write_Error) {
	if sink.procedure == nil {
		return {}, tape.Bad_Option{"sink"}
	}
	if u8(spec) > u8(max(Spec)) || (opts.jcs && spec != .Json) {
		return {}, tape.Bad_Option{"spec"}
	}
	row_opts := opts
	if row_opts.framing == .None {
		row_opts.framing = .Lines
	}
	if row_opts.framing == .Lines {
		row_opts.indent = 0
		row_opts.tab = false
	}
	if cerr := check_write_opts(row_opts); cerr != nil {
		return {}, cerr
	}
	if len(doc.nodes) == 0 || doc.nodes[0].kind != .Array {
		return write_to(sink, doc, spec, opts, allocator)
	}
	out: write.Out
	if serr := write.out_start(&out, allocator, sink, 0); serr != nil {
		return {}, serr
	}
	r := tape.Reader{doc = doc}
	it, _, it_err := tape.children(r, tape.ROOT, allocator)
	if it_err != nil {
		write.out_drop(&out)
		return {}, it_err
	}
	defer tape.destroy_children(&it)
	for {
		_, elem, p := tape.next_child(r, &it, .All)
		if p != .Found {
			break
		}
		row_opts.node = elem
		dr, werr := write_out(&out, doc, u8(spec), row_opts, allocator)
		if werr != nil {
			write.out_drop(&out)
			return dropped, werr
		}
		dropped += dr
	}
	_, ferr := write.out_finish(&out)
	if ferr != nil {
		return {}, ferr
	}
	return dropped, nil
}

@(private)
write_out :: proc(out: ^write.Out, doc: ^tape.Document, spec: u8, opts: Write_Options, allocator: runtime.Allocator) -> (tape.Facts, write.Error) {
	if spec > u8(max(Spec)) || (opts.jcs && Spec(spec) != .Json) {
		return {}, tape.Bad_Option{"spec"}
	}
	if err := check_write_opts(opts); err != nil {
		return {}, err
	}
	if opts.framing == .Seq {
		write.put_byte(out, RECORD_SEPARATOR)
	}
	dropped, err := write_spec(out, doc, Spec(spec), opts, allocator)
	if opts.framing != .None && err == nil {
		write.put_byte(out, '\n')
	}
	return dropped, err
}

@(private = "file")
write_spec :: proc(out: ^write.Out, doc: ^tape.Document, spec: Spec, opts: Write_Options, allocator: runtime.Allocator) -> (tape.Facts, write.Error) {
	switch spec {
	case .Json:  return write_as(out, doc, .Json, opts, allocator)
	case .Jsonc: return write_as(out, doc, .Jsonc, opts, allocator)
	case .Json5:
	}
	return write_as(out, doc, .Json5, opts, allocator)
}

// The byte that starts each text of an RFC 7464 sequence.
@(private)
RECORD_SEPARATOR :: 0x1E

// What a JSON write knows of its document and layout, and where its comments stand.
@(private)
Layout :: struct {
	width:      int, // bytes of indent a level
	fill:       u64, // eight bytes of indent
	// The document was read as JSON or JSONC and holds its text whole, so a string's span with its quotes is its JSON
	// text, unless it is `SPELLING_LAX`.
	copy_text:  bool,
	// The document was read as JSON5 and holds its text whole, whose strings and keys keep their own quotes, or none.
	json5:      bool,
	// A number of kind 0 is an RFC 8259 number as written: a JSON or delimited document's.
	numbers:    bool,
	// With comments: a value ended on the line being written, so a comment written now reads as its inline one.
	line_value: bool,
	pending:    []tape.Fact, // the facts of the value written last, whose inline comments follow its comma
	root_facts: []tape.Fact, // the root's facts, whose feet after its text follow it
	// With comments and `PRETTY`: the last comment written was a line comment, which a line end must follow.
	line_comment: bool,
	wrote:      bool, // a byte is written, so a value starts its own line
	ascii:      bool, // `Options.ascii`
	jcs:        bool, // RFC 8785 canonical output (`Options.jcs`)
	non_finite: bool, // allow non-finite floats in JSON output (`--non-finite`)
}

// `write_rows` for the text the document holds: its own quotes when it is JSON5, the ASCII bytes when `ascii`.
@(private = "file")
write_rows_of_text :: #force_inline proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, $PRETTY: bool, $WIDTH: int, facts: bool, $T: Spec) {
	when T == .Json5 {
		if l.json5 {
			write_rows(out, w, l, PRETTY, WIDTH, .Json5, facts, T)
			return
		}
	}
	if l.ascii {
		write_rows(out, w, l, PRETTY, WIDTH, .Ascii, facts, T)
	} else {
		write_rows(out, w, l, PRETTY, WIDTH, .Json, facts, T)
	}
}

@(private = "file")
write_as :: #force_no_inline proc(out: ^write.Out, doc: ^tape.Document, $T: Spec, opts: Write_Options, allocator: runtime.Allocator) -> (tape.Facts, write.Error) {
	// NDJSON lines cannot hold raw line breaks, so comments are dropped under `.Lines`.
	holds := tape.Facts{} if opts.framing == .Lines else FORMATS[T].facts
	// Bypass `write.Tree` stack zeroing when a strict whole JSON document routes to `write_dense`.
	if !opts.jcs && doc.present & holds == {} && doc.ext == nil && len(doc.nodes) > 0 && doc.nodes[0].role == .Value {
		if dense := dense_route(doc, opts); dense != nil {
			write_dense(out, dense)
			return doc.present, out.err
		}
	}
	return write_walked(out, doc, T, opts, holds, allocator)
}

@(private = "file")
write_walked :: #force_no_inline proc(out: ^write.Out, doc: ^tape.Document, $T: Spec, opts: Write_Options, holds: tape.Facts, allocator: runtime.Allocator) -> (tape.Facts, write.Error) {
	w: write.Tree
	frames: write.Tree_Frames = ---
	if e := write.tree_start(&w, doc, opts, holds, allocator, frames[:]); e != nil {
		return {}, e
	}
	l := Layout{width = int(opts.indent), fill = 0x2020202020202020}
	if opts.tab {
		l.width, l.fill = 1, 0x0909090909090909
	}
	whole := .Held not_in doc.flags && !opts.jcs
	l.jcs = opts.jcs
	l.non_finite = opts.non_finite && !opts.jcs
	l.ascii = opts.ascii
	l.copy_text = whole && (doc.format == &FORMATS[.Json] || doc.format == &FORMATS[.Jsonc])
	l.json5 = whole && doc.format == &FORMATS[.Json5]
	l.numbers = !opts.jcs && doc.format != nil && .Json_Numbers in doc.format.caps
	facts, tables := write.tree_facts(&w), write.tree_tables(&w)
	if !tables && (l.copy_text || l.json5 && T == .Json5 && !l.ascii) && !opts.sort_keys && .Tolerated not_in doc.flags {
		switch {
		case write.compact(opts):
			write_rows_of_text(out, &w, &l, false, 0, facts, T)
		case l.width == 2:
			write_rows_of_text(out, &w, &l, true, 2, facts, T)
		case:
			write_rows_of_text(out, &w, &l, true, 0, facts, T)
		}
	} else if write.compact(opts) {
		write_tree_for(out, &w, &l, T, facts, tables, false)
	} else {
		write_tree_for(out, &w, &l, T, facts, tables, true)
	}
	dropped := write.tree_end(&w)
	if w.err == nil {
		w.err = out.err
	}
	return dropped, w.err
}

// `write_tree` with `facts` and `tables` as constants.
@(private = "file")
write_tree_for :: proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, $T: Spec, facts, tables: bool, $PRETTY: bool) {
	when T == .Json {
		_ = facts
		if !tables {
			write_tree(out, w, l, T, false, false, PRETTY)
		} else {
			write_tree(out, w, l, T, false, true, PRETTY)
		}
	} else {
		switch {
		case !facts && !tables: write_tree(out, w, l, T, false, false, PRETTY)
		case !facts:            write_tree(out, w, l, T, false, true, PRETTY)
		case !tables:           write_tree(out, w, l, T, true, false, PRETTY)
		case:                   write_tree(out, w, l, T, true, true, PRETTY)
		}
	}
}

// The layout loop: each step of the walk as JSON's punctuation and the step's scalar, one value or member a line with
// `PRETTY`, and with `FACTS` the comments on each value where a read takes them back.
@(private = "file")
write_tree :: proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, $T: Spec, $FACTS, $TABLES, $PRETTY: bool) {
	for {
		s := write.tree_next(w, FACTS, TABLES)
		switch s.kind {
		case .Scalar, .Open:
			if !step_value(out, w, l, s, T, FACTS, TABLES, PRETTY) {
				return
			}
		case .Close:
			step_close(out, w, l, s, ']' if w.nodes[s.node].kind == .Array else '}', T, FACTS, PRETTY)
		case .Done:
			when FACTS {
				if w.err == nil {
					end_comments(out, w, l, T, PRETTY)
				}
			}
			return
		}
	}
}

// The scalar or container open of step `s`, with its comma, its key and, with `FACTS`, the comments around them. False
// with `w.err` set for a scalar JSON cannot spell.
@(private)
step_value :: #force_inline proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, s: write.Step, $T: Spec, $FACTS, $TABLES, $PRETTY: bool) -> bool {
	if !s.first {
		write.put_byte(out, ',')
	}
	when FACTS {
		lead_comments(out, w, l, s, T, PRETTY)
	}
	when PRETTY {
		if s.depth > 0 || FACTS && l.wrote {
			line_indent(out, l, s.depth)
		}
	}
	when TABLES {
		if s.cell {
			if !put_cell_key(out, w, l) {
				return false
			}
			put_colon(out, PRETTY)
		}
	}
	if s.key != tape.NO_NODE {
		if !put_key(out, w, l, s.key, T) {
			return false
		}
		put_colon(out, PRETTY)
		when FACTS {
			key_comments(out, w, l, s, T, PRETTY)
		}
	}
	if s.kind == .Scalar {
		if !put_scalar(out, w, l, s.node, T) {
			return false
		}
		when FACTS {
			l.pending, l.line_value = s.facts, true
			if s.depth == 0 {
				l.root_facts = s.facts
			}
		}
	} else {
		write.put_byte(out, bracket_of(w.nodes[s.node].kind))
		when FACTS {
			l.line_value = false
		}
	}
	when FACTS {
		l.wrote = true
	}
	return true
}

// The close `bracket` of the container of step `s`, with, under `FACTS`, the comments before it and its own after.
@(private)
step_close :: #force_inline proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, s: write.Step, bracket: u8, $T: Spec, $FACTS, $PRETTY: bool) {
	when PRETTY {
		feet := false
		when FACTS {
			feet = foot_comments(out, w, l, s, T, PRETTY)
		}
		if !s.first || feet {
			line_indent(out, l, s.depth)
		}
	} else {
		when FACTS {
			foot_comments(out, w, l, s, T, PRETTY)
		}
	}
	write.put_byte(out, bracket)
	when FACTS {
		l.pending, l.line_value = s.facts, true
		if s.depth == 0 {
			l.root_facts = s.facts
		}
	}
}

// A line end and the indent of `depth` levels.
@(private)
line_indent :: #force_inline proc(out: ^write.Out, l: ^Layout, depth: int) #no_bounds_check {
	write.line_indent(out, l.width, l.fill, depth)
}

// The word of each literal's bytes, which `false`'s five take eight bytes of.
@(private = "file")
NULL_TEXT :: u32le('n') | u32le('u') << 8 | u32le('l') << 16 | u32le('l') << 24
@(private = "file")
TRUE_TEXT :: u32le('t') | u32le('r') << 8 | u32le('u') << 16 | u32le('e') << 24
@(private = "file")
FALSE_TEXT :: u64le('f') | u64le('a') << 8 | u64le('l') << 16 | u64le('s') << 24 | u64le('e') << 32

// Writes scalar node `at`, false with `w.err` set for one JSON cannot spell.
@(private)
put_scalar :: #force_inline proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, at: tape.Node_Index, $T: Spec) -> bool #no_bounds_check {
	t := w.nodes[at]
	switch t.kind {
	case .Null:
		p := write.room(out, 4)
		if p == nil {
			return false
		}
		intrinsics.unaligned_store((^u32le)(p), NULL_TEXT)
		out.cursor += 4
	case .True:
		p := write.room(out, 4)
		if p == nil {
			return false
		}
		intrinsics.unaligned_store((^u32le)(p), TRUE_TEXT)
		out.cursor += 4
	case .False:
		p := write.room(out, 8)
		if p == nil {
			return false
		}
		intrinsics.unaligned_store((^u64le)(p), FALSE_TEXT)
		out.cursor += 5
	case .Number:
		if l.jcs {
			return put_number_jcs(out, w, at, t)
		}
		if l.numbers && (t.spelling & tape.NUMBER_KIND == 0 || T == .Json5 && l.json5) {
			write.put(out, tape.span_bytes(w.doc, t.lo, t.n))
			return true
		}
		return put_number(out, w, at, t, l.non_finite, T)
	case .String, .Plain:
		return put_text(out, w, l, at, t, T)
	case .Bytes:
		return put_bytes(out, w, at)
	case .Array, .Object, .End:
		w.err = write.Refused{at, .No_Spelling}
		return false
	}
	return true
}

// Writes byte string node `at` as a string of the base64 of its payload, as a byte string key is written.
@(private = "file", cold)
put_bytes :: #force_no_inline proc(out: ^write.Out, w: ^write.Tree, at: tape.Node_Index) -> bool {
	s := write.bytes_base64(w, at) or_return
	write.put_byte(out, '"')
	write.put(out, transmute([]u8)s)
	write.put_byte(out, '"')
	return true
}

// Writes the string or plain scalar `t` at `at` as a JSON string: the span of a JSON, JSONC or JSON5 text as written,
// where the target holds it, else the text with the fewest escapes.
@(private = "file")
put_text :: #force_inline proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, at: tape.Node_Index, t: tape.Node, $T: Spec) -> bool #no_bounds_check {
	if t.spelling & tape.SPELLING_LAX == 0 && t.kind == .String {
		src := w.doc.src
		// A string of a JSON or JSONC text lies between its quotes, `lo - 1` and `lo + n`, whatever escapes it holds.
		if l.copy_text {
			put_span(out, l, src[t.lo - 1:][:t.n + 2], t.spelling)
			return true
		}
		if l.json5 {
			// The quote bytes on each side of the string, none for a key written bare.
			head, _ := quotes(src, t)
			when T == .Json5 {
				span := src[t.lo - u64(head):][:t.n + 2 * u32(head)]
				// A bare key's `\u` escapes cannot spell a pair past the BMP, so under `ascii` it is quoted.
				if head == 0 && l.ascii && t.spelling & tape.SPELLING_ASCII == 0 && has_astral(span) {
					write.put_byte(out, '"')
					put_ascii_span(out, span, true)
					write.put_byte(out, '"')
					return true
				}
				put_span(out, l, span, t.spelling)
				return true
			} else {
				if t.spelling & tape.SPELLING_DECODE != 0 || head != 0 && src[t.lo - 1] == '\'' {
					put_json5_as_json(out, l, src[t.lo:][:t.n])
					return true
				}
				if head == 0 {
					// A key written bare holds identifier characters, which a JSON string holds as they are.
					write.put_byte(out, '"')
					put_span(out, l, src[t.lo:][:t.n], t.spelling)
					write.put_byte(out, '"')
					return true
				}
			}
		}
	}
	return put_text_of(out, w, l, at)
}

// Writes `span`, the text of a string with its quotes, as it is, or under `ascii` with each character past ASCII as a
// `\u` escape, of which a text `spelling` marks ASCII has none.
@(private = "file")
put_span :: #force_inline proc(out: ^write.Out, l: ^Layout, span: []u8, spelling: u16) {
	if l.ascii && spelling & tape.SPELLING_ASCII == 0 {
		put_ascii_span(out, span, true)
	} else {
		write.put(out, span)
	}
}

// Writes key node `at` as a JSON string of its text, or under JSON5 a JSON5 key's span as written. A key that is a
// container has no text.
@(private)
put_key :: #force_inline proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, at: tape.Node_Index, $T: Spec) -> bool #no_bounds_check {
	t := w.nodes[at]
	if t.kind == .String || t.kind == .Plain {
		return put_text(out, w, l, at, t, T)
	}
	if t.kind > .Plain {
		w.err = write.Refused{at, .No_Spelling}
		return false
	}
	return put_text_of(out, w, l, at)
}

// Writes string `s` under `l` (JCS validates UTF-8 and refuses invalid encodings).
@(private = "file")
put_string_of :: #force_inline proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, at: tape.Node_Index, s: string) -> bool {
	if l.jcs {
		if !put_string_jcs(out, s) {
			if w.err == nil {
				w.err = write.Refused{at, .No_Spelling}
			}
			return false
		}
		return true
	}
	put_string(out, l.ascii, s)
	return true
}

// Writes the text of scalar node `at` as a JSON string, false with `w.err` set when it cannot be read.
@(private = "file")
put_text_of :: proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, at: tape.Node_Index) -> bool #no_bounds_check {
	t := w.nodes[at]
	if l.jcs && (t.kind == .String || t.kind == .Plain) && t.spelling & tape.SPELLING_LAX != 0 {
		w.err = write.Refused{at, .No_Spelling}
		return false
	}
	s, ok := write.text_of(w, at)
	if ok {
		return put_string_of(out, w, l, at, s)
	}
	return false
}

// Writes the key of a table's row's cell, which has no node, as a JSON string of its text.
@(private = "file")
put_cell_key :: proc(out: ^write.Out, w: ^write.Tree, l: ^Layout) -> bool {
	node := w.frames[w.depth - 1].node if w.depth > 0 else tape.ROOT
	if l.jcs && (w.cell.kind == .String || w.cell.kind == .Plain) && w.cell.spelling & tape.SPELLING_LAX != 0 {
		w.err = write.Refused{node, .No_Spelling}
		return false
	}
	s, ok := write.text_of_token(w, w.cell)
	if ok {
		return put_string_of(out, w, l, node, s)
	}
	return false
}

// Writes the colon after a key, with a space after it under `PRETTY`.
@(private)
put_colon :: #force_inline proc(out: ^write.Out, $PRETTY: bool) {
	if p := write.room(out, 2); p != nil {
		p[0], p[1] = ':', ' '
		out.cursor += 2 if PRETTY else 1
	}
}

// The open bracket of a container of kind `kind`, its close two bytes past it.
@(private)
bracket_of :: #force_inline proc "contextless" (kind: tape.Kind) -> u8 {
	return '[' | u8(kind == .Object) << 5
}

// Whether `s` holds a character past the BMP, which UTF-8 leads with a byte from 0xF0.
@(private = "file")
has_astral :: proc "contextless" (s: []u8) -> bool {
	for c in s {
		if c >= 0xF0 { return true }
	}
	return false
}

// Writes `s`, the bytes between the quotes of a JSON5 string, as a JSON string. An escape JSON has is kept as written,
// and one it lacks is spelled by what the reader decodes it to: `\x`, `\v`, `\0`, an escaped character that needs no
// escape, and a line continuation, which stands for nothing. A raw quote of the other kind is escaped, as is a raw
// control byte, and under `ascii` each character past ASCII is a `\u` escape. `s` is well formed.
@(private = "file")
put_json5_as_json :: proc(out: ^write.Out, l: ^Layout, s: []u8) #no_bounds_check {
	write.put_byte(out, '"')
	run, i := 0, 0
	for out.err == nil {
		i = escape_from(s, i, ASCII_BYTES if l.ascii else 0, true)
		if i >= len(s) {
			break
		}
		write.put(out, s[run:i])
		p := write.room(out, 12)
		if p == nil {
			return
		}
		n := 0
		switch c := s[i]; {
		case c != '\\':
			if c >= 0x80 {
				r, size := utf8.decode_rune(s[i:])
				n = rune_units(p, r)
				i += size
			} else {
				n = escape_into(p, c)
				i += 1
			}
		case spell.ESCAPED[s[i + 1]] != 0 || s[i + 1] == 'u':
			n = 6 if s[i + 1] == 'u' else 2
			copy(p[:n], s[i:])
			i += n
		case:
			decoded: [2]u8
			w, next := decode5_escape(raw_data(s), u64(i), u64(len(s)), &decoded[0], 0)
			n = put_decoded(p, decoded[:w], l.ascii)
			i = int(next)
		}
		out.cursor += n
		run = i
	}
	write.put(out, s[run:])
	write.put_byte(out, '"')
}

// Writes the character `d` of an escape, as the reader decodes it, at `p` as a JSON string holds it, and returns its
// length: a byte below 0x80 with its escape if it needs one, else its UTF-8, under `ascii` as a `\u` escape.
@(private = "file")
put_decoded :: #force_inline proc "contextless" (p: [^]u8, d: []u8, ascii: bool) -> int #no_bounds_check {
	switch {
	case len(d) == 0:
		return 0
	case len(d) == 1:
		if needs_escape(d[0], true) {
			return escape_into(p, d[0])
		}
		p[0] = d[0]
		return 1
	case ascii:
		r, _ := utf8.decode_rune(d)
		return rune_units(p, r)
	}
	p[0], p[1] = d[0], d[1]
	return 2
}

// Writes a number whose text is not JSON's: a JSON5 number, or one a JSON read took under `.Non_Finite`, in JSON's
// spelling of the same value, any other format's in the RFC 8259 text `write.number_text` gives. Infinity and NaN have
// none, and a JSON5 text writes them as they were read.
@(private = "file", cold)
put_number :: #force_no_inline proc(out: ^write.Out, w: ^write.Tree, at: tape.Node_Index, t: tape.Node, non_finite: bool, $T: Spec) -> bool {
	json := w.doc.format == &FORMATS[.Json5] || w.doc.format == &FORMATS[.Json] || w.doc.format == &FORMATS[.Jsonc]
	if kind := Number_Spelling(t.spelling & tape.NUMBER_KIND); json && (kind == .Infinity || kind == .Nan) {
		when T == .Json5 {
			write.put(out, tape.span_bytes(w.doc, t.lo, t.n))
			return true
		} else {
			if non_finite {
				if kind == .Nan {
					write.put(out, transmute([]u8)string("null"))
				} else {
					raw := tape.span_bytes(w.doc, t.lo, t.n)
					neg := len(raw) > 0 && raw[0] == '-'
					write.put(out, transmute([]u8)string("-1.7976931348623157e+308" if neg else "1.7976931348623157e+308"))
				}
				return true
			}
		}
	} else {
		buf: [write.NUMBER_ROOM]u8
		if s, ok := write.number_text(w, at, &buf); ok {
			write.put(out, transmute([]u8)s)
			return true
		}
		if nv, nok := tape.node_number(w.doc, at); nok && nv.kind == .Float {
			f := transmute(f64)nv.bits
			when T == .Json5 {
				if f != f {
					write.put(out, transmute([]u8)string("NaN"))
					return true
				}
				if f > 0 && f * 2 == f {
					write.put(out, transmute([]u8)string("Infinity"))
					return true
				}
				if f < 0 && f * 2 == f {
					write.put(out, transmute([]u8)string("-Infinity"))
					return true
				}
			} else {
				if non_finite {
					if f != f {
						write.put(out, transmute([]u8)string("null"))
						return true
					}
					if f > 0 && f * 2 == f {
						write.put(out, transmute([]u8)string("1.7976931348623157e+308"))
						return true
					}
					if f < 0 && f * 2 == f {
						write.put(out, transmute([]u8)string("-1.7976931348623157e+308"))
						return true
					}
				}
			}
		}
	}
	if w.err == nil {
		w.err = write.Refused{at, .No_Spelling}
	}
	return false
}

// Writes number node `at` in RFC 8785 §3.2.2.3 ES6 `Number::toString` form; refuses non-finite values and overflow.
@(private = "file", cold)
put_number_jcs :: #force_no_inline proc(out: ^write.Out, w: ^write.Tree, at: tape.Node_Index, t: tape.Node) -> bool {
	doc := w.doc
	buf: [write.NUMBER_ROOM]u8
	f: f64
	if num, nok := tape.node_number(doc, at); nok {
		switch num.kind {
		case .Int:
			iv := i64(num.bits)
			if iv >= -(1 << 53) && iv <= (1 << 53) {
				if p := write.room(out, 24); p != nil {
					out.cursor += spell.put_i64(p, iv)
					return true
				}
				return false
			}
			f = f64(iv)
		case .Uint:
			if num.bits <= (1 << 53) {
				if p := write.room(out, 24); p != nil {
					out.cursor += spell.put_u64(p, num.bits)
					return true
				}
				return false
			}
			f = f64(num.bits)
		case .Float:
			f = transmute(f64)num.bits
		case .Wide:
			if doc.format != nil && .Binary in doc.format.caps && t.spelling & tape.BINARY_NUM_TEXT == 0 {
				w.err = write.Refused{at, .No_Spelling}
				return false
			}
			raw := tape.span_bytes(doc, t.lo, t.n)
			if !tape.is_json_number(raw) {
				dbuf: [write.NUMBER_ROOM]u8
				s, ok := write.number_text(w, at, &dbuf)
				if !ok || !tape.is_json_number(transmute([]u8)s) {
					if w.err == nil {
						w.err = write.Refused{at, .No_Spelling}
					}
					return false
				}
				raw = transmute([]u8)s
			}
			f = spell.wide_double(raw)
		}
		if s, ok := spell.format_f64_jcs(f, buf[:]); ok {
			write.put(out, transmute([]u8)s)
			return true
		}
	}
	if w.err == nil {
		w.err = write.Refused{at, .No_Spelling}
	}
	return false
}
