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
				detail = store_integer(n, number_ok, text, m.key_kind, uintptr(&k))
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
	_, slot, inserted, err := runtime.__dynamic_map_entry(raw, m.map_info, &k, raw_data(h.zero))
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
	if h.room > max(int) / (2 * size_of(Frame)) {
		return false
	}
	context = h.ctx
	wide := h.room * 2
	need := wide * size_of(Frame)
	grown := h.frames != h.home
	block: []u8
	err: runtime.Allocator_Error
	if grown {
		block, err = runtime.non_zero_mem_resize(h.frames, h.room * size_of(Frame), need, align_of(Frame), h.scratch)
	} else {
		block, err = runtime.mem_alloc_non_zeroed(need, align_of(Frame), h.scratch)
	}
	if hook.took(err, raw_data(block), need) != nil || len(block) < need {
		if !grown && raw_data(block) != nil {
			runtime.mem_free_with_size(raw_data(block), len(block), h.scratch)
		}
		return false
	}
	if !grown {
		intrinsics.mem_copy_non_overlapping(raw_data(block), h.frames, h.room * size_of(Frame))
	}
	h.frames, h.room = ([^]Frame)(raw_data(block)), wide
	return true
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
@(private = "file")
map_absent :: proc "contextless" (h: ^Reader, f: ^Frame) {
	m := &h.plan.meta[frame_owner(f).meta]
	key := h.key
	if k, _, ok := runtime.map_erase_dynamic((^runtime.Raw_Map)(f.data), m.map_info, uintptr(&key)); ok {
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

// Converts an undecoded delimited-text string cell to `.True`, `.False`, or `.Number` when it spells one, keeping
// `t.spelling` (such as `SPELLING_QUOTED`) intact so refusals point at the opening delimiter.
@(private = "file")
cell_value :: proc "contextless" (h: ^Reader, t: tape.Token) -> (tape.Token, bool) {
	if t.spelling & tape.SPELLING_DECODE != 0 {
		return t, false
	}
	cell := t
	switch string(h.base[t.lo:][:t.n]) {
	case "true":
		cell.kind = .True
	case "false":
		cell.kind = .False
	case:
		if _, ok := spell.number_strict(h.base[:h.len], t.lo, t.lo + u64(t.n)); !ok {
			return t, false
		}
		cell.kind = .Number
	}
	return cell, true
}

// A value the hook's hot cases do not take: a kind read through its own path, a wrapper's element, a delimited text's
// cell for a field other than a string, or a token the record refuses.
@(private, cold)
indirect :: #force_no_inline proc "contextless" (h: ^Reader, s: hook.Regs, t: tape.Token, $number: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number, $CELLS: bool) -> (hook.Regs, hook.Action) {
	s := s
	rec := (^Record)(uintptr(s.b) - size_of(Record))
	if rec.kind == .Dead {
		return s, dead_action(t)
	}
	if rec.kind == .Position {
		return positional(h, s, t, number, CELLS)
	}
	dest := uintptr(s.c) + uintptr(rec.offset)
	if t.kind == .Bytes && byte_list(rec) {
		if !store_bytes(h, t, rec, dest) {
			return refuse_memory(h, s, t)
		}
		s.c += u64(rec.stride)
		return s, .Next
	}
	m := &h.plan.meta[rec.meta]
	container := t.kind == .Object || t.kind == .Array
	held := h.frames[h.sp - 1].seen & SEEN_TARGET
	when CELLS {
		if t.kind == .Null {
			// An empty cell is absent: it leaves a list's element zero, a map no entry, and a `required` member missing.
			f := &h.frames[h.sp - 1]
			if .Must in m.flags {
				return refuse_at(h, s, t, .Missing_Field, t.lo, h.sp, nil, member_name(h, m))
			} else if rec.stride != 0 {
				intrinsics.mem_zero(rawptr(dest), int(rec.stride))
			} else if frame_owner(f).kind == .Map && .Fresh in h.flags {
				map_absent(h, f)
			}
			s.c += u64(rec.stride)
			return s, .Next
		}
		enum_by_name := h.plan.options.enums == .Name && (rec.kind == .Enum || rec.kind == .Bit_Elem && m.enum_info != nil)
		if t.kind == .String && rec.kind != .String && rec.kind != .Raw && rec.kind != .Time && !enum_by_name && !wrapper(rec.kind) {
			if cell, ok := cell_value(h, t); ok {
				return reader_hook(h, s, cell, number, CELLS)
			}
		} else if (t.kind == .Number || t.kind == .True || t.kind == .False) && rec.kind == .String {
			if _, ok := store_text(h, t, dest, false); !ok {
				return refuse_memory(h, s, t)
			}
			s.c += u64(rec.stride)
			return s, .Next
		}
	}
	detail := Typed_Refusal.None
	oom := false
	#partial switch rec.kind {
	case .Maybe, .Ptr, .Union:
		return wrapped(h, s, t, rec, m, dest, number, CELLS)
	case .Raw:
		lo := t.lo
		if container {
			// Zero `dest` upfront so an enclosing `[]Raw` or `[]^Raw` never exposes uninitialized bytes if truncated.
			(^runtime.Raw_String)(dest)^ = {}
			f, ok := push(h, s, nil)
			if !ok {
				return refuse_memory(h, s, t)
			}
			f.run = lo
			return s, .Skip
		}
		head, tail := h.format.bounds(h.base[:h.len], t)
		if !store_raw(h, lo - u64(head), t.lo + u64(t.n) + u64(tail), dest) {
			return refuse_memory(h, s, t)
		}
	case .Struct, .Required:
		// A binary format writes a struct as an array of its members in order too, and a delimited record with no
		// header is one.
		if t.kind != .Array || !CELLS && .Binary not_in h.format.caps {
			detail = .Expected_Object
			break
		}
		f, ok := push(h, s, nil)
		if !ok {
			return refuse_memory(h, s, t)
		}
		f.seen = held
		if !seen_start(h, f, m) {
			h.sp -= 1
			return refuse_memory(h, s, t)
		}
		return {NO_LIMIT, u64(uintptr(&POSITION_BLOCK[1])), u64(dest)}, .Next
	case .Array, .Bit_Set:
		if t.kind != .Array {
			detail = .Expected_Array
			break
		}
		limit := NO_LIMIT
		if rec.kind == .Array {
			limit = u64(dest) + u64(m.count) * u64(m.size)
		} else {
			intrinsics.mem_zero(rawptr(dest), int(m.size))
		}
		f, ok := push(h, s, rawptr(dest))
		if !ok {
			return refuse_memory(h, s, t)
		}
		f.seen = held
		return {limit, u64(uintptr(rec.first)), u64(dest)}, .Next
	case .Map:
		if t.kind != .Object {
			detail = .Expected_Object
			break
		}
		// Hold pre-existing target map before `push` so OOM leaves `h.sp` matching `h.outer` for `refuse_memory`.
		if len(h.before) > 0 && runtime.map_data((^runtime.Raw_Map)(dest)^) != 0 && !hold_map(h, dest, m.map_info) {
			return refuse_memory(h, s, t)
		}
		f, ok := push(h, s, rawptr(dest))
		if !ok {
			return refuse_memory(h, s, t)
		}
		// A map that holds entries at its open tracks keys met by this object in `first_met` (used under both `.First`
		// to skip repeats and `.Last` to distinguish caller-held entries from this read's repeats).
		f.seen = u64((^runtime.Raw_Map)(dest).len != 0)
		return {NO_LIMIT, u64(uintptr(rec.first)), 0}, .Next
	case .Enum:
		detail, oom = store_enum(h, t, m, dest, number)
	case .Bit_Elem:
		detail, oom = store_bit(h, t, m, dest, number)
		if !oom && detail == .None {
			h.frames[h.sp - 1].run += 1
		}
	case .Bool_Wide:
		if t.kind != .True && t.kind != .False {
			detail = .Expected_Bool
			break
		}
		write_size(dest, u64(t.kind == .True), int(m.size))
	case .Time:
		detail, oom = store_time(h, t, dest, number)
	case:
		detail = expected(rec.kind)
	}
	if oom {
		return refuse_memory(h, s, t)
	}
	if detail != .None {
		return refuse_value(h, s, t, detail)
	}
	s.c += u64(rec.stride)
	return s, .Next
}

// Reads element `t` of an array a struct reads by position into the struct's next member, and passes an element past
// its last member. The frame's `run` counts the elements, and a container a member opens returns to the `Position`
// record, its frame naming its owner and destination.
@(private = "file")
positional :: proc "contextless" (h: ^Reader, s: hook.Regs, t: tape.Token, $number: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number, $CELLS: bool) -> (hook.Regs, hook.Action) {
	s := s
	f := &h.frames[h.sp - 1]
	owner := frame_owner(f)
	i := int(f.run)
	f.run += 1
	if i >= int(h.plan.meta[owner.meta].count) {
		if t.kind != .Array && t.kind != .Object {
			return s, .Next
		}
		passed, ok := push(h, s, nil)
		if !ok {
			return refuse_memory(h, s, t)
		}
		passed.owner = &POSITION_BLOCK[0]
		return s, .Skip
	}
	seen_set(f, uint(i))
	member := &([^]Record)(owner.first)[i]
	sp, outer := h.sp, h.outer
	if outer == nil {
		h.outer = &s
	}
	inner, action := reader_hook(h, {NO_LIMIT, u64(uintptr(member)) + size_of(Record), s.c}, t, number, CELLS)
	h.outer = outer
	if .Dead in h.flags {
		return inner, action
	}
	if h.sp != sp {
		opened := &h.frames[sp]
		if !wrapper(member.kind) {
			opened.owner, opened.target = member, uintptr(s.c) + uintptr(member.offset)
		}
		opened.a, opened.b, opened.c = s.a, s.b, s.c
		return inner, action
	}
	return s, action
}

// The detail of a value of the wrong kind for a hot record kind that fell through to `indirect`.
@(private = "file")
expected :: proc "contextless" (kind: Read_Kind) -> Typed_Refusal {
	#partial switch kind {
	case .String:
		return .Expected_String
	case .Bool:
		return .Expected_Bool
	case .Slice, .Dynamic:
		return .Expected_Array
	case .I8 ..= .U64:
		return .Expected_Integer
	case .F32, .F64:
		return .Expected_Number
	}
	return .Expected_String
}

// Reads the element of wrapper `rec` at `dest`, and sets the frame the element opens, if any, to return to this record.
@(private = "file")
wrapped :: proc "contextless" (h: ^Reader, s: hook.Regs, t: tape.Token, rec: ^Record, m: ^Meta, dest: uintptr, $number: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number, $CELLS: bool) -> (hook.Regs, hook.Action) {
	context = h.ctx
	s := s
	first := rec.first
	target := dest
	// The element is one the read made, a pointer's new block or a zeroed one, so it holds nothing of the target's.
	made, zeroed := false, false
	// The tag a `Maybe` or a union takes for a scalar, written once the scalar is read, so a refused one leaves a plain
	// scalar wrapper as it was. A container's tag is written at its open.
	tag := max(u64)
	want_tag := max(u64)
	scalar := t.kind != .Object && t.kind != .Array
	#partial switch rec.kind {
	case .Maybe:
		if t.kind == .Null {
			intrinsics.mem_zero(rawptr(dest), int(m.size))
			if m.tag_size != 0 {
				write_size(dest + uintptr(m.tag), 0, int(m.tag_size))
			}
			s.c += u64(rec.stride)
			return s, .Next
		}
		if m.tag_size != 0 && read_size(dest + uintptr(m.tag), int(m.tag_size)) == 0 {
			want_tag = 1
		}
	case .Ptr:
		if t.kind == .Null {
			(^rawptr)(dest)^ = nil
			s.c += u64(rec.stride)
			return s, .Next
		}
		if (^rawptr)(dest)^ == nil {
			need := max(int(m.size), 1)
			block, err := tape.alloc_exact(need, int(m.align), h.allocator, true)
			if err != nil {
				return refuse_memory(h, s, t)
			}
			(^rawptr)(dest)^ = raw_data(block)
			made = true
		} else if len(h.before) > 0 && !hold_pointee(h, uintptr((^rawptr)(dest)^), int(m.size)) {
			return refuse_memory(h, s, t)
		}
		target = uintptr((^rawptr)(dest)^)
	case .Union:
		arms := h.plan.arms[m.arms:][:m.count]
		if t.kind == .Null {
			// A union with a nil numbers its arms from 1.
			if arms[0].tag == 0 {
				return refuse_value(h, s, t, .No_Arm)
			}
			intrinsics.mem_zero(rawptr(dest), int(m.size))
			s.c += u64(rec.stride)
			return s, .Next
		}
		arm := pick_arm(t, arms)
		if arm == nil {
			return refuse_value(h, s, t, .No_Arm)
		}
		first = &h.plan.records[arm.first]
		if read_size(dest + uintptr(m.tag), int(m.tag_size)) != u64(arm.tag) {
			want_tag = u64(arm.tag)
		}
	}
	if want_tag != max(u64) {
		if !scalar {
			intrinsics.mem_zero(rawptr(dest), int(m.size))
			write_size(dest + uintptr(m.tag), want_tag, int(m.tag_size))
			zeroed = true
		} else {
			// When switching into a nested wrapper (`^T`, `Maybe(T)`, `Union`) on a scalar token, zero `dest` before
			// entering so the inner wrapper never reads previous-arm bytes as a live pointer or tag.
			if wrapper((^Record)(uintptr(first) - size_of(Record)).kind) {
				intrinsics.mem_zero(rawptr(dest), int(m.size))
				zeroed = true
			}
			tag = want_tag
		}
	}
	sp, outer := h.sp, h.outer
	if outer == nil {
		h.outer = &s
	}
	inner, action := reader_hook(h, {NO_LIMIT, u64(uintptr(first)), u64(target)}, t, number, CELLS)
	h.outer = outer
	if .Dead in h.flags {
		// The element was refused whole, so a pointer made for it is taken back, as a list does not count its place.
		if made {
			runtime.mem_free_with_size(rawptr(target), max(int(m.size), 1), h.allocator)
			(^rawptr)(dest)^ = nil
		}
		return inner, action
	}
	if h.sp == sp {
		if tag != max(u64) {
			if !zeroed {
				// The bytes past the scalar may hold another arm's. `type_info_of` is required because a `.Slice` or
				// `.Dynamic` arm hit by scalar CBOR `.Bytes` stores the element size (`1`) in `meta.size`, not `size_of([]u8)`.
				size := type_info_of(h.plan.meta[([^]Record)(first)[-1].meta].type).size
				intrinsics.mem_zero(rawptr(dest + uintptr(size)), int(m.size) - size)
			}
			write_size(dest + uintptr(m.tag), tag, int(m.tag_size))
		}
		s.c += u64(rec.stride)
		return s, action
	}
	// The element's frame holds the element's registers, and its close must give back this record's.
	f := &h.frames[sp]
	if elem := (^Record)(uintptr(f.b) - size_of(Record)); !wrapper(elem.kind) {
		f.owner, f.target = elem, uintptr(f.c) + uintptr(elem.offset)
	}
	// A struct or fixed array in place takes the frame below's `SEEN_TARGET`, and one held through a target pointer
	// (including nested wrappers such as `^Maybe(S)`) is the target's.
	if f.owner.kind == .Struct || f.owner.kind == .Required || f.owner.kind == .Array {
		if made || zeroed {
			f.seen &~= SEEN_TARGET
		} else if rec.kind == .Ptr {
			f.seen |= SEEN_TARGET
		}
	}
	f.a, f.b, f.c = s.a, s.b, s.c
	return inner, action
}

// Stores number or string token `t` into the scalar arm of union record `rec` that takes it, and sets the union's tag.
// False leaves `dest` as it was, for the cold path to read or refuse.
// Invariant: a scalar arm's element is a record of `.String` or a number kind, so no bytes lie between its value
// (`meta.size` long) and the rest of the union but the other arms' and the tag, which are zeroed when the tag changes.
@(private, require_results)
store_union_scalar :: #force_no_inline proc "contextless" (h: ^Reader, t: tape.Token, rec: ^Record, dest: uintptr, $number: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number) -> bool {
	m := &h.plan.meta[rec.meta]
	arm := pick_arm(t, h.plan.arms[m.arms:][:m.count])
	if arm == nil {
		return false
	}
	elem := (^Record)(uintptr(&h.plan.records[arm.first]) - size_of(Record))
	at := dest + uintptr(elem.offset)
	#partial switch t.kind {
	case .Number:
		if elem.kind < .I8 || elem.kind > .F64 || !store_number(elem.kind, number(h.base[:h.len], t), at, t.n) {
			return false
		}
	case .String:
		if elem.kind != .String {
			return false
		}
		if _, ok := store_text(h, t, at, false); !ok {
			return false
		}
	case:
		return false
	}
	if read_size(dest + uintptr(m.tag), int(m.tag_size)) != u64(arm.tag) {
		size := uintptr(h.plan.meta[elem.meta].size)
		intrinsics.mem_zero(rawptr(dest + size), int(m.size) - int(size))
		write_size(dest + uintptr(m.tag), u64(arm.tag), int(m.tag_size))
	}
	return true
}

// The arm of a union that takes a value of token `t`'s class, nil for none. A delimited text's cell is a string, and a
// byte string goes to a list of `u8`.
@(private)
pick_arm :: proc "contextless" (t: tape.Token, arms: []Arm) -> ^Arm {
	class: Class
	#partial switch t.kind {
	case .True, .False:
		class = .Bool
	case .Number:
		class = .Number
	case .String, .Plain:
		class = .String
	case .Object:
		class = .Object
	case .Array:
		class = .Array
	case .Bytes:
		class = .Bytes
	case:
		return nil
	}
	for &arm in arms {
		if class in arm.classes {
			return &arm
		}
	}
	return nil
}
