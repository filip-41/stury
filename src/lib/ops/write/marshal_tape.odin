package write

import "base:runtime"
import "core:io"
import "stury:lib/core/tape"

// Shared marshal shell for formats that materialize a `Token_Tape` document before encoding
// (such as Arrow, Parquet, and spreadsheets).
@(require_results)
marshal_via_token_tape :: proc(
	sink: io.Writer,
	value: rawptr,
	T: typeid,
	spec: $S,
	opts: Options,
	allowed: Option_Flags,
	enc: $E,
	plan: ^$P,
	allocator: runtime.Allocator,
	$emit: proc(w: ^Token_Tape, value: rawptr, T: typeid, plan: ^P, allocator: runtime.Allocator) -> (Error, tape.Error),
	$write_buf: proc(doc: ^tape.Document, spec: S, opts: Options, enc: E, allocator: runtime.Allocator) -> ([]u8, tape.Facts, Error),
	$write_sink: proc(sink: io.Writer, doc: ^tape.Document, spec: S, opts: Options, enc: E, allocator: runtime.Allocator) -> (tape.Facts, Error),
) -> (out: []u8, err: Error) {
	if cerr := check_options(u8(spec), u8(max(S)), opts, allowed); cerr != nil {
		return nil, cerr
	}
	tt: Token_Tape
	if serr := token_tape_start(&tt, false, 0, allocator); serr != nil {
		return nil, serr
	}
	defer token_tape_drop(&tt)
	werr, merr := emit(&tt, value, T, plan, allocator)
	if werr != nil {
		return nil, werr
	}
	if merr != nil {
		return nil, typed_error(merr)
	}
	if !token_tape_done(&tt) {
		return nil, Refused{0, .Malformed}
	}
	doc, derr := token_tape_document(&tt)
	if derr != nil {
		return nil, derr
	}
	if sink.procedure != nil {
		_, aerr := write_sink(sink, &doc, spec, opts, enc, allocator)
		return nil, aerr
	}
	bytes, _, aerr := write_buf(&doc, spec, opts, enc, allocator)
	return bytes, aerr
}
