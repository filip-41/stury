package query_test

import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:lib/query"
import "stury:test/util"

// The engine's operations on texts: digests, codes, identifiers, the texts that hold structure, addresses and number
// formats. Each test checks the heap gave back every block.

@(private)
text_answer :: proc(x: ^Test_Heap, t: ^testing.T, v: query.Value, s: query.Status, loc := #caller_location) -> string {
	testing.expect(t, s == .Ok, loc = loc)
	defer query.release(&x.h, v)
	return as_json(&x.h, v)
}

@(test)
digests_are_lowercase_hex_of_the_bytes :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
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
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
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
hex_and_base64url_read_back_what_they_wrote :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	v, s := query.encode_base(h, "?>?>", .Base64_Url, false)
	testing.expect_value(t, text_answer(&x, t, v, s), `"Pz4_Pg"`)
	for padded in ([]string{"Pz4_Pg", "Pz4_Pg=="}) {
		decoded, none, st := query.decode_base(h, padded, .Base64_Url)
		testing.expect_value(t, none, query.Decode_Fault.None)
		testing.expect_value(t, text_answer(&x, t, decoded, st), `"?>?>"`)
	}
	// A byte that is no UTF-8 is read as U+FFFD.
	fault: query.Decode_Fault
	v, fault, s = query.decode_base(h, "_w", .Base64_Url)
	testing.expect_value(t, text_answer(&x, t, v, s), `"�"`)
	hex, ok, st := query.decode_hex(h, "6A6b")
	testing.expect(t, ok)
	testing.expect_value(t, text_answer(&x, t, hex, st), `"jk"`)
	for bad in ([]string{"abc", "6", "zz"}) {
		_, ok, _ = query.decode_hex(h, bad)
		testing.expect(t, !ok, bad)
	}
}

@(test)
a_url_reads_into_its_parts :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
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
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	cases := [?][2]string {
		{"a=1&a=2&b=x+y", `{"a":["1","2"],"b":"x y"}`},
		{"a=1&b=2&a=3&c&d=%41+%20&e=%zz&&f=%E2%82%AC", `{"a":["1","3"],"b":"2","c":"","d":"A  ","e":"%zz","f":"€"}`},
		{"a=1&a=2&a=3&a=4", `{"a":["1","2","3","4"]}`},
		{"?x=1", `{"x":"1"}`},
		{"", `{}`},
		{"a=%ff", `{"a":"�"}`},
	}
	for c in cases {
		v, s := query.parse_query_string(&x.h, query.text_borrowed(c[0]))
		testing.expect_value(t, text_answer(&x, t, v, s), c[1])
	}
}

@(test)
logfmt_reads_pairs_and_names_its_faults :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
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
		testing.expect_value(t, as_json(h, h.err.b), c[2])
		query.clear_error(h)
	}
}

@(test)
a_pointer_splits_into_unescaped_tokens :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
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
	}{{"0", 0, true}, {"12", 12, true}, {"01", 0, false}, {"-", 0, false}, {"", 0, false}, {"2147483648", 0, false}}) {
		i, ok := query.pointer_index(c.token)
		testing.expectf(t, ok == c.ok && (!ok || i == c.index), "%q", c.token)
	}
}

// Texts that are no IPv4 or IPv6 address, as an address and as the address of a network.
@(rodata)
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
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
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

@(private)
text_quoted :: proc(s: string) -> string {
	out := make([dynamic]u8, context.temp_allocator)
	append(&out, '"')
	append(&out, s)
	append(&out, '"')
	return string(out[:])
}

@(test)
a_network_holds_the_addresses_under_its_prefix :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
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
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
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
	util.deadline(t)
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
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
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
	node_int := read_text(t, h, `9007199254740993`)
	defer query.release(h, node_int)
	vn1, sn1 := query.number_format(h, node_int, query.text_borrowed("%d"))
	testing.expect_value(t, text_answer(&x, t, vn1, sn1), text_quoted("9007199254740993"))

	node_uint := read_text(t, h, `18446744073709551615`)
	defer query.release(h, node_uint)
	vn2, sn2 := query.number_format(h, node_uint, query.text_borrowed("%d"))
	testing.expect_value(t, text_answer(&x, t, vn2, sn2), text_quoted("18446744073709551615"))

	node_wide := read_text(t, h, big_pos_str)
	defer query.release(h, node_wide)
	vn3, sn3 := query.number_format(h, node_wide, query.text_borrowed("%d"))
	testing.expect_value(t, text_answer(&x, t, vn3, sn3), text_quoted(big_pos_str))

	node_flt := read_text(t, h, `-3.9`)
	defer query.release(h, node_flt)
	vn4, sn4 := query.number_format(h, node_flt, query.text_borrowed("%d"))
	testing.expect_value(t, text_answer(&x, t, vn4, sn4), text_quoted("-3"))
}

@(test)
base_decoding_names_the_first_fault_jq_would :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	Case :: struct {
		text:  string,
		base:  query.Base,
		fault: query.Decode_Fault,
	}
	cases := [?]Case {
		{"", .Base64, .None},
		{"====", .Base64, .None},
		{"YQ", .Base64, .None},
		{"YQ=====", .Base64, .None},
		{"Y", .Base64, .Lone_Digit},
		{"YWJjZ", .Base64, .Lone_Digit},
		{"YWJj$", .Base64, .Bad_Digit},
		{"YW$jZ", .Base64, .Bad_Digit},
		{"YW=j", .Base64, .Bad_Digit},
		{"Pz4/Pg", .Base64, .None},
		{"Pz4/Pg", .Base64_Url, .Bad_Digit},
		{"Pz4_Pg", .Base64, .Bad_Digit},
		{"MY", .Base32, .None},
		{"MY======", .Base32, .None},
		{"MFRGG", .Base32, .None},
		{"M", .Base32, .Lone_Digit},
		{"MFR", .Base32, .Lone_Digit},
		{"MFRGGZ", .Base32, .Lone_Digit},
		{"MFRGGZ1", .Base32, .Bad_Digit},
		{"mfrgg", .Base32, .Bad_Digit},
		{"M1R", .Base32, .Bad_Digit},
	}
	for c in cases {
		v, fault, s := query.decode_base(h, c.text, c.base)
		testing.expect_value(t, fault, c.fault)
		if fault == .None {
			query.release(h, v)
		}
		testing.expect_value(t, s, query.Status.Ok)
	}
	v, fault, s := query.decode_base(h, "MFRGG===", .Base32)
	testing.expect_value(t, fault, query.Decode_Fault.None)
	testing.expect_value(t, text_answer(&x, t, v, s), `"abc"`)
	v, s = query.encode_base(h, "abc", .Base32, true)
	testing.expect_value(t, text_answer(&x, t, v, s), `"MFRGG==="`)
	v, s = query.encode_base(h, "abcd", .Base64, false)
	testing.expect_value(t, text_answer(&x, t, v, s), `"YWJjZA"`)
	v, s = query.encode_base(h, "", .Base64_Url, true)
	testing.expect_value(t, text_answer(&x, t, v, s), `""`)
}

@(test)
decoded_bytes_that_are_not_text_count_as_jq_counts_them :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	Case :: struct {
		text:    string,
		base:    query.Base,
		answer:  string,
	}
	cases := [?]Case {
		{"wIA=", .Base64, "\"\ufffd\ufffd\""},
		{"wYA=", .Base64, "\"\ufffd\ufffd\""},
		{"9YCAgA==", .Base64, "\"\ufffd\ufffd\ufffd\ufffd\""},
		{"8ICAgA==", .Base64, "\"\ufffd\""},
		{"4IA=", .Base64, "\"\ufffd\""},
		{"4kE=", .Base64, "\"\ufffd\""},
		{"4oIq", .Base64, "\"\ufffd*\""},
		{"7aCA", .Base64, "\"\ufffd\""},
		{"9JCAgA==", .Base64, "\"\ufffd\""},
		{"QfCfQQ==", .Base64, "\"A\ufffd\""},
		{"+IiAgIA=", .Base64, "\"\ufffd\ufffd\ufffd\ufffd\ufffd\""},
	}
	for c in cases {
		v, fault, s := query.decode_base(&x.h, c.text, c.base)
		testing.expect_value(t, fault, query.Decode_Fault.None)
		testing.expect_value(t, text_answer(&x, t, v, s), c.answer)
	}
}

// Fails the allocation numbered `fail_at` and no other.
@(private)
Stingy :: struct {
	inner:  mem.Allocator,
	fail_at: int,
	count:   int,
}

@(private)
stingy_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	a := (^Stingy)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
		a.count += 1
		if a.count == a.fail_at {
			return nil, .Out_Of_Memory
		}
	}
	return a.inner.procedure(a.inner.data, mode, size, alignment, old, old_size, loc)
}

@(test)
text_of_decoded_bytes_is_whole_or_a_memory_error :: proc(t: ^testing.T) {
	util.deadline(t)
	for fail_at in 1 ..< 8 {
		x: Test_Heap
		heap_start(&x)
		stingy := Stingy{inner = mem.tracking_allocator(&x.track), fail_at = fail_at}
		query.heap_init(&x.h, mem.Allocator{stingy_proc, &stingy})
		v, fault, s := query.decode_base(&x.h, "oKCgoKCgoKCgoKCgoKCg", .Base64)
		if s == .Ok {
			testing.expect_value(t, fault, query.Decode_Fault.None)
			testing.expect_value(t, len(query.text_of(v)), 45)
			query.release(&x.h, v)
		} else {
			testing.expect_value(t, x.h.err.kind, query.Error_Kind.Memory)
			query.clear_error(&x.h)
		}
		heap_done(t, &x)
	}
}

@(test)
percent_decoded_text_is_whole_or_a_memory_error :: proc(t: ^testing.T) {
	util.deadline(t)
	for fail_at in 1 ..< 8 {
		x: Test_Heap
		heap_start(&x)
		stingy := Stingy{inner = mem.tracking_allocator(&x.track), fail_at = fail_at}
		query.heap_init(&x.h, mem.Allocator{stingy_proc, &stingy})
		v, ok, s := query.percent_decode(&x.h, "%ff%ff%ff%ff%ff%ff%ff%ff%ff%ff%ff%ff%ff%ff%ff%ff", false)
		if s == .Ok {
			testing.expect(t, ok)
			testing.expect_value(t, len(query.text_of(v)), 48)
			query.release(&x.h, v)
		} else {
			testing.expect_value(t, x.h.err.kind, query.Error_Kind.Memory)
			query.clear_error(&x.h)
		}
		heap_done(t, &x)
	}
}

@(test)
repeating_an_empty_text_returns_at_once :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	empty, st := query.text_value(&x.h, "")
	testing.expect_value(t, st, query.Status.Ok)
	defer query.release(&x.h, empty)
	v, s := query.text_repeat(&x.h, empty, 1 << 40)
	testing.expect_value(t, text_answer(&x, t, v, s), `""`)
}

@(test)
writing_json_gives_back_what_it_held_when_the_output_fails :: proc(t: ^testing.T) {
	util.deadline(t)
	for fail_at in 1 ..< 30 {
		x: Test_Heap
		heap_start(&x)
		root := read_text(t, &x.h, `{"a":[1,{"b":"x"}],"c":"y"}`)
		stingy := Stingy{inner = context.allocator, fail_at = fail_at}
		out := make([dynamic]u8, mem.Allocator{stingy_proc, &stingy})
		s := query.write_json(&x.h, &out, root, {indent = 2})
		if s != .Ok {
			query.clear_error(&x.h)
		}
		delete(out)
		query.release(&x.h, root)
		testing.expect_value(t, query.heap_live(&x.h), 0)
		heap_done(t, &x)
	}
}

@(test)
grapheme_clusters_count_slice_and_split :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	// Empty and plain ASCII.
	testing.expect_value(t, query.grapheme_count(""), 0)
	testing.expect_value(t, query.grapheme_count("hello"), 5)
	testing.expect_value(t, query.grapheme_slice("hello", 1, 4), "ell")
	testing.expect_value(t, query.grapheme_slice("hello", -2, 5), "lo")
	testing.expect_value(t, query.grapheme_slice("hello", 3, 2), "")
	testing.expect_value(t, query.grapheme_slice("hello", 0, 99), "hello")
	testing.expect_value(t, query.grapheme_slice("hello", min(int), 2), "he")

	// Text a document holds counts by its lead bytes, and any other text is validated first.
	LONG :: "\u00e9" + "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz" + "\u65e5\u672c\u8a9e\U0001d11e"
	testing.expect_value(t, query.codepoint_count(LONG), 83)
	testing.expect_value(t, query.codepoint_count("\xE2\x82"), 1)
	testing.expect_value(t, query.codepoint_count("a\xF0\x9F\x98"), 2)
	{
		doc := read_text(t, h, `["", "abc", "\u00e9", "ab\u00e9", "` + LONG + `"]`)
		defer query.release(h, doc)
		for want, i in ([]int{0, 3, 1, 3, 83}) {
			s, _ := query.element(h, doc, i)
			testing.expect_value(t, query.codepoint_count_of(s), want)
			query.release(h, s)
		}
	}

	// Combining mark: "e\u0301" is 2 code points, 1 grapheme cluster.
	accented := "cafe\u0301"
	testing.expect_value(t, query.codepoint_count(accented), 5)
	testing.expect_value(t, query.grapheme_count(accented), 4)
	testing.expect_value(t, query.grapheme_slice(accented, 3, 4), "e\u0301")
	testing.expect_value(t, query.grapheme_slice(accented, -1, 4), "e\u0301")

	// ZWJ emoji sequence: family (7 code points, 1 grapheme cluster).
	FAMILY :: "👨‍👩‍👧‍👦"
	testing.expect_value(t, query.grapheme_count(FAMILY), 1)
	testing.expect_value(t, query.grapheme_count("a👨‍👩‍👧‍👦b"), 3)
	testing.expect_value(t, query.grapheme_slice("a👨‍👩‍👧‍👦b", 1, 2), FAMILY)

	// Regional indicator flags: Poland (2 code points, 1 grapheme) and two adjacent flags (2 graphemes).
	FLAG_PL :: "🇵🇱"
	testing.expect_value(t, query.grapheme_count(FLAG_PL), 1)
	testing.expect_value(t, query.grapheme_count("🇵🇱🇺🇸"), 2)
	testing.expect_value(t, query.grapheme_slice("🇵🇱🇺🇸", 0, 1), FLAG_PL)
	testing.expect_value(t, query.grapheme_slice("🇵🇱🇺🇸", 1, 2), "🇺🇸")

	// Mixed string split.
	MIXED :: "A" + "e\u0301" + FAMILY + FLAG_PL + "Z"
	testing.expect_value(t, query.grapheme_count(MIXED), 5)
	testing.expect_value(t, query.grapheme_slice(MIXED, 1, 4), "e\u0301" + FAMILY + FLAG_PL)
	testing.expect_value(t, query.grapheme_slice(MIXED, -2, -1), FLAG_PL)
	testing.expect_value(t, query.grapheme_slice(MIXED, 10, 20), "")

	v, ok := query.grapheme_split(h, MIXED)
	testing.expect(t, ok)
	testing.expect_value(t, text_answer(&x, t, v, .Ok), `["A","é","👨‍👩‍👧‍👦","🇵🇱","Z"]`)

	ve, oke := query.grapheme_split(h, "")
	testing.expect(t, oke)
	testing.expect_value(t, text_answer(&x, t, ve, .Ok), `[]`)

	va, oka := query.grapheme_split(h, "abc")
	testing.expect(t, oka)
	testing.expect_value(t, text_answer(&x, t, va, .Ok), `["a","b","c"]`)

	// OOM-safety: tight heap budget returns `(NULL, false)` and leaks zero bytes.
	tight: Test_Heap
	heap_start(&tight)
	tight.h.limit = 64
	defer heap_done(t, &tight)
	_, ok_oom := query.grapheme_split(&tight.h, "abcdefghij")
	testing.expect(t, !ok_oom)
	testing.expect_value(t, tight.h.err.kind, query.Error_Kind.Memory)
	query.clear_error(&tight.h)
}

@(test)
text_splits_on_a_separator_or_into_code_points :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	Case :: struct {
		text, sep, want: string,
	}
	for c in ([]Case{
		{"a,b,,c", ",", `["a","b","","c"]`},
		{",a,", ",", `["","a",""]`},
		{"abc", "x", `["abc"]`},
		{"aXYbXYc", "XY", `["a","b","c"]`},
		{"aaa", "aa", `["","a"]`},
		{"é€𝄞", "", `["é","€","𝄞"]`},
		{"", ",", `[]`},
		{"", "", `[]`},
		{"a", ",,", `["a"]`},
	}) {
		parts, s := query.text_split(h, query.text_borrowed(c.text), c.sep)
		testing.expect_value(t, s, query.Status.Ok)
		testing.expect_value(t, as_json(h, parts), c.want)
		query.release(h, parts)
	}
}

@(test)
code_points_explode_and_implode_back :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	cps, s := query.explode(h, "aé€𝄞")
	testing.expect_value(t, s, query.Status.Ok)
	defer query.release(h, cps)
	testing.expect_value(t, as_json(h, cps), "[97,233,8364,119070]")
	text, bad, s2 := query.implode(h, []i64{97, 233, 8364, 119070})
	testing.expect_value(t, s2, query.Status.Ok)
	testing.expect_value(t, bad, -1)
	testing.expect_value(t, query.text_of(text), "aé€𝄞")
	query.release(h, text)
	for c in ([][]i64{{97, -1}, {0x110000}, {0xD800}, {0xDFFF, 97}, {97, 98, 0xE000 - 1}}) {
		_, bad, s2 = query.implode(h, c)
		testing.expect_value(t, s2, query.Status.Ok)
		testing.expect(t, bad >= 0 && bad < len(c))
	}
	_, bad, _ = query.implode(h, []i64{97, 0xD800})
	testing.expect_value(t, bad, 1)
	empty, bad2, _ := query.implode(h, nil)
	testing.expect_value(t, bad2, -1)
	testing.expect_value(t, query.text_of(empty), "")
	query.release(h, empty)
}

@(test)
ascii_case_leaves_other_bytes_and_repeat_refuses_overflow :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	up, _ := query.ascii_case(h, query.text_borrowed("abcÀé1z"), true)
	testing.expect_value(t, query.text_of(up), "ABCÀé1Z")
	query.release(h, up)
	low, _ := query.ascii_case(h, query.text_borrowed("ABCÀÉ1Z"), false)
	testing.expect_value(t, query.text_of(low), "abcÀÉ1z")
	query.release(h, low)

	rep, s := query.text_repeat(h, query.text_borrowed("ab"), 3)
	testing.expect_value(t, s, query.Status.Ok)
	testing.expect_value(t, query.text_of(rep), "ababab")
	query.release(h, rep)
	none, s2 := query.text_repeat(h, query.text_borrowed("ab"), 0)
	testing.expect_value(t, s2, query.Status.Ok)
	testing.expect_value(t, query.text_of(none), "")
	query.release(h, none)
	_, s3 := query.text_repeat(h, query.text_borrowed("abc"), 1 << 40)
	testing.expect_value(t, s3, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Range)
	query.clear_error(h)
}

@(test)
statistics_keep_integers_exact_and_refuse_non_numbers :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	nums := read_text(t, h, `[3, 1, 2, 10]`)
	defer query.release(h, nums)
	empty := read_text(t, h, `[]`)
	defer query.release(h, empty)

	one :: proc(t: ^testing.T, h: ^query.Heap, name: string, got: query.Value, s: query.Status, want: string) {
		testing.expectf(t, s == .Ok, "%s: status %v", name, s)
		testing.expect_value(t, as_json(h, got), want)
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
	v, s = query.deviation(h, empty)
	one(t, h, "deviation of none", v, s, "null")
	v, s = query.quantile(h, empty, query.double_value(0.5))
	one(t, h, "quantile of none", v, s, "null")

	spread := read_text(t, h, `[2,4,4,4,5,5,7,9]`)
	defer query.release(h, spread)
	dev, ds := query.deviation(h, spread)
	testing.expect_value(t, ds, query.Status.Ok)
	testing.expect_value(t, dev.f, 2)

	freq := read_text(t, h, `["b","a","b","c","a","b"]`)
	defer query.release(h, freq)
	v, s = query.frequency(h, freq)
	one(t, h, "frequency", v, s, `[{"value":"b","count":3},{"value":"a","count":2},{"value":"c","count":1}]`)

	mixed := read_text(t, h, `[1,"x"]`)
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
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	_, s := query.number_format(h, query.double_value(math.nan_f64()), query.text_borrowed("%d"))
	testing.expect_value(t, s, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Range)
	query.clear_error(h)
}

@(test)
grapheme_clusters_join_crlf_and_hangul_jamo :: proc(t: ^testing.T) {
	util.deadline(t)
	testing.expect_value(t, query.grapheme_count("a\r\nb"), 3)
	testing.expect_value(t, query.grapheme_count("각"), 1)
	testing.expect_value(t, query.grapheme_count("각가"), 2)
	testing.expect_value(t, query.grapheme_slice("a\r\nb", 1, 2), "\r\n")
	testing.expect_value(t, query.codepoint_count("a\r\nb"), 4)
}

@(test)
code_point_offsets_count_ill_formed_bytes_one_each :: proc(t: ^testing.T) {
	util.deadline(t)
	testing.expect_value(t, query.codepoint_offset("a\xE2\x82z", 0), 0)
	testing.expect_value(t, query.codepoint_offset("a\xE2\x82z", 2), 3)
	testing.expect_value(t, query.codepoint_offset("a\xE2\x82z", 3), 4)
	testing.expect_value(t, query.codepoint_offset("a\xE2\x82z", 99), 4)
	testing.expect_value(t, query.codepoint_offset("é€x", 2), 5)
	testing.expect_value(t, query.codepoint_offset("é€x", 3), 6)
}

// The answers are jq 1.8.2's for the same bytes decoded from base64: `length`, `explode`, `.[1:3]|explode`,
// `.[2:]|explode` and `split("")`.
@(test)
ill_formed_text_counts_explodes_slices_and_splits_as_jq_does :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	Case :: struct {
		text:   string,
		count:  int,
		cps:    string,
		middle: string,
		tail:   string,
		split:  string,
	}
	cases := [?]Case {
		{"\x80", 1, `[65533]`, `[]`, `[]`, `["�"]`},
		{"\x80\x80", 2, `[65533,65533]`, `[65533]`, `[]`, `["�","�"]`},
		{"\xC0\x80", 2, `[65533,65533]`, `[65533]`, `[]`, `["�","�"]`},
		{"\xC1\xBF", 2, `[65533,65533]`, `[65533]`, `[]`, `["�","�"]`},
		{"\xC2", 1, `[65533]`, `[]`, `[]`, `["�"]`},
		{"\xC2\x41", 2, `[65533,65]`, `[65]`, `[]`, `["�","A"]`},
		{"\x61\xC2", 2, `[97,65533]`, `[65533]`, `[]`, `["a","�"]`},
		{"\xE2\x82", 1, `[65533]`, `[]`, `[]`, `["�"]`},
		{"\xE2\x82\x41", 2, `[65533,65]`, `[65]`, `[]`, `["�","A"]`},
		{"\xE2\x41", 1, `[65533]`, `[]`, `[]`, `["�"]`},
		{"\xE0\x80\x80", 1, `[65533]`, `[]`, `[]`, `["�"]`},
		{"\xE0\x80\x80\x41", 2, `[65533,65]`, `[65]`, `[]`, `["�","A"]`},
		{"\xED\xA0\x80", 1, `[65533]`, `[]`, `[]`, `["�"]`},
		{"\xF0\x9F\x98", 1, `[65533]`, `[]`, `[]`, `["�"]`},
		{"\xF0\x9F\x98\x41", 2, `[65533,65]`, `[65]`, `[]`, `["�","A"]`},
		{"\xF0\x9F\x41\x42", 3, `[65533,65,66]`, `[65,66]`, `[66]`, `["�","A","B"]`},
		{"\xF4\x90\x80\x80", 1, `[65533]`, `[]`, `[]`, `["�"]`},
		{"\xF4\x80\x80\x80", 1, `[1048576]`, `[]`, `[]`, `["􀀀"]`},
		{"\xF5\x80\x80\x80", 4, `[65533,65533,65533,65533]`, `[65533,65533]`, `[65533,65533]`, `["�","�","�","�"]`},
		{"\xFF", 1, `[65533]`, `[]`, `[]`, `["�"]`},
		{"\x41\xFF\x42", 3, `[65,65533,66]`, `[65533,66]`, `[66]`, `["A","�","B"]`},
		{"\xE2\x82\xAC\x80", 2, `[8364,65533]`, `[65533]`, `[]`, `["€","�"]`},
		{"\x41\x80\xE2\x82\xAC", 3, `[65,65533,8364]`, `[65533,8364]`, `[8364]`, `["A","�","€"]`},
		{"\xC3\xA9\xC3", 2, `[233,65533]`, `[65533]`, `[]`, `["é","�"]`},
		{"\xF0\x9F\x98\x80\x80", 2, `[128512,65533]`, `[65533]`, `[]`, `["😀","�"]`},
		{"\xE2\x82\xE2\x82\xAC", 2, `[65533,8364]`, `[8364]`, `[]`, `["�","€"]`},
		{"\xF0\x80\x80\x80\x41", 2, `[65533,65]`, `[65]`, `[]`, `["�","A"]`},
		{"\xF8\x88\x80\x80\x80", 5, `[65533,65533,65533,65533,65533]`, `[65533,65533]`, `[65533,65533,65533]`, `["�","�","�","�","�"]`},
	}
	exploded :: proc(h: ^query.Heap, s: string) -> string {
		cps, st := query.explode(h, s)
		defer query.release(h, cps)
		return strings.clone(as_json(h, cps), context.temp_allocator) if st == .Ok else ""
	}
	for c in cases {
		testing.expectf(t, query.codepoint_count(c.text) == c.count, "%q counts %d, want %d", c.text, query.codepoint_count(c.text), c.count)
		got := exploded(h, c.text)
		testing.expectf(t, got == c.cps, "%q explodes to %s, want %s", c.text, got, c.cps)
		lo := query.codepoint_offset(c.text, 1)
		hi := lo + query.codepoint_offset(c.text[lo:], 2)
		got = exploded(h, c.text[lo:hi])
		testing.expectf(t, got == c.middle, "%q [1:3] is %s, want %s", c.text, got, c.middle)
		got = exploded(h, c.text[query.codepoint_offset(c.text, 2):])
		testing.expectf(t, got == c.tail, "%q [2:] is %s, want %s", c.text, got, c.tail)
		parts, st := query.text_split(h, query.text_borrowed(c.text), "")
		testing.expect_value(t, st, query.Status.Ok)
		got = strings.clone(as_json(h, parts), context.temp_allocator)
		testing.expectf(t, got == c.split, "%q splits to %s, want %s", c.text, got, c.split)
		query.release(h, parts)
	}
}

// The answers are jq 1.8.2's `tojson` and its ASCII-only output for the same bytes decoded from base64.
@(test)
ill_formed_text_writes_one_replacement_per_sequence_as_jq_does :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	Case :: struct {
		text, plain, ascii: string,
	}
	cases := [?]Case {
		{"\x80\x80", `"��"`, `"\ufffd\ufffd"`},
		{"\xC0\x80", `"��"`, `"\ufffd\ufffd"`},
		{"\xE2\x82", `"�"`, `"\ufffd"`},
		{"\xE2\x82\x41", `"�A"`, `"\ufffdA"`},
		{"\xE2\x41", `"�"`, `"\ufffd"`},
		{"\xE0\x80\x80\x41", `"�A"`, `"\ufffdA"`},
		{"\xED\xA0\x80", `"�"`, `"\ufffd"`},
		{"\xF0\x9F\x98\x41", `"�A"`, `"\ufffdA"`},
		{"\xF0\x9F\x41\x42", `"�AB"`, `"\ufffdAB"`},
		{"\xF4\x90\x80\x80", `"�"`, `"\ufffd"`},
		{"\xF4\x80\x80\x80", `"􀀀"`, `"\udbc0\udc00"`},
		{"\xF5\x80\x80\x80", `"����"`, `"\ufffd\ufffd\ufffd\ufffd"`},
		{"\x41\xFF\x42", `"A�B"`, `"A\ufffdB"`},
		{"\xE2\x82\xAC\x80", `"€�"`, `"\u20ac\ufffd"`},
		{"\xC3\xA9\xC3", `"é�"`, `"\u00e9\ufffd"`},
		{"\x22\xE2\x82\x5C", `"\"�\\"`, `"\"\ufffd\\"`},
		{"\xF8\x88\x80\x80\x80", `"�����"`, `"\ufffd\ufffd\ufffd\ufffd\ufffd"`},
	}
	for c in cases {
		for ascii in ([2]bool{false, true}) {
			got := make([dynamic]u8)
			testing.expect_value(t, query.write_text(&x.h, &got, c.text, ascii), query.Status.Ok)
			want := c.ascii if ascii else c.plain
			testing.expectf(t, string(got[:]) == want, "%q ascii %v: %s, want %s", c.text, ascii, string(got[:]), want)
			delete(got)
		}
	}
}

// The answers are jq 1.8.2's `[trim, ltrim, rtrim]` for the same bytes decoded from base64.
@(test)
ill_formed_text_trims_as_jq_does :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	Case :: struct {
		text, want: string,
	}
	cases := [?]Case {
		{"\x20\xE2\x82\x20", `["�","� "," �"]`},
		{"\xE2\x20", `["�","�","�"]`},
		{"\x20\xE2\x20", `["�","�"," �"]`},
		{"\xE2\x82\x20\x20", `["�","�  ","�"]`},
		{"\x20\xF0\x9F\x98\x20", `["�","� "," �"]`},
		{"\xF0\x20\x20", `["�","�","�"]`},
		{"\xF0\xC3\xA9", `["�","�","�"]`},
		{"\x20\xF0\xC3\xA9", `["�","�"," �"]`},
		{"\xE3\x80\x80\x80\x80", `["��","��","　��"]`},
		{"\x20\x80\x20", `["�","� "," �"]`},
		{"\xC2\xA0\xE2\x82", `["�","�"," �"]`},
		{"\x41\x20\xE2\x41", `["A �","A �","A �"]`},
	}
	for c in cases {
		b := strings.builder_make(context.temp_allocator)
		strings.write_byte(&b, '[')
		for side, i in ([3][2]bool{{true, true}, {true, false}, {false, true}}) {
			v, st := query.text_trim(h, query.text_borrowed(c.text), side[0], side[1])
			testing.expect_value(t, st, query.Status.Ok)
			if i > 0 {
				strings.write_byte(&b, ',')
			}
			strings.write_string(&b, as_json(h, v))
			query.release(h, v)
		}
		strings.write_byte(&b, ']')
		testing.expectf(t, strings.to_string(b) == c.want, "%q trims to %s, want %s", c.text, strings.to_string(b), c.want)
	}
}

// The answers are jq 1.8.2's `[split("A"), split("*"), split("B")]` for the same bytes decoded from base64.
@(test)
ill_formed_text_splits_on_a_separator_as_jq_does :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	Case :: struct {
		text, want: string,
	}
	cases := [?]Case {
		{"\xE2\x82\x2A\x42", `[["�*B"],["�","B"],["�*",""]]`},
		{"\xE2\x41", `[["�"],["�"],["�"]]`},
		{"\x41\xE2\x82\x41\x42", `[["","�","B"],["A�AB"],["A�A",""]]`},
		{"\xF0\x9F\x41\x42", `[["�","B"],["�AB"],["�A",""]]`},
		{"\x80\x41", `[["�",""],["�A"],["�A"]]`},
		{"\xF0\x9F\x98\x41\x42", `[["�","B"],["�AB"],["�A",""]]`},
		{"\x41\x41", `[["","",""],["AA"],["AA"]]`},
		{"\xC3\xA9\x41\xE2", `[["é","�"],["éA�"],["éA�"]]`},
	}
	for c in cases {
		b := strings.builder_make(context.temp_allocator)
		strings.write_byte(&b, '[')
		for sep, i in ([3]string{"A", "*", "B"}) {
			v, st := query.text_split(h, query.text_borrowed(c.text), sep)
			testing.expect_value(t, st, query.Status.Ok)
			if i > 0 {
				strings.write_byte(&b, ',')
			}
			strings.write_string(&b, as_json(h, v))
			query.release(h, v)
		}
		strings.write_byte(&b, ']')
		testing.expectf(t, strings.to_string(b) == c.want, "%q splits to %s, want %s", c.text, strings.to_string(b), c.want)
	}
}

@(private)
reference_json_text :: proc(b: ^strings.Builder, s: string, ascii: bool) {
	unit :: proc(b: ^strings.Builder, u: u32) {
		HEX := "0123456789abcdef"
		strings.write_string(b, `\u`)
		for shift := int(12); shift >= 0; shift -= 4 {
			strings.write_byte(b, HEX[u >> uint(shift) & 15])
		}
	}
	strings.write_byte(b, '"')
	for i := 0; i < len(s); {
		c := s[i]
		switch {
		case c == '"':  strings.write_string(b, `\"`)
		case c == '\\': strings.write_string(b, `\\`)
		case c == '\n': strings.write_string(b, `\n`)
		case c == '\t': strings.write_string(b, `\t`)
		case c == '\r': strings.write_string(b, `\r`)
		case c == '\b': strings.write_string(b, `\b`)
		case c == '\f': strings.write_string(b, `\f`)
		case c < 0x20 || c == 0x7F: unit(b, u32(c))
		case c < 0x7F: strings.write_byte(b, c)
		case:
			r, w, ok := query.utf8_sequence(s, i)
			switch {
			case ascii && r < 0x10000: unit(b, u32(r))
			case ascii:
				unit(b, 0xD800 + (u32(r) - 0x10000) >> 10)
				unit(b, 0xDC00 + (u32(r) - 0x10000) & 0x3FF)
			case !ok: strings.write_string(b, "�")
			case: strings.write_string(b, s[i:i + w])
			}
			i += w
			continue
		}
		i += 1
	}
	strings.write_byte(b, '"')
}

@(test)
json_text_matches_a_byte_by_byte_writer_at_every_length :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)

	specials := [?]string{"", "\"", "\\", "\n", "\x00", "\x1f", "\x7f", "\xff", "\xc3\xa9", "\xf0\x9f\x98\x80", "\xe2\x82"}
	for length in 0 ..= 46 {
		for sp in specials {
			if len(sp) > length {
				continue
			}
			for at in 0 ..< 3 {
				buf := make([]u8, length)
				for i in 0 ..< length {
					buf[i] = 'a' + u8(i % 26)
				}
				pos := 0 if at == 0 else length - len(sp) if at == 1 else (length - len(sp)) / 2
				copy(buf[pos:], sp)
				for ascii in ([2]bool{false, true}) {
					want: strings.Builder
					strings.builder_init(&want)
					reference_json_text(&want, string(buf), ascii)
					got := make([dynamic]u8)
					testing.expect_value(t, query.write_text(&x.h, &got, string(buf), ascii), query.Status.Ok)
					testing.expectf(t, string(got[:]) == strings.to_string(want), "length %d special %q at %d ascii %v: %q, want %q", length, sp, at, ascii, string(got[:]), strings.to_string(want))
					delete(got)
					strings.builder_destroy(&want)
				}
				delete(buf)
			}
		}
	}
}
