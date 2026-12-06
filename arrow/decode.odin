package arrow

import "base:intrinsics"
import "base:runtime"
import "core:compress/lz4"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"

// Apache Arrow IPC buffer decompression (None, LZ4_Frame, ZSTD), column layout helpers,
// duplicate column checks, and batch materialization.

// Default per-buffer decompressed cap when `Budget.memory == 0` (256 MiB against malformed length bombs).
@(private = "file")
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
	node_n:  int,
	buf_lo:  int,
	buf_n:   int,
}

// Computes the preorder node and buffer offset of every top-level column in `schema`.
@(private, require_results)
compute_col_offsets :: proc(schema: ^Schema, allocator: runtime.Allocator) -> (offs: []Col_Offsets, err: runtime.Allocator_Error) {
	offs = alloc_slice(Col_Offsets, len(schema.fields), allocator) or_return
	ni, bi := 0, 0
	for &f, i in schema.fields {
		cn, cb := field_layout_counts(&f)
		offs[i] = {node_lo = ni, node_n = cn, buf_lo = bi, buf_n = cb}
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
	check_utf8 := false,
	lax_utf8 := false,
	dups := tape.Duplicates.Last,
	steps: ^u64 = nil,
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
	bdata, aerr := alloc_slice(Batch_Data, bcount, allocator)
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
		ns, nerr := alloc_slice(Buf_Span, total_nodes, allocator)
		if nerr != nil {
			delete(bdata, allocator)
			return nil, false, nil, nil, nerr
		}
		name_spans = ns
		ni := 0
		if cerr := copy_all_names(info.schema.fields, &slab, name_spans, &ni, budget); cerr != nil {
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

		for &fld, ci in info.schema.fields {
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
			cur_backing := slab[:] if need_slab else src
			validate_prepared_field(cur_backing, &fld, dst, co.node_lo, co.buf_lo, check_utf8 = check_utf8, lax_utf8 = lax_utf8, dups = dups, budget = budget, steps = steps, depth = 2, allocator = allocator) or_return
			if need_slab && field_needs_format(&fld) {
				format_field_into_slab(&slab, &fld, dst, co.node_lo, co.buf_lo, budget) or_return
			}
		}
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
		if budget.memory > 0 && u64(len(slab^)) + u64(len(f.name)) > budget.memory {
			return tape.Exceeded{at = f.name_lo, kind = .Memory}
		}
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
) -> (ext: ^tape.Doc_Ext, err: runtime.Allocator_Error) {
	ncols := len(schema.fields)
	keys := alloc_slice(tape.Node, ncols, allocator) or_return
	defer delete(keys, allocator)

	for &fld, ci in schema.fields {
		klo, kn := field_name_span(&fld, name_spans, col_offs[ci].node_lo)
		keys[ci] = {lo = klo, n = kn, kind = .String, role = .Key, spelling = field_key_spelling(&fld)}
	}
	return tape.make_tabular_ext(backing, keys, dups, nrows, allocator)
}
