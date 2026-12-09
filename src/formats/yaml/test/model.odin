package yaml_tests

import "base:runtime"
import "core:io"
import "core:math"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/schema/model"
import "stury:testkit"
import "stury:formats/yaml"

@(private = "file")
Model_Item :: struct {
	name:  string `stury:"name,required"`,
	count: int,
	ratio: f64,
	ok:    bool,
}

@(private = "file")
Model_Doc :: struct {
	service: string `stury:"service,required"`,
	note:    string,
	tags:    []string,
	items:   []Model_Item,
	meta:    map[string]int,
}

@(private = "file")
expect_yaml_dump_parity :: proc(
	t: ^testing.T,
	m: ^model.Model($T),
	v: ^T,
	opts := model.Dump_Opts{},
	wopts := yaml.Write_Options{},
	loc := #caller_location,
) {
	fmt_ops := testkit.Model_Parity_Format{
		name        = "yaml",
		exact_bytes = true,
		write_doc   = proc(_: rawptr, doc: ^tape.Document, wo: write.Options, a: runtime.Allocator) -> ([]u8, tape.Facts, write.Error) {
			return yaml.write(doc, .Yaml_1_2, wo, a)
		},
	}
	dump_fn :: proc(_: rawptr, m: ^model.Model(T), v: ^T, o: model.Dump_Opts, wo: write.Options, a: runtime.Allocator) -> ([]u8, model.Error) {
		return yaml.dump(m, v, o, wo, nil, a)
	}
	dump_to_fn :: proc(_: rawptr, w: io.Writer, m: ^model.Model(T), v: ^T, o: model.Dump_Opts, wo: write.Options, a: runtime.Allocator) -> model.Error {
		return yaml.dump_to(w, m, v, o, wo, nil, a)
	}
	testkit.model_expect_dump_parity(t, fmt_ops, m, v, dump_fn, dump_to_fn, opts, wopts, loc)
}

@(test)
test_model_load_dump_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	m, cerr := model.compile(nil, Model_Doc)
	testing.expect(t, cerr == nil)
	defer model.destroy(&m)

	src := Model_Doc{
		service = "gateway",
		note    = "line one\nline two\n",
		tags    = {"prod", "us-east", "true"},
		items   = {
			{name = "alpha", count = 3, ratio = 1.0, ok = true},
			{name = "beta:v2", count = -7, ratio = 2.5, ok = false},
		},
	}
	src.meta = make(map[string]int)
	defer delete(src.meta)
	src.meta["port"] = 8080
	src.meta["retries"] = 3

	// Block dump and streaming load round-trip.
	block_text, berr := yaml.dump(&m, &src, wopts = {indent = 2})
	testing.expectf(t, berr == nil, "block dump err: %v", berr)
	defer delete(block_text)

	got: Model_Doc
	lerr := yaml.load(&m, block_text, &got)
	testing.expectf(t, lerr == nil, "block load err: %v", lerr)
	defer {
		delete(got.service); delete(got.note)
		for s in got.tags { delete(s) }; delete(got.tags)
		for it in got.items { delete(it.name) }; delete(got.items)
		for k in got.meta { delete(k) }; delete(got.meta)
	}
	testing.expect_value(t, got.service, "gateway")
	testing.expect_value(t, got.note, "line one\nline two\n")
	testing.expect_value(t, len(got.tags), 3)
	testing.expect_value(t, got.tags[2], "true")
	testing.expect_value(t, len(got.items), 2)
	testing.expect_value(t, got.items[0].ratio, 1.0)
	testing.expect_value(t, got.items[1].name, "beta:v2")
	testing.expect_value(t, got.meta["port"], 8080)

	// Flow, block, and sorted dumps match `model.dump_document` + `yaml.write` and `yaml.dump_to` byte-for-byte.
	expect_yaml_dump_parity(t, &m, &src, {}, {indent = 0})
	expect_yaml_dump_parity(t, &m, &src, {}, {indent = 2})
	expect_yaml_dump_parity(t, &m, &src, {}, {indent = 2, sort_keys = true})
}

@(test)
test_model_dump_spill_and_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)
	m, cerr := model.compile(nil, Model_Doc)
	testing.expect(t, cerr == nil)
	defer model.destroy(&m)

	// Large payload forces stack-to-heap spill (> 4 KiB).
	items := make([]Model_Item, 120)
	defer delete(items)
	for i in 0 ..< len(items) {
		items[i] = {name = "item-entry-payload-name", count = i, ratio = 1.25, ok = i % 2 == 0}
	}
	big := Model_Doc{service = "spill-svc", items = items}
	out, err := yaml.dump(&m, &big, wopts = {indent = 2})
	testing.expectf(t, err == nil, "spill dump err: %v", err)
	defer delete(out)
	testing.expect(t, len(out) > 4096)

	// Non-finite float is refused with .Non_Finite.
	bad := Model_Doc{service = "bad", items = {{name = "x", ratio = math.nan_f64()}}}
	_, nerr := yaml.dump(&m, &bad, wopts = {indent = 2})
	me, is_me := nerr.(model.Model_Error)
	testing.expect(t, is_me && me.kind == .Non_Finite)
	if is_me {
		model.error_destroy(me)
	}

	// Refuse duplicate keys on streaming load.
	dup_src := transmute([]u8)string("service: a\nservice: b\n")
	got: Model_Doc
	derr := yaml.load(&m, dup_src, &got, opts = {dups = .Refuse})
	testing.expect(t, derr != nil)
	delete(got.service)
	if de, ok := derr.(model.Model_Error); ok {
		model.error_destroy(de)
	}

	// Bad options are rejected cleanly.
	_, berr := yaml.dump(&m, &big, wopts = {framing = .Lines})
	_, is_bad := berr.(yaml.Write_Error)
	testing.expect(t, is_bad)

	// Under `nil_allocator`, `yaml.dump` returns OOM cleanly without dangling `oom_scratch`.
	_, oom_err := yaml.dump(&m, &big, wopts = {indent = 2}, allocator = runtime.nil_allocator())
	testing.expect(t, oom_err != nil)

	// Shared cycle-depth refusal check.
	testkit.model_expect_cycle_depth(t, proc(m: ^model.Model(testkit.Model_Cycle), v: ^testkit.Model_Cycle) -> ([]u8, model.Error) {
		return yaml.dump(m, v, wopts = {indent = 2})
	})
}
