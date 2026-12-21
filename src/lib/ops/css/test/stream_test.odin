package css_test

import "core:testing"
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
