// Direct-buffer `json.dump` / `json.dump_to` parity against `model.dump_document` + `json.write`,
// streaming `json.load` spec/dup-policy coverage, and OOM / short-resize safety.
package json_tests

import "base:runtime"
import "core:io"
import "core:strings"
import "core:testing"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/schema/model"
import "stury:lib/schema/rules"
import "stury:testkit"

@(private = "file")
JSON_PARITY_FMT :: testkit.Model_Parity_Format{
	name        = "json",
	exact_bytes = true,
	write_doc   = proc(_: rawptr, doc: ^tape.Document, wo: write.Options, a: runtime.Allocator) -> ([]u8, tape.Facts, write.Error) {
		return json.write(doc, .Json, wo, a)
	},
}

@(private = "file")
expect_dump_parity :: proc(
	t: ^testing.T,
	m: ^model.Model($T),
	v: ^T,
	opts := model.Dump_Opts{},
	wopts := json.Write_Options{},
	loc := #caller_location,
) {
	testkit.model_expect_dump_parity(
		t, JSON_PARITY_FMT, m, v,
		proc(_: rawptr, m: ^model.Model(T), v: ^T, o: model.Dump_Opts, wo: write.Options, a: runtime.Allocator) -> ([]u8, model.Error) {
			return json.dump(m, v, o, wo, nil, a)
		},
		proc(_: rawptr, w: io.Writer, m: ^model.Model(T), v: ^T, o: model.Dump_Opts, wo: write.Options, a: runtime.Allocator) -> model.Error {
			return json.dump_to(w, m, v, o, wo, nil, a)
		},
		opts, wopts, loc,
	)
}

@(test)
json_dump_parity_complex_types_and_options :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ref_src := transmute([]u8)string(`{"nested":[1,true,null,"hi"]}`)
	ref_doc, berr := json.build(ref_src)
	defer tape.destroy(&ref_doc)
	testing.expect_value(t, berr, nil)

	fix: testkit.Model_Complex_Fixture
	testkit.model_complex_fixture_init(t, &fix, rules.Node_Ref{&ref_doc, tape.ROOT})
	defer testkit.model_complex_fixture_destroy(&fix)

	wopts_cases := [?]json.Write_Options{
		{},
		{indent = 2},
		{indent = 4},
		{tab = true},
		{ascii = true},
		{indent = 2, ascii = true},
		{sort_keys = true},
		{sort_keys = true, indent = 2},
		{framing = .Lines},
		{framing = .Seq},
		{framing = .Seq, indent = 2},
	}

	for dopts in testkit.model_dump_opts_cases() {
		expect_dump_parity(t, &fix.m, &fix.rec, dopts, {})
		expect_dump_parity(t, &fix.m, &fix.rec, dopts, {indent = 2, ascii = true})
	}
	for wopts in wopts_cases {
		expect_dump_parity(t, &fix.m, &fix.rec, {}, wopts)
	}

	testkit.model_expect_redaction(t, &fix, proc(m: ^model.Model(testkit.Model_Record), v: ^testkit.Model_Record, opts: model.Dump_Opts) -> ([]u8, model.Error) {
		return json.dump(m, v, opts)
	})

	// Whole float strips `.0` in JSON model dump.
	plain, perr := json.dump(&fix.m, &fix.rec)
	defer delete(plain)
	testing.expect_value(t, perr, nil)
	testing.expect(t, strings.contains(string(plain), `"whole_f64":396,`))
}

@(test)
json_dump_deep_nesting_refusals_and_oom :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Deep nesting > 64 levels grows `Json_Dump` container stack cleanly and matches `model.dump_document`.
	mn, cerr := model.compile(&model.Registry{}, testkit.Model_Chain_Node)
	defer model.destroy(&mn)
	testing.expect_value(t, cerr, nil)

	nodes := testkit.model_chain_make(90)
	defer delete(nodes)
	expect_dump_parity(t, &mn, &nodes[0], {}, {})
	expect_dump_parity(t, &mn, &nodes[0], {}, {indent = 2})

	// 2-6. Standard checked refusals, invalid UTF-8 / Number_Text, nil model/sink, foreign format.
	testkit.model_expect_checked_refusals(
		t,
		proc(m: ^model.Model(testkit.Model_Checked), v: ^testkit.Model_Checked, opts: model.Dump_Opts, wopts: write.Options, sink: ^model.Sink) -> ([]u8, model.Error) {
			return json.dump(m, v, opts, wopts, sink)
		},
		proc(w: io.Writer, m: ^model.Model(testkit.Model_Checked), v: ^testkit.Model_Checked) -> model.Error {
			return json.dump_to(w, m, v)
		},
	)

	// 7-8. Failing sink + OOM via nil/zero/short-resize allocators.
	big_fix: testkit.Model_Big_Fixture
	testkit.model_big_fixture_init(t, &big_fix)
	defer testkit.model_big_fixture_destroy(&big_fix)

	testkit.model_expect_big_io_and_oom(
		t,
		&big_fix,
		proc(m: ^model.Model(testkit.Model_Big), v: ^testkit.Model_Big, a: runtime.Allocator) -> ([]u8, model.Error) {
			return json.dump(m, v, {}, {}, nil, a)
		},
		proc(w: io.Writer, m: ^model.Model(testkit.Model_Big), v: ^testkit.Model_Big) -> model.Error {
			return json.dump_to(w, m, v)
		},
	)

	SR_Ctx :: struct { fix: ^testkit.Model_Big_Fixture, wopts: json.Write_Options }
	for wopts in ([?]json.Write_Options{{}, {indent = 2}, {ascii = true}}) {
		ctx := SR_Ctx{&big_fix, wopts}
		testkit.model_expect_short_resize_oom(t, "json.dump", &ctx, proc(p: rawptr, a: runtime.Allocator) -> ([]u8, model.Error) {
			c := (^SR_Ctx)(p)
			return json.dump(&c.fix.m, &c.fix.big, {}, c.wopts, nil, a)
		})
	}
	// C1 (G012-F01): `dump` / `dump_to` route `jcs = true` through `model.dump_out` / `dump_to_out`.
	Jcs_Rec :: struct { z, a: i64, n: model.Number_Text }
	mj, mjerr := model.compile(nil, Jcs_Rec)
	defer model.destroy(&mj)
	testing.expect_value(t, mjerr, nil)
	jv := Jcs_Rec{z = 2, a = 1, n = {text = "1.0"}}
	jout, jerr := json.dump(&mj, &jv, {}, {jcs = true})
	defer delete(jout)
	testing.expect(t, jerr == nil && string(jout) == `{"a":1,"n":1,"z":2}`)
	var_buf: strings.Builder; defer strings.builder_destroy(&var_buf)
	testing.expect_value(t, json.dump_to(strings.to_writer(&var_buf), &mj, &jv, {}, {jcs = true}), nil)
	testing.expect_value(t, strings.to_string(var_buf), `{"a":1,"n":1,"z":2}`)
	// C4: `non_finite` rejected on `dump` and `dump_to` (including with `jcs = true`).
	_, nfe := json.dump(&mj, &jv, {}, {non_finite = true})
	testing.expect_value(t, nfe, model.Error(write.Error(tape.Bad_Option{"options"})))
	testing.expect_value(t, json.dump_to(strings.to_writer(&var_buf), &mj, &jv, {}, {jcs = true, non_finite = true}), model.Error(write.Error(tape.Bad_Option{"options"})))
}

@(test)
json_load_specs_and_duplicate_policies :: proc(t: ^testing.T) {
	testkit.deadline(t)
	m, cerr := model.compile(&model.Registry{}, testkit.Model_Load_Item)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	dup_src := transmute([]u8)string(`{"a":1,"a":2,"b":"ok"}`)
	testkit.model_expect_load_dups(t, &m, dup_src, proc(m: ^model.Model(testkit.Model_Load_Item), src: []u8, out: ^testkit.Model_Load_Item, opts: model.Load_Opts, a: runtime.Allocator) -> model.Error {
		return json.load(m, src, out, .Json, nil, opts, a)
	})

	// JSONC and JSON5 specs with step budget (lax walk).
	v_c: testkit.Model_Load_Item
	testing.expect_value(t, json.load(&m, transmute([]u8)string(`/* c */ {"a": 7, "b": "c",}`), &v_c, .Jsonc, nil, {budget = {steps = 100}}, context.temp_allocator), nil)
	testing.expect_value(t, v_c, testkit.Model_Load_Item{a = 7, b = "c"})

	v_5: testkit.Model_Load_Item
	testing.expect_value(t, json.load(&m, transmute([]u8)string(`{a: 0x10, b: 'five',}`), &v_5, .Json5, nil, {}, context.temp_allocator), nil)
	testing.expect_value(t, v_5, testkit.Model_Load_Item{a = 16, b = "five"})

	// G012-F05: foreign `opts.format` rejected.
	testing.expect_value(t, json.load(&m, transmute([]u8)string(`{}`), &v_5, .Json, nil, {format = tape.Dsv_Options{}}, context.temp_allocator), model.Error(model.Model_Error{kind = .Bad_Option, want = {text = "format"}}))
	// B-NODES: `budget.nodes` enforced across skipped unknown fields.
	bn_te, bn_ok := json.load(&m, transmute([]u8)string(`{"unknown":[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24]}`), &v_5, .Json, nil, {budget = {nodes = 10}}, context.temp_allocator).(tape.Error)
	bn_exc, bn_is_exc := bn_te.(tape.Exceeded)
	testing.expect(t, bn_ok && bn_is_exc && bn_exc.kind == .Nodes)

	free_all(context.temp_allocator)
}

@(test)
json_dump_stack_spill_non_struct_roots_capture_custom_and_temp_alloc :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Stack-buffer spill boundary: sweep string lengths across compact and pretty slop boundaries.
	ms, mserr := model.compile(nil, testkit.Model_Spill_Rec)
	defer model.destroy(&ms)
	testing.expect_value(t, mserr, nil)

	pad_src := strings.repeat("abcdefghij", 450)
	defer delete(pad_src)

	testkit.model_expect_spill_zero_temp(
		t,
		&ms,
		pad_src,
		[]int{0, 16, 32, 33, 128, 1950, 2000, 2048, 3700, 3750, 3800, 4090, 4100, 4400},
		[]write.Options{{}, {indent = 2}, {ascii = true}, {framing = .Lines}, {framing = .Seq, indent = 2}},
		12.0,
		"12345678901234567890",
		proc(m: ^model.Model(testkit.Model_Spill_Rec), v: ^testkit.Model_Spill_Rec, wopts: write.Options, a: runtime.Allocator) -> ([]u8, model.Error) {
			return json.dump(m, v, {}, wopts, nil, a)
		},
	)

	// Verify exact parity right across the 4096-byte stack spill boundary.
	for n in ([]int{1980, 2020, 3740, 3770, 4080, 4120}) {
		rec := testkit.Model_Spill_Rec{
			pad     = pad_src[:n],
			tail    = "tail-value-123456789012345678901234567890",
			escaped = "quote:\" slash:\\ 日本語",
			num     = 42.0,
			nt      = {text = "9999999999999999999999"},
		}
		expect_dump_parity(t, &ms, &rec, {}, {})
		expect_dump_parity(t, &ms, &rec, {}, {indent = 2})
		expect_dump_parity(t, &ms, &rec, {}, {indent = 2, ascii = true})
		expect_dump_parity(t, &ms, &rec, {}, {framing = .Lines})
		expect_dump_parity(t, &ms, &rec, {}, {framing = .Seq})
	}

	// 2. Non-struct roots: slices, maps, scalars, primitive list NaN pointer.
	m_i64_slice, e1 := model.compile(nil, []i64)
	defer model.destroy(&m_i64_slice)
	testing.expect_value(t, e1, nil)
	i64s := []i64{-1, 0, 42, max(i64)}
	expect_dump_parity(t, &m_i64_slice, &i64s, {}, {})
	expect_dump_parity(t, &m_i64_slice, &i64s, {}, {indent = 2})

	m_f64_slice, e2 := model.compile(nil, []f64)
	defer model.destroy(&m_f64_slice)
	testing.expect_value(t, e2, nil)
	f64s := []f64{1.0, 2.5, -0.0}
	expect_dump_parity(t, &m_f64_slice, &f64s, {}, {})
	expect_dump_parity(t, &m_f64_slice, &f64s, {}, {indent = 2})

	testkit.model_expect_f64_nan_pointer(t, &m_f64_slice, proc(m: ^model.Model([]f64), v: ^[]f64, sink: ^model.Sink) -> ([]u8, model.Error) {
		return json.dump(m, v, {}, {}, sink)
	})

	m_map, e3 := model.compile(nil, map[string]i64)
	defer model.destroy(&m_map)
	testing.expect_value(t, e3, nil)
	rm := make(map[string]i64)
	defer delete(rm)
	rm["b"] = 2
	rm["a"] = 1
	expect_dump_parity(t, &m_map, &rm, {}, {})
	expect_dump_parity(t, &m_map, &rm, {}, {indent = 2})

	m_str, e4 := model.compile(nil, string)
	defer model.destroy(&m_str)
	testing.expect_value(t, e4, nil)
	rs := "hello world"
	expect_dump_parity(t, &m_str, &rs, {}, {})

	// 3. List-of-structs frame reuse (both empty structs and populated structs) + custom carrier + capture + long bytes/hex.
	Point :: struct {
		x, y: i64,
	}
	Empty_St :: struct {
		hidden: string `model:"write_only,optional"`,
	}
	Wrapped :: struct {
		val: i64,
	}
	Carrier_St :: struct {
		doubled: i64,
	}
	Cap_Host :: struct {
		a:       i32,
		wide:    b32,
		cs:      cstring,
		nil_cs:  cstring,
		pts:     []Point,
		empties: []Empty_St,
		custom:  Wrapped,
		big_b64: []u8,
		big_hex: model.Hex,
		extra:   map[string]i32 `stury:",unknown"`,
	}

	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register_custom(&reg, model.Custom(Wrapped, Carrier_St){
		from = proc(c: ^Carrier_St, out: ^Wrapped, a: runtime.Allocator) -> model.Error_Kind {
			out.val = c.doubled / 2
			return .None
		},
		to = proc(v: ^Wrapped, a: runtime.Allocator) -> (Carrier_St, model.Error_Kind) {
			if v.val < 0 {
				return {}, .Custom
			}
			return {doubled = v.val * 2}, .None
		},
	}), runtime.Allocator_Error.None)

	mc, mcerr := model.compile(&reg, Cap_Host)
	defer model.destroy(&mc)
	testing.expect_value(t, mcerr, nil)

	big_raw := make([]u8, 600)
	defer delete(big_raw)
	for i in 0 ..< len(big_raw) {
		big_raw[i] = u8(i & 0xFF)
	}
	extra := make(map[string]i32)
	defer delete(extra)
	extra["z_extra"] = 9
	extra["b_extra"] = 4

	host := Cap_Host{
		a       = 1,
		wide    = true,
		cs      = "cstr-ok",
		nil_cs  = nil,
		pts     = {{1, 2}, {3, 4}, {5, 6}},
		empties = {{hidden = "a"}, {hidden = "b"}},
		custom  = {val = 21},
		big_b64 = big_raw,
		big_hex = model.Hex(big_raw),
		extra   = extra,
	}
	expect_dump_parity(t, &mc, &host, {}, {})
	expect_dump_parity(t, &mc, &host, {}, {indent = 2})
	expect_dump_parity(t, &mc, &host, {redact_paths = []string{"/pts/1/x", "/extra/z_extra"}}, {})
	expect_dump_parity(t, &mc, &host, {redact_paths = []string{"/pts/1"}}, {indent = 2})

	// Capture duplicate key reports exact JSON pointer even without sink.
	dup_extra := make(map[string]i32)
	defer delete(dup_extra)
	dup_extra["a"] = 99
	bad_cap := host
	bad_cap.extra = dup_extra
	_, cap_err := json.dump(&mc, &bad_cap)
	defer model.error_destroy(cap_err)
	cap_me, is_cap_me := cap_err.(model.Model_Error)
	testing.expectf(t, is_cap_me && cap_me.kind == .Duplicate_Key && cap_me.pointer == "/a", "capture dup: %v", cap_err)

	// Custom converter failure reports pointer into sink.
	bad_cust := host
	bad_cust.custom = {val = -1}
	cust_sink: model.Sink
	defer model.destroy(&cust_sink)
	_, cust_err := json.dump(&mc, &bad_cust, {}, {}, &cust_sink)
	cust_me, is_cust_me := cust_err.(model.Model_Error)
	testing.expectf(t, is_cust_me && cust_me.kind == .Custom, "custom fail: %v", cust_err)
	testing.expect(t, len(cust_sink.entries) == 1 && cust_sink.entries[0].pointer == "/custom")

	testkit.model_expect_cycle_depth(t, proc(m: ^model.Model(testkit.Model_Cycle), v: ^testkit.Model_Cycle) -> ([]u8, model.Error) {
		return json.dump(m, v)
	})
}


