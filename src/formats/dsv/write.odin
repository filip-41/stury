package dsv

import "base:runtime"
import "core:io"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Document writers for delimited text, spelling cells by the rules of `spec`.

Write_Options :: write.Options
Write_Error :: write.Error

// Writes value `opts.node` of `doc`, a document of any format, as a text of `spec`, a record a line, in a buffer from
// `allocator` that the caller owns. The value is a table a delimited read built, or an array of objects, under the union
// of their keys in the order they come (or no header line under `no_header`), or an array of
// arrays written as headerless rows, or an array of scalars written one cell per line. A cell
// is a scalar: null an empty cell, a string its text, a byte string its payload's base64, quoted (CSV) or escaped (TSV) where it must be, a number or
// boolean its text, which reads back as text unless the options `infer`. `opts.format` holds the `Dsv_Options`, by
// default those `doc` was read with when it is delimited (clearing an incompatible `delimiter` or `comment` across
// specs). Comments on the table and on its records are written as
// comment lines under a comment byte. Returns the kinds of the facts `doc` holds that the text does not.
write :: proc(doc: ^tape.Document, spec := Spec.Csv, opts := Write_Options{}, allocator := context.allocator) -> (text: []u8, dropped: tape.Facts, err: Write_Error) {
	return write.to_buffer(doc, u8(spec), opts, allocator, write_out)
}

// `write` into `sink`, through a buffer of `write.SINK_BYTES` from `allocator`. A sink with no procedure is
// `Bad_Option{"sink"}`. On a refusal or a failed sink the sink may hold a prefix of the text.
write_to :: proc(sink: io.Writer, doc: ^tape.Document, spec := Spec.Csv, opts := Write_Options{}, allocator := context.allocator) -> (dropped: tape.Facts, err: Write_Error) {
	return write.to_sink(sink, doc, u8(spec), opts, allocator, write_out)
}

@(private)
check_stream_write_opts :: proc "contextless" (spec: Spec, opts: Write_Options) -> Write_Error {
	if opts.framing == .Seq {
		return tape.Bad_Option{"framing"}
	}
	return write.check_options(u8(spec), u8(max(Spec)), opts, {.Sort_Keys, .Framing, .Dsv_Format, .Dsv_Header})
}

@(private)
put_line_end_out :: #force_inline proc(out: ^write.Out, crlf: bool) #no_bounds_check {
	if crlf {
		if p := write.room(out, 2); p != nil {
			p[0], p[1] = '\r', '\n'
			out.cursor += 2
		}
		return
	}
	write.put_byte(out, '\n')
}

@(private)
write_out :: proc(out: ^write.Out, doc: ^tape.Document, wanted: u8, opts: Write_Options, allocator: runtime.Allocator) -> (tape.Facts, write.Error) {
	if err := write.check_options(wanted, u8(max(Spec)), opts, {.Sort_Keys, .Dsv_Format, .Node}); err != nil {
		return {}, err
	}
	spec := Spec(wanted)
	cells, d, verbatim, err := resolve_options(spec, opts, doc)
	if err != nil {
		return {}, err
	}
	return table(out, doc, &FORMATS[spec], cells, d, verbatim, opts, allocator)
}

@(private, require_results)
dsv_options_bad :: proc "contextless" (spec: Spec, d: tape.Dsv_Options) -> (bad: tape.Bad_Option, ok: bool) {
	// A read refuses the options a write cannot use either: a delimiter or comment byte the spec cannot frame.
	// Validate directly through `pass_options` so write-only binaries do not link the DSV parser walks.
	refused: tape.Error
	switch spec {
	case .Csv:   _, refused = pass_options(.Csv, {format = d})
	case .Tsv:   _, refused = pass_options(.Tsv, {format = d})
	case .Plain: _, refused = pass_options(.Plain, {format = d})
	}
	return refused.(tape.Bad_Option)
}

// Inherits `Dsv_Options` from `doc` when it holds `Tabular_Ext`, clearing a delimiter or comment byte incompatible
// with target `spec`.
@(private, require_results)
inherit_dsv_options :: proc "contextless" (doc: ^tape.Document, spec: Spec) -> (d: tape.Dsv_Options, read: Maybe(tape.Dsv_Options)) {
	if doc == nil || doc.ext == nil || doc.format == nil {
		return
	}
	if ext, tabular := doc.ext.format.(tape.Tabular_Ext); tabular {
		d = ext.options
		if doc.format == &FORMATS[spec] {
			read = ext.options
		} else {
			if doc.format.options == .Dsv || (spec == .Csv && d.delimiter == '\t') || (spec == .Tsv && d.delimiter != '\t') {
				d.delimiter = 0
			}
			if d.comment != 0 {
				if bad, refused := dsv_options_bad(spec, d); refused && bad.option == "comment" {
					d.comment = 0
				}
			}
		}
	}
	return
}

// Validates `opts.format` for `spec`, inheriting options from `doc` when it is a delimited document, and resolves its
// delimiter and cell rules.
@(private)
resolve_options :: proc(spec: Spec, opts: Write_Options, doc: ^tape.Document) -> (cells: Cells, d: tape.Dsv_Options, verbatim: bool, err: Write_Error) {
	given: bool
	d, given = opts.format.(tape.Dsv_Options)
	if !given && opts.format != nil {
		return {}, {}, false, tape.Bad_Option{"format"}
	}
	inherited, read := inherit_dsv_options(doc, spec)
	if !given {
		d = inherited
	}
	if bad, refused := dsv_options_bad(spec, d); refused {
		return {}, {}, false, bad
	}
	d.delimiter = spec_delimiter(spec, d.delimiter)
	// A text of `spec` written under the options it was read with keeps the cells it read plainly.
	if r, ok := read.?; ok {
		r.delimiter, r.crlf = spec_delimiter(spec, r.delimiter), d.crlf
		verbatim = r == d
	}
	return SPEC_CELLS[spec], d, verbatim, nil
}
