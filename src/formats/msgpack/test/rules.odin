package msgpack_tests

import "base:runtime"
import "core:testing"
import "stury:lib/core/tape"
import "stury:formats/msgpack"
import "stury:testkit"

// Enforcement of MessagePack wire rules, `.Compact` canonical shortest-encoding rules,
// UTF-8 validation and tolerance, map key restrictions, resource budgets, and OOM handling.

Case :: testkit.Binary_Case

expect_refused :: proc(t: ^testing.T, c: Case, spec := msgpack.Spec.Msgpack, opts := msgpack.Options{}, loc := #caller_location) {
	testkit.binary_expect_refused(t, msgpack.reads(spec), msgpack.as(spec), c, opts, loc)
}

expect_read :: proc(t: ^testing.T, text: string, spec := msgpack.Spec.Msgpack, opts := msgpack.Options{}, loc := #caller_location) {
	testkit.binary_expect_read(t, msgpack.reads(spec), msgpack.as(spec), text, opts, loc)
}

MALFORMED := [?]Case {
	{"", "no_item"},
	{"c1", "reserved_type"},
	{"91 c1", "reserved_type"},
	{"81 c1 01", "reserved_type"},
	{"81 61 c1", ""},
	// truncated heads & args
	{"cc", "truncated"}, {"cd 00", "truncated"}, {"ce 00 01", "truncated"}, {"cf 00 01 02", "truncated"},
	{"d0", "truncated"}, {"d1 00", "truncated"}, {"d2 00 01", "truncated"}, {"d3 00", "truncated"},
	{"ca 00 00", "truncated"}, {"cb 00 00 00", "truncated"},
	{"a1", "truncated"}, {"d9", "truncated"}, {"d9 02 61", "truncated"}, {"da 00", "truncated"}, {"db 00 00 00", "truncated"},
	{"c4", "truncated"}, {"c4 02 01", "truncated"}, {"c5 00", "truncated"}, {"c6 00 00 00", "truncated"},
	{"d4 01", "truncated"}, {"d5 01 00", "truncated"}, {"d6 01 00 00", "truncated"}, {"d7 01", "truncated"}, {"d8 01", "truncated"},
	{"c7 01", "truncated"}, {"c7 02 01 00", "truncated"}, {"c8 00", "truncated"}, {"c9 00 00 00", "truncated"},
	// containers missing items / count too large
	{"91", "count_too_large"}, {"92 01", "count_too_large"}, {"81", "count_too_large"}, {"81 01", "count_too_large"},
	{"82 01 02 03", "count_too_large"}, {"82 a1 61 01 a1 62", "truncated"},
	{"dc 00 10 01 02", "count_too_large"}, {"dd ff ff ff ff 01", "count_too_large"}, {"df 00 01 00 00 01", "count_too_large"},
	// invalid timestamps (ext -1)
	{"d4 ff 00", "bad_timestamp"},
	{"d5 ff 00 00", "bad_timestamp"},
	{"d8 ff 000102030405060708090a0b0c0d0e0f", "bad_timestamp"},
	{"c7 00 ff", "bad_timestamp"},
	{"c7 05 ff 0000000000", "bad_timestamp"},
	{"d7 ff ee6b2800 00000000", "bad_timestamp"}, // nsec == 1_000_000_000
	{"c7 0c ff 3b9aca00 0000000000000000", "bad_timestamp"}, // nsec == 1_000_000_000
	// trailing bytes
	{"00 00", "trailing"},
	{"92 01 02 03", "trailing"},
}

@(test)
malformed_items_are_refused :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for c in MALFORMED {
		expect_refused(t, c)
	}
}

@(test)
compact_rules_are_enforced :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for s in ([?]string{
		// Non-minimal unsigned ints
		"cc 00", "cc 7f", "cd 00 ff", "ce 00 00 ff ff", "cf 00 00 00 00 ff ff ff ff",
		// Non-minimal signed ints (and non-negative in signed encoding)
		"d0 00", "d0 7f", "d0 e0", "d0 ff", "d1 ff 80", "d1 00 01", "d2 ff ff 80 00", "d3 ff ff ff ff 80 00 00 00", "d3 00 00 00 00 00 00 00 01",
		// Non-minimal str, bin, and containers (complete payloads)
		"d9 00", "da 00 00", "d9 03 616263", "da 00 03 616263", "da 00 05 68656c6c6f", "db 00 00 00 03 616263",
		"c5 00 00", "c5 00 02 0102", "c6 00 00 00 02 0102",
		"dc 00 00", "dc 00 01 01", "dd 00 00 00 01 01", "de 00 00", "de 00 01 01 02", "df 00 00 00 01 01 02",
		// Non-minimal ext heads (should use fixext 1/2/4/8/16 or ext 8/16)
		"c7 01 05 aa", "c7 02 05 aabb", "c7 04 05 aabbccdd", "c7 08 05 0011223344556677", "c7 10 05 000102030405060708090a0b0c0d0e0f",
		"c8 00 03 05 010203", "c9 00 00 00 03 05 010203",
		// Binary64 fitting losslessly in binary32 (1.5, -0.0, +Inf, -Inf, canonical qNaN)
		"cb 3ff8000000000000", "cb 8000000000000000", "cb 7ff0000000000000", "cb fff0000000000000", "cb 7ff8000000000000",
		// Non-compact Timestamps (TS64/TS96 fitting TS32/TS64)
		"d7 ff 00000000 00000000", "c7 0c ff 00000000 0000000000000001", "c7 0c ff 00000001 0000000000000001",
	}) {
		expect_read(t, s, .Msgpack)
		expect_refused(t, {s, "not_preferred"}, .Compact)
	}
}

@(test)
utf8_validation_and_tolerance :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testkit.expect_utf8_refused_or_flagged(
		t, msgpack.reads(.Msgpack), msgpack.as(.Msgpack),
		{"a3 61 ff 62", "a1 80", "91 a2 c3 28", "81 a3 e2 82 01 01", "81 a4 f0 9f 98 01 01", "a3 ed a0 80", "d9 02 c0 80", "d9 03 ff fe fd"},
		.Refuse_And_Tolerate, {.Invalid_Utf8}, is_hex = true, check_validate = false,
	)
	doc, err := msgpack.build(testkit.hex("a2 c3 28"), .Msgpack, {tolerate = {.Invalid_Utf8}})
	testing.expect_value(t, err, nil)
	defer tape.destroy(&doc)
	got, _ := text_of(&doc, tape.ROOT)
	testing.expect_value(t, .Tolerated in doc.flags && got == "\ufffd(", true)
	expect_read(t, "c4 02 c3 28") // Binary holds arbitrary bytes without UTF-8 check.
}

@(test)
keys_are_restricted_to_scalars :: proc(t: ^testing.T) {
	testkit.deadline(t)
	bad_keys := [?]Case {
		{"81 90 01", "bad_key"},
		{"81 80 01", "bad_key"},
		{"81 c0 01", "bad_key"},
		{"81 c2 01", "bad_key"},
		{"81 c3 01", "bad_key"},
		{"81 ca 3f800000 01", "bad_key"},
		{"81 cb 3ff0000000000000 01", "bad_key"},
		{"81 d4 05 aa 01", "bad_key"},
		{"81 d6 ff 00000000 01", "bad_key"},
		{"81 c7 01 05 aa 01", "bad_key"},
		{"81 c1 01", "reserved_type"},
	}
	for c in bad_keys {
		expect_refused(t, c)
	}
	for text in ([?]string{"81 01 02", "81 ff 02", "81 c4 01 01 02", "81 a1 61 02"}) {
		expect_read(t, text)
	}
}

@(test)
budgets_and_oom_are_enforced :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Depth limit
	nest := proc(depth: int) -> []u8 {
		b := make([]u8, depth + 1, context.temp_allocator)
		for i in 0 ..< depth {
			b[i] = 0x91
		}
		b[depth] = 0
		return b
	}
	testing.expect_value(t, msgpack.validate(nest(10), .Compact, {budget = {depth = 10}}), nil)
	derr := msgpack.validate(nest(11), .Compact, {budget = {depth = 10}})
	ex, is_ex := derr.(tape.Exceeded)
	testing.expect(t, is_ex && ex.kind == .Depth)

	// Steps limit across validate/build/scan
	src := testkit.hex("83 a1 61 92 81 a1 62 01 81 a1 62 02 a1 63 81 a1 64 91 03 a1 65 04")
	CONTAINERS :: 6
	path := []tape.Step{tape.Name("e")}
	for steps in u64(1) ..= CONTAINERS + 1 {
		opts := msgpack.Options{budget = {steps = steps}}
		over := steps < CONTAINERS
		verr := msgpack.validate(src, .Msgpack, opts)
		_, berr := msgpack.build(src, .Msgpack, opts, context.temp_allocator)
		dem, _ := tape.demand_of({path}, allocator = context.temp_allocator)
		_, serr := msgpack.scan(src, &dem, .Msgpack, {}, opts, context.temp_allocator)
		for err in ([?]tape.Error{verr, berr, serr}) {
			e, exceeded := err.(tape.Exceeded)
			testing.expectf(t, exceeded == over && (!over || e.kind == .Steps), "steps %d: %v", steps, err)
		}
	}

	// Nodes budget
	_, nerr := msgpack.build(src, .Msgpack, {budget = {nodes = 4}}, context.temp_allocator)
	nex, is_nex := nerr.(tape.Exceeded)
	testing.expect(t, is_nex && nex.kind == .Nodes)

	// Memory budget
	_, merr := msgpack.build(src, .Msgpack, {budget = {memory = 64}}, context.allocator)
	mex, is_mex := merr.(tape.Exceeded)
	testing.expectf(t, is_mex && mex.kind == .Memory, "memory budget got %v", merr)
	mem_text := make([]u8, 600, context.temp_allocator)
	mem_text[0], mem_text[1], mem_text[2] = 0xdc, 0x02, 0x55
	_, merr2 := msgpack.build(mem_text, .Compact, {budget = {memory = 1}}, context.allocator)
	mex2, is_mex2 := merr2.(tape.Exceeded)
	testing.expectf(t, is_mex2 && mex2.kind == .Memory, "tight memory budget got %v", merr2)

	// Early scans still judge skipped bytes
	d_a, _ := tape.demand_of({{tape.Name("a")}}, allocator = context.temp_allocator)
	d_0, _ := tape.demand_of({{tape.Index(0)}}, allocator = context.temp_allocator)
	for c in MALFORMED {
		msrc := testkit.hex(c.hex)
		want := msgpack.validate(msrc)
		for d in ([2]^tape.Demand{&d_a, &d_0}) {
			_, err := msgpack.scan(msrc, d, .Msgpack, {stop_early = true}, allocator = context.temp_allocator)
			testing.expectf(t, err == nil || testkit.same_refusal(err, want), "%s: %v vs %v", c.hex, err, want)
		}
	}

	// OOM sweep across serial build
	big := long_text(0, 64)
	defer delete(big)
	Oom_Ctx :: struct {
		src: []u8,
	}
	run_build :: proc(data: rawptr, a: runtime.Allocator) {
		oc := (^Oom_Ctx)(data)
		doc, err := msgpack.build(oc.src, .Msgpack, {}, a)
		if err == nil {
			tape.destroy(&doc)
		} else {
			_ = err.(runtime.Allocator_Error)
		}
	}
	oc := Oom_Ctx{big}
	sw := testkit.sweep_failures(run_build, &oc)
	testing.expectf(t, sw.bad == 0 && sw.refused >= 1, "build OOM sweep: %v", sw)
}
