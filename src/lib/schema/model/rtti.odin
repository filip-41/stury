// Shared RTTI scalar/container readers, enum spelling, and sorted map entry collector.
package model

import "base:intrinsics"
import "base:runtime"
import "core:reflect"
import "core:strconv"
import "core:strings"
import base_sort "stury:lib/base/sort"
import "stury:lib/ops/typed"

@(private)
list_span :: proc "contextless" (tn: ^Type_Node, ptr: rawptr) -> (uintptr, int) {
	#partial switch tn.kind {
	case .Slice:      rs := (^runtime.Raw_Slice)(ptr); return uintptr(rs.data), rs.len
	case .Dynamic:    rd := (^runtime.Raw_Dynamic_Array)(ptr); return uintptr(rd.data), rd.len
	case .Array:      return uintptr(ptr), tn.count
	case .Fixed_List: return uintptr(ptr), (^int)(uintptr(ptr) + tn.len_offset)^
	}
	return 0, 0
}

// The integer readers take the width from the distance to the first kind of their run.
#assert(int(Type_Kind.I16) == int(Type_Kind.I8) + 1 && int(Type_Kind.I32) == int(Type_Kind.I8) + 2 && int(Type_Kind.I64) == int(Type_Kind.I8) + 3)
#assert(int(Type_Kind.U16) == int(Type_Kind.U8) + 1 && int(Type_Kind.U32) == int(Type_Kind.U8) + 2 && int(Type_Kind.U64) == int(Type_Kind.U8) + 3)

@(private)
read_wide_bool :: proc "contextless" (ptr: rawptr, size: int) -> bool { return typed.read_size(uintptr(ptr), size) != 0 }
@(private)
read_signed_int :: proc "contextless" (ptr: rawptr, kind: Type_Kind) -> i64 { sz := 1 << uint(int(kind) - int(Type_Kind.I8)); return typed.sign_extend(typed.read_size(uintptr(ptr), sz), sz) }
@(private)
read_unsigned_int :: proc "contextless" (ptr: rawptr, kind: Type_Kind) -> u64 { return typed.read_size(uintptr(ptr), 1 << uint(int(kind) - int(Type_Kind.U8))) }
@(private)
read_enum_value :: proc(ptr: rawptr, size: int, ei: ^runtime.Type_Info_Enum) -> i64 {
	iv, _ := runtime.type_info_base(ei.base).variant.(^runtime.Type_Info_Integer)
	raw := typed.read_size(uintptr(ptr), size)
	return typed.sign_extend(raw, size) if iv.signed else i64(raw)
}
@(private)
read_union_tag :: proc "contextless" (ptr: rawptr, offset: uintptr, size: int) -> i64 { return i64(typed.read_size(uintptr(ptr) + offset, size)) }

@(private)
Sorted_Map_Entry :: struct { key_text: string, val_ptr: rawptr }

// Entries sort by their key text, so integer keys come in text order (10 before 9).
// Enum keys respect registered `Enum_Info` renames and `by_number` spelling from `plan`.
@(private)
collect_sorted_map_entries :: proc(plan: ^Type_Plan, map_tn: ^Type_Node, map_ptr: rawptr, scratch: runtime.Allocator) -> (res: []Sorted_Map_Entry, bad_enum: bool, err: runtime.Allocator_Error) {
	rm := (^runtime.Raw_Map)(map_ptr)
	if rm.len == 0 { return nil, false, nil }
	out := make([dynamic]Sorted_Map_Entry, 0, rm.len, scratch) or_return
	key_tn := &plan.nodes[map_tn.key_node] if (plan != nil && map_tn.key_node >= 0) else nil
	enum_info := &plan.enums[key_tn.enum_idx] if (key_tn != nil && key_tn.kind == .Enum && key_tn.enum_idx >= 0) else nil
	it := 0
	for k, val in reflect.iterate_map(any{map_ptr, map_tn.ti.id}, &it) {
		ktext, kbad, kerr := format_map_key(k, enum_info, scratch)
		if kbad || kerr != nil { return nil, kbad, kerr }
		append(&out, Sorted_Map_Entry{ktext, val.data}) or_return
	}
	base_sort.by(out[:], proc(a, b: Sorted_Map_Entry) -> bool { return a.key_text < b.key_text })
	return out[:], false, nil
}

@(private = "file")
format_map_key :: proc(k: any, ei: ^Enum_Info, scratch: runtime.Allocator) -> (text: string, bad_enum: bool, err: runtime.Allocator_Error) {
	base := runtime.type_info_base(type_info_of(k.id))
	#partial switch v in base.variant {
	case ^runtime.Type_Info_String:
		if v.is_cstring { cs := (^cstring)(k.data)^; return string(cs) if cs != nil else "", false, nil }
		return (^string)(k.data)^, false, nil
	case ^runtime.Type_Info_Integer:
		buf: [32]u8 = ---
		if v.signed { iv, _ := reflect.as_i64(k); s, cerr := strings.clone(strconv.write_int(buf[:], iv, 10), scratch); return s, false, cerr }
		uv, _ := reflect.as_u64(k); s, cerr := strings.clone(strconv.write_uint(buf[:], uv, 10), scratch); return s, false, cerr
	case ^runtime.Type_Info_Enum:
		ev := read_enum_value(k.data, base.size, v)
		buf: [32]u8 = ---
		if ei != nil {
			found := false
			for val, i in ei.values {
				if val == ev {
					if ei.by_name { return ei.names[i], false, nil }
					found = true; break
				}
			}
			if !found { return "", true, nil }
			s, cerr := strings.clone(strconv.write_uint(buf[:], u64(ev), 10) if ei.is_unsigned else strconv.write_int(buf[:], ev, 10), scratch)
			return s, false, cerr
		}
		for val, i in v.values { if i64(val) == ev { return v.names[i], false, nil } }
		iv, _ := runtime.type_info_base(v.base).variant.(^runtime.Type_Info_Integer)
		s, cerr := strings.clone(strconv.write_uint(buf[:], u64(ev), 10) if (iv != nil && !iv.signed) else strconv.write_int(buf[:], ev, 10), scratch)
		return s, false, cerr
	}
	return "", false, nil
}

@(private)
type_name_short :: proc(ti: ^runtime.Type_Info) -> string {
	if ti == nil { return "" }
	if named, ok := ti.variant.(^runtime.Type_Info_Named); ok { return named.name }
	#partial switch v in ti.variant {
	case ^runtime.Type_Info_String:  return "cstring" if v.is_cstring else "string"
	case ^runtime.Type_Info_Boolean: return "bool"
	case ^runtime.Type_Info_Integer:
		idx := intrinsics.count_trailing_zeros(ti.size)
		names := [5]string{"i8", "i16", "i32", "i64", "i128"} if v.signed else [5]string{"u8", "u16", "u32", "u64", "u128"}
		if idx < 5 { return names[idx] }
	case ^runtime.Type_Info_Float:   return "f16" if ti.size == 2 else ("f32" if ti.size == 4 else "f64")
	case ^runtime.Type_Info_Slice, ^runtime.Type_Info_Dynamic_Array, ^runtime.Type_Info_Array, ^runtime.Type_Info_Enumerated_Array: return "array"
	case ^runtime.Type_Info_Map, ^runtime.Type_Info_Struct: return "object"
	}
	return "value"
}
