package schema_test

import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/schema"
import "stury:testkit/mock"

// The mock text as the reader of schema text and of the vendored meta-schemas.
reader :: proc() -> schema.Schema_Reader {
	return {format = &mock.FMT, reads = &mock.READS}
}

compile_or_fail :: proc(t: ^testing.T, text: string, opts := schema.Options{}, loc := #caller_location) -> ^schema.Compiled {
	o := opts
	if o.reader.reads == nil { o.reader = reader() }
	c, err := schema.compile_text(transmute([]u8)text, o)
	defer schema.error_destroy(&err)
	testing.expectf(t, err.kind == .None, "compile_text failed: kind=%v kw=%q msg=%q", err.kind, err.keyword, err.message, loc = loc)
	return c
}

// The error of compiling `text`, with the mock reader unless `opts` names one. The caller destroys it.
compile_error :: proc(text: string, opts := schema.Options{}) -> schema.Error {
	o := opts
	if o.reader.reads == nil { o.reader = reader() }
	c, err := schema.compile_text(transmute([]u8)text, o)
	if c != nil { schema.destroy(c) }
	return err
}

// Expects `input` to be judged `want` both streamed and as a built document.
expect_valid :: proc(t: ^testing.T, c: ^schema.Compiled, input: string, want: bool, loc := #caller_location) {
	r_stream := mock.check_text(input, &c.plan, nil, {dups = c.opts.dups})
	defer check.result_destroy(&r_stream)
	testing.expectf(t, r_stream.valid == want, "stream mismatch on %q: got valid=%v (err=%v kw=%q), want %v", input, r_stream.valid, r_stream.err.kind, r_stream.err.keyword, want, loc = loc)

	doc, berr := mock.build_text(input)
	testing.expectf(t, berr == nil, "build failed on %q: %v", input, berr, loc = loc)
	if berr != nil { return }
	defer tape.destroy_document(&doc)
	r_doc := schema.check_document(c, &doc)
	defer check.result_destroy(&r_doc)
	testing.expectf(t, r_doc.valid == want, "doc mismatch on %q: got valid=%v (err=%v kw=%q), want %v", input, r_doc.valid, r_doc.err.kind, r_doc.err.keyword, want, loc = loc)
}

built :: proc(t: ^testing.T, text: string, format: ^tape.Format = nil, opts := tape.Options{}, loc := #caller_location) -> tape.Document {
	doc, err := mock.build_text(text, format, opts)
	testing.expectf(t, err == nil, "build failed on %q: %v", text, err, loc = loc)
	return doc
}

// The compact text of `doc`, in `context.temp_allocator`.
written :: proc(t: ^testing.T, doc: ^tape.Document, loc := #caller_location) -> string {
	text := mock.text_of(doc, context.temp_allocator)
	testing.expectf(t, text != "", "document has no text", loc = loc)
	return text
}

valid_document :: proc(c: ^schema.Compiled, doc: ^tape.Document) -> bool {
	r := schema.check_document(c, doc)
	defer check.result_destroy(&r)
	return r.valid
}
