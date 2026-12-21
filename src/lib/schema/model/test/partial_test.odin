// Format-agnostic partial model decoding tests (`load_partial_document`, `load_partial`, `Partial_Stream` lifecycle).
package model_test

import "base:runtime"
import "core:mem"
import "core:testing"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/schema/model"
import "stury:testkit/mock"
import "stury:testkit/util"

@(private = "file")
make_cut_doc :: proc(t: ^testing.T, text: string, loc := #caller_location) -> tape.Document {
	doc := built(t, text, loc = loc)
	doc.flags += {.Cut}
	return doc
}

@(private = "file")
Partial_Err_Case :: struct {
	text:    string,
	cut:     bool,
	open:    []tape.Step,
	kind:    model.Error_Kind,
	pointer: string,
}

@(private = "file")
check_partial :: proc(
	t: ^testing.T,
	m: ^model.Model($T),
	track: ^mem.Tracking_Allocator,
	alloc: runtime.Allocator,
	text: string,
	cut: bool,
	open: []tape.Step,
	want_status: model.Partial_Status,
	verify: proc(t: ^testing.T, m: ^model.Model(T), out: ^T, res: model.Partial_Result),
	loc := #caller_location,
) {
	{
		doc := make_cut_doc(t, text, loc) if cut else built(t, text, loc = loc)
		defer tape.destroy(&doc)
		out: T
		res := model.load_partial_document(m, &doc, open, &out, allocator = alloc)
		defer model.free_value(&out, type_info_of(T), alloc)
		testing.expect_value(t, res.status, want_status, loc = loc)
		testing.expect_value(t, res.err, nil, loc = loc)
		verify(t, m, &out, res)
	}
	testing.expect_value(t, len(track.allocation_map), 0, loc = loc)
}

@(private = "file")
check_partial_errs :: proc(
	t: ^testing.T,
	m: ^model.Model($T),
	track: ^mem.Tracking_Allocator,
	alloc: runtime.Allocator,
	cases: []Partial_Err_Case,
	loc := #caller_location,
) {
	for ec in cases {
		{
			doc := make_cut_doc(t, ec.text, loc) if ec.cut else built(t, ec.text, loc = loc)
			defer tape.destroy(&doc)
			out: T
			res := model.load_partial_document(m, &doc, ec.open, &out, allocator = alloc)
			defer model.error_destroy(res.err, alloc)
			testing.expect_value(t, res.status, model.Partial_Status.Error, loc = loc)
			me, is_me := res.err.(model.Model_Error)
			testing.expectf(t, is_me && me.kind == ec.kind && (ec.pointer == "" || me.pointer == ec.pointer), "%s: got %v", ec.text, res.err, loc = loc)
			all_zero := true
			for b in mem.ptr_to_bytes(&out) { if b != 0 { all_zero = false; break } }
			testing.expect(t, all_zero, "out not zeroed on error", loc = loc)
		}
		testing.expect_value(t, len(track.allocation_map), 0, loc = loc)
	}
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
		out := Doc_Root{a = 99}
		res := model.load_partial_document(&m, &empty_doc, nil, &out, allocator = alloc)
		testing.expect_value(t, res.status, model.Partial_Status.Partial)
		testing.expect_value(t, res.err, nil)
		testing.expect_value(t, out.a, i64(0))
		testing.expect_value(t, len(track.allocation_map), 0)
	}

	// 2. Open root + open nested `sub` defers `.Required`, defaults, `minItems`, and root validator.
	check_partial(t, &m, &track, alloc, `{"a":10,"sub":{"req":7}}`, true, {tape.Name("sub")}, .Partial, proc(t: ^testing.T, m: ^model.Model(Doc_Root), out: ^Doc_Root, res: model.Partial_Result) {
		testing.expect_value(t, out.a, i64(10))
		testing.expect_value(t, out.sub.req, i64(7))
		testing.expect_value(t, out.sub.def, "")
		testing.expect_value(t, out.def_r, "")
		testing.expect(t, model.was_set(m, Doc_Root, res.complete, "a") && !model.was_set(m, Doc_Root, res.complete, "sub"))
		testing.expect(t, model.was_set(m, Doc_Root, out.set, "a") && !model.was_set(m, Doc_Root, out.set, "sub"))
		testing.expect(t, model.was_set(m, Sub, out.sub.set, "req"))
	})

	// 3. Closed nested `sub` materializes default and marks `sub` complete in parent `Fields_Set`.
	check_partial(t, &m, &track, alloc, `{"sub":{"req":5},"a":1}`, true, nil, .Partial, proc(t: ^testing.T, m: ^model.Model(Doc_Root), out: ^Doc_Root, res: model.Partial_Result) {
		testing.expect_value(t, out.sub.req, i64(5))
		testing.expect_value(t, out.sub.def, "hi")
		testing.expect(t, model.was_set(m, Doc_Root, res.complete, "sub") && model.was_set(m, Doc_Root, res.complete, "a") && model.was_set(m, Doc_Root, out.set, "sub"))
	})

	// 4. Open `Maybe(Sub)` and `^Sub`: exposed once inner opens, parent `Fields_Set` stays unset until closed.
	check_partial(t, &m, &track, alloc, `{"a":1,"opt":{"req":3}}`, true, {tape.Name("opt")}, .Partial, proc(t: ^testing.T, m: ^model.Model(Doc_Root), out: ^Doc_Root, res: model.Partial_Result) {
		v, has_opt := out.opt.?
		testing.expect(t, has_opt && v.req == 3)
		testing.expect(t, !model.was_set(m, Doc_Root, res.complete, "opt") && !model.was_set(m, Doc_Root, out.set, "opt"))
	})
	check_partial(t, &m, &track, alloc, `{"a":1,"ptr":{"req":4}}`, true, {tape.Name("ptr")}, .Partial, proc(t: ^testing.T, m: ^model.Model(Doc_Root), out: ^Doc_Root, res: model.Partial_Result) {
		testing.expect(t, out.ptr != nil && out.ptr.req == 4)
		testing.expect(t, !model.was_set(m, Doc_Root, res.complete, "ptr"))
	})

	// 5. Open slice & fixed array: `minItems`/`Too_Few` deferred while open.
	check_partial(t, &m, &track, alloc, `{"a":1,"items":[11]}`, true, {tape.Name("items")}, .Partial, proc(t: ^testing.T, m: ^model.Model(Doc_Root), out: ^Doc_Root, res: model.Partial_Result) {
		testing.expect(t, len(out.items) == 1 && out.items[0] == 11)
		testing.expect(t, !model.was_set(m, Doc_Root, res.complete, "items"))
	})
	check_partial(t, &m, &track, alloc, `{"a":1,"fixed":[9]}`, true, {tape.Name("fixed")}, .Partial, proc(t: ^testing.T, _: ^model.Model(Doc_Root), out: ^Doc_Root, _: model.Partial_Result) {
		testing.expect_value(t, out.fixed[0], i64(9))
	})

	// 6. Open map: closed entries commit, open entry does NOT commit, `minProperties` deferred.
	check_partial(t, &m, &track, alloc, `{"a":1,"m":{"done":{"req":1},"wip":{"req":2}}}`, true, {tape.Name("m"), tape.Name("wip")}, .Partial, proc(t: ^testing.T, m: ^model.Model(Doc_Root), out: ^Doc_Root, res: model.Partial_Result) {
		testing.expect_value(t, len(out.m), 1)
		done_v, has_done := out.m["done"]
		testing.expect(t, has_done && done_v.req == 1 && done_v.def == "hi")
		_, has_wip := out.m["wip"]
		testing.expect(t, !has_wip && !model.was_set(m, Doc_Root, res.complete, "m"))
	})

	// 7. Complete (non-`.Cut`) document runs all close checks, materializes defaults, and returns `.Complete`.
	check_partial(t, &m, &track, alloc, `{"a":2,"b":5}`, false, nil, .Complete, proc(t: ^testing.T, m: ^model.Model(Doc_Root), out: ^Doc_Root, res: model.Partial_Result) {
		testing.expect_value(t, out.a, i64(2))
		testing.expect_value(t, out.b, i64(5))
		testing.expect_value(t, out.def_r, "rootdef")
		testing.expect(t, model.was_set(m, Doc_Root, res.complete, "a") && model.was_set(m, Doc_Root, res.complete, "b") && !model.was_set(m, Doc_Root, res.complete, "def_r"))
	})

	// 8. Eager errors while open (closed nested required, slice/fixed/map max bounds) and root validator on complete doc.
	check_partial_errs(t, &m, &track, alloc, []Partial_Err_Case{
		{`{"sub":{},"a":1}`, true, nil, .Missing_Field, "/sub/req"},
		{`{"a":1,"items":[1,2,3,4]}`, true, {tape.Name("items")}, .Too_Many, "/items"},
		{`{"a":1,"fixed":[1,2,3]}`, true, {tape.Name("fixed")}, .Too_Many, "/fixed"},
		{`{"a":1,"m":{"k1":{"req":1},"k2":{"req":2},"k3":{"req":3},"k4":{"req":4}}}`, true, {tape.Name("m")}, .Too_Many, "/m"},
		{`{"a":10,"b":5}`, false, nil, .Custom, ""},
	})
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

	// Open tagged union without tag key yet -> deferred; with known tag key -> decodes open arm partially.
	check_partial(t, &m, &track, alloc, `{"shape":{"r":3}}`, true, {tape.Name("shape")}, .Partial, proc(t: ^testing.T, _: ^model.Model(Host), out: ^Host, _: model.Partial_Result) {
		testing.expect_value(t, out.shape, nil)
	})
	check_partial(t, &m, &track, alloc, `{"shape":{"kind":"Rect","w":4}}`, true, {tape.Name("shape")}, .Partial, proc(t: ^testing.T, m: ^model.Model(Host), out: ^Host, res: model.Partial_Result) {
		rect, is_rect := out.shape.(Rect)
		testing.expect(t, is_rect && rect.w == 4 && !model.was_set(m, Host, res.complete, "shape"))
	})
	// Open custom carrier defers `convert_from`; open `bit_set` defers `minItems`; open `typed.Raw` stays empty until closed.
	check_partial(t, &m, &track, alloc, `{"custom":{}}`, true, {tape.Name("custom")}, .Partial, proc(t: ^testing.T, _: ^model.Model(Host), out: ^Host, _: model.Partial_Result) {
		testing.expect_value(t, out.custom.v, i64(0))
	})
	check_partial(t, &m, &track, alloc, `{"flags":["A"]}`, true, {tape.Name("flags")}, .Partial, proc(t: ^testing.T, _: ^model.Model(Host), out: ^Host, _: model.Partial_Result) {
		testing.expect(t, .A in out.flags)
	})
	check_partial(t, &m, &track, alloc, `{"raw":{"x":1}}`, true, {tape.Name("raw")}, .Partial, proc(t: ^testing.T, _: ^model.Model(Host), out: ^Host, _: model.Partial_Result) {
		testing.expect_value(t, string(out.raw), "")
	})
	// Eager errors while open: unknown union tag, wrong carrier type, `bit_set` maxItems.
	check_partial_errs(t, &m, &track, alloc, []Partial_Err_Case{
		{`{"shape":{"kind":"Triangle"}}`, true, {tape.Name("shape")}, .No_Arm, ""},
		{`{"custom":{"inner":"bad"}}`, true, {tape.Name("custom")}, .Wrong_Kind, ""},
		{`{"flags":["A","B","C"]}`, true, {tape.Name("flags")}, .Too_Many, ""},
	})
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

@(private = "file")
feed_partial_mismatch :: proc(t: ^testing.T, m: ^model.Model($T), p1, p2: string, opts := model.Load_Opts{}) -> (model.Partial_Result, model.Partial_Result, T) {
	track: mem.Tracking_Allocator; mem.tracking_allocator_init(&track, context.allocator); defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)
	out: T; st: model.Partial_Stream(T)
	testing.expect_value(t, model.partial_init(&st, m, &out, opts = opts, allocator = alloc), nil)
	wopts := tape.Options{budget = opts.budget, pieces = &st.core.pieces}
	r1 := model.partial_feed_one(&st.core, transmute([]u8)p1, 0, false, &mock.FMT, wopts, model.Partial_Refusing_Hook, mock_piece_walk, mock_piece_build)
	testing.expect_value(t, r1.status, model.Partial_Status.Partial)
	other_fmt := mock.FMT
	r2 := model.partial_feed_one(&st.core, transmute([]u8)p2, r1.at, true, &other_fmt, wopts, model.Partial_Refusing_Hook, mock_piece_walk, mock_piece_build)
	model.error_destroy(r2.err, alloc)
	testing.expect_value(t, r2.status, model.Partial_Status.Error)
	model.destroy(&st)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
	return r1, r2, out
}

@(test)
partial_stream_preserves_at_and_keep_on_error :: proc(t: ^testing.T) {
	util.deadline(t)
	Item :: struct { a: i64, b: i64 }
	m, cerr := model.compile(nil, Item); defer model.destroy(&m); testing.expect_value(t, cerr, nil)

	// 1. Streaming path: piece 1 pauses with non-zero `at`/`keep`, piece 2 fails.
	r1, r2, out := feed_partial_mismatch(t, &m, `{"a":1,"b":`, `"bad"}`)
	testing.expect(t, r1.at > 0 && r1.keep > 0 && r2.at == r1.at && r2.keep == r1.keep)
	testing.expect_value(t, out, Item{})

	// 2. Fallback path (`dups = .Last`): piece 1 pauses, piece 2 fails on type mismatch.
	{
		Opt_Item :: struct {
			a: i64,
			b: i64 `model:"optional"`,
		}
		om, ocerr := model.compile(nil, Opt_Item)
		defer model.destroy(&om)
		testing.expect_value(t, ocerr, nil)

		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		alloc := mem.tracking_allocator(&track)

		out2: Opt_Item
		st: model.Partial_Stream(Opt_Item)
		testing.expect_value(t, model.partial_init(&st, &om, &out2, opts = {dups = .Last}, allocator = alloc), nil)

		p1 := transmute([]u8)string(`{"a":1`)
		wopts := tape.Options{dups = .Last, pieces = &st.core.pieces}
		f1 := model.partial_feed_one(&st.core, p1, 0, false, &mock.FMT, wopts, model.Partial_Refusing_Hook, mock_piece_walk, mock_piece_build)
		testing.expect_value(t, f1.status, model.Partial_Status.Partial)
		testing.expect_value(t, f1.at, u64(len(p1)))

		p2 := transmute([]u8)string(`,"b":"bad"}`)
		f2 := model.partial_feed_one(&st.core, p2, f1.at, true, &mock.FMT, wopts, model.Partial_Refusing_Hook, mock_piece_walk, mock_piece_build)
		model.error_destroy(f2.err, alloc)
		testing.expect_value(t, f2.status, model.Partial_Status.Error)
		testing.expect(t, f2.at > 0 && f2.keep > 0)
		testing.expect_value(t, out2, Opt_Item{})
		model.destroy(&st)
		testing.expect_value(t, len(track.allocation_map), 0)
	}

	// C5: `Partial_Refusing_Hook` + `.First` succeeds via fallback; `Partial_Stream_Hook` + `.Refuse` returns `.Bad_Option`.
	f_out: Item; fst: model.Partial_Stream(Item); testing.expect_value(t, model.partial_init(&fst, &m, &f_out, opts = {dups = .First}), nil); defer model.destroy(&fst)
	fr := model.partial_feed_one(&fst.core, transmute([]u8)string(`{"a":1,"a":2,"b":3}`), 0, true, &mock.FMT, tape.Options{dups = .First, pieces = &fst.core.pieces}, model.Partial_Refusing_Hook, mock_piece_walk, mock_piece_build)
	testing.expect(t, fr.status == .Complete && f_out.a == 1 && f_out.b == 3)
	s_walk :: proc(src: []u8, opts: tape.Options, h: ^model.Partial_Stream_Hook, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) { return 0, nil, false }
	s_out: Item; sst: model.Partial_Stream(Item); testing.expect_value(t, model.partial_init(&sst, &m, &s_out, opts = {dups = .Refuse}), nil); defer model.destroy(&sst)
	sr := model.partial_feed_one(&sst.core, transmute([]u8)string(`{}`), 0, true, &mock.FMT, tape.Options{pieces = &sst.core.pieces}, model.Partial_Stream_Hook, s_walk, mock_piece_build)
	s_me, s_ok := sr.err.(model.Model_Error); testing.expect(t, sr.status == .Error && s_ok && s_me.kind == .Bad_Option)

	// C6: budgeted fallback enforces `opts.budget.memory` across feeds.
	b_out: map[string]string; bm, bme := model.compile(nil, map[string]string); defer model.destroy(&bm); testing.expect_value(t, bme, nil)
	bst: model.Partial_Stream(map[string]string); testing.expect_value(t, model.partial_init(&bst, &bm, &b_out, opts = {dups = .Last, budget = {memory = 64}}), nil); defer model.destroy(&bst)
	br := model.partial_feed_one(&bst.core, transmute([]u8)string(`{"k":"` + "abcdefghijklmnopqrstuvwxyz0123456789abcdefghijklmnopqrstuvwxyz0123456789" + `"}`), 0, true, &mock.FMT, tape.Options{dups = .Last, budget = {memory = 64}, pieces = &bst.core.pieces}, model.Partial_Refusing_Hook, mock_piece_walk, mock_piece_build)
	bte, _ := br.err.(tape.Error); bexc, bis_exc := bte.(tape.Exceeded)
	testing.expect(t, br.status == .Error && bis_exc && bexc.kind == .Memory)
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
	_, _, out := feed_partial_mismatch(t, &m, `{"tags":["x","y"],"meta":{"k":"v"},"num":`, `42}`, {budget = {memory = 64 << 10}})
	testing.expect(t, len(out.tags) == 0 && len(out.meta) == 0)

	// 2. OOM during `partial_sync_stream_state` under memory budget must roll back with 0 leaks / bad frees.
	for budget_allocs in 0 ..< 25 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		fa := util.Failing{backing = mem.tracking_allocator(&track), fail_at = budget_allocs, sticky = true}
		alloc := util.failing_allocator(&fa)

		out2: Payload
		st: model.Partial_Stream(Payload)
		if ierr := model.partial_init(&st, &m, &out2, opts = {budget = {memory = 64 << 10}}, allocator = alloc); ierr != nil {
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
			model.free_value(&out2, type_info_of(Payload), alloc)
		}
		model.destroy(&st)
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
		if !fa.failed {
			break
		}
	}
}
