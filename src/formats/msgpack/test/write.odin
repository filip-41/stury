package msgpack_tests

import "base:runtime"
import "core:bytes"
import "core:testing"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:formats/msgpack"
import "stury:testkit"

// MessagePack `write` and `write_to` tests: round-trips from JSON/MessagePack
// and synthetic foreign documents (`.Tag_Number`, `Tabular_Ext`, `.Dates`, `.Comment`, `.Tag`),
// shortest integer/float encodings, `sort_keys`, `ext` & Timestamp preservation/conversion, dropped facts, and OOM.

@(test)
json_and_foreign_tagged_documents_write_as_msgpack :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	json_texts := [?]string {
		`{"z":1,"aa":[true,false,null,-1,-32,-33,-128,-129,127,128,255,256,65536,4294967296,18446744073709551615,-9223372036854775808],"c":{"d":"é\n"},"e":[]}`,
		`[0.5,1.0,1e300,-0.0,100000.0,1.1]`,
		`"text"`,
		`{}`,
	}
	for src, k in json_texts {
		doc, err := json.build(transmute([]u8)src, allocator = context.temp_allocator)
		testing.expectf(t, err == nil, "%s: %v", src, err)
		for spec in msgpack.Spec {
			item, dropped, werr := msgpack.write(&doc, spec, allocator = context.temp_allocator)
			testing.expectf(t, werr == nil && dropped == {}, "%d %v: %v", k, spec, werr)
			testing.expectf(t, msgpack.validate(item, spec) == nil, "%d %v validate", k, spec)
			back, berr := msgpack.build(item, spec, allocator = context.temp_allocator)
			testing.expectf(t, berr == nil, "%d: %v", k, berr)
			testkit.values_agree(t, &doc, tape.ROOT, &back, tape.ROOT, {number_values = true}, "msgpack")
		}
	}

	// Synthetic foreign document with numeric tags: unknown tag 24 on bytes, tag 0 (RFC3339), tag 1 (epoch),
	// plus `.Dates` datetime string -> tag 24 dropped as `.Tag_Number`, while tags 0, 1, and `.Datetime` become Timestamp `ext -1`.
	fsrc := transmute([]u8)string("\x01\x02\x032013-03-21T20:04:00Z1363896240")
	fnodes := [5]tape.Node {
		{lo = 0, n = 5, kind = .Array, role = .Value, spelling = 4},
		{lo = 0, n = 3, kind = .Bytes, role = .Value},
		{lo = 3, n = 20, kind = .String, role = .Value},
		{lo = 23, n = 10, kind = .Number, role = .Value},
		{lo = 3, n = 20, kind = .String, role = .Value, spelling = tape.date_bits(.Datetime)},
	}
	ffacts := [3]tape.Fact {
		{node = 1, value_at = 24, kind = .Tag_Number},
		{node = 2, value_at = 0, kind = .Tag_Number},
		{node = 3, value_at = 1, kind = .Tag_Number},
	}
	fdoc := tape.Document {
		src        = fsrc,
		nodes      = fnodes[:],
		facts      = ffacts[:],
		present    = {.Tag, .Tag_Number},
		flags      = {.Dates},
		format     = &SYNTH_FORMAT,
		root_close = u64(len(fsrc)),
	}
	mp_bytes, dropped, mwerr := msgpack.write(&fdoc, .Compact, allocator = context.temp_allocator)
	testing.expect_value(t, mwerr, nil)
	testing.expect(t, .Tag_Number in dropped && .Tag not_in dropped)
	mdoc, mberr := msgpack.build(mp_bytes, .Compact, allocator = context.temp_allocator)
	testing.expect_value(t, mberr, nil)
	testing.expect_value(t, mdoc.nodes[1].kind, tape.Kind.Bytes)
	ts0, _ := text_of(&mdoc, 2)
	ts1, _ := text_of(&mdoc, 3)
	ts2, _ := text_of(&mdoc, 4)
	testing.expect(t, ts0 == "2013-03-21T20:04:00Z" && ts1 == "2013-03-21T20:04:00Z" && ts2 == "2013-03-21T20:04:00Z")

	// B189 C4: synthetic `.Ext_Tags` `.Bytes` with `.Uint` ext type 5 writes cleanly.
	efmt := tape.Format{name = "esynth", id = 250, caps = {.Ext_Tags}, decode = SYNTH_FORMAT.decode, room = SYNTH_FORMAT.room}
	enodes := [1]tape.Node{{lo = 0, n = 1, kind = .Bytes, role = .Value}}
	efacts := [1]tape.Fact{{node = 0, value_at = 5, kind = .Tag_Number}}
	edoc := tape.Document{src = []u8{0xaa}, nodes = enodes[:], facts = efacts[:], present = {.Tag_Number}, format = &efmt, root_close = 1}
	ebytes, _, eerr := msgpack.write(&edoc, .Compact, allocator = context.temp_allocator)
	testing.expectf(t, eerr == nil && bytes.equal(ebytes, []u8{0xd4, 0x05, 0xaa}), "uint ext: %x %v", ebytes, eerr)
}

@(test)
write_canonical_sort_keys_and_options :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Non-compact MessagePack compacted by `.Compact` write, keeping ext/timestamps and sorting keys.
	non_compact := testkit.hex("83 a2 6262 cc 01 a1 61 cb 3ff8000000000000 a1 74 c7 0c ff 00000000 00000000514b67b0")
	doc, err := msgpack.build(non_compact, .Msgpack, allocator = context.temp_allocator)
	testing.expect_value(t, err, nil)

	out, dropped, werr := msgpack.write(&doc, .Compact, {sort_keys = true}, context.temp_allocator)
	testing.expect_value(t, werr, nil)
	testing.expect_value(t, dropped, tape.Facts{})
	testing.expect_value(t, msgpack.validate(out, .Compact), nil)
	// Sorted key order: "a" (1.5 f32), "bb" (fixint 1), "t" (TS32 0x514b67b0).
	want := testkit.hex("83 a1 61 ca 3fc00000 a2 6262 01 a1 74 d6 ff 514b67b0")
	testing.expectf(t, bytes.equal(out, want), "got %x want %x", out, want)

	// Refusals on invalid options / unspellable JSON number.
	wide_doc, _ := json.build(transmute([]u8)string(`[1.5e400]`), allocator = context.temp_allocator)
	_, _, bad_num := msgpack.write(&wide_doc, .Compact)
	testing.expect(t, bad_num != nil)
	_, _, bad_opt := msgpack.write(&doc, .Msgpack, {indent = 2})
	testing.expect(t, bad_opt != nil)
}

@(test)
write_to_chunked_sink :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// {"n": 42, "bin": b"\xde\xad", "ext": ext(9, {0x42}), "ts": ts(1_700_000_000, 0), "s": "ok"}
	encoded := []u8{
		0x85,
		0xa1, 'n', 42,
		0xa3, 'b', 'i', 'n', 0xc4, 2, 0xde, 0xad,
		0xa3, 'e', 'x', 't', 0xd4, 9, 0x42,
		0xa2, 't', 's', 0xd6, 0xff, 0x65, 0x53, 0xf1, 0x00,
		0xa1, 's', 0xa2, 'o', 'k',
	}
	testing.expect_value(t, msgpack.validate(encoded, .Compact), nil)
	doc, berr := msgpack.build(encoded, .Compact, allocator = context.temp_allocator)
	testing.expect_value(t, berr, nil)

	for limit in ([?]int{1, 3, 7}) {
		ch: testkit.Chunked
		defer testkit.chunked_destroy(&ch)
		_, serr := msgpack.write_to(testkit.chunked_sink(&ch, limit), &doc, .Compact)
		testing.expectf(t, serr == nil && bytes.equal(ch.taken[:], encoded), "limit %d mismatch", limit)
	}
}

@(test)
write_oom_sweep :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := testkit.hex("83 a1 61 92 01 02 a1 62 a5 68656c6c6f a1 74 d6 ff 514b67b0")
	doc, err := msgpack.build(src, .Msgpack)
	testing.expect_value(t, err, nil)
	defer tape.destroy(&doc)

	Ctx :: struct {
		doc: ^tape.Document,
	}
	run_write :: proc(data: rawptr, a: runtime.Allocator) {
		c := (^Ctx)(data)
		out, _, werr := msgpack.write(c.doc, .Compact, {sort_keys = true}, a)
		if werr == nil {
			delete(out, a)
		} else {
			_ = werr.(runtime.Allocator_Error)
		}
	}
	c := Ctx{&doc}
	sw := testkit.sweep_failures(run_write, &c)
	testing.expectf(t, sw.bad == 0 && sw.refused >= 1, "write OOM sweep: %v", sw)

	// B189 C1: failing sink during unsorted `write_preorder_plain` stops with the original `io.Error`.
	big_nc := make([dynamic]u8, context.temp_allocator)
	append(&big_nc, 0xdf, 0, 0, 0x05, 0x00)
	for i in 0 ..< 1280 { append(&big_nc, 0xcc, u8(i & 0xff), 0xa4, 'a', 'b', 'c', 'd') }
	nc_doc, nc_err := msgpack.build(big_nc[:], .Msgpack)
	testing.expect_value(t, nc_err, nil)
	defer tape.destroy(&nc_doc)
	_, serr := msgpack.write_to(testkit.eof_sink(), &nc_doc, .Compact, {sort_keys = false})
	testing.expectf(t, serr == .EOF, "preorder failing sink: got %v want .EOF", serr)
}

@(test)
tabular_write_round_trip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Synthetic `Tabular_Ext` documents: headered rows (strings + inferred numbers/bools), ragged rows (extra & short),
	// and duplicate headers under `.All`, `.First`, `.Last`.
	Cell :: struct { kind: tape.Kind, text: string }
	make_tabular_doc :: proc(headers: []string, rows: [][]Cell, width: u32, unique_keys: b32, dups: tape.Duplicates) -> tape.Document {
		src := make([dynamic]u8, context.temp_allocator)
		nodes := make([dynamic]tape.Node, context.temp_allocator)
		append(&nodes, tape.Node{kind = .Array, role = .Value, spelling = u16(len(rows))})
		for row in rows {
			r_idx := len(nodes)
			append(&nodes, tape.Node{lo = u64(len(src)), kind = .Object, role = .Value, spelling = u16(len(row))})
			for c in row {
				lo := u64(len(src))
				append(&src, c.text)
				append(&nodes, tape.Node{lo = lo, n = u32(len(c.text)), kind = c.kind, role = .Value})
			}
			nodes[r_idx].n = u32(len(nodes) - r_idx)
		}
		nodes[0].n = u32(len(nodes))
		keys := make([]tape.Node, len(headers), context.temp_allocator)
		for h, i in headers {
			lo := u64(len(src))
			append(&src, h)
			keys[i] = {lo = lo, n = u32(len(h)), kind = .String, role = .Key}
		}
		tables := make([]tape.Table, 1, context.temp_allocator)
		tables[0] = {node = tape.ROOT, keys_n = u32(len(keys)), first_row = 1, width = width, unique_keys = unique_keys}
		ext := new(tape.Doc_Ext, context.temp_allocator)
		ext.format = tape.Tabular_Ext{tables = tables, keys = keys, dups = dups}
		return {src = src[:], nodes = nodes[:], ext = ext, format = &SYNTH_FORMAT, root_close = u64(len(src))}
	}

	r_str := [?][]Cell{{{.String, "1"}, {.String, "2"}}, {{.String, "hello"}, {.String, "world"}}}
	r_inf := [?][]Cell{{{.Number, "10"}, {.True, "true"}}, {{.Number, "20"}, {.False, "false"}}}
	r_rag := [?][]Cell{{{.String, "1"}, {.String, "2"}, {.String, "extra1"}, {.String, "extra2"}}, {{.String, "3"}}}
	r_dup := [?][]Cell{{{.String, "1"}, {.String, "2"}}, {{.String, "3"}, {.String, "4"}}}
	docs := [?]struct { doc: tape.Document, dups: tape.Duplicates }{
		{make_tabular_doc({"a", "b"}, r_str[:], 2, true, .Last), .Last},
		{make_tabular_doc({"x", "y"}, r_inf[:], 2, true, .Last), .Last},
		{make_tabular_doc({"a", "b"}, r_rag[:], 0, true, .Last), .Last},
		{make_tabular_doc({"a", "a"}, r_dup[:], 2, false, .All), .All},
		{make_tabular_doc({"a", "a"}, r_dup[:], 2, false, .First), .First},
		{make_tabular_doc({"a", "a"}, r_dup[:], 2, false, .Last), .Last},
	}
	for &tc, k in docs {
		for sort_keys in ([?]bool{false, true}) {
			for mspec in msgpack.Spec {
				out, dropped, werr := msgpack.write(&tc.doc, mspec, {sort_keys = sort_keys}, context.temp_allocator)
				testing.expectf(t, werr == nil && dropped == {}, "tabular case %d sort=%v spec=%v: %v dropped=%v", k, sort_keys, mspec, werr, dropped)
				testing.expectf(t, msgpack.validate(out, mspec) == nil, "tabular case %d sort=%v validate: %x", k, sort_keys, out)
				back, berr := msgpack.build(out, mspec, allocator = context.temp_allocator)
				testing.expectf(t, berr == nil, "tabular case %d rebuild: %v", k, berr)
				if !sort_keys && tc.dups != .All {
					testkit.values_agree(t, &tc.doc, tape.ROOT, &back, tape.ROOT, {number_values = true}, "tabular->msgpack")
				} else {
					testing.expect_value(t, back.nodes[0].kind, tape.Kind.Array)
				}
			}
		}
	}
}

@(test)
write_refuses_foreign_bad_keys_and_reports_exact_tag_drop :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Synthetic foreign documents with unsupported scalar map keys: float, bool, null -> must refuse `.No_Spelling`.
	bad_keys := [?]struct {
		src:  string,
		kind: tape.Kind,
	}{
		{"1.51", .Number},
		{"true1", .True},
		{"false1", .False},
		{"null1", .Null},
	}
	expect_key_refused :: proc(t: ^testing.T, doc: ^tape.Document, label: string) {
		for sort_keys in ([?]bool{false, true}) {
			_, _, werr := msgpack.write(doc, .Compact, {sort_keys = sort_keys}, context.temp_allocator)
			ref, is_ref := werr.(msgpack.Refused)
			testing.expectf(t, is_ref && ref.why == .No_Spelling, "%s sort=%v: got %v", label, sort_keys, werr)
		}
	}
	for bk in bad_keys {
		bsrc := transmute([]u8)bk.src
		klen := u32(len(bsrc) - 1)
		bnodes := [3]tape.Node {
			{lo = 0, n = 3, kind = .Object, role = .Value, spelling = 1},
			{lo = 0, n = klen, kind = bk.kind, role = .Key},
			{lo = u64(klen), n = 1, kind = .Number, role = .Value},
		}
		bdoc := tape.Document{src = bsrc, nodes = bnodes[:], format = &SYNTH_FORMAT, root_close = u64(len(bsrc))}
		expect_key_refused(t, &bdoc, bk.src)
	}
	for kkind in ([?]tape.Kind{.Array, .Object}) {
		nodes := [4]tape.Node{
			{kind = .Object, role = .Value, n = 4, spelling = 1},
			{kind = kkind, role = .Key, n = 2, spelling = 1},
			{kind = .Null, role = .Value},
			{kind = .Null, role = .Value},
		}
		fdoc := tape.Document{nodes = nodes[:], format = json.as(.Json)}
		expect_key_refused(t, &fdoc, "container key")
	}

	// B189 C3: foreign `.Bytes` `.Key` with `SPELLING_DECODE` decodes raw bytes without base64.
	c3_fmt := tape.Format{name = "c3", id = 251, room = proc "contextless" (_: []u8, n: tape.Node, _: ^tape.Format_Ext) -> int { return int(n.n) }, decode = proc "contextless" (src: []u8, n: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
		if n.kind == .Bytes && n.role == .Key { return "BASE64", true }
		k := 0
		for b in src[n.lo:][:n.n] { if b != '|' { buf[k] = b; k += 1 } }
		return string(buf[:k]), true
	}}
	c3_nodes := [3]tape.Node{{n = 3, kind = .Object, spelling = 1}, {lo = 0, n = 5, kind = .Bytes, role = .Key, spelling = tape.SPELLING_DECODE}, {lo = 5, n = 1, kind = .Null, role = .Value}}
	c3_doc := tape.Document{src = transmute([]u8)string("a|b|c "), nodes = c3_nodes[:], format = &c3_fmt, root_close = 6}
	for sk in ([?]bool{false, true}) {
		out, _, err := msgpack.write(&c3_doc, .Compact, {sort_keys = sk}, context.temp_allocator)
		testing.expectf(t, err == nil && bytes.equal(out, []u8{0x81, 0xc4, 0x03, 'a', 'b', 'c', 0xc0}), "C3 sort=%v: %x %v", sk, out, err)
	}

	// B189 C5: invalid timestamp string with `.Tag="datetime"` and `.Tag_Number=1` drops both.
	c5_nodes := [1]tape.Node{{lo = 0, n = 3, kind = .String, role = .Value}}
	c5_facts := [2]tape.Fact{{lo = 3, n = 8, node = 0, kind = .Tag}, {value_at = 1, node = 0, kind = .Tag_Number}}
	c5_doc := tape.Document{src = transmute([]u8)string("bad" + "datetime"), nodes = c5_nodes[:], facts = c5_facts[:], present = {.Tag, .Tag_Number}, format = &SYNTH_FORMAT, root_close = 11}
	_, c5_drop, c5_err := msgpack.write(&c5_doc, .Compact, allocator = context.temp_allocator)
	testing.expect(t, c5_err == nil && .Tag in c5_drop && .Tag_Number in c5_drop)

	// Container with `.Comment` and leaf scalar with convertible `!!timestamp` `.Tag`: `.Comment` dropped, `.Tag` NOT dropped.
	tsrc := transmute([]u8)string("# container commentitems!!timestamp2013-03-21T20:04:00Z")
	tnodes := [4]tape.Node {
		{lo = 0, n = 4, kind = .Object, role = .Value, spelling = 1},
		{lo = 19, n = 5, kind = .String, role = .Key},
		{lo = 24, n = 2, kind = .Array, role = .Value, spelling = 1},
		{lo = 35, n = 20, kind = .String, role = .Value},
	}
	tfacts := [2]tape.Fact {
		{lo = 0, n = 19, node = 0, kind = .Comment},
		{lo = 24, n = 11, node = 3, kind = .Tag},
	}
	tdoc := tape.Document {
		src        = tsrc,
		nodes      = tnodes[:],
		facts      = tfacts[:],
		present    = {.Comment, .Tag},
		format     = &SYNTH_FORMAT,
		root_close = u64(len(tsrc)),
	}
	mp_out, dropped, mwerr := msgpack.write(&tdoc, .Compact, allocator = context.temp_allocator)
	testing.expect_value(t, mwerr, nil)
	testing.expect_value(t, msgpack.validate(mp_out, .Compact), nil)
	testing.expect(t, .Comment in dropped)
	testing.expect(t, .Tag not_in dropped)

	// Foreign `.Dates` document with empty `present == {}` must still convert `.Datetime` to Timestamp `ext -1`
	// and report `.Tag` dropped for non-datetime dates (e.g. `.Local_Date`), rather than bypassing via preorder plain.
	dsrc := transmute([]u8)string("2013-03-21T20:04:00Z2013-03-21")
	dnodes := [3]tape.Node {
		{lo = 0, n = 3, kind = .Array, role = .Value, spelling = 2},
		{lo = 0, n = 20, kind = .String, role = .Value, spelling = tape.date_bits(.Datetime)},
		{lo = 20, n = 10, kind = .String, role = .Value, spelling = tape.date_bits(.Local_Date)},
	}
	ddoc := tape.Document {
		src        = dsrc,
		nodes      = dnodes[:],
		flags      = {.Dates},
		format     = &SYNTH_FORMAT,
		root_close = u64(len(dsrc)),
	}
	dmp, ddrop, dwerr := msgpack.write(&ddoc, .Compact, allocator = context.temp_allocator)
	testing.expect_value(t, dwerr, nil)
	testing.expect(t, .Tag in ddrop)
	dback, dberr := msgpack.build(dmp, .Compact, allocator = context.temp_allocator)
	testing.expect_value(t, dberr, nil)
	testing.expect_value(t, tape.date_kind(&dback, 1), tape.Date_Kind.Datetime)
	ts_val, ts_ok := text_of(&dback, 1)
	testing.expect(t, ts_ok && ts_val == "2013-03-21T20:04:00Z")
	testing.expect_value(t, tape.date_kind(&dback, 2), tape.Date_Kind.None)
}

// Streamed MessagePack records (`records_scan` with `.Concatenated`, `.Elements`, `.Members`) slice only the
// record's bytes in `verbatim_item` rather than duplicating `doc.src[0:]` when `doc.root_close == len(doc.src)`.
@(test)
msgpack_records_scan_verbatim_slice_and_framing :: proc(t: ^testing.T) {
	testkit.deadline(t)

	whole_path := [1][]tape.Step{nil}
	dem, derr := tape.demand_of(whole_path[:], facts = true)
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dem)

	scan_and_write :: proc(t: ^testing.T, dem: ^tape.Demand, src: []u8, framing: tape.Framing, read_spec, write_spec: msgpack.Spec, want_parts: [][]u8, label: string) {
		r := msgpack.records_open(src, framing, read_spec)
		defer tape.destroy(&r)

		out_recs: [8]tape.Record
		docs: [8]tape.Document
		n := msgpack.records_scan(&r, dem, out_recs[:], docs[:])
		testing.expectf(t, r.err == nil && n == len(want_parts), "%s: err=%v n=%d want=%d", label, r.err, n, len(want_parts))
		for i in 0 ..< n {
			testing.expectf(t, out_recs[i].err == nil, "%s[%d]: rec err=%v", label, i, out_recs[i].err)
			d := docs[i]
			d.partial = nil // mirrors `exec_stream.eval_serial_batch` whole-record evaluation
			got, dropped, werr := msgpack.write(&d, write_spec)
			defer delete(got)
			testing.expectf(t, werr == nil && dropped == {}, "%s[%d]: werr=%v dropped=%v", label, i, werr, dropped)
			testing.expectf(t, bytes.equal(got, want_parts[i]), "%s[%d]: got=% x want=% x", label, i, got, want_parts[i])
		}
	}

	// 1. Concatenated fixints: `01 02 03` -> each record emits 1 byte.
	p_scalars := [?][]u8{{0x01}, {0x02}, {0x03}}
	scan_and_write(t, &dem, []u8{0x01, 0x02, 0x03}, .Concatenated, .Msgpack, .Msgpack, p_scalars[:], "concat-scalars")

	// 2. Multi-byte string/bin heads, fixext, ext8, and timestamp (`ext -1`).
	ext_src := testkit.hex("d9 02 68 69 c4 02 de ad d4 07 42 d6 ff 51 4b 67 b0 c7 01 09 aa")
	p_ext := [?][]u8{
		testkit.hex("d9 02 68 69"),
		testkit.hex("c4 02 de ad"),
		testkit.hex("d4 07 42"),
		testkit.hex("d6 ff 51 4b 67 b0"),
		testkit.hex("c7 01 09 aa"),
	}
	scan_and_write(t, &dem, ext_src, .Concatenated, .Msgpack, .Msgpack, p_ext[:], "concat-ext-ts")

	// 3. `msgpack:compact` re-encodes non-compact stream (`cc 01 cc 02` -> `01 02`) and preserves compact verbatim.
	p_compact := [?][]u8{{0x01}, {0x02}}
	scan_and_write(t, &dem, []u8{0xCC, 0x01, 0xCC, 0x02}, .Concatenated, .Msgpack, .Compact, p_compact[:], "concat-compact-reencode")
	scan_and_write(t, &dem, []u8{0x01, 0x02}, .Concatenated, .Compact, .Compact, p_compact[:], "concat-compact-verbatim")

	// 4. `.Elements` framing over array with ext and timestamp.
	elem_src := testkit.hex("93 01 d4 07 42 d6 ff 51 4b 67 b0")
	p_elem := [?][]u8{{0x01}, testkit.hex("d4 07 42"), testkit.hex("d6 ff 51 4b 67 b0")}
	scan_and_write(t, &dem, elem_src, .Elements, .Msgpack, .Msgpack, p_elem[:], "elements-framing")

	// 5. `.Members` framing over map ending in timestamp.
	mem_src := testkit.hex("82 a1 61 01 a1 62 d6 ff 51 4b 67 b0")
	p_mem := [?][]u8{{0x01}, testkit.hex("d6 ff 51 4b 67 b0")}
	scan_and_write(t, &dem, mem_src, .Members, .Msgpack, .Msgpack, p_mem[:], "members-framing")
}
