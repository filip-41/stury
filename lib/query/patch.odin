package query

import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/diff"

// RFC 6902 JSON Patch (`apply_patch`). All traversals use explicit heap stacks (zero native recursion).
// `apply_patch` is atomic: any failing op leaves the caller's `target` untouched.

apply_patch :: proc {
	apply_patch_ops,
	apply_patch_value,
}

@(private)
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

@(private = "file")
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
	parent:  Value,
	is_arr:  bool,
	key:     string, // borrowed from `tokens`
	idx:     int,
	obj_idx: int,    // entry slot in unique `.Object` parent when detached, else -1
}

// Splits a plain RFC 6901 pointer (no `~` escapes, at most `len(buf)` segments) into `buf` without allocating.
@(private = "file")
fast_split_ptr :: proc "contextless" (ptr: string, buf: []string) -> ([]string, bool) #no_bounds_check {
	if len(ptr) == 0 {
		return buf[:0], true
	}
	if ptr[0] != '/' {
		return nil, false
	}
	raw := transmute([]u8)ptr
	if kernel.index_byte(raw, '~') >= 0 {
		return nil, false
	}
	n := 0
	at := 1
	for {
		if n >= len(buf) {
			return nil, false
		}
		rel := kernel.index_byte(raw[at:], '/')
		if rel < 0 {
			buf[n] = ptr[at:]
			return buf[:n + 1], true
		}
		buf[n] = ptr[at:at + rel]
		n += 1
		at += rel + 1
	}
}

// Mutates `root` (consumed) at RFC 6901 `ptr` using `val` (consumed). Releases `root` and `val` on error.
@(private = "file", require_results)
ptr_mutate :: proc(h: ^Heap, root: Value, ptr: string, mut: Mut_Kind, val: Value) -> (res: Value, status: Status) {
	alloc := heap_allocator(h)
	tok_buf: [8]string
	parts: spell.Pointer
	parts_owned := false
	tokens, fast := fast_split_ptr(ptr, tok_buf[:])
	if !fast {
		ds: Status
		parts, ds = decode_ptr(h, ptr)
		if ds != .Ok {
			release(h, root)
			release(h, val)
			return NULL, ds
		}
		parts_owned = true
		tokens = parts.tokens
	}
	defer if parts_owned {
		spell.pointer_destroy(parts, alloc)
	}

	if len(tokens) == 0 {
		release(h, root)
		if mut == .Remove {
			release(h, val)
			return NULL, fail(h, .Range, .Pointer, detail = "cannot remove root document")
		}
		return val, .Ok
	}

	chain_buf: [8]Chain_Step
	chain_dyn: [dynamic]Chain_Step
	chain_len := 0
	need_chain := len(tokens) - 1
	if need_chain > len(chain_buf) {
		cerr: runtime.Allocator_Error
		chain_dyn, cerr = make([dynamic]Chain_Step, 0, need_chain, alloc)
		if cerr != nil {
			release(h, root)
			release(h, val)
			return NULL, fail_memory(h)
		}
	}
	defer {
		if chain_dyn != nil {
			for st in chain_dyn {
				release(h, st.parent)
			}
			delete(chain_dyn)
		} else {
			for k in 0 ..< chain_len {
				release(h, chain_buf[k].parent)
			}
		}
	}

	cur := root
	for tok in tokens[:need_chain] {
		child, is_arr, idx, s := ptr_step_child(h, cur, tok)
		if s != .Ok {
			release(h, cur)
			release(h, val)
			return NULL, s
		}
		obj_idx := detach_child(h, cur, is_arr, idx, tok)
		step := Chain_Step{parent = cur, is_arr = is_arr, key = tok, idx = idx, obj_idx = obj_idx}
		if chain_dyn != nil {
			if _, aerr := append(&chain_dyn, step); aerr != nil {
				release(h, cur)
				release(h, child)
				release(h, val)
				return NULL, fail_memory(h)
			}
		} else {
			chain_buf[chain_len] = step
			chain_len += 1
		}
		cur = child
	}

	cur = mutate_leaf(h, cur, tokens[need_chain], mut, val) or_return

	steps := chain_dyn[:] if chain_dyn != nil else chain_buf[:chain_len]
	#reverse for &st in steps {
		parent := st.parent
		st.parent = ABSENT
		if !st.is_arr && parent.kind == .Object && unique(parent) && st.obj_idx >= 0 {
			ob := (^Object_Block)(parent.p)
			slot := &object_entries(ob)[st.obj_idx].value
			release(h, slot^)
			slot^ = cur
			if cur.held {
				ob.flags |= BLOCK_HAS_HELD
			}
			if cur.kind >= .Array {
				ob.flags |= BLOCK_HAS_CONTAINER
			}
			if value_has_partial(cur) {
				ob.flags |= BLOCK_HAS_PARTIAL
			}
			cur = parent
			continue
		}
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
detach_child :: proc(h: ^Heap, parent: Value, is_arr: bool, idx: int, tok: string) -> int {
	if (parent.kind != .Array && parent.kind != .Object) || !unique(parent) {
		return -1
	}
	if is_arr {
		slot := &items_of(parent)[idx]
		release(h, slot^)
		slot^ = NULL
		return -1
	}
	obj_idx := find_key((^Object_Block)(parent.p), tok)
	slot := &entries_of(parent)[obj_idx].value
	release(h, slot^)
	slot^ = NULL
	return obj_idx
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
