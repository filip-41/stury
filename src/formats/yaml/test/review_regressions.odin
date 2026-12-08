package yaml_tests

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:strings"
import "core:testing"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/schema/model"
import "stury:testkit"
import "stury:formats/yaml"

// B1: `keys_grow` / `keys_open` under `.Yaml_Merge` with OOM sweep and `nil_allocator` (no double-free or null-deref).
@(test)
review_b1_merge_keys_oom_and_nil_allocator :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "base: &b\n  m0: 0\n  m1: 1\nchild:\n  <<: *b\n")
	for i in 0 ..< 40 {
		fmt.sbprintf(&sb, "  k%d: %d\n", i, i)
	}
	src := transmute([]u8)strings.to_string(sb)

	// `nil_allocator` must return OOM cleanly without crashing.
	{
		doc, err := yaml.build(src, .Yaml_Merge, {}, runtime.nil_allocator())
		defer yaml.destroy(&doc)
		_, is_oom := err.(runtime.Allocator_Error)
		testing.expectf(t, is_oom, "nil_allocator merge build: %v", err)
	}

	// Failing-allocator sweep across `keys_open` / `keys_grow` / `key_enter` (`bad == 0`, zero leaks).
	Sweep_Data :: struct { src: []u8 }
	run_merge := proc(data: rawptr, a: runtime.Allocator) {
		sd := (^Sweep_Data)(data)
		doc, err := yaml.build(sd.src, .Yaml_Merge, {}, a)
		if err == nil { yaml.destroy(&doc) }
	}
	sd := Sweep_Data{src}
	sw := testkit.sweep_failures(run_merge, &sd)
	testing.expectf(t, sw.bad == 0 && sw.refused >= 1, "merge keys OOM sweep: %v", sw)
}

// B2: Escaped or multiline quoted negative infinity under `!!float` must preserve negative sign (`-Inf`).
@(test)
review_b2_quoted_negative_infinity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := transmute([]u8)string(
		"a: !!float \"\\x2d.inf\"\n" +
		"b: !!float \"\\u002d.inf\"\n" +
		"c: !!float \"\\\n  -.inf\"\n" +
		"d: !!float |-\n  -.inf\n" +
		"e: !!float \"+\\x2einf\"\n",
	)
	doc, err := yaml.build(src)
	defer yaml.destroy(&doc)
	expect_nil(t, err)

	r := yaml.Reader{&doc, nil}
	for key in ([?]string{"a", "b", "c", "d"}) {
		idx, p := yaml.member(r, yaml.ROOT, key)
		testing.expectf(t, p == .Found, "%s missing", key)
		nv, nok := yaml.node_number(&doc, idx)
		testing.expectf(t, nok && nv.kind == .Float && math.is_inf(transmute(f64)nv.bits, -1), "%s: want -Inf, got %v (ok=%v)", key, nv, nok)
	}
	e_idx, ep := yaml.member(r, yaml.ROOT, "e")
	testing.expect(t, ep == .Found)
	en, eok := yaml.node_number(&doc, e_idx)
	testing.expectf(t, eok && en.kind == .Float && math.is_inf(transmute(f64)en.bits, +1), "e: want +Inf, got %v", en)
}

// B3: Block-scalar tagged numbers (`a: !!int |\n  42\n`) must not emit a spurious extra newline in `yaml.write`.
@(test)
review_b3_block_tagged_number_write_newline :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := transmute([]u8)string("a: !!int |-\n  42\nc: !!int \"\\x34\\x32\"\nb: 1\n")
	doc, err := yaml.build(src)
	defer yaml.destroy(&doc)
	expect_nil(t, err)

	out, _, werr := yaml.write(&doc, .Yaml_1_2, {indent = 2}, context.temp_allocator)
	testing.expect_value(t, werr, nil)
	got := string(out)
	testing.expectf(t, !strings.contains(got, "\n\nc:") && !strings.contains(got, "\n\nb:"), "spurious blank line in output: %q", got)

	again, aerr := yaml.build(out, .Yaml_1_2, {}, context.temp_allocator)
	defer yaml.destroy(&again)
	expect_nil(t, aerr)
	testing.expect(t, testkit.values_agree(t, &doc, yaml.ROOT, &again, yaml.ROOT, {number_values = true}, "block tagged int"))
}

// B4: Double UTF-8 BOM at stream start must be rejected as `.Control_Char` across `validate`, `build`, and `pieces`.
@(test)
review_b4_double_utf8_bom_rejected :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	double_bom := transmute([]u8)string("\xef\xbb\xbf\xef\xbb\xbfa: 1\n")
	testing.expectf(t, faults_with(yaml.validate(double_bom), .Control_Char), "validate double BOM: %v", yaml.validate(double_bom))
	{
		doc, err := yaml.build(double_bom)
		defer yaml.destroy(&doc)
		testing.expectf(t, faults_with(err, .Control_Char), "build double BOM: %v", err)
	}
	for cut in 1 ..= 6 {
		p := yaml.Pieces{allocator = context.allocator}
		defer yaml.destroy(&p)
		err := yaml.validate(double_bom[:cut], .Yaml_1_2, {pieces = &p})
		if err == nil {
			p.from = p.keep
			p.last = true
			err = yaml.validate(double_bom[p.keep:], .Yaml_1_2, {pieces = &p})
		}
		testing.expectf(t, faults_with(err, .Control_Char), "pieces(cut=%d) double BOM: %v", cut, err)
	}

	// Single BOM and multi-document BOM after `...` remain valid.
	testing.expect_value(t, yaml.validate(transmute([]u8)string("\xef\xbb\xbfa: 1\n")), nil)
	testing.expect_value(t, yaml.validate(transmute([]u8)string("\xef\xbb\xbfa: 1\n...\n\xef\xbb\xbfb: 2\n")), nil)
}

// B5 & OPT-2: `yaml.dump` OOM hygiene and flow/block parity without 80 KiB `indents` struct zeroing.
@(test)
review_b5_model_dump_oom_and_modes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	Small :: struct {
		a: string,
		b: int,
		c: []string,
	}
	m, cerr := model.compile(nil, Small)
	testing.expect_value(t, cerr, nil)
	defer model.destroy(&m)

	v := Small{a = "hello", b = 7, c = {"x", "true", "y"}}
	// Under `nil_allocator`, `yaml.dump` returns OOM cleanly without dangling `oom_scratch`.
	_, oom_err := yaml.dump(&m, &v, wopts = {indent = 2}, allocator = runtime.nil_allocator())
	testing.expect(t, oom_err != nil)

	// Block and compact flow modes both produce valid YAML matching `yaml.load`.
	for wo in ([?]yaml.Write_Options{{indent = 2}, {}}) {
		out, derr := yaml.dump(&m, &v, wopts = wo)
		testing.expectf(t, derr == nil, "dump %v: %v", wo, derr)
		defer delete(out)
		got: Small
		lerr := yaml.load(&m, out, &got)
		testing.expectf(t, lerr == nil, "load %v: %v", wo, lerr)
		defer {
			delete(got.a)
			for s in got.c { delete(s) }
			delete(got.c)
		}
		testing.expect_value(t, got.a, "hello")
		testing.expect_value(t, got.b, 7)
		testing.expect_value(t, len(got.c), 3)
	}
}

// B6: `yaml.write` OOM safety in `put_run` and `put_single_quoted_fast` under `nil_allocator` and failing-allocator sweep.
@(test)
review_b6_write_oom_safety :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := transmute([]u8)string(
		"outer:\n" +
		"  inner:\n" +
		"    a: 'single quoted scalar'\n" +
		"    b: 'another single quoted value'\n" +
		"    items:\n" +
		"      - 'item one'\n" +
		"      - 'item two'\n",
	)
	doc, err := yaml.build(src)
	defer yaml.destroy(&doc)
	expect_nil(t, err)

	{
		_, _, werr := yaml.write(&doc, .Yaml_1_2, {indent = 4}, runtime.nil_allocator())
		_, is_oom := werr.(runtime.Allocator_Error)
		testing.expectf(t, is_oom, "nil_allocator write: %v", werr)
	}

	Sweep_Doc :: struct { doc: ^yaml.Document }
	run_write := proc(data: rawptr, a: runtime.Allocator) {
		sd := (^Sweep_Doc)(data)
		out, _, werr := yaml.write(sd.doc, .Yaml_1_2, {indent = 4}, a)
		if werr == nil { delete(out, a) }
	}
	sd := Sweep_Doc{&doc}
	sw := testkit.sweep_failures(run_write, &sd)
	testing.expectf(t, sw.bad == 0 && sw.refused >= 1, "write OOM sweep: %v", sw)
}

// B7 & B8: >512 B decoded tagged number returns OOM under `nil_allocator` (not `.Tag_Mismatch`) and decodes via `node_text`.
@(test)
review_b7_b8_large_decoded_tagged_number :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "k: !!int \"\\x30")
	for _ in 0 ..< 600 { strings.write_byte(&sb, '0') }
	strings.write_string(&sb, "42\"\n")
	src := transmute([]u8)strings.to_string(sb)

	// B7: With `scratch = nil_allocator()`, resolving >512 B decoded scalar must report OOM, not `.Tag_Mismatch`.
	{
		err := yaml.validate(src, .Yaml_1_2, {scratch = runtime.nil_allocator()})
		_, is_oom := err.(runtime.Allocator_Error)
		testing.expectf(t, is_oom, "expected OOM on >512B decoded tagged scalar with nil scratch, got: %v", err)
	}

	// B8: Building and calling `node_text` on >512 B quoted number succeeds with canonical text `"42"`.
	{
		doc, err := yaml.build(src)
		defer yaml.destroy(&doc)
		expect_nil(t, err)
		idx, p := yaml.member({&doc, nil}, yaml.ROOT, "k")
		testing.expect_value(t, p, yaml.Presence.Found)
		buf: [1024]u8
		txt, ok := yaml.node_text(&doc, idx, buf[:])
		testing.expectf(t, ok && len(txt) > 0, "node_text on >512B quoted number failed: ok=%v txt=%q", ok, txt)
		nv, nok := yaml.node_number(&doc, idx)
		testing.expectf(t, nok && nv == (yaml.Number{42, .Int}), "node_number: %v (ok=%v)", nv, nok)
	}

	// B8 (key): >512 B quoted hex number as mapping key decodes canonically for member lookup.
	{
		kb: strings.Builder
		strings.builder_init(&kb, context.temp_allocator)
		strings.write_string(&kb, "!!int \"0x")
		for _ in 0 ..< 600 { strings.write_byte(&kb, '0') }
		strings.write_string(&kb, "2a\": hit\n")
		kdoc, kerr := yaml.build(transmute([]u8)strings.to_string(kb))
		defer yaml.destroy(&kdoc)
		expect_nil(t, kerr)
		val, p := yaml.member({&kdoc, nil}, yaml.ROOT, "42")
		testing.expect_value(t, p, yaml.Presence.Found)
		buf: [16]u8
		got, gok := yaml.node_text(&kdoc, val, buf[:])
		testing.expect(t, gok && got == "hit")
	}
}

// B9: Foreign doc facts containing non-ASCII YAML-unprintable runes (C1 U+0080, BOM U+FEFF) are skipped so output validates.
@(test)
review_b9_foreign_non_printable_facts_skipped :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Build a JSON document (foreign to YAML) and attach synthetic facts with invalid C1/BOM runes.
	jdoc, jerr := json.build(transmute([]u8)string(`{"a": 1}`))
	defer json.destroy(&jdoc)
	expect_nil(t, jerr)

	// Append bad comment (`\u0080`), bad anchor (`\u0080`), and bad directive (`%FOO \ufeff`) into a cloned src.
	bad_comment := " # bad\xc2\x80"
	bad_anchor := "&anch\xc2\x80"
	bad_dir := "%FOO \xef\xbb\xbfbar"
	buf := make([dynamic]u8, context.temp_allocator)
	append(&buf, ..jdoc.src)
	c_lo := u64(len(buf)); append(&buf, ..transmute([]u8)bad_comment)
	a_lo := u64(len(buf)); append(&buf, ..transmute([]u8)bad_anchor)
	d_lo := u64(len(buf)); append(&buf, ..transmute([]u8)bad_dir)

	facts := [3]tape.Fact{
		{node = tape.ROOT, kind = .Directive, lo = d_lo, n = u32(len(bad_dir))},
		{node = tape.ROOT, kind = .Comment,   lo = c_lo, n = u32(len(bad_comment))},
		{node = tape.ROOT, kind = .Anchor,    lo = a_lo, n = u32(len(bad_anchor))},
	}
	fdoc := jdoc
	fdoc.src = buf[:]
	fdoc.facts = facts[:]
	fdoc.present = {.Directive, .Comment, .Anchor}

	out, dropped, werr := yaml.write(&fdoc, .Yaml_1_2, {indent = 2}, context.temp_allocator)
	testing.expect_value(t, werr, nil)
	testing.expectf(t, {.Directive, .Comment, .Anchor} <= dropped, "expected invalid foreign facts dropped, got %v", dropped)
	testing.expectf(t, yaml.validate(out) == nil, "output with skipped bad facts failed validation: %v\n%s", yaml.validate(out), string(out))
}

// B10: `edit.set_style` on a `<<:` merge mapping requires reflow and cleanly expands + restyles under `reflow = true`.
@(test)
review_b10_edit_set_style_on_merge_mapping :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := transmute([]u8)string("base: &b\n  x: 1\n  y: 2\nchild:\n  <<: *b\n  y: 9\n")
	doc, berr := yaml.build(src, .Yaml_Merge)
	defer yaml.destroy(&doc)
	expect_nil(t, berr)

	ov: yaml.Overlay
	testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
	defer yaml.edit_destroy(&ov)
	ch, herr := edit.handle_for_base(&ov, base_at(&doc, "child"))
	testing.expect_value(t, herr, nil)
	testing.expect_value(t, edit.set_style(&ov, ch, .Flow), nil)

	_, e_no := yaml.commit(&ov, .Yaml_Merge, {reflow = false})
	ref, is_ref := e_no.(edit.Refusal)
	testing.expectf(t, is_ref && ref.kind == .Alias_Edit_Requires_Reflow, "set_style merge no reflow: %v", e_no)

	res, e_yes := yaml.commit(&ov, .Yaml_Merge, {reflow = true})
	defer edit.destroy_commit_result(&res)
	testing.expect_value(t, e_yes, nil)
	got := string(res.bytes)
	testing.expectf(t, !strings.contains(got, "<<:") && strings.contains(got, "{"), "expected expanded flow child: %q", got)

	rebuilt, rerr := yaml.build(res.bytes, .Yaml_Merge)
	defer yaml.destroy(&rebuilt)
	expect_nil(t, rerr)
	want_doc, _ := yaml.build(transmute([]u8)string("base: {x: 1, y: 2}\nchild: {y: 9, x: 1}\n"))
	defer yaml.destroy(&want_doc)
	testing.expect(t, testkit.values_agree(t, &rebuilt, yaml.ROOT, &want_doc, yaml.ROOT, {}, "merge set_style flow"))
}

// Token writer `yaml.put` round-trip (regression coverage after merging `token_writer.odin` into `write.odin`).
@(test)
review_token_writer_put_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := transmute([]u8)string("name: stury\nlist:\n  - 1\n  - true\n  - null\n  - nested: ok\n")
	doc, err := yaml.build(src)
	defer yaml.destroy(&doc)
	expect_nil(t, err)

	w: yaml.Writer
	testing.expect_value(t, yaml.writer_start(&w, .Yaml_1_2, {indent = 2}), nil)
	defer yaml.writer_drop(&w)
	testing.expect_value(t, yaml.put(&w, &doc), nil)
	out, eerr := yaml.writer_end(&w)
	defer delete(out)
	testing.expect_value(t, eerr, nil)

	again, aerr := yaml.build(out)
	defer yaml.destroy(&again)
	expect_nil(t, aerr)
	testing.expect(t, testkit.values_agree(t, &doc, yaml.ROOT, &again, yaml.ROOT, {}, "yaml.put roundtrip"))
}

@(test)
audit_staged_alias_does_not_leak_tag_onto_sibling :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. Flow sequence with tagged alias followed by a non-numeric string must parse cleanly.
	doc1, err1 := yaml.build(transmute([]u8)string("- &x !!int \"42\"\n- [*x, \"hello\"]\n"))
	defer yaml.destroy(&doc1)
	expect_nil(t, err1)

	// 2. Flow sequence with tagged alias followed by quoted "100" must preserve "100" as String, not Number.
	doc2, err2 := yaml.build(transmute([]u8)string("- &x !!int \"42\"\n- [*x, \"100\"]\n"))
	defer yaml.destroy(&doc2)
	expect_nil(t, err2)
	r := tape.Reader{doc = &doc2}
	row1, p1 := yaml.element(r, yaml.ROOT, 1)
	testing.expect_value(t, p1, yaml.Presence.Found)
	item1, p2 := yaml.element(r, row1, 1)
	testing.expect_value(t, p2, yaml.Presence.Found)
	testing.expect_value(t, doc2.nodes[item1].kind, tape.Kind.String)

	// 3. Staged block mapping value with tagged alias must not leak tag onto following key.
	doc3, err3 := yaml.build(transmute([]u8)string("a: &x !!int \"42\"\nb:\n  *x\nc: \"hello\"\n"))
	defer yaml.destroy(&doc3)
	expect_nil(t, err3)
}

@(test)
review_flow_mapping_replace_all_keys :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Replacing all keys in a single-line flow mapping must emit the new keys (never `a: {}`).
	{
		src := transmute([]u8)string("a: {b: 1}\n")
		doc, berr := yaml.build(src)
		defer yaml.destroy(&doc)
		expect_nil(t, berr)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
		defer yaml.edit_destroy(&ov)
		ah, herr := edit.handle_for_base(&ov, base_at(&doc, "a"))
		testing.expect_value(t, herr, nil)
		testing.expect_value(t, edit.del_member(&ov, ah, "b"), nil)
		_, serr1 := edit.set_member(&ov, ah, "c", edit.val_int(1))
		testing.expect_value(t, serr1, nil)
		_, serr2 := edit.set_member(&ov, ah, "d", edit.val_int(2))
		testing.expect_value(t, serr2, nil)

		res, cerr := yaml.commit(&ov)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, string(res.bytes), "a: {c: 1, d: 2}\n")
	}

	// Multiline flow mapping replacing all keys keeps comments and emits inserted entries on lines.
	{
		src := transmute([]u8)string("a: {\n  # keep\n  b: 1\n }\n")
		doc, berr := yaml.build(src)
		defer yaml.destroy(&doc)
		expect_nil(t, berr)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
		defer yaml.edit_destroy(&ov)
		ah, herr := edit.handle_for_base(&ov, base_at(&doc, "a"))
		testing.expect_value(t, herr, nil)
		testing.expect_value(t, edit.del_member(&ov, ah, "b"), nil)
		_, serr := edit.set_member(&ov, ah, "c", edit.val_int(7))
		testing.expect_value(t, serr, nil)

		res, cerr := yaml.commit(&ov)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, "# keep") && strings.contains(got, "c: 7"), got)
		rebuilt, rerr := yaml.build(res.bytes)
		defer yaml.destroy(&rebuilt)
		expect_nil(t, rerr)
	}
}
