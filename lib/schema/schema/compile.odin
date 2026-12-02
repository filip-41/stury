// A schema compiled to a checking plan: `read` of a schema document, then `check.compile`.
package schema

import "base:runtime"
import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"

// `format_assert`, `base`, `loader`, `reader`, `meta` and `draft` govern the read of the schema. `dups` and `budget`
// govern both the read of the schema, with what a loader gives, and each check against the plan. The read takes
// `.First`, `.Last` and `.Refuse`, `.Default` as the format's own, and `.All` and `.Group` as `.Last`. A schema text
// is built under the budget, and the read of a document bounds its nesting by `depth`, its description nodes by
// `nodes` and its subschemas by `steps`, where 0 sets no bound.
Options :: struct {
	format_assert: bool,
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
	owns_doc:         bool,
	owns_description: bool,
	res:              Resolver, // internal: keeps the documents a `$ref` loaded
	allocator:        runtime.Allocator,
}

@(private = "file")
compiled_new :: proc(allocator: runtime.Allocator) -> (^Compiled, Error) {
	c, err := new(Compiled, allocator)
	if err != nil { return nil, make_error(.No_Memory, "", "out of memory", allocator = allocator) }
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
	text, cerr := slice.clone(src, allocator)
	if cerr != nil { return nil, make_error(.No_Memory, "", "out of memory", allocator = allocator) }
	doc, terr := read_text(opts.reader, text, allocator, opts)
	if terr != nil {
		delete(text, allocator)
		return nil, read_error("schema", "failed to read schema text", terr, allocator)
	}
	doc.flags += {.Owns_Src}
	return compile_owned_document(doc, tape.ROOT, opts, allocator)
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
	if derr != nil { return make_error(.No_Memory, "", "out of memory", allocator = c.allocator) }
	c.description, c.owns_description = desc, true
	d, rerr := read(doc, node, &c.res, c.allocator)
	if rerr.kind != .None { return rerr }
	c.description^ = d
	plan, cerr := check.compile(c.description, c.allocator)
	if cerr.kind != .None { return compile_failure(cerr) }
	c.plan = plan
	return {}
}

@(private = "file")
check_options :: proc(opts: Options) -> check.Options {
	return {dups = opts.dups, budget = opts.budget}
}

@(require_results)
compile_description :: proc(d: ^rules.Description, opts := Options{}, allocator := context.allocator) -> (^Compiled, Error) {
	if d == nil { return nil, make_error(.Bad_Option, "description", "nil description", allocator = allocator) }
	c, nerr := compiled_new(allocator)
	if nerr.kind != .None { return nil, nerr }
	c.description, c.opts = d, check_options(opts)
	asserted: rules.Description
	work := d
	if opts.format_assert {
		asserted = asserting(d, true, allocator)
		work = &asserted
	}
	defer asserting_destroy(&asserted, opts.format_assert, allocator)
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

// Checks each element of the root array of `doc` against the plan. The sink gets every failing row's entries, and the
// result is the first failing row's, or valid. Locations name the row: `/2/name` for member `name` of the third row.
// A document that is no array is refused as `.Bad_Option`.
@(require_results)
check_rows :: proc(c: ^Compiled, doc: ^tape.Document, sink: ^check.Sink = nil, allocator := context.allocator) -> check.Result {
	if c == nil || doc == nil { return {valid = false, err = {kind = .Bad_Option, keyword = "rows"}} }
	if doc.partial != nil { return {valid = false, err = {kind = .Unsupported, keyword = "partial"}} }
	if len(doc.nodes) == 0 || doc.nodes[tape.ROOT].kind != .Array { return {valid = false, err = {kind = .Bad_Option, keyword = "rows"}} }
	rd := tape.Reader{doc = doc}
	it, p, err := tape.children(rd, tape.ROOT, allocator)
	if err != nil { return {valid = false, err = {kind = .No_Memory}} }
	defer tape.destroy_children(&it)
	if p != .Found { return {valid = true} }
	first_fail: check.Result
	has_fail := false
	for row := 0; ; row += 1 {
		_, row_idx, cp := tape.next_child(rd, &it)
		if cp != .Found { break }
		before := len(sink.entries) if sink != nil else 0
		r := check.check_document_node(doc, row_idx, &c.plan, c.opts, sink, allocator)
		if !r.valid {
			if sink != nil {
				for &e in sink.entries[before:] { under_row(&e, row, mem.dynamic_arena_allocator(&sink.arena)) }
				if before < len(sink.entries) { r.err = sink.entries[before] }
			} else if r.arena != nil {
				under_row(&r.err, row, mem.dynamic_arena_allocator(r.arena))
			}
		}
		if !r.valid && !has_fail {
			first_fail, has_fail = r, true
		} else {
			check.result_destroy(&r)
		}
		if has_fail && sink == nil { break }
	}
	return first_fail if has_fail else {valid = true}
}

// Puts the error of row number `row` under the row's place in the document, in `a`, which holds it.
@(private = "file")
under_row :: proc(e: ^check.Check_Error, row: int, a: runtime.Allocator) {
	digits: [20]u8
	e.instance_location, _ = strings.concatenate({"/", strconv.write_int(digits[:], i64(row), 10), e.instance_location}, a)
	steps, err := make([]tape.Step, len(e.path) + 1, a)
	if err != nil { return }
	steps[0] = tape.Index(row)
	copy(steps[1:], e.path)
	e.path = steps
}

// A copy of `d` whose nodes and object members assert the formats their draft knows, when `on`. The plan clones what
// it keeps, so the copy is destroyed after `check.compile`. When a copy fails the result has no nodes, which the
// compile refuses, rather than a plan that skips the assertions.
@(private)
asserting :: proc(d: ^rules.Description, on: bool, allocator: runtime.Allocator) -> rules.Description {
	out := d^
	if !on { return out }
	err: runtime.Allocator_Error
	out.nodes, err = slice.clone_to_dynamic(d.nodes[:], allocator)
	if err != nil { out.nodes = nil; return out }
	for &n in out.nodes { n.rules.assert_format ||= !n.rules.format_foreign }
	out.objects, err = slice.clone_to_dynamic(d.objects[:], allocator)
	if err != nil { delete(out.nodes); out.nodes, out.objects = nil, nil; return out }
	for &o in out.objects { o.members = nil }
	for &o, i in out.objects {
		if len(d.objects[i].members) == 0 { continue }
		o.members, err = slice.clone(d.objects[i].members, allocator)
		if err != nil {
			asserting_destroy(&out, true, allocator)
			out.nodes, out.objects = nil, nil
			return out
		}
		for &m in o.members { m.rules.assert_format ||= !m.rules.format_foreign }
	}
	return out
}

@(private)
asserting_destroy :: proc(d: ^rules.Description, on: bool, allocator: runtime.Allocator) {
	if !on { return }
	delete(d.nodes)
	for o in d.objects { if len(o.members) > 0 { delete(o.members, allocator) } }
	delete(d.objects)
}
