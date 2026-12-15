package docbuf

import "base:intrinsics"
import "base:runtime"
import base_sort "stury:lib/base/sort"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Shared `tape.Document` and `tape.Doc_Ext` assembly primitives.

// Dynamic accumulator for assembling a standalone owned `tape.Document`.
Buffer :: struct {
	src:       [dynamic]u8,
	nodes:     [dynamic]tape.Node,
	facts:     [dynamic]tape.Fact,
	counts:    [dynamic]tape.Child_Count,
	wide_tags: [dynamic]spell.Number,
	present:   tape.Facts,
	allocator: runtime.Allocator,
}

@(require_results)
init :: proc(b: ^Buffer, src_cap, nodes_cap, facts_cap, counts_cap: int, allocator: runtime.Allocator) -> (err: runtime.Allocator_Error) {
	b^ = {allocator = allocator}
	b.wide_tags.allocator = allocator
	defer if err != nil {
		destroy(b)
	}
	b.src = make([dynamic]u8, 0, src_cap, allocator) or_return
	b.nodes = make([dynamic]tape.Node, 0, nodes_cap, allocator) or_return
	b.facts = make([dynamic]tape.Fact, 0, facts_cap, allocator) or_return
	b.counts = make([dynamic]tape.Child_Count, 0, counts_cap, allocator) or_return
	if cap(b.src) < src_cap || cap(b.nodes) < nodes_cap || cap(b.facts) < facts_cap || cap(b.counts) < counts_cap {
		return .Out_Of_Memory
	}
	return nil
}

destroy :: proc(b: ^Buffer) {
	delete(b.src)
	delete(b.nodes)
	delete(b.facts)
	delete(b.counts)
	delete(b.wide_tags)
	b^ = {}
}

// Doubles `buf` to hold at least `extra` more elements (minimum 64) without zeroing the tail. Kept cold/out-of-line for hot append loops.
// No-op when `extra` already fits in the spare capacity: the doubling below must never run
// for a buffer that has room, or repeated calls would grow capacity exponentially.
@(cold, require_results)
grow_for :: #force_no_inline proc(buf: ^[dynamic]$T, extra: int) -> runtime.Allocator_Error {
	if extra <= 0 {
		return nil
	}
	if cap(buf^) - len(buf^) >= extra {
		return nil
	}
	if extra > max(int) - len(buf) {
		return .Out_Of_Memory
	}
	want := max(len(buf) + extra, 64)
	if cap(buf) <= max(int) / 2 {
		want = max(want, 2 * cap(buf))
	}
	non_zero_reserve(buf, want) or_return
	if cap(buf^) < want || raw_data(buf^) == nil {
		return .Out_Of_Memory
	}
	return nil
}

// Appends `elem` to `arr`, using `grow_for` on the cold growth path (safe under `nil_allocator`).
@(private, require_results)
push :: #force_inline proc(arr: ^[dynamic]$T, elem: T) -> runtime.Allocator_Error {
	l := len(arr^)
	if intrinsics.expect(l == cap(arr^), false) {
		grow_for(arr, 1) or_return
	}
	raw_data(arr^)[l] = elem
	(^runtime.Raw_Dynamic_Array)(arr).len = l + 1
	return nil
}

// Non-aliasing copy of `raw` (at most `max(u32)` bytes) onto `dst`; `grow_for` guarantees `cap(dst) - l >= len(raw)`.
@(private = "file", require_results)
append_bytes :: #force_inline proc(dst: ^[dynamic]u8, raw: []u8) -> runtime.Allocator_Error {
	n := len(raw)
	if n == 0 {
		return nil
	}
	if u64(n) > u64(max(u32)) {
		return .Out_Of_Memory
	}
	l := len(dst)
	if intrinsics.expect(cap(dst) - l < n, false) {
		grow_for(dst, n) or_return
	}
	intrinsics.mem_copy_non_overlapping(raw_data(dst^)[l:], raw_data(raw), n)
	(^runtime.Raw_Dynamic_Array)(dst).len = l + n
	return nil
}

// Transfers ownership of a non-empty dynamic array's backing slice and zeroes `arr^`, or deletes and returns `nil`.
take_slice :: proc(arr: ^[dynamic]$T) -> []T {
	if len(arr^) == 0 {
		delete(arr^)
		arr^ = {}
		return nil
	}
	out := arr[:]
	arr^ = {}
	return out
}

@(require_results)
append_text_node :: proc(b: ^Buffer, text: string, kind: tape.Kind, role: tape.Role, spelling: u16 = 0) -> runtime.Allocator_Error {
	lo := len(b.src)
	append_bytes(&b.src, transmute([]u8)text) or_return
	if err := push(&b.nodes, tape.Node{lo = u64(lo), n = u32(len(text)), kind = kind, role = role, spelling = spelling}); err != nil {
		(^runtime.Raw_Dynamic_Array)(&b.src).len = lo
		return err
	}
	return nil
}

@(require_results)
append_fact :: proc(b: ^Buffer, node: tape.Node_Index, kind: tape.Fact_Kind, raw: []u8, spelling: u16 = 0) -> runtime.Allocator_Error {
	lo := len(b.src)
	append_bytes(&b.src, raw) or_return
	if err := push(&b.facts, tape.Fact{node = node, lo = u64(lo), n = u32(len(raw)), kind = kind, spelling = spelling}); err != nil {
		(^runtime.Raw_Dynamic_Array)(&b.src).len = lo
		return err
	}
	b.present += {kind}
	return nil
}

@(require_results)
append_style :: #force_inline proc(b: ^Buffer, node: tape.Node_Index, s: tape.Style) -> runtime.Allocator_Error {
	push(&b.facts, tape.Fact{node = node, lo = u64(len(b.src)), kind = .Style, value_at = u32(s)}) or_return
	b.present += {.Style}
	return nil
}

// Records a spanless `.Tag_Number` fact on `node`, spilling `.Wide` numbers into `b.wide_tags`.
@(require_results)
append_tag_number :: proc(b: ^Buffer, node: tape.Node_Index, num: spell.Number) -> runtime.Allocator_Error {
	at, marks := tape.tag_number_marks(num)
	if .Wide in marks {
		if u64(len(b.wide_tags)) >= u64(max(u32)) {
			return .Out_Of_Memory
		}
		at = u32(len(b.wide_tags))
		push(&b.wide_tags, num) or_return
	}
	if err := push(&b.facts, tape.Fact{node = node, lo = u64(len(b.src)), kind = .Tag_Number, value_at = at, marks = marks}); err != nil {
		if .Wide in marks {
			pop(&b.wide_tags)
		}
		return err
	}
	b.present += {.Tag_Number}
	return nil
}

// Appends `name="val"` to `b.src` (`name`/`val` must not alias `b.src`) and records an `.Attribute` fact on `node`;
// returns `ok = false` if `len(name) > tape.ATTRIBUTE_NAME_MAX`.
@(require_results)
append_attribute :: proc(b: ^Buffer, node: tape.Node_Index, name: string, val: []u8) -> (ok: bool, err: runtime.Allocator_Error) {
	if u64(len(name)) > u64(tape.ATTRIBUTE_NAME_MAX) {
		return false, nil
	}
	nl, vl := len(name), len(val)
	if u64(vl) > min(u64(max(int)), u64(max(u32))) - u64(nl) - 3 {
		return false, .Out_Of_Memory
	}
	l, need := len(b.src), nl + vl + 3
	if intrinsics.expect(cap(b.src) - l < need, false) {
		grow_for(&b.src, need) or_return
	}
	dst := raw_data(b.src)[l:]
	if nl > 0 {
		intrinsics.mem_copy_non_overlapping(dst, raw_data(name), nl)
	}
	dst[nl] = '='
	dst[nl + 1] = '"'
	if vl > 0 {
		intrinsics.mem_copy_non_overlapping(dst[nl + 2:], raw_data(val), vl)
	}
	dst[nl + 2 + vl] = '"'
	(^runtime.Raw_Dynamic_Array)(&b.src).len = l + need
	f, _ := tape.attribute_fact(node, u64(l), u32(nl), u64(l + need))
	if ferr := push(&b.facts, f); ferr != nil {
		(^runtime.Raw_Dynamic_Array)(&b.src).len = l
		return false, ferr
	}
	b.present += {.Attribute}
	return true, nil
}

// Closes container `open` at `len(nodes)`, saturating its count and recording overflow in `counts`.
@(require_results)
close_container :: #force_inline proc(nodes: []tape.Node, counts: ^[dynamic]tape.Child_Count, open: tape.Node_Index, child_count: u32, preserve_flags := true) -> runtime.Allocator_Error {
	if intrinsics.expect(child_count >= u32(tape.MAX_CHILDREN), false) {
		push(counts, tape.Child_Count{node = open, count = child_count}) or_return
	}
	node := &nodes[open]
	node.n = u32(len(nodes) - int(open))
	count := u16(min(child_count, u32(tape.MAX_CHILDREN)))
	node.spelling = (node.spelling & (tape.CONTAINER_STYLE | tape.CONTAINER_PARTIAL) | count) if preserve_flags else count
	return nil
}

// Sorts `counts` ascending by node index only when out of order.
sort_counts :: #force_inline proc(counts: []tape.Child_Count) {
	if intrinsics.expect(len(counts) > 1, false) {
		sort_by_node(counts)
	}
}

@(private, cold)
sort_by_node :: #force_no_inline proc(xs: []$T) {
	for i in 1 ..< len(xs) {
		if xs[i].node < xs[i - 1].node {
			base_sort.by(xs, proc(a, b: T) -> bool { return a.node < b.node })
			break
		}
	}
}

// Finalizes `b` into an owning `tape.Document`, sorting saturated child counts and facts and attaching wide tag numbers.
@(require_results)
finish :: proc(b: ^Buffer, format: ^tape.Format, flags: tape.Doc_Flags = {.Owns_Src}) -> (doc: tape.Document, err: runtime.Allocator_Error) {
	sort_counts(b.counts[:])
	if len(b.facts) > 1 {
		sort_facts(b.facts[:])
	}
	ext: ^tape.Doc_Ext
	if len(b.wide_tags) > 0 {
		ext = tape.ext_make({tag_numbers = b.wide_tags[:]}, b.allocator) or_return
	}
	out_src := take_slice(&b.src)
	present, allocator := b.present, b.allocator
	delete(b.wide_tags)
	doc = {
		src        = out_src,
		nodes      = take_slice(&b.nodes),
		facts      = take_slice(&b.facts),
		counts     = take_slice(&b.counts),
		format     = format,
		ext        = ext,
		root_close = u64(len(out_src)),
		present    = present,
		flags      = flags,
		allocator  = allocator,
	}
	b^ = {}
	return doc, nil
}

// Neutral `Format` callbacks for decoded UTF-8 byte spans and decimal numbers.
plain_same_text :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	return t.n == o.n && string(src[t.lo:][:t.n]) == string(other[o.lo:][:o.n])
}

plain_key_hash :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 {
	return tape.text_hash(src[t.lo:][:t.n], seed)
}

strict_number :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	n, _ := spell.number_strict(src, t.lo, t.lo + u64(t.n))
	return n
}

extended_number :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
		return {kind = .Wide}
	}
	hi := t.lo + u64(t.n)
	if n, ok := spell.number_strict(src, t.lo, hi); ok {
		return n
	}
	switch string(src[t.lo:hi]) {
	case "NaN":                                  return {bits = 0x7FF8_0000_0000_0000, kind = .Float}
	case "Inf", "+Inf", "Infinity", "+Infinity": return {bits = 0x7FF0_0000_0000_0000, kind = .Float}
	case "-Inf", "-Infinity":                    return {bits = 0xFFF0_0000_0000_0000, kind = .Float}
	}
	return {kind = .Wide}
}
