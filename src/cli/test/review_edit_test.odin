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
