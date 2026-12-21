// HTML5 records framing: `.Concatenated` (whole text record) and `.Members` (container members in document order, including path navigation and pieces).
package html_tests

import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:formats/html"
import "stury:lib/core/tape"
import "stury:testkit"

@(private = "file")
RECORD_TEXT :: "<!doctype html><!-- lead --><p>1<p>2</p><table><td>x</table>\n<!-- tail -->"

@(test)
every_record_form_reads_a_text :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	src := transmute([]u8)string(RECORD_TEXT)
	path := []tape.Step{tape.Name("html"), tape.Name("body"), tape.Name("table"), tape.Name("tbody"), tape.Name("tr"), tape.Name("td")}
	testkit.markup_expect_every_record_form(t, html.reads(.Html), html.as(.Html), src, path, "x")
}

@(test)
a_record_is_the_rest_of_the_input :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	big := strings.builder_make(context.temp_allocator)
	strings.write_string(&big, "<!DOCTYPE html><ul>")
	for i in 0 ..< 10000 {
		fmt.sbprintf(&big, "<li id=%d>t", i)
	}
	strings.write_string(&big, "</ul>")
	testkit.markup_expect_record_rest_of_input(t, {
		reads         = html.reads(.Html),
		doc_format    = html.as(.Html),
		pos_format    = html.as(.Fragment),
		pos_src       = transmute([]u8)string("<p>1</p><div>2</div>"),
		pos_offset    = 8,
		pos_path      = {tape.Name("div")},
		pos_want_text = "2",
		bad_src       = transmute([]u8)string("<meta charset=latin2><p>caf\xe9"),
		bad_code      = "encoding",
		bad_at        = 14,
		big_src       = transmute([]u8)strings.to_string(big),
	})
}

@(test)
records_refuse_options_they_cannot_take :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string("<a/>")
	testkit.markup_expect_records_bad_options(
		t, html.reads(.Html), html.as(.Html), html.as(.Fragment), src,
		{.Lines, .Seq, .Elements},
		{{tape.Name("a"), tape.All{}}},
	)
	out: [1]tape.Record
	p := tape.Pieces{last = true}
	pieces_members := html.records_open(src, .Members, .Fragment, {pieces = &p})
	testing.expect(t, html.records_validate(&pieces_members, out[:]) == 0 && pieces_members.err == tape.Error(tape.Bad_Option{"pieces"}))
}

@(private = "file")
member_lines :: proc(src: string, spec := html.Spec.Fragment, opts := html.Options{}, path: []tape.Step = nil) -> string {
	return testkit.markup_member_lines(html.reads(spec), html.as(spec), src, opts, path)
}

@(test)
members_are_container_records :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	src := "<ul><li>a<li>b <i>c</i><li><p>d</ul>"
	testing.expect_value(
		t,
		member_lines(src, .Fragment, {}, {tape.Name("ul")}),
		"8-9 li a\n9-23 li {:b ,i:c}\n23-31 li {p:d}\nend ",
	)
	testing.expect_value(
		t,
		member_lines("<div><a>1</a>tail<b>2</b></div>", .Fragment, {}, {tape.Name("div")}),
		"8-9 a 1\n13-17 #text tail\n20-21 b 2\nend ",
	)
	testing.expect_value(t, member_lines("<div>only text</div>", .Fragment, {}, {tape.Name("div")}), "5-14 #text only text\nend ")
	testing.expect_value(t, member_lines("<div></div>", .Fragment, {}, {tape.Name("div")}), "end ")
	testing.expect_value(t, member_lines("<div></div>", .Fragment, {}, {tape.Name("none")}), "end ")
	// Whole document records yield `html`, or navigate down `.html.body.ul`.
	testing.expect_value(
		t,
		member_lines("<!doctype html><ul><li>a<li>b</ul>", .Html, {}, {tape.Name("html"), tape.Name("body"), tape.Name("ul")}),
		"23-24 li a\n28-29 li b\nend ",
	)
}

@(test)
members_budget_memory_lives_across_batches :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	src := transmute([]u8)string("<ul><li>one</li><li>two</li><li>three</li><li>four</li><li>five</li></ul>")
	demand, derr := tape.demand_of({{}}, nil, nil, false, context.temp_allocator)
	testing.expect_value(t, derr, nil)

	// Open `.Members` with explicit `budget.memory` and read in multiple batches so `r.held.allocator` outlives batch calls.
	r := html.records_open(src, .Members, .Fragment, {budget = {memory = 1 << 20}}, {tape.Name("ul")})
	defer tape.destroy_records(&r)

	total := 0
	for {
		out: [2]tape.Record
		docs: [2]tape.Document
		n := html.records_scan(&r, &demand, out[:], docs[:], {}, context.temp_allocator)
		for k in 0 ..< n {
			testing.expect_value(t, out[k].err, nil)
			total += 1
		}
		if n < len(out) {
			break
		}
	}
	testing.expect_value(t, r.err, nil)
	testing.expect_value(t, total, 5)

	// Tight memory budget in `.Members` returns `Exceeded{.Memory}` cleanly without panicking.
	tight := html.records_open(src, .Members, .Fragment, {budget = {memory = 128}}, {tape.Name("ul")})
	defer tape.destroy_records(&tight)
	tout: [2]tape.Record
	testing.expect_value(t, html.records_validate(&tight, tout[:]), 0)
	te, is_ex := tight.err.(tape.Exceeded)
	testing.expect(t, is_ex && te.kind == .Memory)
}

@(test)
members_path_duplicate_policies :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	dup_src := "<div><a>1</a></div><div><b>2</b></div>"
	path := []tape.Step{tape.Name("div")}
	// Default `.Group` yields members of every matching element in document order.
	testing.expect_value(t, member_lines(dup_src, .Fragment, {}, path), "8-9 a 1\n27-28 b 2\nend ")
	// `.First` yields only the first matching element's members.
	testing.expect_value(t, member_lines(dup_src, .Fragment, {dups = .First}, path), "8-9 a 1\nend ")
	// `.Last` yields the first matching element's members and ends with `.Duplicate_Key` at the repeat.
	r := html.records_open(transmute([]u8)dup_src, .Members, .Fragment, {dups = .Last}, path)
	defer tape.destroy_records(&r)
	out: [4]tape.Record
	n := html.records_next(&r, out[:])
	testing.expect_value(t, n, 1)
	testing.expect_value(t, out[0].err, nil)
	f, is_fault := r.err.(tape.Fault)
	testing.expectf(t, is_fault && f.kind == .Duplicate_Key, "expected Duplicate_Key under .Last, got %v", r.err)
}

@(test)
records_members_preserve_attribute_marks :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := transmute([]u8)string(`<wrap><svg VIEWBOX="0 0 1 1" data-x="a&amp;b"><rect/></svg></wrap>`)
	path := [1]tape.Step{tape.Name("wrap")}
	r := html.records_open(src, .Members, .Fragment, {}, path[:])
	defer tape.destroy(&r)

	demand, derr := tape.demand_of({{}}, facts = true, allocator = context.temp_allocator)
	testing.expect_value(t, derr, nil)
	recs: [4]tape.Record
	docs: [4]tape.Document
	n := html.records_scan(&r, &demand, recs[:], docs[:], {}, context.temp_allocator)
	testing.expect_value(t, n, 1)
	if n == 1 {
		testing.expect_value(t, recs[0].err, nil)
		attrs := testkit.attributes_of(&docs[0], tape.ROOT)
		testing.expect_value(t, len(attrs), 2)
		if len(attrs) == 2 {
			testing.expect_value(t, attrs[0].name, "viewBox")
			testing.expect_value(t, attrs[0].value, "0 0 1 1")
			testing.expect_value(t, attrs[1].name, "data-x")
			testing.expect_value(t, attrs[1].value, "a&b")
		}
	}

	// Deep nesting past 1024 inside kept `.Members` grows inner hook levels (G034-F01).
	deep_src := transmute([]u8)strings.concatenate({"<wrap>", strings.repeat("<span>", 1100, context.temp_allocator), strings.repeat("</span>", 1100, context.temp_allocator), "</wrap>"}, context.temp_allocator)
	dr := html.records_open(deep_src, .Members, .Fragment, {budget = {depth = 2048}}, path[:])
	defer tape.destroy(&dr)
	d_rec: [1]tape.Record
	d_doc: [1]tape.Document
	testing.expect_value(t, html.records_scan(&dr, &demand, d_rec[:], d_doc[:], {}, context.temp_allocator), 1)
	defer tape.destroy(&d_doc[0])
	testing.expect(t, dr.err == nil && d_rec[0].err == nil)
}
