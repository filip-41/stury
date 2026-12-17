package arrow

import "base:intrinsics"
import "base:runtime"
import "core:compress/lz4"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"

// Apache Arrow IPC buffer decompression (None, LZ4_Frame, ZSTD), column layout helpers,
// duplicate column checks, and batch materialization.

// Per-buffer resolved byte slice inside the active backing buffer (`doc.src`).
@(private)
Buf_Span :: struct {
	lo: u64,
	n:  u64,
}

// Per-batch resolved column buffers for the subset of columns loaded.
@(private)
Batch_Data :: struct {
	length:       i64,
	body_offset:  u64,
	compression:  Compression_Codec,
	utf8_checked: bool,
	nodes:        []Field_Node,
	raw_bufs:     []Buffer_Desc, // original `rb.buffers` so faults always report true `src` offsets even when slab-backed
	bufs:         []Buf_Span,    // indexed identically to `Record_Batch_Meta.buffers`; unloaded columns stay zero
}

// Layout offsets (node index & buffer index) of each top-level column inside a `RecordBatch`.
@(private)
Col_Offsets :: struct {
	node_lo: int,
	buf_lo:  int,
	buf_n:   int,
	_pad:    int, // keep 32-byte power-of-2 stride for shift indexing in hot row loops
}

@(private, require_results)
compute_col_offsets :: proc(schema: ^Schema, allocator: runtime.Allocator) -> (offs: []Col_Offsets, err: runtime.Allocator_Error) {
	offs = alloc_slice(Col_Offsets, len(schema.fields), allocator) or_return
	ni, bi := 0, 0
	for &f, i in schema.fields {
		cn, cb := field_layout_counts(&f)
		offs[i] = {node_lo = ni, buf_lo = bi, buf_n = cb}
		ni += cn
		bi += cb
	}
	return offs, nil
}

@(private = "file", require_results)
fields_have_duplicate_name :: proc "contextless" (fields: []Field) -> (at: u64, found: bool) {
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
				if tape.lax_same_text(transmute([]u8)fi.name, ti, transmute([]u8)fj.name, tj) {
					return fi.name_lo, true
				}
			}
		}
		if cat, cf := field_subtree_has_duplicate_struct_name(fi); cf {
			return cat, true
		}
	}
	return 0, false
}

@(private = "file", require_results)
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
			if !map_is_string_keyed(f) {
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

// Loads buffer `bi` from `rb` into `scratch` when compressed or returns a slice of `src`, capping output at `max_decomp`.
@(private, require_results)
load_buffer_raw :: proc(
	src: []u8,
	rb: ^Record_Batch_Meta,
	bi: int,
	scratch: ^[dynamic]u8,
	max_decomp: u64,
	allocator: runtime.Allocator,
	zdec: ^zstd.Decoder,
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
	#partial switch rb.compression {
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
		zopts := zstd.Options{max_window_size = min(max_decomp, zstd.DEFAULT_MAX_WINDOW_SIZE)}
		if zerr := zstd.decompress_exact_with(zdec, raw[8:], int(uncomp_len), scratch, allocator, zopts); zerr != .None {
			if zerr == .Output_Limit_Exceeded || zerr == .Window_Too_Large {
				return nil, tape.Exceeded{at = raw_off, kind = .Memory}
			}
			if zerr == .Out_Of_Memory {
				return nil, runtime.Allocator_Error.Out_Of_Memory
			}
			return nil, fault_at(raw_off, .Bad_Compression)
		}
		return scratch[:], nil
	}
	return nil, fault_at(raw_off, .Unsupported_Compression)
}

@(private, require_results)
fixed_byte_width :: #force_inline proc "contextless" (f: ^Field) -> int {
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
batches_need_slab :: proc "contextless" (info: ^File_Info, batch_lo, batch_hi: int) -> bool {
	if info.schema.has_formatted {
		return true
	}
	for bi in batch_lo ..< batch_hi {
		if info.batches[bi].compression != .None {
			return true
		}
	}
	return false
}

@(private, require_results)
charge_slab_mem :: #force_inline proc "contextless" (slab_len: int, add: u64, budget: tape.Budget, shared_mem: ^u64, at: u64) -> tape.Error {
	if budget.memory == 0 {
		return nil
	}
	if shared_mem != nil {
		prev := intrinsics.atomic_add(shared_mem, add)
		if add > max(u64) - prev || prev + add > budget.memory {
			return tape.Exceeded{at = at, kind = .Memory}
		}
		return nil
	}
	if add > budget.memory || u64(slab_len) > budget.memory - add {
		return tape.Exceeded{at = at, kind = .Memory}
	}
	return nil
}

// Loads/decompresses one column's buffers into `bufs` (mapped onto `src` or appended into `slab`).
@(private, require_results)
load_column_buffers :: proc(
	src: []u8,
	rb: ^Record_Batch_Meta,
	co: Col_Offsets,
	need_slab: bool,
	slab: ^[dynamic]u8,
	tmp: ^[dynamic]u8,
	zdec: ^zstd.Decoder,
	bufs: []Buf_Span,
	budget: tape.Budget,
	max_decomp: u64,
	allocator: runtime.Allocator,
	stats: ^Scan_Stats = nil,
	shared_mem: ^u64 = nil,
) -> tape.Error {
	for k in co.buf_lo ..< co.buf_lo + co.buf_n {
		bdesc := rb.buffers[k]
		if bdesc.length == 0 {
			bufs[k] = {}
			continue
		}
		if stats != nil {
			stats.bytes_touched += u64(bdesc.length)
		}
		if rb.compression == .None && !need_slab {
			bufs[k] = {lo = rb.body_offset + u64(bdesc.offset), n = u64(bdesc.length)}
		} else {
			raw := load_buffer_raw(src, rb, k, tmp, max_decomp, allocator, zdec) or_return
			charge_slab_mem(len(slab^), u64(len(raw)), budget, shared_mem, rb.body_offset) or_return
			lo := u64(len(slab^))
			if len(raw) > 0 {
				if _, serr := append(slab, ..raw); serr != nil {
					return serr
				}
			}
			bufs[k] = {lo = lo, n = u64(len(raw))}
		}
	}
	return nil
}

// Loads/decompresses, validates, and (if needed) slab-formats columns of `rb` into `dst`.
@(private, require_results)
prepare_batch_columns :: proc(
	src: []u8,
	info: ^File_Info,
	rb: ^Record_Batch_Meta,
	col_offs: []Col_Offsets,
	keep_cols: []bool,
	need_slab: bool,
	slab: ^[dynamic]u8,
	tmp: ^[dynamic]u8,
	zdec: ^zstd.Decoder,
	dst: ^Batch_Data,
	budget: tape.Budget,
	max_decomp: u64,
	allocator: runtime.Allocator,
	stats: ^Scan_Stats = nil,
	check_utf8 := false,
	lax_utf8 := false,
	dups := tape.Duplicates.Last,
	steps: ^u64 = nil,
	shared_mem: ^u64 = nil,
) -> tape.Error {
	for &fld, ci in info.schema.fields {
		if keep_cols != nil && !keep_cols[ci] {
			continue
		}
		co := col_offs[ci]
		load_column_buffers(src, rb, co, need_slab, slab, tmp, zdec, dst.bufs, budget, max_decomp, allocator, stats, shared_mem) or_return
		cur_backing := slab[:] if need_slab else src
		validate_prepared_field(cur_backing, &fld, dst, co.node_lo, co.buf_lo, check_utf8 = check_utf8, lax_utf8 = lax_utf8, dups = dups, budget = budget, steps = steps, depth = 2, allocator = allocator) or_return
		if need_slab && field_needs_format(&fld) {
			format_field_into_slab(cur_backing, slab, &fld, dst, co.node_lo, co.buf_lo, budget, shared_mem) or_return
		}
	}
	return nil
}

// Maps one uncompressed column's buffers directly onto `src` and validates it (shared by `find` & `records_find`).
@(private, require_results)
prepare_single_column_uncompressed :: proc(
	src: []u8,
	rb: ^Record_Batch_Meta,
	fld: ^Field,
	co: Col_Offsets,
	bufs: ^[]Buf_Span,
	lax_utf8: bool,
	dups: tape.Duplicates,
	budget: tape.Budget,
	steps: ^u64,
	allocator: runtime.Allocator,
) -> (bd: Batch_Data, err: tape.Error) {
	if len(bufs^) < len(rb.buffers) {
		delete(bufs^, allocator)
		bufs^ = nil
		bufs^ = alloc_slice(Buf_Span, len(rb.buffers), allocator) or_return
	}
	for k in co.buf_lo ..< co.buf_lo + co.buf_n {
		bdesc := rb.buffers[k]
		bufs^[k] = {lo = rb.body_offset + u64(bdesc.offset), n = u64(bdesc.length)} if bdesc.length > 0 else {}
	}
	bd = Batch_Data{
		length      = rb.length,
		body_offset = rb.body_offset,
		compression = rb.compression,
		nodes       = rb.nodes,
		raw_bufs    = rb.buffers,
		bufs        = bufs^[:len(rb.buffers)],
	}
	validate_prepared_field(src, fld, &bd, co.node_lo, co.buf_lo, check_utf8 = !lax_utf8, lax_utf8 = lax_utf8, dups = dups, budget = budget, steps = steps, allocator = allocator) or_return
	bd.utf8_checked = !lax_utf8
	return bd, nil
}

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
	check_utf8 := false,
	lax_utf8 := false,
	dups := tape.Duplicates.Last,
	steps: ^u64 = nil,
) -> (out_backing: []u8, out_owns_src: bool, out_bdata: []Batch_Data, out_name_spans: []Buf_Span, err: tape.Error) {
	need_slab := batches_need_slab(info, batch_lo, batch_hi)
	max_decomp := tape.effective_decomp_limit(budget)

	bdata: []Batch_Data
	owns_src := false
	name_spans: []Buf_Span
	slab: [dynamic]u8
	slab.allocator = allocator
	defer if err != nil {
		for bd in bdata {
			delete(bd.bufs, allocator)
		}
		delete(bdata, allocator)
		delete(name_spans, allocator)
		delete(slab)
	}

	bdata = alloc_slice(Batch_Data, batch_hi - batch_lo, allocator) or_return
	if need_slab {
		owns_src = true
		total_nodes := 0
		for &fld in info.schema.fields {
			cn, _ := field_layout_counts(&fld)
			total_nodes += cn
		}
		name_spans = alloc_slice(Buf_Span, total_nodes, allocator) or_return
		ni := 0
		copy_all_names(info.schema.fields, &slab, name_spans, &ni, budget) or_return
	}

	tmp := make([dynamic]u8, allocator)
	defer delete(tmp)
	zdec: zstd.Decoder
	defer zstd.decoder_destroy(&zdec)

	for bi in batch_lo ..< batch_hi {
		rb := &info.batches[bi]
		dst := &bdata[bi - batch_lo]
		dst.length = rb.length
		dst.body_offset = rb.body_offset
		dst.compression = rb.compression
		dst.utf8_checked = check_utf8 && !lax_utf8
		dst.nodes = rb.nodes
		dst.raw_bufs = rb.buffers
		bufs, berr := alloc_slice(Buf_Span, len(rb.buffers), allocator)
		if berr != nil {
			return nil, false, nil, nil, berr
		}
		dst.bufs = bufs
		prepare_batch_columns(src, info, rb, col_offs, keep_cols, need_slab, &slab, &tmp, &zdec, dst, budget, max_decomp, allocator, stats, check_utf8, lax_utf8, dups, steps) or_return
	}

	backing: []u8
	if need_slab {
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

// Copies every field name in preorder into `slab` and records its `(lo, n)` span in `out_spans[ni]`
// without mutating `fields`.
@(private = "file", require_results)
copy_all_names :: proc(fields: []Field, slab: ^[dynamic]u8, out_spans: []Buf_Span, ni: ^int, budget: tape.Budget) -> tape.Error {
	for &f in fields {
		charge_slab_mem(len(slab^), u64(len(f.name)), budget, nil, f.name_lo) or_return
		lo := u64(len(slab^))
		if len(f.name) > 0 {
			if _, aerr := append(slab, ..transmute([]u8)f.name); aerr != nil {
				return aerr
			}
		}
		out_spans[ni^] = {lo = lo, n = u64(len(f.name))}
		ni^ += 1
		if len(f.children) > 0 {
			copy_all_names(f.children, slab, out_spans, ni, budget) or_return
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

@(private, require_results)
make_tabular_ext :: proc(
	backing: []u8,
	schema: ^Schema,
	col_offs: []Col_Offsets,
	name_spans: []Buf_Span,
	dups: tape.Duplicates,
	nrows: int,
	allocator: runtime.Allocator,
	seed: u64 = 0,
) -> (ext: ^tape.Doc_Ext, err: runtime.Allocator_Error) {
	ncols := len(schema.fields)
	keys := alloc_slice(tape.Node, ncols, allocator) or_return
	defer delete(keys, allocator)

	for &fld, ci in schema.fields {
		klo, kn := field_name_span(&fld, name_spans, col_offs[ci].node_lo)
		keys[ci] = {lo = klo, n = kn, kind = .String, role = .Key, spelling = field_key_spelling(&fld)}
	}
	return tape.make_tabular_ext(backing, keys, dups, nrows, allocator, seed = seed)
}
