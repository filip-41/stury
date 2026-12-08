// Streaming `msgpack.load` and `msgpack.dump` / `msgpack.dump_to` tests:
// round-trips, parity with `model.dump_document` + `msgpack.write`, spec & dup policies, constraints, sinks, and OOM.
package msgpack_tests

import "base:runtime"
import "core:io"
import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/schema/model"
import "stury:lib/schema/rules"
import "stury:formats/msgpack"
import "stury:testkit"

@(private = "file")
expect_mp_dump_parity :: proc(
	t: ^testing.T,
	m: ^model.Model($T),
	v: ^T,
	spec := msgpack.Spec.Msgpack,
	opts := model.Dump_Opts{},
	wopts := msgpack.Write_Options{},
	loc := #caller_location,
) {
	s := spec
	fmt_ops := testkit.Model_Parity_Format{
		name        = "msgpack",
		ctx         = &s,
		exact_bytes = wopts.sort_keys || wopts.node != tape.ROOT,
		write_doc   = proc(ctx: rawptr, doc: ^tape.Document, wo: write.Options, a: runtime.Allocator) -> ([]u8, tape.Facts, write.Error) {
			return msgpack.write(doc, (^msgpack.Spec)(ctx)^, wo, a)
		},
		validate = proc(ctx: rawptr, src: []u8) -> tape.Error {
			return msgpack.validate(src, (^msgpack.Spec)(ctx)^)
		},
		build_doc = proc(ctx: rawptr, src: []u8, a: runtime.Allocator) -> (tape.Document, tape.Error) {
			return msgpack.build(src, (^msgpack.Spec)(ctx)^, {}, a)
		},
	}
	dump_fn :: proc(ctx: rawptr, m: ^model.Model(T), v: ^T, o: model.Dump_Opts, wo: write.Options, a: runtime.Allocator) -> ([]u8, model.Error) {
		return msgpack.dump(m, v, (^msgpack.Spec)(ctx)^, o, wo, nil, a)
	}
	dump_to_fn :: proc(ctx: rawptr, w: io.Writer, m: ^model.Model(T), v: ^T, o: model.Dump_Opts, wo: write.Options, a: runtime.Allocator) -> model.Error {
		return msgpack.dump_to(w, m, v, (^msgpack.Spec)(ctx)^, o, wo, nil, a)
	}
	testkit.model_expect_dump_parity(t, fmt_ops, m, v, dump_fn, dump_to_fn, opts, wopts, loc)
}

@(test)
msgpack_model_load_and_dump_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)

	nested_bytes := testkit.hex("81 a6 6e6573746564 93 01 c3 c0", context.allocator) // {"nested": [1, true, nil]}
	defer delete(nested_bytes)
	ref_doc, berr := msgpack.build(nested_bytes)
	defer msgpack.destroy(&ref_doc)
	testing.expect_value(t, berr, nil)

	fix: testkit.Model_Complex_Fixture
	testkit.model_complex_fixture_init(t, &fix, rules.Node_Ref{&ref_doc, tape.ROOT}, num_text = "123456")
	defer testkit.model_complex_fixture_destroy(&fix)

	for spec in msgpack.Spec {
		for dopts in testkit.model_dump_opts_cases() {
			expect_mp_dump_parity(t, &fix.m, &fix.rec, spec, dopts, {})
			expect_mp_dump_parity(t, &fix.m, &fix.rec, spec, dopts, {sort_keys = true})
		}
	}

	testkit.model_expect_redaction(t, &fix, proc(m: ^model.Model(testkit.Model_Record), v: ^testkit.Model_Record, opts: model.Dump_Opts) -> ([]u8, model.Error) {
		return msgpack.dump(m, v, .Msgpack, opts)
	})

	// Stream load round-trip on a simpler loadable model (including defaults, constraints, timestamps, and `Fields_Set`).
	Item :: struct {
		name:       string    `model:"len>=2"`,
		count:      i64       `model:"optional,>=0,<=1000"`,
		score:      f64       `model:"optional"`,
		active:     bool,
		tags:       []string  `model:"optional"`,
		created_at: time.Time `model:"optional"`,
		set:        model.Fields_Set,
	}
	ireg: model.Registry
	defer model.destroy(&ireg)
	testing.expect_value(t, model.register(&ireg, Item, "count", i64(11)), nil)
	im, icerr := model.compile(&ireg, Item)
	defer model.destroy(&im)
	testing.expect_value(t, icerr, nil)

	src_item := Item{
		name       = "widget",
		count      = 42,
		score      = 3.5,
		active     = true,
		tags       = []string{"alpha", "β"},
		created_at = time.unix(1_700_000_000, 0),
	}
	for spec in msgpack.Spec {
		dumped, derr := msgpack.dump(&im, &src_item, spec, {}, {sort_keys = true})
		testing.expectf(t, derr == nil, "dump item %v: %v", spec, derr)
		defer delete(dumped)

		loaded: Item
		lerr := msgpack.load(&im, dumped, &loaded, spec, nil, {}, context.temp_allocator)
		defer free_all(context.temp_allocator)
		testing.expectf(t, lerr == nil, "load item %v: %v", spec, lerr)
		testing.expect_value(t, loaded.name, "widget")
		testing.expect_value(t, loaded.count, i64(42))
		testing.expect_value(t, loaded.score, 3.5)
		testing.expect_value(t, loaded.active, true)
		testing.expect(t, len(loaded.tags) == 2 && loaded.tags[0] == "alpha" && loaded.tags[1] == "β")
		testing.expect(t, time.diff(loaded.created_at, src_item.created_at) == 0)
	}
}

@(test)
msgpack_model_specs_dups_diagnostics_and_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Simple :: struct {
		name: string   `model:"len>=3"`,
		age:  i64      `model:"optional,>=0"`,
		tags: []string `model:"optional"`,
		set:  model.Fields_Set,
	}
	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Simple, "age", i64(18)), nil)
	m, cerr := model.compile(&reg, Simple)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	// 1. Default applied when optional field absent; `.Compact` rejects non-compact int (`0xcc 0x05` for 5).
	non_compact := testkit.hex("82 a4 6e616d65 a3 616263 a3 616765 cc 05", context.allocator)
	defer delete(non_compact)
	out: Simple
	testing.expect_value(t, msgpack.load(&m, non_compact, &out, .Msgpack, nil, {}, context.temp_allocator), nil)
	testing.expect_value(t, out.name, "abc")
	testing.expect_value(t, out.age, i64(5))
	free_all(context.temp_allocator)

	out_c: Simple
	cerr_compact := msgpack.load(&m, non_compact, &out_c, .Compact, nil, {}, context.temp_allocator)
	testing.expect(t, cerr_compact != nil)
	free_all(context.temp_allocator)

	// 2. Duplicate keys: `.Refuse` (default) refuses, `.Last` takes the last value.
	dup_src := testkit.hex("82 a4 6e616d65 a3 6f6c64 a4 6e616d65 a3 6e6577", context.allocator)
	defer delete(dup_src)
	out_dup: Simple
	testing.expect(t, msgpack.load(&m, dup_src, &out_dup, .Msgpack, nil, {dups = .Refuse}, context.temp_allocator) != nil)
	free_all(context.temp_allocator)

	out_last: Simple
	testing.expect_value(t, msgpack.load(&m, dup_src, &out_last, .Msgpack, nil, {dups = .Last}, context.temp_allocator), nil)
	testing.expect_value(t, out_last.name, "new")
	testing.expect_value(t, out_last.age, i64(18))
	free_all(context.temp_allocator)

	// 3. Constraint diagnostics collected into `model.Sink`, plus `budget.steps` (lax path).
	bad_vals := testkit.hex("82 a4 6e616d65 a1 78 a3 616765 ff", context.allocator) // name="x" (<3), age=-1 (<0)
	defer delete(bad_vals)
	sink: model.Sink
	defer model.destroy(&sink)
	out_bad: Simple
	lerr := msgpack.load(&m, bad_vals, &out_bad, .Msgpack, &sink, {budget = {steps = 1000}}, context.temp_allocator)
	testing.expect(t, lerr != nil && len(sink.entries) >= 2)
	free_all(context.temp_allocator)

	// 4. Budget exceeded on steps (2 containers: root map + tags array exceeds steps = 1).
	two_containers := testkit.hex("82 a4 6e616d65 a3 616263 a4 74616773 91 a1 78", context.allocator)
	defer delete(two_containers)
	out_b: Simple
	berr := msgpack.load(&m, two_containers, &out_b, .Msgpack, nil, {budget = {steps = 1}}, context.temp_allocator)
	testing.expect(t, berr != nil)
	free_all(context.temp_allocator)

	// 5. Invalid arguments to `load`, `dump`, `dump_to`.
	v := Simple{name = "alice", age = 30}
	testing.expect(t, msgpack.load((^model.Model(Simple))(nil), non_compact, &out) != nil)
	testing.expect(t, msgpack.load(&m, non_compact, (^Simple)(nil)) != nil)
	testing.expect(t, msgpack.load(&m, non_compact, &out, msgpack.Spec(99)) != nil)

	_, d1 := msgpack.dump((^model.Model(Simple))(nil), &v)
	testing.expect(t, d1 != nil)
	_, d2 := msgpack.dump(&m, (^Simple)(nil))
	testing.expect(t, d2 != nil)
	_, d3 := msgpack.dump(&m, &v, msgpack.Spec(99))
	testing.expect(t, d3 != nil)
	_, d4 := msgpack.dump(&m, &v, .Msgpack, {}, {indent = 2})
	testing.expect(t, d4 != nil)

	fail_sink := testkit.eof_sink()
	testing.expect(t, msgpack.dump_to({}, &m, &v) != nil)
	testing.expect(t, msgpack.dump_to(fail_sink, &m, &v) != nil)
	testing.expect(t, msgpack.dump_to(fail_sink, (^model.Model(Simple))(nil), &v) != nil)
	testing.expect(t, msgpack.dump_to(fail_sink, &m, (^Simple)(nil)) != nil)
	testing.expect(t, msgpack.dump_to(fail_sink, &m, &v, msgpack.Spec(99)) != nil)
	testing.expect(t, msgpack.dump_to(fail_sink, &m, &v, .Msgpack, {}, {indent = 2}) != nil)

	// 6. OOM sweep on `msgpack.load` and `msgpack.dump`.
	dumped_ok, derr_ok := msgpack.dump(&m, &v, .Compact)
	testing.expect_value(t, derr_ok, nil)
	defer delete(dumped_ok)

	Sweep_Load :: struct {
		m:   ^model.Model(Simple),
		src: []u8,
	}
	run_load :: proc(data: rawptr, a: runtime.Allocator) {
		s := (^Sweep_Load)(data)
		dst: Simple
		if err := msgpack.load(s.m, s.src, &dst, .Compact, nil, {}, a); err == nil {
			delete(dst.name, a)
		}
	}
	swl := testkit.sweep_failures(run_load, &Sweep_Load{&m, dumped_ok})
	testing.expectf(t, swl.bad == 0 && swl.refused >= 1, "msgpack.load OOM sweep: %v", swl)

	Sweep_Dump :: struct {
		m: ^model.Model(Simple),
		v: ^Simple,
	}
	run_dump :: proc(data: rawptr, a: runtime.Allocator) {
		s := (^Sweep_Dump)(data)
		out_b, err := msgpack.dump(s.m, s.v, .Compact, {}, {}, nil, a)
		if err == nil {
			delete(out_b, a)
		}
	}
	swd := testkit.sweep_failures(run_dump, &Sweep_Dump{&m, &v})
	testing.expectf(t, swd.bad == 0 && swd.refused >= 1, "msgpack.dump OOM sweep: %v", swd)
}

@(test)
msgpack_model_direct_dump_spill_capture_keys_and_temp_zero :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Child :: struct {
		a:   i64,
		msg: string,
	}
	Big :: struct {
		long_field_name_exceeding_thirty_one_bytes_fixstr_limit: string,
		utf8_key_field:                                          i64 `stury:"clé_🚀"`,
		items:                                                   []Child,
		blob:                                                    string,
		extra:                                                   map[string]rules.Value `stury:",unknown"`,
		empty_list:                                              []i64,
		empty_map:                                               map[string]i64,
		set:                                                     model.Fields_Set,
	}

	reg: model.Registry
	defer model.destroy(&reg)
	m, cerr := model.compile(&reg, Big)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	items := make([]Child, 220)
	defer delete(items)
	for i in 0 ..< len(items) {
		items[i] = {a = i64(i) - 100, msg = "payload-entry-0123456789"}
	}
	blob := strings.repeat("0123456789abcdef", 300) // 4800 B (> 4 KiB stack buffer)
	defer delete(blob)
	extra := make(map[string]rules.Value)
	defer delete(extra)
	extra["k1"] = i64(12345)
	extra["k2"] = "captured-value"
	extra["k3"] = true

	big := Big{
		long_field_name_exceeding_thirty_one_bytes_fixstr_limit = "long-key-ok",
		utf8_key_field                                          = -99999,
		items                                                   = items,
		blob                                                    = blob,
		extra                                                   = extra,
	}

	// Parity for both specs across 4 KiB stack spill, capture, long keys, and UTF-8 keys.
	for spec in msgpack.Spec {
		expect_mp_dump_parity(t, &m, &big, spec, {}, {})
		expect_mp_dump_parity(t, &m, &big, spec, {exclude_none = true}, {})
	}

	// Zero temp_allocator usage on direct fast path (plain struct without capture/omit).
	Plain :: struct {
		id:    i64,
		name:  string,
		score: f64,
		flag:  bool,
		tags:  []string,
	}
	preg: model.Registry
	defer model.destroy(&preg)
	pm, pcerr := model.compile(&preg, Plain)
	defer model.destroy(&pm)
	testing.expect_value(t, pcerr, nil)

	pv := Plain{id = 7, name = "widget", score = 1.5, flag = true, tags = {"a", "b"}}
	temp_track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&temp_track, context.temp_allocator)
	defer mem.tracking_allocator_destroy(&temp_track)
	saved_temp := context.temp_allocator
	context.temp_allocator = mem.tracking_allocator(&temp_track)
	defer context.temp_allocator = saved_temp

	for spec in msgpack.Spec {
		raw, derr := msgpack.dump(&pm, &pv, spec)
		testing.expectf(t, derr == nil && len(raw) > 0, "direct dump with zero temp alloc spec=%v: %v", spec, derr)
		delete(raw)
	}
	testing.expect_value(t, temp_track.total_allocation_count, 0)

	// Non-finite floats are refused cleanly with `.Non_Finite`.
	Float_Box :: struct {
		x: f64,
		y: f32,
	}
	freg: model.Registry
	defer model.destroy(&freg)
	fm, fcerr := model.compile(&freg, Float_Box)
	defer model.destroy(&fm)
	testing.expect_value(t, fcerr, nil)

	bad_f64 := Float_Box{x = math.nan_f64(), y = 1.0}
	_, f1 := msgpack.dump(&fm, &bad_f64, .Compact)
	testing.expect(t, f1 != nil)
	bad_f32 := Float_Box{x = 1.0, y = math.inf_f32(1)}
	_, f2 := msgpack.dump(&fm, &bad_f32, .Msgpack)
	testing.expect(t, f2 != nil)

	// Invalid UTF-8 string is refused cleanly.
	bad_bytes := [?]u8{0xff, 0xfe}
	bad_utf8 := Plain{name = string(bad_bytes[:])}
	_, uerr := msgpack.dump(&pm, &bad_utf8, .Compact)
	testing.expect(t, uerr != nil)

	// OOM sweep across 4 KiB spill boundary.
	Sweep_Big :: struct {
		m: ^model.Model(Big),
		v: ^Big,
	}
	run_big :: proc(data: rawptr, a: runtime.Allocator) {
		s := (^Sweep_Big)(data)
		out_b, err := msgpack.dump(s.m, s.v, .Compact, {}, {}, nil, a)
		if err == nil {
			delete(out_b, a)
		}
	}
	context.temp_allocator = saved_temp
	swb := testkit.sweep_failures(run_big, &Sweep_Big{&m, &big})
	testing.expectf(t, swb.bad == 0 && swb.refused >= 1, "msgpack.dump spill OOM sweep: %v", swb)

	// Zero / nil allocator fails cleanly on spilled payload.
	for bad_alloc in ([?]runtime.Allocator{mem.nil_allocator(), {}}) {
		_, aerr := msgpack.dump(&m, &big, .Compact, {}, {}, nil, bad_alloc)
		testing.expect(t, aerr != nil)
	}
}
