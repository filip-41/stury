// Built-in and custom carriers: time, uuid, email, base64, hex, decimal, numbers, and unions of carriers.
package model_test

import "base:runtime"
import "core:encoding/uuid"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:strconv"
import "core:testing"
import "core:time"
import "stury:lib/core/tape"
import "stury:lib/schema/model"
import "stury:lib/schema/rules"
import "stury:testkit/mock"
import "stury:testkit/util"

@(private = "file")
Self_Union :: union { ^Self_Union }

@(private = "file")
Self_Holder :: struct { u: Self_Union }

@(private = "file")
Union_A :: union { ^Union_B }

@(private = "file")
Union_B :: union { ^Union_A }

@(private = "file")
Pair_Holder :: struct { u: Union_A }

@(private = "file")
Loop_A :: struct { a: int }

@(private = "file")
Loop_B :: struct { b: int }

@(private = "file")
Loop_Holder :: struct { a: Loop_A }

@(private = "file")
Stamped :: struct { at: time.Time }

@(private = "file")
Measured :: struct { n: model.Number_Text }

@(private = "file")
Pinned :: struct { a: int }

// A union whose only arm points at the union itself is a legal type, and compiling it ends.
@(test)
a_union_holding_a_pointer_to_itself_compiles :: proc(t: ^testing.T) {
	util.deadline(t)
	m, err := model.compile(nil, Self_Holder)
	defer model.destroy(&m)
	testing.expect_value(t, err, nil)
}

// Two unions whose only arms point at each other are legal types, and compiling them or binding a schema's validators
// to a member through them ends.
@(test)
unions_holding_pointers_to_each_other_compile :: proc(t: ^testing.T) {
	util.deadline(t)
	m, err := model.compile(nil, Pair_Holder)
	defer model.destroy(&m)
	testing.expect_value(t, err, nil)
	sdoc := built(t, `{"type": "object", "properties": {"u": {"properties": {"x": {"x-stury-validators": ["v"]}}}}}`)
	defer tape.destroy(&sdoc)
	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register_schema_validators(&reg, Pair_Holder, &sdoc), nil)
}

// Two customs that carry each other make no type a load could read, so compile refuses them.
@(test)
customs_that_carry_each_other_are_refused :: proc(t: ^testing.T) {
	util.deadline(t)
	reg: model.Registry
	defer model.destroy(&reg)
	a_from :: proc(c: ^Loop_B, out: ^Loop_A, allocator: runtime.Allocator) -> model.Error_Kind { return .None }
	a_to :: proc(v: ^Loop_A, allocator: runtime.Allocator) -> (Loop_B, model.Error_Kind) { return {}, .None }
	b_from :: proc(c: ^Loop_A, out: ^Loop_B, allocator: runtime.Allocator) -> model.Error_Kind { return .None }
	b_to :: proc(v: ^Loop_B, allocator: runtime.Allocator) -> (Loop_A, model.Error_Kind) { return {}, .None }
	testing.expect_value(t, model.register(&reg, model.Custom(Loop_A, Loop_B){from = a_from, to = a_to}), nil)
	testing.expect_value(t, model.register(&reg, model.Custom(Loop_B, Loop_A){from = b_from, to = b_to}), nil)
	m, err := model.compile(&reg, Loop_Holder)
	defer model.destroy(&m)
	me, ok := err.(model.Model_Error)
	testing.expectf(t, ok && me.kind == .Bad_Option, "%v", err)
}

// A custom with no `from` or `to` is refused at registration, since a load or dump would call it.
@(test)
a_custom_without_a_proc_is_refused :: proc(t: ^testing.T) {
	util.deadline(t)
	reg: model.Registry
	defer model.destroy(&reg)
	from :: proc(c: ^Loop_B, out: ^Loop_A, allocator: runtime.Allocator) -> model.Error_Kind { return .None }
	to :: proc(v: ^Loop_A, allocator: runtime.Allocator) -> (Loop_B, model.Error_Kind) { return {}, .None }
	testing.expect_value(t, model.register(&reg, model.Custom(Loop_A, Loop_B){from = from}), runtime.Allocator_Error.Invalid_Argument)
	testing.expect_value(t, model.register(&reg, model.Custom(Loop_A, Loop_B){to = to}), runtime.Allocator_Error.Invalid_Argument)
	testing.expect_value(t, len(reg.customs), 0)
}

// A `before` with no proc is refused at registration.
@(test)
a_before_without_a_proc_is_refused :: proc(t: ^testing.T) {
	util.deadline(t)
	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Pinned, "a", model.Before_Fn(nil)), runtime.Allocator_Error.Invalid_Argument)
}

// A time at either end of what `time.Time` holds loads, and one past it is refused.
@(test)
times_at_the_ends_of_the_type_load :: proc(t: ^testing.T) {
	util.deadline(t)
	m, err := model.compile(nil, Stamped)
	defer model.destroy(&m)
	testing.expect_value(t, err, nil)
	for text in ([]string{
		`{"at":"1677-09-21T00:12:44Z"}`, `{"at":"1677-09-22T00:00:00Z"}`, `{"at":"1677-12-31T00:00:00Z"}`,
		`{"at":"2262-01-01T00:00:00Z"}`, `{"at":"2262-04-11T23:47:16Z"}`,
		`{"at":"1678-01-01T00:00:00Z"}`, `{"at":"2261-12-31T23:59:59Z"}`, `{"at":"1970-01-01T00:00:00Z"}`,
	}) {
		v: Stamped
		testing.expectf(t, both_load(t, &m, text, &v) == nil, "%s", text)
	}
	for text in ([]string{`{"at":"1677-09-21T00:12:43Z"}`, `{"at":"2262-04-11T23:47:17Z"}`, `{"at":"1600-01-01T00:00:00Z"}`, `{"at":"2300-01-01T00:00:00Z"}`}) {
		v: Stamped
		lerr := both_load(t, &m, text, &v)
		me, ok := lerr.(model.Model_Error)
		testing.expectf(t, ok && me.kind == .No_Match, "%s: %v", text, lerr)
		model.error_destroy(lerr)
	}
}

// A number text past binary64 keeps its text, and its approximation is not read as finite.
@(test)
a_number_text_past_binary64_keeps_its_text :: proc(t: ^testing.T) {
	util.deadline(t)
	m, err := model.compile(nil, Measured)
	defer model.destroy(&m)
	testing.expect_value(t, err, nil)
	v: Measured
	defer model.free_value(&v, type_info_of(Measured), context.allocator)
	testing.expect_value(t, both_load(t, &m, `{"n":1e999}`, &v), nil)
	testing.expect_value(t, v.n.text, "1e999")
	testing.expectf(t, math.is_inf(v.n.value, 1), "%v", v.n.value)
}

@(private = "file")
Failing :: struct { calls, fail_at: int }

@(private = "file")
failing_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	f := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.calls += 1
		if f.calls == f.fail_at { return nil, .Out_Of_Memory }
	}
	return runtime.heap_allocator_proc(nil, mode, size, alignment, old, old_size, loc)
}

@(private = "file")
Patched :: struct {
	name:  string,
	extra: map[string]string `stury:",unknown"`,
	set:   model.Fields_Set,
}

// An allocator that fails anywhere in a patch gives the one out-of-memory error, with or without a memory budget.
@(test)
a_patch_that_runs_out_of_memory_gives_one_error :: proc(t: ^testing.T) {
	util.deadline(t)
	m, err := model.compile(nil, Patched)
	defer model.destroy(&m)
	testing.expect_value(t, err, nil)
	for budget in ([]u64{0, 1 << 30}) {
		for at in 1 ..= 60 {
			f := Failing{fail_at = at}
			a := runtime.Allocator{failing_proc, &f}
			p: Patched
			perr := model.patch(&m, &p, transmute([]u8)string(`{"name":"ada","a":"1","b":"2"}`), &mock.FMT, &mock.READS, opts = {budget = {memory = budget}}, allocator = a)
			testing.expectf(t, perr == nil || perr == runtime.Allocator_Error.Out_Of_Memory, "budget %v, fail %d: %v", budget, at, perr)
			model.free_value(&p, type_info_of(Patched), a)
		}
	}
}

@(test)
bytes_slice_is_a_text_tag_and_unique_on_it_is_refused :: proc(t: ^testing.T) {
	util.deadline(t)

	Good_Bytes :: struct {
		payload: []u8 `model:"len>=4,len<=8,pattern=^AQI"`,
	}
	mg, errg := model.compile(nil, Good_Bytes)
	defer model.destroy(&mg)
	testing.expect_value(t, errg, nil)

	out: Good_Bytes
	defer model.free_value(&out, type_info_of(Good_Bytes), context.allocator)
	testing.expect_value(t, both_load(t, &mg, `{"payload":"AQID"}`, &out), nil)
	testing.expect(t, len(out.payload) == 3 && out.payload[0] == 1 && out.payload[1] == 2 && out.payload[2] == 3)
	testing.expect_value(t, model.validate(&mg, &out), nil)

	text, derr := dumped(&mg, &out, {check = true})
	testing.expect_value(t, derr, nil)
	testing.expect_value(t, text, `{"payload":"AQID"}`)

	out_bad: Good_Bytes
	lerr := both_load(t, &mg, `{"payload":"////"}`, &out_bad)
	defer model.error_destroy(lerr)
	expect_kind(t, lerr, .No_Match)

	bad_val := Good_Bytes{payload = []u8{1}}
	verr := model.validate(&mg, &bad_val)
	defer model.error_destroy(verr)
	expect_kind(t, verr, .No_Match)

	Fmt_Bytes :: struct { u: []u8 `model:"format=uuid"` }
	mfb, efb := model.compile(nil, Fmt_Bytes)
	defer model.destroy(&mfb)
	testing.expect_value(t, efb, nil)

	Bad_Unique_Bytes :: struct {
		payload: []u8 `model:"unique"`,
	}
	mb, errb := model.compile(nil, Bad_Unique_Bytes)
	defer model.destroy(&mb)
	me, is_me := errb.(model.Model_Error)
	testing.expect(t, is_me && me.kind == .Bad_Tag)
}

@(test)
f32_rounds_to_single_and_keeps_the_sign_of_negative_zero :: proc(t: ^testing.T) {
	util.deadline(t)

	edge := "1.0000001788139343261718749"
	exact_f32, _ := strconv.parse_f32(edge)
	f64_approx, _ := strconv.parse_f64(edge)
	testing.expect(t, exact_f32 != f32(f64_approx))

	Rec :: struct {
		f32v: f32,
		f64v: f64,
		nt:   model.Number_Text,
	}
	m, cerr := model.compile(nil, Rec)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	src1 := fmt.aprintf(`{{"f32v":%s,"f64v":-0,"nt":-0}}`, edge)
	defer delete(src1)
	r1, r2: Rec
	defer model.free_value(&r1, type_info_of(Rec), context.allocator)
	defer model.free_value(&r2, type_info_of(Rec), context.allocator)
	testing.expect_value(t, both_load(t, &m, src1, &r1), nil)
	testing.expect_value(t, doc_load(&m, src1, &r2), nil)
	testing.expect_value(t, r1.f32v, exact_f32)
	testing.expect_value(t, r1.f32v, r2.f32v)
	testing.expect(t, r1.f64v == 0 && math.sign_bit(r1.f64v))
	testing.expect(t, r1.nt.value == 0 && math.sign_bit(r1.nt.value) && r1.nt.text == "-0")

	// A lax spelling of negative zero keeps its sign in every number kind.
	lax := `{"f32v":-.0,"f64v":-.0,"nt":-.0}`
	v: Rec
	defer model.free_value(&v, type_info_of(Rec), context.allocator)
	testing.expect_value(t, both_load(t, &m, lax, &v), nil)
	testing.expect(t, v.f32v == 0 && math.sign_bit(v.f32v))
	testing.expect(t, v.f64v == 0 && math.sign_bit(v.f64v))
	testing.expect(t, v.nt.value == 0 && math.sign_bit(v.nt.value))
}

@(test)
carriers_through_distinct_types_aliases_time_tag_number_f32_decimal_and_bytes :: proc(t: ^testing.T) {
	util.deadline(t)
	Bounded_Num :: distinct model.Number_Text
	Num_Wrap :: struct {
		n: Bounded_Num `model:">=0"`,
	}
	mn, cmn := model.compile(nil, Num_Wrap)
	defer model.destroy(&mn)
	testing.expect_value(t, cmn, nil)
	nw: Num_Wrap
	defer model.free_value(&nw, type_info_of(Num_Wrap), context.allocator)
	testing.expect_value(t, both_load(t, &mn, `{"n":123.45}`, &nw), nil)
	testing.expect_value(t, nw.n.text, "123.45")
	testing.expect_value(t, model.validate(&mn, &nw), nil)

	Ts_Wrap :: struct {
		ts: time.Time,
	}
	mt, cmt := model.compile(nil, Ts_Wrap)
	defer model.destroy(&mt)
	testing.expect_value(t, cmt, nil)

	t_space: Ts_Wrap
	testing.expect_value(t, both_load(t, &mt, `{"ts":"1985-04-12 23:20:50Z"}`, &t_space), nil)
	testing.expect(t, t_space.ts._nsec > 0)

	// A time with omitted seconds is taken when the reader marked the string a date.
	t_date: Ts_Wrap
	date_doc := built(t, `{"ts":"1985-04-12T23:20Z"}`)
	defer tape.destroy(&date_doc)
	mark_date(&date_doc, 2, .Datetime)
	testing.expect_value(t, model.load_document(&mt, &date_doc, &t_date), nil)
	testing.expect_value(t, t_date.ts._nsec, t_space.ts._nsec - 50 * i64(time.Second))

	t_plain: Ts_Wrap
	plain_doc := built(t, `{"ts":"1985-04-12T23:20Z"}`)
	defer tape.destroy(&plain_doc)
	plain_err := model.load_document(&mt, &plain_doc, &t_plain)
	defer model.error_destroy(plain_err)
	expect_kind(t, plain_err, .Bad_Format)

	// A number tagged with tag number 1 is seconds since the epoch, as an untagged one is.
	mt_bare, cmtb := model.compile(nil, time.Time)
	defer model.destroy(&mt_bare)
	testing.expect_value(t, cmtb, nil)
	epoch_doc := token_doc(t, {{kind = .Number, text = "1363896240", tag_number = "1"}})
	defer tape.destroy(&epoch_doc)
	t_epoch: time.Time
	testing.expect_value(t, model.load_document(&mt_bare, &epoch_doc, &t_epoch), nil)
	testing.expect_value(t, t_epoch._nsec, i64(1363896240) * i64(time.Second))

	F32_Wrap :: struct {
		x: f32,
	}
	mf, cmf := model.compile(nil, F32_Wrap)
	defer model.destroy(&mf)
	testing.expect_value(t, cmf, nil)
	fw: F32_Wrap
	fmembers := [1]rules.Member_Value{{key = "x", value = rules.Value(math.nan_f64())}}
	ferr := model.load_value(&mf, rules.Value(fmembers[:]), &fw)
	defer model.error_destroy(ferr)
	fme, fok := ferr.(model.Model_Error)
	testing.expectf(t, fok && fme.kind == .Non_Finite, "want .Non_Finite, got %v", ferr)

	Dec_Wrap :: struct {
		d: model.Decimal,
	}
	md, cmd := model.compile(nil, Dec_Wrap)
	defer model.destroy(&md)
	testing.expect_value(t, cmd, nil)
	dw: Dec_Wrap
	derr := both_load(t, &md, `{"d":"not-a-number"}`, &dw)
	defer model.error_destroy(derr)
	dme, dok := derr.(model.Model_Error)
	testing.expectf(t, dok && (dme.kind == .No_Match || dme.kind == .Bad_Format), "want .No_Match/.Bad_Format, got %v", derr)

	Blob_Wrap :: struct {
		raw: []u8,
	}
	mb, cmb := model.compile(nil, Blob_Wrap)
	defer model.destroy(&mb)
	testing.expect_value(t, cmb, nil)
	orig := Blob_Wrap{raw = {0xFF, 0x00, 0xFE, 0x80, 0x7F}}
	testing.expect_value(t, model.validate(&mb, &orig), nil)
	jbytes, jderr := dumped(&mb, &orig, {check = true})
	testing.expect_value(t, jderr, nil)
	back: Blob_Wrap
	defer model.free_value(&back, type_info_of(Blob_Wrap), context.allocator)
	testing.expect_value(t, both_load(t, &mb, jbytes, &back), nil)
	testing.expect_value(t, len(back.raw), len(orig.raw))
	for b, i in orig.raw {
		testing.expect_value(t, back.raw[i], b)
	}

	// A byte string node loads into bytes with no base64 text between.
	byte_doc := built(t, `{"raw":"ÿ"}`)
	defer tape.destroy(&byte_doc)
	mock.mark_bytes(&byte_doc, 2)
	byte_back: Blob_Wrap
	defer model.free_value(&byte_back, type_info_of(Blob_Wrap), context.allocator)
	testing.expect_value(t, model.load_document(&mb, &byte_doc, &byte_back), nil)
	testing.expect(t, len(byte_back.raw) > 0)
}

// A number loads into a time as seconds since 1970-01-01T00:00:00Z, refused past what a time holds, and the time
// dumps as RFC 3339.
@(test)
a_number_loads_as_epoch_seconds :: proc(t: ^testing.T) {
	util.deadline(t)
	m, err := model.compile(nil, Stamped)
	defer model.destroy(&m)
	testing.expect_value(t, err, nil)
	taken := [?]struct { text: string, nsec: i64 } {
		{`{"at":1363896240}`, 1363896240 * i64(time.Second)},
		{`{"at":1363896240.5}`, 1363896240 * i64(time.Second) + 500 * i64(time.Millisecond)},
		{`{"at":-65536}`, -65536 * i64(time.Second)},
	}
	for c in taken {
		v: Stamped
		testing.expectf(t, both_load(t, &m, c.text, &v) == nil && v.at._nsec == c.nsec, "%s: %v", c.text, v.at._nsec)
	}
	for text in ([]string{`{"at":1363896240000}`, `{"at":-1e300}`, `{"at":18446744073709551615}`}) {
		v: Stamped
		lerr := both_load(t, &m, text, &v)
		me, ok := lerr.(model.Model_Error)
		testing.expectf(t, ok && me.kind == .No_Match, "%s: %v", text, lerr)
		model.error_destroy(lerr)
	}
	v: Stamped
	testing.expect_value(t, both_load(t, &m, `{"at":1363896240}`, &v), nil)
	text, derr := dumped(&m, &v)
	testing.expect_value(t, derr, nil)
	testing.expect_value(t, text, `{"at":"2013-03-21T20:04:00Z"}`)
}

@(test)
builtin_carriers_time_uuid_email_base64_hex_decimal :: proc(t: ^testing.T) {
	util.deadline(t)
	Payload :: struct {
		at:    time.Time,
		id:    uuid.Identifier,
		mail:  model.Email,
		blob:  model.Base64,
		hash:  model.Hex,
		price: model.Decimal,
	}

	m, cerr := model.compile(nil, Payload)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)

	{
		v: Payload
		defer model.free_value(&v, type_info_of(Payload), a)
		src := `{"at":"1996-12-19T16:39:57-08:00","id":"F81D4FAE-7DEC-11D0-A765-00a0c91e6bf6","mail":"ada@example.org","blob":"Zm9vYmFy","hash":"DEADBEEF","price":"123.450"}`
		testing.expect_value(t, both_load(t, &m, src, &v, allocator = a), nil)
		testing.expect_value(t, string(([]u8)(v.blob)), "foobar")
		testing.expect_value(t, len(v.hash), 4)
		testing.expect(t, v.hash[0] == 0xDE && v.hash[1] == 0xAD && v.hash[2] == 0xBE && v.hash[3] == 0xEF)
		testing.expect_value(t, v.price.text, "123.450")

		// Validate passes on the loaded struct.
		testing.expect_value(t, model.validate(&m, &v), nil)

		// Dump writes UTC time, lowercase uuid, standard base64, lowercase hex, and numeric decimal.
		text, derr := dumped(&m, &v, {check = true}, nil)
		testing.expect_value(t, derr, nil)
		testing.expect_value(t, text, `{"at":"1996-12-20T00:39:57Z","id":"f81d4fae-7dec-11d0-a765-00a0c91e6bf6","mail":"ada@example.org","blob":"Zm9vYmFy","hash":"deadbeef","price":123.450}`)
	}
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)

	// Invalid carrier formats are refused.
	bad_cases := [?]string{
		`{"at":"2023-02-29T00:00:00Z","id":"f81d4fae-7dec-11d0-a765-00a0c91e6bf6","mail":"a@b.co","blob":"","hash":"","price":1}`,
		`{"at":"2020-01-01T00:00:00Z","id":"not-a-uuid","mail":"a@b.co","blob":"","hash":"","price":1}`,
		`{"at":"2020-01-01T00:00:00Z","id":"f81d4fae-7dec-11d0-a765-00a0c91e6bf6","mail":"not-email","blob":"","hash":"","price":1}`,
		`{"at":"2020-01-01T00:00:00Z","id":"f81d4fae-7dec-11d0-a765-00a0c91e6bf6","mail":"a@b.co","blob":"!!!","hash":"","price":1}`,
		`{"at":"2020-01-01T00:00:00Z","id":"f81d4fae-7dec-11d0-a765-00a0c91e6bf6","mail":"a@b.co","blob":"","hash":"ABC","price":1}`,
		`{"at":"2020-01-01T00:00:00Z","id":"f81d4fae-7dec-11d0-a765-00a0c91e6bf6","mail":"a@b.co","blob":"","hash":"ZZZZ","price":1}`,
	}
	for src in bad_cases {
		v: Payload
		defer model.free_value(&v, type_info_of(Payload), context.allocator)
		berr := both_load(t, &m, src, &v)
		defer model.error_destroy(berr)
		testing.expectf(t, berr != nil, "should fail: %s", src)
	}
}

@(test)
custom_carrier_and_discriminated_and_oneof_unions :: proc(t: ^testing.T) {
	util.deadline(t)
	Milli :: distinct i64
	Disc :: struct {
		r: f64 `model:">0"`,
	}
	Box :: struct {
		side: f64 `model:">0"`,
	}
	Figure :: union {
		Disc,
		Box,
	}
	Overlap_A :: struct {
		x: int,
	}
	Overlap_B :: struct {
		x: int,
		y: int `model:"optional"`,
	}
	Ambiguous :: union {
		Overlap_A,
		Overlap_B,
	}
	Holder :: struct {
		cost:  Milli,
		shape: Figure,
		spare: Figure `model:"optional"`,
	}

	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, model.Custom(Milli, f64){
		from = proc(c: ^f64, out: ^Milli, allocator: runtime.Allocator) -> model.Error_Kind {
			out^ = Milli(c^ * 1000)
			return .None
		},
		to = proc(v: ^Milli, allocator: runtime.Allocator) -> (f64, model.Error_Kind) {
			return f64(v^) / 1000, .None
		},
	}), nil)
	testing.expect_value(t, model.register(&reg, model.Union_Rule{type = Figure, mode = .Tag, tag = "kind"}), nil)
	testing.expect_value(t, model.register(&reg, model.Union_Rule{type = Ambiguous, mode = .One_Match}), nil)

	m, cerr := model.compile(&reg, Holder)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	h: Holder
	testing.expect_value(t, both_load(t, &m, `{"cost":1.5,"shape":{"kind":"Box","side":2}}`, &h), nil)
	testing.expect_value(t, h.cost, Milli(1500))
	testing.expect_value(t, h.shape.(Box).side, f64(2))
	testing.expect(t, h.spare == nil)

	text, derr := dumped(&m, &h, {exclude_none = true, check = true})
	testing.expect_value(t, derr, nil)
	testing.expect_value(t, text, `{"cost":1.5,"shape":{"kind":"Box","side":2}}`)

	// `.One_Match` refuses value matching >1 arm as `.Many_Arms`, accepts unique match.
	Wrap :: struct {
		a: Ambiguous,
	}
	am, aerr := model.compile(&reg, Wrap)
	defer model.destroy(&am)
	testing.expect_value(t, aerr, nil)

	w: Wrap
	both_err := both_load(t, &am, `{"a":{"x":1}}`, &w)
	defer model.error_destroy(both_err)
	me, ok := both_err.(model.Model_Error)
	testing.expect(t, ok && me.kind == .Many_Arms)

	// Adding `Extra.Forbid` on Overlap_A makes `{"x":1,"y":2}` match ONLY Overlap_B.
	testing.expect_value(t, model.register(&reg, Overlap_A, model.Extra.Forbid), nil)
	am2, aerr2 := model.compile(&reg, Wrap)
	defer model.destroy(&am2)
	testing.expect_value(t, aerr2, nil)
	w2: Wrap
	testing.expect_value(t, both_load(t, &am2, `{"a":{"x":1,"y":2}}`, &w2), nil)
	testing.expect_value(t, w2.a.(Overlap_B).y, 2)
}
