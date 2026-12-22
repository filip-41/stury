package arrow

import "base:intrinsics"
import "base:runtime"
import "core:c"
import "core:fmt"
import "core:mem"
import "core:strings"
import "stury:lib/base/kernel"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Apache Arrow C Data Interface & C Stream Interface ABI definitions, atomic refcounted arena
// lifetimes, document export (standard `"u"`/`"z"` and German `"vu"`/`"vz"` BinaryView), and
// streaming `ArrowArrayStream` adapters (including zero-copy uncompressed Arrow IPC).

C_ARROW_FLAG_DICTIONARY_ORDERED :: i64(1)
C_ARROW_FLAG_NULLABLE           :: i64(2)
C_ARROW_FLAG_MAP_KEYS_SORTED    :: i64(4)

C_Arrow_Schema :: struct {
	format:       cstring,
	name:         cstring,
	metadata:     cstring,
	flags:        i64,
	n_children:   i64,
	children:     [^]^C_Arrow_Schema,
	dictionary:   ^C_Arrow_Schema,
	release:      proc "c" (schema: ^C_Arrow_Schema),
	private_data: rawptr,
}

C_Arrow_Array :: struct {
	length:       i64,
	null_count:   i64,
	offset:       i64,
	n_buffers:    i64,
	n_children:   i64,
	buffers:      [^]rawptr,
	children:     [^]^C_Arrow_Array,
	dictionary:   ^C_Arrow_Array,
	release:      proc "c" (array: ^C_Arrow_Array),
	private_data: rawptr,
}

C_Arrow_Array_Stream :: struct {
	get_schema:     proc "c" (stream: ^C_Arrow_Array_Stream, out: ^C_Arrow_Schema) -> c.int,
	get_next:       proc "c" (stream: ^C_Arrow_Array_Stream, out: ^C_Arrow_Array) -> c.int,
	get_last_error: proc "c" (stream: ^C_Arrow_Array_Stream) -> cstring,
	release:        proc "c" (stream: ^C_Arrow_Array_Stream),
	private_data:   rawptr,
}

C_Arrow_Binary_View :: struct #packed {
	length:  i32le,
	payload: [12]u8,
}

#assert(size_of(C_Arrow_Binary_View) == 16)

when size_of(rawptr) == 8 {
	#assert(size_of(C_Arrow_Schema) == 72)
	#assert(offset_of(C_Arrow_Schema, format) == 0)
	#assert(offset_of(C_Arrow_Schema, name) == 8)
	#assert(offset_of(C_Arrow_Schema, metadata) == 16)
	#assert(offset_of(C_Arrow_Schema, flags) == 24)
	#assert(offset_of(C_Arrow_Schema, n_children) == 32)
	#assert(offset_of(C_Arrow_Schema, children) == 40)
	#assert(offset_of(C_Arrow_Schema, dictionary) == 48)
	#assert(offset_of(C_Arrow_Schema, release) == 56)
	#assert(offset_of(C_Arrow_Schema, private_data) == 64)

	#assert(size_of(C_Arrow_Array) == 80)
	#assert(offset_of(C_Arrow_Array, length) == 0)
	#assert(offset_of(C_Arrow_Array, null_count) == 8)
	#assert(offset_of(C_Arrow_Array, offset) == 16)
	#assert(offset_of(C_Arrow_Array, n_buffers) == 24)
	#assert(offset_of(C_Arrow_Array, n_children) == 32)
	#assert(offset_of(C_Arrow_Array, buffers) == 40)
	#assert(offset_of(C_Arrow_Array, children) == 48)
	#assert(offset_of(C_Arrow_Array, dictionary) == 56)
	#assert(offset_of(C_Arrow_Array, release) == 64)
	#assert(offset_of(C_Arrow_Array, private_data) == 72)

	#assert(size_of(C_Arrow_Array_Stream) == 40)
	#assert(offset_of(C_Arrow_Array_Stream, get_schema) == 0)
	#assert(offset_of(C_Arrow_Array_Stream, get_next) == 8)
	#assert(offset_of(C_Arrow_Array_Stream, get_last_error) == 16)
	#assert(offset_of(C_Arrow_Array_Stream, release) == 24)
	#assert(offset_of(C_Arrow_Array_Stream, private_data) == 32)
}

C_Export_Flag :: enum u32 {
	Utf8_View  = 0,
	Borrow_Src = 1,
}

C_Export_Flags :: bit_set[C_Export_Flag; u32]

// POSIX errno constants returned by `ArrowArrayStream.get_schema` and `get_next`.
@(private = "file")
C_ERRNO_EIO    :: c.int(5)
@(private = "file")
C_ERRNO_ENOMEM :: c.int(12)
@(private = "file")
C_ERRNO_EINVAL :: c.int(22)

// ---- Atomic refcounted arena block

@(private)
Atomic_Block :: struct {
	refcount:       i64,
	allocator:      runtime.Allocator,
	arena:          mem.Dynamic_Arena,
	parent:         ^Atomic_Block,
	empty_sentinel: i64,
}

@(private, require_results)
atomic_block_new :: proc(backing: runtime.Allocator) -> (blk: ^Atomic_Block, err: runtime.Allocator_Error) {
	blk, err = new(Atomic_Block, backing)
	if err != nil || blk == nil {
		return nil, .Out_Of_Memory
	}
	blk.refcount = 1
	blk.allocator = backing
	mem.dynamic_arena_init(&blk.arena, backing, backing)
	return blk, nil
}

@(private)
atomic_block_retain :: #force_inline proc "contextless" (blk: ^Atomic_Block) {
	if blk != nil {
		intrinsics.atomic_add_explicit(&blk.refcount, 1, .Relaxed)
	}
}

@(private)
atomic_block_release :: proc(blk: ^Atomic_Block) {
	if blk == nil {
		return
	}
	prev := intrinsics.atomic_sub_explicit(&blk.refcount, 1, .Acq_Rel)
	if prev == 1 {
		parent := blk.parent
		backing := blk.allocator
		mem.dynamic_arena_destroy(&blk.arena)
		free(blk, backing)
		if parent != nil {
			atomic_block_release(parent)
		}
	}
}

@(private)
atomic_block_destroy_unshared :: proc(blk: ^Atomic_Block) {
	if blk == nil {
		return
	}
	parent := blk.parent
	backing := blk.allocator
	mem.dynamic_arena_destroy(&blk.arena)
	free(blk, backing)
	if parent != nil {
		atomic_block_release(parent)
	}
}

@(private)
atomic_block_allocator :: #force_inline proc(blk: ^Atomic_Block) -> runtime.Allocator {
	return mem.dynamic_arena_allocator(&blk.arena)
}

@(private = "file")
c_arrow_schema_release_cb :: proc "c" (s: ^C_Arrow_Schema) {
	if s == nil || s.release == nil {
		return
	}
	context = runtime.default_context()
	if s.children != nil && s.n_children > 0 {
		for i in 0 ..< int(s.n_children) {
			ch := s.children[i]
			if ch != nil && ch.release != nil {
				ch.release(ch)
			}
		}
	}
	if s.dictionary != nil && s.dictionary.release != nil {
		s.dictionary.release(s.dictionary)
	}
	blk := (^Atomic_Block)(s.private_data)
	s.release = nil
	s.private_data = nil
	atomic_block_release(blk)
}

@(private = "file")
c_arrow_array_release_cb :: proc "c" (arr: ^C_Arrow_Array) {
	if arr == nil || arr.release == nil {
		return
	}
	context = runtime.default_context()
	if arr.children != nil && arr.n_children > 0 {
		for i in 0 ..< int(arr.n_children) {
			ch := arr.children[i]
			if ch != nil && ch.release != nil {
				ch.release(ch)
			}
		}
	}
	if arr.dictionary != nil && arr.dictionary.release != nil {
		arr.dictionary.release(arr.dictionary)
	}
	blk := (^Atomic_Block)(arr.private_data)
	arr.release = nil
	arr.private_data = nil
	atomic_block_release(blk)
}

// Null-safe release helpers.
c_schema_release :: proc "c" (schema: ^C_Arrow_Schema) {
	if schema == nil || schema.release == nil {
		return
	}
	rel := schema.release
	rel(schema)
	schema.release = nil
}

c_array_release :: proc "c" (array: ^C_Arrow_Array) {
	if array == nil || array.release == nil {
		return
	}
	rel := array.release
	rel(array)
	array.release = nil
}

c_stream_release :: proc "c" (stream: ^C_Arrow_Array_Stream) {
	if stream == nil || stream.release == nil {
		return
	}
	rel := stream.release
	rel(stream)
	stream.release = nil
}

// ---- Schema export (`arrow.Schema` -> `C_Arrow_Schema`)

@(private = "file", require_results)
arena_clone_cstring :: proc(s: string, a: runtime.Allocator) -> (out: cstring, err: runtime.Allocator_Error) {
	buf := make([]u8, len(s) + 1, a) or_return
	if len(s) > 0 {
		copy(buf, s)
	}
	buf[len(s)] = 0
	return cstring(raw_data(buf)), nil
}

@(private = "file", require_results)
arena_clone_bytes :: proc(src: []u8, a: runtime.Allocator) -> (out: rawptr, err: runtime.Allocator_Error) {
	if len(src) == 0 {
		return nil, nil
	}
	buf := make([]u8, len(src), a) or_return
	copy(buf, src)
	return raw_data(buf), nil
}

@(private = "file", require_results)
format_string_for_field :: proc(f: ^Field, use_view: bool, a: runtime.Allocator) -> (out: cstring, err: runtime.Allocator_Error) {
	#partial switch f.kind {
	case .Null:
		return arena_clone_cstring("n", a)
	case .Bool:
		return arena_clone_cstring("b", a)
	case .Int:
		if f.is_signed {
			switch f.bit_width {
			case 8:  return arena_clone_cstring("c", a)
			case 16: return arena_clone_cstring("s", a)
			case 32: return arena_clone_cstring("i", a)
			case 64: return arena_clone_cstring("l", a)
			}
		} else {
			switch f.bit_width {
			case 8:  return arena_clone_cstring("C", a)
			case 16: return arena_clone_cstring("S", a)
			case 32: return arena_clone_cstring("I", a)
			case 64: return arena_clone_cstring("L", a)
			}
		}
		return arena_clone_cstring("l", a)
	case .Floating_Point:
		switch f.precision {
		case .Half:   return arena_clone_cstring("e", a)
		case .Single: return arena_clone_cstring("f", a)
		case .Double: return arena_clone_cstring("g", a)
		}
	case .Utf8:
		return arena_clone_cstring("vu" if use_view else "u", a)
	case .Large_Utf8:
		return arena_clone_cstring("vu" if use_view else "U", a)
	case .Binary:
		return arena_clone_cstring("vz" if use_view else "z", a)
	case .Large_Binary:
		return arena_clone_cstring("vz" if use_view else "Z", a)
	case .Fixed_Size_Bin:
		buf: [48]u8 = ---
		s := fmt.bprintf(buf[:], "w:%d", f.bit_width)
		return arena_clone_cstring(s, a)
	case .Date:
		return arena_clone_cstring("tdD" if f.date_unit == .Day else "tdm", a)
	case .Time:
		switch f.time_unit {
		case .Second:      return arena_clone_cstring("tts", a)
		case .Millisecond: return arena_clone_cstring("ttm", a)
		case .Microsecond: return arena_clone_cstring("ttu", a)
		case .Nanosecond:  return arena_clone_cstring("ttn", a)
		}
	case .Timestamp:
		prefix: string
		switch f.time_unit {
		case .Second:      prefix = "tss:"
		case .Millisecond: prefix = "tsm:"
		case .Microsecond: prefix = "tsu:"
		case .Nanosecond:  prefix = "tsn:"
		}
		sb := strings.builder_make(0, len(prefix) + len(f.timezone) + 1, a) or_return
		strings.write_string(&sb, prefix)
		strings.write_string(&sb, f.timezone)
		strings.write_byte(&sb, 0)
		return cstring(raw_data(sb.buf)), nil
	case .Decimal:
		buf: [64]u8 = ---
		s: string
		if f.bit_width == 256 {
			s = fmt.bprintf(buf[:], "d:%d,%d,256", f.dec_prec, f.dec_scale)
		} else {
			s = fmt.bprintf(buf[:], "d:%d,%d", f.dec_prec, f.dec_scale)
		}
		return arena_clone_cstring(s, a)
	case .List:
		return arena_clone_cstring("+l", a)
	case .Large_List:
		return arena_clone_cstring("+L", a)
	case .Fixed_Size_List:
		buf: [48]u8 = ---
		s := fmt.bprintf(buf[:], "+w:%d", f.bit_width)
		return arena_clone_cstring(s, a)
	case .Struct:
		return arena_clone_cstring("+s", a)
	case .Map:
		return arena_clone_cstring("+m", a)
	}
	return arena_clone_cstring("n", a)
}

@(private = "file", require_results)
fill_c_schema_field :: proc(
	dst: ^C_Arrow_Schema,
	f: ^Field,
	use_view: bool,
	blk: ^Atomic_Block,
	a: runtime.Allocator,
	node_count: ^i64,
) -> runtime.Allocator_Error {
	fmt_s := format_string_for_field(f, use_view, a) or_return
	name_s := arena_clone_cstring(f.name, a) or_return
	dst^ = {
		format       = fmt_s,
		name         = name_s,
		flags        = C_ARROW_FLAG_NULLABLE if f.nullable else 0,
		n_children   = i64(len(f.children)),
		release      = c_arrow_schema_release_cb,
		private_data = blk,
	}
	node_count^ += 1
	if len(f.children) > 0 {
		ptrs := make([]^C_Arrow_Schema, len(f.children), a) or_return
		objs := make([]C_Arrow_Schema, len(f.children), a) or_return
		for &cf, i in f.children {
			fill_c_schema_field(&objs[i], &cf, use_view, blk, a, node_count) or_return
			ptrs[i] = &objs[i]
		}
		dst.children = raw_data(ptrs)
	}
	return nil
}

@(private, require_results)
export_schema_struct :: proc(
	schema: ^Schema,
	use_view: bool,
	out: ^C_Arrow_Schema,
	allocator: runtime.Allocator,
) -> runtime.Allocator_Error {
	out^ = {}
	blk := atomic_block_new(allocator) or_return
	ok := false
	defer if !ok {
		atomic_block_destroy_unshared(blk)
		out^ = {}
	}
	a := atomic_block_allocator(blk)
	fmt_s := arena_clone_cstring("+s", a) or_return
	name_s := arena_clone_cstring("", a) or_return
	node_count := i64(1)
	out^ = {
		format       = fmt_s,
		name         = name_s,
		flags        = 0,
		n_children   = i64(len(schema.fields)),
		release      = c_arrow_schema_release_cb,
		private_data = blk,
	}
	if len(schema.fields) > 0 {
		ptrs := make([]^C_Arrow_Schema, len(schema.fields), a) or_return
		objs := make([]C_Arrow_Schema, len(schema.fields), a) or_return
		for &f, i in schema.fields {
			fill_c_schema_field(&objs[i], &f, use_view, blk, a, &node_count) or_return
			ptrs[i] = &objs[i]
		}
		out.children = raw_data(ptrs)
	}
	blk.refcount = node_count
	ok = true
	return nil
}

// ---- BinaryView (`"vu"` / `"vz"`) packing helper

@(private = "file")
Variadic_Buf :: struct {
	ptr: rawptr,
	len: i64,
}

@(private = "file")
View_Builder :: struct {
	views:       []C_Arrow_Binary_View,
	vbufs:       [dynamic]Variadic_Buf,
	cur_owned:   [dynamic]u8,
	cur_idx:     i32,
	has_cur:     bool,
	borrow_base: []u8,
	borrow_idx:  i32,
	arena:       runtime.Allocator,
	scratch:     runtime.Allocator,
}

@(private = "file")
view_builder_init :: proc(vb: ^View_Builder, n: int, borrow_base: []u8, arena_alloc, scratch_alloc: runtime.Allocator) -> runtime.Allocator_Error {
	vb^ = {
		borrow_idx = -1,
		arena      = arena_alloc,
		scratch    = scratch_alloc,
	}
	vb.vbufs.allocator = scratch_alloc
	vb.cur_owned.allocator = scratch_alloc
	if n > 0 {
		vb.views = make([]C_Arrow_Binary_View, n, arena_alloc) or_return
	}
	if len(borrow_base) > 0 && len(borrow_base) <= int(max(i32)) {
		vb.borrow_base = borrow_base
	}
	return nil
}

@(private = "file")
view_builder_destroy :: proc(vb: ^View_Builder) {
	delete(vb.vbufs)
	delete(vb.cur_owned)
	vb.vbufs = {}
	vb.cur_owned = {}
}

@(private = "file")
view_builder_flush_cur :: proc(vb: ^View_Builder) -> runtime.Allocator_Error {
	if !vb.has_cur {
		return nil
	}
	// Copy once from scratch into the pinned arena block.
	pinned := make([]u8, len(vb.cur_owned), vb.arena) or_return
	copy(pinned, vb.cur_owned[:])
	vb.vbufs[vb.cur_idx] = {ptr = raw_data(pinned), len = i64(len(pinned))}
	clear(&vb.cur_owned)
	vb.has_cur = false
	return nil
}

@(private = "file")
view_builder_set_inline :: #force_inline proc "contextless" (v: ^C_Arrow_Binary_View, data: []u8) {
	v^ = {length = i32le(len(data))}
	for i in 0 ..< len(data) {
		v.payload[i] = data[i]
	}
}

@(private = "file")
view_builder_set_ref :: #force_inline proc "contextless" (v: ^C_Arrow_Binary_View, data: []u8, buf_idx: i32, off: i32) {
	v.length = i32le(len(data))
	v.payload[0] = data[0]
	v.payload[1] = data[1]
	v.payload[2] = data[2]
	v.payload[3] = data[3]
	intrinsics.unaligned_store((^i32le)(&v.payload[4]), i32le(buf_idx))
	intrinsics.unaligned_store((^i32le)(&v.payload[8]), i32le(off))
}

@(private = "file", require_results)
view_builder_put :: proc(vb: ^View_Builder, row: int, data: []u8, borrowed_off: i32 = -1) -> (fit: bool, err: runtime.Allocator_Error) {
	if len(data) <= 12 {
		view_builder_set_inline(&vb.views[row], data)
		return true, nil
	}
	if u64(len(data)) > u64(max(i32)) {
		return false, nil
	}
	if borrowed_off >= 0 && len(vb.borrow_base) > 0 {
		if vb.borrow_idx < 0 {
			vb.borrow_idx = i32(len(vb.vbufs))
			append(&vb.vbufs, Variadic_Buf{ptr = raw_data(vb.borrow_base), len = i64(len(vb.borrow_base))}) or_return
		}
		view_builder_set_ref(&vb.views[row], data, vb.borrow_idx, borrowed_off)
		return true, nil
	}
	if vb.has_cur && u64(len(vb.cur_owned)) + u64(len(data)) > u64(max(i32)) {
		view_builder_flush_cur(vb) or_return
	}
	if !vb.has_cur {
		vb.cur_idx = i32(len(vb.vbufs))
		append(&vb.vbufs, Variadic_Buf{}) or_return
		vb.has_cur = true
	}
	off := i32(len(vb.cur_owned))
	append(&vb.cur_owned, ..data) or_return
	view_builder_set_ref(&vb.views[row], data, vb.cur_idx, off)
	return true, nil
}

@(private = "file")
view_builder_finish_buffers :: proc(
	vb: ^View_Builder,
	validity_ptr: rawptr,
	blk: ^Atomic_Block,
	a: runtime.Allocator,
) -> (bufs: []rawptr, err: runtime.Allocator_Error) {
	view_builder_flush_cur(vb) or_return
	k := len(vb.vbufs)
	// Arrow Utf8View / BinaryView: [validity, views, data_0..data_{k-1}, variadic_lengths(i64[k])].
	bufs = make([]rawptr, 3 + k, a) or_return
	bufs[0] = validity_ptr
	bufs[1] = raw_data(vb.views) if len(vb.views) > 0 else &blk.empty_sentinel
	for j in 0 ..< k {
		bufs[2 + j] = vb.vbufs[j].ptr
	}
	if k > 0 {
		vlen := make([]i64, k, a) or_return
		for j in 0 ..< k {
			vlen[j] = vb.vbufs[j].len
		}
		bufs[2 + k] = raw_data(vlen)
	} else {
		bufs[2] = &blk.empty_sentinel
	}
	return bufs, nil
}

// Converts an already-built `Col_Builder` (for `.Utf8`/`.Binary`) into `Utf8View`/`BinaryView` buffers.
@(private = "file")
build_view_from_col_builder :: proc(
	cb: ^Col_Builder,
	validity_ptr: rawptr,
	blk: ^Atomic_Block,
	a: runtime.Allocator,
	scratch: runtime.Allocator,
) -> (bufs: []rawptr, err: runtime.Allocator_Error) {
	n := int(cb.length)
	offs := ([^]i32le)(raw_data(cb.values))
	data := cb.data[:]
	vb: View_Builder
	view_builder_init(&vb, n, nil, a, scratch) or_return
	defer view_builder_destroy(&vb)
	val_p := raw_data(cb.validity) if cb.null_count > 0 else nil
	for r in 0 ..< n {
		if val_p != nil && ((val_p[r >> 3] >> uint(r & 7)) & 1) == 0 {
			vb.views[r] = {}
			continue
		}
		lo := int(i32(intrinsics.unaligned_load(&offs[r])))
		hi := int(i32(intrinsics.unaligned_load(&offs[r + 1])))
		cell := data[lo:hi]
		_, perr := view_builder_put(&vb, r, cell)
		if perr != nil { return nil, perr }
	}
	return view_builder_finish_buffers(&vb, validity_ptr, blk, a)
}

// Fast zero-copy `Utf8View` / `BinaryView` encoder directly from a flat uniform `Tabular_Ext` column
// when `.Utf8_View` and `.Borrow_Src` are both set and `doc.src` is borrowable.
@(private = "file")
export_borrowed_tabular_view_col :: proc(
	dst: ^C_Arrow_Array,
	fld: ^Field,
	doc: ^tape.Document,
	first_cell: tape.Node_Index,
	stride: tape.Node_Index,
	batch_rows: int,
	text_scratch: ^[dynamic]u8,
	blk: ^Atomic_Block,
	a: runtime.Allocator,
	scratch: runtime.Allocator,
	node_count: ^i64,
) -> Write_Error {
	nodes := raw_data(doc.nodes)
	src := doc.src
	is_utf8 := fld.kind == .Utf8
	can_borrow := .Held not_in doc.flags && len(src) > 0 && len(src) <= int(max(i32))
	vb: View_Builder
	view_builder_init(&vb, batch_rows, src if can_borrow else nil, a, scratch) or_return
	defer view_builder_destroy(&vb)

	val_bm: [dynamic]u8
	val_bm.allocator = a
	null_count := i64(0)
	at := first_cell
	for k in 0 ..< batch_rows {
		t := nodes[at]
		if t.kind == .Null {
			if !fld.nullable { return ops_write.Refused{at, .No_Spelling} }
			if null_count == 0 {
				need := (batch_rows >> 3) + int(batch_rows & 7 != 0)
				non_zero_resize(&val_bm, need) or_return
				runtime.mem_zero(raw_data(val_bm), need)
				for prev in 0 ..< k {
					val_bm[prev >> 3] |= u8(1) << uint(prev & 7)
				}
			}
			null_count += 1
			vb.views[k] = {}
		} else {
			if null_count > 0 {
				val_bm[k >> 3] |= u8(1) << uint(k & 7)
			}
			if is_utf8 && t.kind != .String && t.kind != .Plain {
				if s, ok := dsv_cell_text(doc, t, .Held not_in doc.flags); ok {
					fit := view_builder_put(&vb, k, transmute([]u8)s) or_return
					if !fit { return ops_write.Refused{at, .No_Spelling} }
				} else {
					return ops_write.Refused{at, .No_Spelling}
				}
			} else if !is_utf8 && t.kind != .Bytes && t.kind != .String && t.kind != .Plain {
				return ops_write.Refused{at, .No_Spelling}
			} else if can_borrow && t.spelling & tape.SPELLING_DECODE == 0 {
				cell := src[t.lo:][:t.n]
				fit := view_builder_put(&vb, k, cell, i32(t.lo)) or_return
				if !fit { return ops_write.Refused{at, .No_Spelling} }
			} else {
				s, st := tape.decode_text_into(doc, at, text_scratch)
				if st == .Out_Of_Memory { return runtime.Allocator_Error.Out_Of_Memory }
				if st != .Ok { return ops_write.Refused{at, .No_Spelling} }
				fit := view_builder_put(&vb, k, transmute([]u8)s) or_return
				if !fit { return ops_write.Refused{at, .No_Spelling} }
			}
		}
		at += stride
	}

	val_ptr := raw_data(val_bm) if null_count > 0 else nil
	bufs := view_builder_finish_buffers(&vb, val_ptr, blk, a) or_return
	dst^ = {
		length       = i64(batch_rows),
		null_count   = null_count,
		offset       = 0,
		n_buffers    = i64(len(bufs)),
		n_children   = 0,
		buffers      = raw_data(bufs),
		release      = c_arrow_array_release_cb,
		private_data = blk,
	}
	node_count^ += 1
	return nil
}

// ---- `Col_Builder` -> `C_Arrow_Array` export

@(private = "file", require_results)
export_col_builder_to_array :: proc(
	dst: ^C_Arrow_Array,
	cb: ^Col_Builder,
	use_view: bool,
	blk: ^Atomic_Block,
	a: runtime.Allocator,
	scratch: runtime.Allocator,
	node_count: ^i64,
) -> runtime.Allocator_Error {
	val_ptr: rawptr
	if cb.null_count > 0 && len(cb.validity) > 0 {
		val_ptr = arena_clone_bytes(cb.validity[:], a) or_return
	}
	dst^ = {
		length       = cb.length,
		null_count   = cb.null_count,
		offset       = 0,
		n_children   = i64(len(cb.children)),
		release      = c_arrow_array_release_cb,
		private_data = blk,
	}
	node_count^ += 1

	#partial switch cb.field.kind {
	case .Null:
		dst.n_buffers = 0
		dst.buffers = nil
	case .Struct:
		bufs := make([]rawptr, 1, a) or_return
		bufs[0] = val_ptr
		dst.n_buffers = 1
		dst.buffers = raw_data(bufs)
	case .List:
		bufs := make([]rawptr, 2, a) or_return
		bufs[0] = val_ptr
		bufs[1] = arena_clone_bytes(cb.values[:], a) or_return
		if bufs[1] == nil { bufs[1] = &blk.empty_sentinel }
		dst.n_buffers = 2
		dst.buffers = raw_data(bufs)
	case .Utf8, .Binary:
		if use_view {
			bufs := build_view_from_col_builder(cb, val_ptr, blk, a, scratch) or_return
			dst.n_buffers = i64(len(bufs))
			dst.buffers = raw_data(bufs)
		} else {
			bufs := make([]rawptr, 3, a) or_return
			bufs[0] = val_ptr
			bufs[1] = arena_clone_bytes(cb.values[:], a) or_return
			if bufs[1] == nil { bufs[1] = &blk.empty_sentinel }
			bufs[2] = arena_clone_bytes(cb.data[:], a) or_return
			if bufs[2] == nil { bufs[2] = &blk.empty_sentinel }
			dst.n_buffers = 3
			dst.buffers = raw_data(bufs)
		}
	case:
		bufs := make([]rawptr, 2, a) or_return
		bufs[0] = val_ptr
		bufs[1] = arena_clone_bytes(cb.values[:], a) or_return
		if bufs[1] == nil { bufs[1] = &blk.empty_sentinel }
		dst.n_buffers = 2
		dst.buffers = raw_data(bufs)
	}

	if len(cb.children) > 0 {
		ptrs := make([]^C_Arrow_Array, len(cb.children), a) or_return
		objs := make([]C_Arrow_Array, len(cb.children), a) or_return
		for &ch, i in cb.children {
			export_col_builder_to_array(&objs[i], &ch, use_view, blk, a, scratch, node_count) or_return
			ptrs[i] = &objs[i]
		}
		dst.children = raw_data(ptrs)
	}
	return nil
}

// ---- Shared tabular document plan for `c_export_doc` and `c_export_doc_stream`

@(private = "file")
Doc_Export_Plan :: struct {
	doc:           ^tape.Document,
	owns_doc:      bool,
	schema:        Schema,
	rows:          [dynamic]tape.Node_Index,
	tab_tbl_val:   tape.Table,
	has_tab_tbl:   bool,
	tab_col_map:   []int,
	has_tab:       bool,
	uniform_all:   bool,
	total_rows:    int,
	flags:         C_Export_Flags,
	allocator:     runtime.Allocator,
}

@(private = "file")
destroy_doc_export_plan :: proc(p: ^Doc_Export_Plan) {
	if p == nil { return }
	destroy_schema(&p.schema)
	delete(p.rows)
	delete(p.tab_col_map, p.allocator)
	if p.owns_doc && p.doc != nil {
		tape.destroy_document(p.doc)
		free(p.doc, p.allocator)
	}
	p^ = {}
}

@(private = "file", require_results)
clone_doc_owned :: proc(src_doc: ^tape.Document, a: runtime.Allocator) -> (out: ^tape.Document, err: runtime.Allocator_Error) {
	cloned := tape.clone_document(src_doc, a) or_return
	ok := false
	defer if !ok {
		tape.destroy_document(&cloned)
	}
	if .Borrowed not_in cloned.flags && .Owns_Src not_in cloned.flags && len(cloned.src) > 0 {
		src_copy := make([]u8, len(cloned.src), a) or_return
		copy(src_copy, cloned.src)
		cloned.src = src_copy
		cloned.flags += {.Owns_Src}
	}
	out = new(tape.Document, a) or_return
	out^ = cloned
	ok = true
	return out, nil
}

@(private = "file", require_results)
prepare_doc_export_plan :: proc(
	doc: ^tape.Document,
	flags: C_Export_Flags,
	clone_for_stream: bool,
	allocator: runtime.Allocator,
) -> (plan: Doc_Export_Plan, err: Write_Error) {
	if doc == nil || len(doc.nodes) == 0 {
		return {}, ops_write.Refused{0, .Not_A_Table}
	}
	root := tape.ROOT
	rn := doc.nodes[root]
	if rn.role != .Value {
		return {}, ops_write.Refused{root, .Not_A_Table}
	}
	if rn.kind >= .Array && rn.spelling & tape.CONTAINER_PARTIAL != 0 {
		return {}, ops_write.Refused{root, .Partial}
	}

	plan.allocator = allocator
	plan.flags = flags
	ok_ret := false
	defer if !ok_ret {
		destroy_doc_export_plan(&plan)
	}

	if clone_for_stream {
		plan.doc = clone_doc_owned(doc, allocator) or_return
		plan.owns_doc = true
	} else {
		plan.doc = doc
	}
	d := plan.doc

	tab_tbl_val, tab_keys, has_tab_tbl := tape.find_unique_table(d, root)
	if !has_tab_tbl && rn.kind == .Array && rn.n == 1 {
		if t, found := tape.table_of(d, root); found && t.keys_n > 0 && bool(t.unique_keys) {
			ext := &d.ext.format.(tape.Tabular_Ext)
			if u64(t.keys_lo) + u64(t.keys_n) <= u64(len(ext.keys)) {
				tab_tbl_val, tab_keys, has_tab_tbl = t, ext.keys[t.keys_lo:][:t.keys_n], true
			}
		}
	}
	plan.tab_tbl_val = tab_tbl_val
	plan.has_tab_tbl = has_tab_tbl
	tab_tbl := &plan.tab_tbl_val if has_tab_tbl else nil

	if rn.kind == .Array && tab_tbl != nil && rn.n >= 1 && tab_tbl.first_row == root + 1 {
		stride := tape.Node_Index(tab_tbl.width + 1)
		rem := rn.n - 1
		if stride > 0 && rem % u32(stride) == 0 {
			nrows := int(rem / u32(stride))
			ok_u := true
			nodes := raw_data(d.nodes)
			at := tab_tbl.first_row
			#no_bounds_check for _ in 0 ..< nrows {
				t := nodes[at]
				if t.kind != .Object || t.n != u32(stride) || t.spelling & tape.CONTAINER_PARTIAL != 0 {
					ok_u = false
					break
				}
				at += stride
			}
			if ok_u {
				plan.uniform_all = true
				plan.total_rows = nrows
			}
		}
	}
	if !plan.uniform_all {
		plan.rows = ops_write.collect_table_rows(d, root, allocator) or_return
		plan.total_rows = len(plan.rows)
	}

	text_scratch := make([dynamic]u8, 0, 256, allocator) or_return
	defer delete(text_scratch)

	plan.schema = infer_table_schema(d, plan.rows[:], plan.total_rows if plan.uniform_all else 0, false, tab_tbl, tab_keys, &text_scratch, allocator) or_return
	if tab_tbl != nil && len(plan.schema.fields) > 0 {
		plan.tab_col_map, _, plan.has_tab = ops_write.build_tab_col_map(
			d, tab_keys, plan.schema.fields,
			proc "contextless" (f: ^Field) -> string { return f.name },
			&text_scratch, allocator,
		) or_return
		if !plan.has_tab {
			return {}, ops_write.Refused{0, .No_Spelling}
		}
	}

	ok_ret = true
	return plan, nil
}

@(private = "file", require_results)
export_plan_batch :: proc(
	plan: ^Doc_Export_Plan,
	start, end: int,
	out_array: ^C_Arrow_Array,
	allocator: runtime.Allocator,
) -> Write_Error {
	out_array^ = {}
	batch_rows := end - start
	use_view := .Utf8_View in plan.flags
	borrow_src := .Borrow_Src in plan.flags
	doc := plan.doc
	ncols := len(plan.schema.fields)

	blk := atomic_block_new(allocator) or_return
	ok := false
	defer if !ok {
		atomic_block_destroy_unshared(blk)
		out_array^ = {}
	}
	a := atomic_block_allocator(blk)

	top_bufs := make([]rawptr, 1, a) or_return
	top_bufs[0] = nil
	node_count := i64(1)
	out_array^ = {
		length       = i64(batch_rows),
		null_count   = 0,
		offset       = 0,
		n_buffers    = 1,
		n_children   = i64(ncols),
		buffers      = raw_data(top_bufs),
		release      = c_arrow_array_release_cb,
		private_data = blk,
	}

	if ncols == 0 {
		blk.refcount = node_count
		ok = true
		return nil
	}

	ptrs := make([]^C_Arrow_Array, ncols, a) or_return
	objs := make([]C_Arrow_Array, ncols, a) or_return

	bs: Batch_Scratch
	defer batch_scratch_destroy(&bs, allocator)
	bs.text_scratch = make([dynamic]u8, 0, 256, allocator) or_return
	batch_scratch_init(&bs, &plan.schema, batch_rows, !plan.has_tab, 0, allocator) or_return

	tab_tbl := &plan.tab_tbl_val if plan.has_tab_tbl else nil
	tab_stride := tape.Node_Index(tab_tbl.width + 1) if plan.has_tab else 0
	uniform_tab := plan.has_tab && batch_rows > 0 && (plan.uniform_all || ops_write.is_uniform_tab_rows(doc, plan.rows[:], start, end, plan.has_tab, tab_tbl, tab_stride))

	if uniform_tab {
		first_row := tab_tbl.first_row + tape.Node_Index(start) * tab_stride if plan.uniform_all else plan.rows[start]
		for &cb, ci in bs.builders {
			tci := plan.tab_col_map[ci]
			if tci >= 0 && use_view && borrow_src && (cb.field.kind == .Utf8 || cb.field.kind == .Binary) {
				export_borrowed_tabular_view_col(
					&objs[ci], cb.field, doc, first_row + 1 + tape.Node_Index(tci), tab_stride, batch_rows,
					&bs.text_scratch, blk, a, allocator, &node_count,
				) or_return
				ptrs[ci] = &objs[ci]
				continue
			}
			if tci >= 0 {
				append_tabular_column(&cb, doc, first_row + 1 + tape.Node_Index(tci), tab_stride, batch_rows, &bs.text_scratch, allocator) or_return
			} else {
				if !cb.field.nullable {
					return ops_write.Refused{first_row, .No_Spelling}
				}
				for _ in 0 ..< batch_rows {
					col_append_null(&cb) or_return
				}
			}
			export_col_builder_to_array(&objs[ci], &cb, use_view, blk, a, allocator, &node_count) or_return
			ptrs[ci] = &objs[ci]
		}
	} else {
		r := tape.Reader{doc = doc}
		if plan.has_tab {
			for ri in start ..< end {
				row_at := plan.rows[ri]
				if doc.nodes[row_at].spelling & tape.CONTAINER_PARTIAL != 0 {
					return ops_write.Refused{row_at, .Partial}
				}
				use_tab := row_at == tab_tbl.first_row + tape.Node_Index(ri) * tab_stride &&
					tape.Node_Index(doc.nodes[row_at].n) == tab_stride
				if use_tab {
					for &cb, ci in bs.builders {
						tci := plan.tab_col_map[ci]
						cell := row_at + 1 + tape.Node_Index(tci) if tci >= 0 else tape.NO_NODE
						col_append_node(&cb, doc, cell, &bs.text_scratch, allocator) or_return
					}
				} else {
					if len(bs.row_vals) == 0 {
						bs.row_vals = tape.alloc_slice(tape.Node_Index, len(bs.builders), allocator) or_return
					}
					gather_object_slots(doc, r, row_at, bs.builders, bs.row_vals, bs.col_map, &bs.text_scratch, false, allocator) or_return
					for &cb, ci in bs.builders {
						col_append_node(&cb, doc, bs.row_vals[ci], &bs.text_scratch, allocator, 0, row_at) or_return
					}
				}
			}
		} else {
			append_object_rows_to_builders(doc, r, plan.rows[start:end], bs.builders, bs.row_vals, bs.col_map, &bs.text_scratch, false, allocator) or_return
		}
		for &cb, ci in bs.builders {
			export_col_builder_to_array(&objs[ci], &cb, use_view, blk, a, allocator, &node_count) or_return
			ptrs[ci] = &objs[ci]
		}
	}

	out_array.children = raw_data(ptrs)
	blk.refcount = node_count
	ok = true
	return nil
}

// Exports any tabular/structured `tape.Document` into an Arrow C Data Interface top-level `"+s"`
// `C_Arrow_Schema` + `C_Arrow_Array`. Default `flags == {}` produces fully owned buffers independent of `doc`.
@(require_results)
c_export_doc :: proc(
	doc: ^tape.Document,
	flags: C_Export_Flags,
	out_schema: ^C_Arrow_Schema,
	out_array: ^C_Arrow_Array,
	allocator := context.allocator,
) -> Write_Error {
	if out_schema == nil || out_array == nil {
		return tape.Bad_Option{"out"}
	}
	out_schema^ = {}
	out_array^ = {}

	plan := prepare_doc_export_plan(doc, flags, clone_for_stream = false, allocator = allocator) or_return
	defer destroy_doc_export_plan(&plan)

	export_schema_struct(&plan.schema, .Utf8_View in flags, out_schema, allocator) or_return
	if err := export_plan_batch(&plan, 0, plan.total_rows, out_array, allocator); err != nil {
		c_schema_release(out_schema)
		out_schema^ = {}
		return err
	}
	return nil
}

// ---- Document-backed `ArrowArrayStream`

@(private = "file")
Doc_Stream_State :: struct {
	plan:       Doc_Export_Plan,
	batch_rows: int,
	cursor:     int,
	last_error: cstring,
}

@(private = "file")
doc_stream_get_schema :: proc "c" (stream: ^C_Arrow_Array_Stream, out: ^C_Arrow_Schema) -> c.int {
	if stream == nil || stream.private_data == nil {
		return C_ERRNO_EINVAL
	}
	context = runtime.default_context()
	st := (^Doc_Stream_State)(stream.private_data)
	if out == nil {
		st.last_error = "null Arrow schema output pointer"
		return C_ERRNO_EINVAL
	}
	st.last_error = nil
	if err := export_schema_struct(&st.plan.schema, .Utf8_View in st.plan.flags, out, st.plan.allocator); err != nil {
		st.last_error = "out of memory exporting Arrow schema"
		return C_ERRNO_ENOMEM
	}
	return 0
}

@(private = "file")
doc_stream_get_next :: proc "c" (stream: ^C_Arrow_Array_Stream, out: ^C_Arrow_Array) -> c.int {
	if stream == nil || stream.private_data == nil {
		return C_ERRNO_EINVAL
	}
	context = runtime.default_context()
	st := (^Doc_Stream_State)(stream.private_data)
	if out == nil {
		st.last_error = "null Arrow array output pointer"
		return C_ERRNO_EINVAL
	}
	st.last_error = nil
	out^ = {}
	if st.cursor >= st.plan.total_rows {
		return 0
	}
	step := min(st.batch_rows, st.plan.total_rows - st.cursor)
	end := st.cursor + step
	if err := export_plan_batch(&st.plan, st.cursor, end, out, st.plan.allocator); err != nil {
		if _, is_oom := err.(runtime.Allocator_Error); is_oom {
			st.last_error = "out of memory exporting Arrow batch"
			return C_ERRNO_ENOMEM
		}
		st.last_error = "failed to encode Arrow batch"
		return C_ERRNO_EIO
	}
	st.cursor = end
	return 0
}

@(private = "file")
doc_stream_get_last_error :: proc "c" (stream: ^C_Arrow_Array_Stream) -> cstring {
	if stream == nil || stream.private_data == nil {
		return nil
	}
	return (^Doc_Stream_State)(stream.private_data).last_error
}

@(private = "file")
doc_stream_release :: proc "c" (stream: ^C_Arrow_Array_Stream) {
	if stream == nil || stream.release == nil {
		return
	}
	context = runtime.default_context()
	st := (^Doc_Stream_State)(stream.private_data)
	stream.release = nil
	stream.private_data = nil
	if st != nil {
		alloc := st.plan.allocator
		destroy_doc_export_plan(&st.plan)
		free(st, alloc)
	}
}

// Exports a `tape.Document` as a streaming `C_Arrow_Array_Stream`.
// When `take_doc` is true, takes ownership of `doc^` directly (zero clone). Otherwise clones `doc`
// unless `.Borrow_Src` is set so default exports have zero dependency on caller's `doc`.
@(require_results)
c_export_doc_stream :: proc(
	doc: ^tape.Document,
	flags: C_Export_Flags,
	batch_rows: int,
	out_stream: ^C_Arrow_Array_Stream,
	take_doc := false,
	allocator := context.allocator,
) -> Write_Error {
	if out_stream == nil {
		return tape.Bad_Option{"out_stream"}
	}
	out_stream^ = {}

	st, aerr := new(Doc_Stream_State, allocator)
	if aerr != nil || st == nil {
		return runtime.Allocator_Error.Out_Of_Memory
	}
	ok := false
	defer if !ok {
		destroy_doc_export_plan(&st.plan)
		free(st, allocator)
	}

	eff_batch := batch_rows if batch_rows > 0 else DEFAULT_BATCH_ROWS
	if take_doc {
		owned_ptr, nerr := new(tape.Document, allocator)
		if nerr != nil || owned_ptr == nil {
			return runtime.Allocator_Error.Out_Of_Memory
		}
		owned_ptr^ = doc^
		doc^ = {}
		plan, perr := prepare_doc_export_plan(owned_ptr, flags, clone_for_stream = false, allocator = allocator)
		if perr != nil {
			tape.destroy_document(owned_ptr)
			free(owned_ptr, allocator)
			return perr
		}
		plan.owns_doc = true
		st.plan = plan
	} else {
		need_clone := .Borrow_Src not_in flags
		st.plan = prepare_doc_export_plan(doc, flags, clone_for_stream = need_clone, allocator = allocator) or_return
	}
	st.batch_rows = eff_batch
	st.cursor = 0

	out_stream^ = {
		get_schema     = doc_stream_get_schema,
		get_next       = doc_stream_get_next,
		get_last_error = doc_stream_get_last_error,
		release        = doc_stream_release,
		private_data   = st,
	}
	ok = true
	return nil
}

// ---- Native Arrow IPC zero-copy `ArrowArrayStream`

@(private = "file")
Ipc_Stream_State :: struct {
	backing:    []u8,
	owner_blk:  ^Atomic_Block, // non-nil when stream owns a refcounted copy of `backing`
	info:       File_Info,
	flags:      C_Export_Flags,
	budget:     tape.Budget,
	batch_idx:  int,
	last_error: cstring,
	allocator:  runtime.Allocator,
}

@(private = "file", require_results)
ipc_validate_offsets_slice :: proc "contextless" (
	$T: typeid,
	offs: []u8,
	length, max_end: i64,
	max_span: u64 = max(u64),
) -> (first, last: i64, ok: bool) #no_bounds_check {
	w :: u64(size_of(T))
	V :: i32 when size_of(T) == 4 else i64
	if length < 0 {
		return 0, 0, false
	}
	if length == 0 {
		if len(offs) > 0 && len(offs) < size_of(T) {
			return 0, 0, false
		}
		return 0, 0, true
	}
	if u64(length) > max(u64) / w - 1 || u64(len(offs)) < (u64(length) + 1) * w {
		return 0, 0, false
	}
	base := raw_data(offs)
	first_v := V(intrinsics.unaligned_load((^T)(base)))
	if first_v < 0 {
		return 0, 0, false
	}
	prev_v := first_v
	for r in 1 ..= int(length) {
		cur_v := V(intrinsics.unaligned_load((^T)(base[u64(r) * w:])))
		if cur_v < prev_v || u64(cur_v - prev_v) > max_span {
			return 0, 0, false
		}
		prev_v = cur_v
	}
	if i64(prev_v) > max_end {
		return 0, 0, false
	}
	return i64(first_v), i64(prev_v), true
}

@(private = "file", require_results)
ipc_validate_utf8_cells :: proc "contextless" (
	$T: typeid,
	bm: []u8,
	offs: []u8,
	data: []u8,
	length, first, last: i64,
	body_offset: u64,
) -> tape.Error #no_bounds_check {
	w :: u64(size_of(T))
	if length <= 0 || last <= first {
		return nil
	}
	span := data[u64(first):][:u64(last - first)]
	if kernel.ascii_prefix(span) == len(span) {
		return nil
	}
	offs_base := raw_data(offs)
	bm_ptr := raw_data(bm) if len(bm) > 0 else nil
	lo := first
	for r in 0 ..< int(length) {
		hi := i64(intrinsics.unaligned_load((^T)(offs_base[u64(r + 1) * w:])))
		if hi > lo && (bm_ptr == nil || ((bm_ptr[r >> 3] >> uint(r & 7)) & 1) != 0) {
			if !kernel.utf8_valid(data[u64(lo):][:u64(hi - lo)]) {
				return fault_at(body_offset, .Invalid_Utf8)
			}
		}
		lo = hi
	}
	return nil
}

@(private = "file", require_results)
ipc_export_field_array :: proc(
	dst: ^C_Arrow_Array,
	f: ^Field,
	backing: []u8,
	rb: ^Record_Batch_Meta,
	ni: ^int,
	bi: ^int,
	use_view: bool,
	blk: ^Atomic_Block,
	a: runtime.Allocator,
	tmp: ^[dynamic]u8,
	zdec: ^zstd.Decoder,
	max_decomp: u64,
	heap_alloc: runtime.Allocator,
	node_count: ^i64,
	used_backing: ^bool,
	depth: u64,
	max_depth: u64,
) -> tape.Error {
	if depth > max_depth {
		return tape.Exceeded{at = rb.body_offset, kind = .Depth}
	}
	if ni^ < 0 || ni^ >= len(rb.nodes) {
		return fault_at(rb.body_offset, .Bad_Batch)
	}
	fn := rb.nodes[ni^]
	ni^ += 1
	if fn.length < 0 || fn.null_count < -1 || fn.null_count > fn.length || fn.length > i64(max(int)) {
		return fault_at(rb.body_offset, .Bad_Batch)
	}
	need_bitmap := u64(fn.length / 8 + (1 if (fn.length & 7) != 0 else 0))

	dst^ = {
		length       = fn.length,
		null_count   = fn.null_count,
		offset       = 0,
		n_children   = i64(len(f.children)),
		release      = c_arrow_array_release_cb,
		private_data = blk,
	}
	node_count^ += 1

	load_ipc_buf :: proc(
		backing: []u8,
		rb: ^Record_Batch_Meta,
		bidx: int,
		a: runtime.Allocator,
		tmp: ^[dynamic]u8,
		zdec: ^zstd.Decoder,
		max_decomp: u64,
		heap_alloc: runtime.Allocator,
		used_backing: ^bool,
	) -> (slice: []u8, err: tape.Error) {
		if bidx < 0 || bidx >= len(rb.buffers) {
			return nil, fault_at(rb.body_offset, .Bad_Batch)
		}
		if rb.compression == .None {
			bd := rb.buffers[bidx]
			if bd.length == 0 {
				return nil, nil
			}
			if bd.offset < 0 || bd.length < 0 || u64(bd.offset) > u64(len(backing)) - rb.body_offset || u64(bd.length) > u64(len(backing)) - rb.body_offset - u64(bd.offset) {
				return nil, fault_at(rb.body_offset, .Bad_Batch)
			}
			used_backing^ = true
			return backing[rb.body_offset + u64(bd.offset):][:u64(bd.length)], nil
		}
		raw := load_buffer_raw(backing, rb, bidx, tmp, max_decomp, heap_alloc, zdec) or_return
		if len(raw) == 0 {
			return nil, nil
		}
		cp, cerr := make([]u8, len(raw), a)
		if cerr != nil {
			return nil, cerr
		}
		copy(cp, raw)
		return cp, nil
	}

	validate_bm :: #force_inline proc(bm: []u8, fn: Field_Node, need_bitmap: u64, dst: ^C_Arrow_Array, body_offset: u64) -> (val_ptr: rawptr, err: tape.Error) {
		if (fn.null_count > 0 && len(bm) == 0) || (len(bm) > 0 && u64(len(bm)) < need_bitmap) {
			return nil, fault_at(body_offset, .Bad_Batch)
		}
		val_ptr = raw_data(bm) if (len(bm) > 0 && fn.null_count != 0) else nil
		if val_ptr == nil && fn.null_count == -1 {
			dst.null_count = 0
		}
		return val_ptr, nil
	}

	#partial switch f.kind {
	case .Null:
		dst.n_buffers = 0
		dst.buffers = nil
	case .Struct:
		bm := load_ipc_buf(backing, rb, bi^, a, tmp, zdec, max_decomp, heap_alloc, used_backing) or_return
		bi^ += 1
		val_ptr := validate_bm(bm, fn, need_bitmap, dst, rb.body_offset) or_return
		bufs := make([]rawptr, 1, a) or_return
		bufs[0] = val_ptr
		dst.n_buffers = 1
		dst.buffers = raw_data(bufs)
	case .Fixed_Size_List:
		if len(f.children) != 1 || ni^ >= len(rb.nodes) || f.bit_width < 0 {
			return fault_at(rb.body_offset, .Bad_Batch)
		}
		lsz := i64(f.bit_width)
		if lsz > 0 && (fn.length > max(i64) / lsz || fn.length * lsz > rb.nodes[ni^].length) {
			return fault_at(rb.body_offset, .Bad_Batch)
		}
		bm := load_ipc_buf(backing, rb, bi^, a, tmp, zdec, max_decomp, heap_alloc, used_backing) or_return
		bi^ += 1
		val_ptr := validate_bm(bm, fn, need_bitmap, dst, rb.body_offset) or_return
		bufs := make([]rawptr, 1, a) or_return
		bufs[0] = val_ptr
		dst.n_buffers = 1
		dst.buffers = raw_data(bufs)
	case .List, .Large_List, .Map:
		if len(f.children) != 1 || ni^ >= len(rb.nodes) {
			return fault_at(rb.body_offset, .Bad_Batch)
		}
		bm := load_ipc_buf(backing, rb, bi^, a, tmp, zdec, max_decomp, heap_alloc, used_backing) or_return
		offs := load_ipc_buf(backing, rb, bi^ + 1, a, tmp, zdec, max_decomp, heap_alloc, used_backing) or_return
		bi^ += 2
		val_ptr := validate_bm(bm, fn, need_bitmap, dst, rb.body_offset) or_return
		child_len := rb.nodes[ni^].length
		if f.kind == .Large_List {
			if _, _, ok := ipc_validate_offsets_slice(i64le, offs, fn.length, child_len); !ok {
				return fault_at(rb.body_offset, .Bad_Offsets)
			}
		} else {
			if _, _, ok := ipc_validate_offsets_slice(i32le, offs, fn.length, child_len); !ok {
				return fault_at(rb.body_offset, .Bad_Offsets)
			}
		}
		bufs := make([]rawptr, 2, a) or_return
		bufs[0] = val_ptr
		bufs[1] = &blk.empty_sentinel if fn.length == 0 else (raw_data(offs) if len(offs) > 0 else &blk.empty_sentinel)
		dst.n_buffers = 2
		dst.buffers = raw_data(bufs)
	case .Utf8, .Binary, .Large_Utf8, .Large_Binary:
		bm := load_ipc_buf(backing, rb, bi^, a, tmp, zdec, max_decomp, heap_alloc, used_backing) or_return
		offs := load_ipc_buf(backing, rb, bi^ + 1, a, tmp, zdec, max_decomp, heap_alloc, used_backing) or_return
		data := load_ipc_buf(backing, rb, bi^ + 2, a, tmp, zdec, max_decomp, heap_alloc, used_backing) or_return
		bi^ += 3
		val_ptr := validate_bm(bm, fn, need_bitmap, dst, rb.body_offset) or_return
		is_large := f.kind == .Large_Utf8 || f.kind == .Large_Binary
		max_cell := u64(max(i32)) if use_view else max(u64)
		first_o, last_o: i64
		ok_o: bool
		if is_large {
			first_o, last_o, ok_o = ipc_validate_offsets_slice(i64le, offs, fn.length, i64(len(data)), max_cell)
		} else {
			first_o, last_o, ok_o = ipc_validate_offsets_slice(i32le, offs, fn.length, i64(len(data)), max_cell)
		}
		if !ok_o {
			return fault_at(rb.body_offset, .Bad_Offsets)
		}
		if f.kind == .Utf8 {
			ipc_validate_utf8_cells(i32le, bm if val_ptr != nil else nil, offs, data, fn.length, first_o, last_o, rb.body_offset) or_return
		} else if f.kind == .Large_Utf8 {
			ipc_validate_utf8_cells(i64le, bm if val_ptr != nil else nil, offs, data, fn.length, first_o, last_o, rb.body_offset) or_return
		}
		if use_view {
			n := int(fn.length)
			can_direct := len(data) > 0 && len(data) <= int(max(i32))
			vb: View_Builder
			view_builder_init(&vb, n, data if can_direct else nil, a, heap_alloc) or_return
			defer view_builder_destroy(&vb)
			for r in 0 ..< n {
				if val_ptr != nil && ((([^]u8)(val_ptr)[r >> 3] >> uint(r & 7)) & 1) == 0 {
					vb.views[r] = {}
					continue
				}
				lo, hi: i64
				if is_large {
					lo = i64(intrinsics.unaligned_load((^i64le)(raw_data(offs)[u64(r) * 8:])))
					hi = i64(intrinsics.unaligned_load((^i64le)(raw_data(offs)[u64(r + 1) * 8:])))
				} else {
					lo = i64(i32(intrinsics.unaligned_load((^i32le)(raw_data(offs)[u64(r) * 4:]))))
					hi = i64(i32(intrinsics.unaligned_load((^i32le)(raw_data(offs)[u64(r + 1) * 4:]))))
				}
				cell := data[lo:hi]
				fit := view_builder_put(&vb, r, cell, i32(lo) if can_direct else -1) or_return
				if !fit {
					return fault_at(rb.body_offset, .Bad_Offsets)
				}
			}
			bufs := view_builder_finish_buffers(&vb, val_ptr, blk, a) or_return
			dst.n_buffers = i64(len(bufs))
			dst.buffers = raw_data(bufs)
		} else {
			bufs := make([]rawptr, 3, a) or_return
			bufs[0] = val_ptr
			bufs[1] = &blk.empty_sentinel if fn.length == 0 else (raw_data(offs) if len(offs) > 0 else &blk.empty_sentinel)
			bufs[2] = raw_data(data) if len(data) > 0 else &blk.empty_sentinel
			dst.n_buffers = 3
			dst.buffers = raw_data(bufs)
		}
	case .Bool:
		bm := load_ipc_buf(backing, rb, bi^, a, tmp, zdec, max_decomp, heap_alloc, used_backing) or_return
		vals := load_ipc_buf(backing, rb, bi^ + 1, a, tmp, zdec, max_decomp, heap_alloc, used_backing) or_return
		bi^ += 2
		val_ptr := validate_bm(bm, fn, need_bitmap, dst, rb.body_offset) or_return
		if u64(len(vals)) < need_bitmap {
			return fault_at(rb.body_offset, .Bad_Batch)
		}
		bufs := make([]rawptr, 2, a) or_return
		bufs[0] = val_ptr
		bufs[1] = raw_data(vals) if len(vals) > 0 else &blk.empty_sentinel
		dst.n_buffers = 2
		dst.buffers = raw_data(bufs)
	case .Int, .Floating_Point, .Date, .Time, .Timestamp, .Decimal, .Fixed_Size_Bin:
		w := fixed_byte_width(f)
		if w < 0 || (w > 0 && u64(fn.length) > max(u64) / u64(w)) {
			return fault_at(rb.body_offset, .Bad_Batch)
		}
		bm := load_ipc_buf(backing, rb, bi^, a, tmp, zdec, max_decomp, heap_alloc, used_backing) or_return
		vals := load_ipc_buf(backing, rb, bi^ + 1, a, tmp, zdec, max_decomp, heap_alloc, used_backing) or_return
		bi^ += 2
		val_ptr := validate_bm(bm, fn, need_bitmap, dst, rb.body_offset) or_return
		if u64(len(vals)) < u64(fn.length) * u64(w) {
			return fault_at(rb.body_offset, .Bad_Batch)
		}
		bufs := make([]rawptr, 2, a) or_return
		bufs[0] = val_ptr
		bufs[1] = raw_data(vals) if len(vals) > 0 else &blk.empty_sentinel
		dst.n_buffers = 2
		dst.buffers = raw_data(bufs)
	case:
		return fault_at(rb.body_offset, .Unsupported_Type)
	}

	if len(f.children) > 0 {
		ptrs := make([]^C_Arrow_Array, len(f.children), a) or_return
		objs := make([]C_Arrow_Array, len(f.children), a) or_return
		for &cf, i in f.children {
			ipc_export_field_array(&objs[i], &cf, backing, rb, ni, bi, use_view, blk, a, tmp, zdec, max_decomp, heap_alloc, node_count, used_backing, depth + 1, max_depth) or_return
			ptrs[i] = &objs[i]
		}
		dst.children = raw_data(ptrs)
	}
	return nil
}

@(private = "file")
ipc_stream_get_schema :: proc "c" (stream: ^C_Arrow_Array_Stream, out: ^C_Arrow_Schema) -> c.int {
	if stream == nil || stream.private_data == nil {
		return C_ERRNO_EINVAL
	}
	context = runtime.default_context()
	st := (^Ipc_Stream_State)(stream.private_data)
	if out == nil {
		st.last_error = "null Arrow schema output pointer"
		return C_ERRNO_EINVAL
	}
	st.last_error = nil
	if err := export_schema_struct(&st.info.schema, .Utf8_View in st.flags, out, st.allocator); err != nil {
		st.last_error = "out of memory exporting Arrow IPC schema"
		return C_ERRNO_ENOMEM
	}
	return 0
}

@(private = "file")
ipc_stream_get_next :: proc "c" (stream: ^C_Arrow_Array_Stream, out: ^C_Arrow_Array) -> c.int {
	if stream == nil || stream.private_data == nil {
		return C_ERRNO_EINVAL
	}
	context = runtime.default_context()
	st := (^Ipc_Stream_State)(stream.private_data)
	if out == nil {
		st.last_error = "null Arrow array output pointer"
		return C_ERRNO_EINVAL
	}
	st.last_error = nil
	out^ = {}
	if st.batch_idx >= len(st.info.batches) {
		return 0
	}
	rb := &st.info.batches[st.batch_idx]
	if rb.length < 0 {
		st.last_error = "negative Arrow IPC RecordBatch length"
		return C_ERRNO_EIO
	}

	blk, berr := atomic_block_new(st.allocator)
	if berr != nil {
		st.last_error = "out of memory allocating Arrow batch"
		return C_ERRNO_ENOMEM
	}
	ok := false
	defer if !ok {
		atomic_block_destroy_unshared(blk)
		out^ = {}
	}
	a := atomic_block_allocator(blk)
	top_bufs, tberr := make([]rawptr, 1, a)
	if tberr != nil {
		st.last_error = "out of memory allocating Arrow batch buffers"
		return C_ERRNO_ENOMEM
	}
	top_bufs[0] = nil

	ncols := len(st.info.schema.fields)
	node_count := i64(1)
	out^ = {
		length       = rb.length,
		null_count   = 0,
		offset       = 0,
		n_buffers    = 1,
		n_children   = i64(ncols),
		buffers      = raw_data(top_bufs),
		release      = c_arrow_array_release_cb,
		private_data = blk,
	}

	used_backing := false
	if ncols > 0 {
		ptrs, perr := make([]^C_Arrow_Array, ncols, a)
		if perr != nil {
			st.last_error = "out of memory allocating Arrow children"
			return C_ERRNO_ENOMEM
		}
		objs, oerr := make([]C_Arrow_Array, ncols, a)
		if oerr != nil {
			st.last_error = "out of memory allocating Arrow children"
			return C_ERRNO_ENOMEM
		}
		tmp := make([dynamic]u8, st.allocator)
		defer delete(tmp)
		zdec: zstd.Decoder
		defer zstd.decoder_destroy(&zdec)
		max_decomp := tape.effective_decomp_limit(st.budget)
		max_depth := tape.read_depth({budget = st.budget})
		ni, bi := 0, 0
		use_view := .Utf8_View in st.flags
		for &fld, ci in st.info.schema.fields {
			if ferr := ipc_export_field_array(
				&objs[ci], &fld, st.backing, rb, &ni, &bi, use_view, blk, a,
				&tmp, &zdec, max_decomp, st.allocator, &node_count, &used_backing, 2, max_depth,
			); ferr != nil {
				if _, is_oom := ferr.(runtime.Allocator_Error); is_oom {
					st.last_error = "out of memory decoding Arrow IPC batch"
					return C_ERRNO_ENOMEM
				}
				st.last_error = "failed to decode Arrow IPC RecordBatch"
				return C_ERRNO_EIO
			}
			ptrs[ci] = &objs[ci]
		}
		out.children = raw_data(ptrs)
	}

	if used_backing && st.owner_blk != nil {
		atomic_block_retain(st.owner_blk)
		blk.parent = st.owner_blk
	}
	blk.refcount = node_count
	st.batch_idx += 1
	ok = true
	return 0
}

@(private = "file")
ipc_stream_get_last_error :: proc "c" (stream: ^C_Arrow_Array_Stream) -> cstring {
	if stream == nil || stream.private_data == nil {
		return nil
	}
	return (^Ipc_Stream_State)(stream.private_data).last_error
}

@(private = "file")
ipc_stream_release :: proc "c" (stream: ^C_Arrow_Array_Stream) {
	if stream == nil || stream.release == nil {
		return
	}
	context = runtime.default_context()
	st := (^Ipc_Stream_State)(stream.private_data)
	stream.release = nil
	stream.private_data = nil
	if st != nil {
		alloc := st.allocator
		destroy_file_info(&st.info)
		if st.owner_blk != nil {
			atomic_block_release(st.owner_blk)
		}
		free(st, alloc)
	}
}

// Opens a streaming `C_Arrow_Array_Stream` directly over Arrow IPC File or Stream bytes.
// When `.Borrow_Src in flags`, uncompressed RecordBatch buffers point directly into `src` (true zero-copy).
// By default (`flags == {}`), owns a refcounted copy of `src` so `src` may be freed immediately after open.
@(require_results)
c_open_ipc_stream :: proc(
	src: []u8,
	spec: Spec,
	flags: C_Export_Flags,
	opts: Options,
	out_stream: ^C_Arrow_Array_Stream,
	allocator := context.allocator,
) -> tape.Error {
	if out_stream == nil {
		return tape.Bad_Option{"out_stream"}
	}
	out_stream^ = {}

	st, aerr := new(Ipc_Stream_State, allocator)
	if aerr != nil || st == nil {
		return runtime.Allocator_Error.Out_Of_Memory
	}
	st.allocator = allocator
	st.flags = flags
	st.budget = opts.budget

	ok := false
	defer if !ok {
		destroy_file_info(&st.info)
		if st.owner_blk != nil {
			atomic_block_release(st.owner_blk)
		}
		free(st, allocator)
	}

	if .Borrow_Src in flags {
		st.backing = src
	} else {
		ob := atomic_block_new(allocator) or_return
		st.owner_blk = ob
		if len(src) > 0 {
			cp := make([]u8, len(src), atomic_block_allocator(ob)) or_return
			copy(cp, src)
			st.backing = cp
		}
	}

	_, info := open_meta(st.backing, spec, opts, allocator) or_return
	st.info = info
	if st.info.schema.has_dict {
		return fault_at(0, .Unsupported_Type)
	}

	out_stream^ = {
		get_schema     = ipc_stream_get_schema,
		get_next       = ipc_stream_get_next,
		get_last_error = ipc_stream_get_last_error,
		release        = ipc_stream_release,
		private_data   = st,
	}
	ok = true
	return nil
}
