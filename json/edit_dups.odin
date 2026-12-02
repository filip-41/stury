package json

import "base:runtime"
import "core:slice"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Duplicate-key detection shared by the fast scalar-replace path and the structural walk.

// Preconditions: `obj < end <= len(doc.nodes)`, `obj < kn < end`, `doc.nodes[obj]` is a well-formed
// object with valid key/value pairing, and every key node's `lo + n <= len(doc.src)`.
@(private = "file")
key_has_duplicate :: #force_inline proc "contextless" (doc: ^tape.Document, obj, end, kn: tape.Node_Index) -> bool #no_bounds_check {
	src, knode := doc.src, doc.nodes[kn]
	raw_ok := knode.spelling & tape.SPELLING_DECODE == 0
	kbytes := string(src[knode.lo : knode.lo + u64(knode.n)]) if raw_ok else ""
	for ok := obj + 1; ok < end; ok = tape.node_after(doc, ok + 1) {
		if ok == kn {
			continue
		}
		on := doc.nodes[ok]
		if raw_ok && on.spelling & tape.SPELLING_DECODE == 0 {
			if on.n == knode.n && string(src[on.lo : on.lo + u64(on.n)]) == kbytes {
				return true
			}
		} else if tape.same_keys(doc.format, src, knode, src, on) {
			return true
		}
	}
	return false
}

// Preconditions: `obj < end <= len(doc.nodes)`, `doc.nodes[obj]` is a well-formed object with valid
// key/value pairing, and every key node's `lo + n <= len(doc.src)`.
// Invariants: `prev == 0` is the empty-slot sentinel (valid because node `0` is the root and never
// a key), and `max_seen := int(mask >> 1) + 1` caps load factor at <= 50% so linear probing always
// terminates.
@(private = "file")
object_keys_all_unique :: proc "contextless" (doc: ^tape.Document, obj, end: tape.Node_Index, n_keys: int) -> bool #no_bounds_check {
	nodes, src := doc.nodes, doc.src
	mask := u32(15) if n_keys <= 8 else (u32(31) if n_keys <= 16 else (u32(63) if n_keys <= 32 else u32(127)))
	slots: [128]tape.Node_Index = ---
	slice.zero(slots[:mask + 1])
	max_seen, seen := int(mask >> 1) + 1, 0
	for ok := obj + 1; ok < end; ok = tape.node_after(doc, ok + 1) {
		if seen >= max_seen {
			return false
		}
		seen += 1
		kn := nodes[ok]
		if kn.spelling & tape.SPELLING_DECODE != 0 {
			return false
		}
		h := kn.n * 2654435761
		if kn.n > 0 {
			h ~= u32(src[kn.lo]) * 16777619 ~ u32(src[kn.lo + u64(kn.n) - 1])
		}
		for slot := h & mask; ; slot = (slot + 1) & mask {
			prev := slots[slot]
			if prev == 0 {
				slots[slot] = ok
				break
			}
			pn := nodes[prev]
			if pn.n == kn.n && string(src[pn.lo : pn.lo + u64(pn.n)]) == string(src[kn.lo : kn.lo + u64(kn.n)]) {
				return false
			}
		}
	}
	return true
}

// O(N) duplicate-key check for objects with more than 64 keys, returning `(has_dup, ok)` where
// `ok == false` on OOM or capacity overflow so the caller can fall back safely.
@(private = "file")
object_has_edited_dup_large :: proc(cx: ^Json_Compose_Cx, n: ^edit.Edit_Node, end: tape.Node_Index, n_keys: int) -> (has_dup, ok: bool) #no_bounds_check {
	if n_keys <= 1 {
		return false, true
	}
	if n_keys > max(int) / 4 {
		return false, false
	}
	cap := 128
	for cap < n_keys * 2 {
		cap <<= 1
	}
	Slot :: struct {
		node:   tape.Node_Index,
		hash:   u32,
		edited: bool,
	}
	slots, aerr := make([]Slot, cap, cx.allocator)
	if aerr != nil || len(slots) < cap {
		return false, false
	}
	defer delete(slots, cx.allocator)
	doc := cx.doc
	nodes, src := doc.nodes, doc.src
	mask := u32(cap - 1)
	is_delta := n.state == .Container_Delta
	for kn := n.base + 1; kn < end; kn = tape.node_after(doc, kn + 1) {
		vn := kn + 1
		if vn >= end {
			break
		}
		is_ed := is_delta
		if !is_ed {
			_, _, is_ed = edit.find_edited_child(cx.ov, vn)
		}
		knode := nodes[kn]
		plain := knode.spelling & tape.SPELLING_DECODE == 0
		h := tape.text_hash(src[knode.lo:][:knode.n]) if plain else doc.format.key_hash(src, knode)
		for slot := h & mask; ; slot = (slot + 1) & mask {
			s := &slots[slot]
			if s.node == 0 {
				s.node, s.hash, s.edited = kn, h, is_ed
				break
			}
			if s.hash == h {
				pn := nodes[s.node]
				same := false
				if plain && pn.spelling & tape.SPELLING_DECODE == 0 {
					same = pn.n == knode.n && string(src[pn.lo:][:pn.n]) == string(src[knode.lo:][:knode.n])
				} else {
					same = tape.same_keys(doc.format, src, pn, src, knode)
				}
				if same {
					if is_ed || s.edited {
						return true, true
					}
					break
				}
			}
		}
	}
	return false, true
}

@(private = "file")
Fast_Dup_Ctx :: struct {
	doc:        ^tape.Document,
	splices:    []edit.Splice,
	edited_buf: []tape.Node_Index,
	scratch:    runtime.Allocator,
	sorted:     bool,
}

// Cold out-of-line duplicate check for `json_fast_has_duplicate_key` when an edited object exceeds 64 keys, has
// escaped keys, or has duplicates. Kept out of line with a compact pointer argument so the hot array-skip loop stays
// free of register spills.
@(private = "file", cold)
fast_obj_dup_slow :: #force_no_inline proc(ctx: ^Fast_Dup_Ctx, fr: ^Skip_Frame, cur: tape.Node_Index, si: int) -> bool #no_bounds_check {
	doc := ctx.doc
	if !fr.has_dups {
		if fr.n_keys > 64 || fr.n_keys < 0 || (si + 1 < len(ctx.splices) && (ctx.splices[si + 1].base_node if ctx.sorted else ctx.edited_buf[si + 1]) < fr.end) {
			if has_dup, ok := object_fast_has_edited_dup(doc, fr.node, fr.end, fr.n_keys, ctx.splices, ctx.edited_buf, ctx.sorted, si, ctx.scratch); ok {
				if has_dup {
					return true
				}
				fr.dup_free = true
				return false
			}
		}
		fr.has_dups = true
	}
	return key_has_duplicate(doc, fr.node, fr.end, cur)
}

// O(N + K) duplicate-key check for `json_fast_has_duplicate_key` on large (`> 64`-key) or multi-edited
// objects: scans `obj` once and checks whether any key containing a sorted target in `splices`/`edited_buf`
// starting at `si` duplicates another key of `obj`. Returns `(has_dup, ok)` where `ok == false` on OOM/overflow.
@(private = "file", cold)
object_fast_has_edited_dup :: #force_no_inline proc(doc: ^tape.Document, obj, end: tape.Node_Index, n_keys: int, splices: []edit.Splice, edited_buf: []tape.Node_Index, sorted: bool, si: int, scratch: runtime.Allocator) -> (has_dup, ok: bool) #no_bounds_check {
	nk := n_keys
	if nk < 0 {
		nk = 0
		for kn := obj + 1; kn < end; kn = tape.node_after(doc, kn + 1) {
			nk += 1
		}
	}
	if nk <= 1 {
		return false, true
	}
	if nk > max(int) / 4 {
		return false, false
	}
	cap := 16
	for cap < nk * 2 {
		cap <<= 1
	}
	Slot :: struct {
		node:   tape.Node_Index,
		hash:   u32,
		edited: bool,
	}
	slots, aerr := make([]Slot, cap, scratch)
	if aerr != nil || len(slots) < cap {
		return false, false
	}
	defer delete(slots, scratch)
	nodes, src := doc.nodes, doc.src
	mask := u32(cap - 1)
	n_targets := len(splices)
	ti := si
	for kn := obj + 1; kn < end; {
		vn := kn + 1
		if vn >= end {
			break
		}
		after := tape.node_after(doc, vn)
		is_ed := false
		for ti < n_targets {
			t := splices[ti].base_node if sorted else edited_buf[ti]
			if t >= after {
				break
			}
			is_ed = true
			ti += 1
		}
		knode := nodes[kn]
		plain := knode.spelling & tape.SPELLING_DECODE == 0
		h := tape.text_hash(src[knode.lo:][:knode.n]) if plain else doc.format.key_hash(src, knode)
		for slot := h & mask; ; slot = (slot + 1) & mask {
			s := &slots[slot]
			if s.node == 0 {
				s.node, s.hash, s.edited = kn, h, is_ed
				break
			}
			if s.hash == h {
				pn := nodes[s.node]
				same := false
				if plain && pn.spelling & tape.SPELLING_DECODE == 0 {
					same = pn.n == knode.n && string(src[pn.lo:][:pn.n]) == string(src[knode.lo:][:knode.n])
				} else {
					same = tape.same_keys(doc.format, src, pn, src, knode)
				}
				if same {
					if is_ed || s.edited {
						return true, true
					}
					break
				}
			}
		}
		kn = after
	}
	return false, true
}

@(private = "file")
Skip_Frame :: struct {
	node, end, cur, last_kn:    tape.Node_Index,
	n_keys:                     int,
	is_obj, dup_free, has_dups: bool,
}

// Preconditions: `node < end <= len(doc.nodes)`.
@(private = "file")
make_skip_frame :: #force_inline proc "contextless" (doc: ^tape.Document, node, end: tape.Node_Index) -> Skip_Frame #no_bounds_check {
	is_obj := doc.nodes[node].kind == .Object
	nk := tape.child_count(doc, node, doc.nodes[node]) if is_obj else 0
	return {node, end, node + 1, tape.NO_NODE, nk, is_obj, !is_obj || (nk >= 0 && nk <= 1), false}
}

// Returns `true` when an edited node may sit under a duplicated object key — or conservatively on
// depth >= 64, OOM, or unexpected structure — so `json_fast_emit` falls back to `json_struct_emit`.
// Preconditions: `doc` is a well-formed tape with all node spans inside `doc.src`, and every splice's
// `base_node` is a valid index in `doc.nodes`.
@(private)
json_fast_has_duplicate_key :: proc(doc: ^tape.Document, splices: []edit.Splice, sorted: bool, scratch: runtime.Allocator) -> bool #no_bounds_check {
	if len(splices) == 0 || len(doc.nodes) == 0 || doc.nodes[0].kind < .Array {
		return false
	}
	nodes := doc.nodes
	edited_buf: []tape.Node_Index
	if !sorted {
		eb, aerr := make([]tape.Node_Index, len(splices), scratch)
		if aerr != nil {
			return true
		}
		for s, i in splices {
			eb[i] = s.base_node
		}
		slice.sort(eb)
		edited_buf = eb
	}
	stack_buf: [64]Skip_Frame = ---
	stack_buf[0] = make_skip_frame(doc, 0, tape.Node_Index(nodes[0].n))
	stack_len := 1
	for si in 0 ..< len(splices) {
		target := splices[si].base_node if sorted else edited_buf[si]
		for stack_len > 0 && target >= stack_buf[stack_len - 1].end {
			stack_len -= 1
		}
		if stack_len == 0 {
			return true
		}
		descend: for stack_buf[stack_len - 1].node < target {
			fr := &stack_buf[stack_len - 1]
			for cur := fr.cur; cur < fr.end; {
				vn := cur + 1 if fr.is_obj else cur
				if vn >= fr.end {
					return true
				}
				after := tape.node_after(doc, vn)
				if after <= target {
					cur = after
					continue
				}
				fr.cur = cur
				if fr.is_obj && !fr.dup_free && cur != fr.last_kn {
					fr.last_kn = cur
					if !fr.has_dups && fr.n_keys >= 0 && fr.n_keys <= 64 && object_keys_all_unique(doc, fr.node, fr.end, fr.n_keys) {
						fr.dup_free = true
					} else {
						ctx := Fast_Dup_Ctx{doc, splices, edited_buf, scratch, sorted}
						if fast_obj_dup_slow(&ctx, fr, cur, si) {
							return true
						}
					}
				}
				if vn == target {
					break descend
				}
				if nodes[vn].kind < .Array || stack_len >= len(stack_buf) {
					return true
				}
				stack_buf[stack_len] = make_skip_frame(doc, vn, after)
				stack_len += 1
				continue descend
			}
			return true
		}
	}
	return false
}

@(private)
json_has_edited_duplicate_key :: proc(cx: ^Json_Compose_Cx, n: ^edit.Edit_Node) -> bool {
	if n.base == tape.NO_NODE {
		return false
	}
	obj := cx.doc.nodes[n.base]
	if obj.kind != .Object || obj.n <= 1 {
		return false
	}
	end := n.base + tape.Node_Index(obj.n)
	nk := tape.child_count(cx.doc, n.base, obj)
	if nk >= 0 && nk <= 64 {
		if object_keys_all_unique(cx.doc, n.base, end, nk) {
			return false
		}
	} else if nk > 64 {
		if n_distinct, p, lerr := tape.length(edit.base_reader(cx.ov), n.base, cx.allocator); lerr == nil && p == .Found {
			if n_distinct == nk {
				return false
			}
			if n.state == .Container_Delta {
				return true
			}
		}
		if has_dup, ok := object_has_edited_dup_large(cx, n, end, nk); ok {
			return has_dup
		}
	} else if n.state == .Container_Delta {
		count := 0
		for kn := n.base + 1; kn < end; kn = tape.node_after(cx.doc, kn + 1) {
			count += 1
		}
		if has_dup, ok := object_has_edited_dup_large(cx, n, end, count); ok {
			return has_dup
		}
	}
	for kn := n.base + 1; kn < end; kn = tape.node_after(cx.doc, kn + 1) {
		vn := kn + 1
		if vn >= end {
			break
		}
		is_ed := n.state == .Container_Delta
		if !is_ed {
			_, _, is_ed = edit.find_edited_child(cx.ov, vn)
		}
		if is_ed && key_has_duplicate(cx.doc, n.base, end, kn) {
			return true
		}
	}
	return false
}
