package markup

import "base:runtime"
import "core:time"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"

// Struct plan cache, RTTI classification, and fallback field lookup for markup unmarshaling.

@(private)
Scalar_Kind :: enum u8 { None, String, Bool, I32, I64, U64, F64, Other }

@(private)
Field_Flag :: enum u8 { Required, Text, List, String_Slice }

@(private)
Field_Flags :: bit_set[Field_Flag; u8]

@(private)
Field_Plan :: struct {
	name:        string,
	offset:      uintptr,
	ti:          ^runtime.Type_Info,
	size:        u32,
	scalar_kind: Scalar_Kind,
	flags:       Field_Flags,
}

@(private)
Struct_Flag :: enum u8 { Has_Required, Has_Text, Has_Multi_Text, Flat }

@(private)
Struct_Flags :: bit_set[Struct_Flag; u8]

@(private)
Struct_Plan :: struct {
	tid:         typeid,
	fields:      [dynamic]Field_Plan,
	owned_names: [dynamic]string,
	slots:       []i32,
	mask:        u32,
	text_field:  i32,
	req_mask_lo: u64,
	flags:       Struct_Flags,
}

@(private)
is_word_size :: #force_inline proc "contextless" (sz: int) -> bool {
	return sz == 1 || sz == 2 || sz == 4 || sz == 8
}

@(private)
is_native_endian :: #force_inline proc "contextless" (e: runtime.Platform_Endianness) -> bool {
	return e == .Platform || e == (.Little if ODIN_ENDIAN == .Little else .Big)
}

@(private)
classify_scalar :: proc "contextless" (ti: ^runtime.Type_Info) -> Scalar_Kind {
	if ti.id == typed.Raw { return .None }
	if ti.id == time.Time { return .Other }
	base := runtime.type_info_base(ti)
	#partial switch info in base.variant {
	case ^runtime.Type_Info_String:  return .String if (!info.is_cstring && info.encoding == .UTF_8) else .Other
	case ^runtime.Type_Info_Boolean: return .Bool if base.size == 1 else .Other
	case ^runtime.Type_Info_Integer:
		if is_native_endian(info.endianness) {
			if info.signed {
				if base.size == 4 { return .I32 }
				if base.size == 8 { return .I64 }
			} else if base.size == 8 {
				return .U64
			}
		}
		return .Other
	case ^runtime.Type_Info_Float: return .F64 if (info.endianness == .Platform && base.size == 8) else .Other
	case ^runtime.Type_Info_Enum:  return .Other
	}
	return .None
}

@(private = "file")
is_string_slice :: #force_inline proc "contextless" (ti: ^runtime.Type_Info) -> bool {
	sl, ok := runtime.type_info_base(ti).variant.(^runtime.Type_Info_Slice)
	if !ok || sl.elem.id == typed.Raw { return false }
	sb, sok := runtime.type_info_base(sl.elem).variant.(^runtime.Type_Info_String)
	return sok && !sb.is_cstring && sb.encoding == .UTF_8
}

@(private = "file")
fnv1a_32 :: #force_inline proc "contextless" (s: string) -> u32 #no_bounds_check {
	h := u32(2166136261)
	b := raw_data(s)
	for i in 0 ..< len(s) { h = (h ~ u32(b[i])) * 16777619 }
	return h
}

@(private = "file")
add_field_plan :: #force_inline proc "contextless" (sp: ^Struct_Plan, fields: []Field_Plan, count: ^int, name: string, offset: uintptr, fti: ^runtime.Type_Info, req: bool) {
	idx := count^
	fflags: Field_Flags
	if name == tape.TEXT_KEY || name == "$text" {
		fflags += {.Text}
		if .Has_Text in sp.flags { sp.flags += {.Has_Multi_Text} } else { sp.text_field = i32(idx) }
		sp.flags += {.Has_Text}
	}
	if req {
		fflags += {.Required}
		sp.flags += {.Has_Required}
		if idx < 64 { sp.req_mask_lo |= u64(1) << uint(idx) }
	}
	if can_be_list(fti) { fflags += {.List} }
	if is_string_slice(fti) { fflags += {.String_Slice} }
	fields[idx] = {
		name = name, offset = offset, ti = fti, size = u32(fti.size),
		scalar_kind = classify_scalar(fti), flags = fflags,
	}
	count^ = idx + 1
}

@(private)
destroy_struct_plan :: proc(sp: ^Struct_Plan, tmp: runtime.Allocator) {
	for s in sp.owned_names { delete(s, tmp) }
	delete(sp.owned_names)
	delete(sp.fields)
	delete(sp.slots, tmp)
}

@(private)
get_struct_plan :: proc(cx: ^Doc_Cx, ti: ^runtime.Type_Info, info: ^runtime.Type_Info_Struct) -> (plan: ^Struct_Plan, err: runtime.Allocator_Error) {
	if cx.last_plan_idx < len(cx.plans) && cx.plans[cx.last_plan_idx].tid == ti.id { return &cx.plans[cx.last_plan_idx], nil }
	for &sp, idx in cx.plans {
		if sp.tid == ti.id { cx.last_plan_idx = idx; return &sp, nil }
	}

	sp := Struct_Plan{tid = ti.id, text_field = -1}
	count := 0
	if cursor, found := typed.plan_find_struct(cx.read.plan, ti.id); found {
		fields_dyn, ferr := make([dynamic]Field_Plan, cursor.count, cursor.count, cx.tmp)
		if ferr != nil { return nil, ferr }
		for i in 0 ..< cursor.count {
			f := typed.plan_struct_field(cursor, i)
			add_field_plan(&sp, fields_dyn[:], &count, f.name, f.offset, type_info_of(f.type), f.required)
		}
		sp.fields = fields_dyn
	} else {
		fields_dyn, ferr := make([dynamic]Field_Plan, 0, int(info.field_count), cx.tmp)
		if ferr != nil { return nil, ferr }
		sp.fields = fields_dyn
		if gerr := gather_struct_fields(cx, &sp, &sp.fields, info, 0); gerr != nil {
			destroy_struct_plan(&sp, cx.tmp)
			return nil, gerr
		}
		count = len(sp.fields)
	}

	if count <= 64 {
		flat := true
		str_slices := 0
		for &fp in sp.fields {
			if fp.scalar_kind != .None { continue }
			if .String_Slice in fp.flags && .Text not_in fp.flags && str_slices == 0 { str_slices += 1; continue }
			flat = false
			break
		}
		if flat { sp.flags += {.Flat} }
	}

	if count > 8 {
		cap_slots := 16
		for cap_slots < count * 2 { cap_slots <<= 1 }
		slots, serr := make([]i32, cap_slots, cx.tmp)
		if serr != nil {
			destroy_struct_plan(&sp, cx.tmp)
			return nil, serr
		}
		mask := u32(cap_slots - 1)
		for i in 0 ..< cap_slots { slots[i] = -1 }
		for &fp, fi in sp.fields {
			s := fnv1a_32(fp.name) & mask
			for {
				cur := slots[s]
				if cur < 0 { slots[s] = i32(fi); break }
				if sp.fields[cur].name == fp.name { break }
				s = (s + 1) & mask
			}
		}
		sp.slots, sp.mask = slots, mask
	}
	if _, aerr := append(&cx.plans, sp); aerr != nil {
		destroy_struct_plan(&sp, cx.tmp)
		return nil, aerr
	}
	cx.last_plan_idx = len(cx.plans) - 1
	return &cx.plans[cx.last_plan_idx], nil
}

@(private)
plan_find_field :: #force_no_inline proc "contextless" (sp: ^Struct_Plan, name: string) -> int #no_bounds_check {
	if .Has_Text in sp.flags && len(name) == 5 && raw_data(name)[0] == '#' && name == tape.TEXT_KEY { return int(sp.text_field) }
	if len(sp.slots) == 0 {
		n := len(name)
		if n == 0 { return -1 }
		c0 := raw_data(name)[0]
		for &fp, i in sp.fields {
			if len(fp.name) == n && raw_data(fp.name)[0] == c0 && fp.name == name { return i }
		}
		return -1
	}
	mask := sp.mask
	slot := fnv1a_32(name) & mask
	for {
		idx := sp.slots[slot]
		if idx < 0 { return -1 }
		if sp.fields[idx].name == name { return int(idx) }
		slot = (slot + 1) & mask
	}
}

@(private)
can_be_list :: proc "contextless" (ti: ^runtime.Type_Info) -> bool {
	work: [32]^runtime.Type_Info = ---
	seen: [32]^runtime.Type_Info = ---
	work[0] = ti
	n, nseen := 1, 0
	for n > 0 {
		n -= 1
		base := runtime.type_info_base(work[n])
		#partial switch v in base.variant {
		case ^runtime.Type_Info_Dynamic_Array, ^runtime.Type_Info_Slice, ^runtime.Type_Info_Array, ^runtime.Type_Info_Enumerated_Array, ^runtime.Type_Info_Bit_Set:
			return true
		case ^runtime.Type_Info_Pointer:
			if v.elem != nil && seen_type_add(seen[:], &nseen, base) && n < len(work) {
				work[n] = v.elem
				n += 1
			}
		case ^runtime.Type_Info_Union:
			if seen_type_add(seen[:], &nseen, base) {
				for arm in v.variants {
					if n < len(work) { work[n] = arm; n += 1 }
				}
			}
		}
	}
	return false
}

@(private = "file")
gather_struct_fields :: proc(cx: ^Doc_Cx, sp: ^Struct_Plan, out: ^[dynamic]Field_Plan, info: ^runtime.Type_Info_Struct, base: uintptr) -> runtime.Allocator_Error {
	for i in 0 ..< int(info.field_count) {
		fname, ftag, fti, foff := info.names[i], info.tags[i], info.types[i], base + info.offsets[i]
		if inner, ok := typed.using_embedded_struct(info, i); ok {
			if parsed, pok := typed.tag_parse(ftag, cx.cfg.tag); pok && parsed.skip { continue }
			gather_struct_fields(cx, sp, out, inner, foff) or_return
			continue
		}
		if fname == "_" { continue }
		name, req, skip := struct_field_name(cx, sp, info, i, cx.cfg.tag) or_return
		if !skip {
			idx := len(out)
			append(out, Field_Plan{}) or_return
			cnt := idx
			add_field_plan(sp, out[:], &cnt, name, foff, fti, req)
		}
	}
	return nil
}

@(private = "file")
struct_field_name :: proc(cx: ^Doc_Cx, sp: ^Struct_Plan, info: ^runtime.Type_Info_Struct, idx: int, tag_key: string) -> (name: string, required: bool, skip: bool, err: runtime.Allocator_Error) {
	parsed, ok := typed.tag_parse(info.tags[idx], tag_key)
	if !ok { return info.names[idx], false, false, nil }
	if parsed.skip { return "", false, true, nil }
	if len(parsed.head) == 0 { return info.names[idx], parsed.required, false, nil }
	if !parsed.escaped { return parsed.head, parsed.required, false, nil }
	buf := make([]u8, len(parsed.head), cx.tmp) or_return
	n := 0
	for k := 0; k < len(parsed.head); k += 1 {
		if parsed.head[k] == '\\' && k + 1 < len(parsed.head) { k += 1 }
		buf[n] = parsed.head[k]
		n += 1
	}
	if sp.owned_names.allocator.procedure == nil { sp.owned_names.allocator = cx.tmp }
	if _, aerr := append(&sp.owned_names, string(buf)); aerr != nil {
		delete(buf, cx.tmp)
		return "", false, false, aerr
	}
	return string(buf[:n]), parsed.required, false, nil
}
