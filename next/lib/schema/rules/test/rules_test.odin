package rules_tests

import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:cbor"
import "stury:json"
import "stury:lib/base/regex"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"
import "stury:msgpack"
import "stury:testkit"
import "stury:toml"
import "stury:xml"
import "stury:yaml"

@(test)
formats_date_time_and_duration :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// date
	testing.expect(t, rules.format_valid(.Date, "2024-02-29"))
	testing.expect(t, rules.format_valid(.Date, "2000-02-29"))
	testing.expect(t, !rules.format_valid(.Date, "2023-02-29"))
	testing.expect(t, !rules.format_valid(.Date, "1900-02-29"))
	testing.expect(t, !rules.format_valid(.Date, "2024-13-01"))
	testing.expect(t, !rules.format_valid(.Date, "2024-04-31"))

	// time (including leap second at UTC 23:59)
	testing.expect(t, rules.format_valid(.Time, "23:59:60Z"))
	testing.expect(t, rules.format_valid(.Time, "00:59:60+01:00"))
	testing.expect(t, rules.format_valid(.Time, "22:59:60-01:00"))
	testing.expect(t, rules.format_valid(.Time, "12:34:56.789123456z"))
	testing.expect(t, !rules.format_valid(.Time, "23:58:60Z"))
	testing.expect(t, !rules.format_valid(.Time, "23:59:60+01:00"))
	testing.expect(t, !rules.format_valid(.Time, "12:34:56.Z"))
	testing.expect(t, !rules.format_valid(.Time, "24:00:00Z"))

	// date-time
	testing.expect(t, rules.format_valid(.Date_Time, "2024-02-29T23:59:60Z"))
	testing.expect(t, rules.format_valid(.Date_Time, "2024-02-29t00:59:60+01:00"))
	testing.expect(t, !rules.format_valid(.Date_Time, "2024-02-29 23:59:59Z"))
	testing.expect(t, !rules.format_valid(.Date_Time, "2023-02-29T00:00:00Z"))

	// duration
	testing.expect(t, rules.format_valid(.Duration, "P3Y6M4DT12H30M5S"))
	testing.expect(t, rules.format_valid(.Duration, "P4W"))
	testing.expect(t, rules.format_valid(.Duration, "PT1S"))
	testing.expect(t, !rules.format_valid(.Duration, "P"))
	testing.expect(t, !rules.format_valid(.Duration, "PT"))
	testing.expect(t, !rules.format_valid(.Duration, "P1Y2W"))
	testing.expect(t, !rules.format_valid(.Duration, "P1DT"))
	testing.expect(t, !rules.format_valid(.Duration, "P1Y2D")) // gap M missing per RFC 3339 Appendix A
}

@(test)
formats_network_and_idna :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// ipv4
	testing.expect(t, rules.format_valid(.Ipv4, "192.168.0.1"))
	testing.expect(t, rules.format_valid(.Ipv4, "0.0.0.0"))
	testing.expect(t, rules.format_valid(.Ipv4, "255.255.255.255"))
	testing.expect(t, !rules.format_valid(.Ipv4, "01.0.0.1"))
	testing.expect(t, !rules.format_valid(.Ipv4, "256.0.0.1"))
	testing.expect(t, !rules.format_valid(.Ipv4, "1.2.3"))
	testing.expect(t, !rules.format_valid(.Ipv4, "1.2.3.4."))

	// ipv6
	testing.expect(t, rules.format_valid(.Ipv6, "::1"))
	testing.expect(t, rules.format_valid(.Ipv6, "2001:db8::8a2e:370:7334"))
	testing.expect(t, rules.format_valid(.Ipv6, "::ffff:192.0.2.128"))
	testing.expect(t, rules.format_valid(.Ipv6, "fe80::"))
	testing.expect(t, !rules.format_valid(.Ipv6, "2001::db8::1"))
	testing.expect(t, !rules.format_valid(.Ipv6, "1:2:3:4:5:6:7:8:9"))
	testing.expect(t, !rules.format_valid(.Ipv6, "1::2:"))

	// hostname & idn-hostname
	testing.expect(t, rules.format_valid(.Hostname, "example.com"))
	testing.expect(t, rules.format_valid(.Hostname, "sub-1.example.co.uk"))
	testing.expect(t, !rules.format_valid(.Hostname, "-bad.example.com"))
	testing.expect(t, !rules.format_valid(.Hostname, "bad-.example.com"))
	testing.expect(t, !rules.format_valid(.Hostname, "ex_ample.com"))
	testing.expect(t, !rules.format_valid(.Hostname, "bücher.example"))
	testing.expect(t, rules.format_valid(.Idn_Hostname, "bücher.example"))
	testing.expect(t, rules.format_valid(.Idn_Hostname, "xn--bcher-kva.example"))
	testing.expect(t, rules.format_valid(.Idn_Hostname, "日本語.jp"))
	// Context-O middle dot U+00B7 only between 'l' and 'l'
	testing.expect(t, rules.format_valid(.Idn_Hostname, "l\u00B7l.example"))
	testing.expect(t, !rules.format_valid(.Idn_Hostname, "a\u00B7b.example"))
	// Context-O Greek Keraia U+0375 before Greek letter
	testing.expect(t, rules.format_valid(.Idn_Hostname, "\u0375\u03B1.example"))
	testing.expect(t, !rules.format_valid(.Idn_Hostname, "\u0375a.example"))
	// Context-O Hebrew Geresh U+05F3 after Hebrew letter
	testing.expect(t, rules.format_valid(.Idn_Hostname, "\u05D0\u05F3.example"))
	testing.expect(t, !rules.format_valid(.Idn_Hostname, "a\u05F3.example"))
	// Leading combining mark refused
	testing.expect(t, !rules.format_valid(.Idn_Hostname, "\u0300a.example"))
	// Bidi rule: mixing LTR and RTL in one label refused
	testing.expect(t, !rules.format_valid(.Idn_Hostname, "a\u05D0.example"))

	// email & idn-email
	testing.expect(t, rules.format_valid(.Email, "user.name+tag@example.com"))
	testing.expect(t, rules.format_valid(.Email, `"quoted user"@example.com`))
	testing.expect(t, rules.format_valid(.Email, "user@[192.168.0.1]"))
	testing.expect(t, rules.format_valid(.Email, "user@[IPv6:2001:db8::1]"))
	testing.expect(t, !rules.format_valid(.Email, ".leading@example.com"))
	testing.expect(t, !rules.format_valid(.Email, "two..dots@example.com"))
	testing.expect(t, !rules.format_valid(.Email, "üser@bücher.example"))
	testing.expect(t, rules.format_valid(.Idn_Email, "üser@bücher.example"))
}

@(test)
formats_uri_iri_uuid_pointer_regex :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// uri & uri-reference
	testing.expect(t, rules.format_valid(.Uri, "https://example.com:8080/a/b?x=1#frag"))
	testing.expect(t, rules.format_valid(.Uri, "http://[v1.fe80::a+en1]/"))
	testing.expect(t, !rules.format_valid(.Uri, "/relative/path"))
	testing.expect(t, !rules.format_valid(.Uri, "https://example.com/bad%2"))
	testing.expect(t, rules.format_valid(.Uri_Reference, "/relative/path"))
	testing.expect(t, rules.format_valid(.Uri_Reference, "#frag"))
	testing.expect(t, rules.format_valid(.Uri_Reference, "a:b/c"))
	testing.expect(t, !rules.format_valid(.Uri_Reference, "1a:b")) // invalid scheme starting with digit

	// iri & iri-reference
	testing.expect(t, rules.format_valid(.Iri, "https://bücher.example/über?q=日本語"))
	testing.expect(t, !rules.format_valid(.Uri, "https://bücher.example/über"))
	testing.expect(t, rules.format_valid(.Iri_Reference, "/über/straße"))

	// uri-template
	testing.expect(t, rules.format_valid(.Uri_Template, "https://example.com/{id}/search{?q,lang}"))
	testing.expect(t, rules.format_valid(.Uri_Template, "https://example.com/{var:3}/{list*}"))
	testing.expect(t, !rules.format_valid(.Uri_Template, "https://example.com/{unclosed"))
	testing.expect(t, !rules.format_valid(.Uri_Template, "https://example.com/{var:0}"))
	testing.expect(t, !rules.format_valid(.Uri_Template, "https://example.com/{var,}"))

	// uuid
	testing.expect(t, rules.format_valid(.Uuid, "550e8400-e29b-41d4-a716-446655440000"))
	testing.expect(t, rules.format_valid(.Uuid, "550E8400-E29B-41D4-A716-446655440000"))
	testing.expect(t, !rules.format_valid(.Uuid, "550e8400-e29b-41d4-a716-44665544000"))
	testing.expect(t, !rules.format_valid(.Uuid, "550e8400-e29b-41d4-a716-44665544000g"))

	// json-pointer & relative-json-pointer
	testing.expect(t, rules.format_valid(.Json_Pointer, ""))
	testing.expect(t, rules.format_valid(.Json_Pointer, "/a/b~0c/d~1e"))
	testing.expect(t, !rules.format_valid(.Json_Pointer, "a/b"))
	testing.expect(t, !rules.format_valid(.Json_Pointer, "/a~2b"))
	testing.expect(t, !rules.format_valid(.Json_Pointer, "/a~"))
	testing.expect(t, rules.format_valid(.Relative_Json_Pointer, "0#"))
	testing.expect(t, rules.format_valid(.Relative_Json_Pointer, "1/foo/0"))
	testing.expect(t, rules.format_valid(.Relative_Json_Pointer, "2+1/bar"))
	testing.expect(t, !rules.format_valid(.Relative_Json_Pointer, "01/a"))
	testing.expect(t, !rules.format_valid(.Relative_Json_Pointer, "/a"))

	// regex (ECMA-262)
	testing.expect(t, rules.format_valid(.Regex, `^[a-z]+\d{2,4}$`))
	testing.expect(t, rules.format_valid(.Regex, `\p{Script=Greek}+`))
	testing.expect(t, !rules.format_valid(.Regex, `[unclosed`))
	testing.expect(t, !rules.format_valid(.Regex, `(`))

	// format_of lookup
	testing.expect_value(t, rules.format_of("date-time"), rules.String_Format.Date_Time)
	testing.expect_value(t, rules.format_of("idn-hostname"), rules.String_Format.Idn_Hostname)
	testing.expect_value(t, rules.format_of("unknown-format"), rules.String_Format.None)
}

@(test)
decimals_exact_and_multiple_of :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testing.expect_value(t, rules.decimal_compare(rules.decimal_of("1"), rules.decimal_of("1.00")), 0)
	testing.expect_value(t, rules.decimal_compare(rules.decimal_of("1e2"), rules.decimal_of("100")), 0)
	testing.expect_value(t, rules.decimal_compare(rules.decimal_of("-0.0"), rules.decimal_of("0")), 0)
	testing.expect_value(t, rules.decimal_compare(rules.decimal_of("-1e-400"), rules.decimal_of("0")), -1)
	testing.expect_value(t, rules.decimal_compare(rules.decimal_of("1e100000000000000000000000000000000"), rules.decimal_of("1e99999999999999999999999999999999")), 1)

	mult, exact := rules.decimal_multiple_of(rules.decimal_of("0.3"), rules.decimal_of("0.1"))
	testing.expect(t, mult && exact)
	mult, exact = rules.decimal_multiple_of(rules.decimal_of("0.35"), rules.decimal_of("0.1"))
	testing.expect(t, !mult && exact)
	mult, exact = rules.decimal_multiple_of(rules.decimal_of("1e400"), rules.decimal_of("0.25"))
	testing.expect(t, mult && exact)

	testing.expect(t, rules.integral(rules.decimal_of("1.00")))
	testing.expect(t, rules.integral(rules.decimal_of("1e2")))
	testing.expect(t, !rules.integral(rules.decimal_of("1.5")))

	b := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&b)
	rules.write_decimal(&b, rules.decimal_of("12.3400"))
	testing.expect_value(t, strings.to_string(b), "12.34")
}

@(test)
values_equal_and_hash :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Mathematical numeric equality & hash identity across representations
	nums := [?]rules.Value{i64(42), u64(42), f64(42.0), rules.Number_Text{"42.00"}, rules.Number_Text{"4.2e1"}}
	h0, herr0 := rules.value_hash(nums[0])
	testing.expect(t, herr0 == nil)
	for n in nums[1:] {
		eq, eerr := rules.value_equal(nums[0], n)
		testing.expect(t, eerr == nil && eq)
		hn, herr := rules.value_hash(n)
		testing.expect(t, herr == nil && hn == h0)
	}
	eq_diff, derr := rules.value_equal(i64(42), i64(43))
	testing.expect(t, derr == nil && !eq_diff)

	// Unordered object equality & Node_Ref cross-equality
	doc, err := json.build(transmute([]u8)string(`{"b": [1.0, true], "a": "hi"}`))
	testing.expect(t, err == nil)
	defer tape.destroy(&doc)

	arr_elems := [?]rules.Value{i64(1), true}
	obj_mems := [?]rules.Member_Value{{"a", "hi"}, {"b", arr_elems[:]}}
	prog_val: rules.Value = obj_mems[:]
	doc_val: rules.Value = rules.Node_Ref{&doc, tape.ROOT}
	eq_obj, oerr := rules.value_equal(prog_val, doc_val)
	testing.expect(t, oerr == nil && eq_obj)
	hp, hperr := rules.value_hash(prog_val)
	hd, hderr := rules.value_hash(doc_val)
	testing.expect(t, hperr == nil && hderr == nil && hp == hd)

	// Leaf regex + steps budget
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	leaf_node := rules.Node{kinds = {.String}, rules = {pattern = `^(a+)+$`, min_length = 2}, array = -1, object = -1}
	leaf, refused, _ := rules.leaf_of(&leaf_node, {}, mem.dynamic_arena_allocator(&arena))
	testing.expect_value(t, refused, "")
	scratch, serr := regex.scratch_make(context.allocator)
	testing.expect_value(t, serr.kind, regex.Error_Kind.None)
	defer regex.scratch_destroy(&scratch)
	fails, rerr := rules.judge_string(&leaf, "aaa", &scratch)
	testing.expect(t, fails == {} && rerr.kind == .None)
	fails, rerr = rules.judge_string(&leaf, "a", &scratch)
	testing.expect(t, .Too_Short in fails && rerr.kind == .None)
}

@(test)
review_regressions_rules :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// A-C1: heap-allocated decimal bounds cloned into leaf arena survive freeing source strings (ASan check)
	{
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
		defer mem.dynamic_arena_destroy(&arena)
		min_s := strings.clone("0.5")
		max_s := strings.clone("10.25")
		mul_s := strings.clone("0.25")
		bound_node := rules.Node{kinds = {.Number}, rules = {minimum = min_s, maximum = max_s, multiple_of = mul_s}, array = -1, object = -1}
		leaf, refused, _ := rules.leaf_of(&bound_node, {}, mem.dynamic_arena_allocator(&arena))
		delete(min_s)
		delete(max_s)
		delete(mul_s)
		testing.expect_value(t, refused, "")
		testing.expect(t, rules.judge_number(&leaf, "1.25", nil) == {})
		testing.expect(t, .Below_Minimum in rules.judge_number(&leaf, "0.25", nil))
		testing.expect(t, .Not_Multiple in rules.judge_number(&leaf, "1.1", nil))
	}

	// A-C4 & A-M4: merged refuses conflicting asserted formats & conflicting markup, compares multiple_of numerically
	{
		n := rules.Node{kinds = {.String}, rules = {format = "email", assert_format = true}, array = -1, object = -1}
		_, clash := rules.merged(&n, {format = "ipv4", assert_format = true})
		testing.expect_value(t, clash, "format")

		nm := rules.Node{kinds = {.String}, rules = {markup = .Element}, array = -1, object = -1}
		_, mclash := rules.merged(&nm, {markup = .Attribute})
		testing.expect_value(t, mclash, "markup")

		n_mul := rules.Node{kinds = {.Number}, rules = {multiple_of = "0.5"}, array = -1, object = -1}
		_, mul_clash := rules.merged(&n_mul, {multiple_of = "0.50"})
		testing.expect_value(t, mul_clash, "")
		_, mul_clash2 := rules.merged(&n_mul, {multiple_of = "0.25"})
		testing.expect_value(t, mul_clash2, "multipleOf")
	}

	// A-C5: XML `.Group` repeated sibling elements equal virtual []Value arrays
	{
		xdoc, xerr := xml.build(transmute([]u8)string(`<root><x>1</x><x>2</x></root>`))
		testing.expect(t, xerr == nil)
		defer tape.destroy(&xdoc)
		xdoc2, xerr2 := xml.build(transmute([]u8)string(`<root><x>1</x><x>3</x></root>`))
		testing.expect(t, xerr2 == nil)
		defer tape.destroy(&xdoc2)
		xdoc3, xerr3 := xml.build(transmute([]u8)string(`<root><x>9</x><x>2</x></root>`))
		testing.expect(t, xerr3 == nil)
		defer tape.destroy(&xdoc3)
		eq_diff, e1 := rules.value_equal(rules.Node_Ref{&xdoc, tape.ROOT}, rules.Node_Ref{&xdoc2, tape.ROOT})
		testing.expect(t, e1 == nil && !eq_diff, "XML .Group repeated elements with different second child must not compare equal")
		eq_first_diff, e1b := rules.value_equal(rules.Node_Ref{&xdoc, tape.ROOT}, rules.Node_Ref{&xdoc3, tape.ROOT})
		testing.expect(t, e1b == nil && !eq_first_diff, "XML .Group repeated elements with different first child must not compare equal")
		eq_same, e2 := rules.value_equal(rules.Node_Ref{&xdoc, tape.ROOT}, rules.Node_Ref{&xdoc, tape.ROOT})
		testing.expect(t, e2 == nil && eq_same)

		// Cross-compare XML `.Group` document against programmatic `[]Member_Value` with virtual array
		x_items := [2]rules.Value{"1", "2"}
		inner_mems := [1]rules.Member_Value{{key = "x", value = x_items[:]}}
		root_mems := [1]rules.Member_Value{{key = "root", value = inner_mems[:]}}
		prog_xml: rules.Value = root_mems[:]
		eq_prog, e3 := rules.value_equal(rules.Node_Ref{&xdoc, tape.ROOT}, prog_xml)
		testing.expect(t, e3 == nil && eq_prog)
		hx, hxe := rules.value_hash(rules.Node_Ref{&xdoc, tape.ROOT})
		hp, hpe := rules.value_hash(prog_xml)
		testing.expect(t, hxe == nil && hpe == nil && hx == hp)
	}

	// A-H1: NaN != NaN, +Inf == +Inf, -Inf == -Inf, TOML underscored float exact decimal equality
	{
		nan_v: rules.Value = math.nan_f64()
		pinf_v: rules.Value = math.inf_f64(1)
		ninf_v: rules.Value = math.inf_f64(-1)
		eq_nan, _ := rules.value_equal(nan_v, nan_v)
		testing.expect(t, !eq_nan)
		eq_pinf, _ := rules.value_equal(pinf_v, pinf_v)
		testing.expect(t, eq_pinf)
		eq_infs, _ := rules.value_equal(pinf_v, ninf_v)
		testing.expect(t, !eq_infs)

		tdoc, terr := toml.build(transmute([]u8)string("v = 1_000.25\n"))
		testing.expect(t, terr == nil)
		defer tape.destroy(&tdoc)
		m := [1]rules.Member_Value{{key = "v", value = rules.Number_Text{"1000.25"}}}
		eq_t, et := rules.value_equal(rules.Value(m[:]), rules.Node_Ref{&tdoc, tape.ROOT})
		testing.expect(t, et == nil && eq_t)
	}

	// A-M2 & A-M3: idn-hostname ab--cd, C1 controls in mailbox, single quote in uri-template
	{
		testing.expect(t, !rules.format_valid(.Idn_Hostname, "ab--cd.example"))
		testing.expect(t, !rules.format_valid(.Idn_Email, "bad\u0085user@example.com"))
		bad_utf8 := [?]u8{'a', 0xff, '@', 'b', '.', 'c'}
		testing.expect(t, !rules.format_valid(.Idn_Email, string(bad_utf8[:])))
		testing.expect(t, !rules.format_valid(.Uri_Template, "https://example.com/it's/{id}"))
	}

	// Polish B1: combined `const` + `enum` with container operands must refuse cleanly (NOT compile to an unsatisfiable enum)!
	{
		obj_a := [1]rules.Member_Value{{key = "a", value = i64(1)}}
		obj_b := [1]rules.Member_Value{{key = "b", value = i64(2)}}
		enum_vals := [2]rules.Value{rules.Value(obj_a[:]), rules.Value(obj_b[:])}
		n := rules.Node{
			kinds = rules.EVERY_KIND,
			const_of = rules.Value(obj_a[:]),
			has_enum = true,
			enum_of = enum_vals[:],
			array = -1,
			object = -1,
		}
		_, refused, _ := rules.leaf_of(&n, {})
		testing.expect_value(t, refused, "const")

		// Scalar `const` + `enum` containing a container also refuses cleanly as "enum".
		mix_vals := [2]rules.Value{i64(1), rules.Value(obj_a[:])}
		n2 := rules.Node{
			kinds = rules.EVERY_KIND,
			const_of = i64(1),
			has_enum = true,
			enum_of = mix_vals[:],
			array = -1,
			object = -1,
		}
		_, refused2, _ := rules.leaf_of(&n2, {})
		testing.expect_value(t, refused2, "enum")

		// Combined scalar `const` + `enum`: matching stays satisfiable, disjoint is unsatisfiable.
		sc_vals := [2]rules.Value{i64(1), i64(2)}
		n3 := rules.Node{
			kinds = rules.EVERY_KIND,
			const_of = i64(1),
			has_enum = true,
			enum_of = sc_vals[:],
			array = -1,
			object = -1,
		}
		l3, r3, _ := rules.leaf_of(&n3, {})
		defer delete(l3.enum_keys)
		defer for k in l3.enum_keys { delete(k) }
		testing.expect_value(t, r3, "")
		testing.expect(t, rules.enum_has(&l3, .Number, "1"))
		testing.expect(t, !rules.enum_has(&l3, .Number, "2"))
	}
}

@(test)
description_ir_and_branches :: proc(t: ^testing.T) {
	testkit.deadline(t)
	d: rules.Description
	d.allocator = context.allocator
	d.nodes = make([dynamic]rules.Node, context.allocator)
	d.arrays = make([dynamic]rules.Array, context.allocator)
	d.objects = make([dynamic]rules.Object, context.allocator)
	d.anchors = make([dynamic]rules.Anchor, context.allocator)
	defer rules.description_destroy(&d)

	// Node 0: ref -> 1; Node 1: ref -> 2; Node 2: String; Node 3 <-> 4 ref cycle
	append(&d.nodes, rules.Node{kinds = rules.EVERY_KIND, ref = 1, array = -1, object = -1})
	append(&d.nodes, rules.Node{kinds = rules.EVERY_KIND, ref = 2, array = -1, object = -1})
	append(&d.nodes, rules.Node{kinds = {.String}, array = -1, object = -1})
	append(&d.nodes, rules.Node{kinds = rules.EVERY_KIND, ref = 4, array = -1, object = -1})
	append(&d.nodes, rules.Node{kinds = rules.EVERY_KIND, ref = 3, array = -1, object = -1})

	end, hops := rules.ref_end(&d, 0)
	testing.expect_value(t, end, rules.Node_Index(2))
	testing.expect_value(t, hops, 2)

	cyc, chops := rules.ref_end(&d, 3)
	testing.expect_value(t, cyc, rules.NONE)
	testing.expect_value(t, chops, 0)

	// Out-of-bounds / negative indices do not trap
	bad_neg, _ := rules.ref_end(&d, rules.Node_Index(-5))
	testing.expect_value(t, bad_neg, rules.Node_Index(-5))
	bad_hi, _ := rules.ref_end(&d, rules.Node_Index(99))
	testing.expect_value(t, bad_hi, rules.Node_Index(99))

	// node_children skips NONE sentinels
	append(&d.arrays, rules.Array{items = rules.NONE})
	append(&d.objects, rules.Object{additional = rules.NONE, keys = rules.NONE})
	append(&d.nodes, rules.Node{kinds = {.Array, .Object}, array = 0, object = 0})
	ch := make([dynamic]rules.Node_Index, context.allocator)
	defer delete(ch)
	testing.expect_value(t, rules.node_children(&d, &d.nodes[5], &ch, false), nil)
	testing.expect_value(t, len(ch), 0)

	// .Dynamic_Static: followed statically when choices == false, never fanned out when choices == true
	// Node 6: static target (.Integer); Node 7: unrelated anchor with same name (.Bool)
	// Node 8: ref = 2, dynamic_ref = 6 with .Dynamic_Static
	append(&d.nodes, rules.Node{kinds = {.Integer}, array = -1, object = -1})
	append(&d.nodes, rules.Node{kinds = {.Bool}, array = -1, object = -1})
	append(&d.nodes, rules.Node{kinds = rules.EVERY_KIND, ref = 2, dynamic_ref = 6, spelled = {.Dynamic_Static}, array = -1, object = -1})
	append(&d.anchors, rules.Anchor{name = "a", resource = 0, node = 6})
	append(&d.anchors, rules.Anchor{name = "a", resource = 1, node = 7})

	b_static, ok_static := rules.branches(&d, {8}, false, 16)
	testing.expect(t, ok_static && len(b_static) == 1)
	if ok_static {
		has6 := false
		for id in b_static[0] { if id == 6 { has6 = true } }
		testing.expect(t, has6, "choices=false must follow .Dynamic_Static dynamic_ref")
		for x in b_static { delete(x) }
		delete(b_static)
	}

	b_choices, ok_choices := rules.branches(&d, {8}, true, 16)
	testing.expect(t, ok_choices && len(b_choices) == 1)
	if ok_choices {
		has7 := false
		for id in b_choices[0] { if id == 7 { has7 = true } }
		testing.expect(t, !has7, "choices=true must not fan out .Dynamic_Static to same-named anchors")
		for x in b_choices { delete(x) }
		delete(b_choices)
	}

	// Limit and OOM safety (zero leaks, no panic)
	b_lim, ok_lim := rules.branches(&d, {8}, true, 0)
	testing.expect(t, !ok_lim && b_lim == nil)
	b_oom, ok_oom := rules.branches(&d, {8}, true, 16, context.allocator, mem.nil_allocator())
	testing.expect(t, !ok_oom && b_oom == nil)

	testing.expect_value(t, rules.kinds_of(&d, {2}), rules.Kinds{.String})
}

@(test)
decimals_edges_and_multiple_of :: proc(t: ^testing.T) {
	testkit.deadline(t)
	buf: [64]u8

	// Lone dots & invalid underscores rejected
	for bad in ([?]string{"", ".", "-.", "+.", "._", "1__0", "_1", "1_", "1._5", "1_.5", "1e_2", "1.2.", ".5."}) {
		_, _, ok := rules.normalize_decimal_text(bad, buf[:], context.allocator)
		testing.expectf(t, !ok, "normalize_decimal_text(%q) should fail", bad)
	}

	// Valid normalizations (stack buffer and heap allocation path)
	cases := [?][2]string{
		{"1_000.25", "1000.25"},
		{".5", "0.5"},
		{"-.5", "-0.5"},
		{"+.5", "0.5"},
		{"5.", "5"},
		{"+1_000_000", "1000000"},
	}
	for c in cases {
		s, own, ok := rules.normalize_decimal_text(c[0], buf[:], context.allocator)
		testing.expectf(t, ok && !own && s == c[1], "stack normalize(%q) = %q, ok=%v", c[0], s, ok)
		sh, ownh, okh := rules.normalize_decimal_text(c[0], nil, context.allocator)
		testing.expectf(t, okh && ownh && sh == c[1], "heap normalize(%q) = %q, ok=%v", c[0], sh, okh)
		if ownh { delete(sh) }
	}

	// decimal_i64 boundaries
	v_min, ok_min := rules.decimal_i64(rules.decimal_of("-9223372036854775808"))
	testing.expect(t, ok_min && v_min == min(i64))
	v_max, ok_max := rules.decimal_i64(rules.decimal_of("9223372036854775807"))
	testing.expect(t, ok_max && v_max == max(i64))
	_, ok_hi := rules.decimal_i64(rules.decimal_of("9223372036854775808"))
	testing.expect(t, !ok_hi)
	_, ok_lo := rules.decimal_i64(rules.decimal_of("-9223372036854775809"))
	testing.expect(t, !ok_lo)
	v_e18, ok_e18 := rules.decimal_i64(rules.decimal_of("1e18"))
	testing.expect(t, ok_e18 && v_e18 == 1_000_000_000_000_000_000)
	_, ok_frac := rules.decimal_i64(rules.decimal_of("1.5"))
	testing.expect(t, !ok_frac)

	// multipleOf: u64 fast path, u128 (>9 digits), long_multiple_of (>19 digits), >200 digits undecided, huge gap
	m, ex := rules.decimal_multiple_of(rules.decimal_of("1000000000000000000000"), rules.decimal_of("5"))
	testing.expect(t, m && ex)
	m, ex = rules.decimal_multiple_of(rules.decimal_of("2469135780246913578"), rules.decimal_of("1234567890123456789"))
	testing.expect(t, m && ex)
	m, ex = rules.decimal_multiple_of(rules.decimal_of("2469135780246913579"), rules.decimal_of("1234567890123456789"))
	testing.expect(t, !m && ex)
	m, ex = rules.decimal_multiple_of(rules.decimal_of("24691357802469135780246913578"), rules.decimal_of("12345678901234567890123456789"))
	testing.expect(t, m && ex)
	m, ex = rules.decimal_multiple_of(rules.decimal_of("1e1000000"), rules.decimal_of("1e-1000000"))
	testing.expect(t, m && ex)

	big_div := strings.repeat("1", 205)
	defer delete(big_div)
	_, ex_big := rules.decimal_multiple_of(rules.decimal_of("1"), rules.decimal_of(big_div))
	testing.expect(t, !ex_big)
}

@(test)
value_edge_cases_and_wide_hash :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Wide decimal canonical hash matches value_equal across 30/31, 36/37, 37/38, and 50-digit carry boundaries
	wide_pairs := [?][2]string{
		{"10e10000000000000000000000000000000", "1e10000000000000000000000000000001"},
		{"0.1e1000000000000000000000000000000", "1e999999999999999999999999999999"},
		{"0.1e1000000000000000000000000000000000000", "1e999999999999999999999999999999999999"},
		{"0.1e10000000000000000000000000000000000000", "1e9999999999999999999999999999999999999"},
		{"10e99999999999999999999999999999999999999999999999999", "1e100000000000000000000000000000000000000000000000000"},
	}
	for p in wide_pairs {
		va: rules.Value = rules.Number_Text{p[0]}
		vb: rules.Value = rules.Number_Text{p[1]}
		eq, eerr := rules.value_equal(va, vb)
		testing.expectf(t, eerr == nil && eq, "wide equal %q == %q", p[0], p[1])
		ha, hae := rules.value_hash(va)
		hb, hbe := rules.value_hash(vb)
		testing.expectf(t, hae == nil && hbe == nil && ha == hb, "wide hash mismatch for %q vs %q", p[0], p[1])
	}

	// MessagePack & CBOR integer map keys (interior pointer in stack buf must not UAF or overwrite)
	// MsgPack map {1: "a", 2: "b"} -> 0x82, 0x01, 0xa1, 'a', 0x02, 0xa1, 'b'
	mp_bytes := [?]u8{0x82, 0x01, 0xa1, 'a', 0x02, 0xa1, 'b'}
	mp_doc, mperr := msgpack.build(mp_bytes[:])
	testing.expect(t, mperr == nil)
	defer tape.destroy(&mp_doc)
	cbor_bytes := [?]u8{0xa2, 0x01, 0x61, 'a', 0x02, 0x61, 'b'}
	cbor_doc, cberr := cbor.build(cbor_bytes[:])
	testing.expect(t, cberr == nil)
	defer tape.destroy(&cbor_doc)
	prog_mems := [2]rules.Member_Value{{key = "1", value = "a"}, {key = "2", value = "b"}}
	eq_mp, e1 := rules.value_equal(rules.Node_Ref{&mp_doc, tape.ROOT}, rules.Value(prog_mems[:]))
	testing.expect(t, e1 == nil && eq_mp)
	eq_cb, e2 := rules.value_equal(rules.Node_Ref{&cbor_doc, tape.ROOT}, rules.Value(prog_mems[:]))
	testing.expect(t, e2 == nil && eq_cb)
	h_mp, h1 := rules.value_hash(rules.Node_Ref{&mp_doc, tape.ROOT})
	h_cb, h2 := rules.value_hash(rules.Node_Ref{&cbor_doc, tape.ROOT})
	h_pr, h3 := rules.value_hash(rules.Value(prog_mems[:]))
	testing.expect(t, h1 == nil && h2 == nil && h3 == nil && h_mp == h_pr && h_cb == h_pr)

	// Kind guards, NO_NODE bounds guard, small-buf formatting, YAML quoted number decode
	jdoc, jerr := json.build(transmute([]u8)string(`{"n": 42, "s": "42"}`))
	testing.expect(t, jerr == nil)
	defer tape.destroy(&jdoc)
	small_buf: [2]u8
	_, _, bad_str := rules.value_string(rules.Node_Ref{&jdoc, 2}, small_buf[:])
	testing.expect(t, !bad_str)
	_, _, bad_num := rules.value_number_text(rules.Node_Ref{&jdoc, 4}, small_buf[:])
	testing.expect(t, !bad_num)
	testing.expect_value(t, rules.value_kind(rules.Node_Ref{&jdoc, tape.NO_NODE}), rules.Value_Kind.Null)

	ns, nown, nok := rules.value_number_text(i64(123456), small_buf[:], context.allocator)
	testing.expect(t, nok && nown && ns == "123456")
	if nown { delete(ns) }

	// YAML quoted number (`!!float "1.5"`) decodes cleanly without failing on quotes
	ydoc, yerr := yaml.build(transmute([]u8)string("!!float \"1.5\"\n"))
	testing.expect(t, yerr == nil)
	defer tape.destroy(&ydoc)
	eq_y, ey := rules.value_equal(rules.Node_Ref{&ydoc, tape.ROOT}, f64(1.5))
	testing.expect(t, ey == nil && eq_y)

	// Zero-alloc scalar fast path succeeds even with nil_allocator
	hs, hse := rules.value_hash(i64(42), .Default, mem.nil_allocator())
	testing.expect(t, hse == nil && hs != 0)
	eqs, eqse := rules.value_equal(i64(42), f64(42.0), .Default, mem.nil_allocator())
	testing.expect(t, eqse == nil && eqs)
}

@(test)
leaf_safety_and_enum_fast_path :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// const: NaN / +Inf and enum: [NaN] refuse cleanly instead of matching 0
	n_nan := rules.Node{kinds = rules.EVERY_KIND, const_of = math.nan_f64(), array = -1, object = -1}
	_, r_nan, _ := rules.leaf_of(&n_nan, {})
	testing.expect_value(t, r_nan, "const")

	n_inf := rules.Node{kinds = rules.EVERY_KIND, const_of = math.inf_f64(1), array = -1, object = -1}
	_, r_inf, _ := rules.leaf_of(&n_inf, {})
	testing.expect_value(t, r_inf, "const")

	enum_nan := [2]rules.Value{i64(1), math.nan_f64()}
	n_enan := rules.Node{kinds = rules.EVERY_KIND, has_enum = true, enum_of = enum_nan[:], array = -1, object = -1}
	_, r_enan, _ := rules.leaf_of(&n_enan, {})
	testing.expect_value(t, r_enan, "enum")

	// merged refuses invalid minimum/maximum on either side
	n_min := rules.Node{kinds = {.Number}, rules = {minimum = "1000"}, array = -1, object = -1}
	_, r_min := rules.merged(&n_min, {minimum = "bad"})
	testing.expect_value(t, r_min, "minimum")

	n_max := rules.Node{kinds = {.Number}, rules = {maximum = "bad"}, array = -1, object = -1}
	_, r_max := rules.merged(&n_max, {maximum = "10"})
	testing.expect_value(t, r_max, "maximum")

	// kept_leaf refuses multipleOf <= 0 without leaking
	n_m0 := rules.Node{kinds = {.Number}, rules = {multiple_of = "0"}, array = -1, object = -1}
	_, r_m0, _ := rules.leaf_of(&n_m0, {})
	testing.expect_value(t, r_m0, "multipleOf")
	n_mneg := rules.Node{kinds = {.Number}, rules = {multiple_of = "-5"}, array = -1, object = -1}
	_, r_mneg, _ := rules.leaf_of(&n_mneg, {})
	testing.expect_value(t, r_mneg, "multipleOf")

	// Zero-copy enum_find on long string (>64 B), bool, null, and rejection of non-scalar tape.Kind
	long_s := strings.repeat("a", 100)
	defer delete(long_s)
	vals := [4]rules.Value{long_s, true, false, rules.Null{}}
	n_e := rules.Node{kinds = rules.EVERY_KIND, has_enum = true, enum_of = vals[:], array = -1, object = -1}
	le, re, _ := rules.leaf_of(&n_e, {})
	testing.expect_value(t, re, "")
	defer {
		for k in le.enum_keys { delete(k) }
		delete(le.enum_keys)
	}
	// Works with nil_allocator (proves zero heap allocation for string/bool/null)
	testing.expect(t, rules.enum_has(&le, .String, long_s, mem.nil_allocator()))
	testing.expect(t, !rules.enum_has(&le, .String, "other", mem.nil_allocator()))
	testing.expect(t, rules.enum_has(&le, .True, "", mem.nil_allocator()))
	testing.expect(t, rules.enum_has(&le, .False, "", mem.nil_allocator()))
	testing.expect(t, rules.enum_has(&le, .Null, "", mem.nil_allocator()))
	testing.expect(t, !rules.enum_has(&le, .Plain, "", mem.nil_allocator()))
	testing.expect(t, !rules.enum_has(&le, .Bytes, "", mem.nil_allocator()))
}
