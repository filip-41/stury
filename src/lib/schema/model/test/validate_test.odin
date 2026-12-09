// Validation of typed values: rules, paths, sink limits, write refusals, hooks and failure order.
package model_test

import "core:math"
import "core:strconv"
import "core:strings"
import "core:testing"
import "stury:lib/schema/model"
import "stury:lib/schema/rules"
import "stury:testkit/util"

@(test)
model_validates_rules_with_paths_and_sink_limits :: proc(t: ^testing.T) {
	util.deadline(t)
	reg: model.Registry
	defer model.destroy(&reg)
	account_registry(t, &reg)

	m, cerr := model.compile(&reg, Account)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	good := Account{
		id     = 1,
		name   = "ada",
		age    = 36,
		score  = 0.5,
		step   = 10,
		tags   = {"a"},
		mail   = "ada@example.org",
		secret = "s",
		rooms  = {{"lab", 20}},
	}
	testing.expect_value(t, model.validate(&m, &good), nil)

	temps := make(map[string]Celsius)
	defer delete(temps)
	temps["out"] = -274
	bad := Account{
		name  = "abcdefghiJ",
		age   = 10,
		score = 1,
		step  = 7,
		tags  = {"a", "b", "c"},
		mail  = "x",
		rooms = {{"lab", 20}, {"b", -300}},
		temps = temps,
	}

	first := model.validate(&m, &bad)
	defer model.error_destroy(first)
	me, is_me := first.(model.Model_Error)
	testing.expect(t, is_me)
	testing.expect_value(t, me.kind, model.Error_Kind.Too_Long)

	sink: model.Sink
	defer model.destroy(&sink)
	testing.expect(t, model.validate(&m, &bad, &sink) != nil)

	want := [?]struct {
		kind:    model.Error_Kind,
		pointer: string,
	}{
		{.Too_Long, "/name"},
		{.No_Match, "/name"},
		{.Below_Minimum, "/age"},
		{.Above_Maximum, "/score"},
		{.Not_Multiple, "/step"},
		{.Too_Many, "/tags"},
		{.Bad_Format, "/email"},
		{.Too_Short, "/rooms/1/name"},
		{.Below_Minimum, "/rooms/1/temp"},
		{.Below_Minimum, "/temps/out"},
	}
	testing.expect_value(t, len(sink.entries), len(want))
	for w in want {
		found := false
		for e in sink.entries {
			if e.kind == w.kind && e.pointer == w.pointer {
				found = true
				break
			}
		}
		testing.expectf(t, found, "missing expected error %v at %s", w.kind, w.pointer)
	}

	limited: model.Sink
	model.sink_init(&limited, context.allocator, max_errors = 2)
	defer model.destroy(&limited)
	_ = model.validate(&m, &bad, &limited)
	testing.expect(t, len(limited.entries) == 2 && limited.truncated)
}

@(test)
model_validates_write_refusals_non_finite_and_bad_enum :: proc(t: ^testing.T) {
	util.deadline(t)
	Kind_Enum :: enum u8 {
		A,
		B,
	}
	Picked :: struct {
		x: f32,
		e: Kind_Enum,
		n: i32 `model:">=0"`,
	}
	m, cerr := model.compile(nil, Picked)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	v := Picked{x = math.inf_f32(1), e = transmute(Kind_Enum)u8(7), n = -1}
	sink: model.Sink
	defer model.destroy(&sink)
	err := model.validate(&m, &v, &sink)
	me, is_me := err.(model.Model_Error)
	testing.expect(t, is_me && me.kind == .Non_Finite)
	testing.expect_value(t, len(sink.entries), 3)
	if len(sink.entries) == 3 {
		testing.expect_value(t, sink.entries[0].kind, model.Error_Kind.Non_Finite)
		testing.expect_value(t, sink.entries[1].kind, model.Error_Kind.Not_A_Member)
		testing.expect_value(t, sink.entries[2].kind, model.Error_Kind.Below_Minimum)
	}
}

@(test)
multi_field_before_and_after_hooks_free_once :: proc(t: ^testing.T) {
	util.deadline(t)
	Multi :: struct {
		a: string,
		b: string,
		c: string,
		d: string,
	}

	reg: model.Registry
	defer model.destroy(&reg)
	trim_before :: proc(v: rules.Value, r: ^model.Report) -> rules.Value {
		if s, ok := v.(string); ok {
			t2 := strings.trim_space(s)
			if t2 == "BAD" {
				model.fail(r, "bad before")
			}
			return t2
		}
		return v
	}
	check_after :: proc(v: string, r: ^model.Report) {
		if v == "NOPE" {
			model.fail(r, "bad after")
		}
	}
	for name in ([4]string{"a", "b", "c", "d"}) {
		testing.expect_value(t, model.register(&reg, Multi, name, trim_before), nil)
		testing.expect_value(t, model.register(&reg, Multi, name, check_after), nil)
	}

	m, cerr := model.compile(&reg, Multi)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	ok_val: Multi
	defer model.free_value(&ok_val, type_info_of(Multi), context.allocator)
	testing.expect_value(t, both_load(t, &m, `{"a":" 1 ","b":" 2 ","c":" 3 ","d":" 4 "}`, &ok_val), nil)
	testing.expect(t, ok_val.a == "1" && ok_val.b == "2" && ok_val.c == "3" && ok_val.d == "4")
	testing.expect_value(t, model.validate(&m, &ok_val), nil)

	for path in Load_Path {
		sink: model.Sink
		defer model.destroy(&sink)
		bad_val: Multi
		err := load_by(path, &m, `{"a":"BAD","b":"NOPE","c":"BAD","d":"NOPE"}`, &bad_val, &sink)
		expect_kind(t, err, .Custom)
		testing.expect_value(t, len(sink.entries), 4)
	}

	sink: model.Sink
	defer model.destroy(&sink)
	in_bad := Multi{a = "NOPE", b = "ok", c = "NOPE", d = "NOPE"}
	testing.expect(t, model.validate(&m, &in_bad, &sink) != nil)
	testing.expect_value(t, len(sink.entries), 3)
}

@(test)
validate_orders_failures_by_the_walk :: proc(t: ^testing.T) {
	util.deadline(t)
	Item :: struct {
		s: string `model:"len>=2"`,
	}
	Doc :: struct {
		items: []Item,
	}
	m, cerr := model.compile(nil, Doc)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	items: [12]Item
	for &it in items { it.s = "a" }
	v := Doc{items = items[:]}
	sink: model.Sink
	defer model.destroy(&sink)
	err := model.validate(&m, &v, &sink)
	defer model.error_destroy(err)
	testing.expect_value(t, len(sink.entries), 12)
	want := [12]string{
		"/items/0/s", "/items/1/s", "/items/2/s", "/items/3/s", "/items/4/s", "/items/5/s",
		"/items/6/s", "/items/7/s", "/items/8/s", "/items/9/s", "/items/10/s", "/items/11/s",
	}
	for e, i in sink.entries {
		if i < len(want) { testing.expect_value(t, e.pointer, want[i]) }
	}
}

@(test)
before_coercions_and_after_and_struct_validators :: proc(t: ^testing.T) {
	util.deadline(t)
	Pair :: struct {
		low, high: int,
	}
	Order :: struct {
		code: string `model:"len>=2"`,
		qty:  int `model:">=1"`,
		span: Pair,
	}

	reg: model.Registry
	defer model.destroy(&reg)
	// Before coercions operating natively on `rules.Value`.
	testing.expect_value(t, model.register(&reg, Order, "code", proc(v: rules.Value, r: ^model.Report) -> rules.Value {
		if s, ok := v.(string); ok {
			trimmed := strings.trim_space(s)
			if trimmed == "ROOT" {
				model.fail(r, "forbidden code")
			}
			return trimmed
		}
		return v
	}), nil)
	testing.expect_value(t, model.register(&reg, Order, "qty", proc(v: rules.Value, r: ^model.Report) -> rules.Value {
		if s, ok := v.(string); ok {
			if n, nok := strconv.parse_i64(s); nok {
				return n
			}
		}
		return v
	}), nil)
	// After field validator.
	testing.expect_value(t, model.register(&reg, Order, "code", proc(v: string, r: ^model.Report) {
		if v == "XX" {
			model.fail(r, "no XX")
		}
	}), nil)
	// Whole-struct validator using `fail_at`.
	testing.expect_value(t, model.register(&reg, Pair, proc(v: Pair, r: ^model.Report) {
		if v.low > v.high {
			model.fail_at(r, "high", "high below low")
		}
	}), nil)
	testing.expect_value(t, model.register(&reg, Order, proc(v: Order, r: ^model.Report) {
		if v.code == "BAD" {
			model.fail(r, "bad order")
		}
	}), nil)

	m, cerr := model.compile(&reg, Order)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	// Coercions succeed: trims spaces and parses string "5" as int 5.
	o: Order
	defer model.free_value(&o, type_info_of(Order), context.allocator)
	testing.expect_value(t, both_load(t, &m, `{"code":"  AB ","qty":"5","span":{"low":1,"high":3}}`, &o), nil)
	testing.expect(t, o.code == "AB" && o.qty == 5 && o.span.low == 1 && o.span.high == 3)

	for path in Load_Path {
		// Before failure reports on `/code`.
		sink: model.Sink
		defer model.destroy(&sink)
		o2: Order
		defer model.free_value(&o2, type_info_of(Order), context.allocator)
		err2 := load_by(path, &m, `{"code":" ROOT ","qty":1,"span":{"low":1,"high":2}}`, &o2, &sink)
		defer model.error_destroy(err2)
		expect_kind(t, err2, .Custom)
		testing.expect(t, len(sink.entries) == 1 && sink.entries[0].kind == .Custom && sink.entries[0].pointer == "/code" && sink.entries[0].want.text == "forbidden code")

		// Struct validator `fail_at` reports on `/span/high`, and suppresses outer validator when inner fails.
		model.sink_clear(&sink)
		o3: Order
		defer model.free_value(&o3, type_info_of(Order), context.allocator)
		err3 := load_by(path, &m, `{"code":"BAD","qty":1,"span":{"low":9,"high":2}}`, &o3, &sink)
		defer model.error_destroy(err3)
		expect_kind(t, err3, .Custom)
		testing.expect(t, len(sink.entries) == 1 && sink.entries[0].kind == .Custom && sink.entries[0].pointer == "/span/high")
		// Failed load rolls back and zeroes `o3`.
		testing.expect(t, o3 == {})
	}

	// Same behavior in `validate` on an in-memory value.
	sink: model.Sink
	defer model.destroy(&sink)
	o3_in := Order{code = "BAD", qty = 1, span = {low = 9, high = 2}}
	testing.expect(t, model.validate(&m, &o3_in, &sink) != nil)
	testing.expect(t, len(sink.entries) == 1 && sink.entries[0].kind == .Custom && sink.entries[0].pointer == "/span/high")
}

@(test)
validate_judges_write_only_fields :: proc(t: ^testing.T) {
	util.deadline(t)
	Login :: struct {
		name: string,
		pw:   string `model:"write_only,len>=8"`,
	}
	reg: model.Registry
	defer model.destroy(&reg)
	m, cerr := model.compile(&reg, Login)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	short := Login{name = "ada", pw = "x"}
	err := model.validate(&m, &short)
	defer model.error_destroy(err)
	me, ok := err.(model.Model_Error)
	testing.expect(t, ok && me.kind == .Too_Short && me.pointer == "/pw")

	// A dump never writes the field, so its check does not judge it.
	_, derr := dumped(&m, &short, {check = true})
	testing.expect_value(t, derr, nil)
}

@(test)
validate_scratch_follows_depth_not_data :: proc(t: ^testing.T) {
	util.deadline(t)
	Blobs :: struct {
		bytes: [][]u8,
		raw:   []model.Base64,
		hex:   []model.Hex,
	}
	reg: model.Registry
	defer model.destroy(&reg)
	m, cerr := model.compile(&reg, Blobs)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	COUNT, SIZE :: 4000, 1000
	payload := make([]u8, SIZE)
	defer delete(payload)
	v := Blobs{bytes = make([][]u8, COUNT), raw = make([]model.Base64, COUNT), hex = make([]model.Hex, COUNT)}
	defer { delete(v.bytes); delete(v.raw); delete(v.hex) }
	for i in 0 ..< COUNT { v.bytes[i], v.raw[i], v.hex[i] = payload, model.Base64(payload), model.Hex(payload) }

	err := model.validate(&m, &v, opts = {budget = {memory = 4 << 20}})
	defer model.error_destroy(err)
	testing.expect_value(t, err, nil)
}

@(test)
validate_fast_leaf_bounds_edge_cases :: proc(t: ^testing.T) {
	util.deadline(t)
	Nums :: struct {
		si:   i64 `model:">=0,<100"`,
		su:   u64 `model:">0,<=10000000000000000000"`,
		big:  i64 `model:">=36028797018963968"`, // 2^55 > F64_EXACT_INT_MAX
		flt:  f64 `model:">0,<=1.5"`,
		f32v: f32 `model:">=0,<10"`,
		mul:  f64 `model:"multiple_of=0.5"`,
	}
	reg: model.Registry
	defer model.destroy(&reg)
	m, cerr := model.compile(&reg, Nums)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	ok_v := Nums{si = 0, su = 10_000_000_000_000_000_000, big = 1 << 55, flt = 1.5, f32v = 0, mul = 2.5}
	testing.expect_value(t, model.validate(&m, &ok_v), nil)

	// Exclusive minimum 0 rejects 0.0 and -0.0.
	{
		v := ok_v
		v.flt = math.copy_sign_f64(0.0, -1.0)
		err := model.validate(&m, &v)
		defer model.error_destroy(err)
		expect_kind(t, err, .Below_Minimum)
	}
	// Non-finite f64 / f32 rejected.
	for bad in ([3]f64{math.nan_f64(), math.inf_f64(1), math.inf_f64(-1)}) {
		v := ok_v
		v.flt = bad
		err := model.validate(&m, &v)
		defer model.error_destroy(err)
		expect_kind(t, err, .Non_Finite)
	}
	{
		v := ok_v
		v.f32v = math.inf_f32(1)
		err := model.validate(&m, &v)
		defer model.error_destroy(err)
		expect_kind(t, err, .Non_Finite)
	}
	// Exclusive max on int and float.
	{
		v := ok_v
		v.si = 100
		err := model.validate(&m, &v)
		defer model.error_destroy(err)
		expect_kind(t, err, .Above_Maximum)
	}
	{
		v := ok_v
		v.f32v = 10.0
		err := model.validate(&m, &v)
		defer model.error_destroy(err)
		expect_kind(t, err, .Above_Maximum)
	}
	// Large i64 outside f64 exact range must not lose precision (2^55 - 1 < 2^55).
	{
		v := ok_v
		v.big = (1 << 55) - 1
		err := model.validate(&m, &v)
		defer model.error_destroy(err)
		expect_kind(t, err, .Below_Minimum)
	}
	// Large u64 > max(i64) exceeding bound fails.
	{
		v := ok_v
		v.su = 10_000_000_000_000_000_001
		err := model.validate(&m, &v)
		defer model.error_destroy(err)
		expect_kind(t, err, .Above_Maximum)
	}
	// multiple_of still enforced.
	{
		v := ok_v
		v.mul = 2.25
		err := model.validate(&m, &v)
		defer model.error_destroy(err)
		expect_kind(t, err, .Not_Multiple)
	}
}
