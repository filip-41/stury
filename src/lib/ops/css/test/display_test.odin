package css_test

import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/ops/css"
import "stury:testkit/util"

@(test)
css_split_display_valid :: proc(t: ^testing.T) {
	util.deadline(t)

	Case :: struct {
		expr:     string,
		want_sel: string,
		want_k:   css.Display_Kind,
		want_at:  string,
	}
	cases := [?]Case{
		{"a.nav", "a.nav", .Default, ""},
		{`div[data-x="a}b"]`, `div[data-x="a}b"]`, .Default, ""},
		{"a.nav json{}", "a.nav", .Json, ""},
		{"a.nav  JSON{ }", "a.nav", .Json, ""},
		{"div > p text{}", "div > p", .Text, ""},
		{"article html{}", "article", .Html, ""},
		{"a.nav attr{href}", "a.nav", .Attr, "href"},
		{"a.nav attr{ data-url } ", "a.nav", .Attr, "data-url"},
		{`.foo\}`, `.foo\}`, .Default, ""},
		{`div.w-\{10\}`, `div.w-\{10\}`, .Default, ""},
		{`[data-x="a{b}"] json{}`, `[data-x="a{b}"]`, .Json, ""},
		{`div.foo\} json{}`, `div.foo\}`, .Json, ""},
	}
	for c in cases {
		sel, spec, err := css.split_display(c.expr)
		testing.expectf(t, err == nil, "%q: unexpected err %v", c.expr, err)
		testing.expectf(t, sel == c.want_sel, "%q: sel got %q want %q", c.expr, sel, c.want_sel)
		testing.expectf(t, spec.kind == c.want_k, "%q: kind got %v want %v", c.expr, spec.kind, c.want_k)
		testing.expectf(t, spec.attr == c.want_at, "%q: attr got %q want %q", c.expr, spec.attr, c.want_at)
	}
}

@(test)
css_split_display_invalid :: proc(t: ^testing.T) {
	util.deadline(t)

	bad := [?]string{
		"json{}",
		"a.navjson{}",
		"a json{x}",
		"a text{x}",
		"a html{x}",
		"a attr{}",
		"a attr{   }",
		"a attr{a b}",
		"a unknown{}",
		"a }",
		`.foo\\}`,
		"a {",
	}
	for expr in bad {
		if expr == "a {" {
			// `a {` doesn't end with `}`, so `split_display` passes it through for `css.compile` to reject.
			sel, spec, err := css.split_display(expr)
			testing.expect(t, err == nil && sel == expr && spec.kind == .Default)
			_, cerr := css.compile(sel)
			testing.expect(t, cerr != nil)
			continue
		}
		_, _, err := css.split_display(expr)
		_, is_fault := err.(tape.Fault)
		testing.expectf(t, is_fault, "%q: expected syntax fault, got %v", expr, err)
	}
}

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
	testing.expect(t, !css.match_stream(&sel_chain, stack[:], true))

	sel_alt, err2 := css.compile("span > div div > div div > div div > div div > div div > div")
	testing.expect(t, err2 == nil)
	defer css.destroy(&sel_alt)
	testing.expect(t, !css.match_stream(&sel_alt, stack[:], true))

	// Matching stack still succeeds accurately.
	stack[0].tag = "span"
	testing.expect(t, css.match_stream(&sel_chain, stack[:], true))
	testing.expect(t, css.match_stream(&sel_alt, stack[:], true))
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
	testing.expect(t, !css.match_stream(&sel_not, stack[:], true))

	// Without step exhaustion, `:not(...)` over a non-matching branch matches as expected.
	sel_ok, err2 := css.compile(":not(span > div)")
	testing.expect(t, err2 == nil)
	defer css.destroy(&sel_ok)
	testing.expect(t, css.match_stream(&sel_ok, stack[:4], true))
}
