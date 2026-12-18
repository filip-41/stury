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
import ddl_pkg "stury:lib/schema/ddl"
import xsd_pkg "stury:lib/schema/xsd"

// Universal facade over all registered formats, backed by `stury:engine`, `stury:lib/core/tape`,
// `stury:lib/ops/{write,edit,diff,css,typed}`, `stury:lib/schema/{check,ddl,model,schema,xsd}`, and `stury:lang/{jq,jsonpath,sql,xpath}`.
//
// Design invariants:
// - One concrete, non-generic `Document` across every format (JSON, TOML, XML, DSV, CBOR, YAML, HTML, MessagePack, Arrow, Parquet, Sheet).
// - Facts belong to the document, not its format: `doc_facts`, `comments`, `attributes`, and `namespace` inspect any document.
// - Per-spec dead-stripping works via direct format packages (e.g. `json.build`, `cbor.unmarshal`), whereas `stury.*`
//   routes dynamically through the `engine` registry across all registered formats.

// Core document, overlay, and error types.
Document :: tape.Document
Error :: tape.Error
Write_Error :: ops_write.Error
Overlay :: ops_edit.Overlay
Edit_Error :: ops_edit.Error

// Universal operations dispatched over `Spec` (with transparent gzip/zstd decompression).
@(require_results)
validate :: proc(src: []u8, spec: Spec, opts := tape.Options{}, allocator := context.allocator) -> Error {
	return engine.validate(src, spec, opts, allocator, decompress = true)
}

@(require_results)
build :: proc(src: []u8, spec: Spec, opts := tape.Options{}, allocator := context.allocator) -> (doc: Document, err: Error) {
	return engine.build(src, spec, opts, allocator, decompress = true)
}

@(require_results)
scan :: proc(src: []u8, demand: ^tape.Demand, spec: Spec, read := tape.Read_Options{}, opts := tape.Options{}, allocator := context.allocator) -> (doc: Document, err: Error) {
	return engine.scan(src, demand, spec, read, opts, allocator, decompress = true)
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
	return engine.unmarshal(src, target, spec, read, opts, allocator, decompress = true)
}

marshal :: proc {
	engine.marshal,
	engine.marshal_to,
}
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
	return engine.diff_bytes(src_a, spec_a, src_b, spec_b, read_a, read_b, opts, allocator, decompress = true)
}

commit :: engine.edit_commit
edit_format_error :: ops_edit.format_error
namespace :: tape.namespace

// Unified resource destructor across facade-returned documents, diffs, schemas, and queries.
destroy :: proc {
	tape.destroy_document,
	destroy_attributes_impl,
	ops_css.destroy_found,
	destroy_diff,
	ops_edit.destroy_commit_result,
	destroy_check_result,
	filter_check_result_destroy,
	schema_destroy,
	schema_error_destroy,
	ddl_pkg.error_destroy,
	xsd_pkg.error_destroy,
	jq_destroy,
	query_result_destroy,
	jsonpath_destroy,
	xpath_destroy,
	sql_destroy,
	sq_destroy,
	sq_destroy_check_findings,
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
// Returns `ok = false` when `doc` is nil, does not support CSS selection (non-markup format),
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
