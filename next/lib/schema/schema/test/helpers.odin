package schema_test

import "core:testing"
import "stury:json"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/schema"

// JSON as the reader of schema text and of the vendored meta-schemas.
reader :: proc() -> schema.Schema_Reader {
	return {format = json.as(.Json), reads = json.reads(.Json)}
}

compile_or_fail :: proc(t: ^testing.T, text: string, opts := schema.Options{}, loc := #caller_location) -> ^schema.Compiled {
	o := opts
	if o.reader.reads == nil { o.reader = reader() }
	c, err := schema.compile_text(transmute([]u8)text, o)
	defer schema.error_destroy(&err)
	testing.expectf(t, err.kind == .None, "compile_text failed: kind=%v kw=%q msg=%q", err.kind, err.keyword, err.message, loc = loc)
	return c
}

// The error of compiling `text`, with the JSON reader unless `opts` names one. The caller destroys it.
compile_error :: proc(text: string, opts := schema.Options{}) -> schema.Error {
	o := opts
	if o.reader.reads == nil { o.reader = reader() }
	c, err := schema.compile_text(transmute([]u8)text, o)
	if c != nil { schema.destroy(c) }
	return err
}

// Compiles `src` as JSON Schema text, read as JSON unless `opts` names a reader.
compile_json :: proc(src: []u8, opts := schema.Options{}) -> (^schema.Compiled, schema.Error) {
	o := opts
	if o.reader.reads == nil { o.reader = reader() }
	return schema.compile_text(src, o)
}

// Streams `text` as JSON into `check.check_stream`, as `json.check` does.
check_text :: proc(text: string, plan: ^check.Plan, opts := check.Options{}, sink: ^check.Sink = nil, allocator := context.allocator) -> check.Result {
	return json.check(transmute([]u8)text, plan, .Json, opts, sink, allocator)
}

// Builds the document of `text` as `spec` reads it.
build_text :: proc(text: string, spec := json.Spec.Json, opts := tape.Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	return json.build(transmute([]u8)text, spec, opts, allocator)
}

// The compact JSON text of `doc`, or "" when it cannot be spelled.
text_of :: proc(doc: ^tape.Document, allocator := context.allocator) -> string {
	text, _, err := json.write(doc, .Json, {}, allocator)
	if err != nil { return "" }
	return string(text)
}

// Expects `input` to be judged `want` both streamed and as a built document.
expect_valid :: proc(t: ^testing.T, c: ^schema.Compiled, input: string, want: bool, loc := #caller_location) {
	r_stream := check_text(input, &c.plan, {dups = c.opts.dups})
	defer check.result_destroy(&r_stream)
	testing.expectf(t, r_stream.valid == want, "stream mismatch on %q: got valid=%v (err=%v kw=%q), want %v", input, r_stream.valid, r_stream.err.kind, r_stream.err.keyword, want, loc = loc)

	doc, berr := build_text(input)
	testing.expectf(t, berr == nil, "build failed on %q: %v", input, berr, loc = loc)
	if berr != nil { return }
	defer tape.destroy_document(&doc)
	r_doc := schema.check_document(c, &doc)
	defer check.result_destroy(&r_doc)
	testing.expectf(t, r_doc.valid == want, "doc mismatch on %q: got valid=%v (err=%v kw=%q), want %v", input, r_doc.valid, r_doc.err.kind, r_doc.err.keyword, want, loc = loc)
}

built :: proc(t: ^testing.T, text: string, spec := json.Spec.Json, opts := tape.Options{}, loc := #caller_location) -> tape.Document {
	doc, err := build_text(text, spec, opts)
	testing.expectf(t, err == nil, "build failed on %q: %v", text, err, loc = loc)
	return doc
}

// The compact text of `doc`, in `context.temp_allocator`.
written :: proc(t: ^testing.T, doc: ^tape.Document, loc := #caller_location) -> string {
	text := text_of(doc, context.temp_allocator)
	testing.expectf(t, text != "", "document has no text", loc = loc)
	return text
}

valid_document :: proc(c: ^schema.Compiled, doc: ^tape.Document) -> bool {
	r := schema.check_document(c, doc)
	defer check.result_destroy(&r)
	return r.valid
}
