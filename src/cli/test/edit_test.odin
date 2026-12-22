package cli_tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "stury:testkit"

@(test)
edit_yaml_sequence_comments :: proc(t: ^testing.T) {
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
edit_key_rename_order_and_comments :: proc(t: ^testing.T) {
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
edit_yaml_anchor_delete_and_rename :: proc(t: ^testing.T) {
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
edit_multidoc_yaml_patch :: proc(t: ^testing.T) {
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

	// `edit -s` and `--from yaml --to yaml` on multi-doc YAML do not duplicate `---`.
	mf := write_tmp_file(t, dir, "multi.yaml", transmute([]u8)string("---\na: 1\n---\nb: 2\n")); defer delete(mf)
	r1 := invoke({"edit", "-s", ".", mf})
	defer run_out_destroy(&r1)
	testing.expect_value(t, r1.code, 0)
	testing.expect_value(t, r1.stdout, "---\na: 1\n---\nb: 2\n")

	r2 := invoke({"--from", "yaml", "--to", "yaml", ".", mf})
	defer run_out_destroy(&r2)
	testing.expect_value(t, r2.code, 0)
	testing.expect_value(t, r2.stdout, "---\na: 1\n---\nb: 2\n")

	// YAML flow-mapping replacement preserves inserted keys.
	yf := write_tmp_file(t, dir, "flow.yaml", transmute([]u8)string("a: {b: 1}\n")); defer delete(yf)
	rf := invoke({"edit", `.a = {c: 1, d: 2}`, yf})
	defer run_out_destroy(&rf)
	testing.expect_value(t, rf.code, 0)
	testing.expect_value(t, rf.stdout, "a: {c: 1, d: 2}\n")
}

@(test)
edit_toml_table_insert_spacing :: proc(t: ^testing.T) {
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
edit_array_reconciler_matches_query_mode :: proc(t: ^testing.T) {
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
edit_xml_pi_cdata_entity_and_comments :: proc(t: ^testing.T) {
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
edit_comment_ownership_and_file_headers :: proc(t: ^testing.T) {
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

@(test)
edit_csv_tsv_raw_slurp_and_seq :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// Surgical CSV edit preserves BOM, header quotes, CRLF, and comments.
	orig_csv := "\xef\xbb\xbf\"name\",\"note\"\r\nann,x\r\n"
	ecsv := write_tmp_file(t, dir, "e.csv", transmute([]u8)orig_csv); defer delete(ecsv)

	rc := invoke({"edit", "--check", "--from", "csv", ".", ecsv}); defer run_out_destroy(&rc)
	testing.expect_value(t, rc.code, 0)
	testing.expect_value(t, rc.stderr, "")

	ri := invoke({"edit", "--from", "csv", ".", ecsv}); defer run_out_destroy(&ri)
	testing.expect_value(t, ri.code, 0)
	testing.expect_value(t, ri.stdout, orig_csv)

	orig_c := "\xef\xbb\xbf# lead comment\r\n\"name\",\"note\"\r\nann,x\r\nbob,\"hello\"\r\n"
	ccsv := write_tmp_file(t, dir, "c.csv", transmute([]u8)orig_c); defer delete(ccsv)
	re := invoke({"edit", "--from", "csv", "--comment", "#", `if .name == "ann" then .note = "y" else . end`, ccsv}); defer run_out_destroy(&re)
	testing.expect_value(t, re.code, 0)
	testing.expect_value(t, re.stdout, "\xef\xbb\xbf# lead comment\r\n\"name\",\"note\"\r\nann,y\r\nbob,\"hello\"\r\n")

	// TSV identity edit preserves BOM and CRLF.
	orig_tsv := "\xef\xbb\xbfa\tb\r\n1\t2\r\n"
	etsv := write_tmp_file(t, dir, "e.tsv", transmute([]u8)orig_tsv); defer delete(etsv)
	rt_chk := invoke({"edit", "--check", "--from", "tsv", ".", etsv}); defer run_out_destroy(&rt_chk)
	testing.expect_value(t, rt_chk.code, 0)

	// `--no-header` and custom `--delimiter` identity edits preserve bytes.
	rnh := invoke_str({"edit", "--from", "csv", "--no-header", "."}, "1,2\r\n3,4\r\n"); defer run_out_destroy(&rnh)
	testing.expect_value(t, rnh.code, 0)
	testing.expect_value(t, rnh.stdout, "1,2\r\n3,4\r\n")

	rdel := invoke_str({"edit", "--from", "csv", "--delimiter", ";", "."}, "a;b\r\n1;2\r\n"); defer run_out_destroy(&rdel)
	testing.expect_value(t, rdel.code, 0)
	testing.expect_value(t, rdel.stdout, "a;b\r\n1;2\r\n")

	// Row deletion and slurp sort_by work cleanly without aliasing overlay handles.
	rsel := invoke_str({"edit", "--from", "csv", `select(.a != "1")`}, "a,b\n1,9\n2,5\n"); defer run_out_destroy(&rsel)
	testing.expect_value(t, rsel.code, 0)
	testing.expect_value(t, rsel.stdout, "a,b\n2,5\n")

	rsort := invoke_str({"edit", "--from", "csv", "-s", "sort_by(.b)"}, "a,b\n1,9\n2,5\n"); defer run_out_destroy(&rsort)
	testing.expect_value(t, rsort.code, 0)
	testing.expect_value(t, rsort.stdout, "a,b\n2,5\n1,9\n")

	// CSV per-row edit with quoting, embedded newlines, array row output, and `input`.
	rcq := invoke_str({"--from", "csv", "edit", `.a = "x\ny" | .b = "say \"hi\""`}, "a,b\n1,2\n3,4\n"); defer run_out_destroy(&rcq)
	testing.expect_value(t, rcq.code, 0)
	testing.expect_value(t, rcq.stdout, "a,b\n\"x\ny\",\"say \"\"hi\"\"\"\n\"x\ny\",\"say \"\"hi\"\"\"\n")

	rca := invoke_str({"--from", "csv", "edit", "[.b, .a]"}, "a,b\n1,2\n"); defer run_out_destroy(&rca)
	testing.expect_value(t, rca.code, 0)
	testing.expect_value(t, rca.stdout, "a,b\n2,1\n")

	rci := invoke_str({"--from", "csv", "edit", ".b = input.b"}, "a,b\n1,2\n3,4\n"); defer run_out_destroy(&rci)
	testing.expect_value(t, rci.code, 0)
	testing.expect_value(t, rci.stdout, "a,b\n1,4\n")

	// TSV per-row edit.
	rt := invoke_str({"--from", "tsv", "edit", `.a = "abc"`}, "a\tb\n1\t2\n3\t4\n"); defer run_out_destroy(&rt)
	testing.expect_value(t, rt.code, 0)
	testing.expect_value(t, rt.stdout, "a\tb\nabc\t2\nabc\t4\n")

	// Raw-input `-R` edit (line-by-line, multi-output with/without trailing newline, slurped, and `--diff`).
	expect_cli(t, {"-R", "edit", `select(. != "y")`}, stdin_text = "x\ny\nz\n", want_stdout = "x\nz\n")
	expect_cli(t, {"-R", "edit", `ascii_upcase, "more"`}, stdin_text = "x\ny\n", want_stdout = "X\nmore\nY\nmore\n")
	expect_cli(t, {"edit", "-R", `., (. + "2")`}, stdin_text = "last", want_stdout = "last\nlast2")
	expect_cli(t, {"-R", "-s", "edit", "ascii_upcase"}, stdin_text = "x\ny\n", want_stdout = "X\nY\n")
	{
		rd := invoke_str({"edit", "-R", "--diff", `. + "!"`}, "hello\n"); defer run_out_destroy(&rd)
		testing.expect_value(t, rd.code, 0)
		testing.expect_value(t, rd.stderr, "")
		testing.expect(t, strings.contains(rd.stdout, "-hello") && strings.contains(rd.stdout, "+hello!"), rd.stdout)
	}

	// NDJSON `-s` edit and non-array refusal.
	rnds := invoke_str({"--from", "ndjson", "-s", "edit", "reverse"}, "{\"a\":1}\n{\"a\":2}\n{\"a\":3}\n"); defer run_out_destroy(&rnds)
	testing.expect_value(t, rnds.code, 0)
	testing.expect_value(t, rnds.stdout, "{\"a\":3}\n{\"a\":2}\n{\"a\":1}\n")

	rndbad := invoke_str({"--from", "ndjson", "-s", "edit", "1"}, "{\"a\":1}\n"); defer run_out_destroy(&rndbad)
	testing.expect_value(t, rndbad.code, 5)
	testing.expect(t, strings.contains(rndbad.stderr, "array of records"), rndbad.stderr)

	// `--seq` edit without doubled newlines or doubled RS bytes.
	rseq := invoke_str({"--seq", "edit", ".a += 10"}, "\x1e{\"a\":1}\n\x1e{\"a\":2}\n"); defer run_out_destroy(&rseq)
	testing.expect_value(t, rseq.code, 0)
	testing.expect_value(t, rseq.stdout, "\x1e{\"a\":11}\n\x1e{\"a\":12}\n")

	rseq2 := invoke_str({"--seq", "edit", "., {c: 1}"}, "\x1e{\"a\":1}\n"); defer run_out_destroy(&rseq2)
	testing.expect_value(t, rseq2.code, 0)
	testing.expect_value(t, rseq2.stdout, "\x1e{\"a\":1}\n\x1e{\"c\":1}\n")
}

@(test)
edit_in_place_mode_preservation :: proc(t: ^testing.T) {
	testkit.deadline(t)
	when ODIN_OS != .Windows {
		dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
		p := write_tmp_file(t, dir, "m.json", transmute([]u8)string("{\"a\":1}\n")); defer delete(p)
		pm := write_tmp_file(t, dir, "pm.json", transmute([]u8)string("{\"a\":3}")); defer delete(pm)

		testing.expect_value(t, os.chmod(p, {.Read_User, .Write_User, .Read_Group}), os.ERROR_NONE)
		r1 := invoke({"edit", "-i", ".a = 2", p}); defer run_out_destroy(&r1)
		testing.expect_value(t, r1.code, 0)
		fi1, serr1 := os.stat(p, context.allocator)
		testing.expect_value(t, serr1, os.ERROR_NONE)
		defer os.file_info_delete(fi1, context.allocator)
		testing.expect_value(t, fi1.mode & os.Permissions_All, os.Permissions{.Read_User, .Write_User, .Read_Group})

		testing.expect_value(t, os.chmod(p, {.Read_User, .Write_User}), os.ERROR_NONE)
		r2 := invoke({"edit", "-i", "--merge-patch", pm, p}); defer run_out_destroy(&r2)
		testing.expect_value(t, r2.code, 0)
		fi2, serr2 := os.stat(p, context.allocator)
		testing.expect_value(t, serr2, os.ERROR_NONE)
		defer os.file_info_delete(fi2, context.allocator)
		testing.expect_value(t, fi2.mode & os.Permissions_All, os.Permissions{.Read_User, .Write_User})
	}
}

@(test)
edit_and_diff_patch_and_merge_patch :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	jc := write_tmp_file(t, dir, "c.jsonc", transmute([]u8)string("{\n  // keep\n  \"a\": 1,\n  \"b\": 2\n}\n")); defer delete(jc)
	yf := write_tmp_file(t, dir, "c.yaml", transmute([]u8)string("# keep\na: 1\nb: 2\n")); defer delete(yf)
	tf := write_tmp_file(t, dir, "c.toml", transmute([]u8)string("# keep\na = 1\nb = 2\n")); defer delete(tf)
	cf := write_tmp_file(t, dir, "c.csv", transmute([]u8)string("\xef\xbb\xbf\"a\",\"b\"\r\n1,2\r\n3,4\r\n")); defer delete(cf)

	p6902 := write_tmp_file(t, dir, "p6902.json", transmute([]u8)string(`[{"op":"replace","path":"/b","value":20},{"op":"add","path":"/c","value":3}]`)); defer delete(p6902)
	p7396 := write_tmp_file(t, dir, "p7396.json", transmute([]u8)string(`{"b":null,"c":99}`)); defer delete(p7396)
	pcsv := write_tmp_file(t, dir, "pcsv.json", transmute([]u8)string(`[{"op":"replace","path":"/0/b","value":"99"}]`)); defer delete(pcsv)
	pfail := write_tmp_file(t, dir, "pfail.json", transmute([]u8)string(`[{"op":"replace","path":"/a","value":99},{"op":"test","path":"/b","value":999}]`)); defer delete(pfail)
	pnoop := write_tmp_file(t, dir, "pnoop.json", transmute([]u8)string(`{"a":1}`)); defer delete(pnoop)

	r1 := invoke({"edit", "--patch", p6902, jc}); defer run_out_destroy(&r1)
	testing.expect(t, r1.code == 0 && strings.contains(r1.stdout, "// keep") && strings.contains(r1.stdout, "\"b\": 20") && strings.contains(r1.stdout, "\"c\": 3"), r1.stdout)
	// RFC 6902 on CSV preserves BOM, header quotes, CRLF.
	rcsv := invoke({"edit", "--patch", pcsv, cf}); defer run_out_destroy(&rcsv)
	testing.expect(t, rcsv.code == 0 && rcsv.stdout == "\xef\xbb\xbf\"a\",\"b\"\r\n1,99\r\n3,4\r\n", rcsv.stdout)
	// Failing `test` op is atomic on `--in-place`.
	orig_jc, _ := os.read_entire_file(jc, context.allocator); defer delete(orig_jc)
	rfail := invoke({"edit", "-i", "--patch", pfail, jc}); defer run_out_destroy(&rfail)
	testing.expect_value(t, rfail.code, 5)
	after_jc, _ := os.read_entire_file(jc, context.allocator); defer delete(after_jc)
	testing.expect_value(t, string(after_jc), string(orig_jc))
	// RFC 7396 on YAML & TOML preserves comments.
	ry := invoke({"edit", "--merge-patch", p7396, yf}); defer run_out_destroy(&ry)
	testing.expect(t, ry.code == 0 && strings.contains(ry.stdout, "# keep") && !strings.contains(ry.stdout, "b:") && strings.contains(ry.stdout, "c: 99"), ry.stdout)
	rt := invoke({"edit", "--merge-patch", p7396, tf}); defer run_out_destroy(&rt)
	testing.expect(t, rt.code == 0 && strings.contains(rt.stdout, "# keep") && !strings.contains(rt.stdout, "b =") && strings.contains(rt.stdout, "c = 99"), rt.stdout)
	// Cross-format `--to yaml`, `--check`, `--diff`, stdin patch, stdin doc, mutually exclusive flags.
	rx := invoke({"edit", "--merge-patch", p7396, "--to", "yaml", jc}); defer run_out_destroy(&rx)
	testing.expect(t, rx.code == 0 && strings.contains(rx.stdout, "c: 99"), rx.stdout)
	rchk1 := invoke({"edit", "--check", "--merge-patch", p7396, jc}); defer run_out_destroy(&rchk1)
	testing.expect_value(t, rchk1.code, 1)
	rchk0 := invoke({"edit", "--check", "--merge-patch", pnoop, jc}); defer run_out_destroy(&rchk0)
	testing.expect_value(t, rchk0.code, 0)
	rdiff := invoke({"edit", "--diff", "--merge-patch", p7396, jc}); defer run_out_destroy(&rdiff)
	testing.expect(t, rdiff.code == 0 && strings.contains(rdiff.stdout, "--- ") && strings.contains(rdiff.stdout, "+++ ") && strings.contains(rdiff.stdout, "-  \"b\"") && strings.contains(rdiff.stdout, "+  \"c\": 99"), rdiff.stdout)
	rpin := invoke_str({"edit", "--patch", "-", jc}, `[{"op":"replace","path":"/a","value":42}]`); defer run_out_destroy(&rpin)
	testing.expect(t, rpin.code == 0 && strings.contains(rpin.stdout, "\"a\": 42"), rpin.stdout)
	rdin := invoke_str({"edit", "--patch", p6902}, `{"a":1,"b":2}`); defer run_out_destroy(&rdin)
	testing.expect(t, rdin.code == 0 && strings.contains(rdin.stdout, "\"b\":20"), rdin.stdout)
	rmut := invoke({"edit", "--patch", p6902, "--merge-patch", p7396, jc}); defer run_out_destroy(&rmut)
	testing.expect_value(t, rmut.code, 2)

	// `stury diff --emit-merge-patch` and round-trip.
	da := write_tmp_file(t, dir, "da.json", transmute([]u8)string(`{"a":1,"b":2}`)); defer delete(da)
	db := write_tmp_file(t, dir, "db.json", transmute([]u8)string(`{"a":1,"c":99}`)); defer delete(db)
	dnull := write_tmp_file(t, dir, "dnull.json", transmute([]u8)string(`{"a":null,"b":2}`)); defer delete(dnull)

	dmp := invoke({"diff", "--emit-merge-patch", "-c", da, db}); defer run_out_destroy(&dmp)
	testing.expect_value(t, dmp.code, 1)
	testing.expect_value(t, dmp.stdout, "{\"b\":null,\"c\":99}\n")

	dmp0 := invoke({"diff", "--emit-merge-patch", "-c", da, da}); defer run_out_destroy(&dmp0)
	testing.expect_value(t, dmp0.code, 0)
	testing.expect_value(t, dmp0.stdout, "{}\n")

	dmp_null := invoke({"diff", "--emit-merge-patch", da, dnull}); defer run_out_destroy(&dmp_null)
	testing.expect_value(t, dmp_null.code, 5)

	// Round-trip `diff --emit-merge-patch` -> `edit --merge-patch`.
	mp_rt := write_tmp_file(t, dir, "mp_rt.json", transmute([]u8)dmp.stdout); defer delete(mp_rt)
	rapplied := invoke({"edit", "--merge-patch", mp_rt, da}); defer run_out_destroy(&rapplied)
	testing.expect_value(t, rapplied.code, 0)
	rverify := invoke_str({"diff", db, "-"}, rapplied.stdout); defer run_out_destroy(&rverify)
	testing.expect_value(t, rverify.code, 0)

	// Round-trip `diff --emit-patch` -> `edit --patch`.
	dp := invoke({"diff", "--emit-patch", da, db}); defer run_out_destroy(&dp)
	testing.expect_value(t, dp.code, 1)
	p_rt := write_tmp_file(t, dir, "p_rt.json", transmute([]u8)dp.stdout); defer delete(p_rt)
	rapplied2 := invoke({"edit", "--patch", p_rt, da}); defer run_out_destroy(&rapplied2)
	testing.expect_value(t, rapplied2.code, 0)
	rverify2 := invoke_str({"diff", db, "-"}, rapplied2.stdout); defer run_out_destroy(&rverify2)
	testing.expect_value(t, rverify2.code, 0)

	// End-to-end CLI `diff --emit-patch` emits `"op": "move"` + `"from"` (without `"value"`), honors `--ignore-path` on `from`,
	// and `edit --patch` relocates commented YAML/JSONC blocks intact.
	{
		ya := write_tmp_file(t, dir, "mv_a.yaml", transmute([]u8)string("# hdr\nold_svc:\n  # svc comment\n  port: 8080\n  tls: true # inline\nkeep: 1\n")); defer delete(ya)
		yb := write_tmp_file(t, dir, "mv_b.yaml", transmute([]u8)string("keep: 1\nnew_svc:\n  port: 8080\n  tls: true\n")); defer delete(yb)

		dpm := invoke({"diff", "--emit-patch", "-c", ya, yb}); defer run_out_destroy(&dpm)
		testing.expect_value(t, dpm.code, 1)
		testing.expect(t, strings.contains(dpm.stdout, `"op":"move"`), dpm.stdout)
		testing.expect(t, strings.contains(dpm.stdout, `"from":"/old_svc"`), dpm.stdout)
		testing.expect(t, strings.contains(dpm.stdout, `"path":"/new_svc"`), dpm.stdout)
		testing.expect(t, !strings.contains(dpm.stdout, `"value"`), dpm.stdout)

		// `--ignore-path` matches `po.from` consistently on `.Move`.
		dp_ign := invoke({"diff", "--emit-patch", "--ignore-path", "/old_svc", ya, yb}); defer run_out_destroy(&dp_ign)
		testing.expect_value(t, dp_ign.code, 0)
		testing.expect_value(t, strings.trim_space(dp_ign.stdout), "[]")

		pm_f := write_tmp_file(t, dir, "mv_patch.json", transmute([]u8)dpm.stdout); defer delete(pm_f)
		epm := invoke({"edit", "--patch", pm_f, ya}); defer run_out_destroy(&epm)
		testing.expect_value(t, epm.code, 0)
		testing.expect(t, strings.contains(epm.stdout, "# hdr"), epm.stdout)
		testing.expect(t, strings.contains(epm.stdout, "# svc comment"), epm.stdout)
		testing.expect(t, strings.contains(epm.stdout, "# inline"), epm.stdout)
		testing.expect(t, strings.contains(epm.stdout, "new_svc:"), epm.stdout)
		rchk := invoke_str({"diff", yb, "-"}, epm.stdout); defer run_out_destroy(&rchk)
		testing.expect_value(t, rchk.code, 0)
	}

	// Help text mentions `--patch` and `--merge-patch`.
	rh1 := invoke({"edit", "--help"}); defer run_out_destroy(&rh1)
	testing.expect(t, strings.contains(rh1.stdout, "--patch") && strings.contains(rh1.stdout, "--merge-patch"), rh1.stdout)
	rh2 := invoke({"diff", "--help"}); defer run_out_destroy(&rh2)
	testing.expect(t, strings.contains(rh2.stdout, "--emit-patch") && strings.contains(rh2.stdout, "--emit-merge-patch"), rh2.stdout)
}

@(test)
edit_diff_patch_multidoc_roundtrips :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	roundtrip := proc(t: ^testing.T, dir: string, a_name, a_src, b_name, b_src, want_stdout: string) {
		pa := write_tmp_file(t, dir, a_name, transmute([]u8)a_src); defer delete(pa)
		pb := write_tmp_file(t, dir, b_name, transmute([]u8)b_src); defer delete(pb)
		dp := invoke({"diff", "--emit-patch", pa, pb}); defer run_out_destroy(&dp)
		testing.expect_value(t, dp.code, 1)
		// Per-document paths, never synthetic-array `/<index>/...` paths.
		testing.expect(t, !strings.contains(dp.stdout, "\"/0/") && !strings.contains(dp.stdout, "\"/1/"), dp.stdout)
		pf := write_tmp_file(t, dir, "rt_patch.json", transmute([]u8)dp.stdout); defer delete(pf)
		ra := invoke({"edit", "--patch", pf, pa}); defer run_out_destroy(&ra)
		testing.expect_value(t, ra.code, 0)
		testing.expect_value(t, ra.stdout, want_stdout)
	}

	// 1. Two-document NDJSON.
	roundtrip(t, dir, "a.ndjson", "{\"a\":1}\n{\"a\":2}\n", "b.ndjson", "{\"a\":10}\n{\"a\":20}\n", "{\"a\":10}\n{\"a\":20}\n")

	// 2. Multi-document YAML.
	roundtrip(t, dir, "a.yaml", "a: 1\n---\na: 2\n", "b.yaml", "a: 10\n---\na: 20\n", "a: 10\n---\na: 20\n")

	// 3. Concatenated JSON documents.
	roundtrip(t, dir, "a.json", "{\"a\":1}{\"a\":2}", "b.json", "{\"a\":10}{\"a\":20}", "{\"a\":10}{\"a\":20}")

	// 4. Single-document NDJSON keeps a plain single patch (no `/0` prefix).
	roundtrip(t, dir, "one.ndjson", "{\"a\":1}\n", "one_b.ndjson", "{\"a\":10}\n", "{\"a\":10}\n")

	// 5. Document-count mismatch is refused instead of emitting an
	// unapplicable patch.
	pa := write_tmp_file(t, dir, "mismatch_a.ndjson", transmute([]u8)string("{\"a\":1}\n{\"a\":2}\n")); defer delete(pa)
	pb := write_tmp_file(t, dir, "mismatch_b.ndjson", transmute([]u8)string("{\"a\":10}\n")); defer delete(pb)
	rmm := invoke({"diff", "--emit-patch", pa, pb}); defer run_out_destroy(&rmm)
	testing.expect_value(t, rmm.code, 2)
	testing.expect(t, strings.contains(rmm.stderr, "same number of documents"), rmm.stderr)

	// 6. A patch file with the wrong number of per-document patches is
	// refused by `edit --patch`, while a single patch still applies to
	// every document (legacy behavior).
	pmulti := write_tmp_file(t, dir, "multi_patch.json", transmute([]u8)string("[{\"op\":\"replace\",\"path\":\"/a\",\"value\":10}]\n[{\"op\":\"replace\",\"path\":\"/a\",\"value\":20}]\n[{\"op\":\"replace\",\"path\":\"/a\",\"value\":30}]\n")); defer delete(pmulti)
	r_bad := invoke({"edit", "--patch", pmulti, pa}); defer run_out_destroy(&r_bad)
	testing.expect_value(t, r_bad.code, 5)
	testing.expect(t, strings.contains(r_bad.stderr, "patch has 3 documents"), r_bad.stderr)

	psingle := write_tmp_file(t, dir, "single_patch.json", transmute([]u8)string(`[{"op":"replace","path":"/a","value":9}]`)); defer delete(psingle)
	rone := invoke({"edit", "--patch", psingle, pa}); defer run_out_destroy(&rone)
	testing.expect_value(t, rone.code, 0)
	testing.expect_value(t, rone.stdout, "{\"a\":9}\n{\"a\":9}\n")
}

@(test)
edit_encoding_preservation_and_multirecord :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// UTF-16LE BOM preserved on `edit -i`; identity edit leaves file untouched; Latin-1 preserved.
	u16_orig := []u8{0xFF, 0xFE, '{', 0, '"', 0, 'a', 0, '"', 0, ':', 0, '1', 0, '}', 0, '\n', 0}
	u16_f := write_tmp_file(t, dir, "u16.json", u16_orig); defer delete(u16_f)
	{
		r := invoke({"edit", "-i", ".", u16_f}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		got, gerr := os.read_entire_file(u16_f, context.allocator); defer delete(got)
		testing.expect_value(t, gerr, nil)
		testing.expect_value(t, string(got), string(u16_orig))
	}
	{
		r := invoke({"edit", "-i", ".a = 2", u16_f}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		got, gerr := os.read_entire_file(u16_f, context.allocator); defer delete(got)
		testing.expect_value(t, gerr, nil)
		want := []u8{0xFF, 0xFE, '{', 0, '"', 0, 'a', 0, '"', 0, ':', 0, '2', 0, '}', 0, '\n', 0}
		testing.expect_value(t, string(got), string(want))
	}

	l1_orig := []u8{'{', '"', 'a', '"', ':', '1', ',', '"', 's', '"', ':', '"', 'c', 'a', 'f', 0xE9, '"', '}', '\n'}
	l1_f := write_tmp_file(t, dir, "l1.json", l1_orig); defer delete(l1_f)
	{
		r := invoke({"edit", "-i", "--encoding", "latin1", ".a = 9", l1_f}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		got, gerr := os.read_entire_file(l1_f, context.allocator); defer delete(got)
		testing.expect_value(t, gerr, nil)
		want := []u8{'{', '"', 'a', '"', ':', '9', ',', '"', 's', '"', ':', '"', 'c', 'a', 'f', 0xE9, '"', '}', '\n'}
		testing.expect_value(t, string(got), string(want))
	}

	// Concatenated JSON, JSONC with comments/separators, NDJSON `--patch`, and multi-item CBOR/MessagePack succeed in `edit`.
	{
		r := invoke_str({"edit", ".a += 1"}, `{"a":1}{"a":2}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, `{"a":2}{"a":3}`)
	}
	{
		jc := "// lead\n{\"a\":1}\n// mid\n{\"a\":2}\n// tail\n"
		r_chk := invoke_str({"edit", "--from", "jsonc", "--check", "."}, jc); defer run_out_destroy(&r_chk)
		testing.expect_value(t, r_chk.code, 0)
		r_ed := invoke_str({"edit", "--from", "jsonc", ".a += 1"}, jc); defer run_out_destroy(&r_ed)
		testing.expect_value(t, r_ed.code, 0)
		testing.expect_value(t, r_ed.stdout, "// lead\n{\"a\":2}\n// mid\n{\"a\":3}\n// tail\n")
	}
	{
		pf := write_tmp_file(t, dir, "patch.json", transmute([]u8)string(`[{"op":"replace","path":"/a","value":9}]`)); defer delete(pf)
		r := invoke_str({"edit", "--from", "ndjson", "--patch", pf}, "{\"a\":1}\n{\"a\":2}\n"); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"a\":9}\n{\"a\":9}\n")
	}
	{
		r_mk := invoke_str({"fmt", "--from", "ndjson", "--to", "cbor"}, "{\"a\":1}\n{\"a\":2}\n"); defer run_out_destroy(&r_mk)
		testing.expect_value(t, r_mk.code, 0)
		r_ed := invoke({"edit", "--from", "cbor", ".a += 10"}, transmute([]u8)r_mk.stdout); defer run_out_destroy(&r_ed)
		testing.expect_value(t, r_ed.code, 0)
		r_rd := invoke({"--from", "cbor", "-c", "."}, transmute([]u8)r_ed.stdout); defer run_out_destroy(&r_rd)
		testing.expect_value(t, r_rd.code, 0)
		testing.expect_value(t, r_rd.stdout, "{\"a\":11}\n{\"a\":12}\n")
	}
	{
		r_mk := invoke_str({"fmt", "--from", "ndjson", "--to", "msgpack"}, "{\"a\":1}\n{\"a\":2}\n"); defer run_out_destroy(&r_mk)
		testing.expect_value(t, r_mk.code, 0)
		r_ed := invoke({"edit", "--from", "msgpack", ".a += 20"}, transmute([]u8)r_mk.stdout); defer run_out_destroy(&r_ed)
		testing.expect_value(t, r_ed.code, 0)
		r_rd := invoke({"--from", "msgpack", "-c", "."}, transmute([]u8)r_ed.stdout); defer run_out_destroy(&r_rd)
		testing.expect_value(t, r_rd.code, 0)
		testing.expect_value(t, r_rd.stdout, "{\"a\":21}\n{\"a\":22}\n")
	}
}

@(test)
edit_and_query_preserve_spelling_style :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. YAML: `edit` and query `--to yaml` both keep quote, block-scalar, radix, and flow styles; `.@style` reflects inheritance.
	yfile := write_tmp_file(t, dir, "styles.yaml", transmute([]u8)string(
		"sq: 'hello'\n" +
		"dq: \"world\"\n" +
		"lit: |-\n  one\n  two\n" +
		"lit1: |-\n  solo\n" +
		"fld1: >-\n  fold\n" +
		"hex: 0x10\n" +
		"oct: 0o10\n" +
		"arr: [1, 2]\n",
	))
	defer delete(yfile)

	yexpr := `.sq |= . + "!" | .dq |= . + "!" | .lit |= . + "!" | .lit1 |= . + "!" | .fld1 |= . + "!" | .hex |= . + 1 | .oct |= . + 1 | .arr[0] |= . + 1`
	ywant := "sq: 'hello!'\ndq: \"world!\"\nlit: |-\n  one\n  two!\nlit1: |-\n  solo!\nfld1: >-\n  fold!\nhex: 0x11\noct: 0o11\narr: [2, 2]\n"
	for args in ([?][]string{{"edit", yexpr, yfile}, {"--to", "yaml", yexpr, yfile}}) {
		r := invoke(args); defer run_out_destroy(&r)
		testing.expect(t, r.code == 0 && r.stdout == ywant, r.stdout)
	}
	// `.@style` on an updated value reads the inherited style; `.@style = null` clears it in both `edit` and `--to yaml`.
	ry_st := invoke({"-c", `(.sq |= . + "!") | [.sq.@style, .hex.@style]`, yfile}); defer run_out_destroy(&ry_st)
	testing.expect(t, ry_st.code == 0 && ry_st.stdout == "[\"single\",\"hex\"]\n", ry_st.stdout)
	for args in ([?][]string{
		{"edit", `.sq |= . + "!" | .sq.@style = null | .hex |= . + 1 | .hex.@style = null`, yfile},
		{"--to", "yaml", `.sq |= . + "!" | .sq.@style = null | .hex |= . + 1 | .hex.@style = null`, yfile},
	}) {
		r := invoke(args); defer run_out_destroy(&r)
		testing.expect(t, r.code == 0 && strings.contains(r.stdout, "sq: hello!\n") && strings.contains(r.stdout, "hex: 17\n"), r.stdout)
	}
	// Incompatible updates fall back cleanly without errors.
	for args in ([?][]string{
		{"edit", `.sq |= 42 | .hex |= -5 | .lit1 |= "a\u0001b"`, yfile},
		{"--to", "yaml", `.sq |= 42 | .hex |= -5 | .lit1 |= "a\u0001b"`, yfile},
	}) {
		r := invoke(args); defer run_out_destroy(&r)
		testing.expect(t, r.code == 0 && strings.contains(r.stdout, "sq: 42\n") && strings.contains(r.stdout, "hex: -5\n") && strings.contains(r.stdout, "lit1: \"a\\x01b\"\n"), r.stdout)
	}
	// 2. TOML: `edit` and query `--to toml` both keep literal, multiline, and hex/octal/binary styles.
	tfile := write_tmp_file(t, dir, "styles.toml", transmute([]u8)string("lit = 'hello'\nmlit = '''\nline1\n'''\nmbas = \"\"\"\nalpha\n\"\"\"\nhex = 0xff\noct = 0o77\nbin = 0b101\n")); defer delete(tfile)
	texpr := `.lit |= . + "!" | .mlit |= . + "line2" | .mbas |= . + "beta" | .hex |= . + 1 | .oct |= . + 1 | .bin |= . + 1`
	twant := "lit = 'hello!'\nmlit = '''\nline1\nline2'''\nmbas = \"\"\"\nalpha\nbeta\"\"\"\nhex = 0x100\noct = 0o100\nbin = 0b110\n"
	for args in ([?][]string{{"edit", texpr, tfile}, {"--to", "toml", texpr, tfile}}) {
		r := invoke(args); defer run_out_destroy(&r)
		testing.expect(t, r.code == 0 && r.stdout == twant, r.stdout)
	}
	rt_fb := invoke({"edit", `.lit |= "it's" | .hex |= -5`, tfile}); defer run_out_destroy(&rt_fb)
	testing.expect(t, rt_fb.code == 0 && strings.contains(rt_fb.stdout, "lit = \"it's\"\n") && strings.contains(rt_fb.stdout, "hex = -5\n"), rt_fb.stdout)
	// 3. JSON5: `edit` keeps single quotes and hex ints (including hex + inline comment override).
	j5file := write_tmp_file(t, dir, "styles.json5", transmute([]u8)string("{a: 'hello', h: 0x10}\n")); defer delete(j5file)
	rj5 := invoke({"edit", `.a |= . + "!" | .h |= . + 1`, j5file}); defer run_out_destroy(&rj5)
	testing.expect(t, rj5.code == 0 && rj5.stdout == "{a: 'hello!', h: 0x11}\n", rj5.stdout)
	j5ml := write_tmp_file(t, dir, "styles_ml.json5", transmute([]u8)string("{\n  h: 0x10\n}\n")); defer delete(j5ml)
	rj5c := invoke({"edit", `.h |= . + 1 | .h.@comment_inline = "note"`, j5ml}); defer run_out_destroy(&rj5c)
	testing.expect(t, rj5c.code == 0 && rj5c.stdout == "{\n  h: 0x11 // note\n}\n", rj5c.stdout)
	// 4. Whole `.Flow` YAML array replacement keeps flow style; 5. wide ints/decimals preserved.
	ry_flow := invoke({"--to", "yaml", `.arr = [3, 4]`, yfile}); defer run_out_destroy(&ry_flow)
	testing.expect(t, ry_flow.code == 0 && strings.contains(ry_flow.stdout, "arr: [3, 4]\n"), ry_flow.stdout)
	rwide := invoke_str({"edit", `.copy = .obj`, "-"}, `{"obj":{"wide":123456789012345678901234567890,"dec":0.123456789012345678901234567890,"x":1}}`); defer run_out_destroy(&rwide)
	testing.expect(t, rwide.code == 0 && strings.count(rwide.stdout, `"wide":123456789012345678901234567890`) == 2 && strings.count(rwide.stdout, `"dec":0.123456789012345678901234567890`) == 2, rwide.stdout)
	// 6. In-place `.@style` set and reset (`= null`) on unchanged YAML, TOML, and JSON5 scalars.
	for tc in ([?]struct{args: []string, src, want: string}{
		{{"--from", "yaml", "edit", `.n.@style = "hex" | .sq.@style = null | .h.@style = null`}, "n: 255\nsq: 'hi'\nh: 0x10\n", "n: 0xff\nsq: hi\nh: 16\n"},
		{{"--from", "toml", "edit", `.lit.@style = null | .hex.@style = null`}, "lit = 'hi'\nhex = 0x10\n", "lit = \"hi\"\nhex = 16\n"},
		{{"--from", "json5", "edit", `.a.@style = null | .h.@style = null`}, "{a: 'hi', h: 0x10}\n", "{a: \"hi\", h: 16}\n"},
	}) {
		r := invoke_str(tc.args, tc.src); defer run_out_destroy(&r)
		testing.expect(t, r.code == 0 && r.stdout == tc.want, r.stdout)
	}
}

@(test)
edit_yaml_edit_anchors_mode :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	src :=
		"defaults: &def\n" +
		"  image: app:v1 # base\n" +
		"  replicas: 2\n" +
		"web: *def\n" +
		"worker: *def\n"

	// 1. Default refusal suggests both `--reflow` (unshare) and `--edit-anchors` (update aliases).
	rdef := invoke_str({"--from", "yaml", "edit", `.defaults.image = "app:v2"`}, src)
	defer run_out_destroy(&rdef)
	testing.expect(t, rdef.code != 0)
	testing.expect(t, strings.contains(rdef.stderr, "--reflow") && strings.contains(rdef.stderr, "--edit-anchors"), rdef.stderr)

	// 2. `--edit-anchors` edits `&def` in place and leaves `*def` untouched so all aliases follow.
	rea := invoke_str({"--from", "yaml", "edit", "--edit-anchors", `.defaults.image = "app:v2"`}, src)
	defer run_out_destroy(&rea)
	testing.expect_value(t, rea.code, 0)
	testing.expect_value(t, rea.stdout,
		"defaults: &def\n" +
		"  image: app:v2 # base\n" +
		"  replicas: 2\n" +
		"web: *def\n" +
		"worker: *def\n")

	// Re-querying verifies both aliases now see `app:v2`.
	rq := invoke_str({"--from", "yaml", "-c", `[.web.image, .worker.image]`}, rea.stdout)
	defer run_out_destroy(&rq)
	testing.expect_value(t, rq.code, 0)
	testing.expect_value(t, rq.stdout, "[\"app:v2\",\"app:v2\"]\n")

	// 3. Merge-key (`<<: *def`) consumers follow `--edit-anchors` while keeping `<<: *def` byte-exact.
	msrc := "defaults: &def\n  replicas: 2\nweb:\n  <<: *def\n  name: web\n"
	rm := invoke_str({"--from", "yaml-merge", "edit", "--edit-anchors", `.defaults.replicas = 5`}, msrc)
	defer run_out_destroy(&rm)
	testing.expect_value(t, rm.code, 0)
	testing.expect_value(t, rm.stdout, "defaults: &def\n  replicas: 5\nweb:\n  <<: *def\n  name: web\n")

	// 4. `--patch` and `--merge-patch` honor `--edit-anchors`.
	pf := write_tmp_file(t, dir, "p.json", transmute([]u8)string(`[{"op":"replace","path":"/defaults/replicas","value":4}]`))
	defer delete(pf)
	rp := invoke_str({"--from", "yaml", "edit", "--edit-anchors", "--patch", pf}, src)
	defer run_out_destroy(&rp)
	testing.expect_value(t, rp.code, 0)
	testing.expect(t, strings.contains(rp.stdout, "replicas: 4\nweb: *def\n"), rp.stdout)

	mf := write_tmp_file(t, dir, "m.json", transmute([]u8)string(`{"defaults":{"replicas":6}}`))
	defer delete(mf)
	rmp := invoke_str({"--from", "yaml", "edit", "--edit-anchors", "--merge-patch", mf}, src)
	defer run_out_destroy(&rmp)
	testing.expect_value(t, rmp.code, 0)
	testing.expect(t, strings.contains(rmp.stdout, "replicas: 6\nweb: *def\n"), rmp.stdout)

	// Cross-format `--patch --to json --edit-anchors` propagates anchor edit to aliases in JSON output.
	rpj := invoke_str({"--from", "yaml", "--to", "json", "-c", "edit", "--edit-anchors", "--patch", pf}, src)
	defer run_out_destroy(&rpj)
	testing.expect_value(t, rpj.code, 0)
	testing.expect_value(t, rpj.stdout, `{"defaults":{"image":"app:v1","replicas":4},"web":{"image":"app:v1","replicas":4},"worker":{"image":"app:v1","replicas":4}}` + "\n")

	// 5. Editing through an alias or deleting a live anchor still refuses under `--edit-anchors` alone.
	ralias := invoke_str({"--from", "yaml", "edit", "--edit-anchors", `.web.replicas = 9`}, src)
	defer run_out_destroy(&ralias)
	testing.expect(t, ralias.code != 0)
	testing.expect(t, strings.contains(ralias.stderr, "--reflow"), ralias.stderr)

	rdel := invoke_str({"--from", "yaml", "edit", "--edit-anchors", `del(.defaults)`}, src)
	defer run_out_destroy(&rdel)
	testing.expect(t, rdel.code != 0)
	testing.expect(t, strings.contains(rdel.stderr, "--reflow"), rdel.stderr)

	// 6. CLI flag validation, help, and completions.
	rbad := invoke({"fmt", "--edit-anchors"})
	defer run_out_destroy(&rbad)
	testing.expect_value(t, rbad.code, 2)
	testing.expect(t, strings.contains(rbad.stderr, "--edit-anchors only applies to edit"), rbad.stderr)
}

@(test)
edit_slurp_lossless_formatting_and_comments :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Formatted JSON: `edit -s '.'` is byte-for-byte identical, and in-place edits keep layout.
	fmt_json :: "  {\n    \"a\": 1,\n    \"b\": [2, 3]\n  }\n"
	jf := write_tmp_file(t, dir, "fmt.json", transmute([]u8)string(fmt_json)); defer delete(jf)
	rj := invoke({"-s", "edit", ".", jf}); defer run_out_destroy(&rj)
	testing.expectf(t, rj.code == 0, "slurp json identity failed: %s", rj.stderr)
	testing.expect_value(t, rj.stdout, fmt_json)

	rj_ed := invoke({"-s", "edit", ".[0].a = 9", jf}); defer run_out_destroy(&rj_ed)
	testing.expectf(t, rj_ed.code == 0, "slurp json edit failed: %s", rj_ed.stderr)
	testing.expect_value(t, rj_ed.stdout, "  {\n    \"a\": 9,\n    \"b\": [2, 3]\n  }\n")

	// 2. JSONC with comments: `edit -s '.'` is byte-for-byte identical, and edits keep comments.
	fmt_jsonc :: "// top comment\n{\n  // inner comment\n  \"a\": 1, // inline\n  \"b\": 2,\n}\n// trailing\n"
	jcf := write_tmp_file(t, dir, "cfg.jsonc", transmute([]u8)string(fmt_jsonc)); defer delete(jcf)
	rjc := invoke({"-s", "edit", ".", jcf}); defer run_out_destroy(&rjc)
	testing.expectf(t, rjc.code == 0, "slurp jsonc identity failed: %s", rjc.stderr)
	testing.expect_value(t, rjc.stdout, fmt_jsonc)

	rjc_ed := invoke({"-s", "edit", ".[0].a = 99", jcf}); defer run_out_destroy(&rjc_ed)
	testing.expectf(t, rjc_ed.code == 0, "slurp jsonc edit failed: %s", rjc_ed.stderr)
	testing.expect(t, strings.contains(rjc_ed.stdout, "// top comment") && strings.contains(rjc_ed.stdout, "// inner comment") && strings.contains(rjc_ed.stdout, `"a": 99`), rjc_ed.stdout)

	// 3. Multi-doc YAML with comments & blank lines: `edit -s '.'` is byte-for-byte identical, and targeted edits keep untouched docs verbatim.
	fmt_yaml :: "# file header\n\n---\n# doc 1\na: 1 # inline 1\n\n---\n# doc 2\nb: 2\n\n# footer\n"
	yf := write_tmp_file(t, dir, "multi_comments.yaml", transmute([]u8)string(fmt_yaml)); defer delete(yf)
	ry := invoke({"-s", "edit", ".", yf}); defer run_out_destroy(&ry)
	testing.expectf(t, ry.code == 0, "slurp yaml identity failed: %s", ry.stderr)
	testing.expect_value(t, ry.stdout, fmt_yaml)

	ry_ed := invoke({"-s", "edit", ".[1].b = 20", yf}); defer run_out_destroy(&ry_ed)
	testing.expectf(t, ry_ed.code == 0, "slurp yaml edit failed: %s", ry_ed.stderr)
	testing.expect(t, strings.contains(ry_ed.stdout, "# file header") && strings.contains(ry_ed.stdout, "a: 1 # inline 1") && strings.contains(ry_ed.stdout, "b: 20") && strings.contains(ry_ed.stdout, "# footer"), ry_ed.stdout)
}

@(test)
edit_multidoc_safety_edit_docs_and_diff :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	src :=
		"---\n" +
		"# doc 0\n" +
		"a: 1\n" +
		"---\n" +
		"# doc 1\n" +
		"b: 2\n" +
		"---\n" +
		"# doc 2\n" +
		"c: 3\n"
	mf := write_tmp_file(t, dir, "m.yaml", transmute([]u8)src); defer delete(mf)

	// 1. 3-doc YAML `edit '.a = 9'` updates each doc cleanly without cross-applying or duplicating docs.
	{
		r := invoke({"edit", ".a = 9", mf}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout,
			"---\n# doc 0\na: 9\n" +
			"---\n# doc 1\nb: 2\na: 9\n" +
			"---\n# doc 2\nc: 3\na: 9\n")
	}

	// 2. 3-doc YAML `edit 'select(.a)'` rejects with non-zero exit naming the doc index,
	//    and leaves `-i` file completely untouched!
	{
		r := invoke({"edit", "-i", "select(.a)", mf}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, strings.contains(r.stderr, "document 1"), r.stderr)
		after, aerr := os.read_entire_file(mf, context.allocator); defer delete(after)
		testing.expect_value(t, aerr, nil)
		testing.expect_value(t, string(after), src)
	}

	// 3. Expanding a doc (`., .`) also refuses with non-zero exit naming doc 0.
	{
		r := invoke({"edit", "., .", mf}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, strings.contains(r.stderr, "document 0"), r.stderr)
	}

	// 4. Concatenated JSON enforces the same 1-to-1 safety.
	{
		j3 := "{\"a\":1}\n{\"b\":2}\n{\"c\":3}\n"
		rj_ref := invoke_str({"edit", "select(.a)"}, j3); defer run_out_destroy(&rj_ref)
		testing.expect_value(t, rj_ref.code, 5)
		testing.expect(t, strings.contains(rj_ref.stderr, "document 1"), rj_ref.stderr)
	}
}

@(test)
edit_toml_native_datetime_and_date_builtin :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	src :=
		"# timestamps\n" +
		"d = 1979-05-27T07:32:00Z\n" +
		"ld = 1979-05-27\n" +
		"ldt = 1979-05-27T07:32:00\n" +
		"lt = 07:32:00\n" +
		"name = \"app\"\n"
	tf := write_tmp_file(t, dir, "t.toml", transmute([]u8)src); defer delete(tf)

	// 1. Updating existing TOML datetime fields with valid RFC 3339 / TOML strings keeps native unquoted literals.
	{
		r := invoke({"edit", `.d = "2020-01-01T00:00:00Z" | .ld = "2020-01-02" | .ldt = "2020-01-02T08:09:10" | .lt = "09:10:11"`, tf})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout,
			"# timestamps\n" +
			"d = 2020-01-01T00:00:00Z\n" +
			"ld = 2020-01-02\n" +
			"ldt = 2020-01-02T08:09:10\n" +
			"lt = 09:10:11\n" +
			"name = \"app\"\n")
	}

	// 2. Replacing a TOML datetime with a non-date string quotes it cleanly; `.@tag = null` also quotes.
	{
		r := invoke({"edit", `.d = "not-a-date" | .ld = "2020-01-02" | .ld.@tag = null`, tf})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "d = \"not-a-date\"\n"), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "ld = \"2020-01-02\"\n"), r.stdout)
	}

	// 3. `date("...")` jq builtin constructs native unquoted TOML datetimes on new or previously non-date keys.
	{
		r := invoke({"edit", `.created = date("2020-01-01T00:00:00Z") | .day = date("2020-01-02") | .name = date("08:15:00")`, tf})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "created = 2020-01-01T00:00:00Z\n"), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "day = 2020-01-02\n"), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "name = 08:15:00\n"), r.stdout)

		// Also works in query `--to toml`.
		rq := invoke({"--to", "toml", `.created = date("2020-01-01T00:00:00Z")`, tf})
		defer run_out_destroy(&rq)
		testing.expect_value(t, rq.code, 0)
		testing.expect(t, strings.contains(rq.stdout, "created = 2020-01-01T00:00:00Z\n"), rq.stdout)
	}

	// 4. Invalid dates passed to `date(...)` fail cleanly and leave `-i` untouched.
	{
		rbad := invoke({"edit", "-i", `.created = date("2020-02-30")`, tf})
		defer run_out_destroy(&rbad)
		testing.expect_value(t, rbad.code, 5)
		testing.expect(t, strings.contains(rbad.stderr, "not a valid"), rbad.stderr)
		after, _ := os.read_entire_file(tf, context.allocator); defer delete(after)
		testing.expect_value(t, string(after), src)
	}
}

@(test)
edit_yaml_reflow_unshare_visibility :: proc(t: ^testing.T) {
	testkit.deadline(t)

	src :=
		"defaults: &def\n" +
		"  x: 1\n" +
		"  y: 2\n" +
		"service:\n" +
		"  cfg: *def\n"

	// 1. Editing through an alias under `--reflow` emits an unshare diagnostic note on stderr,
	//    and `--reflow --diff` surfaces it in both diff stdout and stderr.
	{
		r := invoke_str({"--from", "yaml", "edit", "--reflow", ".service.cfg.x = 9"}, src)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stderr, "unshared") && strings.contains(r.stderr, "*def") && strings.contains(r.stderr, ".service.cfg"), r.stderr)

		rd := invoke_str({"--from", "yaml", "edit", "--reflow", "--diff", ".service.cfg.x = 9"}, src)
		defer run_out_destroy(&rd)
		testing.expect_value(t, rd.code, 0)
		testing.expect(t, strings.contains(rd.stdout, "# unshared") && strings.contains(rd.stdout, "*def") && strings.contains(rd.stdout, ".service.cfg") && strings.contains(rd.stdout, "--- ") && strings.contains(rd.stdout, "+    x: 9"), rd.stdout)
		testing.expect(t, strings.contains(rd.stderr, "unshared") && strings.contains(rd.stderr, "*def"), rd.stderr)
	}

	// 2. Unsharing an anchor definition (`del(.defaults)` or `.defaults.x = 9`) reports the anchor and target path.
	{
		rd := invoke_str({"--from", "yaml", "edit", "--reflow", "--diff", "del(.defaults)"}, src)
		defer run_out_destroy(&rd)
		testing.expect_value(t, rd.code, 0)
		testing.expect(t, strings.contains(rd.stdout, "# unshared anchor &def at .defaults") && strings.contains(rd.stdout, ".service.cfg") && strings.contains(rd.stdout, "--- "), rd.stdout)
		testing.expect(t, strings.contains(rd.stderr, "unshared anchor &def at .defaults"), rd.stderr)
	}

	// 3. `--edit-anchors` (editing `&def` in place without unsharing) emits no unshare note.
	{
		rea := invoke_str({"--from", "yaml", "edit", "--edit-anchors", ".defaults.x = 9"}, src)
		defer run_out_destroy(&rea)
		testing.expect_value(t, rea.code, 0)
		testing.expect_value(t, rea.stderr, "")
	}
}

@(test)
edit_docindex_fileindex_filename_and_markdown_frontmatter :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. `$DOCINDEX`, `$FILEINDEX`, `$FILENAME` in `edit` filters (multi-doc YAML, NDJSON, multi-file, shadowing).
	{
		ydoc := "---\na: 1\n---\na: 10\n---\na: 20\n"
		r := invoke_str({"--from", "yaml", "edit", `if $DOCINDEX == 1 then .a = 2 else . end`}, ydoc)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "---\na: 1\n---\na: 2\n---\na: 20\n")

		// Stdin `$FILENAME` and `$FILEINDEX` in NDJSON `edit`.
		nd := "{\"x\":1}\n{\"x\":2}\n"
		rnd := invoke_str({"--from", "ndjson", "edit", `.idx = $DOCINDEX | .fidx = $FILEINDEX | .fn = $FILENAME`}, nd)
		defer run_out_destroy(&rnd)
		testing.expect_value(t, rnd.code, 0)
		testing.expect_value(t, rnd.stdout, "{\"x\":1,\"idx\":0,\"fidx\":0,\"fn\":\"<stdin>\"}\n{\"x\":2,\"idx\":1,\"fidx\":0,\"fn\":\"<stdin>\"}\n")

		// Multi-file `edit -i` updates `$FILEINDEX` and `$FILENAME` per file.
		f0 := write_tmp_file(t, dir, "a.json", transmute([]u8)string("{\"v\": 1}\n")); defer delete(f0)
		f1 := write_tmp_file(t, dir, "b.json", transmute([]u8)string("{\"v\": 2}\n")); defer delete(f1)
		rmf := invoke({"edit", "-i", `.fi = $FILEINDEX | .di = $DOCINDEX | .src = $FILENAME`, f0, f1})
		defer run_out_destroy(&rmf)
		testing.expect_value(t, rmf.code, 0)
		b0, _ := os.read_entire_file(f0, context.allocator); defer delete(b0)
		b1, _ := os.read_entire_file(f1, context.allocator); defer delete(b1)
		testing.expect(t, strings.contains(string(b0), `"fi": 0`) && strings.contains(string(b0), `"di": 0`) && strings.contains(string(b0), "a.json"), string(b0))
		testing.expect(t, strings.contains(string(b1), `"fi": 1`) && strings.contains(string(b1), `"di": 0`) && strings.contains(string(b1), "b.json"), string(b1))

		// `--argjson DOCINDEX` shadows `$DOCINDEX`.
		rsh := invoke_str({"--from", "yaml", "--argjson", "DOCINDEX", "99", "edit", `.d = $DOCINDEX`}, "a: 1\n")
		defer run_out_destroy(&rsh)
		testing.expect_value(t, rsh.code, 0)
		testing.expect_value(t, rsh.stdout, "a: 1\nd: 99\n")
	}

	// 2. Markdown YAML frontmatter lossless edit passthrough (body bytes, Unicode, blank lines untouched; stdout, `--diff`, `--check`, `-i`).
	{
		body :: "\n# Hello 🚀\n\nParagraph with  double spaces  and trailing tabs\t\t\n\n```yaml\nnot_frontmatter: true\n---\n```\n\n\n"
		md_src :: "---\n# keep comment\ntitle: \"Old Title\"\ndraft: true\ntags: [a, b]\n---\n" + body
		mdf := write_tmp_file(t, dir, "post.md", transmute([]u8)string(md_src)); defer delete(mdf)

		// Stdout edit preserves frontmatter comments + exact body bytes.
		r := invoke({"edit", `.draft = false | .title = "New Title"`, mdf})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		want :: "---\n# keep comment\ntitle: \"New Title\"\ndraft: false\ntags: [a, b]\n---\n" + body
		testing.expect_value(t, r.stdout, want)

		// `--check` returns 1 when changed, 0 on identity.
		rchk := invoke({"edit", "--check", `.draft = false`, mdf})
		defer run_out_destroy(&rchk)
		testing.expect_value(t, rchk.code, 1)
		rchk0 := invoke({"edit", "--check", `.`, mdf})
		defer run_out_destroy(&rchk0)
		testing.expect_value(t, rchk0.code, 0)

		// `--diff` emits a unified diff against the full file (frontmatter delimiters + context).
		rdiff := invoke({"edit", "--diff", `.draft = false`, mdf})
		defer run_out_destroy(&rdiff)
		testing.expect_value(t, rdiff.code, 0)
		testing.expect(t, strings.contains(rdiff.stdout, "--- ") && strings.contains(rdiff.stdout, "-draft: true") && strings.contains(rdiff.stdout, "+draft: false") && strings.contains(rdiff.stdout, " # keep comment") && strings.contains(rdiff.stdout, " ---\n"), rdiff.stdout)

		// `-i` updates in place while preserving exact body bytes.
		ri := invoke({"edit", "-i", `.draft = false | .title = "New Title"`, mdf})
		defer run_out_destroy(&ri)
		testing.expect_value(t, ri.code, 0)
		after, _ := os.read_entire_file(mdf, context.allocator); defer delete(after)
		testing.expect_value(t, string(after), want)
	}

	// 3. Markdown TOML frontmatter (`+++`, CRLF, `.markdown` extension) lossless edit passthrough.
	{
		body :: "\r\n# Café ☕\r\n\r\nBody line 1\r\n\r\n"
		md_toml :: "+++\r\n# toml comment\r\ntitle = 'Hello'\r\nweight = 10\r\n+++\r\n" + body
		mdf := write_tmp_file(t, dir, "doc.markdown", transmute([]u8)string(md_toml)); defer delete(mdf)

		r := invoke({"edit", `.weight = 20`, mdf})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		want :: "+++\r\n# toml comment\r\ntitle = 'Hello'\r\nweight = 20\r\n+++\r\n" + body
		testing.expect_value(t, r.stdout, want)
	}

	// 4. `.md` without valid frontmatter returns exit 5 without touching `-i`.
	{
		plain := "# Just a heading\n\nNo frontmatter here.\n"
		mdf := write_tmp_file(t, dir, "plain.md", transmute([]u8)plain); defer delete(mdf)

		r := invoke({"edit", "-i", `.title = "X"`, mdf})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, strings.contains(r.stderr, "frontmatter"), r.stderr)
		after, _ := os.read_entire_file(mdf, context.allocator); defer delete(after)
		testing.expect_value(t, string(after), plain)
	}
}

@(test)
edit_comment_fact_parity_across_formats :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Comment_Case :: struct {
		from, src, set_expr, after_set, del_expr: string,
	}
	for tc in ([?]Comment_Case{
		{
			"yaml",
			"# keep top\na: 1 # keep a\nb: 2\n",
			`.b.@head_comment = "about b" | .b.@inline_comment = "inline b"`,
			"# keep top\na: 1 # keep a\n# about b\nb: 2 # inline b\n",
			`.b.@comment = null | .b.@inline_comment = null`,
		},
		{
			"toml",
			"# keep top\na = 1\n[srv]\nport = 8080\n",
			`.srv.port.@head_comment = "listen" | .srv.port.@inline_comment = "tcp"`,
			"# keep top\na = 1\n[srv]\n# listen\nport = 8080 # tcp\n",
			`.srv.port.@head_comment = null | .srv.port.@inline_comment = null`,
		},
		{
			"jsonc",
			"{\n  \"a\": 1,\n  \"b\": 2\n}\n",
			`.a.@head_comment = "note a" | .b.@inline_comment = "note b"`,
			"{\n  // note a\n  \"a\": 1,\n  \"b\": 2 // note b\n}\n",
			`.a.@head_comment = null | .b.@inline_comment = null`,
		},
		{
			"ini",
			"; keep header\n[sec]\na : 1\nb = 2\n",
			`.sec.b.@head_comment = "about b" | .sec.b.@inline_comment = "inl b"`,
			"; keep header\n[sec]\na : 1\n# about b\nb = 2 # inl b\n",
			`.sec.b.@head_comment = null | .sec.b.@inline_comment = null`,
		},
		{
			"hcl",
			"a = 1\nresource \"aws_s3_bucket\" \"b\" {\n  bucket = \"demo\"\n}\n",
			`.a.@head_comment = "top a" | .a.@inline_comment = "inl a"`,
			"# top a\na = 1 # inl a\nresource \"aws_s3_bucket\" \"b\" {\n  bucket = \"demo\"\n}\n",
			`.a.@comment = null | .a.@inline_comment = null`,
		},
		{
			"dotenv",
			"# keep header\nexport FOO='bar'\nBAZ=qux\n",
			`.BAZ.@head_comment = "about baz" | .BAZ.@inline_comment = "inl baz"`,
			"# keep header\nexport FOO='bar'\n# about baz\nBAZ=qux # inl baz\n",
			`.BAZ.@head_comment = null | .BAZ.@inline_comment = null`,
		},
	}) {
		expect_cli(t, {"--from", tc.from, "edit", tc.set_expr}, stdin_text = tc.src, want_stdout = tc.after_set)
		expect_cli(t, {"--from", tc.from, "edit", tc.del_expr}, stdin_text = tc.after_set, want_stdout = tc.src)
	}

	// JSON5 preserves unquoted keys, single quotes, and trailing commas on comment edits.
	r5 := invoke_str({"--from", "json5", "edit", `.b.@head_comment = "j5 head" | .b.@inline_comment = "j5 inl"`}, "{\n  a: 'keep',\n  b: 2,\n}\n")
	defer run_out_destroy(&r5)
	testing.expect_value(t, r5.code, 0)
	testing.expect(t, strings.contains(r5.stdout, "a: 'keep',") && strings.contains(r5.stdout, "// j5 head") && strings.contains(r5.stdout, "// j5 inl"), r5.stdout)
}

@(test)
edit_multidoc_prefix_frontmatter_dots_patch_and_seq_guard :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Multi-doc YAML with leading UTF-8 BOM, header comment, and `%YAML` directive preserves prefix in both `edit` and `edit --patch`.
	{
		src := "\xEF\xBB\xBF# file header\n%YAML 1.2\n---\na: 1\n---\na: 2\n"
		yf := write_tmp_file(t, dir, "multi.yaml", transmute([]u8)src); defer delete(yf)

		r := invoke({"edit", `.a = 10`, yf})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "\xEF\xBB\xBF# file header\n%YAML 1.2\n---\na: 10\n---\na: 10\n")

		pf := write_tmp_file(t, dir, "p.json", transmute([]u8)string(`[{"op":"replace","path":"/a","value":42}]`)); defer delete(pf)
		rp := invoke({"edit", "--patch", pf, yf})
		defer run_out_destroy(&rp)
		testing.expect_value(t, rp.code, 0)
		testing.expect_value(t, rp.stdout, "\xEF\xBB\xBF# file header\n%YAML 1.2\n---\na: 42\n---\na: 42\n")
	}

	// 2. Markdown frontmatter closed with YAML's standard `...` marker preserves `...` and body verbatim.
	{
		body :: "\n# Heading\n\nBody text.\n"
		md_dots :: "---\ntitle: Old\ndraft: true\n...\n" + body
		mdf := write_tmp_file(t, dir, "dots.md", transmute([]u8)string(md_dots)); defer delete(mdf)

		r := invoke({"edit", `.draft = false`, mdf})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "---\ntitle: Old\ndraft: false\n...\n" + body)
	}

	// 3. Markdown frontmatter works with `edit --patch` and `edit --merge-patch`.
	{
		body :: "\n# Post\n\nKeep exact body.\n"
		md_src :: "---\n# keep comment\ntitle: Old\ndraft: true\n---\n" + body
		mdf := write_tmp_file(t, dir, "post.md", transmute([]u8)string(md_src)); defer delete(mdf)
		pf := write_tmp_file(t, dir, "fm_patch.json", transmute([]u8)string(`[{"op":"replace","path":"/draft","value":false}]`)); defer delete(pf)
		mf := write_tmp_file(t, dir, "fm_merge.json", transmute([]u8)string(`{"title":"Updated"}`)); defer delete(mf)

		rp := invoke({"edit", "--patch", pf, mdf})
		defer run_out_destroy(&rp)
		testing.expect_value(t, rp.code, 0)
		testing.expect_value(t, rp.stdout, "---\n# keep comment\ntitle: Old\ndraft: false\n---\n" + body)

		rm := invoke({"edit", "--merge-patch", mf, mdf})
		defer run_out_destroy(&rm)
		testing.expect_value(t, rm.code, 0)
		testing.expect_value(t, rm.stdout, "---\n# keep comment\ntitle: Updated\ndraft: true\n---\n" + body)
	}

	// 4. `edit --seq` (and `edit --patch --seq`) on NDJSON (missing leading RS 0x1E) exits 2.
	{
		ndjson := "{\"a\":1}\n{\"a\":2}\n"
		r := invoke_str({"edit", "--seq", `.a = 9`}, ndjson)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "0x1E"), r.stderr)

		pf := write_tmp_file(t, dir, "seq_p.json", transmute([]u8)string(`[{"op":"replace","path":"/a","value":9}]`)); defer delete(pf)
		sf := write_tmp_file(t, dir, "bad.jsonseq", transmute([]u8)ndjson); defer delete(sf)
		rp := invoke({"edit", "--patch", pf, sf})
		defer run_out_destroy(&rp)
		testing.expect_value(t, rp.code, 2)
		testing.expect(t, strings.contains(rp.stderr, "0x1E"), rp.stderr)
	}
}

@(test)
edit_and_fmt_in_place_two_phase_rollback_and_digest_guard :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	count_tmp_files :: proc(d: string) -> int {
		entries, err := os.read_all_directory_by_path(d, context.allocator)
		if err != nil { return -1 }
		defer os.file_info_slice_delete(entries, context.allocator)
		n := 0
		for e in entries {
			if strings.has_prefix(e.name, ".stury-") && strings.has_suffix(e.name, ".tmp") {
				n += 1
			}
		}
		return n
	}

	// 1. Multi-file `edit -i` mid-batch failure (parse error in 2nd file) leaves ALL files untouched and cleans `.tmp`.
	{
		sub := make_subdir(t, dir, "edit_roll"); defer delete(sub)
		orig1 := "{\"a\": 1, \"keep\": true}\n"
		orig2 := "{\"a\": 02}\n"
		orig3 := "{\"a\": 3, \"keep\": true}\n"
		f1 := write_tmp_str(t, sub, "f1.json", orig1); defer delete(f1)
		f2 := write_tmp_str(t, sub, "f2.json", orig2); defer delete(f2)
		f3 := write_tmp_str(t, sub, "f3.json", orig3); defer delete(f3)

		re := invoke({"edit", "-i", `.a = 99`, f1, f2, f3}); defer run_out_destroy(&re)
		testing.expect(t, re.code != 0, "expected mid-batch edit -i to fail")
		testing.expect_value(t, count_tmp_files(sub), 0)

		b1, e1 := os.read_entire_file(f1, context.allocator); testing.expect_value(t, e1, nil); defer delete(b1)
		b2, e2 := os.read_entire_file(f2, context.allocator); testing.expect_value(t, e2, nil); defer delete(b2)
		b3, e3 := os.read_entire_file(f3, context.allocator); testing.expect_value(t, e3, nil); defer delete(b3)
		testing.expect_value(t, string(b1), orig1)
		testing.expect_value(t, string(b2), orig2)
		testing.expect_value(t, string(b3), orig3)
	}

	// 2. Multi-file `edit -i --patch` mid-batch failure (`test` op fails on 2nd file) rolls back 1st file cleanly.
	{
		sub := make_subdir(t, dir, "patch_roll"); defer delete(sub)
		orig1 := "{\n  // keep\n  \"a\": 1,\n  \"ok\": true\n}\n"
		orig2 := "{\n  \"a\": 1,\n  \"ok\": false\n}\n"
		pf := write_tmp_str(t, sub, "p.json", `[{"op":"test","path":"/ok","value":true},{"op":"replace","path":"/a","value":42}]`); defer delete(pf)
		f1 := write_tmp_str(t, sub, "p1.jsonc", orig1); defer delete(f1)
		f2 := write_tmp_str(t, sub, "p2.jsonc", orig2); defer delete(f2)

		rp := invoke({"edit", "-i", "--patch", pf, f1, f2}); defer run_out_destroy(&rp)
		testing.expect(t, rp.code != 0, "expected mid-batch edit -i --patch to fail")
		testing.expect_value(t, count_tmp_files(sub), 0)

		b1, e1 := os.read_entire_file(f1, context.allocator); testing.expect_value(t, e1, nil); defer delete(b1)
		b2, e2 := os.read_entire_file(f2, context.allocator); testing.expect_value(t, e2, nil); defer delete(b2)
		testing.expect_value(t, string(b1), orig1)
		testing.expect_value(t, string(b2), orig2)
	}

	// 3. Multi-file `fmt -i` (serial AND parallel `--threads 4`) mid-batch failure (parse & schema) leaves ALL files untouched.
	for th in ([2]string{"1", "4"}) {
		sub_name := strings.concatenate({"fmt_roll_", th}); defer delete(sub_name)
		sub := make_subdir(t, dir, sub_name); defer delete(sub)
		orig1 := "{\"b\":1,\"a\":2}\n"
		orig2 := "{\"bad\": 01}\n"
		orig3 := "{\"z\":9,\"a\":1}\n"
		f1 := write_tmp_str(t, sub, "a1.json", orig1); defer delete(f1)
		f2 := write_tmp_str(t, sub, "a2.json", orig2); defer delete(f2)
		f3 := write_tmp_str(t, sub, "a3.json", orig3); defer delete(f3)

		rf := invoke({"fmt", "--threads", th, "-i", "--sort-keys", f1, f2, f3}); defer run_out_destroy(&rf)
		testing.expect(t, rf.code != 0, "expected mid-batch fmt -i to fail")
		testing.expect_value(t, count_tmp_files(sub), 0)

		b1, e1 := os.read_entire_file(f1, context.allocator); testing.expect_value(t, e1, nil); defer delete(b1)
		b2, e2 := os.read_entire_file(f2, context.allocator); testing.expect_value(t, e2, nil); defer delete(b2)
		b3, e3 := os.read_entire_file(f3, context.allocator); testing.expect_value(t, e3, nil); defer delete(b3)
		testing.expect_value(t, string(b1), orig1)
		testing.expect_value(t, string(b2), orig2)
		testing.expect_value(t, string(b3), orig3)

		// Schema failure on one file in batch also rolls back valid formatted files.
		sch := write_tmp_str(t, sub, "sch.json", `{"type":"object","required":["id"],"properties":{"id":{"type":"integer"}}}`); defer delete(sch)
		s1_orig := "{\"id\":1,\"a\":2}\n"
		s2_orig := "{\"id\":\"oops\"}\n"
		s1 := write_tmp_str(t, sub, "s1.json", s1_orig); defer delete(s1)
		s2 := write_tmp_str(t, sub, "s2.json", s2_orig); defer delete(s2)

		rs := invoke({"fmt", "--threads", th, "-i", "--schema", sch, s1, s2}); defer run_out_destroy(&rs)
		testing.expect(t, rs.code != 0, "expected mid-batch fmt -i --schema to fail")
		testing.expect_value(t, count_tmp_files(sub), 0)

		sb1, se1 := os.read_entire_file(s1, context.allocator); testing.expect_value(t, se1, nil); defer delete(sb1)
		sb2, se2 := os.read_entire_file(s2, context.allocator); testing.expect_value(t, se2, nil); defer delete(sb2)
		testing.expect_value(t, string(sb1), s1_orig)
		testing.expect_value(t, string(sb2), s2_orig)
	}

	// 4. Duplicate target in the same `edit -i` batch chains staged content cleanly and rolls back all writes on later failure.
	{
		sub := make_subdir(t, dir, "dup_roll"); defer delete(sub)
		orig1 := `{"a":1}` + "\n"
		orig2 := `{"bad":02}` + "\n"
		f1 := write_tmp_str(t, sub, "d1.json", orig1); defer delete(f1)
		f2 := write_tmp_str(t, sub, "d2.json", orig2); defer delete(f2)

		rok := invoke({"edit", "-i", `.a += 1`, f1, f1}); defer run_out_destroy(&rok)
		testing.expect_value(t, rok.code, 0)
		testing.expect_value(t, count_tmp_files(sub), 0)
		bok, eok := os.read_entire_file(f1, context.allocator); testing.expect_value(t, eok, nil); defer delete(bok)
		testing.expect_value(t, string(bok), `{"a":3}` + "\n")

		rfail := invoke({"edit", "-i", `.a += 1`, f1, f2}); defer run_out_destroy(&rfail)
		testing.expect(t, rfail.code != 0, "expected mid-batch error on d2.json to roll back d1.json")
		testing.expect_value(t, count_tmp_files(sub), 0)
		baft, eaft := os.read_entire_file(f1, context.allocator); testing.expect_value(t, eaft, nil); defer delete(baft)
		testing.expect_value(t, string(baft), `{"a":3}` + "\n")
	}

	// 5. Post-format schema check re-parses written DSV output with `--out-delimiter` / `--out-no-header`.
	{
		sub := make_subdir(t, dir, "fmt_post_dsv"); defer delete(sub)
		sch := write_tmp_str(t, sub, "row.json", `{"type":"array","items":{"type":"object","required":["id"],"properties":{"id":{"type":"integer"}}}}`); defer delete(sch)
		csv_orig := "id,val\n1,ok\n"
		cf := write_tmp_str(t, sub, "d.csv", csv_orig); defer delete(cf)

		rd := invoke({"fmt", "-i", "--infer", "--schema", sch, "--out-delimiter", ";", cf}); defer run_out_destroy(&rd)
		testing.expectf(t, rd.code == 0, "expected fmt -i --schema --out-delimiter to pass, got %d (%s)", rd.code, rd.stderr)
		bd, ed := os.read_entire_file(cf, context.allocator); testing.expect_value(t, ed, nil); defer delete(bd)
		testing.expect_value(t, string(bd), "id;val\n1;ok\n")
	}
}

@(test)
edit_markup_grouped_list_and_cross_ref :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Grouped XML/HTML element list reverse moves attributes, nested elements, and CDATA together.
	xml_src := `<root><items><item id="1"><name>One</name></item><item id="2"><name>Two</name></item><item id="3" class="hi"><name>Three</name></item></items></root>` + "\n"
	xml_want := `<root><items><item id="3" class="hi"><name>Three</name></item><item id="2"><name>Two</name></item><item id="1"><name>One</name></item></items></root>` + "\n"
	rxml := invoke_str({"--from", "xml", "edit", ".root.items.item |= reverse"}, xml_src)
	defer run_out_destroy(&rxml)
	testing.expect_value(t, rxml.code, 0)
	testing.expect_value(t, rxml.stdout, xml_want)

	xml_cdata_src := `<items><item id="1"><![CDATA[<a&b>]]></item><item id="2">Two</item></items>` + "\n"
	rxml_cd := invoke_str({"--from", "xml", "edit", ".items.item |= reverse"}, xml_cdata_src)
	defer run_out_destroy(&rxml_cd)
	testing.expect_value(t, rxml_cd.code, 0)
	testing.expect_value(t, rxml_cd.stdout, `<items><item id="2">Two</item><item id="1"><![CDATA[<a&b>]]></item></items>` + "\n")

	html_src := `<ul><li data-id="1"><a href="/one">One</a></li><li data-id="2"><a href="/two">Two</a></li></ul>` + "\n"
	rhtml := invoke_str({"--from", "html", "edit", ".html.body.ul.li |= reverse"}, html_src)
	defer run_out_destroy(&rhtml)
	testing.expect_value(t, rhtml.code, 0)
	testing.expect_value(t, rhtml.stdout, `<ul><li data-id="2"><a href="/two">Two</a></li><li data-id="1"><a href="/one">One</a></li></ul>` + "\n")

	// Combined insert + child/attr edits keep existing attributes and sibling CDATA intact.
	src_obj := `<root><items><item id="1" lang="en"><name>One</name></item><item id="2"><name>Two</name></item></items></root>` + "\n"
	robj := invoke_str({"--from", "xml", "edit", `.root.items.item += [{"name":"Three"}] | .root.items.item[0].name = "Changed"`}, src_obj)
	defer run_out_destroy(&robj)
	testing.expect_value(t, robj.code, 0)
	testing.expect_value(t, robj.stdout, `<root><items><item id="1" lang="en"><name>Changed</name></item><item id="2"><name>Two</name></item><item><name>Three</name></item></items></root>` + "\n")

	src_sc := `<root><item a="1" b="2">One</item><item c="3"><![CDATA[<x>&y]]></item></root>` + "\n"
	rsc := invoke_str({"--from", "xml", "edit", `.root.item += ["Three"] | .root.item[0].&id = "99"`}, src_sc)
	defer run_out_destroy(&rsc)
	testing.expect_value(t, rsc.code, 0)
	testing.expect_value(t, rsc.stdout, `<root><item a="1" b="2" id="99">One</item><item c="3"><![CDATA[<x>&y]]></item><item>Three</item></root>` + "\n")

	src_rep := `<root><item id="1">One</item><item id="2">Two</item></root>` + "\n"
	rrep := invoke_str({"--from", "xml", "edit", `.root.item = ["A", "B", "C"]`}, src_rep)
	defer run_out_destroy(&rrep)
	testing.expect_value(t, rrep.code, 0)
	testing.expect_value(t, rrep.stdout, `<root><item>A</item><item>B</item><item>C</item></root>` + "\n")

	rmap := invoke_str({"--from", "xml", "edit", `.root.item |= map(ascii_upcase)`}, src_rep)
	defer run_out_destroy(&rmap)
	testing.expect_value(t, rmap.code, 0)
	testing.expect_value(t, rmap.stdout, `<root><item id="1">ONE</item><item id="2">TWO</item></root>` + "\n")

	// Editing grouped children after cross-element assignment leaves source branch intact.
	src_clone := `<root><a><item>old</item></a><b><item id="1">one</item><item id="2">two</item></b></root>` + "\n"
	rclone := invoke_str({"--from", "xml", "edit", `.root.a = .root.b | .root.a.item |= map(ascii_upcase)`}, src_clone)
	defer run_out_destroy(&rclone)
	testing.expect_value(t, rclone.code, 0)
	testing.expect_value(t, rclone.stdout, `<root><a><item>ONE</item><item>TWO</item></a><b><item id="1">one</item><item id="2">two</item></b></root>` + "\n")

	// Cross-element assignment reconciles differing attributes (direct, fact-edited, and child-edited).
	cross_src := `<root><a id="1" old="x"><n>1</n></a><b id="2" extra="y"><n>2</n><raw><![CDATA[<z>&w]]></raw></b></root>` + "\n"
	rc1 := invoke_str({"--from", "xml", "edit", `.root.a = .root.b`}, cross_src)
	defer run_out_destroy(&rc1)
	testing.expect_value(t, rc1.code, 0)
	testing.expect_value(t, rc1.stdout, `<root><a id="2" extra="y"><n>2</n><raw><![CDATA[<z>&w]]></raw></a><b id="2" extra="y"><n>2</n><raw><![CDATA[<z>&w]]></raw></b></root>` + "\n")

	rc2 := invoke_str({"--from", "xml", "edit", `.root.a = (.root.b | .&id = "99")`}, cross_src)
	defer run_out_destroy(&rc2)
	testing.expect_value(t, rc2.code, 0)
	testing.expect_value(t, rc2.stdout, `<root><a id="99" extra="y"><n>2</n><raw><![CDATA[<z>&w]]></raw></a><b id="2" extra="y"><n>2</n><raw><![CDATA[<z>&w]]></raw></b></root>` + "\n")

	rc3 := invoke_str({"--from", "xml", "edit", `.root.a = (.root.b | .n = "9")`}, cross_src)
	defer run_out_destroy(&rc3)
	testing.expect_value(t, rc3.code, 0)
	testing.expect_value(t, rc3.stdout, `<root><a id="2" extra="y"><n>9</n><raw><![CDATA[<z>&w]]></raw></a><b id="2" extra="y"><n>2</n><raw><![CDATA[<z>&w]]></raw></b></root>` + "\n")

	// Reordering/inserting alongside element edits on a non-live Base_Ref array stays valid.
	arr_src := `{"a":[],"b":[{"x":1},{"x":2}]}` + "\n"
	ra1 := invoke_str({"--from", "json", "edit", `.a = .b | .a |= (reverse | .[0].x = 99)`}, arr_src)
	defer run_out_destroy(&ra1)
	testing.expect_value(t, ra1.code, 0)
	testing.expect_value(t, ra1.stdout, `{"a":[{"x":99},{"x":1}],"b":[{"x":1},{"x":2}]}` + "\n")

	ra2 := invoke_str({"--from", "json", "edit", `.a = .b | .a |= ([.[1]] + [.[0] | .x = 99] + [{"x":100}])`}, arr_src)
	defer run_out_destroy(&ra2)
	testing.expect_value(t, ra2.code, 0)
	testing.expect_value(t, ra2.stdout, `{"a":[{"x":2},{"x":99},{"x":100}],"b":[{"x":1},{"x":2}]}` + "\n")
}

@(test)
edit_markup_cdata_preserved_on_attr_edit :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Sibling CDATA stays verbatim on attribute edit (both without and with initial attributes).
	sib_no_attr := `<root><a>One</a><raw><![CDATA[<x>&y]]></raw></root>` + "\n"
	rsib1 := invoke_str({"--from", "xml", "edit", `.root.a.&id = "2"`}, sib_no_attr)
	defer run_out_destroy(&rsib1)
	testing.expect_value(t, rsib1.code, 0)
	testing.expect_value(t, rsib1.stdout, `<root><a id="2">One</a><raw><![CDATA[<x>&y]]></raw></root>` + "\n")

	sib_with_attr := `<root><a id="1">One</a><raw><![CDATA[<x>&y]]></raw></root>` + "\n"
	rsib2 := invoke_str({"--from", "xml", "edit", `.root.a.&id = "2"`}, sib_with_attr)
	defer run_out_destroy(&rsib2)
	testing.expect_value(t, rsib2.code, 0)
	testing.expect_value(t, rsib2.stdout, `<root><a id="2">One</a><raw><![CDATA[<x>&y]]></raw></root>` + "\n")

	// Direct attribute edit and combined edits on a CDATA element preserve CDATA verbatim.
	rdir := invoke_str({"--from", "xml", "edit", `.raw.&id = "1"`}, `<raw><![CDATA[<x>&y]]></raw>` + "\n")
	defer run_out_destroy(&rdir)
	testing.expect_value(t, rdir.code, 0)
	testing.expect_value(t, rdir.stdout, `<raw id="1"><![CDATA[<x>&y]]></raw>` + "\n")

	comb_src := `<root><raw id="1"><![CDATA[<x>&y]]></raw><other>ok</other></root>` + "\n"
	rcomb := invoke_str({"--from", "xml", "edit", `.root.raw.&id = "2" | .root.other = "done"`}, comb_src)
	defer run_out_destroy(&rcomb)
	testing.expect_value(t, rcomb.code, 0)
	testing.expect_value(t, rcomb.stdout, `<root><raw id="2"><![CDATA[<x>&y]]></raw><other>done</other></root>` + "\n")

	ins_cd_src := `<root><item id="1"><![CDATA[<x>&y]]></item><item id="2">Two</item></root>` + "\n"
	rins_cd := invoke_str({"--from", "xml", "edit", `.root.item += ["Three"] | .root.item[0].&id = "99"`}, ins_cd_src)
	defer run_out_destroy(&rins_cd)
	testing.expect_value(t, rins_cd.code, 0)
	testing.expect_value(t, rins_cd.stdout, `<root><item id="99"><![CDATA[<x>&y]]></item><item id="2">Two</item><item>Three</item></root>` + "\n")

	rq := invoke_str({"--from", "xml", `.root.raw.&id = "2" | .root.raw`}, comb_src)
	defer run_out_destroy(&rq)
	testing.expect_value(t, rq.code, 0)
	testing.expect_value(t, strings.trim_space(rq.stdout), `"<x>&y"`)
}

@(test)
edit_markdown_empty_comment_frontmatter_multidoc_json5_and_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Empty YAML frontmatter (`---\n---\nbody\n` and CRLF).
	empty_lf := "---\n---\nbody\n"
	p_elf := write_tmp_str(t, dir, "empty_lf.md", empty_lf); defer delete(p_elf)
	r1 := invoke({"edit", ".", p_elf}); defer run_out_destroy(&r1)
	testing.expect_value(t, r1.code, 0)
	testing.expect_value(t, r1.stdout, empty_lf)

	empty_crlf := "---\r\n---\r\nbody\r\n"
	p_ecrlf := write_tmp_str(t, dir, "empty_crlf.md", empty_crlf); defer delete(p_ecrlf)
	r2 := invoke({"edit", ".", p_ecrlf}); defer run_out_destroy(&r2)
	testing.expect_value(t, r2.code, 0)
	testing.expect_value(t, r2.stdout, empty_crlf)

	r3 := invoke({"edit", `.title = "Hi"`, p_elf}); defer run_out_destroy(&r3)
	testing.expect_value(t, r3.code, 0)
	testing.expect(t, strings.contains(r3.stdout, "title: Hi") && strings.has_suffix(r3.stdout, "---\nbody\n"), r3.stdout)

	// 2. Comment-only YAML frontmatter (`---\n# comment\n---\nbody\n`).
	cmt_md := "---\n# comment\n---\nbody\n"
	p_cmt := write_tmp_str(t, dir, "comment.md", cmt_md); defer delete(p_cmt)
	rc1 := invoke({"edit", ".", p_cmt}); defer run_out_destroy(&rc1)
	testing.expect_value(t, rc1.code, 0)
	testing.expect_value(t, rc1.stdout, cmt_md)

	rc2 := invoke({"edit", `.title = "Hi"`, p_cmt}); defer run_out_destroy(&rc2)
	testing.expect_value(t, rc2.code, 0)
	testing.expect(t, strings.contains(rc2.stdout, "# comment") && strings.contains(rc2.stdout, "title: Hi") && strings.has_suffix(rc2.stdout, "---\nbody\n"), rc2.stdout)

	// `--check` and `--diff` and `--merge-patch` on comment-only / empty frontmatter.
	rchk_same := invoke({"edit", "--check", ".", p_cmt}); defer run_out_destroy(&rchk_same)
	testing.expect_value(t, rchk_same.code, 0)
	rchk_chg := invoke({"edit", "--check", `.title = "Hi"`, p_cmt}); defer run_out_destroy(&rchk_chg)
	testing.expect_value(t, rchk_chg.code, 1)

	rdiff := invoke({"edit", "--diff", `.title = "Hi"`, p_cmt}); defer run_out_destroy(&rdiff)
	testing.expect_value(t, rdiff.code, 0)
	testing.expect(t, strings.contains(rdiff.stdout, "--- ") && strings.contains(rdiff.stdout, "+title: Hi") && strings.contains(rdiff.stdout, " body"), rdiff.stdout)

	p7396 := write_tmp_str(t, dir, "merge.json", `{"title":"Hi"}`); defer delete(p7396)
	rmp := invoke({"edit", "--merge-patch", p7396, p_elf}); defer run_out_destroy(&rmp)
	testing.expect_value(t, rmp.code, 0)
	testing.expect(t, strings.contains(rmp.stdout, "title: Hi") && strings.has_suffix(rmp.stdout, "---\nbody\n"), rmp.stdout)

	// `-i` in-place edit on empty YAML frontmatter.
	r_in := invoke({"edit", "-i", `.title = "InPlace"`, p_elf}); defer run_out_destroy(&r_in)
	testing.expect_value(t, r_in.code, 0)
	after, rerr := os.read_entire_file(p_elf, context.allocator)
	testing.expect_value(t, rerr, nil)
	defer delete(after)
	testing.expect(t, strings.contains(string(after), "title: InPlace") && strings.has_suffix(string(after), "---\nbody\n"), string(after))

	// 3. Multi-document JSON5 `edit`.
	p_j5 := write_tmp_str(t, dir, "multi.json5", "{a:1}\n{a:2}\n"); defer delete(p_j5)
	rj5 := invoke({"edit", `.a |= . + 10`, p_j5}); defer run_out_destroy(&rj5)
	testing.expect_value(t, rj5.code, 0)
	testing.expect(t, strings.contains(rj5.stdout, "11") && strings.contains(rj5.stdout, "12"), rj5.stdout)

	// 4. `edit` honors `--max-memory`.
	jsb := strings.builder_make(); defer strings.builder_destroy(&jsb)
	strings.write_byte(&jsb, '[')
	for i in 0 ..< 1500 {
		if i > 0 { strings.write_byte(&jsb, ',') }
		strings.write_string(&jsb, `{"a":`)
		fmt.sbprint(&jsb, i)
		strings.write_string(&jsb, `,"s":"0123456789abcdef0123456789abcdef"}`)
	}
	strings.write_byte(&jsb, ']')
	p_big := write_tmp_str(t, dir, "big_edit.json", strings.to_string(jsb)); defer delete(p_big)
	re_mem := invoke({"edit", "--max-memory", "262144", `.[].a += 1`, p_big}); defer run_out_destroy(&re_mem)
	testing.expect_value(t, re_mem.code, 5)
	testing.expect(t, strings.contains(re_mem.stderr, "memory") || strings.contains(re_mem.stderr, "budget"), re_mem.stderr)
}

@(test)
edit_doc_where_predicate_and_out_yaml_schema :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Multi-doc YAML Deployment + Service: `--doc-where '.kind == "Deployment"'` modifies only the Deployment
	//    and leaves the Service byte-for-byte untouched (in both doc orders).
	dep_doc := "apiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: web\nspec:\n  replicas: 2\n"
	svc_doc := "# keep service untouched\napiVersion: v1\nkind:   Service\nmetadata:\n  name:   web-svc\nspec:\n  type: ClusterIP\n"
	want_dep := "apiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: web\nspec:\n  replicas: 4\n"

	dep_first := strings.concatenate({dep_doc, "---\n", svc_doc}); defer delete(dep_first)
	r1 := invoke_str({"edit", "--from", "yaml", "--doc-where", `.kind == "Deployment"`, `.spec.replicas = 4`}, dep_first); defer run_out_destroy(&r1)
	testing.expectf(t, r1.code == 0, "stderr=%q", r1.stderr)
	testing.expect_value(t, r1.stdout, strings.concatenate({want_dep, "---\n", svc_doc}, context.temp_allocator))

	svc_first := strings.concatenate({svc_doc, "---\n", dep_doc}); defer delete(svc_first)
	r2 := invoke_str({"edit", "--from", "yaml", "--doc-where", `.kind == "Deployment"`, `.spec.replicas = 4`}, svc_first); defer run_out_destroy(&r2)
	testing.expectf(t, r2.code == 0, "stderr=%q", r2.stderr)
	testing.expect_value(t, r2.stdout, strings.concatenate({svc_doc, "---\n", want_dep}, context.temp_allocator))

	// 2. `--doc-where` with `--merge-patch` and `--patch` on multi-doc YAML leaves non-matching Service byte-identical.
	{
		k8s_f := write_tmp_str(t, dir, "k8s.yaml", dep_first); defer delete(k8s_f)
		mp_f := write_tmp_str(t, dir, "mp.json", `{"spec":{"replicas":4}}`); defer delete(mp_f)
		rmp := invoke({"edit", "--merge-patch", mp_f, "--doc-where", `.kind == "Deployment"`, k8s_f}); defer run_out_destroy(&rmp)
		testing.expectf(t, rmp.code == 0, "stderr=%q", rmp.stderr)
		testing.expect_value(t, rmp.stdout, strings.concatenate({want_dep, "---\n", svc_doc}, context.temp_allocator))

		p_f := write_tmp_str(t, dir, "patch.json", `[{"op":"replace","path":"/spec/replicas","value":4}]`); defer delete(p_f)
		rp := invoke({"edit", "--patch", p_f, "--doc-where", `.kind == "Deployment"`, k8s_f}); defer run_out_destroy(&rp)
		testing.expectf(t, rp.code == 0, "stderr=%q", rp.stderr)
		testing.expect_value(t, rp.stdout, strings.concatenate({want_dep, "---\n", svc_doc}, context.temp_allocator))
	}

	// 3. NDJSON and JSONC multi-doc streams leave non-matching records byte-for-byte untouched.
	{
		nd_src :=
			"{\"kind\":\"Deployment\",\"spec\":{\"replicas\":2}}\n" +
			"{\"kind\":  \"Service\" ,  \"spec\": { \"type\": \"ClusterIP\" } }\n"
		rnd := invoke_str({"edit", "--from", "ndjson", "--doc-where", `.kind == "Deployment"`, `.spec.replicas = 4`}, nd_src); defer run_out_destroy(&rnd)
		testing.expectf(t, rnd.code == 0, "stderr=%q", rnd.stderr)
		testing.expect_value(t, rnd.stdout,
			"{\"kind\":\"Deployment\",\"spec\":{\"replicas\":4}}\n" +
			"{\"kind\":  \"Service\" ,  \"spec\": { \"type\": \"ClusterIP\" } }\n")

		jc_src :=
			"/* dep */ {\"kind\":\"Deployment\",\"spec\":{\"replicas\":2}}\n" +
			"/* svc */ { \"kind\" : \"Service\" , \"spec\" : { \"type\" : \"ClusterIP\" } }\n"
		jc_f := write_tmp_str(t, dir, "stream.jsonc", jc_src); defer delete(jc_f)
		rjc := invoke({"edit", "--doc-where", `.kind == "Deployment"`, `.spec.replicas = 4`, jc_f}); defer run_out_destroy(&rjc)
		testing.expectf(t, rjc.code == 0, "stderr=%q", rjc.stderr)
		testing.expect_value(t, rjc.stdout,
			"/* dep */ {\"kind\":\"Deployment\",\"spec\":{\"replicas\":4}}\n" +
			"/* svc */ { \"kind\" : \"Service\" , \"spec\" : { \"type\" : \"ClusterIP\" } }\n")
	}

	// 4. `--doc-where` with no matching docs leaves `-i` / `--check` clean, and invalid flags/exprs report expected errors.
	{
		f_no := write_tmp_str(t, dir, "svc.yaml", svc_doc); defer delete(f_no)
		rchk := invoke({"edit", "--check", "--doc-where", `.kind == "Deployment"`, `.spec.replicas = 4`, f_no}); defer run_out_destroy(&rchk)
		testing.expect_value(t, rchk.code, 0)

		rcomp := invoke_str({"edit", "--doc-where", `[`, `.`}, `{}`); defer run_out_destroy(&rcomp)
		testing.expect_value(t, rcomp.code, 3)

		for bad in ([?][]string{
			{"fmt", "--doc-where", `.a`},
			{"edit", "--doc-where", "", `.`},
			{"edit", "--doc-where", `.a`, "-s", `.`},
			{"edit", "--doc-where", `.a`, "-R", `.`},
		}) {
			rb := invoke_str(bad, "{}\n"); defer run_out_destroy(&rb)
			testing.expectf(t, rb.code == 2, "expected exit 2 for %v, got %d (stderr=%q)", bad, rb.code, rb.stderr)
		}
	}

	// 5. `edit` (including `edit -s`) with `--out-yaml-schema` independently sets write dialect.
	for tc in ([?]struct{args: []string}{
		{{"edit", "--from", "yaml", "--yaml-schema", "core", "--out-yaml-schema", "1.1", `.tag = "yes"`}},
		{{"edit", "-s", "--from", "yaml", "--yaml-schema", "core", "--out-yaml-schema", "1.1", `.[0].tag = "yes"`}},
	}) {
		re := invoke_str(tc.args, "tag: v1\n"); defer run_out_destroy(&re)
		testing.expectf(t, re.code == 0, "stderr=%q", re.stderr)
		rchk := invoke_str({"fmt", "--from", "yaml", "--yaml-schema", "1.1", "--to", "json", "-c"}, re.stdout); defer run_out_destroy(&rchk)
		testing.expect(t, rchk.code == 0 && rchk.stdout == "{\"tag\":\"yes\"}\n", rchk.stdout)
	}
	// Regressions: G258-F01 (md -i --to), G217-F01 (csv strflocaltime), G258-F02 (comment-only YAML), G217-F03 (-R CRLF).
	{
		md_f := write_tmp_str(t, dir, "fm.md", "---\ntitle: hi\n---\nbody\n"); defer delete(md_f)
		rmd := invoke({"edit", "-i", "--to", "json", `.title = "yo"`, md_f}); defer run_out_destroy(&rmd)
		md_after, _ := os.read_entire_file(md_f, context.allocator); defer delete(md_after)
		testing.expect(t, rmd.code == 2 && strings.contains(string(md_after), "body\n"), rmd.stderr)
		rcsv := invoke_str({"--from", "csv", "edit", `.a |= (tonumber | strflocaltime("%Y-%m-%d"))`}, "a\n1700000000\n"); defer run_out_destroy(&rcsv)
		testing.expect(t, rcsv.code == 0 && strings.contains(rcsv.stdout, "2023-11-1"), rcsv.stdout)
		ryc := invoke_str({"edit", "--from", "yaml", `.`}, "# comment only\n"); defer run_out_destroy(&ryc)
		testing.expect(t, ryc.code == 0 && ryc.stdout == "# comment only\n", ryc.stdout)
		rye := invoke_str({"edit", "--from", "yaml", `.`}, ""); defer run_out_destroy(&rye)
		testing.expect(t, rye.code == 0 && rye.stdout == "", rye.stdout)
		yc_f := write_tmp_str(t, dir, "c.yaml", "# comment only\n"); defer delete(yc_f)
		ryci := invoke({"edit", "-i", `.`, yc_f}); defer run_out_destroy(&ryci)
		yc_after, _ := os.read_entire_file(yc_f, context.allocator); defer delete(yc_after)
		testing.expect(t, ryci.code == 0 && string(yc_after) == "# comment only\n", string(yc_after))
		rr := invoke_str({"edit", "-R", `sub("\r$"; "")`}, "a\r\nb\r\n"); defer run_out_destroy(&rr)
		testing.expect(t, rr.code == 0 && rr.stdout == "a\nb\n", rr.stdout)
		rr2 := invoke_str({"edit", "-R", `.`}, "a\r\nb\r\n"); defer run_out_destroy(&rr2)
		testing.expect(t, rr2.code == 0 && rr2.stdout == "a\r\nb\r\n", rr2.stdout)
	}
}

@(test)
edit_sq_commented_set_and_sibling_insert :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t)
	defer drop_tmp_dir(dir)

	// 1. JSONC commented key: `set` + `insert after` and `insert before` without `--reflow`,
	//    verifying exact byte preservation and `--diff` output.
	jsonc_src :=
		"{\n" +
		"  // the port the server listens on\n" +
		"  \"port\": 8080,\n" +
		"  \"hosts\": [\"a\", \"b\"]\n" +
		"}\n"
	jf := write_tmp_str(t, dir, "config.jsonc", jsonc_src)
	defer delete(jf)

	ra_diff := invoke({"edit", "--sq", "--diff", "set input.port = 9090; insert tls = true after input.port", jf})
	defer run_out_destroy(&ra_diff)
	testing.expectf(t, ra_diff.code == 0, "stderr=%q", ra_diff.stderr)
	testing.expect(t, strings.contains(ra_diff.stdout, "--- ") && strings.contains(ra_diff.stdout, "-  \"port\": 8080,") && strings.contains(ra_diff.stdout, "+  \"port\": 9090,") && strings.contains(ra_diff.stdout, "+  \"tls\": true,"), ra_diff.stdout)

	ra := invoke({"edit", "--sq", "set input.port = 9090; insert tls = true after input.port", jf})
	defer run_out_destroy(&ra)
	testing.expectf(t, ra.code == 0, "stderr=%q", ra.stderr)
	testing.expect_value(t, ra.stdout,
		"{\n" +
		"  // the port the server listens on\n" +
		"  \"port\": 9090,\n" +
		"  \"tls\": true,\n" +
		"  \"hosts\": [\"a\", \"b\"]\n" +
		"}\n")

	rb := invoke({"edit", "--sq", "set input.port = 9090; insert tls = true before input.port", jf})
	defer run_out_destroy(&rb)
	testing.expectf(t, rb.code == 0, "stderr=%q", rb.stderr)
	testing.expect_value(t, rb.stdout,
		"{\n" +
		"  \"tls\": true,\n" +
		"  // the port the server listens on\n" +
		"  \"port\": 9090,\n" +
		"  \"hosts\": [\"a\", \"b\"]\n" +
		"}\n")

	// 2. YAML commented key: `set` + `insert after` and `insert before`.
	yaml_src :=
		"server:\n" +
		"  # the port the server listens on\n" +
		"  port: 8080\n" +
		"  hosts:\n" +
		"    - a\n" +
		"    - b\n"
	ry_after := invoke_str({"edit", "--sq", "--from", "yaml", "set input.server.port = 9090; insert tls = true after input.server.port"}, yaml_src)
	defer run_out_destroy(&ry_after)
	testing.expectf(t, ry_after.code == 0, "stderr=%q", ry_after.stderr)
	testing.expect_value(t, ry_after.stdout,
		"server:\n" +
		"  # the port the server listens on\n" +
		"  port: 9090\n" +
		"  tls: true\n" +
		"  hosts:\n" +
		"    - a\n" +
		"    - b\n")

	ry_before := invoke_str({"edit", "--sq", "--from", "yaml", "set input.server.port = 9090; insert tls = true before input.server.port"}, yaml_src)
	defer run_out_destroy(&ry_before)
	testing.expectf(t, ry_before.code == 0, "stderr=%q", ry_before.stderr)
	testing.expect_value(t, ry_before.stdout,
		"server:\n" +
		"  tls: true\n" +
		"  # the port the server listens on\n" +
		"  port: 9090\n" +
		"  hosts:\n" +
		"    - a\n" +
		"    - b\n")

	// 3. TOML commented key (including indented comment): `set` + `insert after` and `insert before`.
	toml_src :=
		"[server]\n" +
		"  # the port the server listens on\n" +
		"  port = 8080\n" +
		"  hosts = [\"a\", \"b\"]\n"
	rt_after := invoke_str({"edit", "--sq", "--from", "toml", "set input.server.port = 9090; insert tls = true after input.server.port"}, toml_src)
	defer run_out_destroy(&rt_after)
	testing.expectf(t, rt_after.code == 0, "stderr=%q", rt_after.stderr)
	testing.expect_value(t, rt_after.stdout,
		"[server]\n" +
		"  # the port the server listens on\n" +
		"  port = 9090\n" +
		"tls = true\n" +
		"  hosts = [\"a\", \"b\"]\n")

	rt_before := invoke_str({"edit", "--sq", "--from", "toml", "set input.server.port = 9090; insert tls = true before input.server.port"}, toml_src)
	defer run_out_destroy(&rt_before)
	testing.expectf(t, rt_before.code == 0, "stderr=%q", rt_before.stderr)
	testing.expect_value(t, rt_before.stdout,
		"[server]\n" +
		"tls = true\n" +
		"  # the port the server listens on\n" +
		"  port = 9090\n" +
		"  hosts = [\"a\", \"b\"]\n")
}

@(test)
edit_patch_error_uses_stury_prefix :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	p := write_tmp_str(t, dir, "bad_patch.json", `[{"op":"replace","path":"/missing","value":1}]`)
	defer delete(p)
	r := invoke_str({"edit", "--patch", p}, `{"a":1}`)
	defer run_out_destroy(&r)
	testing.expect_value(t, r.code, 5)
	testing.expectf(t, strings.contains(r.stderr, "stury: patch error") && !strings.contains(r.stderr, "jq:"), "stderr=%q", r.stderr)
}

@(test)
hcl_duplicate_key_error_omits_dups_hint :: proc(t: ^testing.T) {
	testkit.deadline(t)
	r := invoke_str({"--from", "hcl", `.`}, "a = 1\na = 2\n")
	defer run_out_destroy(&r)
	testing.expectf(t, r.code != 0, "expected error on duplicate HCL key, got code=%d stdout=%q", r.code, r.stdout)
	testing.expectf(t, !strings.contains(r.stderr, "--dups"), "HCL duplicate-key error must not suggest --dups: stderr=%q", r.stderr)
}
