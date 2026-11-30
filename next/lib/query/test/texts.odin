package query_test

import "core:math"
import "core:strings"
import "core:testing"
import "stury:lib/query"
import "stury:testkit"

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
	testkit.deadline(t)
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
	testkit.deadline(t)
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
	testkit.deadline(t)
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
	_, fault, _ := query.decode_base(h, "Pz4/Pg", .Base64_Url)
	testing.expect_value(t, fault, query.Decode_Fault.Bad_Digit)
	_, fault, _ = query.decode_base(h, "a", .Base64_Url)
	testing.expect_value(t, fault, query.Decode_Fault.Lone_Digit)
	// A byte that is no UTF-8 is read as U+FFFD.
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
	testkit.deadline(t)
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
	testkit.deadline(t)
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
	testkit.deadline(t)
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
	testkit.deadline(t)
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
	for bad in ([]query.Value{query.text_borrowed("a"), query.int_value(1), query.NULL}) {
		_, s := query.pointer_tokens(h, bad)
		testing.expect_value(t, s, query.Status.Error)
		testing.expect_value(t, h.err.op, query.Op.Pointer)
		query.clear_error(h)
	}
	for c in ([]struct {
		token: string,
		index: i64,
		ok:    bool,
	}{{"0", 0, true}, {"12", 12, true}, {"01", 0, false}, {"-", 0, false}, {"", 0, false}, {"2147483648", 0, false}}) {
		i, ok := query.pointer_index(c.token)
		testing.expectf(t, ok == c.ok && (!ok || i == c.index), "%q", c.token)
	}
}

@(test)
addresses_are_read_classed_and_written_canonically :: proc(t: ^testing.T) {
	testkit.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	valid := [?]string{"1.2.3.4", "::ffff:1.2.3.4", "2001:db8::", "::", "::1", "1:2:3:4:5:6:7:8", "255.255.255.255"}
	invalid := [?]string{
		"01.2.3.4", "1.2.3", "::1::", "fe80::1%eth0", "1.2.3.256", "", "1:2:3:4:5:6:7:8:9", "12345::", "[::1]",
		"1.2.3.4.", "1.2.3.", "::ffff:1.2.3.4.", "::1.2.3.", "::1.", "1:2:3:4:5:6:7:8.", ".",
		"1.2.3.4:", "::1:", "1::2:", "1:2:3:4:5:6:7:8:", "1:2:3:4:5:6:7:", "1:2:3:4:5:6:1.2.3.4:",
		":1::", ":1:2:3:4:5:6:7", ":", ":::", "1:::", ":::1",
		":::1:2:3:4:1.2.3.4", "::1::2:3:4:1.2.3.4", "::1:2:3:4:5:6:1.2.3.4",
		"::1:2:3:4:5:01.2.3.4", "::1:2:3:4:5:1.2.3.", "::1:2:3:4:5:1.2.3.4.",
	}
	for s in valid {
		testing.expect(t, query.ip_valid(query.text_borrowed(s)), s)
	}
	for s in invalid {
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
	testkit.deadline(t)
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
	bad_cidrs := [?]query.Value{
		query.text_borrowed("10.0.0.0/33"),
		query.text_borrowed("10.0.0.0"),
		query.text_borrowed("10.0.0.0/"),
		query.int_value(1),
		query.text_borrowed("10.0.0.0./8"),
		query.text_borrowed("10.0.0./8"),
		query.text_borrowed("10.0.0.0:/8"),
		query.text_borrowed("::1:/128"),
		query.text_borrowed("1::2:/64"),
		query.text_borrowed("1:2:3:4:5:6:7:8:/128"),
		query.text_borrowed(":1::/64"),
		query.text_borrowed(":::/0"),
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
		query.text_borrowed(":::1:2:3:4:1.2.3.4"),
		query.text_borrowed("::1::2:3:4:1.2.3.4"),
		query.text_borrowed("::1:2:3:4:5:6:1.2.3.4"),
		query.text_borrowed("::1:2:3:4:5:01.2.3.4"),
		query.text_borrowed("::1:2:3:4:5:1.2.3."),
		query.text_borrowed("::1:2:3:4:5:1.2.3.4."),
	}
	for bad in bad_cidrs {
		_, s := query.ip_in_cidr(h, query.text_borrowed("10.1.2.3"), bad)
		testing.expect_value(t, s, query.Status.Error)
		testing.expect_value(t, h.err.detail, "is not a CIDR network")
		query.clear_error(h)
	}
}

@(test)
a_format_text_writes_a_number :: proc(t: ^testing.T) {
	testkit.deadline(t)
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
	_, _ = query.number_format(h, query.double_value(math.inf_f64(1)), query.text_borrowed("%d"))
	testing.expect_value(t, h.err.kind, query.Error_Kind.Range)
	query.clear_error(h)
}

@(test)
base_decoding_names_the_first_fault_jq_would :: proc(t: ^testing.T) {
	testkit.deadline(t)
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
grapheme_clusters_count_slice_and_split :: proc(t: ^testing.T) {
	testkit.deadline(t)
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
decoded_bytes_that_are_not_text_count_as_jq_counts_them :: proc(t: ^testing.T) {
	testkit.deadline(t)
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

@(test)
code_point_offsets_count_ill_formed_bytes_one_each :: proc(t: ^testing.T) {
	testkit.deadline(t)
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
	testkit.deadline(t)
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
	testkit.deadline(t)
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
	testkit.deadline(t)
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
	testkit.deadline(t)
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
