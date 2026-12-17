// Preorder walk tokens, hook skip/stop actions, validation parse errors, and build budget/encoding refusals.
package html_tests

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:formats/html"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:testkit"

@(test)
a_walk_gives_the_tree_in_preorder :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	got, hi, err := tokens_of("<a>hi</a>")
	testing.expect_value(t, err, nil)
	testing.expect_value(t, hi, 9)
	testing.expect_value(t, got, "Object Key:a Namespace Plain:hi End")

	got, _, err = tokens_of("<p>x", .Html)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, got, "Object Key Namespace Object Key Null Key Object Key:p Plain:x End End End")

	got, _, err = tokens_of("<!DOCTYPE html><html lang=en><!--c--><p class='a b'>one<br>two</p>", .Html)
	testing.expect_value(t, err, nil)
	testing.expect_value(
		t,
		got,
		"Doctype:<!DOCTYPE html> Object Key:html Attribute:lang=en Namespace Object:<html lang=en> Comment:<!--c--> Key Null Key Object Key:p Attribute:class='a b' Object:<p class='a b'> Key Plain:one Key:br Null Key Plain:two End End End End",
	)

	got, _, err = tokens_of("<table>a<tr><td>1</td></tr>b</table>")
	testing.expect_value(t, err, nil)
	testing.expect_value(
		t,
		got,
		"Object Key Plain*:a<tr><td>1</td></tr>b Key:table Namespace Object:<table> Key Object Key:tr Object:<tr> Key:td Plain:1 End End End End",
	)

	got, _, err = tokens_of("<p>a<!--x-->b <i>c</i></p>")
	testing.expect_value(t, err, nil)
	testing.expect_value(t, got, "Object Key:p Namespace Object:<p> Comment:<!--x--> Key Plain*:a<!--x-->b  Key:i Plain:c End End")

	got, _, err = tokens_of("<!--a-->\n\n<!--b-->\n<html><body><!--c--><p>1</p><e><!--z--></e></body></html>", .Html)
	testing.expect_value(t, err, nil)
	testing.expect_value(
		t,
		got,
		"Comment:<!--a--> Object Comment:<!--b--> Key:html Namespace Object:<html> Key Null Key:body Object:<body> Comment:<!--c--> Key:p Plain:1 Key:e Foot:<!--z--> Null End End End",
	)
}

@(test)
a_hook_skips_and_stops :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	got, _, err := tokens_of("<a><b x=1><c>1</c></b><d>2</d></a>", skip = "b")
	testing.expect_value(t, err, nil)
	testing.expect_value(t, got, "Object Key:a Namespace Object:<a> Key:b Attribute:x=1 Object:<b x=1> End Key:d Plain:2 End End")

	hi: u64
	got, hi, err = tokens_of("<a><b>1</b><d>2</d></a>", stop = 5)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, got, "Object Key:a Namespace Object:<a> Key:b")
	testing.expect_value(t, hi, 5)
}

@(test)
validate_names_the_first_parse_error :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	testing.expect_value(t, refusal("<!DOCTYPE html><title>x</title><p>y</p>", .Html), "")
	testing.expect_value(t, refusal("<p>x", .Html), "missing_doctype@0")
	testing.expect_value(t, refusal("<!DOCTYPE html><p a=1 a=2>", .Html), "duplicate_attribute@23")
	testing.expect_value(t, refusal("<!DOCTYPE html><p>&notit;</p>", .Html), "missing_semicolon_after_character_reference@22")
	testing.expect_value(t, refusal("<!DOCTYPE html><!-- x", .Html), "eof_in_comment@21")
	testing.expect_value(t, refusal("<!DOCTYPE html></b>", .Html), "unexpected_end_tag@15")
	testing.expect_value(t, refusal("<b>x</b>", .Fragment), "")

	err := html.validate(transmute([]u8)string("<!DOCTYPE html><div"), .Html)
	f, is_f := err.(tape.Fault)
	testing.expect(t, is_f && f.kind == .Truncated)

	// `build` recovers parse errors per HTML5.
	doc, berr := html.build(transmute([]u8)string("</x><p a=1 a=2>&notit;<!-- x"), .Html, {}, context.temp_allocator)
	testing.expect_value(t, berr, nil)
	_ = doc
}

@(test)
a_build_refuses_only_what_no_tree_holds :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	deep := strings.repeat("<div>", 40, context.temp_allocator)
	_, err := html.build(transmute([]u8)deep, .Fragment, {budget = {depth = 10}}, context.temp_allocator)
	ex, is_ex := err.(tape.Exceeded)
	testing.expect(t, is_ex && ex.kind == .Depth)

	verr := html.validate(transmute([]u8)deep, .Fragment, {budget = {depth = 10}})
	vex, vis_ex := verr.(tape.Exceeded)
	testing.expect(t, vis_ex && vex.kind == .Depth)

	_, err = html.build(transmute([]u8)string("<meta charset=latin2><p>caf\xe9"), .Html, {}, context.temp_allocator)
	f, bad := err.(tape.Fault)
	testing.expect(t, bad && testkit.code_of(err) == "encoding" && f.at == 14)

	_, werr, _ := html.walk(transmute([]u8)string("\xfe\xffx"), .Html, {}, &testkit.Token_Log{ctx = context}, &{}, testkit.log_token, context.temp_allocator)
	testing.expect(t, werr != nil && testkit.code_of(werr) == "encoding")
}

@(test)
budgets_limit_nodes_steps_and_memory :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	src := transmute([]u8)string(fmt.tprintf("<!DOCTYPE html><div>%s</div>", strings.repeat("<p>x</p>", 20, context.temp_allocator)))

	// Steps budget
	verr := html.validate(src, .Html, {budget = {steps = 3}})
	ex_s, is_s := verr.(tape.Exceeded)
	testing.expect(t, is_s && ex_s.kind == .Steps)

	// Nodes budget
	_, berr := html.build(src, .Html, {budget = {nodes = 5}}, context.temp_allocator)
	ex_n, is_n := berr.(tape.Exceeded)
	testing.expect(t, is_n && ex_n.kind == .Nodes)

	// Tight memory budget refuses gracefully
	_, merr := html.build(src, .Html, {budget = {memory = 128}}, context.temp_allocator)
	testing.expect(t, merr != nil)
}

@(test)
walk_keep_stop_on_end_and_sparse_scan_state :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Custom hook returning `.Keep` on `.Object` and `.Stop` on `.End` (`emit_close` honors `.Keep` end-action).
	Keep_Stop_Hook :: struct {
		seen_end: bool,
		protocol: hook.Protocol(hook.Capabilities{.Skips}, hook.Unused, hook.Unused, hook.Unused),
	}
	on_tok :: proc "contextless" (h: ^Keep_Stop_Hook, regs: hook.Regs, tok: tape.Token) -> (hook.Regs, hook.Action) {
		if tok.role == .Value && tok.kind == .Object {
			return regs, .Keep
		}
		if tok.role == .Value && tok.kind == .End {
			h.seen_end = true
			return regs, .Stop
		}
		return regs, .Next
	}
	kh: Keep_Stop_Hook
	regs: hook.Regs
	at, err, _ := html.walk(transmute([]u8)string("<a><b>1</b></a><c>2</c>"), .Fragment, {}, &kh, &regs, on_tok, context.temp_allocator)
	testing.expect_value(t, err, nil)
	testing.expect(t, kh.seen_end && at < 16)

	// Sparse `scan` onto a later container preserves `close_end` and `STATE_FLAG_INFER` via monotonic `subdoc_state`.
	demand, derr := tape.demand_of({{tape.Name("div"), tape.Name("b"), tape.All{}}}, nil, nil, false, context.temp_allocator)
	testing.expect_value(t, derr, nil)
	sdoc, serr := html.scan(
		transmute([]u8)string("<div><a><i>1</i></a><b><c>2</c></b></div>"),
		&demand,
		.Fragment,
		{},
		{format = tape.Xml_Options{infer = true}},
		context.temp_allocator,
	)
	testing.expect_value(t, serr, nil)
	bnode, bfound := testkit.member_at(&sdoc, {"div", "b"})
	cnode, cfound := testkit.member_at(&sdoc, {"div", "b", "c"})
	testing.expect(t, bfound && cfound)
	testing.expect_value(t, sdoc.nodes[cnode].kind, tape.Kind.Number)
	bend, has_end := sdoc.format.close_end(&sdoc, bnode)
	testing.expect(t, has_end && bend == 35)
}

@(test)
active_formatting_blowup_stops_at_node_and_memory_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 500 {
		fmt.sbprintf(&b, "<p><b id=%d>x</p>", i)
	}
	src := b.buf[:]

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)

	_, nerr := html.build(src, .Html, {budget = {nodes = 100}}, a)
	ex_n, is_n := nerr.(tape.Exceeded)
	testing.expectf(t, is_n && ex_n.kind == .Nodes, "expected Exceeded.Nodes, got %v", nerr)
	testing.expectf(t, track.peak_memory_allocated < 128 * 1024, "peak memory too high: %d bytes", track.peak_memory_allocated)
	testing.expect_value(t, track.current_memory_allocated, 0)

	_, merr := html.build(src, .Html, {budget = {memory = 64 * 1024}}, a)
	ex_m, is_m := merr.(tape.Exceeded)
	testing.expectf(t, is_m && ex_m.kind == .Memory, "expected Exceeded.Memory, got %v", merr)
	testing.expect_value(t, track.current_memory_allocated, 0)

	// Exact tight node budget for a small fragment must still succeed (3 tape nodes: root + p + "x").
	doc, ok_err := html.build(transmute([]u8)string("<p>x</p>"), .Fragment, {budget = {nodes = 3}}, a)
	defer tape.destroy(&doc)
	testing.expect_value(t, ok_err, nil)
	testing.expect_value(t, len(doc.nodes), 3)
}

@(test)
find_scan_walk_build_preserve_exceeded_nodes_and_memory :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "<html><body>")
	for i in 0 ..< 250 {
		fmt.sbprintf(&b, "<p id=p%d>val%d</p>", i, i)
	}
	strings.write_string(&b, "</body></html>")
	src := b.buf[:]

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)

	// 1. `html.scan` preserves `Exceeded{.Nodes}` and `Exceeded{.Memory}` (never maps them to raw `Out_Of_Memory`).
	path := [?]tape.Step{tape.Name("html"), tape.Name("body"), tape.Name("p")}
	dem, _ := tape.demand_of({path[:]})
	defer tape.destroy(&dem)
	{
		sdoc, serr := html.scan(src, &dem, .Html, {}, {budget = {nodes = 20}}, a)
		tape.destroy(&sdoc)
		ex, is_ex := serr.(tape.Exceeded)
		testing.expectf(t, is_ex && ex.kind == .Nodes, "scan nodes: want Exceeded.Nodes, got %v", serr)
		testing.expect_value(t, track.current_memory_allocated, 0)
	}
	{
		sdoc, serr := html.scan(src, &dem, .Html, {}, {budget = {memory = 4096}}, a)
		tape.destroy(&sdoc)
		ex, is_ex := serr.(tape.Exceeded)
		testing.expectf(t, is_ex && ex.kind == .Memory, "scan memory: want Exceeded.Memory, got %v", serr)
		testing.expect_value(t, track.current_memory_allocated, 0)
	}

	// 2. `html.walk` preserves `Exceeded{.Nodes}` and `Exceeded{.Memory}`.
	{
		h: hook.No_Hooks
		regs: hook.Regs
		_, werr, _ := html.walk(src, .Html, {budget = {nodes = 20}}, &h, &regs, hook.no_hook, a)
		ex, is_ex := werr.(tape.Exceeded)
		testing.expectf(t, is_ex && ex.kind == .Nodes, "walk nodes: want Exceeded.Nodes, got %v", werr)
		testing.expect_value(t, track.current_memory_allocated, 0)
	}
	{
		h: hook.No_Hooks
		regs: hook.Regs
		_, werr, _ := html.walk(src, .Html, {budget = {memory = 4096}}, &h, &regs, hook.no_hook, a)
		ex, is_ex := werr.(tape.Exceeded)
		testing.expectf(t, is_ex && ex.kind == .Memory, "walk memory: want Exceeded.Memory, got %v", werr)
		testing.expect_value(t, track.current_memory_allocated, 0)
	}

	// 3. `html.scan` preserves `Exceeded{.Nodes}` and `Exceeded{.Memory}`.
	demand, derr := tape.demand_of({path[:]}, allocator = context.temp_allocator)
	testing.expect_value(t, derr, nil)
	{
		sdoc, serr := html.scan(src, &demand, .Html, {}, {budget = {nodes = 20}}, a)
		if serr == nil { tape.destroy(&sdoc) }
		ex, is_ex := serr.(tape.Exceeded)
		testing.expectf(t, is_ex && ex.kind == .Nodes, "scan nodes: want Exceeded.Nodes, got %v", serr)
		testing.expect_value(t, track.current_memory_allocated, 0)
	}
	{
		sdoc, serr := html.scan(src, &demand, .Html, {}, {budget = {memory = 4096}}, a)
		if serr == nil { tape.destroy(&sdoc) }
		ex, is_ex := serr.(tape.Exceeded)
		testing.expectf(t, is_ex && ex.kind == .Memory, "scan memory: want Exceeded.Memory, got %v", serr)
		testing.expect_value(t, track.current_memory_allocated, 0)
	}

	// 4. `html.build` preserves `Exceeded{.Nodes}` and `Exceeded{.Memory}`.
	{
		bdoc, berr := html.build(src, .Html, {budget = {nodes = 20}}, a)
		if berr == nil { tape.destroy(&bdoc) }
		ex, is_ex := berr.(tape.Exceeded)
		testing.expectf(t, is_ex && ex.kind == .Nodes, "build nodes: want Exceeded.Nodes, got %v", berr)
		testing.expect_value(t, track.current_memory_allocated, 0)
	}
	{
		bdoc, berr := html.build(src, .Html, {budget = {memory = 4096}}, a)
		if berr == nil { tape.destroy(&bdoc) }
		ex, is_ex := berr.(tape.Exceeded)
		testing.expectf(t, is_ex && ex.kind == .Memory, "build memory: want Exceeded.Memory, got %v", berr)
		testing.expect_value(t, track.current_memory_allocated, 0)
	}
}

@(test)
budget_limits_in_adoption_agency_text_pieces_and_selectedcontent :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	cases := [?]string{
		`<b><i><p>hello&amp;world&#x31;</b>after</i></p>`,
		`<select><selectedcontent></selectedcontent><option selected><span>one</span><b>two&amp;three</b></option></select>`,
		`<a><b><c><d><e>text&amp;more&lt;end</e></d></c></b></a>`,
	}

	for src_s in cases {
		src := transmute([]u8)src_s
		for nodes in u32(1) ..= 16 {
			doc, err := html.build(src, .Html, {budget = {nodes = nodes}})
			if err == nil {
				tape.destroy(&doc)
			} else {
				_, is_exc := err.(tape.Exceeded)
				testing.expectf(t, is_exc, "nodes=%d err=%v for %s", nodes, err, src_s)
			}
		}
		for depth in u32(1) ..= 8 {
			doc, err := html.build(src, .Html, {budget = {depth = depth}})
			if err == nil {
				tape.destroy(&doc)
			} else {
				_, is_exc := err.(tape.Exceeded)
				testing.expectf(t, is_exc, "depth=%d err=%v for %s", depth, err, src_s)
			}
		}
		for mem_limit in ([?]u64{128, 256, 512, 1024, 2048, 4096}) {
			doc, err := html.build(src, .Html, {budget = {memory = mem_limit}})
			if err == nil {
				tape.destroy(&doc)
			} else {
				_, is_exc := err.(tape.Exceeded)
				testing.expectf(t, is_exc, "memory=%d err=%v for %s", mem_limit, err, src_s)
			}
		}
	}
}
