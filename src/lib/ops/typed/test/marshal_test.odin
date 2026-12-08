package typed_tests

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "core:math"
import "core:mem"
import "core:testing"
import "core:time"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/ops/write"
import testkit "stury:testkit/util"

@(private = "file")
Cyclic_Union :: union {
	^Cyclic_Union,
}

@(private = "file")
Padded_Inner :: struct {
	flag: u8,
	val:  u64,
}

@(private = "file")
Skip_Only :: struct {
	hidden: i64 `stury:"-"`,
	live:   i64,
}

@(private = "file")
Empty_Views :: struct {
	s:   string,
	xs:  []i64,
	dyn: [dynamic]i64,
	m:   map[string]i64,
}

@(private = "file")
Omit_Holder :: struct {
	padded:     Padded_Inner `stury:",omitempty"`,
	skip_only:  Skip_Only `stury:",omitempty"`,
	views:      Empty_Views `stury:",omitempty"`,
	arr_str:    [2]string `stury:",omitempty"`,
	arr_padded: [2]Padded_Inner `stury:",omitempty"`,
	neg_zero:   f64 `stury:",omitempty"`,
	pos_zero:   f64 `stury:",omitempty"`,
	maybe_zero: Maybe(i64) `stury:",omitempty"`,
	maybe_nil:  Maybe(i64) `stury:",omitempty"`,
	keep:       i64,
}

@(private = "file")
Long_Enum :: enum i64 {
	Short                                          = 1,
	Very_Long_Enum_Member_Name_Exceeding_ThirtyTwo = 2,
}

@(private = "file")
Wide_Bits :: bit_set[0 ..= 100; u128]

@(private = "file")
Token_Rec :: struct {
	kind: tape.Token_Kind,
	text: string,
	tag:  bool,
}

@(private = "file")
Token_Sink :: struct {
	items: [dynamic]Token_Rec,
}

@(private = "file")
record_token :: proc(w: ^Token_Sink, kind: tape.Token_Kind, text: string) -> runtime.Allocator_Error {
	cloned := ""
	if len(text) > 0 {
		buf := make([]u8, len(text), w.items.allocator) or_return
		copy(buf, text)
		cloned = string(buf)
	}
	append(&w.items, Token_Rec{kind = kind, text = cloned}) or_return
	return nil
}

@(private = "file")
record_tag :: proc(w: ^Token_Sink, name: string) -> runtime.Allocator_Error {
	buf := make([]u8, len(name), w.items.allocator) or_return
	copy(buf, name)
	append(&w.items, Token_Rec{text = string(buf), tag = true}) or_return
	return nil
}

@(private = "file")
destroy_sink :: proc(s: ^Token_Sink) {
	for it in s.items {
		if len(it.text) > 0 {
			delete(it.text, s.items.allocator)
		}
	}
	delete(s.items)
}

@(test)
typed_marshal_tokens_and_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Token streaming with tag callback, wide bit_set (> 64 bits), and special floats (NaN, +/-Inf, -0.0).
	Doc :: struct {
		at:   time.Time,
		bits: Wide_Bits,
		fs:   []f64,
		e:    Long_Enum,
	}
	d := Doc{
		at   = time.unix(1_700_000_000, 500_000_000),
		bits = {0, 64, 100},
		fs   = {math.nan_f64(), math.inf_f64(1), math.inf_f64(-1), -0.0, 2.0},
		e    = .Short,
	}
	sink := Token_Sink{items = make([dynamic]Token_Rec, 0, 32, context.allocator)}
	defer destroy_sink(&sink)
	werr, err := typed.marshal(&d, Doc, "stury", nil, &sink, record_token, context.allocator, record_tag)
	testing.expect(t, werr == nil && err == nil)

	saw_tag, saw_time, saw_nan, saw_inf, saw_ninf, saw_nzero, saw_bit100 := false, false, false, false, false, false, false
	for it in sink.items {
		if it.tag && it.text == "datetime" {
			saw_tag = true
		}
		if it.kind == .String && it.text == "2023-11-14T22:13:20.5Z" {
			saw_time = true
		}
		if it.kind == .Number {
			switch it.text {
			case "NaN":  saw_nan = true
			case "Inf":  saw_inf = true
			case "-Inf": saw_ninf = true
			case "-0.0": saw_nzero = true
			case "100":  saw_bit100 = true
			}
		}
	}
	testing.expect(t, saw_tag && saw_time && saw_nan && saw_inf && saw_ninf && saw_nzero && saw_bit100)

	// 2. Cyclic wrapper-only union (`U :: union { ^U }`) terminates with `tape.Exceeded{.Depth}` instead of hanging.
	cyc: Cyclic_Union
	cyc = &cyc
	cyc_sink := Token_Sink{items = make([dynamic]Token_Rec, 0, 8, context.allocator)}
	defer destroy_sink(&cyc_sink)
	_, cyc_err := typed.marshal(&cyc, Cyclic_Union, "stury", nil, &cyc_sink, record_token, context.allocator)
	ex, is_ex := cyc_err.(tape.Exceeded)
	testing.expectf(t, is_ex && ex.kind == .Depth, "cyclic union: %v", cyc_err)

	// 3. `is_empty` accuracy: dirty padding bytes, non-nil empty views, cleared dynamic/map, `-`-skipped fields, `-0.0`.
	h: Omit_Holder
	mem.set(&h.padded, 0xFF, size_of(Padded_Inner))
	h.padded.flag = 0
	h.padded.val = 0
	mem.set(&h.arr_padded[0], 0xAA, size_of(Padded_Inner))
	mem.set(&h.arr_padded[1], 0x55, size_of(Padded_Inner))
	h.arr_padded[0].flag, h.arr_padded[0].val = 0, 0
	h.arr_padded[1].flag, h.arr_padded[1].val = 0, 0

	backing := [4]u8{'a', 'b', 'c', 'd'}
	empty_str := string(backing[0:0])
	nums := [2]i64{1, 2}
	h.skip_only = Skip_Only{hidden = 999, live = 0}
	h.views.s = empty_str
	h.views.xs = nums[0:0]
	h.views.dyn = make([dynamic]i64, 0, 4, context.allocator)
	append(&h.views.dyn, 7)
	clear(&h.views.dyn)
	defer delete(h.views.dyn)
	h.views.m = make(map[string]i64, 4, context.allocator)
	h.views.m["k"] = 1
	clear(&h.views.m)
	defer delete(h.views.m)
	h.arr_str = {empty_str, empty_str}
	h.neg_zero = math.copy_sign_f64(0.0, -1.0)
	h.pos_zero = 0.0
	h.maybe_zero = i64(0)
	h.maybe_nil = nil
	h.keep = 42

	omit_sink := Token_Sink{items = make([dynamic]Token_Rec, 0, 32, context.allocator)}
	defer destroy_sink(&omit_sink)
	owerr, oerr := typed.marshal(&h, Omit_Holder, "stury", nil, &omit_sink, record_token, context.allocator)
	testing.expect(t, owerr == nil && oerr == nil)

	keys := make([dynamic]string, 0, 8, context.allocator)
	defer delete(keys)
	for it in omit_sink.items {
		if it.kind == .Key {
			append(&keys, it.text)
		}
	}
	testing.expectf(t, len(keys) == 3 && keys[0] == "neg_zero" && keys[1] == "maybe_zero" && keys[2] == "keep", "got keys: %v", keys)

	// 4. `typed.Raw` field returns `tape.Bad_Option{"raw"}`.
	Raw_Wrap :: struct {
		raw: typed.Raw,
	}
	rw := Raw_Wrap{raw = "123"}
	raw_sink := Token_Sink{items = make([dynamic]Token_Rec, 0, 8, context.allocator)}
	defer destroy_sink(&raw_sink)
	_, rerr := typed.marshal(&rw, Raw_Wrap, "stury", nil, &raw_sink, record_token, context.allocator)
	bo, is_bo := rerr.(tape.Bad_Option)
	testing.expectf(t, is_bo && bo.option == "raw", "raw err: %v", rerr)
}

// Minimal format-free mock emitter exercising `typed.marshal_direct` directly inside `typed_tests`.
@(private = "file")
Mock_Out :: struct {
	out: write.Out,
}

@(private = "file")
MOCK_SLOP :: 256

@(private = "file")
Mock_Sort_Key :: struct {
	text:    string,
	dec_buf: [24]u8,
	dec_len: u8,
	is_text: bool,
}

@(private = "file")
mock_buf_state :: #force_inline proc "contextless" (w: ^Mock_Out, slop: int) -> (buf, p, limit: [^]u8) #no_bounds_check {
	o := &w.out
	return o.buf, o.buf[o.cursor:], o.buf[max(o.size - slop, 0):]
}

@(private = "file")
mock_sync_cursor :: #force_inline proc "contextless" (w: ^Mock_Out, buf, p: [^]u8) {
	w.out.cursor = int(intrinsics.ptr_sub(p, buf))
}

@(private = "file")
mock_grow :: #force_no_inline proc(w: ^Mock_Out, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	w.out.cursor = int(intrinsics.ptr_sub(p, buf))
	q := write.room(&w.out, need)
	o := &w.out
	return o.buf, q, o.buf[max(o.size - slop, 0):]
}

@(private = "file")
mock_has_err :: #force_inline proc "contextless" (w: ^Mock_Out) -> bool {
	return w.out.err != nil
}

@(private = "file")
mock_put_null :: #force_inline proc "contextless" (p: [^]u8) -> [^]u8 #no_bounds_check {
	p[0], p[1], p[2], p[3] = 'n', 'u', 'l', 'l'
	return p[4:]
}

@(private = "file")
mock_put_bool :: #force_inline proc "contextless" (p: [^]u8, b: bool) -> [^]u8 #no_bounds_check {
	if b {
		p[0], p[1], p[2], p[3] = 't', 'r', 'u', 'e'
		return p[4:]
	}
	p[0], p[1], p[2], p[3], p[4] = 'f', 'a', 'l', 's', 'e'
	return p[5:]
}

@(private = "file")
mock_put_i64 :: #force_inline proc "contextless" (p: [^]u8, v: i64) -> [^]u8 #no_bounds_check {
	return p[spell.put_i64(p, v):]
}

@(private = "file")
mock_put_f64 :: #force_inline proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool) #no_bounds_check {
	n, ok := spell.put_f64(p, f)
	return p[n:], ok
}

@(private = "file")
mock_put_rare :: #force_inline proc "contextless" (p: [^]u8, s: typed.Direct_Scalar) -> ([^]u8, bool) #no_bounds_check {
	switch s.kind {
	case .U64:
		return p[spell.put_u64(p, s.raw):], true
	case .F32:
		n, ok := spell.put_f32(p, transmute(f32)u32(s.raw))
		return p[n:], ok
	case .Time:
		p[0] = '"'
		intrinsics.mem_copy_non_overlapping(p[1:], raw_data(s.text), len(s.text))
		p[1 + len(s.text)] = '"'
		return p[len(s.text) + 2:], true
	case .Key_Int:
		p[0] = '"'
		n := spell.put_i64(p[1:], i64(s.raw))
		p[1 + n] = '"'
		return p[n + 2:], true
	case .Key_Uint:
		p[0] = '"'
		n := spell.put_u64(p[1:], s.raw)
		p[1 + n] = '"'
		return p[n + 2:], true
	}
	return p, false
}

@(private = "file")
mock_put_str_inline :: #force_inline proc "contextless" (p: [^]u8, s: string) -> int {
	return 0
}

@(private = "file")
mock_put_str_sync :: #force_no_inline proc(w: ^Mock_Out, buf, p, _limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	w.out.cursor = int(intrinsics.ptr_sub(p, buf))
	write.put_byte(&w.out, '"')
	write.put(&w.out, transmute([]u8)s)
	write.put_byte(&w.out, '"')
	o := &w.out
	if o.size - o.cursor < slop && o.err == nil {
		_ = write.room(o, slop)
	}
	return o.buf, o.buf[o.cursor:], o.buf[max(o.size - slop, 0):], true
}

@(private = "file")
mock_open :: #force_inline proc "contextless" (p: [^]u8, is_obj: bool, count: u64, empty: bool) -> ([^]u8, u32) #no_bounds_check {
	_ = count
	if is_obj {
		if empty {
			p[0], p[1] = '{', '}'
			return p[2:], 0
		}
		return p, '{'
	}
	if empty {
		p[0], p[1] = '[', ']'
		return p[2:], 0
	}
	p[0] = '['
	return p[1:], 0
}

@(private = "file")
mock_close :: #force_inline proc(w: ^Mock_Out, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	_ = depth
	b, q, lim := buf, p, limit
	if uintptr(q) > uintptr(lim) {
		b, q, lim = mock_grow(w, b, q, MOCK_SLOP, MOCK_SLOP)
	}
	if is_obj {
		if aux == '{' {
			q[0], q[1] = '{', '}'
			return b, q[2:], lim
		}
		q[0] = '}'
		return b, q[1:], lim
	}
	q[0] = ']'
	return b, q[1:], lim
}

@(private = "file")
mock_sep :: #force_inline proc(w: ^Mock_Out, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	_ = depth
	p[0] = ','
	np := p[aux^:]
	aux^ = 1
	return buf, np, limit, false
}

@(private = "file")
mock_key_lead :: #force_inline proc(w: ^Mock_Out, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	_ = depth
	p[0] = u8(aux^)
	aux^ = ','
	return buf, p[1:], limit, false
}

@(private = "file")
mock_key_after :: #force_inline proc "contextless" (p: [^]u8) -> [^]u8 #no_bounds_check {
	p[0] = ':'
	return p[1:]
}

@(private = "file")
mock_fast_key :: #force_inline proc(w: ^Mock_Out, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	_ = depth
	p[0] = u8(aux^)
	aux^ = ','
	np := p[1:]
	return buf, np[typed.put_fast_bytes(np, src, size):], limit
}

@(private = "file")
mock_member_key :: #force_inline proc(w: ^Mock_Out, pv: struct{}, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string, member_id: u32) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	_ = pv
	_ = depth
	_ = member_id
	b, q, lim, _ := mock_key_lead(w, buf, p, limit, aux, 0)
	ok: bool
	b, q, lim, ok = mock_put_str_sync(w, b, q, lim, name, MOCK_SLOP)
	if !ok {
		return b, q, lim, false
	}
	if uintptr(q) > uintptr(lim) {
		b, q, lim = mock_grow(w, b, q, MOCK_SLOP, MOCK_SLOP)
	}
	return b, mock_key_after(q), lim, true
}

@(private = "file")
mock_noop_prep :: #force_inline proc(w: ^Mock_Out, plan: ^typed.Plan, a: runtime.Allocator) -> (struct{}, [^]u32, runtime.Allocator_Error) {
	return {}, nil, nil
}

@(private = "file")
mock_noop_unprep :: #force_inline proc(w: ^Mock_Out) {}

@(private = "file")
mock_noop_order :: #force_inline proc "contextless" (pv: struct{}, struct_id: u32) -> u32 {
	return 0
}

@(private = "file")
mock_make_sort_key :: proc "contextless" (dk: typed.Direct_Key) -> (k: Mock_Sort_Key, ok: bool) #no_bounds_check {
	switch dk.kind {
	case .Text:
		k.is_text = true
		k.text = dk.text
	case .Int:
		k.dec_len = u8(spell.put_i64(&k.dec_buf[0], i64(dk.raw)))
	case .Uint:
		k.dec_len = u8(spell.put_u64(&k.dec_buf[0], dk.raw))
	}
	return k, true
}

@(private = "file")
mock_sort_key_less :: proc "contextless" (a, b: ^Mock_Sort_Key) -> bool #no_bounds_check {
	sa := a.text if a.is_text else string(a.dec_buf[:a.dec_len])
	sb := b.text if b.is_text else string(b.dec_buf[:b.dec_len])
	return sa < sb
}

@(private = "file")
mock_put_sort_key :: #force_inline proc(w: ^Mock_Out, buf, p, limit: [^]u8, aux: ^u32, depth: int, k: ^Mock_Sort_Key) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	s := k.text if k.is_text else string(k.dec_buf[:k.dec_len])
	return mock_member_key(w, {}, buf, p, limit, aux, depth, s, 0)
}

@(private = "file")
run_mock_direct :: proc(
	w: ^Mock_Out, value: rawptr, T: typeid, tag_key: string, plan: ^typed.Plan,
	$ORDER: typed.Key_Order, $USE_PREENCODED: bool, allocator: runtime.Allocator,
) -> (typed.Marshal_Refusal, tape.Error) {
	return typed.marshal_direct(
		value, T, tag_key, plan, w,
		MOCK_SLOP, ORDER, false, USE_PREENCODED, false, false,
		mock_buf_state, mock_sync_cursor, mock_grow, mock_has_err,
		mock_put_null, mock_put_bool, mock_put_i64, mock_put_f64, mock_put_rare,
		mock_put_str_inline, mock_put_str_sync,
		mock_open, mock_close, mock_sep, mock_key_lead, mock_key_after,
		mock_fast_key, mock_member_key,
		mock_noop_prep, mock_noop_unprep, mock_noop_order,
		mock_make_sort_key, mock_sort_key_less, mock_put_sort_key,
		allocator, typed.quoted_key if USE_PREENCODED else nil,
	)
}

// Failing io.Writer that errors on the first flush (used to exercise sticky `out.err` on `map[Enum]V`).
@(private = "file")
fail_sink_stream :: proc() -> io.Writer {
	return {
		procedure = proc(data: rawptr, mode: io.Stream_Mode, p: []u8, offset: i64, whence: io.Seek_From) -> (i64, io.Error) {
			return 0, .EOF
		},
	}
}

@(test)
typed_direct_marshal_and_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	Pair :: struct {
		xs: []f64,
		ys: []i64,
		zs: [3]f64,
		nm: string,
	}
	v := Pair{
		xs = {0.0, -0.0, 1.5, 1e6, 1e-4, 9.999999999999999e-5},
		ys = {-9223372036854775808, 0, 9223372036854775807},
		zs = {-1.0, 2.25, 3.5},
		nm = "hi",
	}

	// 1. Pre-encoded fast keys & unsorted/sorted round-trip.
	w: Mock_Out
	testing.expect(t, write.out_start(&w.out, context.allocator, {}, 0) == nil)
	ref, err := run_mock_direct(&w, &v, Pair, "json", nil, .None, true, context.temp_allocator)
	testing.expect(t, ref == .None && err == nil)
	got, ferr := write.out_finish(&w.out)
	testing.expect(t, ferr == nil && len(got) > 0)
	defer delete(got)
	want := `{"xs":[0.0,-0.0,1.5,1e+06,0.0001,9.999999999999999e-05],"ys":[-9223372036854775808,0,9223372036854775807],"zs":[-1.0,2.25,3.5],"nm":"hi"}`
	testing.expectf(t, string(got) == want, "got:  %s\nwant: %s", got, want)

	// 1b. Integer fields of every width in the hot dispatch, at their extremes.
	Widths :: struct {
		a: i8,
		b: i16,
		c: i32,
		d: u8,
		e: u16,
		f: u32,
		g: u64,
	}
	widths := Widths{-128, -32768, -2147483648, 255, 65535, 4294967295, 18446744073709551615}
	ww: Mock_Out
	testing.expect(t, write.out_start(&ww.out, context.allocator, {}, 0) == nil)
	wref, werr := run_mock_direct(&ww, &widths, Widths, "json", nil, .None, true, context.temp_allocator)
	testing.expect(t, wref == .None && werr == nil)
	wgot, wferr := write.out_finish(&ww.out)
	testing.expect(t, wferr == nil)
	defer delete(wgot)
	wwant := `{"a":-128,"b":-32768,"c":-2147483648,"d":255,"e":65535,"f":4294967295,"g":18446744073709551615}`
	testing.expectf(t, string(wgot) == wwant, "got:  %s\nwant: %s", wgot, wwant)

	// 1c. Enums by name: consecutive members, sparse ones, an alias (the first member of a value names it), and a value
	// that names no member (written as its integer).
	Dense_E :: enum i8 { Lo = -1, Mid, Hi }
	Sparse_E :: enum u16 { Few = 3, Many = 70 }
	Alias_E :: enum u8 { First = 1, Second = 2, Again = 2 }
	Named :: struct {
		a, b, c, d: Dense_E,
		e, f:       Sparse_E,
		g, h:       Alias_E,
		i:          Alias_E,
	}
	named := Named{.Lo, .Mid, .Hi, Dense_E(2), .Few, Sparse_E(5), .Second, .Again, Alias_E(9)}
	wn: Mock_Out
	testing.expect(t, write.out_start(&wn.out, context.allocator, {}, 0) == nil)
	nref, nerr := run_mock_direct(&wn, &named, Named, "json", nil, .None, true, context.temp_allocator)
	testing.expect(t, nref == .None && nerr == nil)
	ngot, nferr := write.out_finish(&wn.out)
	testing.expect(t, nferr == nil)
	defer delete(ngot)
	nwant := `{"a":"Lo","b":"Mid","c":"Hi","d":2,"e":"Few","f":5,"g":"Second","h":"Second","i":9}`
	testing.expectf(t, string(ngot) == nwant, "got:  %s\nwant: %s", ngot, nwant)

	// 2. Guard checks (`value == nil`, mismatched plan type, mismatched tag_key).
	w2: Mock_Out
	testing.expect(t, write.out_start(&w2.out, context.allocator, {}, 0) == nil)
	defer write.out_drop(&w2.out)
	_, err_nil := run_mock_direct(&w2, nil, Pair, "json", nil, .None, true, context.temp_allocator)
	testing.expect(t, err_nil != nil)

	plan, perr := typed.plan_make(Pair, "json", {keys = typed.quoted_key}, context.allocator)
	testing.expect(t, perr == nil)
	defer typed.plan_destroy(&plan)
	n := i64(1)
	_, err_type := run_mock_direct(&w2, &n, i64, "json", &plan, .None, true, context.temp_allocator)
	testing.expect(t, err_type != nil)
	_, err_tag := run_mock_direct(&w2, &v, Pair, "cbor", &plan, .Text, false, context.temp_allocator)
	testing.expect(t, err_tag != nil)

	// 3. NaN refusal inside `[]f64` tight loop.
	nan_arr := []f64{1.0, math.nan_f64()}
	w3: Mock_Out
	testing.expect(t, write.out_start(&w3.out, context.allocator, {}, 0) == nil)
	defer write.out_drop(&w3.out)
	nan_ref, nan_err := run_mock_direct(&w3, &nan_arr, []f64, "json", nil, .Text, false, context.temp_allocator)
	testing.expect(t, nan_ref == .No_Spelling && nan_err == nil)

	// 4. Cyclic wrapper union returns `.Malformed`.
	cyc: Cyclic_Union
	cyc = &cyc
	w4: Mock_Out
	testing.expect(t, write.out_start(&w4.out, context.allocator, {}, 0) == nil)
	defer write.out_drop(&w4.out)
	cref, cerr := run_mock_direct(&w4, &cyc, Cyclic_Union, "json", nil, .None, true, context.temp_allocator)
	testing.expectf(t, cref == .Malformed && cerr == nil, "cyclic direct: %v %v", cref, cerr)

	// 5. `map[Enum]V` + failing sink (`out.err != nil`) must not OOB-write past `out.buf[out.size]`.
	enum_map := make(map[Long_Enum]string, 4, context.allocator)
	defer delete(enum_map)
	big_val := make([]u8, write.SINK_BYTES + 128, context.allocator)
	defer delete(big_val)
	for i in 0 ..< len(big_val) {
		big_val[i] = 'x'
	}
	enum_map[.Short] = string(big_val)
	enum_map[.Very_Long_Enum_Member_Name_Exceeding_ThirtyTwo] = "after_eof"
	w5: Mock_Out
	testing.expect(t, write.out_start(&w5.out, context.allocator, fail_sink_stream(), 0) == nil)
	defer write.out_drop(&w5.out)
	mref, merr := run_mock_direct(&w5, &enum_map, map[Long_Enum]string, "json", nil, .None, true, context.temp_allocator)
	testing.expect(t, mref == .None && merr == nil && w5.out.err == .EOF)

	// 6. `mem.nil_allocator()` and zero `runtime.Allocator{}` under `SORT_KEYS` return `.Out_Of_Memory` cleanly
	// when sorting spills to heap allocation (e.g. non-flat map entries).
	sort_map := make(map[string]f64, 4, context.allocator)
	defer delete(sort_map)
	sort_map["b"] = 2.0
	sort_map["a"] = 1.0
	mplan, mperr := typed.plan_make(map[string]f64, "json", {}, context.allocator)
	testing.expect(t, mperr == nil)
	defer typed.plan_destroy(&mplan)
	for bad_alloc in ([?]runtime.Allocator{mem.nil_allocator(), {}}) {
		w6: Mock_Out
		testing.expect(t, write.out_start(&w6.out, context.allocator, {}, 0) == nil)
		defer write.out_drop(&w6.out)
		_, aerr := run_mock_direct(&w6, &sort_map, map[string]f64, "json", &mplan, .Text, false, bad_alloc)
		a, ok := aerr.(runtime.Allocator_Error)
		testing.expectf(t, ok && a == .Out_Of_Memory, "nil/zero alloc sort: %v", aerr)
	}
}

// A number unmarshals into a time as seconds since 1970-01-01T00:00:00Z, refused past what a time holds, and the time
// marshals as RFC 3339.
@(test)
typed_number_reads_as_epoch_seconds :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Stamp :: struct { at: time.Time }
	taken := [?]struct { text: string, nsec: i64 } {
		{`{"at":1363896240}`, 1363896240 * i64(time.Second)},
		{`{"at":1363896240.5}`, 1363896240 * i64(time.Second) + 500 * i64(time.Millisecond)},
		{`{"at":-65536}`, -65536 * i64(time.Second)},
	}
	for c in taken {
		v: Stamp
		err := mock_json_unmarshal(transmute([]u8)c.text, &v)
		testing.expectf(t, err == nil && v.at._nsec == c.nsec, "%s: %v %v", c.text, err, v.at._nsec)
	}
	for text in ([]string{`{"at":1363896240000}`, `{"at":-1e300}`, `{"at":18446744073709551615}`}) {
		v: Stamp
		f, ok := mock_json_unmarshal(transmute([]u8)text, &v).(tape.Fault)
		testing.expectf(t, ok && typed.Typed_Refusal(f.detail) == .Out_Of_Range, "%s: %v", text, f)
	}
	v: Stamp
	testing.expect_value(t, mock_json_unmarshal(transmute([]u8)string(`{"at":1363896240}`), &v), nil)
	sink := Token_Sink{items = make([dynamic]Token_Rec, 0, 8, context.allocator)}
	defer destroy_sink(&sink)
	werr, err := typed.marshal(&v, Stamp, "json", nil, &sink, record_token, context.allocator)
	testing.expect(t, werr == nil && err == nil)
	written := false
	for it in sink.items { written ||= it.kind == .String && it.text == "2013-03-21T20:04:00Z" }
	testing.expect(t, written)
}

@(private = "file")
mock_put_rare_raw_time :: #force_inline proc "contextless" (p: [^]u8, s: typed.Direct_Scalar) -> ([^]u8, bool) #no_bounds_check {
	if s.kind == .Time {
		if len(s.text) != 0 {
			return p, false
		}
		p[0] = 'T'
		n := spell.put_i64(p[1:], i64(s.raw))
		return p[1 + n:], true
	}
	return mock_put_rare(p, s)
}

@(private = "file")
mock_len_first_less :: proc "contextless" (a, b: ^Mock_Sort_Key) -> bool #no_bounds_check {
	sa := a.text if a.is_text else string(a.dec_buf[:a.dec_len])
	sb := b.text if b.is_text else string(b.dec_buf[:b.dec_len])
	if len(sa) != len(sb) {
		return len(sa) < len(sb)
	}
	return sa < sb
}

@(test)
typed_direct_raw_time_and_len_first_map_sort :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := context.allocator

	// 1. `RAW_TIME = true` passes exact `_nsec` in `Direct_Scalar.raw` with empty `text`, skipping RFC 3339 formatting.
	{
		Ev :: struct {
			t0, t1, t2: time.Time,
		}
		v := Ev{
			t0 = {_nsec = 0},
			t1 = {_nsec = -1234567890123456},
			t2 = {_nsec = max(i64)},
		}
		w: Mock_Out
		testing.expect(t, write.out_start(&w.out, alloc, {}, 0) == nil)
		ref, err := typed.marshal_direct(
			&v, Ev, "json", nil, &w,
			MOCK_SLOP, .None, false, false, false, true,
			mock_buf_state, mock_sync_cursor, mock_grow, mock_has_err,
			mock_put_null, mock_put_bool, mock_put_i64, mock_put_f64, mock_put_rare_raw_time,
			mock_put_str_inline, mock_put_str_sync,
			mock_open, mock_close, mock_sep, mock_key_lead, mock_key_after,
			mock_fast_key, mock_member_key,
			mock_noop_prep, mock_noop_unprep, mock_noop_order,
			mock_make_sort_key, mock_sort_key_less, mock_put_sort_key,
			alloc,
		)
		testing.expect(t, ref == .None && err == nil)
		got, ferr := write.out_finish(&w.out)
		testing.expect(t, ferr == nil)
		defer delete(got, alloc)
		testing.expect_value(t, string(got), `{"t0":T0,"t1":T-1234567890123456,"t2":T9223372036854775807}`)
	}

	// Helper to extract the sequence of serialized keys from `{"k1":...,"k2":...}` output.
	run_len_first :: proc(
		$ORDER: typed.Key_Order, value: rawptr, T: typeid, a: runtime.Allocator,
	) -> ([]u8, typed.Marshal_Refusal, tape.Error) {
		w: Mock_Out
		if oerr := write.out_start(&w.out, a, {}, 0); oerr != nil {
			return nil, .None, oerr
		}
		ref, err := typed.marshal_direct(
			value, T, "cbor", nil, &w,
			MOCK_SLOP, ORDER, true, false, true, false,
			mock_buf_state, mock_sync_cursor, mock_grow, mock_has_err,
			mock_put_null, mock_put_bool, mock_put_i64, mock_put_f64, mock_put_rare,
			mock_put_str_inline, mock_put_str_sync,
			mock_open, mock_close, mock_sep, mock_key_lead, mock_key_after,
			mock_fast_key, mock_member_key,
			mock_noop_prep, mock_noop_unprep, mock_noop_order,
			mock_make_sort_key, mock_len_first_less, mock_put_sort_key,
			a,
		)
		if ref != .None || err != nil {
			write.out_drop(&w.out)
			return nil, ref, err
		}
		got, ferr := write.out_finish(&w.out)
		if ferr != nil {
			return nil, .None, .Out_Of_Memory
		}
		return got, .None, nil
	}

	make_key :: proc(ch: u8, n: int, tail_ch: u8, a: runtime.Allocator) -> string {
		b := make([]u8, n, a)
		for i in 0 ..< n {
			b[i] = ch
		}
		if n > 0 {
			b[n - 1] = tail_ch
		}
		return string(b)
	}

	// 2. Small map (introsort path): edge cases including "", len 1..8, embedded NUL, and len 254/255/256/300.
	{
		k254 := make_key('z', 254, 'z', alloc); defer delete(k254, alloc)
		k255_a := make_key('a', 255, 'a', alloc); defer delete(k255_a, alloc)
		k255_z := make_key('z', 255, 'z', alloc); defer delete(k255_z, alloc)
		k256_a := make_key('a', 256, 'a', alloc); defer delete(k256_a, alloc)
		k256_b := make_key('a', 256, 'b', alloc); defer delete(k256_b, alloc)
		k300 := make_key('a', 300, '0', alloc); defer delete(k300, alloc)

		expected := []string{
			"",
			"\x00",
			"a",
			"z",
			"aa",
			"1234567",
			"123456\x00a",
			"123456\x00b",
			"1234567a",
			"1234567b",
			k254,
			k255_a,
			k255_z,
			k256_a,
			k256_b,
			k300,
		}

		// Flat `map[string]i64`
		m_i64 := make(map[string]i64, len(expected), alloc)
		defer delete(m_i64)
		for k, idx in expected {
			m_i64[k] = i64(idx)
		}
		// Nested `map[string][]i64` (exercises `direct_open_sorted_map`)
		m_nest := make(map[string][]i64, len(expected), alloc)
		defer delete(m_nest)
		vals := make([][1]i64, len(expected), alloc)
		defer delete(vals, alloc)
		for k, idx in expected {
			vals[idx][0] = i64(idx)
			m_nest[k] = vals[idx][:]
		}

		// Build expected output strings.
		want_i64 := make([dynamic]u8, 0, 2048, alloc); defer delete(want_i64)
		want_nest := make([dynamic]u8, 0, 2048, alloc); defer delete(want_nest)
		append(&want_i64, '{')
		append(&want_nest, '{')
		for k, idx in expected {
			if idx > 0 {
				append(&want_i64, ',')
				append(&want_nest, ',')
			}
			append(&want_i64, '"'); append(&want_i64, k); append(&want_i64, '"', ':')
			append(&want_nest, '"'); append(&want_nest, k); append(&want_nest, '"', ':', '[')
			ib: [24]u8 = ---
			in_n := spell.put_i64(&ib[0], i64(idx))
			append(&want_i64, ..ib[:in_n])
			append(&want_nest, ..ib[:in_n])
			append(&want_nest, ']')
		}
		append(&want_i64, '}')
		append(&want_nest, '}')

		got_w, r1, e1 := run_len_first(.Written, &m_i64, map[string]i64, alloc)
		defer delete(got_w, alloc)
		testing.expect(t, r1 == .None && e1 == nil && string(got_w) == string(want_i64[:]))

		got_lf, r2, e2 := run_len_first(.Length_First, &m_i64, map[string]i64, alloc)
		defer delete(got_lf, alloc)
		testing.expect(t, r2 == .None && e2 == nil && string(got_lf) == string(want_i64[:]))

		got_nw, r3, e3 := run_len_first(.Written, &m_nest, map[string][]i64, alloc)
		defer delete(got_nw, alloc)
		testing.expect(t, r3 == .None && e3 == nil && string(got_nw) == string(want_nest[:]))
	}

	// 3. Large map (>= 256 entries, LSD radix path) with shared 7/15-byte prefixes, embedded NULs, and len >= 255 keys!
	{
		owned_keys := make([dynamic]string, 0, 320, alloc)
		defer {
			for k in owned_keys { delete(k, alloc) }
			delete(owned_keys)
		}
		m_big := make(map[string]i64, 320, alloc)
		defer delete(m_big)

		// 100 keys of length 20 sharing first 7 bytes "prefix_" + varying suffix
		for i in 0 ..< 100 {
			b := make([]u8, 20, alloc)
			copy(b[:7], "prefix_")
			copy(b[7:17], "0000000000")
			b[17] = u8('0' + (i / 100) % 10)
			b[18] = u8('0' + (i / 10) % 10)
			b[19] = u8('0' + i % 10)
			s := string(b)
			append(&owned_keys, s)
			m_big[s] = i64(i)
		}
		// 100 keys of length 10 sharing first 7 bytes "nul___\x00" (embedded NUL at byte 6!)
		for i in 0 ..< 100 {
			b := make([]u8, 10, alloc)
			copy(b[:6], "nul___")
			b[6] = 0
			b[7] = u8('0' + (i / 100) % 10)
			b[8] = u8('0' + (i / 10) % 10)
			b[9] = u8('0' + i % 10)
			s := string(b)
			append(&owned_keys, s)
			m_big[s] = i64(1000 + i)
		}
		// 60 short keys of lengths 1..4
		for i in 0 ..< 60 {
			b := make([]u8, 1 + (i % 4), alloc)
			for j in 0 ..< len(b) {
				b[j] = u8('a' + ((i + j * 7) % 26))
			}
			s := string(b)
			append(&owned_keys, s)
			m_big[s] = i64(2000 + i)
		}
		// 20 long keys of lengths 255..274 (testing `top_len >= 255` radix bucket!)
		for i in 0 ..< 20 {
			n := 255 + (i % 5)
			b := make([]u8, n, alloc)
			fill := u8('z' - (i % 5)) // reverse lex order vs length order!
			for j in 0 ..< n { b[j] = fill }
			b[n - 1] = u8('a' + i)
			s := string(b)
			append(&owned_keys, s)
			m_big[s] = i64(3000 + i)
		}

		got_big, rb, eb := run_len_first(.Written, &m_big, map[string]i64, alloc)
		defer delete(got_big, alloc)
		testing.expect(t, rb == .None && eb == nil && len(got_big) > 2)

		// Parse emitted key sequence and verify strict `(len(prev), prev) < (len(cur), cur)` order!
		pos := 1 // skip '{'
		count := 0
		prev := ""
		has_prev := false
		for pos < len(got_big) - 1 {
			testing.expect(t, got_big[pos] == '"')
			pos += 1
			kstart := pos
			for pos < len(got_big) && got_big[pos] != '"' {
				pos += 1
			}
			cur_key := string(got_big[kstart:pos])
			pos += 1 // skip '"'
			testing.expect(t, got_big[pos] == ':')
			pos += 1
			for pos < len(got_big) && got_big[pos] != ',' && got_big[pos] != '}' {
				pos += 1
			}
			if pos < len(got_big) && got_big[pos] == ',' {
				pos += 1
			}
			if has_prev {
				in_order := len(prev) < len(cur_key) || (len(prev) == len(cur_key) && prev < cur_key)
				testing.expectf(t, in_order, "out of CBOR len-first order at #%d: prev(len=%d) vs cur(len=%d)", count, len(prev), len(cur_key))
			}
			prev, has_prev = cur_key, true
			count += 1
		}
		testing.expect_value(t, count, len(m_big))
	}
}
