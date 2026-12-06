// `simd` is unused when `kernel.NO_SIMD` is true, where inline string writes run 8-byte SWAR loops.
#+vet !unused-imports
package toml

import "base:intrinsics"
import "base:runtime"
import "core:simd"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/ops/write"

// Direct TOML marshaler: writes structs of scalars, inline scalar arrays, sub-structs, and non-empty arrays-of-tables
// directly into the output buffer via `typed.marshal_direct` with pre-encoded `\nkey = ` prefixes and single-pass SIMD
// string emission. Struct-plan prep lives in `marshal_prep.odin` and public entrypoints in `typed.odin`.

// Guaranteed free bytes ahead of `p` when `uintptr(p) <= uintptr(limit)`.
// Covers pre-encoded key (`\n` + <= 248 B + ` = ` = 252 B) + inline string value (2 + 192 B = 194 B) + 16 B pad = 462 B <= 512 B.
@(private)
TOML_SLOP :: 512
// Maximum byte length written inline by `toml_put_string_inline`.
@(private = "file")
TOML_INLINE_STR_MAX :: 192
// Maximum bare key length pre-encoded by `toml_key` (`1 + 248 + 3 = 252 <= max(u8)`).
@(private = "file")
TOML_FAST_KEY_MAX :: 248
// Maximum section header length copied inline via `put_fast_bytes`.
@(private = "file")
TOML_FAST_HDR_MAX :: 256
// Maximum container nesting depth accepted by the direct marshaler (fits in `u64` `aot_mask` and `[64]` stacks).
@(private)
TOML_MAX_DIRECT_DEPTH :: 24

#assert(TOML_SLOP <= write.ROOM_MAX)
#assert(1 + TOML_FAST_KEY_MAX + 3 <= int(max(u8)))
#assert((1 + TOML_FAST_KEY_MAX + 3) + (2 + TOML_INLINE_STR_MAX) + 16 <= TOML_SLOP)
#assert(TOML_FAST_HDR_MAX + 16 <= TOML_SLOP)
#assert(TOML_MAX_DIRECT_DEPTH * 2 + 4 < 64)

// Pre-encodes a bare struct member key (`<= TOML_FAST_KEY_MAX` B) as `\n<name> = ` into `Plan.strings`.
// Non-bare or long keys return 0 and go through `put_member_key`.
@(private)
toml_key :: proc "contextless" (name: string, dst: []u8) -> int #no_bounds_check {
	n := len(name)
	if n == 0 || n > TOML_FAST_KEY_MAX || !is_bare_key(name) {
		return 0
	}
	total := n + 4
	if dst == nil {
		return total
	}
	p := raw_data(dst)
	p[0] = '\n'
	intrinsics.mem_copy_non_overlapping(p[1:], raw_data(name), n)
	p[1 + n] = ' '
	p[2 + n] = '='
	p[3 + n] = ' '
	return total
}

@(private)
Fast_Toml :: struct {
	using fast:   write.Fast_Out,
	prep:         ^Toml_Prep,
	nodes:        [^]Toml_Node,
	secs:         [^]Toml_Sec,
	hdr_base:     [^]u8,
	aot_mask:     u64,
	wrote:        bool,
	ascii:        bool,
	node_stack:   [64]u32,
	inline_count: [64]u32,
	aot_hdr_off:  [64]u32,
	aot_hdr_len:  [64]u32,
}

@(private)
marshal_out :: proc(ft: ^Fast_Toml, value: rawptr, T: typeid, opts: Write_Options, plan: ^Plan, needs_reorder: bool, allocator: runtime.Allocator) -> Write_Error {
	refusal: typed.Marshal_Refusal
	err: tape.Error
	if opts.sort_keys {
		refusal, err = toml_marshal_mode(ft, value, T, plan, true, true, allocator)
	} else if needs_reorder {
		refusal, err = toml_marshal_mode(ft, value, T, plan, false, true, allocator)
	} else {
		refusal, err = toml_marshal_mode(ft, value, T, plan, false, false, allocator)
	}
	if merr := write.fast_marshal_err(&ft.fast, err, refusal, typed.Marshal_Refusal.No_Spelling); merr != nil {
		return merr
	}
	if ft.wrote {
		write.put_byte(&ft.out, '\n')
	}
	return ft.out.err
}

@(private = "file")
toml_marshal_mode :: #force_no_inline proc(
	ft: ^Fast_Toml,
	value: rawptr,
	T: typeid,
	plan: ^Plan,
	$SORT_KEYS, $REORDER: bool,
	allocator: runtime.Allocator,
) -> (typed.Marshal_Refusal, tape.Error) {
	ORDER :: typed.Key_Order.Written when REORDER else typed.Key_Order.None

	inline_base: [TOML_INLINE_META]u32 = ---
	inline_sidx: [TOML_INLINE_META]u32 = ---
	inline_nodes: [TOML_INLINE_NODES]Toml_Node = ---
	inline_secs: [TOML_INLINE_NODES]Toml_Sec = ---
	inline_hdr: [TOML_INLINE_HDR]u8 = ---
	prep := Toml_Prep{
		root_ti      = type_info_of(T),
		sort_keys    = SORT_KEYS,
		ascii        = ft.ascii,
		inline_base  = inline_base[:],
		inline_sidx  = inline_sidx[:],
		inline_nodes = inline_nodes[:],
		inline_secs  = inline_secs[:],
		inline_hdr   = inline_hdr[:],
	}
	ft.prep = &prep
	defer ft.prep = nil

	close_container :: #force_inline proc(ft: ^Fast_Toml, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		_ = aux
		buf, p, limit := buf, p, limit
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = toml_grow(ft, buf, p, TOML_SLOP, TOML_SLOP)
		}
		if is_obj {
			return buf, p, limit
		}
		bit := u64(1) << uint(depth + 1)
		if (ft.aot_mask & bit) != 0 {
			ft.aot_mask &~= bit
			return buf, p, limit
		}
		p[0] = ']'
		return buf, p[1:], limit
	}
	put_sep :: #force_inline proc(ft: ^Fast_Toml, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		if (ft.aot_mask & (u64(1) << uint(depth))) != 0 {
			return toml_put_aot_sep(ft, buf, p, limit, aux, depth)
		}
		if aux^ != 0 {
			p[0], p[1] = ',', ' '
			return buf, p[2:], limit, false
		}
		aux^ = 1
		return buf, p, limit, false
	}
	put_fast_key :: #force_inline proc(ft: ^Fast_Toml, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		idx := aux^
		aux^ = idx + 1
		if intrinsics.expect(idx < ft.inline_count[depth], true) {
			if intrinsics.expect(ft.wrote, true) {
				return buf, p[typed.put_fast_bytes(p, src, size):], limit
			}
			ft.wrote = true
			return buf, p[typed.put_fast_bytes(p, src[1:], size - 1):], limit
		}
		return toml_put_section_key(ft, buf, p, limit, depth, idx)
	}
	put_member_key :: #force_inline proc(ft: ^Fast_Toml, pv: [^]u32, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string, member_id: u32) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		_, _ = pv, member_id
		idx := aux^
		aux^ = idx + 1
		if idx < ft.inline_count[depth] {
			return toml_put_slow_inline_key(ft, buf, p, limit, name)
		}
		nbuf, np, nlimit := toml_put_section_key(ft, buf, p, limit, depth, idx)
		return nbuf, np, nlimit, true
	}
	prep_plan :: #force_inline proc(ft: ^Fast_Toml, plan: ^Plan, alloc: runtime.Allocator) -> ([^]u32, [^]u32, runtime.Allocator_Error) {
		return toml_prep_init(ft, ft.prep, plan, alloc)
	}
	unprep_plan :: #force_inline proc(ft: ^Fast_Toml) {
		toml_prep_destroy(ft.prep)
	}
	struct_order_base :: #force_inline proc "contextless" (pv: [^]u32, struct_id: u32) -> u32 #no_bounds_check {
		return pv[struct_id]
	}
	noop_lead :: #force_inline proc(ft: ^Fast_Toml, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) {
		return buf, p, limit, false
	}
	noop_after :: #force_inline proc "contextless" (p: [^]u8) -> [^]u8 {
		return p
	}
	noop_make_sort :: #force_inline proc "contextless" (dk: typed.Direct_Key) -> (struct{}, bool) {
		_ = dk
		return {}, false
	}
	noop_sort_less :: #force_inline proc "contextless" (a, b: ^struct{}) -> bool {
		return false
	}
	noop_put_sort :: #force_inline proc(ft: ^Fast_Toml, buf, p, limit: [^]u8, aux: ^u32, depth: int, k: ^struct{}) -> ([^]u8, [^]u8, [^]u8, bool) {
		return buf, p, limit, false
	}

	refusal, err := typed.marshal_direct(
		value, T, TAG, plan, ft,
		TOML_SLOP, ORDER, false, true, true, false,
		toml_buf_state, toml_sync_cursor, toml_grow, toml_has_err,
		toml_put_null, write.fast_put_bool, write.fast_put_i64, toml_put_f64, toml_put_rare,
		toml_put_string_inline, toml_put_string_sync,
		toml_open_container, close_container, put_sep, noop_lead, noop_after,
		put_fast_key, put_member_key,
		prep_plan, unprep_plan, struct_order_base,
		noop_make_sort, noop_sort_less, noop_put_sort,
		allocator,
		keys = toml_key,
	)
	if prep.bad_key && err == nil {
		return .No_Spelling, nil
	}
	return refusal, err
}

// Emits an array-of-tables `[[path]]` header for element 0 (rewinding the `[` written by `open_container`)
// and for elements 1..N-1 during list-of-structs frame reuse.
@(private = "file")
toml_put_aot_sep :: #force_inline proc(ft: ^Fast_Toml, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	off := int(ft.aot_hdr_off[depth])
	hlen := int(ft.aot_hdr_len[depth])
	src := ft.hdr_base[off:]
	if intrinsics.expect(aux^ != 0, true) {
		if intrinsics.expect(hlen <= TOML_FAST_HDR_MAX, true) {
			return buf, p[typed.put_fast_bytes(p, src, hlen):], limit, false
		}
		return toml_put_long_hdr(ft, buf, p, src, hlen)
	}
	aux^ = 1
	p := p
	// Rewind the `'['` written by `toml_open_container` before emitting the first `[[section]]` header.
	if !toml_has_err(ft) && uintptr(p) > uintptr(buf) {
		p = p[-1:]
	}
	skip := 0
	if !ft.wrote {
		ft.wrote = true
		skip = 2
	}
	wlen := hlen - skip
	if intrinsics.expect(wlen <= TOML_FAST_HDR_MAX, true) {
		return buf, p[typed.put_fast_bytes(p, src[skip:], wlen):], limit, false
	}
	return toml_put_long_hdr(ft, buf, p, src[skip:], wlen)
}

@(private = "file", cold)
toml_put_section_key :: #force_no_inline proc(ft: ^Fast_Toml, buf, p, limit: [^]u8, depth: int, idx: u32) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	buf, p, limit := buf, p, limit
	node := &ft.nodes[ft.node_stack[depth]]
	sec := &ft.secs[node.sec_lo + (idx - node.inline_count)]
	if sec.is_aot {
		// Ensure `open_container`'s 1-byte `'['` cannot trigger `grow` (or flush to a sink) before `put_sep` rewinds it.
		if uintptr(p) >= uintptr(limit) {
			buf, p, limit = toml_grow(ft, buf, p, TOML_SLOP + 16, TOML_SLOP)
		}
		ft.aot_mask |= u64(1) << uint(depth + 1)
		ft.aot_hdr_off[depth + 1] = sec.hdr_off
		ft.aot_hdr_len[depth + 1] = sec.hdr_len
		ft.node_stack[depth + 2] = sec.child_node
		ft.inline_count[depth + 2] = ft.nodes[sec.child_node].inline_count
		return buf, p, limit
	}
	ft.node_stack[depth + 1] = sec.child_node
	ft.inline_count[depth + 1] = ft.nodes[sec.child_node].inline_count
	src := ft.hdr_base[int(sec.hdr_off):]
	hlen := int(sec.hdr_len)
	skip := 0
	if !ft.wrote {
		ft.wrote = true
		skip = 2
	}
	wlen := hlen - skip
	if intrinsics.expect(wlen <= TOML_FAST_HDR_MAX, true) {
		return buf, p[typed.put_fast_bytes(p, src[skip:], wlen):], limit
	}
	nbuf, np, nlimit, _ := toml_put_long_hdr(ft, buf, p, src[skip:], wlen)
	return nbuf, np, nlimit
}

@(private = "file", cold)
toml_put_long_hdr :: #force_no_inline proc(ft: ^Fast_Toml, buf, p: [^]u8, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	if intrinsics.expect(ft.out.err != nil, false) {
		sc := ft.oom_scratch
		return sc, sc, sc, true
	}
	ft.out.cursor = int(intrinsics.ptr_sub(p, buf))
	write.put(&ft.out, src[:size])
	nbuf, np, nlimit, _ := write.fast_resync_room(&ft.fast, TOML_SLOP)
	return nbuf, np, nlimit, true
}

@(private = "file", cold)
toml_put_slow_inline_key :: #force_no_inline proc(ft: ^Fast_Toml, buf, p, limit: [^]u8, name: string) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	buf, p, limit := buf, p, limit
	if ft.wrote {
		p[0] = '\n'
		p = p[1:]
	} else {
		ft.wrote = true
	}
	if is_bare_key(name) && len(name) <= TOML_FAST_KEY_MAX {
		intrinsics.mem_copy_non_overlapping(p, raw_data(name), len(name))
		p = p[len(name):]
		p[0], p[1], p[2] = ' ', '=', ' '
		return buf, p[3:], limit, true
	}
	if is_bare_key(name) {
		ft.out.cursor = int(intrinsics.ptr_sub(p, buf))
		write.put(&ft.out, transmute([]u8)name)
		write.put(&ft.out, transmute([]u8)string(" = "))
		return write.fast_resync_room(&ft.fast, TOML_SLOP)
	}
	if wrote := toml_put_string_inline(p, name); wrote > 0 {
		p = p[wrote:]
		p[0], p[1], p[2] = ' ', '=', ' '
		return buf, p[3:], limit, true
	}
	ok: bool
	buf, p, limit, ok = toml_put_string_sync(ft, buf, p, limit, name, TOML_SLOP)
	if !ok {
		return buf, p, limit, false
	}
	if uintptr(p) > uintptr(limit) {
		buf, p, limit = toml_grow(ft, buf, p, TOML_SLOP, TOML_SLOP)
	}
	p[0], p[1], p[2] = ' ', '=', ' '
	return buf, p[3:], limit, true
}

// Invariant: caller guarantees >= 2 writable bytes at `p`.
@(private = "file")
toml_open_container :: #force_inline proc "contextless" (p: [^]u8, is_obj: bool, count: u64, empty: bool) -> ([^]u8, u32) #no_bounds_check {
	_ = count
	if is_obj {
		return p, 0
	}
	if empty {
		p[0], p[1] = '[', ']'
		return p[2:], 0
	}
	p[0] = '['
	return p[1:], 0
}

@(private = "file")
toml_put_null :: #force_inline proc "contextless" (p: [^]u8) -> [^]u8 {
	return p
}

// Invariant: caller guarantees >= 32 writable bytes at `p`.
@(private = "file")
toml_put_f64 :: #force_inline proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool) #no_bounds_check {
	if n, ok := spell.put_f64(p, f); ok {
		return p[n:], true
	}
	return toml_put_nonfinite(p, f), true
}

@(private = "file", cold)
toml_put_nonfinite :: #force_no_inline proc "contextless" (p: [^]u8, f: f64) -> [^]u8 #no_bounds_check {
	if f != f {
		p[0], p[1], p[2] = 'n', 'a', 'n'
		return p[3:]
	}
	if f < 0 {
		p[0], p[1], p[2], p[3] = '-', 'i', 'n', 'f'
		return p[4:]
	}
	p[0], p[1], p[2] = 'i', 'n', 'f'
	return p[3:]
}

// Invariant: caller guarantees >= 64 writable bytes at `p`.
@(private = "file")
toml_put_rare :: #force_inline proc "contextless" (p: [^]u8, s: typed.Direct_Scalar) -> ([^]u8, bool) #no_bounds_check {
	#partial switch s.kind {
	case .U64:
		if s.raw > u64(max(i64)) {
			return p, false
		}
		return p[spell.put_u64(p, s.raw):], true
	case .F32:
		f := transmute(f32)u32(s.raw)
		if n, ok := spell.put_f32(p, f); ok {
			return p[n:], true
		}
		return toml_put_nonfinite(p, f64(f)), true
	case .Time:
		p[0] = '"'
		intrinsics.mem_copy_non_overlapping(p[1:], raw_data(s.text), len(s.text))
		p[1 + len(s.text)] = '"'
		return p[len(s.text) + 2:], true
	}
	return p, false
}

// Writes a clean printable-ASCII TOML basic string (`<= TOML_INLINE_STR_MAX` B) directly into `p` in one pass
// (caller guarantees `>= 2 + TOML_INLINE_STR_MAX + 16` writable bytes). Returns bytes written (`n + 2`) or `0` to delegate.
@(private = "file", require_results)
toml_put_string_inline :: #force_inline proc "contextless" (p: [^]u8, s: string) -> int #no_bounds_check {
	n := len(s)
	if n == 0 {
		p[0], p[1] = '"', '"'
		return 2
	}
	if n > TOML_INLINE_STR_MAX {
		return 0
	}
	src := raw_data(s)
	dst := p[1:]
	when !kernel.NO_SIMD && ODIN_ENDIAN == .Little {
		if n < 16 {
			v, live, ok := kernel.head16(src, n)
			if ok {
				v = simd.select(simd.lanes_ne(live, Toml_Lanes16(0)), v, Toml_Lanes16(' '))
				if !kernel.any_lane16(toml_dirty16(v)) {
					p[0] = '"'
					kernel.store16(dst, v)
					p[1 + n] = '"'
					return n + 2
				}
				return 0
			}
			// Fallback when `src` sits within 16 B of a page boundary.
			if n >= 8 {
				a := intrinsics.unaligned_load((^u64)(src))
				b := intrinsics.unaligned_load((^u64)(src[n - 8:]))
				if !toml_word_hits(a) && !toml_word_hits(b) {
					p[0] = '"'
					intrinsics.unaligned_store((^u64)(dst), a)
					intrinsics.unaligned_store((^u64)(dst[n - 8:]), b)
					p[1 + n] = '"'
					return n + 2
				}
				return 0
			}
			for i in 0 ..< n {
				c := src[i]
				if c < 0x20 || c >= 0x7F || c == '"' || c == '\\' {
					return 0
				}
				dst[i] = c
			}
			p[0] = '"'
			p[1 + n] = '"'
			return n + 2
		}
		if n <= 32 {
			v0 := kernel.load16(src)
			v1 := kernel.load16(src[n - 16:])
			if !kernel.any_lane16(toml_dirty16(v0) | toml_dirty16(v1)) {
				p[0] = '"'
				kernel.store16(dst, v0)
				kernel.store16(dst[n - 16:], v1)
				p[1 + n] = '"'
				return n + 2
			}
			return 0
		}
		dirty := Toml_Lanes16(0)
		i := 0
		for ; i + 16 < n; i += 16 {
			v := kernel.load16(src[i:])
			kernel.store16(dst[i:], v)
			dirty |= toml_dirty16(v)
		}
		tail := kernel.load16(src[n - 16:])
		kernel.store16(dst[n - 16:], tail)
		dirty |= toml_dirty16(tail)
		if !kernel.any_lane16(dirty) {
			p[0] = '"'
			p[1 + n] = '"'
			return n + 2
		}
		return 0
	} else {
		if n >= 8 {
			i := 0
			for ; i + 8 < n; i += 8 {
				w := intrinsics.unaligned_load((^u64)(src[i:]))
				if toml_word_hits(w) {
					return 0
				}
				intrinsics.unaligned_store((^u64)(dst[i:]), w)
			}
			tail := intrinsics.unaligned_load((^u64)(src[n - 8:]))
			if toml_word_hits(tail) {
				return 0
			}
			intrinsics.unaligned_store((^u64)(dst[n - 8:]), tail)
			p[0] = '"'
			p[1 + n] = '"'
			return n + 2
		}
		for i in 0 ..< n {
			c := src[i]
			if c < 0x20 || c >= 0x7F || c == '"' || c == '\\' {
				return 0
			}
			dst[i] = c
		}
		p[0] = '"'
		p[1 + n] = '"'
		return n + 2
	}
}

@(private = "file", cold)
toml_put_string_sync :: #force_no_inline proc(ft: ^Fast_Toml, buf, p, _limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	if intrinsics.expect(ft.out.err != nil, false) {
		sc := ft.oom_scratch
		return sc, sc, sc, true
	}
	ft.out.cursor = int(intrinsics.ptr_sub(p, buf))
	if _, ok := kernel.utf8_valid_fast(transmute([]u8)s); !ok {
		return write.fast_resync_fail(&ft.fast)
	}
	_ = spell_basic_out(&ft.out, nil, s, false, ft.ascii, true)
	return write.fast_resync_room(&ft.fast, slop)
}

@(private = "file")
toml_buf_state :: #force_inline proc "contextless" (ft: ^Fast_Toml, slop: int) -> (buf, p, limit: [^]u8) #no_bounds_check {
	return write.fast_buf_state(&ft.fast, slop)
}

@(private = "file")
toml_sync_cursor :: #force_inline proc "contextless" (ft: ^Fast_Toml, buf, p: [^]u8) {
	write.fast_sync_cursor(&ft.fast, buf, p)
}

@(private = "file")
toml_grow :: #force_inline proc(ft: ^Fast_Toml, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	return write.fast_grow(&ft.fast, buf, p, need, slop)
}

@(private = "file")
toml_has_err :: #force_inline proc "contextless" (ft: ^Fast_Toml) -> bool {
	return write.fast_has_err(&ft.fast)
}
