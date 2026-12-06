package stury

import "base:runtime"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import ops_css "stury:lib/ops/css"
import ops_diff "stury:lib/ops/diff"
import ops_edit "stury:lib/ops/edit"
import ops_typed "stury:lib/ops/typed"
import ops_write "stury:lib/ops/write"
import "stury:lib/query"
import schema_check "stury:lib/schema/check"
import ddl_pkg "stury:lib/schema/ddl"
import model_pkg "stury:lib/schema/model"
import "stury:lib/schema/rules"
import schema_pkg "stury:lib/schema/schema"
import xsd_pkg "stury:lib/schema/xsd"

// Universal facade over all registered formats, backed by `stury:engine`, `stury:lib/core/tape`,
// `stury:lib/ops/{write,edit,diff,css,typed}`, `stury:lib/schema/{check,ddl,schema,xsd}`, `stury:jq`, and `stury:jsonpath`.
//
// Design invariants:
// - One concrete, non-generic `Document` across every format (JSON, TOML, XML, DSV, CBOR, YAML, HTML, MessagePack, Arrow, Parquet).
// - Facts belong to the document, not its format: `doc_facts`, `comments`, `attributes`, and `namespace` inspect any document.
// - Per-spec dead-stripping works via direct format packages (e.g. `json.build`, `cbor.unmarshal`), whereas `stury.*`
//   routes dynamically through the `engine` registry across all registered formats.
// - Zero global mutable state, zero `core:os`, zero `core:mem/virtual`, zero `context.temp_allocator`, WASM-clean.

// Core document, overlay, and error types.
Document :: tape.Document
Error :: tape.Error
Write_Error :: ops_write.Error
Overlay :: ops_edit.Overlay
Edit_Error :: ops_edit.Error

@(private)
decompress_tape_err :: proc "contextless" (err: engine.Decompress_Error) -> tape.Error {
	switch err {
	case .None:           return nil
	case .Limit_Exceeded: return tape.Exceeded{at = 0, kind = .Memory}
	case .Out_Of_Memory:  return runtime.Allocator_Error.Out_Of_Memory
	case .Unsupported:    return tape.Bad_Option{"compression"}
	case .Invalid:        return tape.Fault{at = 0, kind = .Bad_Char}
	}
	return tape.Fault{at = 0, kind = .Bad_Char}
}

@(private)
maybe_decompress_input :: proc(src: []u8, spec: Spec, max_output: u64, allocator: runtime.Allocator) -> (out: []u8, owned: bool, err: tape.Error) {
	dec, _, is_owned, derr := engine.maybe_decompress(src, spec, {max_output = max_output}, allocator)
	if derr != .None {
		return nil, false, decompress_tape_err(derr)
	}
	return dec, is_owned, nil
}

@(private = "file")
adopt_decompressed_src :: proc(doc: ^Document, eff: []u8, owned: bool, allocator: runtime.Allocator) {
	if !owned {
		return
	}
	if len(eff) > 0 && .Owns_Src not_in doc.flags && raw_data(doc.src) == raw_data(eff) {
		doc.flags -= {.Borrowed}
		doc.flags += {.Owns_Src}
	} else {
		delete(eff, allocator)
	}
}

// Universal operations dispatched over `Spec` (with transparent gzip/zstd decompression).
@(require_results)
validate :: proc(src: []u8, spec: Spec, opts := tape.Options{}, allocator := context.allocator) -> Error {
	if opts.pieces != nil {
		return engine.validate(src, spec, opts, allocator)
	}
	eff, owned, derr := maybe_decompress_input(src, spec, opts.budget.memory, allocator)
	if derr != nil {
		return derr
	}
	defer if owned { delete(eff, allocator) }
	return engine.validate(eff, spec, opts, allocator)
}

@(require_results)
build :: proc(src: []u8, spec: Spec, opts := tape.Options{}, allocator := context.allocator) -> (doc: Document, err: Error) {
	if opts.pieces != nil {
		return engine.build(src, spec, opts, allocator)
	}
	eff, owned, derr := maybe_decompress_input(src, spec, opts.budget.memory, allocator)
	if derr != nil {
		return {}, derr
	}
	doc, err = engine.build(eff, spec, opts, allocator)
	if err != nil {
		if owned { delete(eff, allocator) }
		return {}, err
	}
	adopt_decompressed_src(&doc, eff, owned, allocator)
	return doc, nil
}

find :: engine.find

@(require_results)
scan :: proc(src: []u8, demand: ^tape.Demand, spec: Spec, read := tape.Read_Options{}, opts := tape.Options{}, allocator := context.allocator) -> (doc: Document, err: Error) {
	if opts.pieces != nil {
		return engine.scan(src, demand, spec, read, opts, allocator)
	}
	eff, owned, derr := maybe_decompress_input(src, spec, opts.budget.memory, allocator)
	if derr != nil {
		return {}, derr
	}
	doc, err = engine.scan(eff, demand, spec, read, opts, allocator)
	if err != nil {
		if owned { delete(eff, allocator) }
		return {}, err
	}
	adopt_decompressed_src(&doc, eff, owned, allocator)
	return doc, nil
}

write :: proc {
	engine.write,
	engine.write_to,
}

@(require_results)
unmarshal :: proc(
	src: []u8,
	target: ^$T,
	spec: Spec,
	read := ops_typed.Unmarshal_Options{},
	opts := tape.Options{},
	allocator := context.allocator,
) -> Error {
	if opts.pieces != nil {
		return engine.unmarshal(src, target, spec, read, opts, allocator)
	}
	eff, owned, derr := maybe_decompress_input(src, spec, opts.budget.memory, allocator)
	if derr != nil {
		return derr
	}
	defer if owned { delete(eff, allocator) }
	if owned && read.borrow_strings {
		return tape.Bad_Option{"borrow_strings"}
	}
	err := engine.unmarshal(eff, target, spec, read, opts, allocator)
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

marshal :: proc {
	engine.marshal,
	engine.marshal_to,
}
write_table :: engine.write_table
write_markdown :: engine.write_markdown
diff :: proc {
	diff_bytes_auto,
	engine.diff_documents,
}

@(private = "file", require_results)
diff_bytes_auto :: proc(
	src_a: []u8,
	spec_a: Spec,
	src_b: []u8,
	spec_b: Spec,
	read_a := tape.Options{},
	read_b := tape.Options{},
	opts := ops_diff.Options{},
	allocator := context.allocator,
) -> (res: ops_diff.Result, err: Diff_Error) {
	doc_a, err_a := build(src_a, spec_a, read_a, allocator)
	if err_a != nil { return {}, err_a }
	defer tape.destroy_document(&doc_a)
	doc_b, err_b := build(src_b, spec_b, read_b, allocator)
	if err_b != nil { return {}, err_b }
	defer tape.destroy_document(&doc_b)
	dres, derr := engine.diff_documents(&doc_a, &doc_b, opts, allocator)
	if derr != nil { return {}, derr }
	return dres, nil
}

commit :: engine.edit_commit
commit_document :: engine.edit_commit_document
reconcile_edit_document :: engine.reconcile_edit_document
namespace :: tape.namespace

// Streaming schema validation accepting `^schema_check.Plan` or compiled `^schema.Compiled`.
check_schema :: proc {
	check_schema_plan,
	check_schema_compiled,
}

// Document schema validation accepting `^schema_check.Plan` or compiled `^schema.Compiled`.
check_document :: proc {
	engine.check_document,
	check_document_compiled,
}

@(private = "file", require_results)
check_schema_plan :: proc(
	src: []u8,
	spec: Spec,
	plan: ^schema_check.Plan,
	opts := schema_check.Options{},
	sink: ^schema_check.Sink = nil,
	allocator := context.allocator,
	dsv_opts := tape.Dsv_Options{},
	yaml_opts := tape.Yaml_Options{},
	xml_opts := tape.Xml_Options{},
	sheet_opts := tape.Sheet_Options{},
) -> schema_check.Result {
	eff, _, owned, derr := engine.maybe_decompress(src, spec, {max_output = opts.budget.memory}, allocator)
	if derr != .None {
		switch derr {
		case .None:
		case .Limit_Exceeded: return {valid = false, err = {kind = .Exceeded, expected = "memory"}}
		case .Out_Of_Memory:  return {valid = false, err = {kind = .No_Memory}}
		case .Unsupported:    return {valid = false, err = {kind = .Bad_Option, keyword = "compression"}}
		case .Invalid:        return {valid = false, err = {kind = .Walk, walk_err = tape.Fault{at = 0, kind = .Bad_Char}}}
		}
	}
	defer if owned { delete(eff, allocator) }
	return engine.check_schema(eff, spec, plan, opts, sink, allocator, dsv_opts, yaml_opts, xml_opts, sheet_opts)
}

@(private = "file", require_results)
check_schema_compiled :: proc(
	src: []u8,
	spec: Spec,
	compiled: ^schema_pkg.Compiled,
	opts := schema_check.Options{},
	sink: ^schema_check.Sink = nil,
	allocator := context.allocator,
	dsv_opts := tape.Dsv_Options{},
	yaml_opts := tape.Yaml_Options{},
	xml_opts := tape.Xml_Options{},
	sheet_opts := tape.Sheet_Options{},
) -> schema_check.Result {
	if compiled == nil {
		return {valid = false, err = {kind = .Bad_Option, keyword = "schema"}}
	}
	return check_schema_plan(src, spec, &compiled.plan, opts, sink, allocator, dsv_opts, yaml_opts, xml_opts, sheet_opts)
}

@(private = "file", require_results)
check_document_compiled :: proc(
	doc: ^Document,
	compiled: ^schema_pkg.Compiled,
	opts := schema_check.Options{},
	sink: ^schema_check.Sink = nil,
	allocator := context.allocator,
) -> schema_check.Result {
	if compiled == nil {
		return {valid = false, err = {kind = .Bad_Option, keyword = "schema"}}
	}
	return engine.check_document(doc, &compiled.plan, opts, sink, allocator)
}

// Overlay mutation helpers (for low-level overlay operations, import `stury:lib/ops/edit` directly).
edit_init :: ops_edit.init
edit_destroy :: ops_edit.destroy
destroy_commit_result :: ops_edit.destroy_commit_result
ensure_root :: ops_edit.ensure_root
rename_member :: ops_edit.rename_member
set_path :: ops_edit.set_path
del_path :: ops_edit.del_path
val_null :: ops_edit.val_null
val_bool :: ops_edit.val_bool
val_int :: ops_edit.val_int
@(require_results)
val_uint :: proc "contextless" (u: u64) -> ops_edit.Edit_Value { return {kind = .Uint, u = u} }
val_float :: ops_edit.val_float
val_string :: ops_edit.val_string
val_raw :: ops_edit.val_raw
val_array :: ops_edit.val_array
val_object :: ops_edit.val_object

// Lifecycle and schema helpers.
destroy :: proc {
	tape.destroy_document,
	tape.destroy_demand,
	tape.destroy_index,
	tape.destroy_line_index,
	tape.destroy_children,
	tape.destroy_records,
	ops_css.destroy_found,
	destroy_attributes_impl,
	destroy_diff,
	ops_diff.destroy_patch,
	destroy_commit_result,
	destroy_check_result,
	filter_check_result_destroy,
	engine.destroy_plan_pin,
	edit_destroy,
	schema_destroy,
	schema_error_destroy,
	ddl_pkg.table_meta_destroy,
	ddl_pkg.error_destroy,
	xsd_pkg.schema_meta_destroy,
	xsd_pkg.error_destroy,
	jq_destroy,
	jq_run_result_destroy,
	jsonpath_destroy,
	engine.destroy_aux_set,
	query.hash_index_destroy,
	model_pkg.migration_plan_destroy,
	model_pkg.schema_compat_destroy,
	model_pkg.validator_registry_destroy,
	model_pkg.schema_validators_destroy,
	model_pkg.registry_destroy,
	model_pkg.error_destroy,
	destroy_model_impl,
}
destroy_diff :: ops_diff.destroy_result
Table_Meta :: ddl_pkg.Table_Meta
Xsd_Meta :: xsd_pkg.Schema_Meta
Xml_Schema_Meta :: Xsd_Meta

// Compiles JSON Schema text, read as JSON unless `opts.reader` names another format.
schema_compile :: proc(src: []u8, opts := schema_pkg.Options{}, allocator := context.allocator) -> (^schema_pkg.Compiled, schema_pkg.Error) {
	o := opts
	if o.reader.reads == nil {
		o.reader = engine.schema_reader(.Json)
	}
	return schema_pkg.compile_text(src, o, allocator)
}

// Allocates a heap `rules.Description` from `desc` (taking ownership on both success and failure)
// and compiles it into a `schema.Compiled` plan.
@(private = "file")
compile_desc_to_compiled :: proc(desc: rules.Description, allocator: runtime.Allocator, budget := tape.Budget{}) -> (c: ^schema_pkg.Compiled, no_mem: bool, ok: bool) {
	d, aerr := new(rules.Description, allocator)
	if aerr != nil {
		tmp := desc
		rules.description_destroy(&tmp)
		return nil, true, false
	}
	d^ = desc
	cerr: schema_pkg.Error
	c, cerr = schema_pkg.compile_description(d, {budget = budget}, allocator)
	if cerr.kind != .None {
		nm := cerr.kind == .No_Memory
		schema_pkg.error_destroy(&cerr)
		rules.description_destroy(d)
		free(d, allocator)
		return nil, nm, false
	}
	c.owns_description = true
	return c, false, true
}

@(private = "file")
schema_compile_ddl_inner :: proc(
	src: []u8,
	opts: ddl_pkg.Compile_Options,
	allocator: runtime.Allocator,
	meta: ^Table_Meta,
) -> (
	^schema_pkg.Compiled,
	ddl_pkg.Error,
) {
	d, derr := ddl_pkg.compile_description(src, opts, allocator, meta)
	if derr.kind != .None { return nil, derr }
	c, nm, ok := compile_desc_to_compiled(d, allocator)
	if !ok {
		if meta != nil { ddl_pkg.table_meta_destroy(meta) }
		return nil, {kind = .No_Memory if nm else .Bad_Check}
	}
	return c, {}
}

schema_compile_ddl :: proc(src: []u8, opts := ddl_pkg.Compile_Options{}, allocator := context.allocator) -> (^schema_pkg.Compiled, ddl_pkg.Error) {
	return schema_compile_ddl_inner(src, opts, allocator, nil)
}

@(require_results)
schema_compile_ddl_with_meta :: proc(
	src: []u8,
	opts := ddl_pkg.Compile_Options{},
	allocator := context.allocator,
) -> (
	compiled: ^schema_pkg.Compiled,
	meta: Table_Meta,
	err: ddl_pkg.Error,
) {
	compiled, err = schema_compile_ddl_inner(src, opts, allocator, &meta)
	return compiled, meta, err
}

// Compiles a pre-built XML `Document` containing an XSD 1.0/1.1 `<xs:schema>` into a reusable `schema.Compiled` plan.
@(private = "file", require_results)
schema_compile_xsd_document :: proc(
	doc: ^Document,
	opts := xsd_pkg.Compile_Options{},
	allocator := context.allocator,
	meta: ^Xsd_Meta = nil,
) -> (
	^schema_pkg.Compiled,
	xsd_pkg.Error,
) {
	d, xerr := xsd_pkg.compile_xsd(doc, opts, allocator, meta)
	if xerr.kind != .None { return nil, xerr }
	c, nm, ok := compile_desc_to_compiled(d, allocator, opts.budget)
	if !ok {
		if meta != nil { xsd_pkg.schema_meta_destroy(meta) }
		return nil, {kind = .No_Memory if nm else .Bad_Check, message = "failed to compile checking plan"}
	}
	return c, {}
}

// Compiles XSD 1.0/1.1 XML bytes into a reusable `schema.Compiled` plan.
@(private = "file", require_results)
schema_compile_xsd_bytes :: proc(
	src: []u8,
	opts := xsd_pkg.Compile_Options{},
	allocator := context.allocator,
	meta: ^Xsd_Meta = nil,
) -> (
	^schema_pkg.Compiled,
	xsd_pkg.Error,
) {
	doc, berr := engine.build(src, engine.spec_of_id(.Xml), {budget = opts.budget, dups = .Group}, allocator)
	if berr != nil {
		#partial switch e in berr {
		case runtime.Allocator_Error:
			return nil, {kind = .No_Memory, message = "out of memory"}
		case tape.Exceeded:
			return nil, {kind = .Budget_Exceeded, message = "XSD XML parse budget exceeded", offset = e.at if e.at != tape.NO_BYTE else 0}
		case tape.Fault:
			off := e.at if e.at != tape.NO_BYTE else 0
			pl := tape.offset_place(src, nil, min(off, u64(len(src))))
			return nil, {kind = .Syntax, offset = off, line = u32(pl.line), col = u32(pl.col), message = "malformed XSD XML document"}
		}
		return nil, {kind = .Syntax, message = "malformed XSD XML document"}
	}
	defer tape.destroy_document(&doc)
	return schema_compile_xsd_document(&doc, opts, allocator, meta)
}

schema_compile_xsd :: proc {
	schema_compile_xsd_bytes,
	schema_compile_xsd_document,
}

// Compiles DTD bytes (external `.dtd` or internal `<!DOCTYPE ... [...]>` subset) into a reusable `schema.Compiled` plan.
@(require_results)
schema_compile_dtd :: proc(
	src: []u8,
	opts := xsd_pkg.Compile_Options{},
	allocator := context.allocator,
	meta: ^Xsd_Meta = nil,
) -> (
	^schema_pkg.Compiled,
	xsd_pkg.Error,
) {
	d, xerr := xsd_pkg.compile_dtd(src, opts, allocator, meta)
	if xerr.kind != .None { return nil, xerr }
	c, nm, ok := compile_desc_to_compiled(d, allocator, opts.budget)
	if !ok {
		if meta != nil { xsd_pkg.schema_meta_destroy(meta) }
		return nil, {kind = .No_Memory if nm else .Bad_Check, message = "failed to compile checking plan"}
	}
	return c, {}
}
schema_destroy :: schema_pkg.destroy
schema_error_destroy :: schema_pkg.error_destroy
destroy_check_result :: schema_check.result_destroy

// A comment fact held by a document, attached to `node`.
// `text` borrows from `doc.src` with opening/closing comment markers and optional single-space padding stripped.
Comment :: struct {
	node: tape.Node_Index,
	kind: tape.Fact_Kind,
	text: string,
}

// A decoded attribute on a markup node. `name` and `value` are owned when `owned_name` / `owned_value` are true; free with `destroy`.
Attribute :: struct {
	name:        string,
	value:       string,
	owned_name:  bool,
	owned_value: bool,
}

// Returns the cached set of fact kinds held by `doc` (or `{}` when `doc == nil`).
// Facts belong to the document, not its format.
doc_facts :: proc "contextless" (doc: ^Document) -> tape.Facts {
	if doc == nil {
		return {}
	}
	return doc.present
}

// Returns every comment fact held by `doc` in source order, whatever its format (empty when `doc` holds none).
// Each `Comment.text` borrows from `doc.src`; the caller frees the returned slice with `delete(out, allocator)`.
@(require_results)
comments :: proc(doc: ^Document, allocator := context.allocator) -> (out: []Comment, err: runtime.Allocator_Error) {
	if doc == nil || doc.present & tape.COMMENTS == {} || len(doc.facts) == 0 {
		return nil, nil
	}
	count := 0
	for f in doc.facts {
		if f.kind == .Comment || f.kind == .Comment_Inline || f.kind == .Comment_Foot {
			count += 1
		}
	}
	if count == 0 {
		return nil, nil
	}
	out = make([]Comment, count, allocator) or_return
	i := 0
	for f in doc.facts {
		if f.kind != .Comment && f.kind != .Comment_Inline && f.kind != .Comment_Foot {
			continue
		}
		body := string(tape.fact_body(doc, f))
		if tape.fact_lead(f.spelling) > 0 && len(body) > 0 && body[0] == ' ' {
			body = body[1:]
		}
		if tape.fact_tail(f.spelling) > 0 && len(body) > 0 && body[len(body) - 1] == ' ' {
			body = body[:len(body) - 1]
		}
		out[i] = {node = f.node, kind = f.kind, text = body}
		i += 1
	}
	return out, nil
}

@(private = "file", require_results)
decode_token_text :: proc(doc: ^Document, tok: tape.Token, allocator: runtime.Allocator) -> (text: string, owned: bool, err: runtime.Allocator_Error) {
	s, buf, st := tape.decode_text(doc, tok, nil, allocator)
	if st == .Out_Of_Memory { return "", false, .Out_Of_Memory }
	if st != .Ok { return "", false, nil }
	if buf == nil { return s if len(s) > 0 else "", false, nil }
	if raw_data(s) == raw_data(buf) && len(s) == len(buf) { return s, true, nil }
	cloned, cerr := strings.clone(s, allocator)
	delete(buf, allocator)
	return cloned if cerr == nil else "", cerr == nil, cerr
}

// Returns the decoded attributes on `node` in `doc` (empty when `doc` holds no attributes or `node` has none).
// Both attribute names (e.g. HTML case-folded or foreign SVG/MathML adjusted names) and values decode via `tape.node_text`.
// Free the returned slice and any owned names/values with `destroy(attrs, allocator)`.
@(require_results)
attributes :: proc(doc: ^Document, node: tape.Node_Index, allocator := context.allocator) -> (out: []Attribute, err: runtime.Allocator_Error) {
	if doc == nil || .Attribute not_in doc.present || node == tape.NO_NODE {
		return nil, nil
	}
	facts := tape.facts_of(doc, node)
	count := 0
	for f in facts {
		if f.kind == .Attribute {
			count += 1
		}
	}
	if count == 0 {
		return nil, nil
	}
	out = make([]Attribute, count, allocator) or_return
	filled := 0
	defer if err != nil {
		for a in out[:filled] {
			if a.owned_name {
				delete(a.name, allocator)
			}
			if a.owned_value {
				delete(a.value, allocator)
			}
		}
		delete(out, allocator)
		out = nil
	}
	for f in facts {
		if f.kind != .Attribute {
			continue
		}
		kt, vt := tape.attribute(doc, f)
		name, owned_name := decode_token_text(doc, kt, allocator) or_return
		val, owned_val, verr := decode_token_text(doc, vt, allocator)
		if verr != nil {
			if owned_name {
				delete(name, allocator)
			}
			return nil, verr
		}
		out[filled] = {name = name, value = val, owned_name = owned_name, owned_value = owned_val}
		filled += 1
	}
	return out, nil
}

@(private = "file")
destroy_attributes_impl :: proc(attrs: []Attribute, allocator := context.allocator) {
	for a in attrs {
		if a.owned_name {
			delete(a.name, allocator)
		}
		if a.owned_value {
			delete(a.value, allocator)
		}
	}
	delete(attrs, allocator)
}

// Selects markup elements matching CSS `selector` below `from` (default `ROOT`) in `doc`.
// Returns `ok = false` cleanly when `doc` is nil, does not support CSS selection (non-markup format),
// is partial, or `selector` fails to compile. Caller frees `hits` with `destroy(&hits)` when `ok` is true.
@(require_results)
css :: proc(
	doc: ^Document,
	selector: string,
	from := tape.ROOT,
	allocator := context.allocator,
) -> (
	hits: ops_css.Found,
	ok: bool,
) {
	if doc == nil || doc.partial != nil {
		return {}, false
	}
	opts, markup_ok := engine.markup_hook(nil, doc)
	if !markup_ok {
		return {}, false
	}
	sel, cerr := ops_css.compile(selector, allocator)
	if cerr != nil {
		return {}, false
	}
	defer ops_css.destroy(&sel)
	found, serr := ops_css.select(doc, from, &sel, opts, allocator)
	if serr != nil {
		return {}, false
	}
	if found.partial {
		ops_css.destroy_found(&found)
		return {}, false
	}
	return found, true
}
