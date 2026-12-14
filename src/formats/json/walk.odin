package json

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// JSON's walk, which `validate` and `build` run over a text. Its states are in states.odin and states_after.odin, and
// the leaves they read tokens with are in strings.odin, whitespace.odin and members.odin.

// Open levels a read keeps in its frame. A deeper text moves them to memory from the read's allocator, so a `validate`
// within this depth allocates nothing.
WALK_LEVELS :: 1024

// Open levels a walk read again keeps in its frame, which is small as it borrows the walk it runs in.
@(private)
REWALK_LEVELS :: 64

// The most levels a walk holds, whose bytes an `int` counts.
@(private)
MAX_LEVELS :: u64(max(int) / size_of(u32))

// The bytes of a walk's frame, its open levels and its state. A replay's frame holds `REWALK_LEVELS` levels and no
// state.
#assert(size_of(Walk(.Json, hook.No_Hooks, false, hook.NO_HOOKS_CAPS)) + WALK_LEVELS * size_of(u32) <= 24 * 1024)

// The stack each read needs below its caller's frame, from its entry to its deepest call, with room for an allocator's
// calls. A thread with less faults on its guard page, as a read first reads this much of it a page at a time.
READ_STACK :: 48 * 1024

// A walk's state outside its registers, for hook type `H` of capabilities `C`, its protocol's. A walk with `LAX` counts
// its containers within `Budget.steps` and reads a text in pieces, and one without counts nothing and reads a whole
// text, with neither in its code. Every walk takes the rules of `tolerate`, which it tests only at a byte it would
// refuse.
@(private)
Walk :: struct($S: Spec, $H: typeid, $LAX: bool, $C: hook.Capabilities) {
	base:      [^]u8,
	// The address one past the hook's room for nodes, for a hook with `.Rooms`, beside `base` as a token reads
	// both.
	rooms:     uintptr,
	hooks:     ^H,
	stack:     [^]u32, // per open level, its parent's close bracket in the low byte and gap slot above, restored at its close
	ind:       u64, // the predicted indent (whitespace.odin)
	depth:     u64, // levels `stack` and the hook hold
	gap_lo:    u64, // where the gap being read started
	regs:      ^hook.Regs, // the hook's registers where the walk ended
	resume:    [^]u8, // where a string's first escape is, from the state that found it
	allocator: runtime.Allocator, // what `stack` grows in past the frame's levels
	limit:     u64, // `Budget.depth`
	room:      u64, // levels `stack` holds
	grow:      u64, // where the token that found the hook's room full starts
	skip_len:  u64, // speculative byte length of the last short string skipped by `st_skip_value`
	gaps:      Gaps,
	owned:     bool, // `stack` is the allocator's
	tier:      kernel.Tier,
	tolerate:  tape.Tolerances,
	tolerated: bool, // the walk took a rule of `tolerate`
	rested:    bool, // with `.Skips`, the hook answered `Rest`, so the root's foot comments are not its
	refused:   u8, // with JSON5, strings the block reader refused, less those it read, see `BLOCK_RETIRE`
	// Leaves no gap, as Odin zeroes a struct with one that is declared `---`. Pointer runs before `u64` fields are
	// multiples of four pointers, so alignment stays gap-free on both 64-bit and `wasm32`.
	_:         u8,
	// With `LAX`, one more than the containers the walk may still open, 0 once it opened one past `Budget.steps`.
	steps:     [int(LAX)]u64,
	// With `LAX`, one more than the nodes the walk may still visit, 0 once it visited one past `Budget.nodes`.
	nodes:     [int(LAX)]u64,
	// With `LAX`, the byte offset of the node that exhausted `nodes`.
	node_at:   [int(LAX)]u64,
	ctx:       ^runtime.Context, // the caller's, for the calls of `allocator`, nil only when the frame's levels suffice
	// With `LAX`, the text in pieces the walk reads a window of, nil for a whole text.
	piece:     [int(LAX)]^Piece_Walk,
	// Keeps `!LAX` gap-free on 32-bit targets where a single trailing pointer leaves 4 bytes of padding.
	_tail:     [int(!LAX && size_of(rawptr) == 4)]u32,
}

// `Walk`, `Gaps`, and `Gap` must stay free of implicit padding (internal or trailing) on both 32- and 64-bit targets:
// any implicit padding causes `w: Walk = ---` to emit `__bzero` over the entire struct on every JSON read.
#assert(size_of(Gap) == size_of(u32) + 4)
#assert(size_of(Gaps) == GAP_ROWS * GAP_MEMBERS * (size_of(Gap) + 1) + 3 * size_of(u64))
@(private = "file")
WALK_TAIL_BYTES :: 3 * size_of(bool) + size_of(kernel.Tier) + size_of(tape.Tolerances) + 2
#assert(WALK_TAIL_BYTES == 8)
#assert(
	offset_of(Walk(.Json, hook.No_Hooks, false, hook.NO_HOOKS_CAPS), tolerate) ==
	offset_of(Walk(.Json, hook.No_Hooks, false, hook.NO_HOOKS_CAPS), gaps) + size_of(Gaps) + size_of(bool) + size_of(kernel.Tier),
)
#assert(
	offset_of(Walk(.Json, hook.No_Hooks, false, hook.NO_HOOKS_CAPS), ctx) ==
	offset_of(Walk(.Json, hook.No_Hooks, false, hook.NO_HOOKS_CAPS), gaps) + size_of(Gaps) + WALK_TAIL_BYTES,
)
#assert(
	size_of(Walk(.Json, hook.No_Hooks, false, hook.NO_HOOKS_CAPS)) ==
	7 * size_of(rawptr) + 7 * size_of(u64) + size_of(runtime.Allocator) + size_of(Gaps) + WALK_TAIL_BYTES +
	int(size_of(rawptr) == 4) * size_of(u32),
)
#assert(
	size_of(Walk(.Json, hook.No_Hooks, true, hook.NO_HOOKS_CAPS)) ==
	8 * size_of(rawptr) + 10 * size_of(u64) + size_of(runtime.Allocator) + size_of(Gaps) + WALK_TAIL_BYTES,
)

// Reports whether a JSON read under `opts` needs the `LAX` walk (counting `Budget.steps`, `Budget.nodes`, or pieces).
@(private, require_results)
json_lax :: #force_inline proc "contextless" (opts: Options) -> bool {
	return opts.budget.steps != 0 || opts.budget.nodes != 0 || opts.pieces != nil
}

// Accounts for one visited node at byte offset `lo` under `LAX`. Returns false once `Budget.nodes` is exceeded.
@(private, require_results)
take_node :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), lo: u64) -> bool {
	when LAX {
		w.nodes[0] -= 1
		if w.nodes[0] == 0 {
			w.node_at[0] = lo
			return false
		}
	}
	return true
}

// Converts a `WALK_STOPPED` result to `WALK_NODES` or `WALK_STEPS` when the corresponding `LAX` budget ran out.
@(private, require_results)
budget_result :: #force_inline proc "contextless" (r: hook.Walk_Result, steps, nodes, node_at: u64) -> hook.Walk_Result {
	if u8(r) == hook.WALK_STOPPED {
		if nodes == 0 {
			return hook.walk_result(node_at, hook.WALK_NODES)
		}
		if steps == 0 {
			return hook.walk_result(u64(r) >> 16, hook.WALK_STEPS)
		}
	}
	return r
}

// On AMD64, `ind` lives in `Walk.ind` so `preserve/none` states take 8 register arguments instead of 9, avoiding
// register exhaustion and red-zone spills. On ARM64 and WASM32, registers/locals are plentiful so `ind` stays a live
// state argument without spilling to memory.
@(private)
IND_IN_WALK :: ODIN_ARCH == .amd64

@(private)
Indent_Arg :: [0]u64 when IND_IN_WALK else u64

@(private, require_results)
indent_ptr :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), ind: ^Indent_Arg) -> ^u64 {
	when IND_IN_WALK {
		return &w.ind
	} else {
		return ind
	}
}

@(private, require_results)
indent_start :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C)) -> Indent_Arg {
	when IND_IN_WALK {
		w.ind = INDENT_START
		return {}
	} else {
		return INDENT_START
	}
}

// The kernel tier the floor states are built for. On `amd64`, whole-text (`!LAX`) walks dispatch into `.V3` hot states
// once at entry when `w.tier == .V3`.
@(private)
STATE_TIER :: kernel.Tier(0)

@(private)
STATE_FEATURES :: kernel.FEATURES[STATE_TIER]

// The result of walking the text `src` from its root value at `p`, past white space, with the walk's levels in
// `allocator` past its frame, called in context `ctx`, and whether it took a rule of `tolerate`. A hook with `.Walk` is given the walk, which its replays borrow. Its offset is where the root value
// ends, unless the walk stopped or faulted.
@(private)
walk_value :: #force_inline proc "contextless" (src: []u8, p: [^]u8, $S: Spec, $LAX: bool, tolerate: tape.Tolerances, limit, steps: u64, h: ^$H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context, pw: ^Piece_Walk, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), nodes: u32 = 0) -> (hook.Walk_Result, bool) {
	hook.check(H)
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	stack: [WALK_LEVELS]u32 = ---
	// Left unzeroed, as `gap_new_row` zeroes each row's `child` it makes and `gap_row_live` its slots.
	w: Walk(S, H, LAX, C) = ---
	walk_init(&w, src, raw_data(stack[:]), h, regs, allocator, ctx, limit, tolerate, steps, nodes)
	w.depth = hook.held_depth(h, regs, min(w.limit, WALK_LEVELS))
	when .Walk in C {
		h.walk = &w
	}
	end := raw_data(src)[len(src):]
	// A text of few bytes holds no object repeated often enough to pay for a gap table.
	m: u64 = GAP_START if len(src) > WALK_LEVELS else GAP_OFF
	r: hook.Walk_Result
	when LAX {
		w.piece[0] = pw
		if pw != nil {
			r = piece_walk(&w, pw, p, end, on)
		} else {
			r = enter(p, end, indent_start(&w), &w, regs.a, regs.b, regs.c, m, on)
		}
	} else {
		r = enter(p, end, indent_start(&w), &w, regs.a, regs.b, regs.c, m, on)
	}
	when LAX {
		// A foot read on from a run of comments was judged to the text's end, whose bytes before the window are gone.
		if pw == nil || !pw.foot {
			r = walk_tail(&w, r, end, on)
		}
	} else {
		r = walk_tail(&w, r, end, on)
	}
	when .Walk in C {
		h.walk = nil
	}
	when LAX {
		r = budget_result(r, w.steps[0], w.nodes[0], w.node_at[0])
		if pw != nil {
			r = piece_end(&w, pw, r)
		}
	}
	if w.owned {
		hook.levels_free(&w)
	}
	return r, w.tolerated
}

// Sets up walk `w` of `src` with its levels in `stack`, past the frame's in `allocator` called in context `ctx`, within
// `limit` levels, the rules of `tolerate` and with `LAX` `steps` containers, with an empty gap table. The caller
// sets its depth.
@(private)
walk_init :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), src: []u8, stack: [^]u32, h: ^H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context, limit: u64, tolerate: tape.Tolerances, steps: u64, nodes: u32 = 0) {
	walk_start(w, src, stack, h, regs, allocator, ctx, limit, tolerate, steps, nodes)
	w.gaps.rows, w.gaps.live, w.gaps.misses = 1, 0, 0
	intrinsics.mem_zero(&w.gaps.child[0], GAP_MEMBERS)
}

// `walk_init` with the gap table kept as it is, which the walk of a text's next record goes on learning in.
@(private)
walk_start :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), src: []u8, stack: [^]u32, h: ^H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context, limit: u64, tolerate: tape.Tolerances, steps: u64, nodes: u32 = 0) {
	w.base, w.hooks, w.stack, w.regs, w.allocator, w.ctx = raw_data(src), h, stack, regs, allocator, ctx
	w.ind, w.limit, w.room, w.grow, w.skip_len, w.owned = INDENT_START, min(limit, MAX_LEVELS), WALK_LEVELS, 0, 0, false
	when S == .Json5 {
		w.refused = 0
	}
	when ODIN_ARCH == .amd64 {
		w.tier = kernel.tier()
	}
	when .Skips in C {
		w.rested = false
	}
	w.tolerate, w.tolerated = tolerate, false
	when LAX {
		w.steps[0] = steps + 1 if steps != 0 && steps < max(u64) else max(u64)
		w.nodes[0] = u64(nodes) + 1 if nodes != 0 else max(u64)
		w.node_at[0] = 0
	}
	when .Rooms in C {
		w.rooms = hook.rooms_end(h)
	}
}

// The walk's result `r` once what follows a root value that ended before `end` is judged, and a fault has its detail.
@(private)
walk_tail :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), r: hook.Walk_Result, end: [^]u8, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> hook.Walk_Result {
	if u8(r) == 0 {
		if q := kernel.skip_ws(w.base[u64(r) >> 16:], end); q != end {
			return root_tail(w, w.base[u64(r) >> 16:], q, end, on)
		}
	} else if u8(r) < hook.WALK_MORE {
		return described(r, w.base, walk_lo(w), end, S == .Json5)
	}
	return r
}

// The first byte the walk holds: its window's in a text in pieces, else its text's.
@(private)
walk_lo :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C)) -> [^]u8 {
	when LAX {
		if w.piece[0] != nil {
			return w.base[w.piece[0].from:]
		}
	}
	return w.base
}

// The result for what follows the root value that ends at `p`, past the white space up to `q`. In a spec past RFC 8259
// its comments are emitted once judged, those on the root's line inline and the rest as its foot.
@(private, cold)
root_tail :: #force_no_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), p, q, end: [^]u8, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> hook.Walk_Result {
	hs := w.regs^
	when LAX {
		if w.piece[0] != nil && w.piece[0].more {
			return piece_tail(w, p, q, end, on)
		}
	}
	when S != .Json {
		if opens_run(q, end, S) {
			r, _, kind := comment_run(q, end, false, S)
			if kind != .None {
				// The fault is judged here, past the walk's tail, so the detail of a byte in a comment is chosen here too.
				return described(fault(w, hs, r, kind, .Trailing if kind == .Bad_Char && r[0] == '/' else .None), w.base, walk_lo(w), end, S == .Json5)
			}
			if r < end {
				return fault(w, hs, r, .Bad_Char, .Trailing)
			}
			when H != hook.No_Hooks {
				when .Skips in C {
					if w.rested {
						return done(w, hs, p)
					}
				}
				// A comment is a fact and needs no node room, so its token never answers `Grow`.
				if last, stop := emit_comments(w, on, &hs, p, end, true, .Comment_Foot); stop {
					return stopped(w, hs, last)
				}
			}
			return done(w, hs, p)
		}
	}
	return fault(w, hs, q, .Bad_Char, .Trailing)
}

// The result of walking the value at `lo` of `src` again for the hook of walk `w`, from the hook's registers `regs`,
// inside one of the hook's calls. The first walk judged the value within its depth and step limits. It reads in `w`,
// with levels of its own and no gaps, and leaves `w` as it found it. Its hook has no `.Rooms`.
@(private)
walk_again :: proc "contextless" (w: ^Walk($S, $H, $LAX, $C), src: []u8, lo: u64, regs: ^hook.Regs, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> hook.Walk_Result {
	#assert(.Rooms not_in C)
	levels: [REWALK_LEVELS]u32 = ---
	saved := hook.levels_scope(w, 0)
	wregs, resume, ind, gap_lo, grow, skip_len := w.regs, w.resume, w.ind, w.gap_lo, w.grow, w.skip_len
	when LAX {
		saved_steps, saved_nodes, saved_node_at := w.steps[0], w.nodes[0], w.node_at[0]
		w.steps[0], w.nodes[0], w.node_at[0] = max(u64), max(u64), 0
		defer {
			w.steps[0], w.nodes[0], w.node_at[0] = saved_steps, saved_nodes, saved_node_at
		}
	}
	w.stack, w.regs, w.limit, w.room, w.skip_len = raw_data(levels[:]), regs, MAX_LEVELS, REWALK_LEVELS, 0
	w.depth = hook.held_depth(w.hooks, regs, REWALK_LEVELS)
	r := enter(raw_data(src)[lo:], raw_data(src)[len(src):], indent_start(w), w, regs.a, regs.b, regs.c, GAP_OFF, on)
	hook.levels_leave(w, saved)
	w.regs, w.resume, w.ind, w.gap_lo, w.grow, w.skip_len = wregs, resume, ind, gap_lo, grow, skip_len
	return r
}

// Enters the walk at the value at `p`, at the indent and gap slot of the level it starts in. On arm64, a `"preserve/none"`
// state may clobber `x19`, which LLVM uses as the base/fake-stack register in ASan frames. Since Odin does not propagate
// `@(no_sanitize_address)` to polymorphic instantiations, ASan builds route entry through a non-polymorphic unsanitized
// bridge (`call_state`) whose frame has no sanitizer state or base pointer.
when .Address in ODIN_SANITIZER_FLAGS {
	@(private)
	State_Entry :: #type proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: rawptr, s0, s1, s2, m: u64) -> hook.Walk_Result

	@(private, no_sanitize_address)
	call_state :: #force_no_inline proc "contextless" (fn: State_Entry, p, end: [^]u8, d: u64, ind: Indent_Arg, w: rawptr, s0, s1, s2, m: u64) -> hook.Walk_Result {
		return fn(p, end, d, ind, w, s0, s1, s2, m)
	}
}

@(private = "file")
enter_tier :: #force_inline proc "contextless" (p, end: [^]u8, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	when .Address in ODIN_SANITIZER_FLAGS {
		thunk :: proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: rawptr, s0, s1, s2, m: u64) -> hook.Walk_Result {
			when ODIN_ARCH == .amd64 && !LAX && T != STATE_TIER {
				return st_value_v3(p, end, d, ind, (^Walk(S, H, LAX, C))(w), s0, s1, s2, m, on, T)
			} else {
				return st_value(p, end, d, ind, (^Walk(S, H, LAX, C))(w), s0, s1, s2, m, on, T)
			}
		}
		return call_state(thunk, p, end, 0, ind, w, s0, s1, s2, m)
	} else {
		when ODIN_ARCH == .amd64 && !LAX && T != STATE_TIER {
			return st_value_v3(p, end, 0, ind, w, s0, s1, s2, m, on, T)
		} else {
			return st_value(p, end, 0, ind, w, s0, s1, s2, m, on, T)
		}
	}
}

@(private)
enter :: #force_inline proc "contextless" (p, end: [^]u8, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> hook.Walk_Result {
	when ODIN_ARCH == .amd64 && !LAX {
		if w.tier == .V3 {
			return enter_tier(p, end, ind, w, s0, s1, s2, m, on, .V3)
		}
	}
	return enter_tier(p, end, ind, w, s0, s1, s2, m, on, STATE_TIER)
}

@(private = "file")
enter_member_tier :: #force_inline proc "contextless" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	when .Address in ODIN_SANITIZER_FLAGS {
		thunk :: proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: rawptr, s0, s1, s2, m: u64) -> hook.Walk_Result {
			when ODIN_ARCH == .amd64 && !LAX && T != STATE_TIER {
				return st_member_ws_v3(p, end, d, ind, (^Walk(S, H, LAX, C))(w), s0, s1, s2, m, on, T)
			} else {
				return st_member_ws(p, end, d, ind, (^Walk(S, H, LAX, C))(w), s0, s1, s2, m, on, T)
			}
		}
		return call_state(thunk, p, end, d, ind, w, s0, s1, s2, m)
	} else {
		when ODIN_ARCH == .amd64 && !LAX && T != STATE_TIER {
			return st_member_ws_v3(p, end, d, ind, w, s0, s1, s2, m, on, T)
		} else {
			return st_member_ws(p, end, d, ind, w, s0, s1, s2, m, on, T)
		}
	}
}

// `enter` past a comma in the container `d` names, as a walk of a seam starts.
@(private)
enter_member :: #force_inline proc "contextless" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> hook.Walk_Result {
	when ODIN_ARCH == .amd64 && !LAX {
		if w.tier == .V3 {
			return enter_member_tier(p, end, d, ind, w, s0, s1, s2, m, on, .V3)
		}
	}
	return enter_member_tier(p, end, d, ind, w, s0, s1, s2, m, on, STATE_TIER)
}

// Judges the value at `p`, opened in the level `d` names with gap slot `m`, with no hooks, as the root of the same
// walk read as one with `No_Hooks` whose stack starts at that level. It learns into and predicts from the walk's own
// gaps and indent. Its result's offset is where the value ends, as a walk's root ends with no look at what follows
// it. It is a call because `#must_tail` cannot jump between walks. `given` says the hook was given the value's token,
// a container's whose step the walk took.
@(private, cold)
pass_over :: #force_no_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), p, end: [^]u8, d: u64, ind: Indent_Arg, hs: hook.Regs, m: u64, given: bool) -> hook.Walk_Result {
	#assert(size_of(Walk(S, H, LAX, C)) == size_of(Walk(S, hook.No_Hooks, LAX, hook.NO_HOOKS_CAPS)))
	when LAX {
		w.steps[0] += u64(given) // the container's step, taken again as its bracket is read again
		w.nodes[0] += u64(given) // the container's node, taken again as its bracket is read again
	}
	when IND_IN_WALK {
		saved_ind := w.ind
	}
	saved := hook.levels_scope(w, d >> 1)
	r := enter(p, end, ind, (^Walk(S, hook.No_Hooks, LAX, hook.NO_HOOKS_CAPS))(w), hs.a, hs.b, hs.c, m, hook.no_hook)
	hook.levels_leave(w, saved)
	when IND_IN_WALK {
		w.ind = saved_ind
	}
	return r
}

// Stores the container at `p` through the inner hook of the hook's `Keeps`, with its `Stubs` under `STUBS` and else its
// `Whole`, in the same walk read as one of the inner hook, as `pass_over` judges one. `hs` are the hook's registers,
// which leave it past the container.
@(private)
keep_over :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), p, end: [^]u8, d: u64, ind: Indent_Arg, hs: ^hook.Regs, m: u64, $STUBS: bool) -> hook.Walk_Result {
	K :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 3)
	Inner :: intrinsics.type_polymorphic_record_parameter_value(K, 0)
	when STUBS {
		return keep_through(Inner, intrinsics.type_polymorphic_record_parameter_value(K, 1), intrinsics.type_polymorphic_record_parameter_value(K, 3), false, w, p, end, d, ind, hs, m)
	} else {
		return keep_through(Inner, intrinsics.type_polymorphic_record_parameter_value(K, 1), intrinsics.type_polymorphic_record_parameter_value(K, 2), true, w, p, end, d, ind, hs, m)
	}
}

@(private = "file")
keep_enter :: #force_inline proc "contextless" (inner: ^Walk($S, $Inner, $LAX, $IC), p, end: [^]u8, ind: Indent_Arg, hs: ^hook.Regs, m: u64, $keep: proc "contextless" (h: rawptr, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $WHOLE: bool) -> hook.Walk_Result {
	when Inner == build.Builder && WHOLE {
		when S == .Json && !LAX {
			return enter(p, end, ind, inner, hs.a, hs.b, hs.c, m, build.builder_hook)
		} else {
			return enter(p, end, ind, inner, hs.a, hs.b, hs.c, m, build.builder_hook_kept)
		}
	} else {
		on :: #force_inline proc "contextless" (h: ^Inner, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
			return keep(h, s, t)
		}
		return enter(p, end, ind, inner, hs.a, hs.b, hs.c, m, on)
	}
}

// The inner walk reads the inner hook's room when it starts, and the walk the hook's room when it ends, as a hook with
// `.Rooms` is given a node only while its room has place for it, in every walk.
@(private)
keep_through :: #force_no_inline proc "contextless" ($Inner: typeid, $of: proc "contextless" (h: rawptr) -> rawptr, $keep: proc "contextless" (h: rawptr, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $WHOLE: bool, w: ^Walk($S, $H, $LAX, $C), p, end: [^]u8, d: u64, ind: Indent_Arg, hs: ^hook.Regs, m: u64) -> hook.Walk_Result {
	IC :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(Inner, hook.PROTOCOL_FIELD), 0)
	#assert(size_of(Walk(S, H, LAX, C)) == size_of(Walk(S, Inner, LAX, IC)))
	inner := (^Walk(S, Inner, LAX, IC))(w)
	hooks := w.hooks
	when IND_IN_WALK {
		saved_ind := w.ind
	}
	saved := hook.levels_scope(w, d >> 1)
	inner.hooks = (^Inner)(of(hooks))
	when LAX {
		w.steps[0] += 1 // the container's step, taken again as its bracket is read again
		w.nodes[0] += 1 // the container's node, taken again as its bracket is read again
	}
	when .Rooms in IC {
		w.rooms = hook.rooms_end(inner.hooks)
	}
	r := keep_enter(inner, p, end, ind, hs, m, keep, WHOLE)
	hs^ = w.regs^
	hook.levels_leave(w, saved)
	when IND_IN_WALK {
		w.ind = saved_ind
	}
	w.hooks = hooks
	when .Rooms in C {
		w.rooms = hook.rooms_end(hooks)
	}
	return r
}

// Gives the hook the token from `p` to `q`, or answers `Grow` for a node the hook's room has no place for.
@(private)
emit :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), hs: ^hook.Regs, kind: tape.Kind, role: tape.Role, p, q: [^]u8, spelling: u16) -> hook.Action {
	return emit_token(w, on, hs, tape.Token{at(w, p), u32(intrinsics.ptr_sub(q, p)), kind, role, spelling})
}

@(private)
emit_token :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), hs: ^hook.Regs, t: tape.Token) -> hook.Action {
	when .Rooms in C {
		if t.kind != .End && t.role <= .Key && uintptr(hs.a) == w.rooms && !piece_passes(w) {
			w.grow = t.lo
			return .Grow
		}
	}
	return give(w, on, hs, t)
}

// Gives the hook token `t`, for which the hook's room has place. A walk with `LAX` takes a step of `Budget.steps` per
// container, and stops at the first past it with no token.
@(private)
give :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), hs: ^hook.Regs, t: tape.Token) -> hook.Action {
	when LAX {
		if w.piece[0] != nil {
			return give_piece(w, w.piece[0], on, hs, t)
		}
		if t.kind != .End && t.role <= .Key {
			if !take_node(w, t.lo) {
				return .Stop
			}
		}
		if t.kind > .Plain && t.kind != .End {
			w.steps[0] -= 1
			if w.steps[0] == 0 {
				return .Stop
			}
		}
	}
	a: hook.Action
	hs^, a = on(w.hooks, hs^, t)
	return a
}

// Whether `emit` answered `Grow`, which it gives only for a hook with `.Rooms`.
@(private)
grows :: #force_inline proc "contextless" ($C: hook.Capabilities, a: hook.Action) -> bool {
	when .Rooms in C {
		return a == .Grow
	} else {
		return false
	}
}

// Grows the hook's room after `Grow`, or returns false.
@(private)
grow_room :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), hs: ^hook.Regs) -> bool {
	when LAX && .Keeps in C {
		if piece_keeps(w) {
			return piece_grow_inner(w, hs)
		}
	}
	when .Rooms in C {
		if !hook.rooms_grow(w.hooks, hs, w.grow) {
			return false
		}
		w.rooms = hook.rooms_end(w.hooks)
	}
	return true
}

// Emits the string whose opening quote is at `p` and that ends at `q`, one past its closing quote. Its token spans the
// bytes between the quotes.
@(private)
emit_string :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), hs: ^hook.Regs, role: tape.Role, p, q: [^]u8, spelling: u16) -> hook.Action {
	return emit(w, on, hs, .String, role, p[1:], q[-1:], spelling | tape.SPELLING_QUOTED)
}

@(private)
at :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), p: [^]u8) -> u64 {
	return u64(intrinsics.ptr_sub(p, w.base))
}

// Doubles the levels the walk and its hook hold, at the walk's deepest level with `open` levels open in its hook, with
// registers `hs` and the text at `p`. Each level the walk adds opens one more in the hook at most. Returns 0, or the
// outcome when the limit is reached or memory is refused.
@(private)
deepen :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), hs: ^hook.Regs, p: [^]u8, open: u64) -> u8 {
	return hook.deepen(w, hs, int(open) - int(w.depth), at(w, p))
}

@(private)
fault :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), hs: hook.Regs, p: [^]u8, kind: tape.Fault_Kind, detail := Detail.None) -> hook.Walk_Result {
	w.regs^ = hs
	return hook.walk_result(at(w, p), u8(kind), u8(detail))
}

// The result `deepen` gave at the bracket `p`.
@(private, cold)
too_deep :: #force_no_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), hs: hook.Regs, p: [^]u8, outcome: u8) -> hook.Walk_Result {
	w.regs^ = hs
	return hook.walk_result(at(w, p), outcome)
}

@(private)
stopped :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), hs: hook.Regs, p: [^]u8) -> hook.Walk_Result {
	w.regs^ = hs
	return hook.walk_result(at(w, p), hook.WALK_STOPPED)
}

// The walk's result for a root value that ends at `p`.
@(private)
done :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), hs: hook.Regs, p: [^]u8) -> hook.Walk_Result {
	w.regs^ = hs
	return hook.walk_result(at(w, p), 0)
}
