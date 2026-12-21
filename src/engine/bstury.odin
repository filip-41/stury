package engine

import "base:runtime"
import "core:io"
import "stury:lib/core/bstury"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_typed "stury:lib/ops/typed"
import ops_write "stury:lib/ops/write"
import schema_check "stury:lib/schema/check"

// Engine integration glue for `.bstury` canonical binary containers:
// write/write_to, multi-doc save, schema check, typed unmarshal/marshal, edit commit, and provenance helpers.

bstury_origin_entry :: proc(meta: bstury.Doc_Meta) -> (Format_Entry, bool) {
	if meta.origin_format_id == 0 {
		return {}, false
	}
	return entry_of_tape_id(meta.origin_format_id)
}

bstury_framing_of :: proc "contextless" (fr: Framing) -> bstury.Framing {
	switch fr {
	case .Single:       return .Single
	case .Lines:        return .Lines
	case .Seq:          return .Seq
	case .Elements:     return .Elements
	case .Members:      return .Members
	case .Concatenated: return .Concatenated
	}
	return .Single
}

#assert(int(bstury.Framing.Single) == int(Framing.Single))
#assert(int(bstury.Framing.Lines) == int(Framing.Lines))
#assert(int(bstury.Framing.Seq) == int(Framing.Seq))
#assert(int(bstury.Framing.Elements) == int(Framing.Elements))
#assert(int(bstury.Framing.Members) == int(Framing.Members))
#assert(int(bstury.Framing.Concatenated) == int(Framing.Concatenated))

@(require_results)
bstury_build_at :: proc(
	src: []u8,
	doc_idx: u32,
	ro := tape.Options{},
	allocator := context.allocator,
) -> (doc: tape.Document, err: tape.Error) {
	ld, lerr := bstury.load_document_at(src, doc_idx, {limits = bstury.limits_from_budget(ro.budget), hash_seed = ro.seed}, allocator)
	if lerr.kind != .None {
		return {}, bstury.tape_error_of(lerr)
	}
	return ld.document, nil
}

@(private = "file")
BSTURY_TAG :: "bstury"

@(private = "file")
bstury_write_err :: proc "contextless" (err: bstury.Error) -> ops_write.Error {
	#partial switch err.kind {
	case .None:          return nil
	case .Out_Of_Memory: return runtime.Allocator_Error.Out_Of_Memory
	case .Bad_Option:    return tape.Bad_Option{err.detail if len(err.detail) > 0 else "options"}
	case:                return ops_write.Refused{tape.ROOT, .Partial}
	}
}

@(private = "file")
write_all_to_sink :: proc(sink: io.Writer, data: []u8) -> ops_write.Error {
	off := 0
	for off < len(data) {
		n, werr := io.write(sink, data[off:])
		if werr != .None {
			return werr
		}
		if n <= 0 {
			return io.Error.Short_Write
		}
		off += n
	}
	return nil
}

@(require_results)
bstury_write :: proc(
	doc: ^tape.Document,
	spec := bstury.Spec.Bstury,
	opts := ops_write.Options{},
	sopts := bstury.Save_Options{preserve_styles = true, preserve_archive = true},
	allocator := context.allocator,
) -> (out: []u8, dropped: tape.Facts, err: ops_write.Error) {
	if cerr := ops_write.check_options(u8(spec), u8(max(bstury.Spec)), opts, {}); cerr != nil {
		return nil, {}, cerr
	}
	if doc == nil {
		return nil, {}, tape.Bad_Option{"doc"}
	}
	blob, serr := bstury.save_document(doc, sopts, allocator)
	if serr.kind != .None {
		return nil, {}, bstury_write_err(serr)
	}
	return blob, {}, nil
}

@(require_results)
bstury_write_to :: proc(
	sink: io.Writer,
	doc: ^tape.Document,
	spec := bstury.Spec.Bstury,
	opts := ops_write.Options{},
	sopts := bstury.Save_Options{preserve_styles = true, preserve_archive = true},
	allocator := context.allocator,
) -> (dropped: tape.Facts, err: ops_write.Error) {
	if sink.procedure == nil {
		return {}, tape.Bad_Option{"sink"}
	}
	blob, d, werr := bstury_write(doc, spec, opts, sopts, allocator)
	if werr != nil {
		return d, werr
	}
	defer delete(blob, allocator)
	return d, write_all_to_sink(sink, blob)
}

@(require_results)
bstury_write_documents :: proc(
	docs: []tape.Document,
	sopts := bstury.Save_Options{preserve_styles = true, preserve_archive = true},
	allocator := context.allocator,
) -> (out: []u8, err: ops_write.Error) {
	blob, serr := bstury.save_documents(docs, sopts, allocator)
	if serr.kind != .None {
		return nil, bstury_write_err(serr)
	}
	return blob, nil
}

@(require_results)
bstury_write_documents_to :: proc(
	sink: io.Writer,
	docs: []tape.Document,
	sopts := bstury.Save_Options{preserve_styles = true, preserve_archive = true},
	allocator := context.allocator,
) -> ops_write.Error {
	if sink.procedure == nil {
		return tape.Bad_Option{"sink"}
	}
	blob, werr := bstury_write_documents(docs, sopts, allocator)
	if werr != nil {
		return werr
	}
	defer delete(blob, allocator)
	return write_all_to_sink(sink, blob)
}

@(private)
bstury_check :: proc(
	src: []u8,
	plan: ^schema_check.Plan,
	spec := bstury.Spec.Bstury,
	opts := schema_check.Options{},
	sink: ^schema_check.Sink = nil,
	allocator := context.allocator,
) -> schema_check.Result {
	return schema_check.check_via_build(src, plan, spec, opts, sink, allocator, bstury.build)
}

@(private)
bstury_unmarshal :: proc(
	src: []u8,
	target: ^$T,
	spec := bstury.Spec.Bstury,
	read := ops_typed.Unmarshal_Options{},
	opts := tape.Options{},
	allocator := context.allocator,
) -> tape.Error {
	return ops_typed.read_via_build(src, target, T, spec, &bstury.SPEC_FORMATS, tape.FORMAT_ID_BSTURY, BSTURY_TAG, read, opts, allocator, bstury.build, bstury.number_value)
}

@(private = "file")
bstury_marshal_emit :: proc(w: ^ops_write.Token_Tape, v: rawptr, Ti: typeid, p: ^ops_typed.Plan, a: runtime.Allocator) -> (ops_write.Error, tape.Error) {
	return ops_typed.marshal(v, Ti, BSTURY_TAG, p, w, ops_write.token_tape_take, a)
}

@(private)
bstury_marshal :: proc(
	value: ^$T,
	spec := bstury.Spec.Bstury,
	opts := ops_write.Options{},
	plan: ^ops_typed.Plan = nil,
	allocator := context.allocator,
) -> (out: []u8, err: ops_write.Error) {
	sopts := bstury.Save_Options{preserve_styles = true, preserve_archive = true}
	return ops_write.marshal_via_token_tape({}, false, value, T, spec, opts, {}, sopts, plan, allocator, bstury_marshal_emit, bstury_write, bstury_write_to)
}

@(private)
bstury_marshal_to :: proc(
	sink: io.Writer,
	value: ^$T,
	spec := bstury.Spec.Bstury,
	opts := ops_write.Options{},
	plan: ^ops_typed.Plan = nil,
	allocator := context.allocator,
) -> ops_write.Error {
	sopts := bstury.Save_Options{preserve_styles = true, preserve_archive = true}
	_, err := ops_write.marshal_via_token_tape(sink, true, value, T, spec, opts, {}, sopts, plan, allocator, bstury_marshal_emit, bstury_write, bstury_write_to)
	return err
}

// Commits an `edit.Overlay` targeting `.bstury` by materializing the edited document and re-encoding it
// losslessly (preserving styles, facts, and metadata).
@(private)
bstury_commit_any :: proc(
	want_doc: bool,
	ov: ^edit.Overlay,
	spec: bstury.Spec,
	opts: edit.Options,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, res: edit.Commit_Result, err: edit.Error) {
	if spec != .Bstury {
		return {}, {}, tape.Bad_Option{"spec"}
	}
	if ov == nil || ov.base == nil {
		return {}, {}, tape.Bad_Option{"overlay"}
	}
	if overlay_has_raw(ov) {
		return {}, {}, edit.refuse(.Unsupported, "raw literal edits cannot be committed to binary .bstury")
	}
	root_h, rerr := edit.ensure_root(ov)
	if rerr != nil {
		return {}, {}, rerr
	}
	mopts := edit.Materialize_Options {
		flags = {.Attributes, .Include_Root_Comments, .Include_Root_Foot},
	}
	mat, merr := edit.materialize_subtree(ov, root_h, tape.ROOT, mopts, allocator)
	if merr != nil {
		return {}, {}, merr
	}
	defer tape.destroy_document(&mat)

	sopts := bstury.Save_Options {
		preserve_styles  = true,
		preserve_archive = true,
		exact_numbers    = true,
	}
	if info, perr := bstury.peek(ov.base.src); perr.kind == .None {
		sopts.origin_format_id = info.origin_format_id
		sopts.origin_framing = info.origin_framing
		sopts.compression = info.codec
	}
	blob, serr := bstury.save_document(&mat, sopts, allocator)
	if serr.kind != .None {
		return {}, {}, edit.convert_write_error(bstury_write_err(serr), ops_write.Refused, "cannot encode edited .bstury document")
	}
	res = edit.Commit_Result {
		bytes     = blob,
		allocator = allocator,
	}
	if want_doc {
		rebuilt, berr := bstury.build(blob, .Bstury, {budget = opts.budget}, allocator)
		if berr != nil {
			edit.destroy_commit_result(&res)
			return {}, {}, edit.refuse(.Invalid_Result, "re-reading committed .bstury document failed")
		}
		return rebuilt, res, nil
	}
	return {}, res, nil
}
