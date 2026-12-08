// Format-agnostic partial model decoding tests (`load_partial_document`, `load_partial`, `Partial_Stream` lifecycle).
package model_test

import "base:runtime"
import "core:mem"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/schema/model"
import "stury:lib/schema/rules"
import "stury:testkit/mock"
import "stury:testkit/util"

@(private = "file")
make_cut_doc :: proc(t: ^testing.T, text: string, loc := #caller_location) -> tape.Document {
	doc := built(t, text, loc = loc)
	doc.flags += {.Cut}
	return doc
}

@(test)
partial_document_open_vs_closed_validation :: proc(t: ^testing.T) {
	util.deadline(t)

	Sub :: struct {
		req: i64,
		def: string,
		set: model.Fields_Set,
	}
	Doc_Root :: struct {
		a:      i64,
		b:      i64,
		sub:    Sub `model:"optional"`,
		opt:    Maybe(Sub) `model:"optional"`,
		ptr:    ^Sub `model:"optional"`,
		items:  []i64 `model:"len=2..=3,optional"`,
		fixed:  [2]i64 `model:"optional"`,
		m:      map[string]Sub `model:"len=2..=3,optional"`,
		def_r:  string,
		set:    model.Fields_Set,
	}

	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Sub, "def", "hi"), nil)
	testing.expect_value(t, model.register(&reg, Doc_Root, "def_r", "rootdef"), nil)
	testing.expect_value(t, model.register(&reg, Doc_Root, proc(v: Doc_Root, r: ^model.Report) {
		if v.a > v.b { model.fail(r, "a must be <= b") }
	}), nil)
	m, cerr := model.compile(&reg, Doc_Root)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	// 1. Empty `.Cut` document returns `.Partial` with zeroed `out`.
	{
		empty_doc := tape.Document{flags = {.Cut}, format = &mock.FMT, root_close = 0}
		out: Doc_Root
		out.a = 99
		res := model.load_partial_document(&m, &empty_doc, nil, &out, allocator = alloc)
		testing.expect_value(t, res.status, model.Partial_Status.Partial)
		testing.expect_value(t, res.err, nil)
		testing.expect_value(t, out.a, i64(0))
		testing.expect_value(t, len(track.allocation_map), 0)
	}

	// 2. Open root + open nested `sub` defers `.Required`, defaults, `minItems`, and root validator.
	//    `a` is complete; `sub` is NOT marked complete in `res.complete` or `out.set` while open.
	{
		doc := make_cut_doc(t, `{"a":10,"sub":{"req":7}}`)
		defer tape.destroy(&doc)
		open := []tape.Step{tape.Name("sub")}
		out: Doc_Root
		res := model.load_partial_document(&m, &doc, open, &out, allocator = alloc)
		defer model.free_value(&out, type_info_of(Doc_Root), alloc)
		testing.expect_value(t, res.status, model.Partial_Status.Partial)
		testing.expect_value(t, res.err, nil)
		testing.expect_value(t, out.a, i64(10))
		testing.expect_value(t, out.sub.req, i64(7))
		testing.expect_value(t, out.sub.def, "")
		testing.expect_value(t, out.def_r, "")
		testing.expect(t, model.was_set(&m, Doc_Root, res.complete, "a"))
		testing.expect(t, !model.was_set(&m, Doc_Root, res.complete, "sub"))
		testing.expect(t, model.was_set(&m, Doc_Root, out.set, "a"))
		testing.expect(t, !model.was_set(&m, Doc_Root, out.set, "sub"))
		testing.expect(t, model.was_set(&m, Sub, out.sub.set, "req"))
	}
	testing.expect_value(t, len(track.allocation_map), 0)

	// 3. Closed nested `sub` missing required `req` fails EAGERLY even though root is open.
	{
		doc := make_cut_doc(t, `{"sub":{},"a":1}`)
		defer tape.destroy(&doc)
		out: Doc_Root
		res := model.load_partial_document(&m, &doc, nil, &out, allocator = alloc)
		defer model.error_destroy(res.err, alloc)
		testing.expect_value(t, res.status, model.Partial_Status.Error)
		me, is_me := res.err.(model.Model_Error)
		testing.expectf(t, is_me && me.kind == .Missing_Field && me.pointer == "/sub/req", "got %v", res.err)
		testing.expect_value(t, out.a, i64(0))
	}
	testing.expect_value(t, len(track.allocation_map), 0)

	// 4. Closed nested `sub` materializes default and marks `sub` complete in parent `Fields_Set`.
	{
		doc := make_cut_doc(t, `{"sub":{"req":5},"a":1}`)
		defer tape.destroy(&doc)
		out: Doc_Root
		res := model.load_partial_document(&m, &doc, nil, &out, allocator = alloc)
		defer model.free_value(&out, type_info_of(Doc_Root), alloc)
		testing.expect_value(t, res.status, model.Partial_Status.Partial)
		testing.expect_value(t, out.sub.req, i64(5))
		testing.expect_value(t, out.sub.def, "hi")
		testing.expect(t, model.was_set(&m, Doc_Root, res.complete, "sub"))
		testing.expect(t, model.was_set(&m, Doc_Root, res.complete, "a"))
		testing.expect(t, model.was_set(&m, Doc_Root, out.set, "sub"))
	}
	testing.expect_value(t, len(track.allocation_map), 0)

	// 5. Open `Maybe(Sub)` and `^Sub`: exposed once inner opens, parent `Fields_Set` stays unset until closed.
	{
		doc := make_cut_doc(t, `{"a":1,"opt":{"req":3}}`)
		defer tape.destroy(&doc)
		open := []tape.Step{tape.Name("opt")}
		out: Doc_Root
		res := model.load_partial_document(&m, &doc, open, &out, allocator = alloc)
		defer model.free_value(&out, type_info_of(Doc_Root), alloc)
		testing.expect_value(t, res.status, model.Partial_Status.Partial)
		v, has_opt := out.opt.?
		testing.expect(t, has_opt && v.req == 3)
		testing.expect(t, !model.was_set(&m, Doc_Root, res.complete, "opt"))
		testing.expect(t, !model.was_set(&m, Doc_Root, out.set, "opt"))
	}
	{
		doc := make_cut_doc(t, `{"a":1,"ptr":{"req":4}}`)
		defer tape.destroy(&doc)
		open := []tape.Step{tape.Name("ptr")}
		out: Doc_Root
		res := model.load_partial_document(&m, &doc, open, &out, allocator = alloc)
		defer model.free_value(&out, type_info_of(Doc_Root), alloc)
		testing.expect_value(t, res.status, model.Partial_Status.Partial)
		testing.expect(t, out.ptr != nil && out.ptr.req == 4)
		testing.expect(t, !model.was_set(&m, Doc_Root, res.complete, "ptr"))
	}
	testing.expect_value(t, len(track.allocation_map), 0)

	// 6. Open slice: `minItems` deferred (1 < 2 ok while open), `maxItems` eager (4 > 3 fails immediately).
	{
		doc := make_cut_doc(t, `{"a":1,"items":[11]}`)
		defer tape.destroy(&doc)
		open := []tape.Step{tape.Name("items")}
		out: Doc_Root
		res := model.load_partial_document(&m, &doc, open, &out, allocator = alloc)
		defer model.free_value(&out, type_info_of(Doc_Root), alloc)
		testing.expect_value(t, res.status, model.Partial_Status.Partial)
		testing.expect(t, len(out.items) == 1 && out.items[0] == 11)
		testing.expect(t, !model.was_set(&m, Doc_Root, res.complete, "items"))
	}
	{
		doc := make_cut_doc(t, `{"a":1,"items":[1,2,3,4]}`)
		defer tape.destroy(&doc)
		open := []tape.Step{tape.Name("items")}
		out: Doc_Root
		res := model.load_partial_document(&m, &doc, open, &out, allocator = alloc)
		defer model.error_destroy(res.err, alloc)
		testing.expect_value(t, res.status, model.Partial_Status.Error)
		me, is_me := res.err.(model.Model_Error)
		testing.expectf(t, is_me && me.kind == .Too_Many && me.pointer == "/items", "got %v", res.err)
	}
	// Fixed array: `Too_Few` deferred while open, `Too_Many` eager while open.
	{
		doc := make_cut_doc(t, `{"a":1,"fixed":[9]}`)
		defer tape.destroy(&doc)
		open := []tape.Step{tape.Name("fixed")}
		out: Doc_Root
		res := model.load_partial_document(&m, &doc, open, &out, allocator = alloc)
		defer model.free_value(&out, type_info_of(Doc_Root), alloc)
		testing.expect_value(t, res.status, model.Partial_Status.Partial)
		testing.expect_value(t, out.fixed[0], i64(9))
	}
	{
		doc := make_cut_doc(t, `{"a":1,"fixed":[1,2,3]}`)
		defer tape.destroy(&doc)
		open := []tape.Step{tape.Name("fixed")}
		out: Doc_Root
		res := model.load_partial_document(&m, &doc, open, &out, allocator = alloc)
		defer model.error_destroy(res.err, alloc)
		testing.expect_value(t, res.status, model.Partial_Status.Error)
		me, is_me := res.err.(model.Model_Error)
		testing.expectf(t, is_me && me.kind == .Too_Many && me.pointer == "/fixed", "got %v", res.err)
	}
	testing.expect_value(t, len(track.allocation_map), 0)

	// 7. Open map: closed entries commit, open entry does NOT commit, `minProperties` deferred, `maxProperties` eager.
	{
		doc := make_cut_doc(t, `{"a":1,"m":{"done":{"req":1},"wip":{"req":2}}}`)
		defer tape.destroy(&doc)
		open := []tape.Step{tape.Name("m"), tape.Name("wip")}
		out: Doc_Root
		res := model.load_partial_document(&m, &doc, open, &out, allocator = alloc)
		defer model.free_value(&out, type_info_of(Doc_Root), alloc)
		testing.expect_value(t, res.status, model.Partial_Status.Partial)
		testing.expect_value(t, len(out.m), 1)
		done_v, has_done := out.m["done"]
		testing.expect(t, has_done && done_v.req == 1 && done_v.def == "hi")
		_, has_wip := out.m["wip"]
		testing.expect(t, !has_wip)
		testing.expect(t, !model.was_set(&m, Doc_Root, res.complete, "m"))
	}
	{
		doc := make_cut_doc(t, `{"a":1,"m":{"k1":{"req":1},"k2":{"req":2},"k3":{"req":3},"k4":{"req":4}}}`)
		defer tape.destroy(&doc)
		open := []tape.Step{tape.Name("m")}
		out: Doc_Root
		res := model.load_partial_document(&m, &doc, open, &out, allocator = alloc)
		defer model.error_destroy(res.err, alloc)
		testing.expect_value(t, res.status, model.Partial_Status.Error)
		me, is_me := res.err.(model.Model_Error)
		testing.expectf(t, is_me && me.kind == .Too_Many && me.pointer == "/m", "got %v", res.err)
	}
	testing.expect_value(t, len(track.allocation_map), 0)

	// 8. Complete (non-`.Cut`) document runs all close checks, materializes defaults, and returns `.Complete`.
	{
		doc := built(t, `{"a":2,"b":5}`)
		defer tape.destroy(&doc)
		out: Doc_Root
		res := model.load_partial_document(&m, &doc, nil, &out, allocator = alloc)
		defer model.free_value(&out, type_info_of(Doc_Root), alloc)
		testing.expect_value(t, res.status, model.Partial_Status.Complete)
		testing.expect_value(t, out.a, i64(2))
		testing.expect_value(t, out.b, i64(5))
		testing.expect_value(t, out.def_r, "rootdef")
		testing.expect(t, model.was_set(&m, Doc_Root, res.complete, "a"))
		testing.expect(t, model.was_set(&m, Doc_Root, res.complete, "b"))
		testing.expect(t, !model.was_set(&m, Doc_Root, res.complete, "def_r"))
	}
	// Root validator runs on complete document and fails cleanly.
	{
		doc := built(t, `{"a":10,"b":5}`)
		defer tape.destroy(&doc)
		out: Doc_Root
		res := model.load_partial_document(&m, &doc, nil, &out, allocator = alloc)
		defer model.error_destroy(res.err, alloc)
		testing.expect_value(t, res.status, model.Partial_Status.Error)
		me, is_me := res.err.(model.Model_Error)
		testing.expectf(t, is_me && me.kind == .Custom, "got %v", res.err)
	}
	testing.expect_value(t, len(track.allocation_map), 0)
}

@(test)
partial_document_unions_custom_bit_set_and_wide_struct :: proc(t: ^testing.T) {
	util.deadline(t)

	Circle :: struct { r: f64 }
	Rect :: struct { w, h: f64 }
	Shape :: union { Circle, Rect }

	Flag :: enum u8 { A, B, C }
	Flags :: bit_set[Flag; u8]

	Wrapped :: struct { v: i64 }
	Carrier :: struct { inner: i64 }

	Host :: struct {
		shape:  Shape `model:"optional"`,
		flags:  Flags `model:"len=2..=2,optional"`,
		custom: Wrapped `model:"optional"`,
		raw:    typed.Raw `model:"optional"`,
	}

	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, model.Union_Rule{type = Shape, mode = .Tag, tag = "kind"}), nil)
	testing.expect_value(t, model.register(&reg, model.Custom(Wrapped, Carrier){
		from = proc(c: ^Carrier, out: ^Wrapped, _: runtime.Allocator) -> model.Error_Kind {
			if c.inner <= 0 { return .Custom }
			out.v = c.inner * 2
			return .None
		},
		to = proc(v: ^Wrapped, _: runtime.Allocator) -> (Carrier, model.Error_Kind) {
			return {inner = v.v / 2}, .None
		},
	}), nil)

	m, cerr := model.compile(&reg, Host)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	// Open tagged union without tag key yet -> deferred (not `.No_Arm`).
	{
		doc := make_cut_doc(t, `{"shape":{"r":3}}`)
		defer tape.destroy(&doc)
		open := []tape.Step{tape.Name("shape")}
		out: Host
		res := model.load_partial_document(&m, &doc, open, &out, allocator = alloc)
		defer model.free_value(&out, type_info_of(Host), alloc)
		testing.expect_value(t, res.status, model.Partial_Status.Partial)
		testing.expect_value(t, out.shape, nil)
	}
	// Open tagged union WITH unknown tag key -> eager `.No_Arm`.
	{
		doc := make_cut_doc(t, `{"shape":{"kind":"Triangle"}}`)
		defer tape.destroy(&doc)
		open := []tape.Step{tape.Name("shape")}
		out: Host
		res := model.load_partial_document(&m, &doc, open, &out, allocator = alloc)
		defer model.error_destroy(res.err, alloc)
		testing.expect_value(t, res.status, model.Partial_Status.Error)
		me, is_me := res.err.(model.Model_Error)
		testing.expectf(t, is_me && me.kind == .No_Arm, "got %v", res.err)
	}
	// Open tagged union WITH known tag key -> decodes open arm partially.
	{
		doc := make_cut_doc(t, `{"shape":{"kind":"Rect","w":4}}`)
		defer tape.destroy(&doc)
		open := []tape.Step{tape.Name("shape")}
		out: Host
		res := model.load_partial_document(&m, &doc, open, &out, allocator = alloc)
		defer model.free_value(&out, type_info_of(Host), alloc)
		testing.expect_value(t, res.status, model.Partial_Status.Partial)
		rect, is_rect := out.shape.(Rect)
		testing.expect(t, is_rect && rect.w == 4)
		testing.expect(t, !model.was_set(&m, Host, res.complete, "shape"))
	}
	// Open custom carrier defers `convert_from`, still validates carrier types eagerly.
	{
		doc := make_cut_doc(t, `{"custom":{}}`)
		defer tape.destroy(&doc)
		open := []tape.Step{tape.Name("custom")}
		out: Host
		res := model.load_partial_document(&m, &doc, open, &out, allocator = alloc)
		defer model.free_value(&out, type_info_of(Host), alloc)
		testing.expect_value(t, res.status, model.Partial_Status.Partial)
		testing.expect_value(t, out.custom.v, i64(0))
	}
	{
		doc := make_cut_doc(t, `{"custom":{"inner":"bad"}}`)
		defer tape.destroy(&doc)
		open := []tape.Step{tape.Name("custom")}
		out: Host
		res := model.load_partial_document(&m, &doc, open, &out, allocator = alloc)
		defer model.error_destroy(res.err, alloc)
		testing.expect_value(t, res.status, model.Partial_Status.Error)
		me, is_me := res.err.(model.Model_Error)
		testing.expectf(t, is_me && me.kind == .Wrong_Kind, "got %v", res.err)
	}
	// Open `bit_set`: `minItems` deferred, `maxItems` eager.
	{
		doc := make_cut_doc(t, `{"flags":["A"]}`)
		defer tape.destroy(&doc)
		open := []tape.Step{tape.Name("flags")}
		out: Host
		res := model.load_partial_document(&m, &doc, open, &out, allocator = alloc)
		defer model.free_value(&out, type_info_of(Host), alloc)
		testing.expect_value(t, res.status, model.Partial_Status.Partial)
		testing.expect(t, .A in out.flags)
	}
	{
		doc := make_cut_doc(t, `{"flags":["A","B","C"]}`)
		defer tape.destroy(&doc)
		open := []tape.Step{tape.Name("flags")}
		out: Host
		res := model.load_partial_document(&m, &doc, open, &out, allocator = alloc)
		defer model.error_destroy(res.err, alloc)
		testing.expect_value(t, res.status, model.Partial_Status.Error)
		me, is_me := res.err.(model.Model_Error)
		testing.expectf(t, is_me && me.kind == .Too_Many, "got %v", res.err)
	}
	// Open `typed.Raw` stays empty until closed.
	{
		doc := make_cut_doc(t, `{"raw":{"x":1}}`)
		defer tape.destroy(&doc)
		open := []tape.Step{tape.Name("raw")}
		out: Host
		res := model.load_partial_document(&m, &doc, open, &out, allocator = alloc)
		defer model.free_value(&out, type_info_of(Host), alloc)
		testing.expect_value(t, res.status, model.Partial_Status.Partial)
		testing.expect_value(t, string(out.raw), "")
	}
	testing.expect_value(t, len(track.allocation_map), 0)
}

@(test)
partial_init_and_option_errors :: proc(t: ^testing.T) {
	util.deadline(t)

	Simple :: struct { a: i64 }
	m, cerr := model.compile(nil, Simple)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	// Zero-initialized `Partial_Stream` destroy is safe.
	zero_st: model.Partial_Stream(Simple)
	model.destroy(&zero_st)

	// Nil target / bad dups option.
	st: model.Partial_Stream(Simple)
	out: Simple
	testing.expect(t, model.partial_init(&st, nil, &out) != nil)
	testing.expect(t, model.partial_init(&st, &m, nil) != nil)
	testing.expect(t, model.partial_init(&st, &m, &out, opts = {dups = .All}) != nil)

	// Init + immediate destroy (never fed) leaks nothing.
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	testing.expect_value(t, model.partial_init(&st, &m, &out, allocator = alloc), nil)
	model.destroy(&st)
	testing.expect_value(t, len(track.allocation_map), 0)

	// `load_partial_document` bad arguments and `.partial != nil` refusal.
	r_nil := model.load_partial_document(&m, nil, nil, &out)
	testing.expect_value(t, r_nil.status, model.Partial_Status.Error)

	pdoc := tape.Document{partial = new(tape.Partial)}
	defer free(pdoc.partial)
	r_part := model.load_partial_document(&m, &pdoc, nil, &out)
	testing.expect_value(t, r_part.status, model.Partial_Status.Error)
	me, is_me := r_part.err.(model.Model_Error)
	testing.expectf(t, is_me && me.kind == .Unsupported, "got %v", r_part.err)

	// `load_partial` with nil format/reads.
	r_fmt := model.load_partial(&m, transmute([]u8)string(`{"a":1}`), nil, nil, &out)
	testing.expect_value(t, r_fmt.status, model.Partial_Status.Error)
	_ = rules.Value(nil)
}
