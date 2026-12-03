package build

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// The hook of a `find`. It follows one path through a walk's tokens to its first answer and stores no node. It enters
// only the containers on the path and skips every other container, whose bytes the walk judges without giving tokens.
Finder :: struct {
	// Cache Line 0 (0..63 on 64-bit): hot per-token fields read by `finder_hook`.
	// What a key token's offsets index: `src`, or the bytes a read of a text in pieces holds the keys in once they lie
	// before its window, as a delimited text's header does.
	key_text:    []u8,
	key:         string, // with `named`, the one key the open container takes
	key_head:    u64, // the first eight bytes of `key`
	key_tail:    u64, // the last eight bytes of `key`
	count_at:    ^u64, // with no `quiet`, the count of the open array whose elements before `count_to` are only counted
	keys:        bool, // a key may be taken
	named:       bool, // only a key spelled `key` is
	quiet:       bool, // no scalar value is
	skip_end:    bool, // the next token is the `End` of a container this hook skipped
	pending:     bool, // that `End` closes the answer, or with `ringing` an element whose span the ring keeps
	settled:     bool, // the answer is final, so the walk needs no more tokens
	replay:      bool, // the next value is an element its array counted, given again by `rewalk`
	want:        bool, // the next value token is the one the path takes

	// Cache Line 1 (64..127 on 64-bit): warm per-match/focus fields.
	count_to:    u64,
	levels:      [^]Find_Level, // the entered containers, the root's first, one per step
	entered:     int,
	answer:      tape.Span_Answer, // `FIND_NONE` while the value taken last has given no answer
	steps:       []tape.Step,

	// Cache Line 2 (128..191 on 64-bit): format/open/ring state.
	src:         []u8,
	format:      ^tape.Format,
	bounds:      proc "contextless" (src: []u8, t: tape.Token) -> (head, tail: u8), // the format's `Format.bounds`
	opens:       [^]u64, // the open bracket of each entered container, as `levels`
	answers:     [^]tape.Span_Answer, // the rings of negative `Index` arrays, of answers or elements' spans
	replacers:   int, // entered containers whose answer a later member or element can replace
	alls_end:    int, // one past the last `All` step, 0 for none

	// Cache Line 3+ (192+ on 64-bit): cold ring/replay/alloc/context state.
	held:        tape.Span_Answer, // with `ringing`, the span of the element that `End` closes
	ring_top:    u32, // where in `answers` the next ring starts
	answers_cap: u32, // the entries `answers` has space for
	rewalk:      proc "contextless" (h: ^Finder, lo: u64) -> hook.Walk_Result, // gives this hook the value at `lo` again
	walk:        rawptr, // the walk giving this hook its tokens, which `rewalk` reads in
	respell:     proc "contextless" (src: []u8, lo, hi: u64) -> u16, // a number answer's spelling
	dups:        tape.Duplicates, // the read's policy, resolved
	rewalks:     bool, // the format has `.Rewalk`
	stop:        bool, // `stop_early`
	keyed:       bool, // with `want`, the next token is the value of a key `finder_hook_as` took itself, of a `Name` step
	ringing:     bool,
	replaying:   bool, // inside a `rewalk`, where the arrays met follow the path through every element
	refused:     bool, // a walk read again could not grow its stack or ring, so the walk stopped with no answer
	credit:      u8, // transient escape-length credit set by a `.Credits` walk during escaped-key delivery (0 = none)
	block:       []u8, // what `levels` and `opens` are allocated in when the room has no space for them
	ring_block:  []u8, // what `answers` is allocated in once the rings outgrow the room, which holds them with no gap
	allocator:   runtime.Allocator,
	protocol:    hook.Protocol(FINDER_CAPS, hook.Unused, hook.Unused, hook.Unused),
	ctx:         runtime.Context, // the caller's, for the allocations the contextless hook makes
}

when size_of(rawptr) == 8 {
	#assert(offset_of(Finder, key_text) == 0)
	#assert(offset_of(Finder, key) == 16)
	#assert(offset_of(Finder, key_head) == 32)
	#assert(offset_of(Finder, key_tail) == 40)
	#assert(offset_of(Finder, count_at) == 48)
	#assert(offset_of(Finder, keys) == 56)
	#assert(offset_of(Finder, want) == 63)
	#assert(offset_of(Finder, count_to) == 64)
	#assert(size_of(Finder) == 416)
}

FINDER_CAPS :: hook.Capabilities{.Skips, .Unspelled, .Walk, .Credits}

// Space for a `Finder`'s levels and the first entries of its rings. A caller can leave it uninitialized, since each
// entry is written before it is read.
@(private)
Find_Room :: struct {
	levels:  [FIND_ROOM]Find_Level,
	opens:   [FIND_ROOM]u64,
	answers: [FIND_ROOM]tape.Span_Answer,
}

#assert(size_of(Find_Room) == 4096)

// The number of levels, and of ring entries, a `Find_Room` holds. A ring uses more only as its array has more elements.
@(private = "file")
FIND_ROOM :: 64

// A container a `Finder` entered and the children it has passed.
@(private)
Find_Level :: struct {
	count:   u64,
	ring:    u32, // where its ring starts in `answers`, under a negative `Index` that needs one
	size:    u32, // its ring's entries once full, as `finder_ring_size` gives them
	// Wide, so that a load of it is never part of a pair load that follows its store, which a core cannot forward.
	slot:    u64, // the entry of its ring written next, which holds the oldest answer once the ring is full. Under a
	// `Slice`, the entry of the element about to pass. Always below `have`.
	have:    u32, // the entries of its ring that `answers` holds space for, at most `size`
	chosen:  bool, // a child was taken
	replays: bool, // its elements are passed whole and the one picked read again, as `tape.step_replays` judges
	cut:     bool, // under a `Slice` with an end from the end, its answer is final
	object:  bool,
}

#assert(size_of(Find_Level) == 32)

// The steps a find of `format` under `opts` follows of `path`, or why the find is refused, as `tape.path_read_refused` judges
// it. A `Descend` at its end answers first the value the steps before it reach, so it is left out. A `Descend` with
// steps after it is refused, as its answers lie at any depth, which takes a scan's set of steps live in each container
// where a find holds a level per step.
@(private, require_results)
find_path :: proc "contextless" (format: ^tape.Format, opts: tape.Options, path: []tape.Step) -> ([]tape.Step, tape.Error) {
	if e := path_read_refused(format, opts); e != nil {
		return nil, e
	}
	n := len(path)
	for n > 0 {
		if _, descends := path[n - 1].(tape.Descend); !descends {
			break
		}
		n -= 1
	}
	for s in path[:n] {
		if _, descends := s.(tape.Descend); descends {
			return nil, tape.Bad_Option{"path"}
		}
	}
	return path[:n], nil
}

// The answer while the value taken last has given none, which `[]` of an empty array leaves. A path that ends with it
// answers `.Missing`.
@(private)
FIND_NONE :: tape.Span_Answer{outcome = .Not_Loaded}

// Starts `f`, which the caller zeroed, as a finder for `steps` over `src`. Its levels are in `room` when they fit,
// else allocated, and its rings are in `room` until their arrays have more elements than `room` has entries for. With
// no `rewalk` it reads each value once and keeps a ring of spans where a replay would read a value again, as for a
// text whose bytes are read once and whose length `src` does not bound.
@(private, require_results)
finder_start :: proc(f: ^Finder, src: []u8, format: ^tape.Format, steps: []tape.Step, dups: tape.Duplicates, read: tape.Read_Options, respell: proc "contextless" (src: []u8, lo, hi: u64) -> u16, rewalk: proc "contextless" (h: ^Finder, lo: u64) -> hook.Walk_Result, room: ^Find_Room, allocator: runtime.Allocator) -> runtime.Allocator_Error {
	rewalks := .Rewalk in format.caps && rewalk != nil
	for step, i in steps {
		if _, all := step.(tape.All); all {
			f.alls_end = i + 1
		}
	}
	f.levels, f.opens, f.answers, f.answers_cap = raw_data(room.levels[:]), raw_data(room.opens[:]), raw_data(room.answers[:]), FIND_ROOM
	if len(steps) > FIND_ROOM {
		level_bytes := len(steps) * size_of(Find_Level)
		total := level_bytes + len(steps) * size_of(u64)
		block, berr := runtime.mem_alloc_non_zeroed(total, align_of(Find_Level), allocator)
		if e := hook.took(berr, raw_data(block), total); e != nil {
			return e
		}
		f.block = block
		f.levels, f.opens = ([^]Find_Level)(raw_data(f.block)), ([^]u64)(raw_data(f.block[level_bytes:]))
	}
	f.src, f.key_text, f.steps, f.format, f.respell, f.rewalk, f.answer, f.allocator = src, src, steps, format, respell, rewalk, FIND_NONE, allocator
	f.bounds, f.rewalks, f.ctx = format.bounds, rewalks, context
	f.dups = tape.read_dups(format, dups)
	f.stop, f.want, f.credit = read.stop_early, true, 0
	return nil
}

// Returns the lowest offset of a span the finder holds that may still be its answer, or `max(u64)` for none. The spans
// are the answer whose `End` is to come, the element whose span a ring keeps at its `End`, the spans written to its
// rings, open containers that may still close into `.Wrong_Kind` via `finder_miss`, and, under a ring, the answer of
// the element last read, which the ring takes at the next element.
// `#no_bounds_check` invariant: `0 <= f.entered <= len(f.steps)`, and for every entered level `lv`,
// `lv.ring + lv.have <= f.answers_cap`.
@(private)
finder_holds :: proc "contextless" (f: ^Finder) -> u64 #no_bounds_check {
	lo := max(u64)
	if f.pending {
		lo = f.held.lo if f.ringing else f.answer.lo
	}
	rings := false
	for i in 0 ..< f.entered {
		lv := &f.levels[i]
		step := f.steps[i]
		if i + 1 < f.alls_end {
			#partial switch s in step {
			case tape.Name:
				if !lv.chosen {
					lo = min(lo, f.opens[i])
				}
			case tape.Index:
				if s >= 0 ? !lv.chosen : lv.count < step_reach(step) {
					lo = min(lo, f.opens[i])
				}
			}
		}
		if lv.size > 0 && !lv.cut {
			rings = true
			// In non-replaying rings (`!lv.replays`), the latest element's answer stays in `f.answer` until the next
			// element arrives, so only `lv.count - 1` slots have been written so far.
			written := lv.count if lv.replays else (lv.count - 1 if lv.count > 0 else 0)
			if lv.replays && f.ringing && i == f.entered - 1 && written > 0 {
				written -= 1
			}
			for e in f.answers[lv.ring:][:min(written, u64(lv.have))] {
				if e.outcome != .Not_Loaded && e.hi > e.lo {
					lo = min(lo, e.lo)
				}
			}
		}
	}
	if a := f.answer; rings && a.outcome != .Not_Loaded && a.hi > a.lo {
		lo = min(lo, a.lo)
	}
	return lo
}

// Readies `f`, which read a value, to read another with the same path and options, keeping its levels and room. The
// rings go back to the room, and the block they grew into is freed. Not for a finder whose levels are allocated, which
// is started again, so that each value pays for them as a read of it alone does.
@(private)
finder_reset :: proc(f: ^Finder, room: ^Find_Room) {
	if f.ring_block != nil {
		runtime.mem_free_with_size(raw_data(f.ring_block), len(f.ring_block), f.allocator)
		f.ring_block, f.answers, f.answers_cap = nil, raw_data(room.answers[:]), FIND_ROOM
	}
	f.answer, f.want, f.keyed = FIND_NONE, true, false
	f.entered, f.replacers, f.ring_top = 0, 0, 0
	f.pending, f.ringing, f.skip_end, f.replay, f.replaying, f.settled, f.refused, f.credit = false, false, false, false, false, false, false, 0
	f.keys, f.named, f.quiet, f.count_at = false, false, false, nil
}

// Frees what `finder_start` and the growth of its rings allocated.
@(private)
finder_end :: proc(f: ^Finder) {
	if f.block != nil {
		runtime.mem_free_with_size(raw_data(f.block), len(f.block), f.allocator)
	}
	if f.ring_block != nil {
		runtime.mem_free_with_size(raw_data(f.ring_block), len(f.ring_block), f.allocator)
	}
}

// Passes a fact, a key the open container cannot take, or a scalar no step looks at, with a compare or two and no
// call. Any other token goes to `finder_token`.
finder_hook :: #force_inline proc "contextless" (h: ^Finder, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	return finder_hook_as(h, s, t, false)
}

// `finder_hook`, which with `NAMES` also takes a raw key of at most sixteen bytes that the open container's `Name` step
// names, and the value after it, as `finder_keyed` and the close of a `Name` level do, with no call.
// `#no_bounds_check` invariant: on `.Key` with `h.keys`, `h.entered >= 1` and `t.lo + u64(t.n) <= u64(len(h.key_text))`.
@(private = "file")
finder_hook_as :: #force_inline proc "contextless" (h: ^Finder, s: hook.Regs, t: tape.Token, $NAMES: bool) -> (hook.Regs, hook.Action) #no_bounds_check {
	// A fact moves no step.
	if t.role > .Key {
		return s, .Next
	}
	if t.role == .Key {
		if !h.keys {
			return s, .Next
		}
		if h.named && t.kind <= .Plain && t.kind != .Number {
			if t.spelling & tape.SPELLING_DECODE == 0 {
				if int(t.n) != len(h.key) {
					return s, .Next
				}
				// Reject a raw key whose bytes differ here, so a key shorter than a word needs no call into `finder_key`.
				// These are the word loads `tape.key_names` would do. A key that matches, and is longer than the two words,
				// still falls through, where `finder_key` checks it whole. Escaped keys keep that path.
				n := int(t.n)
				exact := false
				if n >= 8 {
					at := raw_data(h.key_text)[t.lo:]
					head := intrinsics.unaligned_load((^u64)(at))
					tail := intrinsics.unaligned_load((^u64)(at[n - 8:]))
					if head != h.key_head || tail != h.key_tail {
						return s, .Next
					}
					exact = n <= 2 * size_of(u64) // the two words cover every byte of such a key
				} else {
					if !tape.raw_key_eq_short(raw_data(h.key_text)[t.lo:], raw_data(h.key), n) {
						return s, .Next
					}
					exact = true
				}
				when NAMES {
					if exact {
						// The member is taken here, as `finder_key` would take it, and the value after it is `finder_keyed`'s.
						h.levels[h.entered - 1].chosen, h.want, h.answer, h.keyed = true, true, FIND_NONE, true
						h.keys, h.named, h.quiet, h.count_at = false, false, false, nil
						return s, .Next
					}
				}
			} else if h.credit != 0 {
				// An escaped key's source span is longer than its text. One subtract turns it into the decoded
				// length, and unescaped prefix/tail bytes rule out mismatches before decoding.
				if int(t.n) - int(h.credit) != len(h.key) {
					return s, .Next
				}
				if n := int(t.n); n > 0 && len(h.key) > 0 && finder_escaped_mismatch(raw_data(h.key_text)[t.lo:][:n], h.key) {
					return s, .Next
				}
			}
		}
	} else if t.kind <= .Plain {
		if h.quiet {
			return s, .Next
		}
		if h.count_at != nil && h.count_at^ != h.count_to {
			h.count_at^ += 1
			return s, .Next
		}
	} else if t.kind == .End {
		if h.skip_end && !h.pending {
			h.skip_end = false
			return s, .Next
		}
	} else if !h.skip_end {
		// Inside a quiet or pre-target array region, container values are settled/skipped without calling `finder_token`.
		if h.quiet {
			if !h.settled {
				h.skip_end = true
				return s, .Skip
			}
			return s, .Rest
		}
		if h.count_at != nil && h.count_at^ != h.count_to && !h.replay {
			h.count_at^ += 1
			h.skip_end = true
			return s, .Skip
		}
	}
	return s, finder_token(h, t, NAMES)
}

// `finder_hook` for a walk that passes the value of a member at its key when the hook answers `Skip` there, so a member
// the path does not take gives neither its tokens nor its `End`. A level that counts its members, as the elements of an
// `All` or the members of an object under an `All`, still has them given, for the count.
finder_key_skip_hook :: #force_inline proc "contextless" (h: ^Finder, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	if t.role != .Key {
		return finder_hook_as(h, s, t, true)
	}
	// A level the finder takes no key at, or whose step is a `Name`, counts none of its members.
	passes := !h.keys || h.named
	r, a := finder_hook_as(h, s, t, true)
	return r, .Skip if a == .Next && passes && !h.want else a
}

// Sets the fields `finder_hook` reads, for the tokens up to the next one the finder must look at. A container the
// finder skipped gives only its `End` meanwhile, which the hook passes without a call unless it closes the answer.
// `#no_bounds_check` invariant: `0 <= h.entered <= len(h.steps)`.
@(private = "file")
finder_focus :: #force_inline proc "contextless" (h: ^Finder) #no_bounds_check {
	h.keys, h.named, h.quiet, h.count_at = false, false, false, nil
	if h.settled {
		h.quiet = true
		return
	}
	if h.entered == 0 || h.want {
		return
	}
	lv := &h.levels[h.entered - 1]
	none := h.answer.outcome == .Not_Loaded
	switch step in h.steps[h.entered - 1] {
	case tape.Name:
		h.quiet = true
		if finder_names(h, lv, none) {
			h.keys, h.named, h.key = true, true, string(step)
			if len(step) >= 8 {
				h.key_head = intrinsics.unaligned_load((^u64)(raw_data(step)))
				h.key_tail = intrinsics.unaligned_load((^u64)(raw_data(step)[len(step) - 8:]))
			}
		}
	case tape.All:
		h.keys, h.quiet = none, !none
		if !all_takes(step.limit, lv.count, lv.object, h.dups) {
			h.keys, h.quiet = false, true
		}
	case tape.Index:
		h.quiet = step >= 0 && lv.chosen
		if step >= 0 && !lv.chosen {
			h.count_at, h.count_to = &lv.count, u64(step)
		}
	case tape.Slice:
		if lv.size > 0 {
			h.quiet = lv.cut
		} else if h.quiet = !none || lv.count >= tape.slice_cut(step); !h.quiet && step.lo > 0 && lv.count < u64(step.lo) {
			h.count_at, h.count_to = &lv.count, u64(step.lo)
		}
	case tape.Descend:
	}
}

// Whether the `Name` of level `lv` may take a member, as `tape.name_take` judges it. `none` is true while the value
// taken last has given no answer: under `.Group` the members of the key are taken until one gives an answer.
@(private = "file")
finder_names :: #force_inline proc "contextless" (h: ^Finder, lv: ^Find_Level, none: bool) -> bool {
	return none if h.dups == .Group else name_take(h.dups, lv.chosen) != .Pass
}

@(private = "file", cold)
finder_token :: #force_no_inline proc "contextless" (h: ^Finder, t: tape.Token, $NAMES: bool) -> hook.Action {
	a: hook.Action
	when NAMES {
		a = finder_keyed(h, t) if h.keyed else finder_step(h, t, true)
	} else {
		a = finder_step(h, t, false)
	}
	finder_focus(h)
	return a
}

// The value of a key `finder_hook_as` took by a `Name` step. One that opens the object the next `Name` step goes
// through, or reaches the end of the path, is passed here with no call, and any other goes to `finder_step`.
// `#no_bounds_check` invariant: `0 <= h.entered <= len(h.steps)`.
@(private = "file")
finder_keyed :: #force_inline proc "contextless" (h: ^Finder, t: tape.Token) -> hook.Action #no_bounds_check {
	h.keyed = false
	at := h.entered
	if at == len(h.steps) {
		h.want = false
		return finder_reach(h, t, .Found)
	} else if _, name := h.steps[at].(tape.Name); name && t.kind == .Object {
		h.want = false
		h.opens[at] = t.lo
		h.levels[at] = {ring = h.ring_top, object = true}
		h.replacers += int(h.dups == .Last)
		h.entered += 1
		return .Next
	}
	return finder_step(h, t, true)
}

// The answer of a walk the finder read to its end or stop, which ended with `err` and broke a rule its tolerances let it
// break when `tolerated`, or the error: the walk's, or a refused growth of a walk read again.
@(private)
finder_result :: #force_inline proc "contextless" (f: ^Finder, err: tape.Error, tolerated: bool) -> (tape.Span_Answer, tape.Error) {
	if err != nil {
		return {}, err
	}
	if f.refused {
		return {}, runtime.Allocator_Error.Out_Of_Memory
	}
	if f.answer.outcome == .Not_Loaded {
		return {outcome = .Missing, tolerated = tolerated}, nil
	}
	// A spelled number counts at least one digit, so a spelling of 0 is one the walk left out.
	if f.answer.kind == .Number && f.answer.spelling == 0 && f.respell != nil {
		f.answer.spelling = f.respell(f.src, f.answer.lo, f.answer.hi)
	}
	f.answer.tolerated = tolerated
	return f.answer, nil
}

// `#no_bounds_check` invariant: `t.role <= .Key` (filtered by `finder_hook_as`), and on `.End` or `h.ringing`,
// `1 <= h.entered <= len(h.steps)`.
@(private = "file")
finder_step :: #force_inline proc "contextless" (h: ^Finder, t: tape.Token, $NAMES: bool) -> hook.Action #no_bounds_check {
	if h.skip_end {
		h.skip_end = false
		if h.ringing {
			h.pending, h.ringing = false, false
			h.held.hi = t.lo + u64(t.n)
			return .Next if finder_ring_put(h, &h.levels[h.entered - 1], h.held) else .Stop
		}
		if h.pending {
			h.pending = false
			h.answer.hi = t.lo + u64(t.n)
			return finder_settle(h)
		}
		return .Next
	}
	if h.settled {
		return read_rest(t)
	}
	if t.kind == .End {
		when NAMES {
			// The close of an object a `Name` step went through, one of whose members was taken, as `finder_close` sets it.
			if lv := &h.levels[h.entered - 1]; lv.chosen {
				if _, name := h.steps[h.entered - 1].(tape.Name); name {
					h.entered -= 1
					h.ring_top = lv.ring
					h.replacers -= int(h.dups == .Last)
					if h.answer.outcome == .Not_Loaded && finder_spent(h) {
						h.answer = {outcome = .Missing}
					}
					return finder_settle(h)
				}
			}
		}
		return finder_close(h, t)
	}
	if t.role == .Key {
		return finder_key(h, t)
	}
	return finder_value(h, t)
}

// The answer is final once there is one and no open container on the path can replace it. Then the walk stops, or,
// without `stop_early`, judges the rest of the text from the next container on without calling the hook.
@(private)
finder_settle :: #force_inline proc "contextless" (h: ^Finder) -> hook.Action {
	if h.replacers > 0 || h.answer.outcome == .Not_Loaded {
		return .Next
	}
	h.settled = true
	return .Stop if h.stop else .Next
}

// Takes the next value as the one the path continues through. It has given no answer yet.
@(private)
finder_take :: #force_inline proc "contextless" (h: ^Finder, lv: ^Find_Level) {
	lv.chosen, h.want, h.answer = true, true, FIND_NONE
}

// `#no_bounds_check` invariant: `0 <= h.entered <= len(h.steps)`.
@(private = "file")
finder_value :: proc "contextless" (h: ^Finder, t: tape.Token) -> hook.Action #no_bounds_check {
	if h.entered > 0 {
		lv := &h.levels[h.entered - 1]
		#partial switch step in h.steps[h.entered - 1] {
		case tape.Index:
			if h.replay {
				h.replay = false
				break
			}
			lv.count += 1
			// The first `FIND_WALK_IN` elements of an array are read as they pass, whose answer a replay would read
			// again. Past those, an element is passed whole and the one picked is read again at the close.
			if lv.replays && !h.replaying && lv.count > FIND_WALK_IN {
				// The last element read as it passed keeps its answer in the ring, as each one after it keeps its span.
				if step < -1 && lv.count == FIND_WALK_IN + 1 && !finder_ring_put(h, lv, h.answer) {
					return .Stop
				}
				return finder_pass(h, lv, t)
			}
			if step < 0 {
				if step < -1 && lv.count > 1 && !finder_ring_put(h, lv, h.answer) {
					return .Stop
				}
				finder_take(h, lv)
			} else if !lv.chosen && lv.count - 1 == u64(step) {
				finder_take(h, lv)
			}
		case tape.All:
			// An element is taken while those before it gave no answer, so `[]` of an empty array gives none.
			lv.count += 1
			if h.answer.outcome == .Not_Loaded && all_takes(step.limit, lv.count - 1, lv.object, h.dups) {
				finder_take(h, lv)
			}
		case tape.Slice:
			if h.replay {
				h.replay = false
				break
			}
			lv.count += 1
			if lv.replays && !h.replaying {
				return finder_pass(h, lv, t)
			}
			if lv.size > 0 {
				if a := finder_slice_element(h, lv, step, lv.count - 1); a != .Next {
					return a
				}
			} else if h.answer.outcome == .Not_Loaded && slice_takes(step, lv.count - 1, 0) {
				finder_take(h, lv)
			}
		}
	}
	container := t.kind == .Array || t.kind == .Object
	if !h.want {
		if container {
			h.skip_end = true
			return .Skip
		}
		return .Next
	}
	h.want = false
	at := h.entered
	if at == len(h.steps) {
		return finder_reach(h, t, .Found)
	}
	if step := h.steps[at]; step_enters(step, t.kind) {
		rewalks := h.rewalks && !h.replaying
		ring := finder_ring_size(h.steps, at, h.src, h.rewalk != nil, rewalks)
		return finder_enter(h, step_replaces(step, h.dups), t, ring, step_replays(h.steps, at, rewalks))
	}
	if t.kind == .Null && path_refused(u64(at), u64(h.alls_end)) == .Missing {
		h.answer = {outcome = .Missing}
		return finder_settle(h)
	}
	return finder_reach(h, t, .Wrong_Kind)
}

// Passes element `t` of the replaying array `lv` whole, kept as a span in its ring. The path goes on through only the
// elements the array picks at its close, which are read again.
@(private = "file")
finder_pass :: #force_inline proc "contextless" (h: ^Finder, lv: ^Find_Level, t: tape.Token) -> hook.Action {
	head, tail: u8
	if t.kind <= .Plain {
		head, tail = h.bounds(h.src, t)
	}
	span := tape.Span_Answer{lo = t.lo - u64(head), hi = t.lo + u64(t.n) + u64(tail), kind = t.kind, head = head, tail = tail}
	if t.kind == .Array || t.kind == .Object {
		h.held, h.skip_end, h.pending, h.ringing = span, true, true, true
		return .Skip
	}
	return .Next if finder_ring_put(h, lv, span) else .Stop
}

// Takes the value of `t` as the answer, for a container at its `End`.
@(private = "file")
finder_reach :: #force_inline proc "contextless" (h: ^Finder, t: tape.Token, outcome: tape.Presence) -> hook.Action {
	if t.kind == .Array || t.kind == .Object {
		h.answer = {lo = t.lo, kind = t.kind, outcome = outcome, spelling = t.spelling}
		h.pending, h.skip_end = true, true
		return .Skip
	}
	head, tail := h.bounds(h.src, t)
	h.answer = {lo = t.lo - u64(head), hi = t.lo + u64(t.n) + u64(tail), kind = t.kind, outcome = outcome, spelling = t.spelling, head = head, tail = tail}
	return finder_settle(h)
}

// Enters the container `t` opens, with a ring of `ring` entries.
@(private = "file")
finder_enter :: #force_inline proc "contextless" (h: ^Finder, replaces: bool, t: tape.Token, ring: u32, replays: bool) -> hook.Action {
	// A ring that does not fit what is left of `answers` starts with at most `FIND_RING_START` entries and grows as its
	// array passes elements.
	have := ring
	if u64(h.ring_top) + u64(ring) > u64(h.answers_cap) {
		have = min(ring, FIND_RING_START)
		if !finder_answers_reserve(h, u64(h.ring_top) + u64(have)) {
			return .Stop
		}
	}
	h.opens[h.entered] = t.lo
	h.levels[h.entered] = {ring = h.ring_top, size = ring, have = have, replays = replays, object = t.kind == .Object}
	h.ring_top += have
	h.replacers += int(replaces)
	h.entered += 1
	return .Next
}

// Whether an escaped key `raw` (whose exact-credit decoded length equals `len(name)`) can be rejected without
// decoding by its first byte or trailing unescaped bytes. Every escape in an exact-credit key starts with `\`: `\X`
// (2B), `\uXXXX` (6B), or a surrogate pair `\uHHHH\uLLLL` (12B, whose second half has `\` at +6). If none of the last
// nine bytes of `raw` is `\`, then no escape reaches `raw[n - 4:]`, so those four bytes are literal bytes of the key.
// `#no_bounds_check` invariant: `len(raw) > 0 && len(name) > 0`.
@(private = "file", require_results)
finder_escaped_mismatch :: #force_inline proc "contextless" (raw: []u8, name: string) -> bool #no_bounds_check {
	n, kn := len(raw), len(name)
	r, kp := raw_data(raw), raw_data(name)
	if r[0] != '\\' && r[0] != kp[0] {
		return true
	}
	if n >= 9 && kn >= 4 {
		w := intrinsics.unaligned_load((^u64)(r[n - 8:]))
		x := w ~ 0x5c5c5c5c_5c5c5c5c
		if r[n - 9] != '\\' && ((x - 0x01010101_01010101) & ~x & 0x80808080_80808080) == 0 {
			return intrinsics.unaligned_load((^u32)(r[n - 4:])) != intrinsics.unaligned_load((^u32)(kp[kn - 4:]))
		}
	}
	return r[n - 1] != kp[kn - 1] && finder_tail_own(raw)
}

// Whether the last byte of the escaped key text `raw` is a byte of the key's text and not part of an escape. Every
// escape of a key the walk credits is one `spell.string_escape` reads, and so begins with `\`: the `\` and the character
// it escapes, which are two bytes, or `\uXXXX`, which are six, or a surrogate pair's two, which are twelve. A walk of
// JSON is the only one that credits a key (`st_key_string_escaped` reads the credit with `json.key_escaped_head`), so a
// key that carries an exact credit holds only these escapes. An escape that reaches the last byte is then either the
// two-byte one, which puts its `\` at `raw[n - 2]`, or a `\u` one, whose `\u` at `raw[n - 6..n - 5]` is the second
// half's when a pair reaches there. Every other last byte is the key's own.
// `#no_bounds_check` invariant: `n >= 2` and `n >= 6` dominate their respective indexed loads.
@(private = "file", require_results)
finder_tail_own :: #force_inline proc "contextless" (raw: []u8) -> bool #no_bounds_check {
	n := len(raw)
	if n >= 2 && raw[n - 2] == '\\' {
		return false
	}
	return !(n >= 6 && raw[n - 6] == '\\' && raw[n - 5] == 'u')
}

// Handles keys that passed `finder_hook_as`'s inline filters (`h.keys` was set by `finder_focus`, so the open step
// is already verified to accept a member: `Name` passed `finder_names` and `All` passed `none && all_takes`).
// `#no_bounds_check` invariant: `1 <= h.entered <= len(h.steps)` and `t.lo + u64(t.n) <= u64(len(h.key_text))`.
@(private = "file")
finder_key :: proc "contextless" (h: ^Finder, t: tape.Token) -> hook.Action #no_bounds_check {
	lv := &h.levels[h.entered - 1]
	#partial switch step in h.steps[h.entered - 1] {
	case tape.Name:
		if tape.key_names(h.format, h.key_text, t, string(step)) {
			finder_take(h, lv)
		}
	case tape.All:
		finder_take(h, lv)
	}
	// A member not taken has its value skipped when it is a container and ignored when it is a scalar.
	return .Next
}

// The entries a ring starts with when it does not fit in `answers`.
@(private = "file")
FIND_RING_START :: 8

// The first elements of an array that a find reads as they pass. Only an element picked at index `FIND_WALK_IN` or
// later is read again by a replay.
@(private = "file")
FIND_WALK_IN :: 8

// Sets the answer of the container on the path at its `End` `t`: the one its taken child gave, or why none was taken.
// `#no_bounds_check` invariant: `1 <= h.entered <= len(h.steps)`.
@(private = "file")
finder_close :: proc "contextless" (h: ^Finder, t: tape.Token) -> hook.Action #no_bounds_check {
	// Only one array is read again at a time, so a replay holds at most one more walk and reads each element once more.
	if picked := &h.levels[h.entered - 1]; picked.replays && !h.replaying {
		#partial switch step in h.steps[h.entered - 1] {
		case tape.Index:
			from_end := step_reach(step)
			if picked.count >= from_end {
				picked.chosen = true
				e := picked.count - from_end
				if e < FIND_WALK_IN {
					// The picked element was read as it passed. The last element's answer is in hand, an earlier
					// one's is in the ring.
					if e + 1 < picked.count {
						h.answer = h.answers[picked.ring + u32(e % u64(picked.size))]
					}
				} else if !finder_replay(h, picked.slot) {
					return .Stop
				}
			}
		case tape.Slice:
			// The first of the elements the slice takes that gives an answer is the slice's.
			k, count := u64(picked.size), picked.count
			for e in max(count, k) - k ..< count {
				if slice_takes(step, e, count) {
					if !finder_replay(h, e % k) {
						return .Stop
					}
					if h.answer.outcome != .Not_Loaded {
						break
					}
				}
			}
		}
	}
	h.entered -= 1
	lv := &h.levels[h.entered]
	h.ring_top = lv.ring
	switch step in h.steps[h.entered] {
	case tape.Name:
		h.replacers -= int(step_replaces(step, h.dups))
		if !lv.chosen {
			finder_miss(h, t, .Object)
		}
	case tape.Slice:
		if lv.replays && !h.replaying {
			h.replacers -= 1
		} else if lv.size > 0 && !lv.cut {
			finder_slice_close(h, lv, step)
		}
	case tape.All, tape.Descend:
	case tape.Index:
		if step >= 0 {
			if !lv.chosen {
				finder_miss(h, t, .Array)
			}
		} else {
			h.replacers -= 1
			from_end := step_reach(step)
			if _, in_array := tape.index_in(i64(step), lv.count); !in_array {
				finder_miss(h, t, .Array)
			} else if (h.replaying || !lv.replays) && from_end > 1 {
				// The last element's answer is in `h.answer`; `lv.slot` is `(count - 1) % size`, so the target
				// element `(count - size) % size` sits at `(lv.slot + 1) % size` without growing the popped ring.
				next := lv.slot + 1
				h.answer = h.answers[lv.ring + u32(0 if next == u64(lv.size) else next)]
			}
		}
	}
	if h.answer.outcome == .Not_Loaded && finder_spent(h) {
		h.answer = {outcome = .Missing}
	}
	return finder_settle(h)
}

// Whether every container open on the path has taken the only child it can, by a key under `.First` or a position from
// the start, so that a path that has given no answer gives none.
// `#no_bounds_check` invariant: `0 <= h.entered <= len(h.steps)`.
@(private = "file")
finder_spent :: proc "contextless" (h: ^Finder) -> bool #no_bounds_check {
	for i in 0 ..< h.entered {
		if !h.levels[i].chosen || !step_takes_one(h.steps[i], h.dups) {
			return false
		}
	}
	return true
}

// Sets the answer when the container `t` closes, the one `h.entered` indexes, without the member or element the step
// wants. The absent value reads as null, so when an `All` step comes later on the path the container is the value that
// cannot take the path (`.Wrong_Kind`), else the answer is `.Missing`.
@(private = "file")
finder_miss :: #force_inline proc "contextless" (h: ^Finder, t: tape.Token, kind: tape.Kind) {
	if path_refused(u64(h.entered + 1), u64(h.alls_end)) == .Wrong_Kind {
		h.answer = {lo = h.opens[h.entered], hi = t.lo + u64(t.n), kind = kind, outcome = .Wrong_Kind}
	} else {
		h.answer = {outcome = .Missing}
	}
}
