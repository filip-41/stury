// Reads of schema text and numbers out of a `tape.Document`, whatever its format.
package schema

import "base:runtime"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

// The decoded text of string token `t`, in `allocator`. False for another kind of token or when the copy fails.
@(private, require_results)
doc_token_string :: proc(doc: ^tape.Document, t: tape.Token, allocator: runtime.Allocator) -> (string, bool) {
	if t.kind != .String && t.kind != .Plain && t.role != .Key { return "", false }
	buf: [256]u8 = ---
	decoded, mem_buf, st := tape.decode_text(doc, t, buf[:], allocator)
	if st != .Ok { return "", false }
	if mem_buf == nil {
		cp, err := strings.clone(decoded, allocator)
		if err != nil || (len(decoded) > 0 && len(cp) < len(decoded)) {
			delete(cp, allocator)
			return "", false
		}
		return cp, true
	}
	s, owned, ok := rules.own_decoded_bytes(decoded, mem_buf, allocator)
	if !ok { return "", false }
	if !owned { return "", true }
	return s, true
}

@(private, require_results)
doc_node_string :: #force_inline proc(doc: ^tape.Document, at: tape.Node_Index, allocator: runtime.Allocator) -> (string, bool) {
	if at == tape.NO_NODE || uint(at) >= uint(len(doc.nodes)) { return "", false }
	return doc_token_string(doc, doc.nodes[at], allocator)
}

@(private, require_results)
doc_child_key_token :: #force_inline proc(rd: tape.Reader, it: tape.Children, k: tape.Node_Index) -> (tape.Token, bool) {
	if k == tape.NO_NODE && it.keys_n != 0 { return tape.cell_key(rd, it), true }
	if k == tape.NO_NODE || uint(k) >= uint(len(rd.doc.nodes)) { return {}, false }
	return rd.doc.nodes[k], true
}

@(private, require_results)
doc_child_key_string :: proc(rd: tape.Reader, it: tape.Children, k: tape.Node_Index, allocator: runtime.Allocator) -> (string, bool) {
	t, ok := doc_child_key_token(rd, it, k)
	if !ok { return "", false }
	return doc_token_string(rd.doc, t, allocator)
}

@(private, require_results)
doc_node_number_text :: proc(doc: ^tape.Document, at: tape.Node_Index, allocator: runtime.Allocator) -> (string, bool) {
	if at == tape.NO_NODE || uint(at) >= uint(len(doc.nodes)) || doc.nodes[at].kind != .Number { return "", false }
	buf: [128]u8 = ---
	raw_txt, owned, tok := rules.value_number_text(rules.Node_Ref{doc, at}, buf[:], allocator)
	if !tok { return "", false }
	trimmed := raw_txt[1:] if len(raw_txt) > 0 && raw_txt[0] == '+' else raw_txt
	cp, err := strings.clone(trimmed, allocator)
	if owned { delete(raw_txt, allocator) }
	if err != nil || (len(trimmed) > 0 && len(cp) < len(trimmed)) {
		delete(cp, allocator)
		return "", false
	}
	return cp, true
}

// Probes `index` for `key` under precomputed hash `h`. When `add && !exists`, inserts `item` without rehashing.
@(private, require_results)
hash_bucket_step :: proc(
	index: ^map[u64][dynamic]$T,
	h: u64,
	key: rules.Value,
	item: T,
	dups: tape.Duplicates,
	scratch: runtime.Allocator,
	add: bool,
	doc: ^tape.Document = nil,
) -> (exists, ok: bool) {
	to_val :: #force_inline proc "contextless" (x: T, d: ^tape.Document) -> rules.Value {
		when T == rules.Value {
			return x
		} else {
			return rules.Node_Ref{d, x}
		}
	}
	bucket, had := index^[h]
	for prev in bucket {
		eq, eerr := rules.value_equal(to_val(prev, doc), key, dups, scratch)
		if eerr != nil { return false, false }
		if eq { return true, true }
	}
	if !add { return false, true }
	if !had { bucket.allocator = scratch }
	if _, aerr := append(&bucket, item); aerr != nil {
		if !had { delete(bucket) }
		return false, false
	}
	if _, ierr := map_insert(index, h, bucket); ierr != nil {
		if !had { delete(bucket) }
		return false, false
	}
	return false, true
}

// Whether the elements of the array at `at` are pairwise different, and whether the answer is known: false for both
// when the comparison ran out of memory or budget.
@(private, require_results)
doc_array_unique :: proc(doc: ^tape.Document, at: tape.Node_Index, dups: tape.Duplicates, scratch: runtime.Allocator) -> (bool, bool) {
	r := tape.Reader{doc = doc}
	it, p, err := tape.children(r, at, scratch)
	if err != nil { return false, false }
	defer tape.destroy_children(&it)
	if p == .Not_Loaded { return false, false }
	if p != .Found { return true, true }
	seen, serr := make(map[u64][dynamic]tape.Node_Index, 8, scratch)
	if serr != nil { return false, false }
	defer {
		for _, bucket in seen { delete(bucket) }
		delete(seen)
	}
	for {
		_, idx, cp := tape.next_child(r, &it)
		if cp == .Not_Loaded { return false, false }
		if cp != .Found { break }
		v := rules.Node_Ref{doc, idx}
		h, herr := rules.value_hash(v, dups, scratch)
		if herr != nil { return false, false }
		exists, ok := hash_bucket_step(&seen, h, v, idx, dups, scratch, true, doc)
		if !ok { return false, false }
		if exists { return false, true }
	}
	return true, true
}
