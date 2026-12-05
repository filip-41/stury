package docbuf

import "base:intrinsics"
import "base:runtime"
import "core:slice"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Shared `tape.Document` and `tape.Doc_Ext` assembly primitives (`lib/ops/{build,write,edit}`).
// Zero `core:os`, zero `context.temp_allocator`, `freestanding_wasm32`-clean.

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

// Doubles `buf` to hold at least `extra` more elements (minimum 64). Kept cold/out-of-line for hot append loops.
@(cold, require_results)
grow_for :: #force_no_inline proc(buf: ^[dynamic]$T, extra: int) -> runtime.Allocator_Error {
	if extra > max(int) - len(buf) {
		return .Out_Of_Memory
	}
	want := max(len(buf) + extra, 64)
	if cap(buf) <= max(int) / 2 {
		want = max(want, 2 * cap(buf))
	}
	return reserve(buf, want)
}

@(private = "file", require_results)
append_bytes :: #force_inline proc(dst: ^[dynamic]u8, raw: []u8) -> runtime.Allocator_Error {
	n, l := len(raw), len(dst)
	if intrinsics.expect(cap(dst) - l < n, false) {
		grow_for(dst, n) or_return
	}
	if n > 0 {
		intrinsics.mem_copy_non_overlapping(raw_data(dst^)[l:], raw_data(raw), n)
		(^runtime.Raw_Dynamic_Array)(dst).len = l + n
	}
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
	lo := u64(len(b.src))
	append_bytes(&b.src, transmute([]u8)text) or_return
	append(&b.nodes, tape.Node{lo = lo, n = u32(len(text)), kind = kind, role = role, spelling = spelling}) or_return
	return nil
}

@(require_results)
append_fact :: proc(b: ^Buffer, node: tape.Node_Index, kind: tape.Fact_Kind, raw: []u8, spelling: u16 = 0) -> runtime.Allocator_Error {
	lo := u64(len(b.src))
	append_bytes(&b.src, raw) or_return
	append(&b.facts, tape.Fact{node = node, lo = lo, n = u32(len(raw)), kind = kind, spelling = spelling}) or_return
	b.present += {kind}
	return nil
}

@(require_results)
append_style :: #force_inline proc(b: ^Buffer, node: tape.Node_Index, s: tape.Style) -> runtime.Allocator_Error {
	append(&b.facts, tape.Fact{node = node, lo = u64(len(b.src)), kind = .Style, value_at = u32(s)}) or_return
	b.present += {.Style}
	return nil
}

// Records a spanless `.Tag_Number` fact on `node`, spilling `.Wide` numbers into `b.wide_tags`.
@(require_results)
append_tag_number :: proc(b: ^Buffer, node: tape.Node_Index, num: spell.Number) -> runtime.Allocator_Error {
	at, marks := tape.tag_number_marks(num)
	if .Wide in marks {
		at = u32(len(b.wide_tags))
		append(&b.wide_tags, num) or_return
	}
	append(&b.facts, tape.Fact{node = node, lo = u64(len(b.src)), kind = .Tag_Number, value_at = at, marks = marks}) or_return
	b.present += {.Tag_Number}
	return nil
}

// Appends `name="val"` to `b.src` and records an `.Attribute` fact on `node`; returns `ok = false` if `len(name) > tape.ATTRIBUTE_NAME_MAX`.
@(require_results)
append_attribute :: proc(b: ^Buffer, node: tape.Node_Index, name: string, val: []u8) -> (ok: bool, err: runtime.Allocator_Error) {
	if u64(len(name)) > u64(tape.ATTRIBUTE_NAME_MAX) {
		return false, nil
	}
	nl, vl := len(name), len(val)
	if vl > max(int) - nl - 3 {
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
	append(&b.facts, f) or_return
	b.present += {.Attribute}
	return true, nil
}

// Closes container `open` up to `end_node` (defaults to `len(nodes)`), saturating its count and recording overflow in `counts`.
@(require_results)
close_container :: #force_inline proc(nodes: []tape.Node, counts: ^[dynamic]tape.Child_Count, open: tape.Node_Index, child_count: u32, end_node := tape.NO_NODE, preserve_flags := true) -> runtime.Allocator_Error {
	if intrinsics.expect(child_count >= u32(tape.MAX_CHILDREN), false) {
		if n, err := append(counts, tape.Child_Count{node = open, count = child_count}); err != nil {
			return err
		} else if n == 0 {
			return .Out_Of_Memory
		}
	}
	end := len(nodes) if end_node == tape.NO_NODE else int(end_node)
	node := &nodes[open]
	node.n = u32(end - int(open))
	if preserve_flags {
		node.spelling = (node.spelling & (tape.CONTAINER_STYLE | tape.CONTAINER_PARTIAL)) | u16(min(child_count, u32(tape.MAX_CHILDREN)))
	} else {
		node.spelling = u16(min(child_count, u32(tape.MAX_CHILDREN)))
	}
	return nil
}

// Sorts `counts` ascending by node index only when out of order.
sort_counts :: #force_inline proc(counts: []tape.Child_Count) {
	if intrinsics.expect(len(counts) > 1, false) {
		sort_counts_slow(counts)
	}
}

@(private = "file", cold)
sort_counts_slow :: #force_no_inline proc(counts: []tape.Child_Count) {
	for i in 1 ..< len(counts) {
		if counts[i].node < counts[i - 1].node {
			slice.sort_by(counts, proc(a, b: tape.Child_Count) -> bool { return a.node < b.node })
			break
		}
	}
}

// Finalizes `b` into an owning `tape.Document`, sorting saturated child counts and attaching wide tag numbers.
@(require_results)
finish :: proc(b: ^Buffer, format: ^tape.Format, flags: tape.Doc_Flags = {.Owns_Src}) -> (doc: tape.Document, err: runtime.Allocator_Error) {
	sort_counts(b.counts[:])
	ext: ^tape.Doc_Ext
	if len(b.wide_tags) > 0 {
		attach_wide_tags(b.wide_tags[:], &ext, b.allocator) or_return
	}
	out_src := take_slice(&b.src)
	delete(b.wide_tags)
	b.wide_tags = {}
	return {
		src        = out_src,
		nodes      = take_slice(&b.nodes),
		facts      = take_slice(&b.facts),
		counts     = take_slice(&b.counts),
		format     = format,
		ext        = ext,
		root_close = u64(len(out_src)),
		present    = b.present,
		flags      = flags,
		allocator  = b.allocator,
	}, nil
}

// Neutral `Format` callbacks for decoded UTF-8 byte spans and decimal numbers.
plain_same_text :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	return t.n == o.n && string(src[t.lo:][:t.n]) == string(other[o.lo:][:o.n])
}

plain_key_hash :: proc "contextless" (src: []u8, t: tape.Token) -> u32 {
	return tape.text_hash(src[t.lo:][:t.n])
}

strict_number :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	n, _ := spell.number_strict(src, t.lo, t.lo + u64(t.n))
	return n
}

extended_number :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	hi := t.lo + u64(t.n)
	if n, ok := spell.number_strict(src, t.lo, hi); ok {
		return n
	}
	switch string(src[t.lo:hi]) {
	case "NaN":                             return {bits = 0x7FF8_0000_0000_0000, kind = .Float}
	case "Inf", "+Inf", "Infinity", "+Infinity": return {bits = 0x7FF0_0000_0000_0000, kind = .Float}
	case "-Inf", "-Infinity":               return {bits = 0xFFF0_0000_0000_0000, kind = .Float}
	}
	return {kind = .Wide}
}
