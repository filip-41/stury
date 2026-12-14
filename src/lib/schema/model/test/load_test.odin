// Loads of built documents: error ownership, defaults, budgets, rollback, tabular and markup shapes, patches, union arms.
package model_test

import "base:runtime"
import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/model"
import "stury:lib/schema/rules"
import "stury:testkit/mock"
import "stury:testkit/util"

@(test)
load_document_and_load_value_from_documents_of_several_shapes :: proc(t: ^testing.T) {
	util.deadline(t)
	Config :: struct {
		name:    string `model:"len>=2"`,
		port:    u16 `model:">=1,<=65535"`,
		enabled: bool,
		tags:    []string `model:"optional"`,
		set:     model.Fields_Set,
	}

	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Config, "enabled", true), nil)

	m, cerr := model.compile(&reg, Config)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	// (A) A built text document.
	{
		doc := built(t, `{"name":"api","port":8080,"tags":["v2","fast"]}`)
		defer tape.destroy(&doc)

		c: Config
		defer model.free_value(&c, type_info_of(Config), context.allocator)
		testing.expect_value(t, model.load_document(&m, &doc, &c), nil)
		testing.expect(t, c.name == "api" && c.port == 8080 && c.enabled && len(c.tags) == 2 && c.tags[1] == "fast")
		testing.expect(t, model.was_set(&m, Config, c.set, "name") && !model.was_set(&m, Config, c.set, "enabled"))
	}

	// (B) A document of a format whose numbers all go through `Format.number`.
	{
		doc := built(t, `{"name":"worker","port":9000,"tags":["binary"]}`, &mock.BINARY_FMT)
		defer tape.destroy(&doc)

		c: Config
		defer model.free_value(&c, type_info_of(Config), context.allocator)
		testing.expect_value(t, model.load_document(&m, &doc, &c), nil)
		testing.expect(t, c.name == "worker" && c.port == 9000 && c.enabled && len(c.tags) == 1 && c.tags[0] == "binary")
	}

	// (C) A dumped document, which no reader made, loads back.
	{
		orig := Config{name = "dumped-svc", port = 443, enabled = false, tags = {"bin"}}
		ddoc, derr := model.dump_document(&m, &orig)
		defer tape.destroy(&ddoc)
		testing.expect_value(t, derr, nil)

		c: Config
		defer model.free_value(&c, type_info_of(Config), context.allocator)
		testing.expect_value(t, model.load_document(&m, &ddoc, &c), nil)
		testing.expect(t, c.name == "dumped-svc" && c.port == 443 && !c.enabled && len(c.tags) == 1 && c.tags[0] == "bin")
	}

	// (D) A tabular document holds text cells, which read as the numbers and booleans they spell. Any other document
	// refuses a string for a number.
	{
		cells := `{"name":"edge","port":"8443","enabled":"false"}`
		plain := built(t, cells)
		defer tape.destroy(&plain)
		c0: Config
		defer model.free_value(&c0, type_info_of(Config), context.allocator)
		err0 := model.load_document(&m, &plain, &c0)
		defer model.error_destroy(err0)
		expect_kind(t, err0, .Wrong_Kind)

		doc := built(t, cells)
		ext := tape.Doc_Ext{format = tape.Tabular_Ext{}}
		doc.ext = &ext
		defer {
			doc.ext = nil
			tape.destroy(&doc)
		}
		c: Config
		defer model.free_value(&c, type_info_of(Config), context.allocator)
		testing.expect_value(t, model.load_document(&m, &doc, &c), nil)
		testing.expect(t, c.name == "edge" && c.port == 8443 && !c.enabled)
	}

	// (E) A value in memory loads with no text between.
	{
		tags_val := []rules.Value{rules.Value("mem"), rules.Value("zero-copy")}
		val := rules.Value([]rules.Member_Value{
			{key = "name", value = "inmem"},
			{key = "port", value = i64(3000)},
			{key = "tags", value = tags_val},
		})
		c: Config
		defer model.free_value(&c, type_info_of(Config), context.allocator)
		testing.expect_value(t, model.load_value(&m, val, &c), nil)
		testing.expect(t, c.name == "inmem" && c.port == 3000 && c.enabled && len(c.tags) == 2 && c.tags[0] == "mem")
	}
}

@(test)
patch_inside_maybe_struct_recursive_null_and_nil_init :: proc(t: ^testing.T) {
	util.deadline(t)
	Geo :: struct {
		lat: f64 `model:"-90..=90"`,
		lon: f64 `model:"-180..=180"`,
	}
	Address :: struct {
		city:    string `model:"len>=2"`,
		zip:     int `model:">=0"`,
		country: string,
		geo:     Maybe(Geo) `model:"optional"`,
		set:     model.Fields_Set,
	}
	Profile :: struct {
		name:  string `model:"len>=2"`,
		addr:  Maybe(Address) `model:"optional"`,
		extra: map[string]string `stury:",unknown"`,
		set:   model.Fields_Set,
	}

	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Address, "country", "US"), nil)
	testing.expect_value(t, model.register(&reg, Address, "zip", 10001), nil)

	m, cerr := model.compile(&reg, Profile)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)

	patch_text :: proc(m: ^model.Model(Profile), p: ^Profile, text: string, sink: ^model.Sink = nil, allocator := context.allocator) -> model.Error {
		return model.patch(m, p, transmute([]u8)text, &mock.FMT, &mock.READS, sink, allocator = allocator)
	}

	{
		p: Profile
		defer model.free_value(&p, type_info_of(Profile), a)

		// Initial load with populated `Maybe(Address)` and nested `Maybe(Geo)`.
		init_body := `{"name":"ada","addr":{"city":"Paris","zip":75001,"country":"FR","geo":{"lat":48.85,"lon":2.35}},"role":"admin"}`
		testing.expect_value(t, both_load(t, &m, init_body, &p, allocator = a), nil)
		testing.expect(t, p.addr != nil && p.addr.?.city == "Paris" && p.addr.?.zip == 75001 && p.addr.?.country == "FR")
		testing.expect(t, p.addr.?.geo != nil && p.addr.?.geo.?.lat == 48.85 && p.addr.?.geo.?.lon == 2.35)

		// (1) Partial patch inside `Maybe(Address)` updates ONLY `zip` and nested `geo.lon`.
		testing.expect_value(t, patch_text(&m, &p, `{"addr":{"zip":75002,"geo":{"lon":2.40}},"team":"core"}`, allocator = a), nil)
		testing.expect(t, p.name == "ada")
		testing.expect(t, p.addr != nil)
		testing.expect_value(t, p.addr.?.city, "Paris")
		testing.expect_value(t, p.addr.?.zip, 75002)
		testing.expect_value(t, p.addr.?.country, "FR")
		testing.expect(t, p.addr.?.geo != nil)
		testing.expect_value(t, p.addr.?.geo.?.lat, f64(48.85))
		testing.expect_value(t, p.addr.?.geo.?.lon, f64(2.40))
		testing.expect(t, p.extra["role"] == "admin" && p.extra["team"] == "core")
		testing.expect(t, model.was_set(&m, Address, p.addr.?.set, "city") && model.was_set(&m, Address, p.addr.?.set, "zip"))

		// (2) Failing patch inside `Maybe(Address)` rolls back cleanly without touching `p` or leaking memory.
		live_before := len(track.allocation_map)
		sink: model.Sink
		model.sink_init(&sink, context.allocator)
		defer model.destroy(&sink)
		testing.expect(t, patch_text(&m, &p, `{"addr":{"city":"X","geo":{"lat":999}}}`, &sink, a) != nil)
		testing.expect_value(t, len(track.allocation_map), live_before)
		testing.expect_value(t, p.addr.?.city, "Paris")
		testing.expect_value(t, p.addr.?.geo.?.lat, f64(48.85))

		// (3) Patch nested `geo` to `null` clears inner `Maybe(Geo)` while preserving `Address`.
		testing.expect_value(t, patch_text(&m, &p, `{"addr":{"geo":null}}`, allocator = a), nil)
		testing.expect(t, p.addr != nil && p.addr.?.city == "Paris" && p.addr.?.geo == nil)

		// (4) Patch `addr` to `null` clears `Maybe(Address)` to `nil` and frees its old strings.
		testing.expect_value(t, patch_text(&m, &p, `{"addr":null}`, allocator = a), nil)
		testing.expect(t, p.addr == nil)

		// (5) Destination `addr` is `nil`: patching without required `city` is refused and leaves `addr == nil`.
		live_nil := len(track.allocation_map)
		nerr := patch_text(&m, &p, `{"addr":{"zip":90210}}`, allocator = a)
		expect_kind(t, nerr, .Missing_Field)
		model.error_destroy(nerr, a)
		testing.expect(t, p.addr == nil)
		testing.expect_value(t, len(track.allocation_map), live_nil)

		// (6) Destination `addr` is `nil`: patching with `city` populates `Address` with defaults + patched `city`.
		testing.expect_value(t, patch_text(&m, &p, `{"addr":{"city":"NYC"}}`, allocator = a), nil)
		testing.expect(t, p.addr != nil && p.addr.?.city == "NYC" && p.addr.?.zip == 10001 && p.addr.?.country == "US")
	}

	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(private = "file")
g_after_calls, g_value_calls, g_custom_calls: int

@(test)
judged_failure_with_sink_stops_post_hooks :: proc(t: ^testing.T) {
	util.deadline(t)

	Unique_Box :: struct {
		nums: []i32 `model:"unique"`,
	}
	Schema_Rec :: struct {
		a: int,
		b: int `model:"optional"`,
	}
	Dual :: union {
		Schema_Rec,
		struct { a: int },
	}
	Custom_Target :: struct { sum: int }

	after_unique :: proc(v: []i32, r: ^model.Report) {
		g_after_calls += 1
		model.fail(r, "after should not run")
	}
	after_union :: proc(v: Dual, r: ^model.Report) {
		g_after_calls += 1
	}
	val_schema_rec :: proc(v: Schema_Rec, r: ^model.Report) {
		g_value_calls += 1
	}
	c_from :: proc(c: ^Schema_Rec, out: ^Custom_Target, a: runtime.Allocator) -> model.Error_Kind {
		g_custom_calls += 1
		out.sum = c.a + c.b
		return .None
	}
	c_to :: proc(v: ^Custom_Target, a: runtime.Allocator) -> (Schema_Rec, model.Error_Kind) {
		return {a = v.sum}, .None
	}

	d: rules.Description
	d.allocator = context.allocator; d.nodes.allocator = context.allocator; d.objects.allocator = context.allocator
	d.names = make(map[rules.Node_Index]string, 4, context.allocator)
	defer rules.description_destroy(&d)
	any_n := rules.Node_Index(len(d.nodes)); append(&d.nodes, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1})
	obj_i := i32(len(d.objects))
	req_mems := make([]rules.Member, 1, context.allocator)
	req_mems[0] = {name = "b", node = any_n, required = true}
	append(&d.objects, rules.Object{members = req_mems, additional = any_n, keys = rules.NONE})
	d.root = rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = obj_i})

	for path in Load_Path {
		{
			reg: model.Registry; defer model.destroy(&reg)
			testing.expect_value(t, model.register(&reg, Unique_Box, "nums", after_unique), nil)
			m, cerr := model.compile(&reg, Unique_Box)
			defer model.destroy(&m)
			testing.expect_value(t, cerr, nil)

			sink: model.Sink; defer model.destroy(&sink)
			out: Unique_Box
			defer model.free_value(&out, type_info_of(Unique_Box), context.allocator)
			g_after_calls = 0
			err := load_by(path, &m, `{"nums":[1,1]}`, &out, &sink)
			testing.expect(t, err != nil && len(sink.entries) == 1 && sink.entries[0].kind == .Not_Unique)
			testing.expect_value(t, g_after_calls, 0)

			bad := Unique_Box{nums = []i32{2, 2}}
			model.sink_clear(&sink)
			g_after_calls = 0
			verr := model.validate(&m, &bad, &sink)
			testing.expect(t, verr != nil && len(sink.entries) == 1 && sink.entries[0].kind == .Not_Unique)
			testing.expect_value(t, g_after_calls, 0)
		}

		{
			Outer_U :: union { Schema_Rec, string }
			W_Outer :: struct {
				inner: Schema_Rec,
				m:     map[string]Unique_Box `model:"optional"`,
				c:     Custom_Target `model:"optional"`,
				ou:    Outer_U `model:"optional"`,
			}
			reg: model.Registry; defer model.destroy(&reg)
			testing.expect_value(t, model.register(&reg, Schema_Rec, &d), nil)
			testing.expect_value(t, model.register(&reg, Schema_Rec, val_schema_rec), nil)
			testing.expect_value(t, model.register(&reg, model.Union_Rule{type = Outer_U, mode = .Tag}), nil)
			testing.expect_value(t, model.register(&reg, model.Custom(Custom_Target, Schema_Rec){from = c_from, to = c_to}), nil)

			m, cerr := model.compile(&reg, W_Outer)
			defer model.destroy(&m)
			testing.expect_value(t, cerr, nil)

			sink: model.Sink; defer model.destroy(&sink)
			out: W_Outer
			defer model.free_value(&out, type_info_of(W_Outer), context.allocator)
			g_after_calls, g_value_calls, g_custom_calls = 0, 0, 0
			src := `{"inner":{"a":1},"m":{"dup":{"nums":[5,5]}},"c":{"a":9},"ou":{"a":11}}`
			err := load_by(path, &m, src, &out, &sink)
			testing.expect(t, err != nil && len(sink.entries) >= 4)
			testing.expect_value(t, g_value_calls, 0)
			testing.expect_value(t, g_custom_calls, 0)
			testing.expect_value(t, g_after_calls, 0)
			testing.expect(t, out.ou == nil)
			_, has_dup := out.m["dup"]
			testing.expect(t, !has_dup)

			Wrap_U :: struct { u: Dual }
			ru: model.Registry; defer model.destroy(&ru)
			testing.expect_value(t, model.register(&ru, model.Union_Rule{type = Dual, mode = .One_Match}), nil)
			testing.expect_value(t, model.register(&ru, Wrap_U, "u", after_union), nil)
			mu, mue := model.compile(&ru, Wrap_U)
			defer model.destroy(&mu)
			testing.expect_value(t, mue, nil)
			usink: model.Sink; defer model.destroy(&usink)
			uout: Wrap_U
			defer model.free_value(&uout, type_info_of(Wrap_U), context.allocator)
			g_after_calls = 0
			uerr := load_by(path, &mu, `{"u":{"a":7,"b":8}}`, &uout, &usink)
			testing.expect(t, uerr != nil && len(usink.entries) == 1 && usink.entries[0].kind == .Many_Arms)
			testing.expect_value(t, g_after_calls, 0)
		}
	}
}

@(test)
tabular_map_empty_enum_and_oom_load_alike_on_both_paths :: proc(t: ^testing.T) {
	util.deadline(t)

	// (6a) Positional tabular rows skip `Read_Only` fields and route excess cells to `capture_idx` or refuse under `Extra.Forbid`.
	Dsv_Cap :: struct {
		ro:    i32 `model:"read_only"`,
		name:  string,
		age:   i32,
		extra: map[string]string `stury:",unknown"`,
	}
	mc, emc := model.compile(nil, []Dsv_Cap)
	defer model.destroy(&mc)
	testing.expect_value(t, emc, nil)
	d1 := tabular_doc(t, `[["ada","36","bonus1","bonus2"]]`)
	defer tape.destroy(&d1)
	rows: []Dsv_Cap
	defer model.free_value(&rows, type_info_of([]Dsv_Cap), context.allocator)
	testing.expect_value(t, model.load_document(&mc, &d1, &rows), nil)
	testing.expect(t, len(rows) == 1 && rows[0].ro == 0 && rows[0].name == "ada" && rows[0].age == 36)
	testing.expect(t, rows[0].extra["3"] == "bonus1" && rows[0].extra["4"] == "bonus2")

	Dsv_Forbid :: struct { ro: i32 `model:"read_only"`, name: string, age: i32 }
	reg: model.Registry; defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Dsv_Forbid, model.Extra.Forbid), nil)
	mf, emf := model.compile(&reg, []Dsv_Forbid)
	defer model.destroy(&mf)
	testing.expect_value(t, emf, nil)
	d2 := tabular_doc(t, `[["ada","36"]]`)
	defer tape.destroy(&d2)
	ok_rows: []Dsv_Forbid; defer model.free_value(&ok_rows, type_info_of([]Dsv_Forbid), context.allocator)
	testing.expect_value(t, model.load_document(&mf, &d2, &ok_rows), nil)
	testing.expect(t, len(ok_rows) == 1 && ok_rows[0].ro == 0 && ok_rows[0].name == "ada" && ok_rows[0].age == 36)
	d3 := tabular_doc(t, `[["ada","36","too_many"]]`)
	defer tape.destroy(&d3)
	bad_rows: []Dsv_Forbid; defer model.free_value(&bad_rows, type_info_of([]Dsv_Forbid), context.allocator)
	ferr := model.load_document(&mf, &d3, &bad_rows)
	defer model.error_destroy(ferr)
	fme, is_fme := ferr.(model.Model_Error)
	testing.expect(t, is_fme && fme.kind == .Not_Allowed)

	// (6b) Map member counts with invalid keys (`sink != nil`) agree across the streaming and document loads.
	Map_Hold :: struct { m: map[i32]i32 `model:"len>=2,len<=2"` }
	mm, emm := model.compile(nil, Map_Hold)
	defer model.destroy(&mm)
	testing.expect_value(t, emm, nil)
	for raw in ([]string{`{"m":{"bad":1,"1":2}}`, `{"m":{"1":2,"bad":3}}`, `{"m":{"bad":1,"1":2,"3":4}}`}) {
		s1, s2: model.Sink; defer model.destroy(&s1); defer model.destroy(&s2)
		v1, v2: Map_Hold
		e1 := stream_load(&mm, raw, &v1, &s1)
		e2 := doc_load(&mm, raw, &v2, &s2)
		testing.expect(t, e1 != nil && e2 != nil)
		testing.expect_value(t, len(s1.entries), len(s2.entries))
		for i in 0 ..< min(len(s1.entries), len(s2.entries)) {
			testing.expect_value(t, s1.entries[i].kind, s2.entries[i].kind)
			testing.expect_value(t, s1.entries[i].pointer, s2.entries[i].pointer)
		}
	}

	// (6c) `omitempty` omits an empty `Bit_Set`, a zero `Decimal` (`Decimal{}`, `"0"`, `"-0.00"`), and a zero `[3]i32`.
	Flag :: enum u8 { A, B }
	Omit_Val :: struct {
		bs:  bit_set[Flag] `stury:",omitempty"`,
		dec: model.Decimal `stury:",omitempty"`,
		arr: [3]i32        `stury:",omitempty"`,
		k:   i32,
	}
	mo, emo := model.compile(nil, Omit_Val)
	defer model.destroy(&mo)
	testing.expect_value(t, emo, nil)
	for zdec in ([]model.Decimal{{}, {text = "0"}, {text = "-0.00"}}) {
		val := Omit_Val{dec = zdec, k = 7}
		mout, merr := dumped(&mo, &val)
		testing.expect_value(t, merr, nil)
		testing.expect_value(t, mout, `{"k":7}`)
	}
	non_empty := Omit_Val{bs = {.A}, dec = {text = "1.5"}, arr = {0, 2, 0}, k = 7}
	jne, _ := dumped(&mo, &non_empty)
	testing.expect_value(t, jne, `{"bs":["A"],"dec":1.5,"arr":[0,2,0],"k":7}`)

	// (6d) A large non-contiguous `Enum` map key uses exact enumeration instead of the range `[lo, hi]`.
	Big_Enum :: enum u64 { HighA = u64(1) << 60, HighB = (u64(1) << 60) + 100 }
	reg_e: model.Registry; defer model.destroy(&reg_e)
	testing.expect_value(t, model.register(&reg_e, model.Enum_Rule{type = Big_Enum, by_number = true}), nil)
	mbig, embig := model.compile(&reg_e, map[Big_Enum]i32)
	defer model.destroy(&mbig)
	testing.expect_value(t, embig, nil)
	desc, derr := model.schema(&mbig, .Load); defer rules.description_destroy(&desc)
	testing.expect_value(t, derr, nil)
	cp, cperr := check.compile(&desc)
	defer check.plan_destroy(&cp)
	testing.expect_value(t, cperr.kind, rules.Error_Kind.None)
	r_bad := mock.check_text(`{"1152921504606846977":1}`, &cp)
	defer check.result_destroy(&r_bad)
	testing.expect(t, !r_bad.valid)
	r_ok := mock.check_text(`{"1152921504606846976":1,"1152921504606847076":2}`, &cp)
	defer check.result_destroy(&r_ok)
	testing.expect(t, r_ok.valid)

	// (6e) An allocation failure while `problem` spells an entry message frees the pointer, leaking nothing.
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	fail := util.Failing{backing = mem.tracking_allocator(&track), fail_at = 2, sticky = true}
	entries := []model.Error_Entry{{kind = .Wrong_Kind, pointer = "/field"}}
	_, perr := model.problem(entries, "Bad", 400, allocator = util.failing_allocator(&fail))
	testing.expect_value(t, perr, runtime.Allocator_Error.Out_Of_Memory)
	testing.expect_value(t, len(track.allocation_map), 0)
}

@(test)
error_pointer_lifetime_with_and_without_sink :: proc(t: ^testing.T) {
	util.deadline(t)
	Addr :: struct {
		zip: int `model:">=10000"`,
	}
	Span :: struct {
		low, high: int,
	}
	User :: struct {
		addr:  Addr,
		items: []int `model:"len>=1"`,
		span:  Span,
	}

	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Span, proc(v: Span, r: ^model.Report) {
		if v.low > v.high {
			model.fail_at(r, "high", "high below low")
		}
	}), nil)

	m, cerr := model.compile(&reg, User)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	u1: User
	err1 := both_load(t, &m, `{"addr":{"zip":5},"items":[1],"span":{"low":1,"high":2}}`, &u1)
	defer model.error_destroy(err1)
	me1, ok1 := err1.(model.Model_Error)
	testing.expect(t, ok1)
	testing.expect_value(t, me1.kind, model.Error_Kind.Below_Minimum)
	testing.expect_value(t, me1.pointer, "/addr/zip")
	testing.expect(t, me1.owned)

	u2: User
	err2 := both_load(t, &m, `{"addr":{"zip":12345},"items":["bad"],"span":{"low":1,"high":2}}`, &u2)
	defer model.error_destroy(err2)
	me2, ok2 := err2.(model.Model_Error)
	testing.expect(t, ok2)
	testing.expect_value(t, me2.kind, model.Error_Kind.Wrong_Kind)
	testing.expect_value(t, me2.pointer, "/items/0")

	u3: User
	err3 := both_load(t, &m, `{"addr":{"zip":12345},"items":[1],"span":{"low":9,"high":2}}`, &u3)
	defer model.error_destroy(err3)
	me3, ok3 := err3.(model.Model_Error)
	testing.expect(t, ok3)
	testing.expect_value(t, me3.kind, model.Error_Kind.Custom)
	testing.expect_value(t, me3.pointer, "/span/high")
	testing.expect_value(t, me3.want.text, "high below low")

	for path in Load_Path {
		sink: model.Sink
		defer model.destroy(&sink)
		u4: User
		err4 := load_by(path, &m, `{"addr":{"zip":5},"items":[1],"span":{"low":9,"high":2}}`, &u4, &sink)
		me4, ok4 := err4.(model.Model_Error)
		testing.expect(t, ok4)
		testing.expect_value(t, me4.pointer, "/addr/zip")
		testing.expect(t, !me4.owned)
	}

	bad_in := User{addr = {zip = 3}, items = {1}, span = {1, 2}}
	verr := model.validate(&m, &bad_in)
	defer model.error_destroy(verr)
	vme, vok := verr.(model.Model_Error)
	testing.expect(t, vok && vme.pointer == "/addr/zip" && vme.kind == .Below_Minimum)

	_, derr := dumped(&m, &bad_in, {check = true})
	defer model.error_destroy(derr)
	dme, dok := derr.(model.Model_Error)
	testing.expect(t, dok && dme.kind == .Check_Failed && dme.pointer == "/addr/zip" && dme.want.text == "below_minimum")
}

@(test)
pure_maybe_pointer_and_cstring_defaults :: proc(t: ^testing.T) {
	util.deadline(t)
	Ptr_Holder :: struct {
		p: Maybe(^int) `model:"optional"`,
		c: Maybe(cstring) `model:"optional"`,
		n: int,
	}

	reg: model.Registry
	defer model.destroy(&reg)
	nil_ptr: ^int = nil
	non_nil_c: cstring = "hello"
	testing.expect_value(t, model.register(&reg, Ptr_Holder, "p", nil_ptr), nil)
	testing.expect_value(t, model.register(&reg, Ptr_Holder, "c", non_nil_c), nil)

	m, cerr := model.compile(&reg, Ptr_Holder)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	v: Ptr_Holder
	defer model.free_value(&v, type_info_of(Ptr_Holder), context.allocator)
	testing.expect_value(t, both_load(t, &m, `{"n":7}`, &v), nil)
	testing.expect_value(t, v.n, 7)
	testing.expect(t, v.p == nil)
	testing.expect(t, v.c != nil && v.c.? == "hello")
}

@(test)
deep_recursive_struct_and_budget_enforcement :: proc(t: ^testing.T) {
	util.deadline(t)
	Node :: struct {
		val:  int `model:">=0"`,
		next: ^Node `model:"optional"`,
		set:  model.Fields_Set,
	}

	m, cerr := model.compile(nil, Node)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	DEPTH :: 3000
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	for i in 0 ..< DEPTH {
		strings.write_string(&b, `{"val":`)
		strings.write_int(&b, i)
		if i + 1 < DEPTH {
			strings.write_string(&b, `,"next":`)
		}
	}
	for _ in 0 ..< DEPTH {
		strings.write_byte(&b, '}')
	}
	deep_json := strings.to_string(b)

	root: Node
	defer model.free_value(&root, type_info_of(Node), context.allocator)
	testing.expect_value(t, both_load(t, &m, deep_json, &root), nil)

	cur := &root
	count := 0
	for cur != nil {
		testing.expect_value(t, cur.val, count)
		count += 1
		cur = cur.next
	}
	testing.expect_value(t, count, DEPTH)
	testing.expect_value(t, model.validate(&m, &root), nil)

	ddoc, derr := model.dump_document(&m, &root)
	defer tape.destroy(&ddoc)
	testing.expect_value(t, derr, nil)

	small_src := `{"val":1,"next":{"val":2,"next":{"val":3,"next":{"val":4,"next":{"val":5,"next":{"val":6}}}}}}`
	doc := built(t, small_src)
	defer tape.destroy(&doc)

	expect_exceeded :: proc(t: ^testing.T, err: model.Error, want: tape.Budget_Kind, label: string, loc := #caller_location) {
		te, ok1 := err.(tape.Error)
		ex, ok2 := te.(tape.Exceeded)
		testing.expectf(t, ok1 && ok2 && ex.kind == want, "%s: want %v exceeded, got %v", label, want, err, loc = loc)
	}

	out_d: Node
	expect_exceeded(t, model.load_document(&m, &doc, &out_d, opts = {budget = {depth = 3}}), .Depth, "load depth")
	expect_exceeded(t, model.validate(&m, &root, opts = {budget = {depth = 10}}), .Depth, "validate depth")

	out_n: Node
	expect_exceeded(t, model.load_document(&m, &doc, &out_n, opts = {budget = {nodes = 4}}), .Nodes, "load nodes")
	expect_exceeded(t, model.validate(&m, &root, opts = {budget = {nodes = 5}}), .Nodes, "validate nodes")

	out_s: Node
	expect_exceeded(t, model.load_document(&m, &doc, &out_s, opts = {budget = {steps = 3}}), .Steps, "load steps")

	dst_p := Node{val = 0}
	expect_exceeded(t, model.patch_document(&m, &dst_p, &doc, opts = {budget = {steps = 2}}), .Steps, "patch steps")

	deep_doc := built(t, deep_json)
	defer tape.destroy(&deep_doc)
	out_m: Node
	expect_exceeded(t, model.load_document(&m, &deep_doc, &out_m, opts = {budget = {memory = 1024}}), .Memory, "load memory")
}

@(test)
float_to_int_default_bounds :: proc(t: ^testing.T) {
	util.deadline(t)
	Nums :: struct {
		si: i64,
		ui: u64,
	}

	reg_ok: model.Registry
	defer model.destroy(&reg_ok)
	testing.expect_value(t, model.register(&reg_ok, Nums, "si", f64(i64(1) << 50)), nil)
	testing.expect_value(t, model.register(&reg_ok, Nums, "ui", f64(9223372036854775808.0)), nil)
	m_ok, err_ok := model.compile(&reg_ok, Nums)
	defer model.destroy(&m_ok)
	testing.expect_value(t, err_ok, nil)
	v: Nums
	testing.expect_value(t, both_load(t, &m_ok, `{}`, &v), nil)
	testing.expect_value(t, v.si, i64(1) << 50)
	testing.expect_value(t, v.ui, u64(1) << 63)

	bad_si := [?]f64{math.nan_f64(), math.inf_f64(1), math.inf_f64(-1), 1.5, 9223372036854775808.0}
	for x in bad_si {
		reg: model.Registry
		defer model.destroy(&reg)
		re := model.register(&reg, Nums, "si", x)
		me, is_me := re.(model.Model_Error)
		testing.expectf(t, is_me && me.kind == .Wrong_Kind, "i64 default %v should fail, got %v", x, re)
	}
	bad_ui := [?]f64{math.nan_f64(), math.inf_f64(1), -1.0, 2.5, 18446744073709551616.0}
	for x in bad_ui {
		reg: model.Registry
		defer model.destroy(&reg)
		re := model.register(&reg, Nums, "ui", x)
		me, is_me := re.(model.Model_Error)
		testing.expectf(t, is_me && me.kind == .Wrong_Kind, "u64 default %v should fail, got %v", x, re)
	}
}

@(test)
failed_load_rolls_back_without_leaks :: proc(t: ^testing.T) {
	util.deadline(t)
	Child :: struct {
		label: string,
	}
	Rich :: struct {
		name:  string,
		tags:  []string,
		meta:  map[string]string,
		child: ^Child,
		score: int `model:">=100"`,
	}

	m, cerr := model.compile(nil, Rich)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	for path in Load_Path {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		a := mem.tracking_allocator(&track)

		r: Rich
		err := load_by(path, &m, `{"name":"ada","tags":["x","y","z"],"meta":{"k1":"v1","k2":"v2"},"child":{"label":"sub"},"score":5}`, &r, allocator = a)
		expect_kind(t, err, .Below_Minimum)
		model.error_destroy(err, a)

		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
		testing.expect(t, r.name == "" && r.tags == nil && r.meta == nil && r.child == nil && r.score == 0)
	}
}

@(test)
attributes_text_and_grouped_repeated_elements :: proc(t: ^testing.T) {
	util.deadline(t)
	Item :: struct {
		id:   string,
		text: string `stury:"#text"`,
	}
	Item_Doc :: struct {
		item: Item,
	}
	m1, c1 := model.compile(nil, Item_Doc)
	defer model.destroy(&m1)
	testing.expect_value(t, c1, nil)

	// An element with an attribute and a text is a string value carrying the attribute.
	doc1 := token_doc(t, {
		{kind = .Object},
		{kind = .Key, text = "item"},
		{kind = .String, text = "hello", attributes = {{"id", "7"}}},
		{kind = .Close},
	})
	defer tape.destroy(&doc1)
	d1: Item_Doc
	defer model.free_value(&d1, type_info_of(Item_Doc), context.allocator)
	testing.expect_value(t, model.load_document(&m1, &doc1, &d1), nil)
	testing.expect_value(t, d1.item.id, "7")
	testing.expect_value(t, d1.item.text, "hello")

	Root :: struct {
		id:   string,
		name: string,
		tag:  []string,
	}
	Root_Doc :: struct {
		r: Root,
	}
	m2, c2 := model.compile(nil, Root_Doc)
	defer model.destroy(&m2)
	testing.expect_value(t, c2, nil)

	// A repeated member name reads as a list under `.Group`.
	doc2 := token_doc(t, {
		{kind = .Object},
		{kind = .Key, text = "r"},
		{kind = .Object, attributes = {{"id", "42"}}},
		{kind = .Key, text = "name"},
		{kind = .String, text = "stury"},
		{kind = .Key, text = "tag"},
		{kind = .String, text = "a"},
		{kind = .Key, text = "tag"},
		{kind = .String, text = "b"},
		{kind = .Close},
		{kind = .Close},
	})
	defer tape.destroy(&doc2)
	d2: Root_Doc
	defer model.free_value(&d2, type_info_of(Root_Doc), context.allocator)
	testing.expect_value(t, model.load_document(&m2, &doc2, &d2, opts = {dups = .Group}), nil)
	testing.expect_value(t, d2.r.id, "42")
	testing.expect_value(t, d2.r.name, "stury")
	testing.expect(t, len(d2.r.tag) == 2 && d2.r.tag[0] == "a" && d2.r.tag[1] == "b")

	doc3 := token_doc(t, {
		{kind = .Object},
		{kind = .Key, text = "r"},
		{kind = .Object, attributes = {{"id", "1"}}},
		{kind = .Key, text = "name"},
		{kind = .String, text = "one"},
		{kind = .Key, text = "tag"},
		{kind = .String, text = "only"},
		{kind = .Close},
		{kind = .Close},
	})
	defer tape.destroy(&doc3)
	d3: Root_Doc
	defer model.free_value(&d3, type_info_of(Root_Doc), context.allocator)
	testing.expect_value(t, model.load_document(&m2, &doc3, &d3, opts = {dups = .Group}), nil)
	testing.expect(t, len(d3.r.tag) == 1 && d3.r.tag[0] == "only")
}

@(test)
tabular_cells_numeric_cells_and_positional_rows :: proc(t: ^testing.T) {
	util.deadline(t)
	Person :: struct {
		name:   string `model:"len>=2"`,
		age:    int `model:">=0"`,
		active: bool,
	}
	m, cerr := model.compile(nil, []Person)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	// Cells spelled as text read as the integer and the boolean they spell.
	doc1 := tabular_doc(t, `[{"name":"ada","age":"36","active":"true"},{"name":"bob","age":"25","active":"false"}]`)
	defer tape.destroy(&doc1)
	rows1: []Person
	defer model.free_value(&rows1, type_info_of([]Person), context.allocator)
	testing.expect_value(t, model.load_document(&m, &doc1, &rows1), nil)
	testing.expect_value(t, len(rows1), 2)
	testing.expect(t, rows1[0].name == "ada" && rows1[0].age == 36 && rows1[0].active)
	testing.expect(t, rows1[1].name == "bob" && rows1[1].age == 25 && !rows1[1].active)

	// A cell outside a tabular document stays text.
	text_rows: []Person
	defer model.free_value(&text_rows, type_info_of([]Person), context.allocator)
	text_err := both_load(t, &m, `[{"name":"ada","age":"36","active":"true"}]`, &text_rows)
	defer model.error_destroy(text_err)
	expect_kind(t, text_err, .Wrong_Kind)

	// An invalid row is caught with the row and field pointer when the cells are already numbers.
	bdoc := tabular_doc(t, `[{"name":"ada","age":-5,"active":true}]`)
	defer tape.destroy(&bdoc)
	sink: model.Sink
	defer model.destroy(&sink)
	bad_rows: []Person
	defer model.free_value(&bad_rows, type_info_of([]Person), context.allocator)
	testing.expect(t, model.load_document(&m, &bdoc, &bad_rows, &sink) != nil)
	testing.expect(t, len(sink.entries) == 1 && sink.entries[0].kind == .Below_Minimum && sink.entries[0].pointer == "/0/age")

	// A numeric cell loads into a string field as its text.
	Code_Row :: struct {
		name: string,
		code: string,
	}
	mc, cmc := model.compile(nil, []Code_Row)
	defer model.destroy(&mc)
	testing.expect_value(t, cmc, nil)
	doc2 := tabular_doc(t, `[{"name":"ada","code":12345}]`)
	defer tape.destroy(&doc2)
	rows2: []Code_Row
	defer model.free_value(&rows2, type_info_of([]Code_Row), context.allocator)
	testing.expect_value(t, model.load_document(&mc, &doc2, &rows2), nil)
	testing.expect(t, len(rows2) == 1 && rows2[0].name == "ada" && rows2[0].code == "12345")

	// Rows of cells with no header load positionally into struct fields.
	doc3 := tabular_doc(t, `[["ada","36","true"],["bob","25","false"]]`)
	defer tape.destroy(&doc3)
	rows3: []Person
	defer model.free_value(&rows3, type_info_of([]Person), context.allocator)
	testing.expect_value(t, model.load_document(&m, &doc3, &rows3), nil)
	testing.expect_value(t, len(rows3), 2)
	testing.expect(t, rows3[0].name == "ada" && rows3[0].age == 36 && rows3[0].active)
	testing.expect(t, rows3[1].name == "bob" && rows3[1].age == 25 && !rows3[1].active)
}

@(test)
using_embedded_struct_padding_skip_and_required_tag :: proc(t: ^testing.T) {
	util.deadline(t)
	Base :: struct {
		id:   int `model:">=1"`,
		name: string `model:"len>=2"`,
	}
	Derived :: struct {
		using base: Base,
		_:          [4]u8,
		opt:        Maybe(int) `stury:",required"`,
	}

	m, cerr := model.compile(nil, Derived)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	d: Derived
	defer model.free_value(&d, type_info_of(Derived), context.allocator)
	testing.expect_value(t, both_load(t, &m, `{"id":7,"name":"ada","opt":42}`, &d), nil)
	testing.expect(t, d.id == 7 && d.name == "ada" && d.opt != nil && d.opt.? == 42)
	testing.expect_value(t, model.validate(&m, &d), nil)

	out, derr := dumped(&m, &d, {check = true})
	testing.expect_value(t, derr, nil)
	testing.expect_value(t, out, `{"id":7,"name":"ada","opt":42}`)

	d2: Derived
	lerr := both_load(t, &m, `{"id":7,"name":"ada"}`, &d2)
	defer model.error_destroy(lerr)
	me, ok := lerr.(model.Model_Error)
	testing.expectf(t, ok && me.kind == .Missing_Field && me.pointer == "/opt", "want missing /opt, got %v", lerr)
}

@(test)
partial_patch_runs_after_hook_post_merge :: proc(t: ^testing.T) {
	util.deadline(t)
	Address :: struct {
		city: string `model:"len>=2"`,
		zip:  int `model:">=1"`,
		set:  model.Fields_Set,
	}
	Profile :: struct {
		addr: Maybe(Address) `model:"optional"`,
		set:  model.Fields_Set,
	}

	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Profile, "addr", proc(v: Maybe(Address), r: ^model.Report) {
		if a, ok := v.?; ok {
			if a.city == "" || a.zip < 10000 {
				model.fail(r, "need city and 5-digit zip")
			}
		}
	}), nil)

	m, cerr := model.compile(&reg, Profile)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	p: Profile
	defer model.free_value(&p, type_info_of(Profile), context.allocator)
	testing.expect_value(t, both_load(t, &m, `{"addr":{"city":"Paris","zip":75001}}`, &p), nil)

	testing.expect_value(t, model.patch(&m, &p, transmute([]u8)string(`{"addr":{"zip":75002}}`), &mock.FMT, &mock.READS), nil)
	testing.expect(t, p.addr != nil && p.addr.?.city == "Paris" && p.addr.?.zip == 75002)

	perr := model.patch(&m, &p, transmute([]u8)string(`{"addr":{"zip":99}}`), &mock.FMT, &mock.READS)
	defer model.error_destroy(perr)
	expect_kind(t, perr, .Custom)
	testing.expect_value(t, p.addr.?.zip, 75002)
}

@(test)
union_tag_missing_key_and_scalar_fallback :: proc(t: ^testing.T) {
	util.deadline(t)
	A :: struct {
		x: int,
	}
	B :: struct {
		y: string,
	}
	Tagged :: union {
		A,
		B,
	}
	Wrap_Tagged :: struct {
		u: Tagged,
	}
	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, model.Union_Rule{type = Tagged, mode = .Tag, tag = "kind"}), nil)
	m1, c1 := model.compile(&reg, Wrap_Tagged)
	defer model.destroy(&m1)
	testing.expect_value(t, c1, nil)

	wt: Wrap_Tagged
	err1 := both_load(t, &m1, `{"u":{"x":1}}`, &wt)
	defer model.error_destroy(err1)
	me1, ok1 := err1.(model.Model_Error)
	testing.expectf(t, ok1 && me1.kind == .No_Arm, "want .No_Arm, got %v", err1)

	Scalar_U :: union {
		i64,
		f64,
	}
	Wrap_Scalar :: struct {
		v: Scalar_U,
	}
	m2, c2 := model.compile(nil, Wrap_Scalar)
	defer model.destroy(&m2)
	testing.expect_value(t, c2, nil)

	ws1: Wrap_Scalar
	testing.expect_value(t, both_load(t, &m2, `{"v":42}`, &ws1), nil)
	testing.expect_value(t, ws1.v.(i64), i64(42))

	ws2: Wrap_Scalar
	testing.expect_value(t, both_load(t, &m2, `{"v":1.5}`, &ws2), nil)
	testing.expect_value(t, ws2.v.(f64), f64(1.5))
}

@(private = "file")
Add :: struct { a: Expr `model:"optional"` }

@(private = "file")
Mul :: struct { m: Expr `model:"optional"` }

// Both arms read any object, so every level of a nested value has two arms to try.
@(private = "file")
Expr :: union { ^Add, ^Mul }

// `{"a":{"a":...{}}}`, `depth` objects deep, in `context.temp_allocator`.
@(private = "file")
nested_adds :: proc(depth: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	for _ in 0 ..< depth { strings.write_string(&b, `{"a":`) }
	strings.write_string(&b, "{}")
	for _ in 0 ..< depth { strings.write_byte(&b, '}') }
	return strings.to_string(b)
}

@(private = "file")
add_depth :: proc(e: Expr) -> int {
	n := 0
	for cur := e; cur != nil; n += 1 {
		add, is_add := cur.(^Add)
		if !is_add { return -1 }
		cur = add.a
	}
	return n
}

@(test)
union_arms_of_nested_values_cost_linear_work :: proc(t: ^testing.T) {
	util.deadline(t)
	m, cerr := model.compile(nil, Expr)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	// Each level reads one struct to choose its arm and one to load it, so the steps a load takes are linear in depth.
	DEPTH :: 2000
	text := nested_adds(DEPTH)
	out: Expr
	err := doc_load(&m, text, &out, opts = {budget = {steps = 3 * (DEPTH + 1)}})
	defer model.free_value(&out, type_info_of(Expr), context.allocator)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, add_depth(out), DEPTH + 1)
}

@(test)
union_arm_probes_decode_what_a_validator_reads :: proc(t: ^testing.T) {
	util.deadline(t)
	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Add, proc(v: Add, r: ^model.Report) { if v.a == nil { model.fail(r, "no operand") } }), nil)
	m, cerr := model.compile(&reg, Expr)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	// The inner `{}` is no `Add`, whose validator wants an operand, so it reads as a `Mul`, and the outer `Add` it
	// holds passes its validator only when probing it decodes that `Mul`.
	out: Expr
	err := doc_load(&m, `{"a":{}}`, &out)
	defer model.free_value(&out, type_info_of(Expr), context.allocator)
	testing.expect_value(t, err, nil)
	add, is_add := out.(^Add)
	testing.expect(t, is_add)
	if is_add {
		_, inner_mul := add.a.(^Mul)
		testing.expect(t, inner_mul)
	}
}

@(test)
union_arm_probes_count_against_the_budget :: proc(t: ^testing.T) {
	util.deadline(t)
	m, cerr := model.compile(nil, Expr)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	// The load reads 15 structs, and choosing each one's arm reads it once more.
	out: Expr
	err := doc_load(&m, nested_adds(14), &out, opts = {budget = {steps = 20}})
	defer model.free_value(&out, type_info_of(Expr), context.allocator)
	te, _ := err.(tape.Error)
	exc, is_exc := te.(tape.Exceeded)
	testing.expectf(t, is_exc && exc.kind == .Steps, "want a steps budget failure, got %v", err)
}

@(test)
union_arm_that_fails_frees_what_it_read :: proc(t: ^testing.T) {
	util.deadline(t)
	Num :: struct { n: i64 }
	Boxed :: union { ^Num, string }
	m, cerr := model.compile(nil, Boxed)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	out: Boxed
	err := doc_load(&m, `{"n":"x"}`, &out, allocator = mem.tracking_allocator(&track))
	me, _ := err.(model.Model_Error)
	testing.expect_value(t, me.kind, model.Error_Kind.Wrong_Kind)
	model.error_destroy(err, mem.tracking_allocator(&track))
	testing.expect_value(t, len(track.allocation_map), 0)
}

@(private = "file")
Box :: struct { side: string }

@(private = "file")
Disc :: struct { r: string }

@(private = "file")
Shape :: union { Box, Disc }

// The value a markup element with the attributes `kind="Box"` and `side` and no content reads as: a null root that
// carries them. The document borrows `text`.
@(private = "file")
attribute_doc :: proc(t: ^testing.T, side: string) -> tape.Document {
	text := strings.concatenate({`null kind="Box" side="`, side, `"`}, context.temp_allocator)
	doc := built(t, text[:4])
	doc.src = transmute([]u8)text
	kind, kok := tape.attribute_fact(tape.ROOT, 5, 4, 15)
	side_fact, sok := tape.attribute_fact(tape.ROOT, 16, 4, u64(len(text)))
	testing.expect(t, kok && sok)
	facts := make([]tape.Fact, 2, doc.allocator)
	facts[0], facts[1] = kind, side_fact
	doc.facts = facts
	doc.present += {.Attribute}
	return doc
}

// Where the value of `side` starts in an `attribute_doc`.
@(private = "file")
SIDE_AT :: u64(22)

@(private = "file")
load_attributes :: proc(t: ^testing.T, reg: ^model.Registry, $T: typeid, side: string, out: ^T) -> model.Error {
	m, cerr := model.compile(reg, T)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)
	doc := attribute_doc(t, side)
	defer tape.destroy(&doc)
	return model.load_document(&m, &doc, out)
}

@(test)
element_with_only_attributes_reads_as_a_struct_through_maybe_pointer_and_union :: proc(t: ^testing.T) {
	util.deadline(t)
	maybe_box: Maybe(Box)
	testing.expect_value(t, load_attributes(t, nil, Maybe(Box), "2", &maybe_box), nil)
	defer model.free_value(&maybe_box, type_info_of(Maybe(Box)), context.allocator)
	box, has_box := maybe_box.?
	testing.expect(t, has_box && box.side == "2")

	box_ptr: ^Box
	testing.expect_value(t, load_attributes(t, nil, ^Box, "2", &box_ptr), nil)
	defer model.free_value(&box_ptr, type_info_of(^Box), context.allocator)
	testing.expect(t, box_ptr != nil && box_ptr.side == "2")

	untagged: Shape
	testing.expect_value(t, load_attributes(t, nil, Shape, "2", &untagged), nil)
	defer model.free_value(&untagged, type_info_of(Shape), context.allocator)
	ub, is_ub := untagged.(Box)
	testing.expect(t, is_ub && ub.side == "2")

	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, model.Union_Rule{type = Shape, mode = .Tag, tag = "kind"}), nil)
	tagged: Shape
	testing.expect_value(t, load_attributes(t, &reg, Shape, "2", &tagged), nil)
	defer model.free_value(&tagged, type_info_of(Shape), context.allocator)
	tb, is_tb := tagged.(Box)
	testing.expect(t, is_tb && tb.side == "2")
}

@(test)
attribute_values_read_as_what_they_spell_and_fail_at_their_place :: proc(t: ^testing.T) {
	util.deadline(t)
	Num_Box :: struct { side: i64 }
	Flag_Box :: struct { side: bool }
	Opt_Box :: struct { side: Maybe(int) }
	Long_Box :: struct { side: string `model:"len>=5"` }

	nb: Num_Box
	testing.expect_value(t, load_attributes(t, nil, Num_Box, "2", &nb), nil)
	testing.expect_value(t, nb.side, 2)
	fb: Flag_Box
	testing.expect_value(t, load_attributes(t, nil, Flag_Box, "true", &fb), nil)
	testing.expect(t, fb.side)
	ob: Opt_Box
	testing.expect_value(t, load_attributes(t, nil, Opt_Box, "42", &ob), nil)
	testing.expect_value(t, ob.side.? or_else 0, 42)

	bad := load_attributes(t, nil, Num_Box, "x", &nb)
	defer model.error_destroy(bad)
	me, _ := bad.(model.Model_Error)
	testing.expect_value(t, me.kind, model.Error_Kind.Wrong_Kind)
	testing.expect_value(t, me.at, SIDE_AT)
	testing.expect_value(t, me.pointer, "/side")

	lb: Long_Box
	short := load_attributes(t, nil, Long_Box, "abc", &lb)
	defer model.error_destroy(short)
	se, _ := short.(model.Model_Error)
	testing.expect_value(t, se.kind, model.Error_Kind.Too_Short)
	testing.expect_value(t, se.at, SIDE_AT)
}

@(test)
refuse_finds_a_repeated_key_inside_an_unknown_member :: proc(t: ^testing.T) {
	util.deadline(t)
	Known :: struct { k: i64 }
	m, cerr := model.compile(nil, Known)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	for c in ([]struct { text, pointer: string }{
		{`{"k":1,"extra":{"p":1,"q":{"r":1,"r":2}}}`, "/extra/q/r"},
		{`{"k":1,"extra":[{"p":1},{"p":1,"p":2}]}`, "/extra/1/p"},
	}) {
		// A document built keeping repeats meets the refusal in the load, the load's own build in its walk.
		doc := built(t, c.text, opts = {dups = .All})
		defer tape.destroy(&doc)
		out: Known
		err := model.load_document(&m, &doc, &out)
		me, _ := err.(model.Model_Error)
		testing.expect_value(t, me.kind, model.Error_Kind.Duplicate_Key)
		testing.expect_value(t, me.pointer, c.pointer)
		model.error_destroy(err)

		expect_dup_refused(t, &m, c.text, with_sink = false)
		testing.expect_value(t, both_load(t, &m, c.text, &out, opts = {dups = .Last}), nil)
		testing.expect_value(t, out.k, 1)
	}

	// A type the streaming walk cannot stream falls back to a built document and still refuses repeats in unknown members.
	Unstreamed_Rec :: struct {
		x: i64 `model:"optional"`,
		u: union { i64, string } `model:"optional"`,
	}
	um, ucerr := model.compile(nil, Unstreamed_Rec)
	defer model.destroy(&um)
	testing.expect_value(t, ucerr, nil)
	for bad in ([]string{`{"zz":{"q":1,"q":2},"x":1}`, `{"zz":[{"q":1,"q":2}],"x":1}`}) {
		expect_dup_refused(t, &um, bad, with_sink = false)
	}
	uok: Unstreamed_Rec
	testing.expect_value(t, both_load(t, &um, `{"zz":{"q":1},"x":1}`, &uok, opts = {dups = .Refuse}), nil)
	testing.expect_value(t, uok.x, i64(1))
}

@(test)
a_patch_merges_only_the_present_fields :: proc(t: ^testing.T) {
	util.deadline(t)
	Account :: struct {
		name:  string,
		quota: int,
		set:   model.Fields_Set,
	}
	m, merr := model.compile(nil, Account)
	defer model.destroy(&m)
	testing.expect_value(t, merr, nil)
	existing := Account{name = strings.clone("ada"), quota = 1}
	defer model.free_value(&existing, type_info_of(Account), context.allocator)

	doc := built(t, `{"quota":7}`)
	defer tape.destroy(&doc)
	testing.expect_value(t, model.patch_document(&m, &existing, &doc), nil)
	testing.expect_value(t, existing.name, "ada")
	testing.expect_value(t, existing.quota, 7)
	testing.expect(t, model.was_set(&m, Account, existing.set, "quota") && !model.was_set(&m, Account, existing.set, "name"))

	bad := built(t, `{"quota":"x"}`)
	defer tape.destroy(&bad)
	perr := model.patch_document(&m, &existing, &bad)
	expect_kind(t, perr, .Wrong_Kind)
	model.error_destroy(perr)
	testing.expect_value(t, existing.quota, 7)
}

@(test)
consistent_duplicate_policy_across_all_entrypoints :: proc(t: ^testing.T) {
	util.deadline(t)
	Item :: struct {
		n:   int `model:">=0"`,
		set: model.Fields_Set,
	}
	m, cerr := model.compile(nil, Item)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	dup_text := `{"n":1,"n":2}`
	dup_src := transmute([]u8)dup_text
	v: Item
	sink: model.Sink
	defer model.destroy(&sink)

	// The default policy refuses a repeated key at every entry point.
	expect_dup_refused(t, &m, dup_text)

	expect_sink_dup :: proc(t: ^testing.T, sink: ^model.Sink, err: model.Error, loc := #caller_location) {
		testing.expect(t, err != nil && len(sink.entries) == 1 && sink.entries[0].kind == .Duplicate_Key, loc = loc)
		model.error_destroy(err)
	}

	doc, berr := mock.build_text(dup_text, nil, {dups = .All})
	defer tape.destroy(&doc)
	testing.expect_value(t, berr, nil)
	model.sink_clear(&sink)
	expect_sink_dup(t, &sink, model.load_document(&m, &doc, &v, &sink))

	mv := []rules.Member_Value{{"n", i64(1)}, {"n", i64(2)}}
	model.sink_clear(&sink)
	expect_sink_dup(t, &sink, model.load_value(&m, mv, &v, &sink))

	existing := Item{n = 10}
	model.sink_clear(&sink)
	expect_sink_dup(t, &sink, model.patch(&m, &existing, dup_src, &mock.FMT, &mock.READS, &sink))
	testing.expect_value(t, existing.n, 10)

	v = {}
	testing.expect_value(t, both_load(t, &m, `{"n":-5,"n":7}`, &v, opts = {dups = .Last}), nil)
	testing.expect_value(t, v.n, 7)

	v = {}
	testing.expect_value(t, both_load(t, &m, `{"n":7,"n":-5}`, &v, opts = {dups = .First}), nil)
	testing.expect_value(t, v.n, 7)

	bad := model.load(&m, dup_src, &mock.FMT, &mock.READS, &v, nil, {dups = .All})
	expect_kind(t, bad, .Bad_Option)
	model.error_destroy(bad)
}

@(test)
shared_model_is_thread_safe :: proc(t: ^testing.T) {
	util.deadline(t)
	Msg :: struct {
		user: string `model:"len>=2,pattern=^[a-z]+$"`,
		seq:  i64 `model:">=0"`,
	}
	m, cerr := model.compile(nil, Msg)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	Worker :: struct {
		m:  ^model.Model(Msg),
		ok: bool,
	}
	workers: [4]Worker
	threads: [4]^thread.Thread
	for i in 0 ..< 4 {
		workers[i] = {m = &m, ok = true}
		threads[i] = thread.create_and_start_with_data(&workers[i], proc(data: rawptr) {
			w := (^Worker)(data)
			for iter in 0 ..< 50 {
				v: Msg
				for path in Load_Path {
					err := load_by(path, w.m, `{"user":"ada","seq":42}`, &v)
					if err != nil || v.user != "ada" || v.seq != 42 {
						w.ok = false
					}
					if model.validate(w.m, &v) != nil {
						w.ok = false
					}
					model.free_value(&v, type_info_of(Msg), context.allocator)
					v = {}
				}
				_ = iter
			}
		})
	}
	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}
	for w in workers {
		testing.expect(t, w.ok)
	}
}

@(test)
failed_map_and_capture_map_loads_no_leak :: proc(t: ^testing.T) {
	util.deadline(t)
	Entry :: struct {
		name:  string,
		count: i64,
	}
	With_Cap :: struct {
		id:    string,
		extra: map[string]Entry `stury:",unknown"`,
	}

	m_map, em := model.compile(nil, map[string]Entry)
	defer model.destroy(&m_map)
	testing.expect_value(t, em, nil)
	m_cap, ec := model.compile(nil, With_Cap)
	defer model.destroy(&m_cap)
	testing.expect_value(t, ec, nil)

	// Value failure with `sink == nil` (default) must free staged `kbuf`/`vbuf` from pending `.Map_Insert` frames.
	{
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		a := mem.tracking_allocator(&track)

		doc_map := built(t, `{"ok":{"name":"alice","count":1},"bad":{"name":"bob","count":"nope"}}`)
		defer tape.destroy(&doc_map)
		out_m: map[string]Entry
		err := model.load_document(&m_map, &doc_map, &out_m, allocator = a)
		testing.expect(t, err != nil)
		model.error_destroy(err, a)
		testing.expect_value(t, len(track.allocation_map), 0)

		doc_cap := built(t, `{"id":"r1","ok":{"name":"alice","count":1},"bad":{"name":"bob","count":"nope"}}`)
		defer tape.destroy(&doc_cap)
		out_c: With_Cap
		err2 := model.load_document(&m_cap, &doc_cap, &out_c, allocator = a)
		testing.expect(t, err2 != nil)
		model.error_destroy(err2, a)
		testing.expect_value(t, len(track.allocation_map), 0)
	}

	// OOM sweep over map and capture-map loads must leave zero leaks at every `fail_at`.
	doc_map := built(t, `{"k1":{"name":"alpha","count":1},"k2":{"name":"beta","count":2}}`)
	defer tape.destroy(&doc_map)
	for fail_at in 0 ..< 48 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		f := util.Failing{backing = mem.tracking_allocator(&track), fail_at = fail_at}
		fa := util.failing_allocator(&f)
		out_m: map[string]Entry
		err := model.load_document(&m_map, &doc_map, &out_m, allocator = fa)
		if err == nil { model.free_value(&out_m, type_info_of(map[string]Entry), fa) }
		model.error_destroy(err, fa)
		testing.expectf(t, len(track.allocation_map) == 0, "map OOM fail_at=%d leaked %d allocations", fail_at, len(track.allocation_map))
		if !f.failed { break }
	}

	doc_cap := built(t, `{"id":"root","k1":{"name":"alpha","count":1},"k2":{"name":"beta","count":2}}`)
	defer tape.destroy(&doc_cap)
	for fail_at in 0 ..< 48 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		f := util.Failing{backing = mem.tracking_allocator(&track), fail_at = fail_at}
		fa := util.failing_allocator(&f)
		out_c: With_Cap
		err := model.load_document(&m_cap, &doc_cap, &out_c, allocator = fa)
		if err == nil { model.free_value(&out_c, type_info_of(With_Cap), fa) }
		model.error_destroy(err, fa)
		testing.expectf(t, len(track.allocation_map) == 0, "capture OOM fail_at=%d leaked %d allocations", fail_at, len(track.allocation_map))
		if !f.failed { break }
	}
}

@(private = "file")
Rec_Attr_U :: union { ^Rec_Attr_U, Box }

@(private = "file")
Rec_Only_U :: union { ^Rec_Only_U, i64 }

@(test)
recursive_union_reads_attributes_no_overflow :: proc(t: ^testing.T) {
	util.deadline(t)
	u: Rec_Attr_U
	err := load_attributes(t, nil, Rec_Attr_U, "7", &u)
	defer model.free_value(&u, type_info_of(Rec_Attr_U), context.allocator)
	testing.expect_value(t, err, nil)
	b, is_b := u.(Box)
	testing.expect(t, is_b && b.side == "7")

	// Recursive union with no struct/map arm must also terminate without overflowing the stack.
	u2: Rec_Only_U
	err2 := load_attributes(t, nil, Rec_Only_U, "7", &u2)
	defer model.error_destroy(err2)
	testing.expect_value(t, err2, nil)
	testing.expect(t, u2 == nil)
}

@(test)
tag_union_epoch_number_time :: proc(t: ^testing.T) {
	util.deadline(t)
	When :: union { time.Time, string }
	Holder :: struct { ts: When }
	m, cerr := model.compile(nil, Holder)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	h: Holder
	defer model.free_value(&h, type_info_of(Holder), context.allocator)
	testing.expect_value(t, doc_load(&m, `{"ts":1700000000}`, &h), nil)
	tm, is_tm := h.ts.(time.Time)
	testing.expect(t, is_tm && tm._nsec == time.unix(1700000000, 0)._nsec)
}

@(test)
merge_deep_nested_maybe_struct_iterative :: proc(t: ^testing.T) {
	util.deadline(t)
	L5 :: struct { val: string, keep: i64, set: model.Fields_Set }
	L4 :: struct { child: Maybe(L5), keep: i64, set: model.Fields_Set }
	L3 :: struct { child: Maybe(L4), keep: i64, set: model.Fields_Set }
	L2 :: struct { child: Maybe(L3), keep: i64, set: model.Fields_Set }
	L1 :: struct { child: Maybe(L2), keep: i64, set: model.Fields_Set }
	Root :: struct { child: Maybe(L1), keep: i64, set: model.Fields_Set }

	m, cerr := model.compile(nil, Root)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	existing := Root{
		keep = 1,
		child = L1{
			keep = 2,
			child = L2{
				keep = 3,
				child = L3{
					keep = 4,
					child = L4{
						keep = 5,
						child = L5{val = strings.clone("old"), keep = 6},
					},
				},
			},
		},
	}
	defer model.free_value(&existing, type_info_of(Root), context.allocator)

	patch_doc := built(t, `{"child":{"child":{"child":{"child":{"child":{"val":"new"}}}}}}`)
	defer tape.destroy(&patch_doc)
	testing.expect_value(t, model.patch_document(&m, &existing, &patch_doc), nil)
	l5 := existing.child.?.child.?.child.?.child.?.child.?
	testing.expect_value(t, l5.val, "new")
	testing.expect_value(t, l5.keep, 6)
	testing.expect_value(t, existing.keep, 1)
	testing.expect_value(t, existing.child.?.keep, 2)
}

@(test)
load_small_value_zero_heap_scratch_spill :: proc(t: ^testing.T) {
	util.deadline(t)
	Small :: struct {
		name: string,
		port: i64,
		ok:   bool,
	}
	m, cerr := model.compile(nil, Small)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	doc := built(t, `{"name":"svc","port":8080,"ok":true}`)
	defer tape.destroy(&doc)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	scr := mem.tracking_allocator(&track)

	out: Small
	defer model.free_value(&out, type_info_of(Small), context.allocator)
	testing.expect_value(t, model.load_document(&m, &doc, &out, opts = {scratch = scr}), nil)
	testing.expect_value(t, out.name, "svc")
	testing.expect_value(t, out.port, 8080)
	testing.expect_value(t, track.total_allocation_count, 0)
}

@(test)
enumerated_array_and_endian_floats_parity :: proc(t: ^testing.T) {
	util.deadline(t)

	Axis :: enum u8 { X, Y, Z }
	Sparse_Axis :: enum u8 { Low = 1, High = 5 }
	Rec :: struct {
		coords: [Axis]f64le,
		labels: [Axis]string,
		f32v:   f32le `model:"optional"`,
		f64v:   f64le `model:"optional,>=0"`,
	}

	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Rec, "f32v", f32le(1.5)), nil)
	testing.expect_value(t, model.register(&reg, Rec, "f64v", f64le(2.25)), nil)
	m, cerr := model.compile(&reg, Rec)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	// Load via both streaming and document paths, checking defaults, enumerated array strings, and endian floats.
	v: Rec
	defer model.free_value(&v, type_info_of(Rec), context.allocator)
	lerr := both_load(t, &m, `{"coords":[1.25,-2.5,3.75],"labels":["x","y","z"]}`, &v)
	testing.expect_value(t, lerr, nil)
	testing.expect_value(t, v.coords[.X], f64le(1.25))
	testing.expect_value(t, v.coords[.Y], f64le(-2.5))
	testing.expect_value(t, v.coords[.Z], f64le(3.75))
	testing.expect_value(t, v.labels[.X], "x")
	testing.expect_value(t, v.labels[.Y], "y")
	testing.expect_value(t, v.labels[.Z], "z")
	testing.expect_value(t, v.f32v, f32le(1.5))
	testing.expect_value(t, v.f64v, f64le(2.25))

	// Validate, dump_document, and round-trip back.
	testing.expect_value(t, model.validate(&m, &v), nil)
	text, derr := dumped(&m, &v)
	testing.expect_value(t, derr, nil)
	v2: Rec
	defer model.free_value(&v2, type_info_of(Rec), context.allocator)
	testing.expect_value(t, both_load(t, &m, text, &v2), nil)
	testing.expect_value(t, v2.coords, v.coords)
	testing.expect_value(t, v2.labels, v.labels)
	testing.expect_value(t, v2.f32v, v.f32v)
	testing.expect_value(t, v2.f64v, v.f64v)

	// Wrong length for enumerated array is refused on both paths.
	v_short: Rec
	defer model.free_value(&v_short, type_info_of(Rec), context.allocator)
	serr := both_load(t, &m, `{"coords":[1,2],"labels":["a","b","c"]}`, &v_short)
	sme, is_sme := serr.(model.Model_Error)
	testing.expectf(t, is_sme && sme.kind == .Too_Few, "short enumerated array: %v", serr)
	model.error_destroy(serr)

	// Negative f64le violates `>=0`.
	v_neg: Rec
	defer model.free_value(&v_neg, type_info_of(Rec), context.allocator)
	nerr := both_load(t, &m, `{"coords":[1,2,3],"labels":["a","b","c"],"f64v":-1.0}`, &v_neg)
	nme, is_nme := nerr.(model.Model_Error)
	testing.expectf(t, is_nme && nme.kind == .Below_Minimum, "negative f64le: %v", nerr)
	model.error_destroy(nerr)

	// Sparse enumerated array and foreign-endian floats are refused at compile time as `.Unsupported`.
	Sparse_Rec :: struct { s: #sparse [Sparse_Axis]i32 }
	ms, mserr := model.compile(nil, Sparse_Rec)
	defer model.destroy(&ms)
	msme, is_msme := mserr.(model.Model_Error)
	testing.expectf(t, is_msme && msme.kind == .Unsupported, "sparse enum array: %v", mserr)

	Foreign_Float :: struct { f: f64be }
	when ODIN_ENDIAN == .Little {
		mf, mferr := model.compile(nil, Foreign_Float)
		defer model.destroy(&mf)
		mfme, is_mfme := mferr.(model.Model_Error)
		testing.expectf(t, is_mfme && mfme.kind == .Unsupported, "foreign endian float: %v", mferr)
	}
}

@(test)
bytes_length_error_uses_byte_noun :: proc(t: ^testing.T) {
	util.deadline(t)
	// End-to-end: `[]u8` length failures emit `"byte"`/`"bytes"`, while `string` emits `"character"`/`"characters"`.
	Both :: struct {
		raw:  []u8   `model:"len>=4,len<=6,optional"`,
		name: string `model:"len>=4,len<=6,optional"`,
	}
	m, cerr := model.compile(nil, Both)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	out: Both
	defer model.free_value(&out, type_info_of(Both), context.allocator)

	// 1. `string` via `model.load` / `model.load_document` -> `"characters"`.
	err_str_short := both_load(t, &m, `{"name":"ab"}`, &out)
	defer model.error_destroy(err_str_short)
	me_ss, ok_ss := err_str_short.(model.Model_Error)
	testing.expectf(t, ok_ss && me_ss.kind == .Too_Short && me_ss.operand == "at least 4 characters", "str short: %v", err_str_short)

	err_str_long := both_load(t, &m, `{"name":"abcdefgh"}`, &out)
	defer model.error_destroy(err_str_long)
	me_sl, ok_sl := err_str_long.(model.Model_Error)
	testing.expectf(t, ok_sl && me_sl.kind == .Too_Long && me_sl.operand == "at most 6 characters", "str long: %v", err_str_long)

	// 2. `[]u8` via JSON base64 (`both_load`) -> `"bytes"`.
	err_b64_short := both_load(t, &m, `{"raw":"AQ"}`, &out)
	defer model.error_destroy(err_b64_short)
	me_bs, ok_bs := err_b64_short.(model.Model_Error)
	testing.expectf(t, ok_bs && me_bs.kind == .Too_Short && me_bs.operand == "at least 4 bytes", "b64 short: %v", err_b64_short)

	err_b64_long := both_load(t, &m, `{"raw":"AQIDBAUG"}`, &out)
	defer model.error_destroy(err_b64_long)
	me_bl, ok_bl := err_b64_long.(model.Model_Error)
	testing.expectf(t, ok_bl && me_bl.kind == .Too_Long && me_bl.operand == "at most 6 bytes", "b64 long: %v", err_b64_long)

	// 3. `[]u8` via native `.Bytes` document node (`model.load_document`) -> `"bytes"`.
	doc_short := built(t, `{"raw":"ab"}`)
	defer tape.destroy(&doc_short)
	mock.mark_bytes(&doc_short, 2)
	err_bin_short := model.load_document(&m, &doc_short, &out)
	defer model.error_destroy(err_bin_short)
	me_bins, ok_bins := err_bin_short.(model.Model_Error)
	testing.expectf(t, ok_bins && me_bins.kind == .Too_Short && me_bins.operand == "at least 4 bytes", "bin short: %v", err_bin_short)

	doc_long := built(t, `{"raw":"abcdefg"}`)
	defer tape.destroy(&doc_long)
	mock.mark_bytes(&doc_long, 2)
	err_bin_long := model.load_document(&m, &doc_long, &out)
	defer model.error_destroy(err_bin_long)
	me_binl, ok_binl := err_bin_long.(model.Model_Error)
	testing.expectf(t, ok_binl && me_binl.kind == .Too_Long && me_binl.operand == "at most 6 bytes", "bin long: %v", err_bin_long)
}

@(test)
load_deep_nesting_stack_reallocation :: proc(t: ^testing.T) {
	util.deadline(t)
	Node :: struct {
		items: []Node `model:"optional"`,
		m:     map[string]Node `model:"optional"`,
		extra: map[string]i64 `stury:",unknown"`,
		val:   i64 `model:"optional"`,
	}
	reg: model.Registry
	defer model.destroy(&reg)
	m, cerr := model.compile(&reg, Node)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	// Build a 22-level nested document combining structs, lists, maps, and capture fields,
	// forcing `load_loop` stack growth past its initial cap of 16.
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	buf: [dynamic]u8
	defer delete(buf)
	DEPTH :: 22
	for i in 0 ..< DEPTH {
		if i % 2 == 0 {
			append(&buf, `{"x":1,"items":[`)
		} else {
			append(&buf, `{"m":{"k":`)
		}
	}
	append(&buf, `{"val":99,"z":7}`)
	for i := DEPTH - 1; i >= 0; i -= 1 {
		if i % 2 == 0 {
			append(&buf, `]}`)
		} else {
			append(&buf, `}}`)
		}
	}

	out: Node
	err := doc_load(&m, string(buf[:]), &out, allocator = alloc)
	defer model.free_value(&out, type_info_of(Node), alloc)
	testing.expect_value(t, err, nil)

	cur := &out
	for i in 0 ..< DEPTH {
		if i % 2 == 0 {
			testing.expect_value(t, cur.extra["x"], i64(1))
			testing.expect_value(t, len(cur.items), 1)
			cur = &cur.items[0]
		} else {
			testing.expect(t, "k" in cur.m)
			cur = &cur.m["k"]
		}
	}
	testing.expect_value(t, cur.val, i64(99))
	testing.expect_value(t, cur.extra["z"], i64(7))
}
