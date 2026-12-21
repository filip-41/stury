package json_tests

import "core:fmt"
import "core:math/rand"
import "core:strings"
import "core:testing"
import "stury:host"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:testkit"

// The next record with its error, as `records_next` gives every record, the form the tests follow the records
// through. A validate keeps only the records that do not read, which the records laws hold to `records_next`'s.
@(private = "file")
one_record :: proc(r: ^json.Records) -> (rec: tape.Record, more: bool) {
	out: [1]tape.Record
	n := json.records_next(r, out[:])
	return out[0], n == 1
}

@(private = "file")
one_scan :: proc(r: ^json.Records, demand: ^tape.Demand, read := tape.Read_Options{}) -> (rec: tape.Record, doc: tape.Document, more: bool) {
	out: [1]tape.Record
	docs: [1]tape.Document
	n := json.records_scan(r, demand, out[:], docs[:], read)
	return out[0], docs[0], n == 1
}

// `err` with the offset it names moved by `by`, as a read in place in a text names what a read of a part of it alone
// names in the part.
@(private = "file")
moved :: proc(err: tape.Error, by: u64) -> tape.Error {
	#partial switch e in err {
	case tape.Fault:
		f := e
		f.at += by
		return f
	case tape.Exceeded:
		x := e
		if x.kind != .Memory {
			x.at += by
		}
		return x
	}
	return err
}

// The spans of the lines of `src` that hold a record: from the first byte that is no white space to the line's end
// less a CR.
@(private = "file")
line_spans :: proc(src: string) -> [][2]u64 {
	spans := make([dynamic][2]u64, context.temp_allocator)
	lo := 0
	for lo < len(src) {
		hi := strings.index_byte(src[lo:], '\n')
		end := len(src) if hi < 0 else lo + hi
		first := lo
		for first < end && strings.index_byte(" \t\r", src[first]) >= 0 {
			first += 1
		}
		cut := end
		if cut > first && src[cut - 1] == '\r' {
			cut -= 1
		}
		if first < end {
			append(&spans, [2]u64{u64(first), u64(cut)})
		}
		lo = end + 1
	}
	return spans[:]
}

// Lines whose records repeat their members' gaps, so that the walk learns them, and lines a walk of the whole text
// reads past, into, or differently from the line alone.
@(private = "file")
RECORD_LINES := []string {
	`{"ts":"2026-10-03T04:03:24.502Z","level":"info","service":"shipping","status":338,"id":"req-04ef1962"}`,
	`{"ts":"2026-10-03T00:44:00.944Z","level":"trace","service":"payments","status":363,"id":"req-6e6aa570"}`,
	`{"ts":"2026-10-03T12:38:18.852Z","level":"warn","service":"inventory","status":200,"id":"req-1"}`,
	`{"ts":"2026-10-03T12:38:18.852Z","level":"warn","service":"inventory","status":200,"id":"req-2"}  `,
	`{"ts":"2026-10-03T12:38:18.852Z","level":"warn","service":"inventory","status":200,"id":"req-3"}` + "\r",
	`{"ts":"2026-10-03T12:38:18.852Z", "level":"warn","service":"inventory","status":200,"id":"req-4"}`,
	`{"ts":"2026-10-03T12:38:18.852Z","level":"warn","service":"inventory","status":201,"id":"req-5"} x`,
	`{"ts":"2026-10-03T12:38:18.852Z","level":"warn","service":"inventory","status":`,
	`202,"id":"req-6"}`,
	`{"ts":"2026-10-03T12:38:18.852Z","level":"warn","service":"inventory","status":203,"id":"req-7"`,
	`}`,
	`{"ts":"2026-10-03T12:38:18.852Z","level":"warn","service":"inventory","status":204,"id":"req-8"}{}`,
	`  [1, 2, {"status": 3}]  `,
	``,
	"  \t ",
	`"text"`,
	`12`,
	`-`,
	`true`,
	`{"status":1,"status":2}`,
	`{"level":"aAb","status":"\t"}`,
	"{\"level\":\"a\tb\",\"status\":5}",
	`{"ts":"2026-10-03T12:38:18.852Z","level":"warn","service":"inventory","status":205,"id":"req-9"} // note`,
	`/* head */ {"status":206}`,
	`{"status":[1,2,],}`,
	`{status:207}`,
	`[[[[[[[[[[{"status":208}]]]]]]]]]]`,
	`{"ts":"2026-10-03T12:38:18.852Z","level":"warn","service":"inventory","status":209,"id":"req-10"}`,
}

@(private = "file")
record_lines :: proc() -> string {
	b := strings.builder_make(context.temp_allocator)
	for round in 0 ..< 3 {
		for line, i in RECORD_LINES {
			strings.write_string(&b, line)
			strings.write_string(&b, "\r\n" if (i + round) % 5 == 0 else "\n")
		}
	}
	strings.write_string(&b, RECORD_LINES[0])
	return strings.to_string(b)
}

@(private = "file")
expect_line_scan_parity :: proc(
	t: ^testing.T, src: []u8, spans: [][2]u64, path: []tape.Step, demand: ^tape.Demand,
	spec := json.Spec.Json, loc := #caller_location,
) {
	for stop in ([]bool{false, true}) {
		r := json.records_open(src, .Lines, spec)
		defer tape.destroy_records(&r)
		for span, i in spans {
			rec, doc, ok := one_scan(&r, demand, {stop_early = stop})
			line := src[span[0]:span[1]]
			alone, err := json.scan(line, demand, spec, {stop_early = stop})
			got, want := fmt.tprint(testkit.render_answers(&doc), testkit.render_doc(&doc)), fmt.tprint(testkit.render_answers(&alone), testkit.render_doc(&alone))
			testing.expectf(t, ok && rec == {span[0], span[1], moved(err, span[0]), {}} && got == want, "%v %v scan stop %v line %d %q: %v %s, want %v %s", spec, path, stop, i, line, rec, got, err, want, loc = loc)
			tape.destroy(&doc)
			tape.destroy(&alone)
		}
	}
}

// Each line's record is judged, found and scanned as a read of the line alone does, with its offsets in the text, and
// a refused record leaves the records going on at the next line.
@(test)
records_read_each_line_as_alone :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := record_lines()
	raw := transmute([]u8)src
	spans := line_spans(src)
	path := []tape.Step{tape.Name("status")}
	demand, _ := tape.demand_of({path, {tape.Name("level")}})
	defer tape.destroy_demand(&demand)
	for spec in json.Spec {
		r := json.records_open(raw, .Lines, spec)
		defer tape.destroy_records(&r)
		for span, i in spans {
			rec, more := one_record(&r)
			line := raw[span[0]:span[1]]
			want := moved(json.validate(line, spec), span[0])
			testing.expectf(t, more && rec == {span[0], span[1], want, {}}, "%v validate line %d %q: %v %v, want %v", spec, i, line, rec, more, want)
		}
		_, more := one_record(&r)
		testing.expectf(t, !more && r.err == nil && r.index == u64(len(spans)), "%v validate end: %v %v", spec, r.err, r.index)
		expect_line_scan_parity(t, raw, spans, path, &demand, spec)
	}
}

// Each element of the root array is read as its value alone is. A fault ends the records with the fault `validate`
// gives for the text, after the elements before it.
@(test)
records_read_the_root_arrays_elements :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Case :: struct {
		src:      string,
		spec:     json.Spec,
		elements: []string,
	}
	cases := []Case {
		{` [ 1 , {"status":2} , "x" ,[3]] `, .Json, {"1", `{"status":2}`, `"x"`, "[3]"}},
		{`[]`, .Json, {}},
		{"\xef\xbb\xbf[true]", .Json, {"true"}},
		{`[1,]`, .Json, {"1"}},
		{`[1,]`, .Jsonc, {"1"}},
		{`[1 /* c */, // d` + "\n" + `{"status":2}]`, .Jsonc, {"1", `{"status":2}`}},
		{`[1,2 3]`, .Json, {"1", "2"}},
		{`[1,{"status":`, .Json, {"1"}},
		{`[1] x`, .Json, {"1"}},
		{`[1,[2,]]`, .Json, {"1"}},
		{`{"status":1}`, .Json, {}},
		{`5`, .Json, {}},
		{``, .Json, {}},
		{`[{status:1},'x']`, .Json5, {"{status:1}", "'x'"}},
	}
	path := []tape.Step{tape.Name("status")}
	demand, _ := tape.demand_of({path})
	defer tape.destroy_demand(&demand)
	for c in cases {
		src := transmute([]u8)c.src
		// A root of another kind holds no elements.
		want_end := tape.Error(tape.Bad_Option{"framing"}) if c.src == `{"status":1}` || c.src == `5` else json.validate(src, c.spec)
		r := json.records_open(src, .Elements, c.spec)
		defer tape.destroy_records(&r)
		for e, i in c.elements {
			lo := u64(strings.index(c.src, e))
			rec, more := one_record(&r)
			testing.expectf(t, more && rec == {lo, lo + u64(len(e)), nil, {}}, "%q validate %d: %v %v", c.src, i, rec, more)
		}
		_, more := one_record(&r)
		testing.expectf(t, !more && r.err == want_end, "%q validate end: %v, want %v", c.src, r.err, want_end)
		tape.destroy_records(&r)
		r = json.records_open(src, .Elements, c.spec)
		for e, i in c.elements {
			rec, doc, ok := one_scan(&r, &demand)
			alone, _ := json.scan(transmute([]u8)e, &demand, c.spec)
			got, want := testkit.render_answers(&doc), testkit.render_answers(&alone)
			testing.expectf(t, ok && rec.err == nil && got == want, "%q scan %d: %v %s, want %s", c.src, i, rec, got, want)
			tape.destroy(&doc)
			tape.destroy(&alone)
		}
		_, _, more = one_scan(&r, &demand)
		testing.expectf(t, !more && r.err == want_end, "%q scan end: %v, want %v", c.src, r.err, want_end)
	}
}

// The budget's depth and steps hold for each line's record, and under `.Elements` the steps count the whole text, as
// `validate` counts them.
@(test)
records_keep_the_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	lines := "[[1]]\n[[[1]]]\n{\"a\":[1],\"b\":[2]}\n"
	opts := json.Options{budget = {depth = 2, steps = 2}}
	r := json.records_open(transmute([]u8)lines, .Lines, .Json, opts)
	defer tape.destroy_records(&r)
	for span in line_spans(lines) {
		rec, _ := one_record(&r)
		want := moved(json.validate(transmute([]u8)lines[span[0]:span[1]], .Json, opts), span[0])
		testing.expectf(t, rec.err == want, "%q: %v, want %v", lines[span[0]:span[1]], rec.err, want)
	}
	for src in ([]string{`[[1],[2],[3]]`, `[[1],[[2]]]`, `[1,2,3]`, `{"a":[1],"b":[2],"c":[3]}`, `{"a":[1],"b":[[2]]}`, `{"a":1,"b":2,"c":3}`}) {
		opts = {budget = {depth = 2, steps = 3}}
		tape.destroy_records(&r)
		r = json.records_open(transmute([]u8)src, .Elements if src[0] == '[' else .Members, .Json, opts)
		for {
			_, more := one_record(&r)
			if !more {
				break
			}
		}
		want := json.validate(transmute([]u8)src, .Json, opts)
		testing.expectf(t, r.err == want, "%q: %v, want %v", src, r.err, want)
	}
}

// Options no records read takes end the records before any is read: a path under `.Lines`, `.Seq` or `.Concatenated`,
// and a policy for repeated keys a path read refuses.
@(test)
records_refuse_options_they_cannot_take :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string("{\"a\":1}\n")
	for framing in ([]tape.Framing{.Lines, .Seq, .Concatenated}) {
		r := json.records_open(src, framing, path = {tape.Name("a")})
		defer tape.destroy_records(&r)
		_, more := one_record(&r)
		testing.expectf(t, !more && r.err == tape.Error(tape.Bad_Option{"path"}), "%v with path: %v", framing, r.err)
	}
	r := json.records_open(src, opts = {dups = .Refuse})
	defer tape.destroy_records(&r)
	dem, _ := tape.demand_of({{tape.Name("a")}})
	defer tape.destroy_demand(&dem)
	_, doc, more := one_scan(&r, &dem)
	tape.destroy(&doc)
	testing.expectf(t, !more && r.err == tape.Error(tape.Bad_Option{"dups"}) && r.index == 0, "refuse: %v", r.err)
	// Invalid format option (`Dsv_Options` on JSON) + long path (> 7 steps) reports `Bad_Option{"format"}` before frame init.
	long_path := [?]tape.Step{
		tape.Name("a"), tape.Name("b"), tape.Name("c"), tape.Name("d"),
		tape.Name("e"), tape.Name("f"), tape.Name("g"), tape.Name("h"),
	}
	rf := json.records_open(transmute([]u8)string(`{}`), .Elements, .Json, {format = tape.Dsv_Options{}}, long_path[:])
	defer tape.destroy_records(&rf)
	testing.expect_value(t, rf.err, tape.Error(tape.Bad_Option{"format"}))
}

// Each member of the root object is read as its value alone is, with its key as written and whether it needs decoding.
// A fault ends the records with the fault `validate` gives for the text, after the members before it.
@(test)
records_read_the_root_objects_members :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Member :: struct {
		key:     string,
		escaped: bool,
		value:   string,
	}
	Case :: struct {
		src:     string,
		spec:    json.Spec,
		members: []Member,
	}
	cases := []Case {
		{` { "a" : 1 , "b":{"status":2} , "c" :"x" ,"d":[3]} `, .Json, {{"a", false, "1"}, {"b", false, `{"status":2}`}, {"c", false, `"x"`}, {"d", false, "[3]"}}},
		{`{}`, .Json, {}},
		{"\xef\xbb\xbf{\"k\":true}", .Json, {{"k", false, "true"}}},
		{`{"a\nb":1,"\u0073tatus":{"status":2},"":null,"é":"é"}`, .Json, {{`a\nb`, true, "1"}, {`\u0073tatus`, true, `{"status":2}`}, {``, false, "null"}, {"é", false, `"é"`}}},
		{`{"a":1,"a":2}`, .Json, {{"a", false, "1"}, {"a", false, "2"}}},
		{`{"a":1,}`, .Json, {{"a", false, "1"}}},
		{`{"a":1,}`, .Jsonc, {{"a", false, "1"}}},
		{`{"a" /* c */ : // d` + "\n" + `1 /* e */, /* f */ "b":[2]}`, .Jsonc, {{"a", false, "1"}, {"b", false, "[2]"}}},
		{`{"a":1,"b" 2}`, .Json, {{"a", false, "1"}}},
		{`{"a":1,"b":`, .Json, {{"a", false, "1"}}},
		{`{"a":1,"b"`, .Json, {{"a", false, "1"}}},
		{`{"a":1,3:4}`, .Json, {{"a", false, "1"}}},
		{`{"a":1} x`, .Json, {{"a", false, "1"}}},
		{`{"a":1,"b":[2,]}`, .Json, {{"a", false, "1"}}},
		{`{"a":`, .Json, {}},
		{`{`, .Json, {}},
		{`[1,2]`, .Json, {}},
		{`5`, .Json, {}},
		{``, .Json, {}},
		{`{status:1,'b':'x',$c_1:{status:2},"d\u0041":3,e\u0041:4}`, .Json5, {{"status", false, "1"}, {"b", false, "'x'"}, {"$c_1", false, "{status:2}"}, {`d\u0041`, true, "3"}, {`e\u0041`, true, "4"}}},
		{`{status:1,}`, .Json5, {{"status", false, "1"}}},
		{`{a:1,,}`, .Json5, {{"a", false, "1"}}},
	}
	path := []tape.Step{tape.Name("status")}
	demand, _ := tape.demand_of({path})
	defer tape.destroy_demand(&demand)
	for c in cases {
		src := transmute([]u8)c.src
		// A root of another kind holds no members.
		want_end := tape.Error(tape.Bad_Option{"framing"}) if c.src == `[1,2]` || c.src == `5` else json.validate(src, c.spec)
		at := 0
		spans := make([][2]u64, len(c.members), context.temp_allocator)
		for m, i in c.members {
			k := at + strings.index(c.src[at:], m.key)
			v := k + len(m.key) + strings.index(c.src[k + len(m.key):], m.value)
			spans[i] = {u64(v), u64(v + len(m.value))}
			at = v + len(m.value)
		}
		check :: proc(t: ^testing.T, what: string, c: Case, rec: tape.Record, i: int, spans: [][2]u64, m: Member) {
			in_src := rec.key.lo <= u64(len(c.src)) && u64(rec.key.n) <= u64(len(c.src)) - rec.key.lo
			raw := c.src[rec.key.lo:][:rec.key.n] if in_src else ""
			testing.expectf(t, rec.lo == spans[i][0] && rec.hi == spans[i][1] && rec.err == nil, "%q %s %d: %v, want %v", c.src, what, i, rec, spans[i])
			testing.expectf(t, rec.key.role == .Key && raw == m.key && tape.text_decodes(rec.key) == m.escaped, "%q %s %d key: %q %v, want %q %v", c.src, what, i, raw, tape.text_decodes(rec.key), m.key, m.escaped)
		}
		r := json.records_open(src, .Members, c.spec)
		defer tape.destroy_records(&r)
		for m, i in c.members {
			rec, more := one_record(&r)
			testing.expectf(t, more, "%q validate %d: ended with %v", c.src, i, r.err)
			check(t, "validate", c, rec, i, spans, m)
		}
		_, more := one_record(&r)
		testing.expectf(t, !more && r.err == want_end, "%q validate end: %v, want %v", c.src, r.err, want_end)
		tape.destroy_records(&r)
		r = json.records_open(src, .Members, c.spec)
		for m, i in c.members {
			rec, doc, ok := one_scan(&r, &demand)
			alone, _ := json.scan(transmute([]u8)m.value, &demand, c.spec)
			got, want := testkit.render_answers(&doc), testkit.render_answers(&alone)
			testing.expectf(t, ok && got == want, "%q scan %d: %s, want %s", c.src, i, got, want)
			check(t, "scan", c, rec, i, spans, m)
			tape.destroy(&doc)
			tape.destroy(&alone)
		}
		_, _, more = one_scan(&r, &demand)
		testing.expectf(t, !more && r.err == want_end, "%q scan end: %v, want %v", c.src, r.err, want_end)
	}
}

// The records come out the same whatever the size of the batches they are read in, the end of the records included.
@(test)
records_read_alike_in_any_batch_size :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Case :: struct {
		src:     string,
		framing: tape.Framing,
	}
	lines := record_lines()
	cases := []Case {
		{lines, .Lines},
		{`[1, {"status":2}, "x", [3], {"status":5,"level":"a"}, 7, {"status":8}, 9, [{"status":10}], 11,]`, .Elements},
		{`{"a":1, "b":{"status":2}, "c":"x", "d":[3], "e":{"status":5,"level":"a"}, "f":7, "g":{"status":8}, "h":9} x`, .Members},
	}
	path := []tape.Step{tape.Name("status")}
	demand, _ := tape.demand_of({path, {tape.Name("level")}})
	defer tape.destroy_demand(&demand)
	for c in cases {
		src := transmute([]u8)c.src
		want_recs := make([dynamic]tape.Record, context.temp_allocator)
		want_docs := make([dynamic]string, context.temp_allocator)
		for size in ([]int{1, 2, 3, 7, 100}) {
			recs := make([dynamic]tape.Record, context.temp_allocator)
			docs := make([dynamic]string, context.temp_allocator)
			out := make([]tape.Record, size, context.temp_allocator)
			scanned := make([]tape.Document, size, context.temp_allocator)
			r := json.records_open(src, c.framing)
			defer tape.destroy_records(&r)
			for {
				n := json.records_next(&r, out)
				append(&recs, ..out[:n])
				if n < size {
					break
				}
			}
			end := r.err
			tape.destroy_records(&r)
			// A validate keeps the records that do not read, in order.
			r = json.records_open(src, c.framing)
			bad := make([dynamic]tape.Record, context.temp_allocator)
			for {
				n := json.records_validate(&r, out)
				append(&bad, ..out[:n])
				if n < size {
					break
				}
			}
			k := 0
			for rec in recs {
				if rec.err != nil {
					testing.expectf(t, k < len(bad) && bad[k] == rec, "%q size %d bad record %d: %v, want %v", c.src, size, k, bad[k] if k < len(bad) else tape.Record{}, rec)
					k += 1
				}
			}
			testing.expectf(t, k == len(bad) && r.err == end && r.index == u64(len(recs)), "%q size %d validate: %d bad records ending %v, want %d ending %v", c.src, size, len(bad), r.err, k, end)
			tape.destroy_records(&r)
			r = json.records_open(src, c.framing)
			for {
				n := json.records_scan(&r, &demand, out, scanned)
				for &doc in scanned[:n] {
					append(&docs, fmt.tprint(testkit.render_answers(&doc), testkit.render_doc(&doc)))
					tape.destroy(&doc)
				}
				if n < size {
					break
				}
			}
			testing.expectf(t, r.err == end, "%q size %d scan end: %v, want %v", c.src, size, r.err, end)
			if size == 1 {
				want_recs, want_docs = recs, docs
				continue
			}
			testing.expectf(t, len(recs) == len(want_recs) && len(want_recs) > 0, "%q size %d: %d records, want %d", c.src, size, len(recs), len(want_recs))
			for rec, i in recs {
				if i < len(want_recs) {
					testing.expectf(t, rec == want_recs[i] && docs[i] == want_docs[i], "%q size %d record %d: %v %s, want %v %s", c.src, size, i, rec, docs[i], want_recs[i], want_docs[i])
				}
			}
		}
	}
}

// A scanner kept from record to record reads each record as a read of it alone does, after records that
// left rings grown, answers made, and paths settled or not.
@(test)
records_reset_their_readers_between_records :: proc(t: ^testing.T) {
	testkit.deadline(t)
	b := strings.builder_make(context.temp_allocator)
	long := strings.builder_make(context.temp_allocator)
	strings.write_string(&long, `{"a":[`)
	for i in 0 ..< 200 {
		fmt.sbprintf(&long, `%s{"b":%d}`, "," if i > 0 else "", i)
	}
	strings.write_string(&long, `]}`)
	lines := []string {
		`{"a":[1,2,3,{"b":4}]}`,
		strings.to_string(long),
		`{"a":[{"b":1},{"b":2}],"c":1}`,
		`{"a":[]}`,
		`{"a":5}`,
		`{"a":[{"b":1},{"c":2},{"b":3}]}`,
		`[1,2]`,
		`{"a":[1,2,3,4,5,6,7,8,9,10]}`,
		`{"a":[1,2,`,
		strings.to_string(long),
		`{"a":[9,8]}`,
		`{"a":[{"b":1}]}  x`,
		`{"a":{"b":1}} `,
	}
	for line in lines {
		strings.write_string(&b, line)
		strings.write_byte(&b, '\n')
	}
	src := transmute([]u8)strings.to_string(b)
	paths := [][]tape.Step {
		{tape.Name("a"), tape.Index(-1)},
		{tape.Name("a"), tape.Index(-150)},
		{tape.Name("a"), tape.Index(2)},
		{tape.Name("a"), tape.Slice{lo = -2}},
		{tape.Name("a"), tape.All{}, tape.Name("b")},
		{tape.Name("a")},
	}
	spans := line_spans(string(src))
	for path in paths {
		demand, _ := tape.demand_of({path, {tape.Name("c")}})
		defer tape.destroy_demand(&demand)
		expect_line_scan_parity(t, src, spans, path, &demand)
	}
}

// A record the read refuses for its budget or its memory ends with that error as a read of it alone does, and the
// records go on after it, under `.Elements` and `.Members` as under `.Lines`.
@(test)
records_go_on_after_a_record_the_budget_refuses :: proc(t: ^testing.T) {
	testkit.deadline(t)
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"a":[`)
	for i in 0 ..< 70 {
		fmt.sbprintf(&b, "%s%d", "," if i > 0 else "", i)
	}
	strings.write_string(&b, `]}`)
	big := strings.to_string(b)
	values := []string{big, `{"a":2}`, big, `{"a":3}`}
	Case :: struct {
		framing: tape.Framing,
		src:     string,
	}
	cases := []Case {
		{.Elements, strings.concatenate({"[", strings.join(values, ", ", context.temp_allocator), "]"}, context.temp_allocator)},
		{.Members, strings.concatenate({`{"k0":`, strings.join(values, `, "k":`, context.temp_allocator), "}"}, context.temp_allocator)},
		{.Lines, strings.join(values, "\n", context.temp_allocator)},
	}
	scan_path := []tape.Step{tape.Name("a")}
	ring_path := []tape.Step{tape.Name("a"), tape.Index(-65)}
	demand, _ := tape.demand_of({scan_path})
	defer tape.destroy_demand(&demand)
	ring_demand, _ := tape.demand_of({ring_path})
	defer tape.destroy_demand(&ring_demand)
	limits := []json.Options{{budget = {nodes = 10}}, {budget = {memory = 1200}}}
	for c in cases {
		src := transmute([]u8)c.src
		for opts in limits {
			spans := make([dynamic][2]u64, context.temp_allocator)
			at := 0
			for v in values {
				lo := at + strings.index(c.src[at:], v)
				append(&spans, [2]u64{u64(lo), u64(lo + len(v))})
				at = lo + len(v)
			}
			for dem in ([2]^tape.Demand{&demand, &ring_demand}) {
				refused := 0
				r := json.records_open(src, c.framing, .Json, opts)
				defer tape.destroy_records(&r)
				for span, i in spans {
					rec, doc, ok := one_scan(&r, dem)
					alone, err := json.scan(src[span[0]:span[1]], dem, .Json, {}, opts)
					if err != nil {
						refused += 1
						_, p, _ := tape.answer({doc = &doc}, 0, 0)
						testing.expectf(t, p == .Missing, "%v %v scan %d: a refused record answers %v", c.framing, opts.budget, i, p)
					}
					testing.expectf(t, ok && rec.lo == span[0] && rec.hi == span[1] && rec.err == moved(err, span[0]), "%v %v scan %d: %v %v, want %v", c.framing, opts.budget, i, rec, ok, err)
					tape.destroy(&doc)
					tape.destroy(&alone)
				}
				_, _, more := one_scan(&r, dem)
				testing.expectf(t, !more && r.err == nil && refused > 0, "%v %v scan end: %v, %d refused", c.framing, opts.budget, r.err, refused)
			}
		}
	}
}

// The records a caller picking the format at run time makes through `tape.Reads` read as `records_open`'s do.
@(test)
records_read_alike_through_the_format_handle :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Case :: struct {
		src:     string,
		framing: tape.Framing,
		spec:    json.Spec,
	}
	cases := []Case {
		{record_lines(), .Lines, .Json},
		{`[1, {"status":2}, "x", [3], {"status":5,"level":"a"}, 7,]`, .Elements, .Jsonc},
		{`{"a":1, b:{"status":2}, "c":[3]} x`, .Members, .Json5},
	}
	path := []tape.Step{tape.Name("status")}
	demand, _ := tape.demand_of({path, {tape.Name("level")}})
	defer tape.destroy_demand(&demand)
	for c in cases {
		src := transmute([]u8)c.src
		reads := json.reads(c.spec)
		out, want: [64]tape.Record
		docs, want_docs: [64]tape.Document
		for op in 0 ..< 3 {
			r := json.records_open(src, c.framing, c.spec)
			defer tape.destroy_records(&r)
			made, err := reads.records(json.as(c.spec), src, c.framing, {}, nil, context.allocator)
			testing.expectf(t, err == nil, "%q: %v", c.src, err)
			n, m: int
			switch op {
			case 0:
				n, m = json.records_validate(&r, want[:]), tape.records_validate(made, out[:])
			case 1:
				n, m = json.records_next(&r, want[:]), tape.records_next(made, out[:])
			case 2:
				n, m = json.records_scan(&r, &demand, want[:], want_docs[:]), tape.records_scan(made, &demand, out[:], docs[:])
			}
			testing.expectf(t, n == m && (n > 0 || op == 0) && r.err == made.err && r.index == made.index, "%q op %d: %d records ending %v, want %d ending %v", c.src, op, m, made.err, n, r.err)
			for i in 0 ..< min(n, m) {
				testing.expectf(t, out[i] == want[i], "%q op %d record %d: %v, want %v", c.src, op, i, out[i], want[i])
				if op == 2 {
					testing.expectf(t, testkit.render_doc(&docs[i]) == testkit.render_doc(&want_docs[i]), "%q record %d: %s, want %s", c.src, i, testkit.render_doc(&docs[i]), testkit.render_doc(&want_docs[i]))
					tape.destroy(&docs[i])
					tape.destroy(&want_docs[i])
				}
			}
			tape.destroy_records(made)
		}
	}
}

// Each record of a text answers as the text of that record alone does, for its verdict, each path found and the scan of
// them, whole and in windows of several sizes.
@(test)
records_answer_as_their_own_text :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	src := transmute([]u8)record_lines()
	paths := [][]tape.Step{{tape.Name("status")}, {tape.Name("level")}, {tape.Name("id")}, {tape.Index(0)}, {tape.All{}}, {tape.Name("zz")}}
	for spec in json.Spec {
		for cuts in ([][]int{nil, {len(src) / 2}, {1, 2, 3}, testkit.cuts_by(len(src), 7), testkit.cuts_by(len(src), 64), testkit.cuts_by(len(src), 500)}) {
			run := testkit.Piece_Run{src, json.reads(spec), json.as(spec), {}, cuts}
			if !testkit.records_alone_agree(t, run, {}, paths, "lines") {
				return
			}
		}
	}
}

// Records at a path, over the suites' files and random texts of every grammar, are the children of the container the
// path reaches in the build, each read as the build reads it, and end with the verdict `validate` gives for the text.
@(test)
records_at_a_path_agree_with_the_build :: proc(t: ^testing.T) {
	testkit.deadline(t)
	state: rand.Default_Random_State
	context.random_generator = testkit.seeded(t, &state, 0x7ec0)
	read := 0
	files := corpus_files()
	defer delete(files)
	for file in files {
		read += testkit.records_at_agree(t, json.reads(file.spec), json.as(file.spec), file.data, {}, file.name)
	}
	for f in FLAVORS {
		for _ in 0 ..< testkit.rounds(100) {
			src := random_text(f)
			read += testkit.records_at_agree(t, json.reads(f.spec), json.as(f.spec), src, flavor_options(f), "generated")
		}
	}
	testing.expectf(t, read > 1000, "%d containers read", read)
}

// Records at a path take the members of a repeated key as `scan` does: the first under `.First`, and the last under
// `.Last`, but for one met once a record was given, which ends the records at its key. `.Group` takes every member in
// document order, and `.All` is refused. A value of another kind than the framing takes is refused, null included, and
// a path the text has no value for holds no records.
@(test)
records_at_a_path_follow_the_policy_for_repeated_keys :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Case :: struct {
		src:   string,
		path:  []tape.Step,
		dups:  tape.Duplicates,
		want:  []string,
		end:   tape.Error,
	}
	a, ab := []tape.Step{tape.Name("a")}, []tape.Step{tape.Name("a"), tape.Name("b")}
	twice := `{"a":[1],"a":[2,3]}`
	scalar := `{"a":1,"a":[2,3]}`
	empty := `{"a":[],"a":[2]}`
	nested := `{"a":{"b":[1]},"a":{"b":[2,3]}}`
	inner := `{"a":{"b":[1],"b":[2,3]}}`
	framing := tape.Error(tape.Bad_Option{"framing"})
	cases := []Case {
		{twice, a, .First, {"1"}, nil},
		{twice, a, .Last, {"1"}, tape.Fault{at = 9, kind = .Duplicate_Key}},
		{twice, a, .Default, {"1"}, tape.Fault{at = 9, kind = .Duplicate_Key}},
		{twice, a, .Group, {"1", "2", "3"}, nil},
		{twice, a, .All, {}, tape.Bad_Option{"dups"}},
		{scalar, a, .First, {}, framing},
		{scalar, a, .Last, {"2", "3"}, nil},
		{scalar, a, .Group, {}, framing},
		{empty, a, .First, {}, nil},
		{empty, a, .Last, {"2"}, nil},
		{empty, a, .Group, {"2"}, nil},
		{nested, ab, .First, {"1"}, nil},
		{nested, ab, .Last, {"1"}, tape.Fault{at = 15, kind = .Duplicate_Key}},
		{nested, ab, .Group, {"1", "2", "3"}, nil},
		{inner, ab, .First, {"1"}, nil},
		{inner, ab, .Last, {"1"}, tape.Fault{at = 14, kind = .Duplicate_Key}},
		{inner, ab, .Group, {"1", "2", "3"}, nil},
		{`{"a":{"b":1},"a":{"b":[2]}}`, ab, .Last, {"2"}, nil},
		{`{"a":{"b":1},"a":{"c":[2]}}`, ab, .Last, {}, nil},
		{`{"a":{"b":1},"a":{"c":[2]}}`, ab, .First, {}, framing},
		{`{"a":[2],"a":1}`, a, .Last, {"2"}, tape.Fault{at = 9, kind = .Duplicate_Key}},
		{`{"a":1}`, a, .Last, {}, framing},
		{`{"a":null}`, a, .First, {}, framing},
		{`{"a":{}}`, a, .Last, {}, framing},
		{`{"a":1,"b":[2]}`, ab, .Last, {}, nil},
		{`{"b":[1]}`, a, .Last, {}, nil},
		{`[[1],{"a":2}]`, {tape.Index(1)}, .Last, {}, framing},
	}
	for c in cases {
		src := transmute([]u8)c.src
		opts := json.Options{dups = c.dups}
		r := json.records_open(src, .Elements, .Json, opts, c.path)
		defer tape.destroy_records(&r)
		got := make([dynamic]string, context.temp_allocator)
		for {
			rec, more := one_record(&r)
			if !more {
				break
			}
			append(&got, c.src[rec.lo:rec.hi])
		}
		ok := len(got) == len(c.want) && testkit.same_refusal(r.err, c.end)
		for g, i in got {
			ok &&= i < len(c.want) && g == c.want[i]
		}
		testing.expectf(t, ok, "%s %v under %v: %v ending %v, want %v ending %v", c.src, c.path, c.dups, got[:], r.err, c.want, c.end)
		// The records of a policy that takes one member are the elements of the container `scan` answers.
		if c.end == nil && len(got) > 0 && c.dups != .Group {
			dem, _ := tape.demand_of({c.path})
			defer tape.destroy_demand(&dem)
			sdoc, err := json.scan(src, &dem, .Json, {}, opts)
			defer tape.destroy(&sdoc)
			ai, ap, _ := tape.answer({doc = &sdoc}, 0, 0)
			testing.expectf(t, err == nil && ap == .Found && sdoc.nodes[ai].kind == .Array && sdoc.nodes[ai].lo < u64(strings.index(c.src, got[0])), "%s %v under %v: scan %v %v", c.src, c.path, c.dups, ap, err)
		}
	}
}

// The values records at a path pass are judged under the read's memory budget, as `validate` judges them.
@(test)
records_at_a_path_judge_what_they_pass_within_the_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	text := strings.concatenate({`{"s":`, strings.repeat("[", 5000, context.temp_allocator), strings.repeat("]", 5000, context.temp_allocator), `,"a":[1,2,3]}`}, context.temp_allocator)
	src := transmute([]u8)text
	opts := json.Options{budget = {memory = 4096}}
	want := json.validate(src, .Json, opts)
	testing.expectf(t, want == tape.Error(tape.Exceeded{at = tape.NO_BYTE, kind = .Memory}), "validate: %v", want)
	r := json.records_open(src, .Elements, .Json, opts, {tape.Name("a")})
	defer tape.destroy_records(&r)
	out: [4]tape.Record
	n := json.records_validate(&r, out[:])
	testing.expectf(t, n == 0 && r.err == want && r.index == 0, "records: %d of %d read, %v", n, r.index, r.err)
}

// A fault early in a window that more bytes follow ends the records there, and the window's caller keeps none of the
// text past it.
@(test)
records_in_pieces_end_at_a_fault_the_window_holds :: proc(t: ^testing.T) {
	testkit.deadline(t)
	text := strings.concatenate({`{"a":[1,x,`, strings.repeat("2,", 4096, context.temp_allocator)}, context.temp_allocator)
	for framing in ([]tape.Framing{.Elements, .Members}) {
		p := tape.Pieces{allocator = context.allocator}
		defer tape.destroy(&p)
		path := []tape.Step{tape.Name("a")} if framing == .Elements else nil
		r := json.records_open(transmute([]u8)text, framing, .Json, {pieces = &p}, path)
		defer tape.destroy_records(&r)
		out: [4]tape.Record
		n := json.records_validate(&r, out[:])
		f, faulted := r.err.(tape.Fault)
		testing.expectf(t, faulted && f.kind == .Bad_Char && f.at == 8 && !p.more && n == 0, "%v: %d records, %v, more %v keep %v", framing, n, r.err, p.more, p.keep)
	}
}

// A value off the path that the windows cut is passed a child at a time, nested values too, so each window's caller
// keeps only the child its end cuts.
@(private = "file")
pump_pieces_validate :: proc(t: ^testing.T, src: []u8, p: ^tape.Pieces, r: ^json.Records, window: u64, out: []tape.Record) -> (records: int, kept: u64) {
	for {
		records += json.records_validate(r, out)
		if !p.more { break }
		kept = max(kept, p.at - p.keep)
		end := min(p.at + window, u64(len(src)))
		p.from, p.last = p.keep, end == u64(len(src))
		testing.expect_value(t, tape.records_window(r, src[p.keep:end]), nil)
	}
	return
}

@(test)
records_in_pieces_keep_only_the_child_a_window_cuts :: proc(t: ^testing.T) {
	testkit.deadline(t)
	WINDOW :: 24
	text := strings.concatenate({`{"s":[`, strings.repeat(`[1,{"b":[2,3]}],`, 300, context.temp_allocator), `0],"a":[1,2,3]}`}, context.temp_allocator)
	src := transmute([]u8)text
	p := tape.Pieces{allocator = context.allocator}
	defer tape.destroy(&p)
	r := json.records_open(src[:WINDOW], .Elements, .Json, {pieces = &p}, {tape.Name("a")})
	defer tape.destroy_records(&r)
	out: [4]tape.Record
	records, kept := pump_pieces_validate(t, src, &p, &r, WINDOW, out[:])
	testing.expectf(t, r.err == nil && r.index == 3 && records == 0 && kept < WINDOW, "%d records, %v, kept %d", r.index, r.err, kept)
}

@(test)
records_seq_rfc7464_semantics :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Empty RS runs are skipped; leading bytes before first RS are `unframed`; top-level numbers without trailing
	// whitespace are `cut_number`; multi-line JSON values inside RS are valid; faults do not stop later records.
	src := "\x1e{\"a\":1}\n\x1e\x1e  \n\x1e{\n\"a\": 2\n}\x1e123\n\x1e456\x1e{\"a\":bad}\x1e{\"a\":3}\n"
	path := []tape.Step{tape.Name("a")}
	demand, _ := tape.demand_of({path})
	defer tape.destroy_demand(&demand)

	json_out: [6]tape.Record
	for spec in json.Spec {
		r := json.records_open(transmute([]u8)src, .Seq, spec)
		defer tape.destroy_records(&r)
		out: [16]tape.Record
		n := json.records_next(&r, out[:])
		if spec == .Json { copy(json_out[:], out[:6]) }
		testing.expectf(t, n == 6 && r.err == nil && r.index == 6, "%v seq count=%d err=%v idx=%d", spec, n, r.err, r.index)
		testing.expectf(t, out[0].err == nil, "%v rec0: %v", spec, out[0])
		testing.expectf(t, out[1].err == nil, "%v rec1: %v", spec, out[1])
		testing.expectf(t, out[2].err == nil, "%v rec2 (123\\n): %v", spec, out[2])
		// rec3 is `456` with no whitespace before 0x1E -> cut_number
		f3, ok3 := out[3].err.(tape.Fault)
		testing.expectf(t, ok3 && f3.kind == .Bad_Number && tape.fault_rule(f3).code == "cut_number", "%v rec3: %v", spec, out[3].err)
		// rec4 is `{"a":bad}` -> fault
		testing.expectf(t, out[4].err != nil, "%v rec4: %v", spec, out[4])
		// rec5 is `{"a":3}\n` -> valid after fault
		testing.expectf(t, out[5].err == nil, "%v rec5: %v", spec, out[5])

		// Validate returns only the 2 bad records (rec3 and rec4).
		rv := json.records_open(transmute([]u8)src, .Seq, spec)
		defer tape.destroy_records(&rv)
		bad: [8]tape.Record
		nv := json.records_validate(&rv, bad[:])
		testing.expectf(t, nv == 2 && rv.index == 6 && rv.err == nil, "%v seq validate: nv=%d idx=%d err=%v", spec, nv, rv.index, rv.err)
		testing.expectf(t, bad[0] == out[3] && bad[1] == out[4], "%v seq validate mismatch: %v vs %v", spec, bad[:nv], out[3:5])

		// Scan agrees with next.
		rs := json.records_open(transmute([]u8)src, .Seq, spec)
		defer tape.destroy_records(&rs)
		sout: [16]tape.Record
		docs: [16]tape.Document
		ns := json.records_scan(&rs, &demand, sout[:], docs[:])
		defer for &d in docs[:ns] { tape.destroy(&d) }
		testing.expectf(t, ns == 6 && rs.err == nil, "%v seq scan: ns=%d err=%v", spec, ns, rs.err)
		for i in 0 ..< ns {
			testing.expectf(t, sout[i] == out[i], "%v seq scan rec %d: %v vs %v", spec, i, sout[i], out[i])
		}
		_, p0, _ := tape.answer({doc = &docs[0]}, 0, 0)
		_, p1, _ := tape.answer({doc = &docs[1]}, 0, 0)
		_, p4, _ := tape.answer({doc = &docs[4]}, 0, 0)
		_, p5, _ := tape.answer({doc = &docs[5]}, 0, 0)
		testing.expectf(t, p0 == .Found && p1 == .Found && p4 == .Missing && p5 == .Found, "%v seq scan answers: %v %v %v %v", spec, p0, p1, p4, p5)
	}

	// Unframed bytes before first 0x1E -> `unframed`, then framed record succeeds.
	unframed := " {\"x\":1}\x1e{\"x\":2}\n"
	ru := json.records_open(transmute([]u8)unframed, .Seq, .Json)
	defer tape.destroy_records(&ru)
	uout: [4]tape.Record
	nu := json.records_next(&ru, uout[:])
	testing.expectf(t, nu == 2 && ru.err == nil, "unframed: nu=%d err=%v", nu, ru.err)
	fu, oku := uout[0].err.(tape.Fault)
	testing.expectf(t, oku && fu.kind == .Bad_Char && tape.fault_rule(fu).code == "unframed" && fu.at == 1, "unframed err: %v", uout[0].err)
	testing.expectf(t, uout[1].err == nil, "after unframed: %v", uout[1])

	// Pieces agreement across chunk sizes for `.Seq`.
	for step in ([]int{1, 3, 7, 19}) {
		p: tape.Pieces
		defer tape.destroy(&p)
		bs := transmute([]u8)src
		p.last = step >= len(bs)
		rp := json.records_open(bs[:min(step, len(bs))], .Seq, .Json, {pieces = &p})
		defer tape.destroy_records(&rp)
		got := make([dynamic]tape.Record, context.temp_allocator)
		for {
			buf: [4]tape.Record
			k := json.records_next(&rp, buf[:])
			for i in 0 ..< k {
				append(&got, buf[i])
			}
			if !p.more {
				break
			}
			p.from = p.keep
			next_to := min(int(p.at) + step, len(bs))
			p.last = next_to == len(bs)
			werr := tape.records_window(&rp, bs[p.from:next_to])
			testing.expectf(t, werr == nil, "seq pieces step=%d window err=%v", step, werr)
		}
		testing.expectf(t, len(got) == 6 && rp.err == nil, "seq pieces step=%d len=%d err=%v", step, len(got), rp.err)
		for rec, i in got { testing.expectf(t, rec == json_out[i], "seq pieces step=%d rec %d: %v vs %v", step, i, rec, json_out[i]) }
	}
}

@(test)
records_seq_prefix_recovery :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// A complete leading value in an RS span is its own record even when abandoned text or a further
	// RS-less value follows in the same span; the remainder is the next record (bad, or the next
	// value), and later RS spans still follow.
	src := "\x1e{\"a\":1}\nnot a record\n\x1e{\"b\":2}{\"c\":3}\n\x1e{\"d\":4} {\"e\":"
	r := json.records_open(transmute([]u8)src, .Seq, .Json)
	defer tape.destroy_records(&r)
	out: [16]tape.Record
	n := json.records_next(&r, out[:])
	testing.expectf(t, n == 6 && r.err == nil && r.index == 6, "seq prefix: n=%d err=%v idx=%d", n, r.err, r.index)
	testing.expectf(t, out[0].err == nil && string(src[out[0].lo:out[0].hi]) == `{"a":1}`, "seq prefix rec0: %v %q", out[0], src[out[0].lo:out[0].hi])
	testing.expectf(t, out[1].err != nil && string(src[out[1].lo:out[1].hi]) == "not a record\n", "seq prefix rec1 (bad tail): %v %q", out[1], src[out[1].lo:out[1].hi])
	testing.expectf(t, out[2].err == nil && string(src[out[2].lo:out[2].hi]) == `{"b":2}`, "seq prefix rec2: %v", out[2])
	testing.expectf(t, out[3].err == nil && string(src[out[3].lo:out[3].hi]) == "{\"c\":3}\n", "seq prefix rec3: %v %q", out[3], src[out[3].lo:out[3].hi])
	testing.expectf(t, out[4].err == nil && string(src[out[4].lo:out[4].hi]) == `{"d":4}`, "seq prefix rec4: %v", out[4])
	testing.expectf(t, out[5].err != nil && string(src[out[5].lo:out[5].hi]) == `{"e":`, "seq prefix rec5 (truncated): %v %q", out[5], src[out[5].lo:out[5].hi])

	// Validate keeps only the bad tail and the truncated final record.
	rv := json.records_open(transmute([]u8)src, .Seq, .Json)
	defer tape.destroy_records(&rv)
	bad: [8]tape.Record
	nv := json.records_validate(&rv, bad[:])
	testing.expectf(t, nv == 2 && rv.index == 6 && rv.err == nil, "seq prefix validate: nv=%d idx=%d err=%v", nv, rv.index, rv.err)
	testing.expectf(t, bad[0] == out[1], "seq prefix validate bad0 mismatch")

	// Maximal-munch scalars stay one bad record; whitespace-separated numbers split.
	rt := json.records_open(transmute([]u8)string("\x1etruefalse\n"), .Seq, .Json)
	defer tape.destroy_records(&rt)
	tout: [4]tape.Record
	nt := json.records_next(&rt, tout[:])
	testing.expectf(t, nt == 1 && tout[0].err != nil, "seq truefalse: nt=%d %v", nt, tout[0])

	srcn := "\x1e1 2\n"
	rn := json.records_open(transmute([]u8)srcn, .Seq, .Json)
	defer tape.destroy_records(&rn)
	nout: [4]tape.Record
	nn := json.records_next(&rn, nout[:])
	testing.expectf(t, nn == 2 && nout[0].err == nil && nout[1].err == nil, "seq numbers: nn=%d %v %v", nn, nout[0], nout[1])
	testing.expectf(t, string(srcn[nout[0].lo:nout[0].hi]) == "1" && string(srcn[nout[1].lo:nout[1].hi]) == "2\n", "seq numbers slices: %q %q", srcn[nout[0].lo:nout[0].hi], srcn[nout[1].lo:nout[1].hi])

	// B2: `.Seq` prefix recovery works under streaming `opts.pieces != nil` matching whole-text.
	bs := transmute([]u8)src
	ps := tape.Pieces{allocator = context.allocator, last = 5 >= len(bs)}
	defer tape.destroy(&ps)
	rps := json.records_open(bs[:5], .Seq, .Json, {pieces = &ps})
	defer tape.destroy_records(&rps)
	pgot := make([dynamic]tape.Record, context.temp_allocator)
	for {
		buf: [4]tape.Record
		for rec in buf[:json.records_next(&rps, buf[:])] { append(&pgot, rec) }
		if !ps.more { break }
		ps.from, ps.last = ps.keep, int(ps.at) + 5 >= len(bs)
		testing.expect_value(t, tape.records_window(&rps, bs[ps.from:min(int(ps.at) + 5, len(bs))]), nil)
	}
	testing.expectf(t, len(pgot) == n && rps.err == nil, "B2 seq pieces: %d vs %d err=%v", len(pgot), n, rps.err)
	// B4: `.Seq` + `stop_early` + `budget.steps` keeps trailing garbage as a bad record.
	b4src := "\x1e{\"a\":1,\"b\":{\"c\":{\"d\":4}}} trailing"
	b4dem, _ := tape.demand_of({{tape.Name("a")}})
	defer tape.destroy_demand(&b4dem)
	rb4 := json.records_open(transmute([]u8)b4src, .Seq, .Json, {dups = .First, budget = {steps = 2}})
	defer tape.destroy_records(&rb4)
	b4out: [4]tape.Record; b4docs: [4]tape.Document
	nb4 := json.records_scan(&rb4, &b4dem, b4out[:], b4docs[:], {stop_early = true})
	defer for &d in b4docs[:nb4] { tape.destroy(&d) }
	testing.expectf(t, nb4 == 2 && b4out[1].err != nil, "B4: nb4=%d out=%v", nb4, b4out[:nb4])
}

@(test)
records_concatenated_and_skip_quarantine :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Concatenated values: self-delimiting + whitespace separated + comments in JSONC.
	src := `{"a":1}{"a":2} [3] "hi" 42 true false null`
	r := json.records_open(transmute([]u8)src, .Concatenated, .Json)
	defer tape.destroy_records(&r)
	out: [16]tape.Record
	n := json.records_next(&r, out[:])
	testing.expectf(t, n == 8 && r.err == nil, "concat n=%d err=%v", n, r.err)
	testing.expectf(t, string(src[out[0].lo:out[0].hi]) == `{"a":1}`, "c0")
	testing.expectf(t, string(src[out[1].lo:out[1].hi]) == `{"a":2}`, "c1")
	testing.expectf(t, string(src[out[4].lo:out[4].hi]) == `42`, "c4")
	testing.expectf(t, string(src[out[7].lo:out[7].hi]) == `null`, "c7")

	// `runs_on`: `1x` and `1,2` fault at the offending byte rather than yielding `1`.
	for bad_src in ([]string{"1x", "1,2", "truefalse", "1/2"}) {
		rb := json.records_open(transmute([]u8)bad_src, .Concatenated, .Json)
		defer tape.destroy_records(&rb)
		bout: [4]tape.Record
		nb := json.records_next(&rb, bout[:])
		f, is_f := rb.err.(tape.Fault)
		testing.expectf(t, nb == 0 && is_f && tape.fault_rule(f).code == "trailing", "%q: nb=%d err=%v", bad_src, nb, rb.err)
	}

	// `records_skip` on `.Concatenated` resumes at next line (and on fault's own line when fault starts a fresh line).
	dirty := "{\"a\":1}\n{bad}\n{\"a\":2}\n123\n{\"a\":3}\n"
	rs := json.records_open(transmute([]u8)dirty, .Concatenated, .Json)
	defer tape.destroy_records(&rs)
	rs.skip_bad = true
	vbad: [8]tape.Record
	nv := json.records_validate(&rs, vbad[:])
	testing.expectf(t, nv == 1 && rs.err == nil && rs.index == 5, "concat skip_bad validate: nv=%d idx=%d err=%v", nv, rs.index, rs.err)
	testing.expectf(t, string(dirty[vbad[0].lo:vbad[0].hi]) == "{bad}", "skipped text=%q", dirty[vbad[0].lo:vbad[0].hi])

	// Quarantine sink on `.Lines`, `.Seq`, and `.Concatenated` yields ONLY valid records in `out`.
	for tc in ([]struct{ text: string, framing: tape.Framing }{
		{"{\"a\":1}\n{bad}\n{\"a\":2}\n", .Lines},
		{"\x1e{\"a\":1}\n\x1e{bad}\n\x1e{\"a\":2}\n", .Seq},
		{"{\"a\":1}\n{bad}\n{\"a\":2}\n", .Concatenated},
	}) {
		q := make([dynamic]tape.Bad_Record)
		defer delete(q)
		rq := json.records_open(transmute([]u8)tc.text, tc.framing, .Json)
		defer tape.destroy_records(&rq)
		rq.quarantine = &q
		qout: [8]tape.Record
		nq := json.records_next(&rq, qout[:])
		testing.expectf(t, nq == 2 && len(q) == 1 && rq.err == nil, "%v quarantine: nq=%d bad=%d err=%v", tc.framing, nq, len(q), rq.err)
		testing.expectf(t, qout[0].err == nil && qout[1].err == nil, "%v valid outputs", tc.framing)
		testing.expectf(t, strings.trim_space(string(q[0].text)) == "{bad}" && q[0].err != nil, "%v bad entry: %q %v", tc.framing, q[0].text, q[0].err)
	}

	// `records_skip` returns false on `.Elements` (non-resumable framing).
	re := json.records_open(transmute([]u8)string("[1, bad, 2]"), .Elements, .Json)
	defer tape.destroy_records(&re)
	eout: [4]tape.Record
	_ = json.records_validate(&re, eout[:])
	_, skipped := tape.records_skip(&re)
	testing.expectf(t, !skipped && re.err != nil, "elements must not skip")

	// Comment- and whitespace-only inputs in JSONC/JSON5 yield 0 records and nil error.
	ws_cases := [?]struct { spec: json.Spec, src: string } {
		{.Jsonc, "// only"},
		{.Json5, "/**/"},
		{.Jsonc, "\n// a\n/* b */ // c\n"},
		{.Jsonc, "/* only */"},
		{.Json5, "\x0b\u00a0\u2028\ufeff"},
		{.Json5, "  \n"},
	}
	for c in ws_cases {
		rw := json.records_open(transmute([]u8)c.src, .Concatenated, c.spec)
		defer tape.destroy_records(&rw)
		wout: [4]tape.Record
		nw := json.records_validate(&rw, wout[:])
		testing.expectf(t, nw == 0 && rw.err == nil, "spec=%v src=%q: n=%d err=%v", c.spec, c.src, nw, rw.err)
	}
	// B3: `concat_runs_on` rejects `'`, lone `/`, and `0x1e` where not allowed, and splits valid delimiters.
	for tc in ([]struct{ s: string, spec: json.Spec, want_bad: bool }{
		{"1'x'", .Json, true}, {"1'x'", .Jsonc, true}, {"1/2", .Jsonc, true}, {"1/2", .Json5, true},
		{"1\x1e2", .Json, true}, {"1//c\n", .Jsonc, false}, {"1'x'", .Json5, false},
	}) {
		rc := json.records_open(transmute([]u8)tc.s, .Concatenated, tc.spec)
		defer tape.destroy_records(&rc)
		cout: [4]tape.Record
		nc := json.records_next(&rc, cout[:])
		if tc.want_bad { f, ok := rc.err.(tape.Fault); testing.expectf(t, nc == 0 && ok && tape.fault_rule(f).code == "trailing", "B3 %q %v: nc=%d err=%v", tc.s, tc.spec, nc, rc.err) } else { testing.expectf(t, nc >= 1 && rc.err == nil, "B3 %q %v: nc=%d err=%v", tc.s, tc.spec, nc, rc.err) }
	}
	// B1: `records_skip` across a streaming window with `p.from > 0`.
	b1src := transmute([]u8)string("{\"a\":1}\n{bad}\n{\"a\":2}\n")
	bp := tape.Pieces{allocator = context.allocator}
	defer tape.destroy(&bp)
	rb1 := json.records_open(b1src[:10], .Concatenated, .Json, {pieces = &bp})
	defer tape.destroy_records(&rb1)
	rb1.skip_bad = true
	b1out: [8]tape.Record
	b1v, _ := pump_pieces_validate(t, b1src, &bp, &rb1, 10, b1out[:])
	testing.expectf(t, b1v == 1 && rb1.err == nil && rb1.index == 3, "B1: b1v=%d idx=%d err=%v", b1v, rb1.index, rb1.err)
}

@(test)
records_max_bytes_limit :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Whole-text max_bytes: first record fits (8 bytes), second exceeds (20 bytes) -> Too_Wide (`records.too_long`).
	src := "{\"a\":1}\n{\"a\":\"0123456789abcdef\"}\n{\"a\":2}\n"
	r := json.records_open(transmute([]u8)src, .Lines, .Json)
	defer tape.destroy_records(&r)
	r.max_bytes = 12
	out: [8]tape.Record
	n := json.records_next(&r, out[:])
	f, is_f := r.err.(tape.Fault)
	testing.expectf(t, n == 1 && is_f && f.kind == .Too_Wide && tape.fault_rule(f).code == "too_long", "max_bytes whole: n=%d err=%v", n, r.err)

	// Streaming pieces max_bytes: unbounded record without newline triggers Too_Wide once unread window > max_bytes.
	stream := fmt.tprintf("{{\"a\":1}}\n%s", strings.repeat("x", 64, context.temp_allocator))
	bs := transmute([]u8)stream
	p: tape.Pieces
	defer tape.destroy(&p)
	rp := json.records_open(bs[:16], .Lines, .Json, {pieces = &p})
	defer tape.destroy_records(&rp)
	rp.max_bytes = 24
	k1 := json.records_next(&rp, out[:])
	testing.expectf(t, k1 == 1 && rp.err == nil && p.more, "stream rec1: k1=%d err=%v more=%v", k1, rp.err, p.more)
	// Feed window holding 40 unread bytes (> 24) still with no newline.
	p.from = p.keep
	p.last = false
	_ = tape.records_window(&rp, bs[p.from:p.from + 40])
	k2 := json.records_next(&rp, out[:])
	f2, is_f2 := rp.err.(tape.Fault)
	testing.expectf(t, k2 == 0 && is_f2 && f2.kind == .Too_Wide && tape.fault_rule(f2).code == "too_long" && !p.more, "stream too_long: k2=%d err=%v more=%v", k2, rp.err, p.more)
}

// Verifies runtime-selected `spec` and 9-step `frame_init` path growth in `records_open`.
@(test)
records_dynamic_spec_and_path_lengths :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	line_src := "{\"k\":\"v1\"}\n{\"k\":\"v2\"}\n"
	long_path := [9]tape.Step{
		tape.Name("a"), tape.Name("b"), tape.Name("c"), tape.Name("d"),
		tape.Name("e"), tape.Name("f"), tape.Name("g"), tape.Name("h"), tape.Name("k"),
	}
	nested_long_elem := `{"a":{"b":{"c":{"d":{"e":{"f":{"g":{"h":{"k":[10,20]}}}}}}}}}`
	dem, derr := tape.demand_of({{}})
	defer tape.destroy_demand(&dem)
	testing.expect_value(t, derr, nil)
	for spec in ([]json.Spec{.Json, .Jsonc, .Json5}) {
		opts := json.Options{budget = {depth = 32}}
		rv := json.records_open(transmute([]u8)line_src, .Lines, spec, opts)
		defer tape.destroy_records(&rv)
		out: [4]tape.Record
		testing.expectf(t, json.records_validate(&rv, out[:]) == 0 && rv.index == 2 && rv.err == nil, "spec=%v validate", spec)
		rl := json.records_open(transmute([]u8)nested_long_elem, .Elements, spec, opts, long_path[:])
		defer tape.destroy_records(&rl)
		sout: [4]tape.Record
		sdocs: [4]tape.Document
		ns := json.records_scan(&rl, &dem, sout[:], sdocs[:])
		defer for &d in sdocs[:ns] { tape.destroy(&d) }
		testing.expectf(t, ns == 2 && rl.err == nil, "long path elements scan spec=%v: ns=%d err=%v", spec, ns, rl.err)
	}
}

// Verifies per-worker `Records`/`Record_Block`/`lent` reuse, `gaps.misses` seeding across multi-chunk NDJSON and
// RFC 7464 `.Seq` streams, whole-root slab sizing, and first-chunk fatal error ordering against serial runs.
@(test)
parallel_records_worker_reuse_and_gaps :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	pool: host.Pool
	testing.expect_value(t, host.pool_init(&pool, 4), nil)
	defer host.pool_destroy(&pool)

	// Build >= 256 KiB of heterogeneous JSON lines (forces multiple chunks per worker, gap misses/retirements,
	// periodic bad records, and multi-batch whole-root + projected scans).
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 2400 {
		if i % 600 == 250 {
			fmt.sbprintf(&b, "{{\"id\":%d,\"broken\":!}}\n", i)
		} else {
			fmt.sbprintf(&b, "{{\"id\":%d,\"k_%d\":\"val-%04d\",\"arr\":[1,2,3,4,5,6],\"nest\":{{\"a_%d\":%d,\"b_%d\":\"padding-payload-for-chunk-span\"}}}}\n",
				i, i % 97, i, i % 53, i, i % 37)
		}
	}
	src := transmute([]u8)strings.to_string(b)

	// 1. Validate parity (also exercises `.Lines` attached fast loop in both serial and parallel).
	testkit.records_parallel_validate_agree(t, json.reads(.Json), json.as(.Json), src, .Lines, &pool.runner, batch_size = 16, label = "lines")

	// 2. Whole-root and projected `records_scan` parity across multiple 256-record batches (per-worker Record_Block + lent reuse).
	dem_whole, derr_w := tape.demand_of({{}})
	testing.expect_value(t, derr_w, nil)
	defer tape.destroy_demand(&dem_whole)
	p_id := [1]tape.Step{tape.Name("id")}
	p_arr := [1]tape.Step{tape.Name("arr")}
	dem_proj, derr_p := tape.demand_of({p_id[:], p_arr[:]})
	testing.expect_value(t, derr_p, nil)
	defer tape.destroy_demand(&dem_proj)

	for dem in ([]^tape.Demand{&dem_whole, &dem_proj}) {
		testkit.records_parallel_scan_agree(t, json.reads(.Json), json.as(.Json), src, .Lines, dem, &pool.runner, 256, "lines")
	}

	// 3. `records_next` parity across multiple batches (per-worker `Records` reuse).
	testkit.records_parallel_next_agree(t, json.reads(.Json), json.as(.Json), src, .Lines, &pool.runner, 256, "lines")

	// 4. First-chunk fatal error (`max_bytes`) wins even when multiple later chunks also exceed `max_bytes`.
	testkit.records_parallel_validate_agree(t, json.reads(.Json), json.as(.Json), src, .Lines, &pool.runner, max_bytes = 120, batch_size = 16, label = "max_bytes")
}

// Whole-root `.Lines` `records_scan` fast path: chunk refill across >64 KiB of nodes, huge single-line fallback,
// faulting lines, `stop_early`, shared `Partial` cloning/destroying, and parallel parity.
@(test)
records_whole_lines_fast_path_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	whole, derr := tape.demand_of({{}})
	testing.expect(t, derr == nil)
	defer tape.destroy_demand(&whole)

	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	// Enough records to overflow the initial 64 KiB `Record_Block` chunk multiple times, plus faults and trailing tokens.
	for i in 0 ..< 800 {
		switch {
		case i == 100:
			// Trailing tokens on the same line (valid with `stop_early`, fault without).
			strings.write_string(&b, `{"id":100} {"extra":1}` + "\n")
		case i == 250:
			// Malformed line.
			strings.write_string(&b, `{"id":250, bad}` + "\n")
		case i == 500:
			// Large single line (> 5000 nodes -> exceeds chunk refill cap, hits non-in-place `Builder` growth).
			strings.write_string(&b, `{"big":[`)
			for j in 0 ..< 5000 {
				if j > 0 {
					strings.write_byte(&b, ',')
				}
				fmt.sbprintf(&b, "%d", j)
			}
			strings.write_string(&b, "]}\n")
		case:
			fmt.sbprintf(&b, `{{"id":%d,"msg":"row-%04d","tags":["a","b","c"],"ok":true}}` + "\n", i, i)
		}
	}
	src := transmute([]u8)strings.to_string(b)

	// 1. Serial whole-root scan vs `stop_early = true` (which must skip the whole-root Builder path and ignore trailing tokens).
	for stop in ([]bool{false, true}) {
		r := json.records_open(src, .Lines, .Json)
		defer tape.destroy_records(&r)
		out := make([]tape.Record, 1024, context.temp_allocator)
		docs := make([]tape.Document, 1024, context.temp_allocator)
		n := json.records_scan(&r, &whole, out, docs, {stop_early = stop})
		testing.expectf(t, n == 800 && r.err == nil && r.index == 800, "stop=%v n=%d err=%v idx=%d", stop, n, r.err, r.index)

		// Line 100 has trailing tokens: faults when `!stop`, succeeds with `.Stopped` when `stop`.
		if stop {
			testing.expectf(t, out[100].err == nil && .Stopped in docs[100].flags, "stop=true line 100: err=%v flags=%v", out[100].err, docs[100].flags)
		} else {
			testing.expectf(t, out[100].err != nil && docs[100].partial == nil, "stop=false line 100: err=%v", out[100].err)
		}
		// Line 250 is malformed in both modes; line 251 immediately after must remain fully readable (`src`/`format` intact).
		testing.expectf(t, out[250].err != nil && docs[250].partial == nil, "stop=%v line 250: err=%v", stop, out[250].err)
		testing.expectf(t, out[251].err == nil && docs[251].format != nil && len(docs[251].src) == len(src), "stop=%v line 251 header", stop)
		if m251, p251 := tape.member(tape.Reader{doc = &docs[251]}, 0, "msg"); p251 == .Found {
			tbuf: [32]u8
			txt, tok := tape.node_text(&docs[251], m251, tbuf[:])
			testing.expectf(t, tok && txt == "row-0251", "stop=%v line 251 msg=%q", stop, txt)
		} else {
			testing.expectf(t, false, "stop=%v line 251 missing msg: %v", stop, p251)
		}
		// Line 500 large array has 5003 nodes (root obj + key + arr + 5000 ints).
		testing.expectf(t, out[500].err == nil && len(docs[500].nodes) == 5003, "stop=%v line 500: err=%v nodes=%d", stop, out[500].err, len(docs[500].nodes))
		// Verify `tape.answer`, `clone_document`, and `destroy` work cleanly on shared `Partial` documents.
		root_node, pres, _ := tape.answer(tape.Reader{doc = &docs[0]}, 0, 0)
		testing.expectf(t, pres == .Found && root_node == 0, "stop=%v doc[0] answer: %v %v", stop, root_node, pres)
		cloned, cerr := tape.clone_document(&docs[500])
		testing.expect(t, cerr == nil && len(cloned.nodes) == 5003)
		croot, cpres, _ := tape.answer(tape.Reader{doc = &cloned}, 0, 0)
		testing.expect(t, cpres == .Found && croot == 0)
		tape.destroy(&cloned)
		for i in 0 ..< n {
			tape.destroy(&docs[i])
		}
	}

	// 2. Parallel whole-root `.Lines` parity with serial.
	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)
	testkit.records_parallel_scan_agree(t, json.reads(.Json), json.as(.Json), src, .Lines, &whole, &pool.runner, 256, "whole")
}

@(test)
records_seq_walk_stopped_and_parallel_prefix_recovery :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	path := [?]tape.Step{tape.Name("a")}
	demand, derr := tape.demand_of({path[:]})
	testing.expect_value(t, derr, nil)
	defer tape.destroy_demand(&demand)

	// 1. `WALK_STOPPED` (`stop_early = true`) on `.Seq` must still recover trailing values and bad tails in the same RS span.
	{
		src := transmute([]u8)string("\x1e{\"a\":1,\"b\":2}{\"a\":3,\"b\":4}\x1e{\"a\":5,\"b\":6}\n")
		for stop in ([?]bool{false, true}) {
			rs := json.records_open(src, .Seq, .Json)
			defer tape.destroy_records(&rs)
			sout: [8]tape.Record
			docs: [8]tape.Document
			sn := json.records_scan(&rs, &demand, sout[:], docs[:], {stop_early = stop})
			defer for i in 0 ..< sn { tape.destroy(&docs[i]) }
			testing.expectf(t, sn == 3 && rs.err == nil, "stop=%v scan sn=%d err=%v", stop, sn, rs.err)
			if sn == 3 {
				for want_val, idx in ([3]string{"1", "3", "5"}) {
					ai, ap, _ := tape.answer({doc = &docs[idx]}, 0, 0)
					tok := docs[idx].nodes[ai]
					testing.expectf(t, ap == .Found && string(tape.span_bytes(&docs[idx], tok.lo, tok.n)) == want_val, "stop=%v rec %d", stop, idx)
				}
			}
		}

		bad_tail := transmute([]u8)string("\x1e{\"a\":1,\"b\":2} garbage\x1e{\"a\":3}\n")
		r := json.records_open(bad_tail, .Seq, .Json)
		defer tape.destroy_records(&r)
		out: [8]tape.Record
		docs: [8]tape.Document
		n := json.records_scan(&r, &demand, out[:], docs[:], {stop_early = true})
		defer for i in 0 ..< n { tape.destroy(&docs[i]) }
		testing.expectf(t, n == 3 && r.err == nil, "bad tail stop_early: n=%d err=%v", n, r.err)
		if n == 3 {
			a0, p0, _ := tape.answer({doc = &docs[0]}, 0, 0)
			a2, p2, _ := tape.answer({doc = &docs[2]}, 0, 0)
			t0, t2 := docs[0].nodes[a0], docs[2].nodes[a2]
			testing.expect(t, out[0].err == nil && p0 == .Found && string(tape.span_bytes(&docs[0], t0.lo, t0.n)) == "1")
			testing.expect(t, out[1].err != nil)
			testing.expect(t, out[2].err == nil && p2 == .Found && string(tape.span_bytes(&docs[2], t2.lo, t2.n)) == "3")
		}
	}

	// 2. Parallel `.Seq` parity when prefix recovery fills a chunk's limit right on an RS byte with unread spans remaining before `chunk.hi`.
	{
		b := strings.builder_make(context.temp_allocator)
		pad := strings.repeat("x", 180, context.temp_allocator)
		// >300 KiB so parallel chunking runs; span 0 and periodic spans hold two objects in one RS span.
		total_want := 0
		for i in 0 ..< 1600 {
			if i % 200 == 0 {
				fmt.sbprintf(&b, "\x1e{{\"a\":%d,\"pad\":\"%s\"}}{{\"a\":%d,\"pad\":\"%s\"}}\n", total_want, pad, total_want + 1, pad)
				total_want += 2
			} else {
				fmt.sbprintf(&b, "\x1e{{\"a\":%d,\"pad\":\"%s\"}}\n", total_want, pad)
				total_want += 1
			}
		}
		src := transmute([]u8)strings.to_string(b)

		pool: host.Pool
		testing.expect_value(t, host.pool_init(&pool, 4), nil)
		defer host.pool_destroy(&pool)

		got_next := testkit.records_parallel_next_agree(t, json.reads(.Json), json.as(.Json), src, .Seq, &pool.runner, total_want + 16, "seq")
		testing.expect_value(t, got_next, total_want)
		for stop in ([?]bool{false, true}) {
			got_scan := testkit.records_parallel_scan_agree(t, json.reads(.Json), json.as(.Json), src, .Seq, &demand, &pool.runner, total_want + 16, "seq", read = {stop_early = stop})
			testing.expect_value(t, got_scan, total_want)
		}
	}
}
