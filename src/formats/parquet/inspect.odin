package parquet

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:strings"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Footer-only Apache Parquet inspection API (`inspect` / `inspect_destroy`).
// Reads only `FileMetaData` (schema, row groups, column chunk metadata, statistics, and key-value metadata)
// without decoding or decompressing any data pages — O(footer) even on multi-GB files.

Column_Info :: struct {
	path:                     string,
	phys_type:                Physical_Type,
	logical_type:             string,
	converted:                Converted_Type,
	logical:                  Logical_Type,
	repetition:               Repetition_Type,
	nullable:                 bool,
	repeated:                 bool,
	max_def:                  u32,
	max_rep:                  u32,
	num_values:               i64,
	null_count:               i64,
	has_null_count:           bool,
	total_compressed_bytes:   i64,
	total_uncompressed_bytes: i64,
	encodings:                []Encoding,
	codec:                    Compression_Codec,
	has_min:                  bool,
	min_value:                string,
	has_max:                  bool,
	max_value:                string,
}

Column_Chunk_Info :: struct {
	path:                   string,
	phys_type:              Physical_Type,
	codec:                  Compression_Codec,
	encodings:              []Encoding,
	num_values:             i64,
	null_count:             i64,
	has_null_count:         bool,
	compressed_size:        i64,
	uncompressed_size:      i64,
	data_page_offset:       i64,
	dictionary_page_offset: i64,
	has_dictionary_page:    bool,
	has_min:                bool,
	min_value:              string,
	has_max:                bool,
	max_value:              string,
}

Row_Group_Info :: struct {
	index:           int,
	num_rows:        i64,
	total_byte_size: i64,
	compressed_size: i64,
	columns:         []Column_Chunk_Info,
}

Inspect_Info :: struct {
	format_version:           i32,
	created_by:               string,
	num_rows:                 i64,
	num_row_groups:           int,
	total_compressed_bytes:   i64,
	total_uncompressed_bytes: i64,
	columns:                  []Column_Info,
	row_groups:               []Row_Group_Info,
	key_value_metadata:       []Key_Value,
	allocator:                runtime.Allocator,
}

// Frees all allocations owned by `info` and zeroes the struct.
@(optimization_mode = "favor_size")
inspect_destroy :: proc(info: ^Inspect_Info) {
	if info == nil {
		return
	}
	a := info.allocator
	delete(info.created_by, a)
	for c in info.columns {
		delete(c.path, a)
		delete(c.logical_type, a)
		delete(c.encodings, a)
		delete(c.min_value, a)
		delete(c.max_value, a)
	}
	delete(info.columns, a)
	for rg in info.row_groups {
		for cc in rg.columns {
			delete(cc.path, a)
			delete(cc.encodings, a)
			delete(cc.min_value, a)
			delete(cc.max_value, a)
		}
		delete(rg.columns, a)
	}
	delete(info.row_groups, a)
	destroy_key_value_metadata(info.key_value_metadata, a)
	info^ = {}
}

@(private = "file")
Inspect_Ctx :: struct {
	mem_used:  u64,
	steps:     u64,
	budget:    tape.Budget,
	allocator: runtime.Allocator,
}

@(private = "file", require_results)
bump_inspect_steps :: #force_inline proc "contextless" (ctx: ^Inspect_Ctx, n: u64 = 1) -> tape.Error {
	limit := ctx.budget.steps
	if limit == 0 { return nil }
	if n > max(u64) - ctx.steps || ctx.steps + n > limit {
		return tape.Exceeded{at = 0, kind = .Steps}
	}
	ctx.steps += n
	return nil
}

@(private = "file", require_results)
charge_inspect_mem :: #force_inline proc "contextless" (ctx: ^Inspect_Ctx, add: u64) -> tape.Error {
	return charge_thrift_mem(&ctx.mem_used, add, ctx.budget, 0)
}

@(private = "file", require_results)
checked_add_i64 :: #force_inline proc "contextless" (a, b: i64) -> (sum: i64, ok: bool) {
	if a < 0 || b < 0 || b > max(i64) - a {
		return 0, false
	}
	return a + b, true
}

@(private = "file", require_results, optimization_mode = "favor_size")
legacy_stat_unsafe :: proc "contextless" (se: ^Schema_Element) -> bool {
	#partial switch se.phys_type {
	case .Boolean:
		return false
	case .Int32, .Int64:
		return is_unsigned_column(se)
	case .Float, .Double, .Byte_Array, .Fixed_Len_Byte_Array:
		return true
	}
	return true
}

@(private = "file", require_results)
stat_valid :: #force_inline proc "contextless" (se: ^Schema_Element, raw: []u8) -> bool {
	return stat_bytes_len_ok(se, raw) && !stat_is_nan(se, raw)
}

@(private = "file", require_results, optimization_mode = "favor_size")
clone_budgeted_str :: proc(ctx: ^Inspect_Ctx, s: string) -> (out: string, err: tape.Error) {
	if len(s) == 0 { return "", nil }
	charge_inspect_mem(ctx, u64(len(s))) or_return
	cp, aerr := strings.clone(s, ctx.allocator)
	if aerr != nil { return "", aerr }
	return cp, nil
}

// Inspects a Parquet buffer by reading only the Thrift footer and schema metadata (never decodes data pages).
@(require_results, optimization_mode = "favor_size")
inspect :: proc(
	src: []u8,
	opts := Options{},
	allocator := context.allocator,
) -> (info: Inspect_Info, err: tape.Error) {
	f := &FORMATS[.Parquet]
	if e := tape.options_refused(f, opts); e != nil {
		return {}, e
	}
	if opts.pieces != nil {
		return {}, tape.Bad_Option{"pieces"}
	}

	max_depth := tape.read_depth(opts)
	ctx := Inspect_Ctx{budget = opts.budget, allocator = allocator}

	meta := parse_footer(src, allocator, opts.budget, &ctx.mem_used) or_return
	defer destroy_file_meta(&meta)

	tree := build_schema_tree(&meta, max_depth, allocator) or_return
	defer destroy_schema_tree(&tree)

	n_leaves := len(tree.leaves)
	leaf_paths := build_leaf_paths(meta.schema, n_leaves, allocator, opts.budget, &ctx.mem_used) or_return
	defer {
		for p in leaf_paths { delete(p, allocator) }
		delete(leaf_paths, allocator)
	}

	info = Inspect_Info{
		format_version = meta.version,
		num_rows       = meta.num_rows,
		num_row_groups = len(meta.row_groups),
		allocator      = allocator,
	}
	defer if err != nil {
		inspect_destroy(&info)
	}

	if len(meta.created_by) > 0 {
		info.created_by = clone_budgeted_str(&ctx, meta.created_by) or_return
	}

	if len(meta.key_value_metadata) > 0 {
		charge_inspect_mem(&ctx, u64(len(meta.key_value_metadata)) * size_of(Key_Value)) or_return
		kvs, kerr := make([]Key_Value, len(meta.key_value_metadata), allocator)
		if kerr != nil { return {}, kerr }
		info.key_value_metadata = kvs
		for kv, i in meta.key_value_metadata {
			bump_inspect_steps(&ctx) or_return
			if len(kv.key) > 0 {
				kvs[i].key = clone_budgeted_str(&ctx, kv.key) or_return
			}
			if len(kv.value) > 0 {
				kvs[i].value = clone_budgeted_str(&ctx, kv.value) or_return
			}
		}
	}

	inspect_build_columns(&meta, &tree, leaf_paths, &info, &ctx) or_return
	inspect_build_row_groups(&meta, &tree, &info, &ctx) or_return

	return info, nil
}

@(private = "file", require_results, optimization_mode = "favor_size")
inspect_build_columns :: proc(
	meta: ^File_Meta_Data,
	tree: ^Schema_Tree,
	leaf_paths: [][]string,
	info: ^Inspect_Info,
	ctx: ^Inspect_Ctx,
) -> tape.Error {
	n_leaves := len(tree.leaves)
	if n_leaves == 0 { return nil }

	charge_inspect_mem(ctx, u64(n_leaves) * size_of(Column_Info)) or_return
	cols, cerr := make([]Column_Info, n_leaves, ctx.allocator)
	if cerr != nil { return cerr }
	info.columns = cols

	enc_seen := make([dynamic]Encoding, ctx.allocator)
	defer delete(enc_seen)
	unknown_enc := make(map[Encoding]struct{}, 0, ctx.allocator)
	defer delete(unknown_enc)

	for &lf, li in tree.leaves {
		bump_inspect_steps(ctx) or_return
		se := lf.elem
		col := &cols[li]
		col.path = join_dotted_path(ctx, leaf_paths[li]) or_return
		col.phys_type = se.phys_type
		col.logical_type = format_logical_type(ctx, se) or_return
		col.converted = se.converted
		col.logical = se.logical
		col.repetition = se.repetition
		col.nullable = lf.max_def > 0
		col.repeated = lf.max_rep > 0
		col.max_def = lf.max_def
		col.max_rep = lf.max_rep

		clear(&enc_seen)
		clear(&unknown_enc)
		enc_mask := u64(0)
		got_codec := false
		saw_any_chunk := false
		all_have_null_count := true
		min_raw: []u8
		max_raw: []u8
		has_min := false
		has_max := false
		min_failed := false
		max_failed := false

		for &rg in meta.row_groups {
			bump_inspect_steps(ctx) or_return
			cc := &rg.columns[li]
			if !cc.has_meta {
				if rg.num_rows > 0 {
					all_have_null_count = false
					min_failed, max_failed = true, true
				}
				continue
			}
			saw_any_chunk = true
			cm := &cc.meta_data
			if !got_codec {
				col.codec = cm.codec
				got_codec = true
			}
			nv_sum, nv_ok := checked_add_i64(col.num_values, cm.num_values)
			if !nv_ok { return fault_at(0, .Bad_Thrift) }
			col.num_values = nv_sum
			cs_sum, cs_ok := checked_add_i64(col.total_compressed_bytes, cm.total_compressed_size)
			if !cs_ok { return fault_at(0, .Bad_Thrift) }
			col.total_compressed_bytes = cs_sum
			us_sum, us_ok := checked_add_i64(col.total_uncompressed_bytes, cm.total_uncompressed_size)
			if !us_ok { return fault_at(0, .Bad_Thrift) }
			col.total_uncompressed_bytes = us_sum

			for e in cm.encodings {
				bump_inspect_steps(ctx) or_return
				ev := i32(e)
				if ev >= 0 && ev < 64 {
					bit := u64(1) << uint(ev)
					if enc_mask & bit == 0 {
						enc_mask |= bit
						append(&enc_seen, e) or_return
					}
				} else if !(e in unknown_enc) {
					charge_inspect_mem(ctx, size_of(Encoding) * 2) or_return
					reserve(&unknown_enc, len(unknown_enc) + 1) or_return
					unknown_enc[e] = {}
					append(&enc_seen, e) or_return
				}
			}

			if cm.num_values == 0 {
				continue
			}
			if !cm.has_statistics {
				all_have_null_count = false
				min_failed, max_failed = true, true
				continue
			}
			st := &cm.statistics
			if st.has_null_count {
				nc_sum, nc_ok := checked_add_i64(col.null_count, st.null_count)
				if !nc_ok { return fault_at(0, .Bad_Thrift) }
				col.null_count = nc_sum
			} else {
				all_have_null_count = false
			}
			all_null := st.has_null_count && st.null_count == cm.num_values
			if all_null {
				continue
			}
			unsafe_legacy := st.is_legacy && legacy_stat_unsafe(se)
			if !min_failed {
				if !st.has_min || unsafe_legacy {
					min_failed = true
				} else if !has_min {
					if !stat_valid(se, st.min_value) {
						min_failed = true
					} else {
						min_raw = st.min_value
						has_min = true
					}
				} else {
					cmp, ok := compare_stat_bytes(se, st.is_legacy, st.min_value, min_raw)
					if !ok {
						min_failed = true
					} else if cmp < 0 {
						min_raw = st.min_value
					}
				}
			}
			if !max_failed {
				if !st.has_max || unsafe_legacy {
					max_failed = true
				} else if !has_max {
					if !stat_valid(se, st.max_value) {
						max_failed = true
					} else {
						max_raw = st.max_value
						has_max = true
					}
				} else {
					cmp, ok := compare_stat_bytes(se, st.is_legacy, st.max_value, max_raw)
					if !ok {
						max_failed = true
					} else if cmp > 0 {
						max_raw = st.max_value
					}
				}
			}
		}

		if saw_any_chunk && all_have_null_count {
			col.has_null_count = true
		} else {
			col.null_count = 0
		}
		if len(enc_seen) > 0 {
			charge_inspect_mem(ctx, u64(len(enc_seen)) * size_of(Encoding)) or_return
			encs, eerr := make([]Encoding, len(enc_seen), ctx.allocator)
			if eerr != nil { return eerr }
			copy(encs, enc_seen[:])
			col.encodings = encs
		}
		if has_min && !min_failed {
			if s, ok := format_stat_value(ctx, se, min_raw) or_return; ok {
				col.min_value = s
				col.has_min = true
			}
		}
		if has_max && !max_failed {
			if s, ok := format_stat_value(ctx, se, max_raw) or_return; ok {
				col.max_value = s
				col.has_max = true
			}
		}
	}
	return nil
}

@(private = "file", require_results, optimization_mode = "favor_size")
inspect_build_row_groups :: proc(
	meta: ^File_Meta_Data,
	tree: ^Schema_Tree,
	info: ^Inspect_Info,
	ctx: ^Inspect_Ctx,
) -> tape.Error {
	if len(meta.row_groups) == 0 { return nil }

	charge_inspect_mem(ctx, u64(len(meta.row_groups)) * size_of(Row_Group_Info)) or_return
	rgs, rerr := make([]Row_Group_Info, len(meta.row_groups), ctx.allocator)
	if rerr != nil { return rerr }
	info.row_groups = rgs

	for &rg, rgi in meta.row_groups {
		bump_inspect_steps(ctx) or_return
		rgi_out := &rgs[rgi]
		rgi_out.index = rgi
		rgi_out.num_rows = rg.num_rows
		rgi_out.total_byte_size = rg.total_byte_size

		rg_comp := i64(0)
		rg_uncomp := i64(0)
		if len(rg.columns) > 0 {
			charge_inspect_mem(ctx, u64(len(rg.columns)) * size_of(Column_Chunk_Info)) or_return
			chunks, ch_err := make([]Column_Chunk_Info, len(rg.columns), ctx.allocator)
			if ch_err != nil { return ch_err }
			rgi_out.columns = chunks
			for &cc, ci in rg.columns {
				bump_inspect_steps(ctx) or_return
				out_cc := &chunks[ci]
				out_cc.path = clone_budgeted_str(ctx, info.columns[ci].path) or_return
				if !cc.has_meta { continue }
				cm := &cc.meta_data
				out_cc.phys_type = cm.phys_type
				out_cc.codec = cm.codec
				out_cc.num_values = cm.num_values
				out_cc.compressed_size = cm.total_compressed_size
				out_cc.uncompressed_size = cm.total_uncompressed_size
				out_cc.data_page_offset = cm.data_page_offset
				out_cc.dictionary_page_offset = cm.dictionary_page_offset
				out_cc.has_dictionary_page = cm.has_dictionary_page
				rc_sum, rc_ok := checked_add_i64(rg_comp, cm.total_compressed_size)
				if !rc_ok { return fault_at(0, .Bad_Thrift) }
				rg_comp = rc_sum
				ru_sum, ru_ok := checked_add_i64(rg_uncomp, cm.total_uncompressed_size)
				if !ru_ok { return fault_at(0, .Bad_Thrift) }
				rg_uncomp = ru_sum

				if len(cm.encodings) > 0 {
					charge_inspect_mem(ctx, u64(len(cm.encodings)) * size_of(Encoding)) or_return
					encs, eerr := make([]Encoding, len(cm.encodings), ctx.allocator)
					if eerr != nil { return eerr }
					copy(encs, cm.encodings)
					out_cc.encodings = encs
				}
				if cm.has_statistics {
					st := &cm.statistics
					out_cc.has_null_count = st.has_null_count
					out_cc.null_count = st.null_count
					se := tree.leaves[ci].elem
					if !(st.is_legacy && legacy_stat_unsafe(se)) {
						if st.has_min && stat_valid(se, st.min_value) {
							if s, ok := format_stat_value(ctx, se, st.min_value) or_return; ok {
								out_cc.min_value = s
								out_cc.has_min = true
							}
						}
						if st.has_max && stat_valid(se, st.max_value) {
							if s, ok := format_stat_value(ctx, se, st.max_value) or_return; ok {
								out_cc.max_value = s
								out_cc.has_max = true
							}
						}
					}
				}
			}
		}
		rgi_out.compressed_size = rg.total_compressed_size if rg.total_compressed_size > 0 else rg_comp
		if rgi_out.total_byte_size == 0 {
			rgi_out.total_byte_size = rg_uncomp
		}
		tc_sum, tc_ok := checked_add_i64(info.total_compressed_bytes, rgi_out.compressed_size)
		if !tc_ok { return fault_at(0, .Bad_Thrift) }
		info.total_compressed_bytes = tc_sum
		rg_u := rg_uncomp if rg_uncomp > 0 else rgi_out.total_byte_size
		tu_sum, tu_ok := checked_add_i64(info.total_uncompressed_bytes, rg_u)
		if !tu_ok { return fault_at(0, .Bad_Thrift) }
		info.total_uncompressed_bytes = tu_sum
	}
	return nil
}

@(private = "file", require_results, optimization_mode = "favor_size")
join_dotted_path :: proc(ctx: ^Inspect_Ctx, parts: []string) -> (out: string, err: tape.Error) {
	if len(parts) == 0 {
		return "", nil
	}
	if len(parts) == 1 {
		return clone_budgeted_str(ctx, parts[0])
	}
	total_u64 := u64(len(parts) - 1)
	for p in parts {
		if u64(len(p)) > max(u64) - total_u64 {
			return "", tape.Exceeded{at = 0, kind = .Memory}
		}
		total_u64 += u64(len(p))
	}
	if total_u64 > u64(max(int)) {
		return "", tape.Exceeded{at = 0, kind = .Memory}
	}
	charge_inspect_mem(ctx, total_u64) or_return
	buf, aerr := make([]u8, int(total_u64), ctx.allocator)
	if aerr != nil { return "", aerr }
	w := 0
	for p, i in parts {
		if i > 0 {
			buf[w] = '.'
			w += 1
		}
		copy(buf[w:], p)
		w += len(p)
	}
	return string(buf), nil
}

@(private = "file", require_results, optimization_mode = "favor_size")
format_logical_type :: proc(ctx: ^Inspect_Ctx, se: ^Schema_Element) -> (string, tape.Error) {
	if se.logical.kind != .None {
		switch se.logical.kind {
		case .None:      return "", nil
		case .String:    return clone_budgeted_str(ctx, "STRING")
		case .Map:       return clone_budgeted_str(ctx, "MAP")
		case .List:      return clone_budgeted_str(ctx, "LIST")
		case .Enum:      return clone_budgeted_str(ctx, "ENUM")
		case .Decimal:   return format_decimal_type(ctx, se.logical.precision, se.logical.scale)
		case .Date:      return clone_budgeted_str(ctx, "DATE")
		case .Time:      return format_time_type(ctx, "TIME", se.logical.time_unit, se.logical.is_utc)
		case .Timestamp: return format_time_type(ctx, "TIMESTAMP", se.logical.time_unit, se.logical.is_utc)
		case .Integer:   return format_int_type(ctx, se.logical.bit_width, se.logical.is_signed)
		case .Null:      return clone_budgeted_str(ctx, "NULL")
		case .Json:      return clone_budgeted_str(ctx, "JSON")
		case .Bson:      return clone_budgeted_str(ctx, "BSON")
		case .Uuid:      return clone_budgeted_str(ctx, "UUID")
		}
	}
	switch se.converted {
	case .None:             return "", nil
	case .Utf8:             return clone_budgeted_str(ctx, "UTF8")
	case .Map:              return clone_budgeted_str(ctx, "MAP")
	case .Map_Key_Value:    return clone_budgeted_str(ctx, "MAP_KEY_VALUE")
	case .List:             return clone_budgeted_str(ctx, "LIST")
	case .Enum:             return clone_budgeted_str(ctx, "ENUM")
	case .Decimal:          return format_decimal_type(ctx, se.precision, se.scale)
	case .Date:             return clone_budgeted_str(ctx, "DATE")
	case .Time_Millis:      return clone_budgeted_str(ctx, "TIME_MILLIS")
	case .Time_Micros:      return clone_budgeted_str(ctx, "TIME_MICROS")
	case .Timestamp_Millis: return clone_budgeted_str(ctx, "TIMESTAMP_MILLIS")
	case .Timestamp_Micros: return clone_budgeted_str(ctx, "TIMESTAMP_MICROS")
	case .Uint_8:           return clone_budgeted_str(ctx, "UINT_8")
	case .Uint_16:          return clone_budgeted_str(ctx, "UINT_16")
	case .Uint_32:          return clone_budgeted_str(ctx, "UINT_32")
	case .Uint_64:          return clone_budgeted_str(ctx, "UINT_64")
	case .Int_8:            return clone_budgeted_str(ctx, "INT_8")
	case .Int_16:           return clone_budgeted_str(ctx, "INT_16")
	case .Int_32:           return clone_budgeted_str(ctx, "INT_32")
	case .Int_64:           return clone_budgeted_str(ctx, "INT_64")
	case .Json:             return clone_budgeted_str(ctx, "JSON")
	case .Bson:             return clone_budgeted_str(ctx, "BSON")
	case .Interval:         return clone_budgeted_str(ctx, "INTERVAL")
	}
	return "", nil
}

@(private = "file", require_results, optimization_mode = "favor_size")
format_decimal_type :: proc(ctx: ^Inspect_Ctx, prec, sc: i32) -> (string, tape.Error) {
	buf: [64]u8
	w := 0
	copy(buf[w:], "DECIMAL(")
	w += 8
	w += spell.put_i64(raw_data(buf[w:]), i64(prec))
	copy(buf[w:], ", ")
	w += 2
	w += spell.put_i64(raw_data(buf[w:]), i64(sc))
	buf[w] = ')'
	w += 1
	return clone_budgeted_str(ctx, string(buf[:w]))
}

@(private = "file", require_results, optimization_mode = "favor_size")
format_time_type :: proc(ctx: ^Inspect_Ctx, prefix: string, unit: Time_Unit, is_utc: bool) -> (string, tape.Error) {
	u_str := "MILLIS"
	switch unit {
	case .Millis: u_str = "MILLIS"
	case .Micros: u_str = "MICROS"
	case .Nanos:  u_str = "NANOS"
	}
	tz_str := "UTC" if is_utc else "LOCAL"
	buf: [64]u8
	w := 0
	copy(buf[w:], prefix)
	w += len(prefix)
	buf[w] = '('
	w += 1
	copy(buf[w:], u_str)
	w += len(u_str)
	copy(buf[w:], ", ")
	w += 2
	copy(buf[w:], tz_str)
	w += len(tz_str)
	buf[w] = ')'
	w += 1
	return clone_budgeted_str(ctx, string(buf[:w]))
}

@(private = "file", require_results, optimization_mode = "favor_size")
format_int_type :: proc(ctx: ^Inspect_Ctx, bit_width: i8, is_signed: bool) -> (string, tape.Error) {
	prefix := "INT" if is_signed else "UINT"
	buf: [32]u8
	w := 0
	copy(buf[w:], prefix)
	w += len(prefix)
	buf[w] = '('
	w += 1
	w += spell.put_i64(raw_data(buf[w:]), i64(bit_width))
	buf[w] = ')'
	w += 1
	return clone_budgeted_str(ctx, string(buf[:w]))
}

@(private = "file", require_results, optimization_mode = "favor_size")
stat_bytes_len_ok :: proc "contextless" (se: ^Schema_Element, raw: []u8) -> bool {
	#partial switch se.phys_type {
	case .Boolean:              return len(raw) == 1
	case .Int32, .Float:        return len(raw) == 4
	case .Int64, .Double:       return len(raw) == 8
	case .Byte_Array:           return true
	case .Fixed_Len_Byte_Array: return se.type_length > 0 && len(raw) == int(se.type_length)
	}
	return false
}

@(private = "file", require_results, optimization_mode = "favor_size")
stat_is_nan :: proc "contextless" (se: ^Schema_Element, raw: []u8) -> bool #no_bounds_check {
	// Invariant: exact length checks (`== 4` / `== 8`) dominate the unaligned loads below.
	#partial switch se.phys_type {
	case .Float:
		if len(raw) != 4 { return false }
		return math.is_nan(transmute(f32)u32(intrinsics.unaligned_load((^u32le)(raw_data(raw)))))
	case .Double:
		if len(raw) != 8 { return false }
		return math.is_nan(transmute(f64)u64(intrinsics.unaligned_load((^u64le)(raw_data(raw)))))
	}
	return false
}

// Invariant for `#no_bounds_check`: every unaligned load is dominated by an exact byte-length check (`== 1`/`== 4`/`== 8`).
@(private = "file", require_results, optimization_mode = "favor_size")
compare_stat_bytes :: proc "contextless" (se: ^Schema_Element, is_legacy: bool, a_b, b_b: []u8) -> (cmp: int, ok: bool) #no_bounds_check {
	if is_decimal_col(se) && (se.phys_type == .Byte_Array || se.phys_type == .Fixed_Len_Byte_Array) {
		return 0, false
	}
	#partial switch se.phys_type {
	case .Boolean:
		if len(a_b) != 1 || len(b_b) != 1 { return 0, false }
		av := 1 if a_b[0] != 0 else 0
		bv := 1 if b_b[0] != 0 else 0
		return -1 if av < bv else (1 if av > bv else 0), true
	case .Int32:
		if len(a_b) != 4 || len(b_b) != 4 { return 0, false }
		if is_unsigned_column(se) {
			if is_legacy { return 0, false }
			av := u32(intrinsics.unaligned_load((^u32le)(raw_data(a_b))))
			bv := u32(intrinsics.unaligned_load((^u32le)(raw_data(b_b))))
			return -1 if av < bv else (1 if av > bv else 0), true
		}
		av := i32(intrinsics.unaligned_load((^i32le)(raw_data(a_b))))
		bv := i32(intrinsics.unaligned_load((^i32le)(raw_data(b_b))))
		return -1 if av < bv else (1 if av > bv else 0), true
	case .Int64:
		if len(a_b) != 8 || len(b_b) != 8 { return 0, false }
		if is_unsigned_column(se) {
			if is_legacy { return 0, false }
			av := u64(intrinsics.unaligned_load((^u64le)(raw_data(a_b))))
			bv := u64(intrinsics.unaligned_load((^u64le)(raw_data(b_b))))
			return -1 if av < bv else (1 if av > bv else 0), true
		}
		av := i64(intrinsics.unaligned_load((^i64le)(raw_data(a_b))))
		bv := i64(intrinsics.unaligned_load((^i64le)(raw_data(b_b))))
		return -1 if av < bv else (1 if av > bv else 0), true
	case .Float:
		if is_legacy || len(a_b) != 4 || len(b_b) != 4 { return 0, false }
		av := transmute(f32)u32(intrinsics.unaligned_load((^u32le)(raw_data(a_b))))
		bv := transmute(f32)u32(intrinsics.unaligned_load((^u32le)(raw_data(b_b))))
		if math.is_nan(av) || math.is_nan(bv) { return 0, false }
		return -1 if av < bv else (1 if av > bv else 0), true
	case .Double:
		if is_legacy || len(a_b) != 8 || len(b_b) != 8 { return 0, false }
		av := transmute(f64)u64(intrinsics.unaligned_load((^u64le)(raw_data(a_b))))
		bv := transmute(f64)u64(intrinsics.unaligned_load((^u64le)(raw_data(b_b))))
		if math.is_nan(av) || math.is_nan(bv) { return 0, false }
		return -1 if av < bv else (1 if av > bv else 0), true
	case .Byte_Array, .Fixed_Len_Byte_Array:
		if is_legacy { return 0, false }
		sa := string(a_b)
		sb := string(b_b)
		return -1 if sa < sb else (1 if sa > sb else 0), true
	}
	return 0, false
}

@(private = "file", require_results, optimization_mode = "favor_size")
format_hex_bytes :: proc(ctx: ^Inspect_Ctx, raw: []u8) -> (out: string, err: tape.Error) {
	if len(raw) > (max(int) - 2) / 2 {
		return "", tape.Exceeded{at = 0, kind = .Memory}
	}
	nbytes := 2 + len(raw) * 2
	charge_inspect_mem(ctx, u64(nbytes)) or_return
	hex := "0123456789abcdef"
	buf, aerr := make([]u8, nbytes, ctx.allocator)
	if aerr != nil { return "", aerr }
	buf[0] = '0'
	buf[1] = 'x'
	for b, i in raw {
		buf[2 + i * 2] = hex[b >> 4]
		buf[2 + i * 2 + 1] = hex[b & 0x0F]
	}
	return string(buf), nil
}

// Invariant for `#no_bounds_check`: every unaligned load is dominated by an exact byte-length check (`== 1`/`== 4`/`== 8`).
@(private = "file", require_results, optimization_mode = "favor_size")
format_stat_value :: proc(
	ctx: ^Inspect_Ctx,
	se: ^Schema_Element,
	raw: []u8,
) -> (s: string, ok: bool, err: tape.Error) #no_bounds_check {
	if se.logical.kind == .Null {
		return "", false, nil
	}
	#partial switch se.phys_type {
	case .Boolean:
		if len(raw) != 1 { return "", false, nil }
		out := clone_budgeted_str(ctx, "true" if raw[0] != 0 else "false") or_return
		return out, true, nil
	case .Int32:
		if len(raw) != 4 { return "", false, nil }
		val := i32(intrinsics.unaligned_load((^i32le)(raw_data(raw))))
		if is_date_col(se) {
			tmp: [48]u8
			if k, dok := spell.format_date_days(i64(val), tmp[:]); dok {
				out := clone_budgeted_str(ctx, string(tmp[:k])) or_return
				return out, true, nil
			}
			return "", false, nil
		}
		if is_time_col(se) {
			unit, is_utc := effective_time_unit(se)
			tmp: [32]u8
			if k, tok := spell.format_time_of_day(i64(val), time_unit_frac_digits(unit), is_utc, tmp[:]); tok {
				out := clone_budgeted_str(ctx, string(tmp[:k])) or_return
				return out, true, nil
			}
			return "", false, nil
		}
		if is_decimal_col(se) {
			tmp: [192]u8
			if k, dok := spell.format_decimal_i64(i64(val), effective_decimal_scale(se), tmp[:]); dok {
				out := clone_budgeted_str(ctx, string(tmp[:k])) or_return
				return out, true, nil
			}
			return "", false, nil
		}
		tmp: [32]u8
		k := spell.put_u64(raw_data(tmp[:]), u64(u32(val))) if is_unsigned_column(se) else spell.put_i64(raw_data(tmp[:]), i64(val))
		out := clone_budgeted_str(ctx, string(tmp[:k])) or_return
		return out, true, nil

	case .Int64:
		if len(raw) != 8 { return "", false, nil }
		val := i64(intrinsics.unaligned_load((^i64le)(raw_data(raw))))
		if is_timestamp_col(se) {
			unit, is_utc := effective_time_unit(se)
			tmp: [64]u8
			if k, tok := spell.format_timestamp(val, time_unit_frac_digits(unit), is_utc, tmp[:]); tok {
				out := clone_budgeted_str(ctx, string(tmp[:k])) or_return
				return out, true, nil
			}
			return "", false, nil
		}
		if is_time_col(se) {
			unit, is_utc := effective_time_unit(se)
			tmp: [32]u8
			if k, tok := spell.format_time_of_day(val, time_unit_frac_digits(unit), is_utc, tmp[:]); tok {
				out := clone_budgeted_str(ctx, string(tmp[:k])) or_return
				return out, true, nil
			}
			return "", false, nil
		}
		if is_decimal_col(se) {
			tmp: [192]u8
			if k, dok := spell.format_decimal_i64(val, effective_decimal_scale(se), tmp[:]); dok {
				out := clone_budgeted_str(ctx, string(tmp[:k])) or_return
				return out, true, nil
			}
			return "", false, nil
		}
		tmp: [32]u8
		k := spell.put_u64(raw_data(tmp[:]), u64(val)) if is_unsigned_column(se) else spell.put_i64(raw_data(tmp[:]), val)
		out := clone_budgeted_str(ctx, string(tmp[:k])) or_return
		return out, true, nil

	case .Float, .Double:
		fv: f64
		if se.phys_type == .Float {
			if len(raw) != 4 { return "", false, nil }
			fv = f64(transmute(f32)u32(intrinsics.unaligned_load((^u32le)(raw_data(raw)))))
		} else {
			if len(raw) != 8 { return "", false, nil }
			fv = transmute(f64)u64(intrinsics.unaligned_load((^u64le)(raw_data(raw))))
		}
		if math.is_nan(fv) {
			out := clone_budgeted_str(ctx, "NaN") or_return
			return out, true, nil
		}
		if math.is_inf(fv, 0) {
			out := clone_budgeted_str(ctx, "-Infinity" if fv < 0 else "Infinity") or_return
			return out, true, nil
		}
		tmp: [48]u8
		if fs, fok := spell.float64_text(fv, tmp[:]); fok {
			out := clone_budgeted_str(ctx, fs) or_return
			return out, true, nil
		}
		return "", false, nil

	case .Byte_Array:
		if is_decimal_col(se) {
			tmp: [256]u8
			if k, dok := spell.format_decimal_bytes(raw, effective_decimal_scale(se), true, tmp[:]); dok {
				out := clone_budgeted_str(ctx, string(tmp[:k])) or_return
				return out, true, nil
			}
			return "", false, nil
		}
		if schema_element_is_utf8(se) && (len(raw) == 0 || kernel.utf8_valid(raw)) {
			out := clone_budgeted_str(ctx, string(raw)) or_return
			return out, true, nil
		}
		out := format_hex_bytes(ctx, raw) or_return
		return out, true, nil

	case .Fixed_Len_Byte_Array:
		if is_decimal_col(se) {
			tmp: [256]u8
			if k, dok := spell.format_decimal_bytes(raw, effective_decimal_scale(se), true, tmp[:]); dok {
				out := clone_budgeted_str(ctx, string(tmp[:k])) or_return
				return out, true, nil
			}
			return "", false, nil
		}
		if is_uuid_col(se) {
			tmp: [36]u8
			if k, uok := format_uuid(raw, tmp[:]); uok {
				out := clone_budgeted_str(ctx, string(tmp[:k])) or_return
				return out, true, nil
			}
			return "", false, nil
		}
		out := format_hex_bytes(ctx, raw) or_return
		return out, true, nil
	}
	return "", false, nil
}
