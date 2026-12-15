package cbor_tests

import "base:runtime"
import "core:bytes"
import encoding_json "core:encoding/json"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "stury:formats/cbor"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/schema/model"
import "stury:formats/msgpack"
import "stury:testkit"

// The CBOR writer: a document of any format is written as an item that reads back as the same values, in preferred
// form, and in the order of section 4.2.1 under the deterministic specs.

@(private = "file")
TEXTS := [?]string{
	`{"a":1,"bb":[true,false,null,-1,24,256,65536,4294967296,18446744073709551615,-9223372036854775808],"c":{"d":"é\n"},"e":[]}`,
	`[0.5,1.0,1e300,-0.0,100000.0,3.4028234663852886e38,1.1,5.960464477539063e-8]`,
	`[123456789012345678901234567890,-123456789012345678901234567890,18446744073709551616,-18446744073709551617]`,
	`"text"`,
	`{}`,
}

@(test)
json_documents_write_as_cbor_that_reads_back :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for src, k in TEXTS {
		doc, err := json.build(transmute([]u8)src)
		defer json.destroy(&doc)
		testing.expectf(t, err == nil, "%s: %v", src, err)
		for spec in cbor.Spec {
			item, _, werr := cbor.write(&doc, spec)
			defer delete(item)
			testing.expectf(t, werr == nil, "%d under %v: %v", k, spec, werr)
			testing.expectf(t, cbor.validate(item, spec) == nil, "%d under %v: %v: % x", k, spec, cbor.validate(item, spec), item)
			back, berr := cbor.build(item, spec)
			defer cbor.destroy(&back)
			testing.expectf(t, berr == nil, "%d: %v", k, berr)
			if spec == .Cbor || spec == .Preferred {
				testkit.values_agree(t, &doc, tape.ROOT, &back, tape.ROOT, {number_values = k != 2}, "cbor")
			}
		}
	}
}

@(test)
known_items_are_written_as_the_standard_spells_them :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for c, k in ([?]struct { json, hex: string, spec: cbor.Spec }{
		{`0`, "00", .Deterministic},
		{`[1,-1,23,24,255,256,65535,65536]`, "88 01 20 17 1818 18ff 190100 19ffff 1a00010000", .Deterministic},
		{`[1.5,1.1,100000.0,0.0]`, "84 f93e00 fb3ff199999999999a fa47c35000 f90000", .Deterministic},
		{`{"b":1,"aa":2,"a":3}`, "a3 6161 03 6162 01 626161 02", .Deterministic},
		{`123456789012345678901234567890`, "c2 4d 018ee90ff6c373e0ee4e3f0ad2", .Deterministic},
		{`-18446744073709551617`, "c3 49 010000000000000000", .Deterministic},
		// v1 compatibility items (`stury --to cbor .`).
		{`{"a":[1,-1,24,256,65536,4294967296,1.5,1e300],"b":"é","c":[true,false,null]}`, "a3 6161 88 01 20 1818 190100 1a00010000 1b0000000100000000 f93e00 fb7e37e43c8800759c 6162 62c3a9 6163 83f5f4f6", .Cbor},
		{`[{"a":1,"b":"x,y"},{"a":2.5,"b":"q\"r"},{"a":true,"b":null}]`, "83 a2 6161 01 6162 63782c79 a2 6161 f94100 6162 63712272 a2 6161 f5 6162 f6", .Cbor},
	}) {
		doc, err := json.build(transmute([]u8)c.json)
		defer json.destroy(&doc)
		testing.expect(t, err == nil)
		item, _, werr := cbor.write(&doc, c.spec)
		defer delete(item)
		testing.expectf(t, werr == nil && string(item) == string(testkit.hex(c.hex)), "case %d: %v % x", k, werr, item)
	}
}

@(test)
cbor_documents_keep_their_tags_and_bytes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// A tagged date-time, a tagged byte string and a 24-bit key map.
	items := [?][]u8{
		{0xC1, 0x1A, 0x51, 0x4B, 0x67, 0xB0},
		{0x82, 0xD8, 0x18, 0x43, 0x01, 0x02, 0x03, 0xC0, 0x74, '2', '0', '1', '3', '-', '0', '3', '-', '2', '1', 'T', '2', '0', ':', '0', '4', ':', '0', '0', 'Z'},
		{0xA1, 0x01, 0xF5},
		{0xC2, 0x49, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00},
	}
	for item, k in items {
		doc, err := cbor.build(item)
		defer cbor.destroy(&doc)
		testing.expectf(t, err == nil, "%d: %v", k, err)
		out, dropped, werr := cbor.write(&doc)
		defer delete(out)
		testing.expectf(t, werr == nil && string(out) == string(item) && dropped == {}, "%d: %v % x, want % x", k, werr, out, item)
	}
}

@(test)
a_number_with_no_cbor_spelling_is_refused :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc, _ := json.build(transmute([]u8)string(`[1.5e400]`))
	defer json.destroy(&doc)
	_, _, err := cbor.write(&doc)
	testing.expect(t, err != nil)
	doc2, _ := json.build(transmute([]u8)string(`{"a":1}`))
	defer json.destroy(&doc2)
	_, _, err = cbor.write(&doc2, .Cbor, {indent = 2})
	testing.expect(t, err != nil)
}

@(private = "file")
Mode :: enum u8 {
	Off,
	On,
}

@(private = "file")
Item :: struct {
	name:  string,
	n:     i64,
	big:   u64,
	f:     f64,
	ok:    bool,
	mode:  Mode,
	list:  []int,
	inner: struct {
		a: string `cbor:"b"`,
	},
	table: map[string]int,
	maybe: Maybe(int),
}

@(test)
a_marshalled_value_reads_back_as_cbor :: proc(t: ^testing.T) {
	testkit.deadline(t)
	context.allocator = context.temp_allocator
	v := Item{name = "x", n = -70000, big = max(u64), f = 0.1, ok = true, mode = .On, list = []int{1, 2, 3}, maybe = 5}
	v.inner.a = "in"
	v.table["k"] = 9
	item, err := cbor.marshal(&v)
	testing.expectf(t, err == nil, "%v", err)
	testing.expectf(t, cbor.validate(item) == nil, "% x", item)
	back: Item
	uerr := cbor.unmarshal(item, &back)
	testing.expectf(t, uerr == nil, "%v", uerr)
	testing.expectf(t, back.name == "x" && back.n == -70000 && back.big == max(u64) && back.f == 0.1 && back.ok && back.mode == .On, "%v", back)
	testing.expectf(t, len(back.list) == 3 && back.inner.a == "in" && back.table["k"] == 9 && back.maybe == 5, "%v", back)
}

@(test)
tokens_write_an_indefinite_item_and_refuse_a_malformed_one :: proc(t: ^testing.T) {
	testkit.deadline(t)
	w: cbor.Writer
	testing.expect(t, cbor.writer_start(&w) == nil)
	for step in ([?]struct{kind: tape.Token_Kind, text: string}{{.Object, ""}, {.Key, "a"}, {.Array, ""}, {.Number, "1"}, {.Number, "1.5"}, {.Close, ""}, {.Close, ""}}) {
		testing.expect(t, cbor.token(&w, step.kind, step.text) == nil)
	}
	testing.expect(t, cbor.token(&w, .Null) != nil)
	item, err := cbor.writer_end(&w)
	defer delete(item)
	want := []u8{0xBF, 0x61, 'a', 0x9F, 0x01, 0xF9, 0x3E, 0x00, 0xFF, 0xFF}
	testing.expectf(t, err == nil && string(item) == string(want), "% x %v", item, err)
}

@(test)
cbor_strict_specs_reencode_folded_numbers_and_refuse_dups :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Non-preferred CBOR folded numbers: small bignum, leading-zero bignum, indefinite bignum, indefinite decimal, indefinite bigfloat.
	cases := [?]struct {
		src:  []u8,
		want: []u8,
	}{
		{{0xC2, 0x41, 0x01}, {0x01}},
		{{0xC3, 0x41, 0x00}, {0x20}},
		{{0xC2, 0x4A, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00}, {0xC2, 0x49, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00}},
		{{0xC2, 0x5F, 0x42, 0x00, 0x01, 0x48, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xFF}, {0xC2, 0x49, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00}},
		{{0xC4, 0x9F, 0x21, 0x19, 0x6A, 0xB3, 0xFF}, {0xC4, 0x82, 0x21, 0x19, 0x6A, 0xB3}},
		{{0xC5, 0x9F, 0x21, 0x18, 0x03, 0xFF}, {0xC5, 0x82, 0x21, 0x03}},
	}
	for c, k in cases {
		doc, err := cbor.build(c.src, .Cbor)
		defer cbor.destroy(&doc)
		testing.expectf(t, err == nil, "case %d build: %v", k, err)
		for spec in ([?]cbor.Spec{.Preferred, .Deterministic, .Length_First}) {
			out, _, werr := cbor.write(&doc, spec)
			defer delete(out)
			testing.expectf(t, werr == nil && string(out) == string(c.want), "case %d %v: %v % x", k, spec, werr, out)
			testing.expectf(t, cbor.validate(out, spec) == nil, "case %d %v validate: %v", k, spec, cbor.validate(out, spec))
		}
	}

	// Duplicate map keys are refused under `.Deterministic` and `.Length_First`.
	dup_doc, derr := json.build(transmute([]u8)string(`{"a":1,"a":2}`), .Json, {dups = .All})
	defer json.destroy(&dup_doc)
	testing.expect(t, derr == nil)
	for spec in ([?]cbor.Spec{.Deterministic, .Length_First}) {
		_, _, werr := cbor.write(&dup_doc, spec)
		r, ok := werr.(cbor.Refused)
		testing.expectf(t, ok && r.why == .No_Spelling, "dup %v: %v", spec, werr)
	}

	// Oversized integer (> 4096 digits) is refused BEFORE sequence_take, leaving the token writer valid.
	big := make([]u8, 4097)
	defer delete(big)
	for &b in big {
		b = '9'
	}
	w: cbor.Writer
	testing.expect(t, cbor.writer_start(&w) == nil)
	testing.expect(t, cbor.token(&w, .Array) == nil)
	terr := cbor.token(&w, .Number, string(big))
	r, ok := terr.(cbor.Refused)
	testing.expectf(t, ok && r.why == .No_Spelling && r.node == 1, "big int: %v", terr)
	testing.expect(t, cbor.token(&w, .Number, "42") == nil)
	testing.expect(t, cbor.token(&w, .Close) == nil)
	out, eerr := cbor.writer_end(&w)
	defer delete(out)
	want_after := []u8{0x9F, 0x18, 42, 0xFF}
	testing.expectf(t, eerr == nil && string(out) == string(want_after), "after big int: %v % x", eerr, out)

	// `-0.0` preserves its sign bit in CBOR marshal (0xF9 0x80 0x00).
	neg_zero := -0.0
	nz, nzerr := cbor.marshal(&neg_zero, .Preferred)
	defer delete(nz)
	want_nz := []u8{0xF9, 0x80, 0x00}
	testing.expectf(t, nzerr == nil && string(nz) == string(want_nz), "neg zero: %v % x", nzerr, nz)

	// `verbatim_item` allowlist: `.Dropped` forces re-encode rather than raw `doc.src` copy.
	raw_dups := []u8{0xA2, 0x61, 'a', 0x01, 0x61, 'a', 0x02}
	ddoc, dderr := cbor.build(raw_dups, .Cbor, {dups = .Last})
	defer cbor.destroy(&ddoc)
	testing.expect(t, dderr == nil && .Dropped in ddoc.flags)
	dout, _, dwerr := cbor.write(&ddoc, .Cbor)
	defer delete(dout)
	want_dropped := []u8{0xA1, 0x61, 'a', 0x02}
	testing.expectf(t, dwerr == nil && string(dout) == string(want_dropped), "dropped flag: %v % x", dwerr, dout)
}

@(test)
toml_date_times_are_tagged_in_cbor :: proc(t: ^testing.T) {
	testkit.deadline(t)
	build_dates_doc :: proc(entries: [][3]string, kinds: []tape.Date_Kind) -> tape.Document {
		src := make([dynamic]u8, context.temp_allocator)
		nodes := make([dynamic]tape.Node, context.temp_allocator)
		append(&nodes, tape.Node{lo = 0, n = 1, kind = .Object, role = .Value})
		for e, i in entries {
			klo := u64(len(src))
			append(&src, e[0])
			append(&nodes, tape.Node{lo = klo, n = u32(len(e[0])), kind = .String, role = .Key})
			vlo := u64(len(src))
			append(&src, e[1])
			append(&nodes, tape.Node{lo = vlo, n = u32(len(e[1])), kind = .String, role = .Value, spelling = tape.date_bits(kinds[i])})
		}
		nodes[0].n = u32(len(nodes))
		nodes[0].spelling = u16(len(entries))
		return {
			src     = src[:],
			nodes   = nodes[:],
			present = {.Tag},
			flags   = {.Dates},
			format  = json.as(.Json),
		}
	}
	defer free_all(context.temp_allocator)

	entries1 := [?][3]string{
		{"a", "1979-05-27T07:32:00Z", ""},
		{"b", "1979-05-27", ""},
		{"c", "07:32:00", ""},
		{"d", "1979-05-27T07:32:00", ""},
	}
	kinds1 := [?]tape.Date_Kind{.Datetime, .Local_Date, .Local_Time, .Local_Datetime}
	doc := build_dates_doc(entries1[:], kinds1[:])
	item, dropped, werr := cbor.write(&doc)
	defer delete(item)
	want := "\xA4\x61a\xC0\x74" + "1979-05-27T07:32:00Z" + "\x61b\xD9\x03\xEC\x6A" + "1979-05-27" + "\x61c\x68" + "07:32:00" + "\x61d\x73" + "1979-05-27T07:32:00"
	testing.expectf(t, werr == nil && string(item) == want, "%v % x", werr, item)
	testing.expect(t, .Tag in dropped)

	// A text that holds only the types CBOR tags drops no tag.
	doc2 := build_dates_doc(entries1[:2], kinds1[:2])
	item2, dropped2, _ := cbor.write(&doc2)
	defer delete(item2)
	testing.expectf(t, .Tag not_in dropped2, "%v", dropped2)
	back, berr := cbor.build(item2)
	defer cbor.destroy(&back)
	testing.expect(t, berr == nil)

	// Non-CBOR `.Tag_Number` facts: compatible non-negative tag writes CBOR tag; negative or content-incompatible tag (0..5, 24) drops `.Tag_Number`.
	fsrc := transmute([]u8)string("1")
	fnodes := [?]tape.Node{{lo = 0, n = 1, kind = .Number, role = .Value}}
	pos_facts := [?]tape.Fact{{node = 0, kind = .Tag_Number, value_at = 42}}
	bad_facts := [?]tape.Fact{{node = 0, kind = .Tag_Number, value_at = 24}}
	neg_facts := [?]tape.Fact{{node = 0, kind = .Tag_Number, value_at = transmute(u32)i32(-1), marks = {.Negative}}}
	pos_doc := tape.Document{src = fsrc, nodes = fnodes[:], facts = pos_facts[:], present = {.Tag_Number}, format = json.as(.Json)}
	pos_out, pos_drop, pos_err := cbor.write(&pos_doc)
	defer delete(pos_out)
	testing.expectf(t, pos_err == nil && pos_drop == {} && string(pos_out) == "\xD8\x2A\x01" && cbor.validate(pos_out) == nil, "pos tag_number: %v %v % x", pos_err, pos_drop, pos_out)

	bad_doc := tape.Document{src = fsrc, nodes = fnodes[:], facts = bad_facts[:], present = {.Tag_Number}, format = json.as(.Json)}
	bad_out, bad_drop, bad_err := cbor.write(&bad_doc)
	defer delete(bad_out)
	testing.expectf(t, bad_err == nil && .Tag_Number in bad_drop && string(bad_out) == "\x01" && cbor.validate(bad_out) == nil, "incompatible tag 24 on number: %v %v % x", bad_err, bad_drop, bad_out)

	neg_doc := tape.Document{src = fsrc, nodes = fnodes[:], facts = neg_facts[:], present = {.Tag_Number}, format = json.as(.Json)}
	neg_out, neg_drop, neg_err := cbor.write(&neg_doc)
	defer delete(neg_out)
	testing.expectf(t, neg_err == nil && .Tag_Number in neg_drop && string(neg_out) == "\x01", "neg tag_number: %v %v % x", neg_err, neg_drop, neg_out)

	// MsgPack `ext 0` (`d4 00 05`) -> CBOR must drop tag 0 (requires RFC 3339 string, not bytes) and emit valid CBOR.
	mp_ext0 := []u8{0xd4, 0x00, 0x05}
	mp_doc, mp_err := msgpack.build(mp_ext0)
	defer msgpack.destroy(&mp_doc)
	testing.expect_value(t, mp_err, nil)
	mp_cbor, mp_drop, mp_werr := cbor.write(&mp_doc)
	defer delete(mp_cbor)
	testing.expectf(t, mp_werr == nil && .Tag_Number in mp_drop && cbor.validate(mp_cbor) == nil, "msgpack ext0->cbor: err=%v drop=%v val=%v out=% x", mp_werr, mp_drop, cbor.validate(mp_cbor), mp_cbor)

	// Foreign map with bool or float key refuses `.No_Spelling` instead of emitting invalid CBOR (`bad_key`).
	fk_src := transmute([]u8)string("1.5")
	for kn in ([?]tape.Node{{kind = .True, role = .Key}, {lo = 0, n = 3, kind = .Number, role = .Key}}) {
		fk_nodes := [?]tape.Node{
			{kind = .Object, role = .Value, n = 3, spelling = 1},
			kn,
			{lo = 0, n = 1, kind = .Number, role = .Value},
		}
		fk_doc := tape.Document{src = fk_src, nodes = fk_nodes[:], format = json.as(.Json)}
		for opts in ([?]cbor.Write_Options{{}, {sort_keys = true}}) {
			_, _, bk_err := cbor.write(&fk_doc, .Cbor, opts)
			ref, is_ref := bk_err.(cbor.Refused)
			testing.expectf(t, is_ref && ref.why == .No_Spelling, "foreign key %v->cbor (%v): got %v", kn.kind, opts, bk_err)
		}
	}
}

@(test)
a_tag_given_to_the_token_writer_is_written_with_its_value :: proc(t: ^testing.T) {
	testkit.deadline(t)
	w: cbor.Writer
	testing.expect(t, cbor.writer_start(&w) == nil)
	steps := [?]struct {
		has_tag: bool,
		tag:     u64,
		kind:    cbor.Token_Kind,
		text:    string,
	}{
		{false, 0, .Array, ""},
		{true, 0, .String, "2013-03-21T20:04:00Z"},
		{true, 1004, .String, "2013-03-21"},
		{true, 24, .String, "x"},
		{false, 0, .String, "y"},
		{false, 0, .Close, ""},
	}
	for s in steps {
		if s.has_tag {
			testing.expect(t, cbor.tag(&w, s.tag) == nil)
		}
		testing.expect(t, cbor.token(&w, s.kind, s.text) == nil)
	}
	item, err := cbor.writer_end(&w)
	defer delete(item)
	want := "\x9F\xC0\x74" + "2013-03-21T20:04:00Z" + "\xD9\x03\xEC\x6A" + "2013-03-21" + "\xD8\x18\x61x" + "\x61y\xFF"
	testing.expectf(t, err == nil && string(item) == want, "%v % x", err, item)
}

@(private = "file")
Event :: struct {
	at: time.Time,
}

@(test)
a_time_is_marshalled_as_a_tagged_date_time :: proc(t: ^testing.T) {
	testkit.deadline(t)
	event := Event{time.unix(1363896240, 0)}
	item, err := cbor.marshal(&event)
	defer delete(item)
	testing.expectf(t, err == nil && len(item) > 5 && item[0] == 0xBF && item[4] == 0xC0, "%v % x", err, item)
	back: Event
	testing.expect(t, cbor.unmarshal(item, &back) == nil && back.at == event.at)

	// `.Preferred` and `.Deterministic` marshal with definite-length containers and keep tag 0.
	for spec in ([?]cbor.Spec{.Preferred, .Deterministic, .Length_First}) {
		det, derr := cbor.marshal(&event, spec)
		defer delete(det)
		testing.expectf(t, derr == nil && len(det) > 5 && det[0] == 0xA1 && det[4] == 0xC0, "%v: %v % x", spec, derr, det)
		testing.expectf(t, cbor.validate(det, spec) == nil, "%v: %v", spec, cbor.validate(det, spec))
		back2: Event
		testing.expect(t, cbor.unmarshal(det, &back2, spec) == nil && back2.at == event.at)
		buf: bytes.Buffer
		defer bytes.buffer_destroy(&buf)
		serr := cbor.marshal_to(bytes.buffer_to_stream(&buf), &event, spec)
		testing.expectf(t, serr == nil && string(bytes.buffer_to_bytes(&buf)) == string(det), "%v marshal_to: %v", spec, serr)
	}
}

@(test)
appendix_a_items_write_and_read_back :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	table, _ := encoding_json.parse(transmute([]u8)APPENDIX_A, allocator = context.temp_allocator)
	written := 0
	for row in table.(encoding_json.Array) {
		text := row.(encoding_json.Object)["hex"].(encoding_json.String)
		if text == SIMPLE_24 {
			continue
		}
		doc, err := cbor.build(testkit.hex(text), .Cbor, allocator = context.temp_allocator)
		if err != nil {
			continue
		}
		for spec in cbor.Spec {
			item, _, werr := cbor.write(&doc, spec, allocator = context.temp_allocator)
			if werr != nil {
				// A simple value or a number with no spelling in the spec's keys is refused.
				continue
			}
			written += 1
			testing.expectf(t, cbor.validate(item, spec) == nil, "%s under %v: % x", text, spec, item)
			back, berr := cbor.build(item, spec, allocator = context.temp_allocator)
			if !testing.expectf(t, berr == nil, "%s under %v: %v", text, spec, berr) {
				continue
			}
			// A deterministic spec writes a map's members in the order of their keys.
			if spec == .Cbor || spec == .Preferred {
				testkit.values_agree(t, &doc, tape.ROOT, &back, tape.ROOT, {number_values = true, facts = {.Tag_Number}}, text)
			}
		}
	}
	testing.expect(t, written > 200)
}

@(test)
fixture_items_write_and_read_back :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	for name in ([?]string{"citm.cbor", "logs.cbor", "twitter.cbor"}) {
		src, err := os.read_entire_file_from_path(strings.concatenate({FIXTURES, name}, context.temp_allocator), context.temp_allocator)
		if err != nil {
			continue
		}
		doc, derr := cbor.build(src, .Cbor, allocator = context.temp_allocator)
		if !testing.expectf(t, derr == nil, "%s: %v", name, derr) {
			continue
		}
		item, _, werr := cbor.write(&doc, .Preferred, allocator = context.temp_allocator)
		if !testing.expectf(t, werr == nil, "%s: %v", name, werr) {
			continue
		}
		back, berr := cbor.build(item, .Preferred, allocator = context.temp_allocator)
		testing.expectf(t, berr == nil, "%s: %v", name, berr)
		testkit.values_agree(t, &doc, tape.ROOT, &back, tape.ROOT, {number_values = true, facts = {.Tag_Number}}, name)
	}
}

// The fixtures the benches read, where a checkout holds them.
@(private = "file")
FIXTURES :: #directory + "../../../../bench/fixtures/"

// A write into a sink that takes a few bytes at a time is the item a buffer holds, for any size of piece.
@(test)
a_write_in_pieces_is_the_same_item :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	table, _ := encoding_json.parse(transmute([]u8)APPENDIX_A, allocator = context.temp_allocator)
	for row in table.(encoding_json.Array) {
		text := row.(encoding_json.Object)["hex"].(encoding_json.String)
		if text == SIMPLE_24 {
			continue
		}
		doc, err := cbor.build(testkit.hex(text), .Cbor, allocator = context.temp_allocator)
		if err != nil {
			continue
		}
		want, _, werr := cbor.write(&doc, .Cbor, allocator = context.temp_allocator)
		if werr != nil {
			continue
		}
		for limit in ([?]int{1, 3, 7}) {
			c: testkit.Chunked
			defer testkit.chunked_destroy(&c)
			_, serr := cbor.write_to(testkit.chunked_sink(&c, limit), &doc)
			testing.expectf(t, serr == nil && string(c.taken[:]) == string(want), "%s in pieces of %d: %v % x", text, limit, serr, c.taken)
			// The tokens of the same document, written into a sink in pieces, are an item that reads as the values.
			w: cbor.Writer
			c2: testkit.Chunked
			defer testkit.chunked_destroy(&c2)
			testing.expect(t, cbor.writer_start(&w, {}, testkit.chunked_sink(&c2, limit), context.temp_allocator) == nil)
			// A float that is no number has no token.
			if cbor.put(&w, &doc) != nil {
				_, _ = cbor.writer_end(&w)
				continue
			}
			_, eerr := cbor.writer_end(&w)
			testing.expectf(t, eerr == nil, "%s: %v", text, eerr)
			_, berr := cbor.build(c2.taken[:], .Cbor, allocator = context.temp_allocator)
			testing.expectf(t, berr == nil, "%s: %v % x", text, berr, c2.taken)
		}
	}
}

@(test)
tabular_documents_write_header_keys_to_cbor :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Cell :: struct {
		kind: tape.Kind,
		text: string,
	}
	build_table_doc :: proc(headers: []string, rows: [][]Cell, dups := tape.Duplicates.Default, unique_keys := true) -> tape.Document {
		src := make([dynamic]u8, context.temp_allocator)
		nodes := make([dynamic]tape.Node, context.temp_allocator)
		append(&nodes, tape.Node{lo = 0, n = 1, kind = .Array, role = .Value})
		for row in rows {
			r_idx := len(nodes)
			append(&nodes, tape.Node{lo = u64(len(src)), n = 1, kind = .Object, role = .Value})
			for cell in row {
				lo := u64(len(src))
				append(&src, cell.text)
				append(&nodes, tape.Node{lo = lo, n = u32(len(cell.text)), kind = cell.kind, role = .Value})
			}
			nodes[r_idx].n = u32(len(nodes) - r_idx)
			nodes[r_idx].spelling = u16(len(row))
		}
		nodes[0].n = u32(len(nodes))
		nodes[0].spelling = u16(len(rows))
		keys := make([]tape.Node, len(headers), context.temp_allocator)
		for h, i in headers {
			lo := u64(len(src))
			append(&src, h)
			keys[i] = tape.Node{lo = lo, n = u32(len(h)), kind = .Plain, role = .Key}
		}
		tables := [1]tape.Table{{node = 0, keys_lo = 0, keys_n = u32(len(keys)), first_row = 1, unique_keys = b32(unique_keys)}}
		ext, eerr := tape.ext_make({format = tape.Tabular_Ext{tables = tables[:], keys = keys, dups = dups}}, context.temp_allocator)
		assert(eerr == nil)
		return {
			src    = src[:],
			nodes  = nodes[:],
			format = json.as(.Json),
			ext    = ext,
		}
	}
	defer free_all(context.temp_allocator)

	r0 := [?]Cell{{.Number, "1"}, {.String, "two"}}
	r1 := [?]Cell{{.Number, "3"}, {.String, "four"}}
	rows := [?][]Cell{r0[:], r1[:]}
	doc := build_table_doc({"b", "a"}, rows[:])
	for spec in cbor.Spec {
		item, _, werr := cbor.write(&doc, spec)
		defer delete(item)
		testing.expectf(t, werr == nil, "csv -> %v: %v", spec, werr)
		testing.expectf(t, cbor.validate(item, spec) == nil, "csv -> %v validate: %v", spec, cbor.validate(item, spec))
		back, berr := cbor.build(item, spec)
		defer cbor.destroy(&back)
		testing.expectf(t, berr == nil, "csv -> %v build: %v", spec, berr)
		as_json, _, jerr := json.write(&back)
		defer delete(as_json)
		want := `[{"a":"two","b":1},{"a":"four","b":3}]` if (spec == .Deterministic || spec == .Length_First) else `[{"b":1,"a":"two"},{"b":3,"a":"four"}]`
		testing.expectf(t, jerr == nil && string(as_json) == want, "csv -> %v: got %s, want %s", spec, as_json, want)
	}
	// Duplicate header dropped under `.Last` still produces a valid map count and keys.
	dr0 := [?]Cell{{.String, "1"}, {.String, "2"}, {.String, "3"}}
	drows := [?][]Cell{dr0[:]}
	dup_doc := build_table_doc({"a", "a", "b"}, drows[:], dups = .Last, unique_keys = false)
	dup_item, _, dwerr := cbor.write(&dup_doc, .Cbor)
	defer delete(dup_item)
	testing.expect_value(t, dwerr, nil)
	dup_back, dberr := cbor.build(dup_item)
	defer cbor.destroy(&dup_back)
	testing.expect_value(t, dberr, nil)
	dup_json, _, djerr := json.write(&dup_back)
	defer delete(dup_json)
	testing.expectf(t, djerr == nil && string(dup_json) == `[{"a":"2","b":"3"}]`, "dup csv -> cbor: %s (%v)", dup_json, djerr)
}

@(test)
msgpack_timestamp_to_cbor_does_not_drop_tag_number :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. MsgPack `ext -1` timestamp -> CBOR Tag 0 RFC 3339 with zero dropped facts.
	{
		mw: msgpack.Writer
		testing.expect_value(t, msgpack.writer_start(&mw, .Compact), nil)
		testing.expect_value(t, msgpack.token(&mw, .Object), nil)
		testing.expect_value(t, msgpack.token(&mw, .Key, "t32"), nil)
		testing.expect_value(t, msgpack.timestamp(&mw, 1_700_000_000, 0), nil)
		testing.expect_value(t, msgpack.token(&mw, .Key, "t64"), nil)
		testing.expect_value(t, msgpack.timestamp(&mw, 1_700_000_000, 500_000_000), nil)
		testing.expect_value(t, msgpack.token(&mw, .Close), nil)
		mbytes, merr := msgpack.writer_end(&mw)
		defer delete(mbytes)
		testing.expect_value(t, merr, nil)

		mdoc, mberr := msgpack.build(mbytes, .Compact)
		defer msgpack.destroy(&mdoc)
		testing.expect_value(t, mberr, nil)

		cbytes, drop, cwerr := cbor.write(&mdoc, .Preferred)
		defer delete(cbytes)
		testing.expectf(t, cwerr == nil && drop == {}, "msgpack ts->cbor: err=%v drop=%v", cwerr, drop)
		testing.expect_value(t, cbor.validate(cbytes, .Preferred), nil)

		cdoc, cberr := cbor.build(cbytes, .Preferred)
		defer cbor.destroy(&cdoc)
		testing.expect_value(t, cberr, nil)
		t32_n, ok32 := testkit.member_at(&cdoc, {"t32"})
		t64_n, ok64 := testkit.member_at(&cdoc, {"t64"})
		testing.expect(t, ok32 && ok64)
		testing.expect_value(t, testkit.scalar_text(&cdoc, t32_n), "2023-11-14T22:13:20Z")
		testing.expect_value(t, testkit.scalar_text(&cdoc, t64_n), "2023-11-14T22:13:20.5Z")
		f32 := tape.facts_of(&cdoc, t32_n)
		testing.expect(t, len(f32) == 1 && f32[0].kind == .Tag_Number)
		n32, n32_ok := tape.fact_number(&cdoc, f32[0])
		testing.expect(t, n32_ok && n32.bits == 0)
	}

	// 2. MsgPack doc with `ext -1` timestamp AND negative custom `ext -5` DOES report `.Tag_Number` for `ext -5`.
	{
		mw: msgpack.Writer
		testing.expect_value(t, msgpack.writer_start(&mw, .Compact), nil)
		testing.expect_value(t, msgpack.token(&mw, .Object), nil)
		testing.expect_value(t, msgpack.token(&mw, .Key, "ts"), nil)
		testing.expect_value(t, msgpack.timestamp(&mw, 1_700_000_000, 0), nil)
		testing.expect_value(t, msgpack.token(&mw, .Key, "neg"), nil)
		testing.expect_value(t, msgpack.ext(&mw, -5, {0xaa}), nil)
		testing.expect_value(t, msgpack.token(&mw, .Close), nil)
		mbytes, merr := msgpack.writer_end(&mw)
		defer delete(mbytes)
		testing.expect_value(t, merr, nil)

		mdoc, mberr := msgpack.build(mbytes, .Compact)
		defer msgpack.destroy(&mdoc)
		testing.expect_value(t, mberr, nil)

		cbytes, drop, cwerr := cbor.write(&mdoc, .Preferred)
		defer delete(cbytes)
		testing.expectf(t, cwerr == nil && drop == {.Tag_Number}, "msgpack ext-5->cbor: err=%v drop=%v", cwerr, drop)
		testing.expect_value(t, cbor.validate(cbytes, .Preferred), nil)
	}
}

@(test)
cbor_write_nil_format_and_token_nonfinite_floats :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// 1. `cbor.write` must not nil-deref when `doc.format == nil`.
	nodes := [1]tape.Node{{kind = .True, role = .Value}}
	nil_fmt_doc := tape.Document{nodes = nodes[:]}
	out, _, werr := cbor.write(&nil_fmt_doc, .Preferred)
	defer delete(out)
	testing.expectf(t, werr == nil && len(out) == 1 && out[0] == 0xF5, "nil format doc: %v % x", werr, out)

	// 2. `cbor.token` accepts `"NaN"`, `"Inf"`, `"+Inf"`, `"-Inf"` matching `msgpack.token` and `cbor.write`.
	w: cbor.Writer
	testing.expect_value(t, cbor.writer_start(&w), nil)
	testing.expect_value(t, cbor.token(&w, .Array), nil)
	testing.expect_value(t, cbor.token(&w, .Number, "NaN"), nil)
	testing.expect_value(t, cbor.token(&w, .Number, "Inf"), nil)
	testing.expect_value(t, cbor.token(&w, .Number, "+Inf"), nil)
	testing.expect_value(t, cbor.token(&w, .Number, "-Inf"), nil)
	testing.expect_value(t, cbor.token(&w, .Close), nil)
	item, eerr := cbor.writer_end(&w)
	defer delete(item)
	want := []u8{0x9F, 0xF9, 0x7E, 0x00, 0xF9, 0x7C, 0x00, 0xF9, 0x7C, 0x00, 0xF9, 0xFC, 0x00, 0xFF}
	testing.expectf(t, eerr == nil && string(item) == string(want), "cbor nonfinite tokens: err=%v got=% x", eerr, item)
	testing.expect_value(t, cbor.validate(item, .Cbor), nil)
}

// Negative zero (`"-0.0"`, `"-0"`, and wide zero `"-000...0"`) must never underflow `put_bignum` into `-1000000000`.
@(test)
negative_zero_encodes_as_float_not_corrupted_bignum :: proc(t: ^testing.T) {
	testkit.deadline(t)
	want_nz := []u8{0xF9, 0x80, 0x00}

	w: cbor.Writer
	testing.expect_value(t, cbor.writer_start(&w), nil)
	testing.expect_value(t, cbor.token(&w, .Number, "-0.0"), nil)
	item, err := cbor.writer_end(&w)
	defer delete(item)
	testing.expectf(t, err == nil && string(item) == string(want_nz), "token -0.0: err=%v got=% x", err, item)

	// A 20-digit negative zero node (`t.n >= 19`, `.Float(-0.0)`) hits `preorder_put_wide_number` -> `put_bignum`.
	// `put_bignum` must reject negative zero so it falls back to `-0.0` instead of emitting `-1000000000`.
	wide_nz := "-00000000000000000000"
	nodes := [1]tape.Node{{lo = 0, n = u32(len(wide_nz)), kind = .Number, role = .Value}}
	fmt_nz := tape.Format{
		name   = "test",
		number = proc "contextless" (_: []u8, _: tape.Node) -> cbor.Number {
			return {0x8000_0000_0000_0000, .Float}
		},
	}
	nz_doc := tape.Document{src = transmute([]u8)wide_nz, nodes = nodes[:], format = &fmt_nz}
	nz_out, _, nz_err := cbor.write(&nz_doc, .Preferred)
	defer delete(nz_out)
	testing.expectf(t, nz_err == nil && string(nz_out) == string(want_nz), "wide -0: err=%v got=% x", nz_err, nz_out)

	Raw_Num_Doc :: struct {
		n: model.Number_Text,
	}
	reg: model.Registry
	defer model.destroy(&reg)
	m, cerr := model.compile(&reg, Raw_Num_Doc)
	testing.expect_value(t, cerr, nil)
	defer model.destroy(&m)
	v := Raw_Num_Doc{n = {text = "-0.0"}}
	for spec in ([?]cbor.Spec{.Cbor, .Preferred}) {
		out, derr := cbor.dump(&m, &v, spec)
		defer delete(out)
		testing.expect_value(t, derr, nil)
		doc, berr := cbor.build(out, spec)
		defer cbor.destroy(&doc)
		testing.expect_value(t, berr, nil)
		nidx, found := testkit.member_at(&doc, {"n"})
		testing.expect(t, found)
		num, nok := cbor.node_number(&doc, nidx)
		testing.expectf(t, nok && num.kind == .Float && num.bits == 0x8000_0000_0000_0000, "dump %v -0.0: ok=%v num=%v", spec, nok, num)
	}
}

// `cbor.write` must preserve raw CBOR byte-string map keys (both definite and indefinite) instead of re-encoding
// their base64 `node_text` as byte-string payloads.
@(test)
cbor_write_preserves_raw_byte_string_map_keys :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for c in ([?]struct { label: string, src, want: []u8 }{
		// Definite `{ h'0102': 1 }`, indefinite `{ (_ h'01', h'02'): 1 }`, and tagged `{ h'0102': 32("x") }`.
		{"def", {0xA1, 0x42, 0x01, 0x02, 0x01}, {0xA1, 0x42, 0x01, 0x02, 0x01}},
		{"indef", {0xA1, 0x5F, 0x41, 0x01, 0x41, 0x02, 0xFF, 0x01}, {0xA1, 0x42, 0x01, 0x02, 0x01}},
		{"tagged", {0xA1, 0x42, 0x01, 0x02, 0xD8, 0x20, 0x61, 'x'}, {0xA1, 0x42, 0x01, 0x02, 0xD8, 0x20, 0x61, 'x'}},
	}) {
		doc, err := cbor.build(c.src, .Cbor)
		defer cbor.destroy(&doc)
		testing.expect_value(t, err, nil)
		out, _, werr := cbor.write(&doc, .Preferred)
		defer delete(out)
		testing.expectf(t, werr == nil && string(out) == string(c.want), "%s bstr key: err=%v got=% x want=% x", c.label, werr, out, c.want)
	}
}

// Writing a fact-free `cbor.scan` document containing a folded bignum/decimal under `.Cbor` must still emit its tag.
@(test)
scan_without_facts_writes_folded_number_with_tag :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// `{"n": 2(h'010000000000000000')}`
	src := []u8{0xA1, 0x61, 'n', 0xC2, 0x49, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00}
	p := [1]tape.Step{tape.Name("n")}
	dem, derr := cbor.demand_of([][]tape.Step{p[:]})
	testing.expect_value(t, derr, nil)
	defer cbor.destroy(&dem)

	sdoc, serr := cbor.scan(src, &dem, .Cbor)
	testing.expect_value(t, serr, nil)
	defer cbor.destroy(&sdoc)
	testing.expect_value(t, sdoc.present, tape.Facts{})

	nidx, pres, ok := cbor.answer(cbor.Reader{doc = &sdoc}, 0, 0)
	testing.expect(t, ok && pres == .Found)
	out, _, werr := cbor.write(&sdoc, .Cbor, {node = nidx})
	defer delete(out)
	want := []u8{0xC2, 0x49, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00}
	testing.expectf(t, werr == nil && string(out) == string(want), "scan bignum write: err=%v got=% x want=% x", werr, out, want)
}

// `write_sorted_plain` handles OOM gracefully without crashing when pushing nested object pairs, and `writer_drop` cleans up.
@(test)
sorted_plain_write_oom_and_writer_drop :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Nested object forces `pair_buf` allocation in `write_sorted_plain`.
	src := []u8{0xA1, 0x61, 'a', 0xA1, 0x61, 'b', 0x01}
	doc, err := cbor.build(src, .Cbor)
	defer cbor.destroy(&doc)
	testing.expect_value(t, err, nil)

	fail := testkit.Failing{backing = context.allocator, fail_at = 1, sticky = true}
	_, _, werr := cbor.write(&doc, .Deterministic, {}, testkit.failing_allocator(&fail))
	testing.expect_value(t, werr, cbor.Write_Error(runtime.Allocator_Error.Out_Of_Memory))

	// Direct coverage of `cbor.writer_drop` mid-stream and `nil_allocator` rejection in `writer_start`.
	w: cbor.Writer
	testing.expect_value(t, cbor.writer_start(&w), nil)
	testing.expect_value(t, cbor.token(&w, .Object), nil)
	testing.expect_value(t, cbor.tag(&w, 0), nil)
	testing.expect_value(t, cbor.token(&w, .Key, "k"), nil)
	cbor.writer_drop(&w)
	testing.expect_value(t, w.held, 0)
	w2: cbor.Writer
	testing.expect_value(t, cbor.writer_start(&w2, {}, {}, mem.nil_allocator()), cbor.Write_Error(runtime.Allocator_Error.Out_Of_Memory))
}

// Streamed CBOR records (`records_scan` with `.Concatenated`, `.Elements`, `.Members`) slice only the record's bytes in
// `verbatim_item` rather than duplicating `doc.src[0:]` when `doc.root_close == len(doc.src)`.
@(test)
cbor_records_scan_verbatim_slice_and_framing :: proc(t: ^testing.T) {
	testkit.deadline(t)

	whole_path := [1][]tape.Step{nil}
	dem, derr := cbor.demand_of(whole_path[:], facts = true)
	testing.expect_value(t, derr, nil)
	defer cbor.destroy(&dem)

	scan_and_write :: proc(t: ^testing.T, dem: ^tape.Demand, src: []u8, framing: tape.Framing, read_spec, write_spec: cbor.Spec, want_parts: [][]u8, label: string) {
		r := cbor.records_open(src, framing, read_spec)
		defer cbor.destroy(&r)

		out_recs: [8]tape.Record
		docs: [8]tape.Document
		n := cbor.records_scan(&r, dem, out_recs[:], docs[:])
		testing.expectf(t, r.err == nil && n == len(want_parts), "%s: err=%v n=%d want=%d", label, r.err, n, len(want_parts))
		for i in 0 ..< n {
			testing.expectf(t, out_recs[i].err == nil, "%s[%d]: rec err=%v", label, i, out_recs[i].err)
			d := docs[i]
			d.partial = nil // mirrors `exec_stream.eval_serial_batch` whole-record evaluation
			got, dropped, werr := cbor.write(&d, write_spec)
			defer delete(got)
			testing.expectf(t, werr == nil && dropped == {}, "%s[%d]: werr=%v dropped=%v", label, i, werr, dropped)
			testing.expectf(t, bytes.equal(got, want_parts[i]), "%s[%d]: got=% x want=% x", label, i, got, want_parts[i])
		}
	}

	// 1. Concatenated scalars: `01 02 03` -> each record emits its single byte, never `01 02 03` on the last record.
	p_scalars := [?][]u8{{0x01}, {0x02}, {0x03}}
	scan_and_write(t, &dem, []u8{0x01, 0x02, 0x03}, .Concatenated, .Cbor, .Cbor, p_scalars[:], "concat-scalars")

	// 2. Tagged CBOR stream: tag 1, self-describing CBOR BOM (55799 = D9 D9 F7), folded bignum (tag 2), indefinite string, indefinite array.
	tagged_src := testkit.hex("c1 01 d9 d9 f7 62 6f 6b c2 49 010000000000000000 7f 61 61 61 62 ff 9f 01 02 ff")
	p_tagged := [?][]u8{
		testkit.hex("c1 01"),
		testkit.hex("d9 d9 f7 62 6f 6b"),
		testkit.hex("c2 49 010000000000000000"),
		testkit.hex("7f 61 61 61 62 ff"),
		testkit.hex("9f 01 02 ff"),
	}
	scan_and_write(t, &dem, tagged_src, .Concatenated, .Cbor, .Cbor, p_tagged[:], "concat-tagged-indef")

	// 3. `cbor:preferred` re-encodes non-preferred stream (`18 01 18 02` -> `01 02`), and preserves preferred verbatim.
	p_pref := [?][]u8{{0x01}, {0x02}}
	scan_and_write(t, &dem, []u8{0x18, 0x01, 0x18, 0x02}, .Concatenated, .Cbor, .Preferred, p_pref[:], "concat-preferred-reencode")
	scan_and_write(t, &dem, []u8{0x01, 0x02}, .Concatenated, .Preferred, .Preferred, p_pref[:], "concat-preferred-verbatim")

	// 4. `.Elements` framing over definite and tagged arrays.
	elem_src := testkit.hex("83 01 c1 02 62 68 69")
	p_elem := [?][]u8{{0x01}, {0xC1, 0x02}, {0x62, 'h', 'i'}}
	scan_and_write(t, &dem, elem_src, .Elements, .Cbor, .Cbor, p_elem[:], "elements-framing")

	// 5. `.Members` framing over maps (last member ends at `len(src)`).
	mem_src := testkit.hex("a2 61 61 01 61 62 c1 02")
	p_mem := [?][]u8{{0x01}, {0xC1, 0x02}}
	scan_and_write(t, &dem, mem_src, .Members, .Cbor, .Cbor, p_mem[:], "members-framing")
}
