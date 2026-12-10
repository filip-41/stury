package xpath_probe

import "core:fmt"
import "core:os"
import "core:strings"
import bench "bench:harness"
import "stury:formats/xml"
import "stury:lang/xpath"
import "stury:lib/core/tape"
import "stury:lib/query"

// Self-contained probe for `stury:lang/xpath`: XPath 1.0 compilation and evaluation
// over a deterministic 8,000-entry XML feed (count, predicate filter, attribute projection, sum).

ENTRIES :: 8_000

@(private = "file", cold)
probe_fail :: proc(msg: string, args: ..any) -> ! {
	fmt.eprintfln(msg, ..args)
	os.exit(1)
}

@(private = "file")
SERVICES := [8]string{"api", "auth", "billing", "edge", "ingest", "search", "worker", "cache"}
@(private = "file")
REGIONS := [5]string{"us-east", "us-west", "eu-central", "eu-north", "ap-south"}
@(private = "file")
STATUSES := [11]int{200, 200, 200, 201, 204, 304, 400, 404, 500, 502, 503}

@(private = "file")
build_xml_feed :: proc(n: int) -> []u8 {
	sb := strings.builder_make(0, n * 128 + 32)
	strings.write_string(&sb, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<feed>\n")
	for i in 0 ..< n {
		fmt.sbprintf(
			&sb,
			"  <entry id=\"%d\" region=\"%s\" status=\"%d\" latency=\"%d\"><service>%s</service><msg>req-%d</msg></entry>\n",
			i, REGIONS[i % 5], STATUSES[i % 11], (i * 37) % 997 + 1, SERVICES[i & 7], i % 256,
		)
	}
	strings.write_string(&sb, "</feed>\n")
	return transmute([]u8)strings.to_string(sb)
}

Eval_Sink :: struct {
	h:     ^query.Heap,
	hash:  u64,
	count: u64,
}

@(private = "file")
mix_u64 :: #force_inline proc "contextless" (h, v: u64) -> u64 {
	return (h ~ v) * 1099511628211
}

@(private = "file")
xpath_emit :: proc(data: rawptr, v: query.Value) -> bool {
	s := (^Eval_Sink)(data)
	defer query.release(s.h, v)
	s.count += 1
	switch v.kind {
	case .Absent, .Null:
		s.hash = mix_u64(s.hash, 1)
	case .False, .True:
		s.hash = mix_u64(s.hash, 2 if v.kind == .True else 3)
	case .Int:
		s.hash = mix_u64(s.hash, u64(v.i))
	case .Double:
		s.hash = mix_u64(s.hash, transmute(u64)v.f)
	case .Big:
		s.hash = mix_u64(s.hash, 7)
	case .String, .Bytes:
		h := s.hash
		for b in v.s[:v.n] {
			h = (h ~ u64(b)) * 1099511628211
		}
		s.hash = h
	case .Node, .Overlay:
		s.hash = mix_u64(s.hash, u64(v.n))
	case .Array, .Object:
		s.hash = mix_u64(s.hash, u64(v.n) + 11)
	}
	return true
}

Eval_Case :: struct {
	prog: ^xpath.Program,
	doc:  ^tape.Document,
}

@(private = "file")
bench_eval :: proc(c: ^Eval_Case) -> u64 {
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	sink := Eval_Sink{h = &h, hash = 14695981039346656037}
	end, msg := xpath.eval(c.prog, &h, c.doc, nil, 0, xpath_emit, &sink)
	if end != .Done {
		probe_fail("xpath probe: eval failed: end=%v msg=%s", end, msg)
	}
	return sink.hash ~ (sink.count * 31)
}

@(private = "file")
parity_eval :: proc(c: ^Eval_Case) -> string {
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	sink := Eval_Sink{h = &h, hash = 14695981039346656037}
	end, msg := xpath.eval(c.prog, &h, c.doc, nil, 0, xpath_emit, &sink)
	if end != .Done {
		return fmt.tprintf("end=%v msg=%s", end, msg)
	}
	return fmt.tprintf("count=%d hash=%016x", sink.count, sink.hash)
}

run_xpath_case :: proc(name, expr: string, doc: ^tape.Document, bytes: int) {
	if !bench.selected(name) {
		return
	}
	prog, cerr := xpath.compile(expr)
	if cerr.kind != .None || prog == nil {
		probe_fail("xpath probe: compile %q failed: %v", expr, cerr)
	}
	defer xpath.destroy_program(prog)

	c := Eval_Case{prog = prog, doc = doc}
	bench.run_with(name, bytes, &c, bench_eval, parity_eval)
}

main :: proc() {
	if !bench.selected("xpath_count", "xpath_filter_status", "xpath_slice_attr", "xpath_sum_latency") {
		return
	}
	src := build_xml_feed(ENTRIES)
	defer delete(src)

	doc, berr := xml.build(src, .Xml, {}, context.allocator)
	if berr != nil {
		probe_fail("xpath probe: xml.build failed: %v", berr)
	}
	defer tape.destroy(&doc)

	run_xpath_case("xpath_count", "count(/feed/entry)", &doc, len(src))
	run_xpath_case("xpath_filter_status", "/feed/entry[@status >= 500]/service", &doc, len(src))
	run_xpath_case("xpath_slice_attr", "/feed/entry[position() <= 200]/@region", &doc, len(src))
	run_xpath_case("xpath_sum_latency", "sum(/feed/entry/@latency)", &doc, len(src))
}
