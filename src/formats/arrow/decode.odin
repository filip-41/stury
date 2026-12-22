package arrow

import "base:intrinsics"
import "base:runtime"
import "core:compress"
import "core:compress/lz4"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Apache Arrow IPC buffer decompression (None, LZ4_Frame, ZSTD), column layout helpers,
// duplicate column checks, and batch materialization.

// Per-buffer resolved byte slice inside the active backing buffer (`doc.src`).
@(private)
Buf_Span :: struct {
	lo: u64,
	n:  u64,
}

// Prepared dictionary values for one `DictionaryBatch` (buffers point into the active slab).
@(private)
Prepared_Dict :: struct {
	id:         i64,
	val_fld:    Field,      // shallow copy of schema field with `has_dict = false` (non-owning)
	bd:         Batch_Data, // buffers loaded/formatted into the same backing slab
	name_spans: []Buf_Span, // child field name spans when `len(val_fld.children) > 0`
}

// Per-batch resolved column buffers for the subset of columns loaded.
@(private)
Batch_Data :: struct {
	length:       i64,
	body_offset:  u64,
	compression:  Compression_Codec,
	utf8_checked: bool,
	owns_dicts:   bool,
	nodes:        []Field_Node,
	raw_bufs:     []Buffer_Desc,   // original `rb.buffers` so faults always report true `src` offsets even when slab-backed
	bufs:         []Buf_Span,      // indexed identically to `Record_Batch_Meta.buffers`; unloaded columns stay zero
	dicts:        []Prepared_Dict, // shared prepared dictionaries (owned by the batch with `owns_dicts == true`)
	dict_backing: []u8,            // separate backing slice for `dicts` during validation (nil when dicts share `backing`)
}

@(private)
destroy_prepared_dicts :: proc(dicts: []Prepared_Dict, allocator: runtime.Allocator) {
	for pd in dicts {
		delete(pd.bd.bufs, allocator)
		delete(pd.name_spans, allocator)
	}
	delete(dicts, allocator)
}

@(private)
destroy_bdata :: proc(bdata: []Batch_Data, allocator: runtime.Allocator) {
	for bd in bdata {
		if bd.owns_dicts {
			destroy_prepared_dicts(bd.dicts, allocator)
		}
		delete(bd.bufs, allocator)
	}
	delete(bdata, allocator)
}

@(private, require_results)
find_prepared_dict :: #force_inline proc "contextless" (dicts: []Prepared_Dict, id: i64) -> (^Prepared_Dict, bool) #no_bounds_check {
	for &pd in dicts {
		if pd.id == id {
			return &pd, true
		}
	}
	return nil, false
}

@(private, require_results)
read_dict_index :: #force_inline proc "contextless" (backing: []u8, fld: ^Field, vspan: Buf_Span, row: int) -> (idx: i64, ok: bool) #no_bounds_check {
	w := u64(fld.dict_index_bits / 8)
	off := u64(row) * w
	if w == 0 || off > vspan.n || vspan.n - off < w {
		return 0, false
	}
	p := raw_data(backing)[vspan.lo + off:]
	if fld.dict_signed {
		switch fld.dict_index_bits {
		case 8:  return i64(i8(p[0])), true
		case 16: return i64(i16(intrinsics.unaligned_load((^i16le)(p)))), true
		case 32: return i64(i32(intrinsics.unaligned_load((^i32le)(p)))), true
		case 64: return i64(intrinsics.unaligned_load((^i64le)(p))), true
		}
	} else {
		switch fld.dict_index_bits {
		case 8:  return i64(p[0]), true
		case 16: return i64(u16(intrinsics.unaligned_load((^u16le)(p)))), true
		case 32: return i64(u32(intrinsics.unaligned_load((^u32le)(p)))), true
		case 64:
			u := u64(intrinsics.unaligned_load((^u64le)(p)))
			if u > u64(max(i64)) {
				return 0, false
			}
			return i64(u), true
		}
	}
	return 0, false
}

// Layout offsets (node index & buffer index) of each top-level column inside a `RecordBatch`.
@(private)
Col_Offsets :: struct {
	node_lo: int,
	buf_lo:  int,
	buf_n:   int,
	_pad:    int, // keep 32-byte stride for shift indexing in nested build loop (read.odin:244)
}

@(private, require_results)
compute_col_offsets :: proc(schema: ^Schema, allocator: runtime.Allocator) -> (offs: []Col_Offsets, err: runtime.Allocator_Error) {
	offs = tape.alloc_slice(Col_Offsets, len(schema.fields), allocator) or_return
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
fields_have_duplicate_name :: proc(
	fields: []Field,
	budget: tape.Budget,
	steps: ^u64,
	seed: u64,
	allocator: runtime.Allocator,
) -> (at: u64, found: bool, err: tape.Error) {
	if steps != nil {
		tape.step_charge(steps, budget.steps, u64(len(fields)), fields[0].name_lo if len(fields) > 0 else 0) or_return
	}
	if len(fields) < tape.SMALL_OBJECT {
		for i in 0 ..< len(fields) {
			fi := &fields[i]
			for j in 0 ..< i {
				fj := &fields[j]
				if raw_field_names_equal(fi, fj.name, fj.name_invalid_utf8) {
					return fi.name_lo, true, nil
				}
			}
			if cat, cf, cerr := field_subtree_has_duplicate_struct_name(fi, budget, steps, seed, allocator); cerr != nil || cf {
				return cat, cf, cerr
			}
		}
		return 0, false, nil
	}
	small_tab: [64]build.Dup_Slot = ---
	spill := make([dynamic]build.Dup_Slot, allocator)
	defer delete(spill)
	tab, terr := build.dup_table_init(small_tab[:], &spill, len(fields), budget.memory, fields[0].name_lo)
	if terr != nil {
		return 0, false, terr
	}
	mask := u32(len(tab) - 1)
	for i in 0 ..< len(fields) {
		fi := &fields[i]
		if u64(len(fi.name)) > u64(max(u32)) {
			return 0, false, tape.Exceeded{at = fi.name_lo, kind = .Memory}
		}
		ti := tape.Token{lo = 0, n = u32(len(fi.name)), kind = .String, spelling = field_key_spelling(fi)}
		h := tape.lax_key_hash(transmute([]u8)fi.name, ti, seed) if fi.name_invalid_utf8 else tape.text_hash(transmute([]u8)fi.name, seed)
		slot := h & mask
		for {
			sl := tab[slot]
			if sl.ref == 0 {
				tab[slot] = {hash = h, ref = tape.Node_Index(i + 1)}
				break
			}
			fj := &fields[sl.ref - 1]
			if sl.hash == h && raw_field_names_equal(fi, fj.name, fj.name_invalid_utf8) {
				return fi.name_lo, true, nil
			}
			slot = (slot + 1) & mask
		}
		if cat, cf, cerr := field_subtree_has_duplicate_struct_name(fi, budget, steps, seed, allocator); cerr != nil || cf {
			return cat, cf, cerr
		}
	}
	return 0, false, nil
}

@(private = "file", require_results)
field_subtree_has_duplicate_struct_name :: proc(
	f: ^Field,
	budget: tape.Budget,
	steps: ^u64,
	seed: u64,
	allocator: runtime.Allocator,
) -> (at: u64, found: bool, err: tape.Error) {
	#partial switch f.kind {
	case .Struct:
		return fields_have_duplicate_name(f.children, budget, steps, seed, allocator)
	case .List, .Large_List, .Fixed_Size_List:
		for &c in f.children {
			if cat, cf, cerr := field_subtree_has_duplicate_struct_name(&c, budget, steps, seed, allocator); cerr != nil || cf {
				return cat, cf, cerr
			}
		}
	case .Map:
		if len(f.children) == 1 && f.children[0].kind == .Struct && !f.children[0].has_dict && len(f.children[0].children) == 2 {
			entries := &f.children[0]
			if !map_is_string_keyed(f) {
				return fields_have_duplicate_name(entries.children, budget, steps, seed, allocator)
			}
			return field_subtree_has_duplicate_struct_name(&entries.children[1], budget, steps, seed, allocator)
		}
	}
	return 0, false, nil
}

@(private, require_results)
find_duplicate_column :: proc(
	s: ^Schema,
	budget := tape.Budget{},
	steps: ^u64 = nil,
	seed := u64(0),
	allocator := context.allocator,
) -> (at: u64, found: bool, err: tape.Error) {
	return fields_have_duplicate_name(s.fields, budget, steps, seed, allocator)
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
		inp := raw[8:]
		zctx := compress.init_context_from_slice(&inp, output = scratch)
		if derr := lz4.decompress_frame_from_context(&zctx, int(uncomp_len), allocator = allocator); derr != nil {
			if aerr, is_oom := derr.(runtime.Allocator_Error); is_oom {
				return nil, aerr
			}
			return nil, fault_at(raw_off, .Bad_Compression)
		}
		if _, berr := compress.peek_data(&zctx, u8); berr == nil || i64(len(scratch^)) != uncomp_len {
			return nil, fault_at(raw_off, .Bad_Compression)
		}
		return scratch[:], nil
	case .Zstd:
		return build.zstd_decompress_exact(zdec, raw[8:], int(uncomp_len), scratch, max_decomp, raw_off, &RULES, u8(Detail.Bad_Compression), allocator)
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
	if batch_lo >= batch_hi {
		return false
	}
	if info.schema.has_formatted || info.schema.has_dict {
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
		for {
			prev := intrinsics.atomic_load_explicit(shared_mem, .Relaxed)
			if add > max(u64) - prev || prev + add > budget.memory {
				return tape.Exceeded{at = at, kind = .Memory}
			}
			if _, ok := intrinsics.atomic_compare_exchange_weak_explicit(shared_mem, prev, prev + add, .Acq_Rel, .Relaxed); ok {
				return nil
			}
		}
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
	shared_mem: ^u64 = nil,
) -> tape.Error {
	for k in co.buf_lo ..< co.buf_lo + co.buf_n {
		bdesc := rb.buffers[k]
		if bdesc.length == 0 {
			bufs[k] = {}
			continue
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
	check_utf8 := false,
	lax_utf8 := false,
	dups := tape.Duplicates.Last,
	steps: ^u64 = nil,
	shared_mem: ^u64 = nil,
	seed := u64(0),
) -> tape.Error {
	for &fld, ci in info.schema.fields {
		if keep_cols != nil && !keep_cols[ci] {
			continue
		}
		co := col_offs[ci]
		if need_slab && !fld.has_dict && (fld.kind == .Date || fld.kind == .Time || fld.kind == .Timestamp || fld.kind == .Decimal) {
			co_bm := Col_Offsets{node_lo = co.node_lo, buf_lo = co.buf_lo, buf_n = 1}
			load_column_buffers(src, rb, co_bm, true, slab, tmp, zdec, dst.bufs, budget, max_decomp, allocator, shared_mem) or_return
			vi := co.buf_lo + 1
			raw_backing := src
			if vi < 0 || vi >= len(rb.buffers) {
				return fault_at(rb.body_offset, .Bad_Batch)
			}
			bdesc := rb.buffers[vi]
			if bdesc.length == 0 {
				dst.bufs[vi] = {}
			} else if rb.compression == .None {
				dst.bufs[vi] = {lo = rb.body_offset + u64(bdesc.offset), n = u64(bdesc.length)}
			} else {
				raw := load_buffer_raw(src, rb, vi, tmp, max_decomp, allocator, zdec) or_return
				raw_backing = raw
				dst.bufs[vi] = {lo = 0, n = u64(len(raw))}
			}
			validate_prepared_field(slab[:], &fld, dst, co.node_lo, co.buf_lo, check_utf8 = check_utf8, lax_utf8 = lax_utf8, dups = dups, budget = budget, steps = steps, depth = 2, allocator = allocator, seed = seed) or_return
			format_field_into_slab(raw_backing, slab, &fld, dst, co.node_lo, co.buf_lo, budget, shared_mem, steps) or_return
			continue
		}
		load_column_buffers(src, rb, co, need_slab, slab, tmp, zdec, dst.bufs, budget, max_decomp, allocator, shared_mem) or_return
		cur_backing := slab[:] if need_slab else src
		validate_prepared_field(cur_backing, &fld, dst, co.node_lo, co.buf_lo, check_utf8 = check_utf8, lax_utf8 = lax_utf8, dups = dups, budget = budget, steps = steps, depth = 2, allocator = allocator, seed = seed) or_return
		if need_slab && !fld.has_dict && field_needs_format(&fld) {
			format_field_into_slab(cur_backing, slab, &fld, dst, co.node_lo, co.buf_lo, budget, shared_mem, steps, backing_is_slab = true) or_return
		}
	}
	return nil
}

// Loads, validates, and slab-formats all `DictionaryBatch`es in `info.dicts` into `slab`.
@(private, require_results)
prepare_dicts :: proc(
	src: []u8,
	info: ^File_Info,
	slab: ^[dynamic]u8,
	tmp: ^[dynamic]u8,
	zdec: ^zstd.Decoder,
	budget: tape.Budget,
	max_decomp: u64,
	allocator: runtime.Allocator,
	check_utf8 := false,
	lax_utf8 := false,
	dups := tape.Duplicates.Last,
	steps: ^u64 = nil,
	seed := u64(0),
) -> (out: []Prepared_Dict, err: tape.Error) {
	if len(info.dicts) == 0 {
		return nil, nil
	}
	dicts := tape.alloc_slice(Prepared_Dict, len(info.dicts), allocator) or_return
	defer if err != nil {
		destroy_prepared_dicts(dicts, allocator)
	}
	for &dm, di in info.dicts {
		df, df_ok := find_dict_field(info.schema.fields, dm.id)
		if !df_ok {
			return nil, fault_at(dm.data.body_offset, .Bad_Batch)
		}
		pd := &dicts[di]
		pd.id = dm.id
		pd.val_fld = df^
		pd.val_fld.has_dict = false
		pd.bd = {
			length       = dm.data.length,
			body_offset  = dm.data.body_offset,
			compression  = dm.data.compression,
			utf8_checked = check_utf8 && !lax_utf8,
			nodes        = dm.data.nodes,
			raw_bufs     = dm.data.buffers,
		}
		bufs := tape.alloc_slice(Buf_Span, len(dm.data.buffers), allocator) or_return
		pd.bd.bufs = bufs
		co := Col_Offsets{node_lo = 0, buf_lo = 0, buf_n = len(dm.data.buffers)}
		load_column_buffers(src, &dm.data, co, true, slab, tmp, zdec, pd.bd.bufs, budget, max_decomp, allocator) or_return
		validate_prepared_field(slab^[:], &pd.val_fld, &pd.bd, 0, 0, check_utf8 = check_utf8, lax_utf8 = lax_utf8, dups = dups, budget = budget, steps = steps, depth = 2, allocator = allocator, seed = seed) or_return
		if field_needs_format(&pd.val_fld) {
			format_field_into_slab(nil, slab, &pd.val_fld, &pd.bd, 0, 0, budget, nil, steps, backing_is_slab = true) or_return
		}
		if len(pd.val_fld.children) > 0 {
			cn, _ := field_value_layout_counts(&pd.val_fld)
			ns := tape.alloc_slice(Buf_Span, cn, allocator) or_return
			pd.name_spans = ns
			ni := 0
			single := [1]Field{pd.val_fld}
			copy_all_names(single[:], slab, pd.name_spans, &ni, budget) or_return
		}
	}
	return dicts, nil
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
	check_utf8 := false,
	lax_utf8 := false,
	dups := tape.Duplicates.Last,
	steps: ^u64 = nil,
	seed := u64(0),
) -> (out_backing: []u8, out_owns_src: bool, out_bdata: []Batch_Data, out_name_spans: []Buf_Span, err: tape.Error) {
	need_slab := batches_need_slab(info, batch_lo, batch_hi)
	max_decomp := tape.effective_decomp_limit(budget)

	bdata: []Batch_Data
	owns_src := false
	name_spans: []Buf_Span
	slab: [dynamic]u8
	slab.allocator = allocator
	defer delete(slab)
	defer if err != nil {
		destroy_bdata(bdata, allocator)
		delete(name_spans, allocator)
	}

	bdata = tape.alloc_slice(Batch_Data, batch_hi - batch_lo, allocator) or_return
	if need_slab {
		owns_src = true
		total_nodes := 0
		for &fld in info.schema.fields {
			cn, _ := field_layout_counts(&fld)
			total_nodes += cn
		}
		name_spans = tape.alloc_slice(Buf_Span, total_nodes, allocator) or_return
		ni := 0
		copy_all_names(info.schema.fields, &slab, name_spans, &ni, budget) or_return
	}

	tmp := make([dynamic]u8, allocator)
	defer delete(tmp)
	zdec: zstd.Decoder
	defer zstd.decoder_destroy(&zdec)

	pdicts: []Prepared_Dict
	if len(info.dicts) > 0 {
		pdicts = prepare_dicts(src, info, &slab, &tmp, &zdec, budget, max_decomp, allocator, check_utf8, lax_utf8, dups, steps, seed) or_return
		if batch_hi > batch_lo {
			bdata[0].dicts = pdicts
			bdata[0].owns_dicts = true
		} else {
			destroy_prepared_dicts(pdicts, allocator)
			pdicts = nil
		}
	}

	for bi in batch_lo ..< batch_hi {
		rb := &info.batches[bi]
		dst := &bdata[bi - batch_lo]
		dst.length = rb.length
		dst.body_offset = rb.body_offset
		dst.compression = rb.compression
		dst.utf8_checked = check_utf8 && !lax_utf8
		dst.nodes = rb.nodes
		dst.raw_bufs = rb.buffers
		dst.dicts = pdicts
		bufs, berr := tape.alloc_slice(Buf_Span, len(rb.buffers), allocator)
		if berr != nil {
			return nil, false, nil, nil, berr
		}
		dst.bufs = bufs
		prepare_batch_columns(src, info, rb, col_offs, keep_cols, need_slab, &slab, &tmp, &zdec, dst, budget, max_decomp, allocator, check_utf8, lax_utf8, dups, steps, nil, seed) or_return
	}

	backing: []u8
	if need_slab {
		slab_len := len(slab)
		if slab_len > 0 && cap(slab) == slab_len && uintptr(raw_data(slab)) & 7 == 0 {
			backing = slab[:]
			slab = {}
		} else {
			exact, eerr := tape.alloc_exact(max(slab_len, 1), 8, allocator)
			if eerr != nil {
				return nil, false, nil, nil, eerr
			}
			if slab_len > 0 {
				copy(exact, slab[:])
			}
			backing = exact[:slab_len]
		}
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
		if !f.has_dict && len(f.children) > 0 {
			copy_all_names(f.children, slab, out_spans, ni, budget) or_return
		}
	}
	return nil
}

@(private, require_results)
sum_field_names :: proc "contextless" (fields: []Field) -> u64 {
	total := u64(0)
	for &fld in fields {
		total += u64(len(fld.name))
	}
	return total
}

@(private, require_results)
copy_flat_names :: proc "contextless" (dst: []u8, fields: []Field, out_spans: []Buf_Span) -> u64 {
	off := u64(0)
	for &fld, ci in fields {
		copy(dst[off:], fld.name)
		out_spans[ci] = {lo = off, n = u64(len(fld.name))}
		off += u64(len(fld.name))
	}
	return off
}

@(private, require_results)
field_name_span :: #force_inline proc "contextless" (fld: ^Field, name_spans: []Buf_Span, node_lo: int) -> (lo: u64, n: u32) {
	if name_spans != nil {
		return name_spans[node_lo].lo, u32(name_spans[node_lo].n)
	}
	return fld.name_lo, fld.name_n
}
