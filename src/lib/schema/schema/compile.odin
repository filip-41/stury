// A schema compiled to a checking plan: `read` of a schema document, then `check.compile`.
package schema

import "base:runtime"
import "core:slice"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"

String_Formats :: rules.String_Formats

format_of :: rules.format_of

format_names :: proc "contextless" () -> []string {
	return rules.FORMAT_NAMES[:]
}

// `format_assert`, `skip_formats`, `base`, `loader`, `reader`, `meta` and `draft` govern the read of the schema. `dups` and `budget`
// govern both the read of the schema, with what a loader gives, and each check against the plan. The read takes
// `.First`, `.Last` and `.Refuse`, `.Default` as the format's own, and `.All` and `.Group` as `.Last`. A schema text
// is built under the budget, and the read of a document bounds its nesting by `depth`, its description nodes by
// `nodes` and its subschemas by `steps`, where 0 sets no bound.
Options :: struct {
	format_assert: bool,
	skip_formats:  String_Formats,
	base:          string,
	loader:        Ref_Loader,
	reader:        Schema_Reader,
	meta:          Schema_Reader, // the reader of the vendored meta-schemas, `reader` when unset
	draft:         Maybe(Draft),
	dups:          tape.Duplicates,
	budget:        tape.Budget,
}

// Owns the plan and the allocations the description and the loaded documents lie in. `allocator` must outlive the
// handle and serve every thread that checks, since the plan builds lazy automata from it. `compile_text` owns a copy
// of its text and `compile_owned_document` takes its document. `compile_document` and `compile_description` borrow
// `doc` and `d`, which must outlive the handle. Never
// copy a `Compiled`: its plan holds a lock.
Compiled :: struct {
	description:      ^rules.Description,
	plan:             check.Plan,
	opts:             check.Options,
	doc:              tape.Document,
	draft:            Draft,
	declared_schema:  bool,
	owns_doc:         bool,
	owns_description: bool, // callers may set true after `compile_description` to transfer ownership of `description`
	res:              Resolver, // internal: keeps the documents a `$ref` loaded
	allocator:        runtime.Allocator,
}

@(private = "file")
compiled_new :: proc(allocator: runtime.Allocator) -> (^Compiled, Error) {
	c, err := new(Compiled, allocator)
	if err != nil || c == nil { return nil, make_error(.No_Memory, "", "out of memory", allocator = allocator) }
	c.allocator = allocator
	return c, {}
}

@(require_results)
compile_document :: proc(doc: ^tape.Document, node := tape.ROOT, opts := Options{}, allocator := context.allocator) -> (^Compiled, Error) {
	c, nerr := compiled_new(allocator)
	if nerr.kind != .None { return nil, nerr }
	if err := compile_into(c, doc, node, opts); err.kind != .None {
		destroy(c)
		return nil, err
	}
	return c, {}
}

// Compiles schema text `src` as `opts.reader` reads it, keeping a copy of `src`.
@(require_results)
compile_text :: proc(src: []u8, opts := Options{}, allocator := context.allocator) -> (^Compiled, Error) {
	if opts.reader.format == nil || opts.reader.reads == nil || opts.reader.reads.build == nil {
		return nil, read_error("schema", "failed to read schema text", tape.Bad_Option{"reader"}, allocator)
	}
	text, cerr := slice.clone(src, allocator)
	if cerr != nil || (len(src) > 0 && len(text) < len(src)) { return nil, make_error(.No_Memory, "", "out of memory", allocator = allocator) }
	doc, terr := read_text(opts.reader, text, allocator, opts)
	if terr != nil {
		delete(text, allocator)
		return nil, read_error("schema", "failed to read schema text", terr, allocator)
	}
	c, oerr := compile_owned_document(doc, tape.ROOT, opts, allocator)
	if c != nil {
		if !tape.adopt_src(&c.doc, text) {
			tape.clear_borrowed_archive(&c.doc, text)
			delete(text, allocator)
		}
		return c, oerr
	}
	delete(text, allocator)
	return nil, oerr
}

// Compiles the schema at `node` of `doc`, taking `doc`: the handle destroys it, also when the compile fails.
@(require_results)
compile_owned_document :: proc(doc: tape.Document, node := tape.ROOT, opts := Options{}, allocator := context.allocator) -> (^Compiled, Error) {
	c, nerr := compiled_new(allocator)
	if nerr.kind != .None {
		owned := doc
		tape.destroy_document(&owned)
		return nil, nerr
	}
	c.doc, c.owns_doc = doc, true
	if err := compile_into(c, &c.doc, node, opts); err.kind != .None {
		destroy(c)
		return nil, err
	}
	return c, {}
}

@(private = "file")
compile_into :: proc(c: ^Compiled, doc: ^tape.Document, node: tape.Node_Index, opts: Options) -> Error {
	c.opts, c.res = check_options(opts), Resolver{opts = opts}
	desc, derr := new(rules.Description, c.allocator)
	if derr != nil || desc == nil { return make_error(.No_Memory, "", "out of memory", allocator = c.allocator) }
	c.description, c.owns_description = desc, true
	d, resolved_draft, declared_schema, rerr := read(doc, node, &c.res, c.allocator)
	if rerr.kind != .None { return rerr }
	c.description^ = d
	c.draft = resolved_draft
	c.declared_schema = declared_schema
	plan, cerr := check.compile(c.description, c.allocator)
	if cerr.kind != .None { return compile_failure(cerr) }
	c.plan = plan
	return {}
}

@(private = "file")
check_options :: proc(opts: Options) -> check.Options {
	return {dups = opts.dups, budget = opts.budget, skip_formats = opts.skip_formats}
}

@(require_results)
compile_description :: proc(d: ^rules.Description, opts := Options{}, allocator := context.allocator) -> (^Compiled, Error) {
	if d == nil { return nil, make_error(.Bad_Option, "description", "nil description", allocator = allocator) }
	c, nerr := compiled_new(allocator)
	if nerr.kind != .None { return nil, nerr }
	c.description, c.opts = d, check_options(opts)
	c.draft = opts.draft.? or_else .D2020_12
	if jext, is_json := d.ext.(rules.Json_Schema_Ext); is_json && jext.schema_uri != "" {
		c.declared_schema = true
		if md, ok := meta_draft_of(jext.schema_uri); ok { c.draft = md }
	}
	asserted: rules.Description
	work := d
	need_assert_copy := opts.format_assert || opts.skip_formats != {}
	if need_assert_copy {
		aok: bool
		asserted, aok = asserting(d, opts.format_assert, allocator, opts.skip_formats)
		if !aok {
			destroy(c)
			return nil, make_error(.No_Memory, "", "out of memory", allocator = allocator)
		}
		work = &asserted
	}
	defer asserting_destroy(&asserted, need_assert_copy)
	plan, cerr := check.compile(work, allocator)
	if cerr.kind != .None {
		destroy(c)
		return nil, compile_failure(cerr)
	}
	c.plan = plan
	return c, {}
}

destroy :: proc(c: ^Compiled) {
	if c == nil { return }
	a := c.allocator
	check.plan_destroy(&c.plan)
	if c.owns_description && c.description != nil {
		rules.description_destroy(c.description)
		free(c.description, a)
	}
	resolver_destroy(&c.res)
	if c.owns_doc { tape.destroy_document(&c.doc) }
	free(c, a)
}

@(require_results)
check_document :: proc(c: ^Compiled, doc: ^tape.Document, sink: ^check.Sink = nil, allocator := context.allocator) -> check.Result {
	if c == nil { return {valid = false, err = {kind = .Bad_Option, keyword = "compiled"}} }
	return check.check_document(doc, &c.plan, c.opts, sink, allocator)
}

// A copy of `d` whose nodes assert the formats their draft knows, when `on`, excluding any in `skip_formats`.
// The plan clones what it keeps, so the copy is destroyed after `check.compile`. Returns `ok = false` on allocation failure.
@(private, require_results)
asserting :: proc(d: ^rules.Description, on: bool, allocator: runtime.Allocator, skip_formats: String_Formats = {}) -> (rules.Description, bool) {
	out := d^
	if !on && skip_formats == {} { return out, true }
	err: runtime.Allocator_Error
	out.nodes, err = slice.clone_to_dynamic(d.nodes[:], allocator)
	if err != nil || len(out.nodes) < len(d.nodes) { out.nodes = nil; return out, false }
	for &n in out.nodes {
		if on && n.rules.format != "" { n.rules.assert_format ||= !n.rules.format_foreign }
		if skip_formats != {} && n.rules.assert_format && rules.format_of(n.rules.format) in skip_formats {
			n.rules.assert_format = false
		}
	}
	return out, true
}

@(private)
asserting_destroy :: proc(d: ^rules.Description, on: bool) {
	if !on { return }
	delete(d.nodes)
}
