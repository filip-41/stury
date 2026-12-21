package arrow

import "base:intrinsics"
import "base:runtime"
import "core:compress/lz4"
import "stury:lib/base/spell"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Column-major tabular writer fast path and RecordBatch buffer planning / zero-copy streaming / compressed collection.

// Column-major encoder for a contiguous uniform tabular batch (`row_at[k] = first_row + k * stride`).
@(private, require_results)
append_tabular_column :: proc(
	cb: ^Col_Builder,
	doc: ^tape.Document,
	first_cell: tape.Node_Index,
	stride: tape.Node_Index,
	batch_rows: int,
	text_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
) -> Write_Error #no_bounds_check {
	if batch_rows == 0 {
		return nil
	}
	nodes := raw_data(doc.nodes)
	src := doc.src
	not_held := .Held not_in doc.flags
	fast_num := tape.has_fast_text_numbers(doc)

	Num_Col_Kind :: enum u8 { I64, U64, F64 }
	fill_num_col :: #force_inline proc(
		cb: ^Col_Builder, doc: ^tape.Document, nodes: [^]tape.Node, src: []u8,
		first_cell, stride: tape.Node_Index, batch_rows: int,
		$KIND: Num_Col_Kind, $FAST: bool,
	) -> Write_Error #no_bounds_check {
		dst := ([^]u64le)(raw_data(cb.values))
		at := first_cell
		for k in 0 ..< batch_rows {
			t := nodes[at]
			if t.kind == .Null {
				if !cb.field.nullable { return ops_write.Refused{at, .No_Spelling} }
				cb.null_count += 1
				validity_mark_null(cb, k) or_return
				intrinsics.unaligned_store(&dst[k], u64le(0))
			} else {
				if intrinsics.expect(t.kind != .Number, false) { return ops_write.Refused{at, .No_Spelling} }
				num: spell.Number
				when FAST {
					num = tape.fast_json_number(doc, src, t)
				} else {
					nok: bool
					num, nok = tape.node_number(doc, at)
					if !nok { return ops_write.Refused{at, .No_Spelling} }
				}
				bits: u64
				when KIND == .I64 {
					if intrinsics.expect(num.kind != .Int, false) { return ops_write.Refused{at, .No_Spelling} }
					bits = num.bits
				} else when KIND == .U64 {
					if num.kind == .Int {
						if i64(num.bits) < 0 { return ops_write.Refused{at, .No_Spelling} }
						bits = num.bits
					} else if num.kind == .Uint {
						bits = num.bits
					} else {
						return ops_write.Refused{at, .No_Spelling}
					}
				} else {
					switch num.kind {
					case .Int:   bits = transmute(u64)f64(i64(num.bits))
					case .Uint:  bits = transmute(u64)f64(num.bits)
					case .Float: bits = num.bits
					case .Wide:  return ops_write.Refused{at, .No_Spelling}
					}
				}
				if intrinsics.expect(cb.null_count > 0, false) {
					set_bitmap_bit(&cb.validity, k, true, batch_rows) or_return
				}
				intrinsics.unaligned_store(&dst[k], u64le(bits))
			}
			at += stride
		}
		return nil
	}

	#partial switch cb.field.kind {
	case .Int:
		if cb.field.bit_width == 64 && batch_rows <= max(int) / 8 {
			non_zero_resize(&cb.values, batch_rows * 8) or_return
			if cb.field.is_signed {
				if fast_num { fill_num_col(cb, doc, nodes, src, first_cell, stride, batch_rows, .I64, true) or_return }
				else        { fill_num_col(cb, doc, nodes, src, first_cell, stride, batch_rows, .I64, false) or_return }
			} else {
				if fast_num { fill_num_col(cb, doc, nodes, src, first_cell, stride, batch_rows, .U64, true) or_return }
				else        { fill_num_col(cb, doc, nodes, src, first_cell, stride, batch_rows, .U64, false) or_return }
			}
			cb.length = i64(batch_rows)
			return nil
		}

	case .Floating_Point:
		if cb.field.precision == .Double && batch_rows <= max(int) / 8 {
			non_zero_resize(&cb.values, batch_rows * 8) or_return
			if fast_num { fill_num_col(cb, doc, nodes, src, first_cell, stride, batch_rows, .F64, true) or_return }
			else        { fill_num_col(cb, doc, nodes, src, first_cell, stride, batch_rows, .F64, false) or_return }
			cb.length = i64(batch_rows)
			return nil
		}

	case .Bool:
		nbytes := (batch_rows >> 3) + int(batch_rows & 7 != 0)
		non_zero_resize(&cb.values, nbytes) or_return
		runtime.mem_zero(raw_data(cb.values), nbytes)
		vals_p := raw_data(cb.values)
		at := first_cell
		for k in 0 ..< batch_rows {
			t := nodes[at]
			if t.kind == .Null {
				if !cb.field.nullable { return ops_write.Refused{at, .No_Spelling} }
				cb.null_count += 1
				validity_mark_null(cb, k) or_return
			} else {
				if t.kind != .True && t.kind != .False { return ops_write.Refused{at, .No_Spelling} }
				if cb.null_count > 0 {
					set_bitmap_bit(&cb.validity, k, true, batch_rows) or_return
				}
				if t.kind == .True {
					vals_p[k >> 3] |= u8(1) << uint(k & 7)
				}
			}
			at += stride
		}
		cb.length = i64(batch_rows)
		return nil

	case .Utf8, .Binary:
		if batch_rows < max(int) / 4 {
			is_utf8 := cb.field.kind == .Utf8
			non_zero_resize(&cb.values, (batch_rows + 1) * 4) or_return
			offs := ([^]i32le)(raw_data(cb.values))
			intrinsics.unaligned_store(&offs[0], i32le(0))
			at := first_cell
			for k in 0 ..< batch_rows {
				t := nodes[at]
				if t.kind == .Null {
					if !cb.field.nullable { return ops_write.Refused{at, .No_Spelling} }
					cb.null_count += 1
					validity_mark_null(cb, k) or_return
				} else {
					if cb.null_count > 0 {
						set_bitmap_bit(&cb.validity, k, true, batch_rows) or_return
					}
					append_varbin_cell(cb, doc, at, t, not_held, is_utf8, text_scratch) or_return
				}
				intrinsics.unaligned_store(&offs[k + 1], i32le(len(cb.data)))
				at += stride
			}
			cb.length = i64(batch_rows)
			return nil
		}
	}

	at := first_cell
	for _ in 0 ..< batch_rows {
		col_append_node(cb, doc, at, text_scratch, a) or_return
		at += stride
	}
	return nil
}

// Walks `cb` in Arrow IPC preorder, emitting `Field_Node`s (when `nodes_out != nil`) and calling `visit` on every buffer.
@(private = "file")
walk_builder_buffers :: proc(
	cb: ^Col_Builder,
	nodes_out: ^[dynamic]Field_Node,
	ctx: ^$C,
	$visit: proc(ctx: ^C, raw: []u8) -> runtime.Allocator_Error,
) -> runtime.Allocator_Error {
	if nodes_out != nil {
		append(nodes_out, Field_Node{length = cb.length, null_count = cb.null_count}) or_return
	}
	val_slice := cb.validity[:] if cb.null_count > 0 else nil
	#partial switch cb.field.kind {
	case .Null:
	case .Struct:
		visit(ctx, val_slice) or_return
		for &ch in cb.children {
			walk_builder_buffers(&ch, nodes_out, ctx, visit) or_return
		}
	case .List:
		visit(ctx, val_slice) or_return
		visit(ctx, cb.values[:]) or_return
		for &ch in cb.children {
			walk_builder_buffers(&ch, nodes_out, ctx, visit) or_return
		}
	case .Utf8, .Binary:
		visit(ctx, val_slice) or_return
		visit(ctx, cb.values[:]) or_return
		visit(ctx, cb.data[:]) or_return
	case:
		visit(ctx, val_slice) or_return
		visit(ctx, cb.values[:]) or_return
	}
	return nil
}

// Plans uncompressed `Field_Node` and 8-byte aligned `Buffer_Desc` metadata without copying payload bytes.
@(private)
plan_builder_buffers :: proc(cb: ^Col_Builder, nodes_out: ^[dynamic]Field_Node, bufs_out: ^[dynamic]Buffer_Desc, cur_off: ^i64) -> runtime.Allocator_Error {
	Ctx :: struct { bufs: ^[dynamic]Buffer_Desc, off: ^i64 }
	visit :: proc(c: ^Ctx, raw: []u8) -> runtime.Allocator_Error {
		c.off^ = (c.off^ + 7) & ~i64(7)
		append(c.bufs, Buffer_Desc{offset = c.off^, length = i64(len(raw))}) or_return
		c.off^ += i64(len(raw))
		return nil
	}
	ctx := Ctx{bufs_out, cur_off}
	return walk_builder_buffers(cb, nodes_out, &ctx, visit)
}

// Streams uncompressed column buffers directly to `out` with 8-byte alignment matching `plan_builder_buffers`.
@(private)
stream_builder_buffers :: proc(out: ^ops_write.Out, cb: ^Col_Builder, cur_off: ^i64) {
	Ctx :: struct { out: ^ops_write.Out, off: ^i64 }
	visit :: proc(c: ^Ctx, raw: []u8) -> runtime.Allocator_Error {
		if pad := int((-c.off^) & 7); pad > 0 {
			zeros: [8]u8
			ops_write.put(c.out, zeros[:pad])
			c.off^ += i64(pad)
		}
		if len(raw) > 0 {
			ops_write.put(c.out, raw)
			c.off^ += i64(len(raw))
		}
		return nil
	}
	ctx := Ctx{out, cur_off}
	_ = walk_builder_buffers(cb, nil, &ctx, visit)
}

// Collects compressed column buffers (`compression != .None`) into `body` with 8-byte alignment and length headers.
@(private)
collect_builder_buffers :: proc(
	cb: ^Col_Builder,
	nodes_out: ^[dynamic]Field_Node,
	bufs_out: ^[dynamic]Buffer_Desc,
	body: ^[dynamic]u8,
	comp_buf: ^[dynamic]u8,
	compression: Compression_Codec,
	a: runtime.Allocator,
) -> runtime.Allocator_Error {
	Ctx :: struct {
		bufs:        ^[dynamic]Buffer_Desc,
		body:        ^[dynamic]u8,
		comp_buf:    ^[dynamic]u8,
		compression: Compression_Codec,
		a:           runtime.Allocator,
	}
	visit :: proc(c: ^Ctx, raw: []u8) -> runtime.Allocator_Error {
		if pad := (-len(c.body^)) & 7; pad > 0 {
			zeros: [8]u8
			append(c.body, ..zeros[:pad]) or_return
		}
		off := i64(len(c.body^))
		if len(raw) == 0 {
			append(c.bufs, Buffer_Desc{offset = off, length = 0}) or_return
			return nil
		}
		// Arrow IPC compressed buffer: 8-byte i64le uncompressed length (or -1 if stored raw) + payload.
		// LZ4 frame >= 16 B, Zstd frame >= 9 B: buffers <= 16 B cannot strictly beat raw.
		comp_ok := false
		if len(raw) > 16 {
			clear(c.comp_buf)
			#partial switch c.compression {
			case .LZ4_Frame:
				if lerr := lz4.compress_frame(c.comp_buf, raw, allocator = c.a); lerr == nil {
					comp_ok = true
				} else if _, is_oom := lerr.(runtime.Allocator_Error); is_oom {
					return .Out_Of_Memory
				}
			case .Zstd:
				zerr := zstd.compress_into(c.comp_buf, raw, {level = 1}, c.a)
				if zerr == .None {
					comp_ok = true
				} else if zerr == .Out_Of_Memory {
					return .Out_Of_Memory
				}
			}
		}
		hdr: [8]u8 = ---
		payload := c.comp_buf[:] if (comp_ok && len(c.comp_buf^) < len(raw)) else raw
		hdr_val := i64(len(raw)) if (comp_ok && len(c.comp_buf^) < len(raw)) else i64(-1)
		intrinsics.unaligned_store((^i64le)(&hdr[0]), i64le(hdr_val))
		append(c.body, ..hdr[:]) or_return
		append(c.body, ..payload) or_return
		append(c.bufs, Buffer_Desc{offset = off, length = i64(8 + len(payload))}) or_return
		return nil
	}
	ctx := Ctx{bufs_out, body, comp_buf, compression, a}
	return walk_builder_buffers(cb, nodes_out, &ctx, visit)
}
