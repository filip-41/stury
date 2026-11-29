package typed

import "base:intrinsics"
import "base:runtime"
import "core:time"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// A typed write gives a value of the plan's type to a writer as tokens (or direct format bytes via `marshal_direct`),
// by the same plan a read fills it by: member names, renames, enum spellings, `-`, `omitempty`, and `omitunset` come
// from the plan, so a write followed by a read returns the value. Open containers live on an explicit stack (inline
// up to `INLINE_FRAMES`, spilled past that).

@(private = "file")
Write_Frame_Kind :: enum u8 {
	Struct,
	List,
	Map,
	Bits,
}

@(private = "file")
Write_Frame :: struct {
	rec:  ^Record,
	data: uintptr,
	i, n: int,
	kind: Write_Frame_Kind,
}

@(private = "file")
Empty_Frame :: struct {
	rec: ^Record,
	at:  uintptr,
	i:   int,
	n:   int,
}

@(private = "file")
Scalar :: struct {
	kind: tape.Token_Kind,
	text: string,
}

// Stack scratch bytes for spelling a single scalar (integers, floats, RFC 3339 timestamps <= 30 B).
@(private)
SCALAR_ROOM :: 64

@(private)
INLINE_FRAMES :: 64

// Validates `value`/`plan` and builds a one-shot plan in `made` when `plan` is nil.
@(private, require_results)
resolve_marshal_plan :: proc(value: rawptr, T: typeid, tag_key: string, plan: ^Plan, made: ^Plan, allocator: runtime.Allocator) -> (^Plan, tape.Error) {
	if value == nil {
		return nil, tape.Bad_Option{"value"}
	}
	if plan == nil {
		p, err := plan_make(T, tag_key, {}, allocator)
		if err != nil {
			return nil, err
		}
		made^ = p
		return made, nil
	}
	if !plan_matches(plan, T, tag_key) || plan.root == nil {
		return nil, tape.Bad_Option{"plan"}
	}
	return plan, nil
}

// Invariant: `top^ <= cap_frames^`, and `grow_stack` expands `frames^` whenever `top^ == cap_frames^`.
@(private = "file", require_results)
push_write_frame :: #force_inline proc(frames: ^[^]Write_Frame, top, cap_frames: ^int, frame: Write_Frame, allocator: runtime.Allocator, err: ^tape.Error) -> bool #no_bounds_check {
	if top^ == cap_frames^ {
		if aerr := hook.grow_stack(frames, cap_frames, INLINE_FRAMES, allocator); aerr != nil {
			err^ = aerr
			return false
		}
	}
	frames^[top^] = frame
	top^ += 1
	return true
}

@(private = "file")
free_write_frames :: #force_inline proc(frames: [^]Write_Frame, cap_frames: int, allocator: runtime.Allocator) {
	hook.free_stack(frames, cap_frames, INLINE_FRAMES, allocator)
}

// Writes the value `value` points at, of type `T`, by `plan` (or a plan made for `T` under `tag_key` and freed on
// return when `plan` is nil), to `w` by `token`, one call each. Returns `werr` for the first error `token` or `tag`
// returns (leaving the writer at a prefix), or `err` for a bad plan/value, a `Raw` member, a depth overflow
// (`tape.Exceeded{.Depth}`), or an allocator failure. A target that tags a date-time gives `tag`, called with
// `"datetime"` before a `time.Time`.
@(require_results)
marshal :: proc(value: rawptr, T: typeid, tag_key: string, plan: ^Plan, w: ^$W, $token: proc(w: ^W, kind: tape.Token_Kind, text: string) -> $E, allocator := context.allocator, tag: proc(w: ^W, name: string) -> E = nil) -> (werr: E, err: tape.Error) {
	made: Plan
	plan := plan
	if plan, err = resolve_marshal_plan(value, T, tag_key, plan, &made, allocator); err != nil {
		return {}, err
	}
	defer if plan == &made {
		plan_destroy(&made)
	}
	inline_frames: [INLINE_FRAMES]Write_Frame = ---
	frames := raw_data(inline_frames[:])
	sp, cap_frames := 0, INLINE_FRAMES
	defer free_write_frames(frames, cap_frames, allocator)
	buf: [SCALAR_ROOM]u8 = ---
	rec, at := intrinsics.ptr_offset(plan.root, -1), uintptr(value)
	for {
		null, ok: bool
		rec, at, null, ok = unwrap_wrapper(plan, rec, at)
		if !ok {
			return {}, tape.Exceeded{tape.NO_BYTE, .Depth}
		}
		m := &plan.meta[rec.meta]
		switch {
		case null:
			if werr = token(w, .Null, ""); werr != nil {
				return
			}
		case rec.kind == .Struct || rec.kind == .Required:
			if sp >= tape.DEFAULT_DEPTH {
				return {}, tape.Exceeded{tape.NO_BYTE, .Depth}
			}
			if werr = token(w, .Object, ""); werr != nil {
				return
			}
			if !push_write_frame(&frames, &sp, &cap_frames, Write_Frame{rec, at, 0, int(m.count), .Struct}, allocator, &err) {
				return
			}
		case rec.kind == .Slice || rec.kind == .Dynamic || rec.kind == .Array:
			if sp >= tape.DEFAULT_DEPTH {
				return {}, tape.Exceeded{tape.NO_BYTE, .Depth}
			}
			data, n := list_data_len(plan, rec, at)
			if werr = token(w, .Array, ""); werr != nil {
				return
			}
			if !push_write_frame(&frames, &sp, &cap_frames, Write_Frame{rec, data, 0, n, .List}, allocator, &err) {
				return
			}
		case rec.kind == .Map:
			if sp >= tape.DEFAULT_DEPTH {
				return {}, tape.Exceeded{tape.NO_BYTE, .Depth}
			}
			if werr = token(w, .Object, ""); werr != nil {
				return
			}
			if !push_write_frame(&frames, &sp, &cap_frames, Write_Frame{rec, at, 0, runtime.map_cap((^runtime.Raw_Map)(at)^), .Map}, allocator, &err) {
				return
			}
		case rec.kind == .Bit_Set:
			if sp >= tape.DEFAULT_DEPTH {
				return {}, tape.Exceeded{tape.NO_BYTE, .Depth}
			}
			if werr = token(w, .Array, ""); werr != nil {
				return
			}
			if !push_write_frame(&frames, &sp, &cap_frames, Write_Frame{rec, at, 0, int(m.count), .Bits}, allocator, &err) {
				return
			}
		case:
			s, serr := scalar_of(plan, rec, at, &buf)
			if serr != nil {
				return {}, serr
			}
			if tag != nil && rec.kind == .Time {
				if werr = tag(w, "datetime"); werr != nil {
					return
				}
			}
			if werr = token(w, s.kind, s.text); werr != nil {
				return
			}
		}
		next: for {
			if sp == 0 {
				return
			}
			f := &frames[sp - 1]
			switch f.kind {
			case .Struct:
				block := ([^]Record)(f.rec.first)
				for f.i < f.n {
					member := &block[f.i]
					f.i += 1
					at = f.data + uintptr(member.offset)
					if member_omitted(plan, member, at) {
						continue
					}
					if werr = token(w, .Key, plan.meta[member.meta].name); werr != nil {
						return
					}
					rec = member
					break next
				}
			case .List:
				if f.i < f.n {
					size := uintptr(plan.meta[f.rec.meta].size)
					rec, at = element_of(f.rec), f.data + uintptr(f.i) * size
					f.i += 1
					break next
				}
			case .Map:
				if f.i < f.n {
					info := plan.meta[f.rec.meta].map_info
					raw := (^runtime.Raw_Map)(f.data)^
					ks, vs, hs, _, _ := runtime.map_kvh_data_dynamic(raw, info)
					for f.i < f.n {
						i := f.i
						f.i += 1
						if !runtime.map_hash_is_valid(hs[i]) {
							continue
						}
						key := runtime.map_cell_index_dynamic(ks, info.ks, uintptr(i))
						if werr = token(w, .Key, key_text(plan, f.rec, key, &buf)); werr != nil {
							return
						}
						rec, at = element_of(f.rec), runtime.map_cell_index_dynamic(vs, info.vs, uintptr(i))
						break next
					}
				}
			case .Bits:
				when ODIN_ENDIAN != .Little {
					#panic("bit_set byte indexing requires little-endian")
				}
				mm := &plan.meta[f.rec.meta]
				elem_meta := &plan.meta[element_of(f.rec).meta]
				bit_limit := min(f.n, int(mm.size) * 8)
				for f.i < bit_limit {
					i := f.i
					f.i += 1
					if ((^u8)(f.data + uintptr(i >> 3))^ >> uint(i & 7)) & 1 == 0 {
						continue
					}
					text, named := spell_enum_value(plan, elem_meta, mm.lower + i64(i), &buf)
					if werr = token(w, .String if named else .Number, text); werr != nil {
						return
					}
				}
			}
			if werr = token(w, .Close, ""); werr != nil {
				return
			}
			sp -= 1
		}
	}
}

// The record a list's, map's, pointer's or `Maybe`'s `first` reads its element by, which lies before it.
@(private, require_results)
element_of :: #force_inline proc "contextless" (rec: ^Record) -> ^Record {
	return intrinsics.ptr_offset(rec.first, -1)
}

// Invariant: `rec.meta < len(plan.meta)` by `plan_make`.
@(private, require_results)
list_data_len :: #force_inline proc "contextless" (plan: ^Plan, rec: ^Record, at: uintptr) -> (data: uintptr, n: int) #no_bounds_check {
	if rec.kind == .Array {
		return at, int(plan.meta[rec.meta].count)
	}
	raw := (^runtime.Raw_Slice)(at)
	return uintptr(raw.data), raw.len
}

@(private, require_results)
maybe_is_nil :: #force_inline proc "contextless" (m: ^Meta, at: uintptr) -> bool {
	return (^uintptr)(at)^ == 0 if m.tag_size == 0 else read_size(at + uintptr(m.tag), int(m.tag_size)) == 0
}

// Invariant: `m.arms + m.count <= len(plan.arms)` by `plan_make`.
@(private, require_results)
union_active_arm :: #force_inline proc "contextless" (plan: ^Plan, m: ^Meta, at: uintptr) -> ^Arm #no_bounds_check {
	tag_v := u32(read_size(at + uintptr(m.tag), int(m.tag_size)))
	for &a in plan.arms[m.arms:][:m.count] {
		if a.tag == tag_v {
			return &a
		}
	}
	return nil
}

// Follows any chain of `.Maybe`, `.Ptr`, or `.Union` wrappers to the inner record/address, or signals null.
// Returns `ok = false` if wrapper indirection exceeds `tape.DEFAULT_DEPTH` (e.g. cyclic `U :: union { ^U }`).
// Invariant: `rec.meta < len(plan.meta)` and `arm.first - 1 < len(plan.records)` by `plan_make`.
@(private, require_results)
unwrap_wrapper :: #force_inline proc "contextless" (plan: ^Plan, rec: ^Record, at: uintptr) -> (out_rec: ^Record, out_at: uintptr, is_null, ok: bool) #no_bounds_check {
	rec, at := rec, at
	for _ in 0 ..< tape.DEFAULT_DEPTH {
		#partial switch rec.kind {
		case .Maybe:
			if maybe_is_nil(&plan.meta[rec.meta], at) {
				return rec, at, true, true
			}
			rec = element_of(rec)
		case .Ptr:
			to := (^uintptr)(at)^
			if to == 0 {
				return rec, at, true, true
			}
			rec, at = element_of(rec), to
		case .Union:
			arm := union_active_arm(plan, &plan.meta[rec.meta], at)
			if arm == nil {
				return rec, at, true, true
			}
			rec = &plan.records[arm.first - 1]
		case:
			return rec, at, false, true
		}
	}
	return rec, at, false, false
}

// Invariant: `rec.meta < len(plan.meta)` by `plan_make`.
@(private, require_results)
member_omitted :: #force_inline proc "contextless" (plan: ^Plan, rec: ^Record, at: uintptr) -> bool #no_bounds_check {
	mm := &plan.meta[rec.meta]
	return .Omit_Empty in mm.flags && is_empty(plan, rec, at) || .Omit_Unset in mm.flags && is_unset(plan, rec, at)
}

// Counts non-omitted members of a struct block starting at `first`. Invariant: struct blocks terminate with `.End`.
@(private, require_results)
count_struct_members :: proc "contextless" (plan: ^Plan, first: ^Record, at: uintptr) -> u64 #no_bounds_check {
	n := u64(0)
	for r := first; r.kind != .End; r = intrinsics.ptr_offset(r, 1) {
		if !member_omitted(plan, r, at + uintptr(r.offset)) {
			n += 1
		}
	}
	return n
}

// Whether `kind` has zero internal padding and its empty state is all-zero bytes (used for fast `[N]scalar` scans).
@(private = "file", require_results)
is_packed_scalar :: #force_inline proc "contextless" (kind: Read_Kind) -> bool {
	#partial switch kind {
	case .Bool, .Bool_Wide, .I8, .I16, .I32, .I64, .U8, .U16, .U32, .U64, .F32, .F64, .Enum, .Time, .Bit_Set:
		return true
	}
	return false
}

// Whether the value of `rec` at `at` is empty for `omitempty`: zero scalar (preserving `-0.0` sign bit as non-empty),
// zero-length string/slice/dynamic/raw, zero-entry map, unset wrapper, or struct/array whose planned members/elements
// are all empty (ignoring struct padding bytes and `-`-skipped fields).
// Invariant: `rec.meta < len(plan.meta)` and struct/array block indices are valid by `plan_make`.
@(private = "file", require_results)
is_empty :: proc "contextless" (plan: ^Plan, rec: ^Record, at: uintptr) -> bool #no_bounds_check {
	stack: [64]Empty_Frame = ---
	sp := 0
	cur_rec, cur_at := rec, at
	for {
		m := &plan.meta[cur_rec.meta]
		#partial switch cur_rec.kind {
		case .String, .Slice, .Dynamic, .Raw:
			if (^runtime.Raw_Slice)(cur_at).len != 0 {
				return false
			}
		case .Map:
			if runtime.map_len((^runtime.Raw_Map)(cur_at)^) != 0 {
				return false
			}
		case .Maybe, .Ptr, .Union:
			if !is_unset(plan, cur_rec, cur_at) {
				return false
			}
		case .Bool:
			if (^bool)(cur_at)^ {
				return false
			}
		case .F32:
			if transmute(u32)(^f32)(cur_at)^ != 0 {
				return false
			}
		case .F64:
			if transmute(u64)(^f64)(cur_at)^ != 0 {
				return false
			}
		case .I8, .I16, .I32, .I64, .U8, .U16, .U32, .U64, .Enum, .Bool_Wide, .Time:
			if read_size(cur_at, int(m.size)) != 0 {
				return false
			}
		case .Bit_Set:
			for i in 0 ..< uintptr(m.size) {
				if (^u8)(cur_at + i)^ != 0 {
					return false
				}
			}
		case .Struct, .Required:
			if m.count > 0 {
				if sp < len(stack) {
					stack[sp] = {cur_rec, cur_at, 0, int(m.count)}
					sp += 1
				} else {
					block := ([^]Record)(cur_rec.first)
					for j in 0 ..< int(m.count) {
						member := &block[j]
						if !is_empty(plan, member, cur_at + uintptr(member.offset)) {
							return false
						}
					}
				}
			}
		case .Array:
			if m.count > 0 {
				elem := element_of(cur_rec)
				if is_packed_scalar(elem.kind) {
					for i in 0 ..< uintptr(m.size) * uintptr(m.count) {
						if (^u8)(cur_at + i)^ != 0 {
							return false
						}
					}
				} else if sp < len(stack) {
					stack[sp] = {cur_rec, cur_at, 0, int(m.count)}
					sp += 1
				} else {
					for j in 0 ..< int(m.count) {
						if !is_empty(plan, elem, cur_at + uintptr(j) * uintptr(m.size)) {
							return false
						}
					}
				}
			}
		}
		for {
			if sp == 0 {
				return true
			}
			f := &stack[sp - 1]
			if f.i >= f.n {
				sp -= 1
				continue
			}
			idx := f.i
			f.i += 1
			if f.rec.kind == .Array {
				cur_rec = element_of(f.rec)
				cur_at = f.at + uintptr(idx) * uintptr(plan.meta[f.rec.meta].size)
			} else {
				member := intrinsics.ptr_offset(f.rec.first, idx)
				cur_rec = member
				cur_at = f.at + uintptr(member.offset)
			}
			break
		}
	}
}

// Invariant: `rec.meta < len(plan.meta)` by `plan_make`.
@(private = "file", require_results)
is_unset :: proc "contextless" (plan: ^Plan, rec: ^Record, at: uintptr) -> bool #no_bounds_check {
	m := &plan.meta[rec.meta]
	#partial switch rec.kind {
	case .Ptr:
		return (^uintptr)(at)^ == 0
	case .Maybe:
		return maybe_is_nil(m, at)
	case .Union:
		return union_active_arm(plan, m, at) == nil
	}
	return false
}

// Invariant: `len(ei.names) == len(ei.values)` by Odin runtime `Type_Info_Enum`.
@(private, require_results)
enum_lookup_name :: proc "contextless" (plan: ^Plan, ei: ^runtime.Type_Info_Enum, value: i64) -> (string, bool) #no_bounds_check {
	if plan.options.enums == .Name && ei != nil {
		for ev, idx in ei.values {
			if i64(ev) == value {
				return ei.names[idx], true
			}
		}
	}
	return "", false
}

// Invariant: `m.map_info != nil` for `.Map` records by `plan_make`.
@(private, require_results)
decode_map_key :: proc "contextless" (plan: ^Plan, m: ^Meta, key: uintptr) -> Direct_Key #no_bounds_check {
	size := int(m.map_info.ks.size_of_type)
	#partial switch m.key_kind {
	case .String:
		return {.Text, (^string)(key)^, 0}
	case .Enum:
		raw := read_size(key, size)
		signed := .Signed in m.flags
		sv := sign_extend(raw, size) if signed else i64(raw)
		if name, ok := enum_lookup_name(plan, m.enum_info, sv); ok {
			return {.Text, name, 0}
		}
		return {.Int, "", u64(sv)} if signed else {.Uint, "", raw}
	case .I8, .I16, .I32, .I64:
		return {.Int, "", u64(sign_extend(read_size(key, size), size))}
	}
	return {.Uint, "", read_size(key, size)}
}

// The text an enum's or bit set's `value` is written as, its member's name under `.Name` with `named` set, else its integer.
// Invariant: `SCALAR_ROOM == 64 >= 20` (max decimal digits of `i64`/`u64`).
@(private = "file", require_results)
spell_enum_value :: proc "contextless" (plan: ^Plan, m: ^Meta, value: i64, buf: ^[SCALAR_ROOM]u8) -> (text: string, named: bool) #no_bounds_check {
	if name, ok := enum_lookup_name(plan, m.enum_info, value); ok {
		return name, true
	}
	n := spell.put_i64(&buf[0], value) if .Signed in m.flags else spell.put_u64(&buf[0], u64(value))
	return string(buf[:n]), false
}

// Invariant: `rec.meta < len(plan.meta)` and `SCALAR_ROOM == 64 >= 20`.
@(private = "file", require_results)
key_text :: proc "contextless" (plan: ^Plan, rec: ^Record, key: uintptr, buf: ^[SCALAR_ROOM]u8) -> string #no_bounds_check {
	dk := decode_map_key(plan, &plan.meta[rec.meta], key)
	switch dk.kind {
	case .Text:
		return dk.text
	case .Int:
		return string(buf[:spell.put_i64(&buf[0], i64(dk.raw))])
	case .Uint:
		return string(buf[:spell.put_u64(&buf[0], dk.raw)])
	}
	return ""
}

@(private, require_results)
sign_extend :: proc "contextless" (v: u64, size: int) -> i64 {
	switch size {
	case 1: return i64(i8(v))
	case 2: return i64(i16(v))
	case 4: return i64(i32(v))
	}
	return i64(v)
}

// The token of the scalar of `rec` at `at`, spelled into `buf` without allocating.
// Invariant: `rec.meta < len(plan.meta)` and `SCALAR_ROOM == 64` fits every formatted scalar/timestamp.
@(private = "file", require_results)
scalar_of :: proc "contextless" (plan: ^Plan, rec: ^Record, at: uintptr, buf: ^[SCALAR_ROOM]u8) -> (s: Scalar, err: tape.Error) #no_bounds_check {
	m := &plan.meta[rec.meta]
	#partial switch rec.kind {
	case .String:
		return {.String, (^string)(at)^}, nil
	case .Bool:
		return {.True if (^bool)(at)^ else .False, ""}, nil
	case .Bool_Wide:
		return {.True if read_size(at, int(m.size)) != 0 else .False, ""}, nil
	case .I8, .I16, .I32, .I64:
		sz := int(m.size)
		return {.Number, string(buf[:spell.put_i64(&buf[0], sign_extend(read_size(at, sz), sz))])}, nil
	case .U8, .U16, .U32, .U64:
		return {.Number, string(buf[:spell.put_u64(&buf[0], read_size(at, int(m.size)))])}, nil
	case .F32:
		return {.Number, float_text(buf, f64((^f32)(at)^), 32)}, nil
	case .F64:
		return {.Number, float_text(buf, (^f64)(at)^, 64)}, nil
	case .Enum:
		signed := .Signed in m.flags
		raw := read_size(at, int(m.size))
		text, named := spell_enum_value(plan, m, sign_extend(raw, int(m.size)) if signed else i64(raw), buf)
		return {.String if named else .Number, text}, nil
	case .Time:
		text, ok := format_time_utc(at, buf)
		if !ok {
			return {}, tape.Bad_Option{"time"}
		}
		return {.String, text}, nil
	case .Raw:
		return {}, tape.Bad_Option{"raw"}
	}
	return {}, tape.Bad_Option{"type"}
}

// Formats the `time.Time` at `at` as UTC RFC 3339 into `buf`. Invariant: `SCALAR_ROOM == 64 >= 30`.
@(private, require_results)
format_time_utc :: proc "contextless" (at: uintptr, buf: ^[SCALAR_ROOM]u8) -> (string, bool) #no_bounds_check {
	n, ok := spell.put_rfc3339_utc(buf[:], (^time.Time)(at)^._nsec)
	return string(buf[:n]), ok
}

// Formats `f` via `spell.put_f32`/`put_f64` (which preserve `.0` on whole finite floats and `-0.0` sign bit) and
// spells non-finite values as `"NaN"`, `"Inf"`, or `"-Inf"`. Invariant: `SCALAR_ROOM == 64 >= 32`.
@(private = "file", require_results)
float_text :: proc "contextless" (buf: ^[SCALAR_ROOM]u8, f: f64, bits: int) -> string #no_bounds_check {
	n: int
	ok: bool
	if bits == 32 {
		n, ok = spell.put_f32(&buf[0], f32(f))
	} else {
		n, ok = spell.put_f64(&buf[0], f)
	}
	if ok {
		return string(buf[:n])
	}
	if f != f {
		return "NaN"
	}
	return "-Inf" if f < 0 else "Inf"
}
