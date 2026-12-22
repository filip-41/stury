// Streaming `toml.load` and `model.dump_document` + `toml.write` tests:
// round-trips across TOML 1.0/1.1, nested tables, arrays of tables, TOML 1.1 optional-seconds datetimes,
// constraints, sinks, and OOM.
package toml_tests

import "base:runtime"
import "core:bytes"
import "core:testing"
import "core:time"
import "stury:lib/core/tape"
import "stury:lib/schema/model"
import "stury:testkit"
import "stury:formats/toml"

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

	ddoc, derr := model.dump_document(&m, &cfg)
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&ddoc)

	for spec in toml.Spec {
		dumped, _, werr := toml.write(&ddoc, spec)
		testing.expectf(t, werr == nil, "toml.write %v: %v", spec, werr)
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
	rdoc, rerr := model.dump_document(&m, &cfg, {redact = true})
	testing.expect_value(t, rerr, nil)
	defer tape.destroy(&rdoc)
	redacted, _, rwerr := toml.write(&rdoc, .Toml_1_1)
	defer delete(redacted)
	testing.expect_value(t, rwerr, nil)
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

	// Invalid arguments and OOM sweep on `toml.load`.
	{
		out: Simple
		defer model.free_value(&out, type_info_of(Simple), context.allocator)
		testing.expect(t, toml.load((^model.Model(Simple))(nil), nested_src, &out) != nil)
		testing.expect(t, toml.load(&m, nested_src, (^Simple)(nil)) != nil)
		testing.expect(t, toml.load(&m, nested_src, &out, toml.Spec(99)) != nil)
	}
	Load_Ctx :: struct {
		m:   ^model.Model(Simple),
		src: []u8,
	}
	lctx := Load_Ctx{m = &m, src = nested_src}
	sw := testkit.sweep_failures(proc(raw: rawptr, a: runtime.Allocator) {
		c := (^Load_Ctx)(raw)
		out: Simple
		err := toml.load(c.m, c.src, &out, .Toml_1_1, nil, {}, a)
		model.free_value(&out, type_info_of(Simple), a)
		model.error_destroy(err)
	}, &lctx)
	testing.expect_value(t, sw.bad, 0)

	// `budget.nodes` matches `toml.validate`/`toml.build`: `"a = 1\n"` has 3 nodes (root + key + value).
	Tiny :: struct { a: i64 }
	treg: model.Registry
	defer model.destroy(&treg)
	tm, _ := model.compile(&treg, Tiny)
	defer model.destroy(&tm)
	tout: Tiny
	defer model.free_value(&tout, type_info_of(Tiny), context.allocator)
	testing.expect_value(t, toml.load(&tm, transmute([]u8)string("a = 1\n"), &tout, .Toml_1_1, nil, {budget = {nodes = 3}}), nil)
	lerr1 := toml.load(&tm, transmute([]u8)string("a = 1\n"), &tout, .Toml_1_1, nil, {budget = {nodes = 2}})
	defer model.error_destroy(lerr1)
	te1, is_te1 := lerr1.(tape.Error)
	exc1: tape.Exceeded
	is_exc1 := false
	if is_te1 { exc1, is_exc1 = te1.(tape.Exceeded) }
	testing.expectf(t, is_exc1 && exc1.kind == .Nodes, "expected Exceeded.Nodes at nodes=2, got %v", lerr1)
	// Skipped unknown fields must still respect `budget.nodes`.
	lerr2 := toml.load(&tm, transmute([]u8)string("a = 1\nu1 = 2\nu2 = 3\nu3 = 4\nu4 = 5\n"), &tout, .Toml_1_1, nil, {budget = {nodes = 4}})
	defer model.error_destroy(lerr2)
	te, is_te := lerr2.(tape.Error)
	exc: tape.Exceeded
	is_exc := false
	if is_te { exc, is_exc = te.(tape.Exceeded) }
	testing.expectf(t, is_exc && exc.kind == .Nodes, "expected Exceeded.Nodes on skipped unknown fields, got %v", lerr2)
}
