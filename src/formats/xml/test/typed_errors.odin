// Typed XML unmarshal tests: defaults, required fields, error paths, budgets, scratch allocator, OOM, and round-trips.
package xml_tests

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:testing"
import "core:time"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:testkit"
import "stury:formats/xml"

@(test)
absent_fields_keep_defaults_and_required_fields :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	Row :: struct {
		a:   i64,
		b:   string,
		opt: Maybe(int),
		c:   i64 `xml:"c,required"`,
	}
	Doc :: struct {
		r: Row,
	}

	got := Doc{r = {a = 7, b = "kept", opt = 55, c = 0}}
	err := xml.unmarshal(transmute([]u8)string(`<r><c>3</c><extra>ignored</extra></r>`), &got, allocator = context.temp_allocator)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, got.r, Row{a = 7, b = "kept", opt = 55, c = 3})

	// Missing required field returns .Missing_Field with exact path and restores target!
	path := make([dynamic]tape.Step, context.temp_allocator)
	before := Doc{r = {a = 7, b = "kept", opt = 55, c = 9}}
	cur := before
	err = xml.unmarshal(transmute([]u8)string(`<r><a>1</a></r>`), &cur, read = {path = &path}, allocator = context.temp_allocator)
	f, is_f := err.(tape.Fault)
	testing.expect(t, is_f && f.kind == .Refused && xml.Typed_Refusal(f.detail) == .Missing_Field)
	testkit.expect_path(t, path[:], {"r", "c"})
	testing.expect_value(t, cur, before)

	// Missing required field on empty element `<r/>` is also caught.
	err = xml.unmarshal(transmute([]u8)string(`<r/>`), &cur, read = {path = &path}, allocator = context.temp_allocator)
	f2, is_f2 := err.(tape.Fault)
	testing.expect(t, is_f2 && f2.kind == .Refused && xml.Typed_Refusal(f2.detail) == .Missing_Field)
	testkit.expect_path(t, path[:], {"r", "c"})

	// Required field satisfied via attribute succeeds.
	testing.expect_value(t, xml.unmarshal(transmute([]u8)string(`<r c="42"/>`), &cur, allocator = context.temp_allocator), nil)
	testing.expect_value(t, cur.r.c, i64(42))
	testing.expect_value(t, cur.r.a, i64(7))
}

@(test)
malformed_xml_and_type_mismatch_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	Doc :: struct {
		r: struct {
			n:    i8,
			u:    u8,
			f:    f32,
			b:    bool,
			c:    Color,
			t:    time.Time,
			sub:  struct {
				x: int,
			},
			arm:  union {
				int,
				bool,
			},
		},
	}

	// Malformed XML matches xml.validate.
	bad_xmls := [?]string{"", "<r>", "<r><a></b></r>", "<r>&undeclared;</r>", "<r a='1' a='2'/>"}
	for text in bad_xmls {
		src := transmute([]u8)text
		v: Doc
		got_err := xml.unmarshal(src, &v, allocator = context.temp_allocator)
		want_err := xml.validate(src)
		testing.expectf(t, got_err != nil && got_err == want_err, "%q: got %v, want %v", text, got_err, want_err)
	}

	// Bad options.
	testing.expect_value(t, xml.unmarshal(transmute([]u8)string(`<r/>`), (^Doc)(nil)), xml.Error(xml.Bad_Option{"target"}))
	dummy: Doc
	testing.expect_value(t, xml.unmarshal(transmute([]u8)string(`<r/>`), &dummy, xml.Spec(99)), xml.Error(xml.Bad_Option{"spec"}))
	testing.expect_value(t, xml.unmarshal(transmute([]u8)string(`<r/>`), &dummy, opts = {format = xml.Xml_Options{arrays = .Schema}}), xml.Error(xml.Bad_Option{"format"}))

	// Type mismatch refusals and paths.
	Case :: struct {
		src:  string,
		want: xml.Typed_Refusal,
		step: string,
	}
	cases := [?]Case {
		{"<r><n>abc</n></r>", .Expected_Integer, "n"},
		{"<r><n>1.5</n></r>", .Expected_Integer, "n"},
		{"<r><n>128</n></r>", .Above_Maximum, "n"},
		{"<r><n>-129</n></r>", .Below_Minimum, "n"},
		{"<r><u>-1</u></r>", .Below_Minimum, "u"},
		{"<r><u>256</u></r>", .Above_Maximum, "u"},
		{"<r><f>nope</f></r>", .Expected_Number, "f"},
		{"<r><f>1e300</f></r>", .Above_Maximum, "f"},
		{"<r><b>yes</b></r>", .Expected_Bool, "b"},
		{"<r><c>Purple</c></r>", .Not_A_Member, "c"},
		{"<r><t>not-a-date</t></r>", .Bad_Date_Time, "t"},
		{"<r><sub>plain</sub></r>", .Expected_Object, "sub"},
		{"<r><arm>neither</arm></r>", .No_Arm, "arm"},
	}
	path := make([dynamic]tape.Step, context.temp_allocator)
	for c in cases {
		v: Doc
		e := xml.unmarshal(transmute([]u8)c.src, &v, read = {path = &path}, allocator = context.temp_allocator)
		f, is_f := e.(tape.Fault)
		testing.expectf(t, is_f && f.kind == .Refused && xml.Typed_Refusal(f.detail) == c.want, "%s: got %v, want %v", c.src, e, c.want)
		testkit.expect_path(t, path[:], {"r", c.step})
	}
}

@(test)
budget_and_scratch_allocator :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Row :: struct {
		name:  string,
		value: i64,
		tag:   string,
	}
	Doc :: struct {
		root: struct {
			row: []Row,
		},
	}

	b: strings.Builder
	strings.builder_init(&b, context.allocator)
	defer strings.builder_destroy(&b)
	strings.write_string(&b, "<root>")
	for i in 0 ..< 200 {
		fmt.sbprintf(&b, "<row><name>row-%04d-payload</name><value>%d</value><tag>tag-%04d</tag></row>", i, i * 17, i)
	}
	strings.write_string(&b, "</root>")
	src := transmute([]u8)strings.to_string(b)

	// 1. Depth, nodes, steps, and expansion budgets.
	{
		v: Doc
		e_depth := xml.unmarshal(transmute([]u8)string(`<root><row><name>a</name></row></root>`), &v, opts = {budget = {depth = 2}})
		testing.expect_value(t, e_depth, xml.Error(tape.Exceeded{at = 11, kind = .Depth}))

		e_nodes := xml.unmarshal(src, &v, opts = {budget = {nodes = 10}})
		ex_n, is_ex_n := e_nodes.(tape.Exceeded)
		testing.expect(t, is_ex_n && ex_n.kind == .Nodes)

		e_steps := xml.unmarshal(src, &v, opts = {budget = {steps = 5}})
		ex_s, is_ex_s := e_steps.(tape.Exceeded)
		testing.expect(t, is_ex_s && ex_s.kind == .Steps)

		dtd_src := transmute([]u8)string(`<!DOCTYPE root [<!ENTITY a "xxxxxxxxxx"><!ENTITY b "&a;&a;&a;&a;&a;">]><root><row><name>&b;</name></row></root>`)
		e_exp := xml.unmarshal(dtd_src, &v, opts = {budget = {expansion = 16}})
		ex_e, is_ex_e := e_exp.(tape.Exceeded)
		testing.expect(t, is_ex_e && ex_e.kind == .Expansion)
	}

	// 2. Options.scratch: separates temporary document + walker scratch from persistent arena output with zero scratch leaks!
	for borrow in ([]bool{true, false}) {
		a_plain: virtual.Arena
		testing.expect_value(t, virtual.arena_init_growing(&a_plain), nil)
		defer virtual.arena_destroy(&a_plain)
		out_plain: Doc
		testing.expect_value(
			t,
			xml.unmarshal(src, &out_plain, read = {borrow_strings = borrow}, opts = {scratch = virtual.arena_allocator(&a_plain)}, allocator = virtual.arena_allocator(&a_plain)),
			nil,
		)

		a_sc: virtual.Arena
		testing.expect_value(t, virtual.arena_init_growing(&a_sc), nil)
		defer virtual.arena_destroy(&a_sc)
		st: mem.Tracking_Allocator
		mem.tracking_allocator_init(&st, context.allocator)
		defer mem.tracking_allocator_destroy(&st)
		out_sc: Doc
		testing.expect_value(
			t,
			xml.unmarshal(src, &out_sc, read = {borrow_strings = borrow}, opts = {scratch = mem.tracking_allocator(&st)}, allocator = virtual.arena_allocator(&a_sc)),
			nil,
		)
		testing.expect_value(t, len(out_sc.root.row), 200)
		testing.expect_value(t, out_sc.root.row[199].value, i64(199 * 17))
		sc_used, plain_used := virtual.arena_total_used(&a_sc), virtual.arena_total_used(&a_plain)
		testing.expectf(t, sc_used < plain_used, "borrow=%v: arena with scratch (%d) should be < plain (%d)", borrow, sc_used, plain_used)
		testing.expect(t, st.peak_memory_allocated > 0)
		testing.expect_value(t, len(st.allocation_map), 0)
		testing.expect_value(t, len(st.bad_free_array), 0)
	}

	// 3. Budget.memory enforces tight limit with and without explicit scratch, with zero leaks.
	exceeded := xml.Error(tape.Exceeded{at = tape.NO_BYTE, kind = .Memory})
	for use_scratch in ([]bool{false, true}) {
		st: mem.Tracking_Allocator
		mem.tracking_allocator_init(&st, context.allocator)
		defer mem.tracking_allocator_destroy(&st)
		sc := mem.tracking_allocator(&st) if use_scratch else runtime.Allocator{}
		out: Doc
		testing.expect_value(t, xml.unmarshal(src, &out, opts = {budget = {memory = 4096}, scratch = sc}), exceeded)
		testing.expect_value(t, len(st.allocation_map), 0)
		testing.expect_value(t, len(st.bad_free_array), 0)
	}

	// 4. Caller-owned Memory_Budget passed as allocator is never mutated.
	caller_m := hook.Memory_Budget{backing = context.allocator, limit = 4 << 20}
	out_b: Doc
	testing.expect_value(t, xml.unmarshal(src, &out_b, opts = {scratch = context.allocator}, allocator = hook.memory_budget(&caller_m)), nil)
	testing.expect(t, caller_m.peer == nil && !caller_m.refused)
	for row in out_b.root.row {
		delete(row.name, hook.memory_budget(&caller_m))
		delete(row.tag, hook.memory_budget(&caller_m))
	}
	delete(out_b.root.row, hook.memory_budget(&caller_m))
}

@(test)
oom_safety_zero_leaks :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Inner :: union {
		int,
		string,
	}
	Pair_A :: struct {
		items: [dynamic]int,
		label: string,
		count: int,
	}
	Pair_B :: struct {
		items: [dynamic]int,
		label: string,
	}
	Box_U :: union {
		Pair_A,
		Pair_B,
	}
	Oom_Doc :: struct {
		r: struct {
			title: string,
			tags:  []string,
			nums:  [dynamic]int,
			kv:    map[string]int,
			ptr:   ^string,
			in_u:  Inner,
			box:   Box_U,
		},
	}

	src := transmute([]u8)string(`<r><title>stury</title><tags>a</tags><tags>b</tags><nums>1</nums><nums>2</nums><kv><k1>10</k1><k2>20</k2></kv><ptr>hello</ptr><in_u>world</in_u><box><items>7</items><items>8</items><label>ok</label><count>bad</count></box></r>`)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	t_alloc := mem.tracking_allocator(&track)

	// Sweep OOM across BOTH allocator and scratch simultaneously: every OOM failure must return Out_Of_Memory,
	// leave destination untouched, and leak ZERO blocks! (Note: `xml.build` may recover gracefully from optional
	// non-fatal scratch allocations like `counts` and succeed with `err == nil`, in which case we still verify
	// the decoded result and zero leaks.)
	oom_hits := 0
	for k in 0 ..< 200 {
		fail := testkit.Failing{backing = t_alloc, fail_at = k}
		fa := testkit.failing_allocator(&fail)
		v := Oom_Doc{r = {title = "keep"}}
		err := xml.unmarshal(src, &v, opts = {scratch = fa}, allocator = fa)
		if err == nil {
			testing.expect_value(t, v.r.title, "stury")
			delete(v.r.title, t_alloc)
			for s in v.r.tags {
				delete(s, t_alloc)
			}
			delete(v.r.tags, t_alloc)
			delete(v.r.nums)
			for mk in v.r.kv {
				delete(mk, t_alloc)
			}
			delete(v.r.kv)
			if v.r.ptr != nil {
				delete(v.r.ptr^, t_alloc)
				free(v.r.ptr, t_alloc)
			}
			if sv, is_s := v.r.in_u.(string); is_s {
				delete(sv, t_alloc)
			}
			if pb, is_b := v.r.box.(Pair_B); is_b {
				delete(pb.items)
				delete(pb.label, t_alloc)
			}
			testing.expect_value(t, len(track.allocation_map), 0)
			testing.expect_value(t, len(track.bad_free_array), 0)
			if !fail.failed {
				break
			}
			continue
		}
		oom_hits += 1
		testing.expect_value(t, err, xml.Error(runtime.Allocator_Error.Out_Of_Memory))
		testing.expect_value(t, v.r.title, "keep")
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
	}
	testing.expect(t, oom_hits >= 20)
}

@(test)
marshal_unmarshal_round_trip_and_deep_nesting :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	Entry :: struct {
		name:  string,
		score: f64,
		ok:    bool,
	}
	Payload :: struct {
		title:  string,
		count:  i64,
		color:  Color,
		perms:  Perms,
		bytes:  []u8,
		fixed:  [3]int,
		list:   []Entry,
		tags:   [dynamic]string,
		opt_on: Maybe(int),
		opt_no: Maybe(int),
		stamp:  time.Time,
		meta:   map[string]int,
	}
	Doc :: struct {
		doc: Payload,
	}

	tags := make([dynamic]string, context.temp_allocator)
	append(&tags, "x<y", "a&b")
	meta := make(map[string]int, 4, context.temp_allocator)
	meta["alpha"] = 1
	meta["beta"] = 2

	ts, _ := time.datetime_to_time({year = 2026, month = 11, day = 27, hour = 13, minute = 0, second = 31})
	orig := Doc {
		doc = {
			title  = "hello <world> & \"friends\"",
			count  = -42,
			color  = .Blue,
			perms  = {.Read, .Write},
			bytes  = []u8{0, 65, 255},
			fixed  = {7, 8, 9},
			list   = []Entry{{"first", 1.25, true}, {"second", -0.5, false}},
			tags   = tags,
			opt_on = 123,
			opt_no = nil,
			stamp  = ts,
			meta   = meta,
		},
	}

	text, merr := xml.marshal(&orig, .Xml, {indent = 2}, allocator = context.temp_allocator)
	testing.expect_value(t, merr, nil)

	back: Doc
	uerr := xml.unmarshal(text, &back, allocator = context.temp_allocator)
	testing.expect_value(t, uerr, nil)

	testing.expect_value(t, back.doc.title, orig.doc.title)
	testing.expect_value(t, back.doc.count, orig.doc.count)
	testing.expect_value(t, back.doc.color, orig.doc.color)
	testing.expect_value(t, back.doc.perms, orig.doc.perms)
	testing.expect_value(t, len(back.doc.bytes), len(orig.doc.bytes))
	for bv, i in orig.doc.bytes {
		testing.expect_value(t, back.doc.bytes[i], bv)
	}
	testing.expect_value(t, back.doc.fixed, orig.doc.fixed)
	if testing.expect_value(t, len(back.doc.list), len(orig.doc.list)) {
		testing.expect_value(t, back.doc.list[0], orig.doc.list[0])
		testing.expect_value(t, back.doc.list[1], orig.doc.list[1])
	}
	if testing.expect_value(t, len(back.doc.tags), len(orig.doc.tags)) {
		testing.expect_value(t, back.doc.tags[0], orig.doc.tags[0])
		testing.expect_value(t, back.doc.tags[1], orig.doc.tags[1])
	}
	testing.expect_value(t, back.doc.opt_on, orig.doc.opt_on)
	testing.expect_value(t, back.doc.opt_no, orig.doc.opt_no)
	testing.expect_value(t, time.to_unix_nanoseconds(back.doc.stamp), time.to_unix_nanoseconds(orig.doc.stamp))
	testing.expect_value(t, back.doc.meta["alpha"], 1)
	testing.expect_value(t, back.doc.meta["beta"], 2)

	// Deep nesting (500 levels) unmarshals iteratively with no unbounded recursion.
	Chain :: struct {
		n: ^Chain,
		v: int,
	}
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	DEPTH :: 500
	for _ in 0 ..< DEPTH {
		strings.write_string(&sb, "<n>")
	}
	strings.write_string(&sb, "<v>777</v>")
	for _ in 0 ..< DEPTH {
		strings.write_string(&sb, "</n>")
	}
	deep: Chain
	testing.expect_value(t, xml.unmarshal(transmute([]u8)strings.to_string(sb), &deep, allocator = context.temp_allocator), nil)
	cur := &deep
	for _ in 0 ..< DEPTH {
		testing.expect(t, cur.n != nil)
		cur = cur.n
	}
	testing.expect_value(t, cur.v, 777)
}
