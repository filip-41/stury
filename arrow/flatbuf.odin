package arrow

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/tape"

// Minimal pure-Odin Flatbuffers reader and builder for Apache Arrow IPC (`Schema.fbs`, `Message.fbs`, `File.fbs`).
// All reads are explicitly bounds-checked; zero `core:os`, zero `context.temp_allocator`.

// Allocates a zeroed slice of `n` elements of `T` in `allocator`, treating a nil or short allocation
// (e.g. `runtime.nil_allocator()`) as `.Out_Of_Memory`.
@(private, require_results)
alloc_slice :: proc($T: typeid, n: int, allocator: runtime.Allocator) -> ([]T, runtime.Allocator_Error) {
	if n <= 0 {
		return nil, nil
	}
	s, err := make([]T, n, allocator)
	if err != nil || len(s) < n || raw_data(s) == nil {
		delete(s, allocator)
		return nil, err if err != nil else .Out_Of_Memory
	}
	return s, nil
}

@(private)
Fb_Table :: struct {
	buf:        []u8,
	pos:        u64, // table start offset in `buf`
	vtable:     u64, // vtable start offset in `buf`
	vtable_len: u16,
	object_len: u16,
}

@(private = "file", require_results)
fb_u8 :: #force_inline proc "contextless" (buf: []u8, pos: u64) -> (u8, bool) #no_bounds_check {
	if pos >= u64(len(buf)) {
		return 0, false
	}
	return buf[pos], true
}

@(private = "file", require_results)
fb_i8 :: #force_inline proc "contextless" (buf: []u8, pos: u64) -> (i8, bool) {
	v, ok := fb_u8(buf, pos)
	return i8(v), ok
}

@(private = "file", require_results)
fb_u16 :: #force_inline proc "contextless" (buf: []u8, pos: u64) -> (u16, bool) #no_bounds_check {
	if pos > u64(len(buf)) || u64(len(buf)) - pos < 2 {
		return 0, false
	}
	return u16(intrinsics.unaligned_load((^u16le)(raw_data(buf)[pos:]))), true
}

@(private = "file", require_results)
fb_i16 :: #force_inline proc "contextless" (buf: []u8, pos: u64) -> (i16, bool) {
	v, ok := fb_u16(buf, pos)
	return i16(v), ok
}

@(private, require_results)
fb_u32 :: #force_inline proc "contextless" (buf: []u8, pos: u64) -> (u32, bool) #no_bounds_check {
	if pos > u64(len(buf)) || u64(len(buf)) - pos < 4 {
		return 0, false
	}
	return u32(intrinsics.unaligned_load((^u32le)(raw_data(buf)[pos:]))), true
}

@(private, require_results)
fb_i32 :: #force_inline proc "contextless" (buf: []u8, pos: u64) -> (i32, bool) {
	v, ok := fb_u32(buf, pos)
	return i32(v), ok
}

@(private, require_results)
fb_i64 :: #force_inline proc "contextless" (buf: []u8, pos: u64) -> (i64, bool) #no_bounds_check {
	if pos > u64(len(buf)) || u64(len(buf)) - pos < 8 {
		return 0, false
	}
	return i64(intrinsics.unaligned_load((^i64le)(raw_data(buf)[pos:]))), true
}

// Opens the root table of a Flatbuffer stored in `buf`.
@(private, require_results)
fb_root :: proc "contextless" (buf: []u8) -> (t: Fb_Table, ok: bool) {
	root_off := fb_u32(buf, 0) or_return
	return fb_table(buf, u64(root_off))
}

// Opens a Flatbuffers table at byte offset `pos` in `buf`.
@(private = "file", require_results)
fb_table :: proc "contextless" (buf: []u8, pos: u64) -> (t: Fb_Table, ok: bool) {
	soff := fb_i32(buf, pos) or_return
	vt_i := i64(pos) - i64(soff)
	if vt_i < 0 || u64(vt_i) > u64(len(buf)) {
		return {}, false
	}
	vt := u64(vt_i)
	vt_len := fb_u16(buf, vt) or_return
	obj_len := fb_u16(buf, vt + 2) or_return
	if vt_len < 4 || obj_len < 4 || vt + u64(vt_len) > u64(len(buf)) || pos + u64(obj_len) > u64(len(buf)) {
		return {}, false
	}
	return Fb_Table{buf = buf, pos = pos, vtable = vt, vtable_len = vt_len, object_len = obj_len}, true
}

@(private)
Fb_Field_State :: enum u8 {
	Absent,
	Present,
	Corrupt,
}

// Returns the absolute byte offset in `t.buf` of field `slot` (0-based) with at least `min_size` bytes
// inside `t.object_len` (and past the 4-byte vtable soffset), plus absent/present/corrupt status.
@(private, require_results)
fb_field_pos :: proc "contextless" (t: Fb_Table, slot: u16, min_size: u16 = 1) -> (u64, Fb_Field_State) {
	vt_off := u64(4) + u64(slot) * 2
	if vt_off + 2 > u64(t.vtable_len) {
		return 0, .Absent
	}
	foff, ok := fb_u16(t.buf, t.vtable + vt_off)
	if !ok {
		return 0, .Corrupt
	}
	if foff == 0 {
		return 0, .Absent
	}
	if foff < 4 || u64(foff) + u64(min_size) > u64(t.object_len) {
		return 0, .Corrupt
	}
	return t.pos + u64(foff), .Present
}

@(private, require_results)
fb_field_bool :: proc "contextless" (t: Fb_Table, slot: u16, def := false) -> bool {
	p, st := fb_field_pos(t, slot, 1)
	if st != .Present {
		return def
	}
	v, rok := fb_u8(t.buf, p)
	return v != 0 if rok else def
}

@(private, require_results)
fb_field_u8 :: proc "contextless" (t: Fb_Table, slot: u16, def := u8(0)) -> u8 {
	p, st := fb_field_pos(t, slot, 1)
	if st != .Present {
		return def
	}
	v, rok := fb_u8(t.buf, p)
	return v if rok else def
}

@(private, require_results)
fb_field_i8 :: proc "contextless" (t: Fb_Table, slot: u16, def := i8(0)) -> i8 {
	p, st := fb_field_pos(t, slot, 1)
	if st != .Present {
		return def
	}
	v, rok := fb_i8(t.buf, p)
	return v if rok else def
}

@(private, require_results)
fb_field_i16 :: proc "contextless" (t: Fb_Table, slot: u16, def := i16(0)) -> i16 {
	p, st := fb_field_pos(t, slot, 2)
	if st != .Present {
		return def
	}
	v, rok := fb_i16(t.buf, p)
	return v if rok else def
}

@(private, require_results)
fb_field_i32 :: proc "contextless" (t: Fb_Table, slot: u16, def := i32(0)) -> i32 {
	p, st := fb_field_pos(t, slot, 4)
	if st != .Present {
		return def
	}
	v, rok := fb_i32(t.buf, p)
	return v if rok else def
}

@(private, require_results)
fb_field_i64 :: proc "contextless" (t: Fb_Table, slot: u16, def := i64(0)) -> i64 {
	p, st := fb_field_pos(t, slot, 8)
	if st != .Present {
		return def
	}
	v, rok := fb_i64(t.buf, p)
	return v if rok else def
}

// Follows a UOffset field `slot` to a child table.
@(private, require_results)
fb_field_table :: proc "contextless" (t: Fb_Table, slot: u16) -> (out: Fb_Table, state: Fb_Field_State) {
	p, st := fb_field_pos(t, slot, 4)
	if st != .Present {
		return {}, st
	}
	rel, rok := fb_u32(t.buf, p)
	if !rok {
		return {}, .Corrupt
	}
	tbl, tok := fb_table(t.buf, p + u64(rel))
	if !tok {
		return {}, .Corrupt
	}
	return tbl, .Present
}

// Reads a Flatbuffers string at `slot`, returning its byte offset in `t.buf`, its length, and its string slice.
@(private, require_results)
fb_field_string :: proc "contextless" (t: Fb_Table, slot: u16) -> (lo: u64, n: u32, s: string, state: Fb_Field_State) #no_bounds_check {
	p, st := fb_field_pos(t, slot, 4)
	if st != .Present {
		return 0, 0, "", st
	}
	rel, rok := fb_u32(t.buf, p)
	if !rok {
		return 0, 0, "", .Corrupt
	}
	sp := p + u64(rel)
	length, lok := fb_u32(t.buf, sp)
	if !lok {
		return 0, 0, "", .Corrupt
	}
	data_lo := sp + 4
	if data_lo > u64(len(t.buf)) || u64(length) > u64(len(t.buf)) - data_lo {
		return 0, 0, "", .Corrupt
	}
	return data_lo, length, string(t.buf[data_lo:][:length]), .Present
}

// Reads a Flatbuffers vector header at `slot`, returning element data start offset and element count.
@(private, require_results)
fb_field_vector :: proc "contextless" (t: Fb_Table, slot: u16) -> (data_pos: u64, count: u32, state: Fb_Field_State) {
	p, st := fb_field_pos(t, slot, 4)
	if st != .Present {
		return 0, 0, st
	}
	rel, rok := fb_u32(t.buf, p)
	if !rok {
		return 0, 0, .Corrupt
	}
	vp := p + u64(rel)
	n, nok := fb_u32(t.buf, vp)
	if !nok {
		return 0, 0, .Corrupt
	}
	return vp + 4, n, .Present
}

// Reads the `i`-th table element from a vector of table offsets starting at `data_pos`.
@(private, require_results)
fb_vec_table :: proc "contextless" (buf: []u8, data_pos: u64, i: u32) -> (out: Fb_Table, ok: bool) {
	elem_pos := data_pos + u64(i) * 4
	rel := fb_u32(buf, elem_pos) or_return
	return fb_table(buf, elem_pos + u64(rel))
}

// ============================================================================
// Backwards-growing Flatbuffers builder
// ============================================================================

@(private)
Fb_Offset :: distinct u32 // offset measured backward from the end of `Fb_Builder.buf`

@(private)
Fb_Builder :: struct {
	buf:        []u8,
	head:       int, // next write position (grows downward from `len(buf)`)
	min_align:  int,
	vtable:     [16]u32, // per-slot offset from end of buffer for current table (0 = unset)
	vtable_len: int,
	obj_end:    u32, // offset from end of buffer where current table ends
	allocator:  runtime.Allocator,
	err:        runtime.Allocator_Error,
}

@(private)
fbb_init :: proc(b: ^Fb_Builder, cap_hint: int, allocator: runtime.Allocator) -> runtime.Allocator_Error {
	n := max(cap_hint, 256)
	raw, err := tape.alloc_exact(n, 8, allocator)
	if err != nil {
		return err
	}
	b^ = {
		buf       = raw,
		head      = n,
		min_align = 1,
		allocator = allocator,
	}
	return nil
}

@(private)
fbb_reset :: proc "contextless" (b: ^Fb_Builder) {
	b.head = len(b.buf)
	b.min_align = 1
	b.vtable_len = 0
	b.obj_end = 0
	b.err = nil
}

@(private)
fbb_destroy :: proc(b: ^Fb_Builder) {
	if b.buf != nil {
		runtime.mem_free_with_size(raw_data(b.buf), len(b.buf), b.allocator)
	}
	b^ = {}
}

@(private, require_results)
fbb_offset :: #force_inline proc "contextless" (b: ^Fb_Builder) -> Fb_Offset {
	return Fb_Offset(len(b.buf) - b.head)
}

@(private, require_results)
fbb_bytes :: #force_inline proc "contextless" (b: ^Fb_Builder) -> []u8 #no_bounds_check {
	return b.buf[b.head:]
}

@(private = "file")
fbb_grow :: proc(b: ^Fb_Builder, need: int) {
	if b.err != nil {
		return
	}
	used := len(b.buf) - b.head
	if need > max(int) - used - 64 {
		b.err = .Out_Of_Memory
		return
	}
	doubled := len(b.buf) * 2 if len(b.buf) <= max(int) / 2 else max(int)
	new_cap := max(doubled, used + need + 64)
	raw, err := tape.alloc_exact(new_cap, 8, b.allocator)
	if err != nil {
		b.err = err
		return
	}
	new_head := new_cap - used
	if used > 0 {
		copy(raw[new_head:], b.buf[b.head:])
	}
	runtime.mem_free_with_size(raw_data(b.buf), len(b.buf), b.allocator)
	b.buf = raw
	b.head = new_head
}

// Ensures room for `additional` bytes preceded by alignment padding to `align`.
@(private)
fbb_prep :: proc(b: ^Fb_Builder, align, additional: int) {
	if b.err != nil {
		return
	}
	if align > b.min_align {
		b.min_align = align
	}
	used := len(b.buf) - b.head + additional
	pad := (-used) & (align - 1)
	need := pad + additional
	if b.head < need {
		fbb_grow(b, need)
		if b.err != nil {
			return
		}
	}
	if pad > 0 {
		b.head -= pad
		runtime.mem_zero(&b.buf[b.head], pad)
	}
}

@(private = "file")
fbb_put_u8 :: proc(b: ^Fb_Builder, v: u8) {
	fbb_prep(b, 1, 1)
	if b.err != nil { return }
	b.head -= 1
	b.buf[b.head] = v
}

@(private = "file")
fbb_put_u16 :: proc(b: ^Fb_Builder, v: u16) {
	fbb_prep(b, 2, 2)
	if b.err != nil { return }
	b.head -= 2
	intrinsics.unaligned_store((^u16le)(&b.buf[b.head]), u16le(v))
}

@(private = "file")
fbb_put_i16 :: proc(b: ^Fb_Builder, v: i16) {
	fbb_put_u16(b, u16(v))
}

@(private)
fbb_put_u32 :: proc(b: ^Fb_Builder, v: u32) {
	fbb_prep(b, 4, 4)
	if b.err != nil { return }
	b.head -= 4
	intrinsics.unaligned_store((^u32le)(&b.buf[b.head]), u32le(v))
}

@(private)
fbb_put_i32 :: proc(b: ^Fb_Builder, v: i32) {
	fbb_put_u32(b, u32(v))
}

@(private)
fbb_put_i64 :: proc(b: ^Fb_Builder, v: i64) {
	fbb_prep(b, 8, 8)
	if b.err != nil { return }
	b.head -= 8
	intrinsics.unaligned_store((^i64le)(&b.buf[b.head]), i64le(v))
}

@(private = "file")
fbb_put_uoffset :: proc(b: ^Fb_Builder, target: Fb_Offset) {
	fbb_prep(b, 4, 4)
	if b.err != nil { return }
	b.head -= 4
	cur := u32(len(b.buf) - b.head)
	rel := cur - u32(target)
	intrinsics.unaligned_store((^u32le)(&b.buf[b.head]), u32le(rel))
}

@(private, require_results)
fbb_create_string :: proc(b: ^Fb_Builder, s: string) -> Fb_Offset {
	fbb_put_u8(b, 0) // NUL terminator
	n := len(s)
	fbb_prep(b, 4, n + 4)
	if b.err != nil { return 0 }
	b.head -= n
	if n > 0 {
		copy(b.buf[b.head:][:n], s)
	}
	b.head -= 4
	intrinsics.unaligned_store((^u32le)(&b.buf[b.head]), u32le(n))
	return fbb_offset(b)
}

@(private, require_results)
fbb_create_offset_vector :: proc(b: ^Fb_Builder, items: []Fb_Offset) -> Fb_Offset {
	fbb_prep(b, 4, (len(items) + 1) * 4)
	if b.err != nil { return 0 }
	for i := len(items) - 1; i >= 0; i -= 1 {
		fbb_put_uoffset(b, items[i])
	}
	fbb_put_u32(b, u32(len(items)))
	return fbb_offset(b)
}

@(private)
fbb_start_table :: proc(b: ^Fb_Builder, num_fields: int) {
	assert(num_fields <= len(b.vtable))
	for i in 0 ..< num_fields {
		b.vtable[i] = 0
	}
	b.vtable_len = num_fields
	b.obj_end = u32(fbb_offset(b))
}

@(private)
fbb_slot_bool :: proc(b: ^Fb_Builder, slot: int, v: bool, def := false) {
	if v == def { return }
	fbb_put_u8(b, 1 if v else 0)
	b.vtable[slot] = u32(fbb_offset(b))
}

@(private)
fbb_slot_u8 :: proc(b: ^Fb_Builder, slot: int, v: u8, def := u8(0)) {
	if v == def { return }
	fbb_put_u8(b, v)
	b.vtable[slot] = u32(fbb_offset(b))
}

@(private)
fbb_slot_i8 :: proc(b: ^Fb_Builder, slot: int, v: i8, def := i8(0)) {
	if v == def { return }
	fbb_put_u8(b, u8(v))
	b.vtable[slot] = u32(fbb_offset(b))
}

@(private)
fbb_slot_i16 :: proc(b: ^Fb_Builder, slot: int, v: i16, def := i16(0)) {
	if v == def { return }
	fbb_put_i16(b, v)
	b.vtable[slot] = u32(fbb_offset(b))
}

@(private)
fbb_slot_i32 :: proc(b: ^Fb_Builder, slot: int, v: i32, def := i32(0)) {
	if v == def { return }
	fbb_put_i32(b, v)
	b.vtable[slot] = u32(fbb_offset(b))
}

@(private)
fbb_slot_i64 :: proc(b: ^Fb_Builder, slot: int, v: i64, def := i64(0)) {
	if v == def { return }
	fbb_put_i64(b, v)
	b.vtable[slot] = u32(fbb_offset(b))
}

@(private)
fbb_slot_offset :: proc(b: ^Fb_Builder, slot: int, off: Fb_Offset) {
	if off == 0 { return }
	fbb_put_uoffset(b, off)
	b.vtable[slot] = u32(fbb_offset(b))
}

@(private, require_results)
fbb_end_table :: proc(b: ^Fb_Builder) -> Fb_Offset {
	// Reserve 4-byte placeholder for the signed offset to vtable.
	fbb_put_i32(b, 0)
	obj_start := u32(fbb_offset(b))
	obj_size := u16(obj_start - b.obj_end)

	// Trim trailing unset vtable slots.
	n := b.vtable_len
	for n > 0 && b.vtable[n - 1] == 0 {
		n -= 1
	}
	vt_size := u16(4 + n * 2)
	for i := n - 1; i >= 0; i -= 1 {
		foff := u16(obj_start - b.vtable[i]) if b.vtable[i] != 0 else u16(0)
		fbb_put_u16(b, foff)
	}
	fbb_put_u16(b, obj_size)
	fbb_put_u16(b, vt_size)
	vt_start := u32(fbb_offset(b))

	// Patch table's leading soffset: `vt_pos = table_pos - soffset` => `soffset = vt_start - obj_start`.
	if b.err == nil {
		table_idx := len(b.buf) - int(obj_start)
		intrinsics.unaligned_store((^i32le)(&b.buf[table_idx]), i32le(i32(vt_start) - i32(obj_start)))
	}
	return Fb_Offset(obj_start)
}

@(private)
fbb_finish :: proc(b: ^Fb_Builder, root: Fb_Offset) {
	fbb_prep(b, max(b.min_align, 8), 4)
	fbb_put_uoffset(b, root)
}
