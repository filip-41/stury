package msgpack_tests

import "base:runtime"
import "core:bytes"
import "core:io"
import "core:math"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:msgpack"
import "stury:testkit"

// Typed `msgpack.marshal`, `marshal_to`, `plan_make`, `unmarshal`, and `msgpack.Raw` tests.

@(private = "file")
Wide_Enum :: enum u64 {
	Zero = 0,
	High = 1 << 63,
}

@(private = "file")
Wide_Bits :: bit_set[0 ..= 100; u128]

@(private = "file")
Choice :: union {
	i64,
	string,
	[2]f64,
}

@(private = "file")
Deep_Link :: struct {
	next: ^Deep_Link,
}

@(private = "file")
Kitchen :: struct {
	z_str:       string,
	a_empty:     string,
	long_utf8:   string,
	omit_str:    string `msgpack:",omitempty"`,
	omit_opt:    Maybe(i64) `msgpack:",omitunset"`,
	flag:        bool,
	nums_i64:    []i64,
	nums_f64:    []f64,
	coords:      [][2]f64,
	small_f32:   f32,
	bits:        Wide_Bits,
	choice:      Choice,
	ptr:         ^i64,
	renamed:     i64 `msgpack:"r"`,
	shared_name: i64 `stury:"shared"`,
	hidden:      i64 `msgpack:"-"`,
	when_at:     time.Time,
	m_str_i64:   map[string]i64,
	m_int_str:   map[int]string,
	m_enum_str:  map[Wide_Enum]string,
}

@(test)
msgpack_marshal_roundtrip_sort_keys_and_sinks :: proc(t: ^testing.T) {
	testkit.deadline(t)
	heap_alloc := context.allocator
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	ptr_v := i64(777)
	v := Kitchen {
		z_str       = "hello",
		a_empty     = "",
		long_utf8   = strings.concatenate({"café_東京_🚀_", strings.repeat("abc", 80)}),
		flag        = true,
		nums_i64    = {0, -1, -32, -33, 127, 128, 255, 256, max(i64), min(i64)},
		nums_f64    = {0.0, -0.0, 0.5, 1.5, 1.1, 100000.0, math.inf_f64(1), math.inf_f64(-1), math.nan_f64()},
		coords      = {{-1.5, 2.5}, {3.0, -4.0}},
		small_f32   = 1.25,
		bits        = {0, 7, 64, 100},
		choice      = [2]f64{1.25, -2.5},
		ptr         = &ptr_v,
		renamed     = 123,
		shared_name = 456,
		hidden      = 999,
		when_at     = time.unix(1_700_000_000, 123_000_000),
	}
	v.m_str_i64["zz"] = 1
	v.m_str_i64["a"] = -2
	v.m_int_str[256] = "two_five_six"
	v.m_int_str[-1] = "neg"
	v.m_enum_str[.Zero] = "z"
	v.m_enum_str[.High] = "h"

	plan, perr := msgpack.plan_make(Kitchen)
	testing.expectf(t, perr == nil, "plan: %v", perr)
	defer msgpack.plan_destroy(&plan)

	for spec in msgpack.Spec {
		for sort_k in ([?]bool{false, true}) {
			item, err := msgpack.marshal(&v, spec, {sort_keys = sort_k}, &plan)
			testing.expectf(t, err == nil, "marshal %v sort=%v: %v", spec, sort_k, err)
			testing.expectf(t, msgpack.validate(item, spec) == nil, "validate %v sort=%v: %v", spec, sort_k, msgpack.validate(item, spec))

			// Verify parity with `msgpack.write(..., {sort_keys = sort_k})` when sorted.
			if sort_k {
				doc, berr := msgpack.build(item, spec, {}, context.temp_allocator)
				testing.expectf(t, berr == nil, "build sorted %v: %v", spec, berr)
				rewritten, _, werr := msgpack.write(&doc, spec, {sort_keys = true}, context.temp_allocator)
				testing.expectf(t, werr == nil && bytes.equal(rewritten, item), "sorted parity %v mismatch", spec)
			}

			back: Kitchen
			uerr := msgpack.unmarshal(item, &back, spec, {plan = &plan})
			testing.expectf(t, uerr == nil, "unmarshal %v: %v", spec, uerr)
			testing.expectf(t, back.z_str == v.z_str && back.a_empty == "" && back.long_utf8 == v.long_utf8, "strings %v", spec)
			testing.expectf(t, back.flag && back.renamed == 123 && back.shared_name == 456 && back.hidden == 0, "scalars %v", spec)
			testing.expectf(t, len(back.nums_i64) == len(v.nums_i64) && back.nums_i64[9] == min(i64), "i64 %v", spec)
			testing.expectf(t, len(back.nums_f64) == len(v.nums_f64) && math.sign_bit(back.nums_f64[1]) && math.is_nan(back.nums_f64[8]) && back.small_f32 == v.small_f32, "floats %v", spec)
			testing.expectf(t, back.bits == v.bits && back.ptr != nil && back.ptr^ == 777 && time.diff(back.when_at, v.when_at) == 0, "bits/ptr/time %v", spec)
			testing.expectf(t, back.m_str_i64["a"] == -2 && back.m_int_str[256] == "two_five_six" && back.m_enum_str[.High] == "h", "maps %v", spec)

			sink: bytes.Buffer
			bytes.buffer_init_allocator(&sink, 0, 0, heap_alloc)
			defer bytes.buffer_destroy(&sink)
			serr := msgpack.marshal_to(bytes.buffer_to_stream(&sink), &v, spec, {sort_keys = sort_k}, &plan)
			testing.expectf(t, serr == nil && bytes.equal(bytes.buffer_to_bytes(&sink), item), "marshal_to %v mismatch", spec)
		}
	}
}

@(test)
msgpack_marshal_errors_deep_and_oom :: proc(t: ^testing.T) {
	testkit.deadline(t)
	heap_alloc := context.allocator
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	// Invalid UTF-8 refused as `.No_Spelling` across inline (<=192 B) and long (>192 B) paths.
	for bad_s in ([?]string{
		"\x80",
		"ok\x80",
		"abcd\xff",
		"01234567\xfe",
		strings.concatenate({strings.repeat("a", 20), "\xc3\x28"}),
		strings.concatenate({strings.repeat("a", 240), "\x80"}),
	}) {
		s := bad_s
		_, berr := msgpack.marshal(&s)
		r, rok := berr.(msgpack.Refused)
		testing.expectf(t, rok && r.why == .No_Spelling, "bad utf8 len=%d: %v", len(s), berr)
	}

	// `Raw` field refused as `Bad_Option`.
	Raw_Holder :: struct {
		raw: msgpack.Raw,
	}
	rh_in := Raw_Holder{raw = msgpack.Raw("abc")}
	_, rerr := msgpack.marshal(&rh_in)
	rb, rbok := rerr.(tape.Bad_Option)
	testing.expectf(t, rbok && rb.option == "raw", "raw marshal: %v", rerr)

	// Invalid spec / options / node / nil value / empty sink / mismatched plan
	good := i64(1)
	_, bad_opt := msgpack.marshal(&good, .Msgpack, {indent = 2})
	testing.expect(t, bad_opt != nil)
	_, bad_node := msgpack.marshal(&good, .Msgpack, {node = 1})
	testing.expect(t, bad_node != nil)
	_, bad_spec := msgpack.marshal(&good, msgpack.Spec(99))
	testing.expect(t, bad_spec != nil)
	_, bad_nil := msgpack.marshal((^i64)(nil))
	testing.expect(t, bad_nil != nil)
	testing.expect(t, msgpack.marshal_to({}, &good) != nil)

	other_plan, _ := msgpack.plan_make(Kitchen)
	defer msgpack.plan_destroy(&other_plan)
	_, wrong_plan := msgpack.marshal(&good, .Msgpack, {}, &other_plan)
	testing.expect(t, wrong_plan != nil)

	// Deep nesting past DEFAULT_DEPTH refused without stack overflow
	deep_head: Deep_Link
	cur := &deep_head
	for _ in 0 ..< tape.DEFAULT_DEPTH + 10 {
		cur.next = new(Deep_Link)
		cur = cur.next
	}
	_, derr := msgpack.marshal(&deep_head, .Compact)
	dr, dok := derr.(msgpack.Refused)
	testing.expectf(t, dok && dr.why == .Malformed, "deep: %v", derr)

	// `msgpack.Raw` typed read preserves raw bytes and rejects malformed inner items
	rsrc := testkit.hex("81 a3 726177 92 01 d6 ff 514b67b0")
	rh: Raw_Holder
	testing.expect_value(t, msgpack.unmarshal(rsrc, &rh, allocator = context.temp_allocator), nil)
	testing.expect_value(t, string(rh.raw), string(testkit.hex("92 01 d6 ff 514b67b0")))

	bad_raw := testkit.hex("81 a3 726177 c1")
	rh_bad: Raw_Holder
	testing.expect(t, msgpack.unmarshal(bad_raw, &rh_bad, allocator = context.temp_allocator) != nil)

	// Failing sink with long enum map values exercises `mp_put_string_sync` + sticky `out.err` without OOB.
	Long_Enum :: enum i64 {
		A                                              = 1,
		Very_Long_Enum_Key_Name_Over_Thirty_Two_Bytes_ = 2,
	}
	em := make(map[Long_Enum]string)
	em[.A] = strings.repeat("x", write.SINK_BYTES + 256)
	em[.Very_Long_Enum_Key_Name_Over_Thirty_Two_Bytes_] = "tail"
	fail_sink := io.Writer {
		procedure = proc(data: rawptr, mode: io.Stream_Mode, p: []u8, offset: i64, whence: io.Seek_From) -> (i64, io.Error) {
			return 0, .EOF
		},
	}
	serr := msgpack.marshal_to(fail_sink, &em)
	io_err, is_io := serr.(io.Error)
	testing.expectf(t, is_io && io_err == .EOF, "failing sink enum map: %v", serr)

	// OOM sweep across marshal (with flat struct when `plan == nil` and with precompiled plan on `Kitchen`)
	context.allocator = heap_alloc
	Flat_Record :: struct {
		a, b, c, d, e, f, g, h: i64,
		name:                   string,
	}
	fr := Flat_Record{a = 1, b = -2, c = 300, name = "ok"}
	Sweep_Flat :: struct {
		v: ^Flat_Record,
	}
	run_marshal_flat :: proc(data: rawptr, a: runtime.Allocator) {
		s := (^Sweep_Flat)(data)
		out, err := msgpack.marshal(s.v, .Compact, {sort_keys = true}, nil, a)
		if err == nil {
			delete(out, a)
		} else {
			_ = err.(runtime.Allocator_Error)
		}
	}
	sw := testkit.sweep_failures(run_marshal_flat, &Sweep_Flat{&fr})
	testing.expectf(t, sw.bad == 0 && sw.refused >= 1, "marshal flat OOM sweep: %v", sw)

	kplan, _ := msgpack.plan_make(Kitchen, {}, heap_alloc)
	defer msgpack.plan_destroy(&kplan)
	kv := Kitchen{z_str = "abc", nums_i64 = {1, 2, 3}}
	Sweep_Kit :: struct {
		v:    ^Kitchen,
		plan: ^msgpack.Plan,
	}
	run_marshal_kit :: proc(data: rawptr, a: runtime.Allocator) {
		s := (^Sweep_Kit)(data)
		out, err := msgpack.marshal(s.v, .Compact, {sort_keys = true}, s.plan, a)
		if err == nil {
			delete(out, a)
		} else {
			_ = err.(runtime.Allocator_Error)
		}
	}
	swk := testkit.sweep_failures(run_marshal_kit, &Sweep_Kit{&kv, &kplan})
	testing.expectf(t, swk.bad == 0 && swk.refused >= 1, "marshal Kitchen OOM sweep: %v", swk)

	// `mem.nil_allocator()` and zero `runtime.Allocator{}` return `.Out_Of_Memory` cleanly under `sort_keys`.
	for bad_alloc in ([?]runtime.Allocator{mem.nil_allocator(), {}}) {
		_, aerr := msgpack.marshal(&kv, .Compact, {sort_keys = true}, &kplan, bad_alloc)
		ae, is_ae := aerr.(runtime.Allocator_Error)
		testing.expectf(t, is_ae && ae == .Out_Of_Memory, "nil/zero alloc: %v", aerr)
	}

	// Short-returning resize allocator forces `write.room` to drop `out.buf` to `nil`; must return `.Out_Of_Memory` without NULL deref.
	Short_Marshal_Alloc :: struct {
		backing: runtime.Allocator,
		resizes: int,
	}
	make_short :: proc(s: ^Short_Marshal_Alloc) -> runtime.Allocator {
		return {
			data = s,
			procedure = proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) {
				s := (^Short_Marshal_Alloc)(data)
				if mode == .Resize || mode == .Resize_Non_Zeroed {
					s.resizes += 1
					if old_memory != nil {
						runtime.mem_free_with_size(old_memory, old_size, s.backing, loc)
					}
					return runtime.mem_alloc(64, max(alignment, 1), s.backing, loc)
				}
				return s.backing.procedure(s.backing.data, mode, size, alignment, old_memory, old_size, loc)
			},
		}
	}
	Row :: struct {
		long_s: string,
		utf8_s: string,
		n:      i64,
	}
	rows := make([]Row, 200, heap_alloc)
	defer delete(rows, heap_alloc)
	long_240 := strings.repeat("0123456789abcdef", 15, heap_alloc)
	defer delete(long_240, heap_alloc)
	for i in 0 ..< len(rows) {
		rows[i] = {
			long_s = long_240,
			utf8_s = "café-🚀-0123456789abcdef",
			n      = i64(i),
		}
	}
	rplan, rperr := msgpack.plan_make([]Row, {}, heap_alloc)
	testing.expect(t, rperr == nil)
	defer msgpack.plan_destroy(&rplan)
	for opts in ([?]msgpack.Write_Options{{}, {sort_keys = true}}) {
		sa := Short_Marshal_Alloc{backing = heap_alloc}
		_, aerr := msgpack.marshal(&rows, .Compact, opts, &rplan, make_short(&sa))
		ae, is_ae := aerr.(runtime.Allocator_Error)
		testing.expectf(t, is_ae && ae == .Out_Of_Memory && sa.resizes > 0, "short-resize marshal opts=%v: %v (resizes=%d)", opts, aerr, sa.resizes)
	}
}

@(test)
msgpack_marshal_scratch_allocator_and_sorted_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)
	heap_alloc := context.allocator

	Single_Buf_Alloc :: struct {
		buf:     []u8,
		allocs:  int,
		resizes: int,
		frees:   int,
	}
	single_buf_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) {
		s := (^Single_Buf_Alloc)(data)
		#partial switch mode {
		case .Alloc, .Alloc_Non_Zeroed:
			s.allocs += 1
			if size > len(s.buf) {
				return nil, .Out_Of_Memory
			}
			return s.buf[:size], nil
		case .Resize, .Resize_Non_Zeroed:
			s.resizes += 1
			if size > len(s.buf) {
				return nil, .Out_Of_Memory
			}
			return s.buf[:size], nil
		case .Free:
			s.frees += 1
		}
		return nil, nil
	}

	Inner :: struct {
		a: int,
		b: string,
	}
	Wide_Struct :: struct {
		z01, z02, z03, z04, z05, z06, z07, z08, z09, z10: i64,
		y01, y02, y03, y04, y05, y06, y07, y08, y09, y10: i64,
		x01, x02, x03, x04, x05, x06, x07, x08, x09, x10: i64,
		w01, w02, w03, w04, w05, w06, w07, w08, w09, w10: i64,
		v01, v02, v03, v04, v05, v06, v07, v08, v09, v10: i64,
		u01, u02, u03, u04, u05, u06, u07, u08, u09, u10: i64,
		t01, t02, t03, t04, t05, t06, t07, t08, t09, t10: i64,
		a_tail:                                            string,
	}
	Omit_Row :: struct {
		zeta:  i64 `msgpack:",omitempty"`,
		alpha: string `msgpack:",omitempty"`,
		mid:   bool `msgpack:",omitempty"`,
	}
	Big_Sorted :: struct {
		z_wide:   Wide_Struct,
		m_str:    map[string]string,
		m_int:    map[string]i64,
		m_struct: map[string]Inner,
		m_i64k:   map[i64]string,
		a_rows:   []Omit_Row,
	}

	data_arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&data_arena, heap_alloc, heap_alloc, 64 * 1024)
	defer mem.dynamic_arena_destroy(&data_arena)
	da := mem.dynamic_arena_allocator(&data_arena)

	bs: Big_Sorted
	bs.z_wide.z01 = 1
	bs.z_wide.t01 = 70
	bs.z_wide.a_tail = "end"
	bs.a_rows = make([]Omit_Row, 4, da)
	bs.a_rows[0] = {zeta = 9, alpha = "first"}
	bs.a_rows[1] = {}
	bs.a_rows[2] = {mid = true}
	bs.a_rows[3] = {zeta = 1, alpha = "last", mid = true}

	bs.m_str = make(map[string]string, 400, da)
	bs.m_int = make(map[string]i64, 400, da)
	bs.m_struct = make(map[string]Inner, 400, da)
	bs.m_i64k = make(map[i64]string, 64, da)

	edge_keys := [?]string{
		"",
		"a",
		"a\x00",
		"a\x00a",
		"a\x00b",
		"1234567",
		"1234567\x00x",
		"1234567\x00y",
		"12345678",
		"12345678\x00",
		"12345678\x00a",
		"12345678\x00b",
		"12345678\x00\x00\x00\x00\x00\x00\x00\x00a",
		"12345678\x00\x00\x00\x00\x00\x00\x00\x00b",
		"123456789",
		"123456780",
		"same_prefix_over_sixteen_bytes_001",
		"same_prefix_over_sixteen_bytes_002",
		"same_prefix_over_sixteen_bytes_000",
	}
	for ek, idx in edge_keys {
		bs.m_str[ek] = ek
		bs.m_int[ek] = i64(idx)
		bs.m_struct[ek] = {a = idx, b = "e"}
	}
	for i in 0 ..< 320 {
		nbuf: [32]u8
		d := strconv.write_int(nbuf[:], i64(1000 + i), 10)
		k := strings.concatenate({"shared_pfx_0", d}, da)
		bs.m_str[k] = d
		bs.m_int[k] = i64(i)
		bs.m_struct[k] = {a = i, b = d}
	}
	for k in ([?]i64{min(i64), -100, -9, -1, 0, 1, 9, 10, 2, 100, max(i64)}) {
		bs.m_i64k[k] = "v"
	}

	plan, perr := msgpack.plan_make(Big_Sorted, {}, heap_alloc)
	testing.expect(t, perr == nil)
	defer msgpack.plan_destroy(&plan)

	out_backing := make([]u8, 256 * 1024, heap_alloc)
	defer delete(out_backing, heap_alloc)

	tf := testkit.Failing{backing = context.temp_allocator, fail_at = -1}
	saved_temp := context.temp_allocator
	context.temp_allocator = testkit.failing_allocator(&tf)
	defer context.temp_allocator = saved_temp

	for spec in msgpack.Spec {
		sba := Single_Buf_Alloc{buf = out_backing}
		out_alloc := runtime.Allocator{single_buf_proc, &sba}

		scratch_track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&scratch_track, heap_alloc)
		defer mem.tracking_allocator_destroy(&scratch_track)

		context.allocator = mem.tracking_allocator(&scratch_track)
		raw, merr := msgpack.marshal(&bs, spec, {sort_keys = true}, &plan, out_alloc)
		context.allocator = heap_alloc
		testing.expectf(t, merr == nil && len(raw) > 0, "single-buf sorted marshal spec=%v: %v", spec, merr)
		testing.expectf(t, sba.allocs == 1 && sba.frees == 0, "output alloc got scratch spec=%v: allocs=%d resizes=%d frees=%d", spec, sba.allocs, sba.resizes, sba.frees)
		testing.expectf(t, scratch_track.total_allocation_count > 0 && len(scratch_track.allocation_map) == 0 && len(scratch_track.bad_free_array) == 0,
			"scratch tracking spec=%v: total=%d leaked=%d bad_frees=%d", spec, scratch_track.total_allocation_count, len(scratch_track.allocation_map), len(scratch_track.bad_free_array))

		doc, berr := msgpack.build(raw, spec, {}, heap_alloc)
		testing.expectf(t, berr == nil, "build sorted big spec=%v: %v", spec, berr)
		defer msgpack.destroy(&doc)
		want, _, werr := msgpack.write(&doc, spec, {sort_keys = true}, heap_alloc)
		testing.expectf(t, werr == nil && bytes.equal(want, raw), "sorted parity mismatch spec=%v: werr=%v len=%d/%d", spec, werr, len(raw), len(want))
		delete(want, heap_alloc)
	}
	testing.expect_value(t, tf.count, 0)

	// Zero `context.allocator = {}` falls back cleanly to the caller's output `allocator`.
	{
		saved := context.allocator
		context.allocator = {}
		raw, merr := msgpack.marshal(&bs, .Compact, {sort_keys = true}, &plan, heap_alloc)
		context.allocator = saved
		testing.expectf(t, merr == nil && len(raw) > 0, "zero context.allocator fallback: %v", merr)
		delete(raw, heap_alloc)
	}

	// Sorted flat string maps: invalid UTF-8 key/value refusal and failing sink propagation.
	{
		bad_k := make(map[string]string, 4, da)
		bad_k["ok"] = "v"
		bad_k["bad\xff"] = "v"
		_, err := msgpack.marshal(&bad_k, .Msgpack, {sort_keys = true}, nil, heap_alloc)
		r, ok := err.(write.Refused)
		testing.expectf(t, ok && r.why == .No_Spelling, "sorted map[string]string bad key: %v", err)

		bad_v := make(map[string]string, 4, da)
		bad_v["a"] = "ok"
		bad_v["b"] = "bad\xfe"
		_, err = msgpack.marshal(&bad_v, .Msgpack, {sort_keys = true}, nil, heap_alloc)
		r, ok = err.(write.Refused)
		testing.expectf(t, ok && r.why == .No_Spelling, "sorted map[string]string bad val: %v", err)

		bad_ik := make(map[string]i64, 4, da)
		bad_ik["bad\x80"] = 1
		_, err = msgpack.marshal(&bad_ik, .Msgpack, {sort_keys = true}, nil, heap_alloc)
		r, ok = err.(write.Refused)
		testing.expectf(t, ok && r.why == .No_Spelling, "sorted map[string]i64 bad key: %v", err)

		fail_sink := io.Writer {
			procedure = proc(data: rawptr, mode: io.Stream_Mode, p: []u8, offset: i64, whence: io.Seek_From) -> (i64, io.Error) {
				return 0, .EOF
			},
		}
		serr := msgpack.marshal_to(fail_sink, &bs, .Compact, {sort_keys = true}, &plan, heap_alloc)
		io_err, is_io := serr.(io.Error)
		testing.expectf(t, is_io && io_err == .EOF, "sorted big failing sink: %v", serr)
	}
}
