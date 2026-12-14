package hook

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/tape"

// Cross-window walk and hook state for streaming reads in pieces. Formats embed this as the first field of their
// own per-format piece state struct.
Piece_State :: struct {
	started:   bool,
	nest:      Nest,
	rested:    bool,
	tolerated: bool,
	regs:      Regs,
	steps:     u64, // with `Budget.steps`, one more than the remaining container opens allowed
	opened:    [dynamic]Open_Level, // currently open containers, root first
	names:     [dynamic]u8, // materialized key names for `opened`
	steps_buf: [dynamic]tape.Step,
	hook:      rawptr, // heap-allocated hook owned by this piece stream
	hook_free: proc(hook: rawptr, allocator: runtime.Allocator),
	answer:    [2]u64, // for `find`, byte span held in `Pieces.text`
	// Shared `Budget.memory` counters across all windows: `lists` covers `Piece_State` buffers and `Pieces.text`;
	// `blocks` covers the caller-allocated output blocks of each window.
	lists:     Memory_Budget,
	blocks:    Memory_Budget,
}

// How a streaming walk handles tokens inside a container whose hook returned `.Skip`, `.Rest`, `.Keep`, or
// `.Keep_Stubs` (plus `.Pass` for the value of a skipped key). Variants 0..4 match `Action` so `nest_of` is a cast.
Nest :: enum u8 {
	None,
	Skip,
	Rest,
	Keep,
	Keep_Stubs,
	Pass,
}

#assert(
	u8(Nest.None) == u8(Action.Next) &&
	u8(Nest.Skip) == u8(Action.Skip) &&
	u8(Nest.Rest) == u8(Action.Rest) &&
	u8(Nest.Keep) == u8(Action.Keep) &&
	u8(Nest.Keep_Stubs) == u8(Action.Keep_Stubs),
)

// One open container in a streaming read, tracking its current key or element index.
Open_Level :: struct {
	key:    tape.Token, // current object key token (`kind == .End` when no key is active)
	count:  u64, // number of values seen in this container
	name:   int, // byte offset of copied key text in `Piece_State.names`, or -1 while still in window
	name_n: u32,
	object: bool,
}

// Returns `p`'s state as `^P` (whose first field must be `Piece_State`), allocating it on the first call.
// Every call on a given `p` must pass the same `P`.
piece_state :: proc(p: ^tape.Pieces, $P: typeid) -> (s: ^P, err: runtime.Allocator_Error) {
	#assert(intrinsics.type_is_subtype_of(P, Piece_State))
	#assert(offset_of(P, started) == 0)
	if p.state == nil {
		if p.allocator.procedure == nil {
			p.allocator = context.allocator
		}
		state, nerr := new(P, p.allocator)
		took(nerr, state, size_of(P)) or_return
		p.state = state
		p.release = piece_release
	}
	return (^P)(p.state), nil
}

// Begins reading window `src` of piece stream `p`: allocates or fetches state `s` of type `P` (setting
// `p.release = release` when non-nil), validates the window bounds, and returns the offset-aligned slice `text`
// (`tape.piece_src`) and exclusive end offset `to`.
piece_begin :: proc(p: ^tape.Pieces, $P: typeid, release: proc(p: ^tape.Pieces), src: []u8) -> (s: ^P, text: []u8, to: u64, err: tape.Error) {
	state, serr := piece_state(p, P)
	if serr != nil {
		return nil, nil, 0, serr
	}
	if release != nil {
		p.release = release
	}
	to = tape.piece_window(p, src) or_return
	return state, tape.piece_src(src, p.from), to, nil
}

// Releases `Piece_State` and its owned hook/buffers. Format-specific release callbacks free their extra fields
// first and then call this.
piece_release :: proc(p: ^tape.Pieces) {
	s := (^Piece_State)(p.state)
	if s.hook != nil {
		s.hook_free(s.hook, p.allocator)
	}
	delete(s.opened)
	delete(s.names)
	delete(s.steps_buf)
	free(s, p.allocator)
}

// Returns the allocator for `Piece_State` buffers and `Pieces.text`, enforcing `Budget.memory` once `piece_blocks`
// has initialized it.
piece_lists :: proc "contextless" (p: ^tape.Pieces) -> runtime.Allocator {
	s := (^Piece_State)(p.state)
	if s.lists.limit == 0 {
		return p.allocator
	}
	return memory_budget(&s.lists)
}

// Returns the allocator for a window's output blocks backed by `allocator`. When `memory != 0`, pairs it with
// `s.lists` under one persistent `Budget.memory` cap across windows.
piece_blocks :: proc "contextless" (p: ^tape.Pieces, memory: u64, allocator: runtime.Allocator) -> runtime.Allocator {
	if memory == 0 {
		return allocator
	}
	s := (^Piece_State)(p.state)
	if s.lists.limit == 0 {
		s.lists = {backing = p.allocator, limit = memory, peer = &s.blocks}
		s.blocks = {limit = memory, peer = &s.lists}
	}
	if allocator.data != rawptr(&s.blocks) && allocator.data != rawptr(&s.lists) {
		s.blocks.backing = allocator
	}
	return memory_budget(&s.blocks)
}

// Rebuilds `p.open` from `s.opened` at a window boundary, copying any uncached key names out of `src` before the
// window advances. Reuses `s.names` in place when cached keys form a contiguous prefix without excess slack.
piece_path :: proc(p: ^tape.Pieces, src: []u8, f: ^tape.Format) -> runtime.Allocator_Error {
	s := (^Piece_State)(p.state)
	p.open = nil
	clear(&s.steps_buf)
	n_opened := len(s.opened)
	if n_opened == 0 {
		if cap(s.names) > 1024 {
			delete(s.names)
			s.names = {}
		} else {
			clear(&s.names)
		}
		return nil
	}

	lists := piece_lists(p)
	if s.steps_buf.allocator.procedure == nil {
		s.steps_buf.allocator = lists
	}

	// Check whether cached keys already form a contiguous prefix of `s.names` on the same allocator.
	opened := s.opened[:]
	can_reuse := s.names.allocator == lists
	prefix := 0
	est_bytes := 0
	has_uncached := false
	for &lv in opened {
		if !lv.object || lv.key.kind == .End {
			continue
		}
		if lv.name >= 0 {
			if lv.name != prefix || has_uncached {
				can_reuse = false
			}
			if u64(lv.name_n) > u64(max(int)) {
				return .Out_Of_Memory
			}
			n := int(lv.name_n)
			if n > max(int) - est_bytes {
				return .Out_Of_Memory
			}
			prefix += n
			est_bytes += n
		} else {
			has_uncached = true
			if u64(lv.key.n) > u64(max(int)) {
				return .Out_Of_Memory
			}
			kn := int(lv.key.n)
			if kn > max(int) - est_bytes {
				return .Out_Of_Memory
			}
			est_bytes += kn
		}
	}
	// Reclaim oversized `s.names` buffers after deep paths unwind so `Budget.memory` headroom recovers.
	if can_reuse && est_bytes <= max(int) / 2 && cap(s.names) > max(est_bytes * 2, 1024) {
		can_reuse = false
	}

	// Warm path: every open object key is already cached contiguously in `s.names[0:prefix]`.
	if can_reuse && !has_uncached {
		(^runtime.Raw_Dynamic_Array)(&s.names).len = prefix
		piece_fill_steps(&s.steps_buf, opened, s.names[:], nil) or_return
		p.open = s.steps_buf[:]
		return nil
	}

	// Uninitialized stack buffer: every read of `places[i]` is guarded by `lv.object && lv.key.kind != .End`,
	// which is written in the immediately preceding decode loop.
	places_buf: [64][2]int = ---
	places: [][2]int
	if n_opened <= len(places_buf) {
		places = places_buf[:n_opened]
	} else {
		perr: runtime.Allocator_Error
		places, perr = make([][2]int, n_opened, lists)
		took(perr, raw_data(places), n_opened) or_return
	}
	defer if n_opened > len(places_buf) {
		delete(places, lists)
	}

	// In-place append: keep cached prefix `[0:prefix]` in `s.names` and decode only new keys after it.
	if can_reuse {
		if est_bytes > cap(s.names) {
			non_zero_reserve(&s.names, est_bytes) or_return
		}
		(^runtime.Raw_Dynamic_Array)(&s.names).len = prefix
		committed := false
		defer if !committed {
			(^runtime.Raw_Dynamic_Array)(&s.names).len = prefix
		}
		for &lv, i in opened {
			if !lv.object || lv.key.kind == .End {
				continue
			}
			if lv.name >= 0 {
				places[i] = {lv.name, int(lv.name_n)}
			} else {
				at, kn := piece_decode_key(&s.names, f, src, lv.key) or_return
				places[i] = {at, kn}
			}
		}
		piece_fill_steps(&s.steps_buf, opened, s.names[:], places) or_return
		for &lv, i in opened {
			if lv.object && lv.key.kind != .End && lv.name < 0 {
				lv.name, lv.name_n = places[i][0], u32(places[i][1])
			}
		}
		committed = true
		p.open = s.steps_buf[:]
		return nil
	}

	// Cold / compacting path: build a fresh `names` buffer on `lists` and swap on success.
	names: [dynamic]u8
	names.allocator = lists
	if est_bytes > 0 {
		non_zero_reserve(&names, est_bytes) or_return
	}
	placed := false
	defer if !placed {
		delete(names)
	}
	for &lv, i in opened {
		if !lv.object || lv.key.kind == .End {
			continue
		}
		if lv.name >= 0 {
			at := len(names)
			append(&names, ..s.names[lv.name:][:lv.name_n]) or_return
			places[i] = {at, len(names) - at}
		} else {
			at, kn := piece_decode_key(&names, f, src, lv.key) or_return
			places[i] = {at, kn}
		}
	}
	piece_fill_steps(&s.steps_buf, opened, names[:], places) or_return
	for &lv, i in opened {
		if lv.object && lv.key.kind != .End {
			lv.name, lv.name_n = places[i][0], u32(places[i][1])
		}
	}
	delete(s.names)
	s.names, placed = names, true
	p.open = s.steps_buf[:]
	return nil
}

@(private = "file")
piece_decode_key :: proc(dst: ^[dynamic]u8, f: ^tape.Format, src: []u8, key: tape.Token) -> (at, n: int, err: runtime.Allocator_Error) {
	if u64(key.n) > u64(max(int)) {
		return 0, 0, .Out_Of_Memory
	}
	at = len(dst)
	kn := int(key.n)
	raw := (^runtime.Raw_Dynamic_Array)(dst)
	// Fast path: plain undecoded `.String`/`.Plain` keys never invoke `f.decode` (see `tape.text_of`).
	if u8(key.kind) - u8(tape.Kind.String) <= 1 && key.spelling & tape.SPELLING_DECODE == 0 {
		if kn == 0 {
			return at, 0, nil
		}
		if kn > max(int) - at {
			return 0, 0, .Out_Of_Memory
		}
		if at + kn > raw.cap {
			non_zero_reserve(dst, at + kn) or_return
		}
		intrinsics.mem_copy_non_overlapping(([^]u8)(raw.data)[at:], raw_data(src)[key.lo:], kn)
		raw.len = at + kn
		return at, kn, nil
	}
	room := max(tape.text_room(f, src, key), kn)
	if room < 0 || room > max(int) - at {
		return 0, 0, .Out_Of_Memory
	}
	if room == 0 {
		return at, 0, nil
	}
	if at + room > raw.cap {
		non_zero_reserve(dst, at + room) or_return
	}
	raw.len = at + room
	text, ok := tape.node_text(f, src, key, dst[at:])
	if !ok {
		text = ""
	}
	if len(text) > room {
		text = text[:room]
	}
	if u64(len(text)) > u64(max(u32)) {
		raw.len = at
		return 0, 0, .Out_Of_Memory
	}
	if len(text) > 0 && raw_data(text) != raw_data(dst[at:]) {
		copy(dst[at:], text)
	}
	raw.len = at + len(text)
	return at, len(text), nil
}

@(private = "file")
piece_fill_steps :: proc(steps: ^[dynamic]tape.Step, opened: []Open_Level, names: []u8, places: [][2]int) -> runtime.Allocator_Error {
	n := len(opened)
	need := len(steps^) + n
	if cap(steps^) < need {
		non_zero_reserve(steps, need) or_return
	}
	raw := (^runtime.Raw_Dynamic_Array)(steps)
	out := ([^]tape.Step)(raw.data)
	k := raw.len
	// Invariant: `cap(steps^) >= raw.len + n` and each iteration appends at most one step.
	#no_bounds_check {
		for &lv, i in opened {
			if !lv.object {
				if i + 1 < n {
					idx := lv.count - 1 if lv.count > 0 else 0
					out[k] = tape.Index(idx)
					k += 1
				}
			} else if lv.key.kind != .End {
				lo, kn := lv.name, int(lv.name_n)
				if places != nil {
					lo, kn = places[i][0], places[i][1]
				}
				out[k] = tape.Name(string(names[lo:][:kn]))
				k += 1
			}
		}
	}
	raw.len = k
	return nil
}

// Maps a container hook action to the `Nest` mode carried across piece boundaries.
nest_of :: #force_inline proc "contextless" (a: Action) -> Nest {
	return Nest(a) if a <= .Keep_Stubs else .None
}

// Records a scalar `.Value` or `.Key` token in the innermost open container of `s.opened` during a streaming piece walk.
piece_track_scalar :: #force_inline proc "contextless" (s: ^Piece_State, t: tape.Token) -> bool #no_bounds_check {
	n := len(s.opened)
	if n == 0 {
		return true
	}
	lv := &s.opened[n - 1]
	if t.role == .Key {
		lv.key, lv.name = t, -1
	} else if t.role == .Value {
		lv.count += 1
		lv.key.kind = .End
	}
	return true
}

// Pushes or pops a container token in `s.opened` for `Pieces.open`, setting `refused^` on OOM.
piece_track_container :: #force_no_inline proc "contextless" (ctx: ^runtime.Context, s: ^Piece_State, refused: ^bool, t: tape.Token) -> bool #no_bounds_check {
	raw := (^runtime.Raw_Dynamic_Array)(&s.opened)
	n := raw.len
	if t.kind == .End {
		if n > 0 {
			raw.len = n - 1
			if n > 1 {
				([^]Open_Level)(raw.data)[n - 2].key.kind = .End
			}
		}
		return true
	}
	// Loaded after the `.End` branch so `raw.len` stays an 8-byte `ldr` (avoiding 16-byte `ldp` store-forwarding stalls).
	levels := ([^]Open_Level)(raw.data)
	if n > 0 && t.role == .Value {
		levels[n - 1].count += 1
	}
	object := t.kind == .Object
	if n < raw.cap {
		lv := &levels[n]
		lv.key, lv.count, lv.name, lv.name_n, lv.object = {kind = .End}, 0, -1, 0, object
		raw.len = n + 1
		return true
	}
	return piece_open_grow(ctx, s, refused, object)
}

@(private = "file", cold)
piece_open_grow :: #force_no_inline proc "contextless" (ctx: ^runtime.Context, s: ^Piece_State, refused: ^bool, object: bool) -> bool {
	context = ctx^
	if _, e := append(&s.opened, Open_Level{key = {kind = .End}, object = object, name = -1}); e != nil {
		refused^ = true
		return false
	}
	return true
}
