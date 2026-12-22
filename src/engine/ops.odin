package engine

import "base:runtime"
import "core:container/handle_map"
import "core:io"
import "stury:formats/arrow"
import "stury:formats/cbor"
import "stury:formats/dotenv"
import "stury:formats/dsv"
import "stury:formats/hcl"
import "stury:formats/html"
import "stury:formats/ini"
import "stury:formats/json"
import "stury:formats/lua"
import "stury:formats/bstury"
import "stury:lib/core/tape"
import "stury:lib/ops/css"
import diff "stury:lib/ops/diff"
import "stury:lib/ops/edit"
import ops_typed "stury:lib/ops/typed"
import ops_write "stury:lib/ops/write"
import "stury:lib/query"
import schema_check "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:lib/schema/schema"
import "stury:formats/msgpack"
import "stury:formats/parquet"
import "stury:formats/properties"
import "stury:render"
import "stury:formats/sheet"
import "stury:formats/toml"
import "stury:formats/xml"
import "stury:formats/yaml"

// Runtime-dispatched universal operations over any registered format spec or runtime handle.

Format_Error :: union {
	tape.Error,
	ops_write.Error,
}

Diff_Error :: union {
	tape.Error,
	runtime.Allocator_Error,
}

// Re-exports of core op types/helpers so thin shells (`cli`, `stury`) do not import `lib/ops/*` or `lib/schema/check` directly.
Write_Options :: ops_write.Options
Write_Error :: ops_write.Error
Write_Refused :: ops_write.Refused
Write_Record_Framing :: ops_write.Record_Framing
Write_Token_Tape :: ops_write.Token_Tape
Write_Token_Kind :: ops_write.Token_Kind
Dsv_Writer :: dsv.Writer
Render_Mode :: render.Mode
Render_Options :: render.Options
WRITE_SINK_BYTES :: ops_write.SINK_BYTES

is_valid_a1_range :: sheet.is_valid_a1_range
sheet_col_letters :: sheet.col_index_to_letters

// Inspects a spreadsheet archive's ZIP central directory for VBA macros or
// lossy workbook extras (drawings, charts, pivots, tables, media, links, ODS macros).
sheet_lossy_extras :: proc(src: []u8, spec: Spec, allocator := context.allocator) -> (has_vba, has_extras: bool) {
	if s, ok := spec.(sheet.Spec); ok {
		return sheet.lossy_extras(src, s, allocator)
	}
	return false, false
}
render_to :: render.write_to
render_empty_header_to :: render.write_empty_header
render_docs :: render.write_docs
token_tape_start :: ops_write.token_tape_start
token_tape_take :: ops_write.token_tape_take
token_tape_bytes :: ops_write.token_tape_bytes
token_tape_done :: ops_write.token_tape_done
token_tape_document :: ops_write.token_tape_document
token_tape_absorb_flags :: ops_write.token_tape_absorb_flags
token_tape_drop :: ops_write.token_tape_drop
tokens_of :: ops_write.tokens_of

@(require_results)
dsv_writer_start :: proc(w: ^Dsv_Writer, to: Spec, opts := ops_write.Options{}, sink := io.Writer{}, allocator := context.allocator) -> ops_write.Error {
	spec, ok := to.(dsv.Spec)
	if !ok {
		return tape.Bad_Option{"to"}
	}
	return dsv.writer_start(w, spec, opts, sink, allocator)
}

dsv_writer_token :: dsv.token
dsv_writer_end :: dsv.writer_end
dsv_writer_drop :: dsv.writer_drop
dsv_writer_headed :: dsv.writer_headed

@(private = "file")
VERSION_DEFINE :: #config(STURY_VERSION, "0.5.1")
STURY_VERSION :: VERSION_DEFINE[1:len(VERSION_DEFINE) - 1] when len(VERSION_DEFINE) >= 2 && (VERSION_DEFINE[0] == '"' || VERSION_DEFINE[0] == '\'') && VERSION_DEFINE[len(VERSION_DEFINE) - 1] == VERSION_DEFINE[0] else VERSION_DEFINE

Diff_Arrays :: diff.Arrays
Diff_Key_Rule :: diff.Key_Rule
Diff_Options :: diff.Options
Diff_Change :: diff.Change
Diff_Patch :: diff.Patch
diff_to_patch :: diff.diff_to_patch
destroy_diff_result :: diff.destroy_result
destroy_diff_patch :: diff.destroy_patch

@(rodata)
DIFF_OP_NAMES := [diff.Op]string{
	.Added   = "added",
	.Removed = "removed",
	.Changed = "changed",
	.Fact    = "fact",
}

// Serializes an RFC 6902 JSON Patch document using `wopts`, optionally filtering ops via `ignore_fn`.
@(optimization_mode = "favor_size")
write_rfc6902_patch_json :: proc(
	patch: ^Diff_Patch,
	wopts: Write_Options,
	alloc: runtime.Allocator,
	ignore_fn: proc(path, from: string, has_from: bool, ctx: rawptr) -> bool = nil,
	ignore_ctx: rawptr = nil,
) -> (txt: []u8, op_count: int, werr: Write_Error, ok: bool) {
	append_patch_node :: proc(tt: ^Write_Token_Tape, doc: ^tape.Document, node: tape.Node_Index, alloc: runtime.Allocator) -> (Write_Error, bool) {
		jb, _, jerr := json.write(doc, .Json, {node = node}, alloc)
		if jerr != nil { return jerr, false }
		defer delete(jb, alloc)
		vd, berr := json.build(jb, .Json, {}, alloc)
		if berr != nil { return nil, false }
		defer tape.destroy(&vd)
		if tokens_of(&vd, tape.ROOT, tt, token_tape_take, alloc) != nil { return nil, false }
		return nil, true
	}
	tt: Write_Token_Tape
	if token_tape_start(&tt, false, 0, alloc) != nil { return nil, 0, nil, false }
	defer token_tape_drop(&tt)
	if token_tape_take(&tt, .Array, "") != nil { return nil, 0, nil, false }
	for po in patch.ops {
		has_from := po.op == .Move || po.op == .Copy
		if ignore_fn != nil && ignore_fn(po.path, po.from, has_from, ignore_ctx) {
			continue
		}
		if token_tape_take(&tt, .Object, "") != nil { return nil, 0, nil, false }
		if token_tape_take(&tt, .Key, "op") != nil || token_tape_take(&tt, .String, diff.PATCH_OP_NAMES[po.op]) != nil { return nil, 0, nil, false }
		if has_from {
			if token_tape_take(&tt, .Key, "from") != nil || token_tape_take(&tt, .String, po.from) != nil { return nil, 0, nil, false }
		}
		if token_tape_take(&tt, .Key, "path") != nil || token_tape_take(&tt, .String, po.path) != nil { return nil, 0, nil, false }
		if po.op == .Add || po.op == .Replace || po.op == .Test {
			if token_tape_take(&tt, .Key, "value") != nil { return nil, 0, nil, false }
			if po.doc != nil && len(po.nodes) > 0 {
				if token_tape_take(&tt, .Array, "") != nil { return nil, 0, nil, false }
				for n in po.nodes {
					if pe, pok := append_patch_node(&tt, po.doc, n, alloc); !pok { return nil, 0, pe, false }
				}
				if token_tape_take(&tt, .Close, "") != nil { return nil, 0, nil, false }
			} else if po.doc != nil && po.node != tape.NO_NODE {
				if pe, pok := append_patch_node(&tt, po.doc, po.node, alloc); !pok { return nil, 0, pe, false }
			} else {
				if token_tape_take(&tt, .Null, "") != nil { return nil, 0, nil, false }
			}
		}
		if token_tape_take(&tt, .Close, "") != nil { return nil, 0, nil, false }
		op_count += 1
	}
	if token_tape_take(&tt, .Close, "") != nil { return nil, 0, nil, false }
	doc, derr := token_tape_document(&tt)
	if derr != nil { return nil, 0, nil, false }
	out, _, err := write(&doc, spec_of_id(.Json), wopts, alloc)
	if err != nil { return nil, 0, err, false }
	return out, op_count, nil, true
}

Edit_Options :: edit.Options
Edit_Error :: edit.Error
Edit_Refusal :: edit.Refusal
Edit_Unshare_Event :: edit.Unshare_Event
budget_exceeded_message :: edit.budget_exceeded_message
clone_unshare_events :: edit.clone_unshare_events
destroy_unshare_events :: edit.destroy_unshare_events
edit_get_node_by_idx :: edit.get_node_by_idx
destroy_commit_result :: edit.destroy_commit_result

Check_Options :: schema_check.Options
Check_Sink :: schema_check.Sink
Check_Error :: schema_check.Check_Error
Check_Result :: schema_check.Result
check_sink_init :: schema_check.sink_init
check_sink_destroy :: schema_check.sink_destroy
check_result_destroy :: schema_check.result_destroy

// CSS markup attribute hook for jq/query runtimes.
markup_hook :: proc(_: rawptr, doc: ^tape.Document) -> (css.Options, bool) {
	if doc != nil && doc.format != nil && .Attribute in doc.format.facts {
		return {fold = .Fold_Css in doc.format.caps}, true
	}
	return {}, false
}

// XML element name validation and W3C XInclude 1.0 expansion re-exports for thin shells.
xml_is_valid_name             :: xml.is_valid_name
Xinclude_Load_Status          :: xml.Xinclude_Load_Status
Xinclude_Span                 :: xml.Xinclude_Span
Xinclude_Options              :: xml.Xinclude_Options
expand_xinclude               :: xml.expand_xinclude
destroy_xinclude_source_map   :: xml.destroy_xinclude_source_map
DEFAULT_XINCLUDE_MAX_DEPTH    :: xml.DEFAULT_XINCLUDE_MAX_DEPTH
DEFAULT_XINCLUDE_MAX_INCLUDES :: xml.DEFAULT_XINCLUDE_MAX_INCLUDES
DEFAULT_XINCLUDE_MAX_BYTES    :: xml.DEFAULT_XINCLUDE_MAX_BYTES

// Strict JSON parser hook for `jq.Hooks.parse_json` and `query.Embed_Host.parse_json`.
parse_json_hook :: proc(_: rawptr, src: []u8, budget: tape.Budget, allocator: runtime.Allocator) -> (tape.Document, tape.Error) {
	return build(src, spec_of_id(.Json), {budget = budget}, allocator)
}

// The reader of schema text, and of the vendored meta-schemas, in format `id`, for `schema.Options.reader`.
schema_reader :: proc "contextless" (id: Format_Id) -> schema.Schema_Reader {
	f, r := handles_of_id(id)
	return {format = f, reads = r}
}

@(private = "file")
decompress_tape_err :: proc "contextless" (err: Decompress_Error) -> tape.Error {
	switch err {
	case .None:           return nil
	case .Limit_Exceeded: return tape.Exceeded{at = 0, kind = .Memory}
	case .Out_Of_Memory:  return runtime.Allocator_Error.Out_Of_Memory
	case .Unsupported:    return tape.Bad_Option{"compression"}
	case .Invalid:        return tape.Fault{at = 0, kind = .Bad_Char}
	}
	return tape.Fault{at = 0, kind = .Bad_Char}
}

@(private = "file")
maybe_decompress_opt :: proc(src: []u8, spec: Spec, opts: tape.Options, decompress: bool, allocator: runtime.Allocator) -> (out: []u8, owned: bool, err: tape.Error) {
	if !decompress || opts.pieces != nil {
		return src, false, nil
	}
	if spec == nil {
		return nil, false, tape.Bad_Option{"spec"}
	}
	dec, _, is_owned, derr := maybe_decompress(src, spec, decompress_opts_for_budget(opts.budget), allocator)
	if derr != .None {
		return nil, false, decompress_tape_err(derr)
	}
	return dec, is_owned, nil
}

@(private = "file")
adopt_decompressed_src :: proc(doc: ^tape.Document, eff: []u8, owned: bool, allocator: runtime.Allocator) {
	if !owned {
		return
	}
	if !tape.adopt_src(doc, eff) {
		tape.clear_borrowed_archive(doc, eff)
		delete(eff, allocator)
	}
}

@(require_results)
validate :: proc(src: []u8, spec: Spec, opts := tape.Options{}, allocator := context.allocator, decompress := false) -> tape.Error {
	eff, owned, derr := maybe_decompress_opt(src, spec, opts, decompress, allocator)
	if derr != nil { return derr }
	defer if owned { delete(eff, allocator) }
	f, r := handles_of_spec(spec)
	return r.validate(f, eff, opts, allocator) if f != nil && r != nil else tape.Bad_Option{"spec"}
}

validate_jcs :: json.validate_jcs

// Validates HTML collecting all WHATWG parse errors as warnings (`tape.Fault` slice on `allocator`).
// Non-HTML specs return `is_html = false`. Option/encoding/UTF-8/budget/OOM errors remain hard errors.
@(require_results)
validate_html_warnings :: proc(src: []u8, spec: Spec, opts := tape.Options{}, allocator := context.allocator, decompress := false) -> (warnings: []tape.Fault, is_html: bool, hard_err: tape.Error) {
	hspec, ok := spec.(html.Spec)
	if !ok {
		return nil, false, nil
	}
	eff, owned, derr := maybe_decompress_opt(src, spec, opts, decompress, allocator)
	if derr != nil { return nil, true, derr }
	defer if owned { delete(eff, allocator) }
	ws, herr := html.validate_all(eff, hspec, opts, {}, allocator)
	return ws, true, herr
}

// Counts rows directly from columnar container metadata (Parquet footer / Arrow IPC batches)
// without materializing row documents. Returns `supported = false` for non-columnar specs.
@(require_results)
count_rows :: proc(src: []u8, spec: Spec, opts := tape.Options{}, allocator := context.allocator) -> (count: u64, supported: bool, err: tape.Error) {
	#partial switch s in spec {
	case parquet.Spec:
		n, perr := parquet.count_rows(src, s, opts, allocator)
		return n, true, perr
	case arrow.Spec:
		n, aerr := arrow.count_rows(src, s, opts, allocator)
		return n, true, aerr
	}
	return 0, false, nil
}

@(require_results)
build :: proc(src: []u8, spec: Spec, opts := tape.Options{}, allocator := context.allocator, decompress := false) -> (doc: tape.Document, err: tape.Error) {
	eff, owned, derr := maybe_decompress_opt(src, spec, opts, decompress, allocator)
	if derr != nil { return {}, derr }
	f, r := handles_of_spec(spec)
	if f == nil || r == nil {
		if owned { delete(eff, allocator) }
		return {}, tape.Bad_Option{"spec"}
	}
	doc, err = r.build(f, eff, opts, allocator)
	if err != nil {
		if owned { delete(eff, allocator) }
		return {}, err
	}
	adopt_decompressed_src(&doc, eff, owned, allocator)
	return doc, nil
}

@(require_results)
scan :: proc(src: []u8, demand: ^tape.Demand, spec: Spec, read := tape.Read_Options{}, opts := tape.Options{}, allocator := context.allocator, decompress := false) -> (doc: tape.Document, err: tape.Error) {
	eff, owned, derr := maybe_decompress_opt(src, spec, opts, decompress, allocator)
	if derr != nil { return {}, derr }
	f, r := handles_of_spec(spec)
	if f == nil || r == nil {
		if owned { delete(eff, allocator) }
		return {}, tape.Bad_Option{"spec"}
	}
	doc, err = r.scan(f, eff, demand, read, opts, allocator)
	if err != nil {
		if owned { delete(eff, allocator) }
		return {}, err
	}
	adopt_decompressed_src(&doc, eff, owned, allocator)
	return doc, nil
}

// Applies optional XML schema-guided array normalization and attribute materialization in place.
postprocess_xml_doc :: proc(
	doc: ^tape.Document,
	xml_arrays: tape.Xml_Arrays,
	xml_desc: ^Schema_Description,
	with_attrs: bool,
	allocator := context.allocator,
) -> tape.Error {
	if doc == nil || len(doc.nodes) == 0 || doc.format == nil {
		return nil
	}
	if xml_arrays == .Schema && xml_desc != nil && doc.format.id == tape.FORMAT_ID_XML {
		if err := apply_xml_arrays(doc, .Schema, xml_desc, allocator); err != nil {
			return err
		}
	}
	if with_attrs && .Attribute in doc.format.facts {
		if err := materialize_attrs(doc, allocator); err != nil {
			return err
		}
	}
	return nil
}

@(require_results)
records_open :: proc(src: []u8, spec: Spec, framing := tape.Framing.Lines, opts := tape.Options{}, path: []tape.Step = nil, allocator := context.allocator) -> (^tape.Records, tape.Error) {
	f, r := handles_of_spec(spec)
	if f == nil || r == nil {
		return nil, tape.Bad_Option{"spec"}
	}
	recs, aerr := r.records(f, src, framing, opts, path, allocator)
	if aerr != nil {
		return nil, aerr
	}
	return recs, nil
}

@(private = "file")
normalize_json_write_opts :: #force_inline proc "contextless" (opts: ops_write.Options) -> ops_write.Options {
	eff := opts
	if eff.framing == .Lines {
		eff.indent = 0
		eff.tab = false
	}
	return eff
}

@(private = "file")
write_std :: #force_inline proc(
	to_sink: bool, sink: io.Writer, doc: ^tape.Document, spec: $S, opts: ops_write.Options, allocator: runtime.Allocator,
	$w_fn: proc(^tape.Document, S, ops_write.Options, runtime.Allocator) -> ([]u8, tape.Facts, ops_write.Error),
	$wt_fn: proc(io.Writer, ^tape.Document, S, ops_write.Options, runtime.Allocator) -> (tape.Facts, ops_write.Error),
) -> ([]u8, tape.Facts, ops_write.Error) {
	if to_sink {
		d, e := wt_fn(sink, doc, spec, opts, allocator)
		return nil, d, e
	}
	return w_fn(doc, spec, opts, allocator)
}

@(private = "file")
write_arrow_any :: proc(to_sink: bool, sink: io.Writer, doc: ^tape.Document, target: arrow.Spec, opts: ops_write.Options, allocator: runtime.Allocator, schema_desc: ^Schema_Description) -> ([]u8, tape.Facts, ops_write.Error) {
	enc := arrow.DEFAULT_ENCODE_OPTIONS
	asc: arrow.Schema
	has_asc := false
	if schema_desc != nil {
		s, smerr := arrow.from_rules_description(schema_desc, allocator)
		if smerr == .Out_Of_Memory { return nil, {}, runtime.Allocator_Error.Out_Of_Memory }
		if smerr == .None { asc, has_asc = s, true; enc.schema = &asc }
	}
	defer if has_asc { arrow.destroy_schema(&asc) }
	if to_sink { d, e := arrow.write_to(sink, doc, target, opts, enc, allocator); return nil, d, e }
	return arrow.write(doc, target, opts, enc, allocator)
}

@(private = "file")
write_parquet_any :: proc(to_sink: bool, sink: io.Writer, doc: ^tape.Document, target: parquet.Spec, opts: ops_write.Options, allocator: runtime.Allocator, runner: ^tape.Runner, schema_desc: ^Schema_Description) -> ([]u8, tape.Facts, ops_write.Error) {
	enc := parquet.DEFAULT_ENCODE_OPTIONS
	enc.runner = runner
	elems: []parquet.Schema_Element
	if schema_desc != nil {
		pe, smerr := parquet.from_rules_description(schema_desc, allocator)
		if smerr == .Out_Of_Memory { return nil, {}, runtime.Allocator_Error.Out_Of_Memory }
		if smerr == .None { elems = pe; enc.schema = pe }
	}
	defer if len(elems) > 0 { parquet.destroy_schema_elements(elems, allocator) }
	if to_sink { d, e := parquet.write_to(sink, doc, target, opts, enc, allocator); return nil, d, e }
	return parquet.write(doc, target, opts, enc, allocator)
}

@(private = "file")
write_any :: proc(to_sink: bool, sink: io.Writer, doc: ^tape.Document, to: Spec, opts: ops_write.Options, allocator: runtime.Allocator, runner: ^tape.Runner, schema_desc: ^Schema_Description) -> ([]u8, tape.Facts, ops_write.Error) {
	switch target in to {
	case json.Spec:    return write_std(to_sink, sink, doc, target, normalize_json_write_opts(opts), allocator, json.write, json.write_to)
	case toml.Spec:    return write_std(to_sink, sink, doc, target, opts, allocator, toml.write, toml.write_to)
	case xml.Spec:     return write_std(to_sink, sink, doc, target, opts, allocator, xml.write, xml.write_to)
	case dsv.Spec:     return write_std(to_sink, sink, doc, target, opts, allocator, dsv.write, dsv.write_to)
	case cbor.Spec:    return write_std(to_sink, sink, doc, target, opts, allocator, cbor.write, cbor.write_to)
	case yaml.Spec:    return write_std(to_sink, sink, doc, target, opts, allocator, yaml.write, yaml.write_to)
	case html.Spec:    return write_std(to_sink, sink, doc, target, opts, allocator, html.write, html.write_to)
	case msgpack.Spec: return write_std(to_sink, sink, doc, target, opts, allocator, msgpack.write, msgpack.write_to)
	case arrow.Spec:   return write_arrow_any(to_sink, sink, doc, target, opts, allocator, schema_desc)
	case parquet.Spec: return write_parquet_any(to_sink, sink, doc, target, opts, allocator, runner, schema_desc)
	case sheet.Spec:   return write_std(to_sink, sink, doc, target, opts, allocator, sheet.write, sheet.write_to)
	case dotenv.Spec:  return write_std(to_sink, sink, doc, target, opts, allocator, dotenv.write, dotenv.write_to)
	case ini.Spec:     return write_std(to_sink, sink, doc, target, opts, allocator, ini.write, ini.write_to)
	case hcl.Spec:        return write_std(to_sink, sink, doc, target, opts, allocator, hcl.write, hcl.write_to)
	case properties.Spec: return write_std(to_sink, sink, doc, target, opts, allocator, properties.write, properties.write_to)
	case lua.Spec:        return write_std(to_sink, sink, doc, target, opts, allocator, lua.write, lua.write_to)
	case bstury.Spec:
		sopts := bstury.Save_Options{preserve_styles = true, preserve_archive = true}
		if to_sink { d, e := bstury_write_to(sink, doc, target, opts, sopts, allocator); return nil, d, e }
		return bstury_write(doc, target, opts, sopts, allocator)
	case nil:
	}
	return nil, {}, tape.Bad_Option{"to"}
}

@(require_results)
write :: proc(doc: ^tape.Document, to: Spec, opts := ops_write.Options{}, allocator := context.allocator, runner: ^tape.Runner = nil, schema_desc: ^Schema_Description = nil) -> (text: []u8, dropped: tape.Facts, err: ops_write.Error) {
	return write_any(false, {}, doc, to, opts, allocator, runner, schema_desc)
}

@(require_results)
write_to :: proc(sink: io.Writer, doc: ^tape.Document, to: Spec, opts := ops_write.Options{}, allocator := context.allocator, runner: ^tape.Runner = nil, schema_desc: ^Schema_Description = nil) -> (dropped: tape.Facts, err: ops_write.Error) {
	_, dropped, err = write_any(true, sink, doc, to, opts, allocator, runner, schema_desc)
	return
}

// Streaming columnar writer (Parquet/Arrow): the schema is frozen before
// the first chunk via a whole-input prescan (`Stream_Prescan` ->
// Streaming columnar writer facade: commit a prescanned schema with
// `stream_writer_begin_prescan`, then append RowGroups/RecordBatches
// straight to the sink.
Stream_Writer :: struct {
	spec: Spec,
	pq:   parquet.Stream_Writer,
	ar:   arrow.Stream_Writer,
}

// Whole-input schema prescan for the streaming columnar writer, behind the
// facade so callers never import the format packages directly.
Stream_Prescan :: struct {
	spec: Spec,
	acc:  ops_write.Columnar_Accum,
}

prescan_init :: proc(ps: ^Stream_Prescan, spec: Spec, allocator: runtime.Allocator) -> bool {
	if ps == nil {
		return false
	}
	ps^ = {}
	#partial switch _ in spec {
	case parquet.Spec:
		parquet.schema_accum_init(&ps.acc, allocator)
		ps.spec = spec
		return true
	case arrow.Spec:
		arrow.schema_accum_init(&ps.acc, allocator)
		ps.spec = spec
		return true
	}
	return false
}

prescan_add :: proc(ps: ^Stream_Prescan, doc: ^tape.Document, root: tape.Node_Index) -> (ok: bool, err: runtime.Allocator_Error) {
	if ps == nil || ps.spec == nil {
		return false, nil
	}
	return ops_write.columnar_accum_add(&ps.acc, doc, root)
}

prescan_add_docs :: proc(ps: ^Stream_Prescan, docs: []tape.Document) -> (ok: bool, err: runtime.Allocator_Error) {
	if ps == nil || ps.spec == nil {
		return false, nil
	}
	for &d in docs {
		ok, err = ops_write.columnar_accum_add(&ps.acc, &d)
		if !ok || err != nil {
			return ok, err
		}
	}
	return true, nil
}

prescan_destroy :: proc(ps: ^Stream_Prescan) {
	if ps == nil {
		return
	}
	ops_write.columnar_accum_destroy(&ps.acc)
	ps^ = {}
}

// Finalizes `ps` (consuming and destroying it) and begins writing to `sink`.
// Returns `ok == false` with `err == nil` when the prescanned schema requires the buffered writer.
stream_writer_begin_prescan :: proc(
	sw: ^Stream_Writer,
	ps: ^Stream_Prescan,
	sink: io.Writer,
	opts: Write_Options,
	allocator: runtime.Allocator,
) -> (ok: bool, err: Write_Error) {
	if sw == nil || ps == nil {
		return false, nil
	}
	spec := ps.spec
	ps.spec = nil
	#partial switch target in spec {
	case parquet.Spec:
		sc, ferr := parquet.schema_accum_finish(&ps.acc)
		if ferr != nil {
			stream_writer_destroy(sw)
			return false, ferr
		}
		defer parquet.destroy_stream_schema(&sc)
		ok, err = parquet.stream_writer_begin_inferred(&sw.pq, sink, opts, parquet.DEFAULT_ENCODE_OPTIONS, &sc, allocator)
	case arrow.Spec:
		sc, ferr := arrow.schema_accum_finish(&ps.acc)
		if ferr != nil {
			stream_writer_destroy(sw)
			return false, ferr
		}
		defer arrow.destroy_schema(&sc)
		ok, err = arrow.stream_writer_begin_schema(&sw.ar, sink, target, opts, arrow.DEFAULT_ENCODE_OPTIONS, &sc, allocator)
	case:
		ops_write.columnar_accum_destroy(&ps.acc)
		return false, nil
	}
	if err != nil || !ok {
		stream_writer_destroy(sw)
		return false, err
	}
	sw.spec = spec
	return true, nil
}

stream_writer_write_doc :: proc(sw: ^Stream_Writer, doc: ^tape.Document, root: tape.Node_Index) -> ops_write.Error {
	#partial switch _ in sw.spec {
	case parquet.Spec:
		return parquet.stream_writer_write_doc(&sw.pq, doc, root)
	case arrow.Spec:
		return arrow.stream_writer_write_doc(&sw.ar, doc, root)
	}
	return tape.Bad_Option{"stream_writer"}
}

stream_writer_finish :: proc(sw: ^Stream_Writer) -> ops_write.Error {
	#partial switch _ in sw.spec {
	case parquet.Spec:
		return parquet.stream_writer_finish(&sw.pq)
	case arrow.Spec:
		return arrow.stream_writer_finish(&sw.ar)
	}
	return tape.Bad_Option{"stream_writer"}
}

stream_writer_destroy :: proc(sw: ^Stream_Writer) {
	if sw == nil {
		return
	}
	parquet.stream_writer_destroy(&sw.pq)
	arrow.stream_writer_destroy(&sw.ar)
	sw^ = {}
}

// Writes every top-level element of an array document as NDJSON/JSON-seq records using one shared sink buffer.
@(require_results)
write_json_array_records_to :: proc(sink: io.Writer, doc: ^tape.Document, to: Spec, opts := ops_write.Options{}, allocator := context.allocator) -> (dropped: tape.Facts, err: ops_write.Error) {
	if target, ok := to.(json.Spec); ok {
		return json.write_array_records_to(sink, doc, target, normalize_json_write_opts(opts), allocator)
	}
	return {}, tape.Bad_Option{"to"}
}

@(require_results)
unmarshal :: proc(
	src: []u8,
	target: ^$T,
	spec: Spec,
	read := ops_typed.Unmarshal_Options{},
	opts := tape.Options{},
	allocator := context.allocator,
	decompress := false,
) -> tape.Error {
	eff := src
	owned := false
	if decompress {
		derr: tape.Error
		eff, owned, derr = maybe_decompress_opt(src, spec, opts, true, allocator)
		if derr != nil { return derr }
	}
	defer if owned { delete(eff, allocator) }
	if owned && read.borrow_strings {
		return tape.Bad_Option{"borrow_strings"}
	}
	err: tape.Error
	switch s in spec {
	case json.Spec:    err = json.unmarshal(eff, target, s, read, opts, allocator)
	case toml.Spec:    err = toml.unmarshal(eff, target, s, read, opts, allocator)
	case xml.Spec:     err = xml.unmarshal(eff, target, s, read, opts, allocator)
	case dsv.Spec:     err = dsv.unmarshal(eff, target, s, read, opts, allocator)
	case cbor.Spec:    err = cbor.unmarshal(eff, target, s, read, opts, allocator)
	case yaml.Spec:    err = yaml.unmarshal(eff, target, s, read, opts, allocator)
	case html.Spec:    err = html.unmarshal(eff, target, s, read, opts, allocator)
	case msgpack.Spec: err = msgpack.unmarshal(eff, target, s, read, opts, allocator)
	case arrow.Spec:   err = arrow.unmarshal(eff, target, s, read, opts, allocator)
	case parquet.Spec: err = parquet.unmarshal(eff, target, s, read, opts, allocator)
	case sheet.Spec:   err = sheet.unmarshal(eff, target, s, read, opts, allocator)
	case dotenv.Spec:  err = dotenv.unmarshal(eff, target, s, read, opts, allocator)
	case ini.Spec:     err = ini.unmarshal(eff, target, s, read, opts, allocator)
	case hcl.Spec:        err = hcl.unmarshal(eff, target, s, read, opts, allocator)
	case properties.Spec: err = properties.unmarshal(eff, target, s, read, opts, allocator)
	case lua.Spec:        err = lua.unmarshal(eff, target, s, read, opts, allocator)
	case bstury.Spec:  err = bstury_unmarshal(eff, target, s, read, opts, allocator)
	case nil:          err = tape.Bad_Option{"spec"}
	}
	if err != nil && owned && read.path != nil && len(eff) > 0 {
		eff_lo := uintptr(raw_data(eff))
		eff_hi := eff_lo + uintptr(len(eff))
		for &step in read.path^ {
			if nm, is_name := step.(tape.Name); is_name && len(nm) > 0 {
				p := uintptr(raw_data(string(nm)))
				if p >= eff_lo && p < eff_hi {
					step = tape.Name("")
				}
			}
		}
	}
	return err
}

@(private = "file", require_results)
marshal_any :: proc(
	want_sink: bool,
	sink: io.Writer,
	value: ^$T,
	to: Spec,
	opts: ops_write.Options,
	plan: ^ops_typed.Plan,
	allocator: runtime.Allocator,
) -> (text: []u8, err: ops_write.Error) {
	m_std :: #force_inline proc(want_sink: bool, sink: io.Writer, value: ^$V, spec: $S, opts: ops_write.Options, plan: ^ops_typed.Plan, allocator: runtime.Allocator, m_fn: proc(^V, S, ops_write.Options, ^ops_typed.Plan, runtime.Allocator) -> ([]u8, ops_write.Error), mt_fn: proc(io.Writer, ^V, S, ops_write.Options, ^ops_typed.Plan, runtime.Allocator) -> ops_write.Error) -> ([]u8, ops_write.Error) {
		if want_sink { return nil, mt_fn(sink, value, spec, opts, plan, allocator) }
		return m_fn(value, spec, opts, plan, allocator)
	}
	switch s in to {
	case json.Spec:
		jo := normalize_json_write_opts(opts)
		if want_sink { return nil, json.marshal_to(sink, value, jo, plan, allocator) }
		return json.marshal(value, jo, plan, allocator)
	case toml.Spec:    return m_std(want_sink, sink, value, s, opts, plan, allocator, toml.marshal, toml.marshal_to)
	case xml.Spec:     return m_std(want_sink, sink, value, s, opts, plan, allocator, xml.marshal, xml.marshal_to)
	case dsv.Spec:     return m_std(want_sink, sink, value, s, opts, plan, allocator, dsv.marshal, dsv.marshal_to)
	case cbor.Spec:    return m_std(want_sink, sink, value, s, opts, plan, allocator, cbor.marshal, cbor.marshal_to)
	case yaml.Spec:    return m_std(want_sink, sink, value, s, opts, plan, allocator, yaml.marshal, yaml.marshal_to)
	case html.Spec:    return m_std(want_sink, sink, value, s, opts, plan, allocator, html.marshal, html.marshal_to)
	case msgpack.Spec: return m_std(want_sink, sink, value, s, opts, plan, allocator, msgpack.marshal, msgpack.marshal_to)
	case arrow.Spec:
		if want_sink { return nil, arrow.marshal_to(sink, value, s, opts, arrow.DEFAULT_ENCODE_OPTIONS, plan, allocator) }
		return arrow.marshal(value, s, opts, arrow.DEFAULT_ENCODE_OPTIONS, plan, allocator)
	case parquet.Spec:
		if want_sink { return nil, parquet.marshal_to(sink, value, s, opts, parquet.DEFAULT_ENCODE_OPTIONS, plan, allocator) }
		return parquet.marshal(value, s, opts, parquet.DEFAULT_ENCODE_OPTIONS, plan, allocator)
	case sheet.Spec:   return m_std(want_sink, sink, value, s, opts, plan, allocator, sheet.marshal, sheet.marshal_to)
	case dotenv.Spec:  return m_std(want_sink, sink, value, s, opts, plan, allocator, dotenv.marshal, dotenv.marshal_to)
	case ini.Spec:     return m_std(want_sink, sink, value, s, opts, plan, allocator, ini.marshal, ini.marshal_to)
	case hcl.Spec:        return m_std(want_sink, sink, value, s, opts, plan, allocator, hcl.marshal, hcl.marshal_to)
	case properties.Spec: return m_std(want_sink, sink, value, s, opts, plan, allocator, properties.marshal, properties.marshal_to)
	case lua.Spec:        return m_std(want_sink, sink, value, s, opts, plan, allocator, lua.marshal, lua.marshal_to)
	case bstury.Spec:  return m_std(want_sink, sink, value, s, opts, plan, allocator, bstury_marshal, bstury_marshal_to)
	case nil:
	}
	return nil, tape.Bad_Option{"to"}
}

@(require_results)
marshal :: proc(value: ^$T, to: Spec, opts := ops_write.Options{}, plan: ^ops_typed.Plan = nil, allocator := context.allocator) -> ([]u8, ops_write.Error) {
	return marshal_any(false, {}, value, to, opts, plan, allocator)
}

@(require_results)
marshal_to :: proc(sink: io.Writer, value: ^$T, to: Spec, opts := ops_write.Options{}, plan: ^ops_typed.Plan = nil, allocator := context.allocator) -> ops_write.Error {
	_, err := marshal_any(true, sink, value, to, opts, plan, allocator)
	return err
}

@(private = "file")
parquet_preserved_encode :: proc(
	src: []u8,
	from, to: Spec,
	read: tape.Options,
	opts: ops_write.Options,
	allocator: runtime.Allocator,
) -> (
	pq_to: parquet.Spec,
	enc: parquet.Encode_Options,
	ok: bool,
) {
	if _, pq_from := from.(parquet.Spec); !pq_from {
		return {}, {}, false
	}
	pq_to, ok = to.(parquet.Spec)
	if !ok {
		return {}, {}, false
	}
	elems, kvs, serr := parquet.extract_schema_and_metadata(src, allocator, read.budget)
	if serr != nil {
		return {}, {}, false
	}
	enc = parquet.DEFAULT_ENCODE_OPTIONS
	enc.runner = read.runner
	enc.key_value_metadata = kvs
	writable, werr := parquet.schema_writable(elems, allocator)
	if werr != nil {
		parquet.destroy_schema_elements(elems, allocator)
		return {}, {}, false
	}
	if opts.sort_keys || !writable {
		parquet.destroy_schema_elements(elems, allocator)
		return pq_to, enc, true
	}
	enc.schema = elems
	return pq_to, enc, true
}

@(private = "file")
format_any :: proc(to_sink: bool, sink: io.Writer, src: []u8, from, to: Spec, read: tape.Options, opts: ops_write.Options, allocator: runtime.Allocator, decompress := false) -> (text: []u8, dropped: tape.Facts, err: Format_Error) {
	if from == nil { return nil, {}, tape.Error(tape.Bad_Option{"from"}) }
	if to == nil { return nil, {}, ops_write.Error(tape.Bad_Option{"to"}) }
	eff := src
	owned := false
	if decompress {
		derr: tape.Error
		eff, owned, derr = maybe_decompress_opt(src, from, read, true, allocator)
		if derr != nil { return nil, {}, derr }
	}
	defer if owned { delete(eff, allocator) }
	doc, rerr := build(eff, from, read, allocator)
	if rerr != nil { return nil, {}, rerr }
	defer tape.destroy(&doc)
	if pq_to, enc, ok := parquet_preserved_encode(eff, from, to, read, opts, allocator); ok {
		defer {
			parquet.destroy_schema_elements(enc.schema, allocator)
			parquet.destroy_key_value_metadata(enc.key_value_metadata, allocator)
		}
		if to_sink {
			wdropped, werr := parquet.write_to(sink, &doc, pq_to, opts, enc, allocator)
			if werr != nil { return nil, {}, werr }
			return nil, wdropped, nil
		}
		wtext, wdropped, werr := parquet.write(&doc, pq_to, opts, enc, allocator)
		if werr != nil { return nil, {}, werr }
		return wtext, wdropped, nil
	}
	wtext, wdropped, werr := write_any(to_sink, sink, &doc, to, opts, allocator, read.runner, nil)
	if werr != nil { return nil, {}, werr }
	return wtext, wdropped, nil
}

@(require_results)
format :: proc(src: []u8, from, to: Spec, read := tape.Options{}, opts := ops_write.Options{}, allocator := context.allocator, decompress := false) -> (text: []u8, dropped: tape.Facts, err: Format_Error) {
	return format_any(false, {}, src, from, to, read, opts, allocator, decompress)
}

@(require_results)
format_to :: proc(sink: io.Writer, src: []u8, from, to: Spec, read := tape.Options{}, opts := ops_write.Options{}, allocator := context.allocator, decompress := false) -> (dropped: tape.Facts, err: Format_Error) {
	_, dropped, err = format_any(true, sink, src, from, to, read, opts, allocator, decompress)
	return
}

@(require_results)
check_schema :: proc(src: []u8, spec: Spec, plan: ^schema_check.Plan, opts := schema_check.Options{}, sink: ^schema_check.Sink = nil, allocator := context.allocator, decompress := false) -> schema_check.Result {
	if spec == nil {
		return {valid = false, err = {kind = .Bad_Option, keyword = "spec"}}
	}
	if opts.format != nil {
		ok_fmt := false
		switch _ in opts.format {
		case tape.Dsv_Options:   _, ok_fmt = spec.(dsv.Spec)
		case tape.Yaml_Options:  _, ok_fmt = spec.(yaml.Spec)
		case tape.Xml_Options:
			_, is_xml := spec.(xml.Spec)
			_, is_html := spec.(html.Spec)
			ok_fmt = is_xml || is_html
		case tape.Sheet_Options: _, ok_fmt = spec.(sheet.Spec)
		}
		if !ok_fmt {
			return {valid = false, err = {kind = .Bad_Option, keyword = "format"}}
		}
	}
	eff := src
	owned := false
	if decompress {
		derr: Decompress_Error
		eff, _, owned, derr = maybe_decompress(src, spec, decompress_opts_for_budget(opts.budget), allocator)
		if derr != .None {
			switch derr {
			case .None:
			case .Limit_Exceeded: return {valid = false, err = {kind = .Exceeded, at = tape.NO_BYTE, expected = "memory"}}
			case .Out_Of_Memory:  return {valid = false, err = {kind = .No_Memory}}
			case .Unsupported:    return {valid = false, err = {kind = .Bad_Option, keyword = "compression"}}
			case .Invalid:        return {valid = false, err = {kind = .Walk, walk_err = tape.Fault{at = 0, kind = .Bad_Char}}}
			}
		}
	}
	defer if owned { delete(eff, allocator) }
	switch s in spec {
	case json.Spec:    return json.check(eff, plan, s, opts, sink, allocator)
	case toml.Spec:    return toml.check(eff, plan, s, opts, sink, allocator)
	case xml.Spec:     return xml.check(eff, plan, s, opts, sink, allocator)
	case dsv.Spec:     return dsv.check(eff, plan, s, opts, sink, allocator)
	case cbor.Spec:    return cbor.check(eff, plan, s, opts, sink, allocator)
	case yaml.Spec:    return yaml.check(eff, plan, s, opts, sink, allocator)
	case html.Spec:    return html.check(eff, plan, s, opts, sink, allocator)
	case msgpack.Spec: return msgpack.check(eff, plan, s, opts, sink, allocator)
	case arrow.Spec:   return arrow.check(eff, plan, s, opts, sink, allocator)
	case parquet.Spec: return parquet.check(eff, plan, s, opts, sink, allocator)
	case sheet.Spec:   return sheet.check(eff, plan, s, opts, sink, allocator)
	case dotenv.Spec:  return dotenv.check(eff, plan, s, opts, sink, allocator)
	case ini.Spec:     return ini.check(eff, plan, s, opts, sink, allocator)
	case hcl.Spec:        return hcl.check(eff, plan, s, opts, sink, allocator)
	case properties.Spec: return properties.check(eff, plan, s, opts, sink, allocator)
	case lua.Spec:        return lua.check(eff, plan, s, opts, sink, allocator)
	case bstury.Spec:  return bstury_check(eff, plan, s, opts, sink, allocator)
	case nil:
	}
	return {valid = false, err = {kind = .Bad_Option, keyword = "spec"}}
}

check_document :: schema_check.check_document
check_document_node :: schema_check.check_document_node

@(require_results)
schema_root_is_array :: proc "contextless" (d: ^Schema_Description) -> bool {
	if d == nil || d.root == rules.NONE || int(d.root) >= len(d.nodes) {
		return false
	}
	ri := rules.ref_end(d, d.root)
	return ri != rules.NONE && int(ri) < len(d.nodes) && (.Array in d.nodes[ri].kinds)
}

diff_documents :: diff.diff_documents

@(require_results)
diff_bytes :: proc(
	src_a: []u8,
	spec_a: Spec,
	src_b: []u8,
	spec_b: Spec,
	read_a := tape.Options{},
	read_b := tape.Options{},
	opts := diff.Options{},
	allocator := context.allocator,
	decompress := false,
) -> (res: diff.Result, err: Diff_Error) {
	doc_a, err_a := build(src_a, spec_a, read_a, allocator, decompress)
	if err_a != nil { return {}, err_a }
	defer tape.destroy(&doc_a)
	doc_b, err_b := build(src_b, spec_b, read_b, allocator, decompress)
	if err_b != nil { return {}, err_b }
	defer tape.destroy(&doc_b)
	dres, derr := diff.diff_documents(&doc_a, &doc_b, opts, allocator)
	if derr != nil { return {}, derr }
	return dres, nil
}

@(private = "file")
resolve_edit_target :: proc "contextless" (ov: ^edit.Overlay, target: Spec, opts: edit.Options) -> (resolved: Spec, eff_opts: edit.Options, ok: bool) {
	eff_opts = opts
	if target != nil {
		tgt_fmt := format_of(target)
		if tgt_fmt == nil || (eff_opts.target != nil && eff_opts.target != tgt_fmt) {
			return nil, eff_opts, false
		}
		eff_opts.target = tgt_fmt
		return target, eff_opts, true
	}
	if opts.target != nil {
		s, found := spec_of(opts.target)
		return s, eff_opts, found
	}
	if ov != nil && ov.base != nil && ov.base.format != nil {
		if s, found := spec_of(ov.base.format); found {
			eff_opts.target = ov.base.format
			return s, eff_opts, true
		}
	}
	return nil, eff_opts, false
}

@(private = "file")
same_edit_family :: proc "contextless" (base, target: Spec) -> bool {
	eb, ok_b := entry_of_spec(base)
	et, ok_t := entry_of_spec(target)
	if !ok_b || !ok_t || eb.family != et.family {
		return false
	}
	if eb.family == .Sheet || eb.family == .Dsv || eb.family == .Html {
		return eb.id == et.id
	}
	return true
}

@(private)
overlay_has_raw :: proc "contextless" (ov: ^edit.Overlay) -> bool {
	it := handle_map.dynamic_iterator_make(&ov.nodes)
	for n, _ in handle_map.dynamic_iterate(&it) {
		if n.state == .Replaced && n.val.kind == .Raw {
			return true
		}
	}
	return false
}

@(private = "file")
overlay_has_formula_override :: proc "contextless" (ov: ^edit.Overlay) -> bool {
	if ov == nil || !ov.dirty || !ov.has_structural {
		return false
	}
	it := handle_map.dynamic_iterator_make(&ov.nodes)
	for n, _ in handle_map.dynamic_iterate(&it) {
		for f in n.facts {
			if f.kind == .Formula {
				return true
			}
		}
	}
	return false
}

@(private = "file")
commit_std :: #force_inline proc(
	want_doc: bool, ov: ^edit.Overlay, spec: $S, opts: edit.Options, allocator: runtime.Allocator,
	$c_fn: proc(^edit.Overlay, $P, edit.Options, runtime.Allocator) -> (edit.Commit_Result, edit.Error),
	$cd_fn: proc(^edit.Overlay, P, edit.Options, runtime.Allocator) -> (tape.Document, edit.Commit_Result, edit.Error),
) -> (tape.Document, edit.Commit_Result, edit.Error) {
	if want_doc {
		return cd_fn(ov, spec, opts, allocator)
	}
	r, e := c_fn(ov, spec, opts, allocator)
	return {}, r, e
}

@(private = "file")
commit_same_family_any :: proc(want_doc: bool, ov: ^edit.Overlay, resolved: Spec, eff_opts: edit.Options, allocator: runtime.Allocator) -> (doc: tape.Document, res: edit.Commit_Result, err: edit.Error) {
	if eff_opts.format != nil {
		_, is_yaml := resolved.(yaml.Spec)
		_, is_yaml_opts := eff_opts.format.(tape.Yaml_Options)
		if !is_yaml || !is_yaml_opts {
			return {}, {}, tape.Bad_Option{"format"}
		}
	}
	if resolved != nil && overlay_has_formula_override(ov) {
		if re, rok := entry_of_spec(resolved); !rok || re.format == nil || .Formula not_in re.format.facts {
			return {}, {}, edit.refuse(.Fact_No_Place, "target format does not support formula facts")
		}
	}
	switch s in resolved {
	case json.Spec:    return commit_std(want_doc, ov, s, eff_opts, allocator, json.commit, json.commit_document)
	case toml.Spec:    return commit_std(want_doc, ov, s, eff_opts, allocator, toml.commit, toml.commit_document)
	case xml.Spec:     return commit_std(want_doc, ov, s, eff_opts, allocator, xml.commit, xml.commit_document)
	case dsv.Spec:     return commit_std(want_doc, ov, s, eff_opts, allocator, dsv.commit, dsv.commit_document)
	case cbor.Spec:    return commit_std(want_doc, ov, s, eff_opts, allocator, cbor.commit, cbor.commit_document)
	case yaml.Spec:    return commit_std(want_doc, ov, s, eff_opts, allocator, yaml.commit, yaml.commit_document)
	case html.Spec:    return commit_std(want_doc, ov, s, eff_opts, allocator, html.commit, html.commit_document)
	case msgpack.Spec: return commit_std(want_doc, ov, s, eff_opts, allocator, msgpack.commit, msgpack.commit_document)
	case arrow.Spec:
		if s > max(arrow.Spec) { return {}, {}, tape.Bad_Option{"spec"} }
		return {}, {}, edit.refuse(.Unsupported, "Arrow IPC is a rewrite-only columnar format; lossless edit is unsupported")
	case parquet.Spec:
		if s > max(parquet.Spec) { return {}, {}, tape.Bad_Option{"spec"} }
		return {}, {}, edit.refuse(.Unsupported, "Apache Parquet is a rewrite-only columnar format; lossless edit is unsupported")
	case sheet.Spec:   return commit_std(want_doc, ov, s, eff_opts, allocator, sheet.commit, sheet.commit_document)
	case dotenv.Spec:  return commit_std(want_doc, ov, s, eff_opts, allocator, dotenv.commit, dotenv.commit_document)
	case ini.Spec:     return commit_std(want_doc, ov, s, eff_opts, allocator, ini.commit, ini.commit_document)
	case hcl.Spec:        return commit_std(want_doc, ov, s, eff_opts, allocator, hcl.commit, hcl.commit_document)
	case properties.Spec: return commit_std(want_doc, ov, s, eff_opts, allocator, properties.commit, properties.commit_document)
	case lua.Spec:        return commit_std(want_doc, ov, s, eff_opts, allocator, lua.commit, lua.commit_document)
	case bstury.Spec:  return bstury_commit_any(want_doc, ov, s, eff_opts, allocator)
	case nil:
	}
	return {}, {}, tape.Bad_Option{"target"}
}

@(private = "file")
commit_cross_format :: proc(ov: ^edit.Overlay, base_spec: Spec, has_base: bool, resolved: Spec, eff_opts: edit.Options, allocator: runtime.Allocator) -> (res: edit.Commit_Result, err: edit.Error) {
	src_doc: ^tape.Document
	mat_doc: tape.Document
	base_doc: tape.Document
	base_res: edit.Commit_Result
	has_mat, has_base_doc := false, false
	defer {
		if has_mat { tape.destroy(&mat_doc) }
		if has_base_doc {
			tape.destroy(&base_doc)
			edit.destroy_commit_result(&base_res)
		}
	}

	base_dropped: tape.Facts
	if !ov.dirty {
		src_doc = ov.base
	} else {
		target_fmt := format_of(resolved)
		_, base_is_sheet := base_spec.(sheet.Spec)
		use_mat := !has_base || (!overlay_has_raw(ov) && ((ov.base.format != nil && target_fmt != nil && (ov.present - ov.base.format.facts) & target_fmt.facts != {}) || (!base_is_sheet && overlay_has_formula_override(ov))))
		if use_mat {
			root_h := edit.ensure_root(ov) or_return
			mat_doc = edit.materialize_subtree(ov, root_h, tape.ROOT, {flags = {.Attributes, .Include_Root_Comments, .Include_Root_Foot}}, allocator) or_return
			has_mat = true
			src_doc = &mat_doc
		} else {
			base_opts := edit.Options{budget = eff_opts.budget, target = ov.base.format, reflow = true, edit_anchors = eff_opts.edit_anchors, overwrite_formulas = eff_opts.overwrite_formulas}
			if _, base_is_yaml := base_spec.(yaml.Spec); base_is_yaml {
				if _, is_yopts := eff_opts.format.(tape.Yaml_Options); is_yopts {
					base_opts.format = eff_opts.format
				}
			}
			base_doc, base_res = commit_same_family_any(true, ov, base_spec, base_opts, allocator) or_return
			has_base_doc = true
			base_dropped = base_res.dropped
			src_doc = &base_doc
		}
	}

	wopts := ops_write.Options{indent = eff_opts.indent, tab = eff_opts.tab}
	_, is_dotenv := resolved.(dotenv.Spec)
	_, is_props := resolved.(properties.Spec)
	if is_dotenv || is_props {
		wopts.indent = 0
		wopts.tab = false
	}
	if _, is_yaml := resolved.(yaml.Spec); is_yaml && eff_opts.format != nil {
		if _, is_yopts := eff_opts.format.(tape.Yaml_Options); !is_yopts {
			return {}, tape.Bad_Option{"format"}
		}
		wopts.format = eff_opts.format
	}
	bytes, wdropped, werr := write(src_doc, resolved, wopts, allocator)
	if werr != nil {
		return {}, edit.convert_write_error(werr, ops_write.Refused, "target format cannot spell edited document")
	}
	unshared := base_res.unshared
	base_res.unshared = nil
	return edit.Commit_Result{
		bytes     = bytes,
		dropped   = base_dropped | wdropped,
		unshared  = unshared,
		allocator = allocator,
	}, nil
}

@(private = "file")
bstury_has_sheet_archive :: proc "contextless" (ov: ^edit.Overlay, target: sheet.Spec) -> bool {
	if ov == nil || ov.base == nil || ov.base.ext == nil {
		return false
	}
	sm := &ov.base.ext.sheet
	if len(sm.archive) == 0 || len(sm.meta) == 0 {
		return false
	}
	if ov.base.ext.container_origin_format != 0 {
		return ov.base.ext.container_origin_format == tape.FORMAT_ID_SHEET + tape.Format_Id(target)
	}
	view, ok := tape.sheet_map_view(sm)
	if !ok {
		return false
	}
	if len(view.sheets) > 0 {
		e := view.sheets[0]
		if u64(e.target_lo) + u64(e.target_n) <= u64(len(view.bytes)) {
			tgt := string(view.bytes[e.target_lo : e.target_lo + e.target_n])
			return (tgt == "content.xml") == (target == .Ods)
		}
	}
	return true
}

@(require_results)
edit_commit :: proc(ov: ^edit.Overlay, target: Spec = nil, opts := edit.Options{}, allocator := context.allocator) -> (res: edit.Commit_Result, err: edit.Error) {
	_, res, err = edit_commit_any(false, ov, target, opts, allocator)
	return
}

// Same as `edit_commit`, also returning the re-built `tape.Document` (for same-family and
// `.bstury`-backed sheet archive commits, avoiding redundant re-parsing or re-loading).
@(require_results)
edit_commit_document :: proc(ov: ^edit.Overlay, target: Spec = nil, opts := edit.Options{}, allocator := context.allocator) -> (doc: tape.Document, res: edit.Commit_Result, err: edit.Error) {
	return edit_commit_any(true, ov, target, opts, allocator)
}

@(private = "file")
edit_commit_any :: proc(want_doc: bool, ov: ^edit.Overlay, target: Spec, opts: edit.Options, allocator: runtime.Allocator) -> (doc: tape.Document, res: edit.Commit_Result, err: edit.Error) {
	if ov == nil || ov.base == nil {
		return {}, {}, edit.refuse(.No_Document, "edit_commit requires an initialized overlay")
	}
	resolved, eff_opts, ok := resolve_edit_target(ov, target, opts)
	if !ok {
		return {}, {}, tape.Bad_Option{"target"}
	}
	base_spec, has_base := spec_of(ov.base.format)
	if has_base && same_edit_family(base_spec, resolved) {
		return commit_same_family_any(want_doc, ov, resolved, eff_opts, allocator)
	}
	if _, is_bstury := base_spec.(bstury.Spec); has_base && is_bstury {
		if sspec, is_sheet := resolved.(sheet.Spec); is_sheet && bstury_has_sheet_archive(ov, sspec) {
			return commit_same_family_any(want_doc, ov, resolved, eff_opts, allocator)
		}
	}
	res, err = commit_cross_format(ov, base_spec, has_base, resolved, eff_opts, allocator)
	if err != nil || !want_doc {
		return {}, res, err
	}
	rebuilt, berr := build(res.bytes, resolved, {budget = eff_opts.budget}, allocator)
	if berr != nil {
		edit.destroy_commit_result(&res)
		return {}, {}, edit.refuse(.Invalid_Result, "re-reading committed document failed")
	}
	if eff_opts.own_src {
		if tape.adopt_src(&rebuilt, res.bytes) {
			res.bytes = nil
		} else {
			tape.clear_borrowed_archive(&rebuilt, res.bytes)
		}
	} else {
		tape.clear_borrowed_archive(&rebuilt, res.bytes)
	}
	return rebuilt, res, nil
}

@(require_results)
reconcile_edit :: proc(
	h: ^query.Heap,
	ov: ^edit.Overlay,
	result: query.Value,
	target: Spec = nil,
	opts := edit.Options{},
	allocator := context.allocator,
) -> (res: edit.Commit_Result, err: edit.Error) {
	query.reconcile_overlay(h, ov, result) or_return
	return edit_commit(ov, target, opts, allocator)
}

// Materializes `.Attribute` facts on XML/HTML elements into regular `"@attr": "val"` object members
// (and `"#text"` for scalar elements carrying attributes), stripping `.Attribute` from `doc.facts`/`doc.present`.
materialize_attrs :: ops_write.materialize_attrs
