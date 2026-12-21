// Direct-buffer `cbor.dump` / `cbor.dump_to` parity against `model.dump_document` + `cbor.write`,
// streaming `cbor.load` spec/dup-policy coverage, and OOM / short-resize safety (for both `dump` and `marshal`).
package cbor_tests

import "base:runtime"
import "core:io"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:formats/cbor"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/schema/model"
import "stury:lib/schema/rules"
import "stury:testkit"

@(private = "file")
cbor_parity_fmt :: proc(spec: ^cbor.Spec, exact_bytes: bool) -> testkit.Model_Parity_Format {
	return {
		name        = "cbor",
		ctx         = spec,
		exact_bytes = exact_bytes,
		write_doc   = proc(ctx: rawptr, doc: ^tape.Document, wo: write.Options, a: runtime.Allocator) -> ([]u8, tape.Facts, write.Error) {
			return cbor.write(doc, (^cbor.Spec)(ctx)^, wo, a)
		},
		validate = proc(ctx: rawptr, src: []u8) -> tape.Error {
			return cbor.validate(src, (^cbor.Spec)(ctx)^)
		},
		build_doc = proc(_: rawptr, src: []u8, a: runtime.Allocator) -> (tape.Document, tape.Error) {
			return cbor.build(src, .Cbor, {}, a)
		},
	}
}

@(private = "file")
expect_dump_parity :: proc(
	t: ^testing.T,
	m: ^model.Model($T),
	v: ^T,
	spec := cbor.Spec.Cbor,
	opts := model.Dump_Opts{},
	wopts := cbor.Write_Options{},
	loc := #caller_location,
) {
	s := spec
	exact := (spec != .Cbor && spec != .Preferred) || wopts.sort_keys || wopts.node != tape.ROOT
	testkit.model_expect_dump_parity(
		t, cbor_parity_fmt(&s, exact), m, v,
		proc(ctx: rawptr, m: ^model.Model(T), v: ^T, o: model.Dump_Opts, wo: write.Options, a: runtime.Allocator) -> ([]u8, model.Error) {
			return cbor.dump(m, v, (^cbor.Spec)(ctx)^, o, wo, nil, a)
		},
		proc(ctx: rawptr, w: io.Writer, m: ^model.Model(T), v: ^T, o: model.Dump_Opts, wo: write.Options, a: runtime.Allocator) -> model.Error {
			return cbor.dump_to(w, m, v, (^cbor.Spec)(ctx)^, o, wo, nil, a)
		},
		opts, wopts, loc,
	)
}

@(test)
cbor_dump_parity_complex_types_and_options :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ref_src := transmute([]u8)string(`{"nested":[1,true,null,"hi"]}`)
	ref_doc, berr := json.build(ref_src)
	defer tape.destroy(&ref_doc)
	testing.expect_value(t, berr, nil)

	fix: testkit.Model_Complex_Fixture
	testkit.model_complex_fixture_init(t, &fix, rules.Node_Ref{&ref_doc, tape.ROOT})
	defer testkit.model_complex_fixture_destroy(&fix)

	for dopts in testkit.model_dump_opts_cases() {
		expect_dump_parity(t, &fix.m, &fix.rec, .Cbor, dopts, {})
		expect_dump_parity(t, &fix.m, &fix.rec, .Preferred, dopts, {})
	}
	for spec in ([?]cbor.Spec{.Deterministic, .Length_First}) {
		expect_dump_parity(t, &fix.m, &fix.rec, spec, {}, {})
	}
	expect_dump_parity(t, &fix.m, &fix.rec, .Cbor, {}, {sort_keys = true})

	testkit.model_expect_redaction(t, &fix, proc(m: ^model.Model(testkit.Model_Record), v: ^testkit.Model_Record, opts: model.Dump_Opts) -> ([]u8, model.Error) {
		return cbor.dump(m, v, .Cbor, opts)
	})
}

@(test)
cbor_dump_deep_nesting_refusals_and_oom :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Deep nesting > 64 levels grows container stack cleanly and matches `model.dump_document`.
	mn, cerr := model.compile(&model.Registry{}, testkit.Model_Chain_Node)
	defer model.destroy(&mn)
	testing.expect_value(t, cerr, nil)

	nodes := testkit.model_chain_make(90)
	defer delete(nodes)
	expect_dump_parity(t, &mn, &nodes[0], .Cbor)
	expect_dump_parity(t, &mn, &nodes[0], .Deterministic)

	// 2-6. Standard checked refusals, invalid UTF-8 / Number_Text, nil model/sink, foreign format, indent.
	testkit.model_expect_checked_refusals(
		t,
		proc(m: ^model.Model(testkit.Model_Checked), v: ^testkit.Model_Checked, opts: model.Dump_Opts, wopts: write.Options, sink: ^model.Sink) -> ([]u8, model.Error) {
			return cbor.dump(m, v, .Cbor, opts, wopts, sink)
		},
		proc(w: io.Writer, m: ^model.Model(testkit.Model_Checked), v: ^testkit.Model_Checked) -> model.Error {
			return cbor.dump_to(w, m, v)
		},
		refuses_indent = true,
	)

	// 7-8. Failing sink + OOM via nil/zero/short-resize allocators for BOTH `dump` and `marshal`.
	big_fix: testkit.Model_Big_Fixture
	testkit.model_big_fixture_init(t, &big_fix)
	defer testkit.model_big_fixture_destroy(&big_fix)

	testkit.model_expect_big_io_and_oom(
		t,
		&big_fix,
		proc(m: ^model.Model(testkit.Model_Big), v: ^testkit.Model_Big, a: runtime.Allocator) -> ([]u8, model.Error) {
			return cbor.dump(m, v, .Cbor, {}, {}, nil, a)
		},
		proc(w: io.Writer, m: ^model.Model(testkit.Model_Big), v: ^testkit.Model_Big) -> model.Error {
			return cbor.dump_to(w, m, v)
		},
	)

	for bad_alloc in ([?]runtime.Allocator{mem.nil_allocator(), {}}) {
		_, merr := cbor.marshal(&big_fix.big, .Cbor, {}, nil, bad_alloc)
		_, is_moom := merr.(runtime.Allocator_Error)
		testing.expectf(t, is_moom, "marshal nil/zero alloc: %v", merr)
	}
	SR_Ctx :: struct { fix: ^testkit.Model_Big_Fixture, spec: cbor.Spec }
	for spec in ([?]cbor.Spec{.Cbor, .Preferred}) {
		ctx := SR_Ctx{&big_fix, spec}
		testkit.model_expect_short_resize_oom(t, "cbor.dump", &ctx, proc(p: rawptr, a: runtime.Allocator) -> ([]u8, model.Error) {
			c := (^SR_Ctx)(p)
			return cbor.dump(&c.fix.m, &c.fix.big, c.spec, {}, {}, nil, a)
		})
	}
	for spec in ([?]cbor.Spec{.Cbor, .Preferred, .Deterministic}) {
		ctx := SR_Ctx{&big_fix, spec}
		testkit.model_expect_short_resize_oom(t, "cbor.marshal", &ctx, proc(p: rawptr, a: runtime.Allocator) -> ([]u8, model.Error) {
			c := (^SR_Ctx)(p)
			out, err := cbor.marshal(&c.fix.big, c.spec, {}, nil, a)
			return out, err
		})
	}
}

@(test)
cbor_load_specs_and_duplicate_policies :: proc(t: ^testing.T) {
	testkit.deadline(t)
	m, cerr := model.compile(&model.Registry{}, testkit.Model_Load_Item)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	// {"a": 1, "a": 2, "b": "ok"} in CBOR
	dup_src := []u8{0xA3, 0x61, 'a', 0x01, 0x61, 'a', 0x02, 0x61, 'b', 0x62, 'o', 'k'}
	testkit.model_expect_load_dups(t, &m, dup_src, proc(m: ^model.Model(testkit.Model_Load_Item), src: []u8, out: ^testkit.Model_Load_Item, opts: model.Load_Opts, a: runtime.Allocator) -> model.Error {
		return cbor.load(m, src, out, .Cbor, nil, opts, a)
	})

	// Round-trip across all 4 specs and with step budget (lax walk).
	orig := testkit.Model_Load_Item{a = -42, b = "hello"}
	for spec in cbor.Spec {
		enc, derr := cbor.dump(&m, &orig, spec, {}, {}, nil, context.temp_allocator)
		testing.expectf(t, derr == nil, "dump %v: %v", spec, derr)
		out: testkit.Model_Load_Item
		testing.expectf(t, cbor.load(&m, enc, &out, spec, nil, {budget = {steps = 100}}, context.temp_allocator) == nil, "load %v failed", spec)
		testing.expect_value(t, out, orig)
	}

	// Non-preferred CBOR rejected by `.Preferred`.
	non_pref := []u8{0xA2, 0x61, 'a', 0x18, 0x01, 0x61, 'b', 0x62, 'o', 'k'}
	vp: testkit.Model_Load_Item
	testing.expect(t, cbor.load(&m, non_pref, &vp, .Preferred, nil, {}, context.temp_allocator) != nil)
	testing.expect_value(t, cbor.load(&m, non_pref, &vp, .Cbor, nil, {}, context.temp_allocator), nil)
	testing.expect_value(t, vp, testkit.Model_Load_Item{a = 1, b = "ok"})

	// Streaming binary floats (f32, multiple_of f64, -0.0 f64, Decimal, Number_Text).
	Num_Rec :: struct { f: f32, m: f64 `model:"multiple_of=0.5"`, z: f64, d: model.Decimal, nt: model.Number_Text }
	nm, ncerr := model.compile(nil, Num_Rec); defer model.destroy(&nm); testing.expect_value(t, ncerr, nil)
	norig := Num_Rec{f = 1.5, m = 2.5, z = -0.0, d = {text = "3.25"}, nt = {text = "4.5"}}
	nenc, nderr := cbor.dump(&nm, &norig, .Cbor, {}, {}, nil, context.temp_allocator); testing.expect_value(t, nderr, nil)
	nout: Num_Rec; testing.expect_value(t, cbor.load(&nm, nenc, &nout, .Cbor, nil, {}, context.temp_allocator), nil)
	testing.expect(t, nout.f == 1.5 && nout.m == 2.5 && nout.z == 0 && nout.d.text == "3.25" && nout.nt.text == "4.5")
	// G007-F03: `cbor.load` refuses foreign `Load_Opts.format`.
	bad_fmt := cbor.load(&m, dup_src[:], &vp, .Cbor, nil, {format = tape.Dsv_Options{}}, context.temp_allocator)
	testing.expect_value(t, bad_fmt, model.Error(model.Model_Error{kind = .Bad_Option, want = {text = "format"}}))

	free_all(context.temp_allocator)
}

@(test)
cbor_dump_stack_spill_non_struct_roots_and_allocs :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ms, mserr := model.compile(nil, testkit.Model_Spill_Rec)
	defer model.destroy(&ms)
	testing.expect_value(t, mserr, nil)

	pad_src := strings.repeat("abcdefghij", 450)
	defer delete(pad_src)

	testkit.model_expect_spill_zero_temp(
		t,
		&ms,
		pad_src,
		[]int{0, 16, 32, 33, 128, 3500, 3580, 3600, 4080, 4100, 4400},
		[]write.Options{{}},
		12.5,
		"123456789012345678901234567890",
		proc(m: ^model.Model(testkit.Model_Spill_Rec), v: ^testkit.Model_Spill_Rec, _: write.Options, a: runtime.Allocator) -> ([]u8, model.Error) {
			return cbor.dump(m, v, .Cbor, {}, {}, nil, a)
		},
	)

	for n in ([]int{3550, 3600, 4080, 4120}) {
		rec := testkit.Model_Spill_Rec{
			pad     = pad_src[:n],
			tail    = "tail-value-1234567890",
			escaped = "quote:\" slash:\\ 日本語",
			num     = 42.5,
			nt      = {text = "9999999999999999999999"},
		}
		expect_dump_parity(t, &ms, &rec, .Cbor)
		expect_dump_parity(t, &ms, &rec, .Preferred)
	}

	// Non-struct roots: slices, primitive list NaN pointer, cyclic pointer.
	m_i64_slice, e1 := model.compile(nil, []i64)
	defer model.destroy(&m_i64_slice)
	testing.expect_value(t, e1, nil)
	i64s := []i64{-1, 0, 42, max(i64)}
	expect_dump_parity(t, &m_i64_slice, &i64s, .Cbor)
	expect_dump_parity(t, &m_i64_slice, &i64s, .Preferred)

	m_f64_slice, e2 := model.compile(nil, []f64)
	defer model.destroy(&m_f64_slice)
	testing.expect_value(t, e2, nil)
	f64s := []f64{1.0, 2.5, -0.0}
	expect_dump_parity(t, &m_f64_slice, &f64s, .Cbor)
	expect_dump_parity(t, &m_f64_slice, &f64s, .Preferred)

	testkit.model_expect_f64_nan_pointer(t, &m_f64_slice, proc(m: ^model.Model([]f64), v: ^[]f64, sink: ^model.Sink) -> ([]u8, model.Error) {
		return cbor.dump(m, v, .Cbor, {}, {}, sink)
	})

	testkit.model_expect_cycle_depth(t, proc(m: ^model.Model(testkit.Model_Cycle), v: ^testkit.Model_Cycle) -> ([]u8, model.Error) {
		return cbor.dump(m, v)
	})
}
