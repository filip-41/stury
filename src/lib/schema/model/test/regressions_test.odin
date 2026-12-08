// Regression tests for verified bugs fixed in `lib/schema/model`.
package model_test

import "base:runtime"
import "core:math"
import "core:mem"
import "core:testing"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/schema/model"
import "stury:testkit/mock"
import "stury:testkit/util"

// Countdown allocator that delegates to `backing` until `left` allocations have been served,
// then returns `Out_Of_Memory` for allocation/resize calls (free always succeeds).
@(private = "file")
Fail_After_Alloc :: struct {
	backing: runtime.Allocator,
	left:    int,
	failed:  bool,
}

@(private = "file")
fail_after_allocator :: proc(fa: ^Fail_After_Alloc) -> runtime.Allocator {
	return {
		procedure = proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_mem: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) {
			fa := (^Fail_After_Alloc)(data)
			#partial switch mode {
			case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
				if fa.left == 0 {
					fa.failed = true
					return nil, .Out_Of_Memory
				}
				fa.left -= 1
			}
			return fa.backing.procedure(fa.backing.data, mode, size, alignment, old_mem, old_size, loc)
		},
		data = fa,
	}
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
regression_partial_stream_preserves_at_and_keep_on_error :: proc(t: ^testing.T) {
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
regression_partial_stream_rebind_rollback_under_memory_budget :: proc(t: ^testing.T) {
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
		fa := Fail_After_Alloc{backing = mem.tracking_allocator(&track), left = budget_allocs}
		alloc := fail_after_allocator(&fa)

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

@(test)
regression_load_deep_nesting_stack_reallocation :: proc(t: ^testing.T) {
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

@(test)
regression_map_enum_keys_respect_enum_info :: proc(t: ^testing.T) {
	util.deadline(t)
	Status :: enum u8 {
		Not_Started = 0,
		In_Progress = 1,
		Done        = 2,
	}
	Holder :: struct {
		counts: map[Status]i64,
	}

	// 1. Renamed enum members + Naming.enum_members.
	{
		reg: model.Registry
		defer model.destroy(&reg)
		reg.naming.enum_members = .Snake
		testing.expect_value(t, model.register_enum(&reg, {
			type    = Status,
			renames = {{"Done", "finished"}},
		}), nil)
		m, cerr := model.compile(&reg, Holder)
		defer model.destroy(&m)
		testing.expect_value(t, cerr, nil)

		v := Holder{counts = make(map[Status]i64)}
		defer delete(v.counts)
		v.counts[.In_Progress] = 3
		v.counts[.Done] = 9

		text, derr := dumped(&m, &v)
		testing.expect_value(t, derr, nil)
		testing.expect_value(t, text, `{"counts":{"finished":9,"in_progress":3}}`)

		back: Holder
		defer model.free_value(&back, type_info_of(Holder), context.allocator)
		testing.expect_value(t, both_load(t, &m, text, &back), nil)
		testing.expect_value(t, back.counts[.In_Progress], i64(3))
		testing.expect_value(t, back.counts[.Done], i64(9))
	}

	// 2. Numeric enum spelling (`by_number = true`) on unsigned backing enum.
	{
		reg: model.Registry
		defer model.destroy(&reg)
		testing.expect_value(t, model.register_enum(&reg, {type = Status, by_number = true}), nil)
		m, cerr := model.compile(&reg, Holder)
		defer model.destroy(&m)
		testing.expect_value(t, cerr, nil)

		v := Holder{counts = make(map[Status]i64)}
		defer delete(v.counts)
		v.counts[.Not_Started] = 1
		v.counts[.Done] = 2

		text, derr := dumped(&m, &v)
		testing.expect_value(t, derr, nil)
		testing.expect_value(t, text, `{"counts":{"0":1,"2":2}}`)

		back: Holder
		defer model.free_value(&back, type_info_of(Holder), context.allocator)
		testing.expect_value(t, both_load(t, &m, text, &back), nil)
		testing.expect_value(t, back.counts[.Not_Started], i64(1))
		testing.expect_value(t, back.counts[.Done], i64(2))
	}
}

@(test)
regression_dump_exclude_defaults_oom_no_leak :: proc(t: ^testing.T) {
	util.deadline(t)
	Cfg :: struct {
		host: string `model:"optional"`,
		port: i64    `model:"optional"`,
	}
	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Cfg, "host", "localhost"), nil)
	testing.expect_value(t, model.register(&reg, Cfg, "port", i64(8080)), nil)
	m, cerr := model.compile(&reg, Cfg)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	v := Cfg{host = "localhost", port = 9090}
	for budget_allocs in 0 ..< 25 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		fa := Fail_After_Alloc{backing = mem.tracking_allocator(&track), left = budget_allocs}
		alloc := fail_after_allocator(&fa)

		doc, derr := model.dump_document(&m, &v, {exclude_defaults = true}, allocator = alloc)
		if derr == nil {
			tape.destroy(&doc)
		} else {
			model.error_destroy(derr, alloc)
		}
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
		if !fa.failed {
			break
		}
	}
}

@(test)
regression_extract_schema_validators_bad_tag_oom_no_leak :: proc(t: ^testing.T) {
	util.deadline(t)
	doc := built(t, `{"type":"object","properties":{"a":{"type":"string","x-stury-validators":123}}}`)
	defer tape.destroy(&doc)

	for budget_allocs in 0 ..< 15 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		fa := Fail_After_Alloc{backing = mem.tracking_allocator(&track), left = budget_allocs}
		alloc := fail_after_allocator(&fa)

		res, err := model.extract_schema_validators(&doc, alloc)
		if err == nil {
			model.schema_validators_destroy(&res)
		} else {
			if me, is_me := err.(model.Model_Error); is_me {
				testing.expect_value(t, me.kind, model.Error_Kind.Bad_Tag)
				testing.expect_value(t, me.pointer, "/a")
				testing.expect_value(t, me.want.text, "x-stury-validators")
			} else {
				_, is_oom := err.(runtime.Allocator_Error)
				testing.expectf(t, is_oom, "budget=%d: expected OOM or complete Bad_Tag, got %v", budget_allocs, err)
			}
			model.error_destroy(err, alloc)
		}
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
		if !fa.failed {
			break
		}
	}
}

@(test)
regression_high_field_zero_default_stream_load :: proc(t: ^testing.T) {
	util.deadline(t)
	Wide :: struct {
		f00, f01, f02, f03, f04, f05, f06, f07: i64 `model:"optional"`,
		f08, f09, f10, f11, f12, f13, f14, f15: i64 `model:"optional"`,
		f16, f17, f18, f19, f20, f21, f22, f23: i64 `model:"optional"`,
		f24, f25, f26, f27, f28, f29, f30, f31: i64 `model:"optional"`,
		f32, f33, f34, f35, f36, f37, f38, f39: i64 `model:"optional"`,
		f40, f41, f42, f43, f44, f45, f46, f47: i64 `model:"optional"`,
		f48, f49, f50, f51, f52, f53, f54, f55: i64 `model:"optional"`,
		f56, f57, f58, f59, f60, f61, f62, f63: i64 `model:"optional"`,
		hi_zero:    i64 `model:"optional"`,
		hi_nonzero: i64,
	}
	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Wide, "hi_zero", i64(0)), nil)
	testing.expect_value(t, model.register(&reg, Wide, "hi_nonzero", i64(42)), nil)
	m, cerr := model.compile(&reg, Wide)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	out: Wide
	testing.expect_value(t, both_load(t, &m, `{}`, &out), nil)
	testing.expect_value(t, out.hi_zero, i64(0))
	testing.expect_value(t, out.hi_nonzero, i64(42))
}

@(test)
regression_validate_fast_leaf_bounds_edge_cases :: proc(t: ^testing.T) {
	util.deadline(t)
	Nums :: struct {
		si:   i64 `model:">=0,<100"`,
		su:   u64 `model:">0,<=10000000000000000000"`,
		big:  i64 `model:">=36028797018963968"`, // 2^55 > F64_EXACT_INT_MAX
		flt:  f64 `model:">0,<=1.5"`,
		f32v: f32 `model:">=0,<10"`,
		mul:  f64 `model:"multiple_of=0.5"`,
	}
	reg: model.Registry
	defer model.destroy(&reg)
	m, cerr := model.compile(&reg, Nums)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	ok_v := Nums{si = 0, su = 10_000_000_000_000_000_000, big = 1 << 55, flt = 1.5, f32v = 0, mul = 2.5}
	testing.expect_value(t, model.validate(&m, &ok_v), nil)

	// Exclusive minimum 0 rejects 0.0 and -0.0.
	{
		v := ok_v
		v.flt = math.copy_sign_f64(0.0, -1.0)
		err := model.validate(&m, &v)
		defer model.error_destroy(err)
		expect_kind(t, err, .Below_Minimum)
	}
	// Non-finite f64 / f32 rejected.
	for bad in ([3]f64{math.nan_f64(), math.inf_f64(1), math.inf_f64(-1)}) {
		v := ok_v
		v.flt = bad
		err := model.validate(&m, &v)
		defer model.error_destroy(err)
		expect_kind(t, err, .Non_Finite)
	}
	{
		v := ok_v
		v.f32v = math.inf_f32(1)
		err := model.validate(&m, &v)
		defer model.error_destroy(err)
		expect_kind(t, err, .Non_Finite)
	}
	// Exclusive max on int and float.
	{
		v := ok_v
		v.si = 100
		err := model.validate(&m, &v)
		defer model.error_destroy(err)
		expect_kind(t, err, .Above_Maximum)
	}
	{
		v := ok_v
		v.f32v = 10.0
		err := model.validate(&m, &v)
		defer model.error_destroy(err)
		expect_kind(t, err, .Above_Maximum)
	}
	// Large i64 outside f64 exact range must NOT lose precision (2^55 - 1 < 2^55).
	{
		v := ok_v
		v.big = (1 << 55) - 1
		err := model.validate(&m, &v)
		defer model.error_destroy(err)
		expect_kind(t, err, .Below_Minimum)
	}
	// Large u64 > max(i64) exceeding bound fails.
	{
		v := ok_v
		v.su = 10_000_000_000_000_000_001
		err := model.validate(&m, &v)
		defer model.error_destroy(err)
		expect_kind(t, err, .Above_Maximum)
	}
	// multiple_of still enforced.
	{
		v := ok_v
		v.mul = 2.25
		err := model.validate(&m, &v)
		defer model.error_destroy(err)
		expect_kind(t, err, .Not_Multiple)
	}
}
