package msgpack_tests

import "core:testing"
import "stury:lib/core/tape"
import "stury:formats/msgpack"
import "stury:testkit"

// Standalone caller tests importing `stury:msgpack` alone: validate, build, find, scan, facts
// (ext and timestamp), records, pieces, parallel runner builds, and fault reporting.

// {"name": "stury", "tags": ["a", "b"], "size": 12, "when": ts(1363896240), "raw": ext(42, 0xdeadbeef)}
@(private = "file")
SRC := []u8 {
	0x85,
	0xa4, 'n', 'a', 'm', 'e', 0xa5, 's', 't', 'u', 'r', 'y',
	0xa4, 't', 'a', 'g', 's', 0x92, 0xa1, 'a', 0xa1, 'b',
	0xa4, 's', 'i', 'z', 'e', 0x0c,
	0xa4, 'w', 'h', 'e', 'n', 0xd6, 0xff, 0x51, 0x4b, 0x67, 0xb0,
	0xa3, 'r', 'a', 'w', 0xd6, 42, 0xde, 0xad, 0xbe, 0xef,
}

@(test)
msgpack_alone_serves_a_program :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testing.expect_value(t, msgpack.validate(SRC), nil)
	doc, err := msgpack.build(SRC)
	defer msgpack.destroy(&doc)
	testing.expect_value(t, err, nil)

	r := msgpack.Reader{&doc, nil}
	at, p := msgpack.member(r, msgpack.ROOT, "name")
	buf: [48]u8
	name, ok := msgpack.node_text(&doc, at, buf[:])
	testing.expect(t, p == .Found && ok && name == "stury")

	tags, _ := msgpack.member(r, msgpack.ROOT, "tags")
	n, _, _ := msgpack.length(r, tags, context.allocator)
	testing.expect_value(t, n, 2)

	when_at, _ := msgpack.member(r, msgpack.ROOT, "when")
	raw_at, _ := msgpack.member(r, msgpack.ROOT, "raw")
	ts_text, ts_ok := msgpack.node_text(&doc, when_at, buf[:])
	testing.expectf(t, ts_ok && ts_text == "2013-03-21T20:04:00Z", "when = %q (%v)", ts_text, ts_ok)
	testing.expect(t, .Dates in doc.flags && msgpack.date_kind(&doc, when_at) == .Datetime && msgpack.date_kind(&doc, raw_at) == .None)
	testing.expect(t, .Tag in doc.present && .Tag_Number in doc.present)
	testing.expect_value(t, len(msgpack.facts_of(&doc, when_at)), 1)
	raw_bytes := msgpack.span_bytes(&doc, doc.nodes[raw_at].lo, doc.nodes[raw_at].n)
	testing.expect_value(t, string(raw_bytes), "\xde\xad\xbe\xef")

	testing.expect_value(t, len(doc.facts), 2)
	tag_vals: [2]i64
	for f in doc.facts {
		num, is_num := msgpack.fact_number(&doc, f)
		testing.expect(t, is_num && f.kind == .Tag_Number)
		tag_vals[0 if f.node == when_at else 1] = i64(num.bits)
	}
	testing.expect_value(t, tag_vals, [2]i64{-1, 42})
}

@(test)
msgpack_alone_finds_and_scans :: proc(t: ^testing.T) {
	testkit.deadline(t)
	buf: [16]u8
	a, ferr := msgpack.find(SRC, []msgpack.Step{msgpack.Name("size")})
	size, is_number := msgpack.node_number(msgpack.as(.Msgpack), SRC, msgpack.answer_node(a))
	testing.expect(t, ferr == nil && a.outcome == .Found && is_number && size == msgpack.Number{12, .Int})

	d, derr := msgpack.demand_of({{msgpack.Name("tags"), msgpack.Index(-1)}})
	defer msgpack.destroy(&d)
	s, serr := msgpack.scan(SRC, &d)
	defer msgpack.destroy(&s)
	last, lp, has := msgpack.answer({&s, nil}, 0, 0)
	text, _ := msgpack.node_text(&s, last, buf[:])
	testing.expect(t, derr == nil && serr == nil && has && lp == .Found && text == "b")
}

@(test)
msgpack_alone_reads_records_and_pieces :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Three items concatenated, last cut short.
	seq := []u8{0x01, 0x92, 0x02, 0x03, 0xa1}
	records := msgpack.records_open(seq)
	out: [8]msgpack.Record
	testing.expect_value(t, msgpack.records_validate(&records, out[:]), 0)
	testing.expect_value(t, records.index, 2)
	_, truncated := records.err.(msgpack.Fault)
	testing.expect(t, truncated)

	pieces := msgpack.Pieces{allocator = context.allocator}
	defer msgpack.destroy(&pieces)
	opts := msgpack.Options{pieces = &pieces}
	for from := 0; from < len(SRC); from += 9 {
		to := min(from + 9, len(SRC))
		pieces.last = to == len(SRC)
		testing.expect_value(t, msgpack.validate(SRC[:to], .Msgpack, opts), nil)
	}
	testing.expect(t, !pieces.more)
}

@(test)
msgpack_alone_builds_on_a_runner :: proc(t: ^testing.T) {
	testkit.deadline(t)
	runner := testkit.serial_runner(3)
	opts := msgpack.Options{runner = &runner}
	items := make([dynamic]u8, context.temp_allocator)
	defer free_all(context.temp_allocator)
	append(&items, 0xdc, 0x00, 200)
	for k in 0 ..< 200 {
		append(&items, 0x92, 0xcc, u8(k), 0xa1, 'x')
	}
	doc, err := msgpack.build(items[:], .Msgpack, opts)
	defer msgpack.destroy(&doc)
	testing.expect_value(t, err, nil)
	r := msgpack.Reader{&doc, nil}
	n, _, _ := msgpack.length(r, msgpack.ROOT, context.allocator)
	testing.expect_value(t, n, 200)
}

@(test)
msgpack_alone_tells_a_fault_from_an_answer :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := []u8{0x92, 0x0a, 0x01, 0x02}
	_, bad := msgpack.build(src)
	fault, faulted := bad.(msgpack.Fault)
	testing.expect(t, faulted && fault.kind == .Bad_Char && fault.at == 3)
	msg: [64]u8
	testing.expect_value(t, msgpack.error_message(msg[:], bad, src), "byte 3: Trailing bytes after the item")
	_, other := msgpack.build(src, .Msgpack, {format = tape.Dsv_Options{}})
	testing.expect_value(t, other, msgpack.Error(msgpack.Bad_Option{"format"}))
	_, refused := msgpack.find(SRC, []msgpack.Step{msgpack.Name("size")}, .Msgpack, {}, {dups = .Refuse})
	option, is_option := refused.(msgpack.Bad_Option)
	testing.expect(t, is_option && option.option == "dups")
}

@(test)
find_slice_after_zero_len_ext_and_long_bin_key :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Array of 10 elements (> FIND_WALK_IN = 8 so negative Slice replays):
	// elements 0..7 = 0, element 8 = 0-length ext (c7 00 05), element 9 = {"x": 42}.
	// `[Slice{-1}, Name("x")]` must resolve element 9 (42) even though element 8's empty payload ends at element 9's start;
	// `[Slice{-2}, Name("x")]` hits element 8 first (`.Wrong_Kind` `.Bytes`).
	arr := make([dynamic]u8, context.temp_allocator)
	append(&arr, 0x9a) // fixarray of 10
	for _ in 0 ..< 8 {
		append(&arr, 0x00)
	}
	append(&arr, 0xc7, 0x00, 0x05) // 0-length ext type 5
	append(&arr, 0x81, 0xa1, 'x', 42) // {"x": 42}
	ans, err := msgpack.find(arr[:], []msgpack.Step{msgpack.Slice{lo = -1}, msgpack.Name("x")}, .Compact, {}, {}, context.temp_allocator)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, ans.outcome, msgpack.Presence.Found)
	num, nok := msgpack.node_number(msgpack.as(.Compact), arr[:], msgpack.answer_node(ans))
	testing.expect(t, nok && num.kind == .Int && num.bits == 42)

	ans2, err2 := msgpack.find(arr[:], []msgpack.Step{msgpack.Slice{lo = -2}, msgpack.Name("x")}, .Compact, {}, {}, context.temp_allocator)
	testing.expect_value(t, err2, nil)
	testing.expect_value(t, ans2.outcome, msgpack.Presence.Wrong_Kind)
	testing.expect_value(t, ans2.kind, msgpack.Kind.Bytes)

	// Long binary map key (> 36 bytes) exercises multi-chunk base64 decoding in `text_next`.
	raw_key: [50]u8
	for i in 0 ..< len(raw_key) {
		raw_key[i] = u8(i * 5 + 3)
	}
	mp := make([dynamic]u8, context.temp_allocator)
	append(&mp, 0x81, 0xc4, u8(len(raw_key)))
	append(&mp, ..raw_key[:])
	append(&mp, 0x07)
	doc, berr := msgpack.build(mp[:], .Compact, {}, context.temp_allocator)
	testing.expect_value(t, berr, nil)
	buf: [128]u8
	ktxt, kok := msgpack.node_text(&doc, 1, buf[:])
	testing.expect(t, kok && len(ktxt) == ((len(raw_key) + 2) / 3) * 4)
	val, vp := msgpack.member({&doc, nil}, msgpack.ROOT, ktxt)
	testing.expect_value(t, vp, msgpack.Presence.Found)
	vn, vnok := msgpack.node_number(&doc, val)
	testing.expect(t, vnok && vn.bits == 7)
}
