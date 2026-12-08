// Streaming HTML5 emission: bit-for-bit parity with whole-tree reference, WHATWG finality barriers,
// foster-parenting splice, late html/body attrs, stop_early, and bounded peak memory.
package html_tests

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:testing"
import "stury:formats/html"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import schema_check "stury:lib/schema/check"
import schema_rules "stury:lib/schema/rules"
import "stury:testkit"

when ODIN_TEST || #config(STURY_HTML_INTERNALS, false) {
	@(private = "file")
	expect_docs_identical :: proc(t: ^testing.T, label: string, got, want: ^tape.Document) -> bool {
		ok := true
		if len(got.nodes) != len(want.nodes) {
			testing.expectf(t, false, "%s: node count got=%d want=%d", label, len(got.nodes), len(want.nodes))
			return false
		}
		for i in 0 ..< len(got.nodes) {
			if got.nodes[i] != want.nodes[i] {
				testing.expectf(t, false, "%s: node[%d] got=%v want=%v", label, i, got.nodes[i], want.nodes[i])
				return false
			}
		}
		if len(got.facts) != len(want.facts) {
			testing.expectf(t, false, "%s: fact count got=%d want=%d", label, len(got.facts), len(want.facts))
			return false
		}
		for i in 0 ..< len(got.facts) {
			if got.facts[i] != want.facts[i] {
				testing.expectf(t, false, "%s: fact[%d] got=%v want=%v", label, i, got.facts[i], want.facts[i])
				return false
			}
		}
		if len(got.counts) != len(want.counts) {
			testing.expectf(t, false, "%s: counts len got=%d want=%d", label, len(got.counts), len(want.counts))
			return false
		}
		for i in 0 ..< len(got.counts) {
			if got.counts[i] != want.counts[i] {
				testing.expectf(t, false, "%s: counts[%d] got=%v want=%v", label, i, got.counts[i], want.counts[i])
				return false
			}
		}
		if got.present != want.present {
			testing.expectf(t, false, "%s: present got=%v want=%v", label, got.present, want.present)
			ok = false
		}
		if got.root_close != want.root_close {
			testing.expectf(t, false, "%s: root_close got=%d want=%d", label, got.root_close, want.root_close)
			ok = false
		}
		if got.flags != want.flags {
			testing.expectf(t, false, "%s: flags got=%v want=%v", label, got.flags, want.flags)
			ok = false
		}
		got_he: tape.Html_Ext
		got_has: bool
		if got.ext != nil {
			got_he, got_has = got.ext.format.(tape.Html_Ext)
		}
		want_he: tape.Html_Ext
		want_has: bool
		if want.ext != nil {
			want_he, want_has = want.ext.format.(tape.Html_Ext)
		}
		if got_has != want_has {
			testing.expectf(t, false, "%s: Html_Ext presence got=%v want=%v", label, got_has, want_has)
			return false
		}
		if got_has {
			if got_he.infer != want_he.infer {
				testing.expectf(t, false, "%s: Html_Ext.infer got=%v want=%v", label, got_he.infer, want_he.infer)
				ok = false
			}
			if !slice.equal(got_he.ends, want_he.ends) {
				testing.expectf(t, false, "%s: Html_Ext.ends mismatch (got=%d want=%d)", label, len(got_he.ends), len(want_he.ends))
				ok = false
			}
			if len(got_he.texts) != len(want_he.texts) {
				testing.expectf(t, false, "%s: Html_Ext.texts len got=%d want=%d", label, len(got_he.texts), len(want_he.texts))
				return false
			}
			for i in 0 ..< len(got_he.texts) {
				gt, wt := got_he.texts[i], want_he.texts[i]
				if gt.lo != wt.lo || gt.count != wt.count {
					testing.expectf(t, false, "%s: Html_Ext.texts[%d] got=%v want=%v", label, i, gt, wt)
					return false
				}
				if !slice.equal(got_he.pieces[gt.first:][:gt.count], want_he.pieces[wt.first:][:wt.count]) {
					testing.expectf(t, false, "%s: Html_Ext.pieces[%d] mismatch", label, i)
					return false
				}
			}
		}
		return ok
	}

	@(private = "file")
	check_stream_parity :: proc(
		t: ^testing.T,
		label: string,
		src: []u8,
		spec := html.Spec.Html,
		fopts := html.Fragment_Options{},
		opts := html.Options{},
	) {
		got: tape.Document
		gerr: tape.Error
		if spec == .Fragment {
			got, gerr = html.build_fragment(src, fopts, opts, context.allocator)
		} else {
			got, gerr = html.build(src, spec, opts, context.allocator)
		}
		want, werr := html.internal_build_doc_whole(src, spec, fopts, opts, context.allocator)
		defer if gerr == nil { html.destroy(&got) }
		defer if werr == nil { html.destroy(&want) }
		if gerr != werr {
			testing.expectf(t, false, "%s: err got=%v want=%v", label, gerr, werr)
			return
		}
		if gerr == nil {
			expect_docs_identical(t, label, &got, &want)
		}
	}

	@(test)
	stream_matches_whole_tree_on_tricky_whatwg_cases :: proc(t: ^testing.T) {
		testkit.deadline(t)
		defer free_all(context.temp_allocator)

		pad := strings.repeat(`<p class="p" data-k="v">item</p>`, 110, context.temp_allocator)
		empty_divs := strings.repeat(`<div></div>`, 110, context.temp_allocator)
		table_rows := strings.repeat(`<tr class="r"><td>a</td><td>b</td><td>c</td></tr>`, 120, context.temp_allocator)
		many_opts := strings.repeat(`<option value="v">opt</option>`, 110, context.temp_allocator)
		many_metas := strings.repeat(`<meta name="k" content="v">`, 110, context.temp_allocator)

		Case :: struct {
			name:  string,
			src:   string,
			spec:  html.Spec,
			fopts: html.Fragment_Options,
		}
		cases := [?]Case {
			// Adoption agency & active formatting element barrier (including >100 siblings + attr cloning)
			{
				name = "adoption_basic",
				src  = fmt.tprintf(`<!DOCTYPE html><body>%s<b><p>x</b>y</p>%s</body>`, pad, pad),
				spec = .Html,
			},
			{
				name = "adoption_nested_and_cloned_attrs",
				src  = fmt.tprintf(`<!DOCTYPE html><body>%s<a id="a1" href="/x"><b class="b1">%s<div><p>in</a>mid</b>out</p></div>%s</body>`, pad, pad, pad),
				spec = .Html,
			},
			{
				name = "adoption_noahs_ark",
				src  = fmt.tprintf(`<!DOCTYPE html><body>%s<b class="x"><b class="x"><b class="x"><b class="x"><p>ark</b></p>%s</body>`, pad, pad),
				spec = .Html,
			},
			// Foster parenting: elements, text, inline comments, head comments, nested tables, multi-piece text
			{
				name = "foster_basic_and_long_table",
				src  = fmt.tprintf(`<!DOCTYPE html><body>%s<p>prev</p><!-- inline --><table>%s<div><span id="f">fostered</span></div><tr><td>tail</td></tr></table>%s</body>`, pad, table_rows, pad),
				spec = .Html,
			},
			{
				name = "foster_text_merge_and_comments",
				src  = fmt.tprintf(`<!DOCTYPE html><body><div>before<!-- c1 --><table>abc<!-- c2 -->%s<tr><td>1</td></tr>def<div><b>x</b></div></table><!-- after --></div></body>`, table_rows),
				spec = .Html,
			},
			{
				name = "foster_nested_tables",
				src  = fmt.tprintf(`<!DOCTYPE html><body><div><table>%s<tr><td><table id="inner"><div>inner-foster</div>%s<tr><td>cell</td></tr></table></td></tr><section><p>outer-foster</p></section></table></div></body>`, table_rows, table_rows),
				spec = .Html,
			},
			{
				name = "foster_fragment_root_table",
				src  = fmt.tprintf(`<table><div>fostered</div>%s<tr><td>z</td></tr></table>`, table_rows),
				spec = .Fragment,
			},
			{
				name = "foster_fragment_with_leading_comment",
				src  = fmt.tprintf(`<!-- lead --><table><div>fostered</div>%s<tr><td>z</td></tr></table>`, table_rows),
				spec = .Fragment,
			},
			// frameset_ok + <frameset> unlinking body after >100 empty elements
			{
				name = "frameset_unlinks_body_after_many_empty",
				src  = fmt.tprintf(`<!DOCTYPE html><html><head><title>fs</title></head><body><!--c-->%s<frameset cols="50%%,50%%"><frame src="a"><frame src="b"></frameset></html>`, empty_divs),
				spec = .Html,
			},
			{
				name = "frameset_blocked_by_text",
				src  = fmt.tprintf(`<!DOCTYPE html><html><head></head><body>%s<frameset><frame></frameset>%s</body></html>`, pad, pad),
				spec = .Html,
			},
			// after_head reopening (<head> reopened after closing, plus <template> reset back to after_head)
			{
				name = "after_head_reopen_many",
				src  = fmt.tprintf(`<!DOCTYPE html><html><head><title>t1</title></head>%s<template></template><title>t2</title><body>%s</body></html>`, many_metas, pad),
				spec = .Html,
			},
			// <select> + <selectedcontent> (options before and after selectedcontent, cloned attrs)
			{
				name = "select_selectedcontent_before_and_after",
				src  = fmt.tprintf(`<!DOCTYPE html><body>%s<select>%s<option selected><b class="hi" data-z="1">chosen</b></option><button><selectedcontent></selectedcontent></button>%s</select>%s</body>`, pad, many_opts, many_opts, pad),
				spec = .Html,
			},
			// Late <html> and <body> attributes merged after >110 closed elements (including xmlns)
			{
				name = "late_html_and_body_attrs",
				src  = fmt.tprintf(`<!DOCTYPE html><html lang="en"><head><title>late</title></head><body id="b0">%s<html lang="fr" data-late="1" class="root"><body id="dup" class="late" xmlns="http://www.w3.org/1999/xhtml">%s<!-- foot --></body></html>`, pad, pad),
				spec = .Html,
			},
			// Foreign content (SVG mixed-case, MathML, foreignObject HTML breakout, CDATA), PIs, comments
			{
				name = "foreign_svg_math_cdata_pi",
				src  = fmt.tprintf(`<!DOCTYPE html><?xml-stylesheet type="text/xsl" href="a.xsl"?><body>%s<svg viewBox="0 0 10 10"><linearGradient id="g"/><desc><![CDATA[raw<tag>&amp;]]></desc><foreignObject><div><p>hi</p></div></foreignObject></svg><math definitionURL="u"><mi>x</mi></math>%s</body>`, pad, pad),
				spec = .Html,
			},
		}

		// Test every case under default streaming stride AND budget stride (8 closes) so mid-parse flushes always run.
		opts_list := [?]struct {
			tag:  string,
			opts: html.Options,
		} {
			{"default", {}},
			{"budget_stride", {budget = {memory = 8 << 20}}},
			{"infer", {format = html.Xml_Options{infer = true}}},
			{"lax_steps", {budget = {steps = 100_000}}},
		}

		for c in cases {
			src := transmute([]u8)c.src
			for ol in opts_list {
				check_stream_parity(t, fmt.tprintf("%s/%s", c.name, ol.tag), src, c.spec, c.fopts, ol.opts)
			}
		}

		// Verify foster parenting + every duplicate-key policy (.First, .Last, .All, .Refuse, .Group).
		foster_dup_src := transmute([]u8)fmt.tprintf(
			`<!DOCTYPE html><body><div><p>before</p><table>%s<p>fostered</p><tr><td>cell</td></tr></table><p>after</p></div></body>`,
			table_rows,
		)
		for dup in ([?]tape.Duplicates{.First, .Last, .All, .Refuse, .Group}) {
			check_stream_parity(t, fmt.tprintf("foster_dups/%v", dup), foster_dup_src, .Html, {}, {dups = dup})
		}

		// Verify late <html>/<body> attributes in `html.scan` with `demand.facts = true`.
		late_src := transmute([]u8)fmt.tprintf(
			`<!DOCTYPE html><html lang="en"><body>%s<html data-late="1"><body class="late" xmlns="http://www.w3.org/1999/xhtml"><p id="target">ok</p></body></html>`,
			pad,
		)
		p_body := [2]tape.Step{tape.Name("html"), tape.Name("body")}
		dem, derr := html.demand_of({p_body[:]}, facts = true)
		testing.expect_value(t, derr, nil)
		defer html.destroy(&dem)
		sdoc, serr := html.scan(late_src, &dem, .Html)
		testing.expect_value(t, serr, nil)
		defer html.destroy(&sdoc)
		full_doc, ferr := html.internal_build_doc_whole(late_src, .Html)
		testing.expect_value(t, ferr, nil)
		defer html.destroy(&full_doc)
		// Both full doc and scanned doc must carry `data-late` on `html` and `class=late` on `body`.
		srd := html.Reader{doc = &sdoc}
		frd := html.Reader{doc = &full_doc}
		sh, _ := html.member(srd, html.ROOT, "html")
		fh, _ := html.member(frd, html.ROOT, "html")
		sb, _ := html.member(srd, sh, "body")
		fb, _ := html.member(frd, fh, "body")
		has_attr :: proc(doc: ^tape.Document, node: tape.Node_Index, want_name, want_val: string) -> bool {
			for f in doc.facts {
				if f.node != node || f.kind != .Attribute {
					continue
				}
				nk, vk := html.attribute(doc, f)
				if string(doc.src[nk.lo:][:nk.n]) == want_name && string(doc.src[vk.lo:][:vk.n]) == want_val {
					return true
				}
			}
			return false
		}
		testing.expect(t, has_attr(&sdoc, sh, "data-late", "1") && has_attr(&full_doc, fh, "data-late", "1"))
		testing.expect(t, has_attr(&sdoc, sb, "class", "late") && has_attr(&full_doc, fb, "class", "late"))
	}

	@(test)
	stream_matches_whole_tree_across_all_wpt_cases :: proc(t: ^testing.T) {
		testkit.deadline(t)
		opts := html.Options{budget = {memory = 8 << 20}}
		checked := 0
		caller := context.allocator
		for file in TREE_CASES {
			if !strings.has_suffix(file.name, ".dat") {
				continue
			}
			cases: []Tree_Case
			{
				context.allocator = context.temp_allocator
				cases = tree_cases(string(file.data))
			}
			for tc in cases {
				spec := html.Spec.Fragment if tc.fragment else .Html
				fopts := context_fopts(tc, false)
				src := transmute([]u8)tc.data
				got: tape.Document
				gerr: tape.Error
				if tc.fragment {
					got, gerr = html.build_fragment(src, fopts, opts, caller)
				} else {
					got, gerr = html.build(src, spec, opts, caller)
				}
				want, werr := html.internal_build_doc_whole(src, spec, fopts, opts, caller)
				defer if gerr == nil { html.destroy(&got) }
				defer if werr == nil { html.destroy(&want) }
				if gerr != werr {
					testing.expectf(t, false, "%s#%d: err got=%v want=%v", file.name, tc.number, gerr, werr)
					continue
				}
				if gerr == nil {
					expect_docs_identical(t, fmt.tprintf("%s#%d", file.name, tc.number), &got, &want)
				}
				checked += 1
			}
			free_all(context.temp_allocator)
		}
		testing.expect(t, checked >= 1500)
	}

	@(test)
	stream_stop_early_halts_outside_barriers_and_waits_inside :: proc(t: ^testing.T) {
		testkit.deadline(t)
		defer free_all(context.temp_allocator)

		// 1. Outside barriers: `stop_early = true` stops right after `</title>` BEFORE a later encoding fault
		// (placed past WHATWG's 1024-byte prescan window), depth overflow, or node/step overflow.
		// `stop_early = false` MUST still read to EOF and refuse.
		bad_depth_tail := fmt.tprintf(`%s%s`,
			strings.repeat("<div>", 40, context.temp_allocator),
			strings.repeat("</div>", 40, context.temp_allocator),
		)
		pad_1200 := strings.repeat(" ", 1200, context.temp_allocator)
		bad_enc_tail := fmt.tprintf(`%s<meta charset=latin2><p>caf%c</p>`, pad_1200, u8(0xe9))
		doc_title := fmt.tprintf(`<!DOCTYPE html><html><head><title>EarlyHit</title></head><body>%s</body></html>`, bad_depth_tail)
		src_title := transmute([]u8)doc_title
		title_path := [3]tape.Step{tape.Name("html"), tape.Name("head"), tape.Name("title")}

		// Find with stop_early = true succeeds despite depth 40 in body!
		ans_early, err_early := html.find(src_title, title_path[:], .Html, {stop_early = true}, {dups = .First, budget = {depth = 10, nodes = 20, steps = 5}})
		testing.expect_value(t, err_early, nil)
		testing.expect_value(t, ans_early.outcome, tape.Presence.Found)
		testing.expect_value(t, string(src_title[ans_early.lo:ans_early.hi]), "EarlyHit")

		// Find with stop_early = true also stops before a late encoding fault past byte 1024!
		doc_enc := fmt.tprintf(`<!DOCTYPE html><html><head><title>EncEarly</title></head><body>%s</body></html>`, bad_enc_tail)
		src_enc := transmute([]u8)doc_enc
		ans_enc_early, err_enc_early := html.find(src_enc, title_path[:], .Html, {stop_early = true}, {dups = .First})
		testing.expect_value(t, err_enc_early, nil)
		testing.expect_value(t, ans_enc_early.outcome, tape.Presence.Found)
		testing.expect_value(t, string(src_enc[ans_enc_early.lo:ans_enc_early.hi]), "EncEarly")
		_, err_enc_full := html.find(src_enc, title_path[:], .Html, {stop_early = false}, {dups = .First})
		testing.expect(t, err_enc_full != nil && testkit.code_of(err_enc_full) == "encoding")

		// Find with stop_early = false MUST judge the rest of the document and refuse!
		_, err_full := html.find(src_title, title_path[:], .Html, {stop_early = false}, {dups = .First, budget = {depth = 10}})
		ex_d, is_depth := err_full.(tape.Exceeded)
		testing.expect(t, is_depth && ex_d.kind == .Depth)

		// Scan with stop_early = true also halts early before the bad tail.
		dem_title, derr := html.demand_of({title_path[:]})
		testing.expect_value(t, derr, nil)
		defer html.destroy(&dem_title)
		sdoc_early, serr_early := html.scan(src_title, &dem_title, .Html, {stop_early = true}, {dups = .First, budget = {depth = 10, nodes = 20}})
		testing.expect_value(t, serr_early, nil)
		defer html.destroy(&sdoc_early)
		srd := html.Reader{doc = &sdoc_early}
		tnode, tp, tok := html.answer(srd, 0, 0)
		testing.expect(t, tok && tp == .Found)
		testing.expect_value(t, string(src_title[sdoc_early.nodes[tnode].lo:][:sdoc_early.nodes[tnode].n]), "EarlyHit")

		// Scan with stop_early = false refuses the depth overflow in the tail.
		sdoc_full, serr_full := html.scan(src_title, &dem_title, .Html, {stop_early = false}, {dups = .First, budget = {depth = 10}})
		if serr_full == nil {
			html.destroy(&sdoc_full)
		}
		_, s_is_depth := serr_full.(tape.Exceeded)
		testing.expect(t, s_is_depth)

		// 2. Inside <body> (after `frameset_ok` clears): stop_early stops right after the matched `<p>` before bad_depth_tail.
		doc_body := fmt.tprintf(`<!DOCTYPE html><html><head></head><body><p>FirstPara</p>%s</body></html>`, bad_depth_tail)
		src_body := transmute([]u8)doc_body
		p_path := [3]tape.Step{tape.Name("html"), tape.Name("body"), tape.Name("p")}
		ans_p, err_p := html.find(src_body, p_path[:], .Html, {stop_early = true}, {dups = .First, budget = {depth = 10}})
		testing.expect_value(t, err_p, nil)
		testing.expect_value(t, ans_p.outcome, tape.Presence.Found)
		testing.expect_value(t, string(src_body[ans_p.lo:ans_p.hi]), "FirstPara")

		// 3. Inside open `<table>` (foster barrier): `stop_early` MUST wait until `</table>` closes!
		// Case 3a: fostered `<div>` appearing late inside `<table>` is found before `<table>`!
		tbl_foster := transmute([]u8)fmt.tprintf(`<!DOCTYPE html><body><table><tr><td>c1</td></tr><div>foster-hit</div></table>%s</body>`, bad_depth_tail)
		div_path := [3]tape.Step{tape.Name("html"), tape.Name("body"), tape.Name("div")}
		ans_f, err_f := html.find(tbl_foster, div_path[:], .Html, {stop_early = true}, {dups = .First, budget = {depth = 12}})
		testing.expect_value(t, err_f, nil)
		testing.expect_value(t, ans_f.outcome, tape.Presence.Found)
		testing.expect_value(t, string(tbl_foster[ans_f.lo:ans_f.hi]), "foster-hit")

		// Case 3b: a depth fault INSIDE the open table (after the matching `<td>`) IS caught because we wait for `</table>`,
		// whereas a depth fault AFTER `</table>` is NOT reached because we stop right at `</table>`!
		tbl_td_path := [6]tape.Step{tape.Name("html"), tape.Name("body"), tape.Name("table"), tape.Name("tbody"), tape.Name("tr"), tape.Name("td")}
		tbl_inside_bad := fmt.tprintf(`<!DOCTYPE html><body><table><tr><td>hit</td></tr><tr><td>%s%s</td></tr></table></body>`,
			strings.repeat("<div>", 20, context.temp_allocator),
			strings.repeat("</div>", 20, context.temp_allocator),
		)
		_, err_tbl_in := html.find(transmute([]u8)tbl_inside_bad, tbl_td_path[:], .Html, {stop_early = true}, {dups = .First, budget = {depth = 12}})
		ex_tin, is_tin := err_tbl_in.(tape.Exceeded)
		testing.expect(t, is_tin && ex_tin.kind == .Depth)

		tbl_after_bad := fmt.tprintf(`<!DOCTYPE html><body><table><tr><td>hit</td></tr></table>%s</body>`, bad_depth_tail)
		ans_tbl_ok, err_tbl_ok := html.find(transmute([]u8)tbl_after_bad, tbl_td_path[:], .Html, {stop_early = true}, {dups = .First, budget = {depth = 12}})
		testing.expect_value(t, err_tbl_ok, nil)
		testing.expect_value(t, ans_tbl_ok.outcome, tape.Presence.Found)
		testing.expect_value(t, string(tbl_after_bad[ans_tbl_ok.lo:ans_tbl_ok.hi]), "hit")

		// 4. Inside an active formatting element: `stop_early` waits until `</b>` closes!
		adopt_src := transmute([]u8)fmt.tprintf(`<!DOCTYPE html><body><b><p>x</b>y</p>%s</body>`, bad_depth_tail)
		ans_ad, err_ad := html.find(adopt_src, p_path[:], .Html, {stop_early = true}, {dups = .First, budget = {depth = 12}})
		testing.expect_value(t, err_ad, nil)
		testing.expect_value(t, ans_ad.outcome, tape.Presence.Found)
		testing.expect_value(t, ans_ad.kind, tape.Kind.Object)

		// 5. Inside `frameset_ok`: `stop_early` waits before entering `<body>`, so `<frameset>` removes `<body>` properly!
		fs_src := transmute([]u8)string(`<!DOCTYPE html><html><head></head><div><p></p></div><frameset><frame></frameset></html>`)
		body_path := [2]tape.Step{tape.Name("html"), tape.Name("body")}
		fs_path := [2]tape.Step{tape.Name("html"), tape.Name("frameset")}
		ans_no_body, err_nb := html.find(fs_src, body_path[:], .Html, {stop_early = true}, {dups = .First})
		testing.expect_value(t, err_nb, nil)
		testing.expect_value(t, ans_no_body.outcome, tape.Presence.Missing)
		ans_fs, err_fs := html.find(fs_src, fs_path[:], .Html, {stop_early = true}, {dups = .First})
		testing.expect_value(t, err_fs, nil)
		testing.expect_value(t, ans_fs.outcome, tape.Presence.Found)
	}

	@(private = "file")
	Noop_Walk_Hook :: struct {
		tokens:   u64,
		protocol: hook.Protocol(hook.Capabilities{}, hook.Unused, hook.Unused, hook.Unused),
	}

	@(private = "file")
	noop_walk_on :: proc "contextless" (h: ^Noop_Walk_Hook, regs: hook.Regs, _: tape.Token) -> (hook.Regs, hook.Action) {
		h.tokens += 1
		return regs, .Next
	}

	@(test)
	stream_bounds_peak_memory_and_beats_whole_tree :: proc(t: ^testing.T) {
		testkit.deadline(t)
		defer free_all(context.temp_allocator)

		// Build two large (~350 KiB) HTML documents:
		// (a) Non-table news feed (2,000 `<article>` cards = ~18,000 DOM nodes)
		// (b) Single giant table (2,000 `<tr>` rows x 7 `<td>` cells = ~30,000 DOM nodes)
		feed_b := strings.builder_make(context.temp_allocator)
		strings.write_string(&feed_b, `<!DOCTYPE html><html lang="en"><head><title>Feed</title></head><body><main>`)
		for i in 0 ..< 2000 {
			fmt.sbprintf(&feed_b, `<article class="c" data-i="%d"><h2><a href="/s/%d">Title %d</a></h2><p>Summary text %d.</p><div class="m"><span>a</span><span>b</span></div></article>`, i, i, i, i)
		}
		strings.write_string(&feed_b, `</main></body></html>`)
		feed_src := transmute([]u8)strings.to_string(feed_b)

		tbl_b := strings.builder_make(context.temp_allocator)
		strings.write_string(&tbl_b, `<!DOCTYPE html><html lang="en"><head><title>Table</title></head><body><table><thead><tr><th>A</th><th>B</th></tr></thead><tbody>`)
		for i in 0 ..< 2000 {
			fmt.sbprintf(&tbl_b, `<tr class="r" data-r="%d"><td>%d</td><td>svc</td><td>reg</td><td>200</td><td>1.5</td><td>512</td><td>true</td></tr>`, i, i)
		}
		strings.write_string(&tbl_b, `</tbody></table></body></html>`)
		tbl_src := transmute([]u8)strings.to_string(tbl_b)

		measure_peak :: proc(t: ^testing.T, label: string, fn: proc(a: runtime.Allocator)) -> i64 {
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			defer mem.tracking_allocator_destroy(&track)
			fn(mem.tracking_allocator(&track))
			testing.expectf(t, track.current_memory_allocated == 0, "%s: leaked %d bytes", label, track.current_memory_allocated)
			testing.expectf(t, len(track.bad_free_array) == 0, "%s: %d bad frees", label, len(track.bad_free_array))
			return track.peak_memory_allocated
		}

		Bench_Arg :: struct {
			src: []u8,
		}
		feed_arg := Bench_Arg{src = feed_src}
		tbl_arg := Bench_Arg{src = tbl_src}

		// 1. Streaming `validate`, `find`, `walk`, and `check` must stay bounded O(depth) (< 64 KiB peak heap!).
		context.user_ptr = &feed_arg
		peak_val_feed := measure_peak(t, "validate_feed", proc(a: runtime.Allocator) {
			arg := (^Bench_Arg)(context.user_ptr)
			err := html.validate(arg.src, .Html, {scratch = a}, a)
			assert(err == nil)
		})
		testing.expectf(t, peak_val_feed < 64 * 1024, "validate(feed) peak=%d bytes, expected < 64 KiB", peak_val_feed)

		peak_find_feed := measure_peak(t, "find_feed", proc(a: runtime.Allocator) {
			arg := (^Bench_Arg)(context.user_ptr)
			path := [4]tape.Step{tape.Name("html"), tape.Name("body"), tape.Name("main"), tape.Name("article")}
			ans, err := html.find(arg.src, path[:], .Html, {}, {dups = .Last, scratch = a}, a)
			assert(err == nil && ans.outcome == .Found)
		})
		testing.expectf(t, peak_find_feed < 64 * 1024, "find(feed) peak=%d bytes, expected < 64 KiB", peak_find_feed)

		peak_walk_feed := measure_peak(t, "walk_feed", proc(a: runtime.Allocator) {
			arg := (^Bench_Arg)(context.user_ptr)
			nh: Noop_Walk_Hook
			regs: hook.Regs
			_, err, _ := html.walk(arg.src, .Html, {scratch = a}, &nh, &regs, noop_walk_on, a)
			assert(err == nil && nh.tokens > 20000)
		})
		testing.expectf(t, peak_walk_feed < 64 * 1024, "walk(feed) peak=%d bytes, expected < 64 KiB", peak_walk_feed)

		desc: schema_rules.Description
		desc.allocator = context.allocator
		defer schema_rules.description_destroy(&desc)
		any_obj := schema_rules.Node_Index(len(desc.nodes))
		append(&desc.nodes, schema_rules.Node{kinds = {.Object}, array = -1, object = -1})
		desc.root = any_obj
		plan, perr := schema_check.compile(&desc)
		testing.expect_value(t, perr.kind, schema_check.Error_Kind.None)
		defer schema_check.plan_destroy(&plan)
		Check_Arg :: struct {
			src:  []u8,
			plan: ^schema_check.Plan,
		}
		chk_arg := Check_Arg{src = feed_src, plan = &plan}
		context.user_ptr = &chk_arg
		peak_check_feed := measure_peak(t, "check_feed", proc(a: runtime.Allocator) {
			arg := (^Check_Arg)(context.user_ptr)
			res := html.check(arg.src, arg.plan, .Html, {dups = .First, scratch = a}, nil, a)
			assert(res.valid)
		})
		testing.expectf(t, peak_check_feed < 64 * 1024, "check(feed) peak=%d bytes, expected < 64 KiB", peak_check_feed)

		// 2. Streaming `validate` on a 2,000-row table also stays < 64 KiB peak heap!
		context.user_ptr = &tbl_arg
		peak_val_tbl := measure_peak(t, "validate_table", proc(a: runtime.Allocator) {
			arg := (^Bench_Arg)(context.user_ptr)
			err := html.validate(arg.src, .Html, {scratch = a}, a)
			assert(err == nil)
		})
		testing.expectf(t, peak_val_tbl < 64 * 1024, "validate(table) peak=%d bytes, expected < 64 KiB", peak_val_tbl)

		// 3. Streaming `build` peak heap must be drastically lower than whole-tree `internal_build_doc_whole`
		//    on BOTH non-table feeds AND single-giant-table documents (verifying `foster_splice` reclaims rows!).
		context.user_ptr = &feed_arg
		peak_stream_feed := measure_peak(t, "build_stream_feed", proc(a: runtime.Allocator) {
			arg := (^Bench_Arg)(context.user_ptr)
			doc, err := html.build(arg.src, .Html, {scratch = a}, a)
			assert(err == nil)
			html.destroy(&doc)
		})
		peak_whole_feed := measure_peak(t, "build_whole_feed", proc(a: runtime.Allocator) {
			arg := (^Bench_Arg)(context.user_ptr)
			doc, err := html.internal_build_doc_whole(arg.src, .Html, {}, {scratch = a}, a)
			assert(err == nil)
			html.destroy(&doc)
		})
		testing.expectf(t, peak_stream_feed * 100 < peak_whole_feed * 65, "feed build peak: stream=%d whole=%d (expected >35%% drop)", peak_stream_feed, peak_whole_feed)

		context.user_ptr = &tbl_arg
		peak_stream_tbl := measure_peak(t, "build_stream_table", proc(a: runtime.Allocator) {
			arg := (^Bench_Arg)(context.user_ptr)
			doc, err := html.build(arg.src, .Html, {scratch = a}, a)
			assert(err == nil)
			html.destroy(&doc)
		})
		peak_whole_tbl := measure_peak(t, "build_whole_table", proc(a: runtime.Allocator) {
			arg := (^Bench_Arg)(context.user_ptr)
			doc, err := html.internal_build_doc_whole(arg.src, .Html, {}, {scratch = a}, a)
			assert(err == nil)
			html.destroy(&doc)
		})
		testing.expectf(t, peak_stream_tbl * 100 < peak_whole_tbl * 65, "table build peak: stream=%d whole=%d (expected >35%% drop)", peak_stream_tbl, peak_whole_tbl)
	}

	@(test)
	stream_fragment_fostering_preserves_attributes :: proc(t: ^testing.T) {
		testkit.deadline(t)
		defer free_all(context.temp_allocator)

		// Fostered elements in `tbody`/`thead`/`tfoot`/`tr` fragments are appended to `t.stack[0]` after `<tr>`.
		// Verify dead-attribute compaction neither panics OOB nor silently overwrites fostered or nested attrs.
		td_many := strings.builder_make(context.temp_allocator)
		for i in 0 ..< 140 {
			fmt.sbprintf(&td_many, `<td id="c%d" data-n="%d">v%d</td>`, i, i, i)
		}
		td_str := strings.to_string(td_many)

		frag_with_nested := fmt.tprintf(
			`<div a0="v0" a1="v1" a2="v2"><span class="nested" data-k="keep">inner</span></div><tr>%s</tr><p tail="ok">after</p>`,
			td_str,
		)
		frag_overwrite := fmt.tprintf(
			`<div k0="orig0" k1="orig1">foster</div><tr>%s</tr>`,
			td_str,
		)
		for ctx in ([?]string{"tbody", "thead", "tfoot", "tr"}) {
			fopts := html.Fragment_Options{context_name = ctx}
			for opts in ([?]html.Options{{}, {budget = {memory = 8 << 20}}}) {
				check_stream_parity(t, fmt.tprintf("frag_foster_nested/%s/b=%d", ctx, opts.budget.memory), transmute([]u8)frag_with_nested, .Fragment, fopts, opts)
				check_stream_parity(t, fmt.tprintf("frag_foster_overwrite/%s/b=%d", ctx, opts.budget.memory), transmute([]u8)frag_overwrite, .Fragment, fopts, opts)
			}
		}

		// Also verify `<template><tr>` fostering inside a full document.
		tmpl_doc := fmt.tprintf(
			`<!DOCTYPE html><body><template><tr><div t0="v0" t1="v1"><span class="in">s</span></div>%s</tr></template></body>`,
			td_str,
		)
		for opts in ([?]html.Options{{}, {budget = {memory = 8 << 20}}}) {
			check_stream_parity(t, fmt.tprintf("template_foster/b=%d", opts.budget.memory), transmute([]u8)tmpl_doc, .Html, {}, opts)
		}
	}

	@(test)
	stream_decoded_oom_returns_memory_exceeded :: proc(t: ^testing.T) {
		testkit.deadline(t)
		defer free_all(context.temp_allocator)

		// 50 KB of `&amp;` in mixed content triggers `has_char -> decoded`, which resizes `t.scratch`
		// past `budget.memory = 45_000` (both at EOF and mid-stream). Must return `Exceeded{.Memory}`,
		// never `nil` with silently dropped text.
		amps := strings.repeat("&amp;", 10_000, context.temp_allocator)
		src_eof := transmute([]u8)fmt.tprintf(`<!DOCTYPE html><body><div><span>a</span>%s</div></body>`, amps)
		src_mid := transmute([]u8)fmt.tprintf(`<!DOCTYPE html><body><div>%s<span>a</span>%s</div></body>`, amps, strings.repeat(`<p>x</p>`, 110, context.temp_allocator))

		for src, idx in ([2][]u8{src_eof, src_mid}) {
			doc, err := html.build(src, .Html, {budget = {memory = 45_000}})
			if err == nil {
				html.destroy(&doc)
			}
			ex, is_ex := err.(tape.Exceeded)
			testing.expectf(t, is_ex && ex.kind == .Memory, "stream build case %d: expected Exceeded{{.Memory}}, got %v", idx, err)

			wdoc, werr := html.internal_build_doc_whole(src, .Html, {}, {budget = {memory = 45_000}})
			if werr == nil {
				html.destroy(&wdoc)
			}
			wex, wis_ex := werr.(tape.Exceeded)
			testing.expectf(t, wis_ex && wex.kind == .Memory, "whole build case %d: expected Exceeded{{.Memory}}, got %v", idx, werr)

			// Generous budget must succeed with exact whole-tree parity.
			check_stream_parity(t, fmt.tprintf("decoded_ok/%d", idx), src, .Html, {}, {budget = {memory = 2 << 20}})
		}
	}

	@(test)
	stream_stop_early_halts_on_container_matches :: proc(t: ^testing.T) {
		testkit.deadline(t)
		defer free_all(context.temp_allocator)

		bad_depth := fmt.tprintf(`%s%s`,
			strings.repeat("<div>", 40, context.temp_allocator),
			strings.repeat("</div>", 40, context.temp_allocator),
		)
		pad_1200 := strings.repeat(" ", 1200, context.temp_allocator)
		bad_enc := fmt.tprintf(`%s<meta charset=latin2><p>caf%c</p>`, pad_1200, u8(0xe9))

		src_depth := transmute([]u8)fmt.tprintf(`<!DOCTYPE html><body><div><p>matched</p><span>x</span></div>%s</body></html>`, bad_depth)
		src_enc := transmute([]u8)fmt.tprintf(`<!DOCTYPE html><body><div><p>matched</p></div>%s</body></html>`, bad_enc)
		div_path := [3]tape.Step{tape.Name("html"), tape.Name("body"), tape.Name("div")}

		for grain in ([2]tape.Grain{.Whole, .Keys}) {
			grains := [1]tape.Grain{grain}
			dem, derr := html.demand_of({div_path[:]}, grains[:])
			testing.expect_value(t, derr, nil)
			defer html.destroy(&dem)

			// stop_early = true must halt right at `</div>` before depth-40 tail.
			doc_ok, err_ok := html.scan(src_depth, &dem, .Html, {stop_early = true}, {dups = .First, budget = {depth = 10}})
			testing.expectf(t, err_ok == nil, "scan grain=%v stop_early=true err=%v", grain, err_ok)
			if err_ok == nil {
				defer html.destroy(&doc_ok)
				rd := html.Reader{doc = &doc_ok}
				dn, pres, ok := html.answer(rd, 0, 0)
				testing.expect(t, ok && pres == .Found)
				testing.expect_value(t, doc_ok.nodes[dn].kind, tape.Kind.Object)
				pn, ppres := html.member(rd, dn, "p")
				testing.expect_value(t, ppres, tape.Presence.Found)
				if grain == .Whole {
					testing.expect_value(t, string(src_depth[doc_ok.nodes[pn].lo:][:doc_ok.nodes[pn].n]), "matched")
				}
			}

			// stop_early = false must continue past `</div>` and reject depth-40 tail.
			doc_bad, err_bad := html.scan(src_depth, &dem, .Html, {stop_early = false}, {dups = .First, budget = {depth = 10}})
			if err_bad == nil {
				html.destroy(&doc_bad)
			}
			ex, is_ex := err_bad.(tape.Exceeded)
			testing.expectf(t, is_ex && ex.kind == .Depth, "scan grain=%v stop_early=false: expected Depth, got %v", grain, err_bad)

			// stop_early = true also halts before a late encoding fault past byte 1024.
			doc_eok, err_eok := html.scan(src_enc, &dem, .Html, {stop_early = true}, {dups = .First})
			testing.expectf(t, err_eok == nil, "scan enc grain=%v stop_early=true err=%v", grain, err_eok)
			if err_eok == nil {
				html.destroy(&doc_eok)
			}
			doc_ebad, err_ebad := html.scan(src_enc, &dem, .Html, {stop_early = false}, {dups = .First})
			if err_ebad == nil {
				html.destroy(&doc_ebad)
			}
			testing.expect(t, err_ebad != nil && testkit.code_of(err_ebad) == "encoding")
		}
	}

	@(private = "file")
	Descending_Allocator :: struct {
		buf:        []u8,
		top:        int,
		grows_down: int,
	}

	@(private = "file")
	descending_alloc_proc :: proc(
		data: rawptr,
		mode: runtime.Allocator_Mode,
		size, alignment: int,
		old_memory: rawptr,
		old_size: int,
		loc := #caller_location,
	) -> (
		[]byte,
		runtime.Allocator_Error,
	) {
		a := (^Descending_Allocator)(data)
		align := max(alignment, 8)
		#partial switch mode {
		case .Alloc, .Alloc_Non_Zeroed:
			if size <= 0 {
				return nil, nil
			}
			next := (a.top - size) & ~(align - 1)
			if next < 0 {
				return nil, .Out_Of_Memory
			}
			a.top = next
			block := a.buf[next : next + size]
			if mode == .Alloc {
				mem.zero_slice(block)
			}
			return block, nil
		case .Resize, .Resize_Non_Zeroed:
			if size <= 0 {
				return nil, nil
			}
			next := (a.top - size) & ~(align - 1)
			if next < 0 {
				return nil, .Out_Of_Memory
			}
			a.top = next
			block := a.buf[next : next + size]
			if mode == .Resize {
				mem.zero_slice(block)
			}
			if old_memory != nil && old_size > 0 {
				copy(block, ([^]u8)(old_memory)[:min(old_size, size)])
				if uintptr(raw_data(block)) < uintptr(old_memory) {
					a.grows_down += 1
				}
			}
			return block, nil
		case .Free, .Free_All:
			return nil, nil
		}
		return nil, .Mode_Not_Implemented
	}

	@(test)
	stream_late_html_body_attrs_ordering_records_alloc_and_budget :: proc(t: ^testing.T) {
		testkit.deadline(t)
		defer free_all(context.temp_allocator)

		pad := strings.repeat(`<p class="p">item</p>`, 110, context.temp_allocator)

		// 1. `Comment_Inline` on `<body>`: late `Attribute` must splice BEFORE `Comment_Inline`.
		src_inline := transmute([]u8)fmt.tprintf(
			`<!DOCTYPE html><body>%s</body><!-- inline --><body class="late"></html>`,
			pad,
		)
		for opts in ([?]html.Options{{}, {budget = {memory = 8 << 20}}}) {
			check_stream_parity(t, fmt.tprintf("late_comment_inline/b=%d", opts.budget.memory), src_inline, .Html, {}, opts)
		}
		{
			doc, err := html.build(src_inline, .Html)
			testing.expect_value(t, err, nil)
			defer html.destroy(&doc)
			rd := html.Reader{doc = &doc}
			hn, _ := html.member(rd, html.ROOT, "html")
			bn, _ := html.member(rd, hn, "body")
			attr_pos, inline_pos := -1, -1
			for f, i in doc.facts {
				if f.node != bn {
					continue
				}
				if f.kind == .Attribute && attr_pos < 0 {
					attr_pos = i
				} else if f.kind == .Comment_Inline && inline_pos < 0 {
					inline_pos = i
				}
			}
			testing.expectf(t, attr_pos >= 0 && inline_pos > attr_pos, "expected Attribute (%d) before Comment_Inline (%d)", attr_pos, inline_pos)
		}

		// 2. Two late `<body>` tags across separate flushes (`xmlns` first, `class` second):
		//    all late `.Attribute` facts must precede `.Namespace`.
		src_two_late := transmute([]u8)fmt.tprintf(
			`<!DOCTYPE html><body>%s<body xmlns="http://www.w3.org/1999/xhtml">%s<body class="second"></html>`,
			pad, pad,
		)
		for opts in ([?]html.Options{{}, {budget = {memory = 8 << 20}}}) {
			check_stream_parity(t, fmt.tprintf("late_two_body_flushes/b=%d", opts.budget.memory), src_two_late, .Html, {}, opts)
		}
		{
			doc, err := html.build(src_two_late, .Html)
			testing.expect_value(t, err, nil)
			defer html.destroy(&doc)
			rd := html.Reader{doc = &doc}
			hn, _ := html.member(rd, html.ROOT, "html")
			bn, _ := html.member(rd, hn, "body")
			ns_pos, last_attr_pos := -1, -1
			for f, i in doc.facts {
				if f.node != bn {
					continue
				}
				if f.kind == .Attribute {
					last_attr_pos = i
				} else if f.kind == .Namespace && ns_pos < 0 {
					ns_pos = i
				}
			}
			testing.expectf(t, last_attr_pos >= 0 && ns_pos > last_attr_pos, "expected all Attributes (last=%d) before Namespace (%d)", last_attr_pos, ns_pos)
		}

		// 3. `records_scan(.Concatenated, facts = true)` must splice late `<html>` and `<body>` attributes.
		late_src := transmute([]u8)fmt.tprintf(
			`<!DOCTYPE html><html lang="en"><head>%s</head><body>%s<html data-late="1"><body class="late" xmlns="http://www.w3.org/1999/xhtml"><p>end</p></body></html>`,
			strings.repeat(`<meta name="m" content="v">`, 50, context.temp_allocator),
			pad,
		)
		p_head := [2]tape.Step{tape.Name("html"), tape.Name("head")}
		p_body := [2]tape.Step{tape.Name("html"), tape.Name("body")}
		dem, derr := html.demand_of({p_head[:], p_body[:]}, facts = true)
		testing.expect_value(t, derr, nil)
		defer html.destroy(&dem)

		rec := html.records_open(late_src, .Concatenated, .Html)
		defer html.destroy(&rec)
		out_recs: [2]tape.Record
		out_docs: [2]tape.Document
		rn := html.records_scan(&rec, &dem, out_recs[:], out_docs[:])
		testing.expect_value(t, rn, 1)
		testing.expect_value(t, out_recs[0].err, nil)
		if rn == 1 && out_recs[0].err == nil {
			defer html.destroy(&out_docs[0])
			sdoc, serr := html.scan(late_src, &dem, .Html)
			testing.expect_value(t, serr, nil)
			defer if serr == nil { html.destroy(&sdoc) }
			if serr == nil {
				testing.expect(t, slice.equal(out_docs[0].nodes, sdoc.nodes))
				testing.expect(t, slice.equal(out_docs[0].facts, sdoc.facts))
				testing.expect_value(t, out_docs[0].present, sdoc.present)
			}
		}

		// 4. Downward-growing allocator: `Scanner` reallocating `doc.nodes` to a lower address must
		//    still record `body`'s value node index and splice late `class="late"` accurately.
		backing := make([]u8, 256 * 1024, context.temp_allocator)
		desc := Descending_Allocator{buf = backing, top = len(backing)}
		desc_alloc := runtime.Allocator{descending_alloc_proc, &desc}
		ddoc, dderr := html.scan(late_src, &dem, .Html, {}, {scratch = context.allocator}, desc_alloc)
		testing.expect_value(t, dderr, nil)
		testing.expect(t, desc.grows_down > 0)
		if dderr == nil {
			sdoc, serr := html.scan(late_src, &dem, .Html)
			testing.expect_value(t, serr, nil)
			defer if serr == nil { html.destroy(&sdoc) }
			if serr == nil {
				expect_docs_identical(t, "descending_alloc_scanner_late_attrs", &ddoc, &sdoc)
			}
		}

		// 5. Tight `budget.memory` on `build`, `scan`, and `records_scan` with late attrs:
		//    every budget refusal must be `Exceeded{.Memory}` (never raw `Out_Of_Memory`) with zero leaks.
		for lim in ([?]u64{1024, 20_000, 26_000, 32_000, 40_000, 50_000, 65_000}) {
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			ta := mem.tracking_allocator(&track)
			opts := html.Options{budget = {memory = lim}, scratch = ta}

			bdoc, berr := html.build(late_src, .Html, opts, ta)
			if berr == nil {
				html.destroy(&bdoc)
			} else {
				ex, ok := berr.(tape.Exceeded)
				testing.expectf(t, ok && ex.kind == .Memory, "build late_attrs budget=%d: got %v", lim, berr)
			}

			sdoc, serr := html.scan(late_src, &dem, .Html, {}, opts, ta)
			if serr == nil {
				html.destroy(&sdoc)
			} else {
				ex, ok := serr.(tape.Exceeded)
				testing.expectf(t, ok && ex.kind == .Memory, "scan late_attrs budget=%d: got %v", lim, serr)
			}

			rr := html.records_open(late_src, .Concatenated, .Html, opts)
			r_out: [1]tape.Record
			r_doc: [1]tape.Document
			n := html.records_scan(&rr, &dem, r_out[:], r_doc[:], {}, ta)
			if n == 1 {
				if r_out[0].err == nil {
					html.destroy(&r_doc[0])
				} else {
					ex, ok := r_out[0].err.(tape.Exceeded)
					testing.expectf(t, ok && ex.kind == .Memory, "records_scan late_attrs budget=%d: got %v", lim, r_out[0].err)
				}
			}
			html.destroy(&rr)

			testing.expectf(t, track.current_memory_allocated == 0, "late_attrs budget=%d leaked %d bytes", lim, track.current_memory_allocated)
			testing.expectf(t, len(track.bad_free_array) == 0, "late_attrs budget=%d had %d bad frees", lim, len(track.bad_free_array))
			mem.tracking_allocator_destroy(&track)
		}
	}

	@(test)
	stream_scaling_active_attrs_and_nested_tables :: proc(t: ^testing.T) {
		testkit.deadline(t)
		defer free_all(context.temp_allocator)

		// 1. Closed `<b>` left in `t.active` (`<div><b id="x"></div>`): `t.attrs` must still compact so
		//    2,000 subsequent attributed elements stay < 64 KiB peak heap on `validate` and `walk`.
		active_b := strings.builder_make(context.temp_allocator)
		strings.write_string(&active_b, `<!DOCTYPE html><body><div><b id="x" class="fmt"></div>`)
		for i in 0 ..< 2000 {
			fmt.sbprintf(&active_b, `<p class="c" data-k="%d">item %d</p>`, i, i)
		}
		strings.write_string(&active_b, `</body></html>`)
		active_src := transmute([]u8)strings.to_string(active_b)
		check_stream_parity(t, "closed_active_attrs_parity", active_src, .Html, {}, {budget = {memory = 8 << 20}})

		{
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			defer mem.tracking_allocator_destroy(&track)
			a := mem.tracking_allocator(&track)
			verr := html.validate(active_src, .Html, {scratch = a}, a)
			testing.expect(t, verr != nil && testkit.code_of(verr) == "unclosed_element")
			testing.expectf(t, track.peak_memory_allocated < 64 * 1024, "validate(closed active <b>) peak=%d, expected < 64 KiB", track.peak_memory_allocated)
			testing.expect_value(t, track.current_memory_allocated, 0)
		}
		{
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			defer mem.tracking_allocator_destroy(&track)
			a := mem.tracking_allocator(&track)
			nh: Noop_Walk_Hook
			regs: hook.Regs
			_, werr, _ := html.walk(active_src, .Html, {scratch = a}, &nh, &regs, noop_walk_on, a)
			testing.expect_value(t, werr, nil)
			testing.expectf(t, track.peak_memory_allocated < 64 * 1024, "walk(closed active <b>) peak=%d, expected < 64 KiB", track.peak_memory_allocated)
			testing.expect_value(t, track.current_memory_allocated, 0)
		}

		// 2. 3-deep and 6-deep nested tables with fostered elements at every level: O(N) & exact parity.
		rows := strings.repeat(`<tr class="r"><td>a</td><td>b</td></tr>`, 60, context.temp_allocator)
		nest3 := fmt.tprintf(
			`<!DOCTYPE html><body><table><div l="0">f0</div>%s<tr><td><table><div l="1">f1</div>%s<tr><td><table><div l="2">f2</div>%s<tr><td>leaf</td></tr></table></td></tr></table></td></tr></table></body>`,
			rows, rows, rows,
		)
		nb6 := strings.builder_make(context.temp_allocator)
		strings.write_string(&nb6, `<!DOCTYPE html><body>`)
		for d in 0 ..< 6 {
			fmt.sbprintf(&nb6, `<table data-d="%d"><div f="%d">foster%d</div><tr><td>`, d, d, d)
		}
		strings.write_string(&nb6, rows)
		for _ in 0 ..< 6 {
			strings.write_string(&nb6, `</td></tr></table>`)
		}
		strings.write_string(&nb6, `</body>`)
		nest6 := strings.to_string(nb6)

		for opts in ([?]html.Options{{}, {budget = {memory = 8 << 20}}}) {
			check_stream_parity(t, fmt.tprintf("nested_tables_3/b=%d", opts.budget.memory), transmute([]u8)nest3, .Html, {}, opts)
			check_stream_parity(t, fmt.tprintf("nested_tables_6/b=%d", opts.budget.memory), transmute([]u8)nest6, .Html, {}, opts)
		}

		// 3. Many fostered comments + rows inside an open table (no O(N^2) attr-truncation spin).
		fc_b := strings.builder_make(context.temp_allocator)
		strings.write_string(&fc_b, `<!DOCTYPE html><body><table>`)
		for i in 0 ..< 400 {
			fmt.sbprintf(&fc_b, `<!-- fc %d --><tr class="r" data-i="%d"><td>x</td></tr>`, i, i)
		}
		strings.write_string(&fc_b, `</table></body>`)
		fc_src := transmute([]u8)strings.to_string(fc_b)
		for opts in ([?]html.Options{{}, {budget = {memory = 8 << 20}}}) {
			check_stream_parity(t, fmt.tprintf("fostered_comments_table/b=%d", opts.budget.memory), fc_src, .Html, {}, opts)
		}
	}

	@(test)
	stream_steps_budget_bounds_peak_memory_and_matches_whole_tree :: proc(t: ^testing.T) {
		testkit.deadline(t)
		defer free_all(context.temp_allocator)

		// Build large (~350 KiB) feed and single-giant-table documents.
		feed_b := strings.builder_make(context.temp_allocator)
		strings.write_string(&feed_b, `<!DOCTYPE html><html lang="en"><head><title>Feed</title></head><body><main>`)
		for i in 0 ..< 2000 {
			fmt.sbprintf(&feed_b, `<article class="c" data-i="%d"><h2><a href="/s/%d">Title %d</a></h2><p>Summary %d.</p></article>`, i, i, i, i)
		}
		strings.write_string(&feed_b, `</main></body></html>`)
		feed_src := transmute([]u8)strings.to_string(feed_b)

		tbl_b := strings.builder_make(context.temp_allocator)
		strings.write_string(&tbl_b, `<!DOCTYPE html><html lang="en"><head><title>Table</title></head><body><table><thead><tr><th>A</th><th>B</th></tr></thead><tbody>`)
		for i in 0 ..< 2000 {
			fmt.sbprintf(&tbl_b, `<tr class="r" data-r="%d"><td>%d</td><td>svc</td><td>reg</td><td>200</td><td>1.5</td></tr>`, i, i)
		}
		strings.write_string(&tbl_b, `</tbody></table></body></html>`)
		tbl_src := transmute([]u8)strings.to_string(tbl_b)

		measure_peak :: proc(t: ^testing.T, label: string, fn: proc(a: runtime.Allocator)) -> i64 {
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			defer mem.tracking_allocator_destroy(&track)
			fn(mem.tracking_allocator(&track))
			testing.expectf(t, track.current_memory_allocated == 0, "%s: leaked %d bytes", label, track.current_memory_allocated)
			testing.expectf(t, len(track.bad_free_array) == 0, "%s: %d bad frees", label, len(track.bad_free_array))
			return track.peak_memory_allocated
		}

		Step_Arg :: struct {
			src:   []u8,
			steps: u64,
			err:   tape.Error,
		}

		// 1. `html.validate` with generous `budget.steps` stays O(depth) (< 64 KiB peak heap) on feed & table.
		arg := Step_Arg{src = feed_src, steps = 1_000_000}
		context.user_ptr = &arg
		peak_val_feed_ok := measure_peak(t, "validate_steps_ok_feed", proc(a: runtime.Allocator) {
			p := (^Step_Arg)(context.user_ptr)
			p.err = html.validate(p.src, .Html, {budget = {steps = p.steps}, scratch = a}, a)
		})
		testing.expect_value(t, arg.err, nil)
		testing.expectf(t, peak_val_feed_ok < 64 * 1024, "validate(feed, steps=1M) peak=%d, expected < 64 KiB", peak_val_feed_ok)

		arg = Step_Arg{src = tbl_src, steps = 1_000_000}
		peak_val_tbl_ok := measure_peak(t, "validate_steps_ok_table", proc(a: runtime.Allocator) {
			p := (^Step_Arg)(context.user_ptr)
			p.err = html.validate(p.src, .Html, {budget = {steps = p.steps}, scratch = a}, a)
		})
		testing.expect_value(t, arg.err, nil)
		testing.expectf(t, peak_val_tbl_ok < 64 * 1024, "validate(table, steps=1M) peak=%d, expected < 64 KiB", peak_val_tbl_ok)

		// 2. `html.validate` with tight `budget.steps` refuses cleanly with `.Steps` (exact `at` parity) in < 64 KiB.
		for pair in ([2]struct { name: string, src: []u8 }{{"feed", feed_src}, {"table", tbl_src}}) {
			wdoc, werr := html.internal_build_doc_whole(pair.src, .Html, {}, {budget = {steps = 50}}, context.allocator)
			if werr == nil {
				html.destroy(&wdoc)
			}
			wex, wis_ex := werr.(tape.Exceeded)
			testing.expectf(t, wis_ex && wex.kind == .Steps, "%s: whole expected Exceeded{{.Steps}}, got %v", pair.name, werr)

			arg = Step_Arg{src = pair.src, steps = 50}
			peak_val_tight := measure_peak(t, fmt.tprintf("validate_steps_tight_%s", pair.name), proc(a: runtime.Allocator) {
				p := (^Step_Arg)(context.user_ptr)
				p.err = html.validate(p.src, .Html, {budget = {steps = p.steps}, scratch = a}, a)
			})
			testing.expect_value(t, arg.err, werr)
			testing.expectf(t, peak_val_tight < 64 * 1024, "validate(%s, steps=50) peak=%d, expected < 64 KiB", pair.name, peak_val_tight)
		}

		// 3. `html.build` with generous `budget.steps` keeps `foster_splice` active (drastically lower peak RAM than whole-tree).
		arg = Step_Arg{src = tbl_src, steps = 1_000_000}
		peak_build_stream := measure_peak(t, "build_steps_ok_table", proc(a: runtime.Allocator) {
			p := (^Step_Arg)(context.user_ptr)
			doc, err := html.build(p.src, .Html, {budget = {steps = p.steps}, scratch = a}, a)
			p.err = err
			if err == nil {
				html.destroy(&doc)
			}
		})
		testing.expect_value(t, arg.err, nil)
		peak_build_whole := measure_peak(t, "build_whole_steps_ok_table", proc(a: runtime.Allocator) {
			p := (^Step_Arg)(context.user_ptr)
			doc, err := html.internal_build_doc_whole(p.src, .Html, {}, {budget = {steps = p.steps}, scratch = a}, a)
			p.err = err
			if err == nil {
				html.destroy(&doc)
			}
		})
		testing.expect_value(t, arg.err, nil)
		testing.expectf(t, peak_build_stream * 100 < peak_build_whole * 65, "table build(steps=1M) peak: stream=%d whole=%d (expected >35%% drop)", peak_build_stream, peak_build_whole)

		// 4. `html.build` with tight `budget.steps` on giant table refuses cleanly with `.Steps` in bounded RAM
		//    (reclaiming closed rows while waiting for `</table>` — only `Builder`'s initial node room + O(depth) tree).
		arg = Step_Arg{src = tbl_src, steps = 50}
		peak_build_tight := measure_peak(t, "build_steps_tight_table", proc(a: runtime.Allocator) {
			p := (^Step_Arg)(context.user_ptr)
			doc, err := html.build(p.src, .Html, {budget = {steps = p.steps}, scratch = a}, a)
			p.err = err
			if err == nil {
				html.destroy(&doc)
			}
		})
		stream_tight_err := arg.err
		peak_build_whole_tight := measure_peak(t, "build_whole_steps_tight_table", proc(a: runtime.Allocator) {
			p := (^Step_Arg)(context.user_ptr)
			doc, err := html.internal_build_doc_whole(p.src, .Html, {}, {budget = {steps = p.steps}, scratch = a}, a)
			p.err = err
			if err == nil {
				html.destroy(&doc)
			}
		})
		testing.expect_value(t, stream_tight_err, arg.err)
		testing.expectf(t, peak_build_tight * 100 < peak_build_whole_tight * 50, "build(table, steps=50) peak: stream=%d whole=%d (expected >50%% drop)", peak_build_tight, peak_build_whole_tight)

		// 5. Exact step-budget parity on fostered tables (hitting before, inside fostered elements, early rows,
		//    row 80 past inline hold buffer, and passing), plus frameset/adoption/select/parse-error precedence.
		foster_rows := strings.repeat(`<tr class="r"><td>a</td><td>b</td></tr>`, 120, context.temp_allocator)
		foster_tbl := transmute([]u8)fmt.tprintf(
			`<!DOCTYPE html><body><table>%s<div><section><p>foster1</p></section></div><p>leaf-foster</p><tr><td>tail</td></tr></table></body>`,
			foster_rows,
		)
		for lim in ([?]u64{1, 2, 3, 4, 5, 6, 7, 10, 50, 80, 120, 125, 130, 500}) {
			for mem_lim in ([?]u64{0, 8 << 20}) {
				opts := html.Options{budget = {steps = lim, memory = mem_lim}}
				check_stream_parity(t, fmt.tprintf("foster_steps/%d/m=%d", lim, mem_lim), foster_tbl, .Html, {}, opts)
				wdoc, werr := html.internal_build_doc_whole(foster_tbl, .Html, {}, opts, context.allocator)
				if werr == nil {
					html.destroy(&wdoc)
				}
				verr := html.validate(foster_tbl, .Html, opts, context.allocator)
				if werr != nil {
					testing.expectf(t, verr == werr, "validate foster_steps/%d/m=%d: got=%v want=%v", lim, mem_lim, verr, werr)
				} else {
					// `foster_tbl` has foster-parented elements (HTML5 parse error) when step budget passes.
					_, is_fault := verr.(tape.Fault)
					testing.expectf(t, is_fault, "validate foster_steps/%d/m=%d: expected parse fault when steps pass, got=%v", lim, mem_lim, verr)
				}
			}
		}

		// Fostered leaf-only (0 fostered `.Has_Elem`s) + tight step budget inside table.
		foster_leaf := transmute([]u8)fmt.tprintf(
			`<!DOCTYPE html><body><table>%s<p>leaf-only</p><tr><td>z</td></tr></table></body>`,
			foster_rows,
		)
		for lim in ([?]u64{3, 4, 5, 80, 200}) {
			opts := html.Options{budget = {steps = lim}}
			check_stream_parity(t, fmt.tprintf("foster_leaf_steps/%d", lim), foster_leaf, .Html, {}, opts)
			wdoc, werr := html.internal_build_doc_whole(foster_leaf, .Html, {}, opts, context.allocator)
			if werr == nil {
				html.destroy(&wdoc)
			}
			verr := html.validate(foster_leaf, .Html, opts, context.allocator)
			if werr != nil {
				testing.expect_value(t, verr, werr)
			}
		}

		// `frameset_ok` unlinking `body`, adoption agency, and `<select>` with step budgets.
		tricky_steps := [?]string {
			fmt.tprintf(`<!DOCTYPE html><html><head><title>fs</title></head><body>%s<frameset cols="50%%,50%%"><frame src="a"><frame src="b"></frameset></html>`, strings.repeat(`<div></div>`, 110, context.temp_allocator)),
			fmt.tprintf(`<!DOCTYPE html><body>%s<b><p>x</b>y</p>%s</body>`, strings.repeat(`<p>a</p>`, 110, context.temp_allocator), strings.repeat(`<p>b</p>`, 110, context.temp_allocator)),
			fmt.tprintf(`<!DOCTYPE html><body><select>%s<option selected><b>x</b></option><button><selectedcontent></selectedcontent></button></select></body>`, strings.repeat(`<option>o</option>`, 110, context.temp_allocator)),
		}
		for s, idx in tricky_steps {
			src := transmute([]u8)s
			for lim in ([?]u64{1, 2, 3, 4, 5, 6, 10, 500}) {
				opts := html.Options{budget = {steps = lim}}
				check_stream_parity(t, fmt.tprintf("tricky_steps/%d/s=%d", idx, lim), src, .Html, {}, opts)
				wdoc, werr := html.internal_build_doc_whole(src, .Html, {}, opts, context.allocator)
				if werr == nil {
					html.destroy(&wdoc)
				}
				verr := html.validate(src, .Html, opts, context.allocator)
				if werr != nil {
					testing.expectf(t, verr == werr, "validate tricky_steps/%d/s=%d: got=%v want=%v", idx, lim, verr, werr)
				}
			}
		}
	}

	@(test)
	stream_validate_pieces_bounds_peak_memory_and_matches_whole_text :: proc(t: ^testing.T) {
		testkit.deadline(t)
		defer free_all(context.temp_allocator)

		feed_b := strings.builder_make(context.temp_allocator)
		strings.write_string(&feed_b, `<!DOCTYPE html><html lang="en"><head><title>Pieces</title></head><body><main>`)
		for i in 0 ..< 2000 {
			fmt.sbprintf(&feed_b, `<article class="c" data-i="%d"><h2><a href="/s/%d">Title %d</a></h2><p>Body %d &amp; café.</p></article>`, i, i, i, i)
		}
		strings.write_string(&feed_b, `</main></body></html>`)
		feed_src := transmute([]u8)strings.to_string(feed_b)

		tbl_b := strings.builder_make(context.temp_allocator)
		strings.write_string(&tbl_b, `<!DOCTYPE html><html lang="en"><head><title>PiecesTbl</title></head><body><table><thead><tr><th>A</th><th>B</th></tr></thead><tbody>`)
		for i in 0 ..< 2000 {
			fmt.sbprintf(&tbl_b, `<tr class="r" data-r="%d"><td>%d</td><td>svc</td><td>200</td><td>ok</td></tr>`, i, i)
		}
		strings.write_string(&tbl_b, `</tbody></table></body></html>`)
		tbl_src := transmute([]u8)strings.to_string(tbl_b)

		run_pieces_validate :: proc(src: []u8, chunk_size: int, opts: html.Options, alloc: runtime.Allocator) -> (err: tape.Error, max_retained: u64) {
			p: tape.Pieces
			p.allocator = alloc
			defer tape.destroy(&p)
			o := opts
			o.pieces = &p
			to := u64(0)
			for {
				next_to := min(to + u64(chunk_size), u64(len(src)))
				p.from = p.keep
				p.last = next_to == u64(len(src))
				win := make([]u8, int(next_to - p.from), alloc)
				copy(win, src[p.from:next_to])
				err = html.validate(win, .Html, o, alloc)
				delete(win, alloc)
				to = next_to
				if err != nil || !p.more {
					break
				}
				if retained := to - p.keep; retained > max_retained {
					max_retained = retained
				}
			}
			return
		}

		// 1. Peak heap (including sliding window + Piece + Html_Tree + Validate_State) stays O(depth) (< 64 KiB)
		//    across both feed and 2,000-row table, with `steps = 0`, `steps = 1_000_000`, and `steps = 50`.
		Case :: struct {
			name:  string,
			src:   []u8,
			steps: u64,
		}
		cases := [?]Case {
			{"feed/no_steps", feed_src, 0},
			{"feed/steps_1M", feed_src, 1_000_000},
			{"feed/steps_50", feed_src, 50},
			{"table/no_steps", tbl_src, 0},
			{"table/steps_1M", tbl_src, 1_000_000},
			{"table/steps_50", tbl_src, 50},
		}
		for c in cases {
			opts := html.Options{budget = {steps = c.steps}}
			want := html.validate(c.src, .Html, opts, context.allocator)

			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			ta := mem.tracking_allocator(&track)
			got, max_ret := run_pieces_validate(c.src, 1024, opts, ta)
			peak := track.peak_memory_allocated
			leaked := track.current_memory_allocated
			bad_frees := len(track.bad_free_array)
			mem.tracking_allocator_destroy(&track)

			testing.expectf(t, got == want, "pieces validate %s: got=%v want=%v", c.name, got, want)
			testing.expectf(t, max_ret < 4096, "pieces validate %s: max_retained=%d, expected < 4096", c.name, max_ret)
			testing.expectf(t, peak < 64 * 1024, "pieces validate %s: peak=%d bytes, expected < 64 KiB", c.name, peak)
			testing.expectf(t, leaked == 0, "pieces validate %s: leaked %d bytes", c.name, leaked)
			testing.expectf(t, bad_frees == 0, "pieces validate %s: %d bad frees", c.name, bad_frees)
		}

		// 2. Fostered table parity in `validate` with `opts.pieces` (exercising `hold_spill` past entry 64).
		foster_rows := strings.repeat(`<tr class="r"><td>a</td><td>b</td></tr>`, 120, context.temp_allocator)
		foster_tbl := transmute([]u8)fmt.tprintf(
			`<!DOCTYPE html><body><table>%s<div><section><p>foster</p></section></div><tr><td>z</td></tr></table></body>`,
			foster_rows,
		)
		for lim in ([?]u64{0, 1, 4, 5, 6, 80, 125, 500}) {
			opts := html.Options{budget = {steps = lim}}
			want := html.validate(foster_tbl, .Html, opts, context.allocator)
			got, _ := run_pieces_validate(foster_tbl, 512, opts, context.allocator)
			testing.expectf(t, got == want, "pieces validate foster/steps=%d: got=%v want=%v", lim, got, want)
		}
	}
} else {
	_ :: runtime
	_ :: fmt
	_ :: mem
	_ :: slice
	_ :: strings
	_ :: testing
	_ :: html
	_ :: hook
	_ :: tape
	_ :: schema_check
	_ :: schema_rules
	_ :: testkit
}
