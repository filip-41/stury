// Delimited-text (`dsv.build` + `model.load_document`, `model.dump_document` + `dsv.write`/`dsv.write_to`) tests:
// CSV/TSV/Plain round-trips, headerless positional rows, constraints, defaults, redaction, dup policies, and errors.
package dsv_tests

import "base:runtime"
import "core:bytes"
import "core:io"
import "core:math"
import "core:testing"
import "stury:formats/dsv"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/schema/model"
import "stury:testkit"

@(private = "file")
load_dsv :: proc(
	m: ^model.Model($T), src: []u8, out: ^T, spec := dsv.Spec.Csv,
	sink: ^model.Sink = nil, opts := model.Load_Opts{}, allocator := context.allocator,
) -> model.Error {
	doc, berr := dsv.build(src, spec, {dups = opts.dups, budget = opts.budget, scratch = opts.scratch, format = opts.format}, allocator)
	if berr != nil {
		return berr
	}
	defer tape.destroy(&doc)
	return model.load_document(m, &doc, out, sink, opts, allocator)
}

@(private = "file")
dump_dsv :: proc(
	m: ^model.Model($T), v: ^T, spec := dsv.Spec.Csv, opts := model.Dump_Opts{}, wopts := dsv.Write_Options{},
	sink: ^model.Sink = nil, allocator := context.allocator,
) -> ([]u8, model.Error) {
	doc, derr := model.dump_document(m, v, opts, sink, allocator)
	if derr != nil {
		return nil, derr
	}
	defer tape.destroy(&doc)
	text, _, werr := dsv.write(&doc, spec, wopts, allocator)
	if werr != nil {
		return nil, werr
	}
	return text, nil
}

@(private = "file")
dump_dsv_to :: proc(
	w: io.Writer, m: ^model.Model($T), v: ^T, spec := dsv.Spec.Csv, opts := model.Dump_Opts{}, wopts := dsv.Write_Options{},
	sink: ^model.Sink = nil, allocator := context.allocator,
) -> model.Error {
	doc, derr := model.dump_document(m, v, opts, sink, allocator)
	if derr != nil {
		return derr
	}
	defer tape.destroy(&doc)
	_, werr := dsv.write_to(w, &doc, spec, wopts, allocator)
	if werr != nil {
		return werr
	}
	return nil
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

	for spec in dsv.Spec {
		dumped, derr := dump_dsv(&m, &rows, spec)
		testing.expectf(t, derr == nil, "dump_dsv %v failed: %v", spec, derr)
		defer delete(dumped)
		testing.expect(t, !bytes.contains(dumped, transmute([]u8)string("drop-me")))
		testing.expect_value(t, dsv.validate(dumped, spec), nil)

		sink_buf: bytes.Buffer
		bytes.buffer_init_allocator(&sink_buf, 0, len(dumped))
		defer bytes.buffer_destroy(&sink_buf)
		testing.expect_value(t, dump_dsv_to(bytes.buffer_to_stream(&sink_buf), &m, &rows, spec), nil)
		testing.expect_value(t, bytes.buffer_to_string(&sink_buf), string(dumped))

		loaded: []Row
		defer model.free_value(&loaded, type_info_of([]Row), context.allocator)
		lerr := load_dsv(&m, dumped, &loaded, spec)
		testing.expectf(t, lerr == nil, "load_dsv %v failed: %v", spec, lerr)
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
	redacted, rerr := dump_dsv(&m, &rows, .Csv, {redact = true})
	defer delete(redacted)
	testing.expect_value(t, rerr, nil)
	testing.expect(t, !bytes.contains(redacted, transmute([]u8)string("tok-1")))
	testing.expect(t, bytes.contains(redacted, transmute([]u8)string(model.DEFAULT_REDACT_MASK)))

	// Custom delimiter, empty nullable cells, omitted-column defaults, & headerless positional rows (`opts.format`).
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
	testing.expect_value(t, load_dsv(&sm, semi_csv, &semi_rows, .Csv, opts = {format = tape.Dsv_Options{delimiter = ';'}}), nil)
	testing.expect_value(t, len(semi_rows), 2)
	if len(semi_rows) == 2 {
		testing.expect_value(t, semi_rows[0], Simple{name = "alice", score = 42, note = i64(7)})
		testing.expect_value(t, semi_rows[1], Simple{name = "bob", score = 15, note = nil})
	}

	omitted_col := transmute([]u8)string("name\nalice\nbob\n")
	def_rows: []Simple
	defer model.free_value(&def_rows, type_info_of([]Simple), context.allocator)
	testing.expect_value(t, load_dsv(&sm, omitted_col, &def_rows, .Csv), nil)
	testing.expect_value(t, len(def_rows), 2)
	if len(def_rows) == 2 {
		testing.expect_value(t, def_rows[0], Simple{name = "alice", score = 99, note = nil})
		testing.expect_value(t, def_rows[1], Simple{name = "bob", score = 99, note = nil})
	}

	no_hdr := transmute([]u8)string("ada,36,5\nlinus,55,\n")
	pos_rows: []Simple
	defer model.free_value(&pos_rows, type_info_of([]Simple), context.allocator)
	testing.expect_value(t, load_dsv(&sm, no_hdr, &pos_rows, .Csv, opts = {format = tape.Dsv_Options{no_header = true}}), nil)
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
	testkit.model_expect_dup_policies(
		t, &m, dup_csv,
		proc(m: ^model.Model([]Item), src: []u8, out: ^[]Item, opts: model.Load_Opts, a: runtime.Allocator) -> model.Error {
			return load_dsv(m, src, out, .Csv, nil, opts, a)
		},
		proc(t: ^testing.T, v: ^[]Item, loc: runtime.Source_Code_Location) {
			testing.expect(t, len(v^) == 1 && v^[0].a == 2 && v^[0].b == "ok", loc = loc)
		},
		proc(t: ^testing.T, v: ^[]Item, loc: runtime.Source_Code_Location) {
			testing.expect(t, len(v^) == 1 && v^[0].a == 1 && v^[0].b == "ok", loc = loc)
		},
	)

	// Diagnostics collected into `model.Sink`.
	bad_csv := transmute([]u8)string("a,b\n-5,x\n")
	sink: model.Sink
	defer model.destroy(&sink)
	out_bad: []Item
	defer model.free_value(&out_bad, type_info_of([]Item), context.allocator)
	lerr := load_dsv(&m, bad_csv, &out_bad, .Csv, &sink)
	testing.expect(t, lerr != nil && len(sink.entries) >= 2)

	// Checked dump refusal, non-finite float, invalid args, failing sink, nil/zero allocators, and OOM sweeps.
	bad_rows := []Item{{a = -1, b = "x"}}
	nan_rows := []Item{{a = 1, b = "ok", flt = math.nan_f64()}}
	ok_rows := []Item{{a = 1, b = "ok"}}
	testkit.model_expect_load_dump_errors_and_oom(t, testkit.Model_Error_Suite([]Item){
		name          = "dsv",
		m             = &m,
		ok_val        = &ok_rows,
		bad_check_val = &bad_rows,
		nan_val       = &nan_rows,
		sample_src    = dup_csv,
		bad_wopts     = {{indent = 2}, {format = tape.Yaml_Options{}}},
		load_fn       = proc(m: ^model.Model([]Item), src: []u8, dst: ^[]Item, a: runtime.Allocator) -> model.Error {
			return load_dsv(m, src, dst, .Csv, nil, {}, a)
		},
		dump_fn = proc(m: ^model.Model([]Item), v: ^[]Item, opts: model.Dump_Opts, wopts: write.Options, sink: ^model.Sink, a: runtime.Allocator) -> ([]u8, model.Error) {
			return dump_dsv(m, v, .Csv, opts, wopts, sink, a)
		},
		dump_to_fn = proc(w: io.Writer, m: ^model.Model([]Item), v: ^[]Item, wopts: write.Options) -> model.Error {
			return dump_dsv_to(w, m, v, .Csv, {}, wopts)
		},
		bad_spec_check = proc(t: ^testing.T, m: ^model.Model([]Item), src: []u8, ok_val: ^[]Item, loc: runtime.Source_Code_Location) {
			out: []Item
			testing.expect(t, load_dsv(m, src, &out, dsv.Spec(99)) != nil, loc = loc)
			_, d3 := dump_dsv(m, ok_val, dsv.Spec(99))
			testing.expect(t, d3 != nil, loc = loc)
		},
		sweep_load = true,
		sweep_dump = true,
	})
}
