package typed

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// The read's cold paths: a map's keys, the kinds the hook's hot cases do not take, the growth of lists and frames,
// and the closes that check or publish.

// The key `t` as written, for a path or a refusal.
@(private)
key_span :: #force_inline proc "contextless" (h: ^Reader, t: tape.Token) -> string {
	return string(h.base[t.lo:][:t.n])
}

// Writes a slice or dynamic array header at `dest`.
@(private)
write_list :: #force_inline proc "contextless" (dest: uintptr, kind: Read_Kind, data: rawptr, n, cap: int, caller: runtime.Allocator) {
	if kind == .Slice {
		(^runtime.Raw_Slice)(dest)^ = {data, n}
	} else {
		(^runtime.Raw_Dynamic_Array)(dest)^ = {data, n, cap, caller}
	}
}

// Moves a map's value cursor to the entry of key `t`, made zero when it is new. Under `.Last` a key the map holds is
// read again from zero, and under `.First` a key this read met in the object before is passed.
@(private)
map_key :: #force_no_inline proc "contextless" (h: ^Reader, s: hook.Regs, t: tape.Token, f: ^Frame, owner: ^Record) -> (hook.Regs, hook.Action) {
	context = h.ctx
	s := s
	if h.path != nil {
		note_map_key(h, h.sp - 1, t)
	}
	m := &h.plan.meta[owner.meta]
	raw := (^runtime.Raw_Map)(f.data)
	k: [2]u64
	owned: []u8
	if m.key_kind == .String {
		if text, ok := store_text(h, t, uintptr(&k), true); !ok {
			return refuse_memory(h, s, t)
		} else {
			owned = text
		}
	} else {
		buf: [64]u8 = ---
		text, held, status := token_text(h, t, buf[:])
		if status == .OOM {
			return refuse_memory(h, s, t)
		}
		detail: Typed_Refusal
		if status == .Unspellable {
			detail = .Not_A_Member if m.key_kind == .Enum else .Expected_Integer
		} else {
			if m.key_kind == .Enum {
				detail = store_enum_name(h, m, text, uintptr(&k), int(m.map_info.ks.size_of_type))
			} else {
				n, number_ok := spell.number_strict(transmute([]u8)text, 0, u64(len(text)))
				detail = store_integer(n, number_ok, text, m.key_kind <= .I64, 1 << uint(u8(m.key_kind - .I8) & 3), uintptr(&k))
			}
			free_block(h, held, h.scratch)
		}
		if detail != .None {
			return refuse_at(h, s, t, detail, token_start(h, t), h.sp, nil, key_span(h, t), true)
		}
	}
	met := false
	if f.seen != 0 {
		err: runtime.Allocator_Error
		if met, err = first_met(h, f, m.key_kind, k); err != nil {
			free_block(h, owned, h.allocator)
			return refuse_memory(h, s, t)
		}
		if met && .First in h.flags {
			free_block(h, owned, h.allocator)
			return s, .Skip
		}
	}
	need_zero := max(int(m.map_info.vs.size_of_type), 16)
	if h.zero == nil || len(h.zero) < int(m.map_info.vs.size_of_type) {
		if h.zero != nil {
			runtime.mem_free_with_size(raw_data(h.zero), len(h.zero), h.scratch)
			h.zero = nil
		}
		zero, err := tape.alloc_exact(need_zero, 16, h.scratch, true)
		if err != nil {
			free_block(h, owned, h.allocator)
			return refuse_memory(h, s, t)
		}
		h.zero = zero
	}
	// The map grows in the read's allocator, and keeps the caller's for its owner.
	if raw.allocator.procedure == nil {
		raw.allocator = h.caller
	}
	held := raw.allocator
	raw.allocator = h.allocator
	_, slot, inserted, err := raw_map_entry(raw, m.map_info, &k, raw_data(h.zero))
	raw.allocator = held
	if err != nil || slot == nil {
		free_block(h, owned, h.allocator)
		return refuse_memory(h, s, t)
	}
	if !inserted {
		free_block(h, owned, h.allocator)
		if .First in h.flags && f.seen == 0 {
			return s, .Skip
		}
		// An entry of a map empty at its open, or one this object met before, is this read's, so a repeat frees what
		// the earlier one allocated, and an entry the target held is replaced whole.
		if f.seen != 0 && !met {
			intrinsics.mem_zero(slot, int(m.map_info.vs.size_of_type))
		} else if !reset(h, element_of(owner), uintptr(slot), false) {
			return refuse_memory(h, s, t)
		}
	}
	h.key = k
	if inserted {
		h.flags += {.Fresh}
	} else {
		h.flags -= {.Fresh}
	}
	s.c = u64(uintptr(slot))
	return s, .Next
}

// Records the last key `t` of the open map at frame `idx` when `h.path != nil`. Allocated from `h.scratch` and zeroed
// on growth so a swallowed OOM leaves earlier slots cleanly identifiable as empty (`role != .Key`) in `fill_path`.
@(private = "file", cold)
note_map_key :: #force_no_inline proc "contextless" (h: ^Reader, idx: int, t: tape.Token) {
	if idx >= len(h.map_keys) {
		context = h.ctx
		wide := max(16, max(len(h.map_keys) * 2, idx + 1))
		if wide > max(int) / size_of(tape.Token) {
			return
		}
		need := wide * size_of(tape.Token)
		block, err := runtime.mem_resize(raw_data(h.map_keys), len(h.map_keys) * size_of(tape.Token), need, align_of(tape.Token), h.scratch)
		if err != nil || len(block) < need {
			return
		}
		h.map_keys = ([^]tape.Token)(raw_data(block))[:wide]
	}
	h.map_keys[idx] = t
}

// Gives the open list room for one more element, or refuses the element of a fixed array that has none. A refused read
// answers every value here, as its registers have no room.
@(private, cold)
grow_list :: #force_no_inline proc "contextless" (h: ^Reader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action, bool) {
	context = h.ctx
	if .Dead in h.flags {
		return dead_regs(), dead_action(t), false
	}
	f := &h.frames[h.sp - 1]
	owner := frame_owner(f)
	if owner.kind != .Slice && owner.kind != .Dynamic {
		r, a := refuse_value(h, s, t, .Too_Many)
		return r, a, false
	}
	m := &h.plan.meta[owner.meta]
	stride := u64(m.size)
	data := u64(uintptr(f.data))
	n, room: u64
	if f.data != nil {
		n, room = (s.c - data) / stride, (s.a - data) / stride
	}
	wide := max(8, room * 2)
	if wide > u64(max(int)) / stride {
		r, a := refuse_memory(h, s, t)
		return r, a, false
	}
	need := int(wide * stride)
	list_alloc := h.scratch if .Worker_List in h.flags && h.sp == 2 else h.allocator
	bytes, err := runtime.non_zero_mem_resize(f.data, int(room * stride), need, int(m.align), list_alloc)
	if hook.took(err, raw_data(bytes), need) != nil || len(bytes) < need {
		r, a := refuse_memory(h, s, t)
		return r, a, false
	}
	if .Zeroed in m.flags {
		intrinsics.mem_zero(raw_data(bytes)[room * stride:], int((wide - room) * stride))
	}
	f.data = raw_data(bytes)
	data = u64(uintptr(f.data))
	return {data + wide * stride, s.b, data + n * stride}, .Next, true
}

// Invariant: `top^ <= cap_frames^`, and `grow_stack` expands `frames^` whenever `top^ == cap_frames^`.
@(private, require_results)
push_frame :: #force_inline proc(frames: ^[^]$F, top, cap_frames: ^int, frame: F, allocator: runtime.Allocator, err: ^tape.Error) -> bool #no_bounds_check {
	if top^ == cap_frames^ {
		if aerr := hook.grow_stack(frames, cap_frames, INLINE_FRAMES, allocator); aerr != nil {
			err^ = aerr
			return false
		}
	}
	frames^[top^] = frame
	top^ += 1
	return true
}

@(private)
free_frames :: #force_inline proc(frames: [^]$F, cap_frames: int, allocator: runtime.Allocator) {
	hook.free_stack(frames, cap_frames, INLINE_FRAMES, allocator)
}

// Doubles the frames the read holds through the read's scratch allocator, false when memory is refused.
@(private, cold)
frames_grow :: #force_no_inline proc "contextless" (h: ^Reader) -> bool {
	context = h.ctx
	return hook.grow_stack(&h.frames, &h.room, FRAME_ROOM, h.scratch) == nil
}

// Pushes a container frame initialized with saved outer registers `s` and base pointer `data`. False on OOM.
@(private)
push :: proc "contextless" (h: ^Reader, s: hook.Regs, data: rawptr) -> (^Frame, bool) {
	if h.sp == h.room && !frames_grow(h) {
		return nil, false
	}
	f := &h.frames[h.sp]
	h.sp += 1
	f^ = {a = s.a, b = s.b, c = s.c, data = data}
	return f, true
}

// The close of a container the hook's hot case does not take: a tracked or `required` struct, a list, a fixed array,
// a map, a raw value, a wrapper's element, or a `.Dead` refused read.
@(private)
close_container :: #force_no_inline proc "contextless" (h: ^Reader, f: ^Frame, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	if .Dead in h.flags {
		h.sp = 1
		return dead_regs(), .Next
	}
	own := (^Record)(uintptr(f.b) - size_of(Record))
	owner := frame_owner(f)
	back := hook.Regs{f.a, f.b, f.c + u64(own.stride)}
	#partial switch owner.kind {
	case .Struct, .Required:
		m := &h.plan.meta[owner.meta]
		missing := -1
		if f.seen & SEEN_ON != 0 {
			mark_run(f, owner, u64(m.count), s.b)
			if owner.kind == .Required {
				missing = missing_member(h, f, owner, 0)
			}
			seen_end(h, f, m)
		} else if owner.kind == .Required {
			missing = missing_member(h, nil, owner, index_in((^Record)(uintptr(s.b)), owner.first))
		}
		if missing >= 0 {
			name := member_name(h, &h.plan.meta[([^]Record)(owner.first)[missing].meta])
			return refuse_at(h, back, t, .Missing_Field, t.lo, h.sp + 1, nil, name)
		}
	case .Slice, .Dynamic:
		publish_list(h, f, owner, s.a, s.c, false)
	case .Array:
		if s.c != s.a {
			return refuse_at(h, back, t, .Too_Few, t.lo, h.sp + 1, nil)
		}
	case .Map:
		first_end(h, f, h.plan.meta[owner.meta].key_kind == .String)
	case .Raw:
		if !store_raw(h, f.run, t.lo + u64(t.n), list_dest(f, owner)) {
			// Pass unadvanced `{f.a, f.b, f.c}` so an enclosing `[]Raw` does not publish this unwritten element.
			return refuse_memory(h, {f.a, f.b, f.c}, t)
		}
	}
	return back, .Next
}

// Takes back the new entry the last key made in the map of frame `f`, for an empty cell.
@(private)
map_absent :: proc "contextless" (h: ^Reader, f: ^Frame) {
	m := &h.plan.meta[frame_owner(f).meta]
	key := h.key
	if k, _, ok := raw_map_erase((^runtime.Raw_Map)(f.data), m.map_info, uintptr(&key)); ok {
		first_remove(h, f, m.key_kind, key)
		if m.key_kind == .String {
			release_text(h, k)
		}
	}
}

// The index of record `r` in its block, the block's first record being `first`.
@(private = "file")
index_in :: #force_inline proc "contextless" (r, first: ^Record) -> int {
	return int((uintptr(r) - uintptr(first)) / size_of(Record))
}

// The first `required` member of the struct `owner` from `from` on that was not read, -1 for none. With no frame the
// members before `from` were read and none after.
@(private = "file")
missing_member :: proc "contextless" (h: ^Reader, f: ^Frame, owner: ^Record, from: int) -> int {
	m := &h.plan.meta[owner.meta]
	members := ([^]Record)(owner.first)
	for i in from ..< int(m.required) {
		if .Must in h.plan.meta[members[i].meta].flags && (f == nil || !seen_has(f, uint(i))) {
			return i
		}
	}
	return -1
}

// Writes the list frame `f` holds to its destination, counting the element at `c` when `open` says it is being read.
@(private = "file")
publish_list :: proc "contextless" (h: ^Reader, f: ^Frame, owner: ^Record, a, c: u64, open: bool) {
	dest := list_dest(f, owner)
	stride := u64(h.plan.meta[owner.meta].size)
	data := u64(uintptr(f.data))
	n, room: int
	if f.data != nil {
		n, room = int((c - data) / stride) + int(open), int((a - data) / stride)
	}
	write_list(dest, owner.kind, f.data, n, room, h.caller)
}

// Where the container of frame `f` goes. A wrapper's frame holds the address, as its registers are the wrapper's.
@(private)
list_dest :: #force_inline proc "contextless" (f: ^Frame, owner: ^Record) -> uintptr {
	if wrapper((^Record)(uintptr(f.b) - size_of(Record)).kind) {
		return f.target
	}
	return uintptr(f.c) + uintptr(owner.offset)
}

// Gives the lists open in the frames below `n` to their destinations, innermost first, so what a read ended early
// allocated is reachable from the target, and frees what the frames hold for themselves. `s` are the registers of the
// innermost frame's next value.
@(private)
settle_open :: proc "contextless" (h: ^Reader, s: hook.Regs, n: int) {
	top, child := s, false
	for i := n - 1; i >= 1; i -= 1 {
		f := &h.frames[i]
		owner := frame_owner(f)
		#partial switch owner.kind {
		case .Slice, .Dynamic:
			publish_list(h, f, owner, top.a, top.c, child)
		case .Struct, .Required:
			seen_end(h, f, &h.plan.meta[owner.meta])
		case .Map:
			first_end(h, f, h.plan.meta[owner.meta].key_kind == .String)
		}
		top, child = {f.a, f.b, f.c}, true
	}
}
