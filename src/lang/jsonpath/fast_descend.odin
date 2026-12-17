package jsonpath

import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/query"

// Fast preorder descendant scan for `$.prefix..name.suffix` (`!want_paths && !has_steps`) over complete
// flat `tape.Document` nodes, falling back to the general evaluator for partial/markup/non-node values.

@(private = "file")
Desc_Entry :: struct {
	cur:   u32,
	end:   u32, // `cur == end` visits container node `cur`; `cur < end` scans array range `[cur, end)`
	depth: u32,
}

@(private = "file")
fast_descend_emit_node :: #force_inline proc(
	h: ^query.Heap,
	d: ^query.Doc_Block,
	val_at: tape.Node_Index,
	suffix: []Segment,
	emit: Emit_Proc,
	data: rawptr,
) -> query.Run_End {
	v, st := query.node_at(h, d, val_at)
	if h.tainted || st != .Ok {
		query.release(h, v)
		return status_to_end(h)
	}
	if len(suffix) > 0 {
		found: bool
		end: query.Run_End
		v, found, end = eval_static_chain(h, v, suffix, true, nil, false)
		if end != .Done || !found {
			return end
		}
	}
	return fast_emit(h, v, "", emit, data, true)
}

@(private = "file")
push_desc_entry :: #force_inline proc(inline_s: ^[64]Desc_Entry, sp: ^int, dyn_s: ^[dynamic]Desc_Entry, e: Desc_Entry) -> bool {
	if len(dyn_s^) == 0 && sp^ < len(inline_s^) {
		inline_s[sp^] = e
		sp^ += 1
		return true
	}
	_, err := append(dyn_s, e)
	return err == nil
}

@(private = "file")
raw_spans_equal :: #force_inline proc "contextless" (a, b: [^]u8, n: u32) -> bool #no_bounds_check {
	if n <= 16 {
		return tape.raw_key_eq_short(a, b, int(n))
	}
	return string(a[:n]) == string(b[:n])
}

@(private)
run_fast_descend_name :: proc(run: ^Run, root: query.Value, emit: Emit_Proc, data: rawptr) -> (end: query.Run_End, handled: bool) {
	h := run.h
	segs := run.prog.root.segments
	split_idx := run.prog.split_idx
	prefix := segs[:split_idx]
	target_name := segs[split_idx].selectors[0].name
	suffix := segs[split_idx + 1:]

	cont_val := root
	owns_cont := false
	if len(prefix) > 0 {
		found: bool
		cont_val, found, end = eval_static_chain(h, root, prefix, false, nil, false)
		if end != .Done || !found {
			return end, true
		}
		owns_cont = true
	}
	defer if owns_cont {
		query.release(h, cont_val)
	}
	if cont_val.kind != .Node {
		return .Done, false
	}
	d := (^query.Doc_Block)(cont_val.p)
	if d.doc.partial != nil || d.doc.ext != nil || .Held in d.doc.flags || (d.doc.format != nil && d.doc.format.dups == .Group) {
		return .Done, false
	}
	nodes := d.doc.nodes
	root_at := cont_val.n
	if int(root_at) >= len(nodes) {
		return .Done, true
	}
	root_tok := nodes[root_at]
	if root_tok.kind != .Array && root_tok.kind != .Object {
		return .Done, true
	}

	max_frames := u32(max_eval_frames(run))

	inline_stack: [64]Desc_Entry = ---
	sp := 1
	inline_stack[0] = {cur = root_at, end = root_at, depth = 0}
	dyn_stack: [dynamic]Desc_Entry
	dyn_stack.allocator = query.heap_allocator(h)
	defer delete(dyn_stack)

	name_len := u32(len(target_name))
	name_ptr := raw_data(target_name)
	src_ptr := raw_data(d.doc.src)
	r := tape.Reader{doc = &d.doc, index = &d.index}
	alloc := query.heap_allocator(h)

	for sp > 0 || len(dyn_stack) > 0 {
		entry: Desc_Entry
		if len(dyn_stack) > 0 {
			entry = pop(&dyn_stack)
		} else {
			sp -= 1
			entry = inline_stack[sp]
		}
		if entry.cur < entry.end {
			// Continue scanning an array's elements, skipping scalars in-place.
			pos := entry.cur
			arr_end := entry.end
			#no_bounds_check for pos < arr_end {
				tok := nodes[pos]
				if tok.kind < .Array {
					pos += 1
					continue
				}
				next_pos := pos + tok.n
				if next_pos < arr_end {
					if !push_desc_entry(&inline_stack, &sp, &dyn_stack, {cur = next_pos, end = arr_end, depth = entry.depth}) {
						return .Exceeded, true
					}
				}
				child_depth := entry.depth + 1
				if child_depth >= max_frames {
					return .Exceeded, true
				}
				entry = {cur = pos, end = pos, depth = child_depth}
				break
			}
			if entry.cur < entry.end {
				continue
			}
		}

		// Enter container at `entry.cur`.
		at := entry.cur
		cont := nodes[at]
		cont_end := at + cont.n
		if cont.kind == .Array {
			if at + 1 < cont_end {
				if !push_desc_entry(&inline_stack, &sp, &dyn_stack, {cur = at + 1, end = cont_end, depth = entry.depth}) {
					return .Exceeded, true
				}
			}
			continue
		}

		// Object node: emit matching direct member first (preorder), then descend into child containers.
		child_depth := entry.depth + 1
		fast_ok := (cont.spelling & tape.MAX_CHILDREN) <= 8
		if fast_ok {
			key_los: [8]u64 = ---
			key_ns: [8]u32 = ---
			child_conts: [8]u32 = ---
			k_cnt := 0
			c_cnt := 0
			match_val := tape.NO_NODE
			pos := at + 1
			#no_bounds_check for pos < cont_end {
				kt := nodes[pos]
				vt := nodes[pos + 1]
				val_at := pos + 1
				pos = val_at + (vt.n if vt.kind > .Plain else 1)
				if kt.role != .Key || (kt.kind != .String && kt.kind != .Plain) || kt.spelling & tape.SPELLING_DECODE != 0 {
					fast_ok = false
					break
				}
				kn := kt.n
				klo := kt.lo
				for prev in 0 ..< k_cnt {
					if key_ns[prev] == kn && raw_spans_equal(src_ptr[key_los[prev]:], src_ptr[klo:], kn) {
						fast_ok = false
						break
					}
				}
				if !fast_ok {
					break
				}
				key_los[k_cnt] = klo
				key_ns[k_cnt] = kn
				k_cnt += 1
				if kn == name_len && raw_spans_equal(src_ptr[klo:], name_ptr, kn) {
					match_val = tape.Node_Index(val_at)
				}
				if vt.kind >= .Array {
					child_conts[c_cnt] = val_at
					c_cnt += 1
				}
			}
			if fast_ok {
				if match_val != tape.NO_NODE {
					if e := fast_descend_emit_node(h, d, match_val, suffix, emit, data); e != .Done {
						return e, true
					}
				}
				if c_cnt > 0 {
					if child_depth >= max_frames {
						return .Exceeded, true
					}
					for j := c_cnt - 1; j >= 0; j -= 1 {
						if !push_desc_entry(&inline_stack, &sp, &dyn_stack, {cur = child_conts[j], end = child_conts[j], depth = child_depth}) {
							return .Exceeded, true
						}
					}
				}
				continue
			}
		}

		// Cold fallback for wide (>8 keys), escaped-key, or duplicate-key objects.
		if e := fast_descend_object_slow(h, d, r, nodes, at, target_name, suffix, child_depth, max_frames, &inline_stack, &sp, &dyn_stack, emit, data, alloc); e != .Done {
			return e, true
		}
	}
	return .Tainted if h.tainted else .Done, true
}

@(private = "file", cold)
fast_descend_object_slow :: #force_no_inline proc(
	h: ^query.Heap,
	d: ^query.Doc_Block,
	r: tape.Reader,
	nodes: []tape.Node,
	at: u32,
	target_name: string,
	suffix: []Segment,
	child_depth, max_frames: u32,
	inline_stack: ^[64]Desc_Entry,
	sp: ^int,
	dyn_stack: ^[dynamic]Desc_Entry,
	emit: Emit_Proc,
	data: rawptr,
	alloc: runtime.Allocator,
) -> query.Run_End {
	if mat, mp := tape.member(r, tape.Node_Index(at), target_name); mp == .Found {
		if e := fast_descend_emit_node(h, d, mat, suffix, emit, data); e != .Done {
			return e
		}
	}
	ch, cp, cerr := tape.children(r, tape.Node_Index(at), alloc)
	if cerr != nil {
		return .Exceeded
	}
	defer tape.destroy_children(&ch)
	if cp != .Found {
		return .Done
	}
	tmp_conts: [dynamic]u32
	tmp_conts.allocator = alloc
	defer delete(tmp_conts)
	for {
		_, val_at, np := tape.next_child(r, &ch)
		if np != .Found {
			break
		}
		if nodes[val_at].kind >= .Array {
			if _, aerr := append(&tmp_conts, u32(val_at)); aerr != nil {
				return .Exceeded
			}
		}
	}
	if len(tmp_conts) > 0 {
		if child_depth >= max_frames {
			return .Exceeded
		}
		for j := len(tmp_conts) - 1; j >= 0; j -= 1 {
			if !push_desc_entry(inline_stack, sp, dyn_stack, {cur = tmp_conts[j], end = tmp_conts[j], depth = child_depth}) {
				return .Exceeded
			}
		}
	}
	return .Done
}
