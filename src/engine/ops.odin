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
	diff.Error,
}

// Re-exports of core op types/helpers so thin shells (`cli`, `stury`) do not import `lib/ops/*` or `lib/schema/check` directly.
Write_Options :: ops_write.Options
Write_Error :: ops_write.Error
Write_Refused :: ops_write.Refused
Write_Refusal :: ops_write.Refusal
Write_Record_Framing :: ops_write.Record_Framing
Write_Token_Tape :: ops_write.Token_Tape
Write_Token_Kind :: ops_write.Token_Kind
Dsv_Writer :: dsv.Writer
Render_Options :: render.Options
WRITE_SINK_BYTES :: ops_write.SINK_BYTES

write_table :: render.write_table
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
write_table_to :: render.write_table_to
write_table_docs :: render.write_table_docs
write_markdown :: render.write_markdown
write_markdown_to :: render.write_markdown_to
write_markdown_docs :: render.write_markdown_docs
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
VERSION_DEFINE :: #config(STURY_VERSION, "0.4.5")
STURY_VERSION :: VERSION_DEFINE[1:len(VERSION_DEFINE) - 1] when len(VERSION_DEFINE) >= 2 && (VERSION_DEFINE[0] == '"' || VERSION_DEFINE[0] == '\'') && VERSION_DEFINE[len(VERSION_DEFINE) - 1] == VERSION_DEFINE[0] else VERSION_DEFINE

Diff_Arrays :: diff.Arrays
Diff_Key_Rule :: diff.Key_Rule
Diff_Options :: diff.Options
Diff_Change :: diff.Change
Diff_Op :: diff.Op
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

@(rodata)
PATCH_OP_NAMES := [diff.Patch_Op_Kind]string{
	.Add     = "add",
	.Remove  = "remove",
	.Replace = "replace",
	.Move    = "move",
	.Copy    = "copy",
	.Test    = "test",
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
		if token_tape_take(&tt, .Key, "op") != nil || token_tape_take(&tt, .String, PATCH_OP_NAMES[po.op]) != nil { return nil, 0, nil, false }
		if has_from {
			if token_tape_take(&tt, .Key, "from") != nil || token_tape_take(&tt, .String, po.from) != nil { return nil, 0, nil, false }
		}
		if token_tape_take(&tt, .Key, "path") != nil || token_tape_take(&tt, .String, po.path) != nil { return nil, 0, nil, false }
		if po.op == .Add || po.op == .Replace || po.op == .Test {
			if token_tape_take(&tt, .Key, "value") != nil { return nil, 0, nil, false }
			if po.doc != nil && len(po.nodes) > 0 {
				if token_tape_take(&tt, .Array, "") != nil { return nil, 0, nil, false }
				for n in po.nodes {
					if tokens_of(po.doc, n, &tt, token_tape_take, alloc) != nil { return nil, 0, nil, false }
				}
				if token_tape_take(&tt, .Close, "") != nil { return nil, 0, nil, false }
			} else if po.doc != nil && po.node != tape.NO_NODE {
				if tokens_of(po.doc, po.node, &tt, token_tape_take, alloc) != nil { return nil, 0, nil, false }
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
edit_init :: edit.init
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
Xinclude_Error_Kind           :: xml.Xinclude_Error_Kind
Xinclude_Error                :: xml.Xinclude_Error
Xinclude_Load_Proc            :: xml.Xinclude_Load_Proc
Xinclude_Transcode_Proc       :: xml.Xinclude_Transcode_Proc
Xinclude_Xpointer_Proc        :: xml.Xinclude_Xpointer_Proc
Xinclude_Options              :: xml.Xinclude_Options
expand_xinclude               :: xml.expand_xinclude
DEFAULT_XINCLUDE_MAX_DEPTH    :: xml.DEFAULT_XINCLUDE_MAX_DEPTH
DEFAULT_XINCLUDE_MAX_INCLUDES :: xml.DEFAULT_XINCLUDE_MAX_INCLUDES
DEFAULT_XINCLUDE_MAX_BYTES    :: xml.DEFAULT_XINCLUDE_MAX_BYTES
append_quoted_escaped         :: edit.append_quoted_escaped

// Strict JSON parser hook for `jq.Hooks.parse_json` and `query.Embed_Host.parse_json`.
parse_json_hook :: proc(_: rawptr, src: []u8, budget: tape.Budget, allocator: runtime.Allocator) -> (tape.Document, tape.Error) {
	return build(src, spec_of_id(.Json), {budget = budget}, allocator)
}

// The reader of schema text, and of the vendored meta-schemas, in format `id`, for `schema.Options.reader`.
schema_reader :: proc "contextless" (id: Format_Id) -> schema.Schema_Reader {
	f, r := handles_of_id(id)
	return {format = f, reads = r}
}

@(require_results)
validate :: proc(src: []u8, spec: Spec, opts := tape.Options{}, allocator := context.allocator) -> tape.Error {
	f, r := handles_of_spec(spec)
	return r.validate(f, src, opts, allocator) if f != nil && r != nil else tape.Bad_Option{"spec"}
}

@(require_results)
validate_jcs :: proc(src: []u8, opts := tape.Options{}, allocator := context.allocator) -> tape.Error {
	return json.validate_jcs(src, opts, allocator)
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
build :: proc(src: []u8, spec: Spec, opts := tape.Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	f, r := handles_of_spec(spec)
	if f == nil || r == nil {
		return {}, tape.Bad_Option{"spec"}
	}
	return r.build(f, src, opts, allocator)
}

@(require_results)
find :: proc(src: []u8, path: []tape.Step, spec: Spec, read := tape.Read_Options{}, opts := tape.Options{}, allocator := context.allocator) -> (tape.Span_Answer, tape.Error) {
	f, r := handles_of_spec(spec)
	if f == nil || r == nil {
		return {}, tape.Bad_Option{"spec"}
	}
	return r.find(f, src, path, read, opts, allocator)
}

@(require_results)
scan :: proc(src: []u8, demand: ^tape.Demand, spec: Spec, read := tape.Read_Options{}, opts := tape.Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	f, r := handles_of_spec(spec)
	if f == nil || r == nil {
		return {}, tape.Bad_Option{"spec"}
	}
	return r.scan(f, src, demand, read, opts, allocator)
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
	case hcl.Spec:     return write_std(to_sink, sink, doc, target, opts, allocator, hcl.write, hcl.write_to)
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
// `Stream_Preschema`), then later chunks append RowGroups/RecordBatches
// straight to the sink.
Stream_Writer :: struct {
	spec:   Spec,
	pq:     parquet.Stream_Writer,
	ar:     arrow.Stream_Writer,
	active: bool,
}

// Whole-input schema prescan for the streaming columnar writer, behind the
// facade so callers never import the format packages directly.
Stream_Prescan :: struct {
	spec: Spec,
	pq:   parquet.Schema_Accum,
	ar:   arrow.Schema_Accum,
}

// Finished prescan schema. On `stream_writer_begin_preschema` returning
// `ok == true`, ownership transfers to `sw` (zeroing `sc^`); on `ok == false`
// or error, `sc` stays owned by the caller so `defer preschema_destroy(&sc)`
// is always safe.
Stream_Preschema :: struct {
	spec: Spec,
	pq:   parquet.Stream_Schema,
	ar:   arrow.Schema,
}

prescan_init :: proc(ps: ^Stream_Prescan, spec: Spec, allocator: runtime.Allocator) -> bool {
	if ps == nil {
		return false
	}
	ps^ = {}
	#partial switch _ in spec {
	case parquet.Spec:
		parquet.schema_accum_init(&ps.pq, allocator)
		ps.spec = spec
		return true
	case arrow.Spec:
		arrow.schema_accum_init(&ps.ar, allocator)
		ps.spec = spec
		return true
	}
	return false
}

prescan_add :: proc(ps: ^Stream_Prescan, doc: ^tape.Document, root: tape.Node_Index) -> bool {
	if ps == nil {
		return false
	}
	#partial switch _ in ps.spec {
	case parquet.Spec: return parquet.schema_accum_add(&ps.pq, doc, root)
	case arrow.Spec:   return arrow.schema_accum_add(&ps.ar, doc, root)
	}
	return false
}

prescan_add_docs :: proc(ps: ^Stream_Prescan, docs: []tape.Document) -> bool {
	if ps == nil {
		return false
	}
	#partial switch _ in ps.spec {
	case parquet.Spec: return parquet.schema_accum_add_docs(&ps.pq, docs)
	case arrow.Spec:   return arrow.schema_accum_add_docs(&ps.ar, docs)
	}
	return false
}

prescan_finish :: proc(ps: ^Stream_Prescan) -> Stream_Preschema {
	if ps == nil {
		return {}
	}
	spec := ps.spec
	ps.spec = nil
	#partial switch _ in spec {
	case parquet.Spec: return {spec = spec, pq = parquet.schema_accum_finish(&ps.pq)}
	case arrow.Spec:   return {spec = spec, ar = arrow.schema_accum_finish(&ps.ar)}
	}
	return {}
}

prescan_destroy :: proc(ps: ^Stream_Prescan) {
	if ps == nil {
		return
	}
	parquet.schema_accum_destroy(&ps.pq)
	arrow.schema_accum_destroy(&ps.ar)
	ps^ = {}
}

preschema_destroy :: proc(sc: ^Stream_Preschema) {
	if sc == nil {
		return
	}
	parquet.destroy_stream_schema(&sc.pq)
	arrow.destroy_schema(&sc.ar)
	sc^ = {}
}

stream_writer_begin_preschema :: proc(
	sw: ^Stream_Writer,
	sc: ^Stream_Preschema,
	sink: io.Writer,
	opts: Write_Options,
	allocator: runtime.Allocator,
) -> (ok: bool, err: Write_Error) {
	if sw == nil || sc == nil {
		return false, nil
	}
	#partial switch target in sc.spec {
	case parquet.Spec:
		enc := parquet.DEFAULT_ENCODE_OPTIONS
		enc.runner = nil
		ok, err = parquet.stream_writer_begin_inferred(&sw.pq, sink, opts, enc, &sc.pq, allocator)
	case arrow.Spec:
		ok, err = arrow.stream_writer_begin_schema(&sw.ar, sink, target, opts, arrow.DEFAULT_ENCODE_OPTIONS, &sc.ar, allocator)
	case:
		return false, nil
	}
	if err != nil || !ok {
		stream_writer_destroy(sw)
		return false, err
	}
	sw.spec = sc.spec
	sw.active = true
	sc^ = {}
	return true, nil
}

stream_writer_write_doc :: proc(sw: ^Stream_Writer, doc: ^tape.Document, root: tape.Node_Index) -> ops_write.Error {
	if !sw.active {
		return tape.Bad_Option{"stream_writer"}
	}
	#partial switch _ in sw.spec {
	case parquet.Spec:
		return parquet.stream_writer_write_doc(&sw.pq, doc, root)
	case arrow.Spec:
		return arrow.stream_writer_write_doc(&sw.ar, doc, root)
	}
	return tape.Bad_Option{"stream_writer"}
}

stream_writer_finish :: proc(sw: ^Stream_Writer) -> ops_write.Error {
	if !sw.active {
		return tape.Bad_Option{"stream_writer"}
	}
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
) -> tape.Error {
	switch s in spec {
	case json.Spec:    return json.unmarshal(src, target, s, read, opts, allocator)
	case toml.Spec:    return toml.unmarshal(src, target, s, read, opts, allocator)
	case xml.Spec:     return xml.unmarshal(src, target, s, read, opts, allocator)
	case dsv.Spec:     return dsv.unmarshal(src, target, s, read, opts, allocator)
	case cbor.Spec:    return cbor.unmarshal(src, target, s, read, opts, allocator)
	case yaml.Spec:    return yaml.unmarshal(src, target, s, read, opts, allocator)
	case html.Spec:    return html.unmarshal(src, target, s, read, opts, allocator)
	case msgpack.Spec: return msgpack.unmarshal(src, target, s, read, opts, allocator)
	case arrow.Spec:   return arrow.unmarshal(src, target, s, read, opts, allocator)
	case parquet.Spec: return parquet.unmarshal(src, target, s, read, opts, allocator)
	case sheet.Spec:   return sheet.unmarshal(src, target, s, read, opts, allocator)
	case dotenv.Spec:  return dotenv.unmarshal(src, target, s, read, opts, allocator)
	case ini.Spec:     return ini.unmarshal(src, target, s, read, opts, allocator)
	case hcl.Spec:     return hcl.unmarshal(src, target, s, read, opts, allocator)
	case nil:
	}
	return tape.Bad_Option{"spec"}
}

@(require_results)
marshal :: proc(
	value: ^$T,
	to: Spec,
	opts := ops_write.Options{},
	plan: ^ops_typed.Plan = nil,
	allocator := context.allocator,
) -> (
	text: []u8,
	err: ops_write.Error,
) {
	switch s in to {
	case json.Spec:    return json.marshal(value, normalize_json_write_opts(opts), plan, allocator)
	case toml.Spec:    return toml.marshal(value, s, opts, plan, allocator)
	case xml.Spec:     return xml.marshal(value, s, opts, plan, allocator)
	case dsv.Spec:     return dsv.marshal(value, s, opts, plan, allocator)
	case cbor.Spec:    return cbor.marshal(value, s, opts, plan, allocator)
	case yaml.Spec:    return yaml.marshal(value, s, opts, plan, allocator)
	case html.Spec:    return html.marshal(value, s, opts, plan, allocator)
	case msgpack.Spec: return msgpack.marshal(value, s, opts, plan, allocator)
	case arrow.Spec:   return arrow.marshal(value, s, opts, plan, allocator, arrow.DEFAULT_ENCODE_OPTIONS)
	case parquet.Spec: return parquet.marshal(value, s, opts, parquet.DEFAULT_ENCODE_OPTIONS, plan, allocator)
	case sheet.Spec:   return sheet.marshal(value, s, opts, plan, allocator)
	case dotenv.Spec:  return dotenv.marshal(value, s, opts, plan, allocator)
	case ini.Spec:     return ini.marshal(value, s, opts, plan, allocator)
	case hcl.Spec:     return hcl.marshal(value, s, opts, plan, allocator)
	case nil:
	}
	return nil, tape.Bad_Option{"to"}
}

@(require_results)
marshal_to :: proc(
	sink: io.Writer,
	value: ^$T,
	to: Spec,
	opts := ops_write.Options{},
	plan: ^ops_typed.Plan = nil,
	allocator := context.allocator,
) -> ops_write.Error {
	switch s in to {
	case json.Spec:    return json.marshal_to(sink, value, normalize_json_write_opts(opts), plan, allocator)
	case toml.Spec:    return toml.marshal_to(sink, value, s, opts, plan, allocator)
	case xml.Spec:     return xml.marshal_to(sink, value, s, opts, plan, allocator)
	case dsv.Spec:     return dsv.marshal_to(sink, value, s, opts, plan, allocator)
	case cbor.Spec:    return cbor.marshal_to(sink, value, s, opts, plan, allocator)
	case yaml.Spec:    return yaml.marshal_to(sink, value, s, opts, plan, allocator)
	case html.Spec:    return html.marshal_to(sink, value, s, opts, plan, allocator)
	case msgpack.Spec: return msgpack.marshal_to(sink, value, s, opts, plan, allocator)
	case arrow.Spec:   return arrow.marshal_to(sink, value, s, opts, plan, allocator, arrow.DEFAULT_ENCODE_OPTIONS)
	case parquet.Spec: return parquet.marshal_to(sink, value, s, opts, parquet.DEFAULT_ENCODE_OPTIONS, plan, allocator)
	case sheet.Spec:   return sheet.marshal_to(sink, value, s, opts, plan, allocator)
	case dotenv.Spec:  return dotenv.marshal_to(sink, value, s, opts, plan, allocator)
	case ini.Spec:     return ini.marshal_to(sink, value, s, opts, plan, allocator)
	case hcl.Spec:     return hcl.marshal_to(sink, value, s, opts, plan, allocator)
	case nil:
	}
	return tape.Bad_Option{"to"}
}

@(private = "file")
parquet_schema_writable :: proc(elems: []parquet.Schema_Element) -> bool {
	if len(elems) <= 1 {
		return false
	}
	for se in elems {
		if se.phys_type == .Int96 {
			return false
		}
	}
	return true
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
	if opts.sort_keys || !parquet_schema_writable(elems) {
		parquet.destroy_schema_elements(elems, allocator)
		return pq_to, enc, true
	}
	enc.schema = elems
	return pq_to, enc, true
}

@(private = "file")
format_any :: proc(to_sink: bool, sink: io.Writer, src: []u8, from, to: Spec, read: tape.Options, opts: ops_write.Options, allocator: runtime.Allocator) -> (text: []u8, dropped: tape.Facts, err: Format_Error) {
	if from == nil { return nil, {}, tape.Error(tape.Bad_Option{"from"}) }
	if to == nil { return nil, {}, ops_write.Error(tape.Bad_Option{"to"}) }
	doc, rerr := build(src, from, read, allocator)
	if rerr != nil { return nil, {}, rerr }
	defer tape.destroy(&doc)
	if pq_to, enc, ok := parquet_preserved_encode(src, from, to, read, opts, allocator); ok {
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
format :: proc(src: []u8, from, to: Spec, read := tape.Options{}, opts := ops_write.Options{}, allocator := context.allocator) -> (text: []u8, dropped: tape.Facts, err: Format_Error) {
	return format_any(false, {}, src, from, to, read, opts, allocator)
}

@(require_results)
format_to :: proc(sink: io.Writer, src: []u8, from, to: Spec, read := tape.Options{}, opts := ops_write.Options{}, allocator := context.allocator) -> (dropped: tape.Facts, err: Format_Error) {
	_, dropped, err = format_any(true, sink, src, from, to, read, opts, allocator)
	return
}

@(require_results)
check_schema :: proc(src: []u8, spec: Spec, plan: ^schema_check.Plan, opts := schema_check.Options{}, sink: ^schema_check.Sink = nil, allocator := context.allocator, dsv_opts := tape.Dsv_Options{}, yaml_opts := tape.Yaml_Options{}, xml_opts := tape.Xml_Options{}, sheet_opts := tape.Sheet_Options{}) -> schema_check.Result {
	_, is_dsv := spec.(dsv.Spec)
	_, is_yaml := spec.(yaml.Spec)
	_, is_xml := spec.(xml.Spec)
	_, is_html := spec.(html.Spec)
	_, is_sheet := spec.(sheet.Spec)
	if (dsv_opts != {} && !is_dsv) || (yaml_opts != {} && !is_yaml) || (xml_opts != {} && !is_xml && !is_html) || (sheet_opts != {} && !is_sheet) {
		return {valid = false, err = {kind = .Bad_Option, keyword = "format"}}
	}
	switch s in spec {
	case json.Spec:    return json.check(src, plan, s, opts, sink, allocator)
	case toml.Spec:    return toml.check(src, plan, s, opts, sink, allocator)
	case xml.Spec:     return xml.check(src, plan, s, opts, sink, allocator, xml_opts)
	case dsv.Spec:     return dsv.check(src, plan, s, opts, sink, allocator, dsv_opts)
	case cbor.Spec:    return cbor.check(src, plan, s, opts, sink, allocator)
	case yaml.Spec:    return yaml.check(src, plan, s, opts, sink, allocator, yaml_opts)
	case html.Spec:    return html.check(src, plan, s, opts, sink, allocator, xml_opts)
	case msgpack.Spec: return msgpack.check(src, plan, s, opts, sink, allocator)
	case arrow.Spec:   return arrow.check(src, plan, s, opts, sink, allocator)
	case parquet.Spec: return parquet.check(src, plan, s, opts, sink, allocator)
	case sheet.Spec:   return sheet.check(src, plan, s, opts, sink, allocator, sheet_opts)
	case dotenv.Spec:  return dotenv.check(src, plan, s, opts, sink, allocator)
	case ini.Spec:     return ini.check(src, plan, s, opts, sink, allocator)
	case hcl.Spec:     return hcl.check(src, plan, s, opts, sink, allocator)
	case nil:
	}
	return {valid = false, err = {kind = .Bad_Option, keyword = "spec"}}
}

@(require_results)
check_document :: proc(doc: ^tape.Document, plan: ^schema_check.Plan, opts := schema_check.Options{}, sink: ^schema_check.Sink = nil, allocator := context.allocator) -> schema_check.Result {
	return schema_check.check_document(doc, plan, opts, sink, allocator)
}

@(require_results)
check_document_node :: proc(doc: ^tape.Document, node: tape.Node_Index, plan: ^schema_check.Plan, opts := schema_check.Options{}, sink: ^schema_check.Sink = nil, allocator := context.allocator) -> schema_check.Result {
	return schema_check.check_document_node(doc, node, plan, opts, sink, allocator)
}

@(require_results)
schema_root_is_array :: proc "contextless" (d: ^Schema_Description) -> bool {
	if d == nil || d.root == rules.NONE || int(d.root) >= len(d.nodes) {
		return false
	}
	ri, _ := rules.ref_end(d, d.root)
	return ri != rules.NONE && int(ri) < len(d.nodes) && (.Array in d.nodes[ri].kinds)
}

@(require_results)
diff_documents :: proc(a, b: ^tape.Document, opts := diff.Options{}, allocator := context.allocator) -> (diff.Result, diff.Error) {
	return diff.diff_documents(a, b, opts, allocator)
}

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
) -> (res: diff.Result, err: Diff_Error) {
	doc_a, err_a := build(src_a, spec_a, read_a, allocator)
	if err_a != nil { return {}, err_a }
	defer tape.destroy(&doc_a)
	doc_b, err_b := build(src_b, spec_b, read_b, allocator)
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

@(private = "file")
overlay_has_raw :: proc "contextless" (ov: ^edit.Overlay) -> bool {
	it := handle_map.dynamic_iterator_make(&ov.nodes)
	for n in edit.dynamic_iter_next(&it) {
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
	for n in edit.dynamic_iter_next(&it) {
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
commit_same_family_any :: proc(want_doc: bool, ov: ^edit.Overlay, resolved: Spec, eff_opts: edit.Options, allocator: runtime.Allocator, yaml_opts: tape.Yaml_Options) -> (doc: tape.Document, res: edit.Commit_Result, err: edit.Error) {
	if _, is_sheet := resolved.(sheet.Spec); !is_sheet && overlay_has_formula_override(ov) {
		return {}, {}, edit.refuse(.Fact_No_Place, "target format does not support formula facts")
	}
	switch s in resolved {
	case json.Spec:    return commit_std(want_doc, ov, s, eff_opts, allocator, json.commit, json.commit_document)
	case toml.Spec:    return commit_std(want_doc, ov, s, eff_opts, allocator, toml.commit, toml.commit_document)
	case xml.Spec:     return commit_std(want_doc, ov, s, eff_opts, allocator, xml.commit, xml.commit_document)
	case dsv.Spec:     return commit_std(want_doc, ov, s, eff_opts, allocator, dsv.commit, dsv.commit_document)
	case cbor.Spec:    return commit_std(want_doc, ov, s, eff_opts, allocator, cbor.commit, cbor.commit_document)
	case yaml.Spec:
		if want_doc { return yaml.commit_document(ov, s, eff_opts, allocator, yaml_opts) }
		r, e := yaml.commit(ov, s, eff_opts, allocator, yaml_opts)
		return {}, r, e
	case html.Spec:    return commit_std(want_doc, ov, s, eff_opts, allocator, html.commit, html.commit_document)
	case msgpack.Spec: return commit_std(want_doc, ov, s, eff_opts, allocator, msgpack.commit, msgpack.commit_document)
	case arrow.Spec:   return commit_std(want_doc, ov, s, eff_opts, allocator, arrow.commit, arrow.commit_document)
	case parquet.Spec: return commit_std(want_doc, ov, s, eff_opts, allocator, parquet.commit, parquet.commit_document)
	case sheet.Spec:   return commit_std(want_doc, ov, s, eff_opts, allocator, sheet.commit, sheet.commit_document)
	case dotenv.Spec:  return commit_std(want_doc, ov, s, eff_opts, allocator, dotenv.commit, dotenv.commit_document)
	case ini.Spec:     return commit_std(want_doc, ov, s, eff_opts, allocator, ini.commit, ini.commit_document)
	case hcl.Spec:     return commit_std(want_doc, ov, s, eff_opts, allocator, hcl.commit, hcl.commit_document)
	case nil:
	}
	return {}, {}, tape.Bad_Option{"target"}
}

@(private = "file")
commit_same_family :: #force_inline proc(ov: ^edit.Overlay, resolved: Spec, eff_opts: edit.Options, allocator: runtime.Allocator, yaml_opts: tape.Yaml_Options) -> (res: edit.Commit_Result, err: edit.Error) {
	_, res, err = commit_same_family_any(false, ov, resolved, eff_opts, allocator, yaml_opts)
	return
}

@(private = "file")
commit_same_family_document :: #force_inline proc(ov: ^edit.Overlay, resolved: Spec, eff_opts: edit.Options, allocator: runtime.Allocator, yaml_opts: tape.Yaml_Options) -> (doc: tape.Document, res: edit.Commit_Result, err: edit.Error) {
	return commit_same_family_any(true, ov, resolved, eff_opts, allocator, yaml_opts)
}

@(private = "file")
commit_cross_format :: proc(ov: ^edit.Overlay, base_spec: Spec, has_base: bool, resolved: Spec, eff_opts: edit.Options, allocator: runtime.Allocator, yaml_opts: tape.Yaml_Options) -> (res: edit.Commit_Result, err: edit.Error) {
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
			base_doc, base_res = commit_same_family_document(ov, base_spec, base_opts, allocator, yaml_opts) or_return
			has_base_doc = true
			base_dropped = base_res.dropped
			src_doc = &base_doc
		}
	}

	wopts := ops_write.Options{indent = eff_opts.indent, tab = eff_opts.tab}
	if _, is_dotenv := resolved.(dotenv.Spec); is_dotenv {
		wopts.indent = 0
		wopts.tab = false
	}
	if _, is_yaml := resolved.(yaml.Spec); is_yaml {
		wopts.format = yaml_opts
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

@(require_results)
edit_commit :: proc(ov: ^edit.Overlay, target: Spec = nil, opts := edit.Options{}, allocator := context.allocator, yaml_opts := tape.Yaml_Options{}) -> (res: edit.Commit_Result, err: edit.Error) {
	if ov == nil || ov.base == nil {
		return {}, edit.refuse(.No_Document, "edit_commit requires an initialized overlay")
	}
	resolved, eff_opts, ok := resolve_edit_target(ov, target, opts)
	if !ok {
		return {}, tape.Bad_Option{"target"}
	}
	base_spec, has_base := spec_of(ov.base.format)
	if has_base && same_edit_family(base_spec, resolved) {
		return commit_same_family(ov, resolved, eff_opts, allocator, yaml_opts)
	}
	return commit_cross_format(ov, base_spec, has_base, resolved, eff_opts, allocator, yaml_opts)
}

@(require_results)
edit_commit_document :: proc(ov: ^edit.Overlay, target: Spec = nil, opts := edit.Options{}, allocator := context.allocator, yaml_opts := tape.Yaml_Options{}) -> (doc: tape.Document, res: edit.Commit_Result, err: edit.Error) {
	if ov == nil || ov.base == nil {
		return {}, {}, edit.refuse(.No_Document, "edit_commit_document requires an initialized overlay")
	}
	resolved, eff_opts, ok := resolve_edit_target(ov, target, opts)
	if !ok {
		return {}, {}, tape.Bad_Option{"target"}
	}
	base_spec, has_base := spec_of(ov.base.format)
	if has_base && same_edit_family(base_spec, resolved) {
		return commit_same_family_document(ov, resolved, eff_opts, allocator, yaml_opts)
	}
	res = commit_cross_format(ov, base_spec, has_base, resolved, eff_opts, allocator, yaml_opts) or_return
	bopts := tape.Options{budget = eff_opts.budget}
	if _, is_yaml := resolved.(yaml.Spec); is_yaml {
		bopts.format = yaml_opts
	}
	d, berr := build(res.bytes, resolved, bopts, allocator)
	if berr != nil {
		edit.destroy_commit_result(&res)
		return {}, {}, edit.convert_tape_error(berr)
	}
	if eff_opts.own_src {
		if tape.adopt_src(&d, res.bytes) {
			res.bytes = nil
		} else {
			tape.clear_borrowed_archive(&d, res.bytes)
			delete(res.bytes, res.allocator)
			res.bytes = nil
		}
	} else {
		tape.clear_borrowed_archive(&d, res.bytes)
	}
	return d, res, nil
}

@(require_results)
reconcile_edit :: proc(
	h: ^query.Heap,
	ov: ^edit.Overlay,
	result: query.Value,
	target: Spec = nil,
	opts := edit.Options{},
	allocator := context.allocator,
	yaml_opts := tape.Yaml_Options{},
) -> (res: edit.Commit_Result, err: edit.Error) {
	query.reconcile_overlay(h, ov, result) or_return
	return edit_commit(ov, target, opts, allocator, yaml_opts)
}

@(require_results)
reconcile_edit_document :: proc(
	h: ^query.Heap,
	ov: ^edit.Overlay,
	result: query.Value,
	target: Spec = nil,
	opts := edit.Options{},
	allocator := context.allocator,
	yaml_opts := tape.Yaml_Options{},
) -> (doc: tape.Document, res: edit.Commit_Result, err: edit.Error) {
	query.reconcile_overlay(h, ov, result) or_return
	return edit_commit_document(ov, target, opts, allocator, yaml_opts)
}

// Materializes `.Attribute` facts on XML/HTML elements into regular `"@attr": "val"` object members
// (and `"#text"` for scalar elements carrying attributes), stripping `.Attribute` from `doc.facts`/`doc.present`.
@(require_results)
materialize_attrs :: proc(doc: ^tape.Document, allocator := context.allocator) -> tape.Error {
	return ops_write.materialize_attrs(doc, allocator)
}
