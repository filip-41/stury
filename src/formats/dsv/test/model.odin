// `dsv.load`, `dsv.dump`, and `dsv.dump_to` tests: CSV/TSV/Plain round-trips, headerless positional rows,
// parity with `model.dump_document` + `dsv.write`, constraints, defaults, redaction, dup policies, and OOM.
package dsv_tests

import "base:runtime"
import "core:bytes"
import "core:io"
import "core:math"
import "core:mem"
import "core:testing"
import "stury:formats/dsv"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/schema/model"
import "stury:testkit"

@(private = "file")
expect_dsv_dump_parity :: proc(
	t: ^testing.T,
	m: ^model.Model($T),
	v: ^T,
	spec := dsv.Spec.Csv,
	opts := model.Dump_Opts{},
	wopts := dsv.Write_Options{},
	loc := #caller_location,
) {
	s := spec
	fmt_ops := testkit.Model_Parity_Format{
		name        = "dsv",
		ctx         = &s,
		exact_bytes = true,
		write_doc   = proc(ctx: rawptr, doc: ^tape.Document, wo: write.Options, a: runtime.Allocator) -> ([]u8, tape.Facts, write.Error) {
			return dsv.write(doc, (^dsv.Spec)(ctx)^, wo, a)
		},
		validate = proc(ctx: rawptr, src: []u8) -> tape.Error {
			return dsv.validate(src, (^dsv.Spec)(ctx)^)
		},
	}
	dump_fn :: proc(ctx: rawptr, m: ^model.Model(T), v: ^T, o: model.Dump_Opts, wo: write.Options, a: runtime.Allocator) -> ([]u8, model.Error) {
		return dsv.dump(m, v, (^dsv.Spec)(ctx)^, o, wo, nil, a)
	}
	dump_to_fn :: proc(ctx: rawptr, w: io.Writer, m: ^model.Model(T), v: ^T, o: model.Dump_Opts, wo: write.Options, a: runtime.Allocator) -> model.Error {
		return dsv.dump_to(w, m, v, (^dsv.Spec)(ctx)^, o, wo, nil, a)
	}
	testkit.model_expect_dump_parity(t, fmt_ops, m, v, dump_fn, dump_to_fn, opts, wopts, loc)
}

@(test)
dsv_model_load_and_dump_roundtrip_all_specs :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Row :: struct {
		name:   string `model:"len>=2"`,
		count:  i64    `model:"optional,>=0,<=1000"`,
		ratio:  f64    `model:"optional"`,
		active: bool,
		secret: string `model:"secret,optional"`,
		hidden: string `model:"write_only,optional"`,
		set:    model.Fields_Set,
	}

	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Row, "count", i64(7)), nil)

	m, cerr := model.compile(&reg, []Row)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	rows := []Row{
		{name = "alpha", count = 10, ratio = 1.5, active = true, secret = "tok-1", hidden = "drop-me"},
		{name = "beta", count = 7, ratio = -2.25, active = false, secret = "tok-2", hidden = "drop-me-2"},
	}

	// Parity across Csv, Tsv, Plain + dump options (redact, check, etc.).
	for spec in dsv.Spec {
		expect_dsv_dump_parity(t, &m, &rows, spec)
		expect_dsv_dump_parity(t, &m, &rows, spec, {redact = true})
		expect_dsv_dump_parity(t, &m, &rows, spec, {check = true})

		dumped, derr := dsv.dump(&m, &rows, spec)
		testing.expectf(t, derr == nil, "dsv.dump %v failed: %v", spec, derr)
		defer delete(dumped)
		testing.expect(t, !bytes.contains(dumped, transmute([]u8)string("drop-me")))

		loaded: []Row
		defer model.free_value(&loaded, type_info_of([]Row), context.allocator)
		lerr := dsv.load(&m, dumped, &loaded, spec)
		testing.expectf(t, lerr == nil, "dsv.load %v failed: %v", spec, lerr)
		testing.expect_value(t, len(loaded), 2)
		if len(loaded) == 2 {
			testing.expect_value(t, loaded[0].name, "alpha")
			testing.expect_value(t, loaded[0].count, i64(10))
			testing.expect_value(t, loaded[0].ratio, 1.5)
			testing.expect_value(t, loaded[0].active, true)
			testing.expect_value(t, loaded[1].name, "beta")
			testing.expect_value(t, loaded[1].count, i64(7))
			testing.expect_value(t, loaded[1].ratio, -2.25)
			testing.expect_value(t, loaded[1].active, false)
		}
	}

	// Redaction hides secret field values with the default mask.
	redacted, rerr := dsv.dump(&m, &rows, .Csv, {redact = true})
	defer delete(redacted)
	testing.expect_value(t, rerr, nil)
	testing.expect(t, !bytes.contains(redacted, transmute([]u8)string("tok-1")))
	testing.expect(t, bytes.contains(redacted, transmute([]u8)string(model.DEFAULT_REDACT_MASK)))

	// Custom delimiter, empty nullable cells, omitted-column defaults, & headerless positional rows (`dsv_opts`).
	Simple :: struct {
		name:  string     `model:"len>=2"`,
		score: i64        `model:"optional,>=0"`,
		note:  Maybe(i64) `model:"optional"`,
	}
	sreg: model.Registry
	defer model.destroy(&sreg)
	testing.expect_value(t, model.register(&sreg, Simple, "score", i64(99)), nil)
	sm, scerr := model.compile(&sreg, []Simple)
	defer model.destroy(&sm)
	testing.expect_value(t, scerr, nil)

	semi_csv := transmute([]u8)string("name;score;note\nalice;42;7\nbob;15;\n")
	semi_rows: []Simple
	defer model.free_value(&semi_rows, type_info_of([]Simple), context.allocator)
	testing.expect_value(t, dsv.load(&sm, semi_csv, &semi_rows, .Csv, dsv_opts = {delimiter = ';'}), nil)
	testing.expect_value(t, len(semi_rows), 2)
	if len(semi_rows) == 2 {
		testing.expect_value(t, semi_rows[0], Simple{name = "alice", score = 42, note = i64(7)})
		testing.expect_value(t, semi_rows[1], Simple{name = "bob", score = 15, note = nil})
	}

	omitted_col := transmute([]u8)string("name\nalice\nbob\n")
	def_rows: []Simple
	defer model.free_value(&def_rows, type_info_of([]Simple), context.allocator)
	testing.expect_value(t, dsv.load(&sm, omitted_col, &def_rows, .Csv), nil)
	testing.expect_value(t, len(def_rows), 2)
	if len(def_rows) == 2 {
		testing.expect_value(t, def_rows[0], Simple{name = "alice", score = 99, note = nil})
		testing.expect_value(t, def_rows[1], Simple{name = "bob", score = 99, note = nil})
	}

	no_hdr := transmute([]u8)string("ada,36,5\nlinus,55,\n")
	pos_rows: []Simple
	defer model.free_value(&pos_rows, type_info_of([]Simple), context.allocator)
	testing.expect_value(t, dsv.load(&sm, no_hdr, &pos_rows, .Csv, dsv_opts = {no_header = true}), nil)
	testing.expect_value(t, len(pos_rows), 2)
	if len(pos_rows) == 2 {
		testing.expect_value(t, pos_rows[0], Simple{name = "ada", score = 36, note = i64(5)})
		testing.expect_value(t, pos_rows[1], Simple{name = "linus", score = 55, note = nil})
	}
}

@(test)
dsv_model_dups_diagnostics_errors_and_oom :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Item :: struct {
		a:   i64    `model:">=0"`,
		b:   string `model:"len>=2"`,
		flt: f64    `model:"optional"`,
	}
	m, cerr := model.compile(nil, []Item)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	// Duplicate header policy: default `.Refuse` rejects, `.Last` and `.First` pick accordingly.
	dup_csv := transmute([]u8)string("a,a,b\n1,2,ok\n")
	out: []Item
	defer model.free_value(&out, type_info_of([]Item), context.allocator)
	derr := dsv.load(&m, dup_csv, &out)
	testing.expect(t, derr != nil)

	out_last: []Item
	defer model.free_value(&out_last, type_info_of([]Item), context.allocator)
	testing.expect_value(t, dsv.load(&m, dup_csv, &out_last, .Csv, nil, {dups = .Last}), nil)
	testing.expect(t, len(out_last) == 1 && out_last[0].a == 2 && out_last[0].b == "ok")

	out_first: []Item
	defer model.free_value(&out_first, type_info_of([]Item), context.allocator)
	testing.expect_value(t, dsv.load(&m, dup_csv, &out_first, .Csv, nil, {dups = .First}), nil)
	testing.expect(t, len(out_first) == 1 && out_first[0].a == 1 && out_first[0].b == "ok")

	// Diagnostics collected into `model.Sink`.
	bad_csv := transmute([]u8)string("a,b\n-5,x\n")
	sink: model.Sink
	defer model.destroy(&sink)
	out_bad: []Item
	defer model.free_value(&out_bad, type_info_of([]Item), context.allocator)
	lerr := dsv.load(&m, bad_csv, &out_bad, .Csv, &sink)
	testing.expect(t, lerr != nil && len(sink.entries) >= 2)

	// Checked dump refusal, non-finite float, invalid args, failing sink, nil/zero allocators.
	bad_rows := []Item{{a = -1, b = "x"}}
	chk_sink: model.Sink
	defer model.destroy(&chk_sink)
	_, cerr_chk := dsv.dump(&m, &bad_rows, .Csv, {check = true}, {}, &chk_sink)
	me_chk, is_me_chk := cerr_chk.(model.Model_Error)
	testing.expectf(t, is_me_chk && me_chk.kind == .Check_Failed && len(chk_sink.entries) > 0, "check dump: %v", cerr_chk)

	nan_rows := []Item{{a = 1, b = "ok", flt = math.nan_f64()}}
	_, nerr := dsv.dump(&m, &nan_rows)
	me_nan, is_me_nan := nerr.(model.Model_Error)
	testing.expectf(t, is_me_nan && me_nan.kind == .Non_Finite, "nan dump: %v", nerr)

	ok_rows := []Item{{a = 1, b = "ok"}}
	testing.expect(t, dsv.load((^model.Model([]Item))(nil), dup_csv, &out) != nil)
	testing.expect(t, dsv.load(&m, dup_csv, (^[]Item)(nil)) != nil)
	testing.expect(t, dsv.load(&m, dup_csv, &out, dsv.Spec(99)) != nil)

	_, d1 := dsv.dump((^model.Model([]Item))(nil), &ok_rows)
	testing.expect(t, d1 != nil)
	_, d2 := dsv.dump(&m, (^[]Item)(nil))
	testing.expect(t, d2 != nil)
	_, d3 := dsv.dump(&m, &ok_rows, dsv.Spec(99))
	testing.expect(t, d3 != nil)
	_, d4 := dsv.dump(&m, &ok_rows, .Csv, {}, {indent = 2})
	testing.expect(t, d4 != nil)
	_, d5 := dsv.dump(&m, &ok_rows, .Csv, {}, {format = tape.Yaml_Options{}})
	testing.expect(t, d5 != nil)

	testing.expect(t, dsv.dump_to({}, &m, &ok_rows) != nil)
	testing.expect(t, dsv.dump_to(testkit.eof_sink(), &m, &ok_rows) != nil)

	for bad_alloc in ([?]runtime.Allocator{mem.nil_allocator(), {}}) {
		_, aerr := dsv.dump(&m, &ok_rows, .Csv, {}, {}, nil, bad_alloc)
		_, is_oom := aerr.(runtime.Allocator_Error)
		testing.expectf(t, is_oom, "nil/zero alloc: %v", aerr)
	}

	// OOM sweep on `dsv.load` and `dsv.dump`.
	dumped_ok, dok_err := dsv.dump(&m, &ok_rows)
	testing.expect_value(t, dok_err, nil)
	defer delete(dumped_ok)

	Sweep_Load :: struct { m: ^model.Model([]Item), src: []u8 }
	swl := testkit.sweep_failures(proc(data: rawptr, a: runtime.Allocator) {
		s := (^Sweep_Load)(data)
		dst: []Item
		if err := dsv.load(s.m, s.src, &dst, .Csv, nil, {}, a); err == nil {
			model.free_value(&dst, type_info_of([]Item), a)
		} else {
			model.error_destroy(err, a)
		}
	}, &Sweep_Load{&m, dumped_ok})
	testing.expectf(t, swl.bad == 0 && swl.refused >= 1, "dsv.load OOM sweep: %v", swl)

	Sweep_Dump :: struct { m: ^model.Model([]Item), v: ^[]Item }
	swd := testkit.sweep_failures(proc(data: rawptr, a: runtime.Allocator) {
		s := (^Sweep_Dump)(data)
		out_b, err := dsv.dump(s.m, s.v, .Csv, {}, {}, nil, a)
		if err == nil {
			delete(out_b, a)
		} else {
			model.error_destroy(err, a)
		}
	}, &Sweep_Dump{&m, &ok_rows})
	testing.expectf(t, swd.bad == 0 && swd.refused >= 1, "dsv.dump OOM sweep: %v", swd)
}
