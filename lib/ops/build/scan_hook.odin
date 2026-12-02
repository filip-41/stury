package build

import "base:intrinsics"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Hot per-token walk hooks, key matching, and inline scalar/container fast paths for `Scanner`.

// Takes a walk's token into the partial document.
scanner_hook :: #force_inline proc "contextless" (h: ^Scanner, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	return scanner_take(h, s, t, false, false)
}

// `scanner_hook` for a walk that passes a member no step takes at its key (e.g. HTML, TOML, XML, YAML), without
// `.Columns` fixed-record replay.
scanner_key_skip_hook :: #force_inline proc "contextless" (h: ^Scanner, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	return scanner_take(h, s, t, true, false)
}

// `scanner_key_skip_hook` for a `.Columns` positional walk (DSV) that also tracks `dropped` counts and replays fixed
// records from the first record.
scanner_columns_hook :: #force_inline proc "contextless" (h: ^Scanner, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	return scanner_take(h, s, t, true, true)
}

// `#no_bounds_check` invariants guaranteed by the walk protocol and `scanner_start`:
// - On `.Key`, `h.frames.len >= 1` (keys only arrive inside an open object frame);
// - On values with `s.c > 0 && !(.Forced in h.flags)`, `s.c <= u64(h.frames.len)`;
// - `h.picks.cap >= len(h.demand.edges) + 1`, so `h.picks.len < h.picks.cap` on every distinct-edge pick;
// - `t.lo + u64(t.n) <= u64(len(h.key_text))` for every undecoded key token.
@(private = "file")
scanner_take :: #force_inline proc "contextless" (h: ^Scanner, s: hook.Regs, t: tape.Token, $KEY_SKIP, $REPLAY: bool) -> (hook.Regs, hook.Action) #no_bounds_check {
	when REPLAY {
		// Every record of the root array after the first replays it, which reopens its frame.
		if .Ready in h.record.flags && t.kind == .Object && s.c == 1 {
			return scan_record_open(h, s, t)
		}
	}
	if t.role > .Key {
		if h.facts {
			return s, scan_fact(h, s, t)
		}
		return s, .Next
	}
	if intrinsics.expect(h.end_of == .Settled, false) {
		return s, read_rest(t)
	}
	// A key that no `Name` of the open object can match is passed without further work. So is a member no step took.
	// With `KEY_SKIP` and `key_skips`, in an object whose members no step takes, a member no step took is counted and
	// its value skipped at the key. Whether a step takes a member depends on its key and its place only, as `.Columns`
	// needs.
	when REPLAY {
		if .On in h.record.flags && t.kind != .End {
			return scan_record_token(h, s, t)
		}
	}
	if t.role == .Key {
		f := &h.frames.data[h.frames.len - 1]
		h.picks.len = 0
		if .Alls not_in f.flags {
			if scan_key_unmatched(h, f, t) {
				when KEY_SKIP {
					if .Passes in f.flags && h.key_skips {
						f.count += 1
						return s, .Skip
					}
				}
				return s, .Next
			}
			// Fast paths for short undecoded scalar keys in non-deep `.Passes` frames: check unmatched bitmasks first,
			// delay `h.key`/`h.has_key` until match, avoid `h.live`, and move duplicate/slow handling out-of-line.
			if f.u.obj.named != 0 && t.kind <= .Plain && !tape.text_decodes(t) && t.n <= 16 {
				e := f.u.obj.named - 1
				edge := &h.demand.edges[e]
				if name, ok := edge.step.(tape.Name); ok && scan_key_short_eq(h.key_text, t, string(name)) {
					scan_key_hit(h, f, t, e, edge.to, true)
				}
			} else if .Names in f.flags && t.kind <= .Plain && !tape.text_decodes(t) && t.n <= 16 {
				dm := h.demand
				node := &dm.nodes[h.live.data[f.live]]
				for e in node.edges ..< node.edges + node.n_edges {
					edge := &dm.edges[e]
					if name, ok := edge.step.(tape.Name); ok && scan_key_short_eq(h.key_text, t, string(name)) {
						scan_key_hit(h, f, t, e, edge.to, false)
						break
					}
				}
			} else {
				scan_key_slow(h, t)
			}
		} else if .All_One in f.flags {
			h.key = t
			h.key.spelling = tape.without_credit(h.key.spelling)
			h.has_key = true
			h.picks.data[0] = f.u.obj.all_to
			h.picks.len = 1
			return s, .Next
		} else {
			scan_key_slow(h, t)
		}
		when KEY_SKIP {
			if .Passes in f.flags && h.key_skips && h.picks.len == 0 {
				h.has_key = false
				f.count += 1
				return s, .Skip
			}
		}
		return s, .Next
	}
	if t.kind == .End {
		if h.end_of != .None {
			end := h.end_of
			h.end_of = .None
			if end == .Picked {
				return scan_past(h, s, list_slice(h.picks), s.c)
			}
			return s, .Next
		}
		when REPLAY {
			if .On in h.record.flags {
				return scan_record_close(h, s)
			}
		}
		return scanner_close(h, s, t.spelling, REPLAY)
	}
	if s.c > 0 && .Forced not_in h.flags {
		f := &h.frames.data[s.c - 1]
		if f.flags & {.Passes, .Indexed} != {} {
			if .Passes in f.flags && h.picks.len == 0 || .Indexed in f.flags && !scan_index_takes(f) {
				f.count += 1
				return scan_pass(h, s, t)
			}
			if (f.leaf != 0 || .Leaves in f.flags) && t.kind <= .Plain {
				return scan_leaf(h, s, t, f)
			}
		}
		if t.kind > .Plain && t.kind == f.element {
			return scan_reopen(h, s, t, f)
		}
	}
	if t.kind <= .Plain {
		return scanner_value(h, s, t, true)
	}
	return scanner_value(h, s, t, false)
}

// Inline equality check for an undecoded key token `t` of at most 16 bytes against `name`, with zero calls.
// Caller guarantees `!tape.text_decodes(t) && t.n <= 16 && t.lo + u64(t.n) <= u64(len(src))`.
@(private = "file", require_results)
scan_key_short_eq :: #force_inline proc "contextless" (src: []u8, t: tape.Token, name: string) -> bool #no_bounds_check {
	n := len(name)
	return int(t.n) == n && tape.raw_key_eq_short(raw_data(src)[t.lo:], raw_data(name), n)
}

// Records a matched key in a non-deep `.Passes` frame (`h.picks.len == 0` on entry); routes duplicates out-of-line.
@(private = "file")
scan_key_hit :: #force_inline proc "contextless" (h: ^Scanner, f: ^Scan_Frame, t: tape.Token, e, to: u32, tail_pop: bool) #no_bounds_check {
	if u32(h.marks[e] >> 32) != f.gen {
		f.unmet -= 1
		h.key = t
		h.key.spelling = tape.without_credit(h.key.spelling)
		h.has_key = true
		h.marks[e] = u64(f.gen) << 32 | u64(h.answers.len)
		h.picks.data[0] = to
		h.picks.len = 1
	} else {
		scan_key_dup(h, f, t, e, to, tail_pop)
	}
}

// Out-of-line duplicate key handling for fast `.Passes` frames.
@(private = "file", cold)
scan_key_dup :: #force_no_inline proc "contextless" (h: ^Scanner, f: ^Scan_Frame, t: tape.Token, e, to: u32, tail_pop: bool) #no_bounds_check {
	scan_name_meets(h, f, e, to, false, tail_pop)
	if h.picks.len != 0 {
		h.key = t
		h.key.spelling = tape.without_credit(h.key.spelling)
		h.has_key = true
	}
}

// Out-of-line key matching for multi-step frames, decoded or >16-byte keys, non-scalar keys, and duplicate keys.
@(private = "file", cold)
scan_key_slow :: #force_no_inline proc "contextless" (h: ^Scanner, t: tape.Token) #no_bounds_check {
	f := &h.frames.data[h.frames.len - 1]
	if f.u.obj.named != 0 {
		e := f.u.obj.named - 1
		edge := &h.demand.edges[e]
		if name, ok := edge.step.(tape.Name); ok && tape.key_names(h.b.doc.format, h.key_text, t, string(name)) {
			scan_name_meets(h, f, e, edge.to, false, true)
		}
	} else {
		scanner_key(h, f, t)
	}
	if h.picks.len != 0 || .Passes not_in f.flags {
		h.key = t
		h.key.spelling = tape.without_credit(h.key.spelling)
		h.has_key = true
	}
}

@(private = "file")
scanner_key :: #force_inline proc "contextless" (h: ^Scanner, f: ^Scan_Frame, t: tape.Token) #no_bounds_check {
	dm := h.demand
	for n in h.live.data[f.live:][:f.n_live] {
		node := dm.nodes[n]
		for e in node.edges ..< node.edges + node.n_edges {
			edge := &dm.edges[e]
			#partial switch step in edge.step {
			case tape.Name:
				if tape.key_names(h.b.doc.format, h.key_text, t, string(step)) {
					scan_name_meets(h, f, e, edge.to, .Deep in node.flags)
				}
			case tape.All:
				if all_takes(step.limit, f.count, true, h.dups) {
					scan_put(&h.picks, edge.to)
				}
			}
		}
	}
}

// Takes the member of the object `f` whose key the `Name` of demand edge `e`, to node `to`, reads: the first of its key,
// or under `.Last` one that takes back what the member before it answered.
@(private = "file")
scan_name_meets :: #force_inline proc "contextless" (h: ^Scanner, f: ^Scan_Frame, e, to: u32, deep: bool, tail_pop := false) #no_bounds_check {
	mark := h.marks[e]
	if u32(mark >> 32) != f.gen {
		f.unmet -= 1
	} else if !deep {
		// Past a `Descend` a `Name` takes each member of its key.
		switch name_take(h.dups, true) {
		case .Take:
		case .Pass:
			return
		case .Replace:
			scan_kill(h, int(u32(mark)), int(h.answers.len), to, tail_pop)
		}
	}
	h.marks[e] = u64(f.gen) << 32 | u64(h.answers.len)
	scan_put(&h.picks, to)
}

// Whether an `Index` step of the array `f` takes its next element. Caller guarantees `.Object not_in f.flags`.
@(private = "file", require_results)
scan_index_takes :: #force_inline proc "contextless" (f: ^Scan_Frame) -> bool {
	return f.count < f.u.arr.fills && (f.count >= 64 || f.u.arr.places & (1 << f.count) != 0)
}

// Whether no `Name` of the object `f` can match key `t`, because none has its length, its first byte or its last. A key
// that needs decoding is judged by its decoded length when its spelling holds an exact credit, otherwise never.
// `#no_bounds_check` invariant: `.Object in f.flags` and `t.lo + u64(t.n) <= u64(len(h.key_text))` when undecoded.
@(private = "file", require_results)
scan_key_unmatched :: #force_inline proc "contextless" (h: ^Scanner, f: ^Scan_Frame, t: tape.Token) -> bool #no_bounds_check {
	if tape.text_decodes(t) {
		if t.kind == .Number || t.spelling & tape.SPELLING_CREDIT_EXACT == 0 {
			return false
		}
		d := u64(t.n) - u64(tape.spelling_credit(t.spelling))
		return f.u.obj.lengths & (1 << (d & 63)) == 0
	}
	return f.u.obj.lengths & (1 << (t.n & 63)) == 0 || t.n > 0 && (f.u.obj.heads & (1 << (h.key_text[t.lo] & 63)) == 0 || f.u.obj.tails & (1 << (h.key_text[t.lo + u64(t.n) - 1] & 63)) == 0)
}

// Keeps a member no path takes of an object a `.Keys` grain keeps: its key, and its value `t`, a container as one
// unread node.
@(private)
scan_stub :: proc "contextless" (h: ^Scanner, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	h.has_key = false
	kept, action := builder_step(&h.b, s, h.key, false, true)
	if action == .Stop {
		return kept, .Stop
	}
	if t.kind <= .Plain {
		return builder_step(&h.b, kept, t, false, true)
	}
	ok: bool
	if kept, ok = builder_unread(&h.b, kept, t, true); !ok {
		return kept, .Stop
	}
	h.end_of = .Skipped
	return kept, .Skip
}

// Keeps scalar child `t` of the container `f`, which its one matching step takes to a leaf demand node (`f.leaf` or
// `h.picks.data[0]` under `.Leaves`): the child's node, with its key in an object and its place in an array, and the
// answers of the paths the node ends.
// Invariants: `(f.leaf != 0 || .Leaves in f.flags)` guarantees `!(.Settles in h.flags) && h.made == nil`,
// `.Leaves` guarantees `h.picks.len == 1` (distinct `Name` edges after `.Passes && picks.len == 0` guard),
// and `.Object in f.flags` guarantees `h.key.kind <= .Plain && h.key.role == .Key`.
@(private = "file")
scan_leaf :: #force_inline proc "contextless" (h: ^Scanner, s: hook.Regs, t: tape.Token, f: ^Scan_Frame) -> (hook.Regs, hook.Action) #no_bounds_check {
	dm := h.demand
	leaf := f.leaf if f.leaf != 0 else h.picks.data[0]
	node := dm.nodes[leaf]
	is_obj := .Object in f.flags
	if intrinsics.expect(node.n_ends == 1 && s.a + 2 * size_of(tape.Node) <= h.b.end && h.answers.len < h.answers.cap && (is_obj || h.kept.len < h.kept.cap), true) {
		s := s
		if is_obj {
			((^[2]u64)(uintptr(s.a)))^ = transmute([2]u64)h.key
			s.a += size_of(tape.Node)
			h.has_key = false
		}
		at := builder_cursor(&h.b, s)
		if !is_obj {
			kn := h.kept.len
			h.kept.data[kn] = {at, u32(f.count)}
			h.kept.len = kn + 1
		}
		f.count += 1
		an := h.answers.len
		h.answers.data[an] = {at, dm.ends[node.ends], 2 * u64(at), leaf, .Found, false, {}}
		h.answers.len = an + 1
		((^[2]u64)(uintptr(s.a)))^ = transmute([2]u64)t
		s.a += size_of(tape.Node)
		s.b += 1
		return s, .Next
	}
	return scan_leaf_grow(h, s, t, leaf)
}

@(private = "file", cold)
scan_leaf_grow :: #force_no_inline proc "contextless" (h: ^Scanner, s: hook.Regs, t: tape.Token, leaf: u32) -> (hook.Regs, hook.Action) #no_bounds_check {
	s := s
	f := &h.frames.data[s.c - 1]
	if .Object in f.flags {
		s, _ = builder_step(&h.b, s, h.key, false, true)
		h.has_key = false
	}
	at := builder_cursor(&h.b, s)
	if .Object not_in f.flags {
		scan_push(h, &h.kept, Scan_Kept{at, u32(f.count)})
	}
	f.count += 1
	dm := h.demand
	node := dm.nodes[leaf]
	for p in dm.ends[node.ends:][:node.n_ends] {
		scan_push(h, &h.answers, Scan_Answer{at, p, 2 * u64(at), leaf, .Found, false, {}})
	}
	kept, _ := builder_step(&h.b, s, t, false, true)
	return kept, .Stop if h.b.err != nil else .Next
}

// Opens again the frame the first child of the container `f` opened with, for child `t` of the same kind, a member with
// its key. Caller guarantees `t.kind > .Plain && t.kind == f.element`, and `has_key` implies `h.key.kind <= .Plain`.
@(private = "file")
scan_reopen :: #force_inline proc "contextless" (h: ^Scanner, s: hook.Regs, t: tape.Token, f: ^Scan_Frame) -> (hook.Regs, hook.Action) #no_bounds_check {
	if intrinsics.expect(s.a + 2 * size_of(tape.Node) <= h.b.end && h.frames.len < h.frames.cap && h.opens < max(u32), true) {
		d := s.c
		f.count += 1
		live := f.live + f.n_live
		opened := s
		if h.has_key {
			((^[2]u64)(uintptr(opened.a)))^ = transmute([2]u64)h.key
			opened.a += size_of(tape.Node)
			h.has_key = false
		}
		a := builder_cursor(&h.b, opened)
		((^[2]u64)(uintptr(opened.a)))^ = transmute([2]u64)t
		h.b.stack[opened.c] = opened.b + 1
		opened.c += 1
		opened.a += size_of(tape.Node)
		opened.b = u64(a) << 32
		fn := h.frames.len
		g := &h.frames.data[fn]
		h.frames.len = fn + 1
		g^ = h.elements.data[d]
		h.opens += 1
		g.gen, g.live = h.opens, live
		// The element's live demand nodes are those it opened with, past the array's. No frame writes over them between
		// one element of the array and the next, since no other frame opens at its level.
		h.live.len = live + g.n_live
		return opened, .Next
	}
	return scan_reopen_grow(h, s, t)
}

@(private = "file", cold)
scan_reopen_grow :: #force_no_inline proc "contextless" (h: ^Scanner, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	d := s.c
	f := &h.frames.data[d - 1]
	f.count += 1
	live := f.live + f.n_live
	opened := s
	if h.has_key {
		opened, _ = builder_step(&h.b, s, h.key, false, true)
		h.has_key = false
	}
	action: hook.Action
	opened, action = builder_step(&h.b, opened, t, false, true)
	if action == .Stop {
		return opened, .Stop
	}
	if !scan_reserve(h, &h.frames, 1) {
		return opened, .Stop
	}
	if h.opens == max(u32) {
		scan_wrap_opens(h)
	} else {
		h.opens += 1
	}
	fn := h.frames.len
	g := &h.frames.data[fn]
	h.frames.len = fn + 1
	g^ = h.elements.data[d]
	g.gen, g.live = h.opens, live
	h.live.len = live + g.n_live
	return opened, .Next
}

// Renumbers open frame generations to `1..len(h.frames)` and remaps `h.marks`/`h.saved` when `h.opens` wraps around
// under `.Drops`, leaving `h.opens = u32(len(h.frames)) + 1` so no generation is 0 or collides with an open frame.
@(private, cold)
scan_wrap_opens :: #force_no_inline proc "contextless" (h: ^Scanner) #no_bounds_check {
	frames := list_slice(h.frames)
	remap :: proc "contextless" (entries: []u64, frames: []Scan_Frame) #no_bounds_check {
		for &m in entries {
			g := u32(m >> 32)
			if g == 0 {
				continue
			}
			found := u32(0)
			for f, i in frames {
				if f.gen == g {
					found = u32(i + 1)
					break
				}
			}
			m = u64(found) << 32 | u64(u32(m)) if found != 0 else 0
		}
	}
	remap(h.marks, frames)
	remap(list_slice(h.saved), frames)
	for &f, i in frames {
		f.gen = u32(i + 1)
	}
	h.opens = u32(len(frames)) + 1
}

// Records in the container at depth `d` the frame its child of `kind` just opened, for later children of that kind to
// reopen with. It does so only when the child made no answer, in a `.Uniform` array (every element picks the same
// demand nodes), and in an object whose one step is a `Name`, which picks every member it takes alike.
@(private)
scan_keep_element :: #force_inline proc "contextless" (h: ^Scanner, d: u64, kind: tape.Kind, reopens: bool) #no_bounds_check {
	f := &h.frames.data[d - 1]
	is_obj := .Object in f.flags
	// An `Index` picks one element, and a ring keeps an entry per element.
	if f.unmet != 0 || ((f.u.obj.named == 0 && .All_One not_in f.flags) if is_obj else f.u.arr.ring_k != 0) {
		return
	}
	f.element = .End
	// A reopened element skips `scanner_value`, which lists the kept elements of a partial array, and `scan_open`, which
	// saves the marks of a deep frame.
	if !reopens || .Uniform not_in f.flags || .Deep in h.frames.data[d].flags {
		return
	}
	if int(h.elements.len) <= int(d) {
		if !scan_reserve(h, &h.elements, int(d) + 1 - int(h.elements.len)) {
			return
		}
		h.elements.len = u32(d) + 1
	}
	h.elements.data[d] = h.frames.data[d]
	h.frames.data[d - 1].element = kind
}

// Passes a value no step took. A container is skipped, giving no more tokens up to its `End`.
@(private)
scan_pass :: #force_inline proc "contextless" (h: ^Scanner, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	h.has_key = false
	if intrinsics.expect(h.facts, false) {
		scan_pass_facts(h, builder_cursor(&h.b, s))
	}
	if t.kind > .Plain {
		h.end_of = .Skipped
		return s, .Skip
	}
	return s, .Next
}
