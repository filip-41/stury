// Shared typed-marshal fixtures and format-agnostic law helpers (single-buffer scratch isolation,
// sorted wide-struct/radix-map fixtures, failing-sink propagation, short-resize OOM, and UTF-8 map refusals).
package testkit

import "base:runtime"
import "core:io"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:testing"
import "stury:lib/ops/write"

Marshal_Inner :: struct {
	a: int,
	b: string,
}

Marshal_Chain :: struct {
	next: ^Marshal_Chain,
}

marshal_fill_chain :: proc(head: ^Marshal_Chain, depth: int, allocator := context.allocator) {
	at := head
	for _ in 0 ..< depth {
		at.next = new(Marshal_Chain, allocator)
		at = at.next
	}
}

Marshal_Long_Enum :: enum i64 {
	A                                              = 1,
	Very_Long_Enum_Key_Name_Over_Thirty_Two_Bytes_ = 2,
}

Marshal_Row :: struct {
	long_s: string,
	utf8_s: string,
	n:      i64,
}

marshal_make_rows :: proc(count: int, long_s, utf8_s: string, allocator := context.allocator) -> []Marshal_Row {
	rows := make([]Marshal_Row, count, allocator)
	for i in 0 ..< count {
		rows[i] = {long_s = long_s, utf8_s = utf8_s, n = i64(i)}
	}
	return rows
}

// Struct with > 64 fields in reverse alphabetical order so sorted-struct prep spills past inline capacity.
Marshal_Wide_Struct :: struct {
	z01, z02, z03, z04, z05, z06, z07, z08, z09, z10: i64,
	y01, y02, y03, y04, y05, y06, y07, y08, y09, y10: i64,
	x01, x02, x03, x04, x05, x06, x07, x08, x09, x10: i64,
	w01, w02, w03, w04, w05, w06, w07, w08, w09, w10: i64,
	v01, v02, v03, v04, v05, v06, v07, v08, v09, v10: i64,
	u01, u02, u03, u04, u05, u06, u07, u08, u09, u10: i64,
	t01, t02, t03, t04, t05, t06, t07, t08, t09, t10: i64,
	a_tail:                                           string,
}

Marshal_Omit_Row :: struct {
	zeta:  i64    `stury:",omitempty"`,
	alpha: string `stury:",omitempty"`,
	mid:   bool   `stury:",omitempty"`,
}

Marshal_Big_Sorted :: struct {
	z_wide:   Marshal_Wide_Struct,
	m_str:    map[string]string,
	m_int:    map[string]i64,
	m_struct: map[string]Marshal_Inner,
	m_i64k:   map[i64]string,
	a_rows:   []Marshal_Omit_Row,
}

// Populates `bs` in `da` with >= 300 map entries exercising radix sort, shared >8-byte prefixes,
// exact 8-byte boundaries, embedded NULs, wide struct fields, omitempty rows, and signed i64 keys.
marshal_big_sorted_init :: proc(bs: ^Marshal_Big_Sorted, da: runtime.Allocator) {
	bs.z_wide.z01 = 1
	bs.z_wide.t01 = 70
	bs.z_wide.a_tail = "end"
	bs.a_rows = make([]Marshal_Omit_Row, 4, da)
	bs.a_rows[0] = {zeta = 9, alpha = "first"}
	bs.a_rows[1] = {}
	bs.a_rows[2] = {mid = true}
	bs.a_rows[3] = {zeta = 1, alpha = "last", mid = true}

	bs.m_str = make(map[string]string, 400, da)
	bs.m_int = make(map[string]i64, 400, da)
	bs.m_struct = make(map[string]Marshal_Inner, 400, da)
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
		d_tmp := strconv.write_int(nbuf[:], i64(1000 + i), 10)
		k := strings.concatenate({"shared_pfx_0", d_tmp}, da)
		d := k[len("shared_pfx_0"):]
		bs.m_str[k] = d
		bs.m_int[k] = i64(i)
		bs.m_struct[k] = {a = i, b = d}
	}
	for k in ([?]i64{min(i64), -100, -9, -1, 0, 1, 9, 10, 2, 100, max(i64)}) {
		bs.m_i64k[k] = "v"
	}
}

// Exercises `map[Marshal_Long_Enum]string` into a failing sink (`eof_sink`) with value > `write.SINK_BYTES`,
// verifying sticky `out.err` propagates `io.Error.EOF` without OOB.
marshal_expect_long_enum_eof_sink :: proc(
	t: ^testing.T,
	marshal_to_fn: proc(w: io.Writer, m: ^map[Marshal_Long_Enum]string) -> write.Error,
	loc := #caller_location,
) {
	em := make(map[Marshal_Long_Enum]string)
	em[.A] = strings.repeat("x", write.SINK_BYTES + 256)
	em[.Very_Long_Enum_Key_Name_Over_Thirty_Two_Bytes_] = "tail"
	serr := marshal_to_fn(eof_sink(), &em)
	io_err, is_io := serr.(io.Error)
	testing.expectf(t, is_io && io_err == .EOF, "failing sink enum map: %v", serr, loc = loc)
}

// Runs `marshal_fn` with a `Single_Buf_Alloc` output allocator and a `Tracking_Allocator` as `context.allocator`
// (scratch), asserting that the output allocator sees exactly 1 allocation and 0 frees, scratch allocations are all
// freed cleanly, and `verify_parity` succeeds.
marshal_expect_single_buf_sorted :: proc(
	t: ^testing.T,
	out_backing: []u8,
	heap_alloc: runtime.Allocator,
	label: string,
	ctx: rawptr,
	marshal_fn: proc(ctx: rawptr, out_alloc: runtime.Allocator) -> ([]u8, write.Error),
	verify_parity: proc(t: ^testing.T, ctx: rawptr, raw: []u8, heap_alloc: runtime.Allocator, loc: runtime.Source_Code_Location),
	loc := #caller_location,
) {
	sba := Single_Buf_Alloc{buf = out_backing}
	out_alloc := single_buf_allocator(&sba)

	scratch_track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&scratch_track, heap_alloc)
	defer mem.tracking_allocator_destroy(&scratch_track)

	saved := context.allocator
	context.allocator = mem.tracking_allocator(&scratch_track)
	raw, merr := marshal_fn(ctx, out_alloc)
	context.allocator = saved
	testing.expectf(t, merr == nil && len(raw) > 0, "single-buf sorted marshal %s: %v", label, merr, loc = loc)
	testing.expectf(t, sba.allocs == 1 && sba.frees == 0, "output alloc got scratch %s: allocs=%d resizes=%d frees=%d", label, sba.allocs, sba.resizes, sba.frees, loc = loc)
	testing.expectf(t, scratch_track.total_allocation_count > 0 && len(scratch_track.allocation_map) == 0 && len(scratch_track.bad_free_array) == 0,
		"scratch tracking %s: total=%d leaked=%d bad_frees=%d", label, scratch_track.total_allocation_count, len(scratch_track.allocation_map), len(scratch_track.bad_free_array), loc = loc)
	if merr == nil {
		verify_parity(t, ctx, raw, heap_alloc, loc)
	}
}

// Verifies zero `context.allocator = {}` falls back cleanly to the caller's output allocator.
marshal_expect_zero_context_fallback :: proc(
	t: ^testing.T,
	heap_alloc: runtime.Allocator,
	ctx: rawptr,
	marshal_fn: proc(ctx: rawptr, out_alloc: runtime.Allocator) -> ([]u8, write.Error),
	loc := #caller_location,
) {
	saved := context.allocator
	context.allocator = {}
	raw, merr := marshal_fn(ctx, heap_alloc)
	context.allocator = saved
	testing.expectf(t, merr == nil && len(raw) > 0, "zero context.allocator fallback: %v", merr, loc = loc)
	delete(raw, heap_alloc)
}

// Verifies sorted flat string maps refuse invalid UTF-8 keys and values with `write.Refused{.No_Spelling}`.
marshal_expect_sorted_bad_utf8_maps :: proc(
	t: ^testing.T,
	da: runtime.Allocator,
	heap_alloc: runtime.Allocator,
	marshal_str_map: proc(m: ^map[string]string, a: runtime.Allocator) -> ([]u8, write.Error),
	marshal_i64_map: proc(m: ^map[string]i64, a: runtime.Allocator) -> ([]u8, write.Error),
	loc := #caller_location,
) {
	bad_k := make(map[string]string, 4, da)
	bad_k["ok"] = "v"
	bad_k["bad\xff"] = "v"
	_, err := marshal_str_map(&bad_k, heap_alloc)
	r, ok := err.(write.Refused)
	testing.expectf(t, ok && r.why == .No_Spelling, "sorted map[string]string bad key: %v", err, loc = loc)

	bad_v := make(map[string]string, 4, da)
	bad_v["a"] = "ok"
	bad_v["b"] = "bad\xfe"
	_, err = marshal_str_map(&bad_v, heap_alloc)
	r, ok = err.(write.Refused)
	testing.expectf(t, ok && r.why == .No_Spelling, "sorted map[string]string bad val: %v", err, loc = loc)

	bad_ik := make(map[string]i64, 4, da)
	bad_ik["bad\x80"] = 1
	_, err = marshal_i64_map(&bad_ik, heap_alloc)
	r, ok = err.(write.Refused)
	testing.expectf(t, ok && r.why == .No_Spelling, "sorted map[string]i64 bad key: %v", err, loc = loc)
}

// Runs a `sweep_failures` allocation-failure sweep over a marshal callback (setting `context.allocator = a` during the
// call; when `split_out_alloc.procedure != nil`, passes `split_out_alloc` as the output allocator to test scratch-only OOM).
marshal_expect_oom_sweep :: proc(
	t: ^testing.T,
	label: string,
	ctx: rawptr,
	marshal_fn: proc(ctx: rawptr, out_alloc: runtime.Allocator) -> ([]u8, write.Error),
	split_out_alloc := runtime.Allocator{},
	loc := #caller_location,
) {
	Sweep_Ctx :: struct {
		ctx:             rawptr,
		marshal_fn:      proc(ctx: rawptr, out_alloc: runtime.Allocator) -> ([]u8, write.Error),
		split_out_alloc: runtime.Allocator,
	}
	sc := Sweep_Ctx{ctx, marshal_fn, split_out_alloc}
	sw := sweep_failures(proc(data: rawptr, a: runtime.Allocator) {
		s := (^Sweep_Ctx)(data)
		saved := context.allocator
		context.allocator = a
		defer context.allocator = saved
		out_a := s.split_out_alloc if s.split_out_alloc.procedure != nil else a
		out, err := s.marshal_fn(s.ctx, out_a)
		if err == nil {
			delete(out, out_a)
		} else {
			_ = err.(runtime.Allocator_Error)
		}
	}, &sc)
	testing.expectf(t, sw.bad == 0 && sw.refused >= 1, "%s OOM sweep: %v", label, sw, loc = loc)
}

// Verifies `Short_Resize_Alloc` causes a marshal callback to fail cleanly with `.Out_Of_Memory`.
marshal_expect_short_resize :: proc(
	t: ^testing.T,
	label: string,
	backing: runtime.Allocator,
	ctx: rawptr,
	marshal_fn: proc(ctx: rawptr, out_alloc: runtime.Allocator) -> ([]u8, write.Error),
	loc := #caller_location,
) {
	sa := Short_Resize_Alloc{backing = backing}
	out, aerr := marshal_fn(ctx, short_resize_allocator(&sa))
	if aerr == nil {
		delete(out, short_resize_allocator(&sa))
	}
	ae, is_ae := aerr.(runtime.Allocator_Error)
	testing.expectf(t, is_ae && ae == .Out_Of_Memory && sa.resizes > 0, "short-resize %s: %v (resizes=%d)", label, aerr, sa.resizes, loc = loc)
}

// Configuration for `marshal_expect_oom_and_sink_suite`.
Marshal_OOM_Suite :: struct {
	label:              string,
	ctx:                rawptr,
	heap_alloc:         runtime.Allocator,
	marshal_fn:         proc(ctx: rawptr, out_alloc: runtime.Allocator) -> ([]u8, write.Error),
	marshal_to_fn:      proc(ctx: rawptr, w: io.Writer, a: runtime.Allocator) -> write.Error, // optional
	check_oom_sweep:    bool,
	check_nil_zero:     bool,
	check_nil_zero_to:  bool,
	check_eof_sink:     bool,
	check_short_resize: bool,
}

// Runs the shared typed-marshal OOM and failing-sink assertions requested in `s`.
marshal_expect_oom_and_sink_suite :: proc(t: ^testing.T, s: Marshal_OOM_Suite, loc := #caller_location) {
	heap := s.heap_alloc if s.heap_alloc.procedure != nil else context.allocator
	if s.check_oom_sweep && s.marshal_fn != nil {
		marshal_expect_oom_sweep(t, s.label, s.ctx, s.marshal_fn, {}, loc)
	}
	if s.check_nil_zero && s.marshal_fn != nil {
		for bad_alloc in ([?]runtime.Allocator{mem.nil_allocator(), {}}) {
			_, aerr := s.marshal_fn(s.ctx, bad_alloc)
			ae, is_ae := aerr.(runtime.Allocator_Error)
			testing.expectf(t, is_ae && ae == .Out_Of_Memory, "%s nil/zero alloc: %v", s.label, aerr, loc = loc)
		}
	}
	if s.check_nil_zero_to && s.marshal_to_fn != nil {
		for bad_alloc in ([?]runtime.Allocator{mem.nil_allocator(), {}}) {
			err := s.marshal_to_fn(s.ctx, nop_sink(), bad_alloc)
			ae, is_ae := err.(runtime.Allocator_Error)
			testing.expectf(t, is_ae && ae == .Out_Of_Memory, "%s nil/zero marshal_to: %v", s.label, err, loc = loc)
		}
	}
	if s.check_eof_sink && s.marshal_to_fn != nil {
		serr := s.marshal_to_fn(s.ctx, eof_sink(), heap)
		io_err, is_io := serr.(io.Error)
		testing.expectf(t, is_io && io_err == .EOF, "%s failing sink: %v", s.label, serr, loc = loc)
	}
	if s.check_short_resize && s.marshal_fn != nil {
		marshal_expect_short_resize(t, s.label, heap, s.ctx, s.marshal_fn, loc)
	}
}
