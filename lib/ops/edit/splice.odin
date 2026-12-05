package edit

import "base:runtime"
import "core:slice"
import "stury:lib/base/kernel"
import "stury:lib/core/docbuf"
import "stury:lib/core/tape"

// Byte-level splice engine and shared format-agnostic composer primitives.
// Applies sorted non-overlapping replacements and move-blocks iteratively (zero recursion),
// computing exact output byte ranges for `Commit_Result.rewritten` and `Splice_Record`s.

Splice_Flag :: enum u8 {
	Subtree_Only,
	Full_Rewalk,
	Rewritten,
	End_Insert,
}

Splice_Flags :: bit_set[Splice_Flag; u8]

Splice :: struct {
	lo, hi:    u64,
	text:      []u8,
	seq:       int,
	moves:     []Move,
	base_node: tape.Node_Index,
	flags:     Splice_Flags,
}

Move :: struct {
	lo, hi:  u64,
	text:    []u8,
	written: bool,
}

// Common commit entry guard shared across composers.
@(require_results)
commit_guard :: proc(
	ov: ^Overlay,
	spec_target: ^tape.Format,
	opts: Options,
	extra_clean: bool,
	validate: proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> tape.Error,
	validate_data: rawptr,
	allocator: runtime.Allocator,
) -> (done: bool, target: ^tape.Format, res: Commit_Result, err: Error) {
	if ov == nil || ov.base == nil {
		return false, nil, {}, refuse(.No_Document, "overlay has no document")
	}
	if ov.base.partial != nil {
		return false, nil, {}, refuse(.Partial_Document, "cannot commit a partial document")
	}
	doc := ov.base
	target = opts.target if opts.target != nil else (spec_target if spec_target != nil else doc.format)
	if !ov.dirty && extra_clean {
		if target != doc.format && validate != nil {
			if verr := validate(validate_data, doc.src, allocator); verr != nil {
				return false, target, {}, convert_tape_error(verr)
			}
		}
		cloned := alloc_exact_slice(doc.src, allocator) or_return
		return true, target, Commit_Result{bytes = cloned, allocator = allocator}, nil
	}
	return false, target, {}, nil
}

@(require_results)
convert_tape_error :: proc "contextless" (err: tape.Error) -> Error {
	switch e in err {
	case tape.Fault:
		return e
	case tape.Exceeded:
		return e
	case tape.Bad_Option:
		return e
	case runtime.Allocator_Error:
		return e
	case tape.Piece_Gap:
		return refuse(.Invalid_Result, "unexpected piece gap")
	}
	return nil
}

// Applies `splices` to `src` into a fresh byte buffer from `allocator`, recording output `Splice_Record`s
// and `rewritten` ranges. Sorts `splices` in place.
@(require_results)
apply_splices :: proc(src: []u8, splices: []Splice, allocator: runtime.Allocator) -> (out: []u8, records: []Splice_Record, rewritten: []Byte_Range, err: Error) {
	has_moves, strictly_sorted, prev_lo := false, true, u64(0)
	for s, i in splices {
		if len(s.moves) > 0 {
			has_moves = true
		}
		if i > 0 && s.lo <= prev_lo {
			strictly_sorted = false
		}
		prev_lo = s.lo
	}
	if !strictly_sorted || has_moves {
		// Tie-breaking invariant at equal `lo`: move blocks sort before non-move splices and wider move blocks
		// sort before narrower ones (`a.hi > b.hi`) so nested move blocks enclose their children, whereas
		// non-move splices sort shorter first (`[lo, lo)` insertion before `[lo, hi)` replacement).
		sort_splices(splices, allocator) or_return
	}
	if has_moves {
		return apply_move_splices(src, splices, allocator)
	}
	return apply_flat_splices(src, splices, allocator)
}

// Orders `splices` in place by sorting indices and moving each splice once, as a splice is many words wide.
// Tie-breaking invariant at equal `lo`: move blocks sort before non-move splices and wider move blocks
// sort before narrower ones (`a.hi > b.hi`) so nested move blocks enclose their children, whereas
// non-move splices sort shorter first (`[lo, lo)` insertion before `[lo, hi)` replacement).
@(private = "file")
sort_splices :: proc(splices: []Splice, allocator: runtime.Allocator) -> Error {
	order := alloc_exact_uninit(int, len(splices), allocator) or_return
	defer delete(order, allocator)
	for i in 0 ..< len(order) {
		order[i] = i
	}
	slice.sort_by_with_data(order, proc(i, j: int, user: rawptr) -> bool {
		a, b := &([^]Splice)(user)[i], &([^]Splice)(user)[j]
		if a.lo != b.lo {
			return a.lo < b.lo
		}
		am, bm := len(a.moves) > 0, len(b.moves) > 0
		if am != bm {
			return am
		}
		if a.hi != b.hi {
			return a.hi < b.hi if !am else a.hi > b.hi
		}
		if !am && a.lo == a.hi {
			ae, be := .End_Insert in a.flags, .End_Insert in b.flags
			if ae != be {
				return ae
			}
			if a.base_node != b.base_node && a.base_node != tape.NO_NODE && b.base_node != tape.NO_NODE {
				return a.base_node > b.base_node if ae else a.base_node < b.base_node
			}
		}
		return a.seq < b.seq
	}, raw_data(splices))
	// `order[i]` is where the splice that belongs at `i` now stands: follow each cycle once.
	for start in 0 ..< len(order) {
		if order[start] < 0 {
			continue
		}
		held := splices[start]
		at := start
		for {
			from := order[at]
			order[at] = -1
			if from == start {
				splices[at] = held
				break
			}
			splices[at] = splices[from]
			at = from
		}
	}
	return nil
}

@(private = "file")
@(require_results)
apply_flat_splices :: proc(src: []u8, splices: []Splice, allocator: runtime.Allocator) -> (out: []u8, records: []Splice_Record, rewritten: []Byte_Range, err: Error) {
	reach, total, n_rewritten := u64(0), i64(len(src)), 0
	for s in splices {
		if s.lo < reach || s.lo > s.hi || s.hi > u64(len(src)) {
			return nil, nil, nil, refuse(.Layout_Reflow_Needed, "overlapping or out-of-range splices", s.base_node, s.lo)
		}
		reach = s.hi
		total += i64(len(s.text)) - i64(s.hi - s.lo)
		if .Rewritten in s.flags {
			n_rewritten += 1
		}
	}
	if total < 0 || total > i64(max(int)) {
		return nil, nil, nil, .Out_Of_Memory
	}
	raw: []u8
	if total > 0 {
		raw = alloc_exact_uninit(u8, int(total), allocator) or_return
	}
	defer if err != nil && raw != nil {
		delete(raw, allocator)
	}
	recs: []Splice_Record
	if len(splices) > 0 {
		recs = alloc_exact_uninit(Splice_Record, len(splices), allocator) or_return
	}
	defer if err != nil && recs != nil {
		delete(recs, allocator)
	}
	rew: []Byte_Range
	if n_rewritten > 0 {
		rew = alloc_exact_uninit(Byte_Range, n_rewritten, allocator) or_return
	}
	w, at, ri := 0, u64(0), 0
	for s, i in splices {
		if s.lo > at {
			w += copy(raw[w:], src[at:s.lo])
		}
		dst_lo := u64(w)
		if len(s.text) > 0 {
			w += copy(raw[w:], s.text)
		}
		dst_hi := u64(w)
		recs[i] = {
			src_lo       = s.lo,
			src_hi       = s.hi,
			dst_lo       = dst_lo,
			dst_hi       = dst_hi,
			base_node    = s.base_node,
			subtree_only = .Subtree_Only in s.flags,
			full_rewalk  = .Full_Rewalk in s.flags,
		}
		if .Rewritten in s.flags {
			rew[ri] = {dst_lo, dst_hi}
			ri += 1
		}
		at = s.hi
	}
	if at < u64(len(src)) {
		copy(raw[w:], src[at:])
	}
	return raw, recs, rew, nil
}

@(private = "file")
@(require_results)
lower_bound_splice_lo :: proc "contextless" (inner: []Splice, lo: u64) -> int {
	a, b := 0, len(inner)
	for a < b {
		mid := a + (b - a) >> 1
		if inner[mid].lo < lo {
			a = mid + 1
		} else {
			b = mid
		}
	}
	return a
}

// Iterative move-splice applicator (explicit heap stack, zero native recursion).
// Boundary ownership invariant: a zero-length inner insertion at `m.hi` belongs to another non-written
// move starting at `m.hi` if one exists anywhere in `f.moves` (`k != cur_idx`), preventing duplicate
// emission when adjacent moves are reordered in reverse.
@(private = "file")
@(require_results)
apply_move_splices :: proc(src: []u8, splices: []Splice, allocator: runtime.Allocator) -> (out: []u8, records: []Splice_Record, rewritten: []Byte_Range, err: Error) {
	Frame :: struct {
		splices:        []Splice,
		lo, hi, at:     u64,
		i, m_idx:       int,
		in_move:        bool,
		moves:          []Move,
		inner:          []Splice,
		parent_rec_idx: int,
		parent_rew_idx: int,
	}
	// Capacities for blocks moved once: a block moved twice grows the output past them.
	extra, n_rewritten := 0, 0
	for s in splices {
		extra += len(s.text)
		for m in s.moves {
			extra += len(m.text) if m.written else 0
		}
		n_rewritten += int(.Rewritten in s.flags)
	}
	buf := make([dynamic]u8, 0, len(src) + extra, allocator) or_return
	defer delete(buf)
	recs := make([dynamic]Splice_Record, 0, len(splices), allocator) or_return
	defer delete(recs)
	rew := make([dynamic]Byte_Range, 0, n_rewritten, allocator) or_return
	defer delete(rew)
	stack := make([dynamic]Frame, 0, 16, allocator) or_return
	defer delete(stack)

	append(&stack, Frame{splices = splices, hi = u64(len(src)), parent_rec_idx = -1, parent_rew_idx = -1}) or_return

	for len(stack) > 0 {
		f := &stack[len(stack) - 1]
		if f.in_move {
			if f.m_idx >= len(f.moves) {
				end_pos := u64(len(buf))
				if f.parent_rec_idx >= 0 {
					recs[f.parent_rec_idx].dst_hi = end_pos
				}
				if f.parent_rew_idx >= 0 {
					rew[f.parent_rew_idx].hi = end_pos
				}
				f.in_move = false
				continue
			}
			cur_idx := f.m_idx
			m := f.moves[cur_idx]
			f.m_idx += 1
			if m.written {
				if len(m.text) > 0 {
					append(&buf, ..m.text) or_return
				}
				continue
			}
			if m.lo > m.hi || m.hi > u64(len(src)) {
				return nil, nil, nil, refuse(.Layout_Reflow_Needed, "out-of-range move in reordered block", tape.NO_NODE, m.lo)
			}
			if len(f.inner) == 0 {
				if m.lo < m.hi {
					append(&buf, ..src[m.lo:m.hi]) or_return
				}
				continue
			}
			sub_lo := lower_bound_splice_lo(f.inner, m.lo)
			if sub_lo > 0 && f.inner[sub_lo - 1].hi > m.lo {
				bad := f.inner[sub_lo - 1]
				return nil, nil, nil, refuse(.Layout_Reflow_Needed, "inner splice straddles move boundary", bad.base_node, bad.lo)
			}
			other_owns_hi := false
			checked_hi := false
			sub_hi := sub_lo
			for sub_hi < len(f.inner) {
				in_s := f.inner[sub_hi]
				if in_s.lo > m.hi {
					break
				}
				if in_s.lo < m.hi && in_s.hi > m.hi {
					return nil, nil, nil, refuse(.Layout_Reflow_Needed, "inner splice straddles move boundary", in_s.base_node, in_s.lo)
				}
				if in_s.lo == m.hi {
					if in_s.hi != m.hi {
						break
					}
					if !checked_hi {
						checked_hi = true
						for nm, k in f.moves {
							if k != cur_idx && !nm.written && nm.lo == m.hi {
								other_owns_hi = true
								break
							}
						}
					}
					if other_owns_hi {
						break
					}
				}
				sub_hi += 1
			}
			if sub_lo == sub_hi {
				if m.lo < m.hi {
					append(&buf, ..src[m.lo:m.hi]) or_return
				}
				continue
			}
			append(&stack, Frame{
				splices        = f.inner[sub_lo:sub_hi],
				lo             = m.lo,
				hi             = m.hi,
				at             = m.lo,
				parent_rec_idx = -1,
				parent_rew_idx = -1,
			}) or_return
			continue
		}

		if f.i >= len(f.splices) {
			if f.at < f.hi {
				append(&buf, ..src[f.at:f.hi]) or_return
			}
			pop(&stack)
			continue
		}

		s := f.splices[f.i]
		if s.lo < f.at || s.lo > s.hi || s.hi > f.hi {
			return nil, nil, nil, refuse(.Layout_Reflow_Needed, "overlapping splices in reordered block", s.base_node, s.lo)
		}
		if s.lo > f.at {
			append(&buf, ..src[f.at:s.lo]) or_return
		}
		f.i += 1
		f.at = s.hi

		if len(s.moves) == 0 {
			dst_lo := u64(len(buf))
			if len(s.text) > 0 {
				append(&buf, ..s.text) or_return
			}
			dst_hi := u64(len(buf))
			if len(stack) == 1 {
				append(&recs, Splice_Record{
					src_lo       = s.lo,
					src_hi       = s.hi,
					dst_lo       = dst_lo,
					dst_hi       = dst_hi,
					base_node    = s.base_node,
					subtree_only = .Subtree_Only in s.flags,
					full_rewalk  = .Full_Rewalk in s.flags,
				}) or_return
			}
			if .Rewritten in s.flags {
				append(&rew, Byte_Range{dst_lo, dst_hi}) or_return
			}
			continue
		}

		// Absorb only splices strictly starting inside `[s.lo, s.hi)` so sibling insertions at `s.hi` stay outside.
		j := f.i
		for j < len(f.splices) && f.splices[j].lo < s.hi {
			if f.splices[j].hi > s.hi {
				return nil, nil, nil, refuse(.Layout_Reflow_Needed, "inner splice straddles move block", f.splices[j].base_node, f.splices[j].lo)
			}
			j += 1
		}
		inner := f.splices[f.i:j]
		f.i = j
		dst_lo := u64(len(buf))
		rec_idx, rew_idx := -1, -1
		if len(stack) == 1 {
			append(&recs, Splice_Record{
				src_lo       = s.lo,
				src_hi       = s.hi,
				dst_lo       = dst_lo,
				dst_hi       = dst_lo,
				base_node    = s.base_node,
				subtree_only = false,
				full_rewalk  = .Full_Rewalk in s.flags,
			}) or_return
			rec_idx = len(recs) - 1
		}
		if .Rewritten in s.flags {
			append(&rew, Byte_Range{dst_lo, dst_lo}) or_return
			rew_idx = len(rew) - 1
		}
		f.in_move, f.moves, f.inner, f.m_idx, f.parent_rec_idx, f.parent_rew_idx = true, s.moves, inner, 0, rec_idx, rew_idx
	}

	return docbuf.take_slice(&buf), docbuf.take_slice(&recs), docbuf.take_slice(&rew), nil
}

// Common line/whitespace/text utilities shared across composers.

line_start :: proc "contextless" (src: []u8, p: u64) -> u64 {
	i := min(p, u64(len(src)))
	for i > 0 && src[i - 1] != '\n' {
		i -= 1
	}
	return i
}

next_line :: proc "contextless" (src: []u8, p: u64) -> u64 {
	i := min(p, u64(len(src)))
	for i < u64(len(src)) && src[i] != '\n' {
		i += 1
	}
	return min(i + 1, u64(len(src)))
}

skip_hws :: proc "contextless" (src: []u8, p, hi: u64) -> u64 {
	end := min(hi, u64(len(src)))
	q := min(p, end)
	for q < end && (src[q] == ' ' || src[q] == '\t') {
		q += 1
	}
	return q
}

trim_left_hws :: proc "contextless" (src: []u8, p: u64) -> u64 {
	q := min(p, u64(len(src)))
	for q > 0 && (src[q - 1] == ' ' || src[q - 1] == '\t') {
		q -= 1
	}
	return q
}

first_on_line :: proc "contextless" (src: []u8, p: u64) -> bool {
	return skip_hws(src, line_start(src, p), p) == p
}

line_indent :: proc "contextless" (src: []u8, pos: u64) -> string {
	ls := line_start(src, pos)
	return string(src[ls:skip_hws(src, ls, u64(len(src)))])
}

detect_eol :: proc "contextless" (src: []u8) -> string {
	if i := kernel.index_byte(src[:min(len(src), 65536)], '\n'); i > 0 && src[i - 1] == '\r' {
		return "\r\n"
	}
	return "\n"
}

@(private = "file", rodata)
INDENT_SPACES := "        "

default_indent_unit :: proc "contextless" (opts: Options) -> string {
	if opts.tab {
		return "\t"
	}
	if opts.indent >= 1 && opts.indent <= 8 {
		return INDENT_SPACES[:opts.indent]
	}
	return INDENT_SPACES[:2]
}

// Temporary decoded text of a base tape node or token.
// Borrows directly from `doc.src` when `buf == nil`; otherwise owns `buf` on the caller's allocator.
Tmp_Text :: struct {
	text: string,
	buf:  []u8,
}

@(require_results)
decode_token_text_tmp :: proc(doc: ^tape.Document, t: tape.Token, allocator: runtime.Allocator) -> (res: Tmp_Text, err: runtime.Allocator_Error) {
	s, owned, st := tape.decode_text(doc, t, nil, allocator)
	if st == .Out_Of_Memory {
		return {}, .Out_Of_Memory
	}
	if st != .Ok {
		return {}, nil
	}
	return {text = s, buf = owned}, nil
}

@(require_results)
decode_node_text_tmp :: proc(doc: ^tape.Document, at: tape.Node_Index, allocator: runtime.Allocator) -> (Tmp_Text, runtime.Allocator_Error) {
	if doc == nil || at == tape.NO_NODE || u64(at) >= u64(len(doc.nodes)) {
		return {}, nil
	}
	return decode_token_text_tmp(doc, doc.nodes[at], allocator)
}

free_tmp_text :: proc(k: Tmp_Text, allocator: runtime.Allocator) {
	if k.buf != nil {
		delete(k.buf, allocator)
	}
}

// Returns the authored byte range `[lo, hi)` of a base node in `doc.src`.
@(require_results)
node_byte_span :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> (lo, hi: u64, ok: bool) {
	if doc == nil || at == tape.NO_NODE || u64(at) >= u64(len(doc.nodes)) {
		return 0, 0, false
	}
	t := doc.nodes[at]
	if t.kind >= .Array {
		if doc.format == nil || doc.format.close_end == nil {
			return 0, 0, false
		}
		end, cok := doc.format.close_end(doc, at)
		return t.lo, end, cok
	}
	head, tail: u8
	if doc.format != nil && doc.format.bounds != nil {
		head, tail = doc.format.bounds(doc.src, t)
	}
	return t.lo - u64(head), t.lo + u64(t.n) + u64(tail), true
}

// Validates a reorder permutation `order` over `len(deleted)` original items plus `insert_count` inserts.
@(require_results)
validate_order :: proc(order: []u32, deleted: []bool, insert_count: int, allocator: runtime.Allocator) -> Error {
	n := len(deleted)
	if insert_count < 0 || n > max(int) - insert_count {
		return refuse(.Bad_Order, "reorder index invalid, duplicated, or names a removed member")
	}
	total := n + insert_count
	seen: []bool
	if total > 0 {
		seen = make([]bool, total, allocator) or_return
		if len(seen) < total {
			return .Out_Of_Memory
		}
	}
	defer delete(seen, allocator)
	for raw in order {
		if u64(raw) >= u64(total) {
			return refuse(.Bad_Order, "reorder index invalid, duplicated, or names a removed member")
		}
		k := int(raw)
		if seen[k] || (k < n && deleted[k]) {
			return refuse(.Bad_Order, "reorder index invalid, duplicated, or names a removed member")
		}
		seen[k] = true
	}
	expected := insert_count
	for d in deleted {
		if !d {
			expected += 1
		}
	}
	if len(order) != expected {
		return refuse(.Bad_Order, "reorder does not name every surviving member and insert exactly once")
	}
	return nil
}

push_splice :: proc(
	splices: ^[dynamic]Splice,
	lo, hi: u64,
	text: []u8 = nil,
	base_node := tape.NO_NODE,
	subtree_only := false,
	full_rewalk := false,
	rewritten := false,
	moves: []Move = nil,
	end_insert := false,
) -> runtime.Allocator_Error {
	flags: Splice_Flags
	if subtree_only {
		flags += {.Subtree_Only}
	}
	if full_rewalk {
		flags += {.Full_Rewalk}
	}
	if rewritten {
		flags += {.Rewritten}
	}
	if end_insert {
		flags += {.End_Insert}
	}
	_, err := append(splices, Splice{
		lo        = lo,
		hi        = hi,
		text      = text,
		seq       = len(splices),
		moves     = moves,
		base_node = base_node,
		flags     = flags,
	})
	return err
}

push_move_str :: proc(moves: ^[dynamic]Move, s: string, allocator: runtime.Allocator) -> runtime.Allocator_Error {
	b := alloc_exact_slice(transmute([]u8)s, allocator) or_return
	if _, err := append(moves, Move{text = b, written = true}); err != nil {
		delete(b, allocator)
		return err
	}
	return nil
}

push_move_nl_indent :: proc(moves: ^[dynamic]Move, eol, indent: string, comma: bool, allocator: runtime.Allocator) -> runtime.Allocator_Error {
	extra := 1 if comma else 0
	if len(eol) > max(int) - len(indent) - extra {
		return .Out_Of_Memory
	}
	b := alloc_exact_uninit(u8, extra + len(eol) + len(indent), allocator) or_return
	w := 0
	if comma {
		b[0] = ','
		w = 1
	}
	w += copy(b[w:], eol)
	copy(b[w:], indent)
	if _, err := append(moves, Move{text = b, written = true}); err != nil {
		delete(b, allocator)
		return err
	}
	return nil
}

@(require_results)
alloc_exact_uninit :: proc($T: typeid, count: int, allocator: runtime.Allocator) -> (out: []T, err: runtime.Allocator_Error) {
	if count <= 0 {
		return nil, nil
	}
	when size_of(T) > 0 {
		if count > max(int) / size_of(T) {
			return nil, .Out_Of_Memory
		}
	}
	raw := tape.alloc_exact(count * size_of(T), align_of(T), allocator) or_return
	return ([^]T)(raw_data(raw))[:count], nil
}

@(private)
@(require_results)
alloc_exact_slice :: proc(items: []$T, allocator: runtime.Allocator) -> (out: []T, err: runtime.Allocator_Error) {
	if len(items) == 0 {
		return nil, nil
	}
	out = alloc_exact_uninit(T, len(items), allocator) or_return
	copy(out, items)
	return out, nil
}

@(require_results)
find_edited_child :: proc "contextless" (ov: ^Overlay, base_node: tape.Node_Index) -> (Handle, ^Edit_Node, bool) {
	if ch, has := ov.by_base[base_node]; has {
		if cn, ok := get_node(ov, ch); ok && cn.has_edits {
			return ch, cn, true
		}
	}
	return NO_HANDLE, nil, false
}

@(require_results)
base_item_comment_bounds :: proc "contextless" (doc: ^tape.Document, vn: tape.Node_Index, lo, hi: u64) -> (head_lo, inline_hi: u64) {
	head_lo, inline_hi = lo, hi
	for f in tape.facts_of(doc, vn) {
		if f.kind == .Comment && f.lo < head_lo {
			head_lo = f.lo
		} else if f.kind == .Comment_Inline && f.lo + u64(f.n) > inline_hi {
			inline_hi = f.lo + u64(f.n)
		}
	}
	return head_lo, inline_hi
}

@(require_results)
base_delta_status :: proc "contextless" (d: ^Container_Delta, key: string, idx: u32, is_obj: bool) -> (deleted: bool, renamed_to: string, renamed: bool) {
	if d == nil {
		return false, "", false
	}
	if !is_obj {
		return slice.contains(d.deleted_indices[:], idx), "", false
	}
	if slice.contains(d.deleted_keys[:], key) {
		return true, "", false
	}
	for r in d.renamed_members {
		if r.old_key == key {
			return false, r.new_key, true
		}
	}
	return false, "", false
}

@(require_results)
comment_delete_span :: proc "contextless" (src: []u8, lo, hi: u64, inline: bool) -> (u64, u64) {
	if inline {
		return trim_left_hws(src, lo), hi
	}
	if first_on_line(src, lo) {
		q := hi
		for q < u64(len(src)) && (src[q] == ' ' || src[q] == '\t' || src[q] == '\r') {
			q += 1
		}
		if q < u64(len(src)) && src[q] == '\n' {
			return line_start(src, lo), q + 1
		}
	}
	return lo, hi
}

// Callbacks and configuration for `run_text_commit`.
Text_Composer :: struct {
	target:             ^tape.Format,
	extra_clean:        bool,
	req_root:           tape.Kind, // `.End` to accept any root kind
	root_msg:           string,
	scratch_block_size: uint, // defaults to 4096 when 0
	validate:           proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> tape.Error,
	validate_data:      rawptr,
	fast_emit:          proc(user: rawptr, ov: ^Overlay, doc: ^tape.Document, splices: ^[dynamic]Splice, scratch: runtime.Allocator) -> (ok: bool, err: Error),
	struct_emit:        proc(user: rawptr, ov: ^Overlay, doc: ^tape.Document, eol: string, splices: ^[dynamic]Splice, dropped: ^tape.Facts, scratch: runtime.Allocator) -> Error,
	on_splice_error:    proc(user: rawptr, serr: Error, allocator: runtime.Allocator) -> (Commit_Result, Error),
	frag_check:         proc(user: rawptr, out: []u8, recs: []Splice_Record, scratch: runtime.Allocator) -> (need_full: bool, err: Error),
	user:               rawptr,
}

// Shared text-composer commit runner: guards clean overlays, runs fast/structural emitters on a
// scratch arena, applies splices, and validates modified fragments or the full output.
@(require_results)
run_text_commit :: proc(ov: ^Overlay, tc: ^Text_Composer, opts: Options, allocator: runtime.Allocator) -> (res: Commit_Result, err: Error) {
	fast, target, fast_res, gerr := commit_guard(ov, tc.target, opts, tc.extra_clean, tc.validate, tc.validate_data, allocator)
	if gerr != nil {
		return {}, gerr
	}
	if fast {
		return fast_res, nil
	}
	doc := ov.base
	if tc.req_root != .End && ov.root != NO_HANDLE && node_kind(ov, ov.root) != tc.req_root {
		return {}, refuse(.Root_Shape, tc.root_msg, tape.ROOT)
	}

	block_size := tc.scratch_block_size if tc.scratch_block_size > 0 else 4096
	arena := runtime.Arena{backing_allocator = allocator, minimum_block_size = block_size}
	defer runtime.arena_destroy(&arena)
	scratch := runtime.arena_allocator(&arena)

	splices := make([dynamic]Splice, 0, max(8, overlay_node_count(ov)), scratch) or_return
	dropped: tape.Facts
	used_fast := false
	if tc.fast_emit != nil && !ov.has_structural {
		used_fast = tc.fast_emit(tc.user, ov, doc, &splices, scratch) or_return
	}
	if !used_fast {
		if ov.unlinked_parents {
			ensure_linked(ov) or_return
		}
		if tc.struct_emit != nil {
			tc.struct_emit(tc.user, ov, doc, detect_eol(doc.src), &splices, &dropped, scratch) or_return
		}
	}

	out, recs, rew, serr := apply_splices(doc.src, splices[:], allocator)
	if serr != nil {
		delete(out, allocator)
		delete(recs, allocator)
		delete(rew, allocator)
		if tc.on_splice_error != nil {
			return tc.on_splice_error(tc.user, serr, allocator)
		}
		return {}, serr
	}
	defer if err != nil {
		delete(out, allocator)
		delete(recs, allocator)
		delete(rew, allocator)
	}
	if tc.validate != nil {
		need_full := target != doc.format || len(recs) == 0 || tc.frag_check == nil
		if !need_full {
			for rec in recs {
				if !rec.subtree_only || rec.full_rewalk {
					need_full = true
					break
				}
			}
		}
		if !need_full {
			need_full = tc.frag_check(tc.user, out, recs, scratch) or_return
		}
		if need_full {
			if verr := tc.validate(tc.validate_data, out, scratch); verr != nil {
				return {}, convert_tape_error(verr)
			}
		}
	}
	return Commit_Result{bytes = out, dropped = dropped, rewritten = rew, splices = recs, allocator = allocator}, nil
}

// Removes splices contained in `[lo, hi]` from `splices` (optionally preserving a splice at `hi` owned by
// `keep_at_hi_node`). Does not free `s.text` or `s.moves`, because composer splices may borrow `Edit_Node`
// storage or live in `run_text_commit`'s scratch arena.
drop_splices_in_range :: proc(splices: ^[dynamic]Splice, lo, hi: u64, keep_at_hi_node := tape.NO_NODE) {
	w := 0
	for s in splices^ {
		inside := s.lo >= lo && s.hi <= hi && !(keep_at_hi_node != tape.NO_NODE && s.base_node == keep_at_hi_node && s.lo == hi)
		if inside {
			continue
		}
		splices[w] = s
		w += 1
	}
	resize(splices, w)
}

@(require_results)
make_deleted_flags :: proc(items: []$T, allocator: runtime.Allocator) -> (flags: []bool, err: runtime.Allocator_Error) {
	if len(items) == 0 {
		return nil, nil
	}
	flags = make([]bool, len(items), allocator) or_return
	if len(flags) < len(items) {
		return nil, .Out_Of_Memory
	}
	for it, i in items {
		flags[i] = it.deleted
	}
	return flags, nil
}

@(require_results)
collect_base_facts :: proc(doc: ^tape.Document, node: tape.Node_Index, kind: tape.Fact_Kind, allocator: runtime.Allocator) -> (existing: [dynamic]tape.Fact, err: runtime.Allocator_Error) {
	existing = make([dynamic]tape.Fact, 0, 4, allocator) or_return
	defer if err != nil {
		delete(existing)
	}
	for bf in tape.facts_of(doc, node) {
		if bf.kind == kind {
			append(&existing, bf) or_return
		}
	}
	return existing, nil
}

@(private = "file", rodata)
HEX_DIGITS := "0123456789abcdef"

// Appends a quoted escaped string (JSON or TOML basic string) to `out`.
append_quoted_escaped :: proc(out: ^[dynamic]u8, s: string, quote: u8, escape_del := true) -> runtime.Allocator_Error {
	reserve(out, len(out) + len(s) + 2) or_return
	append(out, quote) or_return
	bytes := transmute([]u8)s
	run := 0
	for c, i in bytes {
		esc: string
		switch c {
		case '\\': esc = `\\`
		case '\b': esc = `\b`
		case '\f': esc = `\f`
		case '\n': esc = `\n`
		case '\r': esc = `\r`
		case '\t': esc = `\t`
		case:
			if c != quote && c >= 0x20 && !(escape_del && c == 0x7F) {
				continue
			}
		}
		if i > run {
			append(out, ..bytes[run:i]) or_return
		}
		if len(esc) > 0 {
			append(out, esc) or_return
		} else if c == quote {
			append(out, '\\', quote) or_return
		} else {
			append(out, `\u00`) or_return
			append(out, HEX_DIGITS[c >> 4], HEX_DIGITS[c & 0xF]) or_return
		}
		run = i + 1
	}
	if run < len(bytes) {
		append(out, ..bytes[run:]) or_return
	}
	append(out, quote) or_return
	return nil
}
