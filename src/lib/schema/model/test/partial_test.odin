// Format-agnostic partial model decoding tests (`load_partial_document`, `load_partial`, `Partial_Stream` lifecycle).
package model_test

import "base:runtime"
import "core:mem"
import "core:testing"
import "stury:lib/core/hook"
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

// Minimal resumable piece walker over mock format text for testing `partial_feed_one`.
// Treats `.Truncated` from `mock.walk` on non-final chunks as a partial cut at the last complete token.
@(private = "file")
mock_piece_walk :: proc(
	src: []u8, opts: tape.Options, h: ^model.Partial_Refusing_Hook, regs: ^hook.Regs,
	_: runtime.Allocator, _: ^runtime.Context,
) -> (u64, tape.Error, bool) {
	on :: #force_inline proc "contextless" (h: ^model.Partial_Refusing_Hook, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
		return model.loader_hook(h, s, t, mock.number)
	}
	at, err, stopped := mock.walk(src, opts, h, regs, on)
	if opts.pieces != nil {
		opts.pieces.at = opts.pieces.from + at
		opts.pieces.keep = opts.pieces.at
		if !stopped && !opts.pieces.last {
			if flt, ok := err.(tape.Fault); ok && flt.kind == .Truncated {
				opts.pieces.more = true
				return at, nil, true
			}
		}
		if err == nil && !stopped {
			opts.pieces.more = false
		}
	}
	return at, err, stopped
}

@(private = "file")
mock_piece_build :: proc(src: []u8, opts: tape.Options, a: runtime.Allocator) -> (tape.Document, tape.Error) {
	doc, err := mock.build_text(string(src), nil, opts, a)
	if err == nil {
		if opts.pieces != nil {
			opts.pieces.at = opts.pieces.from + u64(len(src))
			opts.pieces.keep = opts.pieces.at
			opts.pieces.more = false
		}
		return doc, nil
	}
	// For truncated fallback test input `{"a":1` return a `.Cut` document of `{"a":1}`.
	if flt, ok := err.(tape.Fault); ok && flt.kind == .Truncated && string(src) == `{"a":1` {
		cut_doc, cerr := mock.build_text(`{"a":1}`, nil, opts, a)
		if cerr == nil {
			cut_doc.flags += {.Cut}
			if opts.pieces != nil {
				opts.pieces.at = opts.pieces.from + u64(len(src))
				opts.pieces.keep = opts.pieces.at
				opts.pieces.more = true
			}
			return cut_doc, nil
		}
	}
	return {}, err
}

@(test)
partial_stream_preserves_at_and_keep_on_error :: proc(t: ^testing.T) {
	util.deadline(t)
	Item :: struct {
		a: i64,
		b: i64,
	}
	reg: model.Registry
	defer model.destroy(&reg)
	m, cerr := model.compile(&reg, Item)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	// 1. Streaming path: piece 1 pauses with non-zero `at`/`keep`, piece 2 fails.
	//    Error result must preserve the non-zero `at`/`keep` instead of returning (0, 0).
	{
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		alloc := mem.tracking_allocator(&track)

		out: Item
		st: model.Partial_Stream(Item)
		testing.expect_value(t, model.partial_init(&st, &m, &out, allocator = alloc), nil)

		p1 := transmute([]u8)string(`{"a":1,"b":`)
		wopts := tape.Options{pieces = &st.core.pieces}
		r1 := model.partial_feed_one(&st.core, p1, 0, false, &mock.FMT, wopts, model.Partial_Refusing_Hook, mock_piece_walk, mock_piece_build)
		testing.expect_value(t, r1.status, model.Partial_Status.Partial)
		testing.expect(t, r1.at > 0 && r1.keep > 0)

		other_fmt := mock.FMT
		r2 := model.partial_feed_one(&st.core, transmute([]u8)string(`"bad"}`), r1.at, true, &other_fmt, wopts, model.Partial_Refusing_Hook, mock_piece_walk, mock_piece_build)
		model.error_destroy(r2.err, alloc)
		testing.expect_value(t, r2.status, model.Partial_Status.Error)
		testing.expect_value(t, r2.at, r1.at)
		testing.expect_value(t, r2.keep, r1.keep)
		testing.expect_value(t, out, Item{})

		model.destroy(&st)
		testing.expect_value(t, len(track.allocation_map), 0)
	}

	// 2. Fallback path (`dups = .Last`): piece 1 pauses, piece 2 fails on type mismatch.
	{
		Opt_Item :: struct {
			a: i64,
			b: i64 `model:"optional"`,
		}
		om, ocerr := model.compile(&reg, Opt_Item)
		defer model.destroy(&om)
		testing.expect_value(t, ocerr, nil)

		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		alloc := mem.tracking_allocator(&track)

		out: Opt_Item
		st: model.Partial_Stream(Opt_Item)
		testing.expect_value(t, model.partial_init(&st, &om, &out, opts = {dups = .Last}, allocator = alloc), nil)

		p1 := transmute([]u8)string(`{"a":1`)
		wopts := tape.Options{dups = .Last, pieces = &st.core.pieces}
		r1 := model.partial_feed_one(&st.core, p1, 0, false, &mock.FMT, wopts, model.Partial_Refusing_Hook, mock_piece_walk, mock_piece_build)
		testing.expect_value(t, r1.status, model.Partial_Status.Partial)
		testing.expect_value(t, r1.at, u64(len(p1)))

		p2 := transmute([]u8)string(`,"b":"bad"}`)
		r2 := model.partial_feed_one(&st.core, p2, r1.at, true, &mock.FMT, wopts, model.Partial_Refusing_Hook, mock_piece_walk, mock_piece_build)
		model.error_destroy(r2.err, alloc)
		testing.expect_value(t, r2.status, model.Partial_Status.Error)
		testing.expect(t, r2.at > 0 && r2.keep > 0)
		testing.expect_value(t, out, Opt_Item{})

		model.destroy(&st)
		testing.expect_value(t, len(track.allocation_map), 0)
	}
}

@(test)
partial_stream_rebind_rollback_under_memory_budget :: proc(t: ^testing.T) {
	util.deadline(t)
	Payload :: struct {
		tags: [dynamic]string,
		meta: map[string]string,
		num:  i64,
	}
	reg: model.Registry
	defer model.destroy(&reg)
	m, cerr := model.compile(&reg, Payload)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	// 1. After piece 1 syncs (rebinding dynamic allocations in `out` to `caller_alloc`),
	//    piece 2 fails via format mismatch; rollback must rebind back to `out_alloc` and free cleanly.
	{
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		alloc := mem.tracking_allocator(&track)

		out: Payload
		st: model.Partial_Stream(Payload)
		testing.expect_value(t, model.partial_init(&st, &m, &out, opts = {budget = {memory = 64 << 10}}, allocator = alloc), nil)

		p1 := transmute([]u8)string(`{"tags":["x","y"],"meta":{"k":"v"},"num":`)
		wopts := tape.Options{budget = {memory = 64 << 10}, pieces = &st.core.pieces}
		r1 := model.partial_feed_one(&st.core, p1, 0, false, &mock.FMT, wopts, model.Partial_Refusing_Hook, mock_piece_walk, mock_piece_build)
		testing.expect_value(t, r1.status, model.Partial_Status.Partial)
		testing.expect_value(t, len(out.tags), 2)
		testing.expect_value(t, out.meta["k"], "v")

		other_fmt := mock.FMT
		r2 := model.partial_feed_one(&st.core, transmute([]u8)string(`42}`), r1.at, true, &other_fmt, wopts, model.Partial_Refusing_Hook, mock_piece_walk, mock_piece_build)
		model.error_destroy(r2.err, alloc)
		testing.expect_value(t, r2.status, model.Partial_Status.Error)
		testing.expect_value(t, len(out.tags), 0)
		testing.expect_value(t, len(out.meta), 0)

		model.destroy(&st)
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
	}

	// 2. OOM during `partial_sync_stream_state` under memory budget must roll back with 0 leaks / bad frees.
	for budget_allocs in 0 ..< 25 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		fa := util.Failing{backing = mem.tracking_allocator(&track), fail_at = budget_allocs, sticky = true}
		alloc := util.failing_allocator(&fa)

		out: Payload
		st: model.Partial_Stream(Payload)
		if ierr := model.partial_init(&st, &m, &out, opts = {budget = {memory = 64 << 10}}, allocator = alloc); ierr != nil {
			model.error_destroy(ierr, alloc)
			testing.expect_value(t, len(track.allocation_map), 0)
			testing.expect_value(t, len(track.bad_free_array), 0)
			continue
		}
		p1 := transmute([]u8)string(`{"tags":["x","y"],"meta":{"k":"v"},"num":`)
		wopts := tape.Options{budget = {memory = 64 << 10}, pieces = &st.core.pieces}
		r1 := model.partial_feed_one(&st.core, p1, 0, false, &mock.FMT, wopts, model.Partial_Refusing_Hook, mock_piece_walk, mock_piece_build)
		if r1.status == .Error {
			model.error_destroy(r1.err, alloc)
		} else if r1.status == .Partial {
			model.free_value(&out, type_info_of(Payload), alloc)
		}
		model.destroy(&st)
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
		if !fa.failed {
			break
		}
	}
}
