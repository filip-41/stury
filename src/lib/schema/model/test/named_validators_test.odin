// Named validators: registration, typed forms, schema round trip and the failures they report.
package model_test

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/schema/model"
import "stury:lib/schema/rules"
import "stury:testkit/mock"
import "stury:testkit/util"

@(test)
register_named_validator_any_takes_a_raw_validator :: proc(t: ^testing.T) {
	util.deadline(t)
	vr: model.Validator_Registry
	model.validator_registry_init(&vr)
	defer model.validator_registry_destroy(&vr)
	raw :: proc(value: any, r: ^model.Report, data: rawptr) { model.fail(r, "always") }
	testing.expect_value(t, model.register_named_validator_any(&vr, "raw", raw), nil)
	testing.expect(t, "raw" in vr.entries && vr.entries["raw"].fn != nil)
	testing.expect_value(t, model.register_named_validator_any(&vr, "bad name!", raw), runtime.Allocator_Error.Invalid_Argument)
	testing.expect_value(t, model.register_named_validator_any(&vr, "none", nil), runtime.Allocator_Error.Invalid_Argument)
}

@(private = "file")
check_non_empty_trim :: proc(s: string, r: ^model.Report) {
	if len(strings.trim_space(s)) == 0 {
		model.fail(r, "must contain non-whitespace characters")
	}
}

@(private = "file")
check_corp_email :: proc(s: string, r: ^model.Report) {
	if !strings.has_suffix(s, "@corp.example") {
		model.fail(r, "email must belong to @corp.example")
	}
}

@(private = "file")
check_even_i64 :: proc(n: i64, r: ^model.Report) {
	if n % 2 != 0 {
		model.fail(r, "must be even")
	}
}

@(test)
named_validators_compile_load_validate_patch_and_missing_refusal :: proc(t: ^testing.T) {
	util.deadline(t)
	Member :: struct {
		name:  string `model:"validate=non_empty_trim"`,
		email: string `model:"format=email,validator=corp_email"`,
		quota: i64    `model:">=0,validate=even_number"`,
		set:   model.Fields_Set,
	}

	{
		vr_partial: model.Validator_Registry
		defer model.destroy(&vr_partial)
		testing.expect_value(t, model.register_named_validator(&vr_partial, "non_empty_trim", string, check_non_empty_trim), nil)

		_, cerr := model.compile_with_opts(nil, Member, {validators = &vr_partial})
		me, is_me := cerr.(model.Model_Error)
		testing.expect(t, is_me)
		testing.expect_value(t, me.kind, model.Error_Kind.Missing_Validator)
		testing.expect_value(t, me.want.text, "corp_email")
	}

	{
		vr: model.Validator_Registry
		defer model.destroy(&vr)
		testing.expect_value(t, model.register_named_validator(&vr, "non_empty_trim", string, check_non_empty_trim), runtime.Allocator_Error.None)
		testing.expect_value(t, model.register_named_validator(&vr, "corp_email", string, check_corp_email), runtime.Allocator_Error.None)
		testing.expect_value(t, model.register_named_validator(&vr, "even_number", i64, check_even_i64), runtime.Allocator_Error.None)

		m, cerr := model.compile_with_opts(nil, Member, {validators = &vr})
		defer model.destroy(&m)
		testing.expect_value(t, cerr, nil)

		ok_m: Member
		defer model.free_value(&ok_m, type_info_of(Member), context.allocator)
		testing.expect_value(t, both_load(t, &m, `{"name":"Ada","email":"ada@corp.example","quota":10}`, &ok_m), nil)
		testing.expect(t, ok_m.name == "Ada" && ok_m.email == "ada@corp.example" && ok_m.quota == 10)

		sink: model.Sink
		defer model.destroy(&sink)
		bad_m: Member
		defer model.free_value(&bad_m, type_info_of(Member), context.allocator)
		lerr := stream_load(&m, `{"name":"   ","email":"ada@other.org","quota":7}`, &bad_m, &sink)
		defer model.error_destroy(lerr)
		expect_kind(t, lerr, .Custom)
		testing.expect_value(t, len(sink.entries), 3)

		prob, perr := model.problem(sink.entries[:], "Validation Failed", 422)
		defer model.problem_destroy(prob)
		testing.expect_value(t, perr, runtime.Allocator_Error.None)
		testing.expect_value(t, prob.errors[0].pointer, "/name")
		testing.expect_value(t, prob.errors[0].code, "custom")
		testing.expect_value(t, prob.errors[0].message, "must contain non-whitespace characters")
		testing.expect_value(t, prob.errors[1].pointer, "/email")
		testing.expect_value(t, prob.errors[1].message, "email must belong to @corp.example")
		testing.expect_value(t, prob.errors[2].pointer, "/quota")
		testing.expect_value(t, prob.errors[2].message, "must be even")

		patch_err := model.patch(&m, &ok_m, transmute([]u8)string(`{"email":"bob@gmail.com"}`), &mock.FMT, &mock.READS)
		defer model.error_destroy(patch_err)
		expect_kind(t, patch_err, .Custom)
		testing.expect_value(t, ok_m.email, "ada@corp.example")

		testing.expect_value(t, model.patch(&m, &ok_m, transmute([]u8)string(`{"email":"grace@corp.example","quota":12}`), &mock.FMT, &mock.READS), nil)
		testing.expect(t, ok_m.email == "grace@corp.example" && ok_m.quota == 12)
	}

	{
		m, cerr := model.compile_with_opts(nil, Member, {defer_validators = true})
		defer model.destroy(&m)
		testing.expect_value(t, cerr, nil)

		out1: Member
		defer model.free_value(&out1, type_info_of(Member), context.allocator)
		err_miss := stream_load(&m, `{"name":"Ada","email":"ada@corp.example","quota":4}`, &out1)
		defer model.error_destroy(err_miss)
		me, is_me := err_miss.(model.Model_Error)
		testing.expect(t, is_me && me.kind == .Missing_Validator)

		vr: model.Validator_Registry
		defer model.destroy(&vr)
		testing.expect_value(t, model.register_named_validator(&vr, "non_empty_trim", string, check_non_empty_trim), nil)
		testing.expect_value(t, model.register_named_validator(&vr, "corp_email", string, check_corp_email), nil)
		testing.expect_value(t, model.register_named_validator(&vr, "even_number", i64, check_even_i64), nil)

		testing.expect_value(t, both_load(t, &m, `{"name":"Ada","email":"ada@corp.example","quota":4}`, &out1, opts = {validators = &vr}), nil)
		testing.expect_value(t, model.validate(&m, &out1, opts = {validators = &vr}), nil)

		verr := model.validate(&m, &out1)
		defer model.error_destroy(verr)
		vme, is_vme := verr.(model.Model_Error)
		testing.expect(t, is_vme && vme.kind == .Missing_Validator)
	}
}

@(test)
named_validators_x_stury_validators_schema_roundtrip :: proc(t: ^testing.T) {
	util.deadline(t)
	Contact :: struct {
		label: string `model:"validate=non_empty_trim"`,
		email: string `model:"validator=corp_email"`,
	}
	Team :: struct {
		lead:    Contact,
		members: []Contact,
	}

	vr: model.Validator_Registry
	defer model.destroy(&vr)
	testing.expect_value(t, model.register_named_validator(&vr, "non_empty_trim", string, check_non_empty_trim), nil)
	testing.expect_value(t, model.register_named_validator(&vr, "corp_email", string, check_corp_email), nil)

	m, cerr := model.compile_with_opts(nil, Team, {validators = &vr})
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	schema_doc, serr := model.schema_document(&m, .Load)
	defer tape.destroy(&schema_doc)
	testing.expect_value(t, serr, nil)
	schema_str := mock.text_of(&schema_doc, context.temp_allocator)
	testing.expect(t, strings.contains(schema_str, `"x-stury-validators"`))
	testing.expect(t, strings.contains(schema_str, `"non_empty_trim"`))
	testing.expect(t, strings.contains(schema_str, `"corp_email"`))

	sdoc := built(t, schema_str)
	defer tape.destroy(&sdoc)

	sv, eerr := model.extract_schema_validators(&sdoc)
	defer model.destroy(&sv)
	testing.expect_value(t, eerr, nil)
	testing.expect(t, len(sv.bindings) >= 4)

	doc := built(t, `{"lead":{"label":"Boss","email":"boss@corp.example"},"members":[{"label":"   ","email":"x@external.io"}]}`)
	defer tape.destroy(&doc)

	sink: model.Sink
	defer model.destroy(&sink)
	verr := model.validate_schema_validators(&doc, &sv, &vr, &sink)
	defer model.error_destroy(verr)
	expect_kind(t, verr, .Custom)
	testing.expect_value(t, len(sink.entries), 2)
	testing.expect_value(t, sink.entries[0].pointer, "/members/0/label")
	testing.expect_value(t, sink.entries[1].pointer, "/members/0/email")

	Plain_User :: struct {
		name:  string,
		email: string,
	}
	ext_sdoc := built(t, `{
		"type": "object",
		"properties": {
			"name":  {"type": "string", "x-stury-validators": ["non_empty_trim"]},
			"email": {"type": "string", "x-stury-validators": ["corp_email"]}
		}
	}`)
	defer tape.destroy(&ext_sdoc)

	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register_schema_validators(&reg, Plain_User, &ext_sdoc), nil)

	pm, pcerr := model.compile_with_opts(&reg, Plain_User, {validators = &vr})
	defer model.destroy(&pm)
	testing.expect_value(t, pcerr, nil)

	u: Plain_User
	defer model.free_value(&u, type_info_of(Plain_User), context.allocator)
	bad_lerr := stream_load(&pm, `{"name":"Ada","email":"ada@nope.com"}`, &u)
	defer model.error_destroy(bad_lerr)
	expect_kind(t, bad_lerr, .Custom)
	testing.expect_value(t, both_load(t, &pm, `{"name":"Ada","email":"ada@corp.example"}`, &u), nil)

	for bad_schema in ([]string{
		`{"type":"object","properties":{"x":{"type":"string","x-stury-validators":"not_an_array"}}}`,
		`{"type":"object","properties":{"x":{"type":"string","x-stury-validators":[123]}}}`,
		`{"type":"object","properties":{"x":{"type":"string","x-stury-validators":["bad name!"]}}}`,
	}) {
		bsdoc := built(t, bad_schema)
		defer tape.destroy(&bsdoc)
		_, bverr := model.extract_schema_validators(&bsdoc)
		defer model.error_destroy(bverr)
		bme, is_bme := bverr.(model.Model_Error)
		testing.expect(t, is_bme && bme.kind == .Bad_Tag)
	}

	Sku :: distinct string
	Order :: struct {
		sku: Sku,
	}
	check_sku :: proc(s: string, r: ^model.Report) {
		if !strings.has_prefix(s, "SKU-") { model.fail(r, "must start with SKU-") }
	}
	reg_sku: model.Registry
	defer model.destroy(&reg_sku)
	testing.expect_value(t, model.register_named_validator(&reg_sku, "sku_prefix", string, check_sku), nil)
	testing.expect_value(t, model.register(&reg_sku, model.Type_Rule{Sku, "validate=sku_prefix"}), nil)

	om, ocerr := model.compile(&reg_sku, Order)
	defer model.destroy(&om)
	testing.expect_value(t, ocerr, nil)

	ord: Order
	defer model.free_value(&ord, type_info_of(Order), context.allocator)
	bad_oerr := stream_load(&om, `{"sku":"BAD-1"}`, &ord)
	defer model.error_destroy(bad_oerr)
	expect_kind(t, bad_oerr, .Custom)
	testing.expect_value(t, both_load(t, &om, `{"sku":"SKU-42"}`, &ord), nil)
	testing.expect_value(t, string(ord.sku), "SKU-42")
}

@(test)
merged_field_and_type_validators_in_deep_schema :: proc(t: ^testing.T) {
	util.deadline(t)

	Corp_Code :: distinct string
	Record :: struct {
		code: Corp_Code `model:"validate=non_empty_trim"`,
	}

	vr: model.Validator_Registry
	defer model.destroy(&vr)
	testing.expect_value(t, model.register_named_validator(&vr, "non_empty_trim", string, check_non_empty_trim), nil)
	testing.expect_value(t, model.register_named_validator(&vr, "corp_email", string, check_corp_email), nil)

	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, model.Type_Rule{Corp_Code, "validate=corp_email"}), nil)

	m, cerr := model.compile_with_opts(&reg, Record, {validators = &vr})
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	schema_doc, serr := model.schema_document(&m, .Load)
	defer tape.destroy(&schema_doc)
	testing.expect_value(t, serr, nil)
	sstr := mock.text_of(&schema_doc, context.temp_allocator)
	testing.expect(t, strings.contains(sstr, `"non_empty_trim"`))
	testing.expect(t, strings.contains(sstr, `"corp_email"`))

	sdoc := built(t, sstr)
	defer tape.destroy(&sdoc)
	sv, eerr := model.extract_schema_validators(&sdoc)
	defer model.destroy(&sv)
	testing.expect_value(t, eerr, nil)
	testing.expect_value(t, len(sv.bindings), 1)
	testing.expect_value(t, sv.bindings[0].pointer, "/code")
	testing.expect_value(t, len(sv.bindings[0].validators), 2)

	DEPTH :: 256
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	for _ in 0 ..< DEPTH { strings.write_string(&b, `{"type":"object","properties":{"n":`) }
	strings.write_string(&b, `{"type":"string","x-stury-validators":["non_empty_trim"]}`)
	for _ in 0 ..< DEPTH { strings.write_string(&b, `}}`) }

	deep_doc := built(t, strings.to_string(b), opts = {budget = {depth = 1024}})
	defer tape.destroy(&deep_doc)

	deep_sv, deerr := model.extract_schema_validators(&deep_doc)
	defer model.destroy(&deep_sv)
	testing.expect_value(t, deerr, nil)
	testing.expect_value(t, len(deep_sv.bindings), 1)
	testing.expect_value(t, len(deep_sv.bindings[0].validators), 1)
	testing.expect_value(t, deep_sv.bindings[0].validators[0], "non_empty_trim")
}

@(private = "file")
always_fails :: proc(val: rules.Value, r: ^model.Report, data: rawptr) {
	model.fail(r, "value validator ran")
}

@(test)
value_only_validator_runs_on_typed_loads :: proc(t: ^testing.T) {
	util.deadline(t)
	Rec :: struct {
		s: string `model:"validate=vonly"`,
		n: u16    `model:"validate=vonly"`,
	}
	vr: model.Validator_Registry
	defer model.destroy(&vr)
	testing.expect_value(t, model.register_named_validator_value(&vr, "vonly", always_fails), nil)
	m, cerr := model.compile_with_opts(nil, Rec, {validators = &vr})
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	for path in Load_Path {
		sink: model.Sink
		defer model.destroy(&sink)
		out: Rec
		defer model.free_value(&out, type_info_of(Rec), context.allocator)
		err := load_by(path, &m, `{"s":"x","n":4}`, &out, &sink)
		defer model.error_destroy(err)
		expect_kind(t, err, .Custom)
		testing.expect_value(t, len(sink.entries), 2)
	}
	v := Rec{s = "x", n = 4}
	verr := model.validate(&m, &v)
	defer model.error_destroy(verr)
	expect_kind(t, verr, .Custom)
}

@(private = "file")
Sku :: distinct string

@(private = "file")
non_zero_u32 :: proc(v: u32, r: ^model.Report) {
	if v == 0 { model.fail(r, "zero") }
}

@(private = "file")
short_sku :: proc(v: Sku, r: ^model.Report) {
	if len(v) > 3 { model.fail(r, "long") }
}

@(private = "file")
signed_byte :: proc(v: i8, r: ^model.Report) {
	if v < 0 { model.fail(r, "negative") }
}

@(test)
typed_validators_of_any_scalar_type_run_on_documents :: proc(t: ^testing.T) {
	util.deadline(t)
	vr: model.Validator_Registry
	defer model.destroy(&vr)
	testing.expect_value(t, model.register_named_validator(&vr, "nonzero", u32, non_zero_u32), nil)
	testing.expect_value(t, model.register_named_validator(&vr, "short", Sku, short_sku), nil)
	testing.expect_value(t, model.register_named_validator(&vr, "signed", i8, signed_byte), nil)
	sv := model.Schema_Validators{bindings = {
		{pointer = "/n", validators = {"nonzero"}},
		{pointer = "/sku", validators = {"short"}},
		{pointer = "/b", validators = {"signed"}},
	}}

	cases := [?]struct { text: string, failures: int }{
		{`{"n":5,"sku":"abc","b":0}`, 0},
		{`{"n":0,"sku":"abc","b":1}`, 1},
		{`{"n":5,"sku":"abcdef","b":1}`, 1},
		{`{"n":5,"sku":"abc","b":-1}`, 1},
		{`{"n":0,"sku":"abcdef","b":-1}`, 3},
	}
	for c in cases {
		doc := built(t, c.text)
		defer tape.destroy(&doc)
		sink: model.Sink
		defer model.destroy(&sink)
		err := model.validate_schema_validators(&doc, &sv, &vr, &sink)
		defer model.error_destroy(err)
		testing.expect_value(t, len(sink.entries), c.failures)
		for e in sink.entries { testing.expect(t, e.kind == .Custom) }
	}
}

@(private = "file")
passes_string :: proc(v: string, r: ^model.Report) {}

@(private = "file")
rejects_string :: proc(v: string, r: ^model.Report) {
	model.fail(r, "rejected by the load registry")
}

@(test)
load_registry_overrides_the_validator_the_plan_resolved :: proc(t: ^testing.T) {
	util.deadline(t)
	Rec :: struct {
		s: string `model:"validate=v"`,
	}
	compiled: model.Validator_Registry
	defer model.destroy(&compiled)
	testing.expect_value(t, model.register_named_validator(&compiled, "v", string, passes_string), nil)
	override: model.Validator_Registry
	defer model.destroy(&override)
	testing.expect_value(t, model.register_named_validator(&override, "v", string, rejects_string), nil)
	m, cerr := model.compile_with_opts(nil, Rec, {validators = &compiled})
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	for path in Load_Path {
		out: Rec
		defer model.free_value(&out, type_info_of(Rec), context.allocator)
		plain := load_by(path, &m, `{"s":"x"}`, &out)
		testing.expectf(t, plain == nil, "%v without an override: %v", path, plain)
		sink: model.Sink
		defer model.destroy(&sink)
		out2: Rec
		defer model.free_value(&out2, type_info_of(Rec), context.allocator)
		err := load_by(path, &m, `{"s":"x"}`, &out2, &sink, model.Load_Opts{validators = &override})
		defer model.error_destroy(err)
		expect_kind(t, err, .Custom)
	}
	v := Rec{s = "x"}
	verr := model.validate(&m, &v, opts = model.Load_Opts{validators = &override})
	defer model.error_destroy(verr)
	expect_kind(t, verr, .Custom)
}

@(private = "file")
fails_after ::proc(v: string, r: ^model.Report) {
	model.fail(r, "after failed")
}

@(test)
missing_validator_keeps_the_other_failures_of_the_value :: proc(t: ^testing.T) {
	util.deadline(t)
	Rec :: struct {
		s: string `model:"validate=nope"`,
	}
	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Rec, "s", fails_after), nil)
	m, cerr := model.compile_with_opts(&reg, Rec, {defer_validators = true})
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	for path in Load_Path {
		sink: model.Sink
		defer model.destroy(&sink)
		out: Rec
		defer model.free_value(&out, type_info_of(Rec), context.allocator)
		err := load_by(path, &m, `{"s":"x"}`, &out, &sink)
		defer model.error_destroy(err)
		expect_kind(t, err, .Custom)
		testing.expect_value(t, len(sink.entries), 2)
		missing, custom := 0, 0
		for e in sink.entries {
			if e.kind == .Missing_Validator { missing += 1 }
			if e.kind == .Custom { custom += 1 }
		}
		testing.expectf(t, missing == 1 && custom == 1, "%v: %d missing, %d custom", path, missing, custom)
	}
}

@(private = "file")
fails_string :: proc(v: string, r: ^model.Report) {
	model.fail(r, "rejected")
}

@(test)
ref_tails_are_decoded_before_a_definition_is_looked_up :: proc(t: ^testing.T) {
	util.deadline(t)
	texts := [?]string{
		`{"properties":{"p":{"$ref":"#/$defs/a~1b"}},"$defs":{"a/b":{"type":"string","x-stury-validators":["v"]}}}`,
		`{"properties":{"p":{"$ref":"#/$defs/a~0b"}},"$defs":{"a~b":{"type":"string","x-stury-validators":["v"]}}}`,
		`{"properties":{"p":{"$ref":"#/$defs/a%20b"}},"$defs":{"a b":{"type":"string","x-stury-validators":["v"]}}}`,
		`{"properties":{"p":{"$ref":"#/$defs/plain"}},"$defs":{"plain":{"type":"string","x-stury-validators":["v"]}}}`,
	}
	for text in texts {
		doc := built(t, text)
		defer tape.destroy(&doc)
		sv, err := model.extract_schema_validators(&doc)
		defer model.destroy(&sv)
		testing.expect_value(t, err, nil)
		testing.expectf(t, len(sv.bindings) == 1 && sv.bindings[0].pointer == "/p", "bindings of %s", text)
	}
	// Percent escapes decode before the pointer splits, so `%2F` separates tokens and names no `a/b` definition.
	doc := built(t, `{"properties":{"p":{"$ref":"#/$defs/a%2Fb"}},"$defs":{"a/b":{"type":"string","x-stury-validators":["v"]}}}`)
	defer tape.destroy(&doc)
	sv, err := model.extract_schema_validators(&doc)
	defer model.destroy(&sv)
	testing.expect_value(t, err, nil)
	for b in sv.bindings { testing.expectf(t, b.pointer != "/p", "%%2F bound %s", b.pointer) }
}

@(test)
array_index_segments_are_plain_decimal_numbers :: proc(t: ^testing.T) {
	util.deadline(t)
	vr: model.Validator_Registry
	defer model.destroy(&vr)
	testing.expect_value(t, model.register_named_validator_value(&vr, "vonly", always_fails), nil)
	cases := [?]struct {
		pointer:  string,
		failures: int,
	}{
		{"/xs/1", 1}, {"/xs/0", 1}, {"/xs/0x1", 0}, {"/xs/+1", 0}, {"/xs/01", 0}, {"/xs/1_0", 0}, {"/xs/-1", 0}, {"/xs/11", 0},
	}
	for c in cases {
		doc := built(t, `{"xs":[1,2,3,4,5,6,7,8,9,10,11]}`)
		defer tape.destroy(&doc)
		sv := model.Schema_Validators{bindings = {{pointer = c.pointer, validators = {"vonly"}}}}
		sink: model.Sink
		defer model.destroy(&sink)
		err := model.validate_schema_validators(&doc, &sv, &vr, &sink)
		defer model.error_destroy(err)
		testing.expectf(t, len(sink.entries) == c.failures, "%q gave %d failures", c.pointer, len(sink.entries))
	}
}

@(test)
field_named_star_is_not_the_wildcard :: proc(t: ^testing.T) {
	util.deadline(t)
	Rec :: struct {
		star:  string `stury:"*" model:"validate=v"`,
		other: string `model:"validate=v"`,
	}
	vr: model.Validator_Registry
	defer model.destroy(&vr)
	testing.expect_value(t, model.register_named_validator(&vr, "v", string, fails_string), nil)
	m, cerr := model.compile_with_opts(nil, Rec, {validators = &vr})
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)
	sv, serr := model.model_validators(&m)
	defer model.destroy(&sv)
	testing.expect_value(t, serr, nil)
	for b in sv.bindings { testing.expectf(t, b.pointer != "/*", "binding %q", b.pointer) }

	doc := built(t, `{"*":"x","other":"y"}`)
	defer tape.destroy(&doc)
	sink: model.Sink
	defer model.destroy(&sink)
	err := model.validate_schema_validators(&doc, &sv, &vr, &sink)
	defer model.error_destroy(err)
	testing.expect_value(t, len(sink.entries), 2)
}

@(test)
validator_walk_is_bounded_by_the_budget :: proc(t: ^testing.T) {
	util.deadline(t)
	Rec :: struct {
		a: string `model:"validate=v"`,
		b: string `model:"validate=v"`,
		c: string `model:"validate=v"`,
	}
	vr: model.Validator_Registry
	defer model.destroy(&vr)
	testing.expect_value(t, model.register_named_validator(&vr, "v", string, fails_string), nil)
	m, cerr := model.compile_with_opts(nil, Rec, {validators = &vr})
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	sv, err := model.model_validators(&m, budget = {steps = 2})
	defer model.destroy(&sv)
	me, is_me := err.(model.Model_Error)
	testing.expect(t, is_me && me.kind == .Exceeded)

	sv_ok, err_ok := model.model_validators(&m, budget = {steps = 100})
	defer model.destroy(&sv_ok)
	testing.expect_value(t, err_ok, nil)
	testing.expect_value(t, len(sv_ok.bindings), 3)
}

@(test)
extract_schema_validators_bad_tag_oom_no_leak :: proc(t: ^testing.T) {
	util.deadline(t)
	doc := built(t, `{"type":"object","properties":{"a":{"type":"string","x-stury-validators":123}}}`)
	defer tape.destroy(&doc)

	for budget_allocs in 0 ..< 15 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		fa := util.Failing{backing = mem.tracking_allocator(&track), fail_at = budget_allocs, sticky = true}
		alloc := util.failing_allocator(&fa)

		res, err := model.extract_schema_validators(&doc, alloc)
		if err == nil {
			model.schema_validators_destroy(&res)
		} else {
			if me, is_me := err.(model.Model_Error); is_me {
				testing.expect_value(t, me.kind, model.Error_Kind.Bad_Tag)
				testing.expect_value(t, me.pointer, "/a")
				testing.expect_value(t, me.want.text, "x-stury-validators")
			} else {
				_, is_oom := err.(runtime.Allocator_Error)
				testing.expectf(t, is_oom, "budget=%d: expected OOM or complete Bad_Tag, got %v", budget_allocs, err)
			}
			model.error_destroy(err, alloc)
		}
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
		if !fa.failed {
			break
		}
	}
}
