package check_probe

import "base:intrinsics"
import "core:fmt"
import "core:os"
import "core:strings"
import bench "bench:harness"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:testkit/mock"

// Format-free `lib/schema/check` probe over a JSON-like mock format.
//
// The lane cases read the schema lane's instances from the fixtures directory (the first argument, `bench/fixtures` by
// default) and its schemas as description IR texts in `<fixtures>/check-ir/<name>.ir.json`, which
// `next/tools/check_ir` writes from each `schema-noformat.json` (or `schema/<name>.schema.json`). A missing file ends the
// probe. Each lane takes its first instances up to `LANE_BYTES` and runs them streamed (verdict), over prebuilt
// documents (verdict), and spoiled, with no sink (first failure) and with one (errors). Every instance must pass and
// every spoiled one must fail, or the probe ends.

LANE_BYTES :: 1 << 20

@(private = "file")
fail :: proc(msg: string, args: ..any) -> ! {
	fmt.eprintfln(msg, ..args)
	os.exit(1)
}

// ---------------------------------------------------------------------------
// Cases
// ---------------------------------------------------------------------------

Lane :: struct {
	plan:      check.Plan,
	instances: [][]u8,
	invalid:   [][]u8,
	docs:      []tape.Document,
	bytes:     int,
}

lane_stream :: proc(l: ^Lane) -> u64 {
	valid: u64
	for src in l.instances {
		r := mock.check_text(string(src), &l.plan)
		valid += u64(r.valid)
		check.result_destroy(&r)
	}
	return valid
}

// The invalid instances with no sink, so each check stops at its first failure.
lane_first :: proc(l: ^Lane) -> u64 {
	valid: u64
	for src in l.invalid {
		r := mock.check_text(string(src), &l.plan)
		valid += u64(r.valid)
		check.result_destroy(&r)
	}
	return valid
}

lane_errors :: proc(l: ^Lane) -> u64 {
	sum: u64
	sink: check.Sink
	check.sink_init(&sink)
	defer check.sink_destroy(&sink)
	for src in l.invalid {
		r := mock.check_text(string(src), &l.plan, sink = &sink)
		sum = sum * 31 + u64(r.valid) + u64(len(sink.entries)) << 1
		check.result_destroy(&r)
		check.sink_clear(&sink)
	}
	return sum
}

lane_doc :: proc(l: ^Lane) -> u64 {
	valid: u64
	for &doc in l.docs {
		r := check.check_document(&doc, &l.plan)
		valid += u64(r.valid)
		check.result_destroy(&r)
	}
	return valid
}

// Replaces the `nth` scalar value of `src` (one past a `:` or `[`) by `[]`, or reports that `src` has no `nth`.
spoiled :: proc(src: []u8, nth: int) -> ([]u8, bool) {
	seen := 0
	for i := 0; i + 1 < len(src); i += 1 {
		if src[i] != ':' && src[i] != '[' { continue }
		j := i + 1
		for j < len(src) && (src[j] == ' ' || src[j] == '\n' || src[j] == '\t' || src[j] == '\r') { j += 1 }
		if j >= len(src) || src[j] == '{' || src[j] == '[' { continue }
		if seen < nth {
			seen += 1
			continue
		}
		k := j
		if src[k] == '"' {
			k += 1
			for k < len(src) && src[k] != '"' {
				if src[k] == '\\' { k += 1 }
				k += 1
			}
			k += 1
		} else {
			for k < len(src) && src[k] != ',' && src[k] != '}' && src[k] != ']' { k += 1 }
		}
		out := make([dynamic]u8, 0, len(src) + 2)
		append(&out, ..src[:j])
		append(&out, '[', ']')
		append(&out, ..src[min(k, len(src)):])
		return out[:], true
	}
	return nil, false
}

// The first spoiling of `src` that still reads and that `plan` rejects, or else the first value of another type that
// it rejects.
invalid_of :: proc(plan: ^check.Plan, src: []u8) -> ([]u8, bool) {
	rejects :: proc(plan: ^check.Plan, text: []u8) -> bool {
		r := mock.check_text(string(text), plan)
		defer check.result_destroy(&r)
		return !r.valid && r.err.kind != .None && r.err.walk_err == nil
	}
	for nth := 0; ; nth += 1 {
		bad := spoiled(src, nth) or_break
		if rejects(plan, bad) { return bad, true }
		delete(bad)
	}
	for other in ([?]string{"[]", "{}", `""`, "0", "null"}) {
		if rejects(plan, transmute([]u8)other) { return transmute([]u8)other, true }
	}
	return nil, false
}

lane_load :: proc(fixtures, ir_name, path: string) -> (l: ^Lane) {
	ir_path := fmt.tprintf("%s/check-ir/%s.ir.json", fixtures, ir_name)
	ir_text_bytes, ierr := os.read_entire_file_from_path(ir_path, context.allocator)
	if ierr != nil { fail("%s: %v", ir_path, ierr) }
	src_path := fmt.tprintf("%s/%s", fixtures, path)
	src, serr := os.read_entire_file_from_path(src_path, context.allocator)
	if serr != nil { fail("%s: %v", src_path, serr) }
	ir, loaded := mock.load_ir(string(ir_text_bytes))
	if !loaded { fail("%s: IR text did not load", ir_name) }
	l = new(Lane)
	cerr: check.Compile_Error
	l.plan, cerr = check.compile(&ir.d)
	if cerr.kind != .None { fail("%s: compile failed: %v %s", ir_name, cerr.kind, cerr.keyword) }
	mock.loaded_destroy(&ir)
	instances := make([dynamic][]u8)
	if strings.has_suffix(path, ".jsonl") || strings.has_suffix(path, ".ndjson") {
		rest := string(src)
		for line in strings.split_lines_iterator(&rest) {
			if len(line) == 0 { continue }
			append(&instances, transmute([]u8)line)
			l.bytes += len(line)
			if l.bytes >= LANE_BYTES { break }
		}
	} else {
		append(&instances, src)
		l.bytes = len(src)
	}
	l.instances = instances[:]
	l.invalid = make([][]u8, len(instances))
	l.docs = make([]tape.Document, len(instances))
	for s, i in instances {
		err: tape.Error
		l.docs[i], err = mock.build_text(string(s))
		if err != nil { fail("%s: instance %d did not build: %v", ir_name, i, err) }
		r := mock.check_text(string(s), &l.plan)
		dr := check.check_document(&l.docs[i], &l.plan)
		if !r.valid || !dr.valid { fail("%s: instance %d is not valid: %v %v", ir_name, i, r.err.kind, dr.err.kind) }
		check.result_destroy(&r)
		check.result_destroy(&dr)
		ok: bool
		if l.invalid[i], ok = invalid_of(&l.plan, s); !ok { fail("%s: no spoiling of instance %d fails", ir_name, i) }
	}
	return l
}

LANES := [?][3]string {
	{"openapi", "openapi", "jsonschema-benchmark/openapi/instances.jsonl"},
	{"ui5", "ui5-manifest", "jsonschema-benchmark/ui5-manifest/instances.jsonl"},
	{"ansible", "ansible-meta", "jsonschema-benchmark/ansible-meta/instances.jsonl"},
	{"applicator", "applicator", "schema/applicator.ndjson"},
	{"cmake", "cmake-presets", "jsonschema-benchmark/cmake-presets/instances.jsonl"},
	{"geojson", "geojson", "jsonschema-benchmark/geojson/instances.jsonl"},
	{"draft04", "draft-04", "jsonschema-benchmark/draft-04/instances.jsonl"},
	{"helm", "helm-chart-lock", "jsonschema-benchmark/helm-chart-lock/instances.jsonl"},
	{"cspell", "cspell", "jsonschema-benchmark/cspell/instances.jsonl"},
	{"deno", "deno", "jsonschema-benchmark/deno/instances.jsonl"},
	{"climate", "code-climate", "jsonschema-benchmark/code-climate/instances.jsonl"},
	{"pulumi", "pulumi", "jsonschema-benchmark/pulumi/instances.jsonl"},
	{"awscdk", "aws-cdk", "jsonschema-benchmark/aws-cdk/instances.jsonl"},
	{"clang", "clang-format", "jsonschema-benchmark/clang-format/instances.jsonl"},
	{"babelrc", "babelrc", "jsonschema-benchmark/babelrc/instances.jsonl"},
	{"logs", "logs", "logs.ndjson"},
	{"twitter", "twitter", "schema/twitter.json"},
	{"citm", "citm", "schema/citm.json"},
}

// ---------------------------------------------------------------------------
// Synthetic cases
// ---------------------------------------------------------------------------

Synth :: struct {
	plan:  check.Plan,
	texts: [][]u8,
	sink:  bool,
	bytes: int,
}

synth_run :: proc(s: ^Synth) -> u64 {
	sum: u64
	sink: check.Sink
	if s.sink { check.sink_init(&sink) }
	defer if s.sink { check.sink_destroy(&sink) }
	for src in s.texts {
		r := mock.check_text(string(src), &s.plan, sink = &sink if s.sink else nil)
		sum = sum * 31 + u64(r.valid) + u64(len(sink.entries)) << 1
		check.result_destroy(&r)
		if s.sink { check.sink_clear(&sink) }
	}
	return sum
}

object_node :: proc(b: ^mock.Desc_Builder, o: rules.Object) -> rules.Node_Index {
	return mock.db_node(b, mock.db_object(b, o))
}

synth_finish :: proc(b: ^mock.Desc_Builder, root: rules.Node_Index, texts: [dynamic][]u8, sink := false) -> ^Synth {
	b.d.root = root
	s := new(Synth)
	err: check.Compile_Error
	s.plan, err = check.compile(&b.d)
	if err.kind != .None { fail("synthetic compile failed: %v %s", err.kind, err.keyword) }
	s.texts, s.sink = texts[:], sink
	for t in texts { s.bytes += len(t) }
	return s
}

// A `oneOf` over `ARMS` objects told apart by a `kind` const, each with its own required members.
synth_one_of :: proc(invalid: bool) -> ^Synth {
	ARMS :: 32
	b := mock.db_init()
	str_n := mock.db_node(&b, mock.make_node({.String}, {min_length = 1}))
	int_n := mock.db_node(&b, mock.make_node({.Integer}, {minimum = "0"}))
	false_n := mock.db_node(&b, mock.make_node({}))
	arms := make([]rules.Node_Index, ARMS)
	for i in 0 ..< ARMS {
		k := mock.make_node({.String})
		k.const_of = fmt.aprintf("kind%d", i)
		arms[i] = object_node(&b, {
			members = {
				{name = "kind", node = mock.db_node(&b, k), required = true},
				{name = "id", node = int_n, required = true},
				{name = fmt.aprintf("field%d", i), node = str_n, required = true},
				{name = "note", node = str_n},
			},
			additional = false_n,
			keys = rules.NONE,
		})
	}
	root := mock.make_node({.Object})
	root.one_of = arms
	texts := make([dynamic][]u8)
	for i in 0 ..< 2048 {
		k := i % ARMS
		v := `"x"` if !invalid || i % 3 != 0 else "7"
		append(&texts, transmute([]u8)fmt.aprintf(`{{"kind":"kind%d","id":%d,"field%d":%s,"note":"n"}}`, k, i, k, v))
	}
	return synth_finish(&b, mock.db_node(&b, root), texts, invalid)
}

// An `anyOf` over objects that need the whole object to tell apart, so the check holds arms open to the end.
synth_any_of :: proc() -> ^Synth {
	ARMS :: 8
	b := mock.db_init()
	int_n := mock.db_node(&b, mock.make_node({.Integer}))
	str_n := mock.db_node(&b, mock.make_node({.String}))
	arms := make([]rules.Node_Index, ARMS)
	for i in 0 ..< ARMS {
		arms[i] = object_node(&b, {
			members = {
				{name = "a", node = int_n if i % 2 == 0 else str_n, required = true},
				{name = fmt.aprintf("z%d", i), node = int_n, required = true},
			},
			additional = rules.NONE,
			keys = rules.NONE,
		})
	}
	root := mock.make_node({.Object})
	root.any_of = arms
	texts := make([dynamic][]u8)
	for i in 0 ..< 2048 {
		append(&texts, transmute([]u8)fmt.aprintf(`{{"a":%s,"pad":[1,2,3],"z%d":%d}}`, `"s"` if i % 2 == 1 else "1", i % ARMS, i))
	}
	return synth_finish(&b, mock.db_node(&b, root), texts)
}

// A recursive `$ref` list `{val, next?: $ref #}` nested `DEPTH` deep.
synth_ref_chain :: proc() -> ^Synth {
	DEPTH :: 200
	b := mock.db_init()
	root := mock.db_node(&b, mock.make_node({.Object}))
	ref := mock.make_node()
	ref.ref = root
	ref_n := mock.db_node(&b, ref)
	int_n := mock.db_node(&b, mock.make_node({.Integer}))
	b.d.nodes[root].object = mock.db_obj(&b, {members = {{name = "val", node = int_n, required = true}, {name = "next", node = ref_n}}, additional = rules.NONE, keys = rules.NONE})
	sb := strings.builder_make()
	for i in 0 ..< DEPTH { fmt.sbprintf(&sb, `{{"val":%d,"next":`, i) }
	strings.write_string(&sb, `{"val":0}`)
	for _ in 0 ..< DEPTH { strings.write_byte(&sb, '}') }
	texts := make([dynamic][]u8)
	for _ in 0 ..< 32 { append(&texts, sb.buf[:]) }
	return synth_finish(&b, root, texts)
}

// `unevaluatedProperties: false` over an `allOf` of two property sets and `unevaluatedItems: false` after `prefixItems`.
synth_unevaluated :: proc() -> ^Synth {
	b := mock.db_init()
	false_n := mock.db_node(&b, mock.make_node({}))
	int_n := mock.db_node(&b, mock.make_node({.Integer}))
	str_n := mock.db_node(&b, mock.make_node({.String}))
	p1 := object_node(&b, {members = {{name = "a", node = int_n}, {name = "b", node = str_n}}, additional = rules.NONE, keys = rules.NONE})
	p2 := object_node(&b, {members = {{name = "c", node = int_n}, {name = "d", node = str_n}}, additional = rules.NONE, keys = rules.NONE})
	list := mock.make_node({.Array})
	list.array = i32(len(b.d.arrays))
	append(&b.d.arrays, rules.Array{prefix = mock.db_ids(&b, str_n, int_n), items = rules.NONE})
	list.unevaluated_items = false_n
	p3 := object_node(&b, {members = {{name = "list", node = mock.db_node(&b, list)}}, additional = rules.NONE, keys = rules.NONE})
	root := mock.make_node({.Object})
	root.all_of = mock.db_ids(&b, p1, p2, p3)
	root.unevaluated_properties = false_n
	texts := make([dynamic][]u8)
	for i in 0 ..< 2048 {
		extra := `,"e":1` if i % 4 == 0 else ""
		append(&texts, transmute([]u8)fmt.aprintf(`{{"a":%d,"b":"x","c":1,"d":"y","list":["s",%d]%s}}`, i, i, extra))
	}
	return synth_finish(&b, mock.db_node(&b, root), texts)
}

// One array of `N` integers under `items` bounds and `uniqueItems`.
synth_large_array :: proc() -> ^Synth {
	N :: 100_000
	b := mock.db_init()
	item := mock.db_node(&b, mock.make_node({.Integer}, {minimum = "0", maximum = "1000000000"}))
	arr := mock.make_node({.Array}, {unique = true})
	arr.array = mock.db_arr(&b, {items = item})
	root := mock.db_node(&b, arr)
	sb := strings.builder_make()
	strings.write_byte(&sb, '[')
	for i in 0 ..< N {
		if i > 0 { strings.write_byte(&sb, ',') }
		fmt.sbprintf(&sb, "%d", (i * 7919) % 1_000_000_007)
	}
	strings.write_byte(&sb, ']')
	texts := make([dynamic][]u8)
	append(&texts, sb.buf[:])
	return synth_finish(&b, root, texts)
}

// One object of `N` members, `NAMED` of them in `properties` and the rest under `additionalProperties`.
synth_large_object :: proc() -> ^Synth {
	N :: 4096
	NAMED :: 64
	b := mock.db_init()
	int_n := mock.db_node(&b, mock.make_node({.Integer}))
	str_n := mock.db_node(&b, mock.make_node({.String}, {max_length = 32}))
	members := make([]rules.Member, NAMED)
	for i in 0 ..< NAMED { members[i] = {name = fmt.aprintf("p%d", i), node = int_n, required = i % 8 == 0} }
	n := mock.make_node({.Object}, {max_members = 100_000})
	n.object = i32(len(b.d.objects))
	append(&b.d.objects, rules.Object{members = members, additional = str_n, keys = rules.NONE})
	root := mock.db_node(&b, n)
	sb := strings.builder_make()
	strings.write_byte(&sb, '{')
	for i in 0 ..< N {
		if i > 0 { strings.write_byte(&sb, ',') }
		if i < NAMED {
			fmt.sbprintf(&sb, `"p%d":%d`, i, i)
		} else {
			fmt.sbprintf(&sb, `"extra%d":"v%d"`, i, i)
		}
	}
	strings.write_byte(&sb, '}')
	texts := make([dynamic][]u8)
	append(&texts, sb.buf[:])
	return synth_finish(&b, root, texts)
}

// Many tiny instances of a small closed object.
synth_small :: proc() -> ^Synth {
	b := mock.db_init()
	int_n := mock.db_node(&b, mock.make_node({.Integer}))
	str_n := mock.db_node(&b, mock.make_node({.String}))
	false_n := mock.db_node(&b, mock.make_node({}))
	root := object_node(&b, {members = {{name = "id", node = int_n, required = true}, {name = "name", node = str_n}}, additional = false_n, keys = rules.NONE})
	texts := make([dynamic][]u8)
	for i in 0 ..< 8192 { append(&texts, transmute([]u8)fmt.aprintf(`{{"id":%d,"name":"n%d"}}`, i, i)) }
	return synth_finish(&b, root, texts)
}

// One large streamed instance with a single-byte spoiling at its end: `bad_end` flips `good_byte` to
// `bad_byte` at `bad_at` for the check and restores it, so valid and invalid-at-end share one buffer.
Large_Stream :: struct {
	plan:      check.Plan,
	text:      []u8,
	bad_at:    int,
	good_byte: u8,
	bad_byte:  u8,
	bytes:     int,
}

large_valid :: proc(s: ^Large_Stream) -> u64 {
	r := mock.check_text(string(s.text), &s.plan)
	n := u64(r.valid) + u64(r.err.kind) << 8
	check.result_destroy(&r)
	return n
}

large_bad_end :: proc(s: ^Large_Stream) -> u64 {
	s.text[s.bad_at] = s.bad_byte
	r := mock.check_text(string(s.text), &s.plan)
	s.text[s.bad_at] = s.good_byte
	n := u64(r.valid) + u64(r.err.kind) << 8
	check.result_destroy(&r)
	return n
}

large_finish :: proc(b: ^mock.Desc_Builder, root: rules.Node_Index, text: []u8, bad_at: int, bad_byte: u8) -> ^Large_Stream {
	b.d.root = root
	s := new(Large_Stream)
	err: check.Compile_Error
	s.plan, err = check.compile(&b.d)
	if err.kind != .None { fail("large compile failed: %v %s", err.kind, err.keyword) }
	s.text, s.bad_at, s.bad_byte = text, bad_at, bad_byte
	s.good_byte, s.bytes = text[bad_at], len(text)
	if s.good_byte == bad_byte { fail("large spoiling at %d is a no-op", bad_at) }
	if large_valid(s) != 1 { fail("large instance is not valid") }
	if large_bad_end(s) == 1 { fail("large spoiled instance at %d still passes", bad_at) }
	s.text[s.bad_at] = s.good_byte
	return s
}

// An array of `n` 10-digit integers from 1_000_000_000 up, under `items` bounds whose maximum the
// bad-end spoiling (first digit of the last element, `1` -> `9`) exceeds.
synth_large_stream :: proc(n: int) -> ^Large_Stream {
	b := mock.db_init()
	item := mock.db_node(&b, mock.make_node({.Integer}, {minimum = "0", maximum = "2000000000"}))
	arr := mock.make_node({.Array})
	arr.array = mock.db_arr(&b, {items = item})
	text := make([]u8, 11 * n + 1)
	text[0] = '['
	for i in 0 ..< n {
		base := 1 + i * 11
		v := 1_000_000_000 + i
		for pos := 9; pos >= 0; pos -= 1 {
			text[base + pos] = 48 + u8(v % 10)
			v /= 10
		}
		if i + 1 < n { text[base + 10] = ',' }
	}
	text[11 * n] = ']'
	return large_finish(&b, mock.db_node(&b, arr), text, 1 + (n - 1) * 11, '9')
}

write_uint :: proc(dst: []u8, pos: int, v: int) -> int {
	end := pos
	if v == 0 {
		dst[pos] = '0'
		return pos + 1
	}
	for tmp := v; tmp > 0; tmp /= 10 { end += 1 }
	for p, tmp := end, v; tmp > 0; tmp /= 10 {
		p -= 1
		dst[p] = 48 + u8(tmp % 10)
	}
	return end
}

// One object of `N` members (`NAMED` declared, the rest under `additionalProperties` integers bounded
// by `N`); the bad-end spoiling turns the last value's first digit into `9`, past that bound.
synth_large_object_stream :: proc() -> ^Large_Stream {
	N :: 600_000
	NAMED :: 64
	b := mock.db_init()
	int_n := mock.db_node(&b, mock.make_node({.Integer}))
	add_n := mock.db_node(&b, mock.make_node({.Integer}, {maximum = "600000"}))
	members := make([]rules.Member, NAMED)
	for i in 0 ..< NAMED { members[i] = {name = fmt.aprintf("p%d", i), node = int_n, required = i % 8 == 0} }
	n := mock.make_node({.Object}, {max_members = 1_000_000})
	n.object = mock.db_obj(&b, rules.Object{members = members, additional = add_n, keys = rules.NONE})
	root := mock.db_node(&b, n)
	text := make([]u8, N * 24 + 64)
	text[0] = '{'
	pos := 1
	bad_at := 0
	for i in 0 ..< N {
		if i > 0 {
			text[pos] = ','
			pos += 1
		}
		text[pos] = '"'
		pos += 1
		if i < NAMED {
			text[pos] = 'p'
			pos += 1
		} else {
			for c in ([5]u8{'e', 'x', 't', 'r', 'a'}) {
				text[pos] = c
				pos += 1
			}
		}
		pos = write_uint(text, pos, i)
		text[pos] = '"'
		pos += 1
		text[pos] = ':'
		pos += 1
		if i == N - 1 { bad_at = pos }
		pos = write_uint(text, pos, i)
	}
	text[pos] = '}'
	pos += 1
	return large_finish(&b, root, text[:pos], bad_at, '9')
}

Compile_Data :: struct {
	ir:    mock.Loaded,
	first: string, // the lane's first instance
}

bench_compile :: proc(c: ^Compile_Data) -> u64 {
	p, err := check.compile(&c.ir.d)
	n := u64(len(p.records)) + u64(err.kind)
	check.plan_destroy(&p)
	return n
}

// A compile and the first check on the plan it gives, which no check has warmed.
bench_cold :: proc(c: ^Compile_Data) -> u64 {
	p, err := check.compile(&c.ir.d)
	r := mock.check_text(c.first, &p)
	n := u64(r.valid) + u64(err.kind)
	check.result_destroy(&r)
	check.plan_destroy(&p)
	return n
}

main :: proc() {
	fixtures := os.args[1] if len(os.args) > 1 else "bench/fixtures"
	for lane in LANES {
		l := lane_load(fixtures, lane[1], lane[2])
		bench.run_with(fmt.aprintf("lane_%s_stream", lane[0]), l.bytes, l, lane_stream)
		bench.run_with(fmt.aprintf("lane_%s_first", lane[0]), l.bytes, l, lane_first)
		bench.run_with(fmt.aprintf("lane_%s_errors", lane[0]), l.bytes, l, lane_errors)
		bench.run_with(fmt.aprintf("lane_%s_doc", lane[0]), l.bytes, l, lane_doc)
	}
	for name in ([?]string{"openapi", "ui5-manifest"}) {
		c := new(Compile_Data)
		text, err := os.read_entire_file_from_path(fmt.tprintf("%s/check-ir/%s.ir.json", fixtures, name), context.allocator)
		if err != nil { fail("%s: check-ir text: %v", name, err) }
		ok: bool
		if c.ir, ok = mock.load_ir(string(text)); !ok { fail("%s: IR text did not load", name) }
		bench.run_with(fmt.aprintf("compile_%s", name), len(text), c, bench_compile)
		lines, lerr := os.read_entire_file_from_path(fmt.tprintf("%s/jsonschema-benchmark/%s/instances.jsonl", fixtures, name), context.allocator)
		if lerr != nil { fail("%s: instances: %v", name, lerr) }
		rest := string(lines)
		c.first, _ = strings.split_lines_iterator(&rest)
		bench.run_with(fmt.aprintf("cold_%s", name), len(text) + len(c.first), c, bench_cold)
	}
	synths := [?]struct {
		name: string,
		make: proc() -> ^Synth,
	}{
		{"synth_one_of", proc() -> ^Synth { return synth_one_of(false) }},
		{"synth_one_of_errors", proc() -> ^Synth { return synth_one_of(true) }},
		{"synth_any_of", synth_any_of},
		{"synth_ref_chain", synth_ref_chain},
		{"synth_unevaluated", synth_unevaluated},
		{"synth_large_array", synth_large_array},
		{"synth_large_object", synth_large_object},
		{"synth_small", synth_small},
	}
	for s in synths {
		if !bench.selected(s.name) { continue }
		data := s.make()
		bench.run_with(s.name, data.bytes, data, synth_run)
	}
	if bench.selected("synth_large_stream", "synth_large_stream_bad_end") {
		big := synth_large_stream(6_000_000)
		bench.run_with("synth_large_stream", big.bytes, big, large_valid)
		bench.run_with("synth_large_stream_bad_end", big.bytes, big, large_bad_end)
	}
	if bench.selected("synth_large_object_stream", "synth_large_object_stream_bad_end") {
		obj := synth_large_object_stream()
		bench.run_with("synth_large_object_stream", obj.bytes, obj, large_valid)
		bench.run_with("synth_large_object_stream_bad_end", obj.bytes, obj, large_bad_end)
	}
}
