package tape_test

import "base:runtime"
import "core:mem"
import "core:testing"
import "core:thread"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import testkit "stury:testkit/util"

// A format whose escaped scalars read as each of their bytes twice, so a decoded text is longer than its span, as a
// CBOR integer key's digits or an entity are.
@(rodata)
TWICE := tape.Format{name = "twice", decode = twice_decode, room = twice_room, number = twice_number, same_text = twice_same, key_hash = twice_hash}

twice_room :: proc "contextless" (src: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	return 2 * int(t.n)
}

twice_decode :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
	if len(buf) < 2 * int(t.n) {
		return "", false
	}
	for b, i in src[t.lo:][:t.n] {
		buf[2 * i], buf[2 * i + 1] = b, b
	}
	return string(buf[:2 * t.n]), true
}

twice_number :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	return {bits = u64(src[t.lo] - '0'), kind = .Int}
}

// Byte `i` of the text of `t`, false past its end.
twice_text :: proc "contextless" (src: []u8, t: tape.Token, i: int) -> (u8, bool) {
	if t.spelling & tape.SPELLING_DECODE == 0 {
		return src[t.lo + u64(i)] if i < int(t.n) else 0, i < int(t.n)
	}
	return src[t.lo + u64(i / 2)] if i < 2 * int(t.n) else 0, i < 2 * int(t.n)
}

twice_same :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	for i := 0; ; i += 1 {
		a, more := twice_text(src, t, i)
		b, other_more := twice_text(other, o, i)
		if more != other_more || a != b {
			return false
		}
		if !more {
			return true
		}
	}
}

twice_hash :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 {
	x := tape.text_hasher(seed)
	for i := 0; i < 2 * int(t.n); i += 1 {
		b, more := twice_text(src, t, i)
		if !more {
			break
		}
		tape.text_hash_byte(&x, b)
	}
	return tape.text_hasher_end(&x)
}

scalar :: proc(lo, n: int, kind := tape.Kind.String, role := tape.Role.Value, spelling := u16(0)) -> tape.Node {
	return {lo = u64(lo), n = u32(n), kind = kind, role = role, spelling = spelling}
}

container :: proc(lo, nodes, children: int, kind: tape.Kind, role := tape.Role.Value) -> tape.Node {
	return {lo = u64(lo), n = u32(nodes), kind = kind, role = role, spelling = u16(children)}
}

// A key whose text is longer than its span is found by its text, and its text needs the room the format gives.
@(test)
readers_take_a_decode_past_its_span :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string("ab1")
	nodes := []tape.Node{container(0, 3, 1, .Object), scalar(0, 2, role = .Key, spelling = tape.SPELLING_DECODE), scalar(2, 1, .Number)}
	doc := tape.Document{src = src, nodes = nodes, format = &TWICE}
	r := tape.Reader{&doc, nil}
	v, p := tape.member(r, tape.ROOT, "aabb")
	testing.expect(t, v == 2 && p == .Found)
	_, p = tape.member(r, tape.ROOT, "ab")
	testing.expect_value(t, p, tape.Presence.Missing)
	short: [2]u8
	_, ok := tape.node_text(&doc, 1, short[:])
	testing.expect(t, !ok)
	room := tape.text_room(&doc, 1)
	testing.expect_value(t, room, 4)
	buf: [4]u8
	text, fits := tape.node_text(&doc, 1, buf[:room])
	testing.expect(t, fits && text == "aabb")
}

// An array of unit-sized values takes its elements by place, and one with a container among them steps over it.
@(test)
readers_take_array_elements_by_place :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string("1234567")
	flat := []tape.Node{container(0, 5, 4, .Array), scalar(0, 1, .Number), scalar(1, 1, .Number), container(2, 1, 0, .Array), scalar(3, 1, .Number)}
	mixed := []tape.Node{container(0, 6, 3, .Array), scalar(0, 1, .Number), container(1, 3, 1, .Array), scalar(1, 1, .Number), scalar(2, 1, .Number), scalar(3, 1, .Number)}
	for nodes in ([][]tape.Node{flat, mixed}) {
		doc := tape.Document{src = src, nodes = nodes, format = &TWICE}
		r := tape.Reader{&doc, nil}
		count := int(nodes[0].spelling)
		want := [4]tape.Node_Index{1, 2, 3, 4} if len(nodes) == 5 else [4]tape.Node_Index{1, 2, 5, 0}
		for i in 0 ..< count {
			got, p := tape.element(r, tape.ROOT, i)
			testing.expect(t, got == want[i] && p == .Found)
			got, p = tape.element(r, tape.ROOT, i - count)
			testing.expect(t, got == want[i] && p == .Found)
		}
		_, p := tape.element(r, tape.ROOT, count)
		testing.expect_value(t, p, tape.Presence.Missing)
	}
}

// Fast unescaped member lookup covers every short-key length class (0..16), >16-byte prefix/suffix collisions,
// duplicate `.Last`/`.First` semantics, and fallback to slow decode while preserving earlier matches.
@(test)
member_fast_path_lengths_escapes_and_duplicates :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Keys exercise len 0, 1, 2, 3, 4, 7, 8, 15, 16, 17 (same 8B head & tail, different middle), plus escaped "aabb" ("ab" decoded twice) and duplicate "xy".
	keys := []string{
		"",
		"a",
		"xy",
		"abc",
		"abcd",
		"abcdefg",
		"abcdefgh",
		"0123456789abcde",
		"0123456789abcdef",
		"prefix00_middleA_suffix00",
		"prefix00_middleB_suffix00",
		"ab", // decoded as "aabb" under TWICE when SPELLING_DECODE is set
		"xy", // duplicate of index 2
	}
	src := make([dynamic]u8, context.allocator)
	defer delete(src)
	nodes := make([dynamic]tape.Node, context.allocator)
	defer delete(nodes)
	append(&nodes, container(0, 1 + 2 * len(keys), len(keys), .Object))
	val_nodes := make([]tape.Node_Index, len(keys), context.allocator)
	defer delete(val_nodes)
	for k, i in keys {
		lo := len(src)
		append(&src, ..transmute([]u8)k)
		sp := tape.SPELLING_DECODE if i == 11 else u16(0)
		append(&nodes, scalar(lo, len(k), .String, .Key, sp))
		vlo := len(src)
		append(&src, u8('0' + (i % 10)))
		val_nodes[i] = tape.Node_Index(len(nodes))
		append(&nodes, scalar(vlo, 1, .Number))
	}
	doc := tape.Document{src = src[:], nodes = nodes[:], format = &TWICE}

	idx: tape.Doc_Index
	idx.allocator = context.allocator
	defer tape.destroy_index(&idx)

	for indexed in ([]bool{false, true}) {
		r := tape.Reader{&doc, &idx if indexed else nil}
		for k, i in keys {
			if i == 2 || i == 11 || i == 12 {
				continue
			}
			v, p := tape.member(r, tape.ROOT, k, .Last)
			testing.expectf(t, p == .Found && v == val_nodes[i], "indexed=%v key=%q got=(%v,%v) want=%v", indexed, k, v, p, val_nodes[i])
		}
		// Duplicate key "xy" respects .First vs .Last even past an escaped key in between.
		v_first, p_first := tape.member(r, tape.ROOT, "xy", .First)
		testing.expect(t, p_first == .Found && v_first == val_nodes[2])
		v_last, p_last := tape.member(r, tape.ROOT, "xy", .Last)
		testing.expect(t, p_last == .Found && v_last == val_nodes[12])
		// Escaped key decodes to "aabb", not raw "ab".
		v_esc, p_esc := tape.member(r, tape.ROOT, "aabb", .Last)
		testing.expect(t, p_esc == .Found && v_esc == val_nodes[11])
		_, p_raw := tape.member(r, tape.ROOT, "ab", .Last)
		testing.expect_value(t, p_raw, tape.Presence.Missing)
		// Same-length misses in every length class.
		for miss in ([]string{"b", "xz", "abd", "abce", "abcdefh", "abcdefgi", "0123456789abcdf", "0123456789abcdeg", "prefix00_middleC_suffix00"}) {
			_, pm := tape.member(r, tape.ROOT, miss, .Last)
			testing.expect_value(t, pm, tape.Presence.Missing)
		}
	}
}

// `tape.named` yields repeated members in document order for both plain names and expanded names `{ns}local`, whose
// namespace an `xmlns:ns` attribute on the root declares.
@(test)
named_yields_plain_and_expanded_groups :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string(`p1ns:a2p3ns:a4 xmlns:ns="urn:test"`)
	decl, ok := tape.attribute_fact(tape.ROOT, 15, 8, 34)
	testing.expect(t, ok)
	facts := []tape.Fact{decl}
	nodes := []tape.Node{
		container(0, 7, 3, .Object),
		scalar(0, 1, .String, .Key), scalar(1, 1, .Number),
		scalar(2, 4, .String, .Key), scalar(6, 1, .Number),
		scalar(7, 1, .String, .Key), scalar(8, 1, .Number),
		scalar(9, 4, .String, .Key), scalar(13, 1, .Number),
	}
	nodes[0].n = u32(len(nodes))
	nodes[0].spelling = 4
	doc := tape.Document{src = src, nodes = nodes, facts = facts, present = {.Attribute, .Namespace}, format = &TWICE}
	r := tape.Reader{&doc, nil}

	// Plain name lookup via `named`.
	g, gp := tape.named(r, tape.ROOT, "p")
	testing.expect_value(t, gp, tape.Presence.Found)
	_, v1, p1 := tape.next_child(r, &g)
	_, v2, p2 := tape.next_child(r, &g)
	_, _, p3 := tape.next_child(r, &g)
	testing.expect(t, p1 == .Found && v1 == 2 && p2 == .Found && v2 == 6 && p3 == .Missing)

	// Expanded name lookup via `named`.
	ge, gep := tape.named(r, tape.ROOT, "{urn:test}a")
	testing.expect_value(t, gep, tape.Presence.Found)
	_, e1, ep1 := tape.next_child(r, &ge)
	_, e2, ep2 := tape.next_child(r, &ge)
	_, _, ep3 := tape.next_child(r, &ge)
	testing.expect(t, ep1 == .Found && e1 == 4 && ep2 == .Found && e2 == 8 && ep3 == .Missing)

	_, gm := tape.named(r, tape.ROOT, "{urn:test}missing")
	testing.expect_value(t, gm, tape.Presence.Missing)
}

// A namespace resolves through the `xmlns` and `xmlns:p` attributes around an element, the nearest first, with a
// default undeclared by an empty one and `xml` bound by definition.
@(test)
namespace_resolves_default_and_prefixed :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// <r xmlns="urn:d" xmlns:p="urn:p"><a/><p:b/><c xmlns=""><d/><xml:e/></c></r>
	text := `r a p:b c d xml:e xmlns="urn:d" xmlns:p="urn:p" xmlns=""`
	src := transmute([]u8)string(text)
	nodes := []tape.Node{
		container(0, 1, 1, .Object),
		scalar(0, 1, .String, .Key), container(0, 11, 3, .Object),
		scalar(2, 1, .String, .Key), scalar(2, 0, .Null),
		scalar(4, 3, .String, .Key), scalar(4, 0, .Null),
		scalar(8, 1, .String, .Key), container(8, 5, 2, .Object),
		scalar(10, 1, .String, .Key), scalar(10, 0, .Null),
		scalar(12, 5, .String, .Key), scalar(12, 0, .Null),
	}
	nodes[0].n = u32(len(nodes))
	d1, ok1 := tape.attribute_fact(2, 18, 5, 31)
	d2, ok2 := tape.attribute_fact(2, 32, 7, 47)
	d3, ok3 := tape.attribute_fact(8, 48, 5, 56)
	testing.expect(t, ok1 && ok2 && ok3)
	facts := []tape.Fact{d1, d2, d3}
	doc := tape.Document{src = src, nodes = nodes, facts = facts, present = {.Attribute, .Namespace}, format = &TWICE}
	Want :: struct {
		at:  tape.Node_Index,
		uri: string,
		p:   tape.Presence,
	}
	for w in ([]Want{{2, "urn:d", .Found}, {4, "urn:d", .Found}, {6, "urn:p", .Found}, {8, "", .Missing}, {10, "", .Missing}, {12, tape.XML_NAMESPACE, .Found}}) {
		uri, p := tape.namespace(&doc, w.at)
		testing.expectf(t, uri == w.uri && p == w.p, "node %d: %q %v", w.at, uri, p)
	}
	r := tape.Reader{&doc, nil}
	b, pb := tape.member(r, 2, "{urn:p}b")
	testing.expect(t, pb == .Found && b == 6)
	_, pa := tape.member(r, 2, "{urn:p}a")
	testing.expect_value(t, pa, tape.Presence.Missing)
	dn, pd := tape.member(r, 8, "{}d")
	testing.expect(t, pd == .Found && dn == 10)
	// A document that holds no `.Namespace` reads a braced name as written.
	doc.present = {.Attribute}
	_, pl := tape.member(r, 2, "{urn:p}b")
	testing.expect_value(t, pl, tape.Presence.Missing)
}

// An attribute reads back from its fact with no format: a long name, a gap and a quoted or bare value.
@(test)
attribute_reads_without_format :: proc(t: ^testing.T) {
	testkit.deadline(t)
	buf: [317]u8
	for i in 0 ..< 300 {
		buf[i] = 'a' + u8(i % 26)
	}
	copy(buf[300:], ` =  'v1' k=bare e`)
	src := buf[:]
	name := string(buf[:300])
	long, ok1 := tape.attribute_fact(1, 0, 300, 308, {.Decodes})
	bare, ok2 := tape.attribute_fact(1, 309, 1, 315)
	empty, ok3 := tape.attribute_fact(1, 316, 1, 317)
	_, wide := tape.attribute_fact(1, 0, tape.ATTRIBUTE_NAME_MAX + 1, 1 << 20)
	testing.expect(t, ok1 && ok2 && ok3 && !wide)
	doc := tape.Document{src = src}
	Want :: struct {
		f:           tape.Fact,
		name, value: string,
		decodes:     bool,
	}
	for w in ([]Want{{long, name, "v1", true}, {bare, "k", "bare", false}, {empty, "e", "", false}}) {
		k, v := tape.attribute(&doc, w.f)
		testing.expect(t, k.role == .Key && string(src[k.lo:][:k.n]) == w.name)
		testing.expect(t, string(src[v.lo:][:v.n]) == w.value)
		testing.expect_value(t, v.spelling & tape.SPELLING_DECODE != 0, w.decodes)
	}
}

// A tag number reads back from its fact: a small one from `value_at`, a negative extension type by its mark, and a
// wide one from the document's `Doc_Ext.tag_numbers`, with no format.
@(test)
tag_number_reads_from_fact :: proc(t: ^testing.T) {
	testkit.deadline(t)
	wide := [?]spell.Number{{bits = 7, kind = .Int}, {bits = max(u64), kind = .Uint}}
	ext := tape.Doc_Ext{tag_numbers = wide[:]}
	doc := tape.Document{src = transmute([]u8)string("18446744073709551615"), ext = &ext}
	Want :: struct {
		num:  spell.Number,
		back: i64,
	}
	for w in ([]Want{{{bits = 55799, kind = .Int}, 55799}, {{bits = transmute(u64)i64(-1), kind = .Int}, -1}, {{bits = u64(max(u32)), kind = .Int}, i64(max(u32))}}) {
		at, marks := tape.tag_number_marks(w.num)
		n, ok := tape.fact_number(&doc, {kind = .Tag_Number, n = 1, value_at = at, marks = marks})
		testing.expect(t, ok && n.kind == .Int && i64(n.bits) == w.back)
	}
	at, marks := tape.tag_number_marks({bits = max(u64), kind = .Uint})
	testing.expect(t, at == 0 && marks == {.Wide})
	n, ok := tape.fact_number(&doc, {kind = .Tag_Number, lo = 0, n = 20, value_at = 1, marks = marks})
	testing.expect(t, ok && n == wide[1])
	_, past := tape.fact_number(&doc, {kind = .Tag_Number, lo = 0, n = 20, value_at = 2, marks = marks})
	_, text_tag := tape.fact_number(&doc, {kind = .Tag, n = 1})
	testing.expect(t, !past && !text_tag)
}

// Styles and dates read back from a document's spelling when it is flagged so, from `.Style` facts otherwise, and as
// none when it records none.
@(test)
styles_and_dates_read_without_format :: proc(t: ^testing.T) {
	testkit.deadline(t)
	text :: proc(s: tape.Style) -> u16 { return tape.text_style_bits(s) }
	nodes := [?]tape.Node{
		{kind = .Object, n = 13, spelling = 6 | 1 << 13},
		{kind = .String, role = .Key, spelling = text(.Single)},
		{kind = .String, spelling = text(.Folded)},
		{kind = .String, role = .Key},
		{kind = .String, spelling = tape.date_bits(.Local_Time)},
		{kind = .String, role = .Key},
		{kind = .Number, spelling = tape.NUMBER_HEX},
		{kind = .String, role = .Key},
		{kind = .Number, spelling = tape.NUMBER_TEXT | text(.Double)},
		{kind = .String, role = .Key},
		{kind = .Number, spelling = tape.number_spelling(1, 3, 0)},
		{kind = .String, role = .Key},
		{kind = .Array, n = 1, spelling = 3 << 13},
	}
	doc := tape.Document{nodes = nodes[:], flags = {.Styles, .Dates}}
	want := [?]tape.Style{.Flow, .Single, .Folded, .Plain, .Plain, .Plain, .Hex, .Plain, .Double, .Plain, .Plain, .Plain, .Implicit}
	for w, i in want {
		testing.expectf(t, tape.style(&doc, tape.Node_Index(i)) == w, "node %d: %v", i, tape.style(&doc, tape.Node_Index(i)))
	}
	testing.expect_value(t, tape.date_kind(&doc, 4), tape.Date_Kind.Local_Time)
	testing.expect_value(t, tape.date_kind(&doc, 2), tape.Date_Kind.None)
	testing.expect_value(t, tape.DATE_NAMES[tape.date_kind(&doc, 4)], "time-local")
	testing.expect(t, tape.spelled_facts(&doc, 4) == {.Style, .Tag} && tape.spelled_facts(&doc, 2) == {.Style})
	testing.expect_value(t, tape.style(&doc, tape.NO_NODE), tape.Style.None)

	doc.flags = {}
	testing.expect(t, tape.style(&doc, 1) == .None && tape.date_kind(&doc, 4) == .None && tape.spelled_facts(&doc, 4) == {})
	facts := [?]tape.Fact{{node = 2, kind = .Style, value_at = u32(tape.Style.Literal)}}
	doc.facts, doc.present = facts[:], {.Style}
	testing.expect(t, tape.style(&doc, 2) == .Literal && tape.style(&doc, 1) == .None)
}

@(test)
template_syntax_ignores_numbers_and_containers :: proc(t: ^testing.T) {
	testkit.deadline(t)
	num_4 := tape.number_spelling(0, 4, 0)
	testing.expect(t, num_4 & tape.SPELLING_TEMPLATE != 0)
	nodes := [?]tape.Node{
		{kind = .Object, n = 9, spelling = 4},
		{kind = .String, role = .Key},
		{kind = .Number, spelling = num_4},
		{kind = .String, role = .Key},
		{kind = .Array, n = 1, spelling = 64},
		{kind = .String, role = .Key},
		{kind = .String, spelling = tape.SPELLING_TEMPLATE},
		{kind = .String, role = .Key},
		{kind = .String},
	}
	doc := tape.Document{nodes = nodes[:], flags = {.Templates}}
	testing.expect(t, !tape.template_syntax(&doc, 0))
	testing.expect(t, !tape.template_syntax(&doc, 2), "4-digit number must not report template syntax")
	testing.expect(t, !tape.template_syntax(&doc, 4), "64-element array must not report template syntax")
	testing.expect(t, tape.template_syntax(&doc, 6), "string with SPELLING_TEMPLATE must report template syntax")
	testing.expect(t, !tape.template_syntax(&doc, 8), "plain string must not report template syntax")
	testing.expect(t, tape.spelled_facts(&doc, 2) == {})
	testing.expect(t, tape.spelled_facts(&doc, 4) == {})
	testing.expect(t, tape.spelled_facts(&doc, 6) == {.Template_Syntax})
	testing.expect(t, tape.spelled_facts(&doc, 8) == {})
	testing.expect(t, .Templates in tape.SPELLED_FLAGS)
	testing.expect(t, .Template_Syntax in tape.SPELLED_FACTS)
}

GROUP_ELEMENTS :: 2_000

Group_Reader :: struct {
	doc:    ^tape.Document,
	wrong:  int,
}

read_group_elements :: proc(r: ^Group_Reader) {
	index := tape.Doc_Index{allocator = context.allocator}
	defer tape.destroy_index(&index)
	for _ in 0 ..< 20 {
		for at in 3 ..< 3 + GROUP_ELEMENTS {
			key, ok := tape.element_key(r.doc, tape.Node_Index(at), &index)
			_, p := tape.namespace(r.doc, tape.Node_Index(at), &index)
			if !ok || key != 1 || p != .Missing {
				r.wrong += 1
			}
		}
	}
}

// Threads that share a document each read the elements of a group through their own `Doc_Index`.
@(test)
threads_read_a_group_through_their_own_indexes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	nodes := make([]tape.Node, 3 + GROUP_ELEMENTS)
	defer delete(nodes)
	nodes[0] = container(0, len(nodes), 1, .Object)
	nodes[1] = scalar(0, 1, .String, .Key)
	nodes[2] = container(0, len(nodes) - 2, GROUP_ELEMENTS, .Array)
	for i in 3 ..< len(nodes) {
		nodes[i] = scalar(0, 1, .Number)
	}
	doc := tape.Document{src = transmute([]u8)string("a"), nodes = nodes}
	readers: [2]Group_Reader
	threads: [2]^thread.Thread
	for i in 0 ..< 2 {
		readers[i].doc = &doc
		threads[i] = thread.create_and_start_with_poly_data(&readers[i], read_group_elements)
	}
	for i in 0 ..< 2 {
		thread.join(threads[i])
		thread.destroy(threads[i])
		testing.expect_value(t, readers[i].wrong, 0)
	}
}

@(test)
member_element_and_node_text_guard_oob_indices :: proc(t: ^testing.T) {
	testkit.deadline(t)
	buf: [16]u8
	ek_nil, eok_nil := tape.element_key(nil, tape.ROOT)
	testing.expect(t, !eok_nil && ek_nil == tape.NO_NODE)

	empty := tape.Document{format = &TWICE}
	er := tape.Reader{&empty, nil}
	for at in ([?]tape.Node_Index{tape.ROOT, tape.Node_Index(1), tape.Node_Index(42), tape.NO_NODE}) {
		m, mp := tape.member(er, at, "a")
		testing.expect(t, m == tape.NO_NODE && mp == .Missing)
		e, ep := tape.element(er, at, 0)
		testing.expect(t, e == tape.NO_NODE && ep == .Missing)
		s, ok := tape.node_text(&empty, at, buf[:])
		testing.expect(t, !ok && s == "")
		ek, eok := tape.element_key(&empty, at)
		testing.expect(t, !eok && ek == tape.NO_NODE)
		_, nf_ok := tape.number_form(&empty, at)
		testing.expect(t, !nf_ok)
	}

	nodes := [3]tape.Node{
		container(0, 3, 1, .Object),
		scalar(0, 1, .String, .Key),
		scalar(1, 1, .String),
	}
	doc := tape.Document{src = transmute([]u8)string("ab"), nodes = nodes[:], format = &TWICE}
	r := tape.Reader{&doc, nil}
	for at in ([?]tape.Node_Index{tape.Node_Index(len(nodes)), tape.Node_Index(100), tape.Node_Index(max(u32) - 1), tape.NO_NODE}) {
		m, mp := tape.member(r, at, "a")
		testing.expect(t, m == tape.NO_NODE && mp == .Missing)
		e, ep := tape.element(r, at, 0)
		testing.expect(t, e == tape.NO_NODE && ep == .Missing)
		s, ok := tape.node_text(&doc, at, buf[:])
		testing.expect(t, !ok && s == "")
		ek, eok := tape.element_key(&doc, at)
		testing.expect(t, !eok && ek == tape.NO_NODE)
		_, nf_ok := tape.number_form(&doc, at)
		testing.expect(t, !nf_ok)
	}
	ek_r, eok_r := tape.element_key(&doc, tape.ROOT)
	testing.expect(t, !eok_r && ek_r == tape.NO_NODE)
	v, vp := tape.member(r, tape.ROOT, "a")
	testing.expect(t, v == 2 && vp == .Found)
	vk, vok := tape.element_key(&doc, v)
	testing.expect(t, vok && vk == tape.Node_Index(1))
	s, ok := tape.node_text(&doc, v, buf[:])
	testing.expect(t, ok && s == "b")
}

// Stepping a zero-initialized, failed, or destroyed `Children` cursor safely returns `.Missing` on any document.
@(test)
zero_and_destroyed_children_cursor_is_safe :: proc(t: ^testing.T) {
	testkit.deadline(t)
	empty := tape.Document{}
	c: tape.Children
	k, v, p := tape.next_child({&empty, nil}, &c)
	testing.expect(t, k == tape.NO_NODE && v == tape.NO_NODE && p == .Missing)

	// Scalar root (`node.n` is a byte length, not a node count).
	scalar_nodes := [1]tape.Node{scalar(0, 100, .String)}
	sdoc := tape.Document{nodes = scalar_nodes[:]}
	c = {}
	k, v, p = tape.next_child({&sdoc, nil}, &c)
	testing.expect(t, k == tape.NO_NODE && v == tape.NO_NODE && p == .Missing)

	// Container root: zero cursor and destroyed cursor both yield `.Missing`.
	nodes := [3]tape.Node{container(0, 3, 2, .Array), scalar(0, 1, .Number), scalar(1, 1, .Number)}
	doc := tape.Document{src = transmute([]u8)string("12"), nodes = nodes[:]}
	r := tape.Reader{&doc, nil}
	c = {}
	k, v, p = tape.next_child(r, &c)
	testing.expect(t, k == tape.NO_NODE && v == tape.NO_NODE && p == .Missing)

	opened, op, err := tape.children(r, tape.ROOT, context.allocator)
	testing.expect(t, err == nil && op == .Found)
	tape.destroy_children(&opened)
	k, v, p = tape.next_child(r, &opened)
	testing.expect(t, k == tape.NO_NODE && v == tape.NO_NODE && p == .Missing)
}

// `length` returns `(0, .Not_Loaded, nil)` on unknown-count partial containers, and `length`/`children` report
// `.Missing` (never `.Found`) on allocation failure; `wide_members` deduplicates exact distinct keys.
@(test)
length_children_unknown_count_oom_and_wide_dupes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Saturated partial array with no `counts` entry (`child_count == -1`).
	pnodes := [1]tape.Node{{lo = 0, n = 1, kind = .Array, spelling = tape.MAX_CHILDREN | tape.CONTAINER_PARTIAL}}
	partial := tape.Partial{}
	pdoc := tape.Document{nodes = pnodes[:], partial = &partial}
	n, lp, lerr := tape.length({&pdoc, nil}, tape.ROOT, context.allocator)
	testing.expect(t, n == 0 && lp == .Not_Loaded && lerr == nil)

	// Saturated non-partial array missing from `counts` degrades to `.Not_Loaded` in `element`.
	bad_sat := [1]tape.Node{{lo = 0, n = 1, kind = .Array, spelling = tape.MAX_CHILDREN}}
	bdoc := tape.Document{nodes = bad_sat[:]}
	en, ep := tape.element({&bdoc, nil}, tape.ROOT, 0)
	testing.expect(t, en == tape.NO_NODE && ep == .Not_Loaded)

	// Wide object with 70 members (exceeds stack `WIDE_ROOM` so `key_table` allocates) and heavy duplication (3 distinct keys).
	src := make([dynamic]u8, context.allocator)
	defer delete(src)
	nodes := make([dynamic]tape.Node, context.allocator)
	defer delete(nodes)
	total :: 70
	unique_keys := [3]string{"alpha", "beta", "gamma"}
	append(&nodes, container(0, 1 + 2 * total, total, .Object))
	for i in 0 ..< total {
		name := unique_keys[i % len(unique_keys)]
		lo := len(src)
		append(&src, ..transmute([]u8)name)
		append(&nodes, scalar(lo, len(name), .String, .Key))
		vlo := len(src)
		append(&src, u8('0' + (i % 10)))
		append(&nodes, scalar(vlo, 1, .Number))
	}
	doc := tape.Document{src = src[:], nodes = nodes[:], format = &TWICE}
	r := tape.Reader{&doc, nil}

	// OOM in `length` and `children` returns `.Missing` and a zero cursor.
	ln, lp2, err2 := tape.length(r, tape.ROOT, mem.nil_allocator())
	testing.expect(t, ln == 0 && lp2 == .Missing && err2 == .Out_Of_Memory)
	oc, ocp, oerr := tape.children(r, tape.ROOT, mem.nil_allocator())
	testing.expect(t, ocp == .Missing && oerr == .Out_Of_Memory && oc.next == 0 && oc.container == 0 && !oc.owned)
	_, _, np := tape.next_child(r, &oc)
	testing.expect_value(t, np, tape.Presence.Missing)

	// Succeeding unindexed `children` uses `wide_members` exact `n` allocation and yields the 3 distinct keys.
	ln, lp2, err2 = tape.length(r, tape.ROOT, context.allocator)
	testing.expect(t, ln == 3 && lp2 == .Found && err2 == nil)
	wc, wcp, werr := tape.children(r, tape.ROOT, context.allocator)
	testing.expect(t, wcp == .Found && werr == nil)
	defer tape.destroy_children(&wc)
	seen := 0
	for {
		_, val, step_p := tape.next_child(r, &wc, .Last)
		if step_p == .Missing {
			break
		}
		testing.expect(t, step_p == .Found && val >= tape.Node_Index(1 + 2 * (total - 3)))
		seen += 1
	}
	testing.expect_value(t, seen, 3)
}

// `alloc_exact` rejects negative sizes; zero-allocator `Doc_Index` does not fall back to `context.allocator`;
// `keys_once` respects cross-kind `clash` on wide objects; `answer` guards `max(int)`.
@(test)
doc_index_alloc_clash_and_answer_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Negative size in `alloc_exact` fails with `.Invalid_Argument` for both nil and real allocators.
	raw, err := tape.alloc_exact(-1, 1, {})
	testing.expect(t, raw == nil && err == .Invalid_Argument)
	raw, err = tape.alloc_exact(-8, 8, context.allocator, zero = true)
	testing.expect(t, raw == nil && err == .Invalid_Argument)
	// `alloc_backoff` guards bad args/overflow and short alloc/resize contracts.
	_, _, berr := tape.alloc_backoff(nil, 0, 1, 1, 0, 1, context.allocator)
	testing.expect_value(t, berr, runtime.Allocator_Error.Invalid_Argument)
	_, _, berr = tape.alloc_backoff(nil, 0, max(int) / 4 + 1, 1, 4, 4, context.allocator)
	testing.expect_value(t, berr, runtime.Allocator_Error.Out_Of_Memory)
	sra := testkit.Short_Resize_Alloc{backing = context.allocator, mode = .One_Short, sticky = true, include_resize = true}
	sraw, sgot, serr := tape.alloc_backoff(nil, 0, 4, 4, 4, 4, testkit.short_resize_allocator(&sra))
	testing.expect(t, serr == .Out_Of_Memory && sraw == nil && sgot == 0)
	base, _ := runtime.mem_alloc_non_zeroed(8, 4, context.allocator)
	rraw, rgot, rerr := tape.alloc_backoff(raw_data(base), 2, 4, 4, 4, 4, testkit.short_resize_allocator(&sra))
	testing.expect(t, rerr == .Out_Of_Memory && len(rraw) == 15 && rgot == 3)
	runtime.mem_free_bytes(rraw, context.allocator)

	// Zero-initialized `Doc_Index{}` on a partial array with 0 kept children must not fall back to `context.allocator`.
	pnodes := [1]tape.Node{{lo = 0, n = 1, kind = .Array, spelling = 32 | tape.CONTAINER_PARTIAL}}
	partial := tape.Partial{starts = []u32{0, 1}, answers = {{node = 0, outcome = .Found}}}
	pdoc := tape.Document{nodes = pnodes[:], partial = &partial}
	zero_idx: tape.Doc_Index
	saved_alloc := context.allocator
	context.allocator = mem.nil_allocator()
	en, ep := tape.element({&pdoc, &zero_idx}, tape.ROOT, 20)
	context.allocator = saved_alloc
	testing.expect(t, en == tape.NO_NODE && ep == .Not_Loaded)
	tape.destroy_index(&zero_idx)

	// `answer` guards `path == max(int)` and empty `starts` without signed overflow.
	an, ap, aok := tape.answer({&pdoc, nil}, max(int), 0)
	testing.expect(t, !aok && an == tape.NO_NODE && ap == .Missing)
	empty_partial := tape.Partial{}
	pdoc.partial = &empty_partial
	an, ap, aok = tape.answer({&pdoc, nil}, 0, 0)
	testing.expect(t, !aok && an == tape.NO_NODE && ap == .Missing)

	// Wide object (> SMALL_OBJECT) with all distinct keys including clashing `.Number` `1` and `.String` `"1"`.
	src := transmute([]u8)string("k0k1k2k3k4k5k6k7110123456789")
	nodes := make([dynamic]tape.Node, context.allocator)
	defer delete(nodes)
	append(&nodes, container(0, 1 + 20, 10, .Object))
	for i in 0 ..< 8 {
		append(&nodes, scalar(2 * i, 2, .String, .Key))
		append(&nodes, scalar(18 + i, 1, .Number))
	}
	// Key 8: `.Number` "1" -> value node 18; Key 9: `.String` "1" -> value node 20.
	append(&nodes, scalar(16, 1, .Number, .Key))
	append(&nodes, scalar(26, 1, .Number))
	append(&nodes, scalar(17, 1, .String, .Key))
	append(&nodes, scalar(27, 1, .Number))
	doc := tape.Document{src = src, nodes = nodes[:], format = &TWICE}
	idx := tape.Doc_Index{allocator = context.allocator}
	defer tape.destroy_index(&idx)
	r := tape.Reader{&doc, &idx}
	// First call populates `object_entry` with `len(members) == 10` and `clash == true`.
	vf, pf := tape.member(r, tape.ROOT, "1", .First)
	vl, pl := tape.member(r, tape.ROOT, "1", .Last)
	testing.expect(t, pf == .Found && vf == 18 && pl == .Found && vl == 20)
	// Repeated lookups must keep honoring `.Last` (not short-circuited by `keys_once`).
	vl2, pl2 := tape.member(r, tape.ROOT, "1", .Last)
	testing.expect(t, pl2 == .Found && vl2 == 20)
	// Saturated flat array O(1) fast path works both plain and with non-tabular `Doc_Ext`.
	flat_n :: int(tape.MAX_CHILDREN) + 5
	fnodes := make([]tape.Node, 1 + flat_n, context.allocator)
	defer delete(fnodes)
	fnodes[0] = {lo = 0, n = u32(len(fnodes)), kind = .Array, spelling = tape.MAX_CHILDREN}
	for i in 1 ..< len(fnodes) {
		fnodes[i] = scalar(0, 1, .Number)
	}
	counts := [1]tape.Child_Count{{node = 0, count = u32(flat_n)}}
	mext := tape.Doc_Ext{format = tape.Markup_Ext{}}
	fdoc := tape.Document{src = transmute([]u8)string("1"), nodes = fnodes, counts = counts[:]}
	got, gp := tape.element({&fdoc, nil}, tape.ROOT, flat_n - 1)
	testing.expect(t, gp == .Found && got == tape.Node_Index(flat_n))
	fdoc.ext = &mext
	got, gp = tape.element({&fdoc, nil}, tape.ROOT, flat_n - 2)
	testing.expect(t, gp == .Found && got == tape.Node_Index(flat_n - 1))
}

// `member_expanded` honors `.Last` across aliased prefixes under `Doc_Index` and propagates `.Not_Loaded`
// whenever an unresolved key precedes `.First` or follows `.Last`.
@(test)
member_expanded_aliases_and_not_loaded :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// <r xmlns:a="urn:x" xmlns:b="urn:x"><a:item>1</a:item><b:item>2</b:item></r>
	text := `a:item1b:item2 xmlns:a="urn:x" xmlns:b="urn:x"`
	src := transmute([]u8)string(text)
	nodes := [5]tape.Node{
		container(0, 5, 2, .Object),
		scalar(0, 6, .String, .Key), scalar(6, 1, .Number),
		scalar(7, 6, .String, .Key), scalar(13, 1, .Number),
	}
	da, oka := tape.attribute_fact(0, 15, 7, 30)
	db, okb := tape.attribute_fact(0, 31, 7, 46)
	testing.expect(t, oka && okb)
	facts := [2]tape.Fact{da, db}
	doc := tape.Document{src = src, nodes = nodes[:], facts = facts[:], present = {.Attribute, .Namespace}, format = &TWICE}
	idx := tape.Doc_Index{allocator = context.allocator}
	defer tape.destroy_index(&idx)
	r := tape.Reader{&doc, &idx}
	// Examine root via `length` so `Doc_Index` marks raw keys `"a:item"` and `"b:item"` unique (`keys_known_once`).
	n, lp, lerr := tape.length(r, tape.ROOT, context.allocator)
	testing.expect(t, n == 2 && lp == .Found && lerr == nil)
	vf, pf := tape.member(r, tape.ROOT, "{urn:x}item", .First)
	vl, pl := tape.member(r, tape.ROOT, "{urn:x}item", .Last)
	testing.expect(t, pf == .Found && vf == 2 && pl == .Found && vl == 4)

	// Partial doc with `xmlns:b="urn:x"` present and `xmlns:a` missing (`a:item` is `.Not_Loaded`, `b:item` is `.Found`).
	partial := tape.Partial{}
	pdoc := tape.Document{src = src, nodes = nodes[:], facts = facts[1:], present = {.Attribute, .Namespace}, partial = &partial, format = &TWICE}
	pr := tape.Reader{&pdoc, nil}
	// `a:item` (.Not_Loaded) precedes `b:item` (.Found): `.First` must return `.Not_Loaded`, `.Last` returns `b:item`.
	_, p1 := tape.member(pr, tape.ROOT, "{urn:x}item", .First)
	testing.expect_value(t, p1, tape.Presence.Not_Loaded)
	v2, p2 := tape.member(pr, tape.ROOT, "{urn:x}item", .Last)
	testing.expect(t, p2 == .Found && v2 == 4)

	// Flip: `xmlns:a="urn:x"` present and `xmlns:b` missing (`a:item` is `.Found`, `b:item` is `.Not_Loaded`).
	pdoc.facts = facts[:1]
	v3, p3 := tape.member(pr, tape.ROOT, "{urn:x}item", .First)
	testing.expect(t, p3 == .Found && v3 == 2)
	_, p4 := tape.member(pr, tape.ROOT, "{urn:x}item", .Last)
	testing.expect_value(t, p4, tape.Presence.Not_Loaded)
}

// Namespace edge cases: HTML `<xml:foo>` honors its `.Namespace` fact, `SPELLING_DECODE` keys decode in
// `expanded`/`namespace`, out-of-range `Known_Namespace` returns `.Missing`, partial grouped arrays return
// `.Not_Loaded`, and `element_key` rejects `.Key`/`#text` and caches repeated reads via `group_at`.
@(test)
namespace_html_decoded_invalid_and_element_key_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Node layout:
	// 0: root object (6 members)
	// 1,2: "xml:foo" (own `.Namespace` = .Html)
	// 3,4: "d" (SPELLING_DECODE -> "dd" under TWICE, own `.Namespace` = .Html)
	// 5,6: "bad" (own `.Namespace` = out-of-range 99)
	// 7,8: "grp" -> partial grouped array [9] (node 9 has known .Html ns, does not match urn:missing)
	// 10,11: "#text" (SPELLING_TEXT_KEY) -> "hi"
	// 12,13: "x:a" (SPELLING_DECODE -> "xx::aa" under TWICE, prefix "xx" bound by xmlns:xx on root)
	src := transmute([]u8)string(`xml:foodbadgrphix:a xmlns:xx="urn:xx"`)
	nodes := [14]tape.Node{
		container(0, 14, 6, .Object),
		scalar(0, 7, .String, .Key), scalar(0, 0, .Null),
		scalar(7, 1, .String, .Key, tape.SPELLING_DECODE), scalar(7, 0, .Null),
		scalar(8, 3, .String, .Key), scalar(8, 0, .Null),
		scalar(11, 3, .String, .Key), {lo = 11, n = 2, kind = .Array, spelling = 2 | tape.CONTAINER_PARTIAL},
		scalar(11, 0, .Null),
		scalar(14, 0, .String, .Key, tape.SPELLING_DECODE | tape.SPELLING_TEXT_KEY), scalar(14, 2, .String),
		scalar(16, 3, .String, .Key, tape.SPELLING_DECODE), scalar(16, 0, .Null),
	}
	dxx, okxx := tape.attribute_fact(0, 20, 8, 37)
	testing.expect(t, okxx)
	facts := [5]tape.Fact{
		dxx,
		{node = 2, kind = .Namespace, spelling = u16(tape.Known_Namespace.Html)},
		{node = 4, kind = .Namespace, spelling = u16(tape.Known_Namespace.Html)},
		{node = 6, kind = .Namespace, spelling = 99},
		{node = 9, kind = .Namespace, spelling = u16(tape.Known_Namespace.Html)},
	}
	doc := tape.Document{src = src, nodes = nodes[:], facts = facts[:], present = {.Attribute, .Namespace}, format = &TWICE}

	// HTML `<xml:foo>` honors its `.Namespace` fact (.Html), not XML_NAMESPACE (even with `Markup_Ext != nil`).
	uri, p := tape.namespace(&doc, 2)
	testing.expect(t, p == .Found && uri == tape.KNOWN_NAMESPACES[.Html])
	ext_m := tape.Doc_Ext{format = tape.Markup_Ext{whole = true}}
	doc.ext = &ext_m
	uri, p = tape.namespace(&doc, 2)
	testing.expect(t, p == .Found && uri == tape.KNOWN_NAMESPACES[.Html])
	doc.ext = nil

	// Without a `.Namespace` fact on node 2, `<xml:foo>` still resolves to XML_NAMESPACE.
	doc.facts = facts[2:]
	uri, p = tape.namespace(&doc, 2)
	testing.expect(t, p == .Found && uri == tape.XML_NAMESPACE)
	doc.facts = facts[:]

	// Decoded key ("d" -> "dd") matches Clark `{html}dd`, and decoded prefix ("x:a" -> "xx::aa") resolves `xmlns:xx`.
	r := tape.Reader{&doc, nil}
	dv, dp := tape.member(r, tape.ROOT, "{http://www.w3.org/1999/xhtml}dd")
	testing.expect(t, dp == .Found && dv == 4)
	uri, p = tape.namespace(&doc, 13)
	testing.expect(t, p == .Found && uri == "urn:xx")

	// Out-of-range `Known_Namespace` returns `"", .Missing` (never clamped to MathML).
	uri, p = tape.namespace(&doc, 6)
	testing.expect(t, p == .Missing && uri == "")

	// Partial grouped array whose kept element has a known non-matching namespace still returns `.Not_Loaded`.
	_, gp := tape.member(r, tape.ROOT, "{urn:missing}grp")
	testing.expect_value(t, gp, tape.Presence.Not_Loaded)

	// `element_key` rejects `.Key` nodes and `#text` values consistently with `NO_NODE, false`.
	ek, eok := tape.element_key(&doc, 1)
	testing.expect(t, !eok && ek == tape.NO_NODE)
	ek, eok = tape.element_key(&doc, 11)
	testing.expect(t, !eok && ek == tape.NO_NODE)

	// Repeated `element_key` + `namespace` on the same grouped element hits `group_at` without breaking `group_next`.
	gnodes := [5]tape.Node{
		container(0, 5, 1, .Object),
		scalar(0, 1, .String, .Key),
		container(0, 3, 2, .Array),
		scalar(0, 1, .Number),
		scalar(0, 1, .Number),
	}
	gdoc := tape.Document{src = transmute([]u8)string("a"), nodes = gnodes[:]}
	idx := tape.Doc_Index{allocator = context.allocator}
	defer tape.destroy_index(&idx)
	for at in ([2]tape.Node_Index{3, 4}) {
		k1, ok1 := tape.element_key(&gdoc, at, &idx)
		k2, ok2 := tape.element_key(&gdoc, at, &idx)
		_, np := tape.namespace(&gdoc, at, &idx)
		testing.expect(t, ok1 && ok2 && k1 == 1 && k2 == 1 && np == .Missing)
	}
}

@(test)
node_text_decode_and_small_key_clash_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// node_text / text_room handle synthetic documents with `format == nil` without nil-deref.
	nil_src := []u8{'4', '2'}
	nil_nodes := [2]tape.Node{
		{lo = 0, n = 2, kind = .Number, role = .Value},
		{lo = 0, n = 2, kind = .Number, role = .Key},
	}
	nil_doc := tape.Document{src = nil_src, nodes = nil_nodes[:]}
	s_nil, ok_nil := tape.node_text(&nil_doc, tape.Node_Index(0), nil)
	testing.expect(t, ok_nil && s_nil == "42")
	testing.expect_value(t, tape.text_room(&nil_doc, nil_nodes[0]), 0)
	_, ok_nkey := tape.node_text(&nil_doc, tape.Node_Index(1), nil)
	testing.expect(t, !ok_nkey)
	testing.expect_value(t, tape.text_room(&nil_doc, nil_nodes[1]), -1)
	nil_esc := tape.Node{lo = 0, n = 2, kind = .String, role = .Value, spelling = tape.SPELLING_DECODE}
	_, ok_esc := tape.node_text(&nil_doc, nil_esc, nil)
	testing.expect(t, !ok_esc)
	testing.expect_value(t, tape.text_room(&nil_doc, nil_esc), -1)

	// decode_text / decode_text_into under mem.nil_allocator().
	dec_fmt := tape.Format {
		room = proc "contextless" (_: []u8, _: tape.Node, _: ^tape.Format_Ext) -> int { return 32 },
		decode = proc "contextless" (_: []u8, _: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
			if len(buf) < 32 {
				return "", false
			}
			buf[0] = 'x'
			return string(buf[:1]), true
		},
	}
	dec_tok := tape.Node{lo = 0, n = 1, kind = .String, role = .Value, spelling = tape.SPELLING_DECODE}
	dec_nodes := [1]tape.Node{dec_tok}
	dec_doc := tape.Document{src = []u8{'x'}, nodes = dec_nodes[:], format = &dec_fmt}
	_, owned, dstatus := tape.decode_text(&dec_doc, dec_tok, nil, mem.nil_allocator())
	testing.expect_value(t, dstatus, tape.Text_Decode_Status.Out_Of_Memory)
	testing.expect(t, owned == nil)

	nil_scratch: [dynamic]u8
	nil_scratch.allocator = mem.nil_allocator()
	_, istatus := tape.decode_text_into(&dec_doc, dec_tok, &nil_scratch)
	testing.expect_value(t, istatus, tape.Text_Decode_Status.Out_Of_Memory)

	// small_repeats detects a numeric key colliding in text with a string key (e.g. YAML/CBOR `1` and `"1"`).
	num_str_fmt := tape.Format {
		dups = .Last,
		same_text = proc "contextless" (src: []u8, a: tape.Token, other: []u8, b: tape.Token) -> bool {
			return a.n == b.n && string(src[a.lo:][:a.n]) == string(other[b.lo:][:b.n])
		},
	}
	ns_src := transmute([]u8)string("1a1b")
	ns_nodes := [5]tape.Node {
		container(0, 5, 2, .Object),
		{lo = 0, n = 1, kind = .Number, role = .Key},
		scalar(1, 1, .String),
		{lo = 2, n = 1, kind = .String, role = .Key},
		scalar(3, 1, .String),
	}
	ns_doc := tape.Document{src = ns_src, nodes = ns_nodes[:], format = &num_str_fmt}
	ns_idx := tape.Doc_Index{allocator = context.allocator}
	defer tape.destroy_index(&ns_idx)
	ns_r := tape.Reader{doc = &ns_doc, index = &ns_idx}
	// With `.Last`, member("1") must resolve to the second value (`b` at node 4), not short-circuit on node 2.
	got_v, got_p := tape.member(ns_r, tape.ROOT, "1", .Last)
	testing.expect_value(t, got_p, tape.Presence.Found)
	testing.expect_value(t, got_v, tape.Node_Index(4))
	// And iterating children must also keep both distinct keys (Number `1` and String `"1"`).
	ch, ch_p, ch_err := tape.children(ns_r, tape.ROOT, context.allocator)
	testing.expect(t, ch_err == nil && ch_p == .Found)
	defer tape.destroy_children(&ch)
	k1, v1, p1 := tape.next_child(ns_r, &ch)
	k2, v2, p2 := tape.next_child(ns_r, &ch)
	_, _, p3 := tape.next_child(ns_r, &ch)
	testing.expect(t, p1 == .Found && k1 == 1 && v1 == 2)
	testing.expect(t, p2 == .Found && k2 == 3 && v2 == 4)
	testing.expect_value(t, p3, tape.Presence.Missing)

	// length / children / named on empty document or out-of-range node index return .Missing safely.
	empty_doc := tape.Document{}
	empty_r := tape.Reader{doc = &empty_doc}
	ln, lp, lerr := tape.length(empty_r, tape.ROOT, context.allocator)
	testing.expect(t, lerr == nil && ln == 0 && lp == .Missing)
	ech, cp, cerr := tape.children(empty_r, tape.Node_Index(5), context.allocator)
	testing.expect(t, cerr == nil && cp == .Missing)
	tape.destroy_children(&ech)
	nc, np := tape.named(empty_r, tape.ROOT, "x")
	testing.expect_value(t, np, tape.Presence.Missing)
	tape.destroy_children(&nc)

	// Doc_Index lazy table: 1st indexed container uses MRU cache without table; 2nd allocates table & preserves both.
	wide_src: [dynamic]u8
	defer delete(wide_src)
	wide_nodes: [dynamic]tape.Node
	defer delete(wide_nodes)
	append(&wide_nodes, tape.Node{kind = .Array, spelling = 2})
	obj_idxs: [2]tape.Node_Index
	for oi in 0 ..< 2 {
		obj_idxs[oi] = tape.Node_Index(len(wide_nodes))
		append(&wide_nodes, tape.Node{kind = .Object, n = 1 + 2 * 10, spelling = 10})
		for ki in 0 ..< 10 {
			klo := u64(len(wide_src))
			append(&wide_src, 'k', u8('0' + oi), '_', u8('0' + ki))
			vlo := u64(len(wide_src))
			append(&wide_src, u8('a' + ki))
			append(&wide_nodes, tape.Node{lo = klo, n = 4, kind = .String, role = .Key})
			append(&wide_nodes, tape.Node{lo = vlo, n = 1, kind = .String, role = .Value})
		}
	}
	wide_nodes[0].n = u32(len(wide_nodes))
	wfmt := tape.Format {
		dups = .Last,
		same_text = proc "contextless" (a: []u8, ta: tape.Token, b: []u8, tb: tape.Token) -> bool {
			return ta.n == tb.n && string(a[ta.lo:][:ta.n]) == string(b[tb.lo:][:tb.n])
		},
		key_hash = proc "contextless" (a: []u8, ta: tape.Token, seed: u64 = 0) -> u32 {
			return tape.text_hash(a[ta.lo:][:ta.n], seed)
		},
	}
	wdoc := tape.Document{src = wide_src[:], nodes = wide_nodes[:], format = &wfmt}
	widx := tape.Doc_Index{allocator = context.allocator}
	defer tape.destroy_index(&widx)
	wr := tape.Reader{doc = &wdoc, index = &widx}
	v0, p0 := tape.member(wr, obj_idxs[0], "k0_7")
	testing.expect(t, p0 == .Found && v0 == obj_idxs[0] + 1 + 2 * 7 + 1)
	testing.expect_value(t, len(widx.table), 0)
	_, pm := tape.member(wr, obj_idxs[0], "missing")
	testing.expect_value(t, pm, tape.Presence.Missing)
	v1b, p1b := tape.member(wr, obj_idxs[1], "k1_3")
	testing.expect(t, p1b == .Found && v1b == obj_idxs[1] + 1 + 2 * 3 + 1)
	testing.expect(t, len(widx.table) >= 16)
	v0b, p0b := tape.member(wr, obj_idxs[0], "k0_9")
	testing.expect(t, p0b == .Found && v0b == obj_idxs[0] + 1 + 2 * 9 + 1)
}

@(test)
markup_content_pure_guards :: proc(t: ^testing.T) {
	testkit.deadline(t)

	empty_doc := tape.Document{}
	s0, st0 := tape.markup_content(&empty_doc, tape.ROOT, context.allocator)
	testing.expect(t, st0 == .Ok && s0 == "")
	s1, st1 := tape.markup_content(&empty_doc, tape.NO_NODE, context.allocator)
	testing.expect(t, st1 == .Ok && s1 == "")
	s2, st2 := tape.markup_content(&empty_doc, tape.Node_Index(99), context.allocator)
	testing.expect(t, st2 == .Ok && s2 == "")

	ovf_fmt := tape.Format {
		room = proc "contextless" (_: []u8, _: tape.Node, _: ^tape.Format_Ext) -> int { return max(int) },
	}
	ovf_nodes := [3]tape.Token {
		{kind = .Object, role = .Value, n = 3},
		{lo = 0, n = 1, kind = .String, role = .Value, spelling = tape.SPELLING_DECODE},
		{lo = 0, n = 1, kind = .String, role = .Value, spelling = tape.SPELLING_DECODE},
	}
	ovf_src := []u8{'x'}
	ovf_doc := tape.Document{src = ovf_src, nodes = ovf_nodes[:], format = &ovf_fmt}
	s_ovf, st_ovf := tape.markup_content(&ovf_doc, tape.ROOT, context.allocator)
	testing.expect(t, st_ovf == .Out_Of_Memory && s_ovf == "")

	fail_fmt := tape.Format {
		room = proc "contextless" (_: []u8, _: tape.Node, _: ^tape.Format_Ext) -> int { return 4 },
		decode = proc "contextless" (_: []u8, _: tape.Node, _: []u8, _: ^tape.Format_Ext) -> (string, bool) { return "", false },
	}
	fail_nodes := [1]tape.Token {
		{lo = 0, n = 1, kind = .String, role = .Value, spelling = tape.SPELLING_DECODE},
	}
	fail_doc := tape.Document{src = ovf_src, nodes = fail_nodes[:], format = &fail_fmt}
	s_fail, st_fail := tape.markup_content(&fail_doc, tape.ROOT, context.allocator)
	testing.expect(t, st_fail == .Undecodable && s_fail == "")
	bin_bool_fmt := tape.Format{caps = {.Binary}}
	bin_bool_nodes := [1]tape.Node{{lo = 0, n = 1, kind = .True, role = .Value}}
	bin_bool_doc := tape.Document{src = []u8{0xF5}, nodes = bin_bool_nodes[:], format = &bin_bool_fmt}
	bb_s, bb_st := tape.markup_content(&bin_bool_doc, tape.ROOT, context.allocator)
	testing.expect(t, bb_st == .Ok && bb_s == "true")
	delete(bb_s, context.allocator)
}

@(test)
spelling_budget_attribute_facts_and_namespace_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// attribute propagates format bits to name when Name_Decodes is set, guards EOF unclosed quote, and handles DTD defaults.
	src := transmute([]u8)string(`VIEWBOX="0 0" a="xy x CDATA "def"`)
	doc := tape.Document{src = src}
	f_foreign := tape.Fact{lo = 0, n = 13, spelling = 7, kind = .Attribute, marks = transmute(tape.Fact_Marks)(transmute(u8)tape.Fact_Marks{.Name_Decodes} | u8(1 << 4))}
	n1, v1 := tape.attribute(&doc, f_foreign)
	testing.expect_value(t, n1.spelling, tape.SPELLING_DECODE | (u16(1 << 4) << 8))
	testing.expect_value(t, string(src[v1.lo:][:v1.n]), "0 0")

	f_eof := tape.Fact{lo = 14, n = 5, spelling = 1, kind = .Attribute}
	_, v2 := tape.attribute(&doc, f_eof)
	testing.expect_value(t, string(src[v2.lo:][:v2.n]), "xy")

	f_dtd := tape.Fact{lo = 20, n = 13, spelling = 1, kind = .Attribute}
	n3, v3 := tape.attribute(&doc, f_dtd)
	testing.expect_value(t, string(src[n3.lo:][:n3.n]), "x")
	testing.expect_value(t, string(src[v3.lo:][:v3.n]), "def")

	// namespace on nil doc returns cleanly; ROOT returns .Not_Loaded for partial docs without whole Markup_Ext, .Missing otherwise.
	ns_u, ns_p := tape.namespace(nil, tape.Node_Index(1))
	testing.expect(t, ns_u == "" && ns_p == .Missing)
	partial := tape.Partial{}
	pdoc := tape.Document{partial = &partial}
	_, p := tape.namespace(&pdoc, tape.ROOT)
	testing.expect_value(t, p, tape.Presence.Not_Loaded)
	ext := tape.Doc_Ext{format = tape.Markup_Ext{whole = true}}
	pdoc.ext = &ext
	_, p = tape.namespace(&pdoc, tape.ROOT)
	testing.expect_value(t, p, tape.Presence.Missing)

	// Fact guards: attribute_fact u64 wrap, tag_number_fact u64 wrap, style out-of-range value_at.
	_, aok2 := tape.attribute_fact(tape.ROOT, 0, 1, u64(max(u32)) + 1)
	testing.expect(t, !aok2)
	dummy_fmt := tape.Format{}
	wrapped_f := tape.tag_number_fact([]u8{1, 2}, &dummy_fmt, tape.Fact{lo = max(u64), n = 1, kind = .Tag_Number})
	testing.expect_value(t, wrapped_f.value_at, u32(0))
	dummy_nodes := [1]tape.Node{{lo = 0, n = 1, kind = .String, role = .Value}}
	bad_style_facts := [1]tape.Fact{{node = tape.ROOT, kind = .Style, value_at = 999}}
	bad_style_doc := tape.Document{nodes = dummy_nodes[:], facts = bad_style_facts[:], present = {.Style}}
	testing.expect_value(t, tape.style(&bad_style_doc, tape.ROOT), tape.Style.None)
}

@(test)
token_fact_and_read_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// `is_text_key` & `is_doc_text_key`: bit-11 collision with `.Number` keys and `.Styles` (YAML/TOML) keys.
	num_key := tape.Token{kind = .Number, role = .Key, spelling = tape.number_spelling(0, 1, 4)} // 4 << 9 == 1 << 11
	testing.expect(t, !tape.is_text_key(num_key))
	str_key := tape.Token{kind = .String, role = .Key, spelling = tape.text_style_bits(.Single)} // 1 << 11 == SPELLING_TEXT_KEY
	testing.expect(t, tape.is_text_key(str_key))
	styled_doc := tape.Document{flags = {.Styles}}
	testing.expect(t, !tape.is_doc_text_key(&styled_doc, str_key))
	non_markup_doc := tape.Document{format = &TWICE}
	testing.expect(t, !tape.is_doc_text_key(&non_markup_doc, str_key))
	markup_fmt := tape.Format{name = "markup", facts = {.Attribute}}
	markup_doc := tape.Document{format = &markup_fmt}
	testing.expect(t, tape.is_doc_text_key(&markup_doc, str_key))
	plain_doc := tape.Document{}
	testing.expect(t, tape.is_doc_text_key(&plain_doc, str_key))
	testing.expect(t, !tape.is_doc_text_key(nil, str_key))

	// `key_word` bijection past `max(u32)`, `number_spelling` kind mask.
	testing.expect(t, tape.key_word(3) != tape.key_word((u64(1) << 32) | 3))
	testing.expect(t, tape.key_word(3) != tape.key_word((u64(0x105) << 32) | 3))
	testing.expect_value(t, tape.number_spelling(0xFF, 2, 3), tape.number_spelling(0xF, 2, 3))

	// `attribute_fact`, `attribute_token`, `attribute` bounds / `.Held` miss, `fact_number(nil)`.
	_, af_bad := tape.attribute_fact(0, 0, 10, 5)
	testing.expect(t, !af_bad)
	_, at_neg := tape.attribute_token(0, 5, -1)
	testing.expect(t, !at_neg)
	_, at_oob := tape.attribute_token(0, 5, 10)
	testing.expect(t, !at_oob)
	held_empty := tape.Document{flags = {.Held}}
	an, av := tape.attribute(&held_empty, {lo = 0, n = 5, spelling = 3, kind = .Attribute})
	testing.expect(t, an.n == 0 && av.n == 0)
	_, fn_nil := tape.fact_number(nil, {kind = .Tag_Number, marks = {.Wide}})
	testing.expect(t, !fn_nil)

	// `number_form` zeroes digit/exp/point fields when `NUMBER_TEXT` is set (e.g. quoted YAML number with `TEXT_STYLE`).
	qnum_nodes := [1]tape.Node{{kind = .Number, role = .Value, spelling = tape.NUMBER_TEXT | tape.text_style_bits(.Double)}}
	qnum_doc := tape.Document{nodes = qnum_nodes[:], flags = {.Styles}}
	nf, nf_ok := tape.number_form(&qnum_doc, 0)
	testing.expect(t, nf_ok && nf == {kind = u8(tape.NUMBER_TEXT)})

	// `markup_content` decodes `.Binary` `.Number` nodes instead of copying raw wire bytes.
	bin_dec_fmt := tape.Format{
		name = "bin-num",
		caps = {.Binary},
		room = proc "contextless" (_: []u8, _: tape.Node, _: ^tape.Format_Ext) -> int { return 8 },
		decode = proc "contextless" (s: []u8, tok: tape.Node, b: []u8, _: ^tape.Format_Ext) -> (string, bool) {
			if len(b) < 2 || tok.n != 1 || s[tok.lo] != 0x2A {
				return "", false
			}
			b[0], b[1] = '4', '2'
			return string(b[:2]), true
		},
	}
	bin_nodes := [1]tape.Node{{lo = 0, n = 1, kind = .Number, role = .Value}}
	bin_doc := tape.Document{src = []u8{0x2A}, nodes = bin_nodes[:], format = &bin_dec_fmt}
	mc, mc_st := tape.markup_content(&bin_doc, 0, alloc)
	testing.expect(t, mc_st == .Ok && mc == "42")
	delete(mc, alloc)

	// Cold readers on empty `Document{}`, nil format, and `.Held` with `ext == nil`.
	empty_doc := tape.Document{}
	buf: [16]u8
	testing.expect_value(t, tape.text_room(&empty_doc, tape.ROOT), 0)
	_, nf_e := tape.number_form(&empty_doc, tape.NO_NODE)
	testing.expect(t, !nf_e)

	held_nodes := [2]tape.Node{scalar(4, 2, .String), scalar(4, 1, .Number)}
	held_doc := tape.Document{nodes = held_nodes[:], flags = {.Held}, format = &TWICE}
	_, ht_ok := tape.node_text(&held_doc, 0, buf[:])
	testing.expect(t, !ht_ok)
	_, hn_ok := tape.node_number(&held_doc, 1)
	testing.expect(t, !hn_ok)

	// `shrink_string` fallback under a sized non-resizing allocator frees exact bytes allocated.
	nr := testkit.Sized_Alloc{backing = alloc, no_resize = true}
	nr_alloc := testkit.sized_allocator(&nr)
	mc_nr, mc_nr_st := tape.markup_content(&bin_doc, 0, nr_alloc)
	testing.expect(t, mc_nr_st == .Ok && mc_nr == "42")
	delete(mc_nr, nr_alloc)
	testing.expect_value(t, nr.held, 0)

	// Sparse partial array (even indices 0,2,...,38 out of 48) exercises binary search in `kept_lookup`.
	snodes := make([]tape.Node, 21, alloc)
	defer delete(snodes, alloc)
	snodes[0] = {lo = 0, n = 21, kind = .Array, spelling = 48 | tape.CONTAINER_PARTIAL}
	kept := make(type_of(tape.Partial{}.kept), 20, alloc)
	defer delete(kept, alloc)
	for i in 0 ..< 20 {
		snodes[1 + i] = scalar(0, 1, .Number)
		kept[i] = {index = u32(i * 2), node = tape.Node_Index(1 + i)}
	}
	spartial := tape.Partial{starts = []u32{0}, kept = kept}
	sdoc := tape.Document{src = transmute([]u8)string("0"), nodes = snodes, partial = &spartial}
	sidx := tape.Doc_Index{allocator = alloc}
	defer tape.destroy_index(&sidx)
	for indexed in ([]bool{false, true}) {
		sr := tape.Reader{&sdoc, &sidx if indexed else nil}
		for i in 0 ..< 48 {
			_, ep := tape.element(sr, tape.ROOT, i)
			testing.expect_value(t, ep, tape.Presence.Found if (i < 40 && i % 2 == 0) else tape.Presence.Not_Loaded)
		}
	}
}
