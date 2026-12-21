// The Odin source `gen.write_odin` generates for a schema.
package gen_test

import "base:runtime"
import "core:mem"
import "core:reflect"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"
import "stury:lib/core/tape"
import "stury:lib/schema/gen"
import "stury:lib/schema/model"
import "stury:lib/schema/rules"
import "stury:lib/schema/schema"
import "stury:testkit/mock"
import "stury:testkit/util"

// The compiled schema of mock `text`, which the caller destroys.
@(private = "file")
schema_of :: proc(t: ^testing.T, text: string, format_assert := false, loc := #caller_location) -> ^schema.Compiled {
	c, err := schema.compile_text(transmute([]u8)text, {format_assert = format_assert, reader = {format = &mock.FMT, reads = &mock.READS}})
	defer schema.error_destroy(&err)
	testing.expectf(t, err.kind == .None, "compile_text failed: %v %q %q", err.kind, err.keyword, err.message, loc = loc)
	return c
}

// The generated source of the schema of mock `text`, which the caller deletes, "" on a refusal.
@(private = "file")
generated :: proc(t: ^testing.T, text: string, package_name := "gen", format_assert := false, allocator := context.allocator, loc := #caller_location) -> string {
	c := schema_of(t, text, format_assert, loc)
	if c == nil { return "" }
	defer schema.destroy(c)
	src, err := gen.write_odin(c.description, package_name, format_assert, allocator)
	testing.expectf(t, err == nil, "write_odin failed: %v", err, loc = loc)
	gen.error_destroy(err, allocator)
	return src
}

// The refusal of generating package `package_name` from the schema of mock `text`.
@(private = "file")
refusal :: proc(t: ^testing.T, text, package_name: string, loc := #caller_location) -> gen.Gen_Error {
	c := schema_of(t, text, loc = loc)
	if c == nil { return {} }
	defer schema.destroy(c)
	src, err := gen.write_odin(c.description, package_name)
	delete(src)
	ge, _ := err.(gen.Gen_Error)
	testing.expectf(t, src == "" && ge.kind != .None, "write_odin of %q did not refuse: %v", package_name, err, loc = loc)
	return ge
}

@(private = "file")
expect_contains :: proc(t: ^testing.T, src: string, wants: ..string, loc := #caller_location) {
	for want in wants {
		testing.expectf(t, strings.contains(src, want), "generated source lacks %q:\n%s", want, src, loc = loc)
	}
}

// The tokens of the `register_fragment` call `src` makes for `type` and whether it asserts formats, read back from the
// Odin literal, in the temp allocator.
@(private = "file")
fragment_call :: proc(src, type: string) -> (tokens: []model.Fragment_Token, format_assert, found: bool) {
	head := strings.concatenate({"model.register_fragment(reg, ", type, ", {"}, context.temp_allocator)
	at := strings.index(src, head)
	if at < 0 { return }
	rest := src[at + len(head):]
	list := make([dynamic]model.Fragment_Token, context.temp_allocator)
	for strings.has_prefix(rest, "{.") {
		rest = rest[2:]
		comma := strings.index(rest, ", ")
		if comma < 0 { return }
		kind, named := reflect.enum_from_name(tape.Token_Kind, rest[:comma])
		if !named { return }
		rest = rest[comma + 2:]
		end := 1
		for end < len(rest) && rest[end] != '"' { end += 2 if rest[end] == '\\' else 1 }
		if end >= len(rest) { return }
		text, _, uerr := strconv.unquote_string(rest[:end + 1], context.temp_allocator)
		if uerr != nil { return }
		append(&list, model.Fragment_Token{kind, text})
		rest = strings.trim_prefix(strings.trim_prefix(rest[end + 1:], "}"), ", ")
	}
	if !strings.has_prefix(rest, "}") { return }
	rest = rest[1:]
	return list[:], strings.has_prefix(rest, ", format_assert = true)"), strings.has_prefix(rest, ")") || strings.has_prefix(rest, ", format_assert = true)")
}

// Registers the fragment `src` emits for its type `name` on `T`, as the generated `register` does.
@(private = "file")
fragment_registered :: proc(t: ^testing.T, reg: ^model.Registry, $T: typeid, src, name: string, loc := #caller_location) -> bool {
	tokens, format_assert, found := fragment_call(src, name)
	testing.expectf(t, found, "no fragment for %s in:\n%s", name, src, loc = loc)
	if !found { return false }
	err := model.register_fragment(reg, T, tokens, format_assert)
	testing.expectf(t, err == nil, "register_fragment failed: %v", err, loc = loc)
	model.error_destroy(err)
	return err == nil
}

@(test)
odin_structs_tags_optional_and_recursive :: proc(t: ^testing.T) {
	util.deadline(t)
	src := generated(t, `{
		"$schema": "https://json-schema.org/draft/2020-12/schema",
		"title": "User",
		"description": "A user record.",
		"type": "object",
		"properties": {
			"userName": {"type": "string", "minLength": 2, "maxLength": 32},
			"age": {"type": "integer", "minimum": 0, "maximum": 150},
			"email": {"type": "string", "format": "email"},
			"createdAt": {"type": "string", "format": "date-time"},
			"id": {"type": "string", "format": "uuid"},
			"parent": {"$ref": "#"},
			"nickname": {"type": ["string", "null"]}
		},
		"required": ["userName", "id"],
		"additionalProperties": false
	}`, "demo_types", true)
	defer delete(src)
	expect_contains(t, src,
		"package demo_types", `import "core:encoding/uuid"`, `import "core:time"`, `import model "stury:lib/schema/model"`,
		"// A user record.\nUser :: struct {", "\tuser_name: string `stury:\"userName\" model:\"len>=2,len<=32\"`,",
		`age: Maybe(i64)`, `email: Maybe(model.Email)`, `created_at: Maybe(time.Time)`, `id: uuid.Identifier`,
		`parent: ^User`, "\tnickname: Maybe(string) `stury:\",omitunset\" model:\"optional\"`,", `set: model.Fields_Set`,
		`model.register_extra(reg, User, .Forbid)`,
	)
	testing.expect(t, !strings.contains(src, "json:"))
}

@(test)
odin_enums_unions_fragments_and_errors :: proc(t: ^testing.T) {
	util.deadline(t)
	text := `{
		"type": "object",
		"properties": {
			"status": {"enum": ["in-progress", "done"], "default": "done"},
			"code": {"enum": [200, 404, 500]},
			"payload": {"anyOf": [{"type": "string"}, {"type": "integer"}]},
			"nonzero": {"type": "integer", "not": {"const": 0}}
		},
		"required": ["code", "payload", "nonzero"]
	}`
	src := generated(t, text, "api_models")
	defer delete(src)
	expect_contains(t, src,
		"In_Progress,", `model.register_enum(reg, {`, "V200 = 200,", "union #no_nil {string, i64}",
		`model.register_default(reg, Root, "status",`,
		`model.register_fragment(reg, Root_Nonzero, {{.Object, ""}, {.Key, "not"}, {.Object, ""}, {.Key, "const"}, {.Number, "0"}, {.Close, ""}, {.Close, ""}}) or_return`,
	)

	unsupported := refusal(t, `false`, "demo_types")
	testing.expect_value(t, unsupported.kind, gen.Error_Kind.Unsupported)
	testing.expect_value(t, unsupported.operand, "false")
	gen.error_destroy(unsupported)

	placed := refusal(t, `{"type": "object", "properties": {"a": {"type": "object", "properties": {"b": {"type": "object", "properties": {"c": {"type": "string"}}, "minProperties": 1}}}}}`, "demo_types")
	testing.expect_value(t, placed.kind, gen.Error_Kind.Unsupported)
	testing.expect_value(t, placed.operand, "minProperties")
	testing.expect_value(t, placed.pointer, "/a/b")
	gen.error_destroy(placed)

	for tc in ([?][2]string{
		{`{"type":"object","dependentSchemas":{"a":{"properties":{"b":{"type":"integer"}}}},"unevaluatedProperties":false}`, "unevaluatedProperties"},
		{`{"type":"array","contains":{"type":"integer"},"unevaluatedItems":{"type":"string"}}`, "unevaluatedItems"},
	}) {
		ue := refusal(t, tc[0], "demo_types")
		testing.expect_value(t, ue.kind, gen.Error_Kind.Unsupported)
		testing.expect_value(t, ue.operand, tc[1])
		gen.error_destroy(ue)
	}
}

@(test)
odin_recursive_judged_wide_struct_anyof_default_and_number_text :: proc(t: ^testing.T) {
	util.deadline(t)
	{
		src := generated(t, `{
			"$defs": {
				"node": {
					"type": "object",
					"propertyNames": {"minLength": 1},
					"properties": {"v": {"type": "integer"}, "next": {"$ref": "#/$defs/node"}},
					"required": ["v"]
				}
			},
			"$ref": "#/$defs/node"
		}`, "rec_pkg")
		defer delete(src)
		expect_contains(t, src, "next: ^Node", "register :: proc(reg: ^model.Registry) -> model.Error {")
		testing.expect(t, !strings.contains(src, "Node_2"))
		testing.expect_value(t, strings.count(src, "model.register_fragment("), 1)
	}
	for tc in ([?][2]string{
		{`{"type":"array","items":{"$ref":"#"}}`, "Root :: []Root\n"},
		{`{"type":"object","additionalProperties":{"$ref":"#"}}`, "Root :: map[string]Root\n"},
		{`{"type":"object","patternProperties":{"^x":{"$ref":"#"}},"additionalProperties":false}`, "Root :: map[string]Root\n"},
	}) {
		src := generated(t, tc[0], "rec_cont_pkg")
		defer delete(src)
		expect_contains(t, src, tc[1])
		if strings.contains(tc[0], "patternProperties") { expect_contains(t, src, "model.register_fragment(reg, Root,") }
	}
	{
		b := strings.builder_make()
		defer strings.builder_destroy(&b)
		strings.write_string(&b, `{"type":"object","properties":{`)
		for i in 0 ..< 140 {
			if i > 0 { strings.write_byte(&b, ',') }
			strings.write_string(&b, `"f`)
			strings.write_int(&b, i)
			strings.write_string(&b, `":{"type":["integer","null"]}`)
		}
		strings.write_string(&b, `}}`)
		src := generated(t, strings.to_string(b), "wide_pkg")
		defer delete(src)
		expect_contains(t, src, "\tf139: Maybe(i64) `stury:\",omitunset\" model:\"optional\"`,", "set: model.Fields_Set")
	}
	{
		src := generated(t, `{
			"type": "object",
			"properties": {
				"choice": {"anyOf": [{"type": "string"}, {"type": "integer"}], "default": "hello"},
				"amount": {"type": "number"}
			}
		}`, "def_pkg")
		defer delete(src)
		expect_contains(t, src, "model.register_default(reg, Root, \"choice\", Root_Choice(string(`hello`))) or_return", "amount: Maybe(model.Number_Text)", "register :: proc(reg: ^model.Registry) -> model.Error {")
		testing.expect(t, !strings.contains(src, "rules.Number_Text"))
	}
	{
		src := generated(t, `{"type":"object","properties":{"a_b_2":{"type":"string"},"a-b":{"type":"string"},"a_b":{"type":"string"},"a b":{"type":"string"},"a--b":{"type":"string"}}}`, "uniq_pkg")
		defer delete(src)
		expect_contains(t, src, "\ta_b:", "\ta_b_2:", "\ta_b_3:", "\ta_b_4:", "\ta_b_5:")
		src2 := generated(t, `{"$defs":{"Root":{"type":"object","properties":{"x":{"type":"integer"}}}},"anyOf":[{"$ref":"#/$defs/Root"},{"type":"null"}]}`, "root_retry_pkg")
		defer delete(src2)
		expect_contains(t, src2, "Root_2 :: Maybe(Root)", "Root :: struct {")
		src3 := generated(t, `{"type":"object","properties":{"o":{"type":"object","properties":{"a":{"type":"string"}},"default":{"a":"b"}},"d":{"type":"string","format":"date-time","default":"2026-01-01T00:00:00Z"}}}`, "skip_def_pkg", format_assert = true)
		defer delete(src3)
		testing.expect(t, !strings.contains(src3, "register_default"))
		src4 := generated(t, `{"$schema":"http://json-schema.org/draft-07/schema#","type":"object","properties":{"x":{"type":"string","format":"uuid"}}}`, "fmt_foreign_pkg", format_assert = true)
		defer delete(src4)
		expect_contains(t, src4, "// format: uuid", "x: Maybe(string)")
		testing.expect(t, !strings.contains(src4, "uuid.Identifier"))
	}
}

@(private = "file")
Node_Item :: union #no_nil { string, Node_Obj }

@(private = "file")
Node_Obj :: struct {
	next:  ^Node_Item               `stury:",omitempty" model:"optional,not_null"`,
	price: Maybe(model.Number_Text) `stury:",omitempty" model:"optional,not_null,>=0,<=100,multiple_of=0.1"`,
	set:   model.Fields_Set,
}

@(test)
odin_pointer_defaults_names_node_number_text_f64 :: proc(t: ^testing.T) {
	util.deadline(t)
	{
		src := generated(t, `{
			"$defs": {
				"item": {
					"anyOf": [
						{"type": "string"},
						{"type": "object", "properties": {"next": {"$ref": "#/$defs/item", "default": "leaf"}}}
					]
				}
			},
			"$ref": "#/$defs/item"
		}`, "ptr_def_pkg")
		defer delete(src)
		expect_contains(t, src, `import "base:runtime"`, `next: ^Item`, `model.register_factory(reg,`, `new_clone(`)
		testing.expect(t, !strings.contains(src, `model.register_default(reg,`))
	}
	{
		src := generated(t, `{
			"type": "object",
			"properties": {"id": {"type": "integer"}},
			"required": ["id", "x_req"],
			"patternProperties": {"^x_": {"type": "string"}},
			"additionalProperties": false
		}`, "names_pkg")
		defer delete(src)
		expect_contains(t, src, `^(?:id)$`)
		testing.expect(t, !strings.contains(src, `^(?:id|x_req)$`))
	}
	{
		src := generated(t, `{
			"type": "object",
			"properties": {
				"price": {"type": "number", "minimum": 0, "maximum": 100, "multipleOf": 0.1, "default": 1.5},
				"quarter": {"type": "number", "minimum": 0, "maximum": 100, "multipleOf": 0.25, "default": 0.5}
			}
		}`, "num_pkg")
		defer delete(src)
		expect_contains(t, src, `price: Maybe(model.Number_Text)`, `model.Number_Text{text = "1.5", value = 1.5}`, `quarter: Maybe(f64)`)
	}
	{
		reg: model.Registry
		defer model.destroy(&reg)
		ferr := model.register_factory(&reg, Node_Obj, "next", proc(a: runtime.Allocator) -> ^Node_Item {
			p, _ := new_clone(Node_Item(string("leaf")), a)
			return p
		})
		testing.expect_value(t, ferr, runtime.Allocator_Error.None)
		derr := model.register_default(&reg, Node_Obj, "price", model.Number_Text{text = "1.5", value = 1.5})
		testing.expect_value(t, derr, nil)
		m, cerr := model.compile(&reg, Node_Obj)
		testing.expect_value(t, cerr, nil)
		defer model.destroy(&m)
	}
}

// `register` has one signature whatever the schema holds, and a fragment needs no proc or import of the package's own.
@(test)
odin_register_signature_is_stable :: proc(t: ^testing.T) {
	util.deadline(t)
	plain := generated(t, `{"type": "object", "properties": {"a": {"type": "string"}}}`)
	defer delete(plain)
	judged := generated(t, `{"type": "object", "properties": {"a": {"type": "string", "not": {"const": "x"}}}}`)
	defer delete(judged)
	defaulted := generated(t, `{"type": "object", "properties": {"a": {"type": "string", "default": "x"}}}`)
	defer delete(defaulted)
	for src in ([?]string{plain, judged, defaulted}) {
		expect_contains(t, src, "register :: proc(reg: ^model.Registry) -> model.Error {\n")
		testing.expect(t, !strings.contains(src, "register_fragment ::") && !strings.contains(src, `import "core:strings"`) && !strings.contains(src, "schema."))
	}
	expect_contains(t, judged, "model.register_fragment(reg, Root_A, {")
}

@(private = "file")
Nonzero :: distinct i64

// The token literal `write_odin` emits rebuilds a schema that judges as the source schema does.
@(test)
odin_fragment_tokens_rebuild_the_schema :: proc(t: ^testing.T) {
	util.deadline(t)
	src := generated(t, `{"type": "integer", "not": {"const": 0}}`)
	defer delete(src)
	expect_contains(t, src, "Root :: distinct i64")
	reg: model.Registry
	defer model.destroy(&reg)
	if !fragment_registered(t, &reg, Nonzero, src, "Root") { return }
	m, cerr := model.compile(&reg, Nonzero)
	testing.expect_value(t, cerr, nil)
	defer model.destroy(&m)
	zero, five := Nonzero(0), Nonzero(5)
	zerr := model.validate(&m, &zero)
	testing.expectf(t, zerr != nil, "0 passed not const 0")
	model.error_destroy(zerr)
	ferr := model.validate(&m, &five)
	testing.expectf(t, ferr == nil, "5 failed not const 0: %v", ferr)
	model.error_destroy(ferr)
}

@(private = "file")
Tagged :: struct {
	user_name: string            `stury:"userName"`,
	nickname:  Maybe(string)     `stury:",omitunset" model:"optional"`,
	set:       model.Fields_Set,
	extra:     map[string]i64    `stury:",unknown"`,
}

// The wire names `write_odin` emits are read under `model.compile`'s default tag key.
@(test)
odin_tags_read_under_the_default_key :: proc(t: ^testing.T) {
	util.deadline(t)
	src := generated(t, `{
		"type": "object",
		"properties": {"userName": {"type": "string"}, "nickname": {"type": ["string", "null"]}},
		"required": ["userName"],
		"additionalProperties": {"type": "integer"}
	}`)
	defer delete(src)
	expect_contains(t, src,
		"Root :: struct {\n\tuser_name: string `stury:\"userName\"`,\n\tnickname: Maybe(string) `stury:\",omitunset\" model:\"optional\"`,\n\tset: model.Fields_Set,\n\textra: map[string]i64 `stury:\",unknown\"`,\n}\n",
	)
	m, cerr := model.compile(nil, Tagged)
	testing.expect_value(t, cerr, nil)
	defer model.destroy(&m)
	v: Tagged
	doc, derr := mock.build_text(`{"userName": "ab", "other": 7}`)
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&doc)
	lerr := model.load_document(&m, &doc, &v)
	defer model.free_value(&v, type_info_of(Tagged), context.allocator)
	testing.expectf(t, lerr == nil && v.user_name == "ab" && v.extra["other"] == 7, "%v %v", lerr, v)
}

// A wire name the tag grammar would read as a flag or a skip is escaped.
@(test)
odin_wire_names_that_read_as_flags_are_escaped :: proc(t: ^testing.T) {
	util.deadline(t)
	src := generated(t, `{"type": "object", "properties": {"Secret": {"type": "integer"}, "secret": {"type": "integer"}, "-": {"type": "integer"}}}`)
	defer delete(src)
	expect_contains(t, src, "`stury:\"Secret,", "`stury:\"\\secret,", "`stury:\"\\-,")
}

// A generation that runs out of memory says so, never as a refused keyword, and leaks nothing.
@(test)
odin_out_of_memory_is_not_a_refusal :: proc(t: ^testing.T) {
	util.deadline(t)
	for text, ti in ([?]string{
		`{"type": "string", "enum": ["ab", "cd", "x"], "pattern": "^[a-z]{2}$"}`,
		`{"$defs": {"leaf": {"type": "object", "properties": {"k": {"enum": ["a", "b", 3]}}, "required": ["k"]}},
		  "type": "object", "properties": {
		    "kind": {"enum": ["red", "green", "blue"]},
		    "one": {"oneOf": [{"type": "string"}, {"type": "integer"}]},
		    "frag": {"type": "string", "not": {"pattern": "^x"}},
		    "list": {"type": "array", "items": {"$ref": "#/$defs/leaf"}},
		    "obj": {"type": "object", "properties": {"a": {"type": "integer"}}, "additionalProperties": {"type": "string"}}},
		  "required": ["kind"]}`,
		`{"$defs": {"a0": {"anyOf": [{"not": {"$ref": "#/$defs/a1"}}, {"$ref": "#/$defs/a1"}]}, "a1": {"type": ["string", "null"]}},
		  "allOf": [{"type": "object", "properties": {"a": {"$ref": "#/$defs/a0"}, "b": {"type": "string"}}},
		    {"type": "object", "properties": {"b": {"maxLength": 10}, "c": {"enum": ["x", "y"]}}}]}`,
		`{"$defs": {"item": {"$dynamicAnchor": "t", "type": "object", "properties": {"a-b": {"type": "string"}, "a_b": {"type": "string"}, "a b": {"type": "string"}}}}, "$dynamicRef": "#t"}`,
	}) {
		c := schema_of(t, text)
		if c == nil { return }
		defer schema.destroy(c)
		if ti == 3 {
			src, nerr := gen.write_odin(c.description, "nil_pkg", allocator = mem.nil_allocator())
			_, is_oom := nerr.(runtime.Allocator_Error)
			testing.expectf(t, src == "" && is_oom, "nil_allocator expected OOM, got src=%q err=%v", src, nerr)
		}
		Run :: struct { t: ^testing.T, d: ^rules.Description }
		run := Run{t, c.description}
		sw := util.sweep_failures(proc(data: rawptr, a: runtime.Allocator) {
			r := (^Run)(data)
			src, err := gen.write_odin(r.d, "gen", allocator = a)
			ge, refused := err.(gen.Gen_Error)
			testing.expectf(r.t, !refused, "refused %q", ge.operand)
			if err == nil { delete(src, a) } else { gen.error_destroy(err, a) }
		}, &run)
		testing.expectf(t, sw.refused > 0 && sw.bad == 0, "%d runs, %d refused, first leak at %d", sw.runs, sw.refused, sw.first_bad)
	}
}

@(private = "file")
Asserted :: distinct string

// Under `format_assert`, or under the format-assertion dialect, the fragment's formats assert as the type's own do:
// `not: {format: email}` holds for an ipv4.
@(test)
odin_fragment_asserts_formats_as_the_schema_does :: proc(t: ^testing.T) {
	util.deadline(t)
	BODY :: `"type":"object","properties":{"e":{"type":"string","format":"ipv4","not":{"format":"email"}}},"required":["e"]}`
	DIALECT :: `{"$schema":"` + schema.DIALECT_URI + `",`
	for text, j in ([?]string{"{" + BODY, DIALECT + BODY}) {
		src := generated(t, text, format_assert = j == 0)
		defer delete(src)
		expect_contains(t, src, "e: Root_E `model:\"format=ipv4\"`,")
		reg: model.Registry
		defer model.destroy(&reg)
		if !fragment_registered(t, &reg, Asserted, src, "Root_E") { continue }
		m, cerr := model.compile(&reg, Asserted)
		testing.expect_value(t, cerr, nil)
		defer model.destroy(&m)
		ip, mail := Asserted("1.2.3.4"), Asserted("a@b.example")
		ierr := model.validate(&m, &ip)
		testing.expectf(t, ierr == nil, "schema %d: an ipv4 failed not format email: %v", j, ierr)
		model.error_destroy(ierr)
		merr := model.validate(&m, &mail)
		testing.expectf(t, merr != nil, "schema %d: an email passed not format email", j)
		model.error_destroy(merr)
	}
}

// A generated package named after a package it links fails to build, so every such name is refused.
@(test)
odin_package_names_of_linked_packages_are_refused :: proc(t: ^testing.T) {
	util.deadline(t)
	text := `{"type": "string"}`
	for name in ([?]string{"edit", "encoding_hex", "typed", "check", "container_xar", "diff", "css", "model", "rules", "time", "uuid", "runtime", "schema", "struct", "android", "base_sort", "docbuf", "sys_wasi"}) {
		err := refusal(t, text, name)
		testing.expectf(t, err.kind == .Bad_Option, "package %q gave %v", name, err.kind)
		gen.error_destroy(err)
	}
	src := generated(t, text, "my_types")
	defer delete(src)
	expect_contains(t, src, "package my_types\n")
}

// Bytes that are no UTF-8 in a default, a pattern or a description still make valid Odin source, and a literal keeps
// them byte for byte.
@(test)
odin_source_is_utf8_for_any_bytes :: proc(t: ^testing.T) {
	util.deadline(t)
	c := schema_of(t, `{"type": "object", "properties": {"a": {"type": "string", "default": "x", "description": "d"}, "b": {"type": "string", "pattern": "p"}}}`)
	if c == nil { return }
	defer schema.destroy(c)
	d := c.description
	o := d.objects[d.nodes[d.root].object]
	for m in o.members {
		n := &d.nodes[m.node]
		if m.name == "a" {
			n.default_of = rules.Value(string("\xff\xfe"))
			n.description = "bad \xc3 byte"
		} else {
			n.rules.pattern = "^\xe2\x28$"
		}
	}
	src, err := gen.write_odin(d, "bytes_pkg")
	defer delete(src)
	testing.expectf(t, err == nil, "write_odin failed: %v", err)
	testing.expectf(t, utf8.valid_string(src), "the source is no UTF-8:\n%s", src)
	expect_contains(t, src, `"\xff\xfe"`, `\xc3`)
}

@(private = "file")
peak_of :: proc(t: ^testing.T, text: string) -> (peak: i64, total: i64) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	src := generated(t, text, allocator = mem.tracking_allocator(&track))
	delete(src, mem.tracking_allocator(&track))
	return track.peak_memory_allocated, track.total_memory_allocated
}

@(private = "file")
wide_fragments :: proc(k: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"type":"object","properties":{`)
	for i in 0 ..< k {
		if i > 0 { strings.write_byte(&b, ',') }
		strings.write_string(&b, `"m`)
		strings.write_int(&b, i)
		strings.write_string(&b, `":{"type":"string","not":{"pattern":"^x`)
		strings.write_int(&b, i)
		strings.write_string(&b, `"}}`)
	}
	strings.write_string(&b, `}}`)
	return strings.to_string(b)
}

// The memory of a generation grows with the number of fragments, not with its square.
@(test)
odin_wide_fragments_memory_is_linear :: proc(t: ^testing.T) {
	util.deadline(t)
	small, _ := peak_of(t, wide_fragments(500))
	large, _ := peak_of(t, wide_fragments(1000))
	testing.expectf(t, f64(large) < 2.6 * f64(small), "peak %d B at 500 fragments, %d B at 1000", small, large)
}

@(private = "file")
nullable_chain :: proc(n: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"type":"object","properties":{"a":{"$ref":"#/$defs/a0"}},"$defs":{`)
	for i in 0 ..< n {
		strings.write_string(&b, `"a`)
		strings.write_int(&b, i)
		strings.write_string(&b, `":{"anyOf":[{"not":{"$ref":"#/$defs/a`)
		strings.write_int(&b, i + 1)
		strings.write_string(&b, `"}},{"$ref":"#/$defs/a`)
		strings.write_int(&b, i + 1)
		strings.write_string(&b, `"}]},`)
	}
	strings.write_string(&b, `"a`)
	strings.write_int(&b, n)
	strings.write_string(&b, `":{"type":["string","null"]}}}`)
	return strings.to_string(b)
}

// Whether a member takes null is settled once per node: a chain of `anyOf` and `not` costs memory linear in its length.
@(test)
odin_takes_null_chain_is_linear :: proc(t: ^testing.T) {
	util.deadline(t)
	_, short := peak_of(t, nullable_chain(8))
	_, long := peak_of(t, nullable_chain(16))
	testing.expectf(t, f64(long) < 3 * f64(short), "allocated %d B for a chain of 8, %d B for 16", short, long)
}

@(private = "file")
joined_objects :: proc(m: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"allOf":[`)
	for side in 0 ..< 2 {
		strings.write_string(&b, `,{"type":"object","properties":{` if side > 0 else `{"type":"object","properties":{`)
		for i in 0 ..< m {
			if i > 0 { strings.write_byte(&b, ',') }
			strings.write_string(&b, `"m`)
			strings.write_int(&b, i)
			strings.write_string(&b, `":{"type":"string"}` if side == 0 else `":{"maxLength":5}`)
		}
		strings.write_string(&b, `}}`)
	}
	strings.write_string(&b, `]}`)
	return strings.to_string(b)
}

@(private = "file")
instructions_of :: proc(t: ^testing.T, text: string) -> (u64, bool) {
	c := schema_of(t, text)
	if c == nil { return 0, false }
	defer schema.destroy(c)
	before, ok := util.thread_instructions()
	src, err := gen.write_odin(c.description, "joined")
	after, _ := util.thread_instructions()
	testing.expectf(t, err == nil, "write_odin failed: %v", err)
	delete(src)
	return after - before, ok
}

// Joining the members of `allOf` objects costs work linear in their number.
@(test)
odin_joined_object_is_linear :: proc(t: ^testing.T) {
	util.deadline(t)
	small, counted := instructions_of(t, joined_objects(2000))
	large, _ := instructions_of(t, joined_objects(4000))
	if !counted { return }
	testing.expectf(t, f64(large) < 2.6 * f64(small), "%d instructions for 2000 members, %d for 4000", small, large)
}

@(private = "file")
Hyphen_Obj :: struct {
	user_id: Maybe(string)     `stury:"user-id,omitempty" model:"optional,not_null"`,
	set:     model.Fields_Set,
	extra:   map[string]string `stury:",unknown"`,
}

// `names_node` must not emit `\-` outside a character class, which is invalid in ECMA `/u` regexes.
@(test)
odin_names_node_ecma_hyphen_escape :: proc(t: ^testing.T) {
	util.deadline(t)
	src := generated(t, `{
		"type": "object",
		"properties": {"user-id": {"type": "string"}},
		"patternProperties": {"^x-": {"type": "string"}},
		"additionalProperties": false
	}`, "hyphen_pkg")
	defer delete(src)
	expect_contains(t, src, `^(?:user-id)$|(?:^x-)`)
	testing.expect(t, !strings.contains(src, `\-`))

	reg: model.Registry
	defer model.destroy(&reg)
	if !fragment_registered(t, &reg, Hyphen_Obj, src, "Root") { return }
	m, cerr := model.compile(&reg, Hyphen_Obj)
	testing.expect_value(t, cerr, nil)
	defer model.destroy(&m)

	ok_doc, ok_derr := mock.build_text(`{"user-id": "u1", "x-tag": "v"}`)
	testing.expect_value(t, ok_derr, nil)
	defer tape.destroy(&ok_doc)
	ok_val: Hyphen_Obj
	defer model.free_value(&ok_val, type_info_of(Hyphen_Obj), context.allocator)
	lerr := model.load_document(&m, &ok_doc, &ok_val)
	testing.expectf(t, lerr == nil, "valid hyphenated object failed: %v", lerr)
	model.error_destroy(lerr)

	bad_doc, bad_derr := mock.build_text(`{"other": "v"}`)
	testing.expect_value(t, bad_derr, nil)
	defer tape.destroy(&bad_doc)
	bad_val: Hyphen_Obj
	defer model.free_value(&bad_val, type_info_of(Hyphen_Obj), context.allocator)
	berr := model.load_document(&m, &bad_doc, &bad_val)
	testing.expectf(t, berr != nil, "disallowed extra key passed")
	model.error_destroy(berr)

	hit := generated(t, `{"type":"object","properties":{"a":{"type":"string"}},"patternProperties":{"^a$":{"minLength":5}},"additionalProperties":false}`, "pat_hit_pkg")
	defer delete(hit)
	expect_contains(t, hit, `"patternProperties"`, `"^a$"`, `"minLength"`)
	testing.expect(t, !strings.contains(hit, `"propertyNames"`))
}

// `step_arms` preserves `not`/`if` arms and judges arm nullability with `takes_null` instead of `.Null in arm.kinds`.
@(test)
odin_step_arms_not_and_enum_nullability :: proc(t: ^testing.T) {
	util.deadline(t)
	{
		src := generated(t, `{"anyOf": [{"not": {"const": 0}}, {"type": "string"}]}`, "not_arm_pkg")
		defer delete(src)
		testing.expectf(t, !strings.contains(src, "Root :: rules.Value"), "anyOf with not collapsed to rules.Value:\n%s", src)
		expect_contains(t, src, "model.register_fragment(reg, Root_1,", `model.register_union(reg, {Root, .First_Match, ""}) or_return`)
	}
	for dup in ([?]string{`{"anyOf":[{"type":"string"},{"type":"string"}]}`, `{"anyOf":[{"type":"null"},{"type":"string"},{"type":"string"}]}`}) {
		src := generated(t, dup, "dup_arm_pkg")
		defer delete(src)
		testing.expect(t, !strings.contains(src, "register_union"))
	}
	for big in ([?]string{`{"type":"number","enum":[1e300]}`, `{"type":"integer","enum":[9223372036854775808]}`}) {
		src := generated(t, big, "big_enum_pkg")
		defer delete(src)
		expect_contains(t, src, "model.Number_Text")
		testing.expect(t, !strings.contains(src, "distinct i64"))
	}
	{
		src := generated(t, `{"anyOf": [{"enum": ["a", "b"]}, {"type": "integer"}]}`, "enum_any_pkg")
		defer delete(src)
		expect_contains(t, src, "Root :: union #no_nil {Root_1, i64}")
	}
	{
		src := generated(t, `{"oneOf": [{"enum": ["a"]}, {"enum": ["b"]}]}`, "enum_one_pkg")
		defer delete(src)
		expect_contains(t, src, "Root :: union #no_nil {Root_1, Root_2}", "model.register_union(reg, {Root, .One_Match, \"\"})")
	}
	{
		err := refusal(t, `{"oneOf": [{"enum": ["a", null]}, {"enum": ["b", null]}]}`, "null_one_pkg")
		testing.expect_value(t, err.kind, gen.Error_Kind.Unsupported)
		testing.expect_value(t, err.operand, "oneOf")
		gen.error_destroy(err)
	}
	{
		src := generated(t, `{"type": "object", "properties": {"x": {"enum": ["a", null], "const": "a"}}}`, "enum_const_pkg")
		defer delete(src)
		expect_contains(t, src, `model:"optional,not_null"`)
		testing.expect(t, !strings.contains(src, "omitunset"))
	}
}

// `allOf` merges `propertyNames`, `patternProperties`, and `dependentRequired` across branches instead of overwriting.
@(test)
odin_allof_merges_object_keys_patterns_and_dependents :: proc(t: ^testing.T) {
	util.deadline(t)
	{
		src := generated(t, `{
			"allOf": [
				{"type": "object", "propertyNames": {"minLength": 2}, "patternProperties": {"^a_": {"type": "string"}}, "dependentRequired": {"a": ["b"]}},
				{"type": "object", "propertyNames": {"maxLength": 8}, "patternProperties": {"^b_": {"type": "integer"}}, "dependentRequired": {"c": ["d"]}}
			]
		}`, "allof_obj_pkg")
		defer delete(src)
		expect_contains(t, src, `"^a_"`, `"^b_"`, `"minLength"`, `"maxLength"`, `"dependentRequired"`, `"b"`, `"d"`)
	}
	{
		err := refusal(t, `{
			"allOf": [
				{"type": "object", "patternProperties": {"^x_": {"type": "string"}}},
				{"type": "object", "additionalProperties": false}
			]
		}`, "allof_add_pkg")
		testing.expect_value(t, err.kind, gen.Error_Kind.Unsupported)
		testing.expect_value(t, err.operand, "additionalProperties")
		gen.error_destroy(err)
	}
}

@(private = "file")
Ws_Pattern :: distinct string

// Patterns with leading or trailing whitespace route through `register_fragment` so `model`'s tag trimmer keeps them exact.
@(test)
odin_whitespace_pattern_uses_fragment :: proc(t: ^testing.T) {
	util.deadline(t)
	src := generated(t, `{"type": "string", "pattern": " a "}`, "ws_pat_pkg")
	defer delete(src)
	expect_contains(t, src, "Root :: distinct string", `model.register_fragment(reg, Root,`, `" a "`)
	testing.expect(t, !strings.contains(src, `pattern= a `))

	reg: model.Registry
	defer model.destroy(&reg)
	if !fragment_registered(t, &reg, Ws_Pattern, src, "Root") { return }
	m, cerr := model.compile(&reg, Ws_Pattern)
	testing.expect_value(t, cerr, nil)
	defer model.destroy(&m)

	good, bad := Ws_Pattern(" a "), Ws_Pattern("a")
	gerr := model.validate(&m, &good)
	testing.expectf(t, gerr == nil, `" a " failed pattern " a ": %v`, gerr)
	model.error_destroy(gerr)
	berr := model.validate(&m, &bad)
	testing.expectf(t, berr != nil, `"a" passed pattern " a "`)
	model.error_destroy(berr)
}

// Reusing a judged `$defs` scalar across struct fields and arrays preserves its tag rules on every use.
@(test)
odin_ref_judged_preserves_scalar_rules_on_reuse :: proc(t: ^testing.T) {
	util.deadline(t)
	src := generated(t, `{
		"$defs": {
			"tag": {"type": "string", "minLength": 2, "not": {"const": "xx"}}
		},
		"type": "object",
		"properties": {
			"first": {"$ref": "#/$defs/tag"},
			"second": {"$ref": "#/$defs/tag"},
			"list": {"type": "array", "items": {"$ref": "#/$defs/tag"}}
		}
	}`, "ref_judged_pkg")
	defer delete(src)
	expect_contains(t, src,
		"first: Maybe(Tag) `stury:\",omitempty\" model:\"optional,not_null,len>=2\"`,",
		"second: Maybe(Tag) `stury:\",omitempty\" model:\"optional,not_null,len>=2\"`,",
		"model.register_type(reg, {Tag, \"len>=2\"}) or_return",
	)
}

@(test)
odin_default_package_name_sanitizes_stems :: proc(t: ^testing.T) {
	util.deadline(t)
	cases := [?][2]string {
		{"schema", "schema_types"},
		{"model", "model_types"},
		{"time", "time_types"},
		{"map", "map_types"},
		{"123", "pkg_123"},
		{"foo@bar", "foo_bar"},
		{"user", "user"},
		{"UserProfile", "user_profile"},
		{"___", "schema_types"},
		{"", "schema_types"},
		{"--foo..bar--", "foo_bar"},
	}
	c := schema_of(t, `{"type":"object","properties":{"id":{"type":"integer"}}}`)
	if c == nil { return }
	defer schema.destroy(c)
	for tc in cases {
		got, err := gen.default_package_name(tc[0])
		testing.expect_value(t, err, runtime.Allocator_Error.None)
		testing.expectf(t, got == tc[1], "default_package_name(%q) = %q, want %q", tc[0], got, tc[1])
		// Every sanitized default name must be accepted by `write_odin`.
		src, werr := gen.write_odin(c.description, got)
		testing.expectf(t, werr == nil, "write_odin rejected sanitized name %q: %v", got, werr)
		delete(src)
		delete(got)
	}
	// Explicit `write_odin` still refuses colliding/invalid names directly.
	_, bad_err := gen.write_odin(c.description, "schema")
	ge, is_ge := bad_err.(gen.Gen_Error)
	testing.expect(t, is_ge && ge.kind == .Bad_Option)
	gen.error_destroy(bad_err)
}
