package write

import "base:intrinsics"
import "base:runtime"
import "core:unicode/utf8"
import base_sort "stury:lib/base/sort"
import "stury:lib/core/tape"

// Object key sorting for `Tree` (`sort_keys`, CBOR `length_first`, and `no_dups`).

// Bytewise `a < b` eight bytes at a time, inline where `runtime.string_cmp` is a call per compare.
@(private = "file", require_results)
name_less :: #force_inline proc "contextless" (a, b: string) -> bool #no_bounds_check {
	n := min(len(a), len(b))
	i := 0
	for ; i + 8 <= n; i += 8 {
		x := intrinsics.unaligned_load((^u64be)(raw_data(a)[i:]))
		y := intrinsics.unaligned_load((^u64be)(raw_data(b)[i:]))
		if x != y {
			return x < y
		}
	}
	for ; i < n; i += 1 {
		if a[i] != b[i] {
			return a[i] < b[i]
		}
	}
	return len(a) < len(b)
}

@(private = "file", require_results)
utf16_sort_key :: #force_inline proc "contextless" (r: rune) -> u32 {
	if u32(r) < 0x10000 {
		return u32(r) << 16
	}
	cp := u32(r) - 0x10000
	return ((0xD800 + (cp >> 10)) << 16) | (0xDC00 + (cp & 0x3FF))
}

// RFC 8785 §3.2.3 UTF-16 code-unit order directly over UTF-8 key bytes without allocation.
@(require_results)
name_less_utf16 :: proc "contextless" (a, b: string) -> bool #no_bounds_check {
	n := min(len(a), len(b))
	i := 0
	for ; i + 8 <= n; i += 8 {
		x := intrinsics.unaligned_load((^u64be)(raw_data(a)[i:]))
		y := intrinsics.unaligned_load((^u64be)(raw_data(b)[i:]))
		if x != y {
			break
		}
	}
	for i < n && a[i] == b[i] {
		i += 1
	}
	if i == n {
		return len(a) < len(b)
	}
	// Rewind to the shared UTF-8 starter byte so multi-byte and surrogate boundaries align.
	for i > 0 && (a[i] & 0xC0) == 0x80 {
		i -= 1
	}
	ia, ib := i, i
	for ia < len(a) && ib < len(b) {
		ra, sa := utf8.decode_rune_in_string(a[ia:])
		rb, sb := utf8.decode_rune_in_string(b[ib:])
		ka, kb := utf16_sort_key(ra), utf16_sort_key(rb)
		if ka != kb {
			return ka < kb
		}
		ia += sa
		ib += sb
	}
	return len(a) - ia < len(b) - ib
}

// A member's place in a sort: the first eight bytes of its name, big-endian and zero-padded, decide most compares.
// While decoding into `w.key_buf` (`buf_n != 0`), `key` temporarily holds the offset in `w.key_buf`.
@(private = "file")
Rank :: struct {
	key:   u64,
	name:  string,
	at:    u32,
	buf_n: u32,
}

when size_of(int) == 8 {
	#assert(size_of(Rank) == 32)
}

@(private = "file")
name_prefix :: #force_inline proc "contextless" (s: string) -> u64 #no_bounds_check {
	if len(s) >= 8 {
		return u64(intrinsics.unaligned_load((^u64be)(raw_data(s))))
	}
	x: u64
	for i in 0 ..< len(s) {
		x |= u64(s[i]) << uint(56 - 8 * i)
	}
	return x
}

@(private = "file")
rank_less :: #force_inline proc "contextless" (a, b: Rank, $LENGTH_FIRST: bool, $UTF16: bool) -> bool {
	when LENGTH_FIRST {
		if len(a.name) != len(b.name) {
			return len(a.name) < len(b.name)
		}
	}
	when UTF16 {
		// Byte-prefix comparison matches UTF-16 order only while both prefixes are pure ASCII.
		if ((a.key | b.key) & 0x8080_8080_8080_8080) == 0 && a.key != b.key {
			return a.key < b.key
		}
		return name_less_utf16(a.name, b.name)
	} else {
		if a.key != b.key {
			return a.key < b.key
		}
		return name_less(a.name, b.name)
	}
}

@(private = "file")
sort_ranks :: #force_inline proc(order: []Rank, $LENGTH_FIRST: bool, $UTF16: bool) {
	base_sort.stable_by(order, proc(a, b: Rank) -> bool { return rank_less(a, b, LENGTH_FIRST, UTF16) })
}

// Collects and sorts object members of `f` into `w.pairs[f.pairs_lo:]`; sets `w.err` and halts walk on failure.
@(private, cold)
sort_members :: #force_no_inline proc(w: ^Tree, f: ^Frame) -> bool {
	when size_of(int) > size_of(u32) {
		if len(w.pairs) > int(max(u32)) {
			return halt_walk(w, .Out_Of_Memory)
		}
	}
	f.sorted, f.pairs_lo = true, u32(len(w.pairs))
	err: runtime.Allocator_Error
	if count := tape.child_count(w.doc, f.node, w.nodes[f.node]); count > 0 {
		if count > max(int) - int(f.pairs_lo) {
			return halt_walk(w, .Out_Of_Memory)
		}
		err = reserve(&w.pairs, int(f.pairs_lo) + count)
	}
	listed := false
	if err == nil && tree_tables(w) {
		c: tape.Children
		p: tape.Presence
		c, p, err = tape.children(w.reader, f.node, w.allocator, .Group)
		defer tape.destroy_children(&c)
		if err == nil && p == .Found && c.keys_n != 0 {
			listed = true
			for err == nil {
				key, value, q := tape.next_child(w.reader, &c, .Group)
				if q != .Found {
					break
				}
				_, err = append(&w.pairs, Pair{cell = tape.cell_key(w.reader, c), key = key, value = value})
			}
		}
	}
	if !listed && err == nil {
		for k := f.node + 1; err == nil && k < f.end; {
			value := tape.node_after(w.doc, k)
			_, err = append(&w.pairs, Pair{key = k, value = value})
			k = tape.node_after(w.doc, value)
		}
	}
	if err != nil {
		return halt_walk(w, err)
	}
	members := w.pairs[f.pairs_lo:]
	n := len(members)
	if n == 0 {
		return true
	}
	when size_of(int) > size_of(u32) {
		if n >= int(max(u32)) {
			return halt_walk(w, .Out_Of_Memory)
		}
	}
	order_inline: [64]Rank = ---
	order := order_inline[:n] if n <= len(order_inline) else nil
	if order == nil {
		if order, err = make([]Rank, n, w.allocator); err != nil || len(order) < n {
			if order != nil {
				delete(order, w.allocator)
			}
			return halt_walk(w, err if err != nil else .Out_Of_Memory)
		}
	}
	defer if n > len(order_inline) {
		delete(order, w.allocator)
	}
	clear(&w.key_buf)
	has_buffered := false
	for m, idx in members {
		s: string
		ok: bool
		if m.key == tape.NO_NODE {
			s, ok = text_of_token(w, m.cell)
		} else if w.nodes[m.key].kind > .Plain {
			order[idx] = {at = u32(idx)}
			continue
		} else {
			s, ok = text_of(w, m.key)
		}
		if !ok {
			return halt_walk(w, w.err if w.err != nil else Refused{m.key if m.key != tape.NO_NODE else f.node, .No_Spelling})
		}
		if in_scratch(w, s) {
			when size_of(int) > size_of(u32) {
				if len(s) > int(max(u32)) {
					return halt_walk(w, .Out_Of_Memory)
				}
			}
			lo := len(w.key_buf)
			if _, err = append(&w.key_buf, s); err != nil {
				return halt_walk(w, err)
			}
			order[idx] = {key = u64(lo), at = u32(idx), buf_n = u32(len(s))}
			has_buffered = true
		} else {
			order[idx] = {key = name_prefix(s), name = s, at = u32(idx)}
		}
	}
	if has_buffered {
		for &r in order {
			if r.buf_n != 0 {
				s := string(w.key_buf[r.key:][:r.buf_n])
				r.name = s
				r.key = name_prefix(s)
			}
		}
	}
	if w.length_first {
		sort_ranks(order, true, false)
	} else if w.utf16_sort {
		sort_ranks(order, false, true)
	} else {
		sort_ranks(order, false, false)
	}
	// Reorder `members` in place by following permutation cycles in `order[i].at`.
	for i in 0 ..< n {
		src := order[i].at
		if src == u32(i) || src == max(u32) {
			continue
		}
		saved := members[i]
		dst := i
		for {
			order[dst].at = max(u32)
			if src == u32(i) {
				members[dst] = saved
				break
			}
			members[dst] = members[src]
			dst = int(src)
			src = order[dst].at
		}
	}
	if w.no_dups {
		prev := -1
		for r, idx in order {
			m := members[idx]
			if m.key != tape.NO_NODE && w.nodes[m.key].kind > .Plain {
				continue
			}
			if prev >= 0 && r.key == order[prev].key && r.name == order[prev].name {
				return halt_walk(w, Refused{m.key if m.key != tape.NO_NODE else f.node, .No_Spelling})
			}
			prev = idx
		}
	}
	return true
}
