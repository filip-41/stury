package query

// RFC 7396 JSON Merge Patch (`apply_merge_patch`, `diff_merge_patch`), using explicit heap stacks.

@(private = "file")
Merge_Patch_Frame :: struct {
	a, b:    Value, // apply: target, patch. diff: a, b. `b` is held so the cursor's value outlives the caller's release
	out:     Value,
	c:       Cursor,
	pending: Value, // the key the open child frame's object is put under
}

@(private = "file")
drop_merge_frame :: proc(h: ^Heap, f: ^Merge_Patch_Frame) {
	cursor_close(&f.c)
	release(h, f.a)
	release(h, f.b)
	release(h, f.out)
	release(h, f.pending)
	f^ = {}
}

@(private = "file")
drop_merge_stack :: proc(h: ^Heap, stack: ^[dynamic]Merge_Patch_Frame) {
	for &f in stack {
		drop_merge_frame(h, &f)
	}
	delete(stack^)
}

// Pops the finished top frame. Its object goes under the key pending in the frame below, or is the result (`root`)
// when no frame is left.
@(private = "file")
pop_merge_frame :: proc(h: ^Heap, stack: ^[dynamic]Merge_Patch_Frame) -> (root: Value, status: Status) {
	f := &stack[len(stack) - 1]
	done := f.out
	f.out = ABSENT
	drop_merge_frame(h, f)
	pop(stack)
	if len(stack) == 0 {
		return done, .Ok
	}
	parent := &stack[len(stack) - 1]
	pk := parent.pending
	parent.pending = ABSENT
	return ABSENT, object_put(h, &parent.out, pk, done)
}

// Pushes `f` (consumed, dropped on failure) when the stack is no deeper than `write_json` goes.
@(private = "file")
push_merge_frame :: proc(h: ^Heap, stack: ^[dynamic]Merge_Patch_Frame, f: Merge_Patch_Frame) -> Status {
	f := f
	if len(stack) >= depth_limit(h) {
		drop_merge_frame(h, &f)
		return fail(h, .Depth, .Merge)
	}
	if _, aerr := append(stack, f); aerr != nil {
		drop_merge_frame(h, &f)
		return fail_memory(h)
	}
	return .Ok
}

@(private = "file")
open_merge :: proc(h: ^Heap, stack: ^[dynamic]Merge_Patch_Frame, tgt, pat: Value) -> Status {
	tgt_obj := type_of(tgt) == .Object
	out: Value
	if tgt_obj {
		out = built(h, tgt) or_return
	} else {
		out = make_object(h, max(length_of(h, pat), 1)) or_return
	}
	c, cs := cursor_open(h, pat)
	if cs != .Ok {
		release(h, out)
		return cs
	}
	return push_merge_frame(h, stack, Merge_Patch_Frame{a = retain(tgt) if tgt_obj else ABSENT, b = retain(pat), out = out, c = c})
}

// Applies RFC 7396 JSON Merge Patch `patch` to `target` (both borrowed), returning the merged value.
@(require_results)
apply_merge_patch :: proc(h: ^Heap, target, patch: Value) -> (res: Value, status: Status) {
	reject_partial(h, target) or_return
	reject_partial(h, patch) or_return
	if type_of(patch) != .Object {
		return retain(patch), .Ok
	}
	stack := make([dynamic]Merge_Patch_Frame, 0, 16, heap_allocator(h))
	defer drop_merge_stack(h, &stack)

	open_merge(h, &stack, target, patch) or_return
	for {
		f := &stack[len(stack) - 1]
		key, pv, more := cursor_next(h, &f.c) or_return
		if !more {
			root := pop_merge_frame(h, &stack) or_return
			if root.kind != .Absent {
				return root, .Ok
			}
			continue
		}
		pt := type_of(pv)
		if pt == .Null {
			release(h, pv)
			defer release(h, key)
			object_delete(h, &f.out, text_of(key)) or_return
			continue
		}
		if pt == .Object {
			existing := ABSENT
			if f.a.kind != .Absent {
				ex, ms := member(h, f.a, text_of(key))
				if ms != .Ok {
					release(h, key)
					release(h, pv)
					return NULL, ms
				}
				existing = ex
			}
			f.pending = key
			os := open_merge(h, &stack, existing, pv)
			release(h, existing)
			release(h, pv)
			os or_return
			continue
		}
		object_put(h, &f.out, key, pv) or_return
	}
}

// Opens the frame that diffs object `va` against object `vb`, with a null for every member of `va` that `vb` lacks.
@(private = "file")
open_diff :: proc(h: ^Heap, stack: ^[dynamic]Merge_Patch_Frame, va, vb: Value) -> (status: Status) {
	out := make_object(h, 4) or_return
	defer if status != .Ok {
		release(h, out)
	}
	ca := cursor_open(h, va) or_return
	defer cursor_close(&ca)
	for {
		k, x, more := cursor_next(h, &ca) or_return
		release(h, x)
		if !more {
			break
		}
		if !has_member(h, vb, text_of(k)) {
			object_put(h, &out, k, NULL) or_return
		} else {
			release(h, k)
		}
	}
	cb := cursor_open(h, vb) or_return
	b_held := retain(vb)
	if cb.of.kind == .Node && !cb.children.once {
		cursor_close(&cb)
		release(h, b_held)
		b_held = built(h, vb) or_return
		cs: Status
		cb, cs = cursor_open(h, b_held)
		if cs != .Ok {
			release(h, b_held)
			return cs
		}
	}
	f := Merge_Patch_Frame{a = retain(va), b = b_held, out = out, c = cb}
	out = ABSENT
	return push_merge_frame(h, stack, f)
}

// Computes an RFC 7396 JSON Merge Patch transforming `a` into `b` (both borrowed), using an explicit heap stack.
// A patch cannot set a member to null: a difference that needs one is refused.
@(require_results)
diff_merge_patch :: proc(h: ^Heap, a, b: Value) -> (res: Value, status: Status) {
	reject_partial(h, a) or_return
	reject_partial(h, b) or_return
	if type_of(b) != .Object {
		return retain(b), .Ok
	}
	// An object new to `a` is diffed against this one, so that nulls inside it are found.
	empty := make_object(h, 0) or_return
	defer release(h, empty)
	stack := make([dynamic]Merge_Patch_Frame, 0, 16, heap_allocator(h))
	defer drop_merge_stack(h, &stack)

	open_diff(h, &stack, a if type_of(a) == .Object else empty, b) or_return
	for {
		f := &stack[len(stack) - 1]
		key, bv, more := cursor_next(h, &f.c) or_return
		if !more {
			root := pop_merge_frame(h, &stack) or_return
			if root.kind != .Absent {
				return root, .Ok
			}
			continue
		}
		av, as := member(h, f.a, text_of(key))
		if as != .Ok {
			release(h, key)
			release(h, bv)
			return NULL, as
		}
		if av.kind != .Absent {
			eq, es := equal(h, av, bv)
			if es != .Ok || eq {
				release(h, av)
				release(h, bv)
				release(h, key)
				if es != .Ok {
					return NULL, es
				}
				continue
			}
		}
		#partial switch type_of(bv) {
		case .Null:
			release(h, av)
			release(h, bv)
			release(h, key)
			return NULL, fail(h, .Range, .Merge, detail = "merge patch cannot set a member to null")
		case .Object:
			f.pending = key
			os := open_diff(h, &stack, av if type_of(av) == .Object else empty, bv)
			release(h, av)
			release(h, bv)
			os or_return
			continue
		}
		release(h, av)
		object_put(h, &f.out, key, bv) or_return
	}
}
