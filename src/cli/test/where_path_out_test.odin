package cli_tests

import "core:fmt"
import "core:strings"
import "core:testing"
import cli "stury:cli"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:testkit"

@(test)
where_computed_fallback_and_explain :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Single JSON document: `.x * 10` falls back to record start `file:line:col (computed): `,
	//    while `.x` preserves exact node-level `file:line:col: `.
	{
		p := write_tmp_file(t, dir, "one.json", transmute([]u8)string("{\n  \"x\": 5\n}\n")); defer delete(p)

		rc := invoke({"--where", "-c", ".x * 10", p}); defer run_out_destroy(&rc)
		testing.expect_value(t, rc.code, 0)
		want_c := fmt.aprintf("%s:1:1 (computed): 50\n", p); defer delete(want_c)
		testing.expect_value(t, rc.stdout, want_c)

		rn := invoke({"--where", "-c", ".x", p}); defer run_out_destroy(&rn)
		testing.expect_value(t, rn.code, 0)
		want_n := fmt.aprintf("%s:2:8: 5\n", p); defer delete(want_n)
		testing.expect_value(t, rn.stdout, want_n)

		// Leading newline/whitespace reports the exact record start line:col (2:3).
		p_ws := write_tmp_file(t, dir, "ws.json", transmute([]u8)string("\n  {\"x\": 7}\n")); defer delete(p_ws)
		rws := invoke({"--where", "-c", ".x * 10", p_ws}); defer run_out_destroy(&rws)
		testing.expect_value(t, rws.code, 0)
		want_ws := fmt.aprintf("%s:2:3 (computed): 70\n", p_ws); defer delete(want_ws)
		testing.expect_value(t, rws.stdout, want_ws)

		// Stdin computed value reports `<stdin>:1:1 (computed): `.
		rs := invoke_str({"--where", "-c", ".x * 10"}, `{"x": 4}`); defer run_out_destroy(&rs)
		testing.expect_value(t, rs.code, 0)
		testing.expect_value(t, rs.stdout, "<stdin>:1:1 (computed): 40\n")
	}

	// 2. NDJSON: each record emits its own line:col origin for computed values (serial and parallel).
	{
		nd := write_tmp_file(t, dir, "recs.ndjson", transmute([]u8)string("{\"x\":1}\n{\"x\":2}\n  {\"x\":3}\n")); defer delete(nd)
		want_nd := fmt.aprintf("%s:1:1 (computed): 10\n%s:2:1 (computed): 20\n%s:3:3 (computed): 30\n", nd, nd, nd)
		defer delete(want_nd)

		r1 := invoke({"--threads", "1", "--where", "-c", ".x * 10", nd}); defer run_out_destroy(&r1)
		testing.expect_value(t, r1.code, 0)
		testing.expect_value(t, r1.stdout, want_nd)

		r4 := invoke({"--threads", "4", "--where", "-c", ".x * 10", nd}); defer run_out_destroy(&r4)
		testing.expect_value(t, r4.code, 0)
		testing.expect_value(t, r4.stdout, want_nd)

		// Non-computed `.x` still emits exact node-level positions on every NDJSON record.
		want_node := fmt.aprintf("%s:1:6: 1\n%s:2:6: 2\n%s:3:8: 3\n", nd, nd, nd)
		defer delete(want_node)
		rn := invoke({"--where", "-c", ".x", nd}); defer run_out_destroy(&rn)
		testing.expect_value(t, rn.code, 0)
		testing.expect_value(t, rn.stdout, want_node)
	}

	// 3. `--where --explain`: notes synthetic/record-level origin for computed values, silent for node-level values.
	{
		re_comp := invoke_str({"--where", "--explain", "-c", ".x * 10"}, `{"x": 5}`); defer run_out_destroy(&re_comp)
		testing.expect_value(t, re_comp.code, 0)
		testing.expect_value(t, re_comp.stdout, "<stdin>:1:1 (computed): 50\n")
		testing.expect(t, strings.contains(re_comp.stderr, "where: computed value (record-level origin)"), re_comp.stderr)

		re_node := invoke_str({"--where", "--explain", "-c", ".x"}, `{"x": 5}`); defer run_out_destroy(&re_node)
		testing.expect_value(t, re_node.code, 0)
		testing.expect_value(t, re_node.stdout, "<stdin>:1:7: 5\n")
		testing.expect(t, !strings.contains(re_node.stderr, "where: computed value"), re_node.stderr)
	}

	// 4. `--sql --where`: supports single JSON object, JSON array rows, NDJSON, SELECT *, aggregates, and `--explain`.
	{
		arr_p := write_tmp_file(t, dir, "rows.json", transmute([]u8)string("[\n  {\"x\": 2},\n  {\"x\": 3}\n]\n")); defer delete(arr_p)
		nd_p := write_tmp_file(t, dir, "rows.ndjson", transmute([]u8)string("{\"x\":2}\n{\"x\":3}\n")); defer delete(nd_p)

		r_arr := invoke({"--sql", "--where", "-c", "SELECT x * 10 AS v FROM _", arr_p}); defer run_out_destroy(&r_arr)
		testing.expect_value(t, r_arr.code, 0)
		want_arr := fmt.aprintf("%s:2:3 (computed): {{\"v\":20}}\n%s:3:3 (computed): {{\"v\":30}}\n", arr_p, arr_p); defer delete(want_arr)
		testing.expect_value(t, r_arr.stdout, want_arr)

		r_star := invoke({"--sql", "--where", "-c", "SELECT * FROM _", arr_p}); defer run_out_destroy(&r_star)
		testing.expect_value(t, r_star.code, 0)
		want_star := fmt.aprintf("%s:2:3: {{\"x\":2}}\n%s:3:3: {{\"x\":3}}\n", arr_p, arr_p); defer delete(want_star)
		testing.expect_value(t, r_star.stdout, want_star)

		r_nd := invoke({"--sql", "--where", "-c", "SELECT x * 10 FROM _", nd_p}); defer run_out_destroy(&r_nd)
		testing.expect_value(t, r_nd.code, 0)
		testing.expect(t, strings.contains(r_nd.stdout, fmt.tprintf("%s:1:1 (computed): ", nd_p)), r_nd.stdout)
		testing.expect(t, strings.contains(r_nd.stdout, fmt.tprintf("%s:2:1 (computed): ", nd_p)), r_nd.stdout)

		r_agg := invoke({"--sql", "--where", "-c", "SELECT sum(x) AS total FROM _", nd_p}); defer run_out_destroy(&r_agg)
		testing.expect_value(t, r_agg.code, 0)
		want_agg := fmt.aprintf("%s:1:1 (computed): {{\"total\":5}}\n", nd_p); defer delete(want_agg)
		testing.expect_value(t, r_agg.stdout, want_agg)

		r_exp := invoke({"--sql", "--where", "--explain", "-c", "SELECT x * 10 FROM _", nd_p}); defer run_out_destroy(&r_exp)
		testing.expect_value(t, r_exp.code, 0)
		testing.expect(t, strings.contains(r_exp.stderr, "where: computed value (record-level origin)"), r_exp.stderr)
	}

	// 5. Binary format (CBOR) computed fallback + null-input computed fallback + whole-doc scalar preservation.
	{
		doc, berr := engine.build(transmute([]u8)string(`{"k":99}`), engine.spec_of_id(.Json), {})
		testing.expect(t, berr == nil, "build json")
		defer tape.destroy_document(&doc)
		cbor_bytes, _, werr := engine.write(&doc, engine.spec_of_id(.Cbor), {})
		testing.expect(t, werr == nil, "write cbor")
		defer delete(cbor_bytes)

		rcb := invoke({"--where", "--from", "cbor", "-c", ".k * 2"}, cbor_bytes); defer run_out_destroy(&rcb)
		testing.expect_value(t, rcb.code, 0)
		testing.expect_value(t, rcb.stdout, "<stdin>:byte 0 (computed): 198\n")

		rn := invoke_str({"-n", "--where", "-c", "1 + 2"}, ""); defer run_out_destroy(&rn)
		testing.expect_value(t, rn.code, 0)
		testing.expect_value(t, rn.stdout, "<null> (computed): 3\n")

		// Whole-document traversal (`.. | select(. == 42)`) must keep scalar origin (not detach to computed).
		rw := invoke_str({"--where", "-c", `.. | select(. == 42)`}, "{\n  \"a\": {\n    \"b\": 42\n  }\n}\n"); defer run_out_destroy(&rw)
		testing.expect_value(t, rw.code, 0)
		testing.expect_value(t, rw.stdout, "<stdin>:3:10: 42\n")
	}
}

@(test)
path_out_unit_formatting_all_dialects :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Seg_Spec :: struct {
		kind:     tape.Node_Path_Kind,
		key:      string,
		index:    int,
		same_idx: int,
		same_tot: int,
	}
	build_np :: proc(specs: []Seg_Spec) -> tape.Node_Path {
		np: tape.Node_Path
		np.allocator = context.allocator
		np.segs.allocator = context.allocator
		np.text.allocator = context.allocator
		for sp in specs {
			lo := u32(len(np.text))
			append(&np.text, sp.key)
			append(&np.segs, tape.Node_Path_Seg{
				kind           = sp.kind,
				key_lo         = lo,
				key_len        = u32(len(sp.key)),
				index          = sp.index,
				same_key_index = sp.same_idx if sp.same_idx > 0 else 1,
				same_key_total = sp.same_tot if sp.same_tot > 0 else 1,
			})
		}
		return np
	}
	check_case :: proc(t: ^testing.T, label: string, specs: []Seg_Spec, has_origin: bool, want_jq, want_jp, want_xp, want_css: string, grouped := false) {
		np := build_np(specs); defer tape.destroy_node_path(&np)
		np.same_keys_grouped = grouped
		sb := strings.builder_make(); defer strings.builder_destroy(&sb)

		cli.format_path_out(&sb, .Jq, &np, has_origin)
		testing.expectf(t, strings.to_string(sb) == want_jq, "%s jq: got %q, want %q", label, strings.to_string(sb), want_jq)

		cli.format_path_out(&sb, .Jsonpath, &np, has_origin)
		testing.expectf(t, strings.to_string(sb) == want_jp, "%s jsonpath: got %q, want %q", label, strings.to_string(sb), want_jp)

		cli.format_path_out(&sb, .Xpath, &np, has_origin)
		testing.expectf(t, strings.to_string(sb) == want_xp, "%s xpath: got %q, want %q", label, strings.to_string(sb), want_xp)

		cli.format_path_out(&sb, .Css, &np, has_origin)
		testing.expectf(t, strings.to_string(sb) == want_css, "%s css: got %q, want %q", label, strings.to_string(sb), want_css)
	}

	check_case(t, "computed/no-origin", nil, false, ".", "$", "/", ":root")
	check_case(t, "root-origin", nil, true, ".", "$", "/", ":root")
	check_case(t, "nested-object", {
		{kind = .Key, key = "users"},
		{kind = .Key, key = "name"},
	}, true, ".users.name", "$.users.name", "/users/name", "users > name")
	check_case(t, "users-array-name", {
		{kind = .Key, key = "users"},
		{kind = .Index, index = 0},
		{kind = .Key, key = "name"},
	}, true, ".users[0].name", "$.users[0].name", "/users[1]/name", "users:nth-of-type(1) > name")
	check_case(t, "quoted-keys", {
		{kind = .Key, key = "a-b"},
		{kind = .Key, key = "first name"},
		{kind = .Key, key = `k'q"v`},
	}, true,
		`.["a-b"]["first name"]["k'q\"v"]`,
		`$['a-b']['first name']['k\'q"v']`,
		`/a-b/*[local-name()='first name']/*[local-name()=concat('k', "'", 'q"v')]`,
		`a-b > first\ name > k\'q\"v`,
	)
	check_case(t, "root-array-and-nested-array", {
		{kind = .Index, index = 0},
		{kind = .Index, index = 2},
		{kind = .Key, key = "val"},
	}, true, ".[0][2].val", "$[0][2].val", "/*[1]/*[3]/val", ":nth-child(1) > :nth-child(3) > val")
	check_case(t, "html-sibling-attr", {
		{kind = .Key, key = "html"},
		{kind = .Key, key = "body"},
		{kind = .Key, key = "p", same_idx = 2, same_tot = 3},
		{kind = .Key, key = "a"},
		{kind = .Attribute, key = "href"},
	}, true,
		".html.body.p[1].a.&href",
		"$.html.body.p[1].a['@href']",
		"/html/body/p[2]/a/@href",
		"html > body > p:nth-of-type(2) > a[href]",
		true,
	)
	// JSON keeps the last duplicate key under `.Last`, so jq/JSONPath must not index it.
	check_case(t, "ungrouped-dup-key", {
		{kind = .Key, key = "a", same_idx = 2, same_tot = 2},
	}, true, ".a", "$.a", "/a[2]", "a:nth-of-type(2)")
	check_case(t, "xml-text-node", {
		{kind = .Key, key = "root"},
		{kind = .Key, key = "item"},
		{kind = .Text, key = "#text"},
	}, true,
		`.root.item["#text"]`,
		`$.root.item['#text']`,
		`/root/item/text()`,
		`root > item`,
	)
	check_case(t, "non-ident-attr", {
		{kind = .Key, key = "root"},
		{kind = .Key, key = "a"},
		{kind = .Attribute, key = "aria-label"},
	}, true,
		`.root.a.&["aria-label"]`,
		`$.root.a['@aria-label']`,
		`/root/a/@aria-label`,
		`root > a[aria-label]`,
	)
}

@(test)
path_out_cli_dialects_formats_and_validation :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Standalone `--path-out` across all 4 dialects on nested JSON with arrays and non-identifier keys.
	{
		src := `{"users":[{"name":"Ada","meta":{"a-b":"target"}},{"name":"Bob","first name":"target"}]}`
		r_jq := invoke_str({"--path-out", "jq", `.. | select(. == "target")`}, src); defer run_out_destroy(&r_jq)
		testing.expect_value(t, r_jq.code, 0)
		testing.expect_value(t, r_jq.stdout, ".users[0].meta[\"a-b\"]\n.users[1][\"first name\"]\n")

		r_jp := invoke_str({"--path-out", "jsonpath", `.. | select(. == "target")`}, src); defer run_out_destroy(&r_jp)
		testing.expect_value(t, r_jp.code, 0)
		testing.expect_value(t, r_jp.stdout, "$.users[0].meta['a-b']\n$.users[1]['first name']\n")

		r_xp := invoke_str({"--path-out", "xpath", `.. | select(. == "target")`}, src); defer run_out_destroy(&r_xp)
		testing.expect_value(t, r_xp.code, 0)
		testing.expect_value(t, r_xp.stdout, "/users[1]/meta/a-b\n/users[2]/*[local-name()='first name']\n")

		r_css := invoke_str({"--path-out", "css", `.. | select(. == "target")`}, src); defer run_out_destroy(&r_css)
		testing.expect_value(t, r_css.code, 0)
		testing.expect_value(t, r_css.stdout, "users:nth-of-type(1) > meta > a-b\nusers:nth-of-type(2) > first\\ name\n")
	}

	// 2. Combined `--where --path-out DIALECT` on both tape-backed and computed values.
	{
		p := write_tmp_file(t, dir, "u.json", transmute([]u8)string("{\n  \"users\": [\n    {\"name\": \"Ada\", \"x\": 3}\n  ]\n}\n")); defer delete(p)

		r1 := invoke({"--where", "--path-out", "jq", "-c", ".users[0].name", p}); defer run_out_destroy(&r1)
		testing.expect_value(t, r1.code, 0)
		want1 := fmt.aprintf("%s:3:14: .users[0].name \"Ada\"\n", p); defer delete(want1)
		testing.expect_value(t, r1.stdout, want1)

		r2 := invoke({"--where", "--path-out", "xpath", "-c", ".users[0].name", p}); defer run_out_destroy(&r2)
		testing.expect_value(t, r2.code, 0)
		want2 := fmt.aprintf("%s:3:14: /users[1]/name \"Ada\"\n", p); defer delete(want2)
		testing.expect_value(t, r2.stdout, want2)

		r3 := invoke({"--where", "--path-out", "jsonpath", "-c", ".users[0].x * 10", p}); defer run_out_destroy(&r3)
		testing.expect_value(t, r3.code, 0)
		want3 := fmt.aprintf("%s:1:1 (computed): $ 30\n", p); defer delete(want3)
		testing.expect_value(t, r3.stdout, want3)
	}

	// 3. Computed values standalone `--path-out` emit clean root paths (`.`, `$`, `/`, `:root`), jq & SQL.
	{
		dialects := [4]struct { name, root: string }{
			{"jq", "."},
			{"jsonpath", "$"},
			{"xpath", "/"},
			{"css", ":root"},
		}
		for d in dialects {
			rj := invoke_str({"--path-out", d.name, ".x * 10"}, `{"x":5}`); defer run_out_destroy(&rj)
			testing.expect_value(t, rj.code, 0)
			testing.expect_value(t, rj.stdout, strings.concatenate({d.root, "\n"}, context.temp_allocator))

			rs := invoke_str({"--sql", "--path-out", d.name, "SELECT x * 10 FROM _"}, `{"x":5}`); defer run_out_destroy(&rs)
			testing.expect_value(t, rs.code, 0)
			testing.expect_value(t, rs.stdout, strings.concatenate({d.root, "\n"}, context.temp_allocator))
		}
	}

	// 4. XML & HTML inputs across jq, `--xpath`, `--css`, and `--jsonpath`.
	{
		xml_f := write_tmp_file(t, dir, "doc.xml", transmute([]u8)string("<root>\n  <item id=\"x1\"><name>bolt</name></item>\n  <item id=\"x2\"><name>nut</name></item>\n</root>\n")); defer delete(xml_f)
		html_f := write_tmp_file(t, dir, "page.html", transmute([]u8)string("<html>\n<body>\n  <p>first</p>\n  <p><a href=\"/about\">About</a></p>\n</body>\n</html>\n")); defer delete(html_f)

		rx1 := invoke({"--xpath", "--path-out", "xpath", "//item", xml_f}); defer run_out_destroy(&rx1)
		testing.expect_value(t, rx1.code, 0)
		testing.expect_value(t, rx1.stdout, "/root/item[1]\n/root/item[2]\n")

		rx2 := invoke({"--xpath", "--path-out", "xpath", "//item/@id", xml_f}); defer run_out_destroy(&rx2)
		testing.expect_value(t, rx2.code, 0)
		testing.expect_value(t, rx2.stdout, "/root/item[1]/@id\n/root/item[2]/@id\n")

		rx3 := invoke({"--xpath", "--where", "--path-out", "css", "-c", "//item[@id='x2']", xml_f}); defer run_out_destroy(&rx3)
		testing.expect_value(t, rx3.code, 0)
		testing.expect(t, strings.contains(rx3.stdout, ":3:3: root > item:nth-of-type(2) "), rx3.stdout)

		rh1 := invoke({"--css", "--path-out", "css", "a", html_f}); defer run_out_destroy(&rh1)
		testing.expect_value(t, rh1.code, 0)
		testing.expect_value(t, rh1.stdout, "html > body > p:nth-of-type(2) > a\n")

		rh2 := invoke({"--css", "--path-out", "xpath", "a attr{href}", html_f}); defer run_out_destroy(&rh2)
		testing.expect_value(t, rh2.code, 0)
		testing.expect_value(t, rh2.stdout, "/html/body/p[2]/a/@href\n")

		rh3 := invoke({"--path-out", "css", `css("a") | .&href`, html_f}); defer run_out_destroy(&rh3)
		testing.expect_value(t, rh3.code, 0)
		testing.expect_value(t, rh3.stdout, "html > body > p:nth-of-type(2) > a[href]\n")

		// JSONPath query emitting jq paths.
		rjp := invoke_str({"--jsonpath", "--path-out", "jq", "$.users[*].name"}, `{"users":[{"name":"Ada"},{"name":"Bob"}]}`); defer run_out_destroy(&rjp)
		testing.expect_value(t, rjp.code, 0)
		testing.expect_value(t, rjp.stdout, ".users[0].name\n.users[1].name\n")

		// CSV tabular row path.
		rcsv := invoke_str({"--from", "csv", "--path-out", "jq", ".score"}, "name,score\nada,10\nbob,20\n"); defer run_out_destroy(&rcsv)
		testing.expect_value(t, rcsv.code, 0)
		testing.expect_value(t, rcsv.stdout, ".score\n.score\n")
	}

	// 5. A jq path generated for a repeated XML element indexes it, so feeding it back into edit keeps siblings.
	{
		xml_src := `<r><i id="a">1</i><i id="b">2</i></r>`
		rp := invoke_str({"--from", "xml", "--path-out", "jq", `.r.i[1].&id`}, xml_src); defer run_out_destroy(&rp)
		testing.expect_value(t, rp.code, 0)
		testing.expect_value(t, rp.stdout, ".r.i[1].&id\n")

		filter := fmt.aprintf(`%s = "z"`, strings.trim_space(rp.stdout)); defer delete(filter)
		re := invoke_str({"--from", "xml", "edit", filter}, xml_src); defer run_out_destroy(&re)
		testing.expect_value(t, re.code, 0)
		testing.expect_value(t, re.stdout, `<r><i id="a">1</i><i id="z">2</i></r>`)
	}

	// 6. Validation rejections and help documentation.
	{
		bad_cases := [?][]string{
			{"--path-out", "bogus", "."},
			{"--path-out", "jqq", "."},
			{"--path-out", "jq", "--to", "yaml", "."},
			{"--path-out", "jq", "--to", "table", "."},
			{"--path-out", "jq", "--sample", "2", "."},
			{"--where", "--sample", "2", "."},
			{"fmt", "--path-out", "jq"},
			{"check", "--path-out", "jq"},
			{"edit", "--path-out", "jq", "."},
		}
		for args in bad_cases {
			r := invoke_str(args, `{"a":1}`); defer run_out_destroy(&r)
			testing.expectf(t, r.code == 2, "expected exit 2 for %v, got %d (stderr=%q)", args, r.code, r.stderr)
		}

		// Did-you-mean hint on typo.
		r_dym := invoke_str({"--path-out", "jqq", "."}, `{}`); defer run_out_destroy(&r_dym)
		testing.expect_value(t, r_dym.code, 2)
		testing.expect(t, strings.contains(r_dym.stderr, `did you mean "jq"`), r_dym.stderr)

		// Help documents `--path-out` cleanly and stays <= 80 columns.
		rh := invoke({"--help"}); defer run_out_destroy(&rh)
		testing.expect_value(t, rh.code, 0)
		testing.expect(t, strings.contains(rh.stdout, "--path-out"), rh.stdout)
		for topic in ([?]string{"sql", "jsonpath", "xpath", "css"}) {
			rt := invoke({"help", topic}); defer run_out_destroy(&rt)
			testing.expect_value(t, rt.code, 0)
			testing.expect(t, strings.contains(rt.stdout, "--path-out"), rt.stdout)
			s := rt.stdout
			for line in strings.split_lines_iterator(&s) {
				testing.expectf(t, len(line) <= 80, "help %s line > 80 cols (%d): %q", topic, len(line), line)
			}
		}
	}
}
