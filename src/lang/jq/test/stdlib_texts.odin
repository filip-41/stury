package jq_tests

import "core:fmt"
import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:formats/json"
import "stury:lib/query"
import "stury:testkit"

// Unit tests for jq stdlib helpers moved out of `lib/query`: digests, UUIDs, URL/query/logfmt/JSON-pointer readers,
// IP/CIDR, number formatting, statistics, rows/pivot, and RFC 3339 regressions.

@(private)
Stdlib_Heap :: struct {
	h:     query.Heap,
	track: mem.Tracking_Allocator,
}

@(private)
stdlib_heap_start :: proc(x: ^Stdlib_Heap) {
	mem.tracking_allocator_init(&x.track, context.allocator)
	query.heap_init(&x.h, mem.tracking_allocator(&x.track))
}

@(private)
stdlib_heap_done :: proc(t: ^testing.T, x: ^Stdlib_Heap, loc := #caller_location) {
	query.heap_destroy(&x.h)
	testing.expectf(t, len(x.track.allocation_map) == 0, "%d blocks not given back", len(x.track.allocation_map), loc = loc)
	mem.tracking_allocator_destroy(&x.track)
}

@(private)
stdlib_read_json :: proc(t: ^testing.T, h: ^query.Heap, text: string, loc := #caller_location) -> query.Value {
	doc, err := json.build(transmute([]u8)text, .Json, {}, h.allocator)
	testing.expectf(t, err == nil, "%s does not read: %v", text, err, loc = loc)
	v, s := query.document_value(h, doc, true)
	testing.expect(t, s == .Ok, loc = loc)
	return v
}

@(private)
stdlib_as_json :: proc(h: ^query.Heap, v: query.Value, opts := query.Json_Options{}) -> string {
	out := make([dynamic]u8, context.temp_allocator)
	if query.write_json(h, &out, v, opts) != .Ok {
		query.clear_error(h)
		return "<write_json failed>"
	}
	return string(out[:])
}

@(private = "file")
text_answer :: proc(x: ^Stdlib_Heap, t: ^testing.T, v: query.Value, s: query.Status, loc := #caller_location) -> string {
	testing.expect(t, s == .Ok, loc = loc)
	defer query.release(&x.h, v)
	return stdlib_as_json(&x.h, v)
}

@(private = "file")
text_quoted :: proc(s: string) -> string {
	out := make([dynamic]u8, context.temp_allocator)
	append(&out, '"')
	append(&out, s)
	append(&out, '"')
	return string(out[:])
}

@(test)
digests_are_lowercase_hex_of_the_bytes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	x: Stdlib_Heap
	stdlib_heap_start(&x)
	defer stdlib_heap_done(t, &x)
	v, s := query.digest_hex(&x.h, "abc", .Sha256)
	testing.expect_value(t, text_answer(&x, t, v, s), `"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"`)
	v, s = query.digest_hex(&x.h, "abc", .Sha1)
	testing.expect_value(t, text_answer(&x, t, v, s), `"a9993e364706816aba3e25717850c26c9cd0d89d"`)
	v, s = query.digest_hex(&x.h, "abc", .Md5)
	testing.expect_value(t, text_answer(&x, t, v, s), `"900150983cd24fb0d6963f7d28e17f72"`)
	v, s = query.digest_hex(&x.h, "", .Sha512)
	testing.expect_value(t, text_answer(&x, t, v, s), `"cf83e1357eefb8bdf1542850d66d8007d620e4050b5715dc83f4a921d36ce9ce47d0d13c5d85f2b0ff8318d2877eec2f63b931bd47417a81a538327af927da3e"`)
	v, s = query.hmac_hex(&x.h, "what do ya want for nothing?", "Jefe", .Sha256)
	testing.expect_value(t, text_answer(&x, t, v, s), `"5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"`)
	testing.expect_value(t, query.crc32("123456789"), 3421780262)
}

@(test)
identifiers_set_their_version_and_variant :: proc(t: ^testing.T) {
	testkit.deadline(t)
	x: Stdlib_Heap
	stdlib_heap_start(&x)
	defer stdlib_heap_done(t, &x)
	random: [16]u8
	for &b, i in random {
		b = u8(i)
	}
	v, s := query.uuid_text(&x.h, random)
	testing.expect_value(t, text_answer(&x, t, v, s), `"00010203-0405-4607-8809-0a0b0c0d0e0f"`)
	v, s = query.uuid_text(&x.h, random, 1717238096123)
	testing.expect_value(t, text_answer(&x, t, v, s), `"018fd35d-e0fb-7607-8809-0a0b0c0d0e0f"`)
}

@(test)
a_url_reads_into_its_parts :: proc(t: ^testing.T) {
	testkit.deadline(t)
	x: Stdlib_Heap
	stdlib_heap_start(&x)
	defer stdlib_heap_done(t, &x)
	h := &x.h
	cases := [?][2]string {
		{"https://u@h:8080/a?x=1#f", `{"scheme":"https","user":"u","host":"h","port":8080,"path":"/a","query":"x=1","fragment":"f"}`},
		{"/rel/path?q", `{"scheme":null,"user":null,"host":null,"port":null,"path":"/rel/path","query":"q","fragment":null}`},
		{"http://[::1]:80/", `{"scheme":"http","user":null,"host":"::1","port":80,"path":"/","query":null,"fragment":null}`},
		{"mailto:a@b.c", `{"scheme":"mailto","user":null,"host":null,"port":null,"path":"a@b.c","query":null,"fragment":null}`},
		{"http://example.com", `{"scheme":"http","user":null,"host":"example.com","port":null,"path":"","query":null,"fragment":null}`},
	}
	for c in cases {
		url := query.text_borrowed(c[0])
		v, s := query.parse_url(h, url)
		testing.expect_value(t, text_answer(&x, t, v, s), c[1])
	}
	faults := [?][2]string {
		{"http://h:99999/", "is not a URL: its port is not a number up to 65535"},
		{"http://a b/", "is not a URL: it holds a space or a control character"},
		{"http://[::1/", "is not a URL: its host is a bad IP literal"},
	}
	for c in faults {
		_, s := query.parse_url(h, query.text_borrowed(c[0]))
		testing.expect_value(t, s, query.Status.Error)
		testing.expect_value(t, h.err.detail, c[1])
		testing.expect_value(t, h.err.op, query.Op.Url)
		query.clear_error(h)
	}
}

@(test)
a_query_string_reads_into_strings_and_lists :: proc(t: ^testing.T) {
	testkit.deadline(t)
	x: Stdlib_Heap
	stdlib_heap_start(&x)
	defer stdlib_heap_done(t, &x)
	cases := [?][2]string {
		{"a=1&a=2&b=x+y", `{"a":["1","2"],"b":"x y"}`},
		{"a=1&b=2&a=3&c&d=%41+%20&e=%zz&&f=%E2%82%AC", `{"a":["1","3"],"b":"2","c":"","d":"A  ","e":"%zz","f":"€"}`},
		{"a=1&a=2&a=3&a=4", `{"a":["1","2","3","4"]}`},
		{"?x=1", `{"x":"1"}`},
		{"", `{}`},
		{"a=%ff", "{\"a\":\"\uFFFD\"}"},
	}
	for c in cases {
		v, s := query.parse_query_string(&x.h, query.text_borrowed(c[0]))
		testing.expect_value(t, text_answer(&x, t, v, s), c[1])
	}
}

@(test)
logfmt_reads_pairs_and_names_its_faults :: proc(t: ^testing.T) {
	testkit.deadline(t)
	x: Stdlib_Heap
	stdlib_heap_start(&x)
	defer stdlib_heap_done(t, &x)
	h := &x.h
	v, s := query.parse_logfmt(h, query.text_borrowed(`level=info msg="hello world" ok dur=3ms empty= q="a\"b\n"`))
	testing.expect_value(t, text_answer(&x, t, v, s), `{"level":"info","msg":"hello world","ok":true,"dur":"3ms","empty":"","q":"a\"b\n"}`)
	v, s = query.parse_logfmt(h, query.text_borrowed("a=1 a=2"))
	testing.expect_value(t, text_answer(&x, t, v, s), `{"a":"2"}`)
	faults := [?][3]string {
		{`a="x`, "unclosed", "0"},
		{`=x`, "unexpected", "0"},
		{`ab "c"`, "unexpected", "3"},
		{`b=1 a="\q"`, "unknown escape", "4"},
	}
	for c in faults {
		_, st := query.parse_logfmt(h, query.text_borrowed(c[0]))
		testing.expect_value(t, st, query.Status.Error)
		testing.expect_value(t, h.err.detail, c[1])
		testing.expect_value(t, stdlib_as_json(h, h.err.b), c[2])
		query.clear_error(h)
	}
}

@(test)
a_pointer_splits_into_unescaped_tokens :: proc(t: ^testing.T) {
	testkit.deadline(t)
	x: Stdlib_Heap
	stdlib_heap_start(&x)
	defer stdlib_heap_done(t, &x)
	h := &x.h
	cases := [?][2]string {
		{"", `[]`},
		{"/", `[""]`},
		{"/a/b~1c/~0/~01", `["a","b/c","~","~1"]`},
		{"/a//0", `["a","","0"]`},
	}
	for c in cases {
		v, s := query.pointer_tokens(h, query.text_borrowed(c[0]))
		testing.expect_value(t, text_answer(&x, t, v, s), c[1])
	}
	for bad in ([]query.Value {
			query.text_borrowed("a"),
			query.int_value(1),
			query.NULL,
			query.text_borrowed("/a~2b"),
			query.text_borrowed("/a~"),
			query.text_borrowed("/~"),
			query.text_borrowed("/a~x"),
		}) {
		_, s := query.pointer_tokens(h, bad)
		testing.expect_value(t, s, query.Status.Error)
		testing.expect_value(t, h.err.op, query.Op.Pointer)
		query.clear_error(h)
	}
	deep, _ := strings.repeat("/a", 10_001)
	defer delete(deep)
	_, deep_status := query.pointer_tokens(h, query.text_borrowed(deep))
	testing.expect_value(t, deep_status, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Depth)
	query.clear_error(h)
	for c in ([]struct {
		token: string,
		index: i64,
		ok:    bool,
	}{{"0", 0, true}, {"12", 12, true}, {"01", 0, false}, {"-", 0, false}, {"", 0, false}, {"2147483647", 2147483647, true}, {"2147483648", 0, false}}) {
		i, ok := query.pointer_index(c.token)
		testing.expectf(t, ok == c.ok && (!ok || i == c.index), "%q", c.token)
	}
}

// Texts that are no IPv4 or IPv6 address, as an address and as the address of a network.
@(private = "file", rodata)
INVALID_ADDRESSES := [?]string{
	"01.2.3.4", "1.2.3", "::1::", "fe80::1%eth0", "1.2.3.256", "", "1:2:3:4:5:6:7:8:9", "12345::", "[::1]",
	"1.2.3.4.", "1.2.3.", "::ffff:1.2.3.4.", "::1.2.3.", "::1.", "1:2:3:4:5:6:7:8.", ".",
	"1.2.3.4:", "::1:", "1::2:", "1:2:3:4:5:6:7:8:", "1:2:3:4:5:6:7:", "1:2:3:4:5:6:1.2.3.4:",
	":1::", ":1:2:3:4:5:6:7", ":", ":::", "1:::", ":::1",
	":::1:2:3:4:1.2.3.4", "::1::2:3:4:1.2.3.4", "::1:2:3:4:5:6:1.2.3.4",
	"::1:2:3:4:5:01.2.3.4", "::1:2:3:4:5:1.2.3.", "::1:2:3:4:5:1.2.3.4.",
}

@(test)
addresses_are_read_classed_and_written_canonically :: proc(t: ^testing.T) {
	testkit.deadline(t)
	x: Stdlib_Heap
	stdlib_heap_start(&x)
	defer stdlib_heap_done(t, &x)
	h := &x.h
	valid := [?]string{"1.2.3.4", "::ffff:1.2.3.4", "2001:db8::", "::", "::1", "1:2:3:4:5:6:7:8", "255.255.255.255"}
	for s in valid {
		testing.expect(t, query.ip_valid(query.text_borrowed(s)), s)
	}
	for s in INVALID_ADDRESSES {
		testing.expect(t, !query.ip_valid(query.text_borrowed(s)), s)
		_, cs := query.ip_canonical(h, query.text_borrowed(s))
		testing.expectf(t, cs == .Error, "expected canonical error for %q", s)
		query.clear_error(h)
	}
	testing.expect(t, !query.ip_valid(query.int_value(1)))
	classes := [?][2]string {
		{"10.0.0.1", "private"},
		{"172.31.0.1", "private"},
		{"172.32.0.1", "global"},
		{"127.0.0.1", "loopback"},
		{"169.254.1.1", "link-local"},
		{"224.0.0.1", "multicast"},
		{"0.0.0.0", "unspecified"},
		{"::1", "loopback"},
		{"fe80::1", "link-local"},
		{"fc00::1", "private"},
		{"ff02::1", "multicast"},
		{"::ffff:192.168.1.1", "private"},
		{"2001:db8::1", "global"},
	}
	for c in classes {
		v, s := query.ip_class(h, query.text_borrowed(c[0]))
		testing.expect_value(t, text_answer(&x, t, v, s), text_quoted(c[1]))
	}
	canonical := [?][2]string {
		{"2001:0DB8:0000:0000:0000:0000:0000:0001", "2001:db8::1"},
		{"::ffff:1.2.3.4", "::ffff:1.2.3.4"},
		{"1:0:0:2:0:0:0:3", "1:0:0:2::3"},
		{"0:0:0:0:0:0:0:0", "::"},
		{"1.2.3.4", "1.2.3.4"},
		{"2001:db8:0:0:1:0:0:1", "2001:db8::1:0:0:1"},
		{"1:2:3:4:5:6:7:0", "1:2:3:4:5:6:7:0"},
		{"0:0:1:0:0:0:0:0", "0:0:1::"},
	}
	for c in canonical {
		v, s := query.ip_canonical(h, query.text_borrowed(c[0]))
		testing.expect_value(t, text_answer(&x, t, v, s), text_quoted(c[1]))
	}
	_, s := query.ip_class(h, query.text_borrowed("x"))
	testing.expect_value(t, s, query.Status.Error)
	testing.expect_value(t, h.err.detail, "is not an IP address")
	query.clear_error(h)
}

@(test)
a_network_holds_the_addresses_under_its_prefix :: proc(t: ^testing.T) {
	testkit.deadline(t)
	x: Stdlib_Heap
	stdlib_heap_start(&x)
	defer stdlib_heap_done(t, &x)
	h := &x.h
	cases := [?]struct {
		address, cidr: string,
		inside:        bool,
	}{
		{"10.1.2.3", "10.0.0.0/8", true},
		{"10.1.2.3", "10.1.2.0/23", true},
		{"10.1.3.3", "10.1.2.0/23", true},
		{"10.1.4.3", "10.1.2.0/23", false},
		{"10.1.2.3", "10.1.3.0/24", false},
		{"10.1.2.3", "::/0", false},
		{"10.1.2.3", "0.0.0.0/0", true},
		{"10.1.2.3", "10.1.2.3/32", true},
		{"10.0.0.2", "10.0.0.1/32", false},
		{"::1", "::/0", true},
		{"::1", "::1/128", true},
		{"::2", "::1/128", false},
		{"2001:db8::5", "2001:db8::/32", true},
		{"2001:db9::5", "2001:db8::/32", false},
		{"::192.0.2.1", "::192.0.2.1/96", true},
		{"::192.0.2.99", "::192.0.2.0/120", true},
		{"::192.0.3.1", "::192.0.2.0/120", false},
		{"::ffff:192.0.2.1", "::ffff:192.0.2.1/96", true},
		{"::ffff:192.0.2.42", "::ffff:192.0.2.0/120", true},
		{"::ffff:192.0.3.1", "::ffff:192.0.2.0/120", false},
		{"::1:2:3:4:5:192.0.2.7", "::1:2:3:4:5:192.0.2.0/120", true},
		{"0:1:2:3:4:5:c000:207", "::1:2:3:4:5:192.0.2.0/120", true},
		{"::1:2:3:4:5:192.0.3.7", "::1:2:3:4:5:192.0.2.0/120", false},
		{"1::2:3:4:5:192.0.2.7", "1::2:3:4:5:192.0.2.0/120", true},
		{"1:2:3:4:5::192.0.2.7", "1:2:3:4:5::192.0.2.0/120", true},
		{"192.0.2.1", "::192.0.2.0/120", false},
		{"192.0.2.1", "::ffff:192.0.2.0/120", false},
	}
	for c in cases {
		in_network, s := query.ip_in_cidr(h, query.text_borrowed(c.address), query.text_borrowed(c.cidr))
		testing.expect_value(t, s, query.Status.Ok)
		testing.expectf(t, in_network == c.inside, "%s in %s", c.address, c.cidr)
	}
	bad_prefixes := [?]query.Value{
		query.text_borrowed("10.0.0.0/33"),
		query.text_borrowed("10.0.0.0"),
		query.text_borrowed("10.0.0.0/"),
		query.int_value(1),
		query.text_borrowed("10.0.0.0/08"),
		query.text_borrowed("10.0.0.0/00"),
		query.text_borrowed("10.0.0.0/008"),
		query.text_borrowed("10.0.0.0/032"),
		query.text_borrowed("::1/08"),
		query.text_borrowed("::1/00"),
		query.text_borrowed("::1/0128"),
		query.text_borrowed("10.0.0.0/+8"),
		query.text_borrowed("10.0.0.0/-1"),
		query.text_borrowed("10.0.0.0/8/8"),
		query.text_borrowed("::1/129"),
	}
	bad_cidrs := make([dynamic]query.Value, 0, len(bad_prefixes) + len(INVALID_ADDRESSES), context.temp_allocator)
	append(&bad_cidrs, ..bad_prefixes[:])
	for bad in INVALID_ADDRESSES {
		append(&bad_cidrs, query.text_borrowed(strings.concatenate({bad, "/8"}, context.temp_allocator)))
	}
	for bad in bad_cidrs {
		_, s := query.ip_in_cidr(h, query.text_borrowed("10.1.2.3"), bad)
		testing.expectf(t, s == .Error, "%v", bad)
		testing.expect_value(t, h.err.detail, "is not a CIDR network")
		query.clear_error(h)
	}
}

@(test)
a_format_text_writes_a_number :: proc(t: ^testing.T) {
	testkit.deadline(t)
	x: Stdlib_Heap
	stdlib_heap_start(&x)
	defer stdlib_heap_done(t, &x)
	h := &x.h
	cases := [?]struct {
		n:    f64,
		spec: string,
		want: string,
	}{
		{3.14159, "%.2f", "3.14"},
		{3.14159, "%e", "3.141590e+00"},
		{3.14159, "%10.2f", "      3.14"},
		{3.14159, "%010.2f", "0000003.14"},
		{3.14159, "%-8.1f|", "3.1     |"},
		{3.14159, "%d", "3"},
		{3.14159, "$%.2f%%", "$3.14%"},
		{1234567.891, "%,.2f", "1,234,567.89"},
		{1234567.891, "%,d", "1,234,567"},
		{-1234.5, "%,.1f", "-1,234.5"},
		{-1234.5, "%d", "-1234"},
		{-0.5, "%d", "0"},
		{-0.5, "%.0f", "-0"},
		{2.5, "%.0f", "2"},
		{-1234.5, "%e", "-1.234500e+03"},
		{12, "n=%03d.", "n=012."},
	}
	for c in cases {
		v, s := query.number_format(h, query.double_value(c.n), query.text_borrowed(c.spec))
		testing.expect_value(t, text_answer(&x, t, v, s), text_quoted(c.want))
	}
	for spec in ([]string{"%x", "abc", "%d%d", "", "%", "%2000d", "%.200f"}) {
		_, s := query.number_format(h, query.int_value(1), query.text_borrowed(spec))
		testing.expect_value(t, s, query.Status.Error)
		testing.expect_value(t, h.err.kind, query.Error_Kind.Parse)
		query.clear_error(h)
	}
	_, _ = query.number_format(h, query.int_value(1), query.int_value(1))
	testing.expect_value(t, h.err.kind, query.Error_Kind.Types)
	query.clear_error(h)
	_, _ = query.number_format(h, query.text_borrowed("abc"), query.text_borrowed("%d"))
	testing.expect_value(t, h.err.kind, query.Error_Kind.Types)
	query.clear_error(h)
	_, _ = query.number_format(h, query.double_value(math.inf_f64(1)), query.text_borrowed("%d"))
	testing.expect_value(t, h.err.kind, query.Error_Kind.Range)
	query.clear_error(h)
}

@(test)
a_format_text_fails_cleanly_when_the_heap_is_full :: proc(t: ^testing.T) {
	testkit.deadline(t)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer {
		testing.expect_value(t, len(track.allocation_map), 0)
		mem.tracking_allocator_destroy(&track)
	}
	h: query.Heap
	query.heap_init(&h, mem.tracking_allocator(&track), 64)
	defer query.heap_destroy(&h)
	_, s := query.number_format(&h, query.int_value(1), query.text_borrowed("%1000d"))
	testing.expect_value(t, s, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Memory)
	query.clear_error(&h)
}

@(test)
number_format_d_preserves_exact_integers_and_big_ints :: proc(t: ^testing.T) {
	testkit.deadline(t)
	x: Stdlib_Heap
	stdlib_heap_start(&x)
	defer stdlib_heap_done(t, &x)
	h := &x.h

	// Exact i64 past 2^53 and extremes.
	for c in ([]struct { n: i64, spec, want: string }{
		{9007199254740993, "%d", "9007199254740993"},
		{9007199254740993, "%,d", "9,007,199,254,740,993"},
		{9007199254740993, "%020d", "00009007199254740993"},
		{9007199254740993, "%-20d|", "9007199254740993    |"},
		{-9007199254740993, "%d", "-9007199254740993"},
		{-9007199254740993, "%,d", "-9,007,199,254,740,993"},
		{-9007199254740993, "%020d", "-0009007199254740993"},
		{max(i64), "%d", "9223372036854775807"},
		{min(i64), "%d", "-9223372036854775808"},
		{min(i64), "%,d", "-9,223,372,036,854,775,808"},
	}) {
		v, s := query.number_format(h, query.int_value(c.n), query.text_borrowed(c.spec))
		testing.expect_value(t, text_answer(&x, t, v, s), text_quoted(c.want))
	}

	// 400-digit positive and negative Big integers (well past f64 max ~1.8e308).
	big_digits_b: strings.Builder
	strings.builder_init(&big_digits_b)
	defer strings.builder_destroy(&big_digits_b)
	for i in 0 ..< 400 {
		strings.write_byte(&big_digits_b, u8('1' + i % 9))
	}
	big_pos_str := strings.to_string(big_digits_b)
	big_neg_str := strings.concatenate({"-", big_pos_str})
	defer delete(big_neg_str)

	big_pos, ok_p, sp := query.parse_number(h, big_pos_str)
	testing.expect(t, ok_p && sp == .Ok)
	defer query.release(h, big_pos)
	v_pos, s_pos := query.number_format(h, big_pos, query.text_borrowed("%d"))
	testing.expect_value(t, text_answer(&x, t, v_pos, s_pos), text_quoted(big_pos_str))

	big_neg, ok_n, sn := query.parse_number(h, big_neg_str)
	testing.expect(t, ok_n && sn == .Ok)
	defer query.release(h, big_neg)
	v_neg, s_neg := query.number_format(h, big_neg, query.text_borrowed("%d"))
	testing.expect_value(t, text_answer(&x, t, v_neg, s_neg), text_quoted(big_neg_str))

	// %f on a 400-digit Big integer still fails with .Range because it overflows f64.
	_, sf := query.number_format(h, big_pos, query.text_borrowed("%f"))
	testing.expect_value(t, sf, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Range)
	query.clear_error(h)

	// Document .Node numbers: Int (>2^53), Uint (max u64), Wide (400-digit), and Float (truncates).
	node_int := stdlib_read_json(t, h, `9007199254740993`)
	defer query.release(h, node_int)
	vn1, sn1 := query.number_format(h, node_int, query.text_borrowed("%d"))
	testing.expect_value(t, text_answer(&x, t, vn1, sn1), text_quoted("9007199254740993"))

	node_uint := stdlib_read_json(t, h, `18446744073709551615`)
	defer query.release(h, node_uint)
	vn2, sn2 := query.number_format(h, node_uint, query.text_borrowed("%d"))
	testing.expect_value(t, text_answer(&x, t, vn2, sn2), text_quoted("18446744073709551615"))

	node_wide := stdlib_read_json(t, h, big_pos_str)
	defer query.release(h, node_wide)
	vn3, sn3 := query.number_format(h, node_wide, query.text_borrowed("%d"))
	testing.expect_value(t, text_answer(&x, t, vn3, sn3), text_quoted(big_pos_str))

	node_flt := stdlib_read_json(t, h, `-3.9`)
	defer query.release(h, node_flt)
	vn4, sn4 := query.number_format(h, node_flt, query.text_borrowed("%d"))
	testing.expect_value(t, text_answer(&x, t, vn4, sn4), text_quoted("-3"))
}

@(test)
statistics_keep_integers_exact_and_refuse_non_numbers :: proc(t: ^testing.T) {
	testkit.deadline(t)
	x: Stdlib_Heap
	stdlib_heap_start(&x)
	defer stdlib_heap_done(t, &x)
	h := &x.h
	nums := stdlib_read_json(t, h, `[3, 1, 2, 10]`)
	defer query.release(h, nums)
	empty := stdlib_read_json(t, h, `[]`)
	defer query.release(h, empty)

	one :: proc(t: ^testing.T, h: ^query.Heap, name: string, got: query.Value, s: query.Status, want: string) {
		testing.expectf(t, s == .Ok, "%s: status %v", name, s)
		testing.expect_value(t, stdlib_as_json(h, got), want)
		query.release(h, got)
	}
	v, s := query.mean(h, nums)
	one(t, h, "mean", v, s, "4")
	v, s = query.variance(h, nums)
	one(t, h, "variance", v, s, "12.5")
	v, s = query.median(h, nums)
	one(t, h, "median", v, s, "2.5")
	v, s = query.quantile(h, nums, query.int_value(0))
	one(t, h, "quantile 0", v, s, "1")
	v, s = query.quantile(h, nums, query.int_value(1))
	one(t, h, "quantile 1", v, s, "10")
	v, s = query.mean(h, empty)
	one(t, h, "mean of none", v, s, "null")
	v, s = query.stddev(h, empty)
	one(t, h, "deviation of none", v, s, "null")
	v, s = query.quantile(h, empty, query.double_value(0.5))
	one(t, h, "quantile of none", v, s, "null")

	spread := stdlib_read_json(t, h, `[2,4,4,4,5,5,7,9]`)
	defer query.release(h, spread)
	dev, ds := query.stddev(h, spread)
	testing.expect_value(t, ds, query.Status.Ok)
	testing.expect_value(t, dev.f, 2)

	freq := stdlib_read_json(t, h, `["b","a","b","c","a","b"]`)
	defer query.release(h, freq)
	v, s = query.frequency(h, freq)
	one(t, h, "frequency", v, s, `[{"value":"b","count":3},{"value":"a","count":2},{"value":"c","count":1}]`)

	mixed := stdlib_read_json(t, h, `[1,"x"]`)
	defer query.release(h, mixed)
	_, s = query.mean(h, mixed)
	testing.expect_value(t, s, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Types)
	query.clear_error(h)
	_, s = query.mean(h, query.int_value(1))
	testing.expect_value(t, s, query.Status.Error)
	query.clear_error(h)
	for p in ([]f64{-0.1, 1.5, math.nan_f64()}) {
		_, s = query.quantile(h, nums, query.double_value(p))
		testing.expect_value(t, s, query.Status.Error)
		testing.expect_value(t, h.err.kind, query.Error_Kind.Range)
		query.clear_error(h)
	}
}

@(test)
number_format_refuses_nan :: proc(t: ^testing.T) {
	testkit.deadline(t)
	x: Stdlib_Heap
	stdlib_heap_start(&x)
	defer stdlib_heap_done(t, &x)
	h := &x.h
	_, s := query.number_format(h, query.double_value(math.nan_f64()), query.text_borrowed("%d"))
	testing.expect_value(t, s, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Range)
	query.clear_error(h)
}

// The quantiles of a long unsorted array of document numbers are those of the sorted array.
@(test)
quantile_by_selection_equals_the_sorted_array :: proc(t: ^testing.T) {
	testkit.deadline(t)
	x: Stdlib_Heap
	stdlib_heap_start(&x)
	defer stdlib_heap_done(t, &x)
	h := &x.h
	text: strings.Builder
	strings.builder_init(&text, context.temp_allocator)
	strings.write_byte(&text, '[')
	seed := u32(12345)
	for i in 0 ..< 301 {
		seed = seed * 1664525 + 1013904223
		strings.write_string(&text, "," if i > 0 else "")
		if seed % 3 == 0 {
			fmt.sbprintf(&text, "%d.5", seed >> 20)
		} else {
			fmt.sbprintf(&text, "%d", seed >> 20)
		}
	}
	strings.write_byte(&text, ']')
	nums := stdlib_read_json(t, h, strings.to_string(text))
	defer query.release(h, nums)
	sorted, ss := query.sort_by(h, nums)
	testing.expect_value(t, ss, query.Status.Ok)
	defer query.release(h, sorted)
	items := query.items_of(sorted)
	for p in ([?]f64{0, 0.1, 0.25, 0.5, 0.75, 0.9, 1}) {
		got, s := query.quantile(h, nums, query.double_value(p))
		testing.expect_value(t, s, query.Status.Ok)
		at := f64(len(items) - 1) * p
		lo := int(at)
		want := query.as_f64(items[lo])
		if f64(lo) < at {
			want += (query.as_f64(items[lo + 1]) - want) * (at - f64(lo))
		}
		testing.expectf(t, abs(query.as_f64(got) - want) < 1e-9, "p=%v got %v want %v", p, query.as_f64(got), want)
		query.release(h, got)
	}
	small := stdlib_read_json(t, h, `[5,1,4,2]`)
	defer query.release(h, small)
	m, ms := query.median(h, small)
	testing.expect_value(t, ms, query.Status.Ok)
	testing.expect_value(t, stdlib_as_json(h, m), `3`)
}

@(test)
pivot_non_string_key_error_has_no_uaf_or_leak :: proc(t: ^testing.T) {
	testkit.deadline(t)
	x: Stdlib_Heap
	stdlib_heap_start(&x)
	defer stdlib_heap_done(t, &x)
	h := &x.h

	rows := stdlib_read_json(t, h, `[{"id":1,"k":123,"v":10}]`)
	defer query.release(h, rows)
	id_cols := stdlib_read_json(t, h, `["id"]`)
	defer query.release(h, id_cols)
	_, s := query.pivot(h, rows, id_cols, query.text_borrowed("k"), query.text_borrowed("v"))
	testing.expect_value(t, s, query.Status.Error)
	e := query.take_error(h)
	testing.expect_value(t, e.kind, query.Error_Kind.Types)
	query.destroy_error(h, &e)
}

@(test)
rfc3339_tiny_negative_and_cidr_v4mapped :: proc(t: ^testing.T) {
	testkit.deadline(t)
	x: Stdlib_Heap
	stdlib_heap_start(&x)
	defer stdlib_heap_done(t, &x)
	h := &x.h

	// -1e-70 | torfc3339 must not overflow buffer or emit ':'.
	ts, ts_s := query.to_rfc3339(h, query.double_value(-1e-70))
	testing.expect_value(t, ts_s, query.Status.Ok)
	defer query.release(h, ts)
	ts_str := query.text_of(ts)
	testing.expect(t, len(ts_str) > 20)
	testing.expect(t, ts_str[:20] == "1969-12-31T23:59:59.")
	for c in transmute([]u8)ts_str[20:len(ts_str) - 1] {
		testing.expect(t, c >= '0' && c <= '9')
	}

	// Non-number rejected cleanly before as_f64.
	_, bad_ts := query.to_rfc3339(h, query.text_borrowed("nope"))
	testing.expect_value(t, bad_ts, query.Status.Error)
	query.clear_error(h)

	// ip_in_cidr with leading :: + 5 groups + dotted IPv4 tail.
	in_net, cs := query.ip_in_cidr(h, query.text_borrowed("::1:2:3:4:5:1.2.3.4"), query.text_borrowed("::1:2:3:4:5:1.2.3.4/128"))
	testing.expect_value(t, cs, query.Status.Ok)
	testing.expect(t, in_net)
}

@(test)
pure_odin_digests_and_hmac_vectors :: proc(t: ^testing.T) {
	testkit.deadline(t)
	x: Stdlib_Heap
	stdlib_heap_start(&x)
	defer stdlib_heap_done(t, &x)
	h := &x.h

	check_digest :: proc(t: ^testing.T, h: ^query.Heap, input: string, kind: query.Digest, want: string) {
		v, s := query.digest_hex(h, input, kind)
		testing.expect_value(t, s, query.Status.Ok)
		defer query.release(h, v)
		testing.expect_value(t, query.text_of(v), want)
	}
	check_digest(t, h, "abc", .Sha512, "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f")

	// RFC 4231 test case 2 (key = "Jefe", data = "what do ya want for nothing?")
	hm512, s512 := query.hmac_hex(h, "what do ya want for nothing?", "Jefe", .Sha512)
	testing.expect_value(t, s512, query.Status.Ok)
	defer query.release(h, hm512)
	testing.expect_value(t, query.text_of(hm512), "164b7a7bfcf819e2e395fbe73b56e0a387bd64222e831fd610270cd7ea2505549758bf75c05a994a6d034f65f8f0e6fdcaeab1a34d4a6b4b636e070a38bce737")

	// Key longer than block size (131 bytes of 0xaa) — RFC 4231 test case 6.
	long_key_bytes: [131]u8
	for &b in long_key_bytes {
		b = 0xaa
	}
	hm256_long, s256l := query.hmac_hex(h, "Test Using Larger Than Block-Size Key - Hash Key First", string(long_key_bytes[:]), .Sha256)
	testing.expect_value(t, s256l, query.Status.Ok)
	defer query.release(h, hm256_long)
	testing.expect_value(t, query.text_of(hm256_long), "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54")

	for kind in ([]query.Digest{.Md5, .Sha1}) {
		_, refused := query.hmac_hex(h, "data", "key", kind)
		testing.expect_value(t, refused, query.Status.Error)
		testing.expect_value(t, h.err.kind, query.Error_Kind.Types)
		query.clear_error(h)
	}
}
