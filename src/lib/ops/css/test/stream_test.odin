package css_test

import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/ops/css"
import "stury:testkit/util"

@(test)
css_match_stream_bounded_backtracking :: proc(t: ^testing.T) {
	util.deadline(t)

	// 40 nested `<div>` elements with pathological descendant and alternating child/descendant chains.
	stack: [40]css.Stream_Element
	for i in 0 ..< len(stack) {
		stack[i] = {tag = "div", index = 1, of_type = 1}
	}

	sel_chain, err1 := css.compile("span div div div div div div div div div div div div div div div")
	testing.expect(t, err1 == nil)
	defer css.destroy(&sel_chain)
	testing.expect(t, !css.match_stream(&sel_chain, stack[:]))

	sel_alt, err2 := css.compile("span > div div > div div > div div > div div > div div > div")
	testing.expect(t, err2 == nil)
	defer css.destroy(&sel_alt)
	testing.expect(t, !css.match_stream(&sel_alt, stack[:]))

	// Matching stack still succeeds accurately.
	stack[0].tag = "span"
	testing.expect(t, css.match_stream(&sel_chain, stack[:]))
	testing.expect(t, css.match_stream(&sel_alt, stack[:]))

	// Namespace selectors are rejected as non-streamable and never match in `match_stream`.
	for ns_sel in ([?]string{"|div", "html|div", "[|id]", "[p|id]"}) {
		s, e := css.compile(ns_sel)
		testing.expect(t, e == nil && !css.is_streamable(&s) && !css.match_stream(&s, stack[:1]))
		css.destroy(&s)
	}
	// `:root` matches a lone first top-level element, not a second top-level sibling.
	s_root, _ := css.compile(":root")
	s_root_adj, _ := css.compile(":root + b")
	defer css.destroy(&s_root)
	defer css.destroy(&s_root_adj)
	single := [?]css.Stream_Element{{tag = "a", index = 1}}
	second := [?]css.Stream_Element{{tag = "b", index = 2, prev_siblings = {{tag = "a", index = 1}}}}
	testing.expect(t, css.match_stream(&s_root, single[:]) && !css.match_stream(&s_root, second[:]) && !css.match_stream(&s_root_adj, second[:]))
}

@(test)
css_match_stream_not_fails_closed_on_step_exhaustion :: proc(t: ^testing.T) {
	util.deadline(t)

	// Deep homogeneous stack causes the first `:not(...)` branch to exhaust the step budget
	// before reaching the second branch (`div`); `:not(...)` must fail closed (`false`).
	stack: [40]css.Stream_Element
	for i in 0 ..< len(stack) {
		stack[i] = {tag = "div", index = 1, of_type = 1}
	}

	sel_not, err := css.compile(":not(span > div div > div div > div div > div div > div div > div, div)")
	testing.expect(t, err == nil)
	defer css.destroy(&sel_not)
	testing.expect(t, !css.match_stream(&sel_not, stack[:]))

	// Without step exhaustion, `:not(...)` over a non-matching branch matches as expected.
	sel_ok, err2 := css.compile(":not(span > div)")
	testing.expect(t, err2 == nil)
	defer css.destroy(&sel_ok)
	testing.expect(t, css.match_stream(&sel_ok, stack[:4]))
}

@(test)
css_checked_disabled_contains :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)

	// :checked and :disabled are streamable; :contains is non-streamable.
	for sp in ([?]string{":checked", ":disabled"}) {
		s, e := css.compile(sp)
		testing.expect(t, e == nil && css.is_streamable(&s))
		css.destroy(&s)
	}
	sc, e_c := css.compile(`p:contains("hello" i)`)
	testing.expect(t, e_c == nil && !css.is_streamable(&sc))
	css.destroy(&sc)
	// Invalid :contains syntax fails to compile.
	_, e_bad1 := css.compile(`p:contains()`)
	testing.expect(t, e_bad1 != nil)
	_, e_bad2 := css.compile(`p:contains(unquoted)`)
	testing.expect(t, e_bad2 != nil)

	// Stream matching for :checked and :disabled (including disabled fieldset outside first legend).
	s_chk, _ := css.compile(":checked")
	defer css.destroy(&s_chk)
	s_dis, _ := css.compile(":disabled")
	defer css.destroy(&s_dis)

	chk_cb := [?]css.Stream_Element{{tag = "input", attrs = {{name = "type", value = "CHECKBOX"}, {name = "checked", value = ""}}}}
	chk_rd := [?]css.Stream_Element{{tag = "input", attrs = {{name = "type", value = "radio"}, {name = "checked", value = "checked"}}}}
	chk_tx := [?]css.Stream_Element{{tag = "input", attrs = {{name = "type", value = "text"}, {name = "checked", value = ""}}}}
	chk_def := [?]css.Stream_Element{{tag = "input", attrs = {{name = "checked", value = ""}}}}
	chk_opt := [?]css.Stream_Element{{tag = "option", attrs = {{name = "selected", value = ""}}}}
	testing.expect(t, css.match_stream(&s_chk, chk_cb[:]))
	testing.expect(t, css.match_stream(&s_chk, chk_rd[:]))
	testing.expect(t, !css.match_stream(&s_chk, chk_tx[:]))
	testing.expect(t, !css.match_stream(&s_chk, chk_def[:]))
	testing.expect(t, css.match_stream(&s_chk, chk_opt[:]))

	// <fieldset disabled><legend><input></legend><legend><input></legend><input></fieldset>
	in_first_legend := [?]css.Stream_Element{
		{tag = "fieldset", attrs = {{name = "disabled", value = ""}}, index = 1},
		{tag = "legend", index = 1},
		{tag = "input", index = 1},
	}
	in_second_legend := [?]css.Stream_Element{
		{tag = "fieldset", attrs = {{name = "disabled", value = ""}}, index = 1},
		{tag = "legend", index = 2, prev_siblings = {{tag = "legend", index = 1}}},
		{tag = "input", index = 1},
	}
	outside_legend := [?]css.Stream_Element{
		{tag = "fieldset", attrs = {{name = "disabled", value = ""}}, index = 1},
		{tag = "button", index = 2, prev_siblings = {{tag = "legend", index = 1}}},
	}
	opt_in_dis_grp := [?]css.Stream_Element{
		{tag = "optgroup", attrs = {{name = "disabled", value = ""}}, index = 1},
		{tag = "option", index = 1},
	}
	testing.expect(t, !css.match_stream(&s_dis, in_first_legend[:]))
	testing.expect(t, css.match_stream(&s_dis, in_second_legend[:]))
	testing.expect(t, css.match_stream(&s_dis, outside_legend[:]))
	testing.expect(t, css.match_stream(&s_dis, opt_in_dis_grp[:]))

	// DOM matching for :checked, :disabled, and :contains("..." [i]) including cross-element spans.
	doc := mock_parse(`<form><fieldset disabled="disabled"><legend><input id="l1" type="checkbox" checked="checked"/></legend><legend><input id="l2" type="radio" checked="checked"/></legend><button id="b1">Go</button><input id="t1" type="text" checked="checked"/><select><optgroup disabled="disabled"><option id="o1" selected="selected">A</option></optgroup><option id="o2">B</option></select></fieldset><p id="p1">Hello <b>world</b>!</p><p id="p2">Exact</p></form>`)
	defer mock_doc_destroy(&doc)
	testing.expect_value(t, described(t, &doc.doc, ":checked", tape.ROOT), "input#l1 input#l2 option#o1")
	testing.expect_value(t, described(t, &doc.doc, ":disabled", tape.ROOT), "fieldset input#l2 button#b1 input#t1 select optgroup option#o1")
	testing.expect_value(t, described(t, &doc.doc, `p:contains("Hello world")`, tape.ROOT), "p#p1")
	testing.expect_value(t, described(t, &doc.doc, `p:contains("hello world" i)`, tape.ROOT), "p#p1")
	testing.expect_value(t, described(t, &doc.doc, `p:contains("exact")`, tape.ROOT), "")
	testing.expect_value(t, described(t, &doc.doc, `p:contains("exact" i)`, tape.ROOT), "p#p2")
}
