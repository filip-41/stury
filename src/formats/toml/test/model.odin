// Streaming `toml.load` and `toml.dump` / `toml.dump_to` tests:
// round-trips across TOML 1.0/1.1, parity with `model.dump_document` + `toml.write`,
// nested tables, arrays of tables, TOML 1.1 optional-seconds datetimes, constraints, sinks, and OOM.
package toml_tests

import "base:runtime"
import "core:bytes"
import "core:io"
import "core:math"
import "core:mem"
import "core:testing"
import "core:time"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/schema/model"
import "stury:testkit"
import "stury:formats/toml"

@(private = "file")
expect_toml_dump_parity :: proc(
	t: ^testing.T,
	m: ^model.Model($T),
	v: ^T,
	spec := toml.Spec.Toml_1_1,
	opts := model.Dump_Opts{},
	wopts := toml.Write_Options{},
	loc := #caller_location,
) {
	s := spec
	fmt_ops := testkit.Model_Parity_Format{
		name        = "toml",
		ctx         = &s,
		exact_bytes = true,
		write_doc   = proc(ctx: rawptr, doc: ^tape.Document, wo: write.Options, a: runtime.Allocator) -> ([]u8, tape.Facts, write.Error) {
			return toml.write(doc, (^toml.Spec)(ctx)^, wo, a)
		},
		validate = proc(ctx: rawptr, src: []u8) -> tape.Error {
			return toml.validate(src, (^toml.Spec)(ctx)^)
		},
	}
	dump_fn :: proc(ctx: rawptr, m: ^model.Model(T), v: ^T, o: model.Dump_Opts, wo: write.Options, a: runtime.Allocator) -> ([]u8, model.Error) {
		return toml.dump(m, v, (^toml.Spec)(ctx)^, o, wo, nil, a)
	}
	dump_to_fn :: proc(ctx: rawptr, w: io.Writer, m: ^model.Model(T), v: ^T, o: model.Dump_Opts, wo: write.Options, a: runtime.Allocator) -> model.Error {
		return toml.dump_to(w, m, v, (^toml.Spec)(ctx)^, o, wo, nil, a)
	}
	testkit.model_expect_dump_parity(t, fmt_ops, m, v, dump_fn, dump_to_fn, opts, wopts, loc)
}

@(test)
toml_model_load_and_dump_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Role :: enum u8 { User, Admin }
	Endpoint :: struct {
		host: string `model:"len>=1"`,
		port: i64    `model:">=1,<=65535"`,
	}
	Config :: struct {
		title:      string     `model:"len>=2"`,
		retries:    i64        `model:"optional,>=0"`,
		ratio:      f64,
		enabled:    bool,
		role:       Role,
		tags:       []string   `model:"optional"`,
		created_at: time.Time  `model:"optional"`,
		secret_key: string     `model:"secret,optional"`,
		write_only: string     `model:"write_only,optional"`,
		primary:    Endpoint,
		mirrors:    []Endpoint `model:"optional"`,
		set:        model.Fields_Set,
	}

	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Config, "retries", i64(5)), nil)

	m, cerr := model.compile(&reg, Config)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	cfg := Config{
		title      = "stury-service",
		retries    = 3,
		ratio      = 0.75,
		enabled    = true,
		role       = .Admin,
		tags       = []string{"prod", "eu-west"},
		created_at = time.unix(1_700_000_000, 0),
		secret_key = "top-secret-key",
		write_only = "hidden-value",
		primary    = {host = "db.internal", port = 5432},
		mirrors    = []Endpoint{
			{host = "ro1.internal", port = 5432},
			{host = "ro2.internal", port = 5433},
		},
	}

	for spec in toml.Spec {
		expect_toml_dump_parity(t, &m, &cfg, spec)
		expect_toml_dump_parity(t, &m, &cfg, spec, {}, {sort_keys = true, indent = 2})
		expect_toml_dump_parity(t, &m, &cfg, spec, {redact = true})
		expect_toml_dump_parity(t, &m, &cfg, spec, {check = true})

		dumped, derr := toml.dump(&m, &cfg, spec)
		testing.expectf(t, derr == nil, "toml.dump %v: %v", spec, derr)
		defer delete(dumped)
		testing.expect(t, !bytes.contains(dumped, transmute([]u8)string("hidden-value")))

		loaded: Config
		defer model.free_value(&loaded, type_info_of(Config), context.allocator)
		lerr := toml.load(&m, dumped, &loaded, spec)
		testing.expectf(t, lerr == nil, "toml.load %v: %v", spec, lerr)
		testing.expect_value(t, loaded.title, "stury-service")
		testing.expect_value(t, loaded.retries, i64(3))
		testing.expect_value(t, loaded.ratio, 0.75)
		testing.expect_value(t, loaded.enabled, true)
		testing.expect_value(t, loaded.role, Role.Admin)
		testing.expect(t, len(loaded.tags) == 2 && loaded.tags[0] == "prod" && loaded.tags[1] == "eu-west")
		testing.expect(t, time.diff(loaded.created_at, cfg.created_at) == 0)
		testing.expect_value(t, loaded.primary.host, "db.internal")
		testing.expect_value(t, loaded.primary.port, i64(5432))
		testing.expect_value(t, len(loaded.mirrors), 2)
	}

	// TOML 1.1 optional-seconds datetime loads cleanly via streaming path (and default is applied when retries omitted).
	v11_src := transmute([]u8)string("title = \"app\"\nratio = 1.5\nenabled = true\nrole = \"User\"\ncreated_at = 2024-01-02T03:04Z\n[primary]\nhost = \"localhost\"\nport = 8080\n")
	got11: Config
	defer model.free_value(&got11, type_info_of(Config), context.allocator)
	testing.expect_value(t, toml.load(&m, v11_src, &got11, .Toml_1_1), nil)
	testing.expect_value(t, got11.retries, i64(5))
	testing.expect(t, model.was_set(&m, Config, got11.set, "title"))
	testing.expect(t, !model.was_set(&m, Config, got11.set, "retries"))
	// Same optional-seconds datetime is rejected under TOML 1.0.
	got10: Config
	defer model.free_value(&got10, type_info_of(Config), context.allocator)
	testing.expect(t, toml.load(&m, v11_src, &got10, .Toml_1_0) != nil)

	// Redaction hides secret field values.
	redacted, rerr := toml.dump(&m, &cfg, .Toml_1_1, {redact = true})
	defer delete(redacted)
	testing.expect_value(t, rerr, nil)
	testing.expect(t, !bytes.contains(redacted, transmute([]u8)string("top-secret-key")))
}

@(test)
toml_model_diagnostics_errors_and_oom :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Simple :: struct {
		name: string   `model:"len>=3"`,
		age:  i64      `model:"optional,>=0"`,
		flt:  f64      `model:"optional"`,
		tags: []string `model:"optional"`,
	}
	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Simple, "age", i64(18)), nil)
	m, cerr := model.compile(&reg, Simple)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	// Duplicate key is refused by TOML grammar.
	dup_src := transmute([]u8)string("name = \"abc\"\nname = \"def\"\n")
	out_dup: Simple
	testing.expect(t, toml.load(&m, dup_src, &out_dup) != nil)

	// Diagnostics collected into `model.Sink`, plus step budget (lax walk).
	bad_src := transmute([]u8)string("name = \"x\"\nage = -5\n")
	sink: model.Sink
	defer model.destroy(&sink)
	out_bad: Simple
	lerr := toml.load(&m, bad_src, &out_bad, .Toml_1_1, &sink, {budget = {steps = 100}})
	testing.expect(t, lerr != nil && len(sink.entries) >= 2)

	// Exceeded step budget.
	nested_src := transmute([]u8)string("name = \"abc\"\ntags = [\"x\"]\n")
	out_b: Simple
	testing.expect(t, toml.load(&m, nested_src, &out_b, .Toml_1_1, nil, {budget = {steps = 1}}) != nil)

	// Checked dump refusal, non-finite float, invalid args, failing sink, nil/zero allocators.
	bad_v := Simple{name = "x"}
	chk_sink: model.Sink
	defer model.destroy(&chk_sink)
	_, cerr_chk := toml.dump(&m, &bad_v, .Toml_1_1, {check = true}, {}, &chk_sink)
	me_chk, is_me_chk := cerr_chk.(model.Model_Error)
	testing.expectf(t, is_me_chk && me_chk.kind == .Check_Failed && len(chk_sink.entries) > 0, "check dump: %v", cerr_chk)

	nan_v := Simple{name = "abc", flt = math.nan_f64()}
	_, nerr := toml.dump(&m, &nan_v)
	me_nan, is_me_nan := nerr.(model.Model_Error)
	testing.expectf(t, is_me_nan && me_nan.kind == .Non_Finite, "nan dump: %v", nerr)

	ok_v := Simple{name = "alice", age = 30, tags = []string{"a", "b"}}
	testing.expect(t, toml.load((^model.Model(Simple))(nil), nested_src, &out_b) != nil)
	testing.expect(t, toml.load(&m, nested_src, (^Simple)(nil)) != nil)
	testing.expect(t, toml.load(&m, nested_src, &out_b, toml.Spec(99)) != nil)

	_, d1 := toml.dump((^model.Model(Simple))(nil), &ok_v)
	testing.expect(t, d1 != nil)
	_, d2 := toml.dump(&m, (^Simple)(nil))
	testing.expect(t, d2 != nil)
	_, d3 := toml.dump(&m, &ok_v, toml.Spec(99))
	testing.expect(t, d3 != nil)
	_, d4 := toml.dump(&m, &ok_v, .Toml_1_1, {}, {framing = .Lines})
	testing.expect(t, d4 != nil)
	_, d5 := toml.dump(&m, &ok_v, .Toml_1_1, {}, {format = tape.Dsv_Options{}})
	testing.expect(t, d5 != nil)

	testing.expect(t, toml.dump_to({}, &m, &ok_v) != nil)
	testing.expect(t, toml.dump_to(testkit.eof_sink(), &m, &ok_v) != nil)

	for bad_alloc in ([?]runtime.Allocator{mem.nil_allocator(), {}}) {
		_, aerr := toml.dump(&m, &ok_v, .Toml_1_1, {}, {}, nil, bad_alloc)
		_, is_oom := aerr.(runtime.Allocator_Error)
		testing.expectf(t, is_oom, "nil/zero alloc: %v", aerr)
	}

	// OOM sweep on `toml.load` and `toml.dump`.
	dumped_ok, dok_err := toml.dump(&m, &ok_v)
	testing.expect_value(t, dok_err, nil)
	defer delete(dumped_ok)

	Sweep_Load :: struct { m: ^model.Model(Simple), src: []u8 }
	swl := testkit.sweep_failures(proc(data: rawptr, a: runtime.Allocator) {
		s := (^Sweep_Load)(data)
		dst: Simple
		if err := toml.load(s.m, s.src, &dst, .Toml_1_1, nil, {}, a); err == nil {
			model.free_value(&dst, type_info_of(Simple), a)
		} else {
			model.error_destroy(err, a)
		}
	}, &Sweep_Load{&m, dumped_ok})
	testing.expectf(t, swl.bad == 0 && swl.refused >= 1, "toml.load OOM sweep: %v", swl)

	Sweep_Dump :: struct { m: ^model.Model(Simple), v: ^Simple }
	swd := testkit.sweep_failures(proc(data: rawptr, a: runtime.Allocator) {
		s := (^Sweep_Dump)(data)
		out_b, err := toml.dump(s.m, s.v, .Toml_1_1, {}, {}, nil, a)
		if err == nil {
			delete(out_b, a)
		} else {
			model.error_destroy(err, a)
		}
	}, &Sweep_Dump{&m, &ok_v})
	testing.expectf(t, swd.bad == 0 && swd.refused >= 1, "toml.dump OOM sweep: %v", swd)
}
