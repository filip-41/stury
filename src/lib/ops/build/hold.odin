package build

import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// A scan of a text in pieces copies the bytes it keeps out of each window when the window ends. The caller may drop a
// window once the walk is past it, and the document reads the copied bytes as `.Held`. Tokens arrive in text order, so
// the nodes, facts, coming key, and header a window added are those from offset `Scanner.hold_from` on.

// Copies out of window `text` (indexed by the text's offsets) the authored span of each key and scalar node, each fact,
// the coming key, and the delimited header that the walk produced since the last hold. `regs` are the hook's registers
// at the window's end.
@(private, require_results)
scanner_hold :: proc(h: ^Scanner, regs: hook.Regs, text: []u8) -> runtime.Allocator_Error {
	h.flags += {.Holds}
	if h.scattered {
		return hold_whole(h, text)
	}
	nodes := h.b.doc.nodes[:builder_cursor(&h.b, regs)]
	facts := h.b.doc.facts
	k, j := len(nodes), len(facts)
	for k > 0 && (nodes[k - 1].lo >= h.hold_from || hold_named(h, nodes[k - 1])) {
		k -= 1
	}
	for j > 0 && facts[j - 1].lo >= h.hold_from {
		j -= 1
	}
	want_key := h.has_key && h.key.lo >= h.hold_from && !hold_named(h, h.key)
	want_head := h.head[1] > h.head[0] && h.head[0] >= h.hold_from
	for {
		t, is_head, ok := hold_next(h, nodes, facts, &k, &j, &want_key, &want_head)
		if !ok {
			break
		}
		if t.lo < h.hold_from {
			continue
		}
		if is_head {
			// The head's bytes are where the keys are read from, which may lie before the window.
			hold_push_span(h, h.head[0], h.key_text[h.head[0]:h.head[1]]) or_return
			h.hold_from = h.head[0] + 1
			continue
		}
		head, tail := hold_bounds(h, text, t)
		// A span of no bytes past its offset, as an empty string's of a binary format, shares its offset with the
		// token after it, and is held once.
		empty := t.n == 0 && tail == 0
		if empty && len(h.held) > 0 && h.held[len(h.held) - 1].lo == t.lo - head {
			continue
		}
		hold_push_span(h, t.lo - head, text[t.lo - head:t.lo + u64(t.n) + tail]) or_return
		h.hold_from = t.lo if empty else t.lo + 1
	}
	// Advance `hold_from` past trailing container nodes so container-only streams do not rescan all nodes per window.
	// Precondition: non-scattered formats do not emit a fact with `lo` earlier than an already-emitted trailing container.
	if len(nodes) > 0 && nodes[len(nodes) - 1].kind > .Plain {
		h.hold_from = max(h.hold_from, nodes[len(nodes) - 1].lo)
	}
	if h.held_live <= (max(int) - HOLD_SLACK) / 2 && len(h.bytes) > 2 * h.held_live + HOLD_SLACK {
		hold_drop(h, nodes, facts)
	}
	return nil
}

// Holds bytes up to `text`'s end and seals `h.hold_from = max(u64)` so trailing windows do not copy tail bytes into `h.bytes`.
@(require_results)
scanner_hold_upto :: proc(h: ^Scanner, regs: hook.Regs, text: []u8) -> runtime.Allocator_Error {
	scanner_hold(h, regs, text) or_return
	h.hold_from = max(u64)
	return nil
}

@(private = "file", require_results)
hold_append_bytes :: proc(h: ^Scanner, src: []u8) -> runtime.Allocator_Error {
	if len(src) == 0 {
		return nil
	}
	n, err := append(&h.bytes, ..src)
	return err if err != nil else (.Out_Of_Memory if n < len(src) else nil)
}

@(private = "file", require_results)
hold_push_span :: proc(h: ^Scanner, lo: u64, src: []u8) -> runtime.Allocator_Error {
	old_n := u64(len(h.bytes))
	hold_append_bytes(h, src) or_return
	if err := tape.try_append(&h.held, tape.Held_Span{lo, old_n}); err != nil {
		(^runtime.Raw_Dynamic_Array)(&h.bytes).len = int(old_n)
		return err
	}
	return nil
}

// Holds the text of a scan whose tokens are out of text order: its bytes from `h.hold_from`, where its first token is,
// up to the end of `text`, which one span names, each window adding the bytes past those held.
// Precondition: `h.hold_from >= p.from` (lies inside `text`'s readable window when `text` comes from `tape.piece_src`).
@(private = "file", require_results)
hold_whole :: proc(h: ^Scanner, text: []u8) -> runtime.Allocator_Error {
	if len(h.held) == 0 {
		tape.try_append(&h.held, tape.Held_Span{h.hold_from, 0}) or_return
	}
	last := h.held[len(h.held) - 1]
	if held := last.lo + (u64(len(h.bytes)) - last.at); u64(len(text)) > held {
		return hold_append_bytes(h, text[held:])
	}
	return nil
}

// `scanner_hold` compacts held bytes when `h.bytes` exceeds twice `h.held_live` (the bytes live after the last drop)
// plus this many bytes.
@(private = "file")
HOLD_SLACK :: 4096

// Returns the next token in text order among `nodes[k^:]`, `facts[j^:]`, `h.key` (when `want_key^`), and `h.head`
// (when `want_head^`), advancing the cursor it came from. On equal offsets the order is node, fact, coming key, head.
// Container nodes, `hold_named` keys, and dead facts (`node == tape.NO_NODE`) are skipped. Facts return `kind = .End`
// with `is_head = false`; `h.head` returns `kind = .End` with `lo = h.head[0]` and `is_head = true`.
@(private = "file", require_results)
hold_next :: proc "contextless" (h: ^Scanner, nodes: []tape.Node, facts: []tape.Fact, k, j: ^int, want_key, want_head: ^bool) -> (tape.Token, bool, bool) {
	for k^ < len(nodes) && (nodes[k^].kind > .Plain || hold_named(h, nodes[k^])) {
		k^ += 1
	}
	for j^ < len(facts) && facts[j^].node == tape.NO_NODE {
		j^ += 1
	}
	key := h.key.lo if want_key^ else max(u64)
	node := nodes[k^].lo if k^ < len(nodes) else max(u64)
	fact := facts[j^].lo if j^ < len(facts) else max(u64)
	head := h.head[0] if want_head^ else max(u64)
	switch {
	case node == max(u64) && fact == max(u64) && key == max(u64) && head == max(u64):
		return {}, false, false
	case node <= fact && node <= key && node <= head:
		k^ += 1
		return nodes[k^ - 1], false, true
	case fact <= key && fact <= head:
		j^ += 1
		return {lo = fact, n = facts[j^ - 1].n, kind = .End}, false, true
	case key <= head:
		want_key^ = false
		return h.key, false, true
	}
	want_head^ = false
	return {lo = head, kind = .End}, true, true
}

// Whether `t` is a key with no bytes of its own to hold: one inside `h.head`, up to its last byte, held with it, or one
// named by its place.
@(private = "file", require_results)
hold_named :: #force_inline proc "contextless" (h: ^Scanner, t: tape.Token) -> bool {
	return t.role == .Key && (t.spelling & tape.SPELLING_PLACED != 0 && t.kind == .String || h.head[1] > h.head[0] && t.lo >= h.head[0] && t.lo <= h.head[1])
}

// The authored bytes before (`head`) and after (`tail`) token `t`'s own span, as the format's `bounds` gives them. A
// fact or header (kind `.End`) has none, its span is all of it.
@(private = "file", require_results)
hold_bounds :: #force_inline proc "contextless" (h: ^Scanner, src: []u8, t: tape.Token) -> (head, tail: u64) {
	if t.kind == .End || h.b.doc.format == nil || h.b.doc.format.bounds == nil {
		return 0, 0
	}
	a, b := h.b.doc.format.bounds(src, t)
	return u64(a), u64(b)
}

// Compacts `h.held` and `h.bytes` in place to keep only the spans of the nodes, facts, coming key, and header the scan
// still retains, reclaiming bytes from dropped elements without allocating a second copy.
@(private = "file", cold)
hold_drop :: proc(h: ^Scanner, nodes: []tape.Node, facts: []tape.Fact) {
	want_key := h.has_key && !hold_named(h, h.key)
	want_head := h.head[1] > h.head[0]
	span := -1
	w_held, w_bytes := 0, 0
	k, j := 0, 0
	for {
		t, is_head, ok := hold_next(h, nodes, facts, &k, &j, &want_key, &want_head)
		if !ok {
			break
		}
		span_lo := h.head[0] if is_head else t.lo
		for span + 1 < len(h.held) && h.held[span + 1].lo <= span_lo {
			span += 1
		}
		if span < 0 || w_held > 0 && h.held[w_held - 1].lo == h.held[span].lo {
			continue
		}
		at := int(h.held[span].at)
		hi := int(h.held[span + 1].at) if span + 1 < len(h.held) else len(h.bytes)
		n := hi - at
		if w_bytes != at && n > 0 {
			copy(h.bytes[w_bytes:], h.bytes[at:hi])
		}
		h.held[w_held] = tape.Held_Span{h.held[span].lo, u64(w_bytes)}
		w_held += 1
		w_bytes += n
	}
	(^runtime.Raw_Dynamic_Array)(&h.held).len = w_held
	(^runtime.Raw_Dynamic_Array)(&h.bytes).len = w_bytes
	h.held_live = w_bytes
	if cap(h.bytes) > HOLD_SLACK && w_bytes <= cap(h.bytes) / 4 {
		shrink(&h.bytes)
	}
	if cap(h.held) > 64 && w_held <= cap(h.held) / 4 {
		shrink(&h.held)
	}
}

@(private = "file", require_results)
clone_checked :: proc(src: []$T, allocator: runtime.Allocator) -> (out: []T, err: runtime.Allocator_Error) {
	out = tape.alloc_slice(T, len(src), allocator, zero = false) or_return
	copy(out, src)
	return out, nil
}

// Returns the document of the answers a scan of a text in pieces has so far, as `builder_so_far` does for a build.
// Containers read only in part are marked `CONTAINER_PARTIAL`, and the spans of kept nodes, facts, coming key, and
// header (or all bytes for a scattered scan) are held. `regs` are the hook's registers at the cut and `cut` is the
// offset where more bytes are needed. The scan is unchanged and goes on.
@(private, require_results)
scanner_so_far :: proc(h: ^Scanner, regs: hook.Regs, cut: u64, allocator: runtime.Allocator) -> (doc: tape.Document, err: tape.Error) {
	// Levels past `h.frames` are inside containers the scan keeps whole, so `builder_so_far` uses the builder's count.
	// Once settled without `stop_early`, open non-replaying frames stopped counting, so `max(u64)` marks them partial
	// with an unknown count (matching `scanner_end`).
	n_read := int(min(regs.c, u64(h.frames.len)))
	read := tape.alloc_slice(u64, n_read, allocator, zero = false) or_return
	defer delete(read, allocator)
	for c in 0 ..< n_read {
		f := h.frames.data[c]
		read[c] = max(u64) if h.end_of == .Settled && .Replays not_in f.flags else f.count
	}
	doc = builder_so_far(&h.b, regs, cut, allocator, read) or_return
	defer if err != nil {
		tape.destroy(&doc)
	}
	answers := clone_checked(list_slice(h.answers), allocator) or_return
	defer delete(answers, allocator)
	missing := clone_checked(list_slice(h.missing), allocator) or_return
	defer delete(missing, allocator)
	made := clone_checked(h.made, allocator) or_return
	defer delete(made, allocator)
	scan_lists(h, &doc, answers, missing, made) or_return
	hold_spans(h, &doc) or_return
	doc.src = clone_checked(h.bytes[:], allocator) or_return
	doc.flags += {.Owns_Src}
	return doc, nil
}

// Gives `doc` the spans the scan held, in a block of its own with the format data the walk gave it, and flags it
// `.Held`.
@(private, require_results)
hold_spans :: proc(h: ^Scanner, doc: ^tape.Document) -> runtime.Allocator_Error {
	from := doc.ext^ if doc.ext != nil else {}
	from.held = h.held[:]
	ext := tape.ext_make(from, doc.allocator) or_return
	tape.destroy_ext(doc.ext, doc.allocator)
	doc.ext = ext
	doc.flags += {.Held}
	return nil
}
