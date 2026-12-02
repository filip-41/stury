package toml

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"
import "stury:lib/ops/typed"

// The walk of a TOML text. A text names a member where it is written and a table's members may be written apart, so
// the walk reads statements into a table tree (tree.odin, parse.odin), which judges every byte and the rules on keys
// and tables, and gives the hook the tree's nodes in document order: a table's members in the order the text first
// names them. A walk for a hook that may stop reads statements only as far as the members it gives need, and any other
// reads the whole text first.
//
// The tokens: an `Object` for the text, then for each member its head comments, a `Key` (`String`, role `Key`) and its
// value, and the comment on the line the value ends on, and before each container's `End` its foot comments. A table
// is an `Object` and an array an `Array`, each with its `tape.CONTAINER_STYLE`. A string's or quoted key's span leaves
// its quotes out, a date-time is a `String` of its text whose spelling names its type, a number a `Number` of its text,
// and a comment a `Plain` fact of its span from its `#`.

// An open container of a walk: its node, the member it gave last, `NIL` before its first, and where the value of that
// member ends, the container's own offset before its first, and `max(u64)` once a member passed unread left the end
// for the close to take from the tree. A table no bracket closes ends there.
@(private)
Frame :: struct {
	node, last: u32,
	end:        u64,
	// No later statement can add a member to the container: it is written whole where it stands (an inline table or an
	// array of values), or lies in an element of an array of tables that a later element follows, as a header reaches
	// only the last element.
	sealed:     bool,
	tables:     bool, // the container or one it lies in is an element of an array
}

@(private)
INLINE_WALK_FRAMES :: 64

// Hybrid inline/heap stack of `Frame`s: uses a stack `[64]Frame` buffer for whole-text walks and member walks,
// falling back to heap allocation only past 64 nesting levels, or wraps a persistent `[dynamic]Frame` in `pieces.odin`.
@(private)
Frame_Stack :: struct {
	data:  [^]Frame,
	len:   int,
	cap:   int,
	heap:  bool,
	dyn:   ^[dynamic]Frame,
	alloc: runtime.Allocator,
}

@(private)
frame_stack_inline :: #force_inline proc "contextless" (buf: []Frame, alloc: runtime.Allocator) -> Frame_Stack {
	return {data = raw_data(buf), len = 0, cap = len(buf), alloc = alloc}
}

@(private)
frame_stack_dyn :: #force_inline proc "contextless" (dyn: ^[dynamic]Frame) -> Frame_Stack {
	return {data = raw_data(dyn^), len = len(dyn^), cap = cap(dyn^), dyn = dyn}
}

@(private)
frame_stack_sync_dyn :: #force_inline proc "contextless" (fs: ^Frame_Stack) {
	if fs.dyn != nil {
		(^runtime.Raw_Dynamic_Array)(fs.dyn).len = fs.len
	}
}

@(private)
frame_stack_destroy :: proc(fs: ^Frame_Stack) {
	if fs.heap {
		delete(fs.data[:fs.cap], fs.alloc)
	}
}

@(private)
frame_push :: #force_inline proc(fs: ^Frame_Stack, f: Frame) -> bool #no_bounds_check {
	if intrinsics.expect(fs.len < fs.cap, true) {
		fs.data[fs.len] = f
		fs.len += 1
		return true
	}
	return frame_push_grow(fs, f)
}

@(private, cold)
frame_push_grow :: #force_no_inline proc(fs: ^Frame_Stack, f: Frame) -> bool #no_bounds_check {
	if fs.dyn != nil {
		(^runtime.Raw_Dynamic_Array)(fs.dyn).len = fs.len
		if _, err := append(fs.dyn, f); err != nil {
			return false
		}
		fs.data, fs.len, fs.cap = raw_data(fs.dyn^), len(fs.dyn^), cap(fs.dyn^)
		return true
	}
	new_cap := max(fs.cap * 2, 128)
	grown, err := make([]Frame, new_cap, fs.alloc)
	if err != nil {
		return false
	}
	intrinsics.mem_copy_non_overlapping(raw_data(grown), fs.data, fs.len * size_of(Frame))
	if fs.heap {
		delete(fs.data[:fs.cap], fs.alloc)
	}
	fs.data, fs.cap, fs.heap = raw_data(grown), new_cap, true
	fs.data[fs.len] = f
	fs.len += 1
	return true
}

// The frame of container node `id` opened in the container of frame `up`, its token at `lo`.
@(private)
frame_in :: #force_inline proc "contextless" (t: ^Table_Tree, up: Frame, id: u32, lo: u64) -> Frame #no_bounds_check {
	n := &t.nodes[id]
	parent := &t.nodes[n.parent]
	element := parent.meta.kind == .Array
	sealed := up.sealed || n.meta.inline || (n.meta.kind == .Array && !n.meta.tables) || (element && parent.last != id)
	return {node = id, last = NIL, end = lo, sealed = sealed, tables = up.tables || element}
}

// Seals the open containers that lie in an element of the array of tables `t.extended`, which a new element now
// follows.
@(private)
seal_frames :: proc "contextless" (t: ^Table_Tree, frames: []Frame) #no_bounds_check {
	a := t.extended
	t.extended = NIL
	if len(frames) == 0 {
		return
	}
	d := int(t.nodes[a].depth) - int(t.nodes[frames[0].node].depth)
	if d < 0 || d + 1 >= len(frames) || frames[d].node != a || frames[d + 1].node == t.nodes[a].last {
		return
	}
	for &f in frames[d + 1:] {
		if f.sealed {
			break
		}
		f.sealed = true
	}
}

// A walk's state, for hook type `H` of capabilities `C`, its protocol's. A walk with `LAX` counts its containers within
// `Budget.steps`, and one without counts nothing. Its frames hold the containers open, whatever way the walk is
// nested: a hook's `Skip`, `Keep` or `Rest` of a container sets `nest` and `floor`, the frame the nest ends with.
@(private)
Walk :: struct($H: typeid, $LAX: bool, $C: hook.Capabilities) {
	p:        ^Parser,
	hooks:    ^H,
	// The address one past the hook's room for nodes, for a hook with `.Rooms`.
	rooms:    uintptr,
	frames:   ^Frame_Stack,
	// The most levels the hook needs, its open containers before the walk and the levels of the text.
	levels:   int,
	floor:    int,
	nest:     hook.Nest,
	failed:   bool, // a level of the hook or of the walk could not be had
	// With `LAX`, one more than the containers the walk may still give within `Budget.steps`, 0 once it reached one
	// past it.
	steps:    [int(LAX)]u64,
	// With `LAX`, the text in pieces whose window the walk reads, nil for a whole text.
	piece:    [int(LAX)]^Piece,
	// For a builder, whether any date-time value was given, which `spelled_into` records in `doc.present`. A scan,
	// which keeps only some of the nodes given, inspects its document instead.
	has_date: bool,
}

// Reads `src` as `S` and gives its tokens to `on` from registers `regs`, which hold the hook's last registers when it
// returns. Returns the end of the text, or the error, and whether the walk took a rule of `opts.tolerate`, which TOML
// has none of. The tree and the walk's levels come from `hook.scratch(opts, allocator)`, called in `ctx`.
@(private)
walk_text :: proc "contextless" (src: []u8, $S: Spec, $LAX: bool, opts: Options, h: ^$H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (root_close: u64, err: tape.Error, tolerated: bool) {
	hook.check(H)
	context = ctx^
	context.allocator = allocator
	local: hook.Memory_Budget
	tree_allocator := hook.scratch(opts, allocator, &local)
	r := walk_tree(src, S == .Toml_1_1, LAX, opts, h, regs, tree_allocator, on)
	if u8(r) == 0 {
		return u64(len(src)), nil, false
	}
	at: u64
	at, err, _ = hook.walk_error(r, &RULES)
	return at, hook.memory_budget_error(&local, err), false
}

@(private)
walk_tree :: proc(src: []u8, v11: bool, $LAX: bool, opts: Options, h: ^$H, regs: ^hook.Regs, tree_allocator: runtime.Allocator, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> hook.Walk_Result {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	VALIDATE :: H == hook.No_Hooks && !LAX
	p: Parser
	defer parser_destroy(&p)
	whole := reads_whole_text(h, LAX, C)
	init_cap := VALIDATE_INIT_NODES when VALIDATE else (0 if whole else SMALL_INIT_NODES)
	if !parser_init(&p, src, v11, tape.read_depth(opts), init_cap, tree_allocator) {
		return hook.walk_result(0, hook.WALK_NO_MEMORY)
	}
	p.pos = text_start(src, 0)
	when VALIDATE {
		if !parse_rest(&p, true) {
			return p.fail
		}
		return 0
	}
	if whole && !parse_rest(&p, false) {
		return p.fail
	}
	if !p.done && !statement(&p, false, true) {
		return p.fail
	}
	frames_buf: [INLINE_WALK_FRAMES]Frame = ---
	frames := frame_stack_inline(frames_buf[:], tree_allocator)
	defer frame_stack_destroy(&frames)
	w := Walk(H, LAX, C) {
		p      = &p,
		hooks  = h,
		frames = &frames,
	}
	when LAX {
		w.steps[0] = tape.read_steps(opts)
	}
	when .Rooms in C {
		w.rooms = hook.rooms_end(h)
	}
	hs := regs^
	defer regs^ = hs
	r := walk_root(&w, &hs, on)
	spelled_into(&w)
	return walk_end(&w, r)
}

// Whether a whole-text walk reads the entire text before emitting tokens:
// - Any non-skipping hook (`Builder`, `No_Hooks`, `Checker`)
// - Under `!LAX`: `typed.Text_Reader` (`unmarshal`), non-`stop_early` `Finder`, and non-`stop_early` `Scanner`
//   (parsing the whole buffer before walking while preserving early stop).
@(private)
reads_whole_text :: #force_inline proc "contextless" (h: ^$H, $LAX: bool, $C: hook.Capabilities) -> bool {
	when .Skips not_in C {
		return true
	} else when !LAX && H == typed.Text_Reader {
		return true
	} else when !LAX && H == build.Scanner {
		return h.facts || .Stop not_in h.flags
	} else when !LAX && H == build.Finder {
		return !h.stop
	} else when H == build.Scanner {
		return h.facts
	} else {
		return false
	}
}

// Piece-mode `reads_whole` (used by `pieces.odin` so incremental window `keep` behavior stays unchanged).
@(private)
reads_whole :: #force_inline proc "contextless" (h: ^$H, $C: hook.Capabilities) -> bool {
	when .Skips not_in C {
		return true
	} else when H == build.Scanner {
		return h.facts
	} else {
		return false
	}
}

// The result of a walk that ended in `r`, which says a stop for the step budget or for a level the hook could not hold.
@(private)
walk_end :: proc "contextless" (w: ^Walk($H, $LAX, $C), r: hook.Walk_Result) -> hook.Walk_Result {
	r := r
	when LAX {
		r = hook.steps_result(r, w.steps[0])
	}
	if u8(r) == hook.WALK_STOPPED && w.failed {
		return hook.walk_result(u64(r) >> 16, hook.WALK_NO_MEMORY)
	}
	return r
}

@(private = "file")
Emit_Frame :: struct {
	node:  u32,
	next:  u32,
	keyed: bool,
}

// Dedicated zero-overhead tree emitter for `build.Builder` when the entire text is parsed (`p.done && !LAX`),
// room and levels are pre-grown to hold the entire tree, and `has_notes` is hoisted out of the hot loop.
@(private = "file")
emit_builder :: proc(
	w: ^Walk(build.Builder, false, build.BUILDER_CAPS),
	hs: ^hook.Regs,
	$HAS_NOTES: bool,
	$on: proc "contextless" (h: ^build.Builder, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> hook.Walk_Result #no_bounds_check {
	p := w.p
	h := w.hooks
	nodes := raw_data(p.tree.nodes)
	when HAS_NOTES {
		notes := raw_data(p.tree.notes)
		comments := raw_data(p.tree.comments)
	}
	s := hs^
	defer hs^ = s

	when HAS_NOTES {
		if rn := nodes[0].notes; rn != 0 {
			x := notes[rn - 1]
			for k in 0 ..< x.heads {
				c := comments[x.head + k]
				a: hook.Action
				s, a = on(h, s, comment_token(c, .Comment))
				if a == .Stop {
					return stopped(c.lo + u64(c.n))
				}
			}
		}
	}
	s, _ = on(h, s, tape.Token{kind = .Object})

	inline_ef: [INLINE_WALK_FRAMES]Emit_Frame = ---
	ef := raw_data(inline_ef[:])
	ef_cap := INLINE_WALK_FRAMES
	ef_heap := false
	defer if ef_heap {
		delete(ef[:ef_cap], p.tree.allocator)
	}
	ef[0] = {node = 0, next = nodes[0].first, keyed = true}
	sp := 1

	for {
		f := &ef[sp - 1]
		child := f.next
		if child == NIL {
			id := f.node
			when HAS_NOTES {
				id_notes := nodes[id].notes
				if id_notes != 0 {
					x := notes[id_notes - 1]
					for k in 0 ..< x.foots {
						c := comments[x.foot + k]
						a: hook.Action
						s, a = on(h, s, comment_token(c, .Comment_Foot))
						if a == .Stop {
							return stopped(c.lo + u64(c.n))
						}
					}
				}
			}
			close_tok: tape.Token
			if id == 0 {
				close_tok = {lo = u64(len(p.src)), kind = .End}
			} else {
				n := &nodes[id]
				spelling := n.value.spelling
				if n.meta.kind == .Table && !n.meta.header && !n.meta.dotted && !n.meta.inline && !n.meta.tables {
					spelling = STYLE_IMPLICIT
				}
				close_tok = {kind = .End, spelling = spelling}
			}
			s, _ = on(h, s, close_tok)
			sp -= 1
			if sp == 0 {
				w.has_date = p.tree.has_date
				return 0
			}
			when HAS_NOTES {
				if id_notes != 0 {
					ic := notes[id_notes - 1].inline
					if ic.n != 0 {
						a: hook.Action
						s, a = on(h, s, comment_token(ic, .Comment_Inline))
						if a == .Stop {
							return stopped(ic.lo + u64(ic.n))
						}
					}
				}
			}
			continue
		}
		m := &nodes[child]
		f.next = m.next
		when HAS_NOTES {
			m_notes := m.notes
			if m_notes != 0 {
				x := notes[m_notes - 1]
				for k in 0 ..< x.heads {
					c := comments[x.head + k]
					a: hook.Action
					s, a = on(h, s, comment_token(c, .Comment))
					if a == .Stop {
						return stopped(c.lo + u64(c.n))
					}
				}
			}
		}
		if f.keyed {
			s, _ = on(h, s, key_token(m))
		}
		if m.meta.kind == .Scalar {
			s, _ = on(h, s, m.value)
			when HAS_NOTES {
				if m_notes != 0 {
					ic := notes[m_notes - 1].inline
					if ic.n != 0 {
						a: hook.Action
						s, a = on(h, s, comment_token(ic, .Comment_Inline))
						if a == .Stop {
							return stopped(ic.lo + u64(ic.n))
						}
					}
				}
			}
			continue
		}
		s, _ = on(h, s, tape.Token{lo = m.value.lo, kind = m.value.kind, spelling = m.value.spelling})
		if intrinsics.expect(sp == ef_cap, false) {
			new_cap := ef_cap * 2
			grown, err := make([]Emit_Frame, new_cap, p.tree.allocator)
			if err != nil {
				w.failed = true
				return stopped(m.value.lo)
			}
			intrinsics.mem_copy_non_overlapping(raw_data(grown), ef, sp * size_of(Emit_Frame))
			if ef_heap {
				delete(ef[:ef_cap], p.tree.allocator)
			}
			ef, ef_cap, ef_heap = raw_data(grown), new_cap, true
		}
		ef[sp] = {node = child, next = m.first, keyed = m.meta.kind == .Table}
		sp += 1
	}
}

// Gives the text's head comments and its root table, and runs the walk to the root's `End`.
@(private)
walk_root :: proc(w: ^Walk($H, $LAX, $C), hs: ^hook.Regs, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> hook.Walk_Result #no_bounds_check {
	p := w.p
	w.levels = int(hs.c) + int(p.tree.deepest) + 1
	when H == build.Builder {
		// A document of the whole tree holds a node for each node of the tree and one for each key.
		if p.done {
			total_nodes := len(p.tree.nodes) + p.tree.keyed
			hs^ = build.builder_room(w.hooks, hs^, total_nodes)
			when .Rooms in C {
				w.rooms = hook.rooms_end(w.hooks)
			}
			when !LAX {
				if len(w.hooks.stack) < w.levels {
					_ = deepen(w, hs, 0)
				}
				have_nodes := int((uintptr(w.hooks.end) - uintptr(hs.a)) / size_of(tape.Node))
				if have_nodes >= total_nodes && len(w.hooks.stack) >= w.levels && w.hooks.err == nil {
					if len(p.tree.notes) == 0 {
						return emit_builder(w, hs, false, on)
					}
					return emit_builder(w, hs, true, on)
				}
			}
		}
	}
	x := notes_of(&p.tree, 0)
	if r, stop := give_comments(w, hs, x.head, x.heads, .Comment, on); stop {
		return r
	}
	t := tape.Token{kind = .Object}
	a := give(w, hs, t, on)
	if !frame_push(w.frames, Frame{node = 0, last = NIL}) {
		return hook.walk_result(0, hook.WALK_NO_MEMORY)
	}
	if a != .Next {
		if r, done := enter(w, hs, a, t, false, on); done {
			return r
		}
	}
	return drive(w, hs, on)
}

// Runs the walk on from where it is: finishes the skip or keep it is inside, then gives the members of the open
// containers and their `End`s, to the end of the text.
@(private)
drive :: proc(w: ^Walk($H, $LAX, $C), hs: ^hook.Regs, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> hook.Walk_Result {
	if w.nest != .None {
		if r, done := nested(w, hs, on); done {
			return r
		}
	}
	r, _ := run(w, 0, hs, on)
	return r
}

// Marks whether value `v` given is a date-time.
@(private)
spelled_value :: #force_inline proc "contextless" (w: ^Walk($H, $LAX, $C), v: tape.Token) {
	if v.kind == .String && v.spelling & tape.TEXT_STYLE == tape.STYLE_DATED {
		w.has_date = true
	}
}

// Marks `.Styles` and `.Dates` on the document a builder builds, and sets `.Style` and `.Tag` in `doc.present`.
@(private)
spelled_into :: #force_inline proc "contextless" (w: ^Walk($H, $LAX, $C)) {
	when H == build.Builder {
		w.hooks.doc.flags += {.Styles, .Dates}
		if len(w.hooks.doc.nodes) > 0 {
			w.hooks.doc.present += {.Style}
		}
		if w.has_date {
			w.hooks.doc.present += {.Tag}
		}
	}
}

@(private)
stopped :: #force_inline proc "contextless" (at: u64) -> hook.Walk_Result {
	return hook.walk_result(at, hook.WALK_STOPPED)
}

// Gives the `n` comments of the tree from `from` as facts of `role`. True with the stop once the hook stops.
@(private)
give_comments :: #force_inline proc(w: ^Walk($H, $LAX, $C), hs: ^hook.Regs, from, n: u32, role: tape.Role, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (hook.Walk_Result, bool) #no_bounds_check {
	for k in 0 ..< n {
		c := w.p.tree.comments[from + k]
		if give(w, hs, comment_token(c, role), on) == .Stop {
			return stopped(c.lo + u64(c.n)), true
		}
	}
	return 0, false
}

@(private)
comment_token :: #force_inline proc "contextless" (c: Comment, role: tape.Role) -> tape.Token {
	return {c.lo, c.n, .Plain, role, tape.HASH_COMMENT}
}

@(private)
give_inline :: #force_inline proc(w: ^Walk($H, $LAX, $C), hs: ^hook.Regs, c: Comment, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (hook.Walk_Result, bool) {
	if c.n != 0 && give(w, hs, comment_token(c, .Comment_Inline), on) == .Stop {
		return stopped(c.lo + u64(c.n)), true
	}
	return 0, false
}

// The `End` of the container the frame `f` holds: at its close for one in brackets or braces, at the text's end for
// the root, and where its last member's value ends for any other.
@(private)
end_token :: #force_inline proc "contextless" (p: ^Parser, f: Frame) -> tape.Token #no_bounds_check {
	if f.node == 0 {
		return {lo = u64(len(p.src)), kind = .End}
	}
	n := &p.tree.nodes[f.node]
	v := n.value
	if v.spelling == STYLE_INLINE {
		return {lo = v.lo + u64(v.n), n = 1, kind = .End, spelling = STYLE_INLINE}
	}
	// A member passed unread left its end for the close to take from the tree. A table closes once no statement can add
	// to it, so whether a header defined it is known by its `End`.
	spelling := v.spelling
	if n.meta.kind == .Table && !n.meta.header && !n.meta.dotted && !n.meta.inline && !n.meta.tables {
		spelling = STYLE_IMPLICIT
	}
	return {lo = end_of(&p.tree, p.src, f.node) if f.end == max(u64) else f.end, kind = .End, spelling = spelling}
}

// Gives the hook token `t`, growing the hook's room first for a node it has no place for, and its levels for a
// container it has no level for. With `LAX` the walk takes a step of `Budget.steps` per container, and stops at the
// first past it with no token. `.Stop` when the room or the levels cannot grow.
@(private)
give :: #force_inline proc(w: ^Walk($H, $LAX, $C), hs: ^hook.Regs, t: tape.Token, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> hook.Action {
	when .Rooms in C {
		if t.kind != .End && t.role <= .Key && uintptr(hs.a) == w.rooms && !grow_room(w, hs, t.lo) {
			return .Stop
		}
	}
	if t.kind > .Plain && t.kind != .End {
		when .Levels in C {
			if hook.levels_held(w.hooks) <= int(hs.c) && !deepen(w, hs, t.lo) {
				return .Stop
			}
		}
		when LAX {
			w.steps[0] -= 1
			if w.steps[0] == 0 {
				return .Stop
			}
		}
	}
	when H == hook.No_Hooks {
		return .Next
	} else {
		a: hook.Action
		hs^, a = on(w.hooks, hs^, t)
		return a
	}
}

@(private, cold)
grow_room :: #force_no_inline proc "contextless" (w: ^Walk($H, $LAX, $C), hs: ^hook.Regs, at: u64) -> bool {
	when .Rooms in C {
		if !hook.rooms_grow(w.hooks, hs, at) {
			return false
		}
		w.rooms = hook.rooms_end(w.hooks)
	}
	return true
}

// Doubles the levels the hook holds, up to the levels it can need, for the container at `at`.
@(private, cold)
deepen :: #force_no_inline proc "contextless" (w: ^Walk($H, $LAX, $C), hs: ^hook.Regs, at: u64) -> bool {
	want := min(max(2 * hook.levels_held(w.hooks), int(hs.c) + 1), max(w.levels, int(hs.c) + 1))
	if !hook.levels_need(w, want, hs, at) {
		w.failed = true
		return false
	}
	return true
}

// Reads the next statement into the tree, which the walk needs for the container it is in. The walk is done with the
// text's window, and returns its result with false, when the statement lies in a window to come or is at fault.
@(private)
read_on :: #force_inline proc(w: ^Walk($H, $LAX, $C)) -> (r: hook.Walk_Result, ok: bool) #no_bounds_check {
	p := w.p
	when LAX {
		if s := w.piece[0]; s != nil {
			if !p.final && !statement_ends(s, p) {
				return hook.walk_result(u64(p.pos), hook.WALK_MORE), false
			}
			if !statement(p, false, false) {
				return p.fail, false
			}
			if p.tree.extended != NIL {
				seal_frames(&p.tree, w.frames.data[:w.frames.len])
			}
			return 0, true
		}
	}
	if !statement(p, false, true) {
		return p.fail, false
	}
	if p.tree.extended != NIL {
		seal_frames(&p.tree, w.frames.data[:w.frames.len])
	}
	return 0, true
}

// Gives the members of the containers `w.frames` holds above `floor` and their `End`s, reading statements as the
// innermost needs them, until the container at `floor` closes. Returns the walk's result, and the `End` of the
// container at `floor` once it closed, whose offset the result holds.
@(private)
run :: proc(w: ^Walk($H, $LAX, $C), floor: int, hs: ^hook.Regs, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (r: hook.Walk_Result, close: tape.Token) #no_bounds_check {
	p := w.p
	fs := w.frames
	for {
		f := &fs.data[fs.len - 1]
		next := p.tree.nodes[f.node].first if f.last == NIL else p.tree.nodes[f.last].next
		if next == NIL {
			if !p.done && !f.sealed {
				for {
					if res, ok := read_on(w); !ok {
						return res, {}
					}
					if p.done || f.sealed || (p.tree.nodes[f.node].first if f.last == NIL else p.tree.nodes[f.last].next) != NIL {
						break
					}
				}
				continue
			}
			id := f.node
			id_notes := p.tree.nodes[id].notes
			if id_notes != 0 {
				x := p.tree.notes[id_notes - 1]
				if res, stop := give_comments(w, hs, x.foot, x.foots, .Comment_Foot, on); stop {
					return res, {}
				}
			}
			close = end_token(p, f^)
			fs.len -= 1
			if give(w, hs, close, on) == .Stop {
				return stopped(close.lo + u64(close.n)), close
			}
			if fs.len == floor {
				return hook.walk_result(close.lo + u64(close.n), 0), close
			}
			fs.data[fs.len - 1].end = close.lo + u64(close.n)
			if id_notes != 0 {
				if res, stop := give_inline(w, hs, p.tree.notes[id_notes - 1].inline, on); stop {
					return res, {}
				}
			}
			continue
		}
		f.last = next
		keyed := p.tree.nodes[f.node].meta.kind == .Table
		m := &p.tree.nodes[next]
		if intrinsics.expect(m.notes != 0, false) {
			x := p.tree.notes[m.notes - 1]
			if res, stop := give_comments(w, hs, x.head, x.heads, .Comment, on); stop {
				return res, {}
			}
		}
		// The hook passes the value of a member whose key it answered `Skip` for, which is judged and given no token.
		pass := false
		if keyed {
			if !p.done && m.meta.kind == .Table && !m.meta.header && !m.meta.dotted && !m.meta.inline && !m.meta.tables && !m.meta.given {
				m.meta.given = true
			}
			kt := key_token(m)
			switch give(w, hs, kt, on) {
			case .Stop: return stopped(kt.lo + u64(kt.n)), {}
			case .Skip: pass = true
			case .Next, .Rest, .Keep, .Keep_Stubs, .Grow:
			}
		}
		if m.meta.kind == .Scalar {
			if !pass {
				if give(w, hs, m.value, on) == .Stop {
					return stopped(m.value.lo + u64(m.value.n)), {}
				}
				when H == build.Builder {
					spelled_value(w, m.value)
				}
			}
			tail := u64(0)
			if m.value.kind == .String && m.value.spelling & tape.SPELLING_QUOTED != 0 {
				tail = 3 if style_of(m.value.spelling) >= .Multiline_Double else 1
			}
			f.end = m.value.lo + u64(m.value.n) + tail
			if intrinsics.expect(m.notes != 0, false) {
				if res, stop := give_inline(w, hs, p.tree.notes[m.notes - 1].inline, on); stop {
					return res, {}
				}
			}
			continue
		}
		t := tape.Token{lo = m.value.lo, kind = m.value.kind, spelling = m.value.spelling}
		a := hook.Action.Skip
		if pass {
			when LAX {
				// The container is not given, but it takes its step.
				w.steps[0] -= 1
				if w.steps[0] == 0 {
					return stopped(t.lo), {}
				}
			} else {
				// A walk that counts no steps closes the container unread. Its `End` is given to no hook, so the parent
				// takes its end from the tree, and the statements that later add to it are read when the walk needs the
				// next member of the parent.
				f.end = max(u64)
				if intrinsics.expect(m.notes != 0, false) {
					if res, stop := give_inline(w, hs, p.tree.notes[m.notes - 1].inline, on); stop {
						return res, {}
					}
				}
				continue
			}
		} else {
			a = give(w, hs, t, on)
		}
		// Once the text is read whole no walk asks whether a frame is sealed.
		frame := Frame{node = next, last = NIL, end = t.lo}
		if !p.done {
			frame = frame_in(&p.tree, f^, next, t.lo)
		}
		if !frame_push(fs, frame) {
			w.failed = true
			return stopped(t.lo), {}
		}
		if a == .Next {
			continue
		}
		if res, done := enter(w, hs, a, t, pass, on); done {
			return res, {}
		}
	}
}

// Starts the nest the hook's answer `a` other than `Next` to container `t` asks for, whose frame the walk holds last,
// and runs it, as the value of a key the hook skipped when `pass`. Returns the walk's result with `done`, or else the
// walk is past the container, its `End` given if the hook took the container's token.
@(private)
enter :: proc(w: ^Walk($H, $LAX, $C), hs: ^hook.Regs, a: hook.Action, t: tape.Token, pass: bool, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (r: hook.Walk_Result, done: bool) {
	when .Skips in C {
		w.floor = w.frames.len - 1
		#partial switch a {
		case .Skip:       w.nest = .Pass if pass else .Skip
		case .Rest:       w.nest = .Rest
		case .Keep:       w.nest = .Keep
		case .Keep_Stubs: w.nest = .Keep_Stubs
		case:             return stopped(t.lo), true
		}
		when .Keeps in C {
			if w.nest == .Keep {
				if r, _, done = keep_in(w, hs, t, false, true); done {
					return
				}
			} else if w.nest == .Keep_Stubs {
				if r, _, done = keep_in(w, hs, t, true, true); done {
					return
				}
			}
		} else {
			if w.nest == .Keep || w.nest == .Keep_Stubs {
				return stopped(t.lo), true
			}
		}
		return nested(w, hs, on)
	} else {
		return stopped(t.lo), true
	}
}

// Runs the nest `w.nest` the walk is in to the close of the container at `w.floor`, or to the end of the text for
// `Rest`, which a hook with `.Skips` and no tokens passes. Gives the container's `End` to the hook unless the container
// was the value of a key the hook skipped, and moves the walk past it. Returns the walk's result with `done`, which a
// window's end, a fault, a stop and the end of the text set.
@(private)
nested :: proc(w: ^Walk($H, $LAX, $C), hs: ^hook.Regs, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (r: hook.Walk_Result, done: bool) #no_bounds_check {
	when .Skips in C {
		// A walk's hooks are behind a pointer, so a walk with `No_Hooks` has the same layout.
		#assert(size_of(Walk(H, LAX, C)) == size_of(Walk(hook.No_Hooks, LAX, hook.NO_HOOKS_CAPS)))
		none := (^Walk(hook.No_Hooks, LAX, hook.NO_HOOKS_CAPS))(w)
		nest := w.nest
		// A rest has no container of its own to close.
		node := w.frames.data[w.floor].node if nest != .Rest else NIL
		close: tape.Token
		regs := hs^
		#partial switch nest {
		case .Skip, .Pass:
			// Only a walk that counts steps nests a `Pass`, as `run` closes the value of a skipped key in any other.
			when LAX {
				r, close = run(none, w.floor, &regs, hook.no_hook)
			} else {
				r, close = skip_whole(none)
			}
		case .Rest:
			r, close = run(none, 0, &regs, hook.no_hook)
			if u8(r) == 0 {
				w.nest = .None
			}
			return r, true
		case .Keep, .Keep_Stubs:
			when .Keeps in C {
				if nest == .Keep {
					r, close, _ = keep_in(w, hs, {}, false, false)
				} else {
					r, close, _ = keep_in(w, hs, {}, true, false)
				}
			}
		}
		if u8(r) != 0 {
			return r, true
		}
		w.nest = .None
		if nest != .Pass && give(w, hs, close, on) == .Stop {
			return stopped(close.lo + u64(close.n)), true
		}
		if w.frames.len == 0 {
			return hook.walk_result(close.lo + u64(close.n), 0), true
		}
		w.frames.data[w.frames.len - 1].end = close.lo + u64(close.n)
		return give_inline(w, hs, notes_of(&w.p.tree, node).inline, on)
	} else {
		return stopped(0), true
	}
}

// Passes the container whose frame the walk holds last, which no step budget counts into: reads statements until no
// later one can add to it, and closes it where the tree says its last member ends.
@(private)
skip_whole :: proc(w: ^Walk($H, false, $C)) -> (r: hook.Walk_Result, close: tape.Token) #no_bounds_check {
	p := w.p
	f := &w.frames.data[w.frames.len - 1]
	// Only a new element of an array of tables can seal what is open, so with none above the container the rest of the
	// text is read, and else statements until one does.
	if !p.done && !f.sealed && !f.tables && !parse_rest(p, false) {
		return p.fail, {}
	}
	for !p.done && !f.sealed {
		if res, ok := read_on(w); !ok {
			return res, {}
		}
	}
	f.end = end_of(&p.tree, p.src, f.node)
	close = end_token(p, f^)
	w.frames.len -= 1
	return hook.walk_result(close.lo + u64(close.n), 0), close
}

// Walks a keep through the inner hook of the hook's `Keeps`, through its `Stubs` under `STUBS` and else its `Whole`:
// under `FIRST` gives it the container `t`, whose frame the walk holds last, and else runs the walk on to the close of
// the container at `w.floor`. `done` is set once the first token stops the walk.
@(private)
keep_in :: #force_inline proc(w: ^Walk($H, $LAX, $C), hs: ^hook.Regs, t: tape.Token, $STUBS, $FIRST: bool) -> (r: hook.Walk_Result, close: tape.Token, done: bool) {
	K :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 3)
	Inner :: intrinsics.type_polymorphic_record_parameter_value(K, 0)
	when STUBS {
		return keep_walk(Inner, intrinsics.type_polymorphic_record_parameter_value(K, 1), intrinsics.type_polymorphic_record_parameter_value(K, 3), FIRST, w, hs, t)
	} else {
		return keep_walk(Inner, intrinsics.type_polymorphic_record_parameter_value(K, 1), intrinsics.type_polymorphic_record_parameter_value(K, 2), FIRST, w, hs, t)
	}
}

// The inner walk reads the inner hook's room when it starts, and the walk the hook's room when it ends, as a hook with
// `.Rooms` is given a node only while its room has place for it, in every walk.
@(private)
keep_walk :: proc($Inner: typeid, $of: proc "contextless" (h: rawptr) -> rawptr, $keep: proc "contextless" (h: rawptr, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $FIRST: bool, w: ^Walk($H, $LAX, $C), hs: ^hook.Regs, t: tape.Token) -> (r: hook.Walk_Result, close: tape.Token, done: bool) {
	IC :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(Inner, hook.PROTOCOL_FIELD), 0)
	#assert(size_of(Walk(H, LAX, C)) == size_of(Walk(Inner, LAX, IC)))
	on :: #force_inline proc "contextless" (h: ^Inner, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
		return keep(h, s, t)
	}
	inner := (^Walk(Inner, LAX, IC))(w)
	hooks := w.hooks
	inner.hooks = (^Inner)(of(hooks))
	when .Rooms in IC {
		inner.rooms = hook.rooms_end(inner.hooks)
	}
	when FIRST {
		// The container's step, taken again as its token is given again.
		when LAX {
			w.steps[0] += 1
		}
		if give(inner, hs, t, on) == .Stop {
			r, done = stopped(t.lo), true
		}
	} else {
		r, close = run(inner, w.floor, hs, on)
	}
	w.hooks = hooks
	when .Rooms in C {
		w.rooms = hook.rooms_end(hooks)
	}
	return
}
