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

@(private = "file", require_results)
bump_inspect_steps :: #force_inline proc "contextless" (ctx: ^Inspect_Ctx, n: u64 = 1) -> tape.Error {
	return tape.step_charge(&ctx.steps, ctx.budget.steps, n)
}

// Inspects an Arrow IPC File or Stream buffer by reading only schema and RecordBatch headers.
// Note: Arrow IPC inputs containing DictionaryBatches are rejected with `.Unsupported_Type` (matching `build`/`validate`).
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
	_, meta := open_meta(src, spec, opts, allocator, check_dups = false, mem_used_out = &ctx.mem_used) or_return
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
		cols := alloc_slice(Column_Info, ncols, allocator) or_return
		info.columns = cols
		ctx.sb = strings.builder_make(allocator)
		defer strings.builder_destroy(&ctx.sb)

		node_idx := 0
		for &fld, ci in meta.schema.fields {
			bump_inspect_steps(&ctx) or_return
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

			nulls := i64(0)
			for &rb in meta.batches {
				bump_inspect_steps(&ctx) or_return
				if node_idx < len(rb.nodes) {
					nulls += rb.nodes[node_idx].null_count
				}
			}
			col.null_count = nulls
			cn, _ := field_layout_counts(&fld)
			node_idx += cn
		}
	}

	if len(meta.batches) > 0 {
		tape.charge_meta_mem(&ctx.mem_used, u64(len(meta.batches)) * size_of(Batch_Info), opts.budget, 0) or_return
		batches := alloc_slice(Batch_Info, len(meta.batches), allocator) or_return
		info.batches = batches
		for &rb, bi in meta.batches {
			bump_inspect_steps(&ctx) or_return
			batches[bi] = {
				num_rows    = rb.length,
				body_length = rb.body_length,
				compression = rb.compression,
			}
		}
	}

	return info, nil
}

@(private = "file", require_results)
sb_charge_growth :: #force_inline proc "contextless" (ctx: ^Inspect_Ctx, add: u64) -> tape.Error {
	cur := u64(len(ctx.sb.buf))
	if add > max(u64) - cur {
		return tape.Exceeded{at = 0, kind = .Memory}
	}
	next := max(cur + add, u64(cap(ctx.sb.buf)))
	if next > ctx.sb_peak {
		tape.charge_meta_mem(&ctx.mem_used, next - ctx.sb_peak, ctx.budget, 0) or_return
		ctx.sb_peak = next
	}
	return nil
}

@(private = "file", require_results)
sb_charge_cap :: #force_inline proc "contextless" (ctx: ^Inspect_Ctx) -> tape.Error {
	c := u64(cap(ctx.sb.buf))
	if c > ctx.sb_peak {
		tape.charge_meta_mem(&ctx.mem_used, c - ctx.sb_peak, ctx.budget, 0) or_return
		ctx.sb_peak = c
	}
	return nil
}

@(private = "file", require_results, optimization_mode = "favor_size")
sb_put_str :: proc(ctx: ^Inspect_Ctx, s: string) -> tape.Error {
	if len(s) == 0 { return nil }
	sb_charge_growth(ctx, u64(len(s))) or_return
	append(&ctx.sb.buf, ..transmute([]u8)s) or_return
	return sb_charge_cap(ctx)
}

@(private = "file", require_results, optimization_mode = "favor_size")
sb_put_byte :: proc(ctx: ^Inspect_Ctx, b: u8) -> tape.Error {
	sb_charge_growth(ctx, 1) or_return
	append(&ctx.sb.buf, b) or_return
	return sb_charge_cap(ctx)
}

@(private = "file", require_results, optimization_mode = "favor_size")
sb_put_i64 :: proc(ctx: ^Inspect_Ctx, v: i64) -> tape.Error {
	tmp: [24]u8
	k := spell.put_i64(raw_data(tmp[:]), v)
	return sb_put_str(ctx, string(tmp[:k]))
}

@(private = "file", require_results, optimization_mode = "favor_size")
time_unit_short :: proc "contextless" (u: Time_Unit) -> string {
	switch u {
	case .Second:      return "s"
	case .Millisecond: return "ms"
	case .Microsecond: return "us"
	case .Nanosecond:  return "ns"
	}
	return "us"
}

// Formats an Arrow `Field` type signature into `ctx.sb` (schema depth is already capped at 64 during decode).
@(private = "file", require_results, optimization_mode = "favor_size")
format_arrow_type :: proc(ctx: ^Inspect_Ctx, f: ^Field) -> tape.Error {
	bump_inspect_steps(ctx) or_return
	#partial switch f.kind {
	case .Null:   return sb_put_str(ctx, "null")
	case .Bool:   return sb_put_str(ctx, "bool")
	case .Int:
		sb_put_str(ctx, "int" if f.is_signed else "uint") or_return
		return sb_put_i64(ctx, i64(f.bit_width))
	case .Floating_Point:
		switch f.precision {
		case .Half:   return sb_put_str(ctx, "float16")
		case .Single: return sb_put_str(ctx, "float32")
		case .Double: return sb_put_str(ctx, "float64")
		}
		return sb_put_str(ctx, "float64")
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
		sb_put_str(ctx, time_unit_short(f.time_unit)) or_return
		return sb_put_byte(ctx, ']')
	case .Timestamp:
		sb_put_str(ctx, "timestamp[") or_return
		sb_put_str(ctx, time_unit_short(f.time_unit)) or_return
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
