package query

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/stack"
import "stury:lib/core/tape"

// Container cursor traversal and shallow/deep materialization (`built`, `built_deep`).

// A walk over the children of an array or object, built or a document's.
Cursor :: struct {
	of:       Value,
	at:       u32,
	h:        ^Heap,
	children: tape.Children,
}

@(require_results)
cursor_open :: proc(h: ^Heap, v: Value) -> (c: Cursor, s: Status) {
	c.of = v
	if v.kind == .Overlay {
		c.of = overlay_built(h, v) or_return
		c.h = h
		return c, .Ok
	}
	if v.kind != .Node {
		return c, .Ok
	}
	d := (^Doc_Block)(v.p)
	p: tape.Presence
	err: runtime.Allocator_Error
	c.children, p, err = tape.children(reader(d), tape.Node_Index(v.n), heap_allocator(h))
	if err != nil {
		return c, fail_memory(h)
	}
	note_presence(h, p)
	if p != .Found {
		c.of = ABSENT
		return c, .Ok
	}
	if groups_names(d, v.n) && !c.children.once {
		tape.destroy_children(&c.children)
		c.of = grouped(h, v) or_return
		c.h = h
	}
	return c, .Ok
}

// The next child: an object's key as a string and its value, an array's element with `.Absent` for its key.
@(require_results)
cursor_next :: proc(h: ^Heap, c: ^Cursor) -> (key, value: Value, more: bool, s: Status) #no_bounds_check {
	#partial switch c.of.kind {
	case .Absent:
		return ABSENT, ABSENT, false, .Ok
	case .Array:
		items := items_of(c.of)
		if int(c.at) >= len(items) {
			return ABSENT, ABSENT, false, .Ok
		}
		c.at += 1
		return ABSENT, retain(items[c.at - 1]), true, .Ok
	case .Object:
		entries := entries_of(c.of)
		if int(c.at) >= len(entries) {
			return ABSENT, ABSENT, false, .Ok
		}
		c.at += 1
		e := entries[c.at - 1]
		return retain(e.key), retain(e.value), true, .Ok
	}
	d := (^Doc_Block)(c.of.p)
	nodes := raw_data(d.doc.nodes)
	cont := nodes[c.children.container]
	if cont.kind == .Array && cont.spelling & tape.CONTAINER_PARTIAL == 0 {
		end := c.children.container + tape.Node_Index(cont.n)
		at := c.children.next
		if at >= end {
			return ABSENT, ABSENT, false, .Ok
		}
		if at + 64 < end {
			intrinsics.prefetch_read_data(&nodes[at + 64], 3)
		}
		elem := nodes[at]
		c.children.next = at + (tape.Node_Index(elem.n) if elem.kind > .Plain else 1)
		c.children.place += 1
		if v, ok := detach_scalar_node(h, d, at); ok {
			return ABSENT, v, true, .Ok
		}
		if token_is_direct_node(elem) {
			d.rc += 1
			return ABSENT, {p = d, n = u32(at), kind = .Node, held = true}, true, .Ok
		}
		return cursor_next_array_slow(h, d, at)
	}
	if cont.kind == .Object && c.children.once && c.children.keys_n == 0 {
		end := c.children.container + tape.Node_Index(cont.n)
		at := c.children.next
		if at >= end {
			return ABSENT, ABSENT, false, .Ok
		}
		if at + 64 < end {
			intrinsics.prefetch_read_data(&nodes[at + 64], 3)
		}
		kt, vt := nodes[at], nodes[at + 1]
		val_at := at + 1
		c.children.next = val_at + (tape.Node_Index(vt.n) if vt.kind > .Plain else 1)
		c.children.place += 1
		if is_plain_key_token(kt) {
			if vv, ok := detach_scalar_node(h, d, val_at); ok {
				d.rc += 1
				return {p = d, n = u32(at), kind = .Node, held = true}, vv, true, .Ok
			}
			if token_is_direct_node(vt) {
				d.rc += 2
				return {p = d, n = u32(at), kind = .Node, held = true}, {p = d, n = u32(val_at), kind = .Node, held = true}, true, .Ok
			}
		}
		return cursor_next_object_slow(h, d, at)
	}
	return cursor_next_node_slow(h, d, &c.children)
}

@(private = "file", cold, require_results)
cursor_next_array_slow :: #force_no_inline proc(h: ^Heap, d: ^Doc_Block, at: tape.Node_Index) -> (key, value: Value, more: bool, s: Status) {
	value = node_at(h, d, at) or_return
	return ABSENT, value, true, .Ok
}

@(private = "file", cold, require_results)
cursor_next_object_slow :: #force_no_inline proc(h: ^Heap, d: ^Doc_Block, at: tape.Node_Index) -> (key, value: Value, more: bool, s: Status) {
	key = key_value(h, d, at) or_return
	value, s = node_at(h, d, at + 1)
	if s != .Ok {
		release(h, key)
		return ABSENT, ABSENT, false, s
	}
	return key, value, true, .Ok
}

@(private = "file", cold, require_results)
cursor_next_node_slow :: #force_no_inline proc(h: ^Heap, d: ^Doc_Block, ch: ^tape.Children) -> (key, value: Value, more: bool, s: Status) #no_bounds_check {
	k, at, p := tape.next_child(reader(d), ch)
	if p != .Found {
		note_presence(h, p)
		return ABSENT, ABSENT, false, .Ok
	}
	if k != tape.NO_NODE {
		key = key_value(h, d, k) or_return
	} else if ch.keys_n != 0 {
		key = token_text_value(h, d, tape.cell_key(reader(d), ch^)) or_return
	}
	value, s = node_at(h, d, at)
	if s != .Ok {
		release(h, key)
		return ABSENT, ABSENT, false, s
	}
	return key, value, true, .Ok
}

cursor_close :: proc(c: ^Cursor) {
	if c.h != nil {
		release(c.h, c.of)
	} else if c.of.kind == .Node {
		tape.destroy_children(&c.children)
	}
	c^ = {}
}

// Appends `val` (owned) under `key` in grouped object `out`, merging duplicate keys into an array in place.
@(private, require_results)
object_append_grouped_key :: proc(h: ^Heap, out: ^Value, key: string, val: Value) -> Status {
	ob := (^Object_Block)(out.p)
	i := find_key(ob, key)
	if i < 0 {
		kv, ks := text_value(h, key)
		if ks != .Ok {
			release(h, val)
			return ks
		}
		return object_put_fresh(h, out, kv, val)
	}
	entry := &object_entries(ob)[i]
	prev := entry.value
	entry.value = NULL
	merged, ms := append_grouped(h, prev, val)
	if ms != .Ok {
		return ms
	}
	entry.value = merged
	ob.flags |= BLOCK_HAS_HELD | BLOCK_HAS_CONTAINER
	if value_has_partial(merged) {
		ob.flags |= BLOCK_HAS_PARTIAL
	}
	return .Ok
}

// A built object of the markup element `v`'s children, a repeated name one member that holds an array of its children.
@(private = "file", require_results)
grouped :: #force_no_inline proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	d := (^Doc_Block)(v.p)
	out := make_object(h, length_of(h, v)) or_return
	defer if status != .Ok {
		release(h, out)
	}
	c, p, err := tape.children(reader(d), tape.Node_Index(v.n), heap_allocator(h))
	if err != nil {
		return NULL, fail_memory(h)
	}
	defer tape.destroy_children(&c)
	note_presence(h, p)
	if p != .Found {
		return out, .Ok
	}
	for {
		k, at, q := tape.next_child(reader(d), &c, .Group)
		if q != .Found {
			note_presence(h, q)
			return out, .Ok
		}
		key := key_value(h, d, k) or_return
		x, s := node_at(h, d, at)
		if s != .Ok {
			release(h, key)
			return NULL, s
		}
		if find_key((^Object_Block)(out.p), text_of(key)) < 0 {
			object_put_fresh(h, &out, key, x) or_return
			continue
		}
		defer release(h, key)
		object_append_grouped_key(h, &out, text_of(key), x) or_return
	}
}

// A built copy of document container `v`'s children, one level.
@(require_results)
built :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	if v.kind == .Overlay {
		return overlay_built(h, v)
	}
	if v.kind != .Node {
		return retain(v), .Ok
	}
	if groups_names((^Doc_Block)(v.p), v.n) {
		return grouped(h, v)
	}
	d := (^Doc_Block)(v.p)
	node := d.doc.nodes[v.n]
	n := length_of(h, v)
	array := node.kind == .Array
	out: Value
	if array {
		out = make_array(h, n) or_return
	} else {
		out = make_object(h, n) or_return
	}
	defer if status != .Ok {
		release(h, out)
	}
	if array && d.doc.ext == nil && node.spelling & tape.CONTAINER_PARTIAL == 0 {
		nodes := raw_data(d.doc.nodes)
		at := tape.Node_Index(v.n) + 1
		end := tape.Node_Index(v.n) + tape.Node_Index(node.n)
		dst := (^Array_Block)(out.p)
		raw_dst := ([^]Value)(uintptr(dst) + size_of(Array_Block))
		k := u32(0)
		direct_refs := u32(0)
		flags := u8(0)
		for at < end {
			elem := nodes[at]
			next := at + (tape.Node_Index(elem.n) if elem.kind > .Plain else 1)
			if token_is_direct_node(elem) {
				raw_dst[k] = {p = d, n = u32(at), kind = .Node, held = true}
				direct_refs += 1
				flags |= BLOCK_HAS_HELD | BLOCK_HAS_CONTAINER
			} else {
				x, s := node_at(h, d, at)
				if s != .Ok {
					d.rc += direct_refs
					dst.len, dst.flags = k, flags
					return NULL, s
				}
				raw_dst[k] = x
				if x.held {
					flags |= BLOCK_HAS_HELD
				}
				if x.kind >= .Array {
					flags |= BLOCK_HAS_CONTAINER
				}
			}
			k += 1
			at = next
		}
		d.rc += direct_refs
		if d.doc.partial != nil {
			for i in 0 ..< k {
				if value_has_partial(raw_dst[i]) {
					flags |= BLOCK_HAS_PARTIAL
					break
				}
			}
		}
		dst.len, dst.flags = k, flags
		return out, .Ok
	}
	c := cursor_open(h, v) or_return
	defer cursor_close(&c)
	if !array && c.of.kind == .Node && c.children.once && c.children.keys_n == 0 && node.spelling & tape.CONTAINER_PARTIAL == 0 {
		nodes := raw_data(d.doc.nodes)
		at := c.children.next
		end := c.children.container + tape.Node_Index(node.n)
		ob := (^Object_Block)(out.p)
		raw_dst := ([^]Entry)(uintptr(ob) + size_of(Object_Block))
		k := u32(0)
		direct_refs := u32(0)
		flags := u8(0)
		for at < end {
			kt, vt := nodes[at], nodes[at + 1]
			key_at, val_at := at, at + 1
			at = val_at + (tape.Node_Index(vt.n) if vt.kind > .Plain else 1)
			kv: Value
			if is_plain_key_token(kt) {
				kv = {p = d, n = u32(key_at), kind = .Node, held = true}
				direct_refs += 1
				flags |= BLOCK_HAS_HELD
			} else {
				ks: Status
				kv, ks = key_value(h, d, key_at)
				if ks != .Ok {
					d.rc += direct_refs
					ob.len, ob.flags = k, flags
					return NULL, ks
				}
				if kv.held {
					flags |= BLOCK_HAS_HELD
				}
			}
			xv: Value
			if sv, ok := detach_scalar_node(h, d, val_at); ok {
				xv = sv
			} else if token_is_direct_node(vt) {
				xv = {p = d, n = u32(val_at), kind = .Node, held = true}
				direct_refs += 1
				flags |= BLOCK_HAS_HELD | BLOCK_HAS_CONTAINER
			} else {
				vs: Status
				xv, vs = node_at(h, d, val_at)
				if vs != .Ok {
					d.rc += direct_refs
					ob.len, ob.flags = k, flags
					release(h, kv)
					return NULL, vs
				}
				if xv.held {
					flags |= BLOCK_HAS_HELD
				}
				if xv.kind >= .Array {
					flags |= BLOCK_HAS_CONTAINER
				}
			}
			raw_dst[k] = {kv, xv}
			k += 1
		}
		d.rc += direct_refs
		if d.doc.partial != nil {
			for i in 0 ..< k {
				if value_has_partial(raw_dst[i].value) {
					flags |= BLOCK_HAS_PARTIAL
					break
				}
			}
		}
		ob.len, ob.flags = k, flags
		if k > SMALL_ENTRIES {
			index_keys(h, ob) or_return
		}
		return out, .Ok
	}
	keep_first := d.doc.format != nil && d.doc.format.dups == .First
	for {
		k, x, more := cursor_next(h, &c) or_return
		if !more {
			return out, .Ok
		}
		if array {
			append_owned(h, &out, x) or_return
		} else if keep_first && find_key((^Object_Block)(out.p), text_of(k)) >= 0 {
			release(h, k)
			release(h, x)
		} else {
			object_put(h, &out, k, x) or_return
		}
	}
}

// A copy of `v` that reads no document: every container built, every number and string a value of its own. No recursion.
@(require_results)
built_deep :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	return built_deep_into(h, h, v, true, false)
}

// Deep-copies `v` from `src_h` onto `dst_h` without recursion; returns `retain(v)` when `dst_h == src_h`.
// Propagates `src_h` taint and error state onto `dst_h`.
@(require_results)
copy_to_heap :: proc(dst_h, src_h: ^Heap, v: Value) -> (res: Value, status: Status) {
	if dst_h == src_h {
		return retain(v), .Ok
	}
	return built_deep_into(dst_h, src_h, v, false, false)
}

// Propagates `src_h`'s taint flag and first error kind/op onto `dst_h`.
propagate_err :: #force_inline proc(dst_h, src_h: ^Heap) {
	if src_h.tainted {
		dst_h.tainted = true
	} else if dst_h.err.kind == .None && src_h.err.kind != .None {
		_ = fail(dst_h, src_h.err.kind, src_h.err.op)
	}
}

@(private, require_results)
built_deep_into :: proc(dst_h, src_h: ^Heap, v: Value, $same_heap: bool, $detach_only: bool) -> (res: Value, status: Status) #no_bounds_check {
	Frame :: struct {
		from, out, key: Value, // `from` owned by `src_h`, `out`/`key` owned by `dst_h`
		c:              Cursor,
	}
	drop_f :: proc(dst_h, src_h: ^Heap, f: ^Frame) {
		cursor_close(&f.c)
		release(dst_h, f.out)
		release(dst_h, f.key)
		release(src_h, f.from)
	}
	push_f :: proc(dst_h, src_h: ^Heap, st: ^stack.Small_Stack(Frame, 8), from, key: Value) -> Status {
		n := length_of(src_h, from)
		if src_h.tainted || src_h.err.kind != .None {
			release(src_h, from)
			release(dst_h, key)
			when !same_heap {
				propagate_err(dst_h, src_h)
			}
			return .Error
		}
		out: Value
		s: Status
		if type_of(from) == .Array {
			out, s = make_array(dst_h, n)
		} else {
			out, s = make_object(dst_h, n)
		}
		c: Cursor
		if s == .Ok {
			c, s = cursor_open(src_h, from)
			when !same_heap {
				if src_h.tainted || s != .Ok {
					propagate_err(dst_h, src_h)
					s = .Error
				}
			}
		}
		f := Frame{from = from, out = out, key = key, c = c}
		if s != .Ok {
			drop_f(dst_h, src_h, &f)
			return s
		}
		if ps := small_stack_push(dst_h, st, f); ps != .Ok {
			drop_f(dst_h, src_h, &f)
			return ps
		}
		return .Ok
	}
	put_into :: proc(dst_h: ^Heap, f: ^Frame, k, val: Value) -> Status {
		if f.out.kind == .Array {
			return append_owned(dst_h, &f.out, val)
		}
		when detach_only {
			if f.c.of.kind == .Node {
				d := (^Doc_Block)(f.c.of.p)
				if d.doc.format != nil && d.doc.format.dups == .First && find_key((^Object_Block)(f.out.p), text_of(k)) >= 0 {
					release(dst_h, k)
					release(dst_h, val)
					return .Ok
				}
			}
			return object_put(dst_h, &f.out, k, val)
		} else {
			if f.c.of.kind == .Object || (f.c.of.kind == .Node && f.c.children.once && f.c.children.keys_n == 0) {
				return object_put_fresh(dst_h, &f.out, k, val)
			}
			if f.c.of.kind == .Node {
				d := (^Doc_Block)(f.c.of.p)
				if d.doc.format != nil && d.doc.format.dups == .First && find_key((^Object_Block)(f.out.p), text_of(k)) >= 0 {
					release(dst_h, k)
					release(dst_h, val)
					return .Ok
				}
			}
			return object_put(dst_h, &f.out, k, val)
		}
	}
	raw_text_copy :: #force_inline proc(dst_h: ^Heap, s: string) -> (Value, Status) {
		tv, p, st := make_text(dst_h, len(s))
		if st != .Ok {
			return NULL, st
		}
		runtime.mem_copy_non_overlapping(p, raw_data(s), len(s))
		return tv, .Ok
	}
	finish_frame :: #force_inline proc(dst_h, src_h: ^Heap, st: ^stack.Small_Stack(Frame, 8), f: ^Frame) -> (res: Value, done: bool, status: Status) {
		top := f^
		stack.pop(st)
		cursor_close(&top.c)
		release(src_h, top.from)
		if stack.len(st) == 0 {
			return top.out, true, .Ok
		}
		return NULL, false, put_into(dst_h, stack.top(st), top.key, top.out)
	}
	scalar :: proc(dst_h: ^Heap, x: Value) -> (Value, Status) {
		when detach_only {
			return detach_scalar(dst_h, x)
		} else {
			if x.kind == .Node || x.kind == .Overlay {
				#partial switch type_of(x) {
				case .Null:
					return NULL, .Ok
				case .False:
					return FALSE, .Ok
				case .True:
					return TRUE, .Ok
				}
			}
			if is_text(x) {
				return text_value(dst_h, text_of(x))
			}
			if is_bytes(x) {
				return bytes_value(dst_h, bytes_of(x))
			}
			if x.kind == .Big {
				return big_clone(dst_h, x)
			}
			if is_number(x) {
				return number_of(dst_h, x)
			}
			return retain(x), .Ok
		}
	}
	when !same_heap {
		if src_h.tainted {
			dst_h.tainted = true
			return ABSENT, .Error
		}
	}
	if t := type_of(v); t != .Array && t != .Object {
		return scalar(dst_h, v)
	}
	st: stack.Small_Stack(Frame, 8)
	Drop_Ctx :: struct { dst_h, src_h: ^Heap }
	defer stack.drain(&st, Drop_Ctx{dst_h, src_h}, proc(c: Drop_Ctx, f: ^Frame) {
		drop_f(c.dst_h, c.src_h, f)
	})
	push_f(dst_h, src_h, &st, retain(v), ABSENT) or_return
	limit := depth_limit(dst_h)
	for {
		f := stack.top(&st)
		when !detach_only {
			if f.out.kind == .Object && (^Object_Block)(f.out.p).slot_log2 == 0 && f.c.of.kind == .Node && f.c.children.once && f.c.children.keys_n == 0 {
			d := (^Doc_Block)(f.c.of.p)
			nodes := raw_data(d.doc.nodes)
			cont := nodes[f.c.children.container]
			if cont.spelling & tape.CONTAINER_PARTIAL == 0 && .Held not_in d.doc.flags {
				end := f.c.children.container + tape.Node_Index(cont.n)
				ob := (^Object_Block)(f.out.p)
				raw_dst := ([^]Entry)(uintptr(ob) + size_of(Object_Block))
				pushed := false
				for f.c.children.next < end {
					at := f.c.children.next
					kt, vt := nodes[at], nodes[at + 1]
					val_at := at + 1
					f.c.children.next = val_at + (tape.Node_Index(vt.n) if vt.kind > .Plain else 1)
					f.c.children.place += 1
					ck: Value
					if is_plain_key_token(kt) {
						ck = raw_text_copy(dst_h, string(d.doc.src[kt.lo:][:kt.n])) or_return
					} else {
						raw_k, rks := key_value(src_h, d, at)
						if rks != .Ok {
							when !same_heap { propagate_err(dst_h, src_h) }
							return NULL, rks
						}
						ks: Status
						ck, ks = text_value(dst_h, text_of(raw_k))
						release(src_h, raw_k)
						if ks != .Ok {
							return NULL, ks
						}
					}
					if vt.kind == .Array || vt.kind == .Object {
						if stack.len(&st) >= limit {
							release(dst_h, ck)
							return NULL, fail(dst_h, .Depth, .None)
						}
						d.rc += 1
						push_f(dst_h, src_h, &st, {p = d, n = u32(val_at), kind = .Node, held = true}, ck) or_return
						pushed = true
						break
					}
					y: Value
					ys: Status
					#partial switch vt.kind {
					case .Null:
						y, ys = NULL, .Ok
					case .False:
						y, ys = FALSE, .Ok
					case .True:
						y, ys = TRUE, .Ok
					case .Number:
						if sv, ok := detach_scalar_node(dst_h, d, val_at); ok {
							y, ys = sv, .Ok
						} else {
							y, ys = number_of(dst_h, {p = d, n = u32(val_at), kind = .Node})
						}
					case .String, .Plain:
						if vt.spelling & tape.SPELLING_DECODE == 0 {
							y, ys = raw_text_copy(dst_h, string(d.doc.src[vt.lo:][:vt.n]))
						} else {
							xv, xs := node_at(src_h, d, val_at)
							if xs != .Ok {
								when !same_heap { propagate_err(dst_h, src_h) }
								release(dst_h, ck)
								return NULL, xs
							}
							y, ys = text_value(dst_h, text_of(xv))
							release(src_h, xv)
						}
					case:
						xv, xs := node_at(src_h, d, val_at)
						if xs != .Ok {
							when !same_heap { propagate_err(dst_h, src_h) }
							release(dst_h, ck)
							return NULL, xs
						}
						y, ys = scalar(dst_h, xv)
						release(src_h, xv)
					}
					if ys != .Ok {
						release(dst_h, ck)
						return NULL, ys
					}
					raw_dst[ob.len] = {ck, y}
					ob.len += 1
					if ck.held || y.held {
						ob.flags |= BLOCK_HAS_HELD
					}
				}
				if pushed {
					continue
				}
				if ob.len > SMALL_ENTRIES && ob.slot_log2 == 0 {
					index_keys(dst_h, ob) or_return
				}
				done_out, done, ps := finish_frame(dst_h, src_h, &st, f)
				if ps != .Ok {
					return NULL, ps
				}
				if done {
					return done_out, .Ok
				}
				continue
			}
		}
		}
		k, x, more, nst := cursor_next(src_h, &f.c)
		if nst != .Ok || (!same_heap && src_h.tainted) {
			when !same_heap {
				propagate_err(dst_h, src_h)
				return ABSENT, .Error
			} else {
				return NULL, nst
			}
		}
		if !more {
			done_out, done, ps := finish_frame(dst_h, src_h, &st, f)
			if ps != .Ok {
				return NULL, ps
			}
			if done {
				return done_out, .Ok
			}
			continue
		}
		if f.out.kind == .Object {
			ck: Value
			ks: Status
			when detach_only {
				ck, ks = scalar(dst_h, k)
			} else {
				ck, ks = text_value(dst_h, text_of(k))
			}
			release(src_h, k)
			if ks != .Ok {
				release(src_h, x)
				return NULL, ks
			}
			k = ck
		}
		if t := type_of(x); t == .Array || t == .Object {
			when detach_only {
				if (x.kind == .Array || x.kind == .Object) && (block_of(x) == nil || block_of(x).flags & BLOCK_HAS_HELD == 0) {
					put_into(dst_h, f, k, x) or_return
					continue
				}
			}
			if stack.len(&st) >= limit {
				release(dst_h, k)
				release(src_h, x)
				return NULL, fail(dst_h, .Depth, .None)
			}
			push_f(dst_h, src_h, &st, x, k) or_return
			continue
		}
		y, copied := scalar(dst_h, x)
		release(src_h, x)
		if copied != .Ok {
			release(dst_h, k)
			return NULL, copied
		}
		put_into(dst_h, f, k, y) or_return
	}
}
