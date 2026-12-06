// Reachability counting, `$defs` naming, URI ref formatting, and canonical number output for `write.odin`.
package schema

import "base:runtime"
import "core:strconv"
import "core:strings"
import "stury:lib/ops/write"
import "stury:lib/schema/rules"

@(private = "file")
INLINE_COUNT :: 64

@(private)
DEFS :: "#/$defs/"

@(private = "file")
ID_PREFIX :: "https://schema.invalid/r"

@(private = "file")
Count_Item :: struct { node: rules.Node_Index, by_ref: bool }

@(private)
dynamic_reached :: proc(w: ^Schema_Writer, name: string) -> bool {
	for u, j in w.uses {
		target, has := w.d.nodes[j].dynamic_ref.?
		if u == 0 || !has { continue }
		for x in w.d.anchors { if x.node == target && x.name == name { return true } }
	}
	return false
}

@(private = "file", cold)
count_grow :: #force_no_inline proc(w: ^Schema_Writer, ptr: ^[^]Count_Item, slen, scap: ^int) -> bool {
	new_cap := scap^ * 2
	fresh, err := make([]Count_Item, new_cap, w.allocator)
	if err != nil || len(fresh) < new_cap { w.oom = true; return false }
	copy(fresh, ptr^[:slen^])
	if scap^ > INLINE_COUNT { free(ptr^, w.allocator) }
	ptr^ = raw_data(fresh)
	scap^ = new_cap
	return true
}

@(private = "file")
count_push :: proc(w: ^Schema_Writer, ptr: ^[^]Count_Item, slen, scap: ^int, node: rules.Node_Index, by_ref: bool) {
	if node == rules.NONE { return }
	if slen^ == scap^ && !count_grow(w, ptr, slen, scap) { return }
	ptr^[slen^] = Count_Item{node, by_ref}
	slen^ += 1
}

@(private)
count_uses :: proc(w: ^Schema_Writer, start: rules.Node_Index, start_by_ref: bool) {
	inline_buf: [INLINE_COUNT]Count_Item = ---
	stack_ptr: [^]Count_Item = &inline_buf[0]
	stack_len, stack_cap := 0, INLINE_COUNT
	defer if stack_cap > INLINE_COUNT { free(stack_ptr, w.allocator) }

	count_push(w, &stack_ptr, &stack_len, &stack_cap, start, start_by_ref)
	for stack_len > 0 && !w.oom {
		stack_len -= 1
		it := stack_ptr[stack_len]
		i := it.node
		prev := w.uses[i]
		seen := prev > 0
		next: u8 = 2 if it.by_ref || (seen && w.d.nodes[i].kinds != {}) || prev == 2 else 1
		w.uses[i] = next
		if prev != 2 && next == 2 {
			before := len(w.defs)
			if _, err := append(&w.defs, i); err != nil || len(w.defs) == before { w.oom = true; return }
		}
		if seen { continue }
		w.reached += 1
		n := &w.d.nodes[i]
		if n.integer_spelled { sw_refuse(w, "integer") }
		if n.dynamic_ref != nil { w.anchored = true }
		if n.unevaluated_items != nil { w.has_uneval_items = true }
		if !w.asserts && n.rules.assert_format && rules.format_of(n.rules.format) != .None { w.asserts = true }
		if dr, has := n.dynamic_ref.?; has { count_push(w, &stack_ptr, &stack_len, &stack_cap, dr, true) }
		if r, has := n.ref.?; has { count_push(w, &stack_ptr, &stack_len, &stack_cap, r, true) }
		for c in n.any_of { count_push(w, &stack_ptr, &stack_len, &stack_cap, c, false) }
		for c in n.all_of { count_push(w, &stack_ptr, &stack_len, &stack_cap, c, false) }
		for c in n.one_of { count_push(w, &stack_ptr, &stack_len, &stack_cap, c, false) }
		if id, has := n.not.?; has { count_push(w, &stack_ptr, &stack_len, &stack_cap, id, false) }
		if id, has := n.cond.test.?; has { count_push(w, &stack_ptr, &stack_len, &stack_cap, id, false) }
		if id, has := n.cond.then.?; has { count_push(w, &stack_ptr, &stack_len, &stack_cap, id, false) }
		if id, has := n.cond.other.?; has { count_push(w, &stack_ptr, &stack_len, &stack_cap, id, false) }
		if id, has := n.unevaluated_items.?; has { count_push(w, &stack_ptr, &stack_len, &stack_cap, id, false) }
		if id, has := n.unevaluated_properties.?; has { count_push(w, &stack_ptr, &stack_len, &stack_cap, id, false) }
		if n.array >= 0 {
			a := w.d.arrays[n.array]
			for c in a.prefix { count_push(w, &stack_ptr, &stack_len, &stack_cap, c, false) }
			count_push(w, &stack_ptr, &stack_len, &stack_cap, a.items, false)
			if c, has := a.contains.?; has { count_push(w, &stack_ptr, &stack_len, &stack_cap, c, false) }
		}
		if n.object >= 0 {
			o := w.d.objects[n.object]
			for m in o.members { count_push(w, &stack_ptr, &stack_len, &stack_cap, m.node, false) }
			for p in o.patterns { count_push(w, &stack_ptr, &stack_len, &stack_cap, p.node, false) }
			for x in o.dependents { if id, has := x.node.?; has { count_push(w, &stack_ptr, &stack_len, &stack_cap, id, false) } }
			count_push(w, &stack_ptr, &stack_len, &stack_cap, o.additional, false)
			count_push(w, &stack_ptr, &stack_len, &stack_cap, o.keys, false)
		}
	}
}

@(private = "file")
INLINE_TAKEN :: 16

@(private = "file")
keep_owned_name :: proc(w: ^Schema_Writer, owned: ^[dynamic]string, parts: ..string) -> (string, bool) {
	s, err := strings.concatenate(parts, w.allocator)
	if err != nil || len(s) == 0 { w.oom = true; return "", false }
	before := len(owned^)
	if _, aerr := append(owned, s); aerr != nil || len(owned^) == before { delete(s, w.allocator); w.oom = true; return "", false }
	return s, true
}

@(private = "file")
record_def_ref :: #force_inline proc(w: ^Schema_Writer, j: rules.Node_Index, name: string) -> bool {
	off := len(w.refs_buf)
	if _, err := append(&w.refs_buf, DEFS); err != nil { w.oom = true; return false }
	if _, err := append(&w.refs_buf, name); err != nil { w.oom = true; return false }
	w.ref_spans[j] = {u32(off), u32(len(w.refs_buf) - off)}
	return true
}

@(private)
name_defs :: proc(w: ^Schema_Writer) {
	if non_zero_reserve(&w.refs_buf, 24 * len(w.defs)) != nil || cap(w.refs_buf) < 24 * len(w.defs) { w.oom = true; return }
	owned_names: [dynamic]string
	owned_names.allocator = w.allocator
	defer {
		for s in owned_names { delete(s, w.allocator) }
		delete(owned_names)
	}
	ibuf: [24]u8 = ---
	if len(w.defs) <= INLINE_TAKEN {
		taken_inline: [INLINE_TAKEN]string = ---
		taken_n := 0
		has_name :: #force_inline proc "contextless" (buf: []string, s: string) -> bool {
			for prev in buf { if prev == s { return true } }
			return false
		}
		for j in w.defs {
			name := w.d.names[j] or_else ""
			if name == "" || !plain_name(name) || has_name(taken_inline[:taken_n], name) {
				cand, ok := keep_owned_name(w, &owned_names, "n", strconv.write_int(ibuf[:], i64(j), 10))
				if !ok { return }
				for has_name(taken_inline[:taken_n], cand) {
					cand, ok = keep_owned_name(w, &owned_names, cand, "_")
					if !ok { return }
				}
				name = cand
			}
			taken_inline[taken_n] = name
			taken_n += 1
			if !record_def_ref(w, j, name) { return }
		}
		return
	}
	taken, terr := make(map[string]bool, len(w.defs), w.allocator)
	if terr != nil { w.oom = true; return }
	defer delete(taken)
	for j in w.defs {
		name := w.d.names[j] or_else ""
		if name == "" || taken[name] || !plain_name(name) {
			cand, ok := keep_owned_name(w, &owned_names, "n", strconv.write_int(ibuf[:], i64(j), 10))
			if !ok { return }
			for taken[cand] {
				cand, ok = keep_owned_name(w, &owned_names, cand, "_")
				if !ok { return }
			}
			name = cand
		}
		before_taken := len(taken)
		taken[name] = true
		if len(taken) == before_taken { w.oom = true; return }
		if !record_def_ref(w, j, name) { return }
	}
}

// Allocation failure wins over a refusal and a refused keyword over a refused token. Past the depth cap the schema it was
// read from is valid, so the message says that the output nests too deep.
@(private)
write_failure :: proc(w: ^Schema_Writer, allocator: runtime.Allocator) -> Error {
	refusal, refused_token := w.tw.err.(write.Refused)
	switch {
	case w.oom || (w.tw.err != nil && !refused_token):
		return make_error(.No_Memory, w.keyword, "out of memory", allocator = allocator)
	case w.refused != "":
		return make_error(.Unsupported, w.refused, "unsupported schema feature", allocator = allocator)
	case refusal.why == .Malformed:
		return make_error(.Unsupported, w.keyword, "schema nests deeper than the writer allows", allocator = allocator)
	}
	return make_error(.Unsupported, w.keyword, "unsupported schema feature", allocator = allocator)
}

@(private = "file")
plain_name :: proc "contextless" (name: string) -> bool {
	for c in transmute([]u8)name {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '_' || c == '-' || c == '.') { return false }
	}
	return true
}

@(private)
id_of_buf :: proc(resource: rules.Node_Index, buf: ^[48]u8) -> string {
	copy(buf[:], ID_PREFIX)
	digits := strconv.write_int(buf[len(ID_PREFIX):], i64(resource), 10)
	return string(buf[:len(ID_PREFIX) + len(digits)])
}

@(private)
sw_put_joined :: proc(w: ^Schema_Writer, key: string, parts: ..string) {
	total := 0
	for p in parts { total += len(p) }
	if total <= 128 {
		buf: [128]u8 = ---
		n := 0
		for p in parts { copy(buf[n:], p); n += len(p) }
		sw_put(w, key, string(buf[:n]))
		return
	}
	strings.builder_reset(&w.num_buf)
	for p in parts {
		if _, err := strings.write_string(&w.num_buf, p); err != nil { w.oom = true; return }
	}
	sw_put(w, key, strings.to_string(w.num_buf))
}

@(private)
sw_put_ref :: proc(w: ^Schema_Writer, key: string, i: rules.Node_Index) {
	if !w.anchored {
		sw_put(w, key, "#" if i == w.d.root else sw_ref_text(w, i))
		return
	}
	id_buf: [48]u8 = ---
	id := id_of_buf(w.d.nodes[i].resource, &id_buf)
	if w.d.nodes[i].resource == i { sw_put(w, key, id); return }
	sw_put_joined(w, key, id, sw_ref_text(w, i))
}

@(private)
home_of :: proc "contextless" (w: ^Schema_Writer, j: rules.Node_Index) -> rules.Node_Index {
	return w.d.root if (!w.anchored || w.d.nodes[j].resource == j) else w.d.nodes[j].resource
}

// True when `rules.write_decimal(rules.decimal_of(s))` is guaranteed to spell `s` byte-for-byte.
@(private = "file")
is_canonical_decimal :: proc "contextless" (s: string) -> bool {
	if s == "0" { return true }
	i := 0
	if i < len(s) && s[i] == '-' { i += 1 }
	if i >= len(s) { return false }
	if s[i] == '0' {
		i += 1
		if i >= len(s) || s[i] != '.' { return false }
		i += 1
		zeros := 0
		for i < len(s) && s[i] == '0' { zeros += 1; i += 1 }
		if zeros > 20 || i >= len(s) { return false }
		for ; i < len(s); i += 1 {
			if s[i] < '0' || s[i] > '9' { return false }
		}
		return s[len(s) - 1] != '0'
	}
	if s[i] < '1' || s[i] > '9' { return false }
	start := i
	i += 1
	for i < len(s) && s[i] >= '0' && s[i] <= '9' { i += 1 }
	if i == len(s) { return i - start <= 20 }
	if s[i] != '.' { return false }
	i += 1
	if i >= len(s) { return false }
	for ; i < len(s); i += 1 {
		if s[i] < '0' || s[i] > '9' { return false }
	}
	return s[len(s) - 1] != '0'
}

@(private)
sw_put_number :: proc(w: ^Schema_Writer, name, text: string) {
	sw_key(w, name)
	if is_canonical_decimal(text) {
		tw_number(&w.tw, text)
		return
	}
	if rules.valid_decimal_text(text) {
		strings.builder_reset(&w.num_buf)
		rules.write_decimal(&w.num_buf, rules.decimal_of(text))
		tw_number(&w.tw, strings.to_string(w.num_buf))
		return
	}
	if strings.contains_any(text, "xX") {
		if n, ok := strconv.parse_i64_maybe_prefixed(text); ok { tw_int(&w.tw, n); return }
	}
	sw_refuse(w, name)
}
