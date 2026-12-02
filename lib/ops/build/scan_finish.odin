package build

import "base:runtime"
import "core:slice"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Maximum answer count or missing-name byte total that fits both `int` (for `tape.partial_block`) and `u32` (for
// `tape.Partial.starts` and `tape.Missing_Name.lo`/`n`).
@(private = "file")
MAX_U32_INT :: min(u64(max(u32)), u64(max(int)))

// Partial-document finalization for `Scanner`: packs per-path answers, kept children, and missing key names into one
// `tape.Partial` block, expanding any replayed `.Columns` prefix records in document order.
// `#no_bounds_check` invariants guaranteed by `Scanner`:
// - `a.path < u32(len(h.demand.paths))` for every `a in answers`;
// - when `h.record.replayed > 0`: `int(h.record.answers) <= len(answers)`, `int(h.record.missing) <= len(missing)`,
//   `!h.demand.limited`, and `h.kept.len == 0` (guaranteed by `scan_learn_record`);
// - when `h.demand.limited`: `len(made) == len(h.demand.paths)`;
// - `h.kept` is already sorted ascending by `node`.
@(private, require_results)
scan_lists :: proc(h: ^Scanner, doc: ^tape.Document, answers: []Scan_Answer, missing: []Scan_Missing, made: []u32) -> runtime.Allocator_Error #no_bounds_check {
	allocator := doc.allocator
	paths := len(h.demand.paths)
	// Fast path for clean single-path scans without replay, limits, dead answers, out-of-order closes, or missing names.
	if paths == 1 && h.record.replayed == 0 && !h.demand.limited && !h.has_dead && !h.unordered && len(missing) == 0 {
		if u64(len(answers)) > MAX_U32_INT {
			return .Out_Of_Memory
		}
		x := tape.partial_block(1, len(answers), int(h.kept.len), 0, 0, h.dups, allocator) or_return
		x.facts = h.facts
		doc.partial = x
		dst := raw_data(x.answers)
		for a, i in answers {
			dst[i] = {a.node, a.outcome}
		}
		x.starts[1] = u32(len(answers))
		if h.kept.len > 0 {
			runtime.mem_copy_non_overlapping(raw_data(x.kept), h.kept.data, int(h.kept.len) * size_of(Scan_Kept))
		}
		return nil
	}
	// Fast path for the common single-record / empty / 1-answer scans without replay or limits.
	if h.record.replayed == 0 && !h.demand.limited && h.kept.len == 0 && len(answers) <= 1 && len(missing) <= 1 && (len(answers) == 0 || !answers[0].dead) {
		names := len(missing[0].name) if len(missing) == 1 else 0
		if u64(names) > MAX_U32_INT {
			return .Out_Of_Memory
		}
		x := tape.partial_block(paths, len(answers), 0, len(missing), names, h.dups, allocator) or_return
		x.facts = h.facts
		doc.partial = x
		if len(answers) == 1 {
			a := answers[0]
			for p in int(a.path) + 1 ..= paths {
				x.starts[p] = 1
			}
			x.answers[0] = {a.node, a.outcome}
		}
		if len(missing) == 1 {
			m := missing[0]
			x.missing[0] = {m.node, 0, u32(len(m.name))}
			copy(x.names, m.name)
		}
		return nil
	}

	Part :: struct {
		answers: []Scan_Answer,
		missing: []Scan_Missing,
		rounds:  u64,
		step:    tape.Node_Index,
	}
	parts_buf: [2]Part
	parts: []Part
	tail_answers := answers
	tail_missing := missing
	live := u64(0)
	if r := &h.record; r.replayed > 0 {
		rounds := u64(r.replayed) + 1
		first, first_missing := answers[:r.answers], missing[:r.missing]
		tail_answers, tail_missing = answers[len(first):], missing[len(first_missing):]
		parts_buf = {{first, first_missing, rounds, tape.Node_Index(r.size)}, {tail_answers, tail_missing, 1, 0}}
		parts = parts_buf[:]
		for a in first {
			live += rounds * u64(!a.dead)
		}
	} else {
		parts_buf[0] = {answers, missing, 1, 0}
		parts = parts_buf[:1]
	}

	unordered := false
	if h.record.replayed == 0 && !h.demand.limited && !h.has_dead && !h.unordered {
		live = u64(len(tail_answers))
	} else {
		for a, i in tail_answers {
			live += u64(!a.dead)
			unordered ||= i > 0 && a.pos < tail_answers[i - 1].pos
		}
	}
	if unordered {
		slice.stable_sort_by(tail_answers, proc(a, b: Scan_Answer) -> bool { return a.pos < b.pos })
	}
	if h.demand.limited {
		runtime.mem_zero(raw_data(made), len(made) * size_of(u32))
		for &a in answers {
			if limit := h.demand.paths[a.path].limit; !a.dead && limit > 0 {
				a.dead = made[a.path] == limit
				made[a.path] += u32(!a.dead)
				live -= u64(a.dead)
			}
		}
	}

	n_missing, names := u64(0), u64(0)
	for part in parts {
		n_missing += part.rounds * u64(len(part.missing))
		part_names := u64(0)
		for m in part.missing {
			if u64(len(m.name)) > MAX_U32_INT - part_names {
				return .Out_Of_Memory
			}
			part_names += u64(len(m.name))
		}
		if part_names > 0 && (part.rounds > MAX_U32_INT || part_names > (MAX_U32_INT - names) / part.rounds) {
			return .Out_Of_Memory
		}
		names += part.rounds * part_names
	}
	if live > MAX_U32_INT || n_missing > u64(max(int)) {
		return .Out_Of_Memory
	}
	x := tape.partial_block(paths, int(live), int(h.kept.len), int(n_missing), int(names), h.dups, allocator) or_return
	x.facts = h.facts
	doc.partial = x

	dst := raw_data(x.answers)
	if paths == 1 {
		n := u32(0)
		for part in parts {
			for k in 0 ..< part.rounds {
				shift := tape.Node_Index(k) * part.step
				for a in part.answers {
					if !a.dead {
						dst[n] = {a.node + shift, a.outcome}
						n += 1
					}
				}
			}
		}
		x.starts[1] = n
	} else if paths > 1 {
		for part in parts {
			for a in part.answers {
				x.starts[a.path + 1] += u32(part.rounds) * u32(!a.dead)
			}
		}
		for p in 0 ..< paths {
			x.starts[p + 1] += x.starts[p]
		}
		for part in parts {
			for k in 0 ..< part.rounds {
				shift := tape.Node_Index(k) * part.step
				for a in part.answers {
					if !a.dead {
						dst[x.starts[a.path]] = {a.node + shift, a.outcome}
						x.starts[a.path] += 1
					}
				}
			}
		}
		copy(x.starts[1:], x.starts[:paths])
		x.starts[0] = 0
	}

	#assert(size_of(Scan_Kept) == size_of(type_of(x.kept[0])))
	#assert(offset_of(Scan_Kept, node) == offset_of(type_of(x.kept[0]), node))
	#assert(offset_of(Scan_Kept, index) == offset_of(type_of(x.kept[0]), index))
	if h.kept.len > 0 {
		runtime.mem_copy_non_overlapping(raw_data(x.kept), h.kept.data, int(h.kept.len) * size_of(Scan_Kept))
	}
	if n_missing > 0 {
		for i in 1 ..< len(tail_missing) {
			if tail_missing[i].node < tail_missing[i - 1].node {
				slice.stable_sort_by(tail_missing, proc(a, b: Scan_Missing) -> bool { return a.node < b.node })
				break
			}
		}
		at, i := 0, 0
		for part in parts {
			for k in 0 ..< part.rounds {
				shift := tape.Node_Index(k) * part.step
				for m in part.missing {
					x.missing[i] = {m.node + shift, u32(at), u32(len(m.name))}
					copy(x.names[at:], m.name)
					at += len(m.name)
					i += 1
				}
			}
		}
	}
	return nil
}

// Fact (comment, tag, anchor, alias, attribute, instruction, doctype, directive) tracking for `Scanner` when
// `Demand.facts` is set.

// Keeps metadata fact `t` for a node the scan keeps: a leading fact waits for the next value (past the key's node when
// `h.has_key`), an inline comment attaches to the preceding value unless the walk passed it unstored, and a foot
// attaches to the open container (or waits for the value after a key). `.Stop` when memory for the facts is refused.
// `#no_bounds_check` invariant: when `builder_fact` returns `.Next`, it just appended an entry so `len(h.b.doc.facts) >= 1`.
@(private, cold)
scan_fact :: #force_no_inline proc "contextless" (h: ^Scanner, s: hook.Regs, t: tape.Token) -> hook.Action #no_bounds_check {
	switch t.role {
	case .Value, .Key:
		return .Next
	case .Comment_Foot, .Instruction_Foot, .Comment, .Tag, .Tag_Number, .Anchor, .Alias, .Attribute, .Namespace, .Instruction, .Doctype:
		at := builder_cursor(&h.b, s)
		if h.wait_at != at {
			h.wait_at, h.wait_from = at, len(h.b.doc.facts)
		}
		a := builder_fact(&h.b, s.a, s.b, t)
		// After a key, the token is its value, stored past the key's node.
		if a == .Next && h.has_key {
			h.b.doc.facts[len(h.b.doc.facts) - 1].node = at + 1
		}
		return a
	case .Comment_Inline:
		if h.passed == builder_cursor(&h.b, s) {
			return .Next
		}
	case .Directive:
	}
	return builder_fact(&h.b, s.a, s.b, t)
}

// Records that the walk passed an unstored value at cursor `at`, and drops any facts waiting at `at` (including
// leaf-element feet; container feet are finalized before `scanner_close` clears `wait_at`).
// `#no_bounds_check` invariant: `h.wait_from <= len(h.b.doc.facts)` (facts only grow until `scan_check_facts`).
@(private, cold)
scan_pass_facts :: #force_no_inline proc "contextless" (h: ^Scanner, at: tape.Node_Index) #no_bounds_check {
	h.passed = at
	if at != h.wait_at {
		return
	}
	for &f in h.b.doc.facts[h.wait_from:] {
		#partial switch f.kind {
		case .Comment, .Tag, .Tag_Number, .Anchor, .Alias, .Attribute, .Namespace, .Instruction, .Doctype, .Comment_Foot, .Instruction_Foot:
			f.node = tape.NO_NODE
		}
	}
	h.wait_at = tape.NO_NODE
}

// Drops facts whose node the scan did not keep (such as facts before an unstored/dropped value or on an unkept root)
// and rebuilds `doc.present` for surviving entries. Frees `h.b.facts` immediately when nothing survives.
// `#no_bounds_check` invariant: `kept <= index < len(facts)` on every write and `kept <= len(facts)` at the end.
@(private, cold)
scan_check_facts :: proc "contextless" (h: ^Scanner, regs: hook.Regs) #no_bounds_check {
	count := uint(builder_cursor(&h.b, regs))
	facts := h.b.doc.facts
	kept := 0
	h.b.doc.present = {}
	// Trailing comments/instructions/doctypes past the last kept node belong to the root when the whole text was read.
	trailing := count > 0 && .Stopped not_in h.flags && h.end_of != .Settled
	for f in facts {
		node := uint(f.node)
		in_nodes := node < count
		if !in_nodes && !(trailing && node == count && (f.kind == .Comment || f.kind == .Instruction || f.kind == .Doctype)) {
			continue
		}
		facts[kept] = f
		kept += 1
		// A trailing `.Instruction` at `count` becomes `.Instruction_Foot` in `builder_place_comments`, which sets its bit.
		if f.kind != .Comment && (in_nodes || f.kind != .Instruction) {
			h.b.doc.present += {f.kind}
		}
	}
	if kept == 0 {
		context = h.b.ctx
		delete(h.b.facts, h.b.doc.allocator)
		h.b.facts, h.b.doc.facts = nil, nil
	} else {
		h.b.doc.facts = facts[:kept]
	}
}
