package stury_tests

import "base:runtime"
import "core:strings"
import "core:testing"
import "stury:formats/html"
import "stury:lib/query"
import "stury:stury"
import "stury:testkit"
import "stury:formats/xml"

@(test)
xpath_embed_in_jq_and_sql_and_facade :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Collect :: struct {
		items: [dynamic]string,
	}
	emit_cb :: proc(ctx: rawptr, out_json: []u8) -> bool {
		c := (^Collect)(ctx)
		append(&c.items, strings.clone(string(out_json)))
		return true
	}
	free_items :: proc(items: ^[dynamic]string) {
		for s in items { delete(s) }
		delete(items^)
	}

	doc := `<catalog><book id="1"><title>Dune</title><price>15</price></book><book id="2"><title>Neuromancer</title><price>25</price></book></catalog>`

	// 1. Direct `stury.xpath_compile` + `stury.xpath_eval`.
	{
		xp, xerr := stury.xpath_compile(`//book[price > 20]/title/text()`)
		testing.expect_value(t, xerr.kind, stury.Xpath_Compile_Error{}.kind)
		defer stury.xpath_destroy(xp)

		col: Collect
		defer free_items(&col.items)
		res := stury.xpath_eval(xp, transmute([]u8)doc, xml.Spec.Xml, emit_cb, &col)
		defer stury.xpath_eval_result_destroy(&res)
		testing.expect_value(t, res.err, stury.Query_Error.None)
		testing.expect_value(t, len(col.items), 1)
		if len(col.items) == 1 {
			testing.expect_value(t, col.items[0], `"Neuromancer"`)
		}
	}

	// 2. `~xpath(...)` embedded inside `jq`.
	{
		jp, errs := stury.jq_compile(`[~xpath("//book/title/text()")]`)
		testing.expectf(t, jp != nil && len(errs) == 0, "jq compile: %v", errs)
		defer stury.jq_destroy(jp)

		col: Collect
		defer free_items(&col.items)
		res := stury.jq_run(jp, transmute([]u8)doc, xml.Spec.Xml, emit_cb, &col)
		defer stury.jq_run_result_destroy(&res)
		testing.expectf(t, res.err == .None, "jq run: %v %q", res.err, res.message)
		testing.expect_value(t, len(col.items), 1)
		if len(col.items) == 1 {
			testing.expect_value(t, col.items[0], `["Dune","Neuromancer"]`)
		}
	}

	// 3. `~xpath(...)` on sub-element piped from `~css(...)` inside `jq` (relative + parent navigation).
	{
		jp, errs := stury.jq_compile(`~css("book") | {id: ~xpath("@id"), title: ~xpath("title/text()")}`)
		testing.expectf(t, jp != nil && len(errs) == 0, "jq compile: %v", errs)
		defer stury.jq_destroy(jp)

		col: Collect
		defer free_items(&col.items)
		res := stury.jq_run(jp, transmute([]u8)doc, xml.Spec.Xml, emit_cb, &col)
		defer stury.jq_run_result_destroy(&res)
		testing.expectf(t, res.err == .None, "jq run: %v %q", res.err, res.message)
		testing.expect_value(t, len(col.items), 2)
		if len(col.items) == 2 {
			testing.expect_value(t, col.items[0], `{"id":"1","title":"Dune"}`)
			testing.expect_value(t, col.items[1], `{"id":"2","title":"Neuromancer"}`)
		}
	}

	// 4. `~xpath(...)` embedded inside `sql` (`FROM ~xpath(...)`).
	{
		sp, serr := stury.sql_compile(`SELECT title, price FROM ~xpath('//book') ORDER BY title`)
		testing.expectf(t, sp != nil && serr.kind == .None, "sql compile: %v", serr)
		defer stury.sql_destroy(sp)

		col: Collect
		defer free_items(&col.items)
		res := stury.sql_eval(sp, transmute([]u8)doc, xml.Spec.Xml, emit_cb, &col)
		defer stury.sql_eval_result_destroy(&res)
		testing.expectf(t, res.err == .None, "sql eval: %v %q", res.err, res.message)
		testing.expect_value(t, len(col.items), 2)
		if len(col.items) == 2 {
			testing.expect_value(t, col.items[0], `{"title":"Dune","price":"15"}`)
			testing.expect_value(t, col.items[1], `{"title":"Neuromancer","price":"25"}`)
		}
	}

	// 5. HTML case-folding via `stury.xpath_eval`.
	{
		xp, xerr := stury.xpath_compile(`count(//li)`)
		testing.expect(t, xerr.kind == .None)
		defer stury.xpath_destroy(xp)

		col: Collect
		defer free_items(&col.items)
		hdoc := `<ul><LI>a</LI><LI>b</LI></ul>`
		res := stury.xpath_eval(xp, transmute([]u8)hdoc, html.Spec.Html, emit_cb, &col)
		defer stury.xpath_eval_result_destroy(&res)
		testing.expect_value(t, res.err, stury.Query_Error.None)
		testing.expect_value(t, len(col.items), 1)
		if len(col.items) == 1 {
			testing.expect_value(t, col.items[0], `2`)
		}
	}

	// 6. XInclude `xpointer(...)` wired via `stury.xinclude_xpointer_xpath`.
	{
		load_fn :: proc(_: rawptr, _: string, href: string, alloc: runtime.Allocator) -> ([]u8, string, xml.Xinclude_Load_Status) {
			if href != "items.xml" { return nil, "", .Not_Found }
			raw := `<items><item keep="yes">A</item><item keep="no">B</item><item keep="yes">C</item></items>`
			b := make([]u8, len(raw), alloc)
			copy(b, raw)
			r, _ := strings.clone(href, alloc)
			return b, r, .Ok
		}
		src := `<out xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="items.xml" xpointer="xpointer(//item[@keep='yes'])"/></out>`
		expanded, changed, xerr := xml.expand_xinclude(transmute([]u8)src, {
			base_uri    = "main.xml",
			load        = load_fn,
			xpointer    = stury.xinclude_xpointer_xpath,
			no_xml_base = true,
		})
		defer if changed { delete(expanded) }
		testing.expect_value(t, xerr.kind, xml.Xinclude_Error_Kind.None)
		testing.expect_value(t, string(expanded), `<out xmlns:xi="http://www.w3.org/2001/XInclude"><item keep="yes">A</item><item keep="yes">C</item></out>`)
	}
}

@(test)
xpath_eval_budget_and_oom_classification :: proc(t: ^testing.T) {
	testkit.deadline(t)

	xp, xerr := stury.xpath_compile(`//item/text()`)
	testing.expect_value(t, xerr.kind, stury.Xpath_Compile_Error{}.kind)
	defer stury.xpath_destroy(xp)

	// 1. Nil args to `xpath_eval_doc` return `.Bad_Option`.
	err_nil, _ := stury.xpath_eval_doc(nil, nil, nil, nil, nil)
	testing.expect_value(t, err_nil, stury.Query_Error.Bad_Option)

	// 2. Tight memory budget fails with `.Exceeded` (including `bridge.buf` JSON emission).
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	strings.write_string(&b, "<root><item>")
	for _ in 0 ..< 4096 { strings.write_byte(&b, 'x') }
	strings.write_string(&b, "</item></root>")

	noop :: proc(_: rawptr, _: []u8) -> bool { return true }
	res_mem := stury.xpath_eval(xp, b.buf[:], xml.Spec.Xml, noop, nil, {budget = {memory = 256}})
	defer stury.xpath_eval_result_destroy(&res_mem)
	testing.expect_value(t, res_mem.err, stury.Query_Error.Exceeded)

	// 3. Step budget exhaustion returns `.Exceeded`, and `.Exceeded` from `xpath.eval` preserves diagnostic text.
	xp_steps, serr := stury.xpath_compile(`//item`)
	testing.expect_value(t, serr.kind, stury.Xpath_Compile_Error{}.kind)
	defer stury.xpath_destroy(xp_steps)
	res_steps := stury.xpath_eval(xp_steps, b.buf[:], xml.Spec.Xml, noop, nil, {budget = {steps = 1}})
	defer stury.xpath_eval_result_destroy(&res_steps)
	testing.expect_value(t, res_steps.err, stury.Query_Error.Exceeded)

	// Tight memory budget that passes `engine.build` and trips inside `xpath.eval` preserves `res.message`.
	doc_msg := `<root><item>alpha</item><item>beta</item></root>`
	saw_exc_msg := false
	for mem in ([]u64{1024, 2048, 3072, 4096}) {
		r := stury.xpath_eval(xp, transmute([]u8)doc_msg, xml.Spec.Xml, noop, nil, {budget = {memory = mem}})
		defer stury.xpath_eval_result_destroy(&r)
		if r.err == .Exceeded && len(r.message) > 0 {
			saw_exc_msg = true
			break
		}
	}
	testing.expect(t, saw_exc_msg)

	// 4. Unbounded raw OOM (`budget.memory == 0`) reports `.No_Memory`, not `.Exceeded`.
	Fail_Alloc :: struct {
		parent: runtime.Allocator,
		left:   int,
	}
	fail_proc :: proc(
		data: rawptr,
		mode: runtime.Allocator_Mode,
		size, alignment: int,
		old_memory: rawptr,
		old_size: int,
		loc := #caller_location,
	) -> ([]u8, runtime.Allocator_Error) {
		fa := (^Fail_Alloc)(data)
		if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
			if fa.left <= 0 {
				return nil, .Out_Of_Memory
			}
			fa.left -= 1
		}
		return fa.parent.procedure(fa.parent.data, mode, size, alignment, old_memory, old_size, loc)
	}
	doc_small := `<root><item>hello</item><item>world</item></root>`
	saw_no_mem := false
	for limit in 0 ..< 40 {
		fa := Fail_Alloc{parent = context.allocator, left = limit}
		alloc := runtime.Allocator{procedure = fail_proc, data = &fa}
		r := stury.xpath_eval(xp, transmute([]u8)doc_small, xml.Spec.Xml, noop, nil, {}, alloc)
		defer stury.xpath_eval_result_destroy(&r)
		if r.err == .None {
			break
		}
		testing.expectf(t, r.err == .No_Memory, "limit=%d: got %v (%q), want .No_Memory", limit, r.err, r.message)
		saw_no_mem = true
	}
	testing.expect(t, saw_no_mem)

	// 5. `xpath_eval_doc` distinguishes eval-phase allocator OOM (`.No_Memory`) from budget `.Exceeded`.
	{
		xp_cmp, cerr := stury.xpath_compile(`concat(//item[1], '-', //item[2], '-', //item[. = //item][1])`)
		testing.expect_value(t, cerr.kind, stury.Xpath_Compile_Error{}.kind)
		defer stury.xpath_destroy(xp_cmp)

		doc_ok, berr := xml.build(transmute([]u8)doc_small)
		testing.expect(t, berr == nil)
		defer xml.destroy(&doc_ok)

		emit_rel :: proc(ctx: rawptr, v: query.Value) -> bool {
			query.release((^query.Heap)(ctx), v)
			return true
		}

		saw_doc_oom := false
		reached_ok := false
		for limit in 0 ..< 80 {
			fa := Fail_Alloc{parent = context.allocator, left = limit}
			alloc := runtime.Allocator{procedure = fail_proc, data = &fa}
			h: query.Heap
			query.heap_init(&h, alloc)
			defer query.heap_destroy(&h)
			derr, dmsg := stury.xpath_eval_doc(xp_cmp, &h, &doc_ok, nil, emit_rel, &h)
			if derr == .None {
				reached_ok = true
				break
			}
			testing.expectf(t, derr == .No_Memory, "xpath_eval_doc limit=%d: got %v (%q), want .No_Memory", limit, derr, dmsg)
			saw_doc_oom = true
		}
		testing.expect(t, saw_doc_oom && reached_ok)

		h_step: query.Heap
		query.heap_init(&h_step, context.allocator)
		defer query.heap_destroy(&h_step)
		step_err, _ := stury.xpath_eval_doc(xp_cmp, &h_step, &doc_ok, nil, emit_rel, &h_step, {budget = {steps = 1}})
		testing.expect_value(t, step_err, stury.Query_Error.Exceeded)
	}
}
