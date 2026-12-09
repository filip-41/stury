// Deep copy, structural equality and free over arbitrary Odin values.
//
// The walk keeps its pending work in a stack of frames on the heap, one chain of frames per level of nesting, so the
// native stack stays flat and the memory used follows the depth of a value, not its element count. Every op takes a
// tree: Copy and Equal of a pointer cycle never end, and Free of one releases a block twice.
//
// Copy needs a zeroed destination and leaves it partly built when it fails, so the caller frees it. Equal ignores
// padding and compares floats by value, so `-0.0` equals `0.0` and NaN equals nothing. Free zeroes nothing inside
// the value. Pointers to a type copy their target. A multi-pointer, an `any`, a procedure and a raw union are plain
// bytes and are copied and compared as such.
package model

import "base:runtime"
import "core:mem"
import "core:reflect"
import "core:sort"
import "core:strconv"
import "core:strings"
import "stury:lib/ops/typed"

@(private)
Values_Op :: enum u8 { Copy, Equal, Free, Rebind }

// A `Range` walks the elements of type `ti` from `a` (and `b`) up to the address `extra`, `Fields` the fields of the
// struct `ti` from index `extra`, `Map_Entries` the map `ti` from iterator position `extra`. `Map_Insert` adds the
// copied entry staged in key buffer `b` and value buffer `extra` to the map `a`.
@(private)
Frame_Kind :: enum uintptr { Value, Range, Fields, Map_Entries, Free_Block, Free_Map, Map_Insert }
@(private)
Frame :: struct { kind: Frame_Kind, ti: ^runtime.Type_Info, a, b: rawptr, extra: uintptr, alloc: runtime.Allocator }

@(private)
INLINE_FRAMES :: 8

// The first frames live in `inline` (a stack buffer in `values`), the rest in `dyn` once `cap(dyn)` is non-zero.
// Kept as a multi-pointer so escape analysis does not track per-element paths through an embedded struct array.
@(private)
Frame_Stack :: struct { inline: [^]Frame, n: int, dyn: [dynamic]Frame }

@(private)
frames_of :: #force_inline proc(s: ^Frame_Stack) -> []Frame { return s.dyn[:] if cap(s.dyn) > 0 else s.inline[:s.n] }

@(private)
cs_push :: #force_inline proc(s: ^Frame_Stack, f: Frame) -> runtime.Allocator_Error {
	if cap(s.dyn) == 0 {
		if s.n < INLINE_FRAMES { s.inline[s.n] = f; s.n += 1; return nil }
		reserve(&s.dyn, INLINE_FRAMES * 4) or_return; append(&s.dyn, ..s.inline[:INLINE_FRAMES]) or_return
	}
	_, err := append(&s.dyn, f); return err
}

@(private)
cs_pop :: #force_inline proc(s: ^Frame_Stack) -> Frame {
	if cap(s.dyn) > 0 { return pop(&s.dyn) }
	s.n -= 1; return s.inline[s.n]
}

// `allocator` owns the copies, `scratch` holds the frame stack once it outgrows its inline part and the entries of a
// map copy before they are inserted.
@(private)
values :: proc(op: Values_Op, a, b: rawptr, ti: ^runtime.Type_Info, allocator: runtime.Allocator, scratch := context.allocator, rebind_to := runtime.Allocator{}) -> (same: bool, err: runtime.Allocator_Error) {
	scr := scratch if scratch.procedure != nil else (allocator if allocator.procedure != nil else context.allocator)
	inline_buf: [INLINE_FRAMES]Frame = ---
	st: Frame_Stack = {inline = raw_data(inline_buf[:])}; st.dyn.allocator = scr
	defer {
		for f in frames_of(&st) {
			if f.kind == .Map_Insert {
				v := f.ti.variant.(^runtime.Type_Info_Map)
				free_value(f.b, v.key, f.alloc)
				free_value(rawptr(f.extra), v.value, f.alloc)
				runtime.mem_free(f.b, scr)
				runtime.mem_free(rawptr(f.extra), scr)
			}
		}
		if cap(st.dyn) > 0 { delete(st.dyn) }
	}
	cs_push(&st, {kind = .Value, a = a, b = b, ti = ti, alloc = allocator}) or_return

	for len(frames_of(&st)) > 0 {
		f := cs_pop(&st)
		switch f.kind {
		case .Free_Block: if f.a != nil { runtime.mem_free(f.a, f.alloc) }; continue
		case .Free_Map:   _ = typed.raw_map_free((^runtime.Raw_Map)(f.a)^, f.ti.variant.(^runtime.Type_Info_Map).map_info); continue
		case .Map_Insert:
			v := f.ti.variant.(^runtime.Type_Info_Map)
			_, failed := typed.raw_map_set((^runtime.Raw_Map)(f.a), v.map_info, f.b, rawptr(f.extra))
			if failed != nil { free_value(f.b, v.key, f.alloc); free_value(rawptr(f.extra), v.value, f.alloc) }
			runtime.mem_free(f.b, scr); runtime.mem_free(rawptr(f.extra), scr)
			if failed != nil { return false, .Out_Of_Memory }
			continue
		case .Map_Entries:
			if !(map_step(&st, op, f) or_return) { return false, nil }
			continue
		case .Fields:
			v := f.ti.variant.(^runtime.Type_Info_Struct); i := int(f.extra)
			if i + 1 < int(v.field_count) { rest := f; rest.extra += 1; cs_push(&st, rest) or_return }
			cs_push(&st, {kind = .Value, a = rawptr(uintptr(f.a) + v.offsets[i]), b = rawptr(uintptr(f.b) + v.offsets[i]), ti = v.types[i], alloc = f.alloc}) or_return
			continue
		case .Range:
			size := uintptr(f.ti.size)
			if uintptr(f.a) + size < f.extra { rest := f; rest.a, rest.b = rawptr(uintptr(f.a) + size), rawptr(uintptr(f.b) + size); cs_push(&st, rest) or_return }
			fallthrough
		case .Value:
		}
		base := runtime.type_info_base(f.ti)
		#partial switch v in base.variant {
		case ^runtime.Type_Info_String:
			if v.encoding != .UTF_8 {
				switch op {
				case .Copy: return false, .Invalid_Argument
				case .Equal:
					if v.is_cstring {
						x, y := (^cstring16)(f.a)^, (^cstring16)(f.b)^
						if (x == nil) != (y == nil) { return false, nil }
						if x != nil && x != y {
							px, py := ([^]u16)(x), ([^]u16)(y)
							for i := 0; ; i += 1 {
								if px[i] != py[i] { return false, nil }
								if px[i] == 0 { break }
							}
						}
					} else if (^string16)(f.a)^ != (^string16)(f.b)^ {
						return false, nil
					}
				case .Free, .Rebind:
				}
				continue
			}
			if v.is_cstring {
				x, y := (^cstring)(f.a), (^cstring)(f.b)
				switch op {
				case .Copy:  if y^ != nil { x^ = strings.clone_to_cstring(string(y^), f.alloc) or_return }
				case .Equal: if string(x^) != string(y^) || (x^ == nil) != (y^ == nil) { return false, nil }
				case .Free:  if x^ != nil { delete(x^, f.alloc) }
				case .Rebind:
				}
			} else {
				x, y := (^string)(f.a), (^string)(f.b)
				switch op {
				case .Copy:  x^ = strings.clone(y^, f.alloc) or_return if len(y^) > 0 else ""
				case .Equal: if x^ != y^ { return false, nil }
				case .Free:  if len(x^) > 0 { delete(x^, f.alloc) }
				case .Rebind:
				}
			}
			continue
		case ^runtime.Type_Info_Float:
			if op == .Equal {
				x, _ := reflect.as_f64(any{f.a, base.id}); y, _ := reflect.as_f64(any{f.b, base.id})
				if x != y { return false, nil }
				continue
			}
		case ^runtime.Type_Info_Slice:
			x, y := (^runtime.Raw_Slice)(f.a), (^runtime.Raw_Slice)(f.b)
			switch op {
			case .Copy:
				if y.len == 0 || y.data == nil { continue }
				x^ = {raw_data(runtime.mem_alloc(y.len * max(v.elem.size, 1), v.elem.align, f.alloc) or_return), y.len}
			case .Equal: if x.len != y.len { return false, nil }
			case .Free:  cs_push(&st, {kind = .Free_Block, a = x.data, alloc = f.alloc}) or_return
			case .Rebind:
			}
			if !(push_elements(&st, op, x.data, y.data, x.len, v.elem, f.alloc) or_return) { return false, nil }
			if op == .Free { x^ = {} }
			continue
		case ^runtime.Type_Info_Dynamic_Array:
			x, y := (^runtime.Raw_Dynamic_Array)(f.a), (^runtime.Raw_Dynamic_Array)(f.b); owner := f.alloc
			switch op {
			case .Copy:
				x.allocator = f.alloc
				if y.len == 0 || y.data == nil { continue }
				x.data = raw_data(runtime.mem_alloc(y.len * max(v.elem.size, 1), v.elem.align, f.alloc) or_return)
				x.len, x.cap = y.len, y.len
			case .Equal:  if x.len != y.len { return false, nil }
			case .Free:   if x.allocator.procedure != nil { owner = x.allocator }; cs_push(&st, {kind = .Free_Block, a = x.data, alloc = owner}) or_return
			case .Rebind: if x.allocator.procedure == f.alloc.procedure && x.allocator.data == f.alloc.data { x.allocator = rebind_to }
			}
			if !(push_elements(&st, op, x.data, y.data, x.len, v.elem, owner) or_return) { return false, nil }
			if op == .Free { x.data, x.len, x.cap = nil, 0, 0 }
			continue
		case ^runtime.Type_Info_Fixed_Capacity_Dynamic_Array:
			xn, yn := (^int)(uintptr(f.a) + v.len_offset), (^int)(uintptr(f.b) + v.len_offset)
			if op == .Copy { xn^ = yn^ } else if op == .Equal && xn^ != yn^ { return false, nil }
			if !(push_elements(&st, op, f.a, f.b, xn^, v.elem, f.alloc) or_return) { return false, nil }
			continue
		case ^runtime.Type_Info_Array:
			if !(push_elements(&st, op, f.a, f.b, v.count, v.elem, f.alloc) or_return) { return false, nil }
			continue
		case ^runtime.Type_Info_Enumerated_Array:
			if !v.is_sparse {
				if !(push_elements(&st, op, f.a, f.b, v.count, v.elem, f.alloc) or_return) { return false, nil }
				continue
			}
		case ^runtime.Type_Info_Struct:
			// A raw union is plain bytes: leave the switch for the bitwise path below.
			if .raw_union in v.flags { break }
			if v.field_count > 0 { cs_push(&st, {kind = .Fields, ti = base, a = f.a, b = f.b, alloc = f.alloc}) or_return }
			continue
		case ^runtime.Type_Info_Pointer:
			x, y := (^rawptr)(f.a), (^rawptr)(f.b)
			switch op {
			case .Copy:
				if v.elem == nil || y^ == nil { x^ = y^; continue }
				x^ = raw_data(runtime.mem_alloc(max(v.elem.size, 1), v.elem.align, f.alloc) or_return)
			case .Equal:
				if x^ == y^ { continue }
				if v.elem == nil || x^ == nil || y^ == nil { return false, nil }
			case .Free:
				if v.elem == nil || x^ == nil { continue }
				cs_push(&st, {kind = .Free_Block, a = x^, alloc = f.alloc}) or_return
			case .Rebind:
				if v.elem == nil || x^ == nil { continue }
			}
			target, source := x^, y^; if op == .Free { x^ = nil }
			if !(push_elements(&st, op, target, source, 1, v.elem, f.alloc) or_return) { return false, nil }
			continue
		case ^runtime.Type_Info_Union:
			if reflect.type_info_union_is_pure_maybe(v^) { cs_push(&st, {kind = .Value, a = f.a, b = f.b, ti = v.variants[0], alloc = f.alloc}) or_return; continue }
			tag := reflect.get_union_variant_raw_tag(any{f.b if op == .Copy else f.a, f.ti.id})
			// The arm is copied into a payload cleared of what the bytewise copy put in front of the tag.
			if op == .Copy { mem.copy(f.a, f.b, base.size); mem.zero(f.a, int(v.tag_offset)) } else if op == .Equal && tag != reflect.get_union_variant_raw_tag(any{f.b, f.ti.id}) { return false, nil }
			if arm := tag if v.no_nil else tag - 1; arm >= 0 && int(arm) < len(v.variants) { cs_push(&st, {kind = .Value, a = f.a, b = f.b, ti = v.variants[arm], alloc = f.alloc}) or_return }
			continue
		case ^runtime.Type_Info_Map:
			x, y := (^runtime.Raw_Map)(f.a), (^runtime.Raw_Map)(f.b); entries := Frame{kind = .Map_Entries, ti = base, a = f.a, b = f.b, alloc = f.alloc}
			switch op {
			case .Copy:  if y.len == 0 { continue }; if x.allocator.procedure == nil { x.allocator = f.alloc }
			case .Equal: if x.len != y.len { return false, nil }
			case .Free:
				if x.len == 0 && x.data == 0 { continue }
				entries.alloc = x.allocator if x.allocator.procedure != nil else f.alloc
				cs_push(&st, {kind = .Free_Map, ti = base, a = f.a, alloc = entries.alloc}) or_return
			case .Rebind:
				if x.allocator.procedure == f.alloc.procedure && x.allocator.data == f.alloc.data { x.allocator = rebind_to }
				if x.len == 0 { continue }
			}
			cs_push(&st, entries) or_return
			continue
		}
		if op == .Copy { mem.copy(f.a, f.b, base.size) } else if op == .Equal && mem.compare_ptrs(f.a, f.b, base.size) != 0 { return false, nil }
	}
	return true, nil
}

// Whether a value of `ti` holds nothing to free and nothing to deep copy, so blocks of it move as bytes. When
// `comparing`, floats (by value) and structs (padding) are not plain.
@(private)
plain :: proc(ti: ^runtime.Type_Info, comparing: bool) -> bool {
	#partial switch v in runtime.type_info_base(ti).variant {
	case ^runtime.Type_Info_String, ^runtime.Type_Info_Slice, ^runtime.Type_Info_Dynamic_Array, ^runtime.Type_Info_Pointer, ^runtime.Type_Info_Union, ^runtime.Type_Info_Map, ^runtime.Type_Info_Fixed_Capacity_Dynamic_Array:
		return false
	case ^runtime.Type_Info_Float:            return !comparing
	case ^runtime.Type_Info_Array:            return plain(v.elem, comparing)
	case ^runtime.Type_Info_Enumerated_Array: return plain(v.elem, comparing)
	case ^runtime.Type_Info_Struct:
		if .raw_union in v.flags { return true }
		if comparing { return false }
		for i in 0 ..< int(v.field_count) { if !plain(v.types[i], false) { return false } }
	}
	return true
}

// Walks `n` elements of `elem` at `x` against those at `y`. Plain elements are moved or compared as one block, the
// others get one range frame that stands for all of them.
@(private)
push_elements :: proc(st: ^Frame_Stack, op: Values_Op, x, y: rawptr, n: int, elem: ^runtime.Type_Info, allocator: runtime.Allocator) -> (same: bool, err: runtime.Allocator_Error) {
	if n <= 0 || elem.size == 0 || x == nil { return true, nil }
	if plain(elem, op == .Equal) {
		switch op {
		case .Copy:  mem.copy(x, y, n * elem.size)
		case .Equal: return mem.compare_ptrs(x, y, n * elem.size) == 0, nil
		case .Free, .Rebind:
		}
		return true, nil
	}
	cs_push(st, {kind = .Range, ti = elem, a = x, b = y, extra = uintptr(x) + uintptr(n * elem.size), alloc = allocator}) or_return
	return true, nil
}

// Takes the next entry of a map walk, queues the walk's rest and the work for that entry.
@(private)
map_step :: proc(st: ^Frame_Stack, op: Values_Op, f: Frame) -> (same: bool, err: runtime.Allocator_Error) {
	v := f.ti.variant.(^runtime.Type_Info_Map); it := int(f.extra)
	k, e, more := reflect.iterate_map(any{f.b if op == .Copy else f.a, f.ti.id}, &it)
	if !more { return true, nil }
	cs_push(st, Frame{kind = .Map_Entries, ti = f.ti, a = f.a, b = f.b, extra = uintptr(it), alloc = f.alloc}) or_return
	switch op {
	case .Copy:
		x := (^runtime.Raw_Map)(f.a)
		if held := map_entry(x, v^, k.data); held != nil {
			free_value(held, v.value, x.allocator)
			cs_push(st, {kind = .Value, a = held, b = e.data, ti = v.value, alloc = f.alloc}) or_return
			return true, nil
		}
		kbuf := runtime.mem_alloc(max(v.key.size, 1), v.key.align, st.dyn.allocator) or_return
		vbuf, verr := runtime.mem_alloc(max(v.value.size, 1), v.value.align, st.dyn.allocator)
		if verr != nil { runtime.mem_free(raw_data(kbuf), st.dyn.allocator); return false, verr }
		if perr := cs_push(st, {kind = .Map_Insert, ti = f.ti, a = f.a, b = raw_data(kbuf), extra = uintptr(raw_data(vbuf)), alloc = f.alloc}); perr != nil {
			runtime.mem_free(raw_data(kbuf), st.dyn.allocator); runtime.mem_free(raw_data(vbuf), st.dyn.allocator); return false, perr
		}
		cs_push(st, {kind = .Value, a = raw_data(vbuf), b = e.data, ti = v.value, alloc = f.alloc}) or_return
		cs_push(st, {kind = .Value, a = raw_data(kbuf), b = k.data, ti = v.key, alloc = f.alloc}) or_return
	case .Equal:
		found := map_entry((^runtime.Raw_Map)(f.b), v^, k.data); if found == nil { return false, nil }
		cs_push(st, {kind = .Value, a = e.data, b = found, ti = v.value, alloc = f.alloc}) or_return
	case .Free, .Rebind:
		cs_push(st, {kind = .Value, a = e.data, b = e.data, ti = v.value, alloc = f.alloc}) or_return
		cs_push(st, {kind = .Value, a = k.data, b = k.data, ti = v.key, alloc = f.alloc}) or_return
	}
	return true, nil
}

@(private)
map_entry :: proc(m: ^runtime.Raw_Map, v: runtime.Type_Info_Map, key: rawptr) -> rawptr {
	return typed.raw_map_get(m, v.map_info, key)
}
@(private)
copy_value :: proc(dst, src: rawptr, ti: ^runtime.Type_Info, a: runtime.Allocator, scratch := context.allocator) -> runtime.Allocator_Error { _, err := values(.Copy, dst, src, ti, a, scratch); return err }
@(private)
equal_values :: proc(a, b: rawptr, ti: ^runtime.Type_Info, scratch := context.allocator) -> bool { same, _ := values(.Equal, a, b, ti, {}, scratch); return same }

// Frees what `v` owns through `a` and zeroes it. The frame stack outgrows its inline part in `context.allocator`, so
// a refusing or budgeted `a` cannot make the free lose memory.
free_value :: proc(v: rawptr, ti: ^runtime.Type_Info, a: runtime.Allocator) { if v != nil && ti != nil { values(.Free, v, v, ti, a); mem.zero(v, ti.size) } }

// Replaces any map or dynamic-array allocator equal to `from` (e.g. a stack-local memory budget) with `to` before `v`
// escapes the call that created it.
@(private)
rebind_allocators :: proc(v: rawptr, ti: ^runtime.Type_Info, from, to: runtime.Allocator) {
	if v == nil || ti == nil || (from.procedure == to.procedure && from.data == to.data) { return }
	_, _ = values(.Rebind, v, v, ti, from, context.allocator, to)
}

// Shared RTTI scalar/container readers and sorted map entry collector.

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

@(private)
read_u64_size :: proc "contextless" (ptr: rawptr, size: int) -> u64 {
	switch size {
	case 1: return u64((^u8)(ptr)^)
	case 2: return u64((^u16)(ptr)^)
	case 4: return u64((^u32)(ptr)^)
	case 8: return (^u64)(ptr)^
	}
	return 0
}

@(private)
read_i64_size :: proc "contextless" (ptr: rawptr, size: int) -> i64 {
	switch size {
	case 1: return i64((^i8)(ptr)^)
	case 2: return i64((^i16)(ptr)^)
	case 4: return i64((^i32)(ptr)^)
	case 8: return (^i64)(ptr)^
	}
	return 0
}

// The integer readers take the width from the distance to the first kind of their run.
#assert(int(Type_Kind.I16) == int(Type_Kind.I8) + 1 && int(Type_Kind.I32) == int(Type_Kind.I8) + 2 && int(Type_Kind.I64) == int(Type_Kind.I8) + 3)
#assert(int(Type_Kind.U16) == int(Type_Kind.U8) + 1 && int(Type_Kind.U32) == int(Type_Kind.U8) + 2 && int(Type_Kind.U64) == int(Type_Kind.U8) + 3)

@(private)
read_wide_bool :: proc "contextless" (ptr: rawptr, size: int) -> bool { return read_u64_size(ptr, size) != 0 }
@(private)
read_signed_int :: proc "contextless" (ptr: rawptr, kind: Type_Kind) -> i64 { return read_i64_size(ptr, 1 << uint(int(kind) - int(Type_Kind.I8))) }
@(private)
read_unsigned_int :: proc "contextless" (ptr: rawptr, kind: Type_Kind) -> u64 { return read_u64_size(ptr, 1 << uint(int(kind) - int(Type_Kind.U8))) }
@(private)
read_enum_value :: proc(ptr: rawptr, size: int, ei: ^runtime.Type_Info_Enum) -> i64 {
	iv, _ := runtime.type_info_base(ei.base).variant.(^runtime.Type_Info_Integer)
	return read_i64_size(ptr, size) if iv.signed else i64(read_u64_size(ptr, size))
}
@(private)
read_union_tag :: proc "contextless" (ptr: rawptr, offset: uintptr, size: int) -> i64 { return i64(read_u64_size(rawptr(uintptr(ptr) + offset), size)) }

@(private)
Sorted_Map_Entry :: struct { key_text: string, val_ptr: rawptr }

// Entries sort by their key text, so integer keys come in text order (10 before 9).
// Enum keys respect registered `Enum_Info` renames and `by_number` spelling from `plan`.
@(private)
collect_sorted_map_entries :: proc(plan: ^Type_Plan, map_tn: ^Type_Node, map_ptr: rawptr, scratch: runtime.Allocator) -> (res: []Sorted_Map_Entry, err: runtime.Allocator_Error) {
	rm := (^runtime.Raw_Map)(map_ptr)
	if rm.len == 0 { return nil, nil }
	out := make([dynamic]Sorted_Map_Entry, 0, rm.len, scratch) or_return
	key_tn := &plan.nodes[map_tn.key_node] if (plan != nil && map_tn.key_node >= 0) else nil
	enum_info := &plan.enums[key_tn.enum_idx] if (key_tn != nil && key_tn.kind == .Enum && key_tn.enum_idx >= 0) else nil
	it := 0
	for k, val in reflect.iterate_map(any{map_ptr, map_tn.ti.id}, &it) {
		append(&out, Sorted_Map_Entry{format_map_key(k, enum_info, scratch) or_return, val.data}) or_return
	}
	sort.quick_sort_proc(out[:], proc(a, b: Sorted_Map_Entry) -> int { return strings.compare(a.key_text, b.key_text) })
	return out[:], nil
}

@(private = "file")
format_map_key :: proc(k: any, ei: ^Enum_Info, scratch: runtime.Allocator) -> (string, runtime.Allocator_Error) {
	base := runtime.type_info_base(type_info_of(k.id))
	#partial switch v in base.variant {
	case ^runtime.Type_Info_String:
		if v.is_cstring { cs := (^cstring)(k.data)^; return string(cs) if cs != nil else "", nil }
		return (^string)(k.data)^, nil
	case ^runtime.Type_Info_Integer:
		buf: [32]u8 = ---
		if v.signed { iv, _ := reflect.as_i64(k); return strings.clone(strconv.write_int(buf[:], iv, 10), scratch) }
		uv, _ := reflect.as_u64(k); return strings.clone(strconv.write_uint(buf[:], uv, 10), scratch)
	case ^runtime.Type_Info_Enum:
		ev := read_enum_value(k.data, base.size, v)
		if ei != nil {
			if ei.by_name {
				for val, i in ei.values { if val == ev { return ei.names[i], nil } }
			}
			buf: [32]u8 = ---
			if ei.is_unsigned { return strings.clone(strconv.write_uint(buf[:], u64(ev), 10), scratch) }
			return strings.clone(strconv.write_int(buf[:], ev, 10), scratch)
		}
		for val, i in v.values { if i64(val) == ev { return v.names[i], nil } }
		buf: [32]u8 = ---
		return strings.clone(strconv.write_int(buf[:], ev, 10), scratch)
	}
	return "", nil
}
