package arrow

import "base:runtime"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Metadata-only Apache Arrow IPC File & Stream inspection API (`inspect` / `inspect_destroy`).
// Auto-detects Arrow IPC File (`ARROW1` header+footer) vs Stream, reading only schema and
// RecordBatch Flatbuffers headers without decoding or decompressing column buffers.

Column_Info :: struct {
	name:        string,
	type_name:   string,
	nullable:    bool,
	null_count:  i64,
	child_count: int,
}

Batch_Info :: struct {
	num_rows:    i64,
	body_length: u64,
	compression: Compression_Codec,
}

Inspect_Info :: struct {
	is_file:   bool,
	num_rows:  i64,
	columns:   []Column_Info,
	batches:   []Batch_Info,
	allocator: runtime.Allocator,
}

// Frees all allocations owned by `info` and zeroes the struct.
@(optimization_mode = "favor_size")
inspect_destroy :: proc(info: ^Inspect_Info) {
	if info == nil {
		return
	}
	a := info.allocator
	for c in info.columns {
		delete(c.name, a)
		delete(c.type_name, a)
	}
	delete(info.columns, a)
	delete(info.batches, a)
	info^ = {}
}

@(private = "file")
Inspect_Ctx :: struct {
	sb:       strings.Builder,
	mem_used: u64,
	sb_peak:  u64,
	steps:    u64,
	budget:   tape.Budget,
}

// Inspects an Arrow IPC File or Stream buffer by reading only schema and RecordBatch/DictionaryBatch headers.
@(require_results, optimization_mode = "favor_size")
inspect :: proc(
	src: []u8,
	opts := Options{},
	allocator := context.allocator,
) -> (info: Inspect_Info, err: tape.Error) {
	is_file := len(src) >= FILE_HEADER_LEN &&
		string(src[:6]) == MAGIC &&
		src[6] == 0 && src[7] == 0
	spec := Spec.File if is_file else .Stream
	ctx := Inspect_Ctx{budget = opts.budget}
	_, meta := open_meta(src, spec, opts, allocator, mem_used_out = &ctx.mem_used, steps = &ctx.steps) or_return
	defer destroy_file_info(&meta)

	info = Inspect_Info{
		is_file   = is_file,
		num_rows  = meta.num_rows,
		allocator = allocator,
	}
	defer if err != nil {
		inspect_destroy(&info)
	}

	ncols := len(meta.schema.fields)
	if ncols > 0 {
		tape.charge_meta_mem(&ctx.mem_used, u64(ncols) * size_of(Column_Info), opts.budget, 0) or_return
		cols := tape.alloc_slice(Column_Info, ncols, allocator) or_return
		info.columns = cols
		ctx.sb = strings.builder_make(allocator)
		defer strings.builder_destroy(&ctx.sb)

		stack_offs: [64]int = ---
		node_offs: []int
		heap_offs: []int
		if ncols <= len(stack_offs) {
			node_offs = stack_offs[:ncols]
		} else {
			tape.charge_meta_mem(&ctx.mem_used, u64(ncols) * size_of(int), opts.budget, 0) or_return
			heap_offs = tape.alloc_slice(int, ncols, allocator) or_return
			node_offs = heap_offs
		}
		defer if heap_offs != nil {
			delete(heap_offs, allocator)
		}

		node_idx := 0
		for &fld, ci in meta.schema.fields {
			tape.step_charge(&ctx.steps, ctx.budget.steps) or_return
			col := &cols[ci]
			if len(fld.name) > 0 {
				tape.charge_meta_mem(&ctx.mem_used, u64(len(fld.name)), opts.budget, 0) or_return
				col.name = strings.clone(fld.name, allocator) or_return
			}
			strings.builder_reset(&ctx.sb)
			format_arrow_type(&ctx, &fld) or_return
			tstr := strings.to_string(ctx.sb)
			if len(tstr) > 0 {
				tape.charge_meta_mem(&ctx.mem_used, u64(len(tstr)), opts.budget, 0) or_return
				col.type_name = strings.clone(tstr, allocator) or_return
			}
			col.nullable = fld.nullable
			col.child_count = len(fld.children)
			node_offs[ci] = node_idx
			cn, _ := field_layout_counts(&fld)
			node_idx += cn
		}
		for &rb in meta.batches {
			for ci in 0 ..< ncols {
				tape.step_charge(&ctx.steps, ctx.budget.steps) or_return
				if ni := node_offs[ci]; ni < len(rb.nodes) {
					nc := rb.nodes[ni].null_count
					if cols[ci].null_count >= 0 {
						cols[ci].null_count = -1 if nc < 0 else cols[ci].null_count + nc
					}
				}
			}
		}
	}

	if len(meta.batches) > 0 {
		tape.charge_meta_mem(&ctx.mem_used, u64(len(meta.batches)) * size_of(Batch_Info), opts.budget, 0) or_return
		batches := tape.alloc_slice(Batch_Info, len(meta.batches), allocator) or_return
		info.batches = batches
		for &rb, bi in meta.batches {
			tape.step_charge(&ctx.steps, ctx.budget.steps) or_return
			batches[bi] = {
				num_rows    = rb.length,
				body_length = rb.body_length,
				compression = rb.compression,
			}
		}
	}

	return info, nil
}

@(private = "file", require_results, optimization_mode = "favor_size")
sb_reserve :: proc(ctx: ^Inspect_Ctx, add: u64) -> tape.Error {
	cur := u64(len(ctx.sb.buf))
	if add > max(u64) - cur {
		return tape.Exceeded{at = 0, kind = .Memory}
	}
	need := cur + add
	c := u64(cap(ctx.sb.buf))
	if need <= c {
		return nil
	}
	target := max(need, u64(64))
	if c > 0 && c <= max(u64) / 2 {
		target = max(target, c * 2)
	}
	if ctx.budget.memory > 0 {
		non_sb := ctx.mem_used - ctx.sb_peak
		if non_sb >= ctx.budget.memory || need > ctx.budget.memory - non_sb {
			return tape.Exceeded{at = 0, kind = .Memory}
		}
		target = min(target, ctx.budget.memory - non_sb)
	}
	if target > u64(max(int)) {
		return tape.Exceeded{at = 0, kind = .Memory}
	}
	if target > ctx.sb_peak {
		tape.charge_meta_mem(&ctx.mem_used, target - ctx.sb_peak, ctx.budget, 0) or_return
		ctx.sb_peak = target
	}
	non_zero_reserve(&ctx.sb.buf, int(target)) or_return
	return nil
}

@(private = "file", require_results, optimization_mode = "favor_size")
sb_put_str :: proc(ctx: ^Inspect_Ctx, s: string) -> tape.Error {
	if len(s) == 0 { return nil }
	sb_reserve(ctx, u64(len(s))) or_return
	append(&ctx.sb.buf, ..transmute([]u8)s) or_return
	return nil
}

@(private = "file", require_results, optimization_mode = "favor_size")
sb_put_byte :: proc(ctx: ^Inspect_Ctx, b: u8) -> tape.Error {
	sb_reserve(ctx, 1) or_return
	append(&ctx.sb.buf, b) or_return
	return nil
}

@(private = "file", require_results, optimization_mode = "favor_size")
sb_put_i64 :: proc(ctx: ^Inspect_Ctx, v: i64) -> tape.Error {
	tmp: [24]u8
	k := spell.put_i64(raw_data(tmp[:]), v)
	return sb_put_str(ctx, string(tmp[:k]))
}

@(private = "file", rodata)
TIME_UNIT_SHORT := [Time_Unit]string{
	.Second      = "s",
	.Millisecond = "ms",
	.Microsecond = "us",
	.Nanosecond  = "ns",
}

@(private = "file", rodata)
FLOAT_PREC_NAME := [Float_Precision]string{
	.Half   = "float16",
	.Single = "float32",
	.Double = "float64",
}

// Formats an Arrow `Field` type signature into `ctx.sb` (schema depth is already capped at 64 during decode).
@(private = "file", require_results, optimization_mode = "favor_size")
format_arrow_type :: proc(ctx: ^Inspect_Ctx, f: ^Field) -> tape.Error {
	tape.step_charge(&ctx.steps, ctx.budget.steps) or_return
	if f.has_dict {
		sb_put_str(ctx, "dictionary<values=") or_return
		val_f := f^
		val_f.has_dict = false
		format_arrow_type(ctx, &val_f) or_return
		sb_put_str(ctx, ", indices=") or_return
		sb_put_str(ctx, "int" if f.dict_signed else "uint") or_return
		sb_put_i64(ctx, i64(f.dict_index_bits)) or_return
		if f.dict_ordered {
			sb_put_str(ctx, ", ordered") or_return
		}
		return sb_put_byte(ctx, '>')
	}
	#partial switch f.kind {
	case .Null:   return sb_put_str(ctx, "null")
	case .Bool:   return sb_put_str(ctx, "bool")
	case .Int:
		sb_put_str(ctx, "int" if f.is_signed else "uint") or_return
		return sb_put_i64(ctx, i64(f.bit_width))
	case .Floating_Point:
		return sb_put_str(ctx, FLOAT_PREC_NAME[f.precision])
	case .Binary:       return sb_put_str(ctx, "binary")
	case .Large_Binary: return sb_put_str(ctx, "large_binary")
	case .Utf8:         return sb_put_str(ctx, "utf8")
	case .Large_Utf8:   return sb_put_str(ctx, "large_utf8")
	case .Fixed_Size_Bin:
		sb_put_str(ctx, "fixed_size_binary[") or_return
		sb_put_i64(ctx, i64(f.bit_width)) or_return
		return sb_put_byte(ctx, ']')
	case .Decimal:
		sb_put_str(ctx, "decimal256(" if f.bit_width == 256 else "decimal128(") or_return
		sb_put_i64(ctx, i64(f.dec_prec)) or_return
		sb_put_str(ctx, ", ") or_return
		sb_put_i64(ctx, i64(f.dec_scale)) or_return
		return sb_put_byte(ctx, ')')
	case .Date:
		return sb_put_str(ctx, "date32[day]" if f.date_unit == .Day else "date64[ms]")
	case .Time:
		sb_put_str(ctx, "time32[" if f.bit_width == 32 else "time64[") or_return
		sb_put_str(ctx, TIME_UNIT_SHORT[f.time_unit]) or_return
		return sb_put_byte(ctx, ']')
	case .Timestamp:
		sb_put_str(ctx, "timestamp[") or_return
		sb_put_str(ctx, TIME_UNIT_SHORT[f.time_unit]) or_return
		if len(f.timezone) > 0 {
			sb_put_str(ctx, ", ") or_return
			sb_put_str(ctx, f.timezone) or_return
		}
		return sb_put_byte(ctx, ']')
	case .List, .Large_List:
		sb_put_str(ctx, "list<" if f.kind == .List else "large_list<") or_return
		if len(f.children) > 0 {
			format_arrow_type(ctx, &f.children[0]) or_return
		}
		return sb_put_byte(ctx, '>')
	case .Fixed_Size_List:
		sb_put_str(ctx, "fixed_size_list<") or_return
		if len(f.children) > 0 {
			format_arrow_type(ctx, &f.children[0]) or_return
		}
		sb_put_str(ctx, ">[") or_return
		sb_put_i64(ctx, i64(f.bit_width)) or_return
		return sb_put_byte(ctx, ']')
	case .Struct:
		sb_put_str(ctx, "struct<") or_return
		for &c, i in f.children {
			if i > 0 {
				sb_put_str(ctx, ", ") or_return
			}
			sb_put_str(ctx, c.name) or_return
			sb_put_str(ctx, ": ") or_return
			format_arrow_type(ctx, &c) or_return
		}
		return sb_put_byte(ctx, '>')
	case .Map:
		sb_put_str(ctx, "map<") or_return
		if len(f.children) == 1 && len(f.children[0].children) == 2 {
			format_arrow_type(ctx, &f.children[0].children[0]) or_return
			sb_put_str(ctx, ", ") or_return
			format_arrow_type(ctx, &f.children[0].children[1]) or_return
		}
		return sb_put_byte(ctx, '>')
	}
	return sb_put_str(ctx, "unknown")
}
