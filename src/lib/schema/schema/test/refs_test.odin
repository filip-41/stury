// OS-free `$ref` resolution: multi-document in-memory loads (bytes and documents), circular `$ref` detection, missing
// `$ref`, custom `$vocabulary`, and the vendored meta-schemas.
package schema_test

import "base:runtime"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/schema"
import "stury:testkit/mock"
import "stury:testkit/util"

@(private = "file")
Mem_Vfs :: struct {
	files: map[string]string,
}

@(private = "file")
vfs_load_bytes :: proc(data: rawptr, uri: string, allocator: runtime.Allocator) -> (bytes: []u8, owned: bool, found: bool) {
	vfs := (^Mem_Vfs)(data)
	if text, ok := vfs.files[uri]; ok {
		return transmute([]u8)text, false, true
	}
	return nil, false, false
}

@(private = "file")
vfs_load_doc :: proc(data: rawptr, uri: string, allocator: runtime.Allocator) -> (doc: tape.Document, owned: bool, found: bool, err: schema.Error) {
	vfs := (^Mem_Vfs)(data)
	if text, ok := vfs.files[uri]; ok {
		built, berr := mock.build_text(text, nil, {}, allocator)
		if berr != nil {
			return {}, false, false, {kind = .Parse, keyword = "$ref"}
		}
		return built, true, true, {}
	}
	return {}, false, false, {}
}

@(test)
vfs_multi_document_bytes_and_doc_loaders :: proc(t: ^testing.T) {
	util.deadline(t)
	vfs := Mem_Vfs{files = make(map[string]string)}
	defer delete(vfs.files)
	vfs.files["vfs://schemas/address.json"] = `{
		"$id": "vfs://schemas/address.json",
		"type": "object",
		"$defs": {
			"zip": {"type": "string", "pattern": "^[0-9]{5}$"}
		},
		"properties": {
			"city": {"type": "string", "minLength": 1},
			"zip": {"$ref": "#/$defs/zip"}
		},
		"required": ["city", "zip"]
	}`
	vfs.files["vfs://schemas/common.json"] = `{
		"$id": "vfs://schemas/common.json",
		"$defs": {
			"nonEmpty": {"$anchor": "ne", "type": "string", "minLength": 1}
		}
	}`

	root_schema := `{
		"$schema": "https://json-schema.org/draft/2020-12/schema",
		"$id": "vfs://schemas/person.json",
		"type": "object",
		"properties": {
			"name": {"$ref": "common.json#ne"},
			"home": {"$ref": "address.json"}
		},
		"required": ["name", "home"]
	}`

	// 1. Via `load_bytes`
	c_bytes := compile_or_fail(t, root_schema, {
		base   = "vfs://schemas/person.json",
		loader = {load_bytes = vfs_load_bytes, data = &vfs},
	})
	defer schema.destroy(c_bytes)
	expect_valid(t, c_bytes, `{"name": "Ada", "home": {"city": "London", "zip": "12345"}}`, true)
	expect_valid(t, c_bytes, `{"name": "", "home": {"city": "London", "zip": "12345"}}`, false)
	expect_valid(t, c_bytes, `{"name": "Ada", "home": {"city": "London", "zip": "abc"}}`, false)

	// 2. Via `load_doc` (pre-parsed `tape.Document`)
	c_doc := compile_or_fail(t, root_schema, {
		base   = "vfs://schemas/person.json",
		loader = {load_doc = vfs_load_doc, data = &vfs},
	})
	defer schema.destroy(c_doc)
	expect_valid(t, c_doc, `{"name": "Grace", "home": {"city": "NYC", "zip": "10001"}}`, true)
	expect_valid(t, c_doc, `{"name": "Grace", "home": {"city": "", "zip": "10001"}}`, false)
}

@(test)
vfs_circular_and_missing_refs :: proc(t: ^testing.T) {
	util.deadline(t)
	// Direct in-place circular `$ref` is refused
	err1 := compile_error(`{"$defs":{"a":{"$ref":"#/$defs/b"},"b":{"$ref":"#/$defs/a"}},"$ref":"#/$defs/a"}`)
	testing.expect_value(t, err1.kind, schema.Error_Kind.Bad_Schema)
	schema.error_destroy(&err1)

	// Missing external `$ref` is refused cleanly
	err2 := compile_error(`{"$ref":"vfs://missing.json"}`)
	testing.expect_value(t, err2.kind, schema.Error_Kind.Bad_Schema)
	schema.error_destroy(&err2)

	// Recursive `$ref` through `properties` succeeds
	c_rec := compile_or_fail(t, `{
		"$defs": {
			"node": {
				"type": "object",
				"properties": {
					"v": {"type": "integer"},
					"child": {"$ref": "#/$defs/node"}
				},
				"required": ["v"]
			}
		},
		"$ref": "#/$defs/node"
	}`)
	defer schema.destroy(c_rec)
	expect_valid(t, c_rec, `{"v": 1, "child": {"v": 2, "child": {"v": 3}}}`, true)
	expect_valid(t, c_rec, `{"v": 1, "child": {"v": "bad"}}`, false)
}

@(test)
vfs_custom_meta_vocabulary_and_embedded_meta_ref :: proc(t: ^testing.T) {
	util.deadline(t)
	// Custom meta-schema loaded through the loader that disables the validation vocabulary
	vfs := Mem_Vfs{files = make(map[string]string)}
	defer delete(vfs.files)
	vfs.files["vfs://meta/no-validation.json"] = `{
		"$schema": "https://json-schema.org/draft/2020-12/schema",
		"$id": "vfs://meta/no-validation.json",
		"$vocabulary": {
			"https://json-schema.org/draft/2020-12/vocab/core": true,
			"https://json-schema.org/draft/2020-12/vocab/applicator": true
		}
	}`
	c := compile_or_fail(t, `{
		"$schema": "vfs://meta/no-validation.json",
		"type": "integer",
		"minimum": 100
	}`, {loader = {load_bytes = vfs_load_bytes, data = &vfs}})
	defer schema.destroy(c)
	// Because validation vocabulary is not enabled, `type` and `minimum` are ignored
	expect_valid(t, c, `"not an integer"`, true)

	// Embedded vendored Draft 2020-12 meta-schema via `$ref`
	c_meta := compile_or_fail(t, `{"$ref": "https://json-schema.org/draft/2020-12/schema"}`)
	defer schema.destroy(c_meta)
	expect_valid(t, c_meta, `{"type": "string", "minLength": 3}`, true)
	expect_valid(t, c_meta, `{"minLength": -5}`, false)
}


@(test)
vendored_meta_schemas_read_through_the_meta_reader :: proc(t: ^testing.T) {
	util.deadline(t)
	doc := built(t, `{"$ref": "https://json-schema.org/draft/2020-12/schema"}`)
	defer tape.destroy_document(&doc)

	// With no reader the vendored meta-schema stays unread, and its `$ref` is refused.
	_, uerr := schema.compile_document(&doc)
	testing.expect_value(t, uerr.kind, schema.Error_Kind.Bad_Option)
	schema.error_destroy(&uerr)

	c, cerr := schema.compile_document(&doc, opts = {meta = reader()})
	defer schema.error_destroy(&cerr)
	testing.expect_value(t, cerr.kind, schema.Error_Kind.None)
	defer schema.destroy(c)
	expect_valid(t, c, `{"type": "string"}`, true)
	expect_valid(t, c, `{"type": 123}`, false)

	// A reader that cannot build reads no schema text, and says so.
	empty := schema.Schema_Reader{format = &mock.FMT, reads = &tape.Reads{}}
	_, nerr := schema.compile_text(transmute([]u8)string(`{"type":"integer"}`), {reader = empty})
	testing.expect_value(t, nerr.kind, schema.Error_Kind.Bad_Option)
	schema.error_destroy(&nerr)
}

@(private = "file")
reader_builds: int

@(private = "file")
READER_READS := tape.Reads {
	build = proc(f: ^tape.Format, src: []u8, opts: tape.Options, allocator: runtime.Allocator) -> (tape.Document, tape.Error) {
		reader_builds += 1
		return mock.build_text(string(src), f, opts, allocator)
	},
}

@(test)
vfs_boolean_schema_cross_draft_and_non_default_reader :: proc(t: ^testing.T) {
	util.deadline(t)
	vfs := Mem_Vfs{files = make(map[string]string)}
	defer delete(vfs.files)
	vfs.files["vfs://schemas/always_true.json"] = `true`
	vfs.files["vfs://schemas/always_false.json"] = `false`

	// 1. External `$ref` to boolean schemas `true` and `false`
	c_true := compile_or_fail(t, `{"$ref": "vfs://schemas/always_true.json"}`, {loader = {load_bytes = vfs_load_bytes, data = &vfs}})
	defer schema.destroy(c_true)
	expect_valid(t, c_true, `{"anything": 1}`, true)

	c_false := compile_or_fail(t, `{"$ref": "vfs://schemas/always_false.json"}`, {loader = {load_bytes = vfs_load_bytes, data = &vfs}})
	defer schema.destroy(c_false)
	expect_valid(t, c_false, `1`, false)

	// 2. Cross-draft JSON Pointer `$ref` from outer Draft 2020-12 into embedded Draft 4 resource using `"id"`
	c_cross := compile_or_fail(t, `{
		"$schema": "https://json-schema.org/draft/2020-12/schema",
		"$defs": {
			"legacy": {
				"$schema": "http://json-schema.org/draft-04/schema#",
				"id": "https://example.com/legacy.json",
				"definitions": {
					"pos": {"type": "integer", "minimum": 0, "exclusiveMinimum": true}
				}
			}
		},
		"$ref": "#/$defs/legacy/definitions/pos"
	}`)
	defer schema.destroy(c_cross)
	expect_valid(t, c_cross, `1`, true)
	expect_valid(t, c_cross, `0`, false)

	// 3. A caller reading its schema text as another format reads the vendored meta-schemas through its meta reader,
	//    and only the schema text goes through its reader.
	reader_builds = 0
	other := schema.Schema_Reader{format = &mock.GROUP_FMT, reads = &READER_READS}
	c_meta, err := schema.compile_text(transmute([]u8)string(`{"$ref": "https://json-schema.org/draft/2020-12/schema"}`), {reader = other, meta = reader()})
	defer schema.error_destroy(&err)
	testing.expect_value(t, err.kind, schema.Error_Kind.None)
	defer schema.destroy(c_meta)
	testing.expect_value(t, reader_builds, 1)
	expect_valid(t, c_meta, `{"type": "string"}`, true)
	expect_valid(t, c_meta, `{"type": 123}`, false)
}

@(test)
malformed_schema_text_is_reported_with_the_reader_error_and_place :: proc(t: ^testing.T) {
	util.deadline(t)
	_, err := schema.compile_text(transmute([]u8)string(`{"type": `), {reader = reader()})
	defer schema.error_destroy(&err)
	testing.expect_value(t, err.kind, schema.Error_Kind.Parse)
	fault, is_fault := err.tape_err.(tape.Fault)
	testing.expect(t, is_fault)
	testing.expect_value(t, err.at, fault.at)

	vfs := Mem_Vfs{files = make(map[string]string)}
	defer delete(vfs.files)
	vfs.files["vfs://broken.json"] = `{"type": `
	_, lerr := schema.compile_text(transmute([]u8)string(`{"$ref": "vfs://broken.json"}`), {reader = reader(), loader = {load_bytes = vfs_load_bytes, data = &vfs}})
	defer schema.error_destroy(&lerr)
	testing.expect_value(t, lerr.kind, schema.Error_Kind.Parse)
	_, loader_fault := lerr.tape_err.(tape.Fault)
	testing.expect(t, loader_fault)
}

@(test)
json_pointer_fragments_decode_escapes_and_refuse_bad_ones :: proc(t: ^testing.T) {
	util.deadline(t)
	c := compile_or_fail(t, `{"$defs": {"a~b": {"type": "integer"}, "c/d": {"type": "string"}}, "anyOf": [{"$ref": "#/$defs/a~0b"}, {"$ref": "#/$defs/c~1d"}]}`)
	defer schema.destroy(c)
	defer free_all(context.temp_allocator)
	expect_valid(t, c, `1`, true)
	expect_valid(t, c, `"x"`, true)
	expect_valid(t, c, `true`, false)

	for bad in ([?]string{`#/$defs/a~2`, `#/$defs/a~`, `#a/b`}) {
		text := strings.concatenate({`{"$defs": {"a": true}, "$ref": "`, bad, `"}`}, context.temp_allocator)
		err := compile_error(text)
		testing.expectf(t, err.kind == .Bad_Schema, "%s: %v", bad, err.kind)
		e := err
		schema.error_destroy(&e)
	}
}

@(test)
dialect_embedded_cycle_fails_cleanly :: proc(t: ^testing.T) {
	util.deadline(t)
	// Embedded `$id` + relative `$schema` cycle through `r.resources` must hit the depth limit instead of overflowing the stack.
	src := `{
		"$id": "https://example.com/a",
		"$defs": {
			"sub": {
				"$id": "https://example.com/sub/a",
				"$schema": "a"
			},
			"trigger": {
				"$id": "https://example.com/trigger",
				"$schema": "https://example.com/sub/a"
			}
		}
	}`
	err := compile_error(src)
	defer schema.error_destroy(&err)
	testing.expect_value(t, err.kind, schema.Error_Kind.Bad_Schema)
	testing.expect(t, strings.contains(err.message, "more than four"), "expected depth-limit refusal message")
}

@(test)
ref_parse_and_schema_errors_preserve_referenced_file_and_offset :: proc(t: ^testing.T) {
	util.deadline(t)
	vfs := Mem_Vfs{files = make(map[string]string)}
	defer delete(vfs.files)

	// 1. Parse error in a `$ref`'d file preserves the referenced URI in `err.file` and the byte offset inside it.
	main_src := `{"$ref":"other.json"}`
	bad_json := `{"type": "string", "minLength": }`
	vfs.files["file:///work/other.json"] = bad_json
	_, perr := schema.compile_text(transmute([]u8)main_src, {
		reader = reader(),
		base   = "file:///work/main.json",
		loader = {load_bytes = vfs_load_bytes, data = &vfs},
	})
	defer schema.error_destroy(&perr)
	testing.expect_value(t, perr.kind, schema.Error_Kind.Parse)
	testing.expect_value(t, perr.file, "file:///work/other.json")
	fault, is_fault := perr.tape_err.(tape.Fault)
	testing.expect(t, is_fault)
	testing.expect_value(t, perr.at, fault.at)
	testing.expectf(t, perr.at > u64(len(main_src)) && perr.at < u64(len(bad_json)), "offset %d should point into other.json (len=%d), past main.json (len=%d)", perr.at, len(bad_json), len(main_src))

	// 2. Schema validation/compile error in a `$ref`'d file preserves `err.file` and exact byte offset in `other.json`.
	bad_schema := `{"properties": {"x": {"type": "bogus"}}}`
	vfs.files["file:///work/other.json"] = bad_schema
	_, serr := schema.compile_text(transmute([]u8)main_src, {
		reader = reader(),
		base   = "file:///work/main.json",
		loader = {load_bytes = vfs_load_bytes, data = &vfs},
	})
	defer schema.error_destroy(&serr)
	testing.expect_value(t, serr.kind, schema.Error_Kind.Bad_Schema)
	testing.expect_value(t, serr.file, "file:///work/other.json")
	testing.expect_value(t, serr.keyword, "type")
	want_off := u64(strings.index(bad_schema, "bogus"))
	testing.expect_value(t, serr.at, want_off)

	// 3. Error in the root schema itself leaves `err.file` empty and points into the root schema.
	root_bad := `{"type": "bogus"}`
	_, rerr := schema.compile_text(transmute([]u8)root_bad, {
		reader = reader(),
		base   = "file:///work/main.json",
	})
	defer schema.error_destroy(&rerr)
	testing.expect_value(t, rerr.kind, schema.Error_Kind.Bad_Schema)
	testing.expect_value(t, rerr.file, "")
	testing.expect_value(t, rerr.at, u64(strings.index(root_bad, "bogus")))
}

@(test)
load_doc_empty_and_partial_documents_are_refused :: proc(t: ^testing.T) {
	util.deadline(t)
	empty_loader :: proc(_: rawptr, uri: string, _: runtime.Allocator) -> (tape.Document, bool, bool, schema.Error) {
		if uri == "vfs://empty.json" { return tape.Document{}, false, true, {} }
		return {}, false, false, {}
	}
	_, eerr := schema.compile_text(transmute([]u8)string(`{"$ref": "vfs://empty.json"}`), {
		reader = reader(),
		loader = {load_doc = empty_loader},
	})
	defer schema.error_destroy(&eerr)
	testing.expect_value(t, eerr.kind, schema.Error_Kind.Bad_Schema)

	partial_loader :: proc(_: rawptr, uri: string, allocator: runtime.Allocator) -> (tape.Document, bool, bool, schema.Error) {
		if uri != "vfs://partial.json" { return {}, false, false, {} }
		built, berr := mock.build_text(`{"type": "string"}`, nil, {}, allocator)
		if berr != nil { return {}, false, false, {kind = .Parse} }
		built.partial = new(tape.Partial, allocator)
		return built, true, true, {}
	}
	_, perr := schema.compile_text(transmute([]u8)string(`{"$ref": "vfs://partial.json"}`), {
		reader = reader(),
		loader = {load_doc = partial_loader},
	})
	defer schema.error_destroy(&perr)
	testing.expect_value(t, perr.kind, schema.Error_Kind.Unsupported)

	// format = nil loader document honors dups = .First.
	nil_fmt_loader :: proc(_: rawptr, uri: string, a: runtime.Allocator) -> (tape.Document, bool, bool, schema.Error) {
		if uri != "vfs://nilfmt.json" { return {}, false, false, {} }
		b, _ := mock.build_text(`{"type":"integer","type":"string"}`, nil, {}, a)
		b.format = nil
		return b, true, true, {}
	}
	c_dup := compile_or_fail(t, `{"$ref":"vfs://nilfmt.json"}`, {dups = .First, loader = {load_doc = nil_fmt_loader}})
	defer schema.destroy(c_dup)
	expect_valid(t, c_dup, `1`, true)
	expect_valid(t, c_dup, `"x"`, false)

	// each_document_id on GROUP_FMT returns the last $id.
	gdoc := built(t, `{"$id":"https://e.com/first","$id":"https://e.com/last"}`, &mock.GROUP_FMT)
	defer tape.destroy_document(&gdoc)
	last_id: string
	schema.each_document_id(&gdoc, .Default, 0, context.temp_allocator, &last_id, proc(u: rawptr, uri: string) { (^string)(u)^ = strings.clone(uri, context.temp_allocator) })
	testing.expect_value(t, last_id, "https://e.com/last")
}

@(test)
ref_resolution_chain_diagnostics_and_embedded_id_lookup :: proc(t: ^testing.T) {
	util.deadline(t)
	vfs := Mem_Vfs{files = make(map[string]string)}
	defer delete(vfs.files)

	// 1. Multi-hop missing JSON Pointer target reports full resolution chain: root.json -> common.json -> #/$defs/missing
	vfs.files["file:///work/common.json"] = `{"$defs":{"present":{"type":"string"}},"properties":{"x":{"$ref":"#/$defs/missing"}}}`
	_, ptr_err := schema.compile_text(transmute([]u8)string(`{"$ref":"common.json"}`), {
		reader = reader(),
		base   = "file:///work/root.json",
		loader = {load_bytes = vfs_load_bytes, data = &vfs},
	})
	defer schema.error_destroy(&ptr_err)
	testing.expect_value(t, ptr_err.kind, schema.Error_Kind.Bad_Schema)
	testing.expectf(t, strings.contains(ptr_err.message, "root.json -> common.json -> #/$defs/missing"), "got: %q", ptr_err.message)

	// 2. Missing anchor across a `$id` URI reports the resolution chain with the URI and anchor.
	vfs.files["https://example.com/common.json"] = `{"$id":"https://example.com/common.json","$defs":{"ok":{"$anchor":"good","type":"integer"}}}`
	_, anc_err := schema.compile_text(transmute([]u8)string(`{"$id":"https://example.com/root.json","$ref":"https://example.com/common.json#missingAnchor"}`), {
		reader = reader(),
		loader = {load_bytes = vfs_load_bytes, data = &vfs},
	})
	defer schema.error_destroy(&anc_err)
	testing.expect_value(t, anc_err.kind, schema.Error_Kind.Bad_Schema)
	testing.expectf(t, strings.contains(anc_err.message, "https://example.com/root.json -> https://example.com/common.json -> #missingAnchor"), "got: %q", anc_err.message)

	// 3. Missing external `$id` requested from a second-hop schema shows the 3-hop chain.
	vfs.files["https://example.com/mid.json"] = `{"$id":"https://example.com/mid.json","$ref":"urn:example:missing"}`
	_, miss_err := schema.compile_text(transmute([]u8)string(`{"$id":"https://example.com/root.json","$ref":"https://example.com/mid.json"}`), {
		reader = reader(),
		loader = {load_bytes = vfs_load_bytes, data = &vfs},
	})
	defer schema.error_destroy(&miss_err)
	testing.expect_value(t, miss_err.kind, schema.Error_Kind.Bad_Schema)
	testing.expectf(t, strings.contains(miss_err.message, "https://example.com/root.json -> https://example.com/mid.json -> urn:example:missing"), "got: %q", miss_err.message)

	// 4. Embedded `$id` fetched via its own URI from a bundle file does not collide with the root's `$id`.
	vfs.files["https://example.com/sub.json"] = `{"$id":"https://example.com/bundle.json","$defs":{"sub":{"$id":"https://example.com/sub.json","type":"integer","minimum":10}}}`
	c, berr := schema.compile_text(transmute([]u8)string(`{"$ref":"https://example.com/sub.json"}`), {
		reader = reader(),
		loader = {load_bytes = vfs_load_bytes, data = &vfs},
	})
	defer schema.destroy(c)
	testing.expect_value(t, berr.kind, schema.Error_Kind.None)
	if c != nil {
		doc_ok, _ := mock.build_text(`15`); defer tape.destroy_document(&doc_ok)
		r_ok := schema.check_document(c, &doc_ok); defer check.result_destroy(&r_ok)
		testing.expect(t, r_ok.valid)
		doc_bad, _ := mock.build_text(`3`); defer tape.destroy_document(&doc_bad)
		r_bad := schema.check_document(c, &doc_bad); defer check.result_destroy(&r_bad)
		testing.expect(t, !r_bad.valid)
	}
}

@(test)
skip_formats_exempts_selected_formats_under_format_assert :: proc(t: ^testing.T) {
	util.deadline(t)
	src := `{"type":"object","properties":{"email":{"type":"string","format":"email"},"id":{"type":"string","format":"uuid"},"ts":{"type":"string","format":"date-time"}}}`
	c, err := schema.compile_text(transmute([]u8)src, {
		reader        = reader(),
		format_assert = true,
		skip_formats  = {.Email},
	})
	defer schema.destroy(c)
	testing.expect_value(t, err.kind, schema.Error_Kind.None)
	if c == nil { return }

	// Bad email is allowed, valid uuid + date-time pass.
	doc_ok := built(t, `{"email":"not-an-email","id":"550e8400-e29b-41d4-a716-446655440000","ts":"2026-01-02T03:04:05Z"}`)
	defer tape.destroy_document(&doc_ok)
	testing.expect(t, valid_document(c, &doc_ok))

	// Bad uuid is still rejected.
	doc_bad_uuid, _ := mock.build_text(`{"email":"not-an-email","id":"nope","ts":"2026-01-02T03:04:05Z"}`)
	defer tape.destroy_document(&doc_bad_uuid)
	r_bad := schema.check_document(c, &doc_bad_uuid); defer check.result_destroy(&r_bad)
	testing.expect(t, !r_bad.valid)
	testing.expect_value(t, r_bad.err.kind, check.Error_Kind.Bad_Format)
	testing.expect_value(t, r_bad.err.instance_location, "/id")

	// Also verify compile_description respects skip_formats alongside format_assert.
	c2, err2 := schema.compile_description(c.description, {format_assert = true, skip_formats = {.Email, .Uuid}})
	defer schema.destroy(c2)
	testing.expect_value(t, err2.kind, schema.Error_Kind.None)
	if c2 != nil {
		r2 := schema.check_document(c2, &doc_bad_uuid); defer check.result_destroy(&r2)
		testing.expect(t, r2.valid)
	}
}
