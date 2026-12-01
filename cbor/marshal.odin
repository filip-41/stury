package cbor

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/ops/write"

// Typed writes: `value` written directly as CBOR by the plan a typed read of its type is made by, bypassing
// token sequences, intermediate documents and decimal number round-trips. Its plan is the one `plan_make` of this
// package makes, or nil to make one for the call. Under `.Cbor` (without `opts.sort_keys`), containers use indefinite
// encoding (`0xBF`/`0x9F`..`0xFF`); under `.Preferred`, `.Deterministic`, and `.Length_First` (or `opts.sort_keys`),
// containers use definite lengths, preferred narrowest numbers, and canonical/sorted keys as the spec requires.
marshal :: proc(value: ^$T, spec := Spec.Cbor, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> (item: []u8, err: Write_Error) {
	return marshal_run({}, value, T, spec, opts, plan, allocator)
}

// `marshal` into `sink`, through a buffer of `write.SINK_BYTES` from `allocator`. On a refusal or a failed sink the
// sink may hold a prefix of the item.
marshal_to :: proc(sink: io.Writer, value: ^$T, spec := Spec.Cbor, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> Write_Error {
	if sink.procedure == nil {
		return tape.Bad_Option{"sink"}
	}
	_, err := marshal_run(sink, value, T, spec, opts, plan, allocator)
	return err
}

@(private)
marshal_run :: proc(sink: io.Writer, value: rawptr, T: typeid, spec: Spec, opts: Write_Options, plan: ^Plan, allocator: runtime.Allocator) -> (item: []u8, err: Write_Error) {
	if err = check_marshal_opts(spec, opts); err != nil {
		return nil, err
	}
	fc: Fast_Cbor
	oom_buf: [CBOR_SLOP]u8 = ---
	fc.oom_scratch = &oom_buf[0]
	defer fc.oom_scratch = nil
	if e := write.out_start(&fc.out, allocator, sink, 0); e != nil {
		return nil, e
	}
	scratch := context.allocator
	if scratch.procedure == nil {
		scratch = allocator
	}
	if err = marshal_out(&fc, value, T, spec, opts, plan, scratch); err != nil {
		write.out_drop(&fc.out)
		return nil, err
	}
	return write.out_finish(&fc.out)
}

@(private)
check_marshal_opts :: #force_inline proc "contextless" (spec: Spec, opts: Write_Options) -> Write_Error {
	if u8(spec) > u8(max(Spec)) {
		return tape.Bad_Option{"spec"}
	}
	if opts.format != nil || opts.indent != 0 || opts.tab || opts.ascii || opts.node != 0 || opts.framing != .None || opts.grow_header || len(opts.header) > 0 {
		opt := "format" if opts.format != nil else "header" if len(opts.header) > 0 || opts.grow_header else "options"
		return tape.Bad_Option{opt}
	}
	return nil
}

// Guaranteed free bytes ahead of `p` when `uintptr(p) <= uintptr(limit)` (covers pre-encoded keys <= 255 B + 16 B copy pad + leaf).
@(private)
CBOR_SLOP :: 512

#assert(CBOR_SLOP <= write.ROOM_MAX)

// A CBOR text-string key (`head || name`) for a valid UTF-8 name whose encoded form fits in `u8` (<= 255 bytes),
// passed as `Plan_Options.keys` so `typed.plan_make` pre-encodes non-omittable struct keys into `Plan.strings`.
@(private)
cbor_key :: proc "contextless" (name: string, dst: []u8) -> int {
	if len(name) > 253 {
		return 0
	}
	if dst == nil {
		if _, ok := kernel.utf8_valid_fast(transmute([]u8)name); !ok {
			return 0
		}
	}
	hl := 1 if len(name) < 24 else 2
	if dst != nil {
		_ = cbor_put_head(raw_data(dst), 3, u64(len(name)))
		copy(dst[hl:], name)
	}
	return hl + len(name)
}

@(private = "file")
CBOR_V :: #simd[16]u8
@(private = "file")
CBOR_INLINE_META :: 128

// Precomputed per-struct sorted member indices for `.Written` and `.Length_First` canonical CBOR key order.
// Populated only when `plan` has structs; inline backing arrays live as `= ---` locals in `cbor_marshal_mode`.
@(private = "file")
Cbor_Prep :: struct {
	inline_base: []u32,
	inline_sidx: []u32,
	order_base:  []u32,
	sidx_slice:  []u32,
	sidx_len:    int,
	sidx_dyn:    [dynamic]u32,
	allocator:   runtime.Allocator,
	base_heap:   bool,
}

// Sorted map key for `.Written` (RFC 8949) and `.Length_First` (RFC 7049): carries encoded head + text payload only.
@(private = "file")
Cbor_Sort_Key :: struct {
	text:     string,
	head:     [9]u8,
	head_len: u8,
}

// Sorted map key for `.Text` (`opts.sort_keys` under `.Cbor`/`.Preferred`): carries both CBOR head and decimal text for ordering.
@(private = "file")
Cbor_Text_Sort_Key :: struct {
	text:     string,
	head:     [9]u8,
	dec_buf:  [24]u8,
	head_len: u8,
	dec_len:  u8,
	is_text:  bool,
}

@(private)
Fast_Cbor :: struct {
	out:         write.Out,
	prep:        ^Cbor_Prep,
	oom_scratch: [^]u8,
}

@(private)
marshal_out :: proc(fc: ^Fast_Cbor, value: rawptr, T: typeid, spec: Spec, opts: Write_Options, plan: ^Plan, allocator: runtime.Allocator) -> Write_Error {
	refusal: typed.Marshal_Refusal
	err: tape.Error
	switch {
	case spec == .Cbor && !opts.sort_keys:
		refusal, err = cbor_marshal_mode(fc, value, T, plan, true, .None, allocator)
	case spec == .Preferred && !opts.sort_keys:
		refusal, err = cbor_marshal_mode(fc, value, T, plan, false, .None, allocator)
	case spec == .Deterministic:
		refusal, err = cbor_marshal_mode(fc, value, T, plan, false, .Written, allocator)
	case spec == .Length_First:
		refusal, err = cbor_marshal_mode(fc, value, T, plan, false, .Length_First, allocator)
	case:
		refusal, err = cbor_marshal_mode(fc, value, T, plan, false, .Text, allocator)
	}
	if fc.out.err != nil {
		return fc.out.err
	}
	if err != nil {
		return write.typed_error(err)
	}
	if refusal != .None {
		why := write.Refusal.No_Spelling if refusal == .No_Spelling else write.Refusal.Malformed
		return write.Refused{0, why}
	}
	return fc.out.err
}

@(private)
cbor_marshal_mode :: #force_no_inline proc(
	fc: ^Fast_Cbor,
	value: rawptr,
	T: typeid,
	plan: ^Plan,
	$INDEFINITE: bool,
	$KEY_ORDER: typed.Key_Order,
	allocator: runtime.Allocator,
) -> (typed.Marshal_Refusal, tape.Error) {
	HAS_PREP :: KEY_ORDER == .Written || KEY_ORDER == .Length_First
	NEEDS_COUNT :: !INDEFINITE

	when HAS_PREP {
		inline_base: [CBOR_INLINE_META]u32 = ---
		inline_sidx: [CBOR_INLINE_META]u32 = ---
		prep := Cbor_Prep{
			inline_base = inline_base[:],
			inline_sidx = inline_sidx[:],
		}
		fc.prep = &prep
		defer fc.prep = nil
	}

	open_container :: #force_inline proc "contextless" (p: [^]u8, is_obj: bool, count: u64, empty: bool) -> ([^]u8, u32) #no_bounds_check {
		major := u8(5) if is_obj else u8(4)
		if empty {
			return cbor_put_empty(p, major, INDEFINITE), 0
		}
		return cbor_put_open(p, major, count, INDEFINITE), 0
	}
	close_container :: #force_inline proc(fc: ^Fast_Cbor, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		_ = is_obj
		_ = aux
		_ = depth
		when INDEFINITE {
			buf, p, limit := buf, p, limit
			if uintptr(p) > uintptr(limit) {
				buf, p, limit = cbor_grow(fc, buf, p, CBOR_SLOP, CBOR_SLOP)
			}
			p[0] = 0xFF
			return buf, p[1:], limit
		} else {
			return buf, p, limit
		}
	}
	noop_sep :: #force_inline proc(fc: ^Fast_Cbor, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) {
		return buf, p, limit, false
	}
	noop_after :: #force_inline proc "contextless" (p: [^]u8) -> [^]u8 {
		return p
	}
	put_fast_key :: #force_inline proc(fc: ^Fast_Cbor, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		_, _, _ = fc, aux, depth
		return buf, p[typed.put_fast_bytes(p, src, size):], limit
	}
	put_member_key :: #force_inline proc(fc: ^Fast_Cbor, pv: [^]u32, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string, member_id: u32) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		_, _, _, _ = pv, aux, depth, member_id
		if wrote := cbor_put_text_inline(p, name); wrote > 0 {
			return buf, p[wrote:], limit, true
		}
		nbuf, np, nlimit, ok := cbor_put_string_sync(fc, buf, p, limit, name, CBOR_SLOP)
		if !ok {
			return nbuf, np, nlimit, false
		}
		if uintptr(np) > uintptr(nlimit) {
			nbuf, np, nlimit = cbor_grow(fc, nbuf, np, CBOR_SLOP, CBOR_SLOP)
		}
		return nbuf, np, nlimit, true
	}
	prep_plan :: #force_inline proc(fc: ^Fast_Cbor, plan: ^Plan, alloc: runtime.Allocator) -> ([^]u32, [^]u32, runtime.Allocator_Error) {
		return cbor_prep_init(fc.prep, plan, alloc)
	}
	unprep_plan :: #force_inline proc(fc: ^Fast_Cbor) {
		cbor_prep_destroy(fc.prep)
	}
	struct_order_base :: #force_inline proc "contextless" (pv: [^]u32, struct_id: u32) -> u32 #no_bounds_check {
		return pv[struct_id]
	}

	Sort_Key :: Cbor_Text_Sort_Key when KEY_ORDER == .Text else Cbor_Sort_Key
	make_sort_key :: #force_inline proc "contextless" (dk: typed.Direct_Key) -> (Sort_Key, bool) {
		when KEY_ORDER == .Text {
			return cbor_make_text_sort_key(dk)
		} else {
			return cbor_make_sort_key(dk)
		}
	}
	sort_key_less :: #force_inline proc "contextless" (a, b: ^Sort_Key) -> bool {
		when KEY_ORDER == .Text {
			return cbor_text_sort_key_less(a, b)
		} else when KEY_ORDER == .Length_First {
			return cbor_key_less_bytes(a, b, true)
		} else {
			return cbor_key_less_bytes(a, b, false)
		}
	}
	put_sort_key :: #force_inline proc(fc: ^Fast_Cbor, buf, p, limit: [^]u8, aux: ^u32, depth: int, k: ^Sort_Key) -> ([^]u8, [^]u8, [^]u8, bool) {
		_ = aux
		_ = depth
		return cbor_put_head_and_text(fc, buf, p, limit, &k.head[0], int(k.head_len), k.text)
	}

	return typed.marshal_direct(
		value, T, TAG, plan, fc,
		CBOR_SLOP, KEY_ORDER, NEEDS_COUNT, true, HAS_PREP,
		cbor_buf_state, cbor_sync_cursor, cbor_grow, cbor_has_err,
		cbor_put_null, cbor_put_bool, cbor_put_i64_ptr, cbor_put_f64_ptr, cbor_put_rare,
		cbor_put_text_inline, cbor_put_string_sync,
		open_container, close_container, noop_sep, noop_sep, noop_after,
		put_fast_key, put_member_key,
		prep_plan, unprep_plan, struct_order_base,
		make_sort_key, sort_key_less, put_sort_key,
		allocator,
		keys = cbor_key,
	)
}

// Writes CBOR head of major type `major` and argument `arg` at `p` (caller guarantees >= 9 writable bytes).
@(private, require_results)
cbor_put_head :: #force_inline proc "contextless" (p: [^]u8, major: u8, arg: u64) -> int #no_bounds_check {
	m := major << 5
	switch {
	case arg < 24:
		p[0] = m | u8(arg)
		return 1
	case arg <= 0xFF:
		p[0], p[1] = m | 24, u8(arg)
		return 2
	case arg <= 0xFFFF:
		p[0] = m | 25
		intrinsics.unaligned_store((^u16be)(p[1:]), u16be(arg))
		return 3
	case arg <= 0xFFFF_FFFF:
		p[0] = m | 26
		intrinsics.unaligned_store((^u32be)(p[1:]), u32be(arg))
		return 5
	case:
		p[0] = m | 27
		intrinsics.unaligned_store((^u64be)(p[1:]), u64be(arg))
		return 9
	}
}

// Invariant: caller guarantees >= 9 writable bytes at `p`.
@(private, require_results)
cbor_put_open :: #force_inline proc "contextless" (p: [^]u8, major: u8, n: u64, $INDEFINITE: bool) -> [^]u8 #no_bounds_check {
	when INDEFINITE {
		p[0] = (major << 5) | 31
		return p[1:]
	} else {
		return p[cbor_put_head(p, major, n):]
	}
}

// Invariant: caller guarantees >= 2 writable bytes at `p`.
@(private, require_results)
cbor_put_empty :: #force_inline proc "contextless" (p: [^]u8, major: u8, $INDEFINITE: bool) -> [^]u8 #no_bounds_check {
	when INDEFINITE {
		p[0], p[1] = (major << 5) | 31, 0xFF
		return p[2:]
	} else {
		p[0] = major << 5
		return p[1:]
	}
}

// Invariant: caller guarantees >= 9 writable bytes at `p`.
@(private, require_results)
cbor_put_i64 :: #force_inline proc "contextless" (p: [^]u8, v: i64) -> int #no_bounds_check {
	return cbor_put_head(p, 0, u64(v)) if v >= 0 else cbor_put_head(p, 1, ~u64(v))
}

// Writes `s` in shortest CBOR float encoding (binary16 or binary32; NaN as `f97e00`). Caller guarantees >= 5 writable bytes at `p`.
@(private, require_results)
cbor_put_f32 :: #force_inline proc "contextless" (p: [^]u8, s: f32) -> int #no_bounds_check {
	if s != s {
		p[0], p[1], p[2] = 0xF9, 0x7E, 0x00
		return 3
	}
	h := f16(s)
	if f32(h) == s {
		p[0] = 0xF9
		intrinsics.unaligned_store((^u16be)(p[1:]), u16be(transmute(u16)h))
		return 3
	}
	p[0] = 0xFA
	intrinsics.unaligned_store((^u32be)(p[1:]), u32be(transmute(u32)s))
	return 5
}

// Writes `f` in shortest CBOR float encoding (binary16, binary32, binary64; NaN as `f97e00`, `-0.0` preserved).
// Caller guarantees >= 9 writable bytes at `p`.
@(private, require_results)
cbor_put_f64 :: #force_inline proc "contextless" (p: [^]u8, f: f64) -> int #no_bounds_check {
	if f != f {
		p[0], p[1], p[2] = 0xF9, 0x7E, 0x00
		return 3
	}
	s := f32(f)
	if f64(s) != f {
		p[0] = 0xFB
		intrinsics.unaligned_store((^u64be)(p[1:]), u64be(transmute(u64)f))
		return 9
	}
	return cbor_put_f32(p, s)
}

@(private)
cbor_put_null :: #force_inline proc "contextless" (p: [^]u8) -> [^]u8 #no_bounds_check {
	p[0] = 0xF6
	return p[1:]
}

@(private)
cbor_put_bool :: #force_inline proc "contextless" (p: [^]u8, b: bool) -> [^]u8 #no_bounds_check {
	p[0] = 0xF5 if b else 0xF4
	return p[1:]
}

@(private)
cbor_put_i64_ptr :: #force_inline proc "contextless" (p: [^]u8, v: i64) -> [^]u8 #no_bounds_check {
	return p[cbor_put_i64(p, v):]
}

@(private = "file")
cbor_put_f64_ptr :: #force_inline proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool) #no_bounds_check {
	return p[cbor_put_f64(p, f):], true
}

// Invariant: caller guarantees >= 40 writable bytes at `p` (covers tag 0 + 2 B head + 30 B RFC 3339).
@(private = "file")
cbor_put_rare :: #force_inline proc "contextless" (p: [^]u8, s: typed.Direct_Scalar) -> ([^]u8, bool) #no_bounds_check {
	switch s.kind {
	case .U64, .Key_Uint:
		return p[cbor_put_head(p, 0, s.raw):], true
	case .Key_Int:
		return p[cbor_put_i64(p, i64(s.raw)):], true
	case .F32:
		return p[cbor_put_f32(p, transmute(f32)u32(s.raw)):], true
	case .Time:
		p[0] = 0xC0 // CBOR tag 0 for RFC 3339 date-time string.
		hl := cbor_put_head(p[1:], 3, u64(len(s.text)))
		intrinsics.mem_copy_non_overlapping(p[1 + hl:], raw_data(s.text), len(s.text))
		return p[1 + hl + len(s.text):], true
	}
	return p, false
}

// Loads `n` (`0 < n < 16`) bytes strictly within `src[:n]` and zero-pads remaining lanes. Little-endian only.
@(private = "file", require_results)
cbor_short_block :: #force_inline proc "contextless" (src: [^]u8, n: int) -> CBOR_V #no_bounds_check {
	when ODIN_ENDIAN != .Little {
		#panic("cbor_short_block requires little-endian")
	}
	low, high := u64(0), u64(0)
	switch {
	case n > 8:
		low = u64(intrinsics.unaligned_load((^u64le)(src)))
		high = u64(intrinsics.unaligned_load((^u64le)(src[n - 8:]))) >> (8 * u64(16 - n))
	case n == 8:
		low = u64(intrinsics.unaligned_load((^u64le)(src)))
	case n >= 4:
		low = u64(intrinsics.unaligned_load((^u32le)(src))) | u64(intrinsics.unaligned_load((^u32le)(src[n - 4:]))) << (8 * u64(n - 4))
	case n > 0:
		mid := n / 2
		low = u64(src[0]) | u64(src[mid]) << (8 * u64(mid)) | u64(src[n - 1]) << (8 * u64(n - 1))
	}
	return transmute(CBOR_V)[2]u64{low, high}
}

// Writes `s` directly at `p` when clean ASCII <= 32 B; returns bytes written (> 0) or 0 to delegate.
// Invariant: caller guarantees >= 48 writable bytes at `p`.
@(private, require_results)
cbor_put_text_inline :: #force_inline proc "contextless" (p: [^]u8, s: string) -> int #no_bounds_check {
	when kernel.NO_SIMD || ODIN_ENDIAN != .Little {
		if len(s) == 0 {
			p[0] = 0x60
			return 1
		}
		return 0
	} else {
		n := len(s)
		if n == 0 {
			p[0] = 0x60
			return 1
		}
		src := raw_data(s)
		if n < 16 {
			v, live, ok := kernel.head16(src, n)
			v = (v & live) if ok else cbor_short_block(src, n)
			if kernel.is_ascii16(v) {
				p[0] = 0x60 | u8(n)
				kernel.store16(p[1:], v)
				return 1 + n
			}
		} else if n <= 32 {
			v0 := kernel.load16(src)
			v1 := kernel.load16(src[n - 16:])
			if kernel.is_ascii16(v0 | v1) {
				off := 1
				if n < 24 {
					p[0] = 0x60 | u8(n)
				} else {
					p[0], p[1] = 0x78, u8(n)
					off = 2
				}
				kernel.store16(p[off:], v0)
				kernel.store16(p[off + n - 16:], v1)
				return off + n
			}
		}
		return 0
	}
}

@(private = "file")
cbor_make_sort_key :: proc "contextless" (dk: typed.Direct_Key) -> (k: Cbor_Sort_Key, ok: bool) #no_bounds_check {
	switch dk.kind {
	case .Text:
		if _, vok := kernel.utf8_valid_fast(transmute([]u8)dk.text); !vok {
			return {}, false
		}
		k.head_len = u8(cbor_put_head(&k.head[0], 3, u64(len(dk.text))))
		k.text = dk.text
	case .Int:
		k.head_len = u8(cbor_put_i64(&k.head[0], i64(dk.raw)))
	case .Uint:
		k.head_len = u8(cbor_put_head(&k.head[0], 0, dk.raw))
	}
	return k, true
}

// Compares two encoded CBOR map keys (`head || text`). Because `head[0]` uniquely determines `head_len`
// and unused trailing bytes of `head` are zero, one `u8` compare + optional `u64be` compare suffices.
@(private = "file", require_results)
cbor_key_less_bytes :: #force_inline proc "contextless" (a, b: ^Cbor_Sort_Key, $LEN_FIRST: bool) -> bool #no_bounds_check {
	when LEN_FIRST {
		la := u64(a.head_len) + u64(len(a.text))
		lb := u64(b.head_len) + u64(len(b.text))
		if la != lb {
			return la < lb
		}
	}
	if a.head[0] != b.head[0] {
		return a.head[0] < b.head[0]
	}
	if intrinsics.expect(a.head_len > 1, false) {
		wa := u64(intrinsics.unaligned_load((^u64be)(&a.head[1])))
		wb := u64(intrinsics.unaligned_load((^u64be)(&b.head[1])))
		if wa != wb {
			return wa < wb
		}
	}
	return a.text < b.text
}

@(private = "file")
cbor_make_text_sort_key :: proc "contextless" (dk: typed.Direct_Key) -> (k: Cbor_Text_Sort_Key, ok: bool) #no_bounds_check {
	switch dk.kind {
	case .Text:
		if _, vok := kernel.utf8_valid_fast(transmute([]u8)dk.text); !vok {
			return {}, false
		}
		k.head_len = u8(cbor_put_head(&k.head[0], 3, u64(len(dk.text))))
		k.is_text = true
		k.text = dk.text
	case .Int:
		k.head_len = u8(cbor_put_i64(&k.head[0], i64(dk.raw)))
		k.dec_len = u8(spell.put_i64(&k.dec_buf[0], i64(dk.raw)))
	case .Uint:
		k.head_len = u8(cbor_put_head(&k.head[0], 0, dk.raw))
		k.dec_len = u8(spell.put_u64(&k.dec_buf[0], dk.raw))
	}
	return k, true
}

@(private = "file")
cbor_text_sort_key_less :: proc "contextless" (a, b: ^Cbor_Text_Sort_Key) -> bool #no_bounds_check {
	sa := a.text if a.is_text else string(a.dec_buf[:a.dec_len])
	sb := b.text if b.is_text else string(b.dec_buf[:b.dec_len])
	return sa < sb
}

@(private = "file")
cbor_put_head_and_text :: #force_inline proc(fc: ^Fast_Cbor, buf0, p0, limit0: [^]u8, head: [^]u8, head_len: int, text: string) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	buf, p, limit := buf0, p0, limit0
	if intrinsics.expect(head_len == 1, true) {
		p[0] = head[0]
		p = p[1:]
	} else {
		cbor_copy_small(p, head, head_len)
		p = p[head_len:]
	}
	n := len(text)
	if n > 0 {
		if intrinsics.expect(n <= 64, true) {
			cbor_copy_small(p, raw_data(text), n)
			p = p[n:]
		} else if n <= 256 {
			intrinsics.mem_copy_non_overlapping(p, raw_data(text), n)
			p = p[n:]
		} else {
			for at := 0; at < n; {
				chunk := min(4096, n - at)
				buf, p, limit = cbor_grow(fc, buf, p, chunk, CBOR_SLOP)
				if cbor_has_err(fc) {
					break
				}
				intrinsics.mem_copy_non_overlapping(p, raw_data(text)[at:], chunk)
				p = p[chunk:]
				at += chunk
			}
			if uintptr(p) > uintptr(limit) {
				buf, p, limit = cbor_grow(fc, buf, p, CBOR_SLOP, CBOR_SLOP)
			}
		}
	}
	return buf, p, limit, true
}

@(private = "file", require_results)
inline_buf_grow :: proc(inline_buf: []$T, dyn: ^[dynamic]T, cur_len, need: int) -> ([]T, runtime.Allocator_Error) #no_bounds_check {
	using_dyn := cap(dyn^) > 0
	if !using_dyn && need <= len(inline_buf) {
		return inline_buf, nil
	}
	if dyn.allocator.procedure == nil {
		return nil, .Out_Of_Memory
	}
	if !using_dyn {
		target := max(need * 2, len(inline_buf) * 2)
		if err := non_zero_resize(dyn, target); err != nil || len(dyn^) < target || raw_data(dyn^) == nil {
			return nil, err if err != nil else .Out_Of_Memory
		}
		if cur_len > 0 {
			intrinsics.mem_copy_non_overlapping(raw_data(dyn^), raw_data(inline_buf), cur_len * size_of(T))
		}
	} else if len(dyn^) < need {
		target := max(need * 2, len(dyn^) * 2)
		if err := non_zero_resize(dyn, target); err != nil || len(dyn^) < target || raw_data(dyn^) == nil {
			return nil, err if err != nil else .Out_Of_Memory
		}
	}
	return dyn[:], nil
}

// Precomputes length-first sorted member indices for every struct in `plan` (used by `.Written` and `.Length_First`).
// For CBOR text keys (major type 3), both RFC 8949 (`.Written`) and RFC 7049 (`.Length_First`) order identically by
// byte length first, then lexicographically. Skips all work when `plan` has no structs.
@(private = "file", require_results)
cbor_prep_init :: proc(prep: ^Cbor_Prep, plan: ^Plan, allocator: runtime.Allocator) -> ([^]u32, [^]u32, runtime.Allocator_Error) #no_bounds_check {
	if !typed.plan_has_structs(plan) {
		return nil, nil, nil
	}
	prep.allocator = allocator
	prep.sidx_dyn.allocator = allocator
	n_meta := typed.plan_meta_count(plan)
	if n_meta > len(prep.inline_base) {
		if allocator.procedure == nil {
			return nil, nil, .Out_Of_Memory
		}
		mem, err := make([]u32, n_meta, allocator)
		if err != nil || len(mem) < n_meta || raw_data(mem) == nil {
			return nil, nil, err if err != nil else .Out_Of_Memory
		}
		prep.order_base, prep.base_heap = mem, true
	} else {
		prep.order_base = prep.inline_base[:n_meta]
	}
	for i in 0 ..< n_meta {
		prep.order_base[i] = max(u32)
	}
	prep.sidx_slice = prep.inline_sidx
	if err := typed.plan_for_each_struct(plan, prep, cbor_prep_struct); err != nil {
		return nil, nil, err
	}
	return raw_data(prep.order_base), raw_data(prep.sidx_slice), nil
}

@(private = "file", require_results)
cbor_prep_struct :: proc(prep: ^Cbor_Prep, plan: ^Plan, st: typed.Plan_Struct, struct_id: u32, scount: int) -> runtime.Allocator_Error #no_bounds_check {
	if prep.order_base[struct_id] != max(u32) {
		return nil
	}
	lo := prep.sidx_len
	err: runtime.Allocator_Error
	if prep.sidx_slice, err = inline_buf_grow(prep.inline_sidx, &prep.sidx_dyn, lo, lo + scount); err != nil {
		return err
	}
	sub := prep.sidx_slice[lo:lo + scount]
	for fi in 0 ..< scount {
		sub[fi] = u32(fi)
	}
	prep.sidx_len += scount
	for a in 1 ..< scount {
		cur_idx := sub[a]
		_, na := typed.struct_member_info(plan, st, int(cur_idx))
		j := a - 1
		for j >= 0 {
			_, nb := typed.struct_member_info(plan, st, int(sub[j]))
			if !(len(na) < len(nb) || (len(na) == len(nb) && na < nb)) {
				break
			}
			sub[j + 1] = sub[j]
			j -= 1
		}
		sub[j + 1] = cur_idx
	}
	prep.order_base[struct_id] = u32(lo)
	return nil
}

@(private = "file")
cbor_prep_destroy :: proc(prep: ^Cbor_Prep) {
	if prep.base_heap {
		delete(prep.order_base, prep.allocator)
	}
	delete(prep.sidx_dyn)
}

@(private)
cbor_buf_state :: #force_inline proc "contextless" (fc: ^Fast_Cbor, slop: int) -> (buf, p, limit: [^]u8) #no_bounds_check {
	out := &fc.out
	return out.buf, out.buf[out.cursor:], out.buf[max(out.size - slop, 0):]
}

@(private)
cbor_sync_cursor :: #force_inline proc "contextless" (fc: ^Fast_Cbor, buf, p: [^]u8) {
	fc.out.cursor = int(intrinsics.ptr_sub(p, buf))
}

@(private, cold)
cbor_grow :: #force_no_inline proc(fc: ^Fast_Cbor, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	fc.out.cursor = int(intrinsics.ptr_sub(p, buf))
	q := write.room(&fc.out, need)
	out := &fc.out
	if intrinsics.expect(q == nil, false) {
		s := fc.oom_scratch
		return s, s, s
	}
	return out.buf, q, out.buf[max(out.size - slop, 0):]
}

@(private)
cbor_has_err :: #force_inline proc "contextless" (fc: ^Fast_Cbor) -> bool {
	return fc.out.err != nil
}

@(private, require_results)
cbor_resync_fail :: #force_inline proc "contextless" (fc: ^Fast_Cbor) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	out := &fc.out
	if intrinsics.expect(out.buf == nil, false) {
		sc := fc.oom_scratch
		return sc, sc, sc, false
	}
	return out.buf, out.buf[out.cursor:], out.buf, false
}

@(private, require_results)
cbor_resync_room :: #force_inline proc(fc: ^Fast_Cbor, slop: int, check_room: bool) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	out := &fc.out
	if check_room && out.size - out.cursor < slop {
		if out.err == nil {
			_ = write.room(out, slop)
		}
		if intrinsics.expect(out.buf == nil, false) {
			sc := fc.oom_scratch
			return sc, sc, sc, true
		}
	}
	return out.buf, out.buf[out.cursor:], out.buf[max(out.size - slop, 0):], true
}

@(private)
cbor_put_string_sync :: #force_no_inline proc(fc: ^Fast_Cbor, buf, p, _limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	written := int(intrinsics.ptr_sub(p, buf))
	fc.out.cursor = written
	n := len(s)
	when !kernel.NO_SIMD && ODIN_ENDIAN == .Little {
		if n >= 24 && n <= 255 && fc.out.err == nil && written + 2 + n + slop <= fc.out.size {
			src := raw_data(s)
			dst := p[2:]
			acc := kernel.load16(src)
			kernel.store16(dst, acc)
			for k := 16; k + 16 < n; k += 16 {
				v := kernel.load16(src[k:])
				acc |= v
				kernel.store16(dst[k:], v)
			}
			tail := kernel.load16(src[n - 16:])
			acc |= tail
			kernel.store16(dst[n - 16:], tail)
			if !kernel.is_ascii16(acc) {
				if _, ok := kernel.utf8_valid_fast(transmute([]u8)s); !ok {
					return cbor_resync_fail(fc)
				}
			}
			p[0], p[1] = 0x78, u8(n)
			fc.out.cursor = written + 2 + n
			return buf, p[2 + n:], buf[max(fc.out.size - slop, 0):], true
		}
	}
	if _, ok := kernel.utf8_valid_fast(transmute([]u8)s); !ok {
		return cbor_resync_fail(fc)
	}
	put_head(&fc.out, 3, u64(n))
	write.put(&fc.out, transmute([]u8)s)
	return cbor_resync_room(fc, slop, true)
}
