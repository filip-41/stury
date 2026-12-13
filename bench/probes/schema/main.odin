package schema_probe

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import bench "bench:harness"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:lib/schema/schema"
import "stury:testkit/mock"

// Format-free `lib/schema/schema` probe over a JSON-like mock format; `lab/v1-probes/schema` is its v1 counterpart.
//
// Every row works on a schema lane of `<fixtures>/jsonschema-benchmark/<name>/` (the first argument, `bench/fixtures` by
// default), and a missing file ends the probe. The documents of the schema and of the lane's instances are built once in
// setup, outside every timed region, since the two sides read JSON with different readers. What each row times:
//   compile_<lane>   `schema.compile_document`: the read and `check.compile`, destroyed each run. v1 cannot read a
//                    built document, so its compile and convert rows include a JSON parse that root does in setup: the
//                    comparable v1 figure is that row minus its v1-only `parse_<lane>` row.
//   infer_<lane>     `infer_document` over the lane's first `INFER_BYTES` of instances, then `inferred`.
//   write_<lane>     `write_schema` of the compiled description, to a document. v1 writes JSON text.
//   convert_<lane>   `convert_to_2020_12` of the draft-07 schema document (a read and a `write_schema`). v1 reads, then
//                    writes JSON text.
//   sample_<lane>    `schema.sample` of `SAMPLES` documents from one seed, each checked by the sampler. v1 writes each
//                    sample as JSON text.
//   compare_same_<lane> and compare_narrowed_<lane>: `schema.compare` of the description with itself, and with a copy
//                    whose first object type has `maxProperties` added (built by editing the schema text).
//   compare_refute_*: synthetic schema pairs built in-probe (complement absorption, disjoint `not`, wide `anyOf`,
//                    patternProperties, large unchanged); parity is both verdicts plus a witness-validity bit.
//   report_<lane>    `write_basic_report` of the check errors of `REPORTS` spoiled instances, to a document. v1 writes
//                    JSON text.
// A result that fails its sanity test ends the probe, and the parity text of a row is the fact both sides must agree on.
// The report parity is the number of spoiled instances, not of errors: the two checks list different entries for one
// instance, so the entry count differs by design and the report rows are not equal work.
// Setup holds one lane at a time: it reads at most `INSTANCE_BYTES` of the instance file and frees the lane's
// documents and texts after its rows have run.

INFER_BYTES :: 64 << 10
SAMPLES :: 16
REPORTS :: 8
SPOILS :: 24
INSTANCE_BYTES :: 4 << 20

@(private = "file")
fail :: proc(msg: string, args: ..any) -> ! {
	fmt.eprintfln(msg, ..args)
	os.exit(1)
}

Lane :: struct {
	name:      string,
	bytes:     int, // the schema text
	doc:       tape.Document,
	comp:      ^schema.Compiled,
	desc:      ^rules.Description,
	narrow:    ^schema.Compiled,
	narrowed:  ^rules.Description,
	has_narrow: bool,
	narrow_doc: tape.Document,
	buffers:    [dynamic][]u8, // the texts the documents view, freed with the lane
	insts:     []tape.Document,
	inst_text: int,
	sinks:     []check.Sink,
	errors:    int,
}

Case :: struct {
	lane:   ^Lane,
	parity: string,
}

case_parity :: proc(c: ^Case) -> string { return c.parity }

read_file :: proc(path: string) -> []u8 {
	b, err := os.read_entire_file_from_path(path, context.allocator)
	if err != nil { fail("%s: %v", path, err) }
	return b
}

// The first `INSTANCE_BYTES` of a file, cut after its last whole line, so a lane's instance file (up to 26 MB) is never
// held whole.
read_prefix :: proc(path: string) -> string {
	f, oerr := os.open(path)
	if oerr != nil { fail("%s: %v", path, oerr) }
	defer os.close(f)
	buf := make([]u8, INSTANCE_BYTES)
	n, rerr := os.read(f, buf)
	if rerr != nil && rerr != .EOF { fail("%s: %v", path, rerr) }
	end := n
	if n == INSTANCE_BYTES {
		for end > 0 && buf[end - 1] != '\n' { end -= 1 }
		if end == 0 { fail("%s: no whole line in the first %d bytes", path, INSTANCE_BYTES) }
	}
	return string(buf[:end])
}

// Frees what `lane_load` built, once the lane's rows have run.
lane_destroy :: proc(l: ^Lane) {
	for &d in l.insts { tape.destroy_document(&d) }
	for &s in l.sinks { check.sink_destroy(&s) }
	schema.destroy(l.comp)
	if l.has_narrow {
		schema.destroy(l.narrow)
		tape.destroy_document(&l.narrow_doc)
	}
	tape.destroy_document(&l.doc)
	for b in l.buffers { delete(b) }
	delete(l.insts)
	delete(l.sinks)
	delete(l.buffers)
	free(l)
}

build :: proc(who: string, text: []u8) -> tape.Document {
	doc, err := mock.build_text(string(text))
	if err != nil { fail("%s: did not build: %v", who, err) }
	return doc
}

compiled :: proc(who: string, doc: ^tape.Document) -> ^schema.Compiled {
	c, err := schema.compile_document(doc)
	if err.kind != .None { fail("%s: compile failed: %v %s", who, err.kind, err.keyword) }
	return c
}

// The schema text with `maxProperties` put before its first object `type`, or nothing when it has none.
narrowed_text :: proc(text: string) -> (string, bool) {
	for pat in ([?]string{`"type": "object"`, `"type":"object"`}) {
		i := strings.index(text, pat)
		if i < 0 { continue }
		return strings.concatenate({text[:i], `"maxProperties": 64, `, text[i:]}), true
	}
	return "", false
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

lane_load :: proc(fixtures, name: string) -> ^Lane {
	dir := fmt.tprintf("%s/jsonschema-benchmark/%s", fixtures, name)
	text := read_file(fmt.tprintf("%s/schema-noformat.json", dir))
	l := new(Lane)
	l.name, l.bytes = name, len(text)
	append(&l.buffers, text)
	l.doc = build(name, text)
	l.comp = compiled(name, &l.doc)
	l.desc = l.comp.description
	if ntext, ok := narrowed_text(string(text)); ok {
		append(&l.buffers, transmute([]u8)ntext)
		l.narrow_doc = build(name, transmute([]u8)ntext)
		l.narrow, l.has_narrow = compiled(name, &l.narrow_doc), true
		l.narrowed = l.narrow.description
	}

	c := l.comp

	rest := read_prefix(fmt.tprintf("%s/instances.jsonl", dir))
	append(&l.buffers, transmute([]u8)rest)
	insts := make([dynamic]tape.Document)
	sinks := make([dynamic]check.Sink)
	for line in strings.split_lines_iterator(&rest) {
		if len(line) == 0 { continue }
		if l.inst_text < INFER_BYTES {
			append(&insts, build(name, transmute([]u8)line))
			l.inst_text += len(line)
		}
		if len(sinks) < REPORTS {
			for nth := 0; nth <= SPOILS; nth += 1 {
				bad := spoiled(transmute([]u8)line, nth) or_break
				sink: check.Sink
				check.sink_init(&sink)
				r := mock.check_text(string(bad), &c.plan, sink = &sink)
				failed := !r.valid && r.err.kind != .None && r.err.walk_err == nil && len(sink.entries) > 0
				check.result_destroy(&r)
				if failed {
					append(&sinks, sink)
					l.errors += len(sink.entries)
					break
				}
				check.sink_destroy(&sink)
			}
		}
		if l.inst_text >= INFER_BYTES && len(sinks) >= REPORTS { break }
	}
	l.insts, l.sinks = insts[:], sinks[:]
	return l
}

// ---------------------------------------------------------------------------
// Rows
// ---------------------------------------------------------------------------

description_size :: proc(d: ^rules.Description) -> u64 {
	return u64(len(d.nodes)) + u64(len(d.arrays)) << 16 + u64(len(d.objects)) << 32 + u64(len(d.texts)) << 48
}

bench_compile :: proc(c: ^Case) -> u64 {
	defer free_all(context.temp_allocator)
	comp, err := schema.compile_document(&c.lane.doc)
	n := u64(err.kind)
	if comp != nil {
		n += u64(len(comp.plan.records))
		schema.destroy(comp)
	}
	return n
}

infer_of :: proc(l: ^Lane) -> (d: rules.Description, ok: bool) {
	inf: schema.Inferred
	defer schema.inferred_destroy(&inf)
	for &doc in l.insts {
		if schema.infer_document(&inf, &doc) != .None { return {}, false }
	}
	err: runtime.Allocator_Error
	d, err = schema.inferred(&inf)
	return d, err == .None
}

bench_infer :: proc(c: ^Case) -> u64 {
	defer free_all(context.temp_allocator)
	d, ok := infer_of(c.lane)
	n := description_size(&d) + u64(ok)
	rules.description_destroy(&d)
	return n
}

bench_write :: proc(c: ^Case) -> u64 {
	defer free_all(context.temp_allocator)
	doc, err := schema.write_schema(c.lane.desc)
	n := u64(len(doc.nodes)) + u64(err.kind)
	tape.destroy_document(&doc)
	return n
}

convert_to_2020_12 :: proc(doc: ^tape.Document) -> (tape.Document, schema.Error) {
	comp, cerr := schema.compile_document(doc)
	if cerr.kind != .None { return {}, cerr }
	defer schema.destroy(comp)
	return schema.write_schema(comp.description)
}

bench_convert :: proc(c: ^Case) -> u64 {
	defer free_all(context.temp_allocator)
	doc, err := convert_to_2020_12(&c.lane.doc)
	n := u64(len(doc.nodes)) + u64(err.kind)
	tape.destroy_document(&doc)
	return n
}

sample_options :: proc() -> schema.Sample_Options { return {seed = 7, count = SAMPLES} }

bench_sample :: proc(c: ^Case) -> u64 {
	defer free_all(context.temp_allocator)
	docs, err := schema.sample(c.lane.desc, sample_options())
	n := u64(len(docs)) + u64(err.kind)
	for &d in docs {
		n += u64(len(d.nodes))
		tape.destroy_document(&d)
	}
	delete(docs)
	return n
}

compare_run :: proc(old, new: ^rules.Description) -> u64 {
	defer free_all(context.temp_allocator)
	r, _ := schema.compare(old, new)
	n := u64(r.old_in_new.verdict) + u64(r.new_in_old.verdict) << 2 + u64(len(r.changes)) << 8
	schema.comparison_destroy(&r)
	return n
}

bench_compare_same :: proc(c: ^Case) -> u64 { return compare_run(c.lane.desc, c.lane.desc) }

bench_compare_narrowed :: proc(c: ^Case) -> u64 { return compare_run(c.lane.desc, c.lane.narrowed) }

bench_report :: proc(c: ^Case) -> u64 {
	defer free_all(context.temp_allocator)
	n: u64
	for &s in c.lane.sinks {
		doc, err := schema.write_basic_report(s.entries[:], "", c.lane.desc.bases[:])
		n += u64(len(doc.nodes)) + u64(err.kind)
		tape.destroy_document(&doc)
	}
	return n
}

// ---------------------------------------------------------------------------
// Setup
// ---------------------------------------------------------------------------

add :: proc(row: string, l: ^Lane, bytes: int, parity: string, fn: proc(^Case) -> u64) {
	c := new(Case)
	c.lane, c.parity = l, parity
	bench.run_with(fmt.aprintf("%s_%s", row, l.name), bytes, c, fn, case_parity)
}

verdicts :: proc(old, new: ^rules.Description) -> string {
	r, _ := schema.compare(old, new)
	defer schema.comparison_destroy(&r)
	return fmt.aprintf("%v/%v", r.old_in_new.verdict, r.new_in_old.verdict)
}

// ---------------------------------------------------------------------------
// Synthetic compare cases (AB-01): pairs built from generated schema text.
// Parity is both verdicts plus, per direction, a witness-validity bit: 1 when a
// `.No` witness is taken by the `from` plan and refused by the `to` plan (both
// checks judged, neither undecided), 0 when it is not, 2 when there is no `.No`.
// ---------------------------------------------------------------------------

Syn_Case :: struct {
	parity:  string,
	from:    ^rules.Description,
	to:      ^rules.Description,
	from_c:  ^schema.Compiled,
	to_c:    ^schema.Compiled,
	from_doc: tape.Document,
	to_doc:   tape.Document,
}

syn_parity :: proc(c: ^Syn_Case) -> string { return c.parity }

bench_compare_syn :: proc(c: ^Syn_Case) -> u64 { return compare_run(c.from, c.to) }

// Whether a check error kind is a judged answer rather than a failure to judge (mirrors compare's own set).
err_judged :: proc "contextless" (kind: check.Error_Kind) -> bool {
	#partial switch kind {
	case .Pattern_Undecided, .Exceeded, .Walk, .No_Memory, .Bad_Option, .Unsupported:
		return false
	case:
		return true
	}
}

witness_bit :: proc(inc: ^schema.Inclusion, taken_by, refused_by: ^schema.Compiled) -> int {
	if inc.verdict != .No { return 2 }
	if len(inc.witness.nodes) == 0 { return 0 }
	ra := check.check_document(&inc.witness, &taken_by.plan, {}, nil, context.temp_allocator)
	rb := check.check_document(&inc.witness, &refused_by.plan, {}, nil, context.temp_allocator)
	bit := 1 if (ra.valid && err_judged(ra.err.kind) && !rb.valid && err_judged(rb.err.kind)) else 0
	check.result_destroy(&ra)
	check.result_destroy(&rb)
	return bit
}

syn_verdicts :: proc(from_c, to_c: ^schema.Compiled) -> string {
	r, _ := schema.compare(from_c.description, to_c.description)
	defer schema.comparison_destroy(&r)
	return fmt.aprintf("%v/%v wv=%d/%d", r.old_in_new.verdict, r.new_in_old.verdict,
		witness_bit(&r.old_in_new, from_c, to_c), witness_bit(&r.new_in_old, to_c, from_c))
}

syn_add :: proc(name, from_text, to_text: string) {
	if !bench.selected(name) { return }
	c := new(Syn_Case)
	from_doc, ferr := mock.build_text(from_text)
	if ferr != nil { fail("%s from build: %v", name, ferr) }
	to_doc, terr := mock.build_text(to_text)
	if terr != nil { fail("%s to build: %v", name, terr) }
	c.from_doc, c.to_doc = from_doc, to_doc
	c.from_c = compiled(name, &c.from_doc)
	c.to_c = compiled(name, &c.to_doc)
	c.from, c.to = c.from_c.description, c.to_c.description
	c.parity = syn_verdicts(c.from_c, c.to_c)
	bench.run_with(name, len(from_text) + len(to_text), c, bench_compare_syn, syn_parity)
}

syn_obj :: proc(n: int, val: proc(b: ^strings.Builder, i: int)) -> string {
	b: strings.Builder
	strings.builder_init(&b, context.allocator)
	strings.write_string(&b, `{"type":"object","properties":{`)
	for i in 0 ..< n {
		if i > 0 { strings.write_string(&b, ",") }
		strings.write_string(&b, fmt.tprintf(`"p%d":`, i))
		val(&b, i)
	}
	strings.write_string(&b, `},"required":[`)
	for i in 0 ..< n {
		if i > 0 { strings.write_string(&b, ",") }
		strings.write_string(&b, fmt.tprintf(`"p%d"`, i))
	}
	strings.write_string(&b, `]}`)
	return strings.to_string(b)
}

syn_str_obj :: proc(n: int) -> string {
	return syn_obj(n, proc(b: ^strings.Builder, i: int) {
		strings.write_string(b, `{"type":"string","minLength":1,"maxLength":32}`)
	})
}

// An empty schema: `allOf[S, not S]` with `S` shared by reference.
syn_empty :: proc(n: int) -> string {
	return strings.concatenate({`{"$defs":{"s":`, syn_str_obj(n), `},"allOf":[{"$ref":"#/$defs/s"},{"not":{"$ref":"#/$defs/s"}}]}`})
}

syn_setup :: proc() {
	narrow := `{"type":"object","maxProperties":3,"properties":{"p0":{"type":"string","minLength":5}}}`
	syn_add("compare_refute_absorb", syn_empty(12), narrow)
	syn_add("compare_refute_absorb_both", syn_empty(12), syn_empty(20))
	syn_add("compare_refute_not", syn_obj(8, proc(b: ^strings.Builder, i: int) {
		strings.write_string(b, strings.concatenate({`{"type":"string","pattern":"^a`, fmt.tprintf("%d", i), `.*$","minLength":2}`}))
	}), syn_obj(8, proc(b: ^strings.Builder, i: int) {
		strings.write_string(b, `{"allOf":[{"type":"string","minLength":2},{"not":{"type":"string","pattern":"^b.*$"}}]}`)
	}))
	syn_add("compare_refute_notlen", syn_obj(8, proc(b: ^strings.Builder, i: int) {
		strings.write_string(b, `{"type":"string","minLength":10,"maxLength":12}`)
	}), syn_obj(8, proc(b: ^strings.Builder, i: int) {
		strings.write_string(b, `{"allOf":[{"type":"string","minLength":1},{"not":{"type":"string","maxLength":3}}]}`)
	}))
}

LANES := [?]string{"openapi", "ui5-manifest", "cmake-presets", "geojson", "draft-04", "ansible-meta", "helm-chart-lock", "cspell", "pulumi", "aws-cdk"}

// A row whose result a lane's schema refuses is left out with a note instead of ending the probe.
skip :: proc(row: string, l: ^Lane, why: ..any) {
	fmt.eprintf("skip %s_%s: ", row, l.name)
	fmt.eprintln(..why)
}

main :: proc() {
	fixtures := os.args[1] if len(os.args) > 1 else "bench/fixtures"
	for name in LANES {
		l := lane_load(fixtures, name)
		add("compile", l, l.bytes, "ok", bench_compile)
		if len(l.insts) == 0 { fail("%s: no instances", name) }
		inferred, iok := infer_of(l)
		if !iok || len(inferred.nodes) == 0 { fail("%s: infer failed", name) }
		rules.description_destroy(&inferred)
		add("infer", l, l.inst_text, "ok", bench_infer)
		if w, err := schema.write_schema(l.desc); err.kind == .None && len(w.nodes) > 0 {
			tape.destroy_document(&w)
			add("write", l, l.bytes, "ok", bench_write)
		} else {
			skip("write", l, err.kind, err.keyword)
		}
		if cv, err := convert_to_2020_12(&l.doc); err.kind == .None && len(cv.nodes) > 0 {
			tape.destroy_document(&cv)
			add("convert", l, l.bytes, "ok", bench_convert)
		} else {
			skip("convert", l, err.kind, err.keyword)
		}
		if docs, err := schema.sample(l.desc, sample_options()); err.kind == .None && len(docs) == SAMPLES {
			for &d in docs { tape.destroy_document(&d) }
			delete(docs)
			add("sample", l, l.bytes, fmt.aprintf("samples=%d", SAMPLES), bench_sample)
		} else {
			skip("sample", l, err.kind, err.keyword)
		}
		add("compare_same", l, l.bytes, verdicts(l.desc, l.desc), bench_compare_same)
		if l.has_narrow {
			add("compare_narrowed", l, l.bytes, verdicts(l.desc, l.narrowed), bench_compare_narrowed)
		} else {
			skip("compare_narrowed", l, "no object type")
		}
		if l.errors == 0 { fail("%s: no spoiled instance fails", name) }
		if doc, err := schema.write_basic_report(l.sinks[0].entries[:], "", l.desc.bases[:]); err.kind == .None {
			tape.destroy_document(&doc)
			add("report", l, l.inst_text, fmt.aprintf("spoiled=%d", len(l.sinks)), bench_report)
		} else {
			skip("report", l, err.kind, err.keyword)
		}
		lane_destroy(l)
	}
	syn_setup()
}
