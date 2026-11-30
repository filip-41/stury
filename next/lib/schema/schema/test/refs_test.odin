// OS-free `$ref` resolution: multi-document in-memory loads (bytes and documents), circular `$ref` detection, missing
// `$ref`, custom `$vocabulary`, and the vendored meta-schemas.
package schema_test

import "base:runtime"
import "core:strings"
import "core:testing"
import "stury:json"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:lib/schema/schema"
import "stury:testkit"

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
		built, berr := build_text(text, .Json, {}, allocator)
		if berr != nil {
			return {}, false, false, {kind = .Parse, keyword = "$ref"}
		}
		return built, true, true, {}
	}
	return {}, false, false, {}
}

@(test)
vfs_multi_document_bytes_and_doc_loaders :: proc(t: ^testing.T) {
	testkit.deadline(t)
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
	testkit.deadline(t)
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
	testkit.deadline(t)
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
read_without_resolver_vendored_meta_no_uaf :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	// A description read through a resolver that loads a vendored meta-schema holds no view into anything the
	// resolver frees before it.
	doc := built(t, `{"$ref": "https://json-schema.org/draft/2020-12/schema"}`)
	defer tape.destroy_document(&doc)

	res := schema.Resolver{opts = {meta = reader()}}
	defer schema.resolver_destroy(&res)
	desc, rerr := schema.read(&doc, tape.ROOT, &res)
	defer schema.error_destroy(&rerr)
	testing.expect_value(t, rerr.kind, schema.Error_Kind.None)
	defer rules.description_destroy(&desc)

	plan, cerr := check.compile(&desc)
	testing.expect_value(t, cerr.kind, check.Error_Kind.None)
	defer check.plan_destroy(&plan)

	ok_res := check_text(`{"type": "integer", "minimum": 0}`, &plan)
	defer check.result_destroy(&ok_res)
	testing.expect(t, ok_res.valid)

	bad_res := check_text(`{"type": "not-a-type"}`, &plan)
	defer check.result_destroy(&bad_res)
	testing.expect(t, !bad_res.valid)

	// Serializing `desc` exercises every materialized `default` and `enum` value under ASan.
	written_doc, werr := schema.write_schema(&desc)
	defer schema.error_destroy(&werr)
	testing.expect_value(t, werr.kind, schema.Error_Kind.None)
	defer tape.destroy_document(&written_doc)
	testing.expect(t, written(t, &written_doc) != "")
}

@(test)
vendored_meta_schemas_read_through_the_meta_reader :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc := built(t, `{"$ref": "https://json-schema.org/draft/2020-12/schema"}`)
	defer tape.destroy_document(&doc)

	// With no reader the vendored meta-schema stays unread, and its `$ref` is refused.
	_, uerr := schema.compile_document(&doc)
	testing.expect(t, uerr.kind != .None)
	schema.error_destroy(&uerr)

	c, cerr := schema.compile_document(&doc, opts = {meta = reader()})
	defer schema.error_destroy(&cerr)
	testing.expect_value(t, cerr.kind, schema.Error_Kind.None)
	defer schema.destroy(c)
	expect_valid(t, c, `{"type": "string"}`, true)
	expect_valid(t, c, `{"type": 123}`, false)

	// A reader that cannot build reads no schema text, and says so.
	empty := schema.Schema_Reader{format = json.as(.Json), reads = &tape.Reads{}}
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
		return json.reads(.Json5).build(f, src, opts, allocator)
	},
}

@(test)
vfs_boolean_schema_cross_draft_and_non_default_reader :: proc(t: ^testing.T) {
	testkit.deadline(t)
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
	other := schema.Schema_Reader{format = json.as(.Json5), reads = &READER_READS}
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
	testkit.deadline(t)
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
vendored_meta_schema_without_a_reader_names_the_missing_reader :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc := built(t, `{"$ref": "https://json-schema.org/draft/2020-12/schema"}`)
	defer tape.destroy_document(&doc)
	_, err := schema.compile_document(&doc)
	defer schema.error_destroy(&err)
	testing.expect_value(t, err.kind, schema.Error_Kind.Bad_Option)
}

@(test)
json_pointer_fragments_decode_escapes_and_refuse_bad_ones :: proc(t: ^testing.T) {
	testkit.deadline(t)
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
