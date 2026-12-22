package html_tests

import "core:strings"
import "core:testing"
import "stury:formats/html"
import "stury:testkit"

@(private = "file")
rw_buf_sink :: proc(ctx: rawptr, bytes: []u8) -> bool {
	b := (^strings.Builder)(ctx)
	_, err := append(&b.buf, ..bytes)
	return err == nil
}

@(test)
html_rewriter_verbatim_passthrough_and_chunk_invariance :: proc(t: ^testing.T) {
	testkit.deadline(t)

	src := `<!DOCTYPE html><!-- hi --><div class='raw'   DATA-X=1><p>hello &amp; café</p><br><script>var a = 1 < 2; var s = "</scr";</script></div>`

	// Untouched pass-through produces byte-for-byte identical HTML across 1-byte, 3-byte, and whole-buffer chunks.
	for chunk_sz in ([]int{len(src), 7, 3, 1}) {
		out := strings.builder_make()
		defer strings.builder_destroy(&out)

		rw, err := html.rewriter_new(rw_buf_sink, &out)
		testing.expect_value(t, err.kind, html.Rewriter_Error_Kind.None)
		defer html.rewriter_free(rw)

		// Handler that never matches anything
		noop :: proc(_: rawptr, _: ^html.Rewriter_Element) -> bool { return true }
		testing.expect_value(t, html.rewriter_on_element(rw, "section.missing", noop).kind, html.Rewriter_Error_Kind.None)

		bytes := transmute([]u8)src
		for i := 0; i < len(bytes); i += chunk_sz {
			hi := min(i + chunk_sz, len(bytes))
			testing.expect_value(t, html.rewriter_write(rw, bytes[i:hi]).kind, html.Rewriter_Error_Kind.None)
		}
		testing.expect_value(t, html.rewriter_end(rw).kind, html.Rewriter_Error_Kind.None)
		testing.expectf(t, strings.to_string(out) == src, "chunk=%d:\ngot:  %q\nwant: %q", chunk_sz, strings.to_string(out), src)
	}
}

@(test)
html_rewriter_element_and_text_mutations :: proc(t: ^testing.T) {
	testkit.deadline(t)

	src := `<div id="main"><a href="http://ex.com">Go</a><span class="wrap"><b>keep</b></span><p class="drop">bye</p><p class="rep">old</p><h2 class="r">Title</h2><img src="x.png"></div>`

	// Run at both whole-buffer and 2-byte chunk granularity!
	for chunk_sz in ([]int{len(src), 2}) {
		out := strings.builder_make()
		defer strings.builder_destroy(&out)

		rw, err := html.rewriter_new(rw_buf_sink, &out)
		testing.expect_value(t, err.kind, html.Rewriter_Error_Kind.None)
		defer html.rewriter_free(rw)

		// 1. Rewrite `a[href^=http://]`: upgrade href, add rel, prepend/append, before/after, on_end_tag
		fix_link :: proc(_: rawptr, el: ^html.Rewriter_Element) -> bool {
			href, ok := html.element_get_attr(el, "href")
			if ok && strings.has_prefix(href, "http://") {
				_ = html.element_set_attr(el, "href", "https://ex.com")
				_ = html.element_set_attr(el, "rel", "noopener")
			}
			_ = html.element_before(el, "[", false)
			_ = html.element_prepend(el, "<i>", true)
			_ = html.element_append(el, "</i>", true)
			_ = html.element_after(el, "]", false)
			on_end :: proc(_: rawptr, et: ^html.Rewriter_End_Tag) -> bool {
				_ = html.end_tag_before(et, "!", false)
				return true
			}
			_ = html.element_on_end_tag(el, on_end)
			return true
		}
		testing.expect_value(t, html.rewriter_on_element(rw, `a[href^="http://"]`, fix_link).kind, html.Rewriter_Error_Kind.None)

		// 2. Unwrap `span.wrap` (`remove_and_keep_content`)
		unwrap :: proc(_: rawptr, el: ^html.Rewriter_Element) -> bool {
			html.element_remove_and_keep_content(el)
			return true
		}
		testing.expect_value(t, html.rewriter_on_element(rw, "span.wrap", unwrap).kind, html.Rewriter_Error_Kind.None)

		// 3. Remove `p.drop`
		drop_el :: proc(_: rawptr, el: ^html.Rewriter_Element) -> bool {
			html.element_remove(el)
			return true
		}
		testing.expect_value(t, html.rewriter_on_element(rw, "p.drop", drop_el).kind, html.Rewriter_Error_Kind.None)

		// 4. Replace `p.rep`
		rep_el :: proc(_: rawptr, el: ^html.Rewriter_Element) -> bool {
			_ = html.element_replace(el, "<em>new</em>", true)
			return true
		}
		testing.expect_value(t, html.rewriter_on_element(rw, "p.rep", rep_el).kind, html.Rewriter_Error_Kind.None)

		// 5. Rename `h2.r` -> `h3`, remove class, set_inner with escaped text
		rename_h2 :: proc(_: rawptr, el: ^html.Rewriter_Element) -> bool {
			_ = html.element_set_tag_name(el, "h3")
			_ = html.element_remove_attr(el, "class")
			_ = html.element_set_inner(el, "A & B", false)
			return true
		}
		testing.expect_value(t, html.rewriter_on_element(rw, "h2.r", rename_h2).kind, html.Rewriter_Error_Kind.None)

		// 6. Void element `img`: add loading="lazy" and after
		fix_img :: proc(_: rawptr, el: ^html.Rewriter_Element) -> bool {
			_ = html.element_set_attr(el, "loading", "lazy")
			_ = html.element_after(el, "<hr>", true)
			return true
		}
		testing.expect_value(t, html.rewriter_on_element(rw, "img", fix_img).kind, html.Rewriter_Error_Kind.None)

		// 7. Text handler on `b`: accumulate across chunks and emit uppercased on `is_last`!
		Acc :: struct { buf: strings.Builder }
		acc := Acc{buf = strings.builder_make()}
		defer strings.builder_destroy(&acc.buf)
		up_text :: proc(ctx: rawptr, tc: ^html.Rewriter_Text) -> bool {
			a := (^Acc)(ctx)
			_, _ = append(&a.buf.buf, ..html.text_bytes(tc))
			if html.text_is_last(tc) {
				up := strings.to_upper(strings.to_string(a.buf))
				defer delete(up)
				_ = html.text_replace(tc, up, false)
				strings.builder_reset(&a.buf)
			} else {
				html.text_remove(tc)
			}
			return true
		}
		testing.expect_value(t, html.rewriter_on_text(rw, "b", up_text, &acc).kind, html.Rewriter_Error_Kind.None)

		bytes := transmute([]u8)src
		for i := 0; i < len(bytes); i += chunk_sz {
			hi := min(i + chunk_sz, len(bytes))
			testing.expect_value(t, html.rewriter_write(rw, bytes[i:hi]).kind, html.Rewriter_Error_Kind.None)
		}
		testing.expect_value(t, html.rewriter_end(rw).kind, html.Rewriter_Error_Kind.None)

		want := `<div id="main">[<a href="https://ex.com" rel="noopener"><i>Go</i>!</a>]<b>KEEP</b><em>new</em><h3>A &amp; B</h3><img src="x.png" loading="lazy"><hr></div>`
		testing.expectf(t, strings.to_string(out) == want, "chunk=%d:\ngot:  %s\nwant: %s", chunk_sz, strings.to_string(out), want)
	}
}

@(test)
html_rewriter_selectors_lookahead_rejection_and_bounds :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Eagerly reject lookahead pseudo-classes with `.Unsupported`.
	{
		out := strings.builder_make()
		defer strings.builder_destroy(&out)
		rw, _ := html.rewriter_new(rw_buf_sink, &out)
		defer html.rewriter_free(rw)
		noop :: proc(_: rawptr, _: ^html.Rewriter_Element) -> bool { return true }
		for bad in ([]string{"div:has(p)", "li:last-child", "li:nth-last-child(2)", "li:only-child", "div:empty", "p:last-of-type"}) {
			e := html.rewriter_on_element(rw, bad, noop)
			testing.expectf(t, e.kind == .Unsupported, "%q: got %v", bad, e)
		}
	}

	// 2. Streaming combinators: `+`, `~`, `:nth-child(even)`, `:first-of-type`, `:is`, `:not`.
	{
		out := strings.builder_make()
		defer strings.builder_destroy(&out)
		rw, _ := html.rewriter_new(rw_buf_sink, &out)
		defer html.rewriter_free(rw)

		mark :: proc(_: rawptr, el: ^html.Rewriter_Element) -> bool {
			_ = html.element_set_attr(el, "data-hit", "1")
			return true
		}
		testing.expect_value(t, html.rewriter_on_element(rw, "h1 + p, li:nth-child(even)", mark).kind, html.Rewriter_Error_Kind.None)
		src := `<div><h1>H</h1><p>after</p><p>second</p><ul><li>1</li><li>2</li><li>3</li><li>4</li></ul></div>`
		testing.expect_value(t, html.rewriter_write(rw, transmute([]u8)src).kind, html.Rewriter_Error_Kind.None)
		testing.expect_value(t, html.rewriter_end(rw).kind, html.Rewriter_Error_Kind.None)
		want := `<div><h1>H</h1><p data-hit="1">after</p><p>second</p><ul><li>1</li><li data-hit="1">2</li><li>3</li><li data-hit="1">4</li></ul></div>`
		testing.expect_value(t, strings.to_string(out), want)
	}

	// 3. `max_depth` bound triggers `.Depth_Exceeded` cleanly.
	{
		out := strings.builder_make()
		defer strings.builder_destroy(&out)
		rw, _ := html.rewriter_new(rw_buf_sink, &out, {max_depth = 3})
		defer html.rewriter_free(rw)
		err := html.rewriter_write(rw, transmute([]u8)string(`<a><b><c><d/></c></b></a>`))
		testing.expect_value(t, err.kind, html.Rewriter_Error_Kind.Depth_Exceeded)
	}

	// 4. `max_buffer_bytes` bound triggers `.Buffer_Exceeded` cleanly on huge unclosed tag.
	{
		out := strings.builder_make()
		defer strings.builder_destroy(&out)
		rw, _ := html.rewriter_new(rw_buf_sink, &out, {max_buffer_bytes = 16})
		defer html.rewriter_free(rw)
		err := html.rewriter_write(rw, transmute([]u8)string(`<div class="01234567890123456789`))
		testing.expect_value(t, err.kind, html.Rewriter_Error_Kind.Buffer_Exceeded)
	}
}

@(test)
html_rewriter_hardening_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Multi-handler attribute mutation must not UAF subsequent element or text handlers.
	{
		out := strings.builder_make()
		defer strings.builder_destroy(&out)
		rw, err := html.rewriter_new(rw_buf_sink, &out)
		testing.expect_value(t, err.kind, html.Rewriter_Error_Kind.None)
		defer html.rewriter_free(rw)

		h1 :: proc(_: rawptr, el: ^html.Rewriter_Element) -> bool {
			_ = html.element_set_attr(el, "href", "https://new")
			_ = html.element_remove_attr(el, "data-old")
			return true
		}
		h2 :: proc(_: rawptr, el: ^html.Rewriter_Element) -> bool {
			_ = html.element_set_attr(el, "data-h2", "1")
			return true
		}
		th :: proc(_: rawptr, tc: ^html.Rewriter_Text) -> bool {
			if len(html.text_bytes(tc)) > 0 {
				_ = html.text_after(tc, "!", false)
			}
			return true
		}
		testing.expect_value(t, html.rewriter_on_element(rw, `a[href="http://old"]`, h1).kind, html.Rewriter_Error_Kind.None)
		testing.expect_value(t, html.rewriter_on_element(rw, `a[data-old="1"]`, h2).kind, html.Rewriter_Error_Kind.None)
		testing.expect_value(t, html.rewriter_on_text(rw, `a[href="http://old"]`, th).kind, html.Rewriter_Error_Kind.None)
		src := `<a href="http://old" data-old="1">hi</a>`
		testing.expect_value(t, html.rewriter_write(rw, transmute([]u8)src).kind, html.Rewriter_Error_Kind.None)
		testing.expect_value(t, html.rewriter_end(rw).kind, html.Rewriter_Error_Kind.None)
		testing.expect_value(t, strings.to_string(out), `<a href="https://new" data-h2="1">hi!</a>`)
	}

	// 2. Reject invalid tag and attribute names (XSS/injection guard).
	{
		out := strings.builder_make()
		defer strings.builder_destroy(&out)
		rw, _ := html.rewriter_new(rw_buf_sink, &out)
		defer html.rewriter_free(rw)
		Check_Ctx :: struct { t: ^testing.T }
		cctx := Check_Ctx{t = t}
		validate :: proc(ctx: rawptr, el: ^html.Rewriter_Element) -> bool {
			tt := (^Check_Ctx)(ctx).t
			for bad_tag in ([]string{"", "1div", "div><script>", "a b", "a/b", "a=b", "a\"b"}) {
				testing.expect_value(tt, html.element_set_tag_name(el, bad_tag).kind, html.Rewriter_Error_Kind.Invalid_Arg)
			}
			for bad_attr in ([]string{"", `x="1" onclick`, "a b", "a=b", "a>b", "a/b", "a\x00b"}) {
				testing.expect_value(tt, html.element_set_attr(el, bad_attr, "v").kind, html.Rewriter_Error_Kind.Invalid_Arg)
			}
			testing.expect_value(tt, html.element_set_tag_name(el, "my-el_1").kind, html.Rewriter_Error_Kind.None)
			testing.expect_value(tt, html.element_set_attr(el, "data-ok_1", "v").kind, html.Rewriter_Error_Kind.None)
			return true
		}
		testing.expect_value(t, html.rewriter_on_element(rw, "div", validate, &cctx).kind, html.Rewriter_Error_Kind.None)
		testing.expect_value(t, html.rewriter_write(rw, transmute([]u8)string(`<div>x</div>`)).kind, html.Rewriter_Error_Kind.None)
		testing.expect_value(t, html.rewriter_end(rw).kind, html.Rewriter_Error_Kind.None)
		testing.expect_value(t, strings.to_string(out), `<my-el_1 data-ok_1="v">x</my-el_1>`)
	}

	// 3. Rawtext-to-Data split boundary: `</script><div id="0123456789` must not drop `<div`.
	{
		out := strings.builder_make()
		defer strings.builder_destroy(&out)
		rw, _ := html.rewriter_new(rw_buf_sink, &out)
		defer html.rewriter_free(rw)
		testing.expect_value(t, html.rewriter_write(rw, transmute([]u8)string(`<script>var x=1;`)).kind, html.Rewriter_Error_Kind.None)
		testing.expect_value(t, html.rewriter_write(rw, transmute([]u8)string(`</script><div id="0123456789`)).kind, html.Rewriter_Error_Kind.None)
		testing.expect_value(t, html.rewriter_write(rw, transmute([]u8)string(`">ok</div>`)).kind, html.Rewriter_Error_Kind.None)
		testing.expect_value(t, html.rewriter_end(rw).kind, html.Rewriter_Error_Kind.None)
		testing.expect_value(t, strings.to_string(out), `<script>var x=1;</script><div id="0123456789">ok</div>`)
	}

	// 4. Abruptly closed comments (`<!-->`, `<!--->`, `--!>`) and unquoted `="` attrs do not stall `max_buffer_bytes`.
	{
		src := `<!-->a<!--->b<!-- c --!>d<a href=http://x?a="1>e</a>`
		for chunk_sz in ([]int{len(src), 7, 3, 1}) {
			out := strings.builder_make()
			defer strings.builder_destroy(&out)
			rw, _ := html.rewriter_new(rw_buf_sink, &out, {max_buffer_bytes = 32})
			defer html.rewriter_free(rw)
			bytes := transmute([]u8)src
			for i := 0; i < len(bytes); i += chunk_sz {
				hi := min(i + chunk_sz, len(bytes))
				testing.expect_value(t, html.rewriter_write(rw, bytes[i:hi]).kind, html.Rewriter_Error_Kind.None)
			}
			testing.expect_value(t, html.rewriter_end(rw).kind, html.Rewriter_Error_Kind.None)
			testing.expectf(t, strings.to_string(out) == src, "chunk=%d got=%q", chunk_sz, strings.to_string(out))
		}
	}

	// 5. Carried token followed by chunk larger than `max_buffer_bytes` drains cleanly without bypassing limit.
	{
		out := strings.builder_make()
		defer strings.builder_destroy(&out)
		rw, _ := html.rewriter_new(rw_buf_sink, &out, {max_buffer_bytes = 24})
		defer html.rewriter_free(rw)
		big := strings.builder_make()
		defer strings.builder_destroy(&big)
		strings.write_string(&big, "div>")
		for _ in 0 ..< 20 {
			strings.write_string(&big, `<p class="long-complete-tag">ok</p>`)
		}
		strings.write_string(&big, "</div>")
		testing.expect_value(t, html.rewriter_write(rw, transmute([]u8)string("<")).kind, html.Rewriter_Error_Kind.None)
		testing.expect_value(t, html.rewriter_write(rw, big.buf[:]).kind, html.Rewriter_Error_Kind.None)
		testing.expect_value(t, html.rewriter_end(rw).kind, html.Rewriter_Error_Kind.None)
		testing.expect(t, strings.has_prefix(strings.to_string(out), `<div><p class="long-complete-tag">ok</p>`))
		testing.expect(t, strings.has_suffix(strings.to_string(out), `</div>`))
	}

	// 6. `element_remove`/`text_remove` after `replace`, `remove_and_keep_content` + `append`, and case-only `set_tag_name`.
	{
		out := strings.builder_make()
		defer strings.builder_destroy(&out)
		rw, _ := html.rewriter_new(rw_buf_sink, &out)
		defer html.rewriter_free(rw)

		rep_then_rem :: proc(_: rawptr, el: ^html.Rewriter_Element) -> bool {
			_ = html.element_replace(el, "GHOST", false)
			html.element_remove(el)
			return true
		}
		txt_rep_then_rem :: proc(_: rawptr, tc: ^html.Rewriter_Text) -> bool {
			_ = html.text_replace(tc, "GHOST", false)
			html.text_remove(tc)
			return true
		}
		unwrap_append :: proc(_: rawptr, el: ^html.Rewriter_Element) -> bool {
			html.element_remove_and_keep_content(el)
			_ = html.element_prepend(el, "[", false)
			_ = html.element_append(el, "]", false)
			return true
		}
		lower_div :: proc(_: rawptr, el: ^html.Rewriter_Element) -> bool {
			_ = html.element_set_tag_name(el, "div")
			return true
		}
		testing.expect_value(t, html.rewriter_on_element(rw, "i", rep_then_rem).kind, html.Rewriter_Error_Kind.None)
		testing.expect_value(t, html.rewriter_on_text(rw, "u", txt_rep_then_rem).kind, html.Rewriter_Error_Kind.None)
		testing.expect_value(t, html.rewriter_on_element(rw, "span", unwrap_append).kind, html.Rewriter_Error_Kind.None)
		testing.expect_value(t, html.rewriter_on_element(rw, "div", lower_div).kind, html.Rewriter_Error_Kind.None)
		src := `<DIV><i>x</i><u>y</u><span>ok</span></DIV>`
		testing.expect_value(t, html.rewriter_write(rw, transmute([]u8)src).kind, html.Rewriter_Error_Kind.None)
		testing.expect_value(t, html.rewriter_end(rw).kind, html.Rewriter_Error_Kind.None)
		testing.expect_value(t, strings.to_string(out), `<div><u></u>[ok]</div>`)
	}

	// 7. Negative options rejected with `.Invalid_Arg`, and `max_memory` latches `.Memory_Exceeded`.
	{
		out := strings.builder_make()
		defer strings.builder_destroy(&out)
		_, e1 := html.rewriter_new(rw_buf_sink, &out, {max_depth = -1})
		_, e2 := html.rewriter_new(rw_buf_sink, &out, {max_buffer_bytes = -1})
		_, e3 := html.rewriter_new(rw_buf_sink, &out, {max_memory = -1})
		testing.expect_value(t, e1.kind, html.Rewriter_Error_Kind.Invalid_Arg)
		testing.expect_value(t, e2.kind, html.Rewriter_Error_Kind.Invalid_Arg)
		testing.expect_value(t, e3.kind, html.Rewriter_Error_Kind.Invalid_Arg)

		rw, err := html.rewriter_new(rw_buf_sink, &out, {max_memory = 8192})
		testing.expect_value(t, err.kind, html.Rewriter_Error_Kind.None)
		defer html.rewriter_free(rw)
		big_attr :: proc(_: rawptr, el: ^html.Rewriter_Element) -> bool {
			buf: [16384]u8
			for &b in buf { b = 'a' }
			return html.element_set_attr(el, "data-big", string(buf[:])).kind == .None
		}
		testing.expect_value(t, html.rewriter_on_element(rw, "p", big_attr).kind, html.Rewriter_Error_Kind.None)
		werr := html.rewriter_write(rw, transmute([]u8)string(`<p>hi</p>`))
		testing.expect_value(t, werr.kind, html.Rewriter_Error_Kind.Memory_Exceeded)
	}
}

@(test)
rewriter_script_escaped_comment_chunk_boundaries :: proc(t: ^testing.T) {
	testkit.deadline(t)

	run_chunks :: proc(t: ^testing.T, src: string, step: int, split_at: int) -> string {
		out := strings.builder_make()
		rw, err := html.rewriter_new(rw_buf_sink, &out)
		testing.expect_value(t, err.kind, html.Rewriter_Error_Kind.None)
		defer html.rewriter_free(rw)

		tag_p :: proc(_: rawptr, el: ^html.Rewriter_Element) -> bool {
			return html.element_set_attr(el, "data-hit", "1").kind == .None
		}
		tag_s :: proc(_: rawptr, el: ^html.Rewriter_Element) -> bool {
			return html.element_set_attr(el, "data-js", "1").kind == .None
		}
		testing.expect_value(t, html.rewriter_on_element(rw, "p.after", tag_p).kind, html.Rewriter_Error_Kind.None)
		testing.expect_value(t, html.rewriter_on_element(rw, "script", tag_s).kind, html.Rewriter_Error_Kind.None)

		bytes := transmute([]u8)src
		if split_at > 0 {
			testing.expect_value(t, html.rewriter_write(rw, bytes[:split_at]).kind, html.Rewriter_Error_Kind.None)
			testing.expect_value(t, html.rewriter_write(rw, bytes[split_at:]).kind, html.Rewriter_Error_Kind.None)
		} else {
			for i := 0; i < len(bytes); i += step {
				hi := min(i + step, len(bytes))
				testing.expect_value(t, html.rewriter_write(rw, bytes[i:hi]).kind, html.Rewriter_Error_Kind.None)
			}
		}
		testing.expect_value(t, html.rewriter_end(rw).kind, html.Rewriter_Error_Kind.None)
		return strings.to_string(out)
	}

	cases := [?]struct {
		src:  string,
		want: string,
	}{
		{
			`<div><script>var a = "<!-- <script>alert(1)</script> -->"; var b = 2;</script><p class="after">hi</p></div>`,
			`<div><script data-js="1">var a = "<!-- <script>alert(1)</script> -->"; var b = 2;</script><p class="after" data-hit="1">hi</p></div>`,
		},
		{
			`<script>var x = "<!-- <script>a</script>b</script><p class="after">ok</p>`,
			`<script data-js="1">var x = "<!-- <script>a</script>b</script><p class="after" data-hit="1">ok</p>`,
		},
		{
			`<script><!-->var k=1;<!---><script>x</script><p class="after">z</p>`,
			`<script data-js="1"><!-->var k=1;<!---><script>x</script><p class="after" data-hit="1">z</p>`,
		},
	}

	for c in cases {
		single := run_chunks(t, c.src, len(c.src), 0)
		defer delete(single)
		testing.expect_value(t, single, c.want)
		for step in ([]int{1, 2, 3, 5, 7, 13}) {
			got := run_chunks(t, c.src, step, 0)
			defer delete(got)
			testing.expectf(t, got == c.want, "step=%d: got %q want %q", step, got, c.want)
		}
		for sp in 1 ..< len(c.src) {
			got := run_chunks(t, c.src, 0, sp)
			defer delete(got)
			testing.expectf(t, got == c.want, "split=%d: got %q want %q", sp, got, c.want)
		}
	}

	// Foreign self-closing tags (G271-F02) and legacy void `<frame>` (G273-F04) do not exhaust max_depth.
	for tc in ([?]struct{ src, want_sel, want_out: string }{
		{strings.concatenate({"<svg>", strings.repeat(`<path d="M0 0"/>`, 600, context.temp_allocator), "</svg>"}, context.temp_allocator), "path", "!"},
		{strings.concatenate({"<frameset>", strings.repeat("<frame>", 600, context.temp_allocator), "</frameset>"}, context.temp_allocator), "frame", ""},
	}) {
		out := strings.builder_make(context.temp_allocator)
		rw, rerr := html.rewriter_new(rw_buf_sink, &out)
		testing.expect_value(t, rerr.kind, html.Rewriter_Error_Kind.None)
		defer html.rewriter_free(rw)
		if tc.want_out != "" {
			after_bang :: proc(_: rawptr, el: ^html.Rewriter_Element) -> bool { return html.element_after(el, "!").kind == .None }
			testing.expect_value(t, html.rewriter_on_element(rw, tc.want_sel, after_bang).kind, html.Rewriter_Error_Kind.None)
		}
		testing.expect_value(t, html.rewriter_write(rw, transmute([]u8)tc.src).kind, html.Rewriter_Error_Kind.None)
		testing.expect_value(t, html.rewriter_end(rw).kind, html.Rewriter_Error_Kind.None)
		if tc.want_out != "" { testing.expect(t, strings.contains(strings.to_string(out), `d="M0 0"/>!`)) }
	}
}

@(test)
rewriter_ampersand_in_preceding_tag_chunk_invariance :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Regression: `rw_trim_tail_ref` must not scan back across a completed tag (`>`) into
	// an `&` inside a tag name or attribute value, and end tags with quoted attributes containing
	// `>` must use HTML5 attribute scanning rather than stopping at the first `>`.
	cases := [?]struct {
		src:  string,
		want: string,
	}{
		{`<!d><scrip&t>!doctype>`, `<!d><scrip&t>!doctype>`},
		{`<a href="x&y">hello`, `<a href="x&y">hello`},
		{`<title data-x="a&b">plain text`, `<title data-x="a&b">plain text`},
		{`<div>hi</ido a='>tail`, `<div>hi`},
		{`<div>hi</div a=">">after`, `<div>hi</div a=">">after`},
		{`<title>hi</title a=">">after`, `<title>hi</title a=">">after`},
		{`<script>var x=1;</script a=">">after`, `<script>var x=1;</script a=">">after`},
		{`<style>a{color:red}</style a='>'>after`, `<style>a{color:red}</style a='>'>after`},
	}
	for c in cases {
		bytes := transmute([]u8)c.src
		for step in ([]int{len(bytes), 1, 2, 3, 4, 7}) {
			out := strings.builder_make()
			defer strings.builder_destroy(&out)
			rw, err := html.rewriter_new(rw_buf_sink, &out)
			testing.expect_value(t, err.kind, html.Rewriter_Error_Kind.None)
			defer html.rewriter_free(rw)
			for i := 0; i < len(bytes); i += step {
				hi := min(i + step, len(bytes))
				testing.expect_value(t, html.rewriter_write(rw, bytes[i:hi]).kind, html.Rewriter_Error_Kind.None)
			}
			testing.expect_value(t, html.rewriter_end(rw).kind, html.Rewriter_Error_Kind.None)
			testing.expectf(t, strings.to_string(out) == c.want, "src=%q step=%d: got %q want %q", c.src, step, strings.to_string(out), c.want)
		}
	}

	// Empty end tag (`</>`) inside a text run must keep one logical text node across all chunk sizes.
	{
		src := `<div><p>d</> p</p></div>`
		want := `<div><p>[d p.</p></div>`
		bytes := transmute([]u8)src
		for step in ([]int{len(bytes), 1, 2, 3, 4, 7}) {
			out := strings.builder_make()
			defer strings.builder_destroy(&out)
			rw, err := html.rewriter_new(rw_buf_sink, &out)
			testing.expect_value(t, err.kind, html.Rewriter_Error_Kind.None)
			defer html.rewriter_free(rw)

			Txt_State :: struct { in_text: bool }
			st: Txt_State
			wrap_text :: proc(ctx: rawptr, tc: ^html.Rewriter_Text) -> bool {
				s := (^Txt_State)(ctx)
				is_first := !s.in_text
				is_last := html.text_is_last(tc)
				s.in_text = !is_last
				if is_first { _ = html.text_before(tc, "[", false) }
				if is_last { _ = html.text_after(tc, ".", false) }
				return true
			}
			testing.expect_value(t, html.rewriter_on_text(rw, "div > p", wrap_text, &st).kind, html.Rewriter_Error_Kind.None)
			for i := 0; i < len(bytes); i += step {
				hi := min(i + step, len(bytes))
				testing.expect_value(t, html.rewriter_write(rw, bytes[i:hi]).kind, html.Rewriter_Error_Kind.None)
			}
			testing.expect_value(t, html.rewriter_end(rw).kind, html.Rewriter_Error_Kind.None)
			testing.expectf(t, strings.to_string(out) == want, "step=%d: got %q want %q", step, strings.to_string(out), want)
		}
	}
}
