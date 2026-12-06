package dsv

import "base:runtime"
import "core:slice"
import "core:strings"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Header discovery, column union, key hashing/lookup, and output column ordering for delimited writes.

// Minimum object header width that builds an open-addressing hash table for column lookup.
@(private)
HEADER_HASH_MIN :: 8

// The header of the table at `root` and whether its records are objects.
@(private, require_results)
table_header :: proc "contextless" (t: ^Table_Write, root: tape.Node_Index, single: bool) -> (h: Header, objects: bool) {
	w := t.w
	doc := w.doc
	h.node = tape.NO_NODE
	delimited_header :: proc "contextless" (root: tape.Node_Index, keys: []tape.Node) -> (Header, bool) {
		if len(keys) == 0 {
			return {node = tape.NO_NODE, delimited = true}, false
		}
		return {keys = keys, width = len(keys), node = root, delimited = true}, true
	}
	if single {
		if doc.nodes[root].kind == .Object {
			if keys, is_row := tape.row_table_keys(doc, root); is_row {
				return delimited_header(root, keys)
			}
			return {node = root}, true
		}
		return {node = tape.NO_NODE, width = 1, scalars = true}, false
	}
	if keys, is_table := tape.table_keys(doc, root); is_table {
		return delimited_header(root, keys)
	}
	if t.stream != nil && t.stream.known {
		return {node = root, width = len(t.stream.names)}, true
	}
	if doc.nodes[root].n == 1 {
		return h, !t.d.no_header
	}
	#partial switch doc.nodes[root + 1].kind {
	case .Object:
		return {node = root + 1}, true
	case .Array:
		return {node = tape.NO_NODE, width = tape.child_count(doc, root + 1, doc.nodes[root + 1])}, false
	}
	return {node = tape.NO_NODE, width = 1, scalars = true}, false
}

// Whether a headed delimited table may drop duplicate header columns under `.First` or `.Last`.
@(private = "file", require_results)
delimited_may_drop :: proc "contextless" (doc: ^tape.Document, h: Header) -> bool {
	if !h.delimited || h.node == tape.NO_NODE || doc.ext == nil {
		return false
	}
	ext, ok := &doc.ext.format.(tape.Tabular_Ext)
	if !ok || (ext.dups != .First && ext.dups != .Last) {
		return false
	}
	for tbl in ext.tables {
		if tbl.node <= h.node && h.node < tbl.node + tape.Node_Index(doc.nodes[tbl.node].n) {
			return !bool(tbl.unique_keys)
		}
	}
	return true
}

// Inserts `names` into open-addressing `slots` (power-of-two length > len(names), zero-initialized).
// Invariant: `len(slots)` is a power of two strictly greater than `len(names)`.
@(private)
slots_insert_strings :: proc "contextless" (slots: []u32, names: []string) #no_bounds_check {
	mask := u32(len(slots) - 1)
	for n, idx in names {
		i := tape.text_hash(transmute([]u8)n) & mask
		for slots[i] != 0 {
			i = (i + 1) & mask
		}
		slots[i] = u32(idx + 1)
	}
}

@(private = "file", require_results)
slots_grow :: proc(slots: ^[]u32, names: []string, allocator: runtime.Allocator) -> runtime.Allocator_Error {
	n := max(len(slots^) * 2, 32)
	for n < 2 * (len(names) + 1) {
		n *= 2
	}
	grown, err := make([]u32, n, allocator)
	if err = hook.took(err, raw_data(grown), n); err != nil {
		return err
	}
	delete(slots^, allocator)
	slots^ = grown
	slots_insert_strings(grown, names)
	return nil
}

// Finds `s` in `names`, probing `slots` when non-empty.
// Invariant: every non-zero `slots[i]` satisfies `1 <= slots[i] <= len(names)` and `len(slots)` is a power of two.
@(private, require_results)
find_in_strings :: #force_inline proc "contextless" (names: []string, slots: []u32, s: string) -> int #no_bounds_check {
	if len(slots) != 0 {
		mask := u32(len(slots) - 1)
		for i := tape.text_hash(transmute([]u8)s) & mask; slots[i] != 0; i = (i + 1) & mask {
			idx := int(slots[i]) - 1
			if names[idx] == s {
				return idx
			}
		}
		return -1
	}
	for n, idx in names {
		if n == s {
			return idx
		}
	}
	return -1
}

// Lists the key of each column of header `h`, for records that are objects the union of their keys in the order they
// come, and under `sort_keys` or duplicate-header drops, the kept columns in output order in `t.order`. False with
// `w.err` set when memory is refused.
@(private)
header_columns :: #force_no_inline proc(t: ^Table_Write, h: ^Header, root: tape.Node_Index, single, sort_keys: bool) -> bool {
	w := t.w
	err: runtime.Allocator_Error
	if !h.delimited && !key_union(t, h, root, single) {
		return false
	}
	may_drop := delimited_may_drop(w.doc, h^)
	kept := h.width
	if may_drop {
		kept = 0
		for j in 0 ..< h.width {
			kept += int(!tape.column_dropped(w.doc, h.keys, j, h.width))
		}
	}
	if !sort_keys {
		if kept == h.width {
			return true
		}
		t.order, err = make([]int, kept, w.allocator)
		if err = hook.took(err, raw_data(t.order), kept); err != nil {
			w.err = err
			return false
		}
		k := 0
		for j in 0 ..< h.width {
			if !tape.column_dropped(w.doc, h.keys, j, h.width) {
				t.order[k] = j
				k += 1
			}
		}
		return true
	}
	Named :: struct {
		name:   string,
		column: int,
		owned:  bool,
	}
	named: []Named
	named, err = make([]Named, kept, w.allocator)
	if err = hook.took(err, raw_data(named), kept); err != nil {
		w.err = err
		return false
	}
	defer {
		for n in named {
			if n.owned {
				delete(n.name, w.allocator)
			}
		}
		delete(named, w.allocator)
	}
	if !h.delimited {
		for &n, j in named {
			n = {name = t.col_names[j], column = j}
		}
	} else {
		k := 0
		for j in 0 ..< h.width {
			if may_drop && tape.column_dropped(w.doc, h.keys, j, h.width) {
				continue
			}
			s := key_text(t, h^, j, h.node) or_return
			if write.in_scratch(w, s) {
				if named[k].name, err = strings.clone(s, w.allocator); err != nil {
					w.err = err
					return false
				}
				named[k].owned = true
			} else {
				named[k].name = s
			}
			named[k].column = j
			k += 1
		}
	}
	slice.stable_sort_by(named, proc(a, b: Named) -> bool { return a.name < b.name })
	t.order, err = make([]int, kept, w.allocator)
	if err = hook.took(err, raw_data(t.order), kept); err != nil {
		w.err = err
		return false
	}
	for n, k in named {
		t.order[k] = n.column
	}
	if !h.delimited && h.width > 0 {
		reordered: []string
		reordered, err = make([]string, h.width, w.allocator)
		if err = hook.took(err, raw_data(reordered), h.width); err != nil {
			w.err = err
			return false
		}
		for n, k in named {
			reordered[k] = t.col_names[n.column]
		}
		copy(t.col_names[:], reordered)
		delete(reordered, w.allocator)
		if len(t.col_slots) != 0 {
			slice.zero(t.col_slots)
			slots_insert_strings(t.col_slots, t.col_names[:])
		}
	}
	return true
}

// Cold path of `key_union`: decodes key `k` and appends it to `keys`/`names`/`slots` when not already present.
@(private = "file")
key_union_add :: #force_no_inline proc(w: ^write.Tree, keys: ^[dynamic]tape.Node_Index, names, owned: ^[dynamic]string, slots: ^[]u32, k: tape.Node_Index, j: int) -> bool {
	s, tok_ok := write.text_of(w, k)
	if !tok_ok {
		if w.err == nil {
			w.err = write.Refused{k, .No_Spelling}
		}
		return false
	}
	if j < len(names^) && names^[j] == s || find_in_strings(names^[:], slots^, s) >= 0 {
		return true
	}
	err: runtime.Allocator_Error
	name := s
	if write.in_scratch(w, s) {
		if name, err = strings.clone(s, w.allocator); err != nil {
			w.err = err
			return false
		}
		if _, err = append(owned, name); err != nil {
			delete(name, w.allocator)
			w.err = err
			return false
		}
	}
	if _, err = append(names, name); err != nil {
		w.err = err
		return false
	}
	if _, err = append(keys, k); err != nil {
		w.err = err
		return false
	}
	if len(slots^) != 0 {
		if 2 * len(names^) > len(slots^) {
			err = slots_grow(slots, names^[:], w.allocator)
		} else {
			mask := u32(len(slots^) - 1)
			idx := tape.text_hash(transmute([]u8)name) & mask
			for slots^[idx] != 0 {
				idx = (idx + 1) & mask
			}
			slots^[idx] = u32(len(names^))
		}
	} else if len(names^) > HEADER_HASH_MIN {
		err = slots_grow(slots, names^[:], w.allocator)
	}
	if err != nil {
		w.err = err
		return false
	}
	return true
}

// Lists in `keys_at` the first key of each text of the keys of the records of the table at `root`, `root` itself when
// `single`, in the order they come, and sets the width of `h` to their count.
@(private = "file")
key_union :: #force_no_inline proc(t: ^Table_Write, h: ^Header, root: tape.Node_Index, single: bool) -> (ok: bool) {
	w := t.w
	doc := w.doc
	keys := make([dynamic]tape.Node_Index, w.allocator)
	names := make([dynamic]string, w.allocator)
	owned := make([dynamic]string, w.allocator)
	slots: []u32
	defer if !ok {
		for s in owned {
			delete(s, w.allocator)
		}
		delete(owned)
		delete(names)
		delete(slots, w.allocator)
		delete(keys)
	}
	first := root if single else root + 1
	end := tape.node_after(doc, root)
	if t.stream != nil {
		// A stream's header is its first row's keys.
		end = tape.node_after(doc, first)
	}
	for at := first; at < end; at = tape.node_after(doc, at) {
		record := doc.nodes[at]
		if record.kind != .Object {
			continue
		}
		record_end := at + tape.Node_Index(record.n)
		j := 0
		for k := at + 1; k < record_end; k, j = tape.node_after(doc, k + 1), j + 1 {
			if doc.nodes[k].kind > .Plain {
				return table_refuse(w, k, .No_Spelling)
			}
			if j < len(keys) && same_key(doc, k, keys[j]) {
				continue
			}
			if !key_union_add(w, &keys, &names, &owned, &slots, k, j) {
				return false
			}
		}
	}
	t.keys_at, t.col_names, t.owned_names, t.col_slots, h.width = keys, names, owned, slots, len(keys)
	return true
}

// Whether string/plain keys `a` and `b` of `doc` are spelled with the same bytes and no escape, so they have one text.
// Invariant: `a` and `b` are valid indices in `doc.nodes`, and when `.Held not_in doc.flags` their spans lie in `doc.src`.
@(private = "file")
same_key :: #force_inline proc "contextless" (doc: ^tape.Document, a, b: tape.Node_Index) -> bool #no_bounds_check {
	#assert(u8(tape.Kind.Plain) - u8(tape.Kind.String) == 1)
	x, y := doc.nodes[a], doc.nodes[b]
	return x.n == y.n && (x.spelling | y.spelling) & tape.SPELLING_DECODE == 0 && u8(x.kind) - u8(tape.Kind.String) <= 1 && u8(y.kind) - u8(tape.Kind.String) <= 1 && .Held not_in doc.flags && string(doc.src[x.lo:][:x.n]) == string(doc.src[y.lo:][:y.n])
}

// Whether string/plain key `k` of `doc` matches column `j` of the header with no escape.
// Invariant: `k` is a valid index in `doc.nodes`, `0 <= j < len(header)`, and when `t.whole` `k`'s span lies in `doc.src`.
@(private)
same_header_key :: #force_inline proc "contextless" (t: ^Table_Write, doc: ^tape.Document, k: tape.Node_Index, j: int) -> bool #no_bounds_check {
	#assert(u8(tape.Kind.Plain) - u8(tape.Kind.String) == 1)
	if t.stream != nil && t.stream.known {
		x := doc.nodes[k]
		return x.spelling & tape.SPELLING_DECODE == 0 && u8(x.kind) - u8(tape.Kind.String) <= 1 && t.whole && string(doc.src[x.lo:][:x.n]) == t.stream.names[j]
	}
	return same_key(doc, k, t.keys_at[j])
}

// The text of the key of column `j` of header `h`.
@(private = "file", require_results)
column_text :: proc(t: ^Table_Write, h: Header, j: int) -> (string, bool) {
	if t.stream != nil && t.stream.known {
		return t.stream.names[j], true
	}
	if h.delimited {
		return write.text_of_token(t.w, h.keys[j])
	}
	return write.text_of(t.w, t.keys_at[j])
}

// The text of column `j` of header `h`, setting `Refused{at, .No_Spelling}` when the key has no text.
@(private, require_results)
key_text :: proc(t: ^Table_Write, h: Header, j: int, at: tape.Node_Index) -> (string, bool) {
	s, ok := column_text(t, h, j)
	if !ok && t.w.err == nil {
		t.w.err = write.Refused{at, .No_Spelling}
	}
	return s, ok
}
