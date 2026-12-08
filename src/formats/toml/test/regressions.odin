// Regression tests for nil_allocator safety, partial-init / inline OOM sweeps, escaped header edits, and number respell.
package toml_tests

import "base:runtime"
import "core:mem"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:testkit"
import "stury:formats/toml"

@(test)
nil_allocator_fails_cleanly_without_crash :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string("a = 1\nb.c = { d = [1, 2] }\n[[rows]]\nname = \"x\"\nvalue = 42\n")
	nil_alloc := mem.nil_allocator()
	opts := toml.Options{scratch = nil_alloc}

	verr := toml.validate(src, .Toml_1_1, opts, nil_alloc)
	testing.expect(t, verr != nil)

	doc, berr := toml.build(src, .Toml_1_1, opts, nil_alloc)
	defer toml.destroy(&doc)
	testing.expect(t, berr != nil && len(doc.nodes) == 0)

	_, ferr := toml.find(src, {toml.Name("a")}, .Toml_1_1, {}, opts, nil_alloc)
	testing.expect(t, ferr != nil)

	d, derr := toml.demand_of({{toml.Name("a")}})
	defer toml.destroy(&d)
	testing.expect_value(t, derr, nil)
	sdoc, serr := toml.scan(src, &d, .Toml_1_1, {}, opts, nil_alloc)
	defer toml.destroy(&sdoc)
	testing.expect(t, serr != nil)

	Row :: struct {
		name:  string,
		value: i64,
	}
	Doc :: struct {
		rows: []Row,
	}
	out: Doc
	uerr := toml.unmarshal(src, &out, .Toml_1_1, {}, opts, nil_alloc)
	testing.expect(t, uerr != nil)

	r := toml.records_open(src, .Members, .Toml_1_1, opts)
	defer toml.destroy(&r)
	recs: [4]tape.Record
	n := toml.records_validate(&r, recs[:], nil_alloc)
	testing.expect(t, n == 0 && r.err != nil)

	// Build with real allocator, then write with nil_allocator.
	good_doc, gerr := toml.build(src)
	defer toml.destroy(&good_doc)
	testing.expect_value(t, gerr, nil)
	wbytes, _, werr := toml.write(&good_doc, .Toml_1_1, {}, nil_alloc)
	testing.expect(t, werr != nil && len(wbytes) == 0)
}

@(test)
oom_sweep_pieces_and_dotted_inline_write :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Pieces OOM sweep: catches partial `parser_init` leaks when `s.begun` is still false.
	pieces_src := transmute([]u8)string("title = \"demo\"\n[a.b]\nx = [1, 2, 3]\n")
	swp := testkit.sweep_failures(proc(data: rawptr, a: runtime.Allocator) {
		src := (^[]u8)(data)^
		p := toml.Pieces{last = true}
		defer toml.destroy(&p)
		_ = toml.validate(src, .Toml_1_1, {pieces = &p, scratch = a}, a)
	}, &pieces_src)
	testing.expectf(t, swp.bad == 0 && swp.refused >= 1, "pieces OOM sweep: %v", swp)

	// Dotted-key + inline container write OOM sweep: catches `put_inline` `t.dots`/`frame.outer` leak.
	dotted_src := transmute([]u8)string("a.b.c = { x = [1, 2], y = { z = \"hi\" } }\na.b.d = [3, 4]\n")
	doc, derr := toml.build(dotted_src)
	defer toml.destroy(&doc)
	testing.expect_value(t, derr, nil)

	sww := testkit.sweep_failures(proc(data: rawptr, a: runtime.Allocator) {
		d := (^tape.Document)(data)
		out, _, err := toml.write(d, .Toml_1_1, {indent = 2}, a)
		if err == nil {
			delete(out, a)
		}
	}, &doc)
	testing.expectf(t, sww.bad == 0 && sww.refused >= 1, "dotted inline write OOM sweep: %v", sww)
}

@(test)
escaped_header_edit_and_number_respell :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Exercises `normalize_toml_header_path` via `escape_at` for `\u`, `\x`, `\e`, `\"`, `\\`.
	hdr_src := transmute([]u8)string("[\"a\\u0020b\".\"c\\x21\\e\\\"\\\\\"]\nk = 1\n")
	doc, berr := toml.build(hdr_src, .Toml_1_1)
	defer toml.destroy(&doc)
	testing.expect_value(t, berr, nil)

	ov: toml.Overlay
	testing.expect_value(t, toml.edit_init(&ov, &doc), nil)
	defer toml.edit_destroy(&ov)
	p := []toml.Step{toml.Name("a b"), toml.Name("c!\x1b\"\\"), toml.Name("k")}
	_, serr := edit.set_path(&ov, p, edit.Edit_Value{kind = .Int, i = 99})
	testing.expect_value(t, serr, nil)
	res, cerr := toml.commit(&ov, toml.Spec.Toml_1_1)
	defer edit.destroy_commit_result(&res)
	testing.expect_value(t, cerr, nil)
	testing.expect_value(t, toml.validate(res.bytes, .Toml_1_1), nil)

	// Exercises `respell` (`scan_num_or_dt(..., false)`) on all TOML number forms via `find`.
	num_src := transmute([]u8)string(
		"i = 42\nneg = -7\nneg0 = -0\nf = 3.14\ne = 1e-5\nu = 1_000\np = +9\nh = 0x1a\no = 0o77\nb = 0b101\ninfv = inf\nnanv = nan\n",
	)
	Case :: struct {
		key:  string,
		kind: toml.Number_Kind,
		bits: u64,
	}
	cases := [?]Case{
		{"i", .Int, 42},
		{"neg", .Int, transmute(u64)i64(-7)},
		{"neg0", .Int, 0},
		{"u", .Int, 1000},
		{"p", .Int, 9},
		{"h", .Int, 0x1a},
		{"o", .Int, 0o77},
		{"b", .Int, 0b101},
	}
	for tc in cases {
		ans, ferr := toml.find(num_src, {toml.Name(tc.key)})
		testing.expectf(t, ferr == nil && ans.outcome == .Found, "find %s: %v", tc.key, ferr)
		num, ok := toml.node_number(toml.as(.Toml_1_1), num_src, toml.answer_node(ans))
		testing.expectf(t, ok && num.kind == tc.kind && num.bits == tc.bits, "respell %s: got %v", tc.key, num)
	}
	for k in ([?]string{"f", "e", "infv", "nanv"}) {
		ans, ferr := toml.find(num_src, {toml.Name(k)})
		testing.expectf(t, ferr == nil && ans.outcome == .Found, "find %s: %v", k, ferr)
		num, ok := toml.node_number(toml.as(.Toml_1_1), num_src, toml.answer_node(ans))
		testing.expectf(t, ok && num.kind == .Float, "respell float %s: got %v", k, num)
	}
}
