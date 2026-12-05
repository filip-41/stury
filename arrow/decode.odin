package arrow

import "base:intrinsics"
import "base:runtime"
import "core:compress/lz4"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"

// Apache Arrow IPC buffer decompression (None, LZ4_Frame, ZSTD), temporal/decimal formatting,
// field validation, and scalar/nested `tape.Node` emission with strict budget enforcement.

// Default per-buffer decompressed cap when `Budget.memory == 0` (256 MiB against malformed length bombs).
@(private)
DEFAULT_MAX_DECOMP_BYTES :: u64(256 * 1024 * 1024)

// Per-buffer resolved byte slice inside the active backing buffer (`doc.src`).
@(private)
Buf_Span :: struct {
	lo: u64,
	n:  u64,
}

// Per-batch resolved column buffers for the subset of columns loaded.
@(private)
Batch_Data :: struct {
	length: i64,
	nodes:  []Field_Node,
	bufs:   []Buf_Span, // indexed identically to `Record_Batch_Meta.buffers`; unloaded columns stay zero
}

// Layout offsets (node index & buffer index) of each top-level column inside a `RecordBatch`.
@(private)
Col_Offsets :: struct {
	node_lo: int,
	node_n:  int,
	buf_lo:  int,
	buf_n:   int,
}

// Computes the preorder node and buffer offset of every top-level column in `schema`.
@(private, require_results)
compute_col_offsets :: proc(schema: ^Schema, allocator: runtime.Allocator) -> (offs: []Col_Offsets, err: runtime.Allocator_Error) {
	offs = make([]Col_Offsets, len(schema.fields), allocator) or_return
	ni, bi := 0, 0
	for &f, i in schema.fields {
		cn, cb := field_layout_counts(&f)
		offs[i] = {node_lo = ni, node_n = cn, buf_lo = bi, buf_n = cb}
		ni += cn
		bi += cb
	}
	return offs, nil
}

@(private, require_results)
fields_have_duplicate_name :: proc "contextless" (fields: []Field, src_opt: []u8 = nil) -> (at: u64, found: bool) {
	_ = src_opt
	for i in 0 ..< len(fields) {
		fi := &fields[i]
		for j in 0 ..< i {
			fj := &fields[j]
			if !fi.name_invalid_utf8 && !fj.name_invalid_utf8 {
				if fi.name == fj.name {
					return fi.name_lo, true
				}
			} else {
				ti := tape.Token{lo = 0, n = u32(len(fi.name)), kind = .String, spelling = field_key_spelling(fi)}
				tj := tape.Token{lo = 0, n = u32(len(fj.name)), kind = .String, spelling = field_key_spelling(fj)}
				if same_text(transmute([]u8)fi.name, ti, transmute([]u8)fj.name, tj) {
					return fi.name_lo, true
				}
			}
		}
		if fi.kind == .Struct {
			if cat, cf := fields_have_duplicate_name(fi.children); cf {
				return cat, true
			}
		} else if fi.kind == .List || fi.kind == .Large_List || fi.kind == .Fixed_Size_List {
			for &c in fi.children {
				if c.kind == .Struct {
					if cat, cf := fields_have_duplicate_name(c.children); cf {
						return cat, true
					}
				} else if len(c.children) > 0 {
					if cat, cf := field_subtree_has_duplicate_struct_name(&c); cf {
						return cat, true
					}
				}
			}
		} else if fi.kind == .Map && len(fi.children) == 1 && fi.children[0].kind == .Struct && len(fi.children[0].children) == 2 {
			entries := &fi.children[0]
			if entries.children[0].kind != .Utf8 && entries.children[0].kind != .Large_Utf8 {
				// Non-string-keyed Map emits each entry as an object `{key_field, val_field}`: check entry field names and both subtrees.
				if cat, cf := fields_have_duplicate_name(entries.children); cf {
					return cat, true
				}
			} else {
				if cat, cf := field_subtree_has_duplicate_struct_name(&entries.children[1]); cf {
					return cat, true
				}
			}
		}
	}
	return 0, false
}

@(private, require_results)
field_subtree_has_duplicate_struct_name :: proc "contextless" (f: ^Field) -> (at: u64, found: bool) {
	#partial switch f.kind {
	case .Struct:
		return fields_have_duplicate_name(f.children)
	case .List, .Large_List, .Fixed_Size_List:
		for &c in f.children {
			if cat, cf := field_subtree_has_duplicate_struct_name(&c); cf {
				return cat, true
			}
		}
	case .Map:
		if len(f.children) == 1 && f.children[0].kind == .Struct && len(f.children[0].children) == 2 {
			entries := &f.children[0]
			if entries.children[0].kind != .Utf8 && entries.children[0].kind != .Large_Utf8 {
				return fields_have_duplicate_name(entries.children)
			}
			return field_subtree_has_duplicate_struct_name(&entries.children[1])
		}
	}
	return 0, false
}

@(private, require_results)
find_duplicate_column :: proc "contextless" (s: ^Schema) -> (at: u64, found: bool) {
	return fields_have_duplicate_name(s.fields)
}

@(private, require_results)
effective_decomp_limit :: #force_inline proc "contextless" (budget: tape.Budget) -> u64 {
	if budget.memory > 0 {
		return budget.memory
	}
	return DEFAULT_MAX_DECOMP_BYTES
}

// Loads buffer `bi` from RecordBatch `rb` into `scratch` (if compressed) or returns a zero-copy slice of `src`.
// Supports `.None`, `.LZ4_Frame`, and `.Zstd` with strict bomb/memory budget enforcement.
@(private, require_results)
load_buffer_raw :: proc(
	src: []u8,
	rb: ^Record_Batch_Meta,
	bi: int,
	scratch: ^[dynamic]u8,
	max_decomp: u64,
	allocator: runtime.Allocator,
	zdec: ^zstd.Decoder = nil,
) -> (data: []u8, err: tape.Error) {
	if bi < 0 || bi >= len(rb.buffers) {
		return nil, fault_at(rb.body_offset, .Bad_Batch)
	}
	bd := rb.buffers[bi]
	if bd.length == 0 {
		return nil, nil
	}
	raw_off := rb.body_offset + u64(bd.offset)
	raw := src[raw_off:][:u64(bd.length)]
	if rb.compression == .None {
		return raw, nil
	}
	if len(raw) < 8 {
		return nil, fault_at(raw_off, .Bad_Compression)
	}
	uncomp_len := i64(intrinsics.unaligned_load((^i64le)(raw_data(raw))))
	if uncomp_len == -1 {
		return raw[8:], nil
	}
	if uncomp_len < 0 {
		return nil, fault_at(raw_off, .Bad_Compression)
	}
	if u64(uncomp_len) > max_decomp || u64(uncomp_len) > u64(max(int)) {
		return nil, tape.Exceeded{at = raw_off, kind = .Memory}
	}
	clear(scratch)
	switch rb.compression {
	case .LZ4_Frame:
		max_lz4 := int(uncomp_len) if uncomp_len > 0 else 1
		if derr := lz4.decompress_frame(scratch, raw[8:], max_lz4, allocator = allocator); derr != nil {
			if aerr, is_oom := derr.(runtime.Allocator_Error); is_oom {
				return nil, aerr
			}
			return nil, fault_at(raw_off, .Bad_Compression)
		}
		if i64(len(scratch^)) != uncomp_len {
			return nil, fault_at(raw_off, .Bad_Compression)
		}
		return scratch[:], nil
	case .Zstd:
		zopts := zstd.Options{
			max_output_size      = u64(uncomp_len),
			enforce_output_limit = true,
			max_window_size      = min(max_decomp, zstd.DEFAULT_MAX_WINDOW_SIZE),
		}
		zerr: zstd.Error
		if zdec != nil {
			if zdec.st == nil {
				init_dec, init_err := zstd.decoder_init(allocator)
				if init_err != .None {
					return nil, runtime.Allocator_Error.Out_Of_Memory
				}
				zdec^ = init_dec
			}
			zerr = zstd.decoder_decompress_into(zdec, scratch, raw[8:], zopts)
		} else {
			zerr = zstd.decompress_into(scratch, raw[8:], zopts, allocator)
		}
		if zerr != .None {
			if zerr == .Output_Limit_Exceeded || zerr == .Window_Too_Large {
				return nil, tape.Exceeded{at = raw_off, kind = .Memory}
			}
			if zerr == .Out_Of_Memory {
				return nil, runtime.Allocator_Error.Out_Of_Memory
			}
			return nil, fault_at(raw_off, .Bad_Compression)
		}
		if i64(len(scratch^)) != uncomp_len {
			return nil, fault_at(raw_off, .Bad_Compression)
		}
		return scratch[:], nil
	case .None:
		return raw, nil
	}
	return nil, fault_at(raw_off, .Unsupported_Compression)
}

@(private, require_results)
validate_field_data :: proc(
	src: []u8,
	rb: ^Record_Batch_Meta,
	fld: ^Field,
	ni, bi: ^int,
	lax_utf8: bool,
	budget: tape.Budget,
	steps: ^u64,
	depth: u64,
	scratch: ^[dynamic]u8,
	allocator: runtime.Allocator,
	zdec: ^zstd.Decoder = nil,
	dups: tape.Duplicates = .Last,
) -> tape.Error {
	max_depth := tape.read_depth({budget = budget})
	if depth > max_depth {
		return tape.Exceeded{at = rb.body_offset, kind = .Depth}
	}
	if ni^ < 0 || ni^ >= len(rb.nodes) {
		return fault_at(rb.body_offset, .Bad_Batch)
	}
	fn := rb.nodes[ni^]
	ni^ += 1
	if fn.length < 0 || fn.null_count < 0 || fn.null_count > fn.length {
		return fault_at(rb.body_offset, .Bad_Batch)
	}
	if budget.steps > 0 {
		steps^ += 1
		if steps^ > budget.steps {
			return tape.Exceeded{at = rb.body_offset, kind = .Steps}
		}
	}
	max_decomp := effective_decomp_limit(budget)
	need_bitmap := fn.length / 8 + (1 if (fn.length & 7) != 0 else 0)

	#partial switch fld.kind {
	case .Null:
		return nil
	case .Bool:
		val_b := load_buffer_raw(src, rb, bi^, scratch, max_decomp, allocator, zdec) or_return
		if (fn.null_count > 0 && len(val_b) == 0) || (len(val_b) > 0 && i64(len(val_b)) < need_bitmap) {
			return fault_at(rb.body_offset, .Bad_Batch)
		}
		bits_b := load_buffer_raw(src, rb, bi^ + 1, scratch, max_decomp, allocator, zdec) or_return
		if i64(len(bits_b)) < need_bitmap {
			return fault_at(rb.body_offset, .Bad_Batch)
		}
		bi^ += 2
		return nil
	case .Int, .Floating_Point, .Date, .Time, .Timestamp, .Decimal, .Fixed_Size_Bin:
		val_b := load_buffer_raw(src, rb, bi^, scratch, max_decomp, allocator, zdec) or_return
		if (fn.null_count > 0 && len(val_b) == 0) || (len(val_b) > 0 && i64(len(val_b)) < need_bitmap) {
			return fault_at(rb.body_offset, .Bad_Batch)
		}
		width := fixed_byte_width(fld)
		if width < 0 || (width > 0 && fn.length > max(i64) / i64(width)) {
			return fault_at(rb.body_offset, .Bad_Batch)
		}
		data_b := load_buffer_raw(src, rb, bi^ + 1, scratch, max_decomp, allocator, zdec) or_return
		if i64(len(data_b)) < fn.length * i64(width) {
			return fault_at(rb.body_offset, .Bad_Batch)
		}
		bi^ += 2
		return nil
	case .Utf8, .Binary:
		if fn.length > i64(max(int)) {
			return fault_at(rb.body_offset, .Bad_Batch)
		}
		val_scratch := make([dynamic]u8, allocator)
		defer delete(val_scratch)
		val_b := load_buffer_raw(src, rb, bi^, &val_scratch, max_decomp, allocator, zdec) or_return
		if (fn.null_count > 0 && len(val_b) == 0) || (len(val_b) > 0 && i64(len(val_b)) < need_bitmap) {
			return fault_at(rb.body_offset, .Bad_Batch)
		}
		off_scratch := make([dynamic]u8, allocator)
		defer delete(off_scratch)
		off_b := load_buffer_raw(src, rb, bi^ + 1, &off_scratch, max_decomp, allocator, zdec) or_return
		if fn.length > 0 && (fn.length > max(i64) / 4 - 1 || i64(len(off_b)) < (fn.length + 1) * 4) {
			return fault_at(rb.body_offset, .Bad_Offsets)
		}
		data_b := load_buffer_raw(src, rb, bi^ + 2, scratch, max_decomp, allocator, zdec) or_return
		prev := i32(0)
		for r in 0 ..< int(fn.length) {
			lo := i32(intrinsics.unaligned_load((^i32le)(raw_data(off_b)[r * 4:])))
			hi := i32(intrinsics.unaligned_load((^i32le)(raw_data(off_b)[(r + 1) * 4:])))
			if lo < prev || hi < lo || i64(hi) > i64(len(data_b)) {
				return fault_at(rb.body_offset, .Bad_Offsets)
			}
			if fld.kind == .Utf8 && !lax_utf8 && hi > lo && bit_is_valid_slice(val_b, r) {
				if !kernel.utf8_valid(data_b[lo:hi]) {
					return fault_at(rb.body_offset, .Invalid_Utf8)
				}
			}
			prev = hi
		}
		bi^ += 3
		return nil
	case .Large_Utf8, .Large_Binary:
		if fn.length > i64(max(int)) {
			return fault_at(rb.body_offset, .Bad_Batch)
		}
		val_scratch := make([dynamic]u8, allocator)
		defer delete(val_scratch)
		val_b := load_buffer_raw(src, rb, bi^, &val_scratch, max_decomp, allocator, zdec) or_return
		if (fn.null_count > 0 && len(val_b) == 0) || (len(val_b) > 0 && i64(len(val_b)) < need_bitmap) {
			return fault_at(rb.body_offset, .Bad_Batch)
		}
		off_scratch := make([dynamic]u8, allocator)
		defer delete(off_scratch)
		off_b := load_buffer_raw(src, rb, bi^ + 1, &off_scratch, max_decomp, allocator, zdec) or_return
		if fn.length > 0 && (fn.length > max(i64) / 8 - 1 || i64(len(off_b)) < (fn.length + 1) * 8) {
			return fault_at(rb.body_offset, .Bad_Offsets)
		}
		data_b := load_buffer_raw(src, rb, bi^ + 2, scratch, max_decomp, allocator, zdec) or_return
		prev := i64(0)
		for r in 0 ..< int(fn.length) {
			lo := i64(intrinsics.unaligned_load((^i64le)(raw_data(off_b)[r * 8:])))
			hi := i64(intrinsics.unaligned_load((^i64le)(raw_data(off_b)[(r + 1) * 8:])))
			if lo < prev || hi < lo || hi > i64(len(data_b)) || u64(hi - lo) > u64(max(u32)) {
				return fault_at(rb.body_offset, .Bad_Offsets)
			}
			if fld.kind == .Large_Utf8 && !lax_utf8 && hi > lo && bit_is_valid_slice(val_b, r) {
				if !kernel.utf8_valid(data_b[lo:hi]) {
					return fault_at(rb.body_offset, .Invalid_Utf8)
				}
			}
			prev = hi
		}
		bi^ += 3
		return nil
	case .List, .Map:
		val_scratch := make([dynamic]u8, allocator)
		defer delete(val_scratch)
		val_b := load_buffer_raw(src, rb, bi^, &val_scratch, max_decomp, allocator, zdec) or_return
		if (fn.null_count > 0 && len(val_b) == 0) || (len(val_b) > 0 && i64(len(val_b)) < need_bitmap) {
			return fault_at(rb.body_offset, .Bad_Batch)
		}
		off_scratch := make([dynamic]u8, allocator)
		defer delete(off_scratch)
		off_b := load_buffer_raw(src, rb, bi^ + 1, &off_scratch, max_decomp, allocator, zdec) or_return
		if fn.length > 0 && (fn.length > max(i64) / 4 - 1 || i64(len(off_b)) < (fn.length + 1) * 4) {
			return fault_at(rb.body_offset, .Bad_Offsets)
		}
		bi^ += 2
		if len(fld.children) != 1 || ni^ >= len(rb.nodes) {
			return fault_at(rb.body_offset, .Bad_Batch)
		}
		child_len := rb.nodes[ni^].length
		prev := i32(0)
		for r in 0 ..< int(fn.length) {
			lo := i32(intrinsics.unaligned_load((^i32le)(raw_data(off_b)[r * 4:])))
			hi := i32(intrinsics.unaligned_load((^i32le)(raw_data(off_b)[(r + 1) * 4:])))
			if lo < prev || hi < lo || i64(hi) > child_len {
				return fault_at(rb.body_offset, .Bad_Offsets)
			}
			prev = hi
		}
		entry_ni := ni^
		entry_bi := bi^
		validate_field_data(src, rb, &fld.children[0], ni, bi, lax_utf8, budget, steps, depth + 1, scratch, allocator, zdec, dups) or_return
		if fld.kind == .Map && dups == .Refuse && fld.children[0].kind == .Struct && len(fld.children[0].children) == 2 &&
		   (fld.children[0].children[0].kind == .Utf8 || fld.children[0].children[0].kind == .Large_Utf8) {
			validate_map_no_dup_keys(src, rb, val_b, off_b, int(fn.length), &fld.children[0].children[0], entry_ni + 1, entry_bi + 1, lax_utf8, budget, steps, allocator, zdec) or_return
		}
		return nil
	case .Large_List:
		val_b := load_buffer_raw(src, rb, bi^, scratch, max_decomp, allocator, zdec) or_return
		if (fn.null_count > 0 && len(val_b) == 0) || (len(val_b) > 0 && i64(len(val_b)) < need_bitmap) {
			return fault_at(rb.body_offset, .Bad_Batch)
		}
		off_scratch := make([dynamic]u8, allocator)
		defer delete(off_scratch)
		off_b := load_buffer_raw(src, rb, bi^ + 1, &off_scratch, max_decomp, allocator, zdec) or_return
		if fn.length > 0 && (fn.length > max(i64) / 8 - 1 || i64(len(off_b)) < (fn.length + 1) * 8) {
			return fault_at(rb.body_offset, .Bad_Offsets)
		}
		bi^ += 2
		if len(fld.children) != 1 || ni^ >= len(rb.nodes) {
			return fault_at(rb.body_offset, .Bad_Batch)
		}
		child_len := rb.nodes[ni^].length
		prev := i64(0)
		for r in 0 ..< int(fn.length) {
			lo := i64(intrinsics.unaligned_load((^i64le)(raw_data(off_b)[r * 8:])))
			hi := i64(intrinsics.unaligned_load((^i64le)(raw_data(off_b)[(r + 1) * 8:])))
			if lo < prev || hi < lo || hi > child_len || u64(hi - lo) > u64(max(u32)) {
				return fault_at(rb.body_offset, .Bad_Offsets)
			}
			prev = hi
		}
		return validate_field_data(src, rb, &fld.children[0], ni, bi, lax_utf8, budget, steps, depth + 1, scratch, allocator, zdec, dups)
	case .Fixed_Size_List:
		val_b := load_buffer_raw(src, rb, bi^, scratch, max_decomp, allocator, zdec) or_return
		if (fn.null_count > 0 && len(val_b) == 0) || (len(val_b) > 0 && i64(len(val_b)) < need_bitmap) {
			return fault_at(rb.body_offset, .Bad_Batch)
		}
		bi^ += 1
		if len(fld.children) != 1 || ni^ >= len(rb.nodes) || fld.bit_width < 0 {
			return fault_at(rb.body_offset, .Bad_Batch)
		}
		lsz := i64(fld.bit_width)
		if lsz > 0 && fn.length > max(i64) / lsz {
			return fault_at(rb.body_offset, .Bad_Batch)
		}
		if rb.nodes[ni^].length < fn.length * lsz {
			return fault_at(rb.body_offset, .Bad_Batch)
		}
		return validate_field_data(src, rb, &fld.children[0], ni, bi, lax_utf8, budget, steps, depth + 1, scratch, allocator, zdec, dups)
	case .Struct:
		val_b := load_buffer_raw(src, rb, bi^, scratch, max_decomp, allocator, zdec) or_return
		if (fn.null_count > 0 && len(val_b) == 0) || (len(val_b) > 0 && i64(len(val_b)) < need_bitmap) {
			return fault_at(rb.body_offset, .Bad_Batch)
		}
		bi^ += 1
		for &c in fld.children {
			validate_field_data(src, rb, &c, ni, bi, lax_utf8, budget, steps, depth + 1, scratch, allocator, zdec, dups) or_return
		}
		return nil
	case:
		return fault_at(rb.body_offset, .Unsupported_Type)
	}
}

@(private = "file", require_results)
validate_map_no_dup_keys :: proc(
	src: []u8,
	rb: ^Record_Batch_Meta,
	map_val_b: []u8,
	map_off_b: []u8,
	map_len: int,
	key_fld: ^Field,
	k_ni, k_bi: int,
	lax_utf8: bool,
	budget: tape.Budget,
	steps: ^u64,
	allocator: runtime.Allocator,
	zdec: ^zstd.Decoder,
) -> tape.Error {
	if map_len == 0 || k_ni < 0 || k_ni >= len(rb.nodes) || k_bi + 2 >= len(rb.buffers) {
		return nil
	}
	max_decomp := effective_decomp_limit(budget)
	kfn := rb.nodes[k_ni]
	kval_s := make([dynamic]u8, allocator); defer delete(kval_s)
	koff_s := make([dynamic]u8, allocator); defer delete(koff_s)
	kdat_s := make([dynamic]u8, allocator); defer delete(kdat_s)
	kval_b := load_buffer_raw(src, rb, k_bi, &kval_s, max_decomp, allocator, zdec) or_return
	koff_b := load_buffer_raw(src, rb, k_bi + 1, &koff_s, max_decomp, allocator, zdec) or_return
	kdat_b := load_buffer_raw(src, rb, k_bi + 2, &kdat_s, max_decomp, allocator, zdec) or_return
	is_large := key_fld.kind == .Large_Utf8
	stride := u64(8 if is_large else 4)
	if kfn.length < 0 || kfn.null_count < 0 || kfn.null_count > kfn.length || u64(kfn.length) > max(u64) / stride - 1 {
		return fault_at(rb.body_offset, .Bad_Offsets)
	}
	need_kbm := u64(kfn.length / 8 + (1 if (kfn.length & 7) != 0 else 0))
	if (kfn.null_count > 0 && len(kval_b) == 0) || (len(kval_b) > 0 && u64(len(kval_b)) < need_kbm) {
		return fault_at(rb.body_offset, .Bad_Batch)
	}
	if kfn.length > 0 && u64(len(koff_b)) < (u64(kfn.length) + 1) * stride {
		return fault_at(rb.body_offset, .Bad_Offsets)
	}
	Map_Dup_Slot :: struct {
		hash: u32,
		idx:  u32, // 1-based index into `seen`, 0 = empty
	}
	seen := make([dynamic]tape.Token, allocator)
	defer delete(seen)
	spill := make([dynamic]Map_Dup_Slot, allocator)
	defer delete(spill)
	small_tab: [64]Map_Dup_Slot
	for r in 0 ..< map_len {
		if !bit_is_valid_slice(map_val_b, r) {
			continue
		}
		lo := i32(intrinsics.unaligned_load((^i32le)(raw_data(map_off_b)[r * 4:])))
		hi := i32(intrinsics.unaligned_load((^i32le)(raw_data(map_off_b)[(r + 1) * 4:])))
		if lo < 0 || hi < lo || i64(hi) > kfn.length {
			return fault_at(rb.body_offset, .Bad_Offsets)
		}
		ent_n := int(hi - lo)
		if ent_n <= 1 {
			continue
		}
		if budget.steps > 0 {
			steps^ += u64(ent_n)
			if steps^ > budget.steps {
				return tape.Exceeded{at = rb.body_offset, kind = .Steps}
			}
		}
		clear(&seen)
		if ent_n > max(int) / 4 {
			return tape.Exceeded{at = rb.body_offset, kind = .Memory}
		}
		cap_slots := 8
		for cap_slots < ent_n * 2 {
			cap_slots <<= 1
		}
		tab: []Map_Dup_Slot
		if cap_slots <= len(small_tab) {
			tab = small_tab[:cap_slots]
		} else {
			if budget.memory > 0 && u64(cap_slots) * size_of(Map_Dup_Slot) > budget.memory {
				return tape.Exceeded{at = rb.body_offset, kind = .Memory}
			}
			if rerr := resize(&spill, cap_slots); rerr != nil { return rerr }
			tab = spill[:cap_slots]
		}
		for &sl in tab { sl = {} }
		mask := u32(cap_slots - 1)
		for ei := int(lo); ei < int(hi); ei += 1 {
			ktok: tape.Token
			if !bit_is_valid_slice(kval_b, ei) {
				// Match `emit_value_nodes`, which materializes null Map keys as empty string `""`.
				ktok = {lo = 0, n = 0, kind = .String, role = .Key}
			} else {
				klo, khi: i64
				if is_large {
					klo = i64(intrinsics.unaligned_load((^i64le)(raw_data(koff_b)[ei * 8:])))
					khi = i64(intrinsics.unaligned_load((^i64le)(raw_data(koff_b)[(ei + 1) * 8:])))
				} else {
					klo = i64(i32(intrinsics.unaligned_load((^i32le)(raw_data(koff_b)[ei * 4:]))))
					khi = i64(i32(intrinsics.unaligned_load((^i32le)(raw_data(koff_b)[(ei + 1) * 4:]))))
				}
				if klo < 0 || khi < klo || khi > i64(len(kdat_b)) || u64(khi - klo) > u64(max(u32)) {
					return fault_at(rb.body_offset, .Bad_Offsets)
				}
				kn := u32(khi - klo)
				sp := u16(0)
				if kn > 0 && !kernel.utf8_valid(kdat_b[u64(klo):][:kn]) {
					if !lax_utf8 {
						return fault_at(rb.body_offset, .Invalid_Utf8)
					}
					sp = tape.SPELLING_DECODE | tape.SPELLING_LAX
				}
				ktok = {lo = u64(klo), n = kn, kind = .String, role = .Key, spelling = sp}
			}
			h := key_hash(kdat_b, ktok)
			slot := h & mask
			for {
				sl := tab[slot]
				if sl.idx == 0 {
					if _, aerr := append(&seen, ktok); aerr != nil { return aerr }
					tab[slot] = {hash = h, idx = u32(len(seen))}
					break
				}
				if sl.hash == h && same_text(kdat_b, seen[sl.idx - 1], kdat_b, ktok) {
					return fault_at(rb.body_offset, .Duplicate_Column)
				}
				slot = (slot + 1) & mask
			}
		}
	}
	return nil
}

// Validates prepared column buffers (validity bitmap length, null_count consistency, fixed-width length,
// and monotonic in-bounds offsets on ALL rows including null rows) for parity with `validate`.
@(private, require_results)
validate_prepared_field :: proc "contextless" (
	backing: []u8,
	fld: ^Field,
	bd: ^Batch_Data,
	node_lo, buf_lo: int,
) -> tape.Error {
	if node_lo < 0 || node_lo >= len(bd.nodes) {
		return fault_at(0, .Bad_Batch)
	}
	fn := bd.nodes[node_lo]
	if fn.length < 0 || fn.null_count < 0 || fn.null_count > fn.length || fn.length > i64(max(int)) {
		return fault_at(0, .Bad_Batch)
	}
	need_bitmap := u64(fn.length / 8 + (1 if (fn.length & 7) != 0 else 0))

	#partial switch fld.kind {
	case .Null:
		return nil
	case .Bool:
		vspan := bd.bufs[buf_lo]
		if (fn.null_count > 0 && vspan.n == 0) || (vspan.n > 0 && vspan.n < need_bitmap) {
			return fault_at(vspan.lo, .Bad_Batch)
		}
		dspan := bd.bufs[buf_lo + 1]
		if dspan.n < need_bitmap {
			return fault_at(dspan.lo, .Bad_Batch)
		}
		return nil
	case .Int, .Floating_Point, .Date, .Time, .Timestamp, .Decimal, .Fixed_Size_Bin:
		vspan := bd.bufs[buf_lo]
		if (fn.null_count > 0 && vspan.n == 0) || (vspan.n > 0 && vspan.n < need_bitmap) {
			return fault_at(vspan.lo, .Bad_Batch)
		}
		w := fixed_byte_width(fld)
		if w < 0 || (w > 0 && u64(fn.length) > max(u64) / u64(w)) {
			return fault_at(vspan.lo, .Bad_Batch)
		}
		dspan := bd.bufs[buf_lo + 1]
		if dspan.n < u64(fn.length) * u64(w) {
			return fault_at(dspan.lo, .Bad_Batch)
		}
		return nil
	case .Utf8, .Binary:
		vspan := bd.bufs[buf_lo]
		if (fn.null_count > 0 && vspan.n == 0) || (vspan.n > 0 && vspan.n < need_bitmap) {
			return fault_at(vspan.lo, .Bad_Batch)
		}
		ospan := bd.bufs[buf_lo + 1]
		dspan := bd.bufs[buf_lo + 2]
		if fn.length > 0 {
			if u64(fn.length) > max(u64) / 4 - 1 || ospan.n < (u64(fn.length) + 1) * 4 {
				return fault_at(ospan.lo, .Bad_Offsets)
			}
			prev := i32(0)
			#no_bounds_check for r in 0 ..< int(fn.length) {
				lo := i32(intrinsics.unaligned_load((^i32le)(raw_data(backing)[ospan.lo + u64(r) * 4:])))
				hi := i32(intrinsics.unaligned_load((^i32le)(raw_data(backing)[ospan.lo + u64(r + 1) * 4:])))
				if lo < prev || hi < lo || u64(hi) > dspan.n {
					return fault_at(ospan.lo, .Bad_Offsets)
				}
				prev = hi
			}
		}
		return nil
	case .Large_Utf8, .Large_Binary:
		vspan := bd.bufs[buf_lo]
		if (fn.null_count > 0 && vspan.n == 0) || (vspan.n > 0 && vspan.n < need_bitmap) {
			return fault_at(vspan.lo, .Bad_Batch)
		}
		ospan := bd.bufs[buf_lo + 1]
		dspan := bd.bufs[buf_lo + 2]
		if fn.length > 0 {
			if u64(fn.length) > max(u64) / 8 - 1 || ospan.n < (u64(fn.length) + 1) * 8 {
				return fault_at(ospan.lo, .Bad_Offsets)
			}
			prev := i64(0)
			#no_bounds_check for r in 0 ..< int(fn.length) {
				lo := i64(intrinsics.unaligned_load((^i64le)(raw_data(backing)[ospan.lo + u64(r) * 8:])))
				hi := i64(intrinsics.unaligned_load((^i64le)(raw_data(backing)[ospan.lo + u64(r + 1) * 8:])))
				if lo < prev || hi < lo || u64(hi) > dspan.n || u64(hi - lo) > u64(max(u32)) {
					return fault_at(ospan.lo, .Bad_Offsets)
				}
				prev = hi
			}
		}
		return nil
	case .List, .Map:
		vspan := bd.bufs[buf_lo]
		if (fn.null_count > 0 && vspan.n == 0) || (vspan.n > 0 && vspan.n < need_bitmap) {
			return fault_at(vspan.lo, .Bad_Batch)
		}
		if len(fld.children) != 1 || node_lo + 1 >= len(bd.nodes) {
			return fault_at(vspan.lo, .Bad_Batch)
		}
		ospan := bd.bufs[buf_lo + 1]
		child_len := bd.nodes[node_lo + 1].length
		if fn.length > 0 {
			if u64(fn.length) > max(u64) / 4 - 1 || ospan.n < (u64(fn.length) + 1) * 4 {
				return fault_at(ospan.lo, .Bad_Offsets)
			}
			prev := i32(0)
			#no_bounds_check for r in 0 ..< int(fn.length) {
				lo := i32(intrinsics.unaligned_load((^i32le)(raw_data(backing)[ospan.lo + u64(r) * 4:])))
				hi := i32(intrinsics.unaligned_load((^i32le)(raw_data(backing)[ospan.lo + u64(r + 1) * 4:])))
				if lo < prev || hi < lo || i64(hi) > child_len {
					return fault_at(ospan.lo, .Bad_Offsets)
				}
				prev = hi
			}
		}
		return validate_prepared_field(backing, &fld.children[0], bd, node_lo + 1, buf_lo + 2)
	case .Large_List:
		vspan := bd.bufs[buf_lo]
		if (fn.null_count > 0 && vspan.n == 0) || (vspan.n > 0 && vspan.n < need_bitmap) {
			return fault_at(vspan.lo, .Bad_Batch)
		}
		if len(fld.children) != 1 || node_lo + 1 >= len(bd.nodes) {
			return fault_at(vspan.lo, .Bad_Batch)
		}
		ospan := bd.bufs[buf_lo + 1]
		child_len := bd.nodes[node_lo + 1].length
		if fn.length > 0 {
			if u64(fn.length) > max(u64) / 8 - 1 || ospan.n < (u64(fn.length) + 1) * 8 {
				return fault_at(ospan.lo, .Bad_Offsets)
			}
			prev := i64(0)
			#no_bounds_check for r in 0 ..< int(fn.length) {
				lo := i64(intrinsics.unaligned_load((^i64le)(raw_data(backing)[ospan.lo + u64(r) * 8:])))
				hi := i64(intrinsics.unaligned_load((^i64le)(raw_data(backing)[ospan.lo + u64(r + 1) * 8:])))
				if lo < prev || hi < lo || hi > child_len || u64(hi - lo) > u64(max(u32)) {
					return fault_at(ospan.lo, .Bad_Offsets)
				}
				prev = hi
			}
		}
		return validate_prepared_field(backing, &fld.children[0], bd, node_lo + 1, buf_lo + 2)
	case .Fixed_Size_List:
		vspan := bd.bufs[buf_lo]
		if (fn.null_count > 0 && vspan.n == 0) || (vspan.n > 0 && vspan.n < need_bitmap) {
			return fault_at(vspan.lo, .Bad_Batch)
		}
		if len(fld.children) != 1 || node_lo + 1 >= len(bd.nodes) || fld.bit_width < 0 {
			return fault_at(vspan.lo, .Bad_Batch)
		}
		lsz := i64(fld.bit_width)
		if lsz > 0 && (fn.length > max(i64) / lsz || fn.length * lsz > bd.nodes[node_lo + 1].length) {
			return fault_at(vspan.lo, .Bad_Batch)
		}
		return validate_prepared_field(backing, &fld.children[0], bd, node_lo + 1, buf_lo + 1)
	case .Struct:
		vspan := bd.bufs[buf_lo]
		if (fn.null_count > 0 && vspan.n == 0) || (vspan.n > 0 && vspan.n < need_bitmap) {
			return fault_at(vspan.lo, .Bad_Batch)
		}
		c_ni := node_lo + 1
		c_bi := buf_lo + 1
		for &cf in fld.children {
			validate_prepared_field(backing, &cf, bd, c_ni, c_bi) or_return
			cn, cb := field_layout_counts(&cf)
			c_ni += cn
			c_bi += cb
		}
		return nil
	case:
		return fault_at(0, .Unsupported_Type)
	}
}

@(private, require_results)
fixed_byte_width :: proc "contextless" (f: ^Field) -> int {
	#partial switch f.kind {
	case .Int:
		return int(f.bit_width / 8)
	case .Floating_Point:
		switch f.precision {
		case .Half:   return 2
		case .Single: return 4
		case .Double: return 8
		}
	case .Date:
		return 4 if f.date_unit == .Day else 8
	case .Time:
		return 4 if f.bit_width <= 32 else 8
	case .Timestamp:
		return 8
	case .Decimal:
		return int(f.bit_width / 8) if f.bit_width > 0 else 16
	case .Fixed_Size_Bin:
		return int(f.bit_width)
	}
	return 0
}

@(private, require_results)
number_spelling_for :: proc "contextless" (f: ^Field) -> u16 {
	#partial switch f.kind {
	case .Int:
		if f.is_signed {
			switch f.bit_width {
			case 8:  return NUM_I8
			case 16: return NUM_I16
			case 32: return NUM_I32
			case 64: return NUM_I64
			}
		} else {
			switch f.bit_width {
			case 8:  return NUM_U8
			case 16: return NUM_U16
			case 32: return NUM_U32
			case 64: return NUM_U64
			}
		}
	case .Floating_Point:
		switch f.precision {
		case .Half:   return NUM_F16
		case .Single: return NUM_F32
		case .Double: return NUM_F64
		}
	}
	return NUM_I64
}

@(private, require_results)
bit_is_valid :: #force_inline proc "contextless" (backing: []u8, span: Buf_Span, idx: int) -> bool #no_bounds_check {
	if span.n == 0 {
		return true
	}
	byte_idx := u64(idx >> 3)
	if byte_idx >= span.n {
		return false
	}
	b := backing[span.lo + byte_idx]
	return (b >> uint(idx & 7)) & 1 != 0
}

@(private, require_results)
bit_is_valid_slice :: #force_inline proc "contextless" (val_b: []u8, idx: int) -> bool #no_bounds_check {
	if len(val_b) == 0 {
		return true
	}
	byte_idx := idx >> 3
	if byte_idx >= len(val_b) {
		return false
	}
	return (val_b[byte_idx] >> uint(idx & 7)) & 1 != 0
}

@(private, require_results)
time_unit_div :: #force_inline proc "contextless" (unit: Time_Unit) -> (div: i64, fdig: int) {
	switch unit {
	case .Second:      return 1, 0
	case .Millisecond: return 1_000, 3
	case .Microsecond: return 1_000_000, 6
	case .Nanosecond:  return 1_000_000_000, 9
	}
	return 1, 0
}

// ============================================================================
// Buffer Materialization (zero-copy uncompressed; owned slab for LZ4/ZSTD/formatted)
// ============================================================================

@(private, require_results)
prepare_batches :: proc(
	src: []u8,
	info: ^File_Info,
	col_offs: []Col_Offsets,
	keep_cols: []bool, // nil means all columns
	batch_lo, batch_hi: int,
	budget: tape.Budget,
	allocator: runtime.Allocator,
	stats: ^Scan_Stats = nil,
) -> (out_backing: []u8, out_owns_src: bool, out_bdata: []Batch_Data, out_name_spans: []Buf_Span, err: tape.Error) {
	need_slab := info.schema.has_formatted
	if !need_slab {
		for bi in batch_lo ..< batch_hi {
			if info.batches[bi].compression != .None {
				need_slab = true
				break
			}
		}
	}
	max_decomp := effective_decomp_limit(budget)

	bcount := batch_hi - batch_lo
	bdata, aerr := make([]Batch_Data, bcount, allocator)
	if aerr != nil {
		return nil, false, nil, nil, aerr
	}

	owns_src := false
	name_spans: []Buf_Span
	slab: [dynamic]u8
	slab.allocator = allocator
	if need_slab {
		owns_src = true
		total_nodes := 0
		for &fld in info.schema.fields {
			cn, _ := field_layout_counts(&fld)
			total_nodes += cn
		}
		ns, nerr := make([]Buf_Span, total_nodes, allocator)
		if nerr != nil {
			delete(bdata, allocator)
			return nil, false, nil, nil, nerr
		}
		name_spans = ns
		ni := 0
		if cerr := copy_all_names(info.schema.fields, &slab, name_spans, &ni); cerr != nil {
			delete(slab)
			delete(name_spans, allocator)
			delete(bdata, allocator)
			return nil, false, nil, nil, cerr
		}
	}

	defer if err != nil {
		for bd in bdata {
			delete(bd.bufs, allocator)
		}
		delete(bdata, allocator)
		delete(name_spans, allocator)
		if owns_src {
			delete(slab)
		}
	}

	tmp := make([dynamic]u8, allocator)
	defer delete(tmp)
	zdec: zstd.Decoder
	defer zstd.decoder_destroy(&zdec)

	for bi in batch_lo ..< batch_hi {
		rb := &info.batches[bi]
		dst := &bdata[bi - batch_lo]
		dst.length = rb.length
		dst.nodes = rb.nodes
		bufs, berr := make([]Buf_Span, len(rb.buffers), allocator)
		if berr != nil {
			return nil, false, nil, nil, berr
		}
		dst.bufs = bufs

		for ci in 0 ..< len(info.schema.fields) {
			if keep_cols != nil && !keep_cols[ci] {
				continue
			}
			co := col_offs[ci]
			for k in co.buf_lo ..< co.buf_lo + co.buf_n {
				bdesc := rb.buffers[k]
				if bdesc.length == 0 {
					continue
				}
				if stats != nil {
					stats.bytes_touched += u64(bdesc.length)
				}
				if rb.compression == .None && !need_slab {
					dst.bufs[k] = {lo = rb.body_offset + u64(bdesc.offset), n = u64(bdesc.length)}
				} else {
					raw := load_buffer_raw(src, rb, k, &tmp, max_decomp, allocator, &zdec) or_return
					if budget.memory > 0 && u64(len(slab)) + u64(len(raw)) > budget.memory {
						return nil, false, nil, nil, tape.Exceeded{at = rb.body_offset, kind = .Memory}
					}
					lo := u64(len(slab))
					if len(raw) > 0 {
						if _, serr := append(&slab, ..raw); serr != nil {
							return nil, false, nil, nil, serr
						}
					}
					dst.bufs[k] = {lo = lo, n = u64(len(raw))}
				}
			}
		}
	}

	cur_backing := slab[:] if need_slab else src
	for bi in 0 ..< len(bdata) {
		bd := &bdata[bi]
		for &fld, ci in info.schema.fields {
			if keep_cols != nil && !keep_cols[ci] { continue }
			validate_prepared_field(cur_backing, &fld, bd, col_offs[ci].node_lo, col_offs[ci].buf_lo) or_return
		}
	}

	backing: []u8
	if need_slab {
		if info.schema.has_formatted {
			// Materialize formatted temporal/decimal text spans directly in `slab` for every kept batch/column.
			for bi in 0 ..< len(bdata) {
				bd := &bdata[bi]
				for &fld, ci in info.schema.fields {
					if keep_cols != nil && !keep_cols[ci] { continue }
					if !field_needs_format(&fld) { continue }
					format_field_into_slab(&slab, &fld, bd, col_offs[ci].node_lo, col_offs[ci].buf_lo, budget) or_return
				}
			}
		}
		slab_len := len(slab)
		exact, eerr := tape.alloc_exact(max(slab_len, 1), 8, allocator)
		if eerr != nil {
			return nil, false, nil, nil, eerr
		}
		if slab_len > 0 {
			copy(exact, slab[:])
		}
		delete(slab)
		backing = exact[:slab_len]
	} else {
		backing = src
	}
	return backing, owns_src, bdata, name_spans, nil
}

// Formats temporal/decimal buffers in-place into Arrow Utf8-style `(offsets, text)` buffers inside `slab`,
// replacing `bd.bufs[buf_lo + 1]` so `scalar_node_for_cell` reads formatted strings/decimals in O(1) without allocating!
@(private, require_results)
format_field_into_slab :: proc(
	slab: ^[dynamic]u8,
	fld: ^Field,
	bd: ^Batch_Data,
	node_lo, buf_lo: int,
	budget: tape.Budget,
) -> tape.Error {
	#partial switch fld.kind {
	case .Date, .Time, .Timestamp, .Decimal:
		fn := bd.nodes[node_lo]
		w := u64(fixed_byte_width(fld))
		vspan := bd.bufs[buf_lo + 1]
		if fn.length < 0 || w == 0 || fn.length > max(i64) / max(i64(w), 4) - 1 || u64(fn.length) > vspan.n / w || u64(fn.length) > u64(max(int)) {
			return fault_at(vspan.lo, .Bad_Batch)
		}
		n := int(fn.length)
		// Layout appended to `slab`: `(n + 1) * u32le` offsets followed by concatenated formatted text bytes.
		offs_lo := u64(len(slab^))
		offs_bytes_u64 := u64(n + 1) * 4
		if offs_bytes_u64 > u64(max(int)) - u64(len(slab^)) {
			return tape.Exceeded{at = 0, kind = .Memory}
		}
		offs_bytes := int(offs_bytes_u64)
		if budget.memory > 0 && (offs_bytes_u64 > budget.memory || u64(len(slab^)) > budget.memory - offs_bytes_u64) {
			return tape.Exceeded{at = 0, kind = .Memory}
		}
		if rerr := resize(slab, len(slab^) + offs_bytes); rerr != nil {
			return rerr
		}
		text_start := u64(len(slab^))
		tmp_buf: [256]u8
		for r in 0 ..< n {
			cur_rel_u64 := u64(len(slab^)) - text_start
			if cur_rel_u64 > u64(max(u32)) {
				return tape.Exceeded{at = 0, kind = .Memory}
			}
			intrinsics.unaligned_store((^u32le)(raw_data(slab^)[offs_lo + u64(r) * 4:]), u32le(cur_rel_u64))
			if !bit_is_valid(slab^[:], bd.bufs[buf_lo], r) {
				continue
			}
			cell_off := vspan.lo + u64(r) * w
			fl := 0
			fok := false
			#partial switch fld.kind {
			case .Date:
				if fld.date_unit == .Day {
					days := i64(i32(intrinsics.unaligned_load((^i32le)(raw_data(slab^)[cell_off:]))))
					fl, fok = spell.format_date_days(days, tmp_buf[:])
				} else {
					ms := i64(intrinsics.unaligned_load((^i64le)(raw_data(slab^)[cell_off:])))
					days := ms / 86_400_000
					if ms % 86_400_000 < 0 { days -= 1 }
					fl, fok = spell.format_date_days(days, tmp_buf[:])
				}
			case .Time:
				tval: i64
				if fld.bit_width <= 32 {
					tval = i64(i32(intrinsics.unaligned_load((^i32le)(raw_data(slab^)[cell_off:]))))
				} else {
					tval = i64(intrinsics.unaligned_load((^i64le)(raw_data(slab^)[cell_off:])))
				}
				div, fdig := time_unit_div(fld.time_unit)
				fl, fok = spell.format_time_of_day(tval, div, fdig, false, tmp_buf[:])
			case .Timestamp:
				ts := i64(intrinsics.unaligned_load((^i64le)(raw_data(slab^)[cell_off:])))
				div, fdig := time_unit_div(fld.time_unit)
				fl, fok = spell.format_timestamp(ts, div, fdig, len(fld.timezone) > 0, tmp_buf[:])
			case .Decimal:
				if fld.bit_width == 128 {
					fl, fok = spell.format_decimal128_le(slab^[cell_off:][:16], fld.dec_scale, tmp_buf[:])
				} else {
					fl, fok = spell.format_decimal256_le(slab^[cell_off:][:32], fld.dec_scale, tmp_buf[:])
				}
			}
			if !fok {
				return fault_at(vspan.lo, .Bad_Batch)
			}
			if budget.memory > 0 && u64(len(slab^)) + u64(fl) > budget.memory {
				return tape.Exceeded{at = 0, kind = .Memory}
			}
			if fl > 0 {
				if _, aerr := append(slab, ..tmp_buf[:fl]); aerr != nil {
					return aerr
				}
			}
		}
		end_rel_u64 := u64(len(slab^)) - text_start
		if end_rel_u64 > u64(max(u32)) {
			return tape.Exceeded{at = 0, kind = .Memory}
		}
		intrinsics.unaligned_store((^u32le)(raw_data(slab^)[offs_lo + u64(n) * 4:]), u32le(end_rel_u64))
		// Store formatted table span (`offs_lo` .. end of text) in `bd.bufs[buf_lo + 1]`.
		bd.bufs[buf_lo + 1] = {lo = offs_lo, n = u64(len(slab^)) - offs_lo}
		return nil
	case .List, .Large_List, .Map:
		if len(fld.children) == 1 {
			return format_field_into_slab(slab, &fld.children[0], bd, node_lo + 1, buf_lo + 2, budget)
		}
	case .Fixed_Size_List:
		if len(fld.children) == 1 {
			return format_field_into_slab(slab, &fld.children[0], bd, node_lo + 1, buf_lo + 1, budget)
		}
	case .Struct:
		c_ni := node_lo + 1
		c_bi := buf_lo + 1
		for &cf in fld.children {
			if field_needs_format(&cf) {
				format_field_into_slab(slab, &cf, bd, c_ni, c_bi, budget) or_return
			}
			cn, cb := field_layout_counts(&cf)
			c_ni += cn
			c_bi += cb
		}
	}
	return nil
}

// Copies every field name in preorder into `slab` and records its `(lo, n)` span in `out_spans[ni]`
// without mutating `fields`.
@(private, require_results)
copy_all_names :: proc(fields: []Field, slab: ^[dynamic]u8, out_spans: []Buf_Span, ni: ^int) -> runtime.Allocator_Error {
	for &f in fields {
		lo := u64(len(slab^))
		append(slab, ..transmute([]u8)f.name) or_return
		out_spans[ni^] = {lo = lo, n = u64(len(f.name))}
		ni^ += 1
		if len(f.children) > 0 {
			copy_all_names(f.children, slab, out_spans, ni) or_return
		}
	}
	return nil
}

@(private, require_results)
field_name_span :: #force_inline proc "contextless" (fld: ^Field, name_spans: []Buf_Span, node_lo: int) -> (lo: u64, n: u32) {
	if name_spans != nil {
		return name_spans[node_lo].lo, u32(name_spans[node_lo].n)
	}
	return fld.name_lo, fld.name_n
}

// ============================================================================
// Scalar / Nested Tape Node Emission
// ============================================================================

@(private, require_results)
scalar_node_for_cell :: #force_inline proc "contextless" (
	backing: []u8,
	fld: ^Field,
	bd: ^Batch_Data,
	node_lo: int,
	buf_lo: int,
	row: int,
	lax_utf8: bool,
) -> (node: tape.Node, tolerated: bool, err: tape.Error) #no_bounds_check {
	if row < 0 {
		return {}, false, fault_at(0, .Bad_Batch)
	}
	#partial switch fld.kind {
	case .Null:
		return {kind = .Null, role = .Value}, false, nil
	case .Bool:
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			return {kind = .Null, role = .Value}, false, nil
		}
		vspan := bd.bufs[buf_lo + 1]
		if u64(row >> 3) >= vspan.n {
			return {}, false, fault_at(vspan.lo, .Bad_Batch)
		}
		bit := (backing[vspan.lo + u64(row >> 3)] >> uint(row & 7)) & 1 != 0
		return {lo = vspan.lo + u64(row >> 3), kind = .True if bit else .False, role = .Value}, false, nil
	case .Int, .Floating_Point:
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			return {kind = .Null, role = .Value}, false, nil
		}
		w := u64(fixed_byte_width(fld))
		vspan := bd.bufs[buf_lo + 1]
		if w == 0 || u64(row) >= vspan.n / w {
			return {}, false, fault_at(vspan.lo, .Bad_Batch)
		}
		off := u64(row) * w
		return {lo = vspan.lo + off, n = u32(w), kind = .Number, role = .Value, spelling = number_spelling_for(fld)}, false, nil
	case .Date, .Time, .Timestamp, .Decimal:
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			return {kind = .Null, role = .Value}, false, nil
		}
		// Pre-formatted in `format_field_into_slab`: `fspan.lo` holds `(n+1)*u32le` offsets followed by text.
		fspan := bd.bufs[buf_lo + 1]
		n_i64 := bd.nodes[node_lo].length
		if n_i64 < 0 || i64(row) >= n_i64 || u64(n_i64) > max(u64) / 4 - 1 {
			return {}, false, fault_at(fspan.lo, .Bad_Batch)
		}
		offs_bytes := (u64(n_i64) + 1) * 4
		if offs_bytes > fspan.n {
			return {}, false, fault_at(fspan.lo, .Bad_Batch)
		}
		lo := u32(intrinsics.unaligned_load((^u32le)(raw_data(backing)[fspan.lo + u64(row) * 4:])))
		hi := u32(intrinsics.unaligned_load((^u32le)(raw_data(backing)[fspan.lo + (u64(row) + 1) * 4:])))
		text_base := fspan.lo + offs_bytes
		if hi < lo || u64(hi) > fspan.n - offs_bytes {
			return {}, false, fault_at(fspan.lo, .Bad_Offsets)
		}
		if fld.kind == .Decimal {
			return {lo = text_base + u64(lo), n = hi - lo, kind = .Number, role = .Value, spelling = NUM_TEXT}, false, nil
		}
		return {lo = text_base + u64(lo), n = hi - lo, kind = .String, role = .Value}, false, nil
	case .Fixed_Size_Bin:
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			return {kind = .Null, role = .Value}, false, nil
		}
		w := u64(fixed_byte_width(fld))
		vspan := bd.bufs[buf_lo + 1]
		if w > 0 && u64(row) >= vspan.n / w {
			return {}, false, fault_at(vspan.lo, .Bad_Batch)
		}
		off := u64(row) * w
		return {lo = vspan.lo + off, n = u32(w), kind = .Bytes, role = .Value}, false, nil
	case .Utf8, .Binary:
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			return {kind = .Null, role = .Value}, false, nil
		}
		ospan := bd.bufs[buf_lo + 1]
		dspan := bd.bufs[buf_lo + 2]
		if ospan.n < 8 || u64(row) > (ospan.n - 8) / 4 {
			return {}, false, fault_at(ospan.lo, .Bad_Offsets)
		}
		lo := i32(intrinsics.unaligned_load((^i32le)(raw_data(backing)[ospan.lo + u64(row) * 4:])))
		hi := i32(intrinsics.unaligned_load((^i32le)(raw_data(backing)[ospan.lo + (u64(row) + 1) * 4:])))
		if lo < 0 || hi < lo || u64(hi) > dspan.n {
			return {}, false, fault_at(ospan.lo, .Bad_Offsets)
		}
		n := u32(hi - lo)
		if fld.kind == .Binary {
			return {lo = dspan.lo + u64(lo), n = n, kind = .Bytes, role = .Value}, false, nil
		}
		sp := u16(0)
		if n > 0 && !kernel.utf8_valid(backing[dspan.lo + u64(lo):][:n]) {
			if !lax_utf8 {
				return {}, false, fault_at(dspan.lo + u64(lo), .Invalid_Utf8)
			}
			sp = tape.SPELLING_DECODE | tape.SPELLING_LAX
			tolerated = true
		}
		return {lo = dspan.lo + u64(lo), n = n, kind = .String, role = .Value, spelling = sp}, tolerated, nil
	case .Large_Utf8, .Large_Binary:
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			return {kind = .Null, role = .Value}, false, nil
		}
		ospan := bd.bufs[buf_lo + 1]
		dspan := bd.bufs[buf_lo + 2]
		if ospan.n < 16 || u64(row) > (ospan.n - 16) / 8 {
			return {}, false, fault_at(ospan.lo, .Bad_Offsets)
		}
		lo := i64(intrinsics.unaligned_load((^i64le)(raw_data(backing)[ospan.lo + u64(row) * 8:])))
		hi := i64(intrinsics.unaligned_load((^i64le)(raw_data(backing)[ospan.lo + (u64(row) + 1) * 8:])))
		if lo < 0 || hi < lo || u64(hi) > dspan.n || u64(hi - lo) > u64(max(u32)) {
			return {}, false, fault_at(ospan.lo, .Bad_Offsets)
		}
		n := u32(hi - lo)
		if fld.kind == .Large_Binary {
			return {lo = dspan.lo + u64(lo), n = n, kind = .Bytes, role = .Value}, false, nil
		}
		sp := u16(0)
		if n > 0 && !kernel.utf8_valid(backing[dspan.lo + u64(lo):][:n]) {
			if !lax_utf8 {
				return {}, false, fault_at(dspan.lo + u64(lo), .Invalid_Utf8)
			}
			sp = tape.SPELLING_DECODE | tape.SPELLING_LAX
			tolerated = true
		}
		return {lo = dspan.lo + u64(lo), n = n, kind = .String, role = .Value, spelling = sp}, tolerated, nil
	case:
		return {}, false, fault_at(0, .Unsupported_Type)
	}
}

@(private, require_results)
emit_value_nodes :: proc(
	nodes: ^[dynamic]tape.Node,
	counts: ^[dynamic]tape.Child_Count,
	backing: []u8,
	name_spans: []Buf_Span,
	fld: ^Field,
	bd: ^Batch_Data,
	node_lo, buf_lo: int,
	row: int,
	lax_utf8: bool,
	tolerated: ^bool,
	max_nodes: u64,
	depth: u64,
	max_depth: u64,
	steps: ^u64,
	max_steps: u64,
) -> tape.Error {
	if u64(len(nodes^)) >= max_nodes {
		return tape.Exceeded{at = 0, kind = .Nodes}
	}
	if depth > max_depth {
		return tape.Exceeded{at = 0, kind = .Depth}
	}
	if max_steps > 0 {
		steps^ += 1
		if steps^ > max_steps {
			return tape.Exceeded{at = 0, kind = .Steps}
		}
	}
	#partial switch fld.kind {
	case .List:
		if row < 0 { return fault_at(0, .Bad_Batch) }
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			if _, aerr := append(nodes, tape.Node{kind = .Null, role = .Value}); aerr != nil { return aerr }
			return nil
		}
		ospan := bd.bufs[buf_lo + 1]
		if ospan.n < 8 || u64(row) > (ospan.n - 8) / 4 {
			return fault_at(ospan.lo, .Bad_Offsets)
		}
		lo := i32(intrinsics.unaligned_load((^i32le)(raw_data(backing)[ospan.lo + u64(row) * 4:])))
		hi := i32(intrinsics.unaligned_load((^i32le)(raw_data(backing)[ospan.lo + (u64(row) + 1) * 4:])))
		if lo < 0 || hi < lo || len(fld.children) != 1 || i64(hi) > bd.nodes[node_lo + 1].length {
			return fault_at(ospan.lo, .Bad_Offsets)
		}
		arr_idx := len(nodes^)
		elem_n := u32(hi - lo)
		sp := u16(min(elem_n, u32(tape.MAX_CHILDREN)))
		if _, aerr := append(nodes, tape.Node{kind = .Array, role = .Value, spelling = sp}); aerr != nil { return aerr }
		if elem_n >= u32(tape.MAX_CHILDREN) {
			if _, aerr := append(counts, tape.Child_Count{node = tape.Node_Index(arr_idx), count = elem_n}); aerr != nil { return aerr }
		}
		for ei := int(lo); ei < int(hi); ei += 1 {
			emit_value_nodes(nodes, counts, backing, name_spans, &fld.children[0], bd, node_lo + 1, buf_lo + 2, ei, lax_utf8, tolerated, max_nodes, depth + 1, max_depth, steps, max_steps) or_return
		}
		nodes[arr_idx].n = u32(len(nodes^) - arr_idx)
		return nil
	case .Large_List:
		if row < 0 { return fault_at(0, .Bad_Batch) }
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			if _, aerr := append(nodes, tape.Node{kind = .Null, role = .Value}); aerr != nil { return aerr }
			return nil
		}
		ospan := bd.bufs[buf_lo + 1]
		if ospan.n < 16 || u64(row) > (ospan.n - 16) / 8 {
			return fault_at(ospan.lo, .Bad_Offsets)
		}
		lo := i64(intrinsics.unaligned_load((^i64le)(raw_data(backing)[ospan.lo + u64(row) * 8:])))
		hi := i64(intrinsics.unaligned_load((^i64le)(raw_data(backing)[ospan.lo + (u64(row) + 1) * 8:])))
		if lo < 0 || hi < lo || len(fld.children) != 1 || hi > bd.nodes[node_lo + 1].length || u64(hi - lo) > u64(max(u32)) || hi > i64(max(int)) {
			return fault_at(ospan.lo, .Bad_Offsets)
		}
		arr_idx := len(nodes^)
		elem_n := u32(hi - lo)
		sp := u16(min(elem_n, u32(tape.MAX_CHILDREN)))
		if _, aerr := append(nodes, tape.Node{kind = .Array, role = .Value, spelling = sp}); aerr != nil { return aerr }
		if elem_n >= u32(tape.MAX_CHILDREN) {
			if _, aerr := append(counts, tape.Child_Count{node = tape.Node_Index(arr_idx), count = elem_n}); aerr != nil { return aerr }
		}
		for ei := int(lo); ei < int(hi); ei += 1 {
			emit_value_nodes(nodes, counts, backing, name_spans, &fld.children[0], bd, node_lo + 1, buf_lo + 2, ei, lax_utf8, tolerated, max_nodes, depth + 1, max_depth, steps, max_steps) or_return
		}
		nodes[arr_idx].n = u32(len(nodes^) - arr_idx)
		return nil
	case .Fixed_Size_List:
		if row < 0 { return fault_at(0, .Bad_Batch) }
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			if _, aerr := append(nodes, tape.Node{kind = .Null, role = .Value}); aerr != nil { return aerr }
			return nil
		}
		lsz := i64(fld.bit_width)
		if lsz < 0 || len(fld.children) != 1 || (lsz > 0 && (i64(row) >= max(i64) / lsz || (i64(row) + 1) * lsz > bd.nodes[node_lo + 1].length || (i64(row) + 1) * lsz > i64(max(int)))) {
			return fault_at(0, .Bad_Batch)
		}
		arr_idx := len(nodes^)
		sp := u16(min(u32(lsz), u32(tape.MAX_CHILDREN)))
		if _, aerr := append(nodes, tape.Node{kind = .Array, role = .Value, spelling = sp}); aerr != nil { return aerr }
		if u32(lsz) >= u32(tape.MAX_CHILDREN) {
			if _, aerr := append(counts, tape.Child_Count{node = tape.Node_Index(arr_idx), count = u32(lsz)}); aerr != nil { return aerr }
		}
		base := int(i64(row) * lsz)
		end_i := int((i64(row) + 1) * lsz)
		for ei in base ..< end_i {
			emit_value_nodes(nodes, counts, backing, name_spans, &fld.children[0], bd, node_lo + 1, buf_lo + 1, ei, lax_utf8, tolerated, max_nodes, depth + 1, max_depth, steps, max_steps) or_return
		}
		nodes[arr_idx].n = u32(len(nodes^) - arr_idx)
		return nil
	case .Map:
		if row < 0 { return fault_at(0, .Bad_Batch) }
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			if _, aerr := append(nodes, tape.Node{kind = .Null, role = .Value}); aerr != nil { return aerr }
			return nil
		}
		ospan := bd.bufs[buf_lo + 1]
		if ospan.n < 8 || u64(row) > (ospan.n - 8) / 4 {
			return fault_at(ospan.lo, .Bad_Offsets)
		}
		lo := i32(intrinsics.unaligned_load((^i32le)(raw_data(backing)[ospan.lo + u64(row) * 4:])))
		hi := i32(intrinsics.unaligned_load((^i32le)(raw_data(backing)[ospan.lo + (u64(row) + 1) * 4:])))
		if lo < 0 || hi < lo || len(fld.children) != 1 || i64(hi) > bd.nodes[node_lo + 1].length {
			return fault_at(ospan.lo, .Bad_Offsets)
		}
		entries := &fld.children[0]
		// Arrow Map has 1 child: Struct<key, value>. Emit as JSON Object when keys are Utf8/Large_Utf8,
		// else as Array of `{key, value}` objects.
		if entries.kind == .Struct && len(entries.children) == 2 &&
		   (entries.children[0].kind == .Utf8 || entries.children[0].kind == .Large_Utf8) {
			key_fld := &entries.children[0]
			val_fld := &entries.children[1]
			k_ni := node_lo + 2
			k_bi := buf_lo + 3
			kn, kb := field_layout_counts(key_fld)
			v_ni := k_ni + kn
			v_bi := k_bi + kb

			obj_idx := len(nodes^)
			ent_n := u32(hi - lo)
			sp := u16(min(ent_n, u32(tape.MAX_CHILDREN)))
			if _, aerr := append(nodes, tape.Node{kind = .Object, role = .Value, spelling = sp}); aerr != nil { return aerr }
			if ent_n >= u32(tape.MAX_CHILDREN) {
				if _, aerr := append(counts, tape.Child_Count{node = tape.Node_Index(obj_idx), count = ent_n}); aerr != nil { return aerr }
			}
			for ei := int(lo); ei < int(hi); ei += 1 {
				kn_node, ktol, kerr := scalar_node_for_cell(backing, key_fld, bd, k_ni, k_bi, ei, lax_utf8)
				if kerr != nil { return kerr }
				tolerated^ ||= ktol
				kn_node.role = .Key
				kn_node.kind = .String
				if u64(len(nodes^)) >= max_nodes { return tape.Exceeded{at = 0, kind = .Nodes} }
				if _, aerr := append(nodes, kn_node); aerr != nil { return aerr }
				emit_value_nodes(nodes, counts, backing, name_spans, val_fld, bd, v_ni, v_bi, ei, lax_utf8, tolerated, max_nodes, depth + 1, max_depth, steps, max_steps) or_return
			}
			nodes[obj_idx].n = u32(len(nodes^) - obj_idx)
			return nil
		}
		arr_idx := len(nodes^)
		ent_n := u32(hi - lo)
		sp := u16(min(ent_n, u32(tape.MAX_CHILDREN)))
		if _, aerr := append(nodes, tape.Node{kind = .Array, role = .Value, spelling = sp}); aerr != nil { return aerr }
		if ent_n >= u32(tape.MAX_CHILDREN) {
			if _, aerr := append(counts, tape.Child_Count{node = tape.Node_Index(arr_idx), count = ent_n}); aerr != nil { return aerr }
		}
		for ei := int(lo); ei < int(hi); ei += 1 {
			emit_value_nodes(nodes, counts, backing, name_spans, entries, bd, node_lo + 1, buf_lo + 2, ei, lax_utf8, tolerated, max_nodes, depth + 1, max_depth, steps, max_steps) or_return
		}
		nodes[arr_idx].n = u32(len(nodes^) - arr_idx)
		return nil
	case .Struct:
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			if _, aerr := append(nodes, tape.Node{kind = .Null, role = .Value}); aerr != nil { return aerr }
			return nil
		}
		obj_idx := len(nodes^)
		child_n := u32(len(fld.children))
		sp := u16(min(child_n, u32(tape.MAX_CHILDREN)))
		if _, aerr := append(nodes, tape.Node{kind = .Object, role = .Value, spelling = sp}); aerr != nil { return aerr }
		if child_n >= u32(tape.MAX_CHILDREN) {
			if _, aerr := append(counts, tape.Child_Count{node = tape.Node_Index(obj_idx), count = child_n}); aerr != nil { return aerr }
		}
		c_ni := node_lo + 1
		c_bi := buf_lo + 1
		for &cf in fld.children {
			if u64(len(nodes^)) >= max_nodes {
				return tape.Exceeded{at = 0, kind = .Nodes}
			}
			klo, kn := field_name_span(&cf, name_spans, c_ni)
			if _, aerr := append(nodes, tape.Node{lo = klo, n = kn, kind = .String, role = .Key, spelling = field_key_spelling(&cf)}); aerr != nil { return aerr }
			emit_value_nodes(nodes, counts, backing, name_spans, &cf, bd, c_ni, c_bi, row, lax_utf8, tolerated, max_nodes, depth + 1, max_depth, steps, max_steps) or_return
			cn, cb := field_layout_counts(&cf)
			c_ni += cn
			c_bi += cb
		}
		nodes[obj_idx].n = u32(len(nodes^) - obj_idx)
		return nil
	case:
		n, tol, serr := scalar_node_for_cell(backing, fld, bd, node_lo, buf_lo, row, lax_utf8)
		if serr != nil {
			return serr
		}
		tolerated^ ||= tol
		if _, aerr := append(nodes, n); aerr != nil { return aerr }
		return nil
	}
}

@(private, require_results)
make_tabular_ext :: proc(
	backing: []u8,
	schema: ^Schema,
	col_offs: []Col_Offsets,
	name_spans: []Buf_Span,
	dups: tape.Duplicates,
	nrows: int,
	allocator: runtime.Allocator,
) -> (ext: ^tape.Doc_Ext, err: runtime.Allocator_Error) {
	ncols := len(schema.fields)
	keys := make([]tape.Node, ncols, allocator) or_return
	defer delete(keys, allocator)

	for &fld, ci in schema.fields {
		klo, kn := field_name_span(&fld, name_spans, col_offs[ci].node_lo)
		keys[ci] = {lo = klo, n = kn, kind = .String, role = .Key, spelling = field_key_spelling(&fld)}
	}
	return tape.make_tabular_ext(backing, keys, dups, nrows, allocator)
}
