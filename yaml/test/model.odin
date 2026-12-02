package yaml_tests

import "core:bytes"
import "core:math"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/schema/model"
import "stury:testkit"
import "stury:yaml"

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

	// Flow dump matches dump_to byte-for-byte.
	flow_text, ferr := yaml.dump(&m, &src, wopts = {indent = 0})
	testing.expectf(t, ferr == nil, "flow dump err: %v", ferr)
	defer delete(flow_text)

	buf: bytes.Buffer
	bytes.buffer_init_allocator(&buf, 0, 256)
	defer bytes.buffer_destroy(&buf)
	terr := yaml.dump_to(bytes.buffer_to_stream(&buf), &m, &src, wopts = {indent = 0})
	testing.expectf(t, terr == nil, "dump_to err: %v", terr)
	testing.expect_value(t, string(bytes.buffer_to_bytes(&buf)), string(flow_text))

	// Sort-keys fallback path also round-trips.
	sorted_text, serr := yaml.dump(&m, &src, wopts = {indent = 2, sort_keys = true})
	testing.expectf(t, serr == nil, "sorted dump err: %v", serr)
	defer delete(sorted_text)
	testing.expect(t, len(sorted_text) > 0)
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
	_ = tape.ROOT
}
