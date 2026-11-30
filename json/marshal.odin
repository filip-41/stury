package json

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "core:simd"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/ops/write"

// Typed writes: an Odin value written as a JSON text, which JSONC and JSON5 read too, by the plan a typed read of its
// type is made by, so the names, enums and `-` of the tags are the ones a read takes and `unmarshal` returns the value.
// The plan of a call is made and freed with it when none is given.

// Writes `value`, of a type the plan takes, as a JSON text under `opts` in a buffer from `allocator` that the
// caller owns, with the tokens a `Writer` takes. `plan` is the plan of `T` that `plan_make` made, which a call that
// writes many values of one type makes once, else nil. A `Raw` member or a `time.Time` outside years 0 to 9999 is
// `Bad_Option` naming it, and a value with no JSON spelling, a non-finite float, is `Refused`.
marshal :: proc(value: ^$T, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> (text: []u8, err: Write_Error) {
	return marshal_run({}, value, T, opts, plan, allocator)
}

// `marshal` into `sink`, through a buffer of `write.SINK_BYTES` from `allocator`. On a refusal or a failed sink the
// sink may hold a prefix of the text.
marshal_to :: proc(sink: io.Writer, value: ^$T, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> Write_Error {
	if sink.procedure == nil {
		return tape.Bad_Option{"sink"}
	}
	_, err := marshal_run(sink, value, T, opts, plan, allocator)
	return err
}

@(private)
marshal_run :: proc(sink: io.Writer, value: rawptr, T: typeid, opts: Write_Options, plan: ^Plan, allocator: runtime.Allocator) -> (text: []u8, err: Write_Error) {
	if err = check_write_opts(opts); err != nil {
		return nil, err
	}
	fj: Fast_Json
	if e := write.out_start(&fj.out, allocator, sink, 0); e != nil {
		return nil, e
	}
	if err = marshal_out(&fj, value, T, opts, plan, allocator); err != nil {
		write.out_drop(&fj.out)
		return nil, err
	}
	return write.out_finish(&fj.out)
}

@(private)
check_write_opts :: #force_inline proc "contextless" (opts: Write_Options) -> Write_Error {
	if opts.format != nil {
		return tape.Bad_Option{"format"}
	}
	if opts.grow_header || len(opts.header) > 0 {
		return tape.Bad_Option{"header" if len(opts.header) > 0 else "options"}
	}
	if opts.framing == .Lines && !write.compact(opts) {
		return tape.Bad_Option{"framing"}
	}
	return nil
}

// Bytes reserved ahead of the cursor for inline leaf values (numbers, short strings, booleans, null, RFC 3339).
@(private = "file")
JSON_LEAF_ROOM :: 64
// Maximum indent bytes written in-line before falling back to `fast_put_line_long`.
@(private = "file")
JSON_LINE_MAX :: 1024
// Room reserved per compact struct member (lead + pre-encoded key <= 255 B + 16 B copy pad + leaf).
@(private = "file")
JSON_MEMBER_ROOM :: 1 + 256 + 16 + JSON_LEAF_ROOM
// Room reserved in pretty mode: covers close indent + `}` + `,` + next-struct indent during list-of-structs frame reuse.
@(private = "file")
JSON_PRETTY_CLOSE_ROOM :: 2 * (1 + JSON_LINE_MAX) + 32
// Guaranteed free bytes ahead of `p` when `uintptr(p) <= uintptr(limit)`.
@(private = "file")
JSON_COMPACT_SLOP :: JSON_MEMBER_ROOM
@(private = "file")
JSON_PRETTY_SLOP :: JSON_PRETTY_CLOSE_ROOM

#assert(JSON_COMPACT_SLOP <= write.ROOM_MAX)
#assert(JSON_PRETTY_SLOP <= write.ROOM_MAX)

@(private = "file")
JSON_NULL_U32 :: u32le('n') | u32le('u') << 8 | u32le('l') << 16 | u32le('l') << 24
@(private = "file")
JSON_TRUE_U32 :: u32le('t') | u32le('r') << 8 | u32le('u') << 16 | u32le('e') << 24
@(private = "file")
JSON_FALSE_U64 :: u64le('f') | u64le('a') << 8 | u64le('l') << 16 | u64le('s') << 24 | u64le('e') << 32

// Compact 24-byte sorted map key (`dec_len == 0` => `text.s`, `1..=20` => `dec.buf[:dec_len]`).
@(private = "file")
Json_Sort_Key :: struct #raw_union {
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
#assert(size_of(Json_Sort_Key) == 24)

@(private = "file")
JSON_INLINE_META :: 128

// Register-friendly read-only view of per-struct sorted member index bases (`meta[struct_id] = base + 1`, 0 = unseen).
@(private = "file")
Json_Sort_View :: struct {
	meta: [^]u32,
}

// Precomputed sorted member indices for structs when `SORT_KEYS == true`. Inline buffers live as `= ---` locals
// in `marshal_mode` and are only touched when `typed.plan_has_structs(plan)`.
@(private = "file")
Json_Sort_Prep :: struct {
	inline_meta: []u32,
	inline_sidx: []u32,
	meta:        []u32,
	sidx_slice:  []u32,
	sidx_len:    int,
	sidx_dyn:    [dynamic]u32,
	allocator:   runtime.Allocator,
	meta_heap:   bool,
}

@(private)
Fast_Json :: struct {
	out:       write.Out,
	line_fill: JSON_V,
	fill:      u64,
	width:     int,
	prep:      ^Json_Sort_Prep,
}

@(private)
marshal_out :: proc(fj: ^Fast_Json, value: rawptr, T: typeid, opts: Write_Options, plan: ^Plan, allocator: runtime.Allocator) -> Write_Error {
	if opts.framing == .Seq {
		write.put_byte(&fj.out, RECORD_SEPARATOR)
	}
	fill_u64 := u64(0x0909_0909_0909_0909) if opts.tab else u64(0x2020_2020_2020_2020)
	fj.fill = fill_u64
	fj.line_fill = transmute(JSON_V)[2]u64{fill_u64, fill_u64}
	fj.width = 1 if opts.tab else int(opts.indent)
	pretty := !write.compact(opts)
	refusal: typed.Marshal_Refusal
	err: tape.Error
	if opts.sort_keys {
		refusal, err = marshal_sort(fj, value, T, plan, pretty, opts.ascii, true, allocator)
	} else {
		refusal, err = marshal_sort(fj, value, T, plan, pretty, opts.ascii, false, allocator)
	}
	if fj.out.err != nil {
		return fj.out.err
	}
	if err != nil {
		return write.typed_error(err)
	}
	if refusal != .None {
		why := write.Refusal.No_Spelling if refusal == .No_Spelling else write.Refusal.Malformed
		return write.Refused{0, why}
	}
	if opts.framing != .None {
		write.put_byte(&fj.out, '\n')
	}
	return fj.out.err
}

@(private)
marshal_sort :: #force_inline proc(
	fj: ^Fast_Json, value: rawptr, T: typeid, plan: ^Plan,
	pretty, ascii: bool, $SORT_KEYS: bool, allocator: runtime.Allocator,
) -> (typed.Marshal_Refusal, tape.Error) {
	switch {
	case !pretty && !ascii: return marshal_mode(fj, value, T, plan, false, false, SORT_KEYS, allocator)
	case pretty && !ascii:  return marshal_mode(fj, value, T, plan, true, false, SORT_KEYS, allocator)
	case !pretty && ascii:  return marshal_mode(fj, value, T, plan, false, true, SORT_KEYS, allocator)
	}
	return marshal_mode(fj, value, T, plan, true, true, SORT_KEYS, allocator)
}

@(private)
marshal_mode :: #force_no_inline proc(
	fj: ^Fast_Json,
	value: rawptr,
	T: typeid,
	plan: ^Plan,
	$PRETTY, $ASCII, $SORT_KEYS: bool,
	allocator: runtime.Allocator,
) -> (typed.Marshal_Refusal, tape.Error) {
	SLOP :: JSON_PRETTY_SLOP when PRETTY else JSON_COMPACT_SLOP
	ORDER :: typed.Key_Order.Text when SORT_KEYS else typed.Key_Order.None
	Prep_View :: Json_Sort_View when SORT_KEYS else struct{}

	when SORT_KEYS {
		inline_meta: [JSON_INLINE_META]u32 = ---
		inline_sidx: [JSON_INLINE_META]u32 = ---
		prep := Json_Sort_Prep{
			inline_meta = inline_meta[:],
			inline_sidx = inline_sidx[:],
		}
		fj.prep = &prep
		defer fj.prep = nil
	}

	put_string_sync :: #force_inline proc(fj: ^Fast_Json, buf, p: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		when ASCII {
			return fast_put_string_ascii_sync(fj, buf, p, s, slop)
		} else {
			return fast_put_string_utf8_sync(fj, buf, p, s, slop)
		}
	}
	close_container :: #force_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		buf, p, limit := buf, p, limit
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = fast_grow(fj, buf, p, SLOP, SLOP)
		}
		if is_obj {
			if aux == '{' {
				p[0], p[1] = '{', '}'
				return buf, p[2:], limit
			}
			when PRETTY {
				buf, p, limit, _ = fast_put_line(fj, buf, p, limit, depth, SLOP)
			}
			p[0] = '}'
			return buf, p[1:], limit
		}
		when PRETTY {
			if aux != 0 {
				buf, p, limit, _ = fast_put_line(fj, buf, p, limit, depth, SLOP)
			}
		}
		p[0] = ']'
		return buf, p[1:], limit
	}
	put_sep :: #force_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		p := p
		p[0] = ','
		p = p[aux^:]
		aux^ = 1
		when PRETTY {
			return fast_put_line(fj, buf, p, limit, depth, SLOP)
		} else {
			return buf, p, limit, false
		}
	}
	put_key_lead :: #force_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		p[0] = u8(aux^)
		aux^ = ','
		when PRETTY {
			return fast_put_line(fj, buf, p[1:], limit, depth, SLOP)
		} else {
			return buf, p[1:], limit, false
		}
	}
	put_key_after :: #force_inline proc "contextless" (p: [^]u8) -> [^]u8 #no_bounds_check {
		when PRETTY {
			p[0], p[1] = ':', ' '
			return p[2:]
		} else {
			p[0] = ':'
			return p[1:]
		}
	}
	put_fast_key :: #force_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		buf, p, limit := buf, p, limit
		p[0] = u8(aux^)
		aux^ = ','
		p = p[1:]
		when PRETTY {
			buf, p, limit, _ = fast_put_line(fj, buf, p, limit, depth, SLOP)
		}
		p = p[typed.put_fast_bytes(p, src, size):]
		when PRETTY {
			p[0] = ' '
			return buf, p[1:], limit
		} else {
			return buf, p, limit
		}
	}
	put_member_key :: #force_inline proc(fj: ^Fast_Json, pv: Prep_View, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string, member_id: u32) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		_ = pv
		_ = member_id
		buf, p, limit := buf, p, limit
		buf, p, limit, _ = put_key_lead(fj, buf, p, limit, aux, depth)
		if wrote := fast_put_string_inline(p, name); wrote > 0 {
			return buf, put_key_after(p[wrote:]), limit, true
		}
		ok: bool
		buf, p, limit, ok = put_string_sync(fj, buf, p, name, SLOP)
		if !ok {
			return buf, p, limit, false
		}
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = fast_grow(fj, buf, p, SLOP, SLOP)
		}
		return buf, put_key_after(p), limit, true
	}
	put_sort_key :: #force_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, aux: ^u32, depth: int, k: ^Json_Sort_Key) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		kstr := k.text.s if k.text.dec_len == 0 else string(k.dec.buf[:k.dec.dec_len])
		return put_member_key(fj, {}, buf, p, limit, aux, depth, kstr, 0)
	}
	prep_plan :: #force_inline proc(fj: ^Fast_Json, p: ^Plan, alloc: runtime.Allocator) -> (Prep_View, [^]u32, runtime.Allocator_Error) {
		when SORT_KEYS {
			return json_prep_init(fj.prep, p, alloc)
		} else {
			return {}, nil, nil
		}
	}
	unprep_plan :: #force_inline proc(fj: ^Fast_Json) {
		when SORT_KEYS {
			json_prep_destroy(fj.prep)
		}
	}
	struct_order_base :: #force_inline proc "contextless" (pv: Prep_View, struct_id: u32) -> u32 #no_bounds_check {
		when SORT_KEYS {
			return pv.meta[struct_id] - 1
		} else {
			return 0
		}
	}

	return typed.marshal_direct(
		value, T, TAG, plan, fj,
		SLOP, ORDER, false, true, SORT_KEYS,
		fast_buf_state, fast_sync_cursor, fast_grow, fast_has_err,
		json_put_null, json_put_bool, json_put_i64, json_put_f64, json_put_rare,
		fast_put_string_inline, put_string_sync,
		json_open_container, close_container, put_sep, put_key_lead, put_key_after,
		put_fast_key, put_member_key,
		prep_plan, unprep_plan, struct_order_base,
		json_make_sort_key, json_sort_key_less, put_sort_key,
		allocator,
		keys = typed.quoted_key,
	)
}

// Invariant: caller guarantees >= 4 writable bytes at `p`.
@(private = "file")
json_put_null :: #force_inline proc "contextless" (p: [^]u8) -> [^]u8 #no_bounds_check {
	intrinsics.unaligned_store((^u32le)(p), JSON_NULL_U32)
	return p[4:]
}

// Invariant: caller guarantees >= 8 writable bytes at `p` (the `false` branch writes 8 bytes via `u64le` and advances 5).
@(private = "file")
json_put_bool :: #force_inline proc "contextless" (p: [^]u8, b: bool) -> [^]u8 #no_bounds_check {
	if b {
		intrinsics.unaligned_store((^u32le)(p), JSON_TRUE_U32)
		return p[4:]
	}
	intrinsics.unaligned_store((^u64le)(p), JSON_FALSE_U64)
	return p[5:]
}

// Invariant: caller guarantees >= 24 writable bytes at `p`.
@(private = "file")
json_put_i64 :: #force_inline proc "contextless" (p: [^]u8, v: i64) -> [^]u8 #no_bounds_check {
	return p[spell.put_i64(p, v):]
}

// Invariant: caller guarantees >= 32 writable bytes at `p`.
@(private = "file")
json_put_f64 :: #force_inline proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool) #no_bounds_check {
	n, ok := spell.put_f64(p, f)
	return p[n:], ok
}

// Invariant: caller guarantees >= JSON_LEAF_ROOM (64) writable bytes at `p`.
@(private = "file")
json_put_rare :: #force_inline proc "contextless" (p: [^]u8, s: typed.Direct_Scalar) -> ([^]u8, bool) #no_bounds_check {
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

// Invariant: caller guarantees >= 2 writable bytes at `p`. Objects defer `{` in `init_aux` so empty/all-omitted structs close as `{}`.
@(private = "file")
json_open_container :: #force_inline proc "contextless" (p: [^]u8, is_obj: bool, count: u64, empty: bool) -> ([^]u8, u32) #no_bounds_check {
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
json_make_sort_key :: #force_inline proc "contextless" (dk: typed.Direct_Key) -> (k: Json_Sort_Key, ok: bool) #no_bounds_check {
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
json_str_less :: #force_inline proc "contextless" (a, b: string) -> bool #no_bounds_check {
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
json_sort_key_less :: #force_inline proc "contextless" (a, b: ^Json_Sort_Key) -> bool #no_bounds_check {
	if (a.text.dec_len | b.text.dec_len) == 0 {
		return json_str_less(a.text.s, b.text.s)
	}
	sa := a.text.s if a.text.dec_len == 0 else string(a.dec.buf[:a.dec.dec_len])
	sb := b.text.s if b.text.dec_len == 0 else string(b.dec.buf[:b.dec.dec_len])
	return json_str_less(sa, sb)
}

@(private = "file", require_results)
json_sidx_grow :: proc(inline_buf: []u32, dyn: ^[dynamic]u32, cur_len, need: int) -> ([]u32, runtime.Allocator_Error) #no_bounds_check {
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
			intrinsics.mem_copy_non_overlapping(raw_data(dyn^), raw_data(inline_buf), cur_len * size_of(u32))
		}
	} else if len(dyn^) < need {
		target := max(need * 2, len(dyn^) * 2)
		if err := non_zero_resize(dyn, target); err != nil || len(dyn^) < target || raw_data(dyn^) == nil {
			return nil, err if err != nil else .Out_Of_Memory
		}
	}
	return dyn[:], nil
}

// Precomputes lexicographically sorted member indices for every struct in `plan`. Skips all work when `plan` has no structs.
@(private = "file", require_results)
json_prep_init :: proc(prep: ^Json_Sort_Prep, plan: ^Plan, allocator: runtime.Allocator) -> (Json_Sort_View, [^]u32, runtime.Allocator_Error) #no_bounds_check {
	if !typed.plan_has_structs(plan) {
		return {}, nil, nil
	}
	prep.allocator = allocator
	prep.sidx_dyn.allocator = allocator
	n_meta := typed.plan_meta_count(plan)
	if n_meta > len(prep.inline_meta) {
		if allocator.procedure == nil {
			return {}, nil, .Out_Of_Memory
		}
		mem, err := make([]u32, n_meta, allocator)
		if err != nil || len(mem) < n_meta || raw_data(mem) == nil {
			return {}, nil, err if err != nil else .Out_Of_Memory
		}
		prep.meta, prep.meta_heap = mem, true
	} else {
		prep.meta = prep.inline_meta[:n_meta]
		if n_meta > 0 {
			intrinsics.mem_zero(raw_data(prep.meta), n_meta * size_of(u32))
		}
	}
	prep.sidx_slice = prep.inline_sidx
	if err := typed.plan_for_each_struct(plan, prep, json_prep_struct); err != nil {
		return {}, nil, err
	}
	return {meta = raw_data(prep.meta)}, raw_data(prep.sidx_slice), nil
}

@(private = "file", require_results)
json_prep_struct :: proc(prep: ^Json_Sort_Prep, plan: ^Plan, st: typed.Plan_Struct, struct_id: u32, scount: int) -> runtime.Allocator_Error #no_bounds_check {
	if prep.meta[struct_id] != 0 {
		return nil
	}
	lo := prep.sidx_len
	if scount > 0 {
		err: runtime.Allocator_Error
		if prep.sidx_slice, err = json_sidx_grow(prep.inline_sidx, &prep.sidx_dyn, lo, lo + scount); err != nil {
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
				if !(na < nb) {
					break
				}
				sub[j + 1] = sub[j]
				j -= 1
			}
			sub[j + 1] = cur_idx
		}
	}
	prep.meta[struct_id] = u32(lo) + 1
	return nil
}

@(private = "file")
json_prep_destroy :: proc(prep: ^Json_Sort_Prep) {
	if prep.meta_heap {
		delete(prep.meta, prep.allocator)
	}
	delete(prep.sidx_dyn)
}

@(private)
fast_buf_state :: #force_inline proc "contextless" (fj: ^Fast_Json, slop: int) -> (buf, p, limit: [^]u8) #no_bounds_check {
	out := &fj.out
	return out.buf, out.buf[out.cursor:], out.buf[max(out.size - slop, 0):]
}

@(private)
fast_sync_cursor :: #force_inline proc "contextless" (fj: ^Fast_Json, buf, p: [^]u8) {
	fj.out.cursor = int(intrinsics.ptr_sub(p, buf))
}

@(private, cold)
fast_grow :: #force_no_inline proc(fj: ^Fast_Json, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	fj.out.cursor = int(intrinsics.ptr_sub(p, buf))
	q := write.room(&fj.out, need)
	out := &fj.out
	return out.buf, q, out.buf[max(out.size - slop, 0):]
}

@(private)
fast_has_err :: #force_inline proc "contextless" (fj: ^Fast_Json) -> bool {
	return fj.out.err != nil
}

// Writes `'\n'` + `depth * fj.width` indent bytes inline when `<= JSON_LINE_MAX`, else delegates to `fast_put_line_long`.
// Returns `grew = true` only when `fast_put_line_long` ran.
@(private)
fast_put_line :: #force_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, depth, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	n := depth * fj.width
	if n > JSON_LINE_MAX {
		nbuf, np, nlimit := fast_put_line_long(fj, buf, p, n, slop)
		return nbuf, np, nlimit, true
	}
	p[0] = '\n'
	fill := fj.line_fill
	kernel.store16(p[1:], fill)
	if n > 16 {
		for k := 16; k < n; k += 16 {
			kernel.store16(p[1 + k:], fill)
		}
	}
	return buf, p[n + 1:], limit, false
}

@(private, cold)
fast_put_line_long :: #force_no_inline proc(fj: ^Fast_Json, buf, p: [^]u8, n, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	fj.out.cursor = int(intrinsics.ptr_sub(p, buf))
	write.line_indent(&fj.out, 1, fj.fill, n)
	q := write.room(&fj.out, slop)
	out := &fj.out
	return out.buf, q, out.buf[max(out.size - slop, 0):]
}

@(private)
fast_put_string_sync :: #force_inline proc(fj: ^Fast_Json, buf, p: [^]u8, s: string, slop: int, $ASCII: bool) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	fj.out.cursor = int(intrinsics.ptr_sub(p, buf))
	if !put_string_long_fast(&fj.out, s, ASCII) {
		out := &fj.out
		return out.buf, out.buf[out.cursor:], out.buf, false
	}
	out := &fj.out
	if out.size - out.cursor < slop && out.err == nil {
		_ = write.room(out, slop)
	}
	return out.buf, out.buf[out.cursor:], out.buf[max(out.size - slop, 0):], true
}

@(private)
fast_put_string_utf8_sync :: #force_no_inline proc(fj: ^Fast_Json, buf, p: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	return fast_put_string_sync(fj, buf, p, s, slop, false)
}

@(private)
fast_put_string_ascii_sync :: #force_no_inline proc(fj: ^Fast_Json, buf, p: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	return fast_put_string_sync(fj, buf, p, s, slop, true)
}

@(private)
JSON_V :: #simd[16]u8

@(private)
JSON_PAD :: JSON_V(0x61)

@(private)
JSON_PAD_WORD :: u64(0x6161616161616161)

@(private)
JSON_MID_MAX :: write.ROOM_MAX - 18

@(private)
JSON_SEGMENT :: 512

// Whether any lane in `v` needs escaping (`< 0x20`, `"`, `\`) or is non-ASCII (`>= 0x80`).
@(private)
json_dirty16 :: #force_inline proc "contextless" (v: JSON_V) -> bool {
	return kernel.any_lane16(kernel.control_or_high16(v, false) | simd.lanes_eq(v, JSON_V('"')) | simd.lanes_eq(v, JSON_V('\\')))
}

// Writes `s` directly at `p` (caller guarantees >= 64 B free) when clean ASCII <= 32 B; returns bytes written (> 0) or 0 to delegate.
@(private)
fast_put_string_inline :: #force_inline proc "contextless" (p: [^]u8, s: string) -> int #no_bounds_check {
	when NO_SIMD || ODIN_ENDIAN != .Little {
		return 0
	} else {
		n := len(s)
		if n == 0 {
			p[0], p[1] = '"', '"'
			return 2
		}
		src := raw_data(s)
		if n < 16 {
			v, live, ok := kernel.head16(src, n)
			if ok {
				v = simd.select(simd.lanes_ne(live, JSON_V(0)), v, JSON_PAD)
			} else {
				v = json_short_block(src, n)
			}
			if !json_dirty16(v) {
				p[0] = '"'
				kernel.store16(p[1:], v)
				p[1 + n] = '"'
				return n + 2
			}
		} else if n <= 32 {
			v0 := kernel.load16(src)
			v1 := kernel.load16(src[n - 16:])
			d0 := kernel.control_or_high16(v0, false) | simd.lanes_eq(v0, JSON_V('"')) | simd.lanes_eq(v0, JSON_V('\\'))
			d1 := kernel.control_or_high16(v1, false) | simd.lanes_eq(v1, JSON_V('"')) | simd.lanes_eq(v1, JSON_V('\\'))
			if !kernel.any_lane16(d0 | d1) {
				p[0] = '"'
				kernel.store16(p[1:], v0)
				kernel.store16(p[1 + n - 16:], v1)
				p[1 + n] = '"'
				return n + 2
			}
		}
		return 0
	}
}

// Writes strings > 32 B cleanly via 16-byte SIMD copies while pure ASCII; falls back to `put_string_mixed` (UTF-8)
// or `put_string_slow` (ASCII / scalar WASM / big-endian), reusing any clean prefix already copied.
@(private)
put_string_long_fast :: #force_no_inline proc(out: ^write.Out, s: string, $ASCII: bool) -> bool #no_bounds_check {
	i := 0
	when !NO_SIMD {
		n := len(s)
		src := raw_data(s)
		if n >= 16 && n <= JSON_MID_MAX && src[0] < 0x80 {
			p := write.room(out, n + 18)
			clean := true
			for ; i + 16 < n; i += 16 {
				v := kernel.load16(src[i:])
				if json_dirty16(v) {
					clean = false
					break
				}
				kernel.store16(p[1 + i:], v)
			}
			if clean {
				v := kernel.load16(src[n - 16:])
				if !json_dirty16(v) {
					kernel.store16(p[1 + n - 16:], v)
					p[0], p[1 + n] = '"', '"'
					out.cursor += n + 2
					return true
				}
			}
		}
	}
	when !ASCII && !NO_SIMD && ODIN_ENDIAN == .Little {
		return put_string_mixed(out, s, i)
	} else {
		return put_string_slow(out, s, i, ASCII)
	}
}

when !NO_SIMD && ODIN_ENDIAN == .Little {
	// Writes escaped and/or non-ASCII strings in 16-byte SIMD blocks using `MODEL_ESC_SEQ`, validating UTF-8 inline
	// via `kernel.utf8_window` on already-loaded vectors with no second scan pass.
	@(private, enable_target_feature = STATE_FEATURES)
	put_string_mixed :: #force_no_inline proc(out: ^write.Out, s: string, i0: int) -> bool #no_bounds_check {
		n := len(s)
		src := raw_data(s)
		if i0 > 0 {
			// Caller (`put_string_long_fast`) already reserved `n + 18` bytes and copied `src[:i0]` at `out.buf[out.cursor + 1:]`.
			out.buf[out.cursor] = '"'
			out.cursor += 1 + i0
		}
		prev, bad: JSON_V
		high := false
		for i := i0; i < n; {
			if out.err != nil {
				return true
			}
			end := min(i + JSON_SEGMENT, n)
			base := write.room(out, 6 * (end - i + 16) + 18)
			o := 0
			if i == 0 {
				base[0] = '"'
				o = 1
			}
			for i < end {
				left := n - i
				v := kernel.load16(src[i:]) if left >= 16 else json_short_block(src[i:], left)
				take := min(left, 16)
				h := !kernel.is_ascii16(v)
				if h || high {
					bad |= kernel.utf8_window(prev, v)
				}
				prev, high = v, h
				esc := simd.lanes_lt(v, JSON_V(0x20)) | simd.lanes_eq(v, JSON_V('"')) | simd.lanes_eq(v, JSON_V('\\'))
				if kernel.any_lane16(esc) {
					o = model_put_esc16(base[o:], v) + o - (16 - take)
				} else {
					kernel.store16(base[o:], v)
					o += take
				}
				i += take
			}
			if end == n {
				if high {
					bad |= kernel.utf8_window(prev, JSON_PAD)
				}
				if !kernel.all_zero(bad) {
					return false
				}
				base[o] = '"'
				o += 1
			}
			out.cursor += o
		}
		return true
	}
}

// Loads `n` (`0 < n < 16`) bytes from `src` strictly within `[0, n)` and pads remaining lanes with `'a'`.
@(private)
json_short_block :: #force_inline proc "contextless" (src: [^]u8, n: int) -> JSON_V #no_bounds_check {
	when ODIN_ENDIAN != .Little {
		#panic("json_short_block requires little-endian")
	}
	low, high := JSON_PAD_WORD, JSON_PAD_WORD
	switch {
	case n > 8:
		low = u64(intrinsics.unaligned_load((^u64le)(src)))
		last := u64(intrinsics.unaligned_load((^u64le)(src[n - 8:])))
		high = last >> (8 * u64(16 - n)) | JSON_PAD_WORD << (8 * u64(n - 8))
	case n == 8:
		low = u64(intrinsics.unaligned_load((^u64le)(src)))
	case n >= 4:
		first := u64(intrinsics.unaligned_load((^u32le)(src)))
		last := u64(intrinsics.unaligned_load((^u32le)(src[n - 4:])))
		low = first | last << (8 * u64(n - 4)) | JSON_PAD_WORD << (8 * u64(n))
	case n > 0:
		mid := n / 2
		low = u64(src[0]) | u64(src[mid]) << (8 * u64(mid)) | u64(src[n - 1]) << (8 * u64(n - 1)) | JSON_PAD_WORD << (8 * u64(n))
	}
	return transmute(JSON_V)[2]u64{low, high}
}

// Validates UTF-8 of `s[i0:]` and writes the string, reusing the clean ASCII prefix `s[:i0]` already copied past
// `out.cursor` when `i0 > 0`.
@(private, cold)
put_string_slow :: #force_no_inline proc(out: ^write.Out, s: string, i0: int, $ASCII: bool) -> bool #no_bounds_check {
	b := transmute([]u8)s
	if !kernel.utf8_valid(b[i0:]) {
		return false
	}
	if i0 > 0 {
		write.room(out, 1)[0] = '"'
		out.cursor += 1 + i0
	} else {
		write.put_byte(out, '"')
	}
	when ASCII {
		put_ascii_body(out, s[i0:])
	} else {
		put_escaped_body(out, b[i0:])
	}
	write.put_byte(out, '"')
	return true
}

@(private)
put_escaped_body :: proc(out: ^write.Out, b: []u8) #no_bounds_check {
	run, i := 0, 0
	for {
		i = escape_from(b, i, 0)
		if i >= len(b) {
			break
		}
		write.put(out, b[run:i])
		out.cursor += escape_into(write.room(out, 6), b[i])
		i += 1
		run = i
	}
	write.put(out, b[run:])
}

@(private)
put_ascii_body :: proc(out: ^write.Out, s: string) #no_bounds_check {
	b := transmute([]u8)s
	run, i := 0, 0
	for {
		i = escape_from(b, i, ASCII_BYTES)
		if i >= len(b) {
			break
		}
		write.put(out, b[run:i])
		p := write.room(out, 12)
		if b[i] < 0x80 {
			out.cursor += escape_into(p, b[i])
			i += 1
		} else {
			r, size := utf8.decode_rune(b[i:])
			out.cursor += rune_units(p, r)
			i += size
		}
		run = i
	}
	write.put(out, b[run:])
}

// Branchless JSON escape table: low bytes hold the escaped ASCII sequence, high byte holds its length (1, 2, or 6).
@(private, rodata)
MODEL_ESC_SEQ := [256]u64le{
	0x060030303030755c, 0x060031303030755c, 0x060032303030755c, 0x060033303030755c, 0x060034303030755c, 0x060035303030755c, 0x060036303030755c, 0x060037303030755c,
	0x020000000000625c, 0x020000000000745c, 0x0200000000006e5c, 0x060062303030755c, 0x020000000000665c, 0x020000000000725c, 0x060065303030755c, 0x060066303030755c,
	0x060030313030755c, 0x060031313030755c, 0x060032313030755c, 0x060033313030755c, 0x060034313030755c, 0x060035313030755c, 0x060036313030755c, 0x060037313030755c,
	0x060038313030755c, 0x060039313030755c, 0x060061313030755c, 0x060062313030755c, 0x060063313030755c, 0x060064313030755c, 0x060065313030755c, 0x060066313030755c,
	0x0100000000000020, 0x0100000000000021, 0x020000000000225c, 0x0100000000000023, 0x0100000000000024, 0x0100000000000025, 0x0100000000000026, 0x0100000000000027,
	0x0100000000000028, 0x0100000000000029, 0x010000000000002a, 0x010000000000002b, 0x010000000000002c, 0x010000000000002d, 0x010000000000002e, 0x010000000000002f,
	0x0100000000000030, 0x0100000000000031, 0x0100000000000032, 0x0100000000000033, 0x0100000000000034, 0x0100000000000035, 0x0100000000000036, 0x0100000000000037,
	0x0100000000000038, 0x0100000000000039, 0x010000000000003a, 0x010000000000003b, 0x010000000000003c, 0x010000000000003d, 0x010000000000003e, 0x010000000000003f,
	0x0100000000000040, 0x0100000000000041, 0x0100000000000042, 0x0100000000000043, 0x0100000000000044, 0x0100000000000045, 0x0100000000000046, 0x0100000000000047,
	0x0100000000000048, 0x0100000000000049, 0x010000000000004a, 0x010000000000004b, 0x010000000000004c, 0x010000000000004d, 0x010000000000004e, 0x010000000000004f,
	0x0100000000000050, 0x0100000000000051, 0x0100000000000052, 0x0100000000000053, 0x0100000000000054, 0x0100000000000055, 0x0100000000000056, 0x0100000000000057,
	0x0100000000000058, 0x0100000000000059, 0x010000000000005a, 0x010000000000005b, 0x0200000000005c5c, 0x010000000000005d, 0x010000000000005e, 0x010000000000005f,
	0x0100000000000060, 0x0100000000000061, 0x0100000000000062, 0x0100000000000063, 0x0100000000000064, 0x0100000000000065, 0x0100000000000066, 0x0100000000000067,
	0x0100000000000068, 0x0100000000000069, 0x010000000000006a, 0x010000000000006b, 0x010000000000006c, 0x010000000000006d, 0x010000000000006e, 0x010000000000006f,
	0x0100000000000070, 0x0100000000000071, 0x0100000000000072, 0x0100000000000073, 0x0100000000000074, 0x0100000000000075, 0x0100000000000076, 0x0100000000000077,
	0x0100000000000078, 0x0100000000000079, 0x010000000000007a, 0x010000000000007b, 0x010000000000007c, 0x010000000000007d, 0x010000000000007e, 0x010000000000007f,
	0x0100000000000080, 0x0100000000000081, 0x0100000000000082, 0x0100000000000083, 0x0100000000000084, 0x0100000000000085, 0x0100000000000086, 0x0100000000000087,
	0x0100000000000088, 0x0100000000000089, 0x010000000000008a, 0x010000000000008b, 0x010000000000008c, 0x010000000000008d, 0x010000000000008e, 0x010000000000008f,
	0x0100000000000090, 0x0100000000000091, 0x0100000000000092, 0x0100000000000093, 0x0100000000000094, 0x0100000000000095, 0x0100000000000096, 0x0100000000000097,
	0x0100000000000098, 0x0100000000000099, 0x010000000000009a, 0x010000000000009b, 0x010000000000009c, 0x010000000000009d, 0x010000000000009e, 0x010000000000009f,
	0x01000000000000a0, 0x01000000000000a1, 0x01000000000000a2, 0x01000000000000a3, 0x01000000000000a4, 0x01000000000000a5, 0x01000000000000a6, 0x01000000000000a7,
	0x01000000000000a8, 0x01000000000000a9, 0x01000000000000aa, 0x01000000000000ab, 0x01000000000000ac, 0x01000000000000ad, 0x01000000000000ae, 0x01000000000000af,
	0x01000000000000b0, 0x01000000000000b1, 0x01000000000000b2, 0x01000000000000b3, 0x01000000000000b4, 0x01000000000000b5, 0x01000000000000b6, 0x01000000000000b7,
	0x01000000000000b8, 0x01000000000000b9, 0x01000000000000ba, 0x01000000000000bb, 0x01000000000000bc, 0x01000000000000bd, 0x01000000000000be, 0x01000000000000bf,
	0x01000000000000c0, 0x01000000000000c1, 0x01000000000000c2, 0x01000000000000c3, 0x01000000000000c4, 0x01000000000000c5, 0x01000000000000c6, 0x01000000000000c7,
	0x01000000000000c8, 0x01000000000000c9, 0x01000000000000ca, 0x01000000000000cb, 0x01000000000000cc, 0x01000000000000cd, 0x01000000000000ce, 0x01000000000000cf,
	0x01000000000000d0, 0x01000000000000d1, 0x01000000000000d2, 0x01000000000000d3, 0x01000000000000d4, 0x01000000000000d5, 0x01000000000000d6, 0x01000000000000d7,
	0x01000000000000d8, 0x01000000000000d9, 0x01000000000000da, 0x01000000000000db, 0x01000000000000dc, 0x01000000000000dd, 0x01000000000000de, 0x01000000000000df,
	0x01000000000000e0, 0x01000000000000e1, 0x01000000000000e2, 0x01000000000000e3, 0x01000000000000e4, 0x01000000000000e5, 0x01000000000000e6, 0x01000000000000e7,
	0x01000000000000e8, 0x01000000000000e9, 0x01000000000000ea, 0x01000000000000eb, 0x01000000000000ec, 0x01000000000000ed, 0x01000000000000ee, 0x01000000000000ef,
	0x01000000000000f0, 0x01000000000000f1, 0x01000000000000f2, 0x01000000000000f3, 0x01000000000000f4, 0x01000000000000f5, 0x01000000000000f6, 0x01000000000000f7,
	0x01000000000000f8, 0x01000000000000f9, 0x01000000000000fa, 0x01000000000000fb, 0x01000000000000fc, 0x01000000000000fd, 0x01000000000000fe, 0x01000000000000ff,
}

@(private)
model_put_esc16 :: #force_inline proc "contextless" (dst: [^]u8, v: JSON_V) -> int #no_bounds_check {
	pos := 0
	blk := transmute([16]u8)v
	for c in blk {
		seq := MODEL_ESC_SEQ[c]
		intrinsics.unaligned_store((^u64le)(dst[pos:]), seq)
		pos += int(seq >> 56)
	}
	return pos
}
