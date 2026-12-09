package json

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Record framing over `.Lines`, `.Seq`, `.Concatenated`, `.Elements`, and `.Members` for JSON record streams.

// `record_frame` of the records `r` of a JSON spec, in the walk for hook `H`.
@(private)
record_frame_of :: #force_inline proc(r: ^tape.Records, $S: Spec, $LAX: bool, $H: typeid, allocator: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	j := container_of(r, Records, "records")
	return record_frame(j, (^Walk(S, H, LAX, C))(&j.walk), allocator)
}

// The next record's first byte, and under `.Lines` its line's end less a CR, under `.Seq` the next 0x1E or text end,
// and under `.Concatenated`, `.Elements` and `.Members` the text's end. False once the records have ended, or in a text
// in pieces once the window holds no more.
@(private)
record_frame :: #force_inline proc(r: ^Records, w: ^Walk($S, $H, $LAX, $C), allocator: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
	if r.at == .Done {
		return
	}
	if r.framing == .Lines || r.framing == .Seq {
		seq := r.framing == .Seq
		when LAX {
			if r.opts.pieces != nil {
				w0 := (^Walk(S, hook.No_Hooks, LAX, hook.NO_HOOKS_CAPS))(w)
				if seq {
					return record_frame_delim_window(r, w0, true)
				}
				return record_frame_delim_window(r, w0, false)
			}
		}
		if seq {
			return record_frame_delim(r, S, true)
		}
		return record_frame_delim(r, S, false)
	}
	if r.framing == .Concatenated {
		return record_frame_concat(r, (^Walk(S, hook.No_Hooks, LAX, hook.NO_HOOKS_CAPS))(w))
	}
	return record_frame_other(r, S, LAX, allocator)
}

// `record_frame` under `.Lines` (`SEQ == false`) or `.Seq` (`SEQ == true`) on a whole text.
@(private)
record_frame_delim :: #force_inline proc "contextless" (r: ^Records, $S: Spec, $SEQ: bool) -> (lo, cut: u64, ok: bool) #no_bounds_check {
	n := u64(len(r.src))
	base := raw_data(r.src)
	end := base[n:]
	for {
		q := skip_white_spec(base[r.pos:], end, S) when SEQ else kernel.skip_ws(base[r.pos:], end)
		lo = u64(intrinsics.ptr_sub(q, base))
		if lo == n {
			r.pos, r.at = n, .Done
			return
		}
		when SEQ {
			if r.src[lo] == 0x1e {
				r.seq_rs, r.pos = true, lo + 1
				continue
			}
			r.seq_unframed = !r.seq_rs
		}
		delim := u8(0x1e) when SEQ else u8('\n')
		if i := kernel.index_byte(r.src[lo:], delim); i >= 0 {
			cut = lo + u64(i)
			r.pos = cut + 1
			when SEQ {
				r.seq_rs = true
			}
		} else {
			cut, r.pos = n, n
		}
		when !SEQ {
			if r.src[cut - 1] == '\r' {
				cut -= 1
			}
		}
		return lo, cut, true
	}
}

// `record_frame` under `.Lines` (`SEQ == false`) or `.Seq` (`SEQ == true`) in a text in pieces.
@(private)
record_frame_delim_window :: proc "contextless" (r: ^Records, w: ^Walk($S, hook.No_Hooks, $LAX, hook.NO_HOOKS_CAPS), $SEQ: bool) -> (lo, cut: u64, ok: bool) #no_bounds_check {
	n := u64(len(r.src))
	more := !r.opts.pieces.last
	if !piece_start(r, w) {
		return
	}
	base := raw_data(r.src)
	end := base[n:]
	if !r.open {
		for {
			q := skip_white_spec(base[r.pos:], end, S) when SEQ else kernel.skip_ws(base[r.pos:], end)
			r.pos = u64(intrinsics.ptr_sub(q, base))
			if r.pos == n {
				if !more {
					r.at = .Done
				}
				return
			}
			when SEQ {
				when S == .Json5 {
					if more && r.src[r.pos] >= 0xc2 && n - r.pos < 3 {
						return
					}
				}
				if r.src[r.pos] == 0x1e {
					r.seq_rs = true
					r.pos += 1
					continue
				}
				r.seq_unframed = !r.seq_rs
			}
			r.open, r.seen = true, r.pos
			break
		}
	}
	delim := u8(0x1e) when SEQ else u8('\n')
	if i := kernel.index_byte(r.src[r.seen:], delim); i >= 0 {
		cut = r.seen + u64(i)
		when SEQ {
			r.seq_rs = true
		}
	} else if more {
		r.seen = n
		return
	} else {
		cut = n
	}
	lo = r.pos
	r.open, r.pos = false, min(cut + 1, n)
	when !SEQ {
		if r.src[cut - 1] == '\r' {
			cut -= 1
		}
	}
	return lo, cut, true
}

// `record_frame` under `.Concatenated`: skips white space and comments to the next value's first byte, keeping `r.pos`
// there until the record's walk succeeds.
@(private)
record_frame_concat :: proc "contextless" (r: ^Records, w: ^Walk($S, hook.No_Hooks, $LAX, hook.NO_HOOKS_CAPS)) -> (lo, cut: u64, ok: bool) #no_bounds_check {
	when LAX {
		if r.opts.pieces != nil {
			if !piece_start(r, w) {
				return
			}
			if r.skip_line {
				n := u64(len(r.src))
				if i := kernel.index_byte(r.src[r.pos:], '\n'); i >= 0 {
					r.pos += u64(i) + 1
					r.skip_line = false
				} else {
					r.pos = n
					if !window_more(r) {
						r.skip_line = false
						r.at = .Done
					}
					return
				}
			}
		}
	}
	base := raw_data(r.src)
	n := u64(len(r.src))
	end := base[n:]
	q := element_gap(base[r.pos:], end, S)
	if q == nil {
		// Unfinished or invalid comment in the gap before the next value.
		_ = frame_tail(r, w)
		return
	}
	if q == end {
		if window_more(r) {
			r.pos = u64(intrinsics.ptr_sub(kernel.skip_ws(base[r.pos:], end), base))
		} else {
			r.pos, r.at = n, .Done
		}
		return
	}
	lo = u64(intrinsics.ptr_sub(q, base))
	r.pos = lo
	return lo, n, true
}

// `record_frame` under `.Elements` and `.Members`: the shared framing over JSON's grammar.
@(private)
record_frame_other :: #force_inline proc(r: ^Records, $S: Spec, $LAX: bool, allocator: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
	W :: Walk(S, hook.No_Hooks, LAX, hook.NO_HOOKS_CAPS)
	when LAX {
		if r.opts.pieces != nil && r.at != .Done && !piece_start(r, (^W)(&r.walk)) {
			return
		}
	}
	open :: proc(r: ^Records, _, _: ^build.Frame_Level, object: bool, depth: u64) -> build.Frame_Step {
		return frame_open(r, (^W)(&r.walk), object, depth)
	}
	child :: #force_inline proc(r: ^Records, lv: ^build.Frame_Level, object: bool) -> (u64, build.Frame_Step) {
		return frame_child(r, (^W)(&r.walk), lv, object)
	}
	pass :: proc(r: ^Records, _: ^build.Frame_Level, depth: u64, allocator: runtime.Allocator) -> build.Frame_Step {
		return frame_pass(r, (^W)(&r.walk), depth, allocator)
	}
	tail :: proc(r: ^Records) -> build.Frame_Step {
		return frame_tail(r, (^W)(&r.walk))
	}
	lo, ok = build.frame_path(r, &r.frame, &FORMATS[S], &RULES, allocator, open, child, pass, tail)
	return lo, u64(len(r.src)), ok
}

// JSON's `open` of the framing: the container of kind `object` past the gap at `pos`, which takes a step of
// `Budget.steps` and a level of the depth the read takes. Any other value, a gap that fails and a container past the
// budget are `pass`'s to judge.
@(private)
frame_open :: proc "contextless" (r: ^Records, w: ^Walk($S, hook.No_Hooks, $LAX, hook.NO_HOOKS_CAPS), object: bool, depth: u64) -> build.Frame_Step {
	base := raw_data(r.src)
	end := base[len(r.src):]
	q := element_gap(base[r.pos:], end, S)
	if q == nil || q == end || q[0] != ('{' if object else '[') || depth + 1 > tape.read_depth(r.opts) {
		return .Other
	}
	when LAX {
		if w.steps[0] <= 1 {
			return .Other
		}
		w.steps[0] -= 1
	}
	r.pos = u64(intrinsics.ptr_sub(q, base)) + 1
	return .Done
}

// JSON's `child` of the framing: past the open bracket, or the value at `pos` and the comma after it, the next value,
// past its key and colon in an object, or the container's close. A byte these checks refuse is judged by the walk
// entered where the step started, whose fault is the step's.
@(private)
frame_child :: #force_inline proc "contextless" (r: ^Records, w: ^Walk($S, hook.No_Hooks, $LAX, hook.NO_HOOKS_CAPS), lv: ^build.Frame_Level, object: bool) -> (u64, build.Frame_Step) #no_bounds_check {
	base := raw_data(r.src)
	end := base[len(r.src):]
	close := u8('}') if object else ']'
	place := PLACE_OPEN if lv.passed == 0 else PLACE_AFTER
	q := element_gap(base[r.pos:], end, S)
	if q != nil && q != end && place == PLACE_AFTER && q[0] != close {
		q = element_gap(q[1:], end, S) if q[0] == ',' else nil
		if q != nil && q != end && S == .Json && q[0] == close {
			q = nil
		}
	}
	if q == nil || q == end {
		return 0, frame_refused(r, w, place, r.pos, object)
	}
	at := u64(intrinsics.ptr_sub(q, base))
	if q[0] == close {
		return at + 1, .End
	}
	if !object {
		return at, .Done
	}
	h: Member_Key
	regs: hook.Regs
	res := key_walk(r, (^Walk(S, Member_Key, LAX, hook.NO_HOOKS_CAPS))(w), at, &h, &regs)
	if u8(res) != hook.WALK_STOPPED {
		return 0, frame_refused(r, w, place, r.pos, object)
	}
	past := u64(res) >> 16
	q = element_gap(base[past:], end, S)
	q = element_gap(q[1:], end, S) if q != nil && q != end && q[0] == ':' else nil
	if q == nil || q == end {
		return 0, frame_refused(r, w, PLACE_COLON, past, true)
	}
	r.key = h.key
	return u64(intrinsics.ptr_sub(q, base)), .Done
}

// JSON's `pass` of the framing: judges the value past the white space at `pos`, `depth` containers deep, as the walk
// of the whole text judges it, and moves `pos` past it.
@(private)
frame_pass :: proc(r: ^Records, w: ^Walk($S, hook.No_Hooks, $LAX, hook.NO_HOOKS_CAPS), depth: u64, allocator: runtime.Allocator) -> build.Frame_Step {
	base := raw_data(r.src)
	n := u64(len(r.src))
	none: hook.No_Hooks
	regs: hook.Regs
	ctx := context
	when LAX {
		left := w.steps[0]
	}
	lo := u64(intrinsics.ptr_sub(kernel.skip_ws(base[r.pos:], base[n:]), base))
	res := record_walk(r, w, lo, base[n:], tape.read_depth(r.opts) - depth, &none, &regs, allocator, &ctx, false, hook.no_hook, r.opts.budget.nodes)
	if u8(res) != 0 || window_more(r) && u64(res) >> 16 == n {
		when LAX {
			w.steps[0] = left
		}
		return walk_refused(r, res, S)
	}
	r.pos = u64(res) >> 16
	return .Done
}

@(private)
walk_attach_temp :: #force_inline proc "contextless" (r: ^Records, w: ^Walk($S, $H, $LAX, $C), stack: []u32, h: ^H, regs: ^hook.Regs, limit: u64, keep_steps: bool) {
	when LAX {
		left := w.steps[0]
	}
	walk_start(w, r.src, raw_data(stack), h, regs, {}, nil, limit, r.opts.tolerate, r.opts.budget.steps)
	when LAX {
		w.piece[0] = nil
		if keep_steps {
			w.steps[0] = left
		}
	}
}

@(private)
walk_detach :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C)) {
	w.hooks, w.regs, w.ctx, w.stack, w.allocator = nil, nil, nil, nil, {}
}

// JSON's `tail` of the framing: the white space and comments past the root to the text's end, as the walk judges
// them. In a window that more bytes follow they are judged to its end, and read again from the first comment in the
// next, as the window's end may cut one.
@(private)
frame_tail :: proc "contextless" (r: ^Records, w: ^Walk($S, hook.No_Hooks, $LAX, hook.NO_HOOKS_CAPS)) -> build.Frame_Step {
	base := raw_data(r.src)
	end := base[len(r.src):]
	stack: [1]u32
	none: hook.No_Hooks
	regs: hook.Regs
	walk_attach_temp(r, w, stack[:], &none, &regs, 1, false)
	res := walk_tail(w, hook.walk_result(r.pos, 0), end, hook.no_hook)
	walk_detach(w)
	if u8(res) != 0 && walk_refused(r, res, S) == .Fault {
		return .Fault
	}
	if window_more(r) {
		r.pos = u64(intrinsics.ptr_sub(kernel.skip_ws(base[r.pos:], end), base))
		return .Wait
	}
	return .Done
}

// The step's verdict on the bytes at `at`, at `place` in a container of kind `object`, which the framing's checks
// refuse: the walk entered there judges them.
@(private, cold)
frame_refused :: proc "contextless" (r: ^Records, w: ^Walk($S, hook.No_Hooks, $LAX, hook.NO_HOOKS_CAPS), place: u8, at: u64, object: bool) -> build.Frame_Step {
	stack: [2]u32
	none: hook.No_Hooks
	regs: hook.Regs
	walk_attach_temp(r, w, stack[:], &none, &regs, tape.read_depth(r.opts), true)
	w.depth = 2
	res := enter_place(place, raw_data(r.src)[at:], raw_data(r.src)[len(r.src):], 1 << 1 | u64(object), w, regs.a, regs.b, regs.c, hook.no_hook)
	walk_detach(w)
	return walk_refused(r, res, S)
}

// The verdict on a step whose walk gave `res`, a fault or a value that reached the window's end: `.Wait` in a window
// that more bytes follow when they may change it, else `.Fault` with the records ended at the walk's error.
@(private, cold)
walk_refused :: proc "contextless" (r: ^Records, res: hook.Walk_Result, $S: Spec) -> build.Frame_Step {
	base := raw_data(r.src)
	n := u64(len(r.src))
	if window_more(r) && piece_cut(r.src, res, S) {
		return .Wait
	}
	lo := base[r.opts.pieces.from:] if r.opts.pieces != nil else base
	_, r.err, _ = hook.walk_error(described(res, base, lo, base[n:], S == .Json5), &RULES)
	r.at = .Done
	return .Fault
}

// Whether more bytes follow the window of a text in pieces.
@(private)
window_more :: #force_inline proc "contextless" (r: ^Records) -> bool {
	return r.opts.pieces != nil && !r.opts.pieces.last
}

// Whether bytes past the window `src` may change the walk's result `res`: a value that ends at the window's end, as a
// number may go on, a fault at its end, which a token it cuts gives as `.Truncated`, a fault at a `/` or a JSON5 lead
// byte of white space that the window's end may cut, and one at a tolerated `Infinity` or `NaN` it cuts.
@(private)
piece_cut :: proc "contextless" (src: []u8, res: hook.Walk_Result, $S: Spec) -> bool #no_bounds_check {
	n := u64(len(src))
	at := u64(res) >> 16
	switch u8(res) {
	case 0:
		return at == n
	case u8(tape.Fault_Kind.Truncated):
		return true
	case u8(tape.Fault_Kind.Bad_Char), u8(tape.Fault_Kind.Bad_Number):
		if at >= n {
			return false
		}
		cut, infinity, nan := string(src[at:]), "Infinity", "NaN"
		if len(cut) < 8 && (cut == infinity[:len(cut)] || len(cut) < 3 && cut == nan[:len(cut)]) {
			return true
		}
		when S != .Json {
			return u8(res) == u8(tape.Fault_Kind.Bad_Char) && (src[at] == '/' && at + 1 == n || S == .Json5 && src[at] >= 0xc2 && n - at < 3)
		}
	}
	return false
}

// In a text in pieces, readies the records' walk for the window: its gap table drops what the last window held, and
// the byte order mark is judged once the window holds enough of it. False while it does not.
@(private)
piece_start :: proc "contextless" (r: ^Records, w: ^Walk($S, hook.No_Hooks, $LAX, hook.NO_HOOKS_CAPS)) -> bool {
	p := r.opts.pieces
	if p.from != r.window {
		gaps_drop(&w.gaps, p.from)
		r.window = p.from
	}
	if r.at == .Start {
		if !p.last && piece_bom_open(r.src) {
			return false
		}
		r.pos, r.at = u64(spell.bom_length(r.src)), .Open
	}
	return true
}

// The first byte past the white space and comments from `p`, nil at a comment that does not end.
@(private)
element_gap :: #force_inline proc "contextless" (p, end: [^]u8, $S: Spec) -> [^]u8 {
	when S == .Json {
		return kernel.skip_ws(p, end)
	} else {
		q, _, kind := comment_run(p, end, false, S)
		return q if kind == .None else nil
	}
}

// The hook of the walk that reads a member's key, which keeps the key and stops the walk.
@(private)
Member_Key :: struct {
	protocol: hook.Protocol(hook.NO_HOOKS_CAPS, hook.Unused, hook.Unused, hook.Unused),
	key:      tape.Token,
}

#assert(size_of(Walk(.Json5, Member_Key, true, hook.NO_HOOKS_CAPS)) == size_of(Walk(.Json, hook.No_Hooks, true, hook.NO_HOOKS_CAPS)))
#assert(offset_of(Walk(.Json5, Member_Key, true, hook.NO_HOOKS_CAPS), gaps) == offset_of(Walk(.Json, hook.No_Hooks, true, hook.NO_HOOKS_CAPS), gaps))

@(private)
member_key_hook :: proc "contextless" (h: ^Member_Key, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	h.key = t
	return s, .Stop
}

// The level of the root object, as the walk's states name a container: its depth and its kind bit.
@(private)
MEMBER_LEVEL :: u64(1 << 1 | 1)

// Walks the key of the member at `at` for hook `h`, which stops on it, and returns the walk's result.
@(private)
key_walk :: proc "contextless" (r: ^Records, w: ^Walk($S, Member_Key, $LAX, $C), at: u64, h: ^Member_Key, regs: ^hook.Regs) -> hook.Walk_Result {
	stack: [2]u32
	walk_attach_temp(r, w, stack[:], h, regs, tape.read_depth(r.opts), true)
	w.depth = min(w.limit, WALK_LEVELS)
	res := enter_member(raw_data(r.src)[at:], raw_data(r.src)[len(r.src):], MEMBER_LEVEL, indent_start(w), w, regs.a, regs.b, regs.c, GAP_OFF, member_key_hook)
	walk_detach(w)
	return res
}
