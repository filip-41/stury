// Iterative deep cloning and destruction for `rules.Value`.
// Zero recursion, zero `core:os`, zero `context.temp_allocator`, WASM-clean, OOM-safe.
package rules

import "base:runtime"
import "core:math"
import "core:slice"
import "core:strings"

// Iteratively frees all heap storage owned by a cloned `Value` (`string`, `Bytes`, `Number_Text`, `[]Value`,
// `[]Member_Value`) and resets `v^ = nil`. Borrowed `Node_Ref`s are never mutated or freed.
// Uses `(container, idx)` cursor frames with inline scalar cleanup and last-child tail descent,
// so wide containers of any size allocate nothing (safe even when `allocator` is out of memory).
value_destroy :: proc(v: ^Value, allocator := context.allocator) {
	value_destroy_mode(v, allocator, true)
}

@(private = "file")
value_destroy_mode :: proc(v: ^Value, allocator: runtime.Allocator, free_strings: bool) {
	if v == nil { return }
	#partial switch x in v^ {
	case nil, Null, bool, i64, u64, f64, Node_Ref:
		v^ = nil
		return
	case string:
		if free_strings { delete(x, allocator) }
		v^ = nil
		return
	case Bytes:
		if free_strings { delete(([]u8)(x), allocator) }
		v^ = nil
		return
	case Number_Text:
		if free_strings { delete(x.text, allocator) }
		v^ = nil
		return
	}

	Destroy_Kind :: enum u8 { Array, Object }
	Destroy_Frame :: struct {
		u:    struct #raw_union {
			arr: []Value,
			obj: []Member_Value,
		},
		idx:  int,
		kind: Destroy_Kind,
	}

	make_frame :: #force_inline proc "contextless" (val: Value) -> (fr: Destroy_Frame, is_container: bool) {
		#partial switch x in val {
		case []Value:        return Destroy_Frame{kind = .Array, u = {arr = x}}, true
		case []Member_Value: return Destroy_Frame{kind = .Object, u = {obj = x}}, true
		}
		return {}, false
	}

	free_scalar :: #force_inline proc(val: Value, allocator: runtime.Allocator, free_strings: bool) {
		if !free_strings { return }
		#partial switch x in val {
		case string:      delete(x, allocator)
		case Bytes:       delete(([]u8)(x), allocator)
		case Number_Text: delete(x.text, allocator)
		}
	}

	root_fr, ok := make_frame(v^)
	v^ = nil
	if !ok { return }

	inline_buf: [128]Destroy_Frame = ---
	sp := 1
	inline_buf[0] = root_fr
	overflow: [dynamic]Destroy_Frame
	overflow.allocator = allocator
	defer delete(overflow)

	for sp > 0 || len(overflow) > 0 {
		top := &overflow[len(overflow) - 1] if len(overflow) > 0 else &inline_buf[sp - 1]
		child_fr: Destroy_Frame
		have_child := false
		done := false
		switch top.kind {
		case .Array:
			arr := top.u.arr
			for top.idx < len(arr) {
				elem := arr[top.idx]
				top.idx += 1
				if cfr, is_c := make_frame(elem); is_c {
					child_fr, have_child = cfr, true
					break
				}
				free_scalar(elem, allocator, free_strings)
			}
			done = top.idx >= len(arr)
			if done { delete(arr, allocator) }
		case .Object:
			obj := top.u.obj
			for top.idx < len(obj) {
				m := obj[top.idx]
				top.idx += 1
				if free_strings { delete(m.key, allocator) }
				if cfr, is_c := make_frame(m.value); is_c {
					child_fr, have_child = cfr, true
					break
				}
				free_scalar(m.value, allocator, free_strings)
			}
			done = top.idx >= len(obj)
			if done { delete(obj, allocator) }
		}
		if have_child {
			if done {
				// Tail-descend into the last child in-place without growing the stack.
				top^ = child_fr
			} else if len(overflow) == 0 && sp < len(inline_buf) {
				inline_buf[sp] = child_fr
				sp += 1
			} else {
				_, _ = append(&overflow, child_fr)
			}
		} else if done {
			if len(overflow) > 0 { pop(&overflow) } else { sp -= 1 }
		}
	}
}

@(private = "file", require_results)
clone_str_checked :: #force_inline proc(s: string, allocator: runtime.Allocator) -> (string, runtime.Allocator_Error) {
	if len(s) == 0 { return "", nil }
	cp, err := strings.clone(s, allocator)
	if err != nil || len(cp) < len(s) { return "", .Out_Of_Memory }
	return cp, nil
}

@(private = "file", require_results)
clone_bytes_checked :: #force_inline proc(b: []u8, allocator: runtime.Allocator) -> ([]u8, runtime.Allocator_Error) {
	if len(b) == 0 { return nil, nil }
	cp, err := slice.clone(b, allocator)
	if err != nil || len(cp) < len(b) { return nil, .Out_Of_Memory }
	return cp, nil
}

@(private = "file", require_results)
make_slice_checked :: #force_inline proc($T: typeid, n: int, allocator: runtime.Allocator) -> ([]T, runtime.Allocator_Error) {
	if n == 0 { return nil, nil }
	out, err := make([]T, n, allocator)
	if err != nil || len(out) < n { return nil, .Out_Of_Memory }
	return out, nil
}

// Iteratively deep-clones `v` into `allocator`, materializing any `Node_Ref` (honoring `doc.format.dups`, including
// XML `.Group` virtual arrays) into self-contained programmatic values. On OOM, frees all partial allocations in
// `allocator` and returns `.Out_Of_Memory`.
@(require_results)
clone_value :: proc(v: Value, allocator := context.allocator, scratch := context.allocator, copy_strings := true) -> (out: Value, err: runtime.Allocator_Error) {
	// Fast path for non-container programmatic scalars.
	#partial switch x in v {
	case nil:
		return nil, nil
	case Null, bool, i64, u64, f64:
		return x, nil
	case string:
		if !copy_strings || len(x) == 0 { return x, nil }
		return clone_str_checked(x, allocator)
	case Bytes:
		if !copy_strings || len(x) == 0 { return x if !copy_strings else Bytes(nil), nil }
		cp := clone_bytes_checked(([]u8)(x), allocator) or_return
		return Bytes(cp), nil
	case Number_Text:
		if !copy_strings || len(x.text) == 0 { return x if !copy_strings else Number_Text{}, nil }
		cp := clone_str_checked(x.text, allocator) or_return
		return Number_Text{text = cp}, nil
	}

	Frame :: struct {
		src:   Value,
		dst:   ^Value,
		group: [dynamic]Value,
	}

	root_out: Value
	inline_buf: [16]Frame = ---
	sp := 0
	heap_stack: [dynamic]Frame
	heap_stack.allocator = scratch
	cur_group: [dynamic]Value
	defer {
		delete(cur_group)
		for i in 0 ..< sp { delete(inline_buf[i].group) }
		for &fr in heap_stack { delete(fr.group) }
		delete(heap_stack)
		if err != nil {
			value_destroy_mode(&root_out, allocator, copy_strings)
		}
	}

	stack_push(&inline_buf, &sp, &heap_stack, Frame{src = v, dst = &root_out}) or_return

	buf: [256]u8 = ---
	for len(heap_stack) > 0 || sp > 0 {
		delete(cur_group)
		cur_group = nil
		fr: Frame
		if len(heap_stack) > 0 {
			fr = pop(&heap_stack)
		} else {
			sp -= 1
			fr = inline_buf[sp]
		}
		cur_group = fr.group

		switch x in fr.src {
		case nil:
			fr.dst^ = nil
		case Null, bool, i64, u64, f64:
			fr.dst^ = x
		case string:
			if !copy_strings || len(x) == 0 {
				fr.dst^ = x if !copy_strings else ""
			} else {
				fr.dst^ = clone_str_checked(x, allocator) or_return
			}
		case Bytes:
			if !copy_strings || len(x) == 0 {
				fr.dst^ = x if !copy_strings else Bytes(nil)
			} else {
				cp := clone_bytes_checked(([]u8)(x), allocator) or_return
				fr.dst^ = Bytes(cp)
			}
		case Number_Text:
			if !copy_strings || len(x.text) == 0 {
				fr.dst^ = x if !copy_strings else Number_Text{}
			} else {
				cp := clone_str_checked(x.text, allocator) or_return
				fr.dst^ = Number_Text{text = cp}
			}
		case []Value:
			if len(x) == 0 {
				fr.dst^ = ([]Value)(nil)
				continue
			}
			arr := make_slice_checked(Value, len(x), allocator) or_return
			fr.dst^ = arr
			for i := len(x) - 1; i >= 0; i -= 1 {
				stack_push(&inline_buf, &sp, &heap_stack, Frame{src = x[i], dst = &arr[i]}) or_return
			}
		case []Member_Value:
			if len(x) == 0 {
				fr.dst^ = ([]Member_Value)(nil)
				continue
			}
			obj := make_slice_checked(Member_Value, len(x), allocator) or_return
			fr.dst^ = obj
			for m, i in x {
				if !copy_strings {
					obj[i].key = m.key
				} else if len(m.key) > 0 {
					obj[i].key = clone_str_checked(m.key, allocator) or_return
				}
			}
			for i := len(x) - 1; i >= 0; i -= 1 {
				stack_push(&inline_buf, &sp, &heap_stack, Frame{src = x[i].value, dst = &obj[i].value}) or_return
			}
		case Node_Ref:
			switch value_kind(x) {
			case .Null:  fr.dst^ = Null{}
			case .False: fr.dst^ = false
			case .True:  fr.dst^ = true
			case .String:
				s, held, st := string_text_ex(x, buf[:], scratch)
				if st == .Out_Of_Memory { return nil, .Out_Of_Memory }
				if st != .Ok || len(s) == 0 {
					delete(held, scratch)
					fr.dst^ = ""
				} else {
					cp, cerr := clone_str_checked(s, allocator)
					delete(held, scratch)
					if cerr != nil { return nil, .Out_Of_Memory }
					fr.dst^ = cp
				}
			case .Bytes:
				raw, held, st := bytes_ex(x, buf[:], scratch)
				if st == .Out_Of_Memory { return nil, .Out_Of_Memory }
				if st != .Ok || len(raw) == 0 {
					delete(held, scratch)
					fr.dst^ = Bytes(nil)
				} else {
					cp, cerr := clone_bytes_checked(raw, allocator)
					delete(held, scratch)
					if cerr != nil { return nil, .Out_Of_Memory }
					fr.dst^ = Bytes(cp)
				}
			case .Number:
				s, own, st := number_text_ex(x, buf[:], scratch)
				if st == .Out_Of_Memory { return nil, .Out_Of_Memory }
				if st == .Ok {
					cp, cerr := clone_str_checked(s, allocator)
					if own { delete(s, scratch) }
					if cerr != nil { return nil, .Out_Of_Memory }
					fr.dst^ = Number_Text{text = cp}
				} else {
					nf, raw_b := number_special(x)
					switch nf {
					case .Nan:     fr.dst^ = math.nan_f64()
					case .Pos_Inf: fr.dst^ = math.inf_f64(1)
					case .Neg_Inf: fr.dst^ = math.inf_f64(-1)
					case .None:
						if len(raw_b) > 0 {
							cp := clone_str_checked(string(raw_b), allocator) or_return
							fr.dst^ = Number_Text{text = cp}
						} else {
							fr.dst^ = Null{}
						}
					}
				}
			case .Array:
				elems, owned, ok := collect_array(x, scratch)
				if !ok { return nil, .Out_Of_Memory }
				if len(elems) == 0 {
					if owned { delete(elems, scratch) }
					fr.dst^ = ([]Value)(nil)
					continue
				}
				arr, aerr := make_slice_checked(Value, len(elems), allocator)
				if aerr != nil {
					if owned { delete(elems, scratch) }
					return nil, .Out_Of_Memory
				}
				fr.dst^ = arr
				for i := len(elems) - 1; i >= 0; i -= 1 {
					if perr := stack_push(&inline_buf, &sp, &heap_stack, Frame{src = elems[i], dst = &arr[i]}); perr != nil {
						if owned { delete(elems, scratch) }
						return nil, .Out_Of_Memory
					}
				}
				if owned { delete(elems, scratch) }
			case .Object:
				members, ok := collect_object(x, .Default, scratch)
				if !ok { return nil, .Out_Of_Memory }
				if len(members) == 0 {
					free_members(members, scratch)
					fr.dst^ = ([]Member_Value)(nil)
					continue
				}
				obj, oerr := make_slice_checked(Member_Value, len(members), allocator)
				if oerr != nil {
					free_members(members, scratch)
					return nil, .Out_Of_Memory
				}
				fr.dst^ = obj
				for &m, i in members {
					if len(m.key) > 0 {
						cp, cerr := clone_str_checked(m.key, allocator)
						if cerr != nil {
							free_members(members, scratch)
							return nil, .Out_Of_Memory
						}
						obj[i].key = cp
					}
				}
				for i := len(members) - 1; i >= 0; i -= 1 {
					if perr := stack_push(&inline_buf, &sp, &heap_stack, Frame{src = members[i].val, dst = &obj[i].value, group = members[i].group}); perr != nil {
						free_members(members, scratch)
						return nil, .Out_Of_Memory
					}
					members[i].group = nil
				}
				free_members(members, scratch)
			}
		}
	}

	return root_out, nil
}
