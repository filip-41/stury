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
}

@(test)
dump_cycle_depth_sink_and_nested_capture_pointer :: proc(t: ^testing.T) {
	util.deadline(t)

	// A cyclic pointer stops cleanly at `tape.DEFAULT_DEPTH` (`Exceeded{kind = .Depth}`) however the dump is spelled.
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
	_, jderr := dumped(&mc, &cyc)
	te2, is_te2 := jderr.(tape.Error)
	exc2, is_exc2 := te2.(tape.Exceeded)
	testing.expect(t, is_te2 && is_exc2 && exc2.kind == .Depth)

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
	s1, s2: model.Sink; defer model.destroy(&s1); defer model.destroy(&s2)
	doc1, de1 := model.dump_document(&mp, &p1, {}, &s1)
	defer tape.destroy(&doc1)
	testing.expect(t, de1 != nil && len(s1.entries) == 1 && s1.entries[0].kind == .Duplicate_Key && s1.entries[0].pointer == "/child/k")
	_, je1 := dumped(&mp, &p1, {}, &s2)
	me1, _ := de1.(model.Model_Error); me2, _ := je1.(model.Model_Error)
	testing.expect(t, je1 != nil && me1.pointer == "/child/k" && me2.pointer == "/child/k")
	testing.expect(t, len(s2.entries) == 1 && s2.entries[0].pointer == "/child/k")

	// Under a slice element `"/items/1/k"`.
	p2 := Parent{items = []Child_Cap{{k = 1}, {k = 2, extra = ex}}}
	s3, s4: model.Sink; defer model.destroy(&s3); defer model.destroy(&s4)
	_, _ = model.dump_document(&mp, &p2, {}, &s3)
	_, je2 := dumped(&mp, &p2, {}, &s4)
	me3, _ := je2.(model.Model_Error)
	testing.expect(t, je2 != nil && me3.pointer == "/items/1/k")
	testing.expect(t, len(s3.entries) == 1 && s3.entries[0].pointer == "/items/1/k")
	testing.expect(t, len(s4.entries) == 1 && s4.entries[0].pointer == "/items/1/k")

	// A nested non-finite number is reported to the sink however the dump is spelled.
	p3 := Parent{nan_c = {f = math.nan_f64()}}
	s5, s6: model.Sink; defer model.destroy(&s5); defer model.destroy(&s6)
	_, de5 := model.dump_document(&mp, &p3, {}, &s5)
	testing.expect(t, de5 != nil && len(s5.entries) == 1 && s5.entries[0].kind == .Non_Finite && s5.entries[0].pointer == "/nan_c/f")
	p4 := Parent{nan_c = {f = math.inf_f64(1)}}
	_, je6 := dumped(&mp, &p4, {}, &s6)
	me6, is_me6 := je6.(model.Model_Error)
	testing.expect(t, is_me6 && me6.kind == .Non_Finite)
	testing.expect(t, len(s6.entries) == 1 && s6.entries[0].kind == .Non_Finite && s6.entries[0].pointer == "/nan_c/f")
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

// A dump spells a struct key with non-ASCII bytes, a map key, a capture key, a union tag key and a `rules.Value` key,
// each 16 to 32 bytes long, whatever the length of the text before it.
@(test)
model_streaming_dump_keys_of_every_origin :: proc(t: ^testing.T) {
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

	base_pad := strings.repeat("a", 4096)
	defer delete(base_pad)
	for pad_len in 3980 ..< 4080 {
		rec := Dump_Key_Rec{
			pad    = base_pad[:pad_len],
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
				testing.expectf(t, false, "pad %d: %s missing in %s", pad_len, want, text[pad_len:])
				return
			}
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
Count_Mock_Out :: struct {
	out:         write.Out,
	oom_scratch: [COUNT_MOCK_SLOP]u8,
}

@(private = "file")
cm_buf_state :: #force_inline proc "contextless" (w: ^Count_Mock_Out, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	return w.out.buf, w.out.buf[w.out.cursor:], w.out.buf[max(w.out.size - slop, 0):]
}

@(private = "file")
cm_sync :: #force_inline proc "contextless" (w: ^Count_Mock_Out, buf, p: [^]u8) {
	w.out.cursor = int(intrinsics.ptr_sub(p, buf))
}

@(private = "file")
cm_grow :: proc(w: ^Count_Mock_Out, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	w.out.cursor = int(intrinsics.ptr_sub(p, buf))
	q := write.room(&w.out, need)
	if q == nil {
		s := &w.oom_scratch[0]
		return s, s, s
	}
	return w.out.buf, q, w.out.buf[max(w.out.size - slop, 0):]
}

@(private = "file")
cm_has_err :: #force_inline proc "contextless" (w: ^Count_Mock_Out) -> bool {
	return w.out.err != nil
}

@(private = "file")
cm_put_null :: #force_inline proc "contextless" (p: [^]u8) -> [^]u8 #no_bounds_check {
	copy(p[:4], "null")
	return p[4:]
}

@(private = "file")
cm_put_bool :: #force_inline proc "contextless" (p: [^]u8, b: bool) -> [^]u8 #no_bounds_check {
	if b {
		copy(p[:4], "true")
		return p[4:]
	}
	copy(p[:5], "false")
	return p[5:]
}

@(private = "file")
cm_put_i64 :: #force_inline proc "contextless" (p: [^]u8, v: i64) -> [^]u8 #no_bounds_check {
	return p[spell.put_i64(p, v):]
}

@(private = "file")
cm_put_u64 :: #force_inline proc "contextless" (p: [^]u8, v: u64) -> [^]u8 #no_bounds_check {
	return p[spell.put_u64(p, v):]
}

@(private = "file")
cm_put_f64 :: #force_inline proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool) #no_bounds_check {
	return model.dump_put_f64(p, f)
}

@(private = "file")
cm_put_f32 :: #force_inline proc "contextless" (p: [^]u8, f: f32) -> ([^]u8, bool) #no_bounds_check {
	return model.dump_put_f32(p, f)
}

@(private = "file")
cm_put_raw_number :: proc(w: ^Count_Mock_Out, buf, p, limit: [^]u8, text: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	w.out.cursor = int(intrinsics.ptr_sub(p, buf))
	write.put(&w.out, transmute([]u8)text)
	nb, np, nl := cm_buf_state(w, slop)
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
cm_put_str_sync :: proc(w: ^Count_Mock_Out, buf, p, limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	w.out.cursor = int(intrinsics.ptr_sub(p, buf))
	write.put_byte(&w.out, '"')
	write.put(&w.out, transmute([]u8)s)
	write.put_byte(&w.out, '"')
	nb, np, nl := cm_buf_state(w, slop)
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
cm_close :: proc(w: ^Count_Mock_Out, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	_, _ = aux, depth
	buf, p, limit := buf, p, limit
	if uintptr(p) > uintptr(limit) {
		buf, p, limit = cm_grow(w, buf, p, COUNT_MOCK_SLOP, COUNT_MOCK_SLOP)
	}
	p[0] = '}' if is_obj else ']'
	return buf, p[1:], limit
}

@(private = "file")
cm_sep :: proc(w: ^Count_Mock_Out, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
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
cm_noop_fast :: proc(w: ^Count_Mock_Out, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8) {
	_, _, _, _, _ = w, aux, depth, src, size
	return buf, p, limit
}

@(private = "file")
cm_member_key :: proc(w: ^Count_Mock_Out, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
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
			buf, p, limit = cm_grow(w, buf, p, COUNT_MOCK_SLOP, COUNT_MOCK_SLOP)
		}
	}
	p[0] = ':'
	return buf, p[1:], limit, true
}

@(private = "file")
dump_counted :: proc(m: ^model.Model($T), v: ^T, opts := model.Dump_Opts{}, allocator := context.allocator) -> (string, model.Error) {
	w: Count_Mock_Out
	if oerr := write.out_start(&w.out, allocator, {}, 0); oerr != nil {
		return "", oerr
	}
	err_slot: model.Error
	ok := model.dump_direct_raw(
		model.model_view(m), rawptr(v), opts, nil, allocator, &w, &err_slot,
		COUNT_MOCK_SLOP, .None, true, true,
		cm_buf_state, cm_sync, cm_grow, cm_has_err,
		cm_put_null, cm_put_bool, cm_put_i64, cm_put_u64, cm_put_f64, cm_put_f32, cm_put_raw_number,
		cm_put_str_inline, cm_put_str_sync,
		cm_open, cm_close, cm_sep, cm_noop_fast, cm_member_key,
	)
	if !ok {
		write.out_drop(&w.out)
		return "", err_slot
	}
	bytes, ferr := write.out_finish(&w.out)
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
	for budget_allocs in 0 ..< 25 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		fa := util.Failing{backing = mem.tracking_allocator(&track), fail_at = budget_allocs, sticky = true}
		alloc := util.failing_allocator(&fa)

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
omitempty_bit_set_decimal_and_array :: proc(t: ^testing.T) {
	util.deadline(t)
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
}
