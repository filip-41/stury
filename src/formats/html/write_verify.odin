package html

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/docbuf"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Streaming HTML5 write verifier (`Verify_Hook`): fallback comparator over `stream_tree_walk`
// that compares live parser tokens and facts directly against the source tape without building
// a second `tape.Document`. Exact equivalence with `same_html_tree(..., .All_Facts, true, false)`.
//
// Hook registers: `s.a` holds the 0-based rebuilt node index (`cursor`), `s.b` holds the current
// index into `orig.facts` (`facts_cur`), and `s.c` stays 0 (preventing `Kept.open` tracking).

@(private = "file")
VERIFY_INLINE :: 64
#assert(VERIFY_INLINE > 0)

@(private)
CLOSE_FACT_KINDS :: tape.Facts{.Comment_Inline, .Comment_Foot, .Instruction_Foot}

@(private = "file")
Verify_Frame :: struct {
	expected_end: tape.Node_Index,
	fact_cur:     int,
	fact_end:     int,
}

@(private)
Verify_Hook :: struct {
	orig_nodes:   [^]tape.Node,
	orig_src:     [^]u8,
	orig_facts:   [^]tape.Fact,
	text_ptr:     [^]u8,
	stack:        [^]Verify_Frame,
	orig_root:    tape.Node_Index,
	count:        tape.Node_Index,
	facts_end:    int,
	pending_cur:  int,
	pending_end:  int,
	stack_n:      int,
	stack_held:   int,
	no_held:      bool,
	has_close:    bool,
	prev_was_key: bool,
	mismatch:     bool,
	oom:          bool,
	orig:         ^tape.Document,
	text:         []u8,
	kept:         ^Kept,
	buf_x:        [dynamic]u8,
	buf_y:        [dynamic]u8,
	allocator:    runtime.Allocator,
	ctx:          runtime.Context,
	protocol:     hook.Protocol({}, hook.Unused, hook.Unused, hook.Unused),
}

// Re-parses `text` as `spec` and compares the resulting HTML5 token/fact stream against `orig_doc`
// rooted at `orig_root` without building a second tape. Returns `same = true` iff the stream matches
// `same_html_tree(..., .All_Facts, loose_scalar = true, check_key_ns = false)` with no merged late
// attributes or foster parenting; on `same = false` with `err == nil`, the caller may fall back to
// `build` + `write_unverified`.
@(private)
stream_verify_html_tree :: proc(
	text: []u8,
	orig_doc: ^tape.Document,
	orig_root: tape.Node_Index,
	spec: Spec,
	build_opts: Options,
	allocator: runtime.Allocator,
) -> (same: bool, err: tape.Error) {
	if orig_doc.partial != nil { return false, nil }
	na0 := orig_doc.nodes[orig_root]
	if na0.role != .Value || na0.kind != .Object { return false, nil }
	count := tape.Node_Index(na0.n)
	if int(orig_root) + int(count) > len(orig_doc.nodes) { return false, nil }

	fa := orig_doc.facts
	facts_cur, facts_end := len(fa), len(fa)
	if len(fa) > 0 {
		end_a := orig_root + count
		if orig_root == 0 && int(count) == len(orig_doc.nodes) {
			facts_cur, facts_end = 0, len(fa)
		} else if fa[0].node < end_a && fa[len(fa) - 1].node >= orig_root {
			facts_cur = docbuf.facts_from(fa, orig_root)
			facts_end = docbuf.facts_from(fa, end_a)
		}
	}

	inline_stack: [VERIFY_INLINE]Verify_Frame = ---
	kept: Kept
	kept.texts.allocator = allocator
	kept.pieces.allocator = allocator
	defer kept_destroy(&kept)

	vh := Verify_Hook {
		orig_nodes = raw_data(orig_doc.nodes),
		orig_src   = raw_data(orig_doc.src),
		orig_facts = raw_data(fa),
		text_ptr   = raw_data(text),
		stack      = &inline_stack[0],
		orig_root  = orig_root,
		count      = count,
		facts_end  = facts_end,
		stack_held = VERIFY_INLINE,
		no_held    = .Held not_in orig_doc.flags,
		has_close  = orig_doc.present & CLOSE_FACT_KINDS != {},
		orig       = orig_doc,
		text       = text,
		kept       = &kept,
		allocator  = allocator,
		ctx        = context,
	}
	vh.buf_x.allocator = allocator
	vh.buf_y.allocator = allocator
	defer {
		hook.free_stack(vh.stack, vh.stack_held, VERIFY_INLINE, allocator)
		delete(vh.buf_x)
		delete(vh.buf_y)
	}

	tree_spec := Tree_Spec.Fragment if spec == .Fragment else .Document
	regs := hook.Regs{a = 0, b = u64(facts_cur), c = 0}
	merged := false
	res, terr := stream_tree_walk(
		text, tree_spec, build_opts, {}, 0,
		&vh, &regs, tape.read_steps(build_opts), &kept, nil, false, false,
		verify_hook_on, allocator, &merged,
	)
	if terr != nil { return false, terr }
	if vh.oom || kept.oom { return false, runtime.Allocator_Error.Out_Of_Memory }
	if vh.mismatch { return false, nil }
	_, werr, _ := hook.walk_error(res, &RULES)
	if werr != nil { return false, werr }
	if merged || tape.Node_Index(regs.a) != vh.count || vh.stack_n != 0 || vh.pending_cur != vh.pending_end || int(regs.b) != vh.facts_end {
		return false, nil
	}
	return true, nil
}

// Inline short-slice byte equality avoiding `memcmp` call overhead for tag names, attributes, and short text.
@(private)
bytes_eq_fast :: #force_inline proc "contextless" (a, b: [^]u8, n: u32) -> bool #no_bounds_check {
	if n <= 16 {
		if n >= 8 {
			return intrinsics.unaligned_load((^u64)(a)) == intrinsics.unaligned_load((^u64)(b)) &&
				intrinsics.unaligned_load((^u64)(a[n - 8:])) == intrinsics.unaligned_load((^u64)(b[n - 8:]))
		}
		if n >= 4 {
			return intrinsics.unaligned_load((^u32)(a)) == intrinsics.unaligned_load((^u32)(b)) &&
				intrinsics.unaligned_load((^u32)(a[n - 4:])) == intrinsics.unaligned_load((^u32)(b[n - 4:]))
		}
		if n >= 2 {
			return intrinsics.unaligned_load((^u16)(a)) == intrinsics.unaligned_load((^u16)(b)) &&
				a[n - 1] == b[n - 1]
		}
		return n == 0 || a[0] == b[0]
	}
	return string(a[:n]) == string(b[:n])
}

@(private = "file")
verify_kinds_match :: #force_inline proc "contextless" (ka, kb: tape.Kind) -> bool {
	return ka == kb || (ka <= .Plain && ka != .Null && kb <= .Plain && kb != .Null)
}

@(private = "file")
verify_fact_matches :: #force_inline proc "contextless" (h: ^Verify_Hook, fx: tape.Fact, kind: tape.Fact_Kind, tok: tape.Token) -> bool #no_bounds_check {
	if fx.kind != kind { return false }
	if kind == .Namespace { return fx.spelling == tok.spelling }
	if fx.n != tok.n { return false }
	if h.no_held { return bytes_eq_fast(h.orig_src[fx.lo:], h.text_ptr[tok.lo:], tok.n) }
	return string(tape.span_bytes(h.orig, fx.lo, fx.n)) == string(h.text[tok.lo:][:tok.n])
}

@(private = "file")
verify_collect_close_facts :: #force_inline proc "contextless" (h: ^Verify_Hook, s: ^hook.Regs, ia: tape.Node_Index) -> (lo, hi: int, ok: bool) #no_bounds_check {
	f_cur := int(s.b)
	lo = f_cur
	if intrinsics.expect(f_cur < h.facts_end && h.orig_facts[f_cur].node == ia, false) {
		if !h.has_close { return 0, 0, false }
		for f_cur < h.facts_end && h.orig_facts[f_cur].node == ia {
			f_cur += 1
		}
		s.b = u64(f_cur)
	}
	return lo, f_cur, true
}

@(private = "file")
verify_hook_on :: proc "contextless" (h: ^Verify_Hook, s: hook.Regs, tok: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	s := s
	if tok.role > .Key {
		return verify_fact(h, s, tok)
	}
	if intrinsics.expect(h.pending_cur != h.pending_end, false) {
		h.mismatch = true; return s, .Stop
	}
	if tok.kind == .End {
		if intrinsics.expect(h.stack_n == 0, false) { h.mismatch = true; return s, .Stop }
		h.stack_n -= 1
		top := h.stack[h.stack_n]
		if intrinsics.expect(tape.Node_Index(s.a) != top.expected_end, false) { h.mismatch = true; return s, .Stop }
		h.pending_cur, h.pending_end = top.fact_cur, top.fact_end
		h.prev_was_key = false
		return s, .Next
	}
	cursor := tape.Node_Index(s.a)
	if intrinsics.expect(cursor >= h.count, false) { h.mismatch = true; return s, .Stop }
	ia := h.orig_root + cursor
	na := h.orig_nodes[ia]
	if intrinsics.expect(na.role != tok.role || !verify_kinds_match(na.kind, tok.kind), false) {
		h.mismatch = true; return s, .Stop
	}
	if tok.role == .Key {
		if !(h.no_held && na.spelling == tok.spelling && na.n == tok.n && (na.n == 0 || bytes_eq_fast(h.orig_src[na.lo:], h.text_ptr[tok.lo:], tok.n))) {
			if !verify_same_text_slow(h, ia, tok) { return s, .Stop }
		}
		s.a = u64(cursor + 1)
		h.prev_was_key = true
		return s, .Next
	}
	if tok.kind == .Object {
		lo, hi, ok := verify_collect_close_facts(h, &s, ia)
		if !ok { h.mismatch = true; return s, .Stop }
		if intrinsics.expect(h.stack_n == h.stack_held, false) && !verify_grow_stack(h) { return s, .Stop }
		h.stack[h.stack_n] = {expected_end = cursor + tape.Node_Index(na.n), fact_cur = lo, fact_end = hi}
		h.stack_n += 1
		s.a = u64(cursor + 1)
		h.prev_was_key = false
		return s, .Next
	}
	if tok.kind != .Null {
		if h.no_held && na.kind == .Plain && tok.kind == .Plain && na.spelling & TEXT_PIECES == 0 && (na.spelling & ~TEXT_FROZEN) == (tok.spelling & ~TEXT_FROZEN) {
			if na.n == tok.n && bytes_eq_fast(h.orig_src[na.lo:], h.text_ptr[tok.lo:], tok.n) {
				// Identical raw bytes under the same single-span decode mode guarantee equal decoded text.
			} else if !tape.text_decodes(na) {
				h.mismatch = true; return s, .Stop
			} else if !verify_same_text_slow(h, ia, tok) {
				return s, .Stop
			}
		} else if !verify_same_text_slow(h, ia, tok) {
			return s, .Stop
		}
	}
	lo, hi, ok := verify_collect_close_facts(h, &s, ia)
	if !ok { h.mismatch = true; return s, .Stop }
	h.pending_cur, h.pending_end = lo, hi
	s.a = u64(cursor + 1)
	h.prev_was_key = false
	return s, .Next
}

@(private = "file")
verify_fact :: proc "contextless" (h: ^Verify_Hook, s: hook.Regs, tok: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	match_range :: #force_inline proc "contextless" (h: ^Verify_Hook, cur: ^int, end: int, k: tape.Fact_Kind, tok: tape.Token) -> bool #no_bounds_check {
		if cur^ >= end || !verify_fact_matches(h, h.orig_facts[cur^], k, tok) { return false }
		cur^ += 1
		return true
	}
	match_next :: #force_inline proc "contextless" (h: ^Verify_Hook, s: ^hook.Regs, target: tape.Node_Index, k: tape.Fact_Kind, tok: tape.Token) -> bool #no_bounds_check {
		f_cur := int(s.b)
		if f_cur >= h.facts_end { return false }
		fx := h.orig_facts[f_cur]
		if fx.node != target || !verify_fact_matches(h, fx, k, tok) { return false }
		s.b = u64(f_cur + 1)
		return true
	}

	s := s
	cursor := tape.Node_Index(s.a)
	kind := tape.fact_kind(tok.role)
	ok := false
	#partial switch kind {
	case .Attribute, .Namespace:
		ok = match_next(h, &s, h.orig_root + cursor, kind, tok)
	case .Comment_Inline:
		ok = match_range(h, &h.pending_cur, h.pending_end, kind, tok)
	case .Comment_Foot, .Instruction_Foot:
		if h.prev_was_key {
			ok = match_next(h, &s, h.orig_root + cursor, kind, tok)
		} else if h.stack_n > 0 {
			top := &h.stack[h.stack_n - 1]
			ok = h.pending_cur == h.pending_end && match_range(h, &top.fact_cur, top.fact_end, kind, tok)
		} else {
			ok = match_range(h, &h.pending_cur, h.pending_end, kind, tok)
		}
	case .Comment, .Instruction, .Doctype:
		if cursor >= h.count {
			eff := kind
			if kind == .Comment { eff = .Comment_Foot } else if kind == .Instruction { eff = .Instruction_Foot }
			if h.stack_n > 0 {
				root_f := &h.stack[0]
				ok = h.pending_cur == h.pending_end && match_range(h, &root_f.fact_cur, root_f.fact_end, eff, tok)
			} else {
				ok = match_range(h, &h.pending_cur, h.pending_end, eff, tok)
			}
		} else {
			ia := h.orig_root + cursor
			target := ia + (1 if h.orig_nodes[ia].role == .Key else 0)
			ok = h.pending_cur == h.pending_end && match_next(h, &s, target, kind, tok)
		}
	}
	if !ok {
		h.mismatch = true
		return s, .Stop
	}
	return s, .Next
}

@(private = "file", cold)
verify_grow_stack :: #force_no_inline proc "contextless" (h: ^Verify_Hook) -> bool {
	context = h.ctx
	if err := hook.grow_stack(&h.stack, &h.stack_held, VERIFY_INLINE, h.allocator); err != nil {
		h.oom = true
		return false
	}
	return true
}

// Decodes and compares any key, single-span scalar, or multi-piece scalar against `orig[ia]`.
@(private = "file", cold)
verify_same_text_slow :: #force_no_inline proc "contextless" (h: ^Verify_Hook, ia: tape.Node_Index, tok: tape.Token) -> bool {
	context = h.ctx
	multi := tok.role != .Key && tok.spelling & TEXT_PIECES != 0
	defer if multi {
		clear(&h.kept.texts)
		clear(&h.kept.pieces)
	}

	sa_buf, sb_buf: [256]u8 = ---, ---
	sa, ok_a := scalar_temp(h.orig, ia, sa_buf[:])
	if !ok_a {
		st: tape.Text_Decode_Status
		sa, st = tape.decode_text_into(h.orig, ia, &h.buf_x)
		if st == .Out_Of_Memory { h.oom = true; return false }
	}

	sb: string
	if tok.role != .Key && !tape.text_decodes(tok) {
		sb = string(h.text[tok.lo:][:tok.n])
	} else if tok.role == .Key && tok.spelling & tape.SPELLING_DECODE == 0 && len(table_key_text(h.text, tok)) == 0 {
		sb = string(h.text[tok.lo:][:tok.n])
	} else {
		ext: tape.Format_Ext
		ext_ptr: ^tape.Format_Ext
		if multi {
			ext = tape.Html_Ext{texts = h.kept.texts[:], pieces = h.kept.pieces[:]}
			ext_ptr = &ext
		}
		ok_b: bool
		sb, ok_b = text_decoded(h.text, tok, sb_buf[:], ext_ptr)
		if !ok_b {
			max_n := u64(tok.n)
			if multi {
				sum := u64(0)
				for p in h.kept.pieces { sum += u64(p.n) }
				max_n = max(max_n, sum)
			}
			if max_n > u64(max(int) - 16) / 3 { h.oom = true; return false }
			need := decode_room_node(h.text, tok, ext_ptr)
			if rerr := resize(&h.buf_y, need); rerr != nil { h.oom = true; return false }
			sb, ok_b = text_decoded(h.text, tok, h.buf_y[:], ext_ptr)
			if !ok_b { h.mismatch = true; return false }
		}
	}
	if sa != sb {
		h.mismatch = true
		return false
	}
	return true
}

@(private)
has_non_ws_or_misc :: proc(t: ^Html_Tree, from, end: u32) -> bool {
	for k := from; k != end; k = tree_node(t, k).next {
		n := tree_node(t, k)
		if n.kind != .Text || has_char(t, k) || t.oom { return true }
	}
	return false
}

@(private)
verify_table_hold_finish :: proc(d: ^Stream_Driver(Verify_Hook, $LAX), hold: Foster_Hold, $EOF: bool) -> bool {
	t := d.t
	e := &d.e
	parent_node_h := tree_node(t, hold.parent_node)
	if first := parent_node_h.first; first != hold.table_node {
		if has_non_ws_or_misc(t, first, hold.table_node) {
			if t.oom { e.no_memory = true } else { e.h.mismatch = true }
			e.stopped = true
			return false
		}
		when !EOF {
			reclaim_range(t, first, hold.table_node)
			parent_node_h.first = hold.table_node
			tree_node(t, hold.table_node).prev = 0
		}
	}
	return true
}
