package dsv_tests

import "base:runtime"
import "core:fmt"
import "core:math/rand"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:testing"
import "stury:formats/dsv"
import "stury:lib/core/tape"
import "stury:testkit"

// The records of `src` with their errors, as `records_next` gives every record, read in batches of three, once
// a validate is checked to keep of them, in order, those that do not read, to count them all and to end alike.
@(private = "file")
records_every :: proc(t: ^testing.T, src: []u8, spec := dsv.Spec.Csv, opts := dsv.Options{}, loc := #caller_location) -> (recs: []tape.Record, end: tape.Error) {
	got := make([dynamic]tape.Record, context.temp_allocator)
	out: [3]tape.Record
	r := dsv.records_open(src, .Lines, spec, opts)
	defer tape.destroy_records(&r)
	for {
		n := dsv.records_next(&r, out[:])
		append(&got, ..out[:n])
		if n < len(out) {
			break
		}
	}
	v := dsv.records_open(src, .Lines, spec, opts)
	defer tape.destroy_records(&v)
	k := 0
	for {
		n := dsv.records_validate(&v, out[:])
		for rec in out[:n] {
			for k < len(got) && got[k].err == nil {
				k += 1
			}
			testing.expectf(t, k < len(got) && got[k] == rec, "%q: validate keeps %v, next %v", src, rec, got[k] if k < len(got) else tape.Record{}, loc = loc)
			k += 1
		}
		if n < len(out) {
			break
		}
	}
	for k < len(got) && got[k].err == nil {
		k += 1
	}
	testing.expectf(t, k == len(got) && v.err == r.err && v.index == r.index, "%q: validate ends after %d records with %v, next after %d with %v", src, v.index, v.err, r.index, r.err, loc = loc)
	return got[:], r.err
}

// The records of a text are its rows past the header, each read alone with the header's keys. A row that faults ends
// at its line end, and the records go on at the next.
@(test)
records_read_each_row :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	src := transmute([]u8)string("a,b\n1,2\n3\n\"x\ny\",4\r\n\n5,6")
	out: [8]tape.Record
	every, end := records_every(t, src)
	n := copy(out[:], every)
	testing.expect_value(t, n, 4)
	testing.expect_value(t, end, nil)
	spans := []string{"1,2", "3", "\"x\ny\",4", "5,6"}
	for i in 0 ..< min(n, 4) {
		testing.expectf(t, string(src[out[i].lo:out[i].hi]) == spans[i], "record %d: %q", i, src[out[i].lo:out[i].hi])
		testing.expectf(t, (out[i].err == nil) == (i != 1), "record %d: %v", i, out[i].err)
	}
	r := dsv.records_open(src)
	defer tape.destroy_records(&r)
	dem_b, _ := tape.demand_of([][]tape.Step{{tape.Name("b")}}, allocator = context.temp_allocator)
	docs: [8]tape.Document
	n = dsv.records_scan(&r, &dem_b, out[:], docs[:])
	testing.expect_value(t, n, 4)
	a0, p0, _ := tape.answer({&docs[0], nil}, 0, 0)
	t0 := docs[0].nodes[a0]
	testing.expect(t, p0 == .Found && string(tape.span_bytes(&docs[0], t0.lo, t0.n)) == "2")
	a2, p2, _ := tape.answer({&docs[2], nil}, 0, 0)
	t2 := docs[2].nodes[a2]
	testing.expect(t, p2 == .Found && string(tape.span_bytes(&docs[2], t2.lo, t2.n)) == "4")
	for &d in docs[:n] {
		tape.destroy(&d)
	}
	tape.destroy_records(&r)
	r = dsv.records_open(src)
	demand, _ := tape.demand_of([][]tape.Step{{}}, allocator = context.temp_allocator)
	n = dsv.records_scan(&r, &demand, out[:], docs[:])
	testing.expect_value(t, n, 4)
	testing.expectf(t, render(&docs[3]) == `{"a":"5","b":"6"}`, "%s", render(&docs[3]))
	for &d in docs[:n] {
		tape.destroy(&d)
	}
}

// A step budget no record reaches changes no record's verdict, whichever way the text is generated.
@(test)
records_validate_agrees_with_a_counting_walk :: proc(t: ^testing.T) {
	testkit.deadline(t)
	state: rand.Default_Random_State
	context.random_generator = testkit.seeded(t, &state, 0x51ed)
	defer free_all(context.temp_allocator)
	for _ in 0 ..< 300 {
		src, spec, opts := random_text()
		counted := opts
		counted.budget.steps = 1 << 40
		plain := dsv.records_open(src, .Lines, spec, opts)
		defer tape.destroy_records(&plain)
		steps := dsv.records_open(src, .Lines, spec, counted)
		defer tape.destroy_records(&steps)
		a, b: [16]tape.Record
		n := dsv.records_validate(&plain, a[:])
		m := dsv.records_validate(&steps, b[:])
		if !testing.expectf(t, n == m && plain.err == steps.err, "%q: %d records %v, counted %d %v", src, n, plain.err, m, steps.err) {
			continue
		}
		for i in 0 ..< n {
			testing.expectf(t, a[i] == b[i], "%q: record %d is %v, counted %v", src, i, a[i], b[i])
		}
	}
}


// A user of the records reads a record's cell by its column's name and every cell by place with `records_scan`,
// whose k-th answer is the k-th cell. A quoted cell reads decoded.

@(private = "file")
ROWS :: "name,qty,note\nbolt,12,\"a,\"\"b\"\"\"\n\"nut\",3,\nwasher,7,x\n"

@(test)
records_user_reads_cells_by_name_and_place :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string(ROWS)
	out: [8]tape.Record
	docs: [8]tape.Document
	buf: [16]u8

	// 1. Read cell by column name (present and missing, including BOM/CRLF/blank line/quoted header) and headerless cell by index.
	for c in ([?]struct { data: string, opts: dsv.Options, step: tape.Step, want: []string, missing: bool }{
		{ROWS, {}, tape.Name("note"), {`a,"b"`, "", "x"}, false},
		{ROWS, {}, tape.Name("price"), nil, true},
		{"\xef\xbb\xbfid,\"pri\"\"ce\",note\r\n1,\"2,5\",\"a\"\"b\"\n\n2,7,\"x\ny\"\n", {}, tape.Name("pri\"ce"), {"2,5", "7"}, false},
		{"\xef\xbb\xbfid,\"pri\"\"ce\",note\r\n1,\"2,5\",\"a\"\"b\"\n\n2,7,\"x\ny\"\n", {}, tape.Name("nope"), nil, true},
		{"a,b\nc,d\n", {format = tape.Dsv_Options{no_header = true}}, tape.Index(1), {"b", "d"}, false},
	}) {
		s := transmute([]u8)c.data
		dem, _ := tape.demand_of({{c.step}})
		defer tape.destroy(&dem)
		r := dsv.records_open(s, .Lines, .Csv, c.opts)
		defer tape.destroy_records(&r)
		n := dsv.records_scan(&r, &dem, out[:], docs[:])
		defer for &d in docs[:n] { tape.destroy(&d) }
		if c.missing {
			_, p, _ := tape.answer({&docs[0], nil}, 0, 0)
			testing.expect(t, n > 0 && p == .Missing)
		} else {
			testing.expect_value(t, n, len(c.want))
			for i in 0 ..< min(n, len(c.want)) {
				at, p, _ := tape.answer({&docs[i], nil}, 0, 0)
				text, _ := tape.node_text(&docs[i], at, buf[:])
				testing.expectf(t, p == .Found && text == c.want[i], "record %d: %v %q", i, p, text)
			}
		}
	}

	// 2. Read every cell by place with `records_scan` on `.[]`.
	demand, derr := tape.demand_of({{tape.All{}}})
	defer tape.destroy(&demand)
	testing.expect_value(t, derr, nil)
	r := dsv.records_open(src)
	defer tape.destroy_records(&r)
	n := dsv.records_scan(&r, &demand, out[:], docs[:])
	defer for &d in docs[:n] { tape.destroy(&d) }
	testing.expect_value(t, n, 3)
	want := [3][3]string{{"bolt", "12", `a,"b"`}, {"nut", "3", ""}, {"washer", "7", "x"}}
	for i in 0 ..< n {
		for j in 0 ..< 3 {
			at, p, ok := tape.answer({&docs[i], nil}, 0, j)
			text, _ := tape.node_text(&docs[i], at, buf[:])
			testing.expectf(t, ok && p == .Found && text == want[i][j], "record %d cell %d: %v %q", i, j, p, text)
		}
		_, _, past := tape.answer({&docs[i], nil}, 0, 3)
		testing.expect(t, !past)
	}
}

@(private = "file")
Model_Row :: struct {
	at, hi: u64,
}

// Frames `src` byte by byte, honouring quotes, until the whole text's fault. Gives the rows past the header.
@(private = "file")
model_rows :: proc(src: string, spec: dsv.Spec, opts: dsv.Options) -> (rows: [dynamic]Model_Row, fault: tape.Error) {
	rows = make([dynamic]Model_Row, context.temp_allocator)
	fault = dsv.validate(transmute([]u8)src, spec, opts)
	delim: u8 = '\t' if spec == .Tsv else ','
	d, _ := opts.format.(tape.Dsv_Options)
	header := !d.no_header
	i := 3 if strings.has_prefix(src, "\xef\xbb\xbf") else 0
	for i < len(src) {
		if src[i] == '\n' || strings.has_prefix(src[i:], "\r\n") || d.comment != 0 && src[i] == d.comment {
			for i < len(src) && src[i] != '\n' {
				i += 1
			}
			i += 1
			continue
		}
		j := i
		first, quoted := true, false
		for j < len(src) {
			c := src[j]
			if quoted {
				if c == '"' && j + 1 < len(src) && src[j + 1] == '"' {
					j += 2
					continue
				}
				quoted = c != '"'
			} else if c == '\n' {
				break
			} else if spec == .Csv && c == '"' && first {
				quoted = true
			}
			first = c == delim
			j += 1
		}
		hi := j
		if hi > i && src[hi - 1] == '\r' {
			hi -= 1
		}
		if f, bad := fault.(tape.Fault); bad && u64(hi) >= f.at {
			return
		}
		if header {
			header = false
		} else {
			append(&rows, Model_Row{u64(i), u64(hi)})
		}
		i = j + 1
	}
	return
}

@(private = "file", rodata)
CELLS := []string{"a", "12", "", "\"q,x\"", "\"l\nm\"", "\"d\"\"q\"", "é", "b\\tc", "\"\"", " s ", "-3.5", "true"}

// A seeded table of `rows` rows of three cells with blank lines, comment lines, ragged rows, CR LF line ends and a byte
// order mark among them, in the quoting the spec reads.
@(private = "file")
seeded_rows :: proc(spec: dsv.Spec, rows: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	if rand.int_max(4) == 0 {
		strings.write_string(&b, "\xef\xbb\xbf")
	}
	delim: u8 = '\t' if spec == .Tsv else ','
	for r in 0 ..< rows {
		switch rand.int_max(16) {
		case 0:
			strings.write_string(&b, "\n")
		case 1:
			strings.write_string(&b, "#c\n")
		}
		n := 3 + (rand.int_max(3) - 1 if rand.int_max(12) == 0 else 0)
		for c in 0 ..< max(n, 1) {
			if c > 0 {
				strings.write_byte(&b, delim)
			}
			cell := rand.choice(CELLS)
			if spec != .Csv && strings.contains_any(cell, "\"\n") {
				cell = "w"
			}
			strings.write_string(&b, cell)
		}
		if r < rows - 1 || rand.int_max(2) == 0 {
			strings.write_string(&b, "\r\n" if rand.int_max(4) == 0 else "\n")
		}
	}
	return strings.to_string(b)
}

@(private = "file")
LAYOUTS := []dsv.Options {
	{},
	{format = tape.Dsv_Options{no_header = true}},
	{format = tape.Dsv_Options{comment = '#'}},
	{format = tape.Dsv_Options{no_header = true, comment = '#'}},
	{tolerate = {.Invalid_Utf8, .Ragged, .Bare_Quote}},
}

// The records of a text frame as a plain framer that honours quotes does, up to the byte the whole text's verdict
// refuses. Every byte of seeded texts in turn becomes one that breaks or ends a row.
@(test)
records_frame_the_rows_a_model_frames :: proc(t: ^testing.T) {
	testkit.deadline(t)
	state: rand.Default_Random_State
	context.random_generator = testkit.seeded(t, &state, 0x5c)
	defer free_all(context.temp_allocator)
	breakers := "\",\t\n\r\\x#\xff\xc3"
	for round in 0 ..< testkit.rounds(30) {
		spec := dsv.Spec(round % 3)
		src := seeded_rows(spec, 1 + rand.int_max(6))
		buf := make([]u8, len(src), context.temp_allocator)
		for i in -1 ..< len(src) {
			for c in transmute([]u8)breakers {
				copy(buf, src)
				if i >= 0 {
					buf[i] = c
				}
				for opts in LAYOUTS {
					if !records_match_model(t, string(buf), spec, opts) {
						return
					}
				}
				if i < 0 {
					break
				}
			}
		}
		free_all(context.temp_allocator)
	}
}

@(private = "file")
records_match_model :: proc(t: ^testing.T, src: string, spec: dsv.Spec, opts: dsv.Options) -> bool {
	want, fault := model_rows(src, spec, opts)
	out, end := records_every(t, transmute([]u8)src, spec, opts)
	n := len(out)
	for i in 0 ..< min(n, len(want)) {
		if !testing.expectf(t, out[i].lo == want[i].at && out[i].hi == want[i].hi && out[i].err == nil, "%v %v %q: row %d is %v, want %v", spec, opts, src, i, out[i], want[i]) {
			return false
		}
	}
	if fault == nil {
		return testing.expectf(t, n == len(want) && end == nil, "%v %v %q: %d rows %v, want %d", spec, opts, src, n, end, len(want))
	}
	return testing.expectf(t, n >= len(want), "%v %v %q: %d rows, want the %d before the fault %v", spec, opts, src, n, len(want), fault)
}

// Under `infer` an unquoted number, `true` or `false` of a record's cell is that kind, a quoted one is a string, and an
// empty one is null.
@(test)
record_cells_take_the_inferred_kinds :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string("a,b,c,d,e\n1,\"2\",true,\"false\",\n")
	r := dsv.records_open(src, .Lines, .Csv, {format = tape.Dsv_Options{infer = true}})
	defer tape.destroy_records(&r)
	out: [2]tape.Record
	docs: [2]tape.Document
	demand, _ := tape.demand_of({{tape.All{}}})
	defer tape.destroy(&demand)
	n := dsv.records_scan(&r, &demand, out[:], docs[:])
	defer for &d in docs[:n] {
		tape.destroy(&d)
	}
	testing.expect_value(t, n, 1)
	kinds := [5]tape.Kind{.Number, .String, .True, .String, .Null}
	texts := [5]string{"1", "2", "true", "false", ""}
	for want, i in kinds {
		node, p, _ := tape.answer({&docs[0], nil}, 0, i)
		text, _ := text_of(&docs[0], node)
		testing.expectf(t, p == .Found && docs[0].nodes[node].kind == want && text == texts[i], "cell %d: %v %v %q", i, p, docs[0].nodes[node].kind, text)
	}
}

// Under `.Ragged` a record wider than the header names its cells past the header's last by position, skipping numeric
// header names so an existing column `"3"` is never overwritten by extra trailing cells.
@(test)
records_name_the_cells_past_the_header_by_place :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string("3,b\n1,2\n4,5,6,7\n")
	opts := dsv.Options {
		tolerate = {.Ragged},
	}
	out: [4]tape.Record
	docs: [4]tape.Document
	for c in ([]struct {
			name: string,
			want: [2]string,
		}{{"5", {"", "7"}}, {"4", {"", "6"}}, {"3", {"1", "4"}}, {"b", {"2", "5"}}}) {
		dem, _ := tape.demand_of({{tape.Name(c.name)}})
		defer tape.destroy(&dem)
		r := dsv.records_open(src, .Lines, .Csv, opts)
		defer tape.destroy_records(&r)
		n := dsv.records_scan(&r, &dem, out[:], docs[:])
		defer for &d in docs[:n] { tape.destroy(&d) }
		testing.expect_value(t, n, 2)
		for i in 0 ..< min(n, 2) {
			at, p, _ := tape.answer({&docs[i], nil}, 0, 0)
			text := string(tape.span_bytes(&docs[i], docs[i].nodes[at].lo, docs[i].nodes[at].n)) if p == .Found else ""
			testing.expectf(t, text == c.want[i], "name %q record %d: %q", c.name, i, text)
		}
	}
}

// A text of more records than a batch holds, and one record of 50000 cells, read in batches of three, frame as a
// quote-honouring framer does.
@(test)
records_across_batches_frame_as_a_model_does :: proc(t: ^testing.T) {
	testkit.deadline(t)
	state: rand.Default_Random_State
	context.random_generator = testkit.seeded(t, &state, 0x3b)
	defer free_all(context.temp_allocator)
	for round in 0 ..< testkit.rounds(6) {
		spec := dsv.Spec(round % 3)
		src := seeded_rows(spec, 700)
		for opts in LAYOUTS {
			if !records_match_model(t, src, spec, opts) {
				return
			}
		}
		free_all(context.temp_allocator)
	}
	wide := strings.builder_make(context.temp_allocator)
	for _ in 0 ..< 3 {
		for c in 0 ..< 50_000 {
			strings.write_string(&wide, "," if c > 0 else "")
			strings.write_string(&wide, "\"x\"" if c % 7 == 0 else "1")
		}
		strings.write_byte(&wide, '\n')
	}
	records_match_model(t, strings.to_string(wide), .Csv, {format = tape.Dsv_Options{no_header = true}})
}

// A framing other than lines is none of a delimited text's, which every records read refuses before the first record.
@(test)
records_refuse_a_framing_a_delimited_text_does_not_have :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string("a\n1\n")
	for framing in tape.Framing {
		if framing == .Lines {
			continue
		}
		r := dsv.records_open(src, framing)
		defer tape.destroy_records(&r)
		out: [2]tape.Record
		n := dsv.records_validate(&r, out[:])
		_, refused := r.err.(tape.Bad_Option)
		testing.expectf(t, n == 0 && refused, "%v: %d records, %v", framing, n, r.err)
	}
}

// Reads the records of `src` as the text of each alone does, whole and in windows of several sizes, with the paths of a
// record a text may have.
@(private = "file")
records_alone_in_windows :: proc(t: ^testing.T, src: []u8, spec: dsv.Spec, opts: dsv.Options, name: string) -> bool {
	d, _ := opts.format.(tape.Dsv_Options)
	paths := [][]tape.Step{{tape.Name("a")}, {tape.Name("k0")}, {tape.Name("3")}, {tape.Name("zz")}, {tape.All{}}, {tape.Index(1)}, {tape.Index(-1)}, {tape.Slice{lo = 1}}}
	for cuts in ([][]int{nil, {len(src) / 2}, {1, 2, 3}, testkit.cuts_by(len(src), 3), testkit.cuts_by(len(src), 17), testkit.cuts_by(len(src), 64)}) {
		run := testkit.Piece_Run{src, dsv.reads(spec), dsv.as(spec), opts, cuts}
		head := testkit.Alone_Head.First_Record if d.no_header else .Text_Before_First
		testkit.records_alone_agree(t, run, {head = head, rows = true}, paths, name) or_return
	}
	return true
}

// Each record of a text answers as the text of the header and that record alone does, and under `no_header` as the text
// of the first record and that record, whose width the others take: its verdict with the fault at the record's place, each path found with and without `stop_early`, and the
// scan of them, whole and in windows, over the texts the tests read and generated ones.
@(test)
records_answer_as_their_own_text :: proc(t: ^testing.T) {
	testkit.deadline(t)
	state: rand.Default_Random_State
	context.random_generator = testkit.seeded(t, &state, 0x6a)
	defer free_all(context.temp_allocator)
	for c in BUILT {
		if !records_alone_in_windows(t, transmute([]u8)c.text, c.spec, {format = c.opts, tolerate = c.tol}, c.text) {
			return
		}
	}
	for c in CSV_CASES {
		if !records_alone_in_windows(t, transmute([]u8)c.text, .Csv, {}, c.text) {
			return
		}
	}
	for text in ([]string{"a,b\n1,2\n3\n\"x\ny\",4\r\n\n5,6", "\xef\xbb\xbfid,\"pri\"\"ce\",note\r\n1,\"2,5\",\"a\"\"b\"\n\n2,7,\"x\ny\"\n", "a,b\n#c\n1,2\n#d\n3,4\n"}) {
		for opts in LAYOUTS {
			if !records_alone_in_windows(t, transmute([]u8)text, .Csv, opts, text) {
				return
			}
		}
	}
	for _ in 0 ..< testkit.rounds(40) {
		text, spec, opts := random_text()
		if !records_alone_in_windows(t, text, spec, opts, "generated") {
			return
		}
		free_all(context.temp_allocator)
	}
	for round in 0 ..< testkit.rounds(12) {
		spec := dsv.Spec(round % 3)
		text := seeded_rows(spec, 12)
		for opts in LAYOUTS {
			if !records_alone_in_windows(t, transmute([]u8)text, spec, opts, "seeded") {
				return
			}
		}
		free_all(context.temp_allocator)
	}
}

// A record narrower than the header (or first record under `no_header`), with a record after it, is refused by a
// `stop_early` scan just as the standalone text is.
@(test)
records_stopped_at_an_answer_judge_record_width :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for c in ([?]struct {
		src, alone_src: string,
		alone_path:     []tape.Step,
		rec_step:       tape.Step,
		opts:           dsv.Options,
	}{
		{"a,b\n1,2\n3\n4,5\n", "a,b\n3", {tape.Index(0), tape.Name("a")}, tape.Name("a"), {}},
		{"1,2\n3\n4,5\n", "1,2\n3", {tape.Index(1), tape.Index(1)}, tape.Index(1), {format = tape.Dsv_Options{no_header = true}}},
	}) {
		src := transmute([]u8)c.src
		alone_dem, _ := tape.demand_of({c.alone_path})
		defer tape.destroy(&alone_dem)
		alone_doc, alone := dsv.scan(transmute([]u8)c.alone_src, &alone_dem, .Csv, {stop_early = true}, c.opts)
		tape.destroy(&alone_doc)
		fault, faulted := alone.(tape.Fault)
		testing.expectf(t, faulted && fault.kind == .Bad_Width, "alone scan %q: %v", c.alone_src, alone)
		out: [4]tape.Record
		demand, _ := tape.demand_of({{c.rec_step}})
		defer tape.destroy(&demand)
		r := dsv.records_open(src, .Lines, .Csv, c.opts)
		docs: [4]tape.Document
		n := dsv.records_scan(&r, &demand, out[:], docs[:], {stop_early = true})
		tape.destroy_records(&r)
		for &d in docs[:n] { tape.destroy(&d) }
		_, scan_fault := out[1].err.(tape.Fault)
		testing.expectf(t, n == 3 && scan_fault && out[0].err == nil && out[2].err == nil, "scan %q: n=%d err=%v", c.src, n, out[1].err)
	}
}

// A text with a header of `columns` cells and one record, which is past the cells the records hold in their own state
// when `columns` is past 128.
@(private = "file")
wide_header_text :: proc(columns: int) -> []u8 {
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< columns {
		fmt.sbprintf(&b, "%sk%d", "," if i > 0 else "", i)
	}
	strings.write_string(&b, "\n1,2\n")
	return transmute([]u8)strings.to_string(b)
}

@(private = "file")
Wide_Run :: struct {
	src:   []u8,
	stuck: int, // the runs whose records ended with an error and still asked for a window
}

// The records of a wide header in pieces, read as far as they go or four batches of two, under the allocator `a`.
@(private = "file")
read_wide_records_in_pieces :: proc(data: rawptr, a: runtime.Allocator) {
	run := (^Wide_Run)(data)
	src := run.src
	p := tape.Pieces {
		allocator = a,
		last      = true,
	}
	defer tape.destroy(&p)
	rr, err := dsv.reads(.Csv).records(dsv.as(.Csv), src, .Lines, {pieces = &p}, nil, a)
	if err != nil {
		return
	}
	defer tape.destroy_records(rr)
	out: [2]tape.Record
	for _ in 0 ..< 4 {
		n := tape.records_next(rr, out[:], a)
		if n < len(out) {
			break
		}
	}
	if rr.err != nil && p.more {
		run.stuck += 1
	}
}

// Records of a text in pieces whose allocation is refused at any point end with the error, give no record after it, and
// leave the pieces with nothing more to read, instead of reading a state that was never made.
@(test)
records_in_pieces_end_when_an_allocation_is_refused :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	run := Wide_Run {
		src = wide_header_text(150),
	}
	s := testkit.sweep_failures(read_wide_records_in_pieces, &run)
	testing.expectf(t, s.refused > 0 && s.bad == 0 && run.stuck == 0, "%v, %d stuck", s, run.stuck)
}

// Records of a whole text take the allocator they are given, also for the header's keys past what their own state holds.
@(test)
records_allocate_from_the_allocator_they_are_given :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	src := wide_header_text(200)
	ambient := testkit.Failing {
		backing = context.allocator,
		fail_at = -1,
	}
	given := testkit.Failing {
		backing = context.allocator,
		fail_at = -1,
	}
	{
		context.allocator = testkit.failing_allocator(&ambient)
		rr, err := dsv.reads(.Csv).records(dsv.as(.Csv), src, .Lines, {}, nil, testkit.failing_allocator(&given))
		defer tape.destroy_records(rr)
		testing.expect_value(t, err, nil)
		out: [2]tape.Record
		testing.expect_value(t, tape.records_validate(rr, out[:], testkit.failing_allocator(&given)), 1)
	}
	testing.expect_value(t, ambient.count, 0)
	testing.expect(t, given.count > 1)
}

// The comment lines a read of records skips are judged as a whole read judges them: an ill-formed sequence in one ends
// the records at the fault the text's verdict gives, after the records before it.
@(test)
records_judge_the_comment_lines_they_skip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	opts := dsv.Options {
		format = tape.Dsv_Options{comment = '#'},
	}
	for c in ([]struct {
			src:     string,
			records: int,
		}{
			{"a,b\r\n#z,\xff\r\n", 0},
			{"a,b\n#\xff\n1,2\n", 0},
			{"a,b\n1,2\n#\xe2\x82\xff\n3,4\n", 1},
			{"a,b\n1,2\n# x\xe2\x82", 1},
			{"a,b\n1,2\n\n# \xc3(\n3,4\n", 1},
		}) {
		want := dsv.validate(transmute([]u8)c.src, .Csv, opts)
		fault, faulted := want.(tape.Fault)
		testing.expectf(t, faulted && fault.detail != 0, "%q: validate gave %v", c.src, want)
		r := dsv.records_open(transmute([]u8)c.src, .Lines, .Csv, opts)
		defer tape.destroy_records(&r)
		out: [4]tape.Record
		n := dsv.records_validate(&r, out[:])
		testing.expectf(t, n == 0 && r.index == u64(c.records) && r.err == want, "%q: %d records, %d bad, %v, want %d and %v", c.src, r.index, n, r.err, c.records, want)
	}
}

// A record that ends in a sequence its line end cuts is ill-formed when the text goes on past it, as the text's verdict
// says, and cut only at the text's end.
@(test)
records_end_in_an_ill_formed_sequence_unless_the_text_ends :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for c in ([]struct {
			src:     string,
			kind:    tape.Fault_Kind,
			at:      u64,
		}{
			{"a\nx\xc3\ny\n", .Bad_Char, 3},
			{"a\r\nx\xe2\x82\r\ny\r\n", .Bad_Char, 4},
			{"a\nx\xf0\x9f\x98\n", .Bad_Char, 3},
			{"a\nx\xc3", .Truncated, 4},
			{"a\nx\xe2\x82", .Truncated, 5},
		}) {
		src := transmute([]u8)c.src
		want, _ := dsv.validate(src).(tape.Fault)
		testing.expectf(t, want.kind == c.kind && want.at == c.at, "%q: validate gave %v", c.src, want)
		r := dsv.records_open(src)
		defer tape.destroy_records(&r)
		out: [4]tape.Record
		n := dsv.records_validate(&r, out[:])
		got, _ := out[0].err.(tape.Fault)
		testing.expectf(t, n >= 1 && got.kind == want.kind && got.at == want.at && got.detail == want.detail, "%q: %v, validate %v", c.src, out[0].err, want)
	}
}

// A quote the text never closes ends its record at the line it opened on, and the records go on at the next line, in a
// whole text and in windows, while a whole read faults at the quote.
@(test)
records_resume_at_the_line_after_an_unclosed_quote :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for c in ([]struct {
			src:   string,
			spans: []string,
			bad:   int,
		}{
			{"a,b\n1,2\n3,\"x\n4,5\n5,6", {"1,2", "3,\"x", "4,5", "5,6"}, 1},
			{"a,b\r\n3,\"x\r\n4,5\r\n", {"3,\"x", "4,5"}, 0},
			{"a,b\n\"p\nq\",\"x\n4,5\n", {"\"p\nq\",\"x", "4,5"}, 0},
			{"a,b\n3,\"x", {"3,\"x"}, 0},
		}) {
		src := transmute([]u8)c.src
		whole := dsv.validate(src)
		fault, _ := whole.(tape.Fault)
		testing.expectf(t, fault.kind == .Truncated, "%q: validate gave %v", c.src, whole)
		out: [6]tape.Record
		every, end := records_every(t, src)
		n := copy(out[:], every)
		testing.expectf(t, n == len(c.spans) && end == nil, "%q: %d records, %v", c.src, n, end)
		for i in 0 ..< min(n, len(c.spans)) {
			testing.expectf(t, string(src[out[i].lo:out[i].hi]) == c.spans[i] && (out[i].err != nil) == (i == c.bad), "%q: record %d is %q, %v", c.src, i, src[out[i].lo:out[i].hi], out[i].err)
		}
		bad, _ := out[c.bad].err.(tape.Fault)
		testing.expectf(t, bad.kind == .Truncated && bad.at == fault.at, "%q: record %d faults %v, validate %v", c.src, c.bad, out[c.bad].err, whole)
	}
}

// Unclosed quote isolation (later lines & cut UTF-8) and TSV backslash-before-LF row ending.
@(test)
records_unclosed_quote_isolation_and_tsv_backslash :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// 1. Unclosed quote does not fault at later lines; later records are judged independently.
	{
		src := transmute([]u8)string("a,b\n1,2\n3,\"x\n4,\xff\n5,6\n")
		every, _ := records_every(t, src)
		testing.expect_value(t, len(every), 4)
		if len(every) == 4 {
			first, _ := every[1].err.(tape.Fault)
			testing.expectf(t, first.kind == .Truncated && first.at == 10 && every[1].hi == 12, "%v", every[1])
			second, _ := every[2].err.(tape.Fault)
			testing.expectf(t, second.kind == .Bad_Char && second.at == 15, "%v", every[2])
			testing.expect_value(t, every[3].err, nil)
		}
	}
	// 2. Cut UTF-8 inside an unclosed quote is judged on that record's bytes alone.
	{
		r := dsv.records_open(transmute([]u8)string("a\n\"#;\xc3\n"))
		defer tape.destroy_records(&r)
		out: [3]tape.Record
		n := dsv.records_validate(&r, out[:])
		f, _ := out[0].err.(tape.Fault)
		testing.expectf(t, n >= 1 && f.kind == .Truncated, "%v", out[0])
	}
	// 3. TSV backslash before LF escapes nothing; the row ends there in records and whole reads alike.
	{
		src := transmute([]u8)string("a\tb\n1\\\n3\t4\n5\t6\n")
		whole, err := dsv.build(src, .Tsv)
		defer tape.destroy(&whole)
		fault, faulted := err.(tape.Fault)
		testing.expectf(t, faulted && fault.at == 5, "build: %v", err)
		every, _ := records_every(t, src, .Tsv)
		testing.expect_value(t, len(every), 3)
		for span, i in ([?]string{"1\\", "3\t4", "5\t6"}) {
			if i < len(every) {
				testing.expectf(t, string(src[every[i].lo:every[i].hi]) == span && (every[i].err != nil) == (i == 0), "record %d is %q, %v", i, src[every[i].lo:every[i].hi], every[i].err)
			}
		}
	}
}

// A record's end is found 64 bytes at a time, so a quoted line feed, a doubled quote and the line end of a CR LF are
// put at every offset of a block edge, and each record keeps the bytes the whole text gives it.
@(test)
records_frame_across_block_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for spec in dsv.Spec {
		for pad in 0 ..< 140 {
			body := strings.builder_make(context.temp_allocator)
			strings.write_string(&body, "a,b\n")
			for _ in 0 ..< pad {
				strings.write_byte(&body, 'x')
			}
			if spec == .Csv {
				strings.write_string(&body, ",\"q\"\"\n,\"\"z\n\"\r\nlast,1\n")
			} else {
				strings.write_string(&body, ",1\r\nlast,1\n")
			}
			src := transmute([]u8)strings.to_string(body)
			whole, err := dsv.build(src, spec, {tolerate = {.Ragged}})
			defer tape.destroy(&whole)
			out: [4]tape.Record
			every, _ := records_every(t, src, spec, {tolerate = {.Ragged}})
			n := copy(out[:], every)
			testing.expectf(t, err == nil && n == 2 && out[0].err == nil && out[1].err == nil, "%v pad %d: %v, %d records", spec, pad, err, n)
			if n == 2 {
				testing.expectf(t, string(src[out[1].lo:out[1].hi]) == "last,1", "%v pad %d: last record %q", spec, pad, src[out[1].lo:out[1].hi])
			}
		}
	}
}

// The records of a text read in two windows cut at every byte, and in windows of every size, are judged, answer and scan
// as the whole text's records do.
@(test)
records_in_pieces_agree_at_every_window_and_cut :: proc(t: ^testing.T) {
	testkit.deadline(t)
	state: rand.Default_Random_State
	context.random_generator = testkit.seeded(t, &state, 0x7c)
	defer free_all(context.temp_allocator)
	paths := [][]tape.Step{{tape.Name("k0")}, {tape.Index(1)}, {tape.All{}}}
	demand, _ := tape.demand_of(paths)
	defer tape.destroy_demand(&demand)
	for _ in 0 ..< testkit.rounds(40) {
		src, spec, opts := random_text()
		run := testkit.Piece_Run{src, dsv.reads(spec), dsv.as(spec), opts, nil}
		singles := make([]int, len(src) + 1, context.temp_allocator)
		cuts_list := make([dynamic][]int, 0, 2 * len(src) + 1, context.temp_allocator)
		for k in 0 ..= len(src) {
			singles[k] = k
			append(&cuts_list, singles[k:k + 1])
		}
		for size in 1 ..< len(src) {
			append(&cuts_list, testkit.cuts_by(len(src), size))
		}
		if !testkit.records_pieces_agree_cuts(t, run, cuts_list[:], .Lines, paths, &demand, string(src)) {
			return
		}
	}
}

// The records of a text in pieces are read a window at a time, a record the window's end cuts read in the next, each
// keyed by the header, which the windows past it need not hold.
@(test)
records_in_pieces_read_a_window_at_a_time :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	src := transmute([]u8)string("a,b\n1,\"two\nlines\"\n3,4\n")
	p := tape.Pieces{allocator = context.allocator}
	defer tape.destroy(&p)
	r := dsv.records_open(src[:5], .Lines, .Csv, {pieces = &p})
	defer tape.destroy_records(&r)
	got := make([dynamic]string, context.temp_allocator)
	dem, _ := tape.demand_of({{tape.Name("b")}})
	defer tape.destroy(&dem)
	windows := 1
	for {
		out: [4]tape.Record
		docs: [4]tape.Document
		n := dsv.records_scan(&r, &dem, out[:], docs[:])
		for &d in docs[:n] {
			at, _, _ := tape.answer({&d, nil}, 0, 0)
			buf: [32]u8
			text, _ := tape.node_text(&d, at, buf[:])
			append(&got, strings.clone(text, context.temp_allocator))
			tape.destroy(&d)
		}
		if !p.more {
			break
		}
		windows += 1
		p.from = p.keep
		end := min(p.at + 5, u64(len(src)))
		p.last = end == u64(len(src))
		testing.expect_value(t, tape.records_window(&r, src[p.from:end]), nil)
	}
	testing.expectf(t, r.err == nil && slice.equal(got[:], []string{"two\nlines", "4"}), "%v %q", r.err, got[:])
	testing.expectf(t, windows > 2, "%v windows", windows)
}

// A header that faults ends the records of a text in pieces when a window holds its line: at open when the first window
// does, as it ends a whole text's, else at the batch whose window first does.
@(test)
records_in_pieces_give_a_header_fault_where_the_header_ends :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string("# note\na\xFF,b\n1,2\n")
	opts := tape.Options{format = tape.Dsv_Options{comment = '#'}}
	whole := dsv.records_open(src, .Lines, .Csv, opts)
	defer tape.destroy_records(&whole)
	testing.expect(t, whole.err != nil)
	for cut in ([]int{11, 12, 15}) {
		p := tape.Pieces{allocator = context.allocator}
		defer tape.destroy(&p)
		o := opts
		o.pieces = &p
		r := dsv.records_open(src[:cut], .Lines, .Csv, o)
		defer tape.destroy_records(&r)
		holds := cut >= 12
		testing.expectf(t, r.err == (whole.err if holds else nil), "cut %v: open %v, whole %v", cut, r.err, whole.err)
	}
	p := tape.Pieces{allocator = context.allocator}
	defer tape.destroy(&p)
	o := opts
	o.pieces = &p
	r := dsv.records_open(src[:10], .Lines, .Csv, o)
	defer tape.destroy_records(&r)
	testing.expect_value(t, r.err, nil)
	out: [2]tape.Record
	n := dsv.records_validate(&r, out[:])
	testing.expect(t, n == 0 && r.err == nil && p.more)
	p.from, p.last = p.keep, true
	testing.expect_value(t, tape.records_window(&r, src[p.from:]), nil)
	n = dsv.records_validate(&r, out[:])
	testing.expectf(t, n == 0 && r.err == whole.err, "%v %v, whole %v", n, r.err, whole.err)
}

@(test)
dsv_records_quarantine_and_max_bytes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := "a,b\n1,2\n3\n4,5\n"
	q := make([dynamic]tape.Bad_Record)
	defer delete(q)
	r := dsv.records_open(transmute([]u8)src, .Lines, .Csv)
	defer tape.destroy_records(&r)
	r.quarantine = &q
	out: [8]tape.Record
	n := dsv.records_next(&r, out[:])
	testing.expectf(t, n == 2 && len(q) == 1 && r.err == nil, "dsv quarantine: n=%d bad=%d err=%v", n, len(q), r.err)
	testing.expectf(t, string(q[0].text) == "3" && q[0].err != nil, "dsv bad: %q %v", q[0].text, q[0].err)

	// max_bytes on DSV
	wide_src := "a,b\n1,2\n1234567890,abcdefghij\n3,4\n"
	rm := dsv.records_open(transmute([]u8)wide_src, .Lines, .Csv)
	defer tape.destroy_records(&rm)
	rm.max_bytes = 8
	nm := dsv.records_next(&rm, out[:])
	f, is_f := rm.err.(tape.Fault)
	testing.expectf(t, nm == 1 && is_f && f.kind == .Too_Wide && tape.fault_rule(f).code == "too_long", "dsv max_bytes: nm=%d err=%v", nm, rm.err)
}

@(test)
records_scan_preserves_comment_facts_and_dups_refuse :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Headed & headerless CSV: leading comments before each row attach as `.Comment` facts on the scanned record.
	for c in ([?]struct {
		src:       string,
		no_header: bool,
		grain:     tape.Grain,
		want:      [][]string,
	}{
		{"a,b\n#row1 note\n1,2\n#row2a\n#row2b\n3,4\n", false, .Whole, {{"#row1 note"}, {"#row2a", "#row2b"}}},
		{"#first\n1,2\n#second\n3,4\n", true, .Exists, {{"#first"}, {"#second"}}},
	}) {
		r := dsv.records_open(transmute([]u8)c.src, .Lines, .Csv, {format = tape.Dsv_Options{comment = '#', no_header = c.no_header}})
		defer tape.destroy_records(&r)
		testing.expect_value(t, r.err, nil)
		dem, derr := tape.demand_of({{}}, {c.grain}, nil, true)
		defer tape.destroy_demand(&dem)
		testing.expect_value(t, derr, nil)
		out: [4]tape.Record
		docs: [4]tape.Document
		n := dsv.records_scan(&r, &dem, out[:], docs[:])
		defer for &d in docs[:n] { tape.destroy(&d) }
		testing.expect(t, n == len(c.want) && r.err == nil)
		for row_want, ri in c.want {
			facts := tape.facts_of(&docs[ri], tape.ROOT)
			testing.expect_value(t, len(facts), len(row_want))
			for fw, fi in row_want {
				if fi < len(facts) {
					testing.expect(t, facts[fi].kind == .Comment && string(tape.span_bytes(&docs[ri], facts[fi].lo, facts[fi].n)) == fw)
				}
			}
		}
	}

	// Duplicate headers under `dups = .Refuse` and `.Default` fail `records_open`, whereas `.Last` and `.First` succeed.
	dup_src := transmute([]u8)string("a,a\n1,2\n")
	for pol in ([]tape.Duplicates{.Refuse, .Default, .Last, .First}) {
		rr := dsv.records_open(dup_src, .Lines, .Csv, {dups = pol})
		defer tape.destroy_records(&rr)
		if pol == .Refuse || pol == .Default {
			f, ok := rr.err.(tape.Fault)
			testing.expectf(t, ok && f.kind == .Duplicate_Key, "%v: expected Duplicate_Key, got %v", pol, rr.err)
		} else {
			testing.expect_value(t, rr.err, nil)
		}
	}
}

@(test)
records_scan_deduplicates_duplicate_headers_matching_build :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	cases := [?]struct { src: string, tol: tape.Tolerances }{
		{"a,b,a\n1,2,3\n4,5,6\n", {}},
		{"a,b,a\n1,2\n4,5,6,7\n", {.Ragged}},
		{"a,b,a,a\n1,2,3,4\n5,6,7\n8,9\n", {.Ragged}},
		{"a,b,\"a\"\n1,2,3\n", {}},
	}
	dem, derr := tape.demand_of({{}})
	testing.expect(t, derr == nil)
	defer tape.destroy_demand(&dem)
	for tc in cases {
		raw := transmute([]u8)tc.src
		for pol in ([2]tape.Duplicates{.First, .Last}) {
			bdoc, berr := dsv.build(raw, .Csv, {dups = pol, tolerate = tc.tol})
			testing.expectf(t, berr == nil, "build failed for %q (%v): %v", tc.src, pol, berr)
			defer tape.destroy(&bdoc)
			r := dsv.records_open(raw, .Lines, .Csv, {dups = pol, tolerate = tc.tol})
			defer tape.destroy_records(&r)
			out: [8]tape.Record
			docs: [8]tape.Document
			n := dsv.records_scan(&r, &dem, out[:], docs[:])
			testing.expect_value(t, r.err, tape.Error(nil))
			sb := strings.builder_make(context.temp_allocator)
			strings.write_byte(&sb, '[')
			for i in 0 ..< n {
				testing.expect_value(t, out[i].err, tape.Error(nil))
				if i > 0 { strings.write_byte(&sb, ',') }
				strings.write_string(&sb, render(&docs[i]))
			}
			strings.write_byte(&sb, ']')
			testing.expectf(t, strings.to_string(sb) == render(&bdoc), "scan=%s build=%s", strings.to_string(sb), render(&bdoc))
		}
	}
	// R1-C2/C3: `budget.memory = 1 << 20` is enforced via `hook.read_budget` (returns `Exceeded{.Memory}`, no bypass).
	mb := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 34000 { fmt.sbprintf(&mb, "%sc%d", "," if i > 0 else "", i) }
	strings.write_byte(&mb, '\n')
	for i in 0 ..< 34000 { fmt.sbprintf(&mb, "%s1", "," if i > 0 else "") }
	strings.write_byte(&mb, '\n')
	rb := dsv.records_open(transmute([]u8)strings.to_string(mb), .Lines, .Csv, {budget = {memory = 1 << 20}})
	defer tape.destroy_records(&rb)
	ro: [4]tape.Record
	rd: [4]tape.Document
	_ = dsv.records_scan(&rb, &dem, ro[:], rd[:])
	exc, is_exc := rb.err.(tape.Exceeded)
	testing.expect(t, is_exc && exc.kind == .Memory)
	// R1-C1+C3: wide (>128 col) streaming `opts.pieces` CSV with dup header + `nil_allocator` scratch returns OOM cleanly.
	wb := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 130 { fmt.sbprintf(&wb, "%sc%d", "," if i > 0 else "", i if i < 129 else 0) }
	strings.write_byte(&wb, '\n')
	for i in 0 ..< 130 { fmt.sbprintf(&wb, "%s%d", "," if i > 0 else "", i) }
	strings.write_byte(&wb, '\n')
	p := tape.Pieces{last = true, allocator = context.allocator}
	defer tape.destroy(&p)
	rw := dsv.records_open(transmute([]u8)strings.to_string(wb), .Lines, .Csv, {dups = .First, pieces = &p, scratch = mem.nil_allocator()})
	defer tape.destroy_records(&rw)
	testing.expect_value(t, dsv.records_scan(&rw, &dem, ro[:1], rd[:1]), 0)
	_, is_oom := rw.err.(runtime.Allocator_Error)
	testing.expect(t, is_oom)
}
