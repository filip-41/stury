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
	if text, tok := tape.node_text(doc, t, buf[:]); tok {
		cp, err := strings.clone(text, allocator)
		return cp, err == nil && (len(text) == 0 || len(cp) == len(text))
	}
	room := tape.text_room(doc, t)
	if room <= 0 { room = int(t.n) }
	tmp, err := make([]u8, room, allocator)
	if err != nil || len(tmp) < room { return "", false }
	text, tok := tape.node_text(doc, t, tmp)
	if !tok { delete(tmp, allocator); return "", false }
	if raw_data(text) == raw_data(tmp) && len(text) == len(tmp) { return text, true }
	cp, cerr := strings.clone(text, allocator)
	delete(tmp, allocator)
	return cp, cerr == nil && (len(text) == 0 || len(cp) == len(text))
}

@(private, require_results)
doc_node_string :: #force_inline proc(doc: ^tape.Document, at: tape.Node_Index, allocator: runtime.Allocator) -> (string, bool) {
	if at == tape.NO_NODE || uint(at) >= uint(len(doc.nodes)) { return "", false }
	return doc_token_string(doc, doc.nodes[at], allocator)
}

@(private, require_results)
doc_child_key_token :: proc(rd: tape.Reader, it: tape.Children, k: tape.Node_Index) -> (tape.Token, bool) {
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
	return cp, err == nil && (len(trimmed) == 0 || len(cp) == len(trimmed))
}

// Whether the elements of the array at `at` are pairwise different, and whether the answer is known: false for both
// when the comparison ran out of memory or budget.
@(private, require_results)
doc_array_unique :: proc(doc: ^tape.Document, at: tape.Node_Index, scratch: runtime.Allocator) -> (bool, bool) {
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
		h, herr := rules.value_hash(v, .Last, scratch)
		if herr != nil { return false, false }
		bucket, had := seen[h]
		if !had { bucket.allocator = scratch }
		for prev in bucket {
			eq, eerr := rules.value_equal(rules.Node_Ref{doc, prev}, v, .Last, scratch)
			if eerr != nil { return false, false }
			if eq { return false, true }
		}
		if _, aerr := append(&bucket, idx); aerr != nil {
			if !had { delete(bucket) }
			return false, false
		}
		if _, ierr := map_insert(&seen, h, bucket); ierr != nil {
			if !had { delete(bucket) }
			return false, false
		}
	}
	return true, true
}
