package markup

import "base:runtime"
import "stury:lib/core/tape"

// Shared `@attr` pair pool, raw pre-check, and decoded `Attr_KV` doc collector
// used by the XML and HTML writers and edit verifiers.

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

// Appends `(name, node)` to `(names, pairs)`, refusing duplicates already present in `pairs`.
attr_pair_push :: proc(
	names: ^[dynamic]u8,
	pairs: ^[dynamic]Attr_Pair,
	name: string,
	node: tape.Node_Index,
) -> (
	dup: bool,
	err: runtime.Allocator_Error,
) #no_bounds_check {
	for prev in pairs^ {
		if attr_pair_name(names^[:], prev) == name {
			return true, nil
		}
	}
	if u64(len(names^)) > u64(max(u32)) || u64(len(name)) > u64(max(u32)) {
		return false, .Out_Of_Memory
	}
	lo := len(names^)
	append(names, ..transmute([]u8)name) or_return
	if _, aerr := append(pairs, Attr_Pair{name_lo = u32(lo), name_n = u32(len(name)), node = node}); aerr != nil {
		(^runtime.Raw_Dynamic_Array)(names).len = lo
		return false, aerr
	}
	return false, nil
}

// Decoded attribute name/value pair owned by the caller's allocator.
Attr_KV :: struct {
	name, val: string,
}

// Collects all `.Attribute` facts of `node` as owned decoded `(name, val)` pairs.
// Uses `tape.alloc_exact` (safe against short-returning allocators); frees all partial entries and returns `nil` on allocator error.
collect_doc_attrs :: proc(
	doc: ^tape.Document,
	node: tape.Node_Index,
	buf: ^[dynamic]u8,
	alloc: runtime.Allocator,
) -> (
	out: [dynamic]Attr_KV,
	err: runtime.Allocator_Error,
) {
	clone_str :: proc(s: string, alloc: runtime.Allocator) -> (res: string, cerr: runtime.Allocator_Error) {
		if len(s) == 0 { return "", nil }
		b := tape.alloc_exact(len(s), 1, alloc) or_return
		copy(b, s)
		return string(b), nil
	}
	out.allocator = alloc
	facts := tape.facts_of(doc, node)
	has_attr := false
	for f in facts { if f.kind == .Attribute { has_attr = true; break } }
	if !has_attr { return out, nil }
	arr := make([dynamic]Attr_KV, 0, 4, alloc) or_return
	defer if err != nil {
		destroy_attr_kvs(&arr, alloc)
	}
	for f in facts {
		if f.kind != .Attribute { continue }
		nk, nv := tape.attribute(doc, f)
		k, kst := tape.decode_text_into(doc, nk, buf)
		if kst == .Out_Of_Memory { return nil, .Out_Of_Memory }
		if kst != .Ok { continue }
		ks := clone_str(k, alloc) or_return
		v, vst := tape.decode_text_into(doc, nv, buf)
		if vst == .Out_Of_Memory { delete(ks, alloc); return nil, .Out_Of_Memory }
		if vst != .Ok { delete(ks, alloc); continue }
		vs, vaerr := clone_str(v, alloc)
		if vaerr != nil { delete(ks, alloc); return nil, vaerr }
		if _, aerr := append(&arr, Attr_KV{ks, vs}); aerr != nil {
			delete(ks, alloc)
			delete(vs, alloc)
			return nil, aerr
		}
	}
	return arr, nil
}

destroy_attr_kvs :: proc(list: ^[dynamic]Attr_KV, alloc: runtime.Allocator) {
	for kv in list^ {
		delete(kv.name, alloc)
		delete(kv.val, alloc)
	}
	delete(list^)
	list^ = {}
}

less_attr :: proc(a, b: Attr_KV) -> bool {
	return a.name < b.name || (a.name == b.name && a.val < b.val)
}
