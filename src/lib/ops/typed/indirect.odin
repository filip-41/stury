package typed

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Cold value dispatch: indirect/rare kinds, positional struct elements, wrapper (`Maybe`/`Ptr`/`Union`) unwrapping,
// and union scalar fast path.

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
	if t.kind == .Bytes && (rec.kind == .Slice || rec.kind == .Dynamic) && element_of(rec).kind == .U8 {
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
		head, tail: u8
		if h.format != nil && h.format.bounds != nil {
			head, tail = h.format.bounds(h.base[:h.len], t)
		}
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
		seen, mok := open_target_map(h, dest, m.map_info)
		if !mok {
			return refuse_memory(h, s, t)
		}
		f, ok := push(h, s, rawptr(dest))
		if !ok {
			return refuse_memory(h, s, t)
		}
		// A map that holds entries at its open tracks keys met by this object in `first_met` (used under both `.First`
		// to skip repeats and `.Last` to distinguish caller-held entries from this read's repeats).
		f.seen = seen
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
	sp := h.sp
	inner, action := call_inner(h, &s, {NO_LIMIT, u64(uintptr(member)) + size_of(Record), s.c}, t, number, CELLS)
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

@(private = "file")
open_target_map :: proc "contextless" (h: ^Reader, dest: uintptr, info: ^runtime.Map_Info) -> (seen: u64, ok: bool) {
	raw := (^runtime.Raw_Map)(dest)
	already_held := len(h.before) > 0 && held_of(h, dest, true) != nil
	if len(h.before) > 0 && !already_held && raw_map_data(raw^) != 0 && !hold_map(h, dest, info) {
		return 0, false
	}
	if !already_held && raw_map_data(raw^) != 0 && (raw.allocator.procedure != h.allocator.procedure || raw.allocator.data != h.allocator.data) {
		if !migrate_target_map(h, raw, info) {
			return 0, false
		}
	}
	return u64(raw.len != 0), true
}

@(private = "file", cold)
migrate_target_map :: proc "contextless" (h: ^Reader, raw: ^runtime.Raw_Map, info: ^runtime.Map_Info) -> bool {
	context = h.ctx
	old_map := raw^
	new_map, err := raw_map_alloc(info, raw_map_log2_cap(old_map), h.allocator)
	if err != nil {
		return false
	}
	if old_map.len > 0 {
		raw_map_rehash(old_map, &new_map, info)
		new_map.len = old_map.len
	}
	new_map.allocator = h.caller
	if old_map.allocator.procedure == nil {
		old_map.allocator = h.caller
	}
	_ = raw_map_free(old_map, info)
	raw^ = new_map
	return true
}

@(private = "file")
call_inner :: #force_inline proc "contextless" (h: ^Reader, outer_regs: ^hook.Regs, inner_regs: hook.Regs, t: tape.Token, $number: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number, $CELLS: bool) -> (hook.Regs, hook.Action) {
	outer := h.outer
	if outer == nil {
		h.outer = outer_regs
	}
	inner, action := reader_hook(h, inner_regs, t, number, CELLS)
	h.outer = outer
	return inner, action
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
			store_null(rec, m, dest)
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
	sp := h.sp
	inner, action := call_inner(h, &s, {NO_LIMIT, u64(uintptr(first)), u64(target)}, t, number, CELLS)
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
	// A struct or fixed array inherits `SEEN_TARGET` from its enclosing frame; clear it whenever any wrapper in the
	// chain allocated (`made`) or switched/zeroed (`zeroed`) the storage so repeats never restore stale target bytes.
	if f.owner.kind == .Struct || f.owner.kind == .Required || f.owner.kind == .Array {
		if made || zeroed {
			f.seen &~= SEEN_TARGET
		}
	}
	f.a, f.b, f.c = s.a, s.b, s.c
	return inner, action
}

// Stores number or string token `t` into the scalar arm of union record `rec` that takes it, and sets the union's tag.
// False leaves `dest` as it was, for the cold path to read or refuse.
// Invariants for `#no_bounds_check`: `plan_make` guarantees `rec.meta`, `m.arms..m.arms+m.count`, `arm.first - 1`, and
// `elem.meta` are in bounds; union arms have `elem.offset == 0`; and the walk guarantees `t.lo + u64(t.n) <= h.len`
// for undecoded strings.
@(private, require_results)
store_union_scalar :: #force_no_inline proc "contextless" (h: ^Reader, t: tape.Token, rec: ^Record, dest: uintptr, $number: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number, $IS_STRING: bool) -> bool #no_bounds_check {
	m := &h.plan.meta[rec.meta]
	arm := pick_arm_class(.String when IS_STRING else .Number, h.plan.arms[m.arms:][:m.count])
	if arm == nil {
		return false
	}
	elem := &h.plan.records[arm.first - 1]
	when IS_STRING {
		if elem.kind != .String {
			return false
		}
		if _, ok := store_text(h, t, dest, false); !ok {
			return false
		}
	} else {
		if elem.kind < .I8 || elem.kind > .F64 || !store_number(elem.kind, number(h.base[:h.len], t), dest, t.n) {
			return false
		}
	}
	old_tag := read_size(dest + uintptr(m.tag), int(m.tag_size))
	if old_tag != u64(arm.tag) {
		// A nil union (`old_tag == 0` when arms are 1-based) already has zeroed payload bytes; only overwrite tail
		// bytes when switching away from a live arm (or from arm 0 of a `#no_nil` union).
		if old_tag != 0 || h.plan.arms[m.arms].tag == 0 {
			size := uintptr(h.plan.meta[elem.meta].size)
			intrinsics.mem_zero(rawptr(dest + size), int(m.size) - int(size))
		}
		write_size(dest + uintptr(m.tag), u64(arm.tag), int(m.tag_size))
	}
	return true
}

@(private = "file")
pick_arm_class :: #force_inline proc "contextless" (class: Class, arms: []Arm) -> ^Arm {
	for &arm in arms {
		if class in arm.classes {
			return &arm
		}
	}
	return nil
}

// The arm of a union that takes a value of token `t`'s class, nil for none. A delimited text's cell is a string, and a
// byte string goes to a list of `u8`.
@(private = "file")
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
	return pick_arm_class(class, arms)
}
