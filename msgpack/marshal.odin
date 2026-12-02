package msgpack

import "base:intrinsics"
import "base:runtime"
import "core:encoding/endian"
import "core:io"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/ops/write"

// Typed serialization directly from an Odin value into MessagePack wire bytes via `typed.marshal_direct`.
// Emits canonical shortest MessagePack (valid under both `.Msgpack` and `.Compact`), supporting `NaN`/`Inf`/`-Inf`/`-0.0`,
// `time.Time` (encoded as MessagePack Timestamp `ext -1`), enums, bit_sets, unions, `Maybe`, `opts.sort_keys`,
// `omitempty`/`omitunset`, and streaming sinks.

// Writes `value` of type `T` as MessagePack of `spec` in a buffer from `allocator` that the caller owns.
// `plan` is an optional precompiled `Plan` from `plan_make`; when nil, a one-shot plan is built and freed on return.
marshal :: proc(value: ^$T, spec := Spec.Msgpack, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> (item: []u8, err: Write_Error) {
	return marshal_run({}, value, T, spec, opts, plan, allocator)
}

// `marshal` into `sink`, through a buffer of `write.SINK_BYTES` from `allocator`. On a refusal or a failed sink the
// sink may hold a prefix of the item.
marshal_to :: proc(sink: io.Writer, value: ^$T, spec := Spec.Msgpack, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> Write_Error {
	if sink.procedure == nil {
		return tape.Bad_Option{"sink"}
	}
	_, err := marshal_run(sink, value, T, spec, opts, plan, allocator)
	return err
}

// Guaranteed free bytes ahead of `p` when `uintptr(p) <= uintptr(limit)`.
// Covers pre-encoded key (<= 254 B) + inline string value (<= 194 B) = 448 B,
// or flat `map[string]string` inline key + value (2 * 194 = 388 B).
@(private)
MP_SLOP :: 512
// Maximum byte length written inline by `mp_put_string_inline` (2-byte `str 8` head + 192 B = 194 B).
@(private)
MP_INLINE_STR_MAX :: 192
// Maximum byte length pre-encoded by `msgpack_key` (2-byte `str 8` head + 248 B = 250 B <= max(u8)).
@(private = "file")
MP_FAST_KEY_MAX :: 248

#assert(MP_SLOP <= write.ROOM_MAX)
#assert(2 + MP_FAST_KEY_MAX <= int(max(u8)))
#assert((2 + MP_FAST_KEY_MAX) + (2 + MP_INLINE_STR_MAX) <= MP_SLOP)
#assert(2 * (2 + MP_INLINE_STR_MAX) <= MP_SLOP)
#assert((2 + 252) + (2 + MP_INLINE_STR_MAX) <= MP_SLOP)

// Pre-encodes a valid UTF-8 struct member key (`<= MP_FAST_KEY_MAX` B) as MessagePack `fixstr`/`str 8` + bytes.
@(private)
msgpack_key :: proc "contextless" (name: string, dst: []u8) -> int #no_bounds_check {
	n := len(name)
	if n > MP_FAST_KEY_MAX {
		return 0
	}
	if _, ok := kernel.utf8_valid_fast(transmute([]u8)name); !ok {
		return 0
	}
	head := 1 if n <= 31 else 2
	total := head + n
	if dst == nil {
		return total
	}
	h := encode_str_head(raw_data(dst), u32(n))
	if n > 0 {
		intrinsics.mem_copy_non_overlapping(raw_data(dst)[h:], raw_data(name), n)
	}
	return total
}

// Compact 24-byte sorted map key (`dec_len == 0` => `text.s`, `1..=20` => `dec.buf[:dec_len]`).
@(private = "file")
Msgpack_Sort_Key :: struct #raw_union {
	text: struct {
		s:       string,
		pad:     [23 - size_of(string)]u8,
		dec_len: u8,
	},
	dec:  struct {
		buf:     [23]u8,
		dec_len: u8,
	},
}
#assert(size_of(Msgpack_Sort_Key) == 24)

@(private)
Fast_Msgpack :: struct {
	out:         write.Out,
	oom_scratch: [^]u8,
}

@(private = "file")
marshal_run :: proc(sink: io.Writer, value: rawptr, T: typeid, spec: Spec, opts: Write_Options, plan: ^Plan, allocator: runtime.Allocator) -> (item: []u8, err: Write_Error) {
	if err = check_write_opts(u8(spec), opts); err != nil {
		return nil, err
	}
	if opts.node != tape.ROOT {
		return nil, tape.Bad_Option{"node"}
	}
	fm: Fast_Msgpack
	oom_buf: [MP_SLOP]u8 = ---
	fm.oom_scratch = &oom_buf[0]
	defer fm.oom_scratch = nil
	if e := write.out_start(&fm.out, allocator, sink, 0); e != nil {
		return nil, e
	}
	scratch := context.allocator
	if scratch.procedure == nil {
		scratch = allocator
	}
	if err = marshal_out(&fm, value, T, opts, plan, scratch); err != nil {
		write.out_drop(&fm.out)
		return nil, err
	}
	return write.out_finish(&fm.out)
}

@(private = "file")
marshal_out :: proc(fm: ^Fast_Msgpack, value: rawptr, T: typeid, opts: Write_Options, plan: ^Plan, allocator: runtime.Allocator) -> Write_Error {
	refusal: typed.Marshal_Refusal
	err: tape.Error
	if opts.sort_keys {
		refusal, err = marshal_mode(fm, value, T, plan, true, allocator)
	} else {
		refusal, err = marshal_mode(fm, value, T, plan, false, allocator)
	}
	if fm.out.err != nil {
		return fm.out.err
	}
	if err != nil {
		return write.typed_error(err)
	}
	if refusal != .None {
		why := write.Refusal.No_Spelling if refusal == .No_Spelling else write.Refusal.Malformed
		return write.Refused{0, why}
	}
	return fm.out.err
}

@(private = "file")
marshal_mode :: #force_no_inline proc(
	fm: ^Fast_Msgpack,
	value: rawptr,
	T: typeid,
	plan: ^Plan,
	$SORT_KEYS: bool,
	allocator: runtime.Allocator,
) -> (typed.Marshal_Refusal, tape.Error) {
	ORDER :: typed.Key_Order.Text when SORT_KEYS else typed.Key_Order.None

	noop_close :: #force_inline proc(_: ^Fast_Msgpack, buf, p, limit: [^]u8, _: bool, _: u32, _: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		return buf, p, limit
	}
	noop_sep :: #force_inline proc(_: ^Fast_Msgpack, buf, p, limit: [^]u8, _: ^u32, _: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		return buf, p, limit, false
	}
	noop_key_after :: #force_inline proc "contextless" (p: [^]u8) -> [^]u8 #no_bounds_check {
		return p
	}
	put_fast_key :: #force_inline proc(_: ^Fast_Msgpack, buf, p, limit: [^]u8, _: ^u32, _: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		return buf, p[typed.put_fast_bytes(p, src, size):], limit
	}
	put_member_key :: #force_inline proc(fm: ^Fast_Msgpack, _: struct{}, buf, p, limit: [^]u8, _: ^u32, _: int, name: string, _: u32) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		if wrote := mp_put_string_inline(p, name); wrote > 0 {
			return buf, p[wrote:], limit, true
		}
		return mp_put_string_sync(fm, buf, p, limit, name, MP_SLOP)
	}
	put_sort_key :: #force_inline proc(fm: ^Fast_Msgpack, buf, p, limit: [^]u8, aux: ^u32, depth: int, k: ^Msgpack_Sort_Key) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		kstr := k.text.s if k.text.dec_len == 0 else string(k.dec.buf[:k.dec.dec_len])
		return put_member_key(fm, {}, buf, p, limit, aux, depth, kstr, 0)
	}
	noop_prep :: #force_inline proc(_: ^Fast_Msgpack, _: ^Plan, _: runtime.Allocator) -> (struct{}, [^]u32, runtime.Allocator_Error) {
		return {}, nil, nil
	}
	noop_unprep :: #force_inline proc(_: ^Fast_Msgpack) {}
	noop_order :: #force_inline proc "contextless" (_: struct{}, _: u32) -> u32 {
		return 0
	}

	return typed.marshal_direct(
		value, T, TAG, plan, fm,
		MP_SLOP, ORDER, true, true, false, true,
		mp_buf_state, mp_sync_cursor, mp_grow, mp_has_err,
		mp_put_null, mp_put_bool, mp_put_i64, mp_put_f64, mp_put_rare,
		mp_put_string_inline, mp_put_string_sync,
		mp_open_container, noop_close, noop_sep, noop_sep, noop_key_after,
		put_fast_key, put_member_key,
		noop_prep, noop_unprep, noop_order,
		mp_make_sort_key, mp_sort_key_less, put_sort_key,
		allocator,
		keys = msgpack_key,
	)
}

// Invariant: caller guarantees >= 1 writable byte at `p`.
@(private = "file")
mp_put_null :: #force_inline proc "contextless" (p: [^]u8) -> [^]u8 #no_bounds_check {
	p[0] = 0xc0
	return p[1:]
}

// Invariant: caller guarantees >= 1 writable byte at `p`.
@(private = "file")
mp_put_bool :: #force_inline proc "contextless" (p: [^]u8, b: bool) -> [^]u8 #no_bounds_check {
	p[0] = 0xc3 if b else 0xc2
	return p[1:]
}

// Invariant: caller guarantees >= 9 writable bytes at `p`.
@(private = "file")
mp_put_i64 :: #force_inline proc "contextless" (p: [^]u8, v: i64) -> [^]u8 #no_bounds_check {
	return p[encode_i64(p, v):]
}

// Invariant: caller guarantees >= 9 writable bytes at `p`.
@(private = "file")
mp_put_f64 :: #force_inline proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool) #no_bounds_check {
	return p[encode_float_bits(p, transmute(u64)f):], true
}

// Invariant: caller guarantees >= 32 writable bytes at `p`.
@(private = "file")
mp_put_rare :: #force_inline proc "contextless" (p: [^]u8, s: typed.Direct_Scalar) -> ([^]u8, bool) #no_bounds_check {
	switch s.kind {
	case .U64:
		return p[encode_u64(p, s.raw):], true
	case .F32:
		p[0] = 0xca
		endian.unchecked_put_u32be(p[1:5], u32(s.raw))
		return p[5:], true
	case .Time:
		ns := i64(s.raw)
		sec := ns / 1_000_000_000
		rem := ns % 1_000_000_000
		if rem < 0 {
			sec -= 1
			rem += 1_000_000_000
		}
		total, _ := encode_timestamp(p, sec, u32(rem))
		return p[total:], true
	case .Key_Int:
		n := spell.put_i64(p[1:], i64(s.raw))
		p[0] = 0xa0 | u8(n)
		return p[1 + n:], true
	case .Key_Uint:
		n := spell.put_u64(p[1:], s.raw)
		p[0] = 0xa0 | u8(n)
		return p[1 + n:], true
	}
	return p, false
}

// Invariant: caller guarantees >= 5 writable bytes at `p`.
@(private = "file")
mp_open_container :: #force_inline proc "contextless" (p: [^]u8, is_obj: bool, count: u64, empty: bool) -> ([^]u8, u32) #no_bounds_check {
	_ = empty
	return p[encode_container_head(p, is_obj, u32(count)):], 0
}

// Writes a valid UTF-8 string `<= MP_INLINE_STR_MAX` B directly into `p` (caller guarantees >= 194 writable bytes)
// with single-pass copy + ASCII validation (zero over-read/over-write), returning total bytes written or 0 to delegate.
@(private, require_results)
mp_put_string_inline :: #force_inline proc "contextless" (p: [^]u8, s: string) -> int #no_bounds_check {
	n := len(s)
	if n == 0 {
		p[0] = 0xa0
		return 1
	}
	if n > MP_INLINE_STR_MAX {
		return 0
	}
	head: int
	if n <= 31 {
		p[0] = 0xa0 | u8(n)
		head = 1
	} else {
		p[0], p[1] = 0xd9, u8(n)
		head = 2
	}
	dst := p[head:]
	src := raw_data(s)
	switch {
	case n >= 16:
		when !kernel.NO_SIMD {
			acc := kernel.load16(src)
			kernel.store16(dst, acc)
			for i := 16; i + 16 < n; i += 16 {
				v := kernel.load16(src[i:])
				kernel.store16(dst[i:], v)
				acc |= v
			}
			tail := kernel.load16(src[n - 16:])
			kernel.store16(dst[n - 16:], tail)
			acc |= tail
			if kernel.is_ascii16(acc) {
				return head + n
			}
		} else {
			acc := intrinsics.unaligned_load((^u64)(src))
			intrinsics.unaligned_store((^u64)(dst), acc)
			for i := 8; i + 8 < n; i += 8 {
				v := intrinsics.unaligned_load((^u64)(src[i:]))
				intrinsics.unaligned_store((^u64)(dst[i:]), v)
				acc |= v
			}
			tail := intrinsics.unaligned_load((^u64)(src[n - 8:]))
			intrinsics.unaligned_store((^u64)(dst[n - 8:]), tail)
			acc |= tail
			if acc & 0x8080_8080_8080_8080 == 0 {
				return head + n
			}
		}
	case n >= 8:
		a := intrinsics.unaligned_load((^u64)(src))
		b := intrinsics.unaligned_load((^u64)(src[n - 8:]))
		intrinsics.unaligned_store((^u64)(dst), a)
		intrinsics.unaligned_store((^u64)(dst[n - 8:]), b)
		if (a | b) & 0x8080_8080_8080_8080 == 0 {
			return head + n
		}
	case n >= 4:
		a := intrinsics.unaligned_load((^u32)(src))
		b := intrinsics.unaligned_load((^u32)(src[n - 4:]))
		intrinsics.unaligned_store((^u32)(dst), a)
		intrinsics.unaligned_store((^u32)(dst[n - 4:]), b)
		if (a | b) & 0x8080_8080 == 0 {
			return head + n
		}
	case:
		or_b: u8
		for i in 0 ..< n {
			b := src[i]
			dst[i] = b
			or_b |= b
		}
		if or_b & 0x80 == 0 {
			return head + n
		}
	}
	if _, ok := kernel.utf8_valid_fast(transmute([]u8)s); ok {
		return head + n
	}
	return 0
}

@(private = "file", cold)
mp_put_string_sync :: #force_no_inline proc(fm: ^Fast_Msgpack, buf, p, _limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	if intrinsics.expect(fm.out.err != nil, false) {
		sc := fm.oom_scratch
		return sc, sc, sc, true
	}
	cur := int(intrinsics.ptr_sub(p, buf))
	fm.out.cursor = cur
	if u64(len(s)) > u64(max(u32)) {
		return mp_resync_fail(fm)
	}
	if _, ok := kernel.utf8_valid_fast(transmute([]u8)s); !ok {
		return mp_resync_fail(fm)
	}
	n := len(s)
	out := &fm.out
	if n <= out.size - cur - slop - 5 {
		hl := encode_str_head(p, u32(n))
		if n > 0 {
			intrinsics.mem_copy_non_overlapping(p[hl:], raw_data(s), n)
		}
		return buf, p[hl + n:], buf[max(out.size - slop, 0):], true
	}
	put_str_head(out, u32(n))
	write.put(out, transmute([]u8)s)
	return mp_resync_room(fm, slop)
}

@(private = "file")
mp_make_sort_key :: #force_inline proc "contextless" (dk: typed.Direct_Key) -> (k: Msgpack_Sort_Key, ok: bool) #no_bounds_check {
	switch dk.kind {
	case .Text:
		k.text.s = dk.text
		k.text.dec_len = 0
	case .Int:
		tmp: [24]u8 = ---
		n := spell.put_i64(&tmp[0], i64(dk.raw))
		intrinsics.mem_copy_non_overlapping(&k.dec.buf[0], &tmp[0], n)
		k.dec.dec_len = u8(n)
	case .Uint:
		tmp: [24]u8 = ---
		n := spell.put_u64(&tmp[0], dk.raw)
		intrinsics.mem_copy_non_overlapping(&k.dec.buf[0], &tmp[0], n)
		k.dec.dec_len = u8(n)
	}
	return k, true
}

@(private = "file", require_results)
mp_str_less :: #force_inline proc "contextless" (a, b: string) -> bool #no_bounds_check {
	na, nb := len(a), len(b)
	n := min(na, nb)
	pa, pb := raw_data(a), raw_data(b)
	if n >= 8 {
		for i := 0; i + 8 < n; i += 8 {
			wa := u64(intrinsics.unaligned_load((^u64be)(pa[i:])))
			wb := u64(intrinsics.unaligned_load((^u64be)(pb[i:])))
			if wa != wb {
				return wa < wb
			}
		}
		wa := u64(intrinsics.unaligned_load((^u64be)(pa[n - 8:])))
		wb := u64(intrinsics.unaligned_load((^u64be)(pb[n - 8:])))
		if wa != wb {
			return wa < wb
		}
		return na < nb
	}
	for i in 0 ..< n {
		if pa[i] != pb[i] {
			return pa[i] < pb[i]
		}
	}
	return na < nb
}

@(private = "file")
mp_sort_key_less :: #force_inline proc "contextless" (a, b: ^Msgpack_Sort_Key) -> bool #no_bounds_check {
	if (a.text.dec_len | b.text.dec_len) == 0 {
		return mp_str_less(a.text.s, b.text.s)
	}
	sa := a.text.s if a.text.dec_len == 0 else string(a.dec.buf[:a.dec.dec_len])
	sb := b.text.s if b.text.dec_len == 0 else string(b.dec.buf[:b.dec.dec_len])
	return mp_str_less(sa, sb)
}

@(private)
mp_buf_state :: #force_inline proc "contextless" (fm: ^Fast_Msgpack, slop: int) -> (buf, p, limit: [^]u8) #no_bounds_check {
	out := &fm.out
	return out.buf, out.buf[out.cursor:], out.buf[max(out.size - slop, 0):]
}

@(private)
mp_sync_cursor :: #force_inline proc "contextless" (fm: ^Fast_Msgpack, buf, p: [^]u8) {
	if fm.out.err == nil {
		fm.out.cursor = int(intrinsics.ptr_sub(p, buf))
	}
}

@(private, cold)
mp_grow :: #force_no_inline proc(fm: ^Fast_Msgpack, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	if intrinsics.expect(fm.out.err != nil, false) {
		s := fm.oom_scratch
		return s, s, s
	}
	fm.out.cursor = int(intrinsics.ptr_sub(p, buf))
	q := write.room(&fm.out, need)
	out := &fm.out
	if intrinsics.expect(q == nil, false) {
		s := fm.oom_scratch
		return s, s, s
	}
	return out.buf, q, out.buf[max(out.size - slop, 0):]
}

@(private)
mp_has_err :: #force_inline proc "contextless" (fm: ^Fast_Msgpack) -> bool {
	return fm.out.err != nil
}

@(private, require_results)
mp_resync_fail :: #force_inline proc "contextless" (fm: ^Fast_Msgpack) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	out := &fm.out
	if intrinsics.expect(out.buf == nil, false) {
		sc := fm.oom_scratch
		return sc, sc, sc, false
	}
	return out.buf, out.buf[out.cursor:], out.buf, false
}

@(private, require_results)
mp_resync_room :: #force_inline proc(fm: ^Fast_Msgpack, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	out := &fm.out
	if out.size - out.cursor < slop {
		if out.err == nil {
			_ = write.room(out, slop)
		}
		if intrinsics.expect(out.buf == nil || out.err != nil, false) {
			sc := fm.oom_scratch
			return sc, sc, sc, true
		}
	}
	if intrinsics.expect(out.buf == nil, false) {
		sc := fm.oom_scratch
		return sc, sc, sc, true
	}
	return out.buf, out.buf[out.cursor:], out.buf[max(out.size - slop, 0):], true
}
