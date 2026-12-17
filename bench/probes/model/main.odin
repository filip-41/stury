package model_probe

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import bench "bench:harness"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/schema/model"
import "stury:lib/schema/rules"
import "stury:testkit/mock"

// `lib/schema/model` probe over a JSON-like mock format; `lab/v1-probes/model` is its v1 counterpart.
//
// Two shapes, `logs` and `twitter`, each with the structs and rules of v1's model lane (`Log_Record`, `Tweet`). Their
// fixtures are `<fixtures>/model/<shape>.{valid,invalid}.ndjson` (the first argument, `bench/fixtures` by default), one
// record per line, of which setup reads the first `FILE_BYTES` up to the last whole line. A missing file ends the
// probe. The valid file's records all load. The invalid file mixes records the model refuses with records it accepts.
// Every case that loads or dumps frees what a call allocated by an arena reset between calls. What each row times:
//   compile_<shape>   `model.register_default`, `model.compile` and the destroy of both.
//   load_<shape>      the streaming load of every valid record over the mock walk, summing one member of each.
//   doc_<shape>       `model.load_document` of every valid record's document, built in setup. Root reads a document
//                     where load_ reads text: the two rows load the same records and have the same parity text.
//   invalid_<shape>   the streaming load of every record of the invalid file with a sink that keeps every failure.
//   first_<shape>     the same records with no sink, so a load stops at the first failure.
//   dump_<shape>      `model.dump_document` of every loaded valid record: a document, with no text. v1 writes JSON text.
//   validate_<shape>  `model.validate` of every loaded valid record, with no sink. Every record passes.
//   schema_<shape>    `model.schema` of the model in the load direction, destroyed each run.
// Setup loads each record through the stream and through a built document and ends the probe when the two disagree,
// when a valid record is refused, or when a dump does not load back to the same value.
// The `bytes` of a row are the file bytes of the records it loads. dump_ and validate_ count the valid file's bytes.

FILE_BYTES :: 2 << 20
ARENA_BLOCK :: 1 << 20

Log_Record :: struct {
	ts:          string `model:"pattern=^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}Z$"`,
	level:       string `model:"pattern=^(trace|debug|info|warn|error)$"`,
	service:     string `model:"len>=1,len<=16"`,
	msg:         string `model:"len>=1,len<=200"`,
	status:      i64 `model:">=100,<=599"`,
	bytes:       i64 `model:">=0"`,
	duration_ms: f64 `model:">=0,<=60000"`,
	id:          string `model:"pattern=^req-[0-9a-f]{8}$"`,
	region:      string `model:"len<=16"`,
}

Tweet_Metadata :: struct {
	result_type:       string `model:"pattern=^(recent|popular|mixed)$"`,
	iso_language_code: string `model:"pattern=^[a-z]{2,3}$"`,
}

Twitter_User :: struct {
	id:               i64 `model:">=1"`,
	id_str:           string `model:"pattern=^[0-9]{1,19}$"`,
	name:             string `model:"len>=1,len<=50"`,
	screen_name:      string `model:"pattern=^[A-Za-z0-9_]{1,15}$"`,
	location:         string `model:"len<=100"`,
	description:      string `model:"len<=200"`,
	created_at:       string `model:"pattern=^[A-Z][a-z]{2} [A-Z][a-z]{2} [0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} \+0000 [0-9]{4}$"`,
	followers_count:  i64 `model:">=0"`,
	friends_count:    i64 `model:">=0"`,
	listed_count:     i64 `model:">=0"`,
	favourites_count: i64 `model:">=0"`,
	statuses_count:   i64 `model:">=0"`,
	lang:             string `model:"pattern=^[a-z]{2}(-[a-z]{2})?$"`,
	verified:         bool,
	protected:        bool,
}

Tweet :: struct {
	metadata:       Tweet_Metadata,
	created_at:     string `model:"pattern=^[A-Z][a-z]{2} [A-Z][a-z]{2} [0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} \+0000 [0-9]{4}$"`,
	id:             i64 `model:">=1"`,
	id_str:         string `model:"pattern=^[0-9]{1,19}$"`,
	text:           string `model:"len>=1,len<=140"`,
	source:         string `model:"len>=1,len<=200"`,
	truncated:      bool,
	retweet_count:  i64 `model:">=0"`,
	favorite_count: i64 `model:">=0"`,
	lang:           string `model:"pattern=^[a-z]{2,3}$"`,
	user:           Twitter_User,
	reviewed:       bool,
}

@(private = "file")
fail :: proc(msg: string, args: ..any) -> ! {
	fmt.eprintfln(msg, ..args)
	os.exit(1)
}

// The number each accepted record adds to the parity sum.
tally :: proc(v: ^$T) -> u64 {
	when T == Log_Record {
		return u64(v.bytes)
	} else {
		return u64(v.retweet_count)
	}
}

// ---------------------------------------------------------------------------
// Loading over the mock walk
// ---------------------------------------------------------------------------

walk_streaming :: proc "contextless" (src: []u8, opts: tape.Options, h: ^model.Stream_Loader, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
	on :: #force_inline proc "contextless" (h: ^model.Stream_Loader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
		return model.stream_loader_hook(h, s, t, mock.number)
	}
	return mock.walk(src, opts, h, regs, on)
}

walk_refusing :: proc "contextless" (src: []u8, opts: tape.Options, h: ^model.Refusing_Loader, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
	on :: #force_inline proc "contextless" (h: ^model.Refusing_Loader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
		return model.refusing_loader_hook(h, s, t, mock.number)
	}
	return mock.walk(src, opts, h, regs, on)
}

build_fallback :: proc(src: []u8, opts: tape.Options, a: runtime.Allocator) -> (tape.Document, tape.Error) {
	return mock.build_text(string(src), nil, opts, a)
}

stream_load :: #force_inline proc(m: ^model.Model($T), line: []u8, out: ^T, sink: ^model.Sink, a: runtime.Allocator) -> model.Error {
	return model.load_stream_one(model.model_view(m), line, &mock.FMT, rawptr(out), sink, model.Load_Opts{}, tape.Options{}, a, model.Refusing_Loader, walk_refusing, build_fallback)
}

// ---------------------------------------------------------------------------
// Cases
// ---------------------------------------------------------------------------

Records :: struct {
	lines: [][]u8,
	bytes: int,
}

Case :: struct($T: typeid) {
	reg:     model.Registry,
	m:        model.Model(T),
	valid:    Records,
	invalid:  Records,
	docs:     []tape.Document, // one per valid record
	values:   []T, // the valid records loaded, held by `hold`
	hold:     mem.Dynamic_Arena,
	arena:    mem.Dynamic_Arena, // what a timed call allocates, reset after it
	alloc:    runtime.Allocator,
	parity:   map[string]string,
}

Counts :: struct {
	accepted, refused, failures, sum: u64,
}

fixed_registry :: proc(reg: ^model.Registry, $T: typeid) {
	when T == Log_Record {
		err := model.register_default(reg, T, "region", "local")
	} else {
		err := model.register_default(reg, T, "reviewed", false)
	}
	if err != nil { fail("register: %v", err) }
}

compile_model :: proc(reg: ^model.Registry, $T: typeid) -> model.Model(T) {
	fixed_registry(reg, T)
	m, err := model.compile(reg, T)
	if err != nil { fail("compile: %v", err) }
	return m
}

// Loads each record of `r` through the stream with `sink` (or none), counting accepted and refused records and the
// entries of the refusals.
stream_pass :: proc(c: ^Case($T), r: Records, with_sink: bool) -> (n: Counts) {
	sink: model.Sink
	if with_sink { model.sink_init(&sink, c.alloc) }
	for line in r.lines {
		v: T
		if with_sink { model.sink_clear(&sink) }
		if stream_load(&c.m, line, &v, &sink if with_sink else nil, c.alloc) == nil {
			n.accepted += 1
			n.sum += tally(&v)
		} else {
			n.refused += 1
			n.failures += u64(len(sink.entries))
		}
		free_all(context.temp_allocator)
	}
	return
}

doc_pass :: proc(c: ^Case($T), docs: []tape.Document, with_sink: bool) -> (n: Counts) {
	sink: model.Sink
	if with_sink { model.sink_init(&sink, c.alloc) }
	for &doc in docs {
		v: T
		if with_sink { model.sink_clear(&sink) }
		if model.load_document(&c.m, &doc, &v, &sink if with_sink else nil, {}, c.alloc) == nil {
			n.accepted += 1
			n.sum += tally(&v)
		} else {
			n.refused += 1
			n.failures += u64(len(sink.entries))
		}
		free_all(context.temp_allocator)
	}
	return
}

dump_pass :: proc(c: ^Case($T)) -> (nodes: u64) {
	for &v in c.values {
		doc, err := model.dump_document(&c.m, &v, allocator = c.alloc)
		if err != nil { fail("dump: %v", err) }
		nodes += u64(len(doc.nodes))
		free_all(context.temp_allocator)
	}
	return
}

validate_pass :: proc(c: ^Case($T)) -> (accepted: u64) {
	for &v in c.values {
		if model.validate(&c.m, &v, nil, {}, c.alloc) == nil { accepted += 1 }
		free_all(context.temp_allocator)
	}
	return
}

reset :: proc(c: ^Case($T)) {
	mem.dynamic_arena_reset(&c.arena)
	free_all(context.temp_allocator)
}

// ---------------------------------------------------------------------------
// Setup
// ---------------------------------------------------------------------------

// The first `FILE_BYTES` of a file, cut after its last whole line, split into records.
read_records :: proc(path: string) -> Records {
	f, oerr := os.open(path)
	if oerr != nil { fail("%s: %v", path, oerr) }
	defer os.close(f)
	buf := make([]u8, FILE_BYTES)
	n, rerr := os.read(f, buf)
	if rerr != nil && rerr != .EOF { fail("%s: %v", path, rerr) }
	end := n
	if n == FILE_BYTES {
		for end > 0 && buf[end - 1] != '\n' { end -= 1 }
		if end == 0 { fail("%s: no whole line in the first %d bytes", path, FILE_BYTES) }
	}
	text := string(buf[:end])
	lines := make([dynamic][]u8)
	for line in strings.split_lines_iterator(&text) {
		if len(line) > 0 { append(&lines, transmute([]u8)line) }
	}
	return {lines[:], end}
}

// Loads every valid record both ways, builds the documents and the values, and checks the dump of each value loads back
// to the same sum.
setup :: proc($T: typeid, fixtures, shape: string) -> ^Case(T) {
	c := new(Case(T))
	c.valid = read_records(fmt.tprintf("%s/model/%s.valid.ndjson", fixtures, shape))
	c.invalid = read_records(fmt.tprintf("%s/model/%s.invalid.ndjson", fixtures, shape))
	c.m = compile_model(&c.reg, T)
	mem.dynamic_arena_init(&c.hold, context.allocator, context.allocator, ARENA_BLOCK)
	mem.dynamic_arena_init(&c.arena, context.allocator, context.allocator, ARENA_BLOCK)
	c.alloc = mem.dynamic_arena_allocator(&c.arena)
	hold := mem.dynamic_arena_allocator(&c.hold)

	count := len(c.valid.lines)
	c.docs = make([]tape.Document, count)
	c.values = make([]T, count)
	var_sum: u64
	for line, i in c.valid.lines {
		if err := stream_load(&c.m, line, &c.values[i], nil, hold); err != nil { fail("%s: valid record %d refused: %v", shape, i, err) }
		var_sum += tally(&c.values[i])
		doc, derr := mock.build_text(string(line))
		if derr != nil { fail("%s: record %d did not build: %v", shape, i, derr) }
		c.docs[i] = doc
	}
	loaded := doc_pass(c, c.docs, false)
	if loaded.accepted != u64(count) || loaded.sum != var_sum { fail("%s: document load %v, stream sum %d of %d", shape, loaded, var_sum, count) }
	reset(c)

	for &v, i in c.values {
		doc, err := model.dump_document(&c.m, &v, allocator = c.alloc)
		if err != nil { fail("%s: dump %d: %v", shape, i, err) }
		text := mock.text_of(&doc, context.temp_allocator)
		back: T
		if berr := stream_load(&c.m, transmute([]u8)text, &back, nil, c.alloc); berr != nil { fail("%s: dump %d does not load back: %v", shape, i, berr) }
		if tally(&back) != tally(&v) { fail("%s: dump %d loads back to another sum", shape, i) }
		reset(c)
	}
	if validate_pass(c) != u64(count) { fail("%s: a valid record fails validate", shape) }
	reset(c)

	s := stream_pass(c, c.invalid, true)
	d := doc_pass(c, make_docs(c.invalid), true)
	if s != d { fail("%s: invalid records, stream %v, documents %v", shape, s, d) }
	if s.refused == 0 || s.accepted == 0 || s.failures < s.refused { fail("%s: invalid file gives %v", shape, s) }
	reset(c)
	f := stream_pass(c, c.invalid, false)
	if f.refused != s.refused || f.accepted != s.accepted { fail("%s: first-failure loads give %v, with a sink %v", shape, f, s) }
	reset(c)

	c.parity["load"] = fmt.aprintf("accepted=%d sum=%d", count, var_sum)
	c.parity["invalid"] = fmt.aprintf("accepted=%d refused=%d sum=%d failures=%d", s.accepted, s.refused, s.sum, s.failures)
	c.parity["first"] = fmt.aprintf("accepted=%d refused=%d sum=%d", f.accepted, f.refused, f.sum)
	c.parity["validate"] = fmt.aprintf("accepted=%d", count)
	c.parity["dump"] = fmt.aprintf("records=%d", count)
	return c
}

make_docs :: proc(r: Records) -> []tape.Document {
	docs := make([]tape.Document, len(r.lines))
	for line, i in r.lines {
		doc, err := mock.build_text(string(line))
		if err != nil { fail("invalid record %d did not build: %v", i, err) }
		docs[i] = doc
	}
	return docs
}

// ---------------------------------------------------------------------------
// Rows
// ---------------------------------------------------------------------------

Row :: struct {
	data:   rawptr,
	fn:     proc(data: rawptr) -> u64,
	parity: string,
}

row_call :: proc(r: ^Row) -> u64 { return r.fn(r.data) }

row_parity :: proc(r: ^Row) -> string { return r.parity }

add :: proc(data: rawptr, shape, row: string, bytes: int, parity: string, fn: proc(rawptr) -> u64) {
	r := new(Row)
	r^ = {data, fn, parity}
	bench.run_with(fmt.aprintf("%s_%s", row, shape), bytes, r, row_call, row_parity)
}

row_compile :: proc(c: ^Case($T)) -> u64 {
	defer free_all(context.temp_allocator)
	reg: model.Registry
	m := compile_model(&reg, T)
	n := u64(len(m.plan.nodes))
	model.destroy(&m)
	model.destroy(&reg)
	return n
}

row_load :: proc(c: ^Case($T)) -> u64 {
	n := stream_pass(c, c.valid, false)
	reset(c)
	return n.sum + n.accepted
}

row_doc :: proc(c: ^Case($T)) -> u64 {
	n := doc_pass(c, c.docs, false)
	reset(c)
	return n.sum + n.accepted
}

row_invalid :: proc(c: ^Case($T)) -> u64 {
	n := stream_pass(c, c.invalid, true)
	reset(c)
	return n.failures + n.accepted
}

row_first :: proc(c: ^Case($T)) -> u64 {
	n := stream_pass(c, c.invalid, false)
	reset(c)
	return n.refused + n.accepted
}

row_dump :: proc(c: ^Case($T)) -> u64 {
	n := dump_pass(c)
	reset(c)
	return n
}

row_validate :: proc(c: ^Case($T)) -> u64 {
	n := validate_pass(c)
	reset(c)
	return n
}

row_schema :: proc(c: ^Case($T)) -> u64 {
	defer free_all(context.temp_allocator)
	d, err := model.schema(&c.m, .Load)
	n := u64(len(d.nodes))
	if err != nil { fail("schema: %v", err) }
	rules.description_destroy(&d)
	return n
}

rows :: proc($T: typeid, fixtures, shape: string) {
	c := setup(T, fixtures, shape)
	p := rawptr(c)
	add(p, shape, "compile", c.valid.bytes, "ok", proc(p: rawptr) -> u64 { return row_compile((^Case(T))(p)) })
	add(p, shape, "load", c.valid.bytes, c.parity["load"], proc(p: rawptr) -> u64 { return row_load((^Case(T))(p)) })
	add(p, shape, "doc", c.valid.bytes, c.parity["load"], proc(p: rawptr) -> u64 { return row_doc((^Case(T))(p)) })
	add(p, shape, "invalid", c.invalid.bytes, c.parity["invalid"], proc(p: rawptr) -> u64 { return row_invalid((^Case(T))(p)) })
	add(p, shape, "first", c.invalid.bytes, c.parity["first"], proc(p: rawptr) -> u64 { return row_first((^Case(T))(p)) })
	add(p, shape, "dump", c.valid.bytes, c.parity["dump"], proc(p: rawptr) -> u64 { return row_dump((^Case(T))(p)) })
	add(p, shape, "validate", c.valid.bytes, c.parity["validate"], proc(p: rawptr) -> u64 { return row_validate((^Case(T))(p)) })
	add(p, shape, "schema", 0, "ok", proc(p: rawptr) -> u64 { return row_schema((^Case(T))(p)) })
}

main :: proc() {
	fixtures := os.args[1] if len(os.args) > 1 else "bench/fixtures"
	rows(Log_Record, fixtures, "logs")
	rows(Tweet, fixtures, "twitter")
}
