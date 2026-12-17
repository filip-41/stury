// Named validators: registration, typed forms, and the failures they report.
package model_test

import "base:runtime"
import "core:strings"
import "core:testing"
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

		_, cerr := model.compile(nil, Member, {validators = &vr_partial})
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

		m, cerr := model.compile(nil, Member, {validators = &vr})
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

		testing.expect_value(t, sink.entries[0].pointer, "/name")
		testing.expect_value(t, model.error_code(sink.entries[0].kind), "custom")
		msg0, m0err := model.entry_message(sink.entries[0], context.temp_allocator)
		testing.expect_value(t, m0err, runtime.Allocator_Error.None)
		testing.expect_value(t, msg0, "must contain non-whitespace characters")
		testing.expect_value(t, sink.entries[1].pointer, "/email")
		msg1, m1err := model.entry_message(sink.entries[1], context.temp_allocator)
		testing.expect_value(t, m1err, runtime.Allocator_Error.None)
		testing.expect_value(t, msg1, "email must belong to @corp.example")
		testing.expect_value(t, sink.entries[2].pointer, "/quota")
		msg2, m2err := model.entry_message(sink.entries[2], context.temp_allocator)
		testing.expect_value(t, m2err, runtime.Allocator_Error.None)
		testing.expect_value(t, msg2, "must be even")

		patch_err := model.patch(&m, &ok_m, transmute([]u8)string(`{"email":"bob@gmail.com"}`), &mock.FMT, &mock.READS)
		defer model.error_destroy(patch_err)
		expect_kind(t, patch_err, .Custom)
		testing.expect_value(t, ok_m.email, "ada@corp.example")

		testing.expect_value(t, model.patch(&m, &ok_m, transmute([]u8)string(`{"email":"grace@corp.example","quota":12}`), &mock.FMT, &mock.READS), nil)
		testing.expect(t, ok_m.email == "grace@corp.example" && ok_m.quota == 12)
	}

	{
		m, cerr := model.compile(nil, Member, {defer_validators = true})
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
named_validators_on_distinct_type_rule :: proc(t: ^testing.T) {
	util.deadline(t)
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
	m, cerr := model.compile(nil, Rec, {validators = &vr})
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
	m, cerr := model.compile(nil, Rec, {validators = &compiled})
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
	m, cerr := model.compile(&reg, Rec, {defer_validators = true})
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
