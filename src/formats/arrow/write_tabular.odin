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
	strict_num := not_held && doc.format != nil && doc.format.number == tape.number_strict

	#partial switch cb.field.kind {
	case .Int:
		if cb.field.bit_width == 64 && batch_rows <= max(int) / 8 {
			non_zero_resize(&cb.values, batch_rows * 8) or_return
			if cb.field.is_signed {
				fill_i64 :: #force_inline proc(cb: ^Col_Builder, doc: ^tape.Document, nodes: [^]tape.Node, src: []u8, first_cell, stride: tape.Node_Index, batch_rows: int, $STRICT: bool) -> Write_Error #no_bounds_check {
					dst := ([^]i64le)(raw_data(cb.values))
					at := first_cell
					for k in 0 ..< batch_rows {
						t := nodes[at]
						if t.kind == .Null {
							if !cb.field.nullable { return ops_write.Refused{at, .No_Spelling} }
							cb.null_count += 1
							validity_mark_null(cb, k) or_return
							dst[k] = 0
						} else {
							if intrinsics.expect(t.kind != .Number, false) { return ops_write.Refused{at, .No_Spelling} }
							v: i64
							when STRICT {
								fok: bool
								v, fok = parse_strict_i64(src, t)
								if intrinsics.expect(!fok, false) { return ops_write.Refused{at, .No_Spelling} }
							} else {
								num, nok := tape.node_number(doc, at)
								if !nok || num.kind != .Int { return ops_write.Refused{at, .No_Spelling} }
								v = i64(num.bits)
							}
							if intrinsics.expect(cb.null_count > 0, false) {
								set_bitmap_bit(&cb.validity, k, true, batch_rows) or_return
							}
							dst[k] = i64le(v)
						}
						at += stride
					}
					return nil
				}
				if strict_num {
					fill_i64(cb, doc, nodes, src, first_cell, stride, batch_rows, true) or_return
				} else {
					fill_i64(cb, doc, nodes, src, first_cell, stride, batch_rows, false) or_return
				}
			} else {
				dst := ([^]u64le)(raw_data(cb.values))
				at := first_cell
				for k in 0 ..< batch_rows {
					t := nodes[at]
					if t.kind == .Null {
						if !cb.field.nullable { return ops_write.Refused{at, .No_Spelling} }
						cb.null_count += 1
						validity_mark_null(cb, k) or_return
						dst[k] = 0
					} else {
						if t.kind != .Number { return ops_write.Refused{at, .No_Spelling} }
						u: u64
						if strict_num && t.spelling & tape.NUMBER_KIND == 0 {
							if fv, fok := spell.integer_short(src, t.lo, t.lo + u64(t.n)); fok {
								if fv < 0 { return ops_write.Refused{at, .No_Spelling} }
								u = u64(fv)
								if cb.null_count > 0 {
									set_bitmap_bit(&cb.validity, k, true, batch_rows) or_return
								}
								dst[k] = u64le(u)
								at += stride
								continue
							}
						}
						num: spell.Number
						nok: bool
						if strict_num {
							num, nok = spell.number_strict(src, t.lo, t.lo + u64(t.n))
						} else {
							num, nok = tape.node_number(doc, at)
						}
						if !nok { return ops_write.Refused{at, .No_Spelling} }
						#partial switch num.kind {
						case .Int:
							if i64(num.bits) < 0 { return ops_write.Refused{at, .No_Spelling} }
							u = num.bits
						case .Uint:
							u = num.bits
						case:
							return ops_write.Refused{at, .No_Spelling}
						}
						if cb.null_count > 0 {
							set_bitmap_bit(&cb.validity, k, true, batch_rows) or_return
						}
						dst[k] = u64le(u)
					}
					at += stride
				}
			}
			cb.length = i64(batch_rows)
			return nil
		}

	case .Floating_Point:
		if cb.field.precision == .Double && batch_rows <= max(int) / 8 {
			non_zero_resize(&cb.values, batch_rows * 8) or_return
			fill_f64 :: #force_inline proc(cb: ^Col_Builder, doc: ^tape.Document, nodes: [^]tape.Node, src: []u8, first_cell, stride: tape.Node_Index, batch_rows: int, $STRICT: bool) -> Write_Error #no_bounds_check {
				dst := ([^]u64le)(raw_data(cb.values))
				at := first_cell
				for k in 0 ..< batch_rows {
					t := nodes[at]
					if t.kind == .Null {
						if !cb.field.nullable { return ops_write.Refused{at, .No_Spelling} }
						cb.null_count += 1
						validity_mark_null(cb, k) or_return
						dst[k] = 0
					} else {
						if intrinsics.expect(t.kind != .Number, false) { return ops_write.Refused{at, .No_Spelling} }
						bits: u64
						when STRICT {
							fok: bool
							bits, fok = parse_strict_f64_bits(src, t)
							if intrinsics.expect(!fok, false) { return ops_write.Refused{at, .No_Spelling} }
						} else {
							num, nok := tape.node_number(doc, at)
							if !nok { return ops_write.Refused{at, .No_Spelling} }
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
						dst[k] = u64le(bits)
					}
					at += stride
				}
				return nil
			}
			if strict_num {
				fill_f64(cb, doc, nodes, src, first_cell, stride, batch_rows, true) or_return
			} else {
				fill_f64(cb, doc, nodes, src, first_cell, stride, batch_rows, false) or_return
			}
			cb.length = i64(batch_rows)
			return nil
		}

	case .Bool:
		nbytes := (batch_rows + 7) >> 3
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
			offs[0] = 0
			at := first_cell
			src_p := raw_data(src)
			for k in 0 ..< batch_rows {
				t := nodes[at]
				if t.kind == .Null {
					if !cb.field.nullable { return ops_write.Refused{at, .No_Spelling} }
					cb.null_count += 1
					validity_mark_null(cb, k) or_return
					offs[k + 1] = i32le(len(cb.data))
				} else {
					if is_utf8 {
						if t.kind != .String && t.kind != .Plain {
							if doc.format != nil && doc.format.options == .Dsv && (t.kind == .Number || t.kind == .True || t.kind == .False) {
								if cb.null_count > 0 { set_bitmap_bit(&cb.validity, k, true, batch_rows) or_return }
								s := "true" if t.kind == .True else ("false" if t.kind == .False else (string(src[t.lo:][:t.n]) if not_held else string(tape.span_bytes(doc, t.lo, t.n))))
								if u64(len(cb.data)) + u64(len(s)) > u64(max(i32)) { return ops_write.Refused{at, .No_Spelling} }
								if len(s) > 0 { push_bytes(&cb.data, raw_data(s), len(s)) or_return }
								offs[k + 1] = i32le(len(cb.data))
								at += stride
								continue
							}
							return ops_write.Refused{at, .No_Spelling}
						}
					} else {
						if t.kind != .Bytes && t.kind != .String && t.kind != .Plain { return ops_write.Refused{at, .No_Spelling} }
					}
					if cb.null_count > 0 {
						set_bitmap_bit(&cb.validity, k, true, batch_rows) or_return
					}
					if not_held && t.spelling & tape.SPELLING_DECODE == 0 {
						n := int(t.n)
						if u64(len(cb.data)) + u64(n) > u64(max(i32)) {
							return ops_write.Refused{at, .No_Spelling}
						}
						if n > 0 {
							push_bytes(&cb.data, src_p[t.lo:], n) or_return
						}
					} else {
						s, st := tape.decode_text_into(doc, at, text_scratch)
						if st == .Out_Of_Memory { return runtime.Allocator_Error.Out_Of_Memory }
						if st != .Ok || u64(len(cb.data)) + u64(len(s)) > u64(max(i32)) {
							return ops_write.Refused{at, .No_Spelling}
						}
						if len(s) > 0 {
							push_bytes(&cb.data, raw_data(s), len(s)) or_return
						}
					}
					offs[k + 1] = i32le(len(cb.data))
				}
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
		clear(c.comp_buf)
		comp_ok := false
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
