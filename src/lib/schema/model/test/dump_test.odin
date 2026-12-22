// Dumps: options, keys of every origin, defaults, cycles and stream round trips.
package model_test

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/schema/model"
import "stury:lib/schema/rules"
import "stury:testkit/util"

@(test)
defaults_constants_conversions_factories_and_isolation :: proc(t: ^testing.T) {
	util.deadline(t)
	Counter :: struct {
		count: i32,
		ratio: f64,
		nick:  Maybe(string),
		name:  string,
		small: u8,
		tags:  []string,
		id:    int,
		set:   model.Fields_Set,
	}

	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Counter, "count", 5), nil)
	testing.expect_value(t, model.register(&reg, Counter, "ratio", 1), nil)
	testing.expect_value(t, model.register(&reg, Counter, "nick", "x"), nil)
	testing.expect_value(t, model.register(&reg, Counter, "small", 200), nil)
	testing.expect_value(t, model.register(&reg, Counter, "tags", []string{"new"}), nil)
	testing.expect_value(t, model.register(&reg, Counter, "id", proc(allocator: runtime.Allocator) -> int {
		return 42
	}), runtime.Allocator_Error.None)

	// Invalid defaults refused at registration.
	for bad_err in ([?]model.Error{
		model.register(&reg, Counter, "small", 300),
		model.register(&reg, Counter, "count", 1.5),
		model.register(&reg, Counter, "name", 5),
	}) {
		me, ok := bad_err.(model.Model_Error)
		testing.expect(t, ok && me.kind == .Wrong_Kind)
	}

	m, cerr := model.compile(&reg, Counter)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)

	c1, c2: Counter
	defer model.free_value(&c1, type_info_of(Counter), a)
	defer model.free_value(&c2, type_info_of(Counter), a)

	testing.expect_value(t, both_load(t, &m, `{"name": "ada"}`, &c1, allocator = a), nil)
	testing.expect(t, c1.count == 5 && c1.ratio == 1 && c1.nick.? == "x" && c1.small == 200 && c1.id == 42)
	testing.expect(t, len(c1.tags) == 1 && c1.tags[0] == "new")
	testing.expect(t, model.was_set(&m, Counter, c1.set, "name") && !model.was_set(&m, Counter, c1.set, "count"))

	testing.expect_value(t, both_load(t, &m, `{"name": "bob"}`, &c2, allocator = a), nil)
	testing.expect(t, raw_data(c1.tags) != raw_data(c2.tags))
	testing.expect_value(t, c2.tags[0], "new")
}

@(test)
dump_options_and_stream_round_trip :: proc(t: ^testing.T) {
	util.deadline(t)
	Note :: struct {
		id:    i64 `model:"read_only"`,
		title: string `model:"len>=2"`,
		body:  Maybe(string) `model:"optional"`,
		level: int,
		pass:  string `model:"write_only,optional"`,
		set:   model.Fields_Set,
	}

	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Note, "level", 5), nil)

	m, cerr := model.compile(&reg, Note)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	n: Note
	defer model.free_value(&n, type_info_of(Note), context.allocator)
	testing.expect_value(t, both_load(t, &m, `{"title":"hi","pass":"secret"}`, &n), nil)
	n.id = 7

	d_all, e1 := dumped(&m, &n)
	testing.expect_value(t, e1, nil)
	testing.expect_value(t, d_all, `{"id":7,"title":"hi","body":null,"level":5}`)

	d_none, e2 := dumped(&m, &n, {exclude_none = true})
	testing.expect_value(t, e2, nil)
	testing.expect_value(t, d_none, `{"id":7,"title":"hi","level":5}`)

	d_def, e3 := dumped(&m, &n, {exclude_defaults = true})
	testing.expect_value(t, e3, nil)
	testing.expect_value(t, d_def, `{"id":7,"title":"hi"}`)

	// `dump_out` spells the document through the format's writer, and `dump_to_out` writes the same bytes.
	bytes, e4 := model.dump_out(&m, &n, 0, core_write_mock_out, {exclude_none = true})
	defer delete(bytes)
	testing.expect_value(t, e4, nil)
	testing.expect_value(t, string(bytes), d_none)

	b2 := strings.builder_make()
	defer strings.builder_destroy(&b2)
	serr2 := model.dump_to_out(strings.to_writer(&b2), &m, &n, 0, core_write_mock_out, {exclude_none = true})
	testing.expect_value(t, serr2, nil)
	testing.expect_value(t, strings.to_string(b2), d_none)

	// `dump_out` with `check = true` refuses an invalid value as `.Check_Failed` and writes nothing.
	bad := Note{title = "a"}
	sink: model.Sink
	defer model.destroy(&sink)
	d_bad, bad_err := model.dump_out(&m, &bad, 0, core_write_mock_out, {check = true}, sink = &sink)
	testing.expect(t, d_bad == nil)
	me, ok := bad_err.(model.Model_Error)
	testing.expect(t, ok && me.kind == .Check_Failed && me.want.text == "too_short")
	testing.expect_value(t, len(sink.entries), 1)

	// Nested null wrappers (`Maybe(^int)` holding nil, `^^int` to nil, `Maybe(Number_Text{})`) omit under `omitunset`.
	Wrap_Null :: struct {
		mp: Maybe(^int) `stury:",omitunset"`,
		pp: ^^int `stury:",omitunset"`,
		mn: Maybe(model.Number_Text) `stury:",omitunset"`,
		k:  int,
	}
	mw, mw_err := model.compile(nil, Wrap_Null); defer model.destroy(&mw)
	testing.expect_value(t, mw_err, nil)
	nil_p: ^int = nil
	wv := Wrap_Null{mp = nil_p, pp = &nil_p, mn = model.Number_Text{}, k = 1}
	wt, we := dumped(&mw, &wv)
	testing.expect_value(t, we, nil)
	testing.expect_value(t, wt, `{"k":1}`)
}

@(test)
dump_cycle_depth_sink_and_nested_capture_pointer :: proc(t: ^testing.T) {
	util.deadline(t)

	// A cyclic pointer stops cleanly at `tape.DEFAULT_DEPTH` (`Exceeded{kind = .Depth}`).
	Cycle :: struct { next: ^Cycle `model:"optional"` }
	mc, cerr := model.compile(nil, Cycle)
	defer model.destroy(&mc)
	testing.expect_value(t, cerr, nil)
	cyc: Cycle
	cyc.next = &cyc
	_, cderr := model.dump_document(&mc, &cyc)
	te1, is_te1 := cderr.(tape.Error)
	exc1, is_exc1 := te1.(tape.Exceeded)
	testing.expect(t, is_te1 && is_exc1 && exc1.kind == .Depth)

	Child_Cap :: struct {
		k:     i32,
		extra: map[string]i32 `stury:",unknown"`,
	}
	Child_Nan :: struct { f: f64 }
	Parent :: struct {
		child: Child_Cap `model:"optional"`,
		items: []Child_Cap `model:"optional"`,
		nan_c: Child_Nan `model:"optional"`,
	}
	mp, mperr := model.compile(nil, Parent)
	defer model.destroy(&mp)
	testing.expect_value(t, mperr, nil)

	ex := make(map[string]i32); defer delete(ex); ex["k"] = 99
	// A nested capture's duplicate key is reported under its struct field `"/child/k"`.
	p1 := Parent{child = {k = 1, extra = ex}}
	s1: model.Sink; defer model.destroy(&s1)
	doc1, de1 := model.dump_document(&mp, &p1, {}, &s1)
	defer tape.destroy(&doc1)
	me1, _ := de1.(model.Model_Error)
	testing.expect(t, de1 != nil && me1.pointer == "/child/k" && len(s1.entries) == 1 && s1.entries[0].kind == .Duplicate_Key && s1.entries[0].pointer == "/child/k")

	// Under a slice element `"/items/1/k"`.
	p2 := Parent{items = []Child_Cap{{k = 1}, {k = 2, extra = ex}}}
	s2: model.Sink; defer model.destroy(&s2)
	_, de2 := model.dump_document(&mp, &p2, {}, &s2)
	me2, _ := de2.(model.Model_Error)
	testing.expect(t, de2 != nil && me2.pointer == "/items/1/k" && len(s2.entries) == 1 && s2.entries[0].pointer == "/items/1/k")

	// Nested non-finite numbers (NaN, +Inf) are reported to the sink.
	for bad in ([]f64{math.nan_f64(), math.inf_f64(1)}) {
		pb := Parent{nan_c = {f = bad}}
		sb: model.Sink; defer model.destroy(&sb)
		_, deb := model.dump_document(&mp, &pb, {}, &sb)
		meb, is_meb := deb.(model.Model_Error)
		testing.expect(t, is_meb && meb.kind == .Non_Finite && len(sb.entries) == 1 && sb.entries[0].kind == .Non_Finite && sb.entries[0].pointer == "/nan_c/f")
	}

	// BUG1: deeply nested `rules.Value` stops at `DUMP_DEPTH_LIMIT`.
	deep_arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&deep_arena); defer mem.dynamic_arena_destroy(&deep_arena)
	da := mem.dynamic_arena_allocator(&deep_arena)
	cur_v := rules.Value(i64(1))
	for _ in 0 ..< tape.DEFAULT_DEPTH + 5 {
		arr := make([]rules.Value, 1, da); arr[0] = cur_v; cur_v = rules.Value(arr)
	}
	mv, _ := model.compile(nil, rules.Value); defer model.destroy(&mv)
	_, dverr := dump_counted(&mv, &cur_v)
	te_v, is_tev := dverr.(tape.Error); exc_v, is_excv := te_v.(tape.Exceeded)
	testing.expect(t, is_tev && is_excv && exc_v.kind == .Depth)

	// BUG2: `rels: u8` wraparound in recursive `Custom(RNode, ^RNode)` stops at `.Depth` with 0 leaks.
	RNode :: struct { next: ^RNode }
	r_from :: proc(c: ^^RNode, out: ^RNode, a: runtime.Allocator) -> model.Error_Kind { out^ = {next = c^}; return .None }
	r_to :: proc(v: ^RNode, a: runtime.Allocator) -> (^RNode, model.Error_Kind) { return v.next, .None }
	rreg: model.Registry; defer model.destroy(&rreg)
	testing.expect_value(t, model.register(&rreg, model.Custom(RNode, ^RNode){from = r_from, to = r_to}), nil)
	mrn, _ := model.compile(&rreg, RNode); defer model.destroy(&mrn)
	rn: RNode; rn.next = &rn
	rt: mem.Tracking_Allocator; mem.tracking_allocator_init(&rt, context.allocator); defer mem.tracking_allocator_destroy(&rt)
	_, rnerr := dump_counted(&mrn, &rn, allocator = mem.tracking_allocator(&rt))
	te_r, is_ter := rnerr.(tape.Error); exc_r, is_excr := te_r.(tape.Exceeded)
	testing.expect(t, is_ter && is_excr && exc_r.kind == .Depth && len(rt.allocation_map) == 0)

	// BUG4: `dump_fail` preserves `.Secret` on both `Model_Error` and `Sink` entries.
	Sec_Nan :: struct { f: f64 `model:"secret"` }
	msn, _ := model.compile(nil, Sec_Nan); defer model.destroy(&msn)
	snv := Sec_Nan{f = math.nan_f64()}
	ss: model.Sink; defer model.destroy(&ss)
	_, serr := dump_counted(&msn, &snv, sink = &ss)
	mes, is_mes := serr.(model.Model_Error)
	testing.expect(t, is_mes && mes.secret && len(ss.entries) == 1 && ss.entries[0].secret)

	// BUG6: corrupt high-bit union tag (64-bit and wasm32) returns `.No_Arm`, never `null`.
	Bad_U :: union { i64, string }
	mu, _ := model.compile(nil, Bad_U); defer model.destroy(&mu)
	ti_u := runtime.type_info_base(type_info_of(Bad_U)).variant.(^runtime.Type_Info_Union)
	for bad_tag in ([]u64{u64(1) << 63, u64(1) << 32}) {
		uv: Bad_U; (^u64)(uintptr(&uv) + ti_u.tag_offset)^ = bad_tag
		_, uerr := dump_counted(&mu, &uv)
		meu, is_meu := uerr.(model.Model_Error)
		testing.expect(t, is_meu && meu.kind == .No_Arm)
	}
}

@(private = "file")
Long_Tag_Arm :: struct {
	v: i32,
}

@(private = "file")
Long_Tag_Other :: struct {
	w: string,
}

@(private = "file")
Long_Tag_Union :: union {
	Long_Tag_Arm,
	Long_Tag_Other,
}

@(private = "file")
Dump_Key_Rec :: struct {
	pad:    string,
	cafe:   i32 `stury:"café_123456789012345678"`,
	scores: map[string]i32,
	u:      Long_Tag_Union,
	val:    rules.Value `model:"optional"`,
	extra:  map[string]i32 `stury:",unknown"`,
}

// A document dump spells a struct key with non-ASCII bytes, a map key, a capture key, a union tag key and a `rules.Value` key.
@(test)
model_dump_keys_of_every_origin :: proc(t: ^testing.T) {
	util.deadline(t)
	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, model.Union_Rule{type = Long_Tag_Union, mode = .Tag, tag = "long_union_tag_key_24chr"}), nil)

	m, cerr := model.compile(&reg, Dump_Key_Rec)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	scores := make(map[string]i32)
	defer delete(scores)
	scores["k16_123456789012"] = 1
	scores["k24_12345678901234567890"] = 2
	scores["k32_1234567890123456789012345678"] = 3

	extra := make(map[string]i32)
	defer delete(extra)
	extra["cap_key_20_123456789"] = 10
	extra["cap_key_32_123456789012345678901"] = 20

	val_members := []rules.Member_Value{
		{key = "val_key_16_12345", value = i64(1)},
		{key = "val_key_28_12345678901234567", value = i64(2)},
		{key = "val_key_32_123456789012345678901", value = i64(3)},
	}

	rec := Dump_Key_Rec{
		pad    = "abcd",
		cafe   = 7,
		scores = scores,
		u      = Long_Tag_Arm{v = 9},
		val    = rules.Value(val_members),
		extra  = extra,
	}
	text, err := dumped(&m, &rec)
	testing.expect_value(t, err, nil)
	for want in ([]string{
		`"café_123456789012345678":7`,
		`"k16_123456789012":1`,
		`"k24_12345678901234567890":2`,
		`"k32_1234567890123456789012345678":3`,
		`"long_union_tag_key_24chr":"Long_Tag_Arm"`,
		`"val_key_16_12345":1`,
		`"val_key_28_12345678901234567":2`,
		`"val_key_32_123456789012345678901":3`,
		`"cap_key_20_123456789":10`,
		`"cap_key_32_123456789012345678901":20`,
	}) {
		if !strings.contains(text, want) {
			testing.expectf(t, false, "%s missing in %s", want, text)
			return
		}
	}
}

@(test)
dump_check_turns_refused_value_into_check_failed_and_propagates_oom :: proc(t: ^testing.T) {
	util.deadline(t)
	Short :: struct { name: string `model:"len>=3"` }
	m, cerr := model.compile(nil, Short)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	v := Short{name = "n"}
	_, err := dumped(&m, &v, {check = true})
	defer model.error_destroy(err)
	me, ok := err.(model.Model_Error)
	testing.expect(t, ok && me.kind == .Check_Failed && me.want.text == "too_short")

	f := util.Failing{backing = runtime.heap_allocator(), fail_at = 0}
	_, oerr := dumped(&m, &v, {check = true}, allocator = util.failing_allocator(&f))
	defer model.error_destroy(oerr)
	_, is_oom := oerr.(runtime.Allocator_Error)
	testing.expect(t, is_oom)
}

@(test)
compile_and_dump_document_free_all_plan_and_scratch_memory :: proc(t: ^testing.T) {
	util.deadline(t)
	Rec :: struct {
		a:      string,
		b:      i64 `model:"optional"`,
		hidden: string `model:"write_only,optional"`,
		secret: string `model:"secret"`,
		empty:  string `stury:",omitempty"`,
		set:    model.Fields_Set,
	}

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)

	{
		reg: model.Registry
		defer model.destroy(&reg)
		testing.expect_value(t, model.register(&reg, Rec, "b", 7), nil)

		m, cerr := model.compile(&reg, Rec, allocator = a)
		defer model.destroy(&m)
		testing.expect_value(t, cerr, nil)

		v := Rec{a = "ok", b = 7, hidden = "no", secret = "shh"}
		for dopts in ([]model.Dump_Opts{{}, {exclude_defaults = true}, {exclude_unset = true}, {redact = true}}) {
			doc, derr := model.dump_document(&m, &v, dopts, nil, a)
			testing.expect_value(t, derr, nil)
			tape.destroy(&doc)
		}
	}
	testing.expect_value(t, len(track.allocation_map), 0)
}

@(private = "file")
COUNT_MOCK_SLOP :: 256

@(private = "file")
cm_put_raw_number :: proc(w: ^write.Fast_Out, buf, p, limit: [^]u8, text: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	w.out.cursor = int(intrinsics.ptr_sub(p, buf))
	write.put(&w.out, transmute([]u8)text)
	nb, np, nl := write.fast_buf_state(w, slop)
	return nb, np, nl, true
}

@(private = "file")
cm_put_str_inline :: #force_inline proc "contextless" (p: [^]u8, s: string) -> int #no_bounds_check {
	if len(s) > 32 { return 0 }
	p[0] = '"'
	if len(s) > 0 { copy(p[1:1 + len(s)], s) }
	p[1 + len(s)] = '"'
	return len(s) + 2
}

@(private = "file")
cm_put_str_sync :: proc(w: ^write.Fast_Out, buf, p, limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	w.out.cursor = int(intrinsics.ptr_sub(p, buf))
	write.put_byte(&w.out, '"')
	write.put(&w.out, transmute([]u8)s)
	write.put_byte(&w.out, '"')
	nb, np, nl := write.fast_buf_state(w, slop)
	return nb, np, nl, true
}

// Writes `O<count>{` / `A<count>[` (or `O0{}` / `A0[]` when `empty == true`).
@(private = "file")
cm_open :: #force_inline proc "contextless" (p: [^]u8, is_obj: bool, count: u64, empty: bool) -> ([^]u8, u32) #no_bounds_check {
	p[0] = 'O' if is_obj else 'A'
	n := 1 + spell.put_u64(p[1:], count)
	if empty {
		p[n] = '{' if is_obj else '['
		p[n + 1] = '}' if is_obj else ']'
		return p[n + 2:], 0
	}
	p[n] = '{' if is_obj else '['
	return p[n + 1:], 0
}

@(private = "file")
cm_close :: proc(w: ^write.Fast_Out, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	_, _ = aux, depth
	buf, p, limit := buf, p, limit
	if uintptr(p) > uintptr(limit) {
		buf, p, limit = write.fast_grow(w, buf, p, COUNT_MOCK_SLOP, COUNT_MOCK_SLOP)
	}
	p[0] = '}' if is_obj else ']'
	return buf, p[1:], limit
}

@(private = "file")
cm_sep :: proc(w: ^write.Fast_Out, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	_ = depth
	p := p
	if aux^ != 0 {
		p[0] = ','
		p = p[1:]
	}
	aux^ = 1
	return buf, p, limit, false
}

@(private = "file")
cm_noop_fast :: proc(w: ^write.Fast_Out, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8) {
	_, _, _, _, _ = w, aux, depth, src, size
	return buf, p, limit
}

@(private = "file")
cm_member_key :: proc(w: ^write.Fast_Out, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	_ = depth
	buf, p, limit := buf, p, limit
	if aux^ != 0 {
		p[0] = ','
		p = p[1:]
	}
	aux^ = 1
	if wrote := cm_put_str_inline(p, name); wrote > 0 {
		p = p[wrote:]
	} else {
		ok: bool
		buf, p, limit, ok = cm_put_str_sync(w, buf, p, limit, name, COUNT_MOCK_SLOP)
		if !ok { return buf, p, limit, false }
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = write.fast_grow(w, buf, p, COUNT_MOCK_SLOP, COUNT_MOCK_SLOP)
		}
	}
	p[0] = ':'
	return buf, p[1:], limit, true
}

@(private = "file")
dump_counted :: proc(m: ^model.Model($T), v: ^T, opts := model.Dump_Opts{}, allocator := context.allocator, sink: ^model.Sink = nil) -> (string, model.Error) {
	w: write.Fast_Out
	oom_buf: [COUNT_MOCK_SLOP]u8 = ---
	if _, oerr := write.fast_start(&w, &oom_buf[0], allocator, {}); oerr != nil {
		return "", oerr
	}
	err_slot: model.Error
	ok := model.dump_direct_raw(
		model.model_view(m), rawptr(v), opts, sink, allocator, &w, &err_slot,
		COUNT_MOCK_SLOP, .None, true, true,
		write.fast_buf_state, write.fast_sync_cursor, write.fast_grow, write.fast_has_err,
		write.fast_put_null, write.fast_put_bool, write.fast_put_i64, write.fast_put_u64, model.dump_put_f64, model.dump_put_f32, cm_put_raw_number,
		cm_put_str_inline, cm_put_str_sync,
		cm_open, cm_close, cm_sep, cm_noop_fast, cm_member_key,
	)
	if !ok {
		write.fast_drop(&w)
		return "", err_slot
	}
	bytes, ferr := write.fast_finish(&w)
	if ferr != nil {
		return "", ferr
	}
	return string(bytes), nil
}

@(test)
dump_direct_needs_count_exact_counts :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	// 1. Plain struct + empty root struct + list-of-structs frame reuse (mixed empty & non-empty).
	Empty_Struct :: struct {}
	me, me_err := model.compile(nil, Empty_Struct)
	defer model.destroy(&me)
	testing.expect_value(t, me_err, nil)
	ev := Empty_Struct{}
	es, es_err := dump_counted(&me, &ev)
	defer delete(es)
	testing.expect_value(t, es_err, nil)
	testing.expect_value(t, es, `O0{}`)

	Item :: struct {
		a: string `stury:",omitempty"`,
		b: Maybe(i64) `stury:",omitunset"`,
	}
	List_Wrap :: struct {
		items: []Item,
		nums:  []i64,
		empty: []i64,
	}
	ml, ml_err := model.compile(nil, List_Wrap)
	defer model.destroy(&ml)
	testing.expect_value(t, ml_err, nil)
	lv := List_Wrap{
		items = {{a = "x", b = 1}, {}, {a = "y"}, {}},
		nums  = {10, 20, 30},
	}
	ls, ls_err := dump_counted(&ml, &lv)
	defer delete(ls)
	testing.expect_value(t, ls_err, nil)
	testing.expect_value(t, ls, `O3{"items":A4[O2{"a":"x","b":1},O0{},O1{"a":"y"},O0{}],"nums":A3[10,20,30],"empty":A0[]}`)

	// 2. Omit options (`exclude_unset`, `exclude_none`, `exclude_defaults`, `write_only`), capture map, and tagged union.
	Arm_Empty :: struct {
		opt: string `stury:",omitempty" model:"optional"`,
	}
	Arm_Full :: struct {
		x: i64,
		y: i64,
	}
	Tag_U :: union { Arm_Empty, Arm_Full }
	Rich :: struct {
		id:     i64 `model:"read_only"`,
		title:  string,
		note:   Maybe(string) `model:"optional"`,
		level:  i64,
		hidden: string `model:"write_only,optional"`,
		u:      Tag_U `model:"optional"`,
		extra:  map[string]i64 `stury:",unknown"`,
		set:    model.Fields_Set,
	}
	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Rich, "level", i64(5)), nil)
	testing.expect_value(t, model.register(&reg, model.Union_Rule{type = Tag_U, mode = .Tag, tag = "kind"}), nil)

	mr, mr_err := model.compile(&reg, Rich)
	defer model.destroy(&mr)
	testing.expect_value(t, mr_err, nil)

	cap_map := make(map[string]i64, 2, alloc)
	defer delete(cap_map)
	cap_map["z1"] = 11
	cap_map["z2"] = 22

	r: Rich
	defer {
		r.extra = nil
		model.free_value(&r, type_info_of(Rich), alloc)
	}
	testing.expect_value(t, both_load(t, &mr, `{"title":"hi","u":{"kind":"Arm_Empty"}}`, &r), nil)
	r.id = 7
	r.extra = cap_map

	rs_all, r_e1 := dump_counted(&mr, &r)
	defer delete(rs_all)
	testing.expect_value(t, r_e1, nil)
	testing.expect_value(t, rs_all, `O7{"id":7,"title":"hi","note":null,"level":5,"u":O1{"kind":"Arm_Empty"},"z1":11,"z2":22}`)

	rs_none, r_e2 := dump_counted(&mr, &r, {exclude_none = true})
	defer delete(rs_none)
	testing.expect_value(t, r_e2, nil)
	testing.expect_value(t, rs_none, `O6{"id":7,"title":"hi","level":5,"u":O1{"kind":"Arm_Empty"},"z1":11,"z2":22}`)

	rs_unset, r_e3 := dump_counted(&mr, &r, {exclude_unset = true})
	defer delete(rs_unset)
	testing.expect_value(t, r_e3, nil)
	testing.expect_value(t, rs_unset, `O5{"id":7,"title":"hi","u":O1{"kind":"Arm_Empty"},"z1":11,"z2":22}`)

	rs_def, r_e4 := dump_counted(&mr, &r, {exclude_defaults = true})
	defer delete(rs_def)
	testing.expect_value(t, r_e4, nil)
	testing.expect_value(t, rs_def, `O5{"id":7,"title":"hi","u":O1{"kind":"Arm_Empty"},"z1":11,"z2":22}`)

	// Arm_Full has 2 fields + 1 discriminator tag = 3.
	r.u = Arm_Full{x = 1, y = 2}
	rs_full, r_e5 := dump_counted(&mr, &r, {exclude_defaults = true})
	defer delete(rs_full)
	testing.expect_value(t, r_e5, nil)
	testing.expect_value(t, rs_full, `O5{"id":7,"title":"hi","u":O3{"kind":"Arm_Full","x":1,"y":2},"z1":11,"z2":22}`)

	// 3. Maps, bit_sets (empty & sparse enum with stray bit), and `rules.Value` (arrays, objects, `Node_Ref`).
	Flag :: enum u8 { A = 0, C = 2, E = 4 }
	Flag_Set :: bit_set[Flag; u8]
	Complex :: struct {
		m_empty: map[string]i64,
		m_full:  map[string]i64,
		bs0:     Flag_Set,
		bs1:     Flag_Set,
		rv:      rules.Value,
		nr:      rules.Value,
	}
	mc, mc_err := model.compile(nil, Complex)
	defer model.destroy(&mc)
	testing.expect_value(t, mc_err, nil)

	m_full := make(map[string]i64, 2, alloc)
	defer delete(m_full)
	m_full["b"] = 2
	m_full["a"] = 1

	// Build a tape.Document for `rules.Node_Ref`.
	Inner_Ref :: struct { k: i64, arr: []i64, empty_arr: []i64 }
	mir, _ := model.compile(nil, Inner_Ref)
	defer model.destroy(&mir)
	irv := Inner_Ref{k = 42, arr = {1, 2}}
	ref_doc, ref_err := model.dump_document(&mir, &irv)
	defer tape.destroy(&ref_doc)
	testing.expect_value(t, ref_err, nil)

	// Set valid bits A (0) and E (4), plus stray invalid bit 1 (0x02) -> must count only 2!
	stray_bs := transmute(Flag_Set)u8((1 << 0) | (1 << 1) | (1 << 4))
	rv_arr := []rules.Value{rules.Value(i64(1)), rules.Value([]rules.Value{}), rules.Value([]rules.Member_Value{{key = "k", value = rules.Value(true)}})}
	rv_obj := []rules.Member_Value{
		{key = "arr", value = rules.Value(rv_arr)},
		{key = "empty", value = rules.Value([]rules.Member_Value{})},
	}
	cv := Complex{
		m_full = m_full,
		bs1    = stray_bs,
		rv     = rules.Value(rv_obj),
		nr     = rules.Value(rules.Node_Ref{doc = &ref_doc, node = tape.ROOT}),
	}
	cs, cs_err := dump_counted(&mc, &cv)
	defer delete(cs)
	testing.expect_value(t, cs_err, nil)
	testing.expect_value(
		t, cs,
		`O6{"m_empty":O0{},"m_full":O2{"a":1,"b":2},"bs0":A0[],"bs1":A2["A","E"],"rv":O2{"arr":A3[1,A0[],O1{"k":true}],"empty":O0{}},"nr":O3{"k":42,"arr":A2[1,2],"empty_arr":A0[]}}`,
	)

	// BUG5: bit_set wider than 128 bits emits bits >= 128 without truncation.
	Big :: enum u16 { e0 = 0, e130 = 130 }
	mb, _ := model.compile(nil, bit_set[Big; [4]u64]); defer model.destroy(&mb)
	big_bs := bit_set[Big; [4]u64]{.e0, .e130}
	bs_s, bs_err := dump_counted(&mb, &big_bs); defer delete(bs_s)
	testing.expect_value(t, bs_err, nil)
	testing.expect_value(t, bs_s, `A2["e0","e130"]`)
}

@(test)
map_enum_keys_respect_enum_info :: proc(t: ^testing.T) {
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
dump_exclude_defaults_oom_no_leak :: proc(t: ^testing.T) {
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
	for sticky in ([]bool{true, false}) {
		for budget_allocs in 0 ..< 25 {
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			defer mem.tracking_allocator_destroy(&track)
			fa := util.Failing{backing = mem.tracking_allocator(&track), fail_at = budget_allocs, sticky = sticky}
			alloc := util.failing_allocator(&fa)

			if sticky {
				text, derr := dumped(&m, &v, {exclude_defaults = true}, allocator = alloc)
				if derr == nil { testing.expect_value(t, text, `{"port":9090}`) } else { model.error_destroy(derr, alloc) }
				fa = {backing = mem.tracking_allocator(&track), fail_at = budget_allocs, sticky = sticky}
			}
			ctext, cerr2 := dump_counted(&m, &v, {exclude_defaults = true}, alloc)
			if cerr2 == nil {
				testing.expect_value(t, ctext, `O1{"port":9090}`)
				mem.free_bytes(transmute([]u8)ctext, alloc)
			} else {
				aerr, is_aerr := cerr2.(runtime.Allocator_Error)
				testing.expect(t, is_aerr && aerr == .Out_Of_Memory)
				model.error_destroy(cerr2, alloc)
			}
			testing.expect_value(t, len(track.allocation_map), 0)
			testing.expect_value(t, len(track.bad_free_array), 0)
			if !fa.failed {
				break
			}
		}
	}
}

@(test)
omitempty_bit_set_decimal_and_array :: proc(t: ^testing.T) {
	util.deadline(t)
	Flag :: enum u8 { A = 0, C = 2 }
	Padded :: struct { a: u8, b: u64 }
	Omit_Val :: struct {
		bs:  bit_set[Flag; u8] `stury:",omitempty"`,
		dec: model.Decimal     `stury:",omitempty"`,
		arr: [3]i32            `stury:",omitempty"`,
		pad: [2]Padded         `stury:",omitempty"`,
		es:  [1]string         `stury:",omitempty"`,
		ev:  Flag              `stury:",omitempty"`,
		k:   i32,
	}
	mo, emo := model.compile(nil, Omit_Val)
	defer model.destroy(&mo)
	testing.expect_value(t, emo, nil)
	raw_str := "x"
	dirty_pad: [2]Padded
	mem.set(&dirty_pad, 0xAA, size_of(dirty_pad))
	dirty_pad[0].a, dirty_pad[0].b, dirty_pad[1].a, dirty_pad[1].b = 0, 0, 0, 0
	stray := transmute(bit_set[Flag; u8])u8(1 << 1)
	for zdec in ([]model.Decimal{{}, {text = "0"}, {text = "-0.00"}}) {
		val := Omit_Val{bs = stray, dec = zdec, pad = dirty_pad, es = {raw_str[:0]}, k = 7}
		mout, merr := dumped(&mo, &val)
		testing.expect_value(t, merr, nil)
		testing.expect_value(t, mout, `{"pad":[{"a":0,"b":0},{"a":0,"b":0}],"k":7}`)
	}
	non_empty := Omit_Val{bs = {.A}, dec = {text = "1.5"}, arr = {0, 2, 0}, ev = .C, k = 7}
	jne, _ := dumped(&mo, &non_empty)
	testing.expect_value(t, jne, `{"bs":["A"],"dec":1.5,"arr":[0,2,0],"pad":[{"a":0,"b":0},{"a":0,"b":0}],"ev":"C","k":7}`)
}

@(test)
model_dump_secret_error_endian_bitset_and_union_tag :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. Secret field failing during `dump_document` does not leak its value into `Model_Error` or `Sink`,
	//    and `secret_depth` balances so a later non-secret error still reports normally.
	Kind :: enum u8 { A = 1, B = 2 }
	Nested_Secret :: struct {
		inner: Kind,
	}
	Doc_With_Secret :: struct {
		tok:    string        `model:"secret"`,
		ns:     Nested_Secret `model:"secret"`,
		public: Kind,
	}
	ms, ems := model.compile(nil, Doc_With_Secret)
	defer model.destroy(&ms)
	testing.expect_value(t, ems, nil)

	val_bad_secret := Doc_With_Secret{
		tok    = "top-secret-value",
		ns     = {inner = Kind(99)},
		public = .A,
	}
	sink: model.Sink
	defer model.destroy(&sink)
	d1, e1 := model.dump_document(&ms, &val_bad_secret, {}, &sink)
	defer model.error_destroy(e1)
	defer tape.destroy(&d1)
	testing.expect(t, e1 != nil, "invalid secret enum must fail dump_document")
	testing.expect(t, len(sink.entries) > 0, "sink must capture error")
	for ent in sink.entries {
		testing.expect(t, ent.secret, "error inside secret field must be flagged secret")
		testing.expect(t, !strings.contains(ent.operand, "99"), ent.operand)
		testing.expect(t, !strings.contains(ent.operand, "top-secret-value"), ent.operand)
	}

	// 2. Non-native-endian `bit_set` backing integer is rejected at compile time.
	when ODIN_ENDIAN == .Little {
		Bad_BS :: struct {
			bits: bit_set[0 ..= 7; u32be],
		}
	} else {
		Bad_BS :: struct {
			bits: bit_set[0 ..= 7; u32le],
		}
	}
	_, ebs := model.compile(nil, Bad_BS)
	defer model.error_destroy(ebs)
	merr, is_merr := ebs.(model.Model_Error)
	testing.expectf(t, is_merr && merr.kind == .Unsupported, "expected Unsupported for non-native-endian bit_set, got %v", ebs)

	// 3. Out-of-range union tag returns `.No_Arm`.
	U :: union { i64, string }
	U_Wrap :: struct { u: U }
	mu, emu := model.compile(nil, U_Wrap)
	defer model.destroy(&mu)
	testing.expect_value(t, emu, nil)
	uw: U_Wrap
	info := runtime.type_info_base(type_info_of(U)).variant.(^runtime.Type_Info_Union)
	tag_ptr := (^u8)(uintptr(&uw.u) + info.tag_offset)
	tag_ptr^ = 200
	verr := model.validate(&mu, &uw)
	defer model.error_destroy(verr)
	vm, vok := verr.(model.Model_Error)
	testing.expectf(t, vok && vm.kind == .No_Arm, "expected No_Arm on validate, got %v", vm)
	du, eu := model.dump_document(&mu, &uw)
	defer model.error_destroy(eu)
	defer tape.destroy(&du)
	um, uok := eu.(model.Model_Error)
	testing.expectf(t, uok && um.kind == .No_Arm, "expected No_Arm on dump_document, got %v", eu)
}
