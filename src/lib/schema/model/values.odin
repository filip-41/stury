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
import "core:strings"
import "stury:lib/core/hook"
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

// Frame stack backed by a stack-resident inline buffer, spilling via `hook.grow_stack`.
@(private)
Frame_Stack :: struct { frames: [^]Frame, sp, cap: int, alloc: runtime.Allocator }

@(private)
cs_push :: #force_inline proc(s: ^Frame_Stack, f: Frame) -> runtime.Allocator_Error {
	if s.sp == s.cap { hook.grow_stack(&s.frames, &s.cap, INLINE_FRAMES, s.alloc) or_return }
	s.frames[s.sp] = f; s.sp += 1
	return nil
}

@(private)
cs_pop :: #force_inline proc "contextless" (s: ^Frame_Stack) -> Frame {
	s.sp -= 1; return s.frames[s.sp]
}

@(private = "file")
free_map_insert :: proc(f: Frame, scr: runtime.Allocator, free_contents: bool) {
	v := f.ti.variant.(^runtime.Type_Info_Map)
	if free_contents { free_value(f.b, v.key, f.alloc); free_value(rawptr(f.extra), v.value, f.alloc) }
	runtime.mem_free(f.b, scr); runtime.mem_free(rawptr(f.extra), scr)
}

// `allocator` owns the copies, `scratch` holds the frame stack once it outgrows its inline part and the entries of a
// map copy before they are inserted.
@(private)
values :: proc(op: Values_Op, a, b: rawptr, ti: ^runtime.Type_Info, allocator: runtime.Allocator, scratch := context.allocator, rebind_to := runtime.Allocator{}) -> (same: bool, err: runtime.Allocator_Error) {
	scr := scratch if scratch.procedure != nil else (allocator if allocator.procedure != nil else context.allocator)
	inline_buf: [INLINE_FRAMES]Frame = ---
	st := Frame_Stack{frames = raw_data(inline_buf[:]), cap = INLINE_FRAMES, alloc = scr}
	defer {
		for f in st.frames[:st.sp] {
			if f.kind == .Map_Insert {
				free_map_insert(f, scr, true)
			} else if op == .Free && err != nil {
				if f.kind == .Free_Block && f.a != nil { runtime.mem_free(f.a, f.alloc) } else if f.kind == .Free_Map { _ = typed.raw_map_free((^runtime.Raw_Map)(f.a)^, f.ti.variant.(^runtime.Type_Info_Map).map_info) }
			}
		}
		hook.free_stack(st.frames, st.cap, INLINE_FRAMES, scr)
	}
	cs_push(&st, {kind = .Value, a = a, b = b, ti = ti, alloc = allocator}) or_return

	for st.sp > 0 {
		f := cs_pop(&st)
		switch f.kind {
		case .Free_Block: if f.a != nil { runtime.mem_free(f.a, f.alloc) }; continue
		case .Free_Map:   _ = typed.raw_map_free((^runtime.Raw_Map)(f.a)^, f.ti.variant.(^runtime.Type_Info_Map).map_info); continue
		case .Map_Insert:
			v := f.ti.variant.(^runtime.Type_Info_Map)
			_, failed := typed.raw_map_set((^runtime.Raw_Map)(f.a), v.map_info, f.b, rawptr(f.extra))
			free_map_insert(f, scr, failed != nil)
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
				case .Equal: if x^ != y^ && ((x^ == nil) != (y^ == nil) || string(x^) != string(y^)) { return false, nil }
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
			if !(push_elements(&st, op, f.a, f.b, v.count, v.elem, f.alloc) or_return) { return false, nil }
			continue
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
		if held := typed.raw_map_get(x, v.map_info, k.data); held != nil {
			val_alloc := x.allocator if x.allocator.procedure != nil else f.alloc
			free_value(held, v.value, val_alloc)
			cs_push(st, {kind = .Value, a = held, b = e.data, ti = v.value, alloc = val_alloc}) or_return
			return true, nil
		}
		kbuf := runtime.mem_alloc(max(v.key.size, 1), v.key.align, st.alloc) or_return
		vbuf, verr := runtime.mem_alloc(max(v.value.size, 1), v.value.align, st.alloc)
		if verr != nil { runtime.mem_free(raw_data(kbuf), st.alloc); return false, verr }
		if perr := cs_push(st, {kind = .Map_Insert, ti = f.ti, a = f.a, b = raw_data(kbuf), extra = uintptr(raw_data(vbuf)), alloc = f.alloc}); perr != nil {
			runtime.mem_free(raw_data(kbuf), st.alloc); runtime.mem_free(raw_data(vbuf), st.alloc); return false, perr
		}
		cs_push(st, {kind = .Value, a = raw_data(vbuf), b = e.data, ti = v.value, alloc = f.alloc}) or_return
		cs_push(st, {kind = .Value, a = raw_data(kbuf), b = k.data, ti = v.key, alloc = f.alloc}) or_return
	case .Equal:
		found := typed.raw_map_get((^runtime.Raw_Map)(f.b), v.map_info, k.data); if found == nil { return false, nil }
		cs_push(st, {kind = .Value, a = e.data, b = found, ti = v.value, alloc = f.alloc}) or_return
	case .Free, .Rebind:
		cs_push(st, {kind = .Value, a = e.data, b = e.data, ti = v.value, alloc = f.alloc}) or_return
		cs_push(st, {kind = .Value, a = k.data, b = k.data, ti = v.key, alloc = f.alloc}) or_return
	}
	return true, nil
}

@(private)
copy_value :: proc(dst, src: rawptr, ti: ^runtime.Type_Info, a: runtime.Allocator, scratch := context.allocator) -> runtime.Allocator_Error { _, err := values(.Copy, dst, src, ti, a, scratch); return err }
@(private)
equal_values :: proc(a, b: rawptr, ti: ^runtime.Type_Info, scratch := context.allocator) -> bool { same, _ := values(.Equal, a, b, ti, {}, scratch); return same }

// Frees what `v` owns through `a` and zeroes it. The frame stack outgrows its inline part in `context.allocator`, so
// a refusing or budgeted `a` cannot make the free lose memory.
free_value :: proc(v: rawptr, ti: ^runtime.Type_Info, a: runtime.Allocator) {
	if v == nil || ti == nil { return }
	if _, err := values(.Free, v, v, ti, a); err == nil { mem.zero(v, ti.size) }
}

// Replaces any map or dynamic-array allocator equal to `from` (e.g. a stack-local memory budget) with `to` before `v`
// escapes the call that created it.
@(private)
rebind_allocators :: proc(v: rawptr, ti: ^runtime.Type_Info, from, to: runtime.Allocator) {
	if v == nil || ti == nil || (from.procedure == to.procedure && from.data == to.data) { return }
	_, _ = values(.Rebind, v, v, ti, from, context.allocator, to)
}
