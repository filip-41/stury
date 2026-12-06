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
import ddl_pkg "stury:lib/schema/ddl"
import model_pkg "stury:lib/schema/model"
import xsd_pkg "stury:lib/schema/xsd"

// Universal facade over all registered formats, backed by `stury:engine`, `stury:lib/core/tape`,
// `stury:lib/ops/{write,edit,diff,css,typed}`, `stury:lib/schema/{check,ddl,model,schema,xsd}`, `stury:jq`, `stury:jsonpath`, and `stury:sql`.
//
// Design invariants:
// - One concrete, non-generic `Document` across every format (JSON, TOML, XML, DSV, CBOR, YAML, HTML, MessagePack, Arrow, Parquet, Sheet).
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

@(private = "file")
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
maybe_decompress_opt :: proc(src: []u8, spec: Spec, opts: tape.Options, allocator: runtime.Allocator) -> (out: []u8, owned: bool, err: tape.Error) {
	if opts.pieces != nil {
		return src, false, nil
	}
	if spec == nil {
		return nil, false, tape.Bad_Option{"spec"}
	}
	dec, _, is_owned, derr := engine.maybe_decompress(src, spec, {max_output = opts.budget.memory}, allocator)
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
	eff, owned, derr := maybe_decompress_opt(src, spec, opts, allocator)
	if derr != nil { return derr }
	defer if owned { delete(eff, allocator) }
	return engine.validate(eff, spec, opts, allocator)
}

@(require_results)
build :: proc(src: []u8, spec: Spec, opts := tape.Options{}, allocator := context.allocator) -> (doc: Document, err: Error) {
	eff, owned, derr := maybe_decompress_opt(src, spec, opts, allocator)
	if derr != nil { return {}, derr }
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
	eff, owned, derr := maybe_decompress_opt(src, spec, opts, allocator)
	if derr != nil { return {}, derr }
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
	eff, owned, derr := maybe_decompress_opt(src, spec, opts, allocator)
	if derr != nil { return derr }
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
	eff_a, owned_a, derr_a := maybe_decompress_opt(src_a, spec_a, read_a, allocator)
	if derr_a != nil { return {}, derr_a }
	defer if owned_a { delete(eff_a, allocator) }
	eff_b, owned_b, derr_b := maybe_decompress_opt(src_b, spec_b, read_b, allocator)
	if derr_b != nil { return {}, derr_b }
	defer if owned_b { delete(eff_b, allocator) }
	return engine.diff_bytes(eff_a, spec_a, eff_b, spec_b, read_a, read_b, opts, allocator)
}

commit :: engine.edit_commit
commit_document :: engine.edit_commit_document
reconcile_edit_document :: engine.reconcile_edit_document
namespace :: tape.namespace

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

// Unified resource destructor across documents, diffs, schemas, queries, and models.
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
	if len(out) < count {
		return nil, .Out_Of_Memory
	}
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
	if cerr != nil {
		return "", false, cerr
	}
	return cloned, len(cloned) > 0, nil
}

// Returns the decoded attributes on `node` in `doc` (empty when `doc` holds no attributes or `node` has none).
// Both attribute names (e.g. HTML case-folded or foreign SVG/MathML adjusted names) and values decode via `tape.decode_text`.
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
	if len(out) < count {
		return nil, .Out_Of_Memory
	}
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
