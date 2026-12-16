package markup

import "base:runtime"
import "core:strings"
import base_sort "stury:lib/base/sort"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Shared `@attr` pair pools, raw pre-check, decoded attribute-list helpers, and child-pair
// collectors used by the XML and HTML writers and edit verifiers.

// An `@name` object member dematerialized as a markup attribute. `name_lo`/`name_n` index a shared byte pool.
Attr_Pair :: struct {
	name_lo: u32,
	name_n:  u32,
	node:    tape.Node_Index,
}

attr_pair_name :: #force_inline proc "contextless" (names: []u8, a: Attr_Pair) -> string #no_bounds_check {
	return string(names[a.name_lo:][:a.name_n])
}

// Fast raw pre-check: whether object `obj` might hold `@attr` members or (when `CHECK_MIXED`) a `#text` array.
// Held/partial documents and decode-spelled keys return true so callers fall back to a decoded scan.
obj_might_have_at_pairs :: #force_inline proc "contextless" (
	doc: ^tape.Document,
	obj: tape.Node_Index,
	$CHECK_MIXED: bool,
) -> bool #no_bounds_check {
	if .Held in doc.flags || doc.partial != nil {
		return true
	}
	end := tape.node_after(doc, obj)
	for k := obj + 1; k < end; {
		kn := doc.nodes[k]
		val := tape.node_after(doc, k)
		if tape.is_text_key(kn) {
			when CHECK_MIXED {
				if doc.nodes[val].kind == .Array {
					return true
				}
			}
		} else if kn.n > 0 {
			if (kn.kind != .String && kn.kind != .Plain) || kn.spelling & tape.SPELLING_DECODE != 0 {
				return true
			}
			if kn.lo < u64(len(doc.src)) {
				c := doc.src[kn.lo]
				if c == '@' {
					return true
				}
				when CHECK_MIXED {
					if c == '#' && doc.nodes[val].kind == .Array {
						return true
					}
				}
			}
		}
		k = tape.node_after(doc, val)
	}
	return false
}

// Appends `(name, node)` to `(names, pairs)`, refusing duplicates already present in `pairs[start:]`.
attr_pair_push :: proc(
	names: ^[dynamic]u8,
	pairs: ^[dynamic]Attr_Pair,
	start: int,
	name: string,
	node: tape.Node_Index,
) -> (
	dup: bool,
	err: runtime.Allocator_Error,
) #no_bounds_check {
	for prev in pairs^[start:] {
		if attr_pair_name(names^[:], prev) == name {
			return true, nil
		}
	}
	if u64(len(names^)) > u64(max(u32)) || u64(len(name)) > u64(max(u32)) {
		return false, .Out_Of_Memory
	}
	lo := len(names^)
	append(names, ..transmute([]u8)name) or_return
	append(pairs, Attr_Pair{name_lo = u32(lo), name_n = u32(len(name)), node = node}) or_return
	return false, nil
}

// Decoded attribute name/value pair owned by the caller's allocator.
Attr_KV :: struct {
	name, val: string,
}

// Collects all `.Attribute` facts of `node` as owned decoded `(name, val)` pairs.
collect_doc_attrs :: proc(
	doc: ^tape.Document,
	node: tape.Node_Index,
	buf: ^[dynamic]u8,
	alloc: runtime.Allocator,
) -> (
	out: [dynamic]Attr_KV,
	err: runtime.Allocator_Error,
) {
	out = make([dynamic]Attr_KV, 0, 4, alloc) or_return
	for f in tape.facts_of(doc, node) {
		if f.kind != .Attribute { continue }
		nk, nv := tape.attribute(doc, f)
		k, kst := tape.decode_text_into(doc, nk, buf)
		if kst == .Out_Of_Memory { return out, .Out_Of_Memory }
		if kst != .Ok { continue }
		ks := strings.clone(k, alloc) or_return
		v, vst := tape.decode_text_into(doc, nv, buf)
		if vst == .Out_Of_Memory { delete(ks, alloc); return out, .Out_Of_Memory }
		if vst != .Ok { delete(ks, alloc); continue }
		vs, vaerr := strings.clone(v, alloc)
		if vaerr != nil { delete(ks, alloc); return out, vaerr }
		if _, aerr := append(&out, Attr_KV{ks, vs}); aerr != nil {
			delete(ks, alloc)
			delete(vs, alloc)
			return out, aerr
		}
	}
	return out, nil
}

destroy_attr_kvs :: proc(list: ^[dynamic]Attr_KV, alloc: runtime.Allocator) {
	for kv in list^ {
		delete(kv.name, alloc)
		delete(kv.val, alloc)
	}
	delete(list^)
}

// Compares two attribute lists modulo ordering; when `allow_extra_xmlns` is true, extra `xmlns` / `xmlns:*`
// attributes in `got` (hoisted during `Base_Ref` moves) are ignored.
same_sorted_attrs :: proc(exp, got: []Attr_KV, allow_extra_xmlns := false) -> bool {
	less_attr :: proc(a, b: Attr_KV) -> bool {
		return a.name < b.name || (a.name == b.name && a.val < b.val)
	}
	base_sort.by(exp, less_attr)
	base_sort.by(got, less_attr)
	if !allow_extra_xmlns {
		if len(exp) != len(got) { return false }
		for a, i in exp {
			if a != got[i] { return false }
		}
		return true
	}
	ei := 0
	for b in got {
		if ei < len(exp) && exp[ei] == b {
			ei += 1
		} else if is_xmlns_attr(b.name) {
			continue
		} else {
			return false
		}
	}
	return ei == len(exp)
}

// Applies attribute `Fact_Override`s from an overlay edit node to an ordered attribute list (arena-allocated).
apply_attr_fact_edits :: proc(
	expected: ^[dynamic]Attr_KV,
	facts: []edit.Fact_Override,
	case_fold: bool,
	sc: runtime.Allocator,
) -> runtime.Allocator_Error {
	for f in facts {
		if f.kind != .Attribute { continue }
		idx := -1
		for it, i in expected^ {
			if (spell.ascii_eq_fold(it.name, f.attr) if case_fold else it.name == f.attr) {
				idx = i
				break
			}
		}
		if f.deleted || len(f.values) == 0 {
			if idx >= 0 { ordered_remove(expected, idx) }
		} else if idx >= 0 {
			expected^[idx].val = f.values[0]
		} else {
			aname := f.attr
			if case_fold {
				buf := make([]u8, len(f.attr), sc) or_return
				for c, ci in transmute([]u8)f.attr {
					buf[ci] = c | 0x20 if c - 'A' < 26 else c
				}
				aname = string(buf)
			}
			append(expected, Attr_KV{aname, f.values[0]}) or_return
		}
	}
	return nil
}

// Key/value node-index pair of a flat `.Object` container.
Child_Pair :: struct {
	k, v: tape.Node_Index,
}

collect_children_pairs :: proc(doc: ^tape.Document, c: tape.Node_Index, a: runtime.Allocator) -> (pairs: []Child_Pair, err: runtime.Allocator_Error) {
	if c == tape.NO_NODE || int(c) >= len(doc.nodes) || doc.nodes[c].kind != .Object {
		return nil, nil
	}
	out := make([dynamic]Child_Pair, 0, 8, a) or_return
	for k, end := c + 1, tape.node_after(doc, c); k < end; {
		v := tape.node_after(doc, k)
		if _, aerr := append(&out, Child_Pair{k, v}); aerr != nil {
			delete(out)
			return nil, aerr
		}
		k = tape.node_after(doc, v)
	}
	return out[:], nil
}
