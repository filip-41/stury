package bstury

import "base:runtime"
import "core:container/handle_map"
import "core:io"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_typed "stury:lib/ops/typed"
import ops_write "stury:lib/ops/write"
import schema_check "stury:lib/schema/check"

// Format-surface ops for `.bstury` canonical binary containers:
// write/write_to, multi-document write, schema check, typed unmarshal/marshal, and edit commit.

@(private = "file")
TAG :: "bstury"

@(private = "file")
write_err :: proc "contextless" (err: Error) -> ops_write.Error {
	#partial switch err.kind {
	case .None:          return nil
	case .Out_Of_Memory: return runtime.Allocator_Error.Out_Of_Memory
	case .Bad_Option:    return tape.Bad_Option{err.detail if len(err.detail) > 0 else "options"}
	case:                return ops_write.Refused{tape.ROOT, .Partial}
	}
}

@(require_results)
write :: proc(
	doc: ^tape.Document,
	spec := Spec.Bstury,
	opts := ops_write.Options{},
	sopts := Save_Options{preserve_styles = true, preserve_archive = true},
	allocator := context.allocator,
) -> (out: []u8, dropped: tape.Facts, err: ops_write.Error) {
	if cerr := ops_write.check_options(u8(spec), u8(max(Spec)), opts, {}); cerr != nil {
		return nil, {}, cerr
	}
	if doc == nil {
		return nil, {}, tape.Bad_Option{"doc"}
	}
	blob, serr := save_document(doc, sopts, allocator)
	if serr.kind != .None {
		return nil, {}, write_err(serr)
	}
	return blob, {}, nil
}

@(require_results)
write_to :: proc(
	sink: io.Writer,
	doc: ^tape.Document,
	spec := Spec.Bstury,
	opts := ops_write.Options{},
	sopts := Save_Options{preserve_styles = true, preserve_archive = true},
	allocator := context.allocator,
) -> (dropped: tape.Facts, err: ops_write.Error) {
	if sink.procedure == nil {
		return {}, tape.Bad_Option{"sink"}
	}
	blob, d, werr := write(doc, spec, opts, sopts, allocator)
	if werr != nil {
		return d, werr
	}
	defer delete(blob, allocator)
	_, ferr := io.write_full(sink, blob)
	return d, ferr if ferr != .None else nil
}

@(require_results)
write_documents :: proc(
	docs: []tape.Document,
	sopts := Save_Options{preserve_styles = true, preserve_archive = true},
	allocator := context.allocator,
) -> (out: []u8, err: ops_write.Error) {
	blob, serr := save_documents(docs, sopts, allocator)
	if serr.kind != .None {
		return nil, write_err(serr)
	}
	return blob, nil
}

@(require_results)
write_documents_to :: proc(
	sink: io.Writer,
	docs: []tape.Document,
	sopts := Save_Options{preserve_styles = true, preserve_archive = true},
	allocator := context.allocator,
) -> ops_write.Error {
	if sink.procedure == nil {
		return tape.Bad_Option{"sink"}
	}
	blob, werr := write_documents(docs, sopts, allocator)
	if werr != nil {
		return werr
	}
	defer delete(blob, allocator)
	_, ferr := io.write_full(sink, blob)
	return ferr if ferr != .None else nil
}

@(require_results)
check :: proc(
	src: []u8,
	plan: ^schema_check.Plan,
	spec := Spec.Bstury,
	opts := schema_check.Options{},
	sink: ^schema_check.Sink = nil,
	allocator := context.allocator,
) -> schema_check.Result {
	return schema_check.check_via_build(src, plan, spec, opts, sink, allocator, build)
}

@(require_results)
unmarshal :: proc(
	src: []u8,
	target: ^$T,
	spec := Spec.Bstury,
	read := ops_typed.Unmarshal_Options{},
	opts := tape.Options{},
	allocator := context.allocator,
) -> tape.Error {
	return ops_typed.read_via_build(src, target, T, spec, &SPEC_FORMATS, tape.FORMAT_ID_BSTURY, TAG, read, opts, allocator, build, number_value)
}

@(private = "file")
marshal_emit :: proc(w: ^ops_write.Token_Tape, v: rawptr, Ti: typeid, p: ^ops_typed.Plan, a: runtime.Allocator) -> (ops_write.Error, tape.Error) {
	return ops_typed.marshal(v, Ti, TAG, p, w, ops_write.token_tape_take, a)
}

@(require_results)
marshal :: proc(
	value: ^$T,
	spec := Spec.Bstury,
	opts := ops_write.Options{},
	plan: ^ops_typed.Plan = nil,
	allocator := context.allocator,
) -> (out: []u8, err: ops_write.Error) {
	sopts := Save_Options{preserve_styles = true, preserve_archive = true}
	return ops_write.marshal_via_token_tape({}, false, value, T, spec, opts, {}, sopts, plan, allocator, marshal_emit, write, write_to)
}

@(require_results)
marshal_to :: proc(
	sink: io.Writer,
	value: ^$T,
	spec := Spec.Bstury,
	opts := ops_write.Options{},
	plan: ^ops_typed.Plan = nil,
	allocator := context.allocator,
) -> ops_write.Error {
	sopts := Save_Options{preserve_styles = true, preserve_archive = true}
	_, err := ops_write.marshal_via_token_tape(sink, true, value, T, spec, opts, {}, sopts, plan, allocator, marshal_emit, write, write_to)
	return err
}

@(private = "file")
overlay_has_raw :: proc "contextless" (ov: ^edit.Overlay) -> bool {
	it := handle_map.dynamic_iterator_make(&ov.nodes)
	for n, _ in handle_map.dynamic_iterate(&it) {
		if n.state == .Replaced && n.val.kind == .Raw {
			return true
		}
	}
	return false
}

// Commits an `edit.Overlay` targeting `.bstury` by materializing the edited document and re-encoding it
// losslessly (preserving styles, facts, and metadata).
@(require_results)
commit :: proc(
	want_doc: bool,
	ov: ^edit.Overlay,
	spec: Spec,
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

	sopts := Save_Options {
		preserve_styles  = true,
		preserve_archive = true,
		exact_numbers    = true,
	}
	if info, perr := peek(ov.base.src); perr.kind == .None {
		sopts.origin_format_id = info.origin_format_id
		sopts.origin_framing = info.origin_framing
		sopts.compression = info.codec
	}
	blob, serr := save_document(&mat, sopts, allocator)
	if serr.kind != .None {
		return {}, {}, edit.convert_write_error(write_err(serr), ops_write.Refused, "cannot encode edited .bstury document")
	}
	res = edit.Commit_Result {
		bytes     = blob,
		allocator = allocator,
	}
	if want_doc {
		rebuilt, berr := build(blob, .Bstury, {budget = opts.budget}, allocator)
		if berr != nil {
			edit.destroy_commit_result(&res)
			return {}, {}, edit.refuse(.Invalid_Result, "re-reading committed .bstury document failed")
		}
		return rebuilt, res, nil
	}
	return {}, res, nil
}
