package cli_tests

import "core:strings"
import "core:testing"
import "stury:testkit"

// Regression tests for structural lossless-edit fixes 1-5 from review.

@(test)
review_edit_fix1_yaml_sequence_comments :: proc(t: ^testing.T) {
	testkit.deadline(t)

	src :=
		"items:\n" +
		"  # alpha item\n" +
		"  - name: a\n" +
		"    v: 1 # v1\n" +
		"  # beta item\n" +
		"  - name: b\n" +
		"    v: 2 # v2\n"

	// Reverse moves both leading and inline comments with their sequence items.
	rrev := invoke_str({"--from", "yaml", "edit", ".items |= reverse"}, src)
	defer run_out_destroy(&rrev)
	testing.expect_value(t, rrev.code, 0)
	testing.expect_value(t, rrev.stdout,
		"items:\n" +
		"  # beta item\n" +
		"  - name: b\n" +
		"    v: 2 # v2\n" +
		"  # alpha item\n" +
		"  - name: a\n" +
		"    v: 1 # v1\n")

	// sort_by moves both leading and inline comments with their sequence items.
	rsort_src :=
		"items:\n" +
		"  # beta item\n" +
		"  - name: b\n" +
		"    v: 2 # v2\n" +
		"  # alpha item\n" +
		"  - name: a\n" +
		"    v: 1 # v1\n"
	rsort := invoke_str({"--from", "yaml", "edit", ".items |= sort_by(.v)"}, rsort_src)
	defer run_out_destroy(&rsort)
	testing.expect_value(t, rsort.code, 0)
	testing.expect_value(t, rsort.stdout, src)

	// Deleting item 0 removes `# alpha item` and keeps `# beta item` on item b.
	rdel := invoke_str({"--from", "yaml", "edit", "del(.items[0])"}, src)
	defer run_out_destroy(&rdel)
	testing.expect_value(t, rdel.code, 0)
	testing.expect_value(t, rdel.stdout,
		"items:\n" +
		"  # beta item\n" +
		"  - name: b\n" +
		"    v: 2 # v2\n")

	// Container header comment separated by a blank line stays above the sequence on reorder and delete.
	hdr_src :=
		"items:\n" +
		"  # header\n" +
		"\n" +
		"  # alpha item\n" +
		"  - name: a\n" +
		"    v: 1\n" +
		"  # beta item\n" +
		"  - name: b\n" +
		"    v: 2\n"
	rhrev := invoke_str({"--from", "yaml", "edit", ".items |= reverse"}, hdr_src)
	defer run_out_destroy(&rhrev)
	testing.expect_value(t, rhrev.code, 0)
	testing.expect_value(t, rhrev.stdout,
		"items:\n" +
		"  # header\n" +
		"\n" +
		"  # beta item\n" +
		"  - name: b\n" +
		"    v: 2\n" +
		"  # alpha item\n" +
		"  - name: a\n" +
		"    v: 1\n")

	rhdel := invoke_str({"--from", "yaml", "edit", "del(.items[0])"}, hdr_src)
	defer run_out_destroy(&rhdel)
	testing.expect_value(t, rhdel.code, 0)
	testing.expect_value(t, rhdel.stdout,
		"items:\n" +
		"  # header\n" +
		"\n" +
		"  # beta item\n" +
		"  - name: b\n" +
		"    v: 2\n")
}

@(test)
review_edit_fix2_key_rename_order_and_comments :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// XML: renaming key `a -> z` via `with_entries` keeps `<z>` in slot 0 before `<b>` and `<c>`, preserving attributes.
	rxml := invoke_str(
		{"--from", "xml", "edit", `.config |= with_entries(if .key == "a" then .key = "z" else . end)`},
		"<config><a id=\"1\">1</a><b>2</b><c>3</c></config>\n",
	)
	defer run_out_destroy(&rxml)
	testing.expect_value(t, rxml.code, 0)
	testing.expect_value(t, rxml.stdout, "<config><z id=\"1\">1</z><b>2</b><c>3</c></config>\n")

	// XML: renaming key + changing value still preserves slot 0 ordering.
	rxml2 := invoke_str(
		{"--from", "xml", "edit", `.config |= with_entries(if .key == "a" then .key = "z" | .value = "9" else . end)`},
		"<config><a>1</a><b>2</b><c>3</c></config>\n",
	)
	defer run_out_destroy(&rxml2)
	testing.expect_value(t, rxml2.code, 0)
	testing.expect_value(t, rxml2.stdout, "<config><z>9</z><b>2</b><c>3</c></config>\n")

	// XML: reversing sibling entries via `to_entries | reverse | from_entries` reorders elements in place.
	rxml_rev := invoke_str(
		{"--from", "xml", "edit", `.config |= (to_entries | reverse | from_entries)`},
		"<config><a>1</a><b>2</b><c>3</c></config>\n",
	)
	defer run_out_destroy(&rxml_rev)
	testing.expect_value(t, rxml_rev.code, 0)
	testing.expect_value(t, rxml_rev.stdout, "<config><c>3</c><b>2</b><a>1</a></config>\n")

	// HTML: renaming sibling element via `with_entries` preserves sibling position.
	rhtml := invoke_str(
		{"--from", "html", "edit", `.html.body.div |= with_entries(if .key == "span" then .key = "em" else . end)`},
		"<div><span>1</span><b>2</b><i>3</i></div>\n",
	)
	defer run_out_destroy(&rhtml)
	testing.expect_value(t, rhtml.code, 0)
	testing.expect_value(t, rhtml.stdout, "<div><em>1</em><b>2</b><i>3</i></div>\n")

	// YAML: `with_entries` key rename preserves both leading and inline comments and position.
	ryaml := invoke_str(
		{"--from", "yaml", "edit", `with_entries(if .key == "a" then .key = "z" else . end)`},
		"# lead a\na: 1 # inline a\nb: 2\n",
	)
	defer run_out_destroy(&ryaml)
	testing.expect_value(t, ryaml.code, 0)
	testing.expect_value(t, ryaml.stdout, "# lead a\nz: 1 # inline a\nb: 2\n")

	// JSONC: `with_entries` key rename preserves both leading and inline comments and position.
	rjsonc := invoke_str(
		{"--from", "jsonc", "edit", `with_entries(if .key == "a" then .key = "z" else . end)`},
		"{\n  // lead a\n  \"a\": 1, // inline a\n  \"b\": 2\n}\n",
	)
	defer run_out_destroy(&rjsonc)
	testing.expect_value(t, rjsonc.code, 0)
	testing.expect_value(t, rjsonc.stdout, "{\n  // lead a\n  \"z\": 1, // inline a\n  \"b\": 2\n}\n")

	// TOML: `with_entries` key rename preserves both leading and inline comments and position.
	rtoml := invoke_str(
		{"--from", "toml", "edit", `with_entries(if .key == "a" then .key = "z" else . end)`},
		"# lead a\na = 1 # inline a\nb = 2\n",
	)
	defer run_out_destroy(&rtoml)
	testing.expect_value(t, rtoml.code, 0)
	testing.expect_value(t, rtoml.stdout, "# lead a\nz = 1 # inline a\nb = 2\n")

	// Explicit delete + append (`del(.a) | .z = 99`) must NOT steal `a`'s comments.
	rdeladd := invoke_str(
		{"--from", "yaml", "edit", `del(.a) | .z = 99`},
		"# lead a\na: 1 # inline a\nb: 2\n",
	)
	defer run_out_destroy(&rdeladd)
	testing.expect_value(t, rdeladd.code, 0)
	testing.expect_value(t, rdeladd.stdout, "b: 2\nz: 99\n")
}

@(test)
review_edit_fix3_yaml_anchor_delete_and_rename :: proc(t: ^testing.T) {
	testkit.deadline(t)

	src :=
		"defaults: &def\n" +
		"  x: 1\n" +
		"  y: 2\n" +
		"service:\n" +
		"  cfg: *def\n"

	// Without `--reflow`, deleting an anchor site with live aliases returns a clear refusal (never "invalid edit target or syntax").
	rno := invoke_str({"--from", "yaml", "edit", "del(.defaults)"}, src)
	defer run_out_destroy(&rno)
	testing.expect(t, rno.code != 0)
	testing.expect(t, strings.contains(rno.stderr, "anchored") && strings.contains(rno.stderr, "--reflow"), rno.stderr)
	testing.expect(t, !strings.contains(rno.stderr, "invalid edit target or syntax"), rno.stderr)

	// With `--reflow`, deleting the anchor site cleanly unshares and inlines into the surviving alias.
	rref := invoke_str({"--from", "yaml", "edit", "--reflow", "del(.defaults)"}, src)
	defer run_out_destroy(&rref)
	testing.expect_value(t, rref.code, 0)
	testing.expect_value(t, rref.stdout,
		"service:\n" +
		"  cfg:\n" +
		"    x: 1\n" +
		"    y: 2\n")

	// With 2 surviving aliases under `--reflow`, `&def` moves to the first alias and the second keeps `*def`.
	src2 :=
		"defaults: &def\n" +
		"  x: 1\n" +
		"  y: 2\n" +
		"service:\n" +
		"  c1: *def\n" +
		"  c2: *def\n"
	rref2 := invoke_str({"--from", "yaml", "edit", "--reflow", "del(.defaults)"}, src2)
	defer run_out_destroy(&rref2)
	testing.expect_value(t, rref2.code, 0)
	testing.expect_value(t, rref2.stdout,
		"service:\n" +
		"  c1: &def\n" +
		"    x: 1\n" +
		"    y: 2\n" +
		"  c2: *def\n")

	// Renaming the anchored mapping key via `with_entries` keeps `&def` in place and `*def` intact.
	rren := invoke_str({"--from", "yaml", "edit", `with_entries(if .key == "defaults" then .key = "base" else . end)`}, src)
	defer run_out_destroy(&rren)
	testing.expect_value(t, rren.code, 0)
	testing.expect_value(t, rren.stdout,
		"base: &def\n" +
		"  x: 1\n" +
		"  y: 2\n" +
		"service:\n" +
		"  cfg: *def\n")

	// Merge-key (`<<: *def`) anchor deletion refuses cleanly without `--reflow` and unshares under `--reflow`.
	msrc :=
		"defaults: &def\n" +
		"  x: 1\n" +
		"service:\n" +
		"  <<: *def\n" +
		"  y: 2\n"
	rmno := invoke_str({"--from", "yaml-merge", "edit", "del(.defaults)"}, msrc)
	defer run_out_destroy(&rmno)
	testing.expect(t, rmno.code != 0)
	testing.expect(t, strings.contains(rmno.stderr, "anchored") && strings.contains(rmno.stderr, "--reflow"), rmno.stderr)

	rmref := invoke_str({"--from", "yaml-merge", "edit", "--reflow", "del(.defaults)"}, msrc)
	defer run_out_destroy(&rmref)
	testing.expect_value(t, rmref.code, 0)
	testing.expect_value(t, rmref.stdout,
		"service:\n" +
		"  <<:\n" +
		"    x: 1\n" +
		"  y: 2\n")
}

@(test)
review_edit_fix4_multidoc_yaml_patch :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	p7396 := write_tmp_file(t, dir, "merge.json", transmute([]u8)string(`{"b": 3}`)); defer delete(p7396)
	p6902 := write_tmp_file(t, dir, "patch.json", transmute([]u8)string(`[{"op":"add","path":"/b","value":9}]`)); defer delete(p6902)
	pnoop := write_tmp_file(t, dir, "noop.json", transmute([]u8)string(`{}`)); defer delete(pnoop)

	// RFC 7396 `--merge-patch` on multi-document YAML with explicit `---` and comments.
	ym1 := "---\n# d1\na: 1\n---\n# d2\na: 2\n"
	rmp := invoke_str({"--from", "yaml", "edit", "--merge-patch", p7396}, ym1)
	defer run_out_destroy(&rmp)
	testing.expect_value(t, rmp.code, 0)
	testing.expect_value(t, rmp.stdout, "---\n# d1\na: 1\nb: 3\n---\n# d2\na: 2\nb: 3\n")

	// RFC 6902 `--patch` on multi-document YAML without leading `---`.
	ym2 := "a: 1\n---\na: 2\n"
	rp := invoke_str({"--from", "yaml", "edit", "--patch", p6902}, ym2)
	defer run_out_destroy(&rp)
	testing.expect_value(t, rp.code, 0)
	testing.expect_value(t, rp.stdout, "a: 1\nb: 9\n---\na: 2\nb: 9\n")

	// `--check` exits 0 on no-op and 1 on change for multi-doc YAML.
	rchk0 := invoke_str({"--from", "yaml", "edit", "--check", "--merge-patch", pnoop}, ym1)
	defer run_out_destroy(&rchk0)
	testing.expect_value(t, rchk0.code, 0)

	rchk1 := invoke_str({"--from", "yaml", "edit", "--check", "--merge-patch", p7396}, ym1)
	defer run_out_destroy(&rchk1)
	testing.expect_value(t, rchk1.code, 1)
}

@(test)
review_edit_fix5_toml_table_insert_spacing :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Table followed by blank line + next header: insert directly under `[a]`, keep blank line before `[b]`.
	r1 := invoke_str({"--from", "toml", "edit", ".a.z = 3"}, "[a]\nx = 1\n\n[b]\ny = 2\n")
	defer run_out_destroy(&r1)
	testing.expect_value(t, r1.code, 0)
	testing.expect_value(t, r1.stdout, "[a]\nx = 1\nz = 3\n\n[b]\ny = 2\n")

	// Table followed directly by next header (no blank line): stay compact.
	r2 := invoke_str({"--from", "toml", "edit", ".a.z = 3"}, "[a]\nx = 1\n[b]\ny = 2\n")
	defer run_out_destroy(&r2)
	testing.expect_value(t, r2.code, 0)
	testing.expect_value(t, r2.stdout, "[a]\nx = 1\nz = 3\n[b]\ny = 2\n")

	// Table followed by blank line + section comment + `[b]`: keep blank line and comment attached to `[b]`.
	r3 := invoke_str({"--from", "toml", "edit", ".a.z = 3"}, "[a]\nx = 1\n\n# comment for b\n[b]\ny = 2\n")
	defer run_out_destroy(&r3)
	testing.expect_value(t, r3.code, 0)
	testing.expect_value(t, r3.stdout, "[a]\nx = 1\nz = 3\n\n# comment for b\n[b]\ny = 2\n")

	// Empty table `[a]` followed by blank line + `[b]`.
	r4 := invoke_str({"--from", "toml", "edit", ".a.z = 3"}, "[a]\n\n[b]\ny = 2\n")
	defer run_out_destroy(&r4)
	testing.expect_value(t, r4.code, 0)
	testing.expect_value(t, r4.stdout, "[a]\nz = 3\n\n[b]\ny = 2\n")

	// Root key inserted before blank line + `[a]`.
	r5 := invoke_str({"--from", "toml", "edit", ".m = 2"}, "k = 1\n\n[a]\nx = 1\n")
	defer run_out_destroy(&r5)
	testing.expect_value(t, r5.code, 0)
	testing.expect_value(t, r5.stdout, "k = 1\nm = 2\n\n[a]\nx = 1\n")

	// Implicit table `[a]` inserted after `[a.sub]` before blank line + `[b]`.
	r6 := invoke_str({"--from", "toml", "edit", ".a.z = 3"}, "[a.sub]\nx = 1\n\n[b]\ny = 2\n")
	defer run_out_destroy(&r6)
	testing.expect_value(t, r6.code, 0)
	testing.expect_value(t, r6.stdout, "[a.sub]\nx = 1\n\n[a]\nz = 3\n\n[b]\ny = 2\n")

	// New table appended to file ending with a trailing blank line avoids double blank lines.
	r7 := invoke_str({"--from", "toml", "edit", ".b = {y: 2}"}, "[a]\nx = 1\n\n")
	defer run_out_destroy(&r7)
	testing.expect_value(t, r7.code, 0)
	testing.expect_value(t, r7.stdout, "[a]\nx = 1\n\n[b]\ny = 2\n")

	// Array-of-tables append before blank line + `[other]` keeps blank-line separation on both sides.
	r8 := invoke_str({"--from", "toml", "edit", ".items += [{a: 2}]"}, "[[items]]\na = 1\n\n[other]\nb = 2\n")
	defer run_out_destroy(&r8)
	testing.expect_value(t, r8.code, 0)
	testing.expect_value(t, r8.stdout, "[[items]]\na = 1\n\n[[items]]\na = 2\n\n[other]\nb = 2\n")
}

@(test)
p0_edit_array_reconciler_matches_query_mode :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Case :: struct {
		filter: string,
		input:  string,
	}
	cases := [?]Case{
		{`del(.b[1]) | .b += [9]`, `{"b":[1,2,3]}` + "\n"},
		{`del(.b[0]) | .b = [9] + .b`, `{"b":[1,2,3]}` + "\n"},
		{`del(.[1]) | [0] + . + [9]`, `[1,2,3]` + "\n"},
		{`sort | .[0] = 0`, `[3,2,1,5,4]` + "\n"},
		{`reverse | .[0] = 99`, `[1,2,3,4]` + "\n"},
		{`unique`, `[3,1,3,2]` + "\n"},
		{`unique_by(.k)`, `[{"k":3,"v":"a"},{"k":1,"v":"b"},{"k":3,"v":"c"},{"k":2,"v":"d"}]` + "\n"},
		{`sort_by(.k) | .[0].v = "z"`, `[{"k":3,"v":"a"},{"k":1,"v":"b"},{"k":2,"v":"c"}]` + "\n"},
		{`.[1:3]`, `[10,20,30,40]` + "\n"},
		{`.a |= (del(.[1]) | . + [99]) | .b |= (sort | .[0] = 0)`, `{"a":[1,2,3],"b":[3,1,2]}` + "\n"},
	}

	for c in cases {
		re := invoke_str({"edit", c.filter}, c.input)
		defer run_out_destroy(&re)
		testing.expect_value(t, re.code, 0)

		// Compare edited output parsed via compact JSON against direct query mode.
		rq := invoke_str({"-c", c.filter}, c.input)
		defer run_out_destroy(&rq)
		testing.expect_value(t, rq.code, 0)

		rnorm := invoke_str({"-c", "."}, re.stdout)
		defer run_out_destroy(&rnorm)
		testing.expect_value(t, rnorm.code, 0)
		testing.expect_value(t, rnorm.stdout, rq.stdout)
	}
}

@(test)
p0_xml_pi_cdata_entity_and_comments :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// PI before element: attribute edit, value edit, and --reflow all preserve text.
	pi_src := `<r><?pi x?><a k="v">text</a><b>z</b></r>`
	r1 := invoke_str({"--from", "xml", "edit", `.r.a.&k = "w"`}, pi_src)
	defer run_out_destroy(&r1)
	testing.expect_value(t, r1.code, 0)
	testing.expect_value(t, r1.stdout, `<r><?pi x?><a k="w">text</a><b>z</b></r>`)

	r2 := invoke_str({"--from", "xml", "edit", "--reflow", `.r.a.&k = "w"`}, pi_src)
	defer run_out_destroy(&r2)
	testing.expect_value(t, r2.code, 0)
	testing.expect_value(t, r2.stdout, `<r><?pi x?><a k="w">text</a><b>z</b></r>`)

	// PI before root, PI after element, sibling PIs, and interior foot PI.
	r3 := invoke_str({"--from", "xml", "edit", `.r.a.&k = "w"`}, `<?pi root?><r><?pi1?><?pi2?><a k="v">text<?pi foot?></a><?pi after?><b>z</b></r>`)
	defer run_out_destroy(&r3)
	testing.expect_value(t, r3.code, 0)
	testing.expect_value(t, r3.stdout, `<?pi root?><r><?pi1?><?pi2?><a k="w">text<?pi foot?></a><?pi after?><b>z</b></r>`)

	// CDATA and numeric entity spellings survive attribute and sibling edits.
	r4 := invoke_str({"--from", "xml", "edit", `.r.a.&k = "w"`}, `<r><a k="v"><![CDATA[x<y]]></a><b>1</b></r>`)
	defer run_out_destroy(&r4)
	testing.expect_value(t, r4.code, 0)
	testing.expect_value(t, r4.stdout, `<r><a k="w"><![CDATA[x<y]]></a><b>1</b></r>`)

	r5 := invoke_str({"--from", "xml", "edit", `.r.a.&k = "w"`}, `<r><a k="v">caf&#233;</a><b>1</b></r>`)
	defer run_out_destroy(&r5)
	testing.expect_value(t, r5.code, 0)
	testing.expect_value(t, r5.stdout, `<r><a k="w">caf&#233;</a><b>1</b></r>`)

	// Delete middle element + reorder surviving elements must not resurrect the deleted element.
	r6 := invoke_str({"--from", "xml", "edit", `.r |= {c, a}`}, `<r><a>1</a><b>2</b><c>3</c></r>`)
	defer run_out_destroy(&r6)
	testing.expect_value(t, r6.code, 0)
	testing.expect_value(t, r6.stdout, `<r><c>3</c><a>1</a></r>`)

	// Whole-number float values (e.g. `2.0`, `0.0`) round-trip through XML edit verification cleanly.
	r7 := invoke_str({"--from", "xml", "edit", `.r.a = (1.5 + 0.5)`}, `<r><a>1</a></r>`)
	defer run_out_destroy(&r7)
	testing.expect_value(t, r7.code, 0)
	testing.expect_value(t, r7.stdout, `<r><a>2</a></r>`)

	// Deleting nested child + editing `#text` on an attributed element passes verification.
	r8 := invoke_str({"--from", "xml", "edit", `del(.r.a.b) | .r.a."#text" = "ok"`}, `<r><a id="1">old<b>drop</b></a></r>`)
	defer run_out_destroy(&r8)
	testing.expect_value(t, r8.code, 0)
	testing.expect_value(t, r8.stdout, `<r><a id="1">ok</a></r>`)
}

@(test)
p0_comment_ownership_and_file_headers :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Delete-last + insert never moves deleted inline comment onto newcomer.
	ry1 := invoke_str({"--from", "yaml", "edit", `del(.b) | .c = 3`}, "a: 1\nb: 2 # b comment\n")
	defer run_out_destroy(&ry1)
	testing.expect_value(t, ry1.code, 0)
	testing.expect_value(t, ry1.stdout, "a: 1\nc: 3\n")

	// YAML file header directive survives deleting the first key.
	ry2 := invoke_str({"--from", "yaml", "edit", `del(.apiVersion)`}, "# yaml-language-server: $schema=https://example/schema.json\napiVersion: v1\nkind: Config\n")
	defer run_out_destroy(&ry2)
	testing.expect_value(t, ry2.code, 0)
	testing.expect_value(t, ry2.stdout, "# yaml-language-server: $schema=https://example/schema.json\nkind: Config\n")

	// TOML file header directive survives deleting the first key and first section.
	rt1 := invoke_str({"--from", "toml", "edit", `del(.a)`}, "#:schema https://example/schema.json\na = 1\nb = 2\n")
	defer run_out_destroy(&rt1)
	testing.expect_value(t, rt1.code, 0)
	testing.expect_value(t, rt1.stdout, "#:schema https://example/schema.json\nb = 2\n")

	rt2 := invoke_str({"--from", "toml", "edit", `del(.a)`}, "#:schema https://example/schema.json\n[a]\nx = 1\n[b]\ny = 2\n")
	defer run_out_destroy(&rt2)
	testing.expect_value(t, rt2.code, 0)
	testing.expect_value(t, rt2.stdout, "#:schema https://example/schema.json\n[b]\ny = 2\n")

	// TOML mid-file `# Copyright` comment belongs to the member it precedes, never stolen into file header.
	rt3 := invoke_str({"--from", "toml", "edit", `del(.b)`}, "a = 1\n# Copyright note for b\nb = 2\nc = 3\n")
	defer run_out_destroy(&rt3)
	testing.expect_value(t, rt3.code, 0)
	testing.expect_value(t, rt3.stdout, "a = 1\nc = 3\n")

	// TOML & YAML directives placed after a title comment + blank line still survive deleting the first key.
	rt4 := invoke_str({"--from", "toml", "edit", `del(.a)`}, "# Title\n\n#:schema https://example/schema.json\na = 1\nb = 2\n")
	defer run_out_destroy(&rt4)
	testing.expect_value(t, rt4.code, 0)
	testing.expect(t, strings.contains(rt4.stdout, "#:schema https://example/schema.json"), rt4.stdout)

	ry3 := invoke_str({"--from", "yaml", "edit", `del(.a)`}, "# Title\n\n# yaml-language-server: $schema=https://example/schema.json\na: 1\nb: 2\n")
	defer run_out_destroy(&ry3)
	testing.expect_value(t, ry3.code, 0)
	testing.expect(t, strings.contains(ry3.stdout, "# yaml-language-server:"), ry3.stdout)

	// JSONC/JSON5: deleting a member removes its own leading comment and never transfers inline comment to newcomer.
	rj1 := invoke_str({"--from", "jsonc", "edit", `del(.b)`}, "{\n  \"a\": 1,\n  // b comment\n  \"b\": 2,\n  \"c\": 3\n}\n")
	defer run_out_destroy(&rj1)
	testing.expect_value(t, rj1.code, 0)
	testing.expect_value(t, rj1.stdout, "{\n  \"a\": 1,\n  \"c\": 3\n}\n")

	rj2 := invoke_str({"--from", "jsonc", "edit", `del(.b) | .c = 3`}, "{\n  \"a\": 1,\n  \"b\": 2 // b comment\n}\n")
	defer run_out_destroy(&rj2)
	testing.expect_value(t, rj2.code, 0)
	testing.expect_value(t, rj2.stdout, "{\n  \"a\": 1,\n  \"c\": 3\n}\n")

	// XML: deleting an element removes its own leading and inline comments.
	rx1 := invoke_str({"--from", "xml", "edit", `del(.r.a)`}, `<r><!-- a lead --><a>1</a><!-- a inline --><b>2</b></r>`)
	defer run_out_destroy(&rx1)
	testing.expect_value(t, rx1.code, 0)
	testing.expect_value(t, rx1.stdout, `<r><b>2</b></r>`)
}
