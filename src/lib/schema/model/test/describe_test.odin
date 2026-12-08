// The schema a model describes, judged against what the load accepts.
package model_test

import "base:runtime"
import "core:math"
import "core:testing"
import "core:time"
import "stury:lib/schema/check"
import "stury:lib/schema/model"
import "stury:lib/schema/rules"
import "stury:testkit/mock"
import "stury:testkit/util"

@(test)
float_validate_load_and_schema_agree :: proc(t: ^testing.T) {
	util.deadline(t)
	Float_32 :: struct {
		x: f32 `model:"<=0.1"`,
	}
	Float_32_Open :: struct {
		x: f32 `model:"<0.1"`,
	}
	Float_64 :: struct {
		x: f64 `model:"<=0.3"`,
	}

	float_law :: proc(t: ^testing.T, val: $T, want_valid: bool, loc := #caller_location) {
		m, cerr := model.compile(nil, T)
		defer model.destroy(&m)
		testing.expect_value(t, cerr, nil, loc = loc)

		v := val
		verr := model.validate(&m, &v)
		defer model.error_destroy(verr)
		validated := verr == nil
		text, derr := dumped(&m, &v)
		testing.expect_value(t, derr, nil, loc = loc)

		back: T
		lerr := both_load(t, &m, text, &back, loc = loc)
		defer model.error_destroy(lerr)
		loaded := lerr == nil

		desc, serr := model.schema(&m, .Dump)
		defer rules.description_destroy(&desc)
		testing.expect_value(t, serr, nil, loc = loc)

		cp, cperr := check.compile(&desc)
		defer check.plan_destroy(&cp)
		testing.expect_value(t, cperr.kind, rules.Error_Kind.None, loc = loc)

		res := mock.check_text(text, &cp)
		defer check.result_destroy(&res)

		testing.expectf(t, validated == want_valid && loaded == want_valid && res.valid == want_valid,
			"%s: validate=%v load=%v check=%v want=%v", text, validated, loaded, res.valid, want_valid, loc = loc)
	}

	tenth := f32(0.1)
	float_law(t, Float_32{tenth}, true)
	float_law(t, Float_32{math.nextafter_f32(tenth, 1)}, false)
	float_law(t, Float_32{math.nextafter_f32(tenth, 0)}, true)
	float_law(t, Float_32_Open{tenth}, false)
	float_law(t, Float_32_Open{math.nextafter_f32(tenth, 0)}, true)
	float_law(t, Float_64{0.3}, true)
	float_law(t, Float_64{math.nextafter_f64(0.3, 1)}, false)
}

// Expects the check plan of `m`'s description to judge `text` as the load of `text` does.
@(private = "file")
judged_as_loaded :: proc(t: ^testing.T, m: ^model.Model($T), text: string, loc := #caller_location) {
	d, err := model.schema(m, .Load)
	defer rules.description_destroy(&d)
	testing.expect_value(t, err, nil, loc = loc)
	plan, cerr := check.compile(&d)
	defer check.plan_destroy(&plan)
	testing.expect_value(t, cerr.kind, check.Error_Kind.None, loc = loc)
	r := mock.check_text(text, &plan)
	defer check.result_destroy(&r)
	v: T
	lerr := doc_load(m, text, &v)
	defer model.free_value(&v, type_info_of(T), context.allocator)
	defer model.error_destroy(lerr)
	testing.expectf(t, r.valid == (lerr == nil), "%q: check says %v, load says %v", text, r.valid, lerr, loc = loc)
}

@(private = "file")
Blob :: struct { a: []u8 }

@(private = "file")
Keyed :: struct { a: map[int]string }

@(private = "file")
Timed :: struct { a: time.Time }

// A model's description takes what its load takes.
@(test)
description_takes_what_the_load_takes :: proc(t: ^testing.T) {
	util.deadline(t)
	blob, berr := model.compile(nil, Blob)
	defer model.destroy(&blob)
	testing.expect_value(t, berr, nil)
	judged_as_loaded(t, &blob, `{"a":"AAE="}`)
	judged_as_loaded(t, &blob, `{"a":"!!"}`)

	keyed, kerr := model.compile(nil, Keyed)
	defer model.destroy(&keyed)
	testing.expect_value(t, kerr, nil)
	for text in ([]string{`{"a":{"1":"x"}}`, `{"a":{"-1":"x"}}`, `{"a":{"01":"x"}}`, `{"a":{"+1":"x"}}`, `{"a":{"-0":"x"}}`}) {
		judged_as_loaded(t, &keyed, text)
	}

	timed, terr := model.compile(nil, Timed)
	defer model.destroy(&timed)
	testing.expect_value(t, terr, nil)
	for text in ([]string{`{"a":1363896240}`, `{"a":-1.5}`, `{"a":"2013-03-21T20:04:00Z"}`, `{"a":true}`}) {
		judged_as_loaded(t, &timed, text)
	}
}

@(test)
schema_applicators_on_non_struct_kinds :: proc(t: ^testing.T) {
	util.deadline(t)
	Even_Port :: distinct int
	Svc :: struct {
		port: Even_Port,
	}

	frag: rules.Description
	frag.allocator = context.allocator
	frag.nodes.allocator = context.allocator
	frag.names = make(map[rules.Node_Index]string)
	defer rules.description_destroy(&frag)
	append(&frag.nodes, rules.Node{
		kinds  = {.Integer},
		rules  = {multiple_of = "2"},
		array  = -1,
		object = -1,
	})

	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Even_Port, &frag), runtime.Allocator_Error.None)

	m, cerr := model.compile(&reg, Svc)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	s_ok: Svc
	testing.expect_value(t, both_load(t, &m, `{"port":8080}`, &s_ok), nil)
	testing.expect_value(t, model.validate(&m, &s_ok), nil)

	s_bad: Svc
	lerr := both_load(t, &m, `{"port":8081}`, &s_bad)
	defer model.error_destroy(lerr)
	expect_kind(t, lerr, .Not_Multiple)

	s_in := Svc{port = 8081}
	verr := model.validate(&m, &s_in)
	defer model.error_destroy(verr)
	expect_kind(t, verr, .Not_Multiple)
}

@(test)
integer_map_keys_empty_enum_and_omitunset_in_the_description :: proc(t: ^testing.T) {
	util.deadline(t)
	m_map, cm := model.compile(nil, map[u32]string)
	defer model.destroy(&m_map)
	testing.expect_value(t, cm, nil)
	desc_m, dm_err := model.schema(&m_map, .Load)
	defer rules.description_destroy(&desc_m)
	testing.expect_value(t, dm_err, nil)
	plan_m, pm_err := check.compile(&desc_m)
	defer check.plan_destroy(&plan_m)
	testing.expect_value(t, pm_err.kind, rules.Error_Kind.None)

	r_ok := mock.check_text(`{"0":"x","42":"y"}`, &plan_m)
	defer check.result_destroy(&r_ok)
	testing.expect(t, r_ok.valid)

	r_neg0 := mock.check_text(`{"-0":"x"}`, &plan_m)
	defer check.result_destroy(&r_neg0)
	testing.expect(t, !r_neg0.valid)

	Empty_Enum :: enum u8 {}
	m_empty, ce := model.compile(nil, Empty_Enum)
	defer model.destroy(&m_empty)
	testing.expect_value(t, ce, nil)
	desc_e, de_err := model.schema(&m_empty, .Load)
	defer rules.description_destroy(&desc_e)
	testing.expect_value(t, de_err, nil)
	testing.expect_value(t, desc_e.nodes[0].kinds, rules.Kinds{})

	Omit_Struct :: struct {
		req: int,
		opt: int `stury:",omitunset"`,
		set: model.Fields_Set,
	}
	m_omit, co := model.compile(nil, Omit_Struct)
	defer model.destroy(&m_omit)
	testing.expect_value(t, co, nil)
	desc_d, dd_err := model.schema(&m_omit, .Dump)
	defer rules.description_destroy(&desc_d)
	testing.expect_value(t, dd_err, nil)
	obj := desc_d.objects[desc_d.nodes[0].object]
	for mem_entry in obj.members {
		if mem_entry.name == "req" {
			testing.expect(t, mem_entry.required)
		} else if mem_entry.name == "opt" {
			testing.expect(t, !mem_entry.required)
		}
	}
}

@(private = "file")
Dependent_Pair :: struct {
	a: int `model:"optional"`,
	b: int `model:"optional"`,
}

// A registered fragment keeps the legacy `dependencies` spelling of its object keywords.
@(test)
fragment_keeps_legacy_dependencies_flag :: proc(t: ^testing.T) {
	util.deadline(t)
	for legacy in ([]bool{false, true}) {
		frag := mock.db_init()
		defer rules.description_destroy(&frag.d)
		obj := rules.Object{additional = rules.NONE, keys = rules.NONE, dependencies = legacy}
		obj.dependents = []rules.Dependent{{name = "a", required = []string{"b"}}}
		_ = mock.db_node(&frag, mock.db_object(&frag, obj))
		reg: model.Registry
		defer model.destroy(&reg)
		testing.expect_value(t, model.register_schema(&reg, Dependent_Pair, &frag.d), nil)
		m, cerr := model.compile(&reg, Dependent_Pair)
		defer model.destroy(&m)
		testing.expect_value(t, cerr, nil)
		sink: model.Sink
		defer model.destroy(&sink)
		out: Dependent_Pair
		testing.expect(t, doc_load(&m, `{"a":1}`, &out, &sink) != nil)
		testing.expect_value(t, len(sink.entries), 1)
		if len(sink.entries) == 1 { testing.expect_value(t, sink.entries[0].want.text, "dependencies" if legacy else "dependentRequired") }
	}
}

@(test)
schema_applicators_and_unique_items :: proc(t: ^testing.T) {
	util.deadline(t)
	Payment :: struct {
		kind: string,
		card: Maybe(string) `model:"optional"`,
		tags: []string `model:"unique,optional"`,
	}

	// Build a `rules.Description` fragment: if `kind == "card"` then `card` is required.
	frag: rules.Description
	frag.allocator = context.allocator
	frag.nodes.allocator = context.allocator
	frag.objects.allocator = context.allocator
	frag.names = make(map[rules.Node_Index]string)
	defer rules.description_destroy(&frag)

	append(&frag.nodes, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1, cond = {test = 1, then = 2}})
	append(&frag.nodes, rules.Node{kinds = {.Object}, array = -1, object = 0})
	append(&frag.nodes, rules.Node{kinds = {.Object}, array = -1, object = 1})
	append(&frag.nodes, rules.Node{kinds = rules.EVERY_KIND, const_of = rules.Value("card"), array = -1, object = -1})
	append(&frag.nodes, rules.Node{kinds = {.String}, array = -1, object = -1})

	m0 := make([]rules.Member, 1)
	m0[0] = {name = "kind", node = 3, required = true}
	append(&frag.objects, rules.Object{members = m0, additional = rules.NONE, keys = rules.NONE})

	m1 := make([]rules.Member, 1)
	m1[0] = {name = "card", node = 4, required = true}
	append(&frag.objects, rules.Object{members = m1, additional = rules.NONE, keys = rules.NONE})

	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Payment, &frag), runtime.Allocator_Error.None)

	m, cerr := model.compile(&reg, Payment)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	p1: Payment
	defer model.free_value(&p1, type_info_of(Payment), context.allocator)
	testing.expect_value(t, both_load(t, &m, `{"kind":"cash","tags":["a","b"]}`, &p1), nil)
	testing.expect_value(t, model.validate(&m, &p1), nil)

	p2: Payment
	defer model.free_value(&p2, type_info_of(Payment), context.allocator)
	p2_lerr := both_load(t, &m, `{"kind":"card"}`, &p2)
	defer model.error_destroy(p2_lerr)
	expect_kind(t, p2_lerr, .No_Arm)
	p2_in := Payment{kind = "card"}
	p2_verr := model.validate(&m, &p2_in)
	defer model.error_destroy(p2_verr)
	expect_kind(t, p2_verr, .No_Arm)

	sink: model.Sink
	defer model.destroy(&sink)
	for path in Load_Path {
		model.sink_clear(&sink)
		p3: Payment
		defer model.free_value(&p3, type_info_of(Payment), context.allocator)
		err3 := load_by(path, &m, `{"kind":"cash","tags":["x","x"]}`, &p3, &sink)
		defer model.error_destroy(err3)
		expect_kind(t, err3, .Not_Unique)
		testing.expect(t, len(sink.entries) == 1 && sink.entries[0].kind == .Not_Unique && sink.entries[0].pointer == "/tags")
	}

	model.sink_clear(&sink)
	p3_in := Payment{kind = "cash", tags = {"x", "x"}}
	testing.expect(t, model.validate(&m, &p3_in, &sink) != nil)
	testing.expect(t, len(sink.entries) == 1 && sink.entries[0].kind == .Not_Unique && sink.entries[0].pointer == "/tags")
}
