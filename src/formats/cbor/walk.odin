package cbor

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/codec/binary"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// The walk of a CBOR data item (RFC 8949). One loop reads the item and every item inside it, judges each byte it reads
// and gives tokens to the hook. A tag is a fact before its content, and tags 2 to 5 are folded into the one number they
// spell.

// The bytes of a walk's frame, its open levels and its state, which stay under `hook.READ_STACK` with room for the reads'
// own calls. A replay's frame holds `REWALK_LEVELS` levels and no state.
#assert(size_of(Walk(.Length_First, hook.No_Hooks, true, hook.NO_HOOKS_CAPS)) + WALK_LEVELS * size_of(Level(.Length_First)) <= 32 * 1024)

// A walk's state outside its loop, for hook type `H` of capabilities `C`, its protocol's. A walk with `LAX` counts its
// containers within `Budget.steps`, and one without counts nothing, with no count in its code. Every walk takes the
// rules of `tolerate`, which it tests only at a byte it would refuse.
@(private)
Walk :: struct($S: Spec, $H: typeid, $LAX: bool, $C: hook.Capabilities) {
	src:       []u8,
	// The length of the text `src` is the start of, for a walk of a part that ends before the text does, else 0.
	whole:     u64,
	hooks:     ^H,
	// The address one past the hook's room for nodes, for a hook with `.Rooms`.
	rooms:     uintptr,
	stack:     [^]Level(S),
	allocator: runtime.Allocator, // what `stack` grows in past the frame's levels
	ctx:       ^runtime.Context, // the caller's, for the calls of `allocator`, nil only when the frame's levels suffice
	depth:     u64, // levels `stack` and the hook hold
	limit:     u64, // `Budget.depth`
	room:      u64, // levels `stack` holds
	owned:     bool, // `stack` is the allocator's
	lax_utf8:  bool, // `.Invalid_Utf8` is tolerated
	refuse:    bool, // `Options.dups` is `.Refuse`, which a key that repeats the one before it is a fault of
	tolerated: bool, // the walk took a rule of the tolerances
	// With `LAX`, one more than the containers the walk may still open within `Budget.steps`, 0 once it opened one past
	// it.
	steps:     [int(LAX)]u64,
	// With `.Windows`, the text in pieces whose window the walk reads, nil for a whole text.
	piece:     [int(.Windows in C)]^Piece,
}

// Sets up walk `w` of `src` for hook `h`, with its levels in `stack`, which holds `room` of them, within `limit` levels
// and the rules of `opts`. The caller sets what the walk's kind adds, and its depth.
@(private)
walk_init :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), src: []u8, h: ^H, stack: [^]Level(S), limit, room: u64, opts: Options) {
	w.src, w.hooks, w.stack, w.limit, w.room = src, h, stack, limit, room
	w.lax_utf8, w.refuse = .Invalid_Utf8 in opts.tolerate, opts.dups == .Refuse
}

// The capability a walk of a text in windows adds to its hook's.
@(private)
WINDOWS :: hook.Capabilities{.Windows}

// Gives the hook token `t`, growing the hook's room first for a node it has no place for. With `LAX` the walk takes a
// step of `Budget.steps` per container, and stops at the first past it with no token. `.Stop` when the room cannot
// grow.
@(private)
give :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), hs: ^hook.Regs, t: tape.Token, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), d: u64 = 0) -> hook.Action {
	when .Rooms in C {
		if t.kind != .End && t.role <= .Key && uintptr(hs.a) == w.rooms && !grow_room(w, hs, t.lo) {
			return .Stop
		}
	}
	when LAX {
		if t.kind > .Plain && t.kind != .End {
			w.steps[0] -= 1
			if w.steps[0] == 0 {
				return .Stop
			}
		}
	}
	when .Windows in C {
		if s := w.piece[0]; s != nil && !binary.piece_track(w.ctx, &s.base, t, d) {
			return .Stop
		}
	}
	// A walk with no hook keeps its registers as they are, which the optimizer cannot see from the call alone.
	when H == hook.No_Hooks {
		return .Next
	} else {
		a: hook.Action
		hs^, a = on(w.hooks, hs^, t)
		return a
	}
}

// `hook.rooms_need` on a copy of the registers, so that the walk's own stay in machine registers.
@(private = "file")
grow_room :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), hs: ^hook.Regs, at: u64) -> bool {
	r := hs^
	ok := hook.rooms_need(w, &r, at)
	hs^ = r
	return ok
}

// Reads the item at `lo` and every item inside it, in the levels `d0` deep whose innermost frame is `top0`, and gives
// their tokens to `on` from registers `regs`, which hold the hook's last registers when it returns. The result's offset
// is one past the root item, with no look at what follows it, or the fault's or the stop's. A fresh item starts with
// `d0` and `top0` 0, where no key is due and a break faults. With `passing` the hook skipped the key before `lo`, whose
// value's tags are still given. In a window of a text in pieces that more bytes follow, an item the window does not
// hold whole ends the walk before it, as `piece_cut` says.
@(private)
run :: proc "contextless" (w: ^Walk($S, $H, $LAX, $C), lo, d0, top0: u64, regs: ^hook.Regs, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), passing0 := false) -> hook.Walk_Result #no_bounds_check {
	STRICT :: S != .Cbor
	src := w.src
	n := u64(len(src))
	hs := regs^
	defer regs^ = hs
	i, d, top := lo, d0, top0
	// The hook skipped the key whose value starts at `i`: its tags are given, and the value is judged with no token.
	passing := passing0
	for {
		if i >= n {
			return short(w, i, d, top, passing)
		}
		start := i
		b := src[i]
		ai := b & 31
		key_due := key_is_due(top)
		role := tape.Role.Key if key_due else .Value
		val_role := tape.Role.Value when .Expects in C else role
		// What the hook answered a scalar, which on a key may be `Skip`.
		a := hook.Action.Next
		// A key is an integer, a byte string or a text string, or the break that ends an indefinite map, which is 0xff.
		if key_due && b - 0x80 < 0x7f {
			if CLASS[b] == .Reserved {
				return fault(i, .Bad_Char, .Reserved_Info)
			}
			return fault(i, .Bad_Char, .Bad_Key)
		}
		when .Skips in C {
			if passing && CLASS[b] != .Tag {
				passing = false
				r := judge_item(w, i, d, 0, 0)
				if u8(r) != 0 {
					return nested(w, r, .Pass, i, d, top)
				}
				i = u64(r) >> 16
				if end := count_down(w, &hs, i, &d, &top, on); end != 0 {
					return end
				}
				continue
			}
		}
		// `Class` has 16 values, which the mask tells the optimizer, so the jump table has no range test.
		switch Class(u8(CLASS[b]) & 15) {
		case .Int:
			arg, hl, ok := read_head(src, i, ai)
			if !ok {
				return short(w, start, d, top, passing)
			}
			if STRICT && !shortest(ai, arg) {
				return fault(i, .Bad_Char, .Not_Preferred)
			}
			i += hl
			if a = give(w, &hs, {lo = start, n = u32(hl), kind = .Number, role = role, spelling = NUMBER_INT}, on); a == .Stop {
				return hook.walk_result(i, hook.WALK_STOPPED)
			}
		case .Text:
			when .Expects in C && .Windows not_in C {
				if key_due && ai <= 16 {
					arg := u64(ai)
					q := i + 1
					if arg <= n - q && binary.expected_text(hs.b, src, q, arg) {
						hs.b += hook.EXPECTED_STRIDE
						i = q + arg
						break
					}
				}
			}
			arg, hl, ok := read_head(src, i, ai)
			if !ok || arg > n - i - hl {
				return short(w, start, d, top, passing)
			}
			if arg > u64(max(u32)) {
				return fault(i, .Too_Wide)
			}
			q := i + hl
			t := tape.Token{lo = q, n = u32(arg), kind = .String, role = role, spelling = head_spelling(hl)}
			if !spell.ascii_16(src, q, arg) {
				bad, lax := spell.text_scan(src, q, arg, w.lax_utf8)
				if bad >= 0 {
					return fault(q + u64(bad), .Bad_Char, .Invalid_Utf8)
				}
				if lax {
					w.tolerated = true
					t.spelling |= tape.SPELLING_DECODE | tape.SPELLING_LAX
				}
			}
			if STRICT && !shortest(ai, arg) {
				return fault(i, .Bad_Char, .Not_Preferred)
			}
			i = q + arg
			if a = give(w, &hs, t, on); a == .Stop {
				return hook.walk_result(i, hook.WALK_STOPPED)
			}
		case .Bytes:
			arg, hl, ok := read_head(src, i, ai)
			if !ok || arg > n - i - hl {
				return short(w, start, d, top, passing)
			}
			if arg > u64(max(u32)) {
				return fault(i, .Too_Wide)
			}
			if STRICT && !shortest(ai, arg) {
				return fault(i, .Bad_Char, .Not_Preferred)
			}
			q := i + hl
			// A byte string key reads as the base64 of its payload.
			spelling := head_spelling(hl) | (tape.SPELLING_DECODE if key_due else 0)
			i = q + arg
			if a = give(w, &hs, {lo = q, n = u32(arg), kind = .Bytes, role = role, spelling = spelling}, on); a == .Stop {
				return hook.walk_result(i, hook.WALK_STOPPED)
			}
		case .Array, .Map:
			arg, hl, ok := read_head(src, i, ai)
			if !ok {
				return short(w, start, d, top, passing)
			}
			// Head truncation is checked before depth limit; shortest-head and count after.
			if d >= w.depth {
				if k := binary.deepen(w, &hs, i); k != 0 {
					return hook.walk_result(i, k)
				}
			}
			if STRICT && !shortest(ai, arg) {
				return fault(i, .Bad_Char, .Not_Preferred)
			}
			// A map's count is of pairs, two items each, and every item takes at least a byte.
			pair := u64(b >> 5) & 1
			if arg > (n - i - hl) >> pair {
				if k := count_short(w, i, hl, arg, pair); k != 0 {
					return k
				}
			}
			t := tape.Token{lo = i, n = u32(hl), kind = tape.Kind(u8(tape.Kind.Array) + u8(pair)), role = val_role}
			i += hl
			// An empty container waits for one item, which the count below supplies at once.
			frame := frame_of(arg, pair)
			if a = give(w, &hs, t, on, d); a != .Next {
				end, done := opened(w, &hs, a, start, i, d, top, on)
				if done {
					return nested(w, end, hook.nest_of(a), start, d, top)
				}
				i = u64(end) >> 16
				break
			}
			w.stack[d] = {frame = top}
			d += 1
			top = frame
			if arg != 0 {
				continue
			}
		case .False, .True, .Null:
			i += 1
			when .Expects in C {
				if b == 0xf6 {
					if give(w, &hs, {lo = start, n = 1, kind = .Null, role = .Value}, on) == .Stop {
						return hook.walk_result(i, hook.WALK_STOPPED)
					}
				} else if b == 0xf5 {
					if give(w, &hs, {lo = start, n = 1, kind = .True, role = .Value}, on) == .Stop {
						return hook.walk_result(i, hook.WALK_STOPPED)
					}
				} else {
					if give(w, &hs, {lo = start, n = 1, kind = .False, role = .Value}, on) == .Stop {
						return hook.walk_result(i, hook.WALK_STOPPED)
					}
				}
			} else {
				if give(w, &hs, {lo = start, n = 1, kind = .Null if b == 0xf6 else tape.Kind(b - 0xf3), role = role}, on) == .Stop {
					return hook.walk_result(i, hook.WALK_STOPPED)
				}
			}
		case .Float:
			wide := u64(1) << (ai - 24)
			if i + 1 + wide > n {
				return short(w, start, d, top, passing)
			}
			if STRICT {
				if f := float_fault(src[i + 1:i + 1 + wide], S); f != .None {
					return fault(i, .Bad_Char, f)
				}
			}
			i += 1 + wide
			if give(w, &hs, {lo = start, n = u32(1 + wide), kind = .Number, role = val_role, spelling = NUMBER_FLOAT}, on) == .Stop {
				return hook.walk_result(i, hook.WALK_STOPPED)
			}
		case .Simple:
			i += 1
			if give(w, &hs, {lo = start, n = 1, kind = .Null, role = val_role, spelling = simple_spelling(ai)}, on) == .Stop {
				return hook.walk_result(i, hook.WALK_STOPPED)
			}
		case .Simple_8:
			if i + 1 >= n {
				return short(w, start, d, top, passing)
			}
			if src[i + 1] < 32 {
				return fault(i, .Bad_Char, .Bad_Simple)
			}
			i += 2
			if give(w, &hs, {lo = start, n = 2, kind = .Null, role = val_role, spelling = simple_spelling(src[start + 1])}, on) == .Stop {
				return hook.walk_result(i, hook.WALK_STOPPED)
			}
		case .Tag:
			tag, hl, ok := read_head(src, i, ai)
			if !ok {
				return short(w, start, d, top, passing)
			}
			if STRICT && !shortest(ai, tag) {
				return fault(i, .Bad_Char, .Not_Preferred)
			}
			if i + hl >= n {
				return short(w, start, d, top, passing)
			}
			if STRICT && tag == 0 && src[i + hl] == 0x7f {
				return hook.walk_result(start, hook.WALK_TOO_DEEP) if d >= w.limit else fault(i + hl, .Bad_Char, .Not_Preferred)
			}
			if tag == 0 && date_short(w, i + hl) {
				return short(w, start, d, top, passing)
			}
			t := tape.Token{lo = i, n = u32(hl), kind = .Number, role = .Tag_Number}
			i += hl
			if tag >= 2 && tag <= 5 {
				from_at, from_pos: u64
				when .Windows in C {
					if p := w.piece[0]; p != nil {
						from_at, from_pos = p.chunks.at, p.chunks.read
					}
				}
				r := folded(src, i, tag, STRICT, from_at, from_pos)
				if r.fault != 0 {
					when .Windows in C {
						if p := w.piece[0]; p != nil && p.more && r.resume > 0 {
							p.chunks = {r.resume_at, r.resume, false}
						}
					}
					return short_fault(w, r.fault, start, d, top, passing)
				}
				v := tape.Token{lo = i, n = u32(r.end - i), kind = .Number, role = val_role, spelling = r.spelling}
				i = r.end
				if give(w, &hs, t, on) == .Stop {
					return hook.walk_result(v.lo, hook.WALK_STOPPED)
				}
				when .Skips in C {
					if passing {
						passing = false
						break
					}
				}
				if give(w, &hs, v, on) == .Stop {
					return hook.walk_result(i, hook.WALK_STOPPED)
				}
				break
			}
			if at := tag_content_fault(src, i, tag); at != NO_FAULT {
				// An indefinite content is refused at its head, which comes first.
				if STRICT && src[i] & 31 == 31 && src[i] >> 5 >= 2 && src[i] >> 5 <= 5 {
					return fault(i, .Bad_Char, .Not_Preferred)
				}
				return fault(at, .Bad_Char, .Bad_Tag_Content)
			}
			if d >= w.depth {
				if k := binary.deepen(w, &hs, start); k != 0 {
					return hook.walk_result(start, k)
				}
			}
			w.stack[d] = {frame = top}
			d += 1
			top = FLAG_TAG | 1
			if give(w, &hs, t, on) == .Stop {
				return hook.walk_result(i, hook.WALK_STOPPED)
			}
			continue
		case .Indefinite_String:
			major := b >> 5
			when !STRICT {
				if end := one_chunk(src, i, major); end != 0 {
					t := tape.Token{lo = i + 1, n = u32(end - i - 2), kind = .Bytes if major == 2 else .String, role = role, spelling = tape.SPELLING_DECODE | STR_INDEF | head_spelling(1)}
					i = end
					if a = give(w, &hs, t, on); a == .Stop {
						return hook.walk_result(i, hook.WALK_STOPPED)
					}
					break
				}
			}
			from, lax := i + 1, false
			when .Windows in C {
				if p := w.piece[0]; p != nil && p.chunks.at == i && p.chunks.read > i {
					from, lax = p.chunks.read, p.chunks.lax
				}
			}
			s := string_item(src, i, major, w.lax_utf8, from, lax)
			if s.fault != 0 {
				when .Windows in C {
					if p := w.piece[0]; p != nil && p.more {
						p.chunks = {i, s.resume, s.lax}
					}
				}
				return short_fault(w, s.fault, start, d, top, passing)
			}
			if STRICT {
				return fault(i, .Bad_Char, .Not_Preferred)
			}
			spelling := s.spelling
			if s.spelling & tape.SPELLING_LAX != 0 {
				w.tolerated = true
			}
			if major == 2 && key_due {
				spelling |= tape.SPELLING_DECODE
			}
			i = s.end
			if a = give(w, &hs, {lo = s.lo, n = u32(s.n), kind = .Bytes if major == 2 else .String, role = role, spelling = spelling}, on); a == .Stop {
				return hook.walk_result(i, hook.WALK_STOPPED)
			}
		case .Indefinite_Container:
			if STRICT {
				return hook.walk_result(i, hook.WALK_TOO_DEEP) if d >= w.limit else fault(i, .Bad_Char, .Not_Preferred)
			}
			if d >= w.depth {
				if k := binary.deepen(w, &hs, i); k != 0 {
					return hook.walk_result(i, k)
				}
			}
			pair := u64(b >> 5) & 1
			t := tape.Token{lo = i, n = 1, kind = tape.Kind(u8(tape.Kind.Array) + u8(pair)), role = val_role, spelling = STYLE_INDEFINITE}
			i += 1
			if a = give(w, &hs, t, on, d); a != .Next {
				end, done := opened(w, &hs, a, start, i, d, top, on)
				if done {
					return nested(w, end, hook.nest_of(a), start, d, top)
				}
				i = u64(end) >> 16
				break
			}
			w.stack[d] = {frame = top}
			d += 1
			top = indefinite_frame(pair)
			continue
		case .Break:
			if break_refused(top) {
				return fault(i, .Bad_Char, .Bad_Break)
			}
			i += 1
			top = top & ~COUNT_MASK | 1
		case .Reserved:
			if b >> 5 >= 4 && b >> 5 <= 6 && b != 0xdf && d >= w.limit {
				return hook.walk_result(i, hook.WALK_TOO_DEEP)
			}
			return fault(i, .Bad_Char, .Reserved_Info)
		}
		when S >= .Deterministic {
			if key_due && !keys_ordered(src, &w.stack[d - 1].prev[0], start, i, S) {
				return key_fault(src, w.stack[d - 1].prev[0], start, i, w.refuse)
			}
		}
		when .Skips in C {
			// The key leaves its pair's value due, so it completes no frame.
			if a == .Skip && key_due {
				top -= 1
				passing = true
				continue
			}
		}
		if end := count_down(w, &hs, i, &d, &top, on); end != 0 {
			return end
		}
	}
}

// Counts down the frames that the item that ended at `i` completes, in the levels `d` deep whose innermost frame is
// `top`, giving an `End` for each container it closes. Returns the walk's result once the root item ends or the hook
// stops, and 0 while the walk goes on, as a result is never 0 past the first item. A bool beside it is not threaded by
// the optimizer.
@(private)
count_down :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), hs: ^hook.Regs, i: u64, d, top: ^u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> hook.Walk_Result #no_bounds_check {
	for {
		if d^ == 0 {
			return hook.walk_result(i, 0)
		}
		top^ -= 1
		if top^ & COUNT_MASK != 0 {
			return 0
		}
		if top^ & FLAG_TAG == 0 {
			if give(w, hs, end_token(i, top^ & FLAG_INDEF != 0), on, d^) == .Stop {
				d^ -= 1
				return hook.walk_result(i, hook.WALK_STOPPED)
			}
		}
		d^ -= 1
		top^ = w.stack[d^].frame
	}
}

// Walks `src` and returns the end of its item or the error, and whether the walk used a rule of `opts.tolerate`. Only
// the one item may be in the text, and an empty text holds none.
@(private)
walk_text :: #force_inline proc "contextless" (src: []u8, $S: Spec, $LAX: bool, opts: Options, h: ^$H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (root_close: u64, err: tape.Error, tolerated: bool) {
	hook.check(H)
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	W :: Walk(S, H, LAX, C)
	run_fn :: #force_inline proc "contextless" (w: ^W, i, d, top: u64, hs: ^hook.Regs) -> hook.Walk_Result { return run(w, i, d, top, hs, on) }
	return binary.walk_text(W, Level(S), WALK_LEVELS, MAX_LEVELS, LAX, src, opts, &RULES, DETAILS, h, regs, allocator, ctx, walk_init, run_fn)
}

// The result of walking the item at `lo` of `src` within `limit` levels and, with `LAX`, the count `steps` of
// `tape.read_steps`, with the walk's levels in `allocator` past its frame, called in context `ctx`, whether it took a rule of
// `opts.tolerate`, and the steps it leaves. A hook with `.Walk` is given the walk, which its replays borrow. Its offset
// is where the item ends, unless the walk stopped or faulted.
@(private)
walk_item :: #force_inline proc "contextless" (src: []u8, lo: u64, $S: Spec, $LAX: bool, opts: Options, limit, steps: u64, h: ^$H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (r: hook.Walk_Result, tolerated: bool, left: u64) {
	hook.check(H)
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	W :: Walk(S, H, LAX, C)
	run_fn :: #force_inline proc "contextless" (w: ^W, i, d, top: u64, hs: ^hook.Regs) -> hook.Walk_Result { return run(w, i, d, top, hs, on) }
	return binary.walk_item(W, Level(S), WALK_LEVELS, MAX_LEVELS, LAX, src, lo, opts, limit, steps, h, regs, allocator, ctx, walk_init, run_fn)
}
