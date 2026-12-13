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

@(private = "file", cold)
frame_push_grow :: #force_no_inline proc(fs: ^Frame_Stack, f: Frame) -> bool #no_bounds_check {
	if fs.dyn != nil {
		(^runtime.Raw_Dynamic_Array)(fs.dyn).len = fs.len
		if n, err := append(fs.dyn, f); err != nil || n == 0 {
			return false
		}
		fs.data, fs.len, fs.cap = raw_data(fs.dyn^), len(fs.dyn^), cap(fs.dyn^)
		return true
	}
	new_cap := max(fs.cap * 2, 128)
	grown, err := make([]Frame, new_cap, fs.alloc)
	if err != nil || len(grown) < new_cap {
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
@(private = "file")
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

@(private = "file")
walk_tree :: proc(src: []u8, v11: bool, $LAX: bool, opts: Options, h: ^$H, regs: ^hook.Regs, tree_allocator: runtime.Allocator, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> hook.Walk_Result {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	VALIDATE :: H == hook.No_Hooks && !LAX
	p: Parser
	defer parser_destroy(&p)
	whole := reads_whole_text(h, LAX, C)
	init_cap := VALIDATE_INIT_NODES when VALIDATE else (0 if whole else SMALL_INIT_NODES)
	if !parser_init(&p, src, v11, tape.read_depth(opts), u64(opts.budget.nodes), init_cap, tree_allocator) {
		return hook.walk_result(0, hook.WALK_NO_MEMORY)
	}
	p.pos = text_start(src, 0)
	when VALIDATE {
		if opts.budget.nodes == 0 {
			if !parse_rest(&p, true) {
				return p.fail
			}
			return 0
		}
		if !parse_rest(&p, false) {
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
@(private = "file")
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

@(private = "file", cold)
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
@(private = "file", cold)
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
