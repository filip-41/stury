package edit

import "base:runtime"
import base_sort "stury:lib/base/sort"
import "stury:lib/core/docbuf"
import "stury:lib/core/tape"

// Byte-level splice engine: sorts and applies non-overlapping replacements and move-blocks
// iteratively, recording exact `Splice_Record` and `rewritten` output ranges.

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

@(private = "file")
is_hws_rewalk_splice :: #force_inline proc "contextless" (s: Splice, src_len: u64) -> bool {
	return len(s.moves) == 0 &&
		.Full_Rewalk in s.flags && .Subtree_Only not_in s.flags && .Rewritten not_in s.flags &&
		s.lo < s.hi && s.hi <= src_len
}

// Shifts a pure-deletion `.Full_Rewalk` splice right across a leading horizontal-whitespace prefix
// `[s.lo, target_lo)` when identical whitespace immediately follows `s.hi`, preserving exact output
// bytes while clearing a sibling insertion or move boundary at `target_lo`.
@(private = "file")
try_shift_hws_delete :: proc "contextless" (src: []u8, s: ^Splice, target_lo: u64) -> bool #no_bounds_check {
	if target_lo <= s.lo || target_lo >= s.hi || s.hi > u64(len(src)) {
		return false
	}
	d := target_lo - s.lo
	if s.hi + d > u64(len(src)) {
		return false
	}
	for k := u64(0); k < d; k += 1 {
		b := src[s.lo + k]
		if (b != ' ' && b != '\t') || src[s.hi + k] != b {
			return false
		}
	}
	s.lo = target_lo
	s.hi += d
	return true
}

@(private = "file")
shift_straddling_hws_deletes :: proc(src: []u8, splices: []Splice, allocator: runtime.Allocator) -> Error {
	src_len := u64(len(src))
	for _ in 0 ..< len(splices) {
		shifted := false
		for i in 0 ..< len(splices) {
			if len(splices[i].moves) > 0 {
				for m in splices[i].moves {
					if m.written || m.lo >= m.hi {
						continue
					}
					for &s in splices {
						if is_hws_rewalk_splice(s, src_len) && len(s.text) == 0 && try_shift_hws_delete(src, &s, m.lo) {
							shifted = true
						}
					}
				}
				continue
			}
			if !is_hws_rewalk_splice(splices[i], src_len) || len(splices[i].text) != 0 {
				continue
			}
			if i + 1 < len(splices) && try_shift_hws_delete(src, &splices[i], splices[i + 1].lo) {
				shifted = true
				continue
			}
			if i > 0 && len(splices[i - 1].moves) == 0 && try_shift_hws_delete(src, &splices[i], splices[i - 1].hi) {
				shifted = true
			}
		}
		if !shifted {
			break
		}
		sort_splices(splices, allocator) or_return
	}
	return nil
}

// Applies `splices` to `src` into a fresh byte buffer from `allocator`, recording output `Splice_Record`s
// and `rewritten` ranges. Sorts `splices` in place.
@(require_results)
apply_splices :: proc(src: []u8, splices: []Splice, allocator: runtime.Allocator) -> (out: []u8, records: []Splice_Record, rewritten: []Byte_Range, err: Error) {
	src_len := u64(len(src))
	multi := len(splices) > 1
	has_moves, has_hws_del, strictly_sorted, prev_lo := false, false, true, u64(0)
	for &s, i in splices {
		if len(s.moves) > 0 {
			has_moves = true
		} else if multi && is_hws_rewalk_splice(s, src_len) {
			if len(s.text) == 0 {
				has_hws_del = true
			} else {
				// Trim unchanged leading horizontal whitespace from `.Full_Rewalk` non-move replacements so
				// line-start comment edits do not falsely overlap sibling insertions or move blocks.
				max_k := min(s.hi - s.lo, u64(len(s.text)))
				k := u64(0)
				for k < max_k {
					b := src[s.lo + k]
					if (b != ' ' && b != '\t') || s.text[k] != b {
						break
					}
					k += 1
				}
				if k > 0 {
					s.lo += k
					s.text = s.text[k:]
					if len(s.text) == 0 && s.lo < s.hi {
						has_hws_del = true
					}
				}
			}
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
	if has_hws_del {
		shift_straddling_hws_deletes(src, splices, allocator) or_return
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
	base_sort.by_with_data(order, proc(i, j: int, user: rawptr) -> bool {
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

// Iterative move-splice applicator (explicit heap stack).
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
	extra, n_rewritten := u64(0), 0
	for s in splices {
		extra += u64(len(s.text))
		for m in s.moves {
			extra += u64(len(m.text)) if m.written else 0
		}
		n_rewritten += int(.Rewritten in s.flags)
	}
	init_cap := len(src) + int(min(extra, u64(max(int) - len(src))))
	buf: [dynamic]u8
	buf.allocator = allocator
	if init_cap > 0 {
		non_zero_reserve(&buf, init_cap) or_return
		if cap(buf) < init_cap {
			return nil, nil, nil, .Out_Of_Memory
		}
	}
	defer delete(buf)
	recs: [dynamic]Splice_Record
	recs.allocator = allocator
	if len(splices) > 0 {
		non_zero_reserve(&recs, len(splices)) or_return
		if cap(recs) < len(splices) {
			return nil, nil, nil, .Out_Of_Memory
		}
	}
	defer delete(recs)
	rew: [dynamic]Byte_Range
	rew.allocator = allocator
	if n_rewritten > 0 {
		non_zero_reserve(&rew, n_rewritten) or_return
		if cap(rew) < n_rewritten {
			return nil, nil, nil, .Out_Of_Memory
		}
	}
	defer delete(rew)
	stack: [dynamic]Frame
	stack.allocator = allocator
	non_zero_reserve(&stack, 16) or_return
	if cap(stack) < 16 {
		return nil, nil, nil, .Out_Of_Memory
	}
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

		// Absorb only splices starting inside `[s.lo, s.hi)` so sibling insertions at `s.hi` stay outside.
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
