package query

import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/diff"

// RFC 6902 JSON Patch (`apply_patch`) and RFC 7396 JSON Merge Patch (`apply_merge_patch`, `diff_merge_patch`).
// All traversals use explicit heap stacks (zero native recursion). `apply_patch` is atomic: any failing op leaves
// the caller's `target` untouched.

apply_patch :: proc {
	apply_patch_ops,
	apply_patch_value,
}

@(private = "file")
reject_partial :: proc(h: ^Heap, v: Value) -> Status {
	if value_has_partial(v) {
		h.tainted = true
		return fail(h, .Range, .Pointer, detail = "cannot patch partial document")
	}
	return .Ok
}

// Ensures container `v` (consumed) is a built mutable `.Array`/`.Object`.
@(private, require_results)
ensure_built :: proc(h: ^Heap, v: Value) -> (Value, Status) {
	if v.kind != .Node && v.kind != .Overlay {
		return v, .Ok
	}
	defer release(h, v)
	return built(h, v)
}

// Applies a sequence of RFC 6902 `diff.Patch_Op` operations atomically to `target` (borrowed).
@(require_results)
apply_patch_ops :: proc(h: ^Heap, target: Value, ops: []diff.Patch_Op) -> (res: Value, status: Status) {
	reject_partial(h, target) or_return
	cur := retain(target)
	defer if status != .Ok {
		release(h, cur)
	}
	for op in ops {
		val := ABSENT
		if op.op == .Add || op.op == .Replace || op.op == .Test {
			val = materialize_op_val(h, op) or_return
		}
		next, s := apply_one_op(h, cur, op.op, op.path, op.from, val)
		release(h, val)
		if s != .Ok {
			cur = ABSENT
			return NULL, s
		}
		cur = next
	}
	return cur, .Ok
}

// Applies an RFC 6902 JSON Patch document (an array of op objects `{"op", "path", ...}`) atomically to `target`.
@(require_results)
apply_patch_value :: proc(h: ^Heap, target: Value, patch: Value) -> (res: Value, status: Status) {
	reject_partial(h, target) or_return
	reject_partial(h, patch) or_return
	if type_of(patch) != .Array {
		return NULL, fail(h, .Types, .Pointer, patch, detail = "JSON Patch must be an array")
	}
	cur := retain(target)
	defer if status != .Ok {
		release(h, cur)
	}
	c := cursor_open(h, patch) or_return
	defer cursor_close(&c)
	for {
		_, item, more := cursor_next(h, &c) or_return
		if !more {
			break
		}
		defer release(h, item)
		if type_of(item) != .Object {
			return NULL, fail(h, .Types, .Pointer, item, detail = "patch operation must be an object")
		}
		op_v := member(h, item, "op") or_return
		defer release(h, op_v)
		if !is_text(op_v) {
			return NULL, fail(h, .Parse, .Pointer, item, detail = "patch operation missing string 'op'")
		}
		kind, ok_kind := parse_patch_op(text_of(op_v))
		if !ok_kind {
			return NULL, fail(h, .Parse, .Pointer, op_v, detail = "unknown patch op")
		}
		path_v := member(h, item, "path") or_return
		defer release(h, path_v)
		if !is_text(path_v) {
			return NULL, fail(h, .Parse, .Pointer, item, detail = "patch operation missing string 'path'")
		}
		from_v, val_v := ABSENT, ABSENT
		defer release(h, from_v)
		defer release(h, val_v)
		from_s := ""
		if kind == .Move || kind == .Copy {
			from_v = member(h, item, "from") or_return
			if !is_text(from_v) {
				return NULL, fail(h, .Parse, .Pointer, item, detail = "move/copy operation missing string 'from'")
			}
			from_s = text_of(from_v)
		}
		if kind == .Add || kind == .Replace || kind == .Test {
			val_v = member(h, item, "value") or_return
			if val_v.kind == .Absent {
				return NULL, fail(h, .Parse, .Pointer, item, detail = "patch operation missing 'value'")
			}
		}
		next, s := apply_one_op(h, cur, kind, text_of(path_v), from_s, val_v)
		if s != .Ok {
			cur = ABSENT
			return NULL, s
		}
		cur = next
	}
	return cur, .Ok
}

@(private = "file")
parse_patch_op :: proc "contextless" (name: string) -> (diff.Patch_Op_Kind, bool) {
	switch name {
	case "add":
		return .Add, true
	case "remove":
		return .Remove, true
	case "replace":
		return .Replace, true
	case "move":
		return .Move, true
	case "copy":
		return .Copy, true
	case "test":
		return .Test, true
	}
	return .Add, false
}

// Applies a single RFC 6902 op to `cur` (consumed; released on error). `val` is borrowed (retained if inserted).
@(private = "file", require_results)
apply_one_op :: proc(h: ^Heap, cur: Value, kind: diff.Patch_Op_Kind, path, from: string, val: Value) -> (res: Value, status: Status) {
	switch kind {
	case .Add:
		return ptr_mutate(h, cur, path, .Add, retain(val))
	case .Remove:
		return ptr_mutate(h, cur, path, .Remove, ABSENT)
	case .Replace:
		return ptr_mutate(h, cur, path, .Replace, retain(val))
	case .Test:
		defer if status != .Ok {
			release(h, cur)
		}
		got := ptr_get(h, cur, path) or_return
		defer release(h, got)
		if !(equal(h, got, val) or_return) {
			return NULL, fail(h, .Raised, .Pointer, got, val, "patch test failed")
		}
		return cur, .Ok
	case .Copy:
		copied, s := ptr_get(h, cur, from)
		if s != .Ok {
			release(h, cur)
			return NULL, s
		}
		return ptr_mutate(h, cur, path, .Add, copied)
	case .Move:
		if is_proper_prefix(from, path) {
			release(h, cur)
			return NULL, fail(h, .Range, .Pointer, detail = "move 'from' cannot be a proper prefix of 'path'")
		}
		moved, gs := ptr_get(h, cur, from)
		if gs != .Ok {
			release(h, cur)
			return NULL, gs
		}
		if from == path {
			release(h, moved)
			return cur, .Ok
		}
		after_rm, rs := ptr_mutate(h, cur, from, .Remove, ABSENT)
		if rs != .Ok {
			release(h, moved)
			return NULL, rs
		}
		return ptr_mutate(h, after_rm, path, .Add, moved)
	}
	release(h, cur)
	return NULL, fail(h, .Parse, .Pointer, detail = "invalid patch op")
}

@(private = "file")
is_proper_prefix :: proc "contextless" (from, path: string) -> bool {
	return len(path) > 0 if len(from) == 0 else (len(path) > len(from) && path[:len(from)] == from && path[len(from)] == '/')
}

@(private)
decode_ptr :: proc(h: ^Heap, ptr: string) -> (parts: spell.Pointer, status: Status) {
	alloc := heap_allocator(h)
	p, perr := spell.pointer_split(ptr, alloc)
	switch perr {
	case .None:
		if len(p.tokens) > depth_limit(h) {
			spell.pointer_destroy(p, alloc)
			return {}, fail(h, .Depth, .Pointer)
		}
		return p, .Ok
	case .Out_Of_Memory:
		return {}, fail_memory(h)
	case .Missing_Slash:
		return {}, fail(h, .Parse, .Pointer, detail = "JSON Pointer must be empty or start with '/'")
	case .Bad_Escape:
		return {}, fail(h, .Parse, .Pointer, detail = "invalid JSON Pointer '~' escape")
	}
	return {}, fail(h, .Parse, .Pointer)
}

// Steps one JSON Pointer token into `cur` (borrowed), returning the child, whether `cur` was an array, and its index.
@(private = "file", require_results)
ptr_step_child :: proc(h: ^Heap, cur: Value, tok: string) -> (child: Value, is_arr: bool, idx: int, status: Status) {
	#partial switch type_of(cur) {
	case .Object:
		child = member(h, cur, tok) or_return
		if child.kind == .Absent {
			return NULL, false, 0, fail(h, .Range, .Pointer, detail = "pointer target member not found")
		}
		return child, false, 0, .Ok
	case .Array:
		is_dash, ok: bool
		idx, is_dash, ok = spell.array_index(tok)
		if !ok || is_dash || idx < 0 || idx >= length_of(h, cur) {
			return NULL, true, 0, fail(h, .Range, .Pointer, detail = "pointer array index out of bounds")
		}
		child = element(h, cur, idx) or_return
		return child, true, idx, .Ok
	}
	return NULL, false, 0, fail(h, .Types, .Pointer, detail = "cannot traverse scalar with JSON Pointer")
}

// Resolves `ptr` in `root` (borrowed), returning a retained value or `.Error` if missing/invalid.
@(private = "file", require_results)
ptr_get :: proc(h: ^Heap, root: Value, ptr: string) -> (res: Value, status: Status) {
	alloc := heap_allocator(h)
	parts := decode_ptr(h, ptr) or_return
	defer spell.pointer_destroy(parts, alloc)
	cur := retain(root)
	defer if status != .Ok {
		release(h, cur)
	}
	for tok in parts.tokens {
		next, _, _ := ptr_step_child(h, cur, tok) or_return
		release(h, cur)
		cur = next
	}
	return cur, .Ok
}

@(private = "file")
Mut_Kind :: enum u8 {
	Add,
	Remove,
	Replace,
}

@(private = "file")
Chain_Step :: struct {
	parent: Value,
	is_arr: bool,
	key:    string, // borrowed from `tokens`
	idx:    int,
}

// Mutates `root` (consumed) at RFC 6901 `ptr` using `val` (consumed). Releases `root` and `val` on error.
@(private = "file", require_results)
ptr_mutate :: proc(h: ^Heap, root: Value, ptr: string, mut: Mut_Kind, val: Value) -> (res: Value, status: Status) {
	alloc := heap_allocator(h)
	parts, ds := decode_ptr(h, ptr)
	if ds != .Ok {
		release(h, root)
		release(h, val)
		return NULL, ds
	}
	defer spell.pointer_destroy(parts, alloc)
	tokens := parts.tokens

	if len(tokens) == 0 {
		release(h, root)
		if mut == .Remove {
			release(h, val)
			return NULL, fail(h, .Range, .Pointer, detail = "cannot remove root document")
		}
		return val, .Ok
	}

	chain := make([dynamic]Chain_Step, 0, len(tokens) - 1, alloc)
	defer {
		for st in chain {
			release(h, st.parent)
		}
		delete(chain)
	}

	cur := root
	for tok in tokens[:len(tokens) - 1] {
		child, is_arr, idx, s := ptr_step_child(h, cur, tok)
		if s != .Ok {
			release(h, cur)
			release(h, val)
			return NULL, s
		}
		detach_child(h, cur, is_arr, idx, tok)
		if _, aerr := append(&chain, Chain_Step{parent = cur, is_arr = is_arr, key = tok, idx = idx}); aerr != nil {
			release(h, cur)
			release(h, child)
			release(h, val)
			return NULL, fail_memory(h)
		}
		cur = child
	}

	cur = mutate_leaf(h, cur, tokens[len(tokens) - 1], mut, val) or_return

	#reverse for &st in chain {
		parent := st.parent
		st.parent = ABSENT
		ps: Status
		parent, ps = ensure_built(h, parent)
		if ps != .Ok {
			release(h, cur)
			return NULL, ps
		}
		if st.is_arr {
			ps = array_put(h, &parent, st.idx, cur)
		} else {
			ps = put_key_str(h, &parent, st.key, cur)
		}
		if ps != .Ok {
			release(h, parent)
			return NULL, ps
		}
		cur = parent
	}
	return cur, .Ok
}

// Empties the slot of `parent`'s child `tok` when only the chain holds `parent`, so the child is held by the chain alone
// and the edit below finds it unshared instead of copying it. The unwind puts it back.
@(private = "file")
detach_child :: proc(h: ^Heap, parent: Value, is_arr: bool, idx: int, tok: string) {
	if (parent.kind != .Array && parent.kind != .Object) || !unique(parent) {
		return
	}
	slot := &items_of(parent)[idx] if is_arr else &entries_of(parent)[find_key((^Object_Block)(parent.p), tok)].value
	release(h, slot^)
	slot^ = NULL
}

// Applies `mut` at the final token `tok` of container `parent` (consumed), with `val` (consumed).
@(private = "file", require_results)
mutate_leaf :: proc(h: ^Heap, parent: Value, tok: string, mut: Mut_Kind, val: Value) -> (res: Value, status: Status) {
	out := parent
	val_owned := true
	defer if status != .Ok {
		release(h, out)
		if val_owned {
			release(h, val)
		}
	}
	#partial switch type_of(out) {
	case .Object:
		if (mut == .Remove || mut == .Replace) && !has_member(h, out, tok) {
			return NULL, fail(h, .Range, .Pointer, detail = "target object member does not exist")
		}
		b, bs := ensure_built(h, out)
		out = b
		if bs != .Ok {
			return NULL, bs
		}
		if mut == .Remove {
			object_delete(h, &out, tok) or_return
			return out, .Ok
		}
		val_owned = false
		put_key_str(h, &out, tok, val) or_return
		return out, .Ok

	case .Array:
		n := length_of(h, out)
		idx, is_dash, ok := spell.array_index(tok)
		if !ok {
			return NULL, fail(h, .Parse, .Pointer, detail = "invalid array index in JSON Pointer")
		}
		if mut == .Add {
			if is_dash {
				idx = n
			} else if idx < 0 || idx > n {
				return NULL, fail(h, .Range, .Pointer, detail = "add array index out of bounds")
			}
		} else if is_dash || idx < 0 || idx >= n {
			return NULL, fail(h, .Range, .Pointer, detail = "array index out of bounds")
		}
		b, bs := ensure_built(h, out)
		out = b
		if bs != .Ok {
			return NULL, bs
		}
		switch mut {
		case .Add:
			val_owned = false
			array_insert(h, &out, idx, val) or_return
		case .Remove:
			array_remove(h, &out, idx) or_return
		case .Replace:
			val_owned = false
			array_put(h, &out, idx, val) or_return
		}
		return out, .Ok
	}
	return NULL, fail(h, .Types, .Pointer, detail = "patch parent is not an object or array")
}

// Inserts `x` (consumed) at `idx` (`0 <= idx <= len`) in built array `a^`.
@(private = "file", require_results)
array_insert :: proc(h: ^Heap, a: ^Value, idx: int, x: Value) -> Status #no_bounds_check {
	if s := own_array(h, a, 1); s != .Ok {
		release(h, x)
		return s
	}
	b := (^Array_Block)(a.p)
	n := int(b.len)
	items := ([^]Value)(uintptr(b) + size_of(Array_Block))
	if idx < n {
		copy(items[idx + 1 : n + 1], items[idx:n])
	}
	items[idx] = x
	b.len = u32(n + 1)
	array_note_value(b, x)
	return .Ok
}

// Removes element `idx` (`0 <= idx < len`) from built array `a^`.
@(private = "file", require_results)
array_remove :: proc(h: ^Heap, a: ^Value, idx: int) -> Status #no_bounds_check {
	own_array(h, a, 0) or_return
	b := (^Array_Block)(a.p)
	n := int(b.len)
	items := ([^]Value)(uintptr(b) + size_of(Array_Block))
	release(h, items[idx])
	if idx + 1 < n {
		copy(items[idx : n - 1], items[idx + 1 : n])
	}
	b.len = u32(n - 1)
	return .Ok
}

// ---- Materialization of a `diff.Patch_Op`'s `(doc, node / nodes)` via `built_deep`

@(private = "file", require_results)
materialize_op_val :: proc(h: ^Heap, op: diff.Patch_Op) -> (res: Value, status: Status) {
	if op.doc == nil || (len(op.nodes) == 0 && op.node == tape.NO_NODE) {
		return NULL, fail(h, .Parse, .Pointer, detail = "patch op missing value")
	}
	if op.doc.partial != nil {
		h.tainted = true
		return NULL, fail(h, .Range, .Pointer, detail = "cannot patch from partial document")
	}
	b := alloc_block(h, size_of(Doc_Block)) or_return
	d := (^Doc_Block)(b)
	init_doc_block(h, d, op.doc^, false)
	holder := Value{p = d, n = 0, kind = .Node, held = true}
	defer release(h, holder)

	materialize_node :: proc(h: ^Heap, d: ^Doc_Block, at: tape.Node_Index) -> (res: Value, status: Status) {
		if int(at) >= len(d.doc.nodes) {
			return NULL, fail(h, .Range, .Pointer, detail = "node index out of range")
		}
		ref := node_value(h, d, at) or_return
		defer release(h, ref)
		return built_deep(h, ref)
	}

	if len(op.nodes) == 0 {
		return materialize_node(h, d, op.node)
	}
	arr := make_array(h, len(op.nodes)) or_return
	defer if status != .Ok {
		release(h, arr)
	}
	for at in op.nodes {
		v := materialize_node(h, d, at) or_return
		append_owned(h, &arr, v) or_return
	}
	return arr, .Ok
}

// ---- RFC 7396 JSON Merge Patch (explicit heap stack, zero native recursion)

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
	if len(stack) > depth_limit(h) {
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
	for len(stack) > 0 {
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
	return NULL, .Ok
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
	f := Merge_Patch_Frame{a = retain(va), b = retain(vb), out = out, c = cb}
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
	for len(stack) > 0 {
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
	return NULL, .Ok
}
