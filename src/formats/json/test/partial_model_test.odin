// Streaming and one-shot partial JSON model decoding tests: LLM token chunks, 1-byte splits,
// scalar boundary traps, eager vs deferred validation, streaming/fallback parity, sliding window, and budgets/OOM.
package json_tests

import "base:runtime"
import "core:mem"
import "core:testing"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/schema/model"
import "stury:lib/schema/rules"
import "stury:testkit"

@(private = "file")
steps_eq :: proc(a, b: []tape.Step) -> bool {
	if len(a) != len(b) { return false }
	for i in 0 ..< len(a) {
		#partial switch av in a[i] {
		case tape.Name:
			bv, ok := b[i].(tape.Name)
			if !ok || string(av) != string(bv) { return false }
		case tape.Index:
			bv, ok := b[i].(tape.Index)
			if !ok || av != bv { return false }
		case:
			return false
		}
	}
	return true
}

@(private = "file")
LLM_Item :: struct {
	id:    i64 `model:">=1"`,
	title: string `model:"len=1..=40,pattern=^[A-Za-z0-9 _-]+$"`,
	score: f64 `model:"0..=100,optional"`,
	note:  string,
	set:   model.Fields_Set,
}

@(private = "file")
LLM_Meta :: struct {
	model_name: string,
	tokens:     i64 `model:">=0"`,
	set:        model.Fields_Set,
}

@(private = "file")
LLM_Reply :: struct {
	summary: string `model:"len>=3"`,
	done:    bool,
	count:   i64 `model:">=0"`,
	items:   []LLM_Item `model:"len=1..=5"`,
	tags:    [dynamic]string `model:"len<=4,optional"`,
	meta:    Maybe(LLM_Meta) `model:"optional"`,
	extra:   ^LLM_Meta `model:"optional"`,
	scores:  map[string]i64 `model:"len<=4,optional"`,
	version: i64,
	set:     model.Fields_Set,
}

@(private = "file")
llm_reply_registry :: proc(t: ^testing.T, reg: ^model.Registry) {
	testing.expect_value(t, model.register(reg, LLM_Item, "note", "none"), nil)
	testing.expect_value(t, model.register(reg, LLM_Reply, "version", i64(1)), nil)
}

@(private = "file")
expect_llm_reply_eq :: proc(t: ^testing.T, a, b: ^LLM_Reply, loc := #caller_location) {
	testing.expect_value(t, a.summary, b.summary, loc = loc)
	testing.expect_value(t, a.done, b.done, loc = loc)
	testing.expect_value(t, a.count, b.count, loc = loc)
	testing.expect_value(t, a.version, b.version, loc = loc)
	testing.expect_value(t, len(a.items), len(b.items), loc = loc)
	for i in 0 ..< min(len(a.items), len(b.items)) {
		testing.expect_value(t, a.items[i].id, b.items[i].id, loc = loc)
		testing.expect_value(t, a.items[i].title, b.items[i].title, loc = loc)
		testing.expect_value(t, a.items[i].score, b.items[i].score, loc = loc)
		testing.expect_value(t, a.items[i].note, b.items[i].note, loc = loc)
		testing.expect_value(t, a.items[i].set.bits, b.items[i].set.bits, loc = loc)
	}
	testing.expect_value(t, len(a.tags), len(b.tags), loc = loc)
	for i in 0 ..< min(len(a.tags), len(b.tags)) {
		testing.expect_value(t, a.tags[i], b.tags[i], loc = loc)
	}
	am, a_has := a.meta.?
	bm, b_has := b.meta.?
	testing.expect_value(t, a_has, b_has, loc = loc)
	if a_has && b_has {
		testing.expect_value(t, am.model_name, bm.model_name, loc = loc)
		testing.expect_value(t, am.tokens, bm.tokens, loc = loc)
		testing.expect_value(t, am.set.bits, bm.set.bits, loc = loc)
	}
	testing.expect_value(t, a.extra != nil, b.extra != nil, loc = loc)
	if a.extra != nil && b.extra != nil {
		testing.expect_value(t, a.extra.model_name, b.extra.model_name, loc = loc)
		testing.expect_value(t, a.extra.tokens, b.extra.tokens, loc = loc)
		testing.expect_value(t, a.extra.set.bits, b.extra.set.bits, loc = loc)
	}
	testing.expect_value(t, len(a.scores), len(b.scores), loc = loc)
	for k, v in a.scores {
		bv, ok := b.scores[k]
		testing.expectf(t, ok && bv == v, "map mismatch for %q: %v vs %v (%v)", k, v, bv, ok, loc = loc)
	}
	testing.expect_value(t, a.set.bits, b.set.bits, loc = loc)
}

@(test)
json_partial_llm_streaming_token_by_token_and_1byte_splits :: proc(t: ^testing.T) {
	testkit.deadline(t)

	reg: model.Registry
	defer model.destroy(&reg)
	llm_reply_registry(t, &reg)
	m, cerr := model.compile(&reg, LLM_Reply)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	payload := `{"summary":"Build plan","done":true,"count":42,"items":[{"id":1,"title":"Step 1","score":95.5},{"id":2,"title":"Step 2"}],"tags":["fast","safe"],"meta":{"model_name":"v4","tokens":128},"extra":{"model_name":"side","tokens":16},"scores":{"alpha":10,"beta":20}}`
	raw := transmute([]u8)payload

	ref: LLM_Reply
	testing.expect_value(t, json.load(&m, raw, &ref), nil)
	defer model.free_value(&ref, type_info_of(LLM_Reply), context.allocator)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	// 1. Token-by-token 1..4 byte chunks with sliding window (`from = keep`).
	for chunk_sz in ([?]int{1, 2, 3, 4}) {
		out: LLM_Reply
		st: model.Partial_Stream(LLM_Reply)
		testing.expect_value(t, model.partial_init(&st, &m, &out, allocator = alloc), nil)

		pos := 0
		keep := u64(0)
		for pos < len(raw) {
			next := min(pos + chunk_sz, len(raw))
			res := json.partial_feed(&st, raw[keep:next], from = keep, last = false)
			testing.expectf(t, res.status == .Partial && res.err == nil, "chunk_sz=%d next=%d: %v", chunk_sz, next, res)
			testing.expect_value(t, res.at, u64(next))
			testing.expect(t, res.keep <= res.at)
			keep = res.keep
			pos = next
		}
		// Root closed at `len(raw)`, still `.Partial` until `last = true`; all present fields complete, `open == nil`.
		final_res := json.partial_feed(&st, raw[keep:], from = keep, last = true)
		testing.expect_value(t, final_res.status, model.Partial_Status.Complete)
		testing.expect_value(t, final_res.err, nil)
		testing.expect_value(t, len(final_res.open), 0)
		testing.expect(t, model.was_set(&m, LLM_Reply, final_res.complete, "summary"))
		testing.expect(t, model.was_set(&m, LLM_Reply, final_res.complete, "items"))
		testing.expect(t, model.was_set(&m, LLM_Reply, final_res.complete, "scores"))
		testing.expect(t, !model.was_set(&m, LLM_Reply, final_res.complete, "version"))
		expect_llm_reply_eq(t, &out, &ref)

		model.destroy(&st)
		model.free_value(&out, type_info_of(LLM_Reply), alloc)
		testing.expect_value(t, len(track.allocation_map), 0)
	}

	// 2. Step-by-step exact checkpoint assertions on `res.open`, `res.complete`, and nested `Fields_Set`.
	{
		out: LLM_Reply
		st: model.Partial_Stream(LLM_Reply)
		testing.expect_value(t, model.partial_init(&st, &m, &out, allocator = alloc), nil)
		defer {
			model.destroy(&st)
			model.free_value(&out, type_info_of(LLM_Reply), alloc)
		}

		// Feed inside `"summary":"Build ` (unclosed string).
		C1 :: `{"summary":"Build `
		r1 := json.partial_feed(&st, transmute([]u8)string(C1), from = 0, last = false)
		testing.expect_value(t, r1.status, model.Partial_Status.Partial)
		testing.expect(t, steps_eq(r1.open, []tape.Step{tape.Name("summary")}))
		testing.expect(t, !model.was_set(&m, LLM_Reply, r1.complete, "summary"))
		testing.expect_value(t, out.summary, "")

		// Close `"summary"` string -> flips complete immediately!
		C2 :: C1 + `plan"`
		r2 := json.partial_feed(&st, transmute([]u8)string(C2), from = 0, last = false)
		testing.expect_value(t, r2.status, model.Partial_Status.Partial)
		testing.expect_value(t, len(r2.open), 0)
		testing.expect(t, model.was_set(&m, LLM_Reply, r2.complete, "summary"))
		testing.expect(t, model.was_set(&m, LLM_Reply, out.set, "summary"))
		testing.expect_value(t, out.summary, "Build plan")

		// Feed `"done":true` (cut before delimiter!) -> MUST NOT commit yet!
		C3 :: C2 + `,"done":true`
		r3 := json.partial_feed(&st, transmute([]u8)string(C3), from = 0, last = false)
		testing.expect_value(t, r3.status, model.Partial_Status.Partial)
		testing.expect(t, steps_eq(r3.open, []tape.Step{tape.Name("done")}))
		testing.expect(t, !model.was_set(&m, LLM_Reply, r3.complete, "done"))
		testing.expect_value(t, out.done, false)

		// Add comma -> `"done"` commits, `"count":42` cut -> `"count"` NOT committed yet!
		C4 :: C3 + `,"count":42`
		r4 := json.partial_feed(&st, transmute([]u8)string(C4), from = 0, last = false)
		testing.expect_value(t, r4.status, model.Partial_Status.Partial)
		testing.expect(t, steps_eq(r4.open, []tape.Step{tape.Name("count")}))
		testing.expect(t, model.was_set(&m, LLM_Reply, r4.complete, "done"))
		testing.expect_value(t, out.done, true)
		testing.expect(t, !model.was_set(&m, LLM_Reply, r4.complete, "count"))
		testing.expect_value(t, out.count, i64(0))

		// Open `items` array with 1 closed item and 1 open item (halfway through `title`).
		C5 :: C4 + `,"items":[{"id":1,"title":"Step 1","score":95.5},{"id":2,"title":"Ste`
		r5 := json.partial_feed(&st, transmute([]u8)string(C5), from = 0, last = false)
		testing.expect_value(t, r5.status, model.Partial_Status.Partial)
		testing.expectf(t, steps_eq(r5.open, []tape.Step{tape.Name("items"), tape.Index(1), tape.Name("title")}), "r5.open=%v", r5.open)
		testing.expect(t, model.was_set(&m, LLM_Reply, r5.complete, "count"))
		testing.expect_value(t, out.count, i64(42))
		testing.expect(t, !model.was_set(&m, LLM_Reply, r5.complete, "items"))
		testing.expect_value(t, len(out.items), 2)
		testing.expect_value(t, out.items[0].id, i64(1))
		testing.expect_value(t, out.items[0].title, "Step 1")
		testing.expect_value(t, out.items[0].note, "none")
		testing.expect(t, model.was_set(&m, LLM_Item, out.items[0].set, "title"))
		testing.expect_value(t, out.items[1].id, i64(2))
		testing.expect(t, model.was_set(&m, LLM_Item, out.items[1].set, "id"))
		testing.expect(t, !model.was_set(&m, LLM_Item, out.items[1].set, "title"))
		testing.expect_value(t, out.items[1].title, "")

		// Close `items` -> `items` flips complete in `res.complete` & `out.set`, default `note` materialized on item[1].
		C6 :: C5 + `p 2"}]`
		r6 := json.partial_feed(&st, transmute([]u8)string(C6), from = 0, last = false)
		testing.expect_value(t, r6.status, model.Partial_Status.Partial)
		testing.expect_value(t, len(r6.open), 0)
		testing.expect(t, model.was_set(&m, LLM_Reply, r6.complete, "items"))
		testing.expect(t, model.was_set(&m, LLM_Reply, out.set, "items"))
		testing.expect_value(t, out.items[1].title, "Step 2")
		testing.expect_value(t, out.items[1].note, "none")

		// Open `meta` (`Maybe(LLM_Meta)`) and `scores` (`map[string]i64`):
		// `meta` is exposed once opened, parent `complete` stays unset until `}`!
		C7 :: C6 + `,"meta":{"model_name":"v4"`
		r7 := json.partial_feed(&st, transmute([]u8)string(C7), from = 0, last = false)
		testing.expect_value(t, r7.status, model.Partial_Status.Partial)
		testing.expect(t, steps_eq(r7.open, []tape.Step{tape.Name("meta")}))
		testing.expect(t, !model.was_set(&m, LLM_Reply, r7.complete, "meta"))
		mv, has_mv := out.meta.?
		testing.expect(t, has_mv && mv.model_name == "v4")
		testing.expect(t, model.was_set(&m, LLM_Meta, mv.set, "model_name"))
		testing.expect(t, !model.was_set(&m, LLM_Meta, mv.set, "tokens"))

		// Finish `meta`, open `scores` with 1 complete entry and 1 cut entry -> only complete entry visible in `out.scores`.
		C8 :: C7 + `,"tokens":128},"scores":{"alpha":10,"beta":20`
		r8 := json.partial_feed(&st, transmute([]u8)string(C8), from = 0, last = false)
		testing.expect_value(t, r8.status, model.Partial_Status.Partial)
		testing.expect(t, steps_eq(r8.open, []tape.Step{tape.Name("scores"), tape.Name("beta")}))
		testing.expect(t, model.was_set(&m, LLM_Reply, r8.complete, "meta"))
		testing.expect(t, !model.was_set(&m, LLM_Reply, r8.complete, "scores"))
		testing.expect_value(t, len(out.scores), 1)
		testing.expect_value(t, out.scores["alpha"], i64(10))

		// Close root with `last = false` -> stays `.Partial`, `open == nil`, all fields complete.
		C9 :: C8 + `}}`
		r9 := json.partial_feed(&st, transmute([]u8)string(C9), from = 0, last = false)
		testing.expect_value(t, r9.status, model.Partial_Status.Partial)
		testing.expect_value(t, len(r9.open), 0)
		testing.expect(t, model.was_set(&m, LLM_Reply, r9.complete, "scores"))
		testing.expect_value(t, len(out.scores), 2)
		testing.expect_value(t, out.scores["beta"], i64(20))
		testing.expect_value(t, out.version, i64(1))

		// Final `last = true` -> `.Complete`.
		r10 := json.partial_feed(&st, transmute([]u8)string(C9), from = 0, last = true)
		testing.expect_value(t, r10.status, model.Partial_Status.Complete)
		testing.expect_value(t, len(r10.open), 0)
		testing.expect(t, model.was_set(&m, LLM_Reply, r10.complete, "scores"))
	}
	testing.expect_value(t, len(track.allocation_map), 0)
}

@(test)
json_partial_eof_scalar_boundary_traps :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Rec :: struct {
		n:   f64 `model:"optional"`,
		i:   i64 `model:"optional"`,
		b:   bool `model:"optional"`,
		s:   string `model:"optional"`,
		opt: Maybe(i64) `model:"optional"`,
		set: model.Fields_Set,
	}
	m, cerr := model.compile(nil, Rec)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	// 1. Cut number `42` extended with `9`, `.5`, `e2`.
	{
		cases := [?]struct { full: string, want: f64 }{
			{`{"n":429}`, 429},
			{`{"n":42.5}`, 42.5},
			{`{"n":42e2}`, 4200},
		}
		for tc in cases {
			out: Rec
			st: model.Partial_Stream(Rec)
			testing.expect_value(t, model.partial_init(&st, &m, &out, allocator = alloc), nil)
			r1 := json.partial_feed(&st, transmute([]u8)tc.full[:7], from = 0, last = false)
			testing.expect_value(t, r1.status, model.Partial_Status.Partial)
			testing.expect(t, !model.was_set(&m, Rec, r1.complete, "n"))
			testing.expect_value(t, out.n, f64(0))

			r2 := json.partial_feed(&st, transmute([]u8)tc.full, from = 0, last = true)
			testing.expect_value(t, r2.status, model.Partial_Status.Complete)
			testing.expect_value(t, out.n, tc.want)
			testing.expect(t, model.was_set(&m, Rec, r2.complete, "n"))

			model.destroy(&st)
			model.free_value(&out, type_info_of(Rec), alloc)
		}
	}

	// 2. Cut `tru` -> `true` (still cut!) -> `trueX` fails immediately with syntax error.
	{
		out: Rec
		st: model.Partial_Stream(Rec)
		testing.expect_value(t, model.partial_init(&st, &m, &out, allocator = alloc), nil)
		r1 := json.partial_feed(&st, transmute([]u8)string(`{"b":tru`), from = 0, last = false)
		testing.expect_value(t, r1.status, model.Partial_Status.Partial)
		testing.expect(t, !model.was_set(&m, Rec, r1.complete, "b"))

		r2 := json.partial_feed(&st, transmute([]u8)string(`{"b":true`), from = 0, last = false)
		testing.expect_value(t, r2.status, model.Partial_Status.Partial)
		testing.expect(t, !model.was_set(&m, Rec, r2.complete, "b"))

		r3 := json.partial_feed(&st, transmute([]u8)string(`{"b":trueX`), from = 0, last = false)
		testing.expect_value(t, r3.status, model.Partial_Status.Error)
		te, is_te := r3.err.(tape.Error)
		testing.expect(t, is_te)
		f, is_f := te.(tape.Fault)
		testing.expectf(t, is_f && f.kind == .Bad_Char, "got %v", r3.err)
		model.destroy(&st)
	}

	// 3. Dangling keys `{"i":1,"s"` and `{"i":1,"s":`.
	for prefix in ([?]string{`{"i":1,"s"`, `{"i":1,"s":`, `{"i":1,"s":"hel`}) {
		out: Rec
		st: model.Partial_Stream(Rec)
		testing.expect_value(t, model.partial_init(&st, &m, &out, allocator = alloc), nil)
		r := json.partial_feed(&st, transmute([]u8)prefix, from = 0, last = false)
		testing.expect_value(t, r.status, model.Partial_Status.Partial)
		testing.expect_value(t, out.i, i64(1))
		testing.expect_value(t, out.s, "")
		testing.expect(t, model.was_set(&m, Rec, r.complete, "i"))
		testing.expect(t, !model.was_set(&m, Rec, r.complete, "s"))
		testing.expect(t, steps_eq(r.open, []tape.Step{tape.Name("s")}))
		model.destroy(&st)
		model.free_value(&out, type_info_of(Rec), alloc)
	}

	// 4. Closed root + trailing garbage on `last = true` rolls back `out` with zero leaks.
	{
		out: Rec
		st: model.Partial_Stream(Rec)
		testing.expect_value(t, model.partial_init(&st, &m, &out, allocator = alloc), nil)
		r1 := json.partial_feed(&st, transmute([]u8)string(`{"s":"allocated-string"}`), from = 0, last = false)
		testing.expect_value(t, r1.status, model.Partial_Status.Partial)
		testing.expect_value(t, out.s, "allocated-string")
		testing.expect_value(t, len(r1.open), 0)

		r2 := json.partial_feed(&st, transmute([]u8)string(`{"s":"allocated-string"} garbage`), from = 0, last = true)
		testing.expect_value(t, r2.status, model.Partial_Status.Error)
		testing.expect_value(t, out.s, "")
		model.destroy(&st)
	}

	// 5. Empty input and unclosed root on `last = true` -> `tape.Fault{kind = .Truncated}`.
	{
		out: Rec
		st: model.Partial_Stream(Rec)
		testing.expect_value(t, model.partial_init(&st, &m, &out, allocator = alloc), nil)
		r1 := json.partial_feed(&st, nil, from = 0, last = false)
		testing.expect_value(t, r1.status, model.Partial_Status.Partial)
		r2 := json.partial_feed(&st, nil, from = 0, last = true)
		testing.expect_value(t, r2.status, model.Partial_Status.Error)
		f, is_f := r2.err.(tape.Error).(tape.Fault)
		testing.expectf(t, is_f && f.kind == .Truncated, "got %v", r2.err)
		model.destroy(&st)
	}
	{
		out: Rec
		st: model.Partial_Stream(Rec)
		testing.expect_value(t, model.partial_init(&st, &m, &out, allocator = alloc), nil)
		r1 := json.partial_feed(&st, transmute([]u8)string(`{"s":"leak-check","i":7`), from = 0, last = false)
		testing.expect_value(t, r1.status, model.Partial_Status.Partial)
		r2 := json.partial_feed(&st, transmute([]u8)string(`{"s":"leak-check","i":7`), from = 0, last = true)
		testing.expect_value(t, r2.status, model.Partial_Status.Error)
		f, is_f := r2.err.(tape.Error).(tape.Fault)
		testing.expectf(t, is_f && f.kind == .Truncated, "got %v", r2.err)
		testing.expect_value(t, out.s, "")
		model.destroy(&st)
	}

	// 6. One-shot `json.load_partial`: prefix vs closed root vs trailing garbage.
	{
		out: Rec
		r_cut := json.load_partial(&m, transmute([]u8)string(`{"s":"hi","i":42`), &out, allocator = alloc)
		testing.expect_value(t, r_cut.status, model.Partial_Status.Partial)
		testing.expect_value(t, out.s, "hi")
		testing.expect_value(t, out.i, i64(0))
		testing.expect(t, model.was_set(&m, Rec, r_cut.complete, "s"))
		testing.expect(t, !model.was_set(&m, Rec, r_cut.complete, "i"))
		model.free_value(&out, type_info_of(Rec), alloc)

		r_ok := json.load_partial(&m, transmute([]u8)string(`{"s":"hi","i":42}  `), &out, allocator = alloc)
		testing.expect_value(t, r_ok.status, model.Partial_Status.Complete)
		testing.expect_value(t, out.i, i64(42))
		model.free_value(&out, type_info_of(Rec), alloc)

		r_bad := json.load_partial(&m, transmute([]u8)string(`{"s":"hi"} trailing`), &out, allocator = alloc)
		testing.expect_value(t, r_bad.status, model.Partial_Status.Error)
		testing.expect_value(t, out.s, "")
	}

	// 7. Bare scalar roots (`Model(i64)` and `Model(string)`).
	{
		mi, e1 := model.compile(nil, i64)
		defer model.destroy(&mi)
		testing.expect_value(t, e1, nil)
		val: i64
		st: model.Partial_Stream(i64)
		testing.expect_value(t, model.partial_init(&st, &mi, &val, allocator = alloc), nil)
		r1 := json.partial_feed(&st, transmute([]u8)string(`42`), from = 0, last = false)
		testing.expect_value(t, r1.status, model.Partial_Status.Partial)
		testing.expect_value(t, val, i64(0))
		r2 := json.partial_feed(&st, transmute([]u8)string(`429`), from = 0, last = true)
		testing.expect_value(t, r2.status, model.Partial_Status.Complete)
		testing.expect_value(t, val, i64(429))
		model.destroy(&st)

		ms, e2 := model.compile(nil, string)
		defer model.destroy(&ms)
		testing.expect_value(t, e2, nil)
		sval: string
		sts: model.Partial_Stream(string)
		testing.expect_value(t, model.partial_init(&sts, &ms, &sval, allocator = alloc), nil)
		rs1 := json.partial_feed(&sts, transmute([]u8)string(`"hel`), from = 0, last = false)
		testing.expect_value(t, rs1.status, model.Partial_Status.Partial)
		testing.expect_value(t, sval, "")
		rs2 := json.partial_feed(&sts, transmute([]u8)string(`"hello"`), from = 0, last = false)
		testing.expect_value(t, rs2.status, model.Partial_Status.Partial)
		testing.expect_value(t, sval, "hello")
		rs3 := json.partial_feed(&sts, transmute([]u8)string(`"hello"`), from = 0, last = true)
		testing.expect_value(t, rs3.status, model.Partial_Status.Complete)
		model.destroy(&sts)
		model.free_value(&sval, type_info_of(string), alloc)
	}
	testing.expect_value(t, len(track.allocation_map), 0)
}

@(test)
json_partial_eager_vs_deferred_validation :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Inner :: struct {
		req: i64,
		opt: string `model:"optional"`,
	}
	Strict_Root :: struct {
		sub:   Inner `model:"optional"`,
		tags:  []string `model:"len=2..=2,optional"`,
		fixed: [2]i64 `model:"optional"`,
		mp:    map[string]i64 `model:"len=2..=2,optional"`,
		must:  i64,
		code:  string `model:"optional,pattern=^[A-Z]+$"`,
	}

	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Strict_Root, model.Extra.Forbid), nil)
	testing.expect_value(t, model.register(&reg, Strict_Root, "must", proc(v: i64, r: ^model.Report) {
		if v == 13 { model.fail(r, "unlucky") }
	}), nil)
	m, cerr := model.compile(&reg, Strict_Root)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	expect_eager_err :: proc(t: ^testing.T, m: ^model.Model(Strict_Root), prefix: string, want_kind: model.Error_Kind, alloc: runtime.Allocator, loc := #caller_location) {
		out: Strict_Root
		st: model.Partial_Stream(Strict_Root)
		testing.expect_value(t, model.partial_init(&st, m, &out, allocator = alloc), nil, loc = loc)
		res := json.partial_feed(&st, transmute([]u8)prefix, from = 0, last = false)
		defer model.error_destroy(res.err, alloc)
		testing.expect_value(t, res.status, model.Partial_Status.Error, loc = loc)
		me, is_me := res.err.(model.Model_Error)
		testing.expectf(t, is_me && me.kind == want_kind, "prefix=%q: want %v, got %v", prefix, want_kind, res.err, loc = loc)
		model.destroy(&st)
	}

	// Missing required field in CLOSED nested struct fails immediately before EOF.
	expect_eager_err(t, &m, `{"sub":{},"must":1`, .Missing_Field, alloc)
	// `maxItems` fails eagerly on open slice.
	expect_eager_err(t, &m, `{"tags":["a","b","c"`, .Too_Many, alloc)
	// Fixed array `Too_Many` fails eagerly on open array.
	expect_eager_err(t, &m, `{"fixed":[1,2,3,`, .Too_Many, alloc)
	// `maxProperties` fails eagerly on open map.
	expect_eager_err(t, &m, `{"mp":{"a":1,"b":2,"c":3,`, .Too_Many, alloc)
	// `Wrong_Kind` fails eagerly.
	expect_eager_err(t, &m, `{"must":"nope"`, .Wrong_Kind, alloc)
	// `forbid_extra` fails eagerly even on dangling unknown key.
	expect_eager_err(t, &m, `{"bogus":`, .Not_Allowed, alloc)
	// Leaf pattern fails eagerly.
	expect_eager_err(t, &m, `{"code":"lower"`, .No_Match, alloc)
	// Field `after` validator fails eagerly once scalar closes.
	expect_eager_err(t, &m, `{"must":13,`, .Custom, alloc)
	// `.Refuse` duplicate keys fail eagerly (known field, dangling known field, map key, escaped map key).
	expect_eager_err(t, &m, `{"must":1,"must":2,`, .Duplicate_Key, alloc)
	expect_eager_err(t, &m, `{"must":1,"must"`, .Duplicate_Key, alloc)
	expect_eager_err(t, &m, `{"mp":{"k":1,"k":2,`, .Duplicate_Key, alloc)
	expect_eager_err(t, &m, `{"mp":{"k":1,"\u006b":2,`, .Duplicate_Key, alloc)

	// Syntax faults fail eagerly (`Bad_Escape`, `Bad_Number`, `Bad_Utf8`).
	bad_utf8 := [?]u8{'{', '"', 'c', 'o', 'd', 'e', '"', ':', '"', 0xff, '"'}
	bad_cases := [?][]u8{
		transmute([]u8)string(`{"code":"\x`),
		transmute([]u8)string(`{"must":01,`),
		bad_utf8[:],
	}
	for bad_json in bad_cases {
		out: Strict_Root
		st: model.Partial_Stream(Strict_Root)
		testing.expect_value(t, model.partial_init(&st, &m, &out, allocator = alloc), nil)
		res := json.partial_feed(&st, bad_json, from = 0, last = false)
		testing.expect_value(t, res.status, model.Partial_Status.Error)
		_, is_te := res.err.(tape.Error)
		testing.expectf(t, is_te, "bad_json=%q: expected tape.Error, got %v", string(bad_json), res.err)
		model.destroy(&st)
	}

	// Open root missing required `must` succeeds as `.Partial`, then fails eagerly as soon as `}` closes root (even with `last = false`!).
	{
		out: Strict_Root
		st: model.Partial_Stream(Strict_Root)
		testing.expect_value(t, model.partial_init(&st, &m, &out, allocator = alloc), nil)
		r1 := json.partial_feed(&st, transmute([]u8)string(`{"tags":["a",`), from = 0, last = false)
		testing.expect_value(t, r1.status, model.Partial_Status.Partial) // both `minItems` and root `must` deferred!
		r2 := json.partial_feed(&st, transmute([]u8)string(`{"tags":["a","b"]}`), from = 0, last = false)
		defer model.error_destroy(r2.err, alloc)
		testing.expect_value(t, r2.status, model.Partial_Status.Error)
		me, is_me := r2.err.(model.Model_Error)
		testing.expectf(t, is_me && me.kind == .Missing_Field && me.pointer == "/must", "got %v", r2.err)
		testing.expect_value(t, len(out.tags), 0)
		model.destroy(&st)
	}
	// Open slice with `minItems = 2`: `["a",` is `.Partial`, then `["a"]` fails eagerly with `.Too_Few` on `]`!
	{
		out: Strict_Root
		st: model.Partial_Stream(Strict_Root)
		testing.expect_value(t, model.partial_init(&st, &m, &out, allocator = alloc), nil)
		r1 := json.partial_feed(&st, transmute([]u8)string(`{"tags":["a"`), from = 0, last = false)
		testing.expect_value(t, r1.status, model.Partial_Status.Partial)
		r2 := json.partial_feed(&st, transmute([]u8)string(`{"tags":["a"]`), from = 0, last = false)
		defer model.error_destroy(r2.err, alloc)
		testing.expect_value(t, r2.status, model.Partial_Status.Error)
		me, is_me := r2.err.(model.Model_Error)
		testing.expectf(t, is_me && me.kind == .Too_Few && me.pointer == "/tags", "got %v", r2.err)
		model.destroy(&st)
	}
	testing.expect_value(t, len(track.allocation_map), 0)
}

@(test)
json_partial_parity_fallback_sliding_window_and_budgets :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Sub :: struct {
		x:   i64,
		y:   string,
		set: model.Fields_Set,
	}
	Parity_Model :: struct {
		a:     i64,
		sub:   Sub `model:"optional"`,
		items: []Sub `model:"len<=4,optional"`,
		mp:    map[string]i64 `model:"len<=4,optional"`,
		set:   model.Fields_Set,
	}

	// Model 1: streaming (`can_stream == true`).
	reg_stream: model.Registry
	defer model.destroy(&reg_stream)
	testing.expect_value(t, model.register(&reg_stream, Sub, "y", "dy"), nil)
	m_stream, e1 := model.compile(&reg_stream, Parity_Model)
	defer model.destroy(&m_stream)
	testing.expect_value(t, e1, nil)

	// Model 2: forced fallback (`can_stream == false` via `judging` schema description).
	desc: rules.Description
	desc.allocator, desc.nodes.allocator, desc.objects.allocator = context.allocator, context.allocator, context.allocator
	desc.names = make(map[rules.Node_Index]string, 4)
	defer rules.description_destroy(&desc)
	any_n := rules.Node_Index(len(desc.nodes))
	append(&desc.nodes, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1})
	desc.root = rules.Node_Index(len(desc.nodes))
	append(&desc.nodes, rules.Node{kinds = {.Object}, array = -1, object = 0})
	append(&desc.objects, rules.Object{additional = any_n, keys = rules.NONE})

	reg_fb: model.Registry
	defer model.destroy(&reg_fb)
	testing.expect_value(t, model.register(&reg_fb, Sub, "y", "dy"), nil)
	testing.expect_value(t, model.register(&reg_fb, Parity_Model, &desc), nil)
	m_fb, e2 := model.compile(&reg_fb, Parity_Model)
	defer model.destroy(&m_fb)
	testing.expect_value(t, e2, nil)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	sample := `{"a":7,"sub":{"x":1},"items":[{"x":2},{"x":3,"y":"ok"}],"mp":{"first":10,"second":20}}`
	raw := transmute([]u8)sample

	// 1. Byte-by-byte parity across: streaming (sliding window), streaming (prefix), fallback (`judging`), and `.Last` fallback!
	{
		o_slide, o_pref, o_fb, o_last: Parity_Model
		s_slide, s_pref, s_fb, s_last: model.Partial_Stream(Parity_Model)
		testing.expect_value(t, model.partial_init(&s_slide, &m_stream, &o_slide, allocator = alloc), nil)
		testing.expect_value(t, model.partial_init(&s_pref, &m_stream, &o_pref, allocator = alloc), nil)
		testing.expect_value(t, model.partial_init(&s_fb, &m_fb, &o_fb, allocator = alloc), nil)
		testing.expect_value(t, model.partial_init(&s_last, &m_stream, &o_last, opts = {dups = .Last}, allocator = alloc), nil)
		defer {
			model.destroy(&s_slide); model.free_value(&o_slide, type_info_of(Parity_Model), alloc)
			model.destroy(&s_pref);  model.free_value(&o_pref, type_info_of(Parity_Model), alloc)
			model.destroy(&s_fb);    model.free_value(&o_fb, type_info_of(Parity_Model), alloc)
			model.destroy(&s_last);  model.free_value(&o_last, type_info_of(Parity_Model), alloc)
		}

		keep_slide, keep_fb, keep_last := u64(0), u64(0), u64(0)
		for n in 1 ..= len(raw) {
			rs := json.partial_feed(&s_slide, raw[keep_slide:n], from = keep_slide, last = false)
			rp := json.partial_feed(&s_pref, raw[:n], from = 0, last = false)
			rf := json.partial_feed(&s_fb, raw[keep_fb:n], from = keep_fb, last = false)
			rl := json.partial_feed(&s_last, raw[keep_last:n], from = keep_last, last = false)

			testing.expectf(t, rs.status == .Partial && rp.status == .Partial && rf.status == .Partial && rl.status == .Partial, "n=%d statuses: %v %v %v %v", n, rs.status, rp.status, rf.status, rl.status)
			testing.expectf(t, steps_eq(rs.open, rp.open) && steps_eq(rs.open, rf.open) && steps_eq(rs.open, rl.open), "n=%d open mismatch: %v vs %v vs %v", n, rs.open, rf.open, rl.open)
			testing.expectf(t, rs.complete.bits == rp.complete.bits && rs.complete.bits == rf.complete.bits && rs.complete.bits == rl.complete.bits, "n=%d complete mismatch: %v vs %v vs %v", n, rs.complete.bits, rf.complete.bits, rl.complete.bits)
			testing.expectf(t, o_slide.a == o_fb.a && o_slide.sub.x == o_fb.sub.x && len(o_slide.items) == len(o_fb.items) && len(o_slide.mp) == len(o_fb.mp), "n=%d out mismatch", n)
			testing.expectf(t, o_slide.set.bits == o_fb.set.bits && o_slide.sub.set.bits == o_fb.sub.set.bits, "n=%d Fields_Set mismatch", n)

			keep_slide, keep_fb, keep_last = rs.keep, rf.keep, rl.keep
		}

		fs := json.partial_feed(&s_slide, raw[keep_slide:], from = keep_slide, last = true)
		fp := json.partial_feed(&s_pref, raw, from = 0, last = true)
		ff := json.partial_feed(&s_fb, raw[keep_fb:], from = keep_fb, last = true)
		fl := json.partial_feed(&s_last, raw[keep_last:], from = keep_last, last = true)
		testing.expect(t, fs.status == .Complete && fp.status == .Complete && ff.status == .Complete && fl.status == .Complete)
		testing.expect(t, fs.complete.bits == ff.complete.bits && fs.complete.bits == fl.complete.bits)
		testing.expect_value(t, len(o_slide.items), 2)
		testing.expect_value(t, o_slide.items[0].y, "dy")
		testing.expect_value(t, o_slide.items[1].y, "ok")
		testing.expect_value(t, o_fb.items[1].y, "ok")
	}
	testing.expect_value(t, len(track.allocation_map), 0)

	// 2. Abandonment while slice + nested slice + uncommitted map entry are open: BOTH destroy orders leak 0 bytes!
	{
		Nested :: struct {
			mat:   [][]string `model:"optional"`,
			dyn:   [dynamic]string `model:"optional"`,
			m_sub: map[string][]string `model:"optional"`,
		}
		mn, emn := model.compile(nil, Nested)
		defer model.destroy(&mn)
		testing.expect_value(t, emn, nil)

		partial_src := `{"mat":[["a","b"],["c","d","e","f","g" ],["h","i"`
		// Order 1: destroy(&st) BEFORE free_value(&out)
		{
			out: Nested
			st: model.Partial_Stream(Nested)
			testing.expect_value(t, model.partial_init(&st, &mn, &out, allocator = alloc), nil)
			r := json.partial_feed(&st, transmute([]u8)partial_src, from = 0, last = false)
			testing.expect_value(t, r.status, model.Partial_Status.Partial)
			testing.expect_value(t, len(out.mat), 3)
			model.destroy(&st)
			model.free_value(&out, type_info_of(Nested), alloc)
		}
		// Order 2: free_value(&out) BEFORE destroy(&st)
		{
			out: Nested
			st: model.Partial_Stream(Nested)
			testing.expect_value(t, model.partial_init(&st, &mn, &out, allocator = alloc), nil)
			r := json.partial_feed(&st, transmute([]u8)partial_src, from = 0, last = false)
			testing.expect_value(t, r.status, model.Partial_Status.Partial)
			model.free_value(&out, type_info_of(Nested), alloc)
			model.destroy(&st)
		}
		// Uncommitted map entry holding an open slice, abandoned early.
		{
			out: Nested
			st: model.Partial_Stream(Nested)
			testing.expect_value(t, model.partial_init(&st, &mn, &out, allocator = alloc), nil)
			r := json.partial_feed(&st, transmute([]u8)string(`{"m_sub":{"done":["x"],"wip":["y","z"`), from = 0, last = false)
			testing.expect_value(t, r.status, model.Partial_Status.Partial)
			testing.expect_value(t, len(out.m_sub), 1)
			model.destroy(&st)
			model.free_value(&out, type_info_of(Nested), alloc)
		}
		// Rollback AFTER open slice grew/reallocated across chunks (ensures no UAF on old `out.dyn.data`!).
		{
			out: Nested
			st: model.Partial_Stream(Nested)
			testing.expect_value(t, model.partial_init(&st, &mn, &out, allocator = alloc), nil)
			P1 :: `{"dyn":["s1","s2"`
			r1 := json.partial_feed(&st, transmute([]u8)string(P1), from = 0, last = false)
			testing.expect_value(t, r1.status, model.Partial_Status.Partial)
			testing.expect_value(t, len(out.dyn), 2)
			// Grow past initial cap 4 -> reallocates `f.data`, then fail with Wrong_Kind!
			P2 :: P1 + `,"s3","s4","s5","s6",123]`
			r2 := json.partial_feed(&st, transmute([]u8)string(P2), from = 0, last = false)
			defer model.error_destroy(r2.err, alloc)
			testing.expect_value(t, r2.status, model.Partial_Status.Error)
			testing.expect_value(t, len(out.dyn), 0)
			model.destroy(&st)
		}
	}
	testing.expect_value(t, len(track.allocation_map), 0)

	// 3. Sliding window with open unknown keys (`Open_Keys` pinning `keep`) and `Spec.Jsonc`/`Spec.Json5`.
	{
		Small :: struct { a: i64 `model:"optional"` }
		ms, ems := model.compile(nil, Small)
		defer model.destroy(&ms)
		testing.expect_value(t, ems, nil)

		// Unknown key `"unk"` early in object, then many bytes, then duplicate `"unk"` -> must catch duplicate even with sliding window!
		dup_unk := `{"unk":1,"a":42,"other":"padding-bytes-0123456789","unk":2}`
		du_raw := transmute([]u8)dup_unk
		out: Small
		st: model.Partial_Stream(Small)
		testing.expect_value(t, model.partial_init(&st, &ms, &out, allocator = alloc), nil)
		keep := u64(0)
		got_dup := false
		for pos := 0; pos < len(du_raw); {
			next := min(pos + 5, len(du_raw))
			res := json.partial_feed(&st, du_raw[keep:next], from = keep, last = next == len(du_raw))
			if res.status == .Error {
				me, is_me := res.err.(model.Model_Error)
				testing.expectf(t, is_me && me.kind == .Duplicate_Key, "got %v", res.err)
				model.error_destroy(res.err, alloc)
				got_dup = true
				break
			}
			keep = res.keep
			pos = next
		}
		testing.expect(t, got_dup)
		model.destroy(&st)

		// JSON5 streaming partial feed.
		j5 := `{/* comment */ a: 0x20,}`
		out5: Small
		st5: model.Partial_Stream(Small)
		testing.expect_value(t, model.partial_init(&st5, &ms, &out5, allocator = alloc), nil)
		r5a := json.partial_feed(&st5, transmute([]u8)j5[:16], from = 0, last = false, spec = .Json5)
		testing.expect_value(t, r5a.status, model.Partial_Status.Partial)
		r5b := json.partial_feed(&st5, transmute([]u8)j5, from = 0, last = true, spec = .Json5)
		testing.expect_value(t, r5b.status, model.Partial_Status.Complete)
		testing.expect_value(t, out5.a, i64(32))
		model.destroy(&st5)
	}
	testing.expect_value(t, len(track.allocation_map), 0)

	// 4. Budgets (`nodes`, `depth`, `steps`, `memory`) fail cleanly with zero leaks.
	{
		out: Parity_Model
		st: model.Partial_Stream(Parity_Model)
		testing.expect_value(t, model.partial_init(&st, &m_stream, &out, opts = {budget = {nodes = 2}}, allocator = alloc), nil)
		r := json.partial_feed(&st, raw, from = 0, last = false)
		testing.expect_value(t, r.status, model.Partial_Status.Error)
		exc, is_exc := r.err.(tape.Error).(tape.Exceeded)
		testing.expectf(t, is_exc && exc.kind == .Nodes, "got %v", r.err)
		model.destroy(&st)
	}
	{
		out: Parity_Model
		st: model.Partial_Stream(Parity_Model)
		testing.expect_value(t, model.partial_init(&st, &m_stream, &out, opts = {budget = {depth = 1}}, allocator = alloc), nil)
		r := json.partial_feed(&st, raw, from = 0, last = false)
		testing.expect_value(t, r.status, model.Partial_Status.Error)
		exc, is_exc := r.err.(tape.Error).(tape.Exceeded)
		testing.expectf(t, is_exc && exc.kind == .Depth, "got %v", r.err)
		model.destroy(&st)
	}
	{
		out: Parity_Model
		st: model.Partial_Stream(Parity_Model)
		testing.expect_value(t, model.partial_init(&st, &m_stream, &out, opts = {budget = {memory = 64}}, allocator = alloc), nil)
		r := json.partial_feed(&st, raw, from = 0, last = true)
		testing.expect_value(t, r.status, model.Partial_Status.Error)
		exc, is_exc := r.err.(tape.Error).(tape.Exceeded)
		testing.expectf(t, is_exc && exc.kind == .Memory, "got %v", r.err)
		model.destroy(&st)
	}
	// Budgeted stream abandoned at `.Partial`: `rebind_allocators` ensures `free_value` after `destroy(&st)` is safe!
	{
		out: Parity_Model
		st: model.Partial_Stream(Parity_Model)
		testing.expect_value(t, model.partial_init(&st, &m_stream, &out, opts = {budget = {memory = 1 << 20}}, allocator = alloc), nil)
		r := json.partial_feed(&st, transmute([]u8)string(`{"a":1,"mp":{"k":5,"m":`), from = 0, last = false)
		testing.expect_value(t, r.status, model.Partial_Status.Partial)
		testing.expect_value(t, out.mp["k"], i64(5))
		model.destroy(&st)
		model.free_value(&out, type_info_of(Parity_Model), alloc)
	}
	testing.expect_value(t, len(track.allocation_map), 0)
}

@(private = "file")
Wide_Sub :: struct { x: i64 }

@(private = "file")
Wide_135 :: struct {
	f000, f001, f002, f003, f004, f005, f006, f007, f008, f009: i64 `model:"optional"`,
	f010, f011, f012, f013, f014, f015, f016, f017, f018, f019: i64 `model:"optional"`,
	f020, f021, f022, f023, f024, f025, f026, f027, f028, f029: i64 `model:"optional"`,
	f030, f031, f032, f033, f034, f035, f036, f037, f038, f039: i64 `model:"optional"`,
	f040, f041, f042, f043, f044, f045, f046, f047, f048, f049: i64 `model:"optional"`,
	f050, f051, f052, f053, f054, f055, f056, f057, f058, f059: i64 `model:"optional"`,
	f060, f061, f062, f063, f064, f065, f066, f067, f068, f069: i64 `model:"optional"`,
	f070, f071, f072, f073, f074, f075, f076, f077, f078, f079: i64 `model:"optional"`,
	f080, f081, f082, f083, f084, f085, f086, f087, f088, f089: i64 `model:"optional"`,
	f090, f091, f092, f093, f094, f095, f096, f097, f098, f099: i64 `model:"optional"`,
	f100, f101, f102, f103, f104, f105, f106, f107, f108, f109: i64 `model:"optional"`,
	f110, f111, f112, f113, f114, f115, f116, f117, f118, f119: i64 `model:"optional"`,
	f120, f121, f122, f123, f124, f125, f126, f127, f128, f129: i64 `model:"optional"`,
	f130, f131, f132, f133:                                      i64 `model:"optional"`,
	f134:                                                        Wide_Sub `model:"optional"`,
	set:                                                         model.Fields_Set,
}

@(test)
json_partial_wide_struct_window_overwrite_and_oom :: proc(t: ^testing.T) {
	testkit.deadline(t)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	// 1. >128-field struct: `res.complete` and embedded `Fields_Set` across high bit indices, plus early abandon.
	{
		mw, emw := model.compile(nil, Wide_135)
		defer model.destroy(&mw)
		testing.expect_value(t, emw, nil)

		out: Wide_135
		st: model.Partial_Stream(Wide_135)
		testing.expect_value(t, model.partial_init(&st, &mw, &out, allocator = alloc), nil)

		P1 :: `{"f000":1,"f133":2,"f134":{"x":3`
		r1 := json.partial_feed(&st, transmute([]u8)string(P1), from = 0, last = false)
		testing.expect_value(t, r1.status, model.Partial_Status.Partial)
		testing.expect(t, model.was_set(&mw, Wide_135, r1.complete, "f000"))
		testing.expect(t, model.was_set(&mw, Wide_135, r1.complete, "f133"))
		testing.expect(t, !model.was_set(&mw, Wide_135, r1.complete, "f134"))
		testing.expect(t, model.was_set(&mw, Wide_135, out.set, "f133"))
		testing.expect(t, !model.was_set(&mw, Wide_135, out.set, "f134"))

		P2 :: P1 + `}}`
		r2 := json.partial_feed(&st, transmute([]u8)string(P2), from = 0, last = true)
		testing.expect_value(t, r2.status, model.Partial_Status.Complete)
		testing.expect(t, model.was_set(&mw, Wide_135, r2.complete, "f134"))
		testing.expect(t, model.was_set(&mw, Wide_135, out.set, "f134"))
		testing.expect_value(t, out.f134.x, i64(3))

		// Feeding after `.Complete` returns `.Bad_Option`.
		r3 := json.partial_feed(&st, transmute([]u8)string(P2), from = 0, last = true)
		testing.expect_value(t, r3.status, model.Partial_Status.Error)

		model.destroy(&st)
		model.free_value(&out, type_info_of(Wide_135), alloc)

		// Abandon wide struct while paused with `out.set.wide` allocated -> zero leaks!
		out2: Wide_135
		st2: model.Partial_Stream(Wide_135)
		testing.expect_value(t, model.partial_init(&st2, &mw, &out2, allocator = alloc), nil)
		r_ab := json.partial_feed(&st2, transmute([]u8)string(P1), from = 0, last = false)
		testing.expect_value(t, r_ab.status, model.Partial_Status.Partial)
		model.destroy(&st2)
		model.free_value(&out2, type_info_of(Wide_135), alloc)

		// One-shot `json.load_partial` on wide struct: caller frees `res.complete` via `model.destroy`.
		out3: Wide_135
		r_one := json.load_partial(&mw, transmute([]u8)string(P1), &out3, allocator = alloc)
		testing.expect_value(t, r_one.status, model.Partial_Status.Partial)
		testing.expect(t, model.was_set(&mw, Wide_135, r_one.complete, "f133"))
		testing.expect(t, !model.was_set(&mw, Wide_135, r_one.complete, "f134"))
		model.destroy(&r_one.complete, alloc)
		model.free_value(&out3, type_info_of(Wide_135), alloc)
	}
	testing.expect_value(t, len(track.allocation_map), 0)

	// 2. Map with open `cur_key` across window overwrite (proves `cur_key` is cloned out of caller's buffer!).
	{
		Map_Host :: struct { m: map[string]i64 }
		mm, emm := model.compile(nil, Map_Host)
		defer model.destroy(&mm)
		testing.expect_value(t, emm, nil)

		full := `{"m":{"long_key_across_window":42}}`
		buf1 := make([]u8, 31, alloc)
		copy(buf1, full[:31]) // `{"m":{"long_key_across_window":`

		out: Map_Host
		st: model.Partial_Stream(Map_Host)
		testing.expect_value(t, model.partial_init(&st, &mm, &out, allocator = alloc), nil)

		r1 := json.partial_feed(&st, buf1, from = 0, last = false)
		testing.expect_value(t, r1.status, model.Partial_Status.Partial)
		testing.expect_value(t, len(out.m), 0)

		// Overwrite bytes BEFORE `r1.keep` (and move remaining bytes into a brand-new buffer!).
		keep := r1.keep
		rem := len(full) - int(keep)
		buf2 := make([]u8, rem, alloc)
		copy(buf2, full[keep:])
		mem.set(raw_data(buf1), 'X', len(buf1))
		delete(buf1, alloc)

		r2 := json.partial_feed(&st, buf2, from = keep, last = true)
		testing.expect_value(t, r2.status, model.Partial_Status.Complete)
		testing.expect_value(t, out.m["long_key_across_window"], i64(42))

		delete(buf2, alloc)
		model.destroy(&st)
		model.free_value(&out, type_info_of(Map_Host), alloc)
	}
	testing.expect_value(t, len(track.allocation_map), 0)

	// 3. `.First` duplicate policy (streaming) + `Piece_Gap` error handling.
	{
		Pair :: struct { a: i64, b: string `model:"optional"` }
		mp, emp := model.compile(nil, Pair)
		defer model.destroy(&mp)
		testing.expect_value(t, emp, nil)

		out: Pair
		st: model.Partial_Stream(Pair)
		testing.expect_value(t, model.partial_init(&st, &mp, &out, opts = {dups = .First}, allocator = alloc), nil)
		r1 := json.partial_feed(&st, transmute([]u8)string(`{"a":1,"a":2,"b":"hi"`), from = 0, last = false)
		testing.expect_value(t, r1.status, model.Partial_Status.Partial)
		testing.expect_value(t, out.a, i64(1))
		r2 := json.partial_feed(&st, transmute([]u8)string(`{"a":1,"a":2,"b":"hi"}`), from = 0, last = true)
		testing.expect_value(t, r2.status, model.Partial_Status.Complete)
		testing.expect_value(t, out.a, i64(1))
		testing.expect_value(t, out.b, "hi")
		model.destroy(&st)
		model.free_value(&out, type_info_of(Pair), alloc)

		// `Piece_Gap` when `from > keep` rolls back cleanly.
		out2: Pair
		st2: model.Partial_Stream(Pair)
		testing.expect_value(t, model.partial_init(&st2, &mp, &out2, allocator = alloc), nil)
		rg1 := json.partial_feed(&st2, transmute([]u8)string(`{"b":"allocated","a":1`), from = 0, last = false)
		testing.expect_value(t, rg1.status, model.Partial_Status.Partial)
		rg2 := json.partial_feed(&st2, transmute([]u8)string(`}`), from = rg1.keep + 5, last = true)
		testing.expect_value(t, rg2.status, model.Partial_Status.Error)
		_, is_gap := rg2.err.(tape.Error).(tape.Piece_Gap)
		testing.expectf(t, is_gap, "expected Piece_Gap, got %v", rg2.err)
		testing.expect_value(t, out2.b, "")
		model.destroy(&st2)
	}
	testing.expect_value(t, len(track.allocation_map), 0)

	// 4. Failing-allocator OOM sweep on streaming `partial_feed` (zero leaks at every failure point!).
	{
		Oom_Alloc :: struct { backing: runtime.Allocator, fail_at, count: int }
		oom_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, align: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) {
			a := (^Oom_Alloc)(data)
			if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
				if a.count >= a.fail_at { return nil, .Out_Of_Memory }
				a.count += 1
			}
			return a.backing.procedure(a.backing.data, mode, size, align, old_memory, old_size, loc)
		}

		reg_oom: model.Registry
		defer model.destroy(&reg_oom)
		llm_reply_registry(t, &reg_oom)
		m, cm := model.compile(&reg_oom, LLM_Reply)
		defer model.destroy(&m)
		testing.expect_value(t, cm, nil)

		src := transmute([]u8)string(`{"summary":"OOM test","done":true,"count":3,"items":[{"id":1,"title":"Alpha"},{"id":2,"title":"Beta"}],"scores":{"k":9}}`)
		for fail_at in 0 ..< 30 {
			fa := Oom_Alloc{backing = alloc, fail_at = fail_at}
			fail_a := runtime.Allocator{oom_proc, &fa}
			out: LLM_Reply
			st: model.Partial_Stream(LLM_Reply)
			if ierr := model.partial_init(&st, &m, &out, allocator = fail_a); ierr != nil {
				testing.expect_value(t, len(track.allocation_map), 0)
				continue
			}
			r1 := json.partial_feed(&st, src[:len(src) / 2], from = 0, last = false)
			if r1.status == .Partial {
				r2 := json.partial_feed(&st, src, from = 0, last = true)
				if r2.status == .Complete {
					model.destroy(&st)
					model.free_value(&out, type_info_of(LLM_Reply), alloc)
					testing.expect_value(t, len(track.allocation_map), 0)
					break
				}
				model.error_destroy(r2.err, alloc)
			} else {
				model.error_destroy(r1.err, alloc)
			}
			model.destroy(&st)
			testing.expect_value(t, len(track.allocation_map), 0)
		}
	}
}

@(test)
json_partial_edge_cases_cleanup_and_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	// 1. Maybe(Wide_135) and ^Wide_135 (>128 fields) streaming `{"f133":1}` must not leak `frames[1].seen.wide`.
	{
		mm, em := model.compile(nil, Maybe(Wide_135))
		defer model.destroy(&mm)
		testing.expect_value(t, em, nil)

		out_m: Maybe(Wide_135)
		st_m: model.Partial_Stream(Maybe(Wide_135))
		testing.expect_value(t, model.partial_init(&st_m, &mm, &out_m, allocator = alloc), nil)
		rm := json.partial_feed(&st_m, transmute([]u8)string(`{"f133":1}`), from = 0, last = true)
		testing.expect_value(t, rm.status, model.Partial_Status.Complete)
		vm, has_vm := out_m.?
		testing.expect(t, has_vm && vm.f133 == 1)
		model.destroy(&st_m)
		model.free_value(&out_m, type_info_of(Maybe(Wide_135)), alloc)

		mp, ep := model.compile(nil, ^Wide_135)
		defer model.destroy(&mp)
		testing.expect_value(t, ep, nil)

		out_p: ^Wide_135
		st_p: model.Partial_Stream(^Wide_135)
		testing.expect_value(t, model.partial_init(&st_p, &mp, &out_p, allocator = alloc), nil)
		rp := json.partial_feed(&st_p, transmute([]u8)string(`{"f133":1}`), from = 0, last = true)
		testing.expect_value(t, rp.status, model.Partial_Status.Complete)
		testing.expect(t, out_p != nil && out_p.f133 == 1)
		model.destroy(&st_p)
		model.free_value(&out_p, type_info_of(^Wide_135), alloc)
	}
	testing.expect_value(t, len(track.allocation_map), 0)

	// 2. Open `.Fixed_List` (`[dynamic; N]string`) rollback frees heap elements cleanly in all three repros.
	{
		FL2 :: struct { fl: [dynamic; 2]string }
		FL4 :: struct { fl: [dynamic; 4]string }
		FL_Map :: struct { m: map[string][dynamic; 4]string }

		m2, e2 := model.compile(nil, FL2); defer model.destroy(&m2); testing.expect_value(t, e2, nil)
		m4, e4 := model.compile(nil, FL4); defer model.destroy(&m4); testing.expect_value(t, e4, nil)
		mm, em := model.compile(nil, FL_Map); defer model.destroy(&mm); testing.expect_value(t, em, nil)

		// 2a. `.Too_Many` on `[dynamic; 2]string` (partial stream AND full `json.load`).
		{
			out: FL2
			st: model.Partial_Stream(FL2)
			testing.expect_value(t, model.partial_init(&st, &m2, &out, allocator = alloc), nil)
			r := json.partial_feed(&st, transmute([]u8)string(`{"fl":["alpha","beta","gamma"`), from = 0, last = false)
			defer model.error_destroy(r.err, alloc)
			testing.expect_value(t, r.status, model.Partial_Status.Error)
			me, is_me := r.err.(model.Model_Error)
			testing.expectf(t, is_me && me.kind == .Too_Many, "got %v", r.err)
			model.destroy(&st)

			out_full: FL2
			lerr := json.load(&m2, transmute([]u8)string(`{"fl":["alpha","beta","gamma"]}`), &out_full, allocator = alloc)
			defer model.error_destroy(lerr, alloc)
			testing.expect(t, lerr != nil)
		}
		// 2b. Multi-chunk truncation on `[dynamic; 4]string`.
		{
			out: FL4
			st: model.Partial_Stream(FL4)
			testing.expect_value(t, model.partial_init(&st, &m4, &out, allocator = alloc), nil)
			r1 := json.partial_feed(&st, transmute([]u8)string(`{"fl":["one","two"`), from = 0, last = false)
			testing.expect_value(t, r1.status, model.Partial_Status.Partial)
			testing.expect_value(t, len(out.fl), 2)
			r2 := json.partial_feed(&st, transmute([]u8)string(`{"fl":["one","two","three"`), from = 0, last = true)
			testing.expect_value(t, r2.status, model.Partial_Status.Error)
			testing.expect_value(t, len(out.fl), 0)
			model.destroy(&st)
		}
		// 2c. `map[string][dynamic; 4]string` error mid-entry (wrong kind inside fixed list inside map val_buf).
		{
			out: FL_Map
			st: model.Partial_Stream(FL_Map)
			testing.expect_value(t, model.partial_init(&st, &mm, &out, allocator = alloc), nil)
			r := json.partial_feed(&st, transmute([]u8)string(`{"m":{"ok":["x"],"bad":["y","z",123]}}`), from = 0, last = false)
			defer model.error_destroy(r.err, alloc)
			testing.expect_value(t, r.status, model.Partial_Status.Error)
			me, is_me := r.err.(model.Model_Error)
			testing.expectf(t, is_me && me.kind == .Wrong_Kind, "got %v", r.err)
			model.destroy(&st)
		}
	}
	testing.expect_value(t, len(track.allocation_map), 0)

	// 3. Heap-allocated `out` freed BEFORE `model.destroy(&st)` on a paused budgeted stream (no UAF under ASan).
	{
		Budget_Host :: struct {
			dyn: [dynamic]string `model:"optional"`,
			mp:  map[string]i64 `model:"optional"`,
		}
		mb, eb := model.compile(nil, Budget_Host)
		defer model.destroy(&mb)
		testing.expect_value(t, eb, nil)

		out := new(Budget_Host, alloc)
		st: model.Partial_Stream(Budget_Host)
		testing.expect_value(t, model.partial_init(&st, &mb, out, opts = {budget = {memory = 1 << 20}}, allocator = alloc), nil)
		r1 := json.partial_feed(&st, transmute([]u8)string(`{"mp":{"a":1},"dyn":["hi"`), from = 0, last = false)
		testing.expect_value(t, r1.status, model.Partial_Status.Partial)
		testing.expect_value(t, out.mp["a"], i64(1))
		testing.expect_value(t, len(out.dyn), 1)
		// Free `out` AND its heap block BEFORE destroying `st`!
		model.free_value(out, type_info_of(Budget_Host), alloc)
		free(out, alloc)
		model.destroy(&st)
	}
	testing.expect_value(t, len(track.allocation_map), 0)

	// 4. Struct capture map (`stury:",unknown"`) must NOT commit open/incomplete nested structs until closed.
	{
		Cap_Sub :: struct {
			req: i64,
			def: string,
		}
		Cap_Root :: struct {
			known: i64,
			extra: map[string]Cap_Sub `stury:",unknown"`,
		}
		reg: model.Registry
		defer model.destroy(&reg)
		testing.expect_value(t, model.register(&reg, Cap_Sub, "def", "okdef"), nil)
		mc, ec := model.compile(&reg, Cap_Root)
		defer model.destroy(&mc)
		testing.expect_value(t, ec, nil)

		P_OPEN :: `{"known":1,"done":{"req":5},"wip":{"req":6`
		P_FULL :: P_OPEN + `}}`

		// One-shot `json.load_partial`:
		{
			out: Cap_Root
			r := json.load_partial(&mc, transmute([]u8)string(P_OPEN), &out, allocator = alloc)
			defer model.free_value(&out, type_info_of(Cap_Root), alloc)
			testing.expect_value(t, r.status, model.Partial_Status.Partial)
			testing.expect_value(t, len(out.extra), 1)
			dv, has_d := out.extra["done"]
			testing.expect(t, has_d && dv.req == 5 && dv.def == "okdef")
			_, has_w := out.extra["wip"]
			testing.expect(t, !has_w)
		}
		// Streaming `Partial_Stream` (uses `.Cut` fallback because of capture map):
		{
			out: Cap_Root
			st: model.Partial_Stream(Cap_Root)
			testing.expect_value(t, model.partial_init(&st, &mc, &out, allocator = alloc), nil)
			r1 := json.partial_feed(&st, transmute([]u8)string(P_OPEN), from = 0, last = false)
			testing.expect_value(t, r1.status, model.Partial_Status.Partial)
			testing.expect_value(t, len(out.extra), 1)
			_, has_w := out.extra["wip"]
			testing.expect(t, !has_w)

			r2 := json.partial_feed(&st, transmute([]u8)string(P_FULL), from = 0, last = true)
			testing.expect_value(t, r2.status, model.Partial_Status.Complete)
			testing.expect_value(t, len(out.extra), 2)
			wv, has_w2 := out.extra["wip"]
			testing.expect(t, has_w2 && wv.req == 6 && wv.def == "okdef")
			model.destroy(&st)
			model.free_value(&out, type_info_of(Cap_Root), alloc)
		}
	}
	testing.expect_value(t, len(track.allocation_map), 0)

	// 5. Dangling duplicate keys under `.Refuse` in skipped unknown objects and pending tagged unions.
	{
		Circle :: struct { r: f64 }
		Rect :: struct { w, h: f64 }
		Shape :: union { Circle, Rect }
		Union_Host :: struct {
			shape: Shape `model:"optional"`,
			a:     i64 `model:"optional"`,
		}
		reg: model.Registry
		defer model.destroy(&reg)
		testing.expect_value(t, model.register(&reg, model.Union_Rule{type = Shape, mode = .Tag, tag = "kind"}), nil)
		mu, eu := model.compile(&reg, Union_Host)
		defer model.destroy(&mu)
		testing.expect_value(t, eu, nil)

		for bad in ([?]string{`{"unk":{"x":1,"x":`, `{"shape":{"r":3,"r":`}) {
			// One-shot `json.load_partial`:
			{
				out: Union_Host
				r := json.load_partial(&mu, transmute([]u8)bad, &out, allocator = alloc)
				defer model.error_destroy(r.err, alloc)
				testing.expect_value(t, r.status, model.Partial_Status.Error)
				me, is_me := r.err.(model.Model_Error)
				testing.expectf(t, is_me && me.kind == .Duplicate_Key, "load_partial %q: got %v", bad, r.err)
			}
			// Fallback `Partial_Stream`:
			{
				out: Union_Host
				st: model.Partial_Stream(Union_Host)
				testing.expect_value(t, model.partial_init(&st, &mu, &out, allocator = alloc), nil)
				r := json.partial_feed(&st, transmute([]u8)bad, from = 0, last = false)
				defer model.error_destroy(r.err, alloc)
				testing.expect_value(t, r.status, model.Partial_Status.Error)
				me, is_me := r.err.(model.Model_Error)
				testing.expectf(t, is_me && me.kind == .Duplicate_Key, "partial_feed %q: got %v", bad, r.err)
				model.destroy(&st)
			}
		}
	}
	testing.expect_value(t, len(track.allocation_map), 0)

	// 6. `load_partial_document` on a `.Cut` doc from `{"sub":{},"sub":` classifies closed `sub` as CLOSED (not open).
	{
		Sub_Req :: struct { req: i64 }
		Parent :: struct {
			sub: Sub_Req `model:"optional"`,
			set: model.Fields_Set,
		}
		mp, ep := model.compile(nil, Parent)
		defer model.destroy(&mp)
		testing.expect_value(t, ep, nil)

		// 6a. Closed empty `sub` missing required `req`, followed by dangling `"sub":` -> `.Missing_Field` under `.First`, `.Duplicate_Key` under `.Refuse`.
		{
			p := tape.Pieces{so_far = true, last = false, allocator = alloc}
			defer tape.destroy(&p)
			doc, berr := json.build(transmute([]u8)string(`{"sub":{},"sub":`), .Json, {pieces = &p}, alloc)
			defer tape.destroy(&doc)
			testing.expect_value(t, berr, nil)

			out_first: Parent
			rf := model.load_partial_document(&mp, &doc, p.open, &out_first, opts = {dups = .First}, allocator = alloc)
			defer model.error_destroy(rf.err, alloc)
			testing.expect_value(t, rf.status, model.Partial_Status.Error)
			mef, is_mef := rf.err.(model.Model_Error)
			testing.expectf(t, is_mef && mef.kind == .Missing_Field && mef.pointer == "/sub/req", "got %v", rf.err)

			out_ref: Parent
			rr := model.load_partial_document(&mp, &doc, p.open, &out_ref, opts = {dups = .Refuse}, allocator = alloc)
			defer model.error_destroy(rr.err, alloc)
			testing.expect_value(t, rr.status, model.Partial_Status.Error)
			mer, is_mer := rr.err.(model.Model_Error)
			testing.expectf(t, is_mer && mer.kind == .Duplicate_Key, "got %v", rr.err)
		}
		// 6b. Closed valid `sub` followed by dangling `"sub":` under `.First` -> `sub` IS complete in `res.complete`!
		{
			p := tape.Pieces{so_far = true, last = false, allocator = alloc}
			defer tape.destroy(&p)
			doc, berr := json.build(transmute([]u8)string(`{"sub":{"req":9},"sub":`), .Json, {pieces = &p}, alloc)
			defer tape.destroy(&doc)
			testing.expect_value(t, berr, nil)

			out: Parent
			r := model.load_partial_document(&mp, &doc, p.open, &out, opts = {dups = .First}, allocator = alloc)
			defer model.free_value(&out, type_info_of(Parent), alloc)
			testing.expect_value(t, r.status, model.Partial_Status.Partial)
			testing.expect_value(t, out.sub.req, i64(9))
			testing.expect(t, model.was_set(&mp, Parent, r.complete, "sub"))
			testing.expect(t, model.was_set(&mp, Parent, out.set, "sub"))
		}
	}
	testing.expect_value(t, len(track.allocation_map), 0)

	// 7. Paused `.Fixed_List` with heap `out` freed before `model.destroy(&st)` (no UAF write), plus
	//    `map[string][dynamic; 4]string` paused mid-entry and abandoned (both destroy orders, zero leaks).
	{
		FL4_Host :: struct {
			fl: [dynamic; 4]string,
		}
		mfl, efl := model.compile(nil, FL4_Host)
		defer model.destroy(&mfl)
		testing.expect_value(t, efl, nil)

		out := new(FL4_Host, alloc)
		st: model.Partial_Stream(FL4_Host)
		testing.expect_value(t, model.partial_init(&st, &mfl, out, allocator = alloc), nil)
		r := json.partial_feed(&st, transmute([]u8)string(`{"fl":["one","two"`), from = 0, last = false)
		testing.expect_value(t, r.status, model.Partial_Status.Partial)
		testing.expect_value(t, len(out.fl), 2)
		testing.expect_value(t, out.fl[0], "one")
		testing.expect_value(t, out.fl[1], "two")
		// Free heap `out` BEFORE destroying the paused stream: `stream_cleanup` must not touch `out`.
		model.free_value(out, type_info_of(FL4_Host), alloc)
		free(out, alloc)
		model.destroy(&st)
	}
	testing.expect_value(t, len(track.allocation_map), 0)

	{
		Map_FL4_Host :: struct {
			m: map[string][dynamic; 4]string,
		}
		mmf, emf := model.compile(nil, Map_FL4_Host)
		defer model.destroy(&mmf)
		testing.expect_value(t, emf, nil)

		// 7a. Abandon mid-entry, freeing heap `out` BEFORE `model.destroy(&st)`.
		{
			out := new(Map_FL4_Host, alloc)
			st: model.Partial_Stream(Map_FL4_Host)
			testing.expect_value(t, model.partial_init(&st, &mmf, out, allocator = alloc), nil)
			r := json.partial_feed(&st, transmute([]u8)string(`{"m":{"k":["one","two"`), from = 0, last = false)
			testing.expect_value(t, r.status, model.Partial_Status.Partial)
			testing.expect_value(t, len(out.m), 0)
			model.free_value(out, type_info_of(Map_FL4_Host), alloc)
			free(out, alloc)
			model.destroy(&st)
		}
		// 7b. Abandon mid-entry, destroying `st` BEFORE freeing `out`.
		{
			out := new(Map_FL4_Host, alloc)
			st: model.Partial_Stream(Map_FL4_Host)
			testing.expect_value(t, model.partial_init(&st, &mmf, out, allocator = alloc), nil)
			r := json.partial_feed(&st, transmute([]u8)string(`{"m":{"k":["one","two"`), from = 0, last = false)
			testing.expect_value(t, r.status, model.Partial_Status.Partial)
			testing.expect_value(t, len(out.m), 0)
			model.destroy(&st)
			model.free_value(out, type_info_of(Map_FL4_Host), alloc)
			free(out, alloc)
		}
	}
	testing.expect_value(t, len(track.allocation_map), 0)

	// 8. Errors inside `.Custom` carrier (both non-scalar `loader_fail` and scalar `Scalar_Env` errors)
	//    must not leak `l.first` strings on `l.out` or custom `opts.scratch`.
	{
		Carrier :: struct { inner: i64 }
		Wrapped :: struct { v: i64 }
		Custom_Host :: struct { custom: Wrapped }

		reg: model.Registry
		defer model.destroy(&reg)
		testing.expect_value(t, model.register(&reg, model.Custom(Wrapped, Carrier){
			from = proc(c: ^Carrier, out: ^Wrapped, _: runtime.Allocator) -> model.Error_Kind {
				out.v = c.inner * 2
				return .None
			},
			to = proc(v: ^Wrapped, _: runtime.Allocator) -> (Carrier, model.Error_Kind) {
				return {inner = v.v / 2}, .None
			},
		}), nil)
		mc, ec := model.compile(&reg, Custom_Host)
		defer model.destroy(&mc)
		testing.expect_value(t, ec, nil)

		Case :: struct { src: string, kind: model.Error_Kind, ptr: string }
		cases := [?]Case{
			{`{"custom": 123}`, .Wrong_Kind, "/custom"},
			{`{"custom": {}}`, .Missing_Field, "/custom/inner"},
			{`{"custom": {"inner": "bad"}}`, .Wrong_Kind, "/custom/inner"},
		}
		for cs in cases {
			// Default arena scratch:
			{
				out: Custom_Host
				err := json.load(&mc, transmute([]u8)cs.src, &out, allocator = alloc)
				defer model.error_destroy(err, alloc)
				me, is_me := err.(model.Model_Error)
				testing.expectf(t, is_me && me.kind == cs.kind && me.pointer == cs.ptr, "load %q: got %v", cs.src, err)
			}
			{
				out: Custom_Host
				r := json.load_partial(&mc, transmute([]u8)cs.src, &out, allocator = alloc)
				defer model.error_destroy(r.err, alloc)
				testing.expect_value(t, r.status, model.Partial_Status.Error)
				me, is_me := r.err.(model.Model_Error)
				testing.expectf(t, is_me && me.kind == cs.kind && me.pointer == cs.ptr, "load_partial %q: got %v", cs.src, r.err)
			}
			// Custom tracking scratch allocator (verifies scratch-side error strings are also freed on clone):
			{
				strack: mem.Tracking_Allocator
				mem.tracking_allocator_init(&strack, context.allocator)
				defer mem.tracking_allocator_destroy(&strack)
				salloc := mem.tracking_allocator(&strack)

				out: Custom_Host
				err := json.load(&mc, transmute([]u8)cs.src, &out, opts = {scratch = salloc}, allocator = alloc)
				defer model.error_destroy(err, alloc)
				me, is_me := err.(model.Model_Error)
				testing.expectf(t, is_me && me.kind == cs.kind && me.pointer == cs.ptr, "load(scratch) %q: got %v", cs.src, err)
				testing.expect_value(t, len(strack.allocation_map), 0)
			}
		}
	}
	testing.expect_value(t, len(track.allocation_map), 0)
}
