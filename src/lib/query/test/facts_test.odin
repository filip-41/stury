package query_test

import "core:strings"
import "core:testing"
import "core:time"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit/util"

@(private = "file")
fact_json :: proc(t: ^testing.T, h: ^query.Heap, v: query.Value, kind: tape.Fact_Kind, attr := "", is_attr := false, loc := #caller_location) -> string {
	f, s := query.fact_read(h, v, kind, attr, is_attr)
	testing.expect_value(t, s, query.Status.Ok, loc = loc)
	defer query.release(h, f)
	return as_json(h, f)
}

@(private = "file")
member_of :: proc(h: ^query.Heap, v: query.Value, keys: ..string) -> query.Value {
	cur := query.retain(v)
	for k in keys {
		next, _ := query.member(h, cur, k)
		query.release(h, cur)
		cur = next
	}
	return cur
}

@(test)
tags_read_as_their_number_text_or_date :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	doc, err := build_text(`{"a": @foo 1, "b": #42 "x", "c": "2026-01-02", "d": 2}`, &MOCK_BINARY, allocator = h.allocator)
	testing.expect(t, err == nil)
	c_at, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "c")
	doc.flags += {.Dates}
	doc.nodes[c_at].spelling |= tape.date_bits(.Local_Date)
	v, s := query.document_value(h, doc, true)
	testing.expect_value(t, s, query.Status.Ok)
	defer query.release(h, v)
	for c in ([?][2]string{{"a", `"foo"`}, {"b", "42"}, {"c", `"date-local"`}, {"d", "null"}}) {
		m := member_of(h, v, c[0])
		testing.expect_value(t, fact_json(t, h, m, .Tag), c[1])
		query.release(h, m)
	}
}

@(test)
styles_read_by_name :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	doc, err := build_text(`{"a": "x", "b": "y"}`, allocator = h.allocator)
	testing.expect(t, err == nil)
	a_at, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
	doc.flags += {.Styles}
	doc.nodes[a_at].spelling |= tape.text_style_bits(.Single)
	v, s := query.document_value(h, doc, true)
	testing.expect_value(t, s, query.Status.Ok)
	defer query.release(h, v)
	a, b := member_of(h, v, "a"), member_of(h, v, "b")
	defer query.release(h, a)
	defer query.release(h, b)
	testing.expect_value(t, fact_json(t, h, a, .Style), `"single"`)
	testing.expect_value(t, fact_json(t, h, b, .Style), `"plain"`)
	testing.expect_value(t, fact_json(t, h, v, .Style), `"block"`)
}

@(test)
markup_facts_read_without_the_format :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	v := read_text(t, h, `{"r": ~id="r1" ~Title="a\"b" {"a": ^svg "1", "#text": "mid", "a": "2", "b": {"c": "deep"}}}`, &MOCK_MARKUP)
	defer query.release(h, v)
	r := member_of(h, v, "r")
	defer query.release(h, r)
	testing.expect_value(t, fact_json(t, h, r, .Attribute), `{"id":"r1","Title":"a\"b"}`)
	testing.expect_value(t, fact_json(t, h, r, .Attribute, "id", true), `"r1"`)
	testing.expect_value(t, fact_json(t, h, r, .Attribute, "none", true), "null")
	testing.expect_value(t, fact_json(t, h, r, .Name), `"r"`)
	testing.expect_value(t, fact_json(t, h, r, .Content), `"1mid2deep"`)
	a := member_of(h, r, "a")
	defer query.release(h, a)
	second, _ := query.element(h, a, 1)
	defer query.release(h, second)
	first, _ := query.element(h, a, 0)
	defer query.release(h, first)
	testing.expect_value(t, fact_json(t, h, second, .Name), `"a"`)
	testing.expect_value(t, fact_json(t, h, first, .Namespace), `"http://www.w3.org/2000/svg"`)
	testing.expect_value(t, fact_json(t, h, second, .Namespace), "null")

	testing.expect_value(t, fact_json(t, h, v, .Name), "null")
}

// The value `fact_write` gives for `nv` on member `key` of overlay `root`, which it takes.
@(private = "file")
write_fact :: proc(h: ^query.Heap, root: query.Value, key: string, kind: tape.Fact_Kind, nv: query.Value) -> (query.Value, query.Status) {
	m, _ := query.member(h, root, key)
	return query.fact_write(h, m, kind, "", false, nv)
}

@(test)
tag_and_style_writes_replace_each_other_and_name_a_style :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	doc, err := build_text(`{"a": #7 1, "b": @t 2, "c": 3}`, &MOCK_BINARY, allocator = h.allocator)
	testing.expect(t, err == nil)
	root, _, st := query.overlay_from_doc(h, doc, doc_owned = true)
	testing.expect_value(t, st, query.Status.Ok)
	defer query.release(h, root)

	a, s := write_fact(h, root, "a", .Tag, query.text_borrowed("text"))
	testing.expect_value(t, s, query.Status.Ok)
	testing.expect_value(t, fact_json(t, h, a, .Tag), `"text"`)
	query.release(h, a)

	b, bs := write_fact(h, root, "b", .Tag, query.int_value(-5))
	testing.expect_value(t, bs, query.Status.Ok)
	testing.expect_value(t, fact_json(t, h, b, .Tag), "-5")
	query.release(h, b)

	c, cs := write_fact(h, root, "c", .Style, query.text_borrowed("hex"))
	testing.expect_value(t, cs, query.Status.Ok)
	testing.expect_value(t, fact_json(t, h, c, .Style), `"hex"`)
	query.release(h, c)

	_, us := write_fact(h, root, "c", .Style, query.text_borrowed("bare"))
	testing.expect_value(t, us, query.Status.Error)
	query.clear_error(h)

	big, _, _ := query.parse_number(h, "9223372036854775808")
	_, ns := write_fact(h, root, "c", .Tag, big)
	testing.expect_value(t, ns, query.Status.Error)
	query.clear_error(h)

	gone, gs := write_fact(h, root, "a", .Tag, query.NULL)
	testing.expect_value(t, gs, query.Status.Ok)
	testing.expect_value(t, fact_json(t, h, gone, .Tag), "null")
	query.release(h, gone)
}

// Names, namespaces and contents are read from the document whatever its format, for any node a key names.
@(test)
element_facts_read_with_no_format :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	doc, err := build_text(`{"r": {"a": ^svg "1", "#text": "mid", "f": true}}`, &MOCK_MARKUP, allocator = h.allocator)
	testing.expect(t, err == nil)
	doc.format = nil
	v, s := query.document_value(h, doc, true)
	testing.expect_value(t, s, query.Status.Ok)
	defer query.release(h, v)
	// Nodes 2, 4 and 8 are the values of `r`, `a` and `f`, read by index as no member lookup runs with no format.
	d := (^query.Doc_Block)(v.p)
	r, _ := query.node_at(h, d, 2)
	a, _ := query.node_at(h, d, 4)
	f, _ := query.node_at(h, d, 8)
	defer query.release(h, r)
	defer query.release(h, a)
	defer query.release(h, f)
	testing.expect_value(t, fact_json(t, h, r, .Name), `"r"`)
	testing.expect_value(t, fact_json(t, h, r, .Content), `"1midtrue"`)
	testing.expect_value(t, fact_json(t, h, a, .Namespace), `"http://www.w3.org/2000/svg"`)
	testing.expect_value(t, fact_json(t, h, f, .Name), `"f"`)

	plain := read_text(t, h, `{"k": {"x": "1"}, "e": "a\nb"}`)
	defer query.release(h, plain)
	k, e := member_of(h, plain, "k"), member_of(h, plain, "e")
	defer query.release(h, k)
	defer query.release(h, e)
	testing.expect_value(t, fact_json(t, h, k, .Name), `"k"`)
	testing.expect_value(t, fact_json(t, h, e, .Name), `"e"`)
	testing.expect_value(t, fact_json(t, h, k, .Content), `"1"`)
}

// A fact write never reads the format's name: what a format cannot spell is refused where its edits are written.
@(test)
fact_writes_do_not_depend_on_the_format_name :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	named := MOCK_MARKUP
	named.name = "xml"
	doc, err := build_text(`{"a": 1}`, &named, allocator = h.allocator)
	testing.expect(t, err == nil)
	root, _, st := query.overlay_from_doc(h, doc, doc_owned = true)
	testing.expect_value(t, st, query.Status.Ok)
	defer query.release(h, root)
	a, s := write_fact(h, root, "a", .Comment, query.text_borrowed("a--b-"))
	testing.expect_value(t, s, query.Status.Ok)
	testing.expect_value(t, fact_json(t, h, a, .Comment), `["a--b-"]`)
	query.release(h, a)
}

// A repeated attribute name reads as its first, by name and in the set of every attribute.
@(test)
a_repeated_attribute_reads_as_its_first :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	v := read_text(t, h, `{"r": ~id="1" ~id="2" "x"}`, &MOCK_MARKUP)
	defer query.release(h, v)
	r := member_of(h, v, "r")
	defer query.release(h, r)
	testing.expect_value(t, fact_json(t, h, r, .Attribute, "id", true), `"1"`)
	testing.expect_value(t, fact_json(t, h, r, .Attribute), `{"id":"1"}`)
}

// A tag number past what a number value holds is refused, not read as no tag.
@(test)
a_tag_number_past_every_number_is_refused :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	text := strings.concatenate({`{"a": #`, strings.repeat("9", 400, context.temp_allocator), ` 1}`}, context.temp_allocator)
	v := read_text(t, h, text, &MOCK_BINARY)
	defer query.release(h, v)
	a := member_of(h, v, "a")
	defer query.release(h, a)
	f, s := query.fact_read(h, a, .Tag)
	query.release(h, f)
	testing.expect_value(t, s, query.Status.Error)
	query.clear_error(h)
}

@(private = "file")
Name_Read_Bench :: struct {
	x:        Test_Heap,
	v, r, a:  query.Value,
	elements: []query.Value,
}

@(private = "file")
name_read_bench_init :: proc(t: ^testing.T, b: ^Name_Read_Bench, count: int) {
	heap_start(&b.x)
	h := &b.x.h
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, `{"r": {"a": [`)
	for i in 0 ..< count {
		if i > 0 { strings.write_string(&sb, ", ") }
		strings.write_string(&sb, `{"b": "x"}`)
	}
	strings.write_string(&sb, "]}}")
	b.v = read_text(t, h, strings.to_string(sb), &MOCK_MARKUP)
	b.r = member_of(h, b.v, "r")
	b.a = member_of(h, b.r, "a")
	b.elements = make([]query.Value, count)
	for i in 0 ..< count {
		b.elements[i], _ = query.element(h, b.a, i)
	}
}

@(private = "file")
name_read_bench_destroy :: proc(t: ^testing.T, b: ^Name_Read_Bench) {
	h := &b.x.h
	for e in b.elements { query.release(h, e) }
	delete(b.elements)
	query.release(h, b.a)
	query.release(h, b.r)
	query.release(h, b.v)
	heap_done(t, &b.x)
}

@(private = "file")
measure_name_read_pass :: proc(t: ^testing.T, b: ^Name_Read_Bench, kind: tape.Fact_Kind, reps: int, counted, has_cpu: bool) -> u64 {
	h := &b.x.h
	start, _ := util.thread_instructions()
	cpu_start, _ := util.thread_cpu_ns()
	tick := time.tick_now()
	for _ in 0 ..< reps {
		for e in b.elements {
			name, s := query.fact_read(h, e, kind)
			testing.expect_value(t, s, query.Status.Ok)
			query.release(h, name)
		}
	}
	end, _ := util.thread_instructions()
	cpu_end, _ := util.thread_cpu_ns()
	return end - start if counted else (cpu_end - cpu_start if has_cpu else u64(time.tick_since(tick)))
}

@(test)
element_names_of_a_repeated_name_grow_linearly :: proc(t: ^testing.T) {
	util.deadline(t)
	_, counted := util.thread_instructions()
	_, has_cpu := util.thread_cpu_ns()
	limit := u64(8 if counted else 12)
	runs := 3 if counted else 7
	reps := 1 if counted else 8
	small_bench, large_bench: Name_Read_Bench
	name_read_bench_init(t, &small_bench, 2_000)
	defer name_read_bench_destroy(t, &small_bench)
	name_read_bench_init(t, &large_bench, 8_000)
	defer name_read_bench_destroy(t, &large_bench)
	// Four times the elements: about 4x when each read is O(1), about 16x when it walks back over the elements before.
	// Interleave small and large passes so VM frequency shifts or host contention do not skew one size alone.
	for kind in ([?]tape.Fact_Kind{.Name, .Namespace}) {
		small := max(u64)
		large := max(u64)
		for _ in 0 ..< runs {
			small = min(small, measure_name_read_pass(t, &small_bench, kind, reps, counted, has_cpu))
			large = min(large, measure_name_read_pass(t, &large_bench, kind, reps, counted, has_cpu))
		}
		testing.expectf(t, large < small * limit, "%v: 4x elements cost %d against %d", kind, large, small)
	}
}

@(test)
fact_and_style_lists_match_their_tables :: proc(t: ^testing.T) {
	util.deadline(t)
	facts := strings.builder_make()
	defer strings.builder_destroy(&facts)
	for info in query.FACT_CATALOG {
		if strings.builder_len(facts) > 0 { strings.write_string(&facts, ", ") }
		strings.write_string(&facts, info.name)
	}
	strings.write_string(&facts, ", comment_head, head_comment, inline_comment, foot_comment")
	testing.expect_value(t, strings.to_string(facts), query.FACT_LIST)

	styles := strings.builder_make()
	defer strings.builder_destroy(&styles)
	for name, style in tape.STYLE_NAMES {
		if style == .None { continue }
		if strings.builder_len(styles) > 0 { strings.write_string(&styles, ", ") }
		strings.write_string(&styles, name)
	}
	testing.expect_value(t, strings.to_string(styles), query.STYLE_LIST)
}

@(test)
anchors_aliases_directives_instructions_and_doctypes_read_back_their_text :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	v := read_text(t, h, `%dir {"a": &anc 1, "b": *anc 2, "d": ?pi 4, "e": $html 5, "f": 6}`)
	defer query.release(h, v)
	testing.expect_value(t, fact_json(t, h, v, .Directive), `["dir"]`)
	for c in ([?]struct {
		key:  string,
		kind: tape.Fact_Kind,
		want: string,
	}{
		{"a", .Anchor, `"anc"`},
		{"b", .Alias, `"anc"`},
		{"d", .Instruction, `["pi"]`},
		{"e", .Doctype, `"html"`},
		{"f", .Anchor, "null"},
		{"f", .Alias, "null"},
		{"f", .Instruction, "null"},
		{"f", .Doctype, "null"},
		{"a", .Alias, "null"},
	}) {
		m := member_of(h, v, c.key)
		testing.expect_value(t, fact_json(t, h, m, c.kind), c.want)
		query.release(h, m)
	}
}

@(test)
a_foot_belongs_to_its_container_and_an_inline_comment_to_its_value :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	v := read_text(t, h, "{\"a\": /* head */ 1 // inline\n, \"b\": 2 !foot!}")
	defer query.release(h, v)
	a, b := member_of(h, v, "a"), member_of(h, v, "b")
	defer query.release(h, a)
	defer query.release(h, b)
	testing.expect_value(t, fact_json(t, h, a, .Comment), `["head"]`)
	testing.expect_value(t, fact_json(t, h, a, .Comment_Inline), `["inline"]`)
	testing.expect_value(t, fact_json(t, h, v, .Comment_Foot), `["foot"]`)
	testing.expect_value(t, fact_json(t, h, b, .Comment_Foot), "null")
	testing.expect_value(t, fact_json(t, h, b, .Comment), "null")
}

@(test)
fact_writes_refuse_what_a_fact_cannot_hold_with_a_reason :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	doc, err := build_text(`{"a": 1}`, &MOCK_MARKUP, allocator = h.allocator)
	testing.expect(t, err == nil)
	root, _, st := query.overlay_from_doc(h, doc, doc_owned = true)
	testing.expect_value(t, st, query.Status.Ok)
	defer query.release(h, root)

	list := read_text(t, h, `["x", 1]`)
	defer query.release(h, list)
	Case :: struct {
		kind:      tape.Fact_Kind,
		attr:      string,
		is_attr:   bool,
		nv:         query.Value,
		want:      string,
	}
	for c in ([]Case{
		{.Attribute, "id", true, query.int_value(1), "an attribute is a string or null"},
		{.Comment, "", false, query.int_value(1), "a comment is a string, an array of strings, or null"},
		{.Comment, "", false, list, "a comment is a string, an array of strings, or null"},
		{.Name, "", false, query.text_borrowed("n"), "A markup name, namespace, content, instruction, doctype, document marker or merge cannot be written"},
		{.Doctype, "", false, query.text_borrowed("n"), "A markup name, namespace, content, instruction, doctype, document marker or merge cannot be written"},
		{.Merge, "", false, query.text_borrowed("A1:B1"), "A markup name, namespace, content, instruction, doctype, document marker or merge cannot be written"},
		{.Anchor, "", false, query.int_value(1), "a tag, an anchor, an alias, a style or a formula is a string or null, and a tag may be a number"},
		{.Tag, "", false, query.TRUE, "a tag, an anchor, an alias, a style or a formula is a string or null, and a tag may be a number"},
		{.Formula, "", false, query.int_value(42), "a tag, an anchor, an alias, a style or a formula is a string or null, and a tag may be a number"},
	}) {
		m, _ := query.member(h, root, "a")
		_, s := query.fact_write(h, m, c.kind, c.attr, c.is_attr, query.retain(c.nv))
		testing.expect_value(t, s, query.Status.Error)
		e := query.take_error(h)
		testing.expect_value(t, e.kind, query.Error_Kind.Raised)
		testing.expect_value(t, query.text_of(e.a), c.want)
		query.destroy_error(h, &e)
	}

	// `.Formula` is writable on an overlay and reads back via `fact_read`.
	m_f, _ := query.member(h, root, "a")
	m_f2, fs1 := query.fact_write(h, m_f, .Formula, "", false, query.text_borrowed("=SUM(A1:A2)"))
	testing.expect_value(t, fs1, query.Status.Ok)
	defer query.release(h, m_f2)
	got_f, fs2 := query.fact_read(h, m_f2, .Formula)
	testing.expect_value(t, fs2, query.Status.Ok)
	defer query.release(h, got_f)
	testing.expect_value(t, query.text_of(got_f), "=SUM(A1:A2)")

	built, _ := query.make_object(h, 0)
	_, s := query.fact_write(h, built, .Tag, "", false, query.text_borrowed("t"))
	testing.expect_value(t, s, query.Status.Error)
	e := query.take_error(h)
	testing.expect_value(t, query.text_of(e.a), "cannot edit attribute or fact on a missing or restructured node")
	query.destroy_error(h, &e)
}

@(test)
fact_write_template_syntax_only_on_strings :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	doc, err := build_text(`{"n": 1, "s": "x", "o": {}}`, &MOCK_MARKUP, allocator = h.allocator)
	testing.expect(t, err == nil)
	root, _, st := query.overlay_from_doc(h, doc, doc_owned = true)
	testing.expect_value(t, st, query.Status.Ok)
	defer query.release(h, root)

	for name in ([]string{"n", "o"}) {
		m, _ := query.member(h, root, name)
		_, s := query.fact_write(h, m, .Template_Syntax, "", false, query.retain(query.TRUE))
		testing.expect_value(t, s, query.Status.Error)
		e := query.take_error(h)
		testing.expect_value(t, query.text_of(e.a), "template_syntax applies only to strings")
		query.destroy_error(h, &e)
	}

	ms, _ := query.member(h, root, "s")
	res, s := query.fact_write(h, ms, .Template_Syntax, "", false, query.retain(query.TRUE))
	testing.expect_value(t, s, query.Status.Ok)
	query.release(h, res)
}

@(test)
fact_names_resolve_through_the_catalogue :: proc(t: ^testing.T) {
	util.deadline(t)
	for info in query.FACT_CATALOG {
		kind, ok := query.fact_named(info.name)
		testing.expect(t, ok && kind == info.kind, info.name)
		testing.expect_value(t, query.fact_step_name(info.kind), info.name)
	}
	kind, ok := query.fact_named("comment_head")
	testing.expect(t, ok && kind == .Comment)
	kind, ok = query.fact_named("head_comment")
	testing.expect(t, ok && kind == .Comment)
	kind, ok = query.fact_named("inline_comment")
	testing.expect(t, ok && kind == .Comment_Inline)
	kind, ok = query.fact_named("foot_comment")
	testing.expect(t, ok && kind == .Comment_Foot)
	_, ok = query.fact_named("nope")
	testing.expect(t, !ok)
	style, sok := query.style_named("single")
	testing.expect(t, sok && style == .Single)
	_, sok = query.style_named("nope")
	testing.expect(t, !sok)
	testing.expect_value(t, query.fact_step_name(.Absent), "")
}

@(test)
fact_info_names_every_kind_in_the_catalogue :: proc(t: ^testing.T) {
	util.deadline(t)
	for info in query.FACT_CATALOG {
		got, ok := query.fact_info(info.kind)
		testing.expect(t, ok && got == info, info.name)
	}
	_, ok := query.fact_info(.Absent)
	testing.expect(t, !ok)
	name, _ := query.fact_info(.Name)
	testing.expect(t, name.read_only && name.class == .Property)
	comment, _ := query.fact_info(.Comment)
	testing.expect(t, !comment.read_only && comment.class == .Comment)
}

@(test)
fact_and_attribute_keys_read_back_as_path_steps :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	for info in query.FACT_CATALOG {
		key, s := query.fact_key(h, info.kind)
		testing.expect_value(t, s, query.Status.Ok)
		kind, is_attr, ok := query.fact_step(h, key)
		testing.expect(t, ok && !is_attr && kind == info.kind, info.name)
		lkind, lattr, lok := query.fact_step_literal(key)
		testing.expect(t, lok && !lattr && lkind == info.kind, info.name)
		testing.expect(t, !query.is_unknown_fact_step_literal(key))
		_, unknown := query.unknown_fact_step(h, key)
		testing.expect(t, !unknown)
		query.release(h, key)
	}

	attr, s := query.attribute_key(h, "id")
	testing.expect_value(t, s, query.Status.Ok)
	defer query.release(h, attr)
	testing.expect_value(t, as_json(h, attr), `{"fact":"attribute","name":"id"}`)
	kind, is_attr, ok := query.fact_step(h, attr)
	testing.expect(t, ok && is_attr && kind == .Attribute)
	lkind, lattr, lok := query.fact_step_literal(attr)
	testing.expect(t, lok && lattr && lkind == .Attribute)
	name, ns := query.fact_step_attr(h, attr)
	testing.expect_value(t, ns, query.Status.Ok)
	defer query.release(h, name)
	testing.expect_value(t, query.text_of(name), "id")
}

@(test)
fact_step_refuses_what_is_not_a_known_fact_step :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	for text in ([]string{
		`"comment"`,
		`{}`,
		`{"fact": 1}`,
		`{"fact": "nope"}`,
		`{"fact": "attribute"}`,
		`{"fact": "attribute", "name": 1}`,
		`{"fact": "comment", "name": "x"}`,
		`{"name": "x"}`,
		`{"fact": "comment", "a": 1, "b": 2}`,
	}) {
		key := read_text(t, h, text)
		_, _, ok := query.fact_step(h, key)
		testing.expect(t, !ok, text)
		query.release(h, key)
	}

	unknown := read_text(t, h, `{"fact": "nope"}`)
	defer query.release(h, unknown)
	name, is_unknown := query.unknown_fact_step(h, unknown)
	testing.expect(t, is_unknown)
	testing.expect_value(t, query.text_of(name), "nope")
	query.release(h, name)

	for text in ([]string{`{"fact": "comment"}`, `{"fact": 1}`, `{"fact": "nope", "x": 1}`, `"nope"`}) {
		key := read_text(t, h, text)
		name, is_unknown = query.unknown_fact_step(h, key)
		testing.expect(t, !is_unknown, text)
		query.release(h, name)
		query.release(h, key)
	}

	built, _ := query.make_object(h, 1)
	defer query.release(h, built)
	testing.expect_value(t, query.object_put(h, &built, query.text_borrowed("fact"), query.text_borrowed("nope")), query.Status.Ok)
	testing.expect(t, query.is_unknown_fact_step_literal(built))
	_, _, lok := query.fact_step_literal(built)
	testing.expect(t, !lok)
}

@(test)
validate_path_facts_refuses_unknown_names_and_a_fact_before_the_end :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	comment := read_text(t, h, `{"fact": "comment"}`)
	defer query.release(h, comment)
	nope := read_text(t, h, `{"fact": "nope"}`)
	defer query.release(h, nope)
	a := query.text_borrowed("a")

	testing.expect_value(t, query.validate_path_facts(h, nil), query.Status.Ok)
	testing.expect_value(t, query.validate_path_facts(h, {a, query.int_value(1), comment}), query.Status.Ok)
	testing.expect_value(t, query.validate_path_facts(h, {comment}), query.Status.Ok)

	testing.expect_value(t, query.validate_path_facts(h, {comment, a}), query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Raised)
	testing.expect_value(t, query.text_of(h.err.a), "A comment step must be the last step of a path")
	query.clear_error(h)

	testing.expect_value(t, query.validate_path_facts(h, {a, nope}), query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Raised)
	testing.expect_value(t, query.text_of(h.err.a), "unknown fact .@nope, the facts are " + query.FACT_LIST)
	query.clear_error(h)
}

@(test)
fact_write_comment_propagates_oom_as_memory_error :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	doc, err := build_text(`{"a": 1}`, allocator = h.allocator)
	testing.expect(t, err == nil)
	root, _, st := query.overlay_from_doc(h, doc, doc_owned = true)
	testing.expect_value(t, st, query.Status.Ok)
	defer query.release(h, root)

	// Comment array with an escaped string that must allocate when decoded by `valid_comment_value`.
	long_escaped := strings.concatenate({`["`, strings.repeat(`\n`, 64, context.temp_allocator), `"]`}, context.temp_allocator)
	comments := read_text(t, h, long_escaped)
	defer query.release(h, comments)

	a, as := query.member(h, root, "a")
	testing.expect_value(t, as, query.Status.Ok)

	// Cap heap memory right at current usage so decoding inside `valid_comment_value` hits `.Memory`.
	h.limit = h.used + 8
	defer { h.limit = 0 }
	_, ws := query.fact_write(h, a, .Comment, "", false, query.retain(comments))
	testing.expect_value(t, ws, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Memory)
	query.clear_error(h)
}

@(test)
overlay_template_syntax_read_write_and_delete :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	doc, err := build_text(`{"s": "plain", "t": "${var.x}", "n": 8080}`, allocator = h.allocator)
	testing.expect(t, err == nil)
	t_at, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "t")
	n_at, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "n")
	doc.flags += {.Templates}
	doc.nodes[t_at].spelling |= tape.SPELLING_TEMPLATE
	doc.nodes[n_at].spelling = tape.number_spelling(0, 4, 0)

	// `.Templates` alone (without `doc.present`) still marks the value as possibly having facts.
	doc_v, ds := query.document_value(h, doc, true)
	testing.expect_value(t, ds, query.Status.Ok)
	testing.expect(t, query.value_may_have_facts(doc_v))
	{
		n_v := member_of(h, doc_v, "n")
		defer query.release(h, n_v)
		testing.expect_value(t, fact_json(t, h, n_v, .Template_Syntax), "null")
	}
	query.release(h, doc_v)

	doc2, err2 := build_text(`{"s": "plain", "t": "${var.x}", "n": 8080}`, allocator = h.allocator)
	testing.expect(t, err2 == nil)
	t2_at, _ := tape.member(tape.Reader{doc = &doc2}, tape.ROOT, "t")
	n2_at, _ := tape.member(tape.Reader{doc = &doc2}, tape.ROOT, "n")
	doc2.flags += {.Templates}
	doc2.present += {.Template_Syntax}
	doc2.nodes[t2_at].spelling |= tape.SPELLING_TEMPLATE
	doc2.nodes[n2_at].spelling = tape.number_spelling(0, 4, 0)

	root, _, st := query.overlay_from_doc(h, doc2, doc_owned = true)
	testing.expect_value(t, st, query.Status.Ok)
	defer query.release(h, root)
	testing.expect(t, query.value_may_have_facts(root))

	// Base reads through overlay: plain string -> false, template string -> true, 4-digit number -> null.
	{
		s_v, t_v, n_v := member_of(h, root, "s"), member_of(h, root, "t"), member_of(h, root, "n")
		defer query.release(h, s_v)
		defer query.release(h, t_v)
		defer query.release(h, n_v)
		testing.expect_value(t, fact_json(t, h, s_v, .Template_Syntax), "false")
		testing.expect_value(t, fact_json(t, h, t_v, .Template_Syntax), "true")
		testing.expect_value(t, fact_json(t, h, n_v, .Template_Syntax), "null")
	}

	// Write true -> read true -> write false -> read false -> delete (null) -> read false on string.
	s_true, s1 := write_fact(h, root, "s", .Template_Syntax, query.retain(query.TRUE))
	testing.expect_value(t, s1, query.Status.Ok)
	testing.expect_value(t, fact_json(t, h, s_true, .Template_Syntax), "true")
	s_false, s2 := query.fact_write(h, s_true, .Template_Syntax, "", false, query.retain(query.FALSE))
	testing.expect_value(t, s2, query.Status.Ok)
	testing.expect_value(t, fact_json(t, h, s_false, .Template_Syntax), "false")
	s_del, s3 := query.fact_write(h, s_false, .Template_Syntax, "", false, query.NULL)
	testing.expect_value(t, s3, query.Status.Ok)
	testing.expect_value(t, fact_json(t, h, s_del, .Template_Syntax), "false")
	query.release(h, s_del)

	// Override a template string to false and delete (null): both read back as false.
	t_false, t1 := write_fact(h, root, "t", .Template_Syntax, query.retain(query.FALSE))
	testing.expect_value(t, t1, query.Status.Ok)
	testing.expect_value(t, fact_json(t, h, t_false, .Template_Syntax), "false")
	query.release(h, t_false)

	t_del, t2 := write_fact(h, root, "t", .Template_Syntax, query.NULL)
	testing.expect_value(t, t2, query.Status.Ok)
	testing.expect_value(t, fact_json(t, h, t_del, .Template_Syntax), "false")
	query.release(h, t_del)

	// Replaced template string inherits true; newly added string reads false until explicitly set true.
	p_t := read_text(t, h, `["t"]`)
	defer query.release(h, p_t)
	r1, rs1 := query.set_path(h, query.retain(root), p_t, query.text_borrowed("${var.y}"))
	testing.expect_value(t, rs1, query.Status.Ok)
	{
		tv := member_of(h, r1, "t")
		defer query.release(h, tv)
		testing.expect_value(t, fact_json(t, h, tv, .Template_Syntax), "true")
	}
	p_add := read_text(t, h, `["added"]`)
	defer query.release(h, p_add)
	r2, rs2 := query.set_path(h, r1, p_add, query.text_borrowed("hello"))
	testing.expect_value(t, rs2, query.Status.Ok)
	defer query.release(h, r2)
	{
		av := member_of(h, r2, "added")
		defer query.release(h, av)
		testing.expect_value(t, fact_json(t, h, av, .Template_Syntax), "false")
	}
	a_true, as1 := write_fact(h, r2, "added", .Template_Syntax, query.retain(query.TRUE))
	testing.expect_value(t, as1, query.Status.Ok)
	testing.expect_value(t, fact_json(t, h, a_true, .Template_Syntax), "true")
	query.release(h, a_true)
}
