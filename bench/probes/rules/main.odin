package rules_probe

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import bench "bench:harness"
import "stury:lib/base/regex"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

// Format-free `lib/schema/rules` benchmark probe (zero format imports, zero leaks).

@(private = "file")
fail :: proc(msg: string) -> ! {
	fmt.eprintln(msg)
	os.exit(1)
}

// ---------------------------------------------------------------------------
// Minimal format-free mock tape format and document builder for value_hash_eq
// ---------------------------------------------------------------------------

@(rodata)
MOCK_FMT := tape.Format {
	name      = "mock",
	caps      = {.Json_Numbers},
	dups      = .Last,
	bounds    = mock_bounds,
	decode    = mock_decode,
	room      = mock_room,
	number    = mock_number,
	same_text = mock_same,
	key_hash  = mock_hash,
}

mock_bounds :: proc "contextless" (_: []u8, t: tape.Token) -> (u8, u8) {
	if t.spelling & tape.SPELLING_QUOTED != 0 { return 1, 1 }
	return 0, 0
}

mock_room :: proc "contextless" (_: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	return int(t.n)
}

mock_decode :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
	raw := src[t.lo:][:t.n]
	if t.spelling & tape.SPELLING_DECODE != 0 {
		if len(buf) < len(raw) { return "", false }
		copy(buf, raw)
		return string(buf[:len(raw)]), true
	}
	return string(raw), true
}

mock_number :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	n, ok := spell.number_strict(src, t.lo, t.lo + u64(t.n))
	return n if ok else {}
}

mock_same :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	return t.n == o.n && string(src[t.lo:][:t.n]) == string(other[o.lo:][:o.n])
}

mock_hash :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 {
	return tape.text_hash(src[t.lo:][:t.n], seed)
}

Doc_Store :: struct {
	src:    [dynamic]u8,
	nodes:  [dynamic]tape.Node,
	counts: [dynamic]tape.Child_Count,
	doc:    tape.Document,
}

doc_store_destroy :: proc(ds: ^Doc_Store) {
	delete(ds.src)
	delete(ds.nodes)
	delete(ds.counts)
}

doc_open :: proc(ds: ^Doc_Store, kind: tape.Kind) -> tape.Node_Index {
	lo := u64(len(ds.src))
	append(&ds.src, u8('{') if kind == .Object else u8('['))
	idx := tape.Node_Index(len(ds.nodes))
	append(&ds.nodes, tape.Node{lo = lo, n = 1, kind = kind, role = .Value})
	return idx
}

doc_close :: proc(ds: ^Doc_Store, open_idx: tape.Node_Index, children: int, kind: tape.Kind) {
	append(&ds.src, u8('}') if kind == .Object else u8(']'))
	ds.nodes[open_idx].n = u32(len(ds.nodes)) - u32(open_idx)
	ds.nodes[open_idx].spelling = u16(min(children, int(tape.MAX_CHILDREN)))
	if children >= int(tape.MAX_CHILDREN) {
		append(&ds.counts, tape.Child_Count{node = open_idx, count = u32(children)})
	}
}

doc_quoted :: proc(ds: ^Doc_Store, role: tape.Role, text: string) -> tape.Node_Index {
	append(&ds.src, '"')
	lo := u64(len(ds.src))
	append(&ds.src, text)
	append(&ds.src, '"')
	idx := tape.Node_Index(len(ds.nodes))
	append(&ds.nodes, tape.Node{lo = lo, n = u32(len(text)), kind = .String, role = role, spelling = tape.SPELLING_QUOTED})
	return idx
}

doc_num :: proc(ds: ^Doc_Store, text: string, has_point := false) -> tape.Node_Index {
	lo := u64(len(ds.src))
	append(&ds.src, text)
	idx := tape.Node_Index(len(ds.nodes))
	sp := tape.NUMBER_POINT if has_point else u16(0)
	append(&ds.nodes, tape.Node{lo = lo, n = u32(len(text)), kind = .Number, role = .Value, spelling = sp})
	return idx
}

doc_bool :: proc(ds: ^Doc_Store, v: bool) -> tape.Node_Index {
	s := "true" if v else "false"
	lo := u64(len(ds.src))
	append(&ds.src, s)
	idx := tape.Node_Index(len(ds.nodes))
	append(&ds.nodes, tape.Node{lo = lo, n = u32(len(s)), kind = .True if v else .False, role = .Value})
	return idx
}

doc_finalize :: proc(ds: ^Doc_Store) {
	ds.doc = tape.Document {
		src        = ds.src[:],
		nodes      = ds.nodes[:],
		counts     = ds.counts[:],
		format     = &MOCK_FMT,
		root_close = u64(len(ds.src)),
	}
}

// ---------------------------------------------------------------------------
// Fixture datasets & probe state
// ---------------------------------------------------------------------------

Dec_Pair :: struct {
	x, y: string,
}

@(rodata)
DECIMAL_PAIRS := [?]Dec_Pair{
	// Common small u64 divisors
	{"0.3", "0.1"},
	{"0.35", "0.1"},
	{"123456.75", "0.25"},
	{"999999999.00", "3"},
	{"-42000.50", "0.5"},
	{"1234567890123456789012345", "5"},
	{"1e400", "0.25"},
	// u128 divisors (10..19 digits)
	{"2469135780246913578", "1234567890123456789"},
	{"2469135780246913579", "1234567890123456789"},
	{"9876543210987654320", "1234567890123456789"},
	// long_multiple_of (>19 digits)
	{"24691357802469135780246913578", "12345678901234567890123456789"},
	{"24691357802469135780246913579", "12345678901234567890123456789"},
	// Wide exponents (30/31/38 digits)
	{"1e1000000", "1e-1000000"},
	{"10e999999999999999999999999999999", "1e1000000000000000000000000000000"},
	{"21e-999999999999999999999999999999", "2e-999999999999999999999999999998"},
	{"1e10000000000000000000000000000000000000", "5"},
}

@(rodata)
ASCII_FORMATS := [?]struct { f: rules.String_Format, s: string }{
	{.Hostname, "api-v2.eu-west-1.example.com"},
	{.Hostname, "sub-123.internal.service.local"},
	{.Hostname, "-invalid-leading-hyphen.example.com"},
	{.Email, "billing.ops+alerts@eu-west.example.com"},
	{.Email, `"quoted user"@example.org`},
	{.Email, "bad..dots@example.com"},
	{.Ipv4, "192.168.100.42"},
	{.Ipv4, "10.0.0.1"},
	{.Ipv4, "256.1.2.3"},
	{.Ipv6, "2001:0db8:85a3:0000:0000:8a2e:0370:7334"},
	{.Ipv6, "::ffff:192.0.2.128"},
	{.Ipv6, "2001::db8::1"},
	{.Date_Time, "2026-11-29T23:59:59.123456Z"},
	{.Date_Time, "2024-02-29T00:59:60+01:00"},
	{.Date_Time, "2023-02-29T12:00:00Z"},
	{.Uuid, "550e8400-e29b-41d4-a716-446655440000"},
	{.Uuid, "550e8400-e29b-41d4-a716-44665544000g"},
	{.Json_Pointer, "/spec/containers/0/env~1path/a~0b"},
	{.Json_Pointer, "/bad~2escape"},
}

@(rodata)
IDNA_FORMATS := [?]struct { f: rules.String_Format, s: string }{
	{.Idn_Hostname, "api.example.com"},
	{.Idn_Hostname, "bücher.example"},
	{.Idn_Hostname, "xn--bcher-kva.example"},
	{.Idn_Hostname, "日本語.jp"},
	{.Idn_Hostname, "a\u30FB漢.example"},
	{.Idn_Hostname, "l\u00B7l.example"},
	{.Idn_Hostname, "abc.\u05D0\u05D1"},
	{.Idn_Hostname, "\u0627\u0660\u0661.example"},
	{.Idn_Hostname, "ab--cd.example"},
	{.Idn_Hostname, "a\u05D0.example"},
	{.Idn_Email, "üser.name@bücher.example"},
	{.Idn_Email, "ops@日本語.jp"},
	{.Idn_Email, "admin@xn--bcher-kva.example"},
	{.Idn_Email, "bad\u0085user@example.com"},
}

@(rodata)
URI_FORMATS := [?]struct { f: rules.String_Format, s: string }{
	{.Uri, "https://user:pass@api.example.com:8443/v2/items/42?filter=active&page=3#top"},
	{.Uri, "http://[2001:db8::1]:8080/healthz"},
	{.Uri, "http://[v1.fe80::a+en1]/status"},
	{.Uri, "/not-absolute/path"},
	{.Iri, "https://bücher.example/über/straße?q=日本語&p=\uE000"},
	{.Iri, "https://example.com/\uE000/bad-private-in-path"},
	{.Uri_Template, "https://api.example.com/{version}/repos/{owner}/{repo}/issues{?state,labels,per_page}"},
	{.Uri_Template, "https://example.com/{+path:16}/{list*}/{a%20b.c}"},
	{.Uri_Template, "https://example.com/{var:0}"},
	{.Uri_Template, "{a:4294967297}"},
}

@(rodata)
WIDE_DECIMALS := [?][2]string{
	{"10e999999999999999999999999999999", "1e1000000000000000000000000000000"},
	{"0.1e1000000000000000000000000000000000000", "1e999999999999999999999999999999999999"},
	{"10e99999999999999999999999999999999999999999999999999", "1e100000000000000000000000000000000000000000000000000"},
}

Probe_Data :: struct {
	arena:       mem.Dynamic_Arena,
	alloc:       mem.Allocator,
	scratch:     regex.Scratch,
	leaf_fast:   rules.Leaf,
	leaf_dec:    rules.Leaf,
	leaf_whole:  rules.Leaf,
	leaf_str:    rules.Leaf,
	leaf_enum:   rules.Leaf,
	long_str_ok: string,
	long_str_no: string,
	doc_a:       Doc_Store,
	doc_b:       Doc_Store,
	prog_root:   rules.Value,
	bytes_dec:   int,
	bytes_leaf:  int,
	bytes_val:   int,
	bytes_ascii: int,
	bytes_idna:  int,
	bytes_uri:   int,
}

build_nested_doc :: proc(ds: ^Doc_Store, records: int, reverse_keys: bool) {
	services := [4]string{"edge-router-eu", "telemetry-v2", "billing-ledger", "search-coord"}
	nbuf: [32]u8 = ---
	root := doc_open(ds, .Array)
	for i in 0 ..< records {
		obj := doc_open(ds, .Object)
		if !reverse_keys {
			doc_quoted(ds, .Key, "id"); append(&ds.src, ':'); doc_num(ds, fmt.bprintf(nbuf[:], "%d", 1000 + i)); append(&ds.src, ',')
			doc_quoted(ds, .Key, "service"); append(&ds.src, ':'); doc_quoted(ds, .Value, services[i & 3]); append(&ds.src, ',')
			doc_quoted(ds, .Key, "latency"); append(&ds.src, ':'); doc_num(ds, fmt.bprintf(nbuf[:], "%d.%02d", 1 + (i % 50), (i * 7) % 100), true); append(&ds.src, ',')
			doc_quoted(ds, .Key, "ok"); append(&ds.src, ':'); doc_bool(ds, (i & 1) == 0); append(&ds.src, ',')
			doc_quoted(ds, .Key, "tags"); append(&ds.src, ':')
			arr := doc_open(ds, .Array)
			doc_quoted(ds, .Value, "prod"); append(&ds.src, ',')
			doc_quoted(ds, .Value, "v2")
			doc_close(ds, arr, 2, .Array)
		} else {
			doc_quoted(ds, .Key, "tags"); append(&ds.src, ':')
			arr := doc_open(ds, .Array)
			doc_quoted(ds, .Value, "prod"); append(&ds.src, ',')
			doc_quoted(ds, .Value, "v2")
			doc_close(ds, arr, 2, .Array); append(&ds.src, ',')
			doc_quoted(ds, .Key, "ok"); append(&ds.src, ':'); doc_bool(ds, (i & 1) == 0); append(&ds.src, ',')
			doc_quoted(ds, .Key, "latency"); append(&ds.src, ':'); doc_num(ds, fmt.bprintf(nbuf[:], "%d.%02d0", 1 + (i % 50), (i * 7) % 100), true); append(&ds.src, ',')
			doc_quoted(ds, .Key, "service"); append(&ds.src, ':'); doc_quoted(ds, .Value, services[i & 3]); append(&ds.src, ',')
			doc_quoted(ds, .Key, "id"); append(&ds.src, ':'); doc_num(ds, fmt.bprintf(nbuf[:], "%d.0", 1000 + i), true)
		}
		doc_close(ds, obj, 5, .Object)
		if i + 1 < records { append(&ds.src, ',') }
	}
	doc_close(ds, root, records, .Array)
	doc_finalize(ds)
}

// ---------------------------------------------------------------------------
// 6 benchmark cases
// ---------------------------------------------------------------------------

bench_decimal_multiple :: proc(_: ^Probe_Data) -> u64 {
	sum: u64
	for _ in 0 ..< 32 {
		for p in DECIMAL_PAIRS {
			dx := spell.decimal_parse(p.x)
			dy := spell.decimal_parse(p.y)
			m, ex := spell.decimal_multiple_of(dx, dy)
			cmp := spell.decimal_compare(dx, dy)
			sum = sum * 31 + (u64(1) if m else 0) + (u64(2) if ex else 0) + u64(cmp + 2)
		}
	}
	return sum | 1
}

bench_leaf_multiple :: proc(d: ^Probe_Data) -> u64 {
	sum: u64
	texts := [?]struct { s: string, v: i64 }{
		{"0", 0}, {"5", 5}, {"7", 7}, {"10", 10}, {"-15", -15}, {"250", 250}, {"999", 999}, {"4096", 4096},
		{"1000000", 1000000}, {"-9223372036854775808", min(i64)}, {"9223372036854775805", 9223372036854775805},
	}
	for _ in 0 ..< 32 {
		for t in texts {
			f := rules.judge_number(&d.leaf_whole, t.s, t.v)
			sum = sum * 31 + transmute(u64)f + 1
		}
	}
	return sum | 1
}

bench_leaf_judge :: proc(d: ^Probe_Data) -> u64 {
	sum: u64
	num_texts := [?]struct { s: string, v: i64 }{
		{"10", 10}, {"250", 250}, {"999", 999}, {"1001", 1001}, {"-5", -5},
	}
	dec_texts := [?]string{"0.25", "12.50", "99.75", "100.1", "0.33"}
	str_texts := [?]string{"api-v2.example.com", "svc-01.eu.local", "x", "INVALID_HOST!", "edge-node-42.prod.net"}

	for _ in 0 ..< 32 {
		for nt in num_texts {
			f := rules.judge_number(&d.leaf_fast, nt.s, nt.v)
			sum = sum * 31 + transmute(u64)f + 1
		}
		for dt in dec_texts {
			f := rules.judge_number(&d.leaf_dec, dt, nil)
			sum = sum * 31 + transmute(u64)f + 3
		}
		for st in str_texts {
			f, err := rules.judge_string(&d.leaf_str, st, &d.scratch)
			if err.kind != .None { fail("judge_string unexpected regex error") }
			sum = sum * 31 + transmute(u64)f + 5
		}
		sum = sum * 31 + (u64(7) if rules.enum_has(&d.leaf_enum, .String, "edge-router-eu", mem.nil_allocator()) else 1)
		sum = sum * 31 + (u64(11) if rules.enum_has(&d.leaf_enum, .String, d.long_str_ok, mem.nil_allocator()) else 1)
		sum = sum * 31 + (u64(13) if rules.enum_has(&d.leaf_enum, .String, d.long_str_no, mem.nil_allocator()) else 2)
		sum = sum * 31 + (u64(17) if rules.enum_has(&d.leaf_enum, .Number, "42.00", mem.nil_allocator()) else 1)
		sum = sum * 31 + (u64(19) if rules.enum_has(&d.leaf_enum, .True, "", mem.nil_allocator()) else 1)
	}
	return sum | 1
}

bench_value_hash_eq :: proc(d: ^Probe_Data) -> u64 {
	sum: u64
	// Scalars + wide decimals
	scalars := [?]rules.Value{i64(42), u64(42), f64(42.0), rules.Number_Text{"42.00"}, "telemetry-v2", true, rules.Null{}}
	for s in scalars {
		h, herr := rules.value_hash(s, .Default, context.allocator)
		if herr != nil { fail("value_hash scalar failed") }
		eq, eerr := rules.value_equal(s, scalars[0], .Default, context.allocator)
		if eerr != nil { fail("value_equal scalar failed") }
		sum = sum * 31 + h + (u64(1) if eq else 0)
	}
	for wp in WIDE_DECIMALS {
		va: rules.Value = rules.Number_Text{wp[0]}
		vb: rules.Value = rules.Number_Text{wp[1]}
		ha, e1 := rules.value_hash(va, .Default, context.allocator)
		hb, e2 := rules.value_hash(vb, .Default, context.allocator)
		eq, e3 := rules.value_equal(va, vb, .Default, context.allocator)
		if e1 != nil || e2 != nil || e3 != nil || !eq || ha != hb { fail("wide decimal parity failure") }
		sum = sum * 31 + ha
	}
	// Nested mock tape documents (unordered keys + different numeric spellings)
	ra: rules.Value = rules.Node_Ref{&d.doc_a.doc, tape.ROOT}
	rb: rules.Value = rules.Node_Ref{&d.doc_b.doc, tape.ROOT}
	ha, ea := rules.value_hash(ra, .Default, context.allocator)
	hb, eb := rules.value_hash(rb, .Default, context.allocator)
	eq_ab, eab := rules.value_equal(ra, rb, .Default, context.allocator)
	if ea != nil || eb != nil || eab != nil || !eq_ab || ha != hb { fail("nested doc hash/equal mismatch") }
	// Cross-compare programmatic value against first object in doc_a
	eq_p, ep := rules.value_equal(d.prog_root, rules.Node_Ref{&d.doc_a.doc, 1}, .Default, context.allocator)
	if ep != nil || !eq_p { fail("programmatic cross-equal mismatch") }
	sum = sum * 31 + ha + (u64(23) if eq_p else 0)
	return sum | 1
}

bench_format_ascii :: proc(_: ^Probe_Data) -> u64 {
	sum: u64
	for _ in 0 ..< 64 {
		for tc in ASCII_FORMATS {
			ok, _ := rules.format_valid(tc.f, tc.s, context.allocator)
			sum = sum * 31 + (u64(3) if ok else 1)
		}
	}
	return sum | 1
}

bench_format_idna :: proc(_: ^Probe_Data) -> u64 {
	sum: u64
	for _ in 0 ..< 32 {
		for tc in IDNA_FORMATS {
			ok, _ := rules.format_valid(tc.f, tc.s, context.allocator)
			sum = sum * 31 + (u64(5) if ok else 1)
		}
	}
	return sum | 1
}

bench_uri_template :: proc(_: ^Probe_Data) -> u64 {
	sum: u64
	for _ in 0 ..< 64 {
		for tc in URI_FORMATS {
			ok, _ := rules.format_valid(tc.f, tc.s, context.allocator)
			u := rules.uri_split(tc.s)
			sum = sum * 31 + (u64(7) if ok else 1) + u64(len(u.path)) + (u64(1) if u.has_fragment else 0)
		}
	}
	return sum | 1
}

main :: proc() {
	d := new(Probe_Data)
	mem.dynamic_arena_init(&d.arena)
	d.alloc = mem.dynamic_arena_allocator(&d.arena)
	serr: regex.Error
	d.scratch, serr = regex.scratch_make(context.allocator)
	if serr.kind != .None { fail("regex.scratch_make failed") }
	defer {
		regex.scratch_destroy(&d.scratch)
		doc_store_destroy(&d.doc_a)
		doc_store_destroy(&d.doc_b)
		mem.dynamic_arena_destroy(&d.arena)
		free(d)
	}

	// Compile leaves
	refused: string
	n_fast := rules.Node{kinds = {.Integer}, rules = {minimum = "0", maximum = "1000"}, array = -1, object = -1}
	d.leaf_fast, refused, _ = rules.leaf_of(&n_fast, {}, d.alloc)
	if refused != "" { fail("leaf_fast compile failed") }

	n_dec := rules.Node{kinds = {.Number}, rules = {minimum = "0.25", maximum = "100.0", multiple_of = "0.25"}, array = -1, object = -1}
	d.leaf_dec, refused, _ = rules.leaf_of(&n_dec, {}, d.alloc)
	if refused != "" { fail("leaf_dec compile failed") }

	n_whole := rules.Node{kinds = {.Integer}, rules = {multiple_of = "5"}, array = -1, object = -1}
	d.leaf_whole, refused, _ = rules.leaf_of(&n_whole, {}, d.alloc)
	if refused != "" { fail("leaf_whole compile failed") }

	n_str := rules.Node{
		kinds  = {.String},
		rules  = {min_length = 4, max_length = u64(64), pattern = `^[a-z0-9-]+(\.[a-z0-9-]+)+$`, format = "hostname", assert_format = true},
		array  = -1,
		object = -1,
	}
	d.leaf_str, refused, _ = rules.leaf_of(&n_str, {}, d.alloc)
	if refused != "" { fail("leaf_str compile failed") }

	d.long_str_ok = strings.repeat("schema-enum-token-", 10, d.alloc)
	d.long_str_no = strings.repeat("schema-enum-other-", 10, d.alloc)
	evals := [6]rules.Value{"edge-router-eu", "telemetry-v2", "billing-ledger", d.long_str_ok, i64(42), true}
	n_enum := rules.Node{kinds = rules.EVERY_KIND, has_enum = true, enum_of = evals[:], array = -1, object = -1}
	d.leaf_enum, refused, _ = rules.leaf_of(&n_enum, {}, d.alloc)
	if refused != "" { fail("leaf_enum compile failed") }

	// Build nested tape fixtures (64 objects each) and matching programmatic object for record 0
	build_nested_doc(&d.doc_a, 64, false)
	build_nested_doc(&d.doc_b, 64, true)
	tags := make([]rules.Value, 2, d.alloc)
	tags[0], tags[1] = "prod", "v2"
	mems := make([]rules.Member_Value, 5, d.alloc)
	mems[0] = {key = "id", value = i64(1000)}
	mems[1] = {key = "service", value = "edge-router-eu"}
	mems[2] = {key = "latency", value = rules.Number_Text{"1.00"}}
	mems[3] = {key = "ok", value = true}
	mems[4] = {key = "tags", value = tags}
	d.prog_root = mems

	// Compute bytes_per_iter for each case
	for p in DECIMAL_PAIRS { d.bytes_dec += (len(p.x) + len(p.y)) * 32 }
	d.bytes_leaf = (200 + len(d.long_str_ok) + len(d.long_str_no)) * 32
	d.bytes_val = len(d.doc_a.src) + len(d.doc_b.src)
	for tc in ASCII_FORMATS { d.bytes_ascii += len(tc.s) * 64 }
	for tc in IDNA_FORMATS { d.bytes_idna += len(tc.s) * 32 }
	for tc in URI_FORMATS { d.bytes_uri += len(tc.s) * 64 }

	bench.run_with("decimal_multiple", d.bytes_dec, d, bench_decimal_multiple)
	bench.run_with("leaf_judge", d.bytes_leaf, d, bench_leaf_judge)
	bench.run_with("leaf_multiple", 64 * 32, d, bench_leaf_multiple)
	bench.run_with("value_hash_eq", d.bytes_val, d, bench_value_hash_eq)
	bench.run_with("format_ascii", d.bytes_ascii, d, bench_format_ascii)
	bench.run_with("format_idna", d.bytes_idna, d, bench_format_idna)
	bench.run_with("uri_template", d.bytes_uri, d, bench_uri_template)
}
