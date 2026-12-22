package engine_tests

import "core:mem"
import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:formats/cbor"
import "stury:formats/hcl"
import "stury:formats/ini"
import "stury:formats/json"
import "stury:formats/lua"
import "stury:formats/properties"
import "stury:formats/toml"
import "stury:formats/xml"
import "stury:formats/yaml"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"
import "stury:testkit"

@(private = "file")
expect_range_fmt :: proc(
	t: ^testing.T,
	sp: engine.Spec,
	src: string,
	rng: engine.Range_Spec,
	want: string,
	ro := tape.Options{},
	wopts := ops_write.Options{indent = 2},
	alloc := context.allocator,
	loc := #caller_location,
) {
	out, _, rerr, ferr := engine.format_range(transmute([]u8)src, sp, rng, ro, wopts, alloc)
	defer delete(out, alloc)
	testing.expect_value(t, rerr, engine.Range_Error_Kind.None, loc = loc)
	testing.expect_value(t, ferr, nil, loc = loc)
	testing.expect_value(t, string(out), want, loc = loc)
}

@(test)
format_range_inferred_indent_and_crlf :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ta: mem.Tracking_Allocator
	a := tracking_init(&ta)
	defer tracking_done(t, &ta)

	// 1. JSONC with tab indentation (infers `\t` even when wopts has indent=2).
	expect_range_fmt(t, json.Spec.Jsonc, "{\n\t\"keep\":   [1,  2],\n\t\"fmt\": {\"a\":1,\"b\":2},\n\t\"tail\":   true\n}\n", {3, 1, 3, 21}, "{\n\t\"keep\":   [1,  2],\n\t\"fmt\": {\n\t\t\"a\": 1,\n\t\t\"b\": 2\n\t},\n\t\"tail\":   true\n}\n", alloc = a)
	// 2. JSON5 with 4-space indentation + CRLF (`\r\n`).
	expect_range_fmt(t, json.Spec.Json5, "{\r\n    'keep':   [1,  2],\r\n    'fmt': {'a':1,'b':2},\r\n    'tail':   true\r\n}\r\n", {3, 1, 3, 25}, "{\r\n    'keep':   [1,  2],\r\n    'fmt': {\r\n        'a': 1,\r\n        'b': 2\r\n    },\r\n    'tail':   true\r\n}\r\n", alloc = a)
	// 3. YAML with 4-space block indentation + CRLF.
	expect_range_fmt(t, yaml.Spec.Yaml_1_2, "keep:\r\n    x:   1\r\n    y:   2\r\nfmt:\r\n  b:   2\r\n  a:   1\r\n", {4, 1, 6, 9}, "keep:\r\n    x:   1\r\n    y:   2\r\nfmt:\r\n    a: 1\r\n    b: 2\r\n", wopts = {indent = 2, sort_keys = true}, alloc = a)
	// 4. TOML multiline array with 4-space indent and CRLF.
	expect_range_fmt(t, toml.Spec.Toml_1_1, "keep = [\r\n    1,\r\n    2,\r\n]\r\nfmt = [\r\n  3,\r\n  4\r\n]\r\n", {5, 1, 8, 2}, "keep = [\r\n    1,\r\n    2,\r\n]\r\nfmt = [\r\n    3,\r\n    4,\r\n]\r\n", alloc = a)
	// 5. HCL with tab indentation + CRLF inside block and on full labeled block.
	expect_range_fmt(t, hcl.Spec.Hcl, "resource \"aws_s3\" \"b\" {\r\n\tkeep   =   1\r\n\tfmt={a=1,b=2}\r\n}\r\n", {3, 1, 3, 16}, "resource \"aws_s3\" \"b\" {\r\n\tkeep   =   1\r\n\tfmt = {\r\n\t\ta = 1\r\n\t\tb = 2\r\n\t}\r\n}\r\n", alloc = a)
}

@(test)
format_range_quotes_radix_trailing_and_yaml_safety :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ta: mem.Tracking_Allocator
	a := tracking_init(&ta)
	defer tracking_done(t, &ta)

	// 1. JSON5: infers single quotes for strings & bare keys + trailing comma + preserves hex radix.
	expect_range_fmt(t, json.Spec.Json5, "{\n  keep: 'alpha',\n  other: 'beta',\n  list: [\n    1,\n    2,\n  ],\n  fmt: {\"str\": \"hello\", \"hex\": 0xDEAD},\n}\n", {8, 1, 8, 41}, "{\n  keep: 'alpha',\n  other: 'beta',\n  list: [\n    1,\n    2,\n  ],\n  fmt: {\n    str: 'hello',\n    hex: 0xDEAD,\n  },\n}\n", alloc = a)
	// 2. JSONC: infers trailing comma when untouched container siblings use trailing commas.
	expect_range_fmt(t, json.Spec.Jsonc, "{\n  \"keep\": [\n    1,\n    2,\n  ],\n  \"fmt\": {\"a\":1,\"b\":2}\n}\n", {6, 1, 6, 23}, "{\n  \"keep\": [\n    1,\n    2,\n  ],\n  \"fmt\": {\n    \"a\": 1,\n    \"b\": 2,\n  },\n}\n", alloc = a)
	// 3. Strict JSON: NEVER emits trailing commas.
	expect_range_fmt(t, json.Spec.Json, "{\n  \"keep\":   [1,  2],\n  \"fmt\": {\"a\":1,\"b\":2}\n}\n", {3, 1, 3, 23}, "{\n  \"keep\":   [1,  2],\n  \"fmt\": {\n    \"a\": 1,\n    \"b\": 2\n  }\n}\n", alloc = a)
	// 4. YAML single-quote inference + safety upgrade on newline string (`"l1\nl2"` upgrades to double quotes).
	expect_range_fmt(t, yaml.Spec.Yaml_1_2, "keep: 'alpha'\nother: 'beta'\nfmt: {s1: \"hello\", s2: \"it's\", s3: \"l1\\nl2\", hex: 0x1A}\n", {3, 1, 3, 60}, "keep: 'alpha'\nother: 'beta'\nfmt: {s1: 'hello', s2: 'it''s', s3: \"l1\\nl2\", hex: 0x1A}\n", alloc = a)

	// 5. YAML plain-quote inference MUST preserve safety quoting on `yes`/`no`/`on`/`off`/`1.10`/`2024-01-01`/flow indicators.
	{
		src := "keep1: plain_one\nkeep2: plain_two\nfmt: [\"hello\", \"yes\", \"no\", \"on\", \"off\", \"1.10\", \"true\", \"null\", \"2024-01-01\", \"a, b\", \"k: v\"]\n"
		out, _, rerr, ferr := engine.format_range(transmute([]u8)src, yaml.Spec.Yaml_1_2, {3, 1, 3, 110}, {}, {indent = 2}, a)
		defer delete(out, a)
		testing.expect_value(t, rerr, engine.Range_Error_Kind.None)
		testing.expect_value(t, ferr, nil)
		s_out := string(out)
		// `"hello"` unquotes safely to plain `hello`, whereas ambiguous scalars stay quoted.
		testing.expect(t, strings.contains(s_out, "hello,") || strings.contains(s_out, "  - hello\n"), s_out)
		testing.expect(t, strings.contains(s_out, `"yes"`) || strings.contains(s_out, `'yes'`), s_out)
		testing.expect(t, strings.contains(s_out, `"1.10"`) || strings.contains(s_out, `'1.10'`), s_out)
		testing.expect(t, strings.contains(s_out, `"a, b"`) || strings.contains(s_out, `'a, b'`), s_out)

		// Verify under BOTH YAML 1.2 Core and YAML 1.1 that every element in `fmt` remains `.String` with exact text!
		for dialect in ([]tape.Yaml_Dialect{.Core, .Yaml_1_1}) {
			doc, berr := engine.build(out, yaml.Spec.Yaml_1_2, {format = tape.Yaml_Options{dialect = dialect}}, a)
			testing.expect_value(t, berr, nil)
			rd := tape.Reader{doc = &doc}
			fmt_n, fp := tape.member(rd, tape.ROOT, "fmt")
			testing.expect_value(t, fp, tape.Presence.Found)
			c, cp, cerr := tape.children(rd, fmt_n, a)
			testing.expect_value(t, cerr, nil)
			testing.expect_value(t, cp, tape.Presence.Found)
			expected := [?]string{"hello", "yes", "no", "on", "off", "1.10", "true", "null", "2024-01-01", "a, b", "k: v"}
			idx := 0
			for {
				_, vn, np := tape.next_child(rd, &c)
				if np != .Found { break }
				testing.expectf(t, doc.nodes[vn].kind == .String || doc.nodes[vn].kind == .Plain, "dialect %v elem %d flipped kind to %v", dialect, idx, doc.nodes[vn].kind)
				txt, owned, dst := tape.decode_text(&doc, doc.nodes[vn], nil, a)
				testing.expect_value(t, dst, tape.Text_Decode_Status.Ok)
				if idx < len(expected) {
					testing.expect_value(t, txt, expected[idx])
				}
				if owned != nil { delete(owned, a) }
				idx += 1
			}
			testing.expect_value(t, idx, len(expected))
			tape.destroy_children(&c)
			tape.destroy_document(&doc)
		}
	}

	// 6. TOML: infers single quotes, preserves hex/octal/binary radix, TOML 1.1 multiline inline table trailing comma vs TOML 1.0 single-line.
	{
		src := "keep = 'alpha'\nother = 'beta'\n[cfg]\nmsg=\"hello\"\nhex=0xDEAD_BEEF\noct=0o755\nbin=0b1010_0101\n"
		want := "keep = 'alpha'\nother = 'beta'\n[cfg]\nmsg = 'hello'\nhex = 0xDEAD_BEEF\noct = 0o755\nbin = 0b1010_0101\n"
		expect_range_fmt(t, toml.Spec.Toml_1_1, src, {4, 1, 7, 16}, want, alloc = a)

		// TOML 1.0 inline table must NEVER emit newlines or trailing commas even if an array sibling has trailing commas.
		t10_src := "arr = [\n  1,\n  2,\n]\ntbl={a=1,b=2}\n"
		t10_want := "arr = [\n  1,\n  2,\n]\ntbl = {a = 1, b = 2}\n"
		expect_range_fmt(t, toml.Spec.Toml_1_0, t10_src, {5, 1, 5, 14}, t10_want, alloc = a)

		// TOML 1.1 multiline inline table preserves multiline & trailing comma.
		t11_src := "arr = [\n  1,\n  2,\n]\ntbl = {\n  a=1,\n  b=2\n}\n"
		t11_want := "arr = [\n  1,\n  2,\n]\ntbl = {\n  a = 1,\n  b = 2,\n}\n"
		expect_range_fmt(t, toml.Spec.Toml_1_1, t11_src, {5, 1, 8, 2}, t11_want, alloc = a)
	}

	// 7. HCL: infers trailing comma on multiline tuple & literal object.
	{
		src := "keep = [\n  1,\n  2,\n]\nfmt=[3,4]\ntup=[\n  5,\n  6\n]\n"
		want := "keep = [\n  1,\n  2,\n]\nfmt=[3,4]\ntup = [\n  5,\n  6,\n]\n"
		expect_range_fmt(t, hcl.Spec.Hcl, src, {6, 1, 9, 2}, want, alloc = a)
	}
}

@(test)
format_range_alignment_siblings_and_envelope_isolation :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ta: mem.Tracking_Allocator
	a := tracking_init(&ta)
	defer tracking_done(t, &ta)

	// 1. Contiguous alignment runs in TOML, HCL, YAML, and INI (plus blank-line run boundary check).
	{
		toml_align := "[srv]\nhost    = \"localhost\"\nport=8080\ntimeout = 30\n\n[other]\na = 1\nb=2\n"
		toml_want  := "[srv]\nhost    = \"localhost\"\nport    = 8080\ntimeout = 30\n\n[other]\na = 1\nb=2\n"
		expect_range_fmt(t, toml.Spec.Toml_1_1, toml_align, {3, 1, 3, 10}, toml_want, alloc = a)

		// Blank line separates `[srv]` from `unaligned=1`, so `unaligned=1` does NOT align to `[srv]`.
		toml_break := "host    = \"localhost\"\ntimeout = 30\n\nport=8080\n"
		toml_bwant := "host    = \"localhost\"\ntimeout = 30\n\nport = 8080\n"
		expect_range_fmt(t, toml.Spec.Toml_1_1, toml_break, {4, 1, 4, 10}, toml_bwant, alloc = a)

		hcl_align := "ami           = \"ami-1\"\ninstance_type=\"t3.micro\"\nregion        = \"us-east-1\"\n"
		hcl_want  := "ami           = \"ami-1\"\ninstance_type = \"t3.micro\"\nregion        = \"us-east-1\"\n"
		expect_range_fmt(t, hcl.Spec.Hcl, hcl_align, {2, 1, 2, 25}, hcl_want, alloc = a)

		yaml_align := "a:    1\nbb: 2\nlong: 3\n"
		yaml_want  := "a:    1\nbb:   2\nlong: 3\n"
		expect_range_fmt(t, yaml.Spec.Yaml_1_2, yaml_align, {2, 1, 2, 6}, yaml_want, alloc = a)

		ini_align := "[sec]\nuser    = root\npid=42\ntimeout = 30\n"
		ini_want  := "[sec]\nuser    = root\npid     = 42\ntimeout = 30\n"
		expect_range_fmt(t, ini.Spec.Ini, ini_align, {3, 1, 3, 7}, ini_want, alloc = a)
	}

	// 2. Untouched siblings stay 100% byte-identical + <=80 col wrapping on flow containers.
	{
		// Single-line YAML flow container: untouched siblings before/after target stay verbatim,
		// short target stays inline; long target wraps with inferred indent.
		short_flow := "items: [  keep_one  ,  {a:   1,  b:   2}  ,  keep_two  ]\n"
		short_want := "items: [  keep_one  ,  {a: 1, b: 2}  ,  keep_two  ]\n"
		expect_range_fmt(t, yaml.Spec.Yaml_1_2, short_flow, {1, 24, 1, 41}, short_want, alloc = a)

		long_yaml := "keep:\n    x:   1\nfmt: [alpha_1, beta_2, gamma_3, delta_4, epsilon_5, zeta_6, eta_7, theta_8, iota_9, kappa_10]\ntail:   untouched\n"
		out, _, rerr, ferr := engine.format_range(transmute([]u8)long_yaml, yaml.Spec.Yaml_1_2, {3, 1, 3, 100}, {}, {indent = 2}, a)
		defer delete(out, a)
		testing.expect_value(t, rerr, engine.Range_Error_Kind.None)
		testing.expect_value(t, ferr, nil)
		s_out := string(out)
		testing.expect(t, strings.has_prefix(s_out, "keep:\n    x:   1\n"), s_out)
		testing.expect(t, strings.has_suffix(s_out, "tail:   untouched\n"), s_out)
		testing.expect(t, strings.contains(s_out, "\n    alpha_1"), s_out)
	}

	// 3. Probing cap K = 16 with > 24 untouched siblings (nearest siblings win, all siblings byte-identical).
	{
		sb: strings.Builder
		strings.builder_init(&sb, a)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "{\n")
		for i in 0 ..< 24 {
			if i == 12 {
				strings.write_string(&sb, "\t\"target\": {\"b\":1,\"a\":2},\n")
			} else {
				strings.write_string(&sb, "\t\"k")
				strings.write_int(&sb, i)
				strings.write_string(&sb, "\":   [1,  2],\n")
			}
		}
		strings.write_string(&sb, "\t\"end\": 0\n}\n")
		src := strings.to_string(sb)
		out, _, rerr, ferr := engine.format_range(transmute([]u8)src, json.Spec.Jsonc, {14, 1, 14, 25}, {}, {indent = 2, sort_keys = true}, a)
		defer delete(out, a)
		testing.expect_value(t, rerr, engine.Range_Error_Kind.None)
		testing.expect_value(t, ferr, nil)
		s_out := string(out)
		testing.expect(t, strings.contains(s_out, "\t\"target\": {\n\t\t\"a\": 2,\n\t\t\"b\": 1\n\t},\n"), s_out)
		testing.expect(t, strings.contains(s_out, "\t\"k0\":   [1,  2],\n"), s_out)
		testing.expect(t, strings.contains(s_out, "\t\"k23\":   [1,  2],\n"), s_out)
	}

	// 4. Strict line-envelope isolation: edge/failure inputs MUST NEVER fall back to `format_whole_doc`!
	{
		// Comment-only or whitespace-only selection inside a container keeps messy untouched siblings verbatim.
		jc := "{\n  // just a comment\n  \"untouched\":   [1,  2],\n  \"b\":  3\n}\n"
		expect_range_fmt(t, json.Spec.Jsonc, jc, {2, 1, 2, 20}, jc, alloc = a)
		expect_range_fmt(t, json.Spec.Jsonc, jc, {1, 2, 1, 2}, jc, alloc = a)

		// Opening brace only (`1:1-1:2`) on messy JSON keeps everything verbatim.
		expect_range_fmt(t, json.Spec.Json, "{\n  \"untouched\":   [1,   2]\n}\n", {1, 1, 1, 2}, "{\n  \"untouched\":   [1,   2]\n}\n", alloc = a)

		// XML partial/unparseable sub-range inside root must preserve outside bytes instead of falling back to whole-doc format.
		xml_src := "<root>\n  <keep   x=\"1\">raw</keep>\n  <a>1</a>\n</root>\n"
		expect_range_fmt(t, xml.Spec.Xml, xml_src, {1, 1, 1, 7}, xml_src, alloc = a)

		// Partial punctuation range inside HCL block (`1:1-1:10`) keeps untouched attributes verbatim.
		hcl_src := "keep   =   1\nother   =   2\n"
		expect_range_fmt(t, hcl.Spec.Hcl, hcl_src, {1, 5, 1, 8}, hcl_src, alloc = a)

		// Error cases: invalid range, out of range, unsupported format.
		_, _, rinv, _ := engine.format_range(transmute([]u8)jc, json.Spec.Jsonc, {0, 1, 1, 2}, {}, {}, a)
		testing.expect_value(t, rinv, engine.Range_Error_Kind.Invalid_Range)
		_, _, roob, _ := engine.format_range(transmute([]u8)jc, json.Spec.Jsonc, {99, 1, 100, 1}, {}, {}, a)
		testing.expect_value(t, roob, engine.Range_Error_Kind.Out_Of_Range)
		_, _, runsup, _ := engine.format_range([]u8{0xa0}, cbor.Spec.Cbor, {1, 1, 1, 2}, {}, {}, a)
		testing.expect_value(t, runsup, engine.Range_Error_Kind.Unsupported_Format)
	}
}

@(test)
format_range_scale_and_edge_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ta: mem.Tracking_Allocator
	a := tracking_init(&ta)
	defer tracking_done(t, &ta)

	// 1. Comma + inline comment on non-last member must preserve comma and never duplicate inline comment.
	{
		src := "{\n  \"a\":   1, // keep inline\n  \"b\":   2\n}\n"
		want := "{\n  \"a\": 1, // keep inline\n  \"b\":   2\n}\n"
		expect_range_fmt(t, json.Spec.Jsonc, src, {2, 1, 2, 27}, want, alloc = a)
	}

	// 2. HCL template `${...}` + `$${...}` literal escaping, YAML folded `>2+`, TOML `\u{1F600}` + `ascii = true`.
	{
		hcl_tpl := "keep   =   1\nmsg=\"hi ${var.name} $${lit}\"\n"
		hcl_want := "keep   =   1\nmsg = \"hi ${var.name} $${lit}\"\n"
		expect_range_fmt(t, hcl.Spec.Hcl, hcl_tpl, {2, 1, 2, 31}, hcl_want, alloc = a)

		yaml_fold := "keep:   1\ntext: >2+\n    hello\n    world\n\ntail:   2\n"
		out_y, _, yrerr, yferr := engine.format_range(transmute([]u8)yaml_fold, yaml.Spec.Yaml_1_2, {2, 1, 4, 10}, {}, {indent = 2}, a)
		defer delete(out_y, a)
		testing.expect_value(t, yrerr, engine.Range_Error_Kind.None)
		testing.expect_value(t, yferr, nil)
		testing.expect(t, strings.has_prefix(string(out_y), "keep:   1\n"), string(out_y))
		testing.expect(t, strings.has_suffix(string(out_y), "tail:   2\n"), string(out_y))

		toml_u := "keep = 'a'\nemoji=\"😀\"\n"
		toml_want := "keep = 'a'\nemoji = \"\\U0001f600\"\n"
		expect_range_fmt(t, toml.Spec.Toml_1_1, toml_u, {2, 1, 2, 13}, toml_want, wopts = {indent = 2, ascii = true}, alloc = a)
	}

	// 3. Untouched YAML key anchor `&k` elsewhere in document must NOT trigger key-fact drop on an unrelated range.
	{
		src := "&k a: 1\nb:   2\n"
		out, drop, rerr, ferr := engine.format_range(transmute([]u8)src, yaml.Spec.Yaml_1_2, {2, 1, 2, 7}, {}, {indent = 2}, a)
		defer delete(out, a)
		testing.expect_value(t, rerr, engine.Range_Error_Kind.None)
		testing.expect_value(t, ferr, nil)
		testing.expect_value(t, drop, tape.Facts{})
		testing.expect_value(t, string(out), "&k a: 1\nb: 2\n")
	}

	// 4. >= 16 multi-line comments inside a formatted container range (safe on 32-bit wasm32, preserves all comments).
	{
		sb: strings.Builder
		strings.builder_init(&sb, a)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "{\n  \"keep\":   1,\n  \"fmt\": {\n")
		for i in 0 ..< 20 {
			strings.write_string(&sb, "    /* c")
			strings.write_int(&sb, i)
			strings.write_string(&sb, "\n       line2 */\n    \"k")
			strings.write_int(&sb, i)
			strings.write_string(&sb, "\":")
			strings.write_int(&sb, i)
			if i + 1 < 20 { strings.write_byte(&sb, ',') }
			strings.write_byte(&sb, '\n')
		}
		strings.write_string(&sb, "  }\n}\n")
		src := strings.to_string(sb)
		out, _, rerr, ferr := engine.format_range(transmute([]u8)src, json.Spec.Jsonc, {3, 1, 64, 4}, {}, {indent = 2}, a)
		defer delete(out, a)
		testing.expect_value(t, rerr, engine.Range_Error_Kind.None)
		testing.expect_value(t, ferr, nil)
		s_out := string(out)
		testing.expect(t, strings.has_prefix(s_out, "{\n  \"keep\":   1,\n"), s_out)
		testing.expect(t, strings.contains(s_out, "/* c19\n       line2 */"), s_out)
	}

	// 5. 100k-element container formatting 1 item without O(N) sibling hash/array allocations.
	{
		N :: 100_000
		sb: strings.Builder
		strings.builder_init(&sb, context.allocator)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "{\n")
		target_line := u32(0)
		for i in 0 ..< N {
			if i == N / 2 {
				target_line = u32(i + 2)
				strings.write_string(&sb, "  \"target\": {\"b\":1,\"a\":2},\n")
			} else {
				strings.write_string(&sb, "  \"k")
				strings.write_int(&sb, i)
				strings.write_string(&sb, "\":   1")
				if i + 1 < N { strings.write_byte(&sb, ',') }
				strings.write_byte(&sb, '\n')
			}
		}
		strings.write_string(&sb, "}\n")
		src := strings.to_string(sb)
		out, _, rerr, ferr := engine.format_range(transmute([]u8)src, json.Spec.Jsonc, {target_line, 1, target_line, 26}, {}, {indent = 2, sort_keys = true}, a)
		defer delete(out, a)
		testing.expect_value(t, rerr, engine.Range_Error_Kind.None)
		testing.expect_value(t, ferr, nil)
		s_out := string(out)
		testing.expect(t, strings.contains(s_out, "  \"k0\":   1,\n"), "first sibling modified")
		testing.expect(t, strings.contains(s_out, "  \"target\": {\n    \"a\": 2,\n    \"b\": 1\n  },\n"), "target not formatted")
	}
}

@(test)
format_range_quote_heredoc_and_fact_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ta: mem.Tracking_Allocator
	a := tracking_init(&ta)
	defer tracking_done(t, &ta)

	// 1. YAML & TOML flow wrapping across commas inside escaped '' / literal \ strings + tab step default.
	{
		yaml_esc := "keep:\n    x:   1\nitems: ['it''s, tricky', 'second_long_item_padding_here_padding_here_padding_here']\n"
		out_y, _, yrerr, yferr := engine.format_range(transmute([]u8)yaml_esc, yaml.Spec.Yaml_1_2, {3, 1, 3, 89}, {}, {indent = 2}, a)
		defer delete(out_y, a)
		testing.expect_value(t, yrerr, engine.Range_Error_Kind.None)
		testing.expect_value(t, yferr, nil)
		testing.expect(t, strings.contains(string(out_y), "    'it''s, tricky',\n"), string(out_y))

		toml_lit := "items=['foo\\', 'a, b', 'padding_padding_padding_padding_padding_padding_padding']\n"
		out_t, _, trerr, tferr := engine.format_range(transmute([]u8)toml_lit, toml.Spec.Toml_1_1, {1, 1, 1, 86}, {}, {tab = true, indent = 0}, a)
		defer delete(out_t, a)
		testing.expect_value(t, trerr, engine.Range_Error_Kind.None)
		testing.expect_value(t, tferr, nil)
		testing.expect(t, strings.contains(string(out_t), "\t'a, b',\n"), string(out_t))
		testing.expect(t, strings.contains(string(out_t), "\t'foo\\',\n"), string(out_t))
	}

	// 2. YAML block scalar body untouched, plain `don't` preserved, flow keys kept quoted, `-.5` & U+2028 safety.
	{
		yaml_blk := "k1: plain_style\nk2: another_plain\ntgt:\n  plain_msg: don't touch\n  blk: |-\n    \"hello\"\n    it's /* not comment\n    still body */\n  neg: \"-.5\"\n  ls: \"\\u2028\"\n"
		out_b, _, rerr, ferr := engine.format_range(transmute([]u8)yaml_blk, yaml.Spec.Yaml_1_2, {3, 1, 10, 15}, {}, {indent = 2}, a)
		defer delete(out_b, a)
		testing.expect_value(t, rerr, engine.Range_Error_Kind.None)
		testing.expect_value(t, ferr, nil)
		s_b := string(out_b)
		testing.expect(t, strings.contains(s_b, "    \"hello\"\n"), s_b)
		testing.expect(t, strings.contains(s_b, "plain_msg: don't touch\n"), s_b)
		testing.expect(t, strings.contains(s_b, "neg: \"-.5\"\n"), s_b)
		testing.expect(t, strings.contains(s_b, "    still body */\n"), s_b)

		yaml_flow := "keep: plain_ok\nflow: { keep: plain, \"a, b\": 1 }\n"
		out_f, _, frerr, fferr := engine.format_range(transmute([]u8)yaml_flow, yaml.Spec.Yaml_1_2, {2, 1, 2, 35}, {}, {indent = 2}, a)
		defer delete(out_f, a)
		testing.expect_value(t, frerr, engine.Range_Error_Kind.None)
		testing.expect_value(t, fferr, nil)
		testing.expect(t, strings.contains(string(out_f), "\"a, b\": 1"), string(out_f))
		// G252-F01 / G259-F02: YAML plain-scalar content quotes preserved & flow root normalized.
		yp := "a: 'x'\nb: c, \"d\"\nc: arr [ \"x\" ]\nd: a - \"b\"\n"
		out_p, _, prr, pfr := engine.format_range(transmute([]u8)yp, yaml.Spec.Yaml_1_2, {2, 1, 4, 12}, {}, {indent = 2}, a)
		defer delete(out_p, a)
		testing.expect(t, prr == .None && pfr == nil && strings.contains(string(out_p), "b: c, \"d\"") && strings.contains(string(out_p), "arr [ \"x\" ]") && strings.contains(string(out_p), "a - \"b\""), string(out_p))
		yf := "{a: 'x', b: \"y\"}\n"
		out_fr, _, frr, ffr := engine.format_range(transmute([]u8)yf, yaml.Spec.Yaml_1_2, {1, 10, 1, 16}, {}, {}, a)
		defer delete(out_fr, a)
		testing.expect(t, frr == .None && ffr == nil && strings.contains(string(out_fr), "'y'"), string(out_fr))
	}

	// 3. TOML 4/5-quote multiline strings & ascii non-ASCII key escaping + HCL heredoc / template trailing commas.
	{
		toml_q := "keep = 'single'\nml1=\"\"\"foo\"\"\"\"\nml2='''bar'''''\n\"café\" = 0x10\nhex = 0xDEAD\n"
		out_q, _, qrerr, qferr := engine.format_range(transmute([]u8)toml_q, toml.Spec.Toml_1_1, {2, 1, 5, 13}, {}, {indent = 2, ascii = true}, a)
		defer delete(out_q, a)
		testing.expect_value(t, qrerr, engine.Range_Error_Kind.None)
		testing.expect_value(t, qferr, nil)
		s_q := string(out_q)
		testing.expect(t, strings.contains(s_q, "\"\"\"\nfoo\\\"\"\"\""), s_q)
		testing.expect(t, strings.contains(s_q, "'''\nbar'''''"), s_q)
		testing.expect(t, strings.contains(s_q, "\"caf\\u00e9\" = 0x10"), s_q)
		testing.expect(t, strings.contains(s_q, "hex = 0xDEAD"), s_q)

		toml_arr_ml := "keep = [\n  1,\n  2,\n]\narr=[\n  \"\"\"a[b\"\"\"\",\n  '''c[d'''''\n]\n"
		out_am, _, am_rerr, am_ferr := engine.format_range(transmute([]u8)toml_arr_ml, toml.Spec.Toml_1_1, {5, 1, 8, 2}, {}, {indent = 2}, a)
		defer delete(out_am, a)
		testing.expect_value(t, am_rerr, engine.Range_Error_Kind.None)
		testing.expect_value(t, am_ferr, nil)
		testing.expect(t, strings.contains(string(out_am), "'''\nc[d''''']"), string(out_am))

		hcl_hd := "keep = [\n  1,\n  2,\n]\ntpl_arr = [\n  \"hi ${v ? \"a\" : \"b\"}\",\n  \"${[1, 2]}\"\n]\nhd = [\n  <<EOF\nhello\nEOF\n]\n"
		out_h, _, hrerr, hferr := engine.format_range(transmute([]u8)hcl_hd, hcl.Spec.Hcl, {5, 1, 13, 2}, {}, {indent = 2}, a)
		defer delete(out_h, a)
		testing.expect_value(t, hrerr, engine.Range_Error_Kind.None)
		testing.expect_value(t, hferr, nil)
		s_h := string(out_h)
		testing.expect(t, !strings.contains(s_h, "EOF,"), s_h)
		testing.expect(t, strings.contains(s_h, "\"${[1, 2]}\",\n"), s_h)
		testing.expect(t, strings.contains(s_h, "\"hi ${v ? \"a\" : \"b\"}\","), s_h)
	}

	// 4. YAML parent trailing inline comment, `&anc` value-only anchor, and untouched `&k` key anchor.
	{
		yaml_c := "parent:\n  a:   1\n  b: 2 # last\nuntouched:   9\n"
		out_c, _, crerr, cferr := engine.format_range(transmute([]u8)yaml_c, yaml.Spec.Yaml_1_2, {1, 1, 3, 7}, {}, {indent = 2}, a)
		defer delete(out_c, a)
		testing.expect_value(t, crerr, engine.Range_Error_Kind.None)
		testing.expect_value(t, cferr, nil)
		s_c := string(out_c)
		testing.expect_value(t, strings.count(s_c, "# last"), 1)
		testing.expect(t, strings.has_suffix(s_c, "untouched:   9\n"), s_c)

		yaml_anc := "item: &anc {a:   1, b:   2}\n"
		out_a, _, arerr, aferr := engine.format_range(transmute([]u8)yaml_anc, yaml.Spec.Yaml_1_2, {1, 12, 1, 28}, {}, {indent = 2}, a)
		defer delete(out_a, a)
		testing.expect_value(t, arerr, engine.Range_Error_Kind.None)
		testing.expect_value(t, aferr, nil)
		testing.expect_value(t, string(out_a), "item: &anc {a: 1, b: 2}\n")

		yaml_ka := "&k a: {x:   1}\n"
		out_k, drop_k, krerr, kferr := engine.format_range(transmute([]u8)yaml_ka, yaml.Spec.Yaml_1_2, {1, 7, 1, 15}, {}, {indent = 2}, a)
		defer delete(out_k, a)
		testing.expect_value(t, krerr, engine.Range_Error_Kind.None)
		testing.expect_value(t, kferr, nil)
		testing.expect_value(t, drop_k, tape.Facts{})
		testing.expect_value(t, string(out_k), "&k a: {x: 1}\n")
	}

	// 5. Indented TOML """...""" & HCL <<EOF verbatim bodies, YAML space-preceded quotes, TOML dotted key.
	{
		toml_ind := "[sec]\n  keep = 1\n  msg=\"\"\"\nhello\n  world\n\"\"\"\n  tail = 2\n"
		toml_iwant := "[sec]\n  keep = 1\n  msg = \"\"\"\nhello\n  world\n\"\"\"\n  tail = 2\n"
		expect_range_fmt(t, toml.Spec.Toml_1_1, toml_ind, {3, 1, 6, 4}, toml_iwant, alloc = a)

		hcl_ind := "block \"a\" {\n  keep = 1\n  hd={msg=<<EOF\n/* not comment\nhello\nEOF\n  }\n  tail = 2\n}\n"
		hcl_iwant := "block \"a\" {\n  keep = 1\n  hd = {\n    msg = <<EOF\n/* not comment\nhello\nEOF\n  }\n  tail = 2\n}\n"
		expect_range_fmt(t, hcl.Spec.Hcl, hcl_ind, {3, 1, 7, 4}, hcl_iwant, alloc = a)

		yaml_mid := "k1: plain_ok\nk2: plain_two\na: hello \"world\"\nb: {a: say \"hi, b: \"there\"}\nc: [say \"hi, second_item]\nd: &anc \"plain_safe\"\n"
		yaml_mwant := "k1: plain_ok\nk2: plain_two\na: hello \"world\"\nb: {a: say \"hi, b: there}\nc: [say \"hi, second_item]\nd: &anc plain_safe\n"
		expect_range_fmt(t, yaml.Spec.Yaml_1_2, yaml_mid, {3, 1, 6, 21}, yaml_mwant, alloc = a)

		toml_dot := "keep = [\n  1,\n  2,\n]\na.\"b]c\" = [\n  1\n]\n"
		toml_dwant := "keep = [\n  1,\n  2,\n]\na.\"b]c\" = [\n  1,\n]\n"
		expect_range_fmt(t, toml.Spec.Toml_1_1, toml_dot, {5, 1, 7, 2}, toml_dwant, alloc = a)
	}
}

@(test)
format_range_yaml_colonless_implicit_null :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ta: mem.Tracking_Allocator
	a := tracking_init(&ta)
	defer tracking_done(t, &ta)

	cases := [?]string{
		"{\\uD0 1C\nx0=}\n",
		"{a}\n",
		"{a , b}\n",
	}
	for src in cases {
		orig_doc, orig_err := yaml.build(transmute([]u8)src, .Yaml_1_2, allocator = a)
		testing.expectf(t, orig_err == nil, "orig yaml.build(%q) failed: %v", src, orig_err)
		defer tape.destroy(&orig_doc)
		orig_json, _, owerr := json.write(&orig_doc, .Json, {}, a)
		testing.expect_value(t, owerr, nil)
		defer delete(orig_json, a)

		out, _, rerr, ferr := engine.format_range(transmute([]u8)src, yaml.Spec.Yaml_1_2, {1, 1, 2, 10}, {}, {indent = 2}, a)
		defer delete(out, a)
		testing.expect_value(t, rerr, engine.Range_Error_Kind.None)
		testing.expect_value(t, ferr, nil)

		got_doc, got_err := yaml.build(out, .Yaml_1_2, allocator = a)
		testing.expectf(t, got_err == nil, "formatted yaml.build(%q) -> %q failed: %v", src, string(out), got_err)
		defer tape.destroy(&got_doc)
		got_json, _, gwerr := json.write(&got_doc, .Json, {}, a)
		testing.expect_value(t, gwerr, nil)
		defer delete(got_json, a)
		testing.expectf(t, string(got_json) == string(orig_json), "yaml fmt_range(%q) semantic mismatch: %q -> %q", src, string(orig_json), string(got_json))
	}

	// Entries with an explicit `:` still format cleanly (and match pre-existing behavior).
	expect_range_fmt(t, yaml.Spec.Yaml_1_2, "{a: }\n", {1, 1, 1, 6}, "{a: null}\n", alloc = a)
	expect_range_fmt(t, yaml.Spec.Yaml_1_2, "a:\n", {1, 1, 1, 3}, "a:\n", alloc = a)
}

@(test)
format_range_properties_and_lua :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ta: mem.Tracking_Allocator
	a := tracking_init(&ta)
	defer tracking_done(t, &ta)

	// Properties: formats only the selected line, leaving untouched siblings verbatim.
	expect_range_fmt(
		t,
		properties.Spec.Properties,
		"keep   =   1\nfmt :  hello\ntail = 2\n",
		{2, 1, 2, 13},
		"keep   =   1\nfmt=hello\ntail = 2\n",
		alloc = a,
	)

	// Lua: value splice strips `return `, aligns `=`, preserves single quotes, and applies trailing commas.
	expect_range_fmt(
		t,
		lua.Spec.Lua,
		"return {\n  keep = 'alpha',\n  other = 'beta',\n  list = {\n    1,\n    2,\n  },\n  fmt={a=1,b=\"hi\"},\n}\n",
		{8, 1, 8, 19},
		"return {\n  keep = 'alpha',\n  other = 'beta',\n  list = {\n    1,\n    2,\n  },\n  fmt = {a = 1, b = 'hi'},\n}\n",
		alloc = a,
	)
	expect_range_fmt(
		t,
		lua.Spec.Lua,
		"return {\n  keep = 'alpha',\n  other = 'beta',\n  list = {\n    1,\n    2,\n  },\n  fmt={\n    a=1,\n    b=\"hi\"\n  },\n}\n",
		{8, 1, 11, 4},
		"return {\n  keep = 'alpha',\n  other = 'beta',\n  list = {\n    1,\n    2,\n  },\n  fmt = {\n    a = 1,\n    b = 'hi',\n  },\n}\n",
		alloc = a,
	)
	expect_range_fmt(
		t,
		lua.Spec.Lua,
		"return {\n  host    = 'localhost',\n  port=8080,\n  timeout = 30,\n}\n",
		{3, 1, 3, 12},
		"return {\n  host    = 'localhost',\n  port    = 8080,\n  timeout = 30,\n}\n",
		alloc = a,
	)
}
