package arrow

import "base:intrinsics"
import "base:runtime"
import "core:compress/lz4"
import "stury:lib/base/spell"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Column-major tabular writer fast path, bit-exact inline decimal parsers,
// and RecordBatch buffer planning / zero-copy streaming / compressed collection.

@(private = "file", rodata)
FAST_POW10_F64 := [16]f64{
	1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7,
	1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15,
}

// Fast inline parser for unheld RFC 8259 decimal integers of 1..18 bytes (fallback to `spell.number_strict`).
@(private, require_results)
fast_parse_i64 :: #force_inline proc "contextless" (src: []u8, t: tape.Node) -> (v: i64, ok: bool) #no_bounds_check {
	n := int(t.n)
	if t.spelling & (tape.NUMBER_KIND | tape.SPELLING_DECODE) != 0 || n == 0 || n > 18 {
		return 0, false
	}
	p := raw_data(src)[t.lo:]
	i := 0
	neg := false
	if p[0] == '-' {
		if n < 2 { return 0, false }
		neg = true
		i = 1
	}
	d0 := p[i] - '0'
	if d0 > 9 { return 0, false }
	if d0 == 0 {
		return 0, i + 1 == n
	}
	acc := u64(d0)
	for i += 1; i < n; i += 1 {
		d := p[i] - '0'
		if d > 9 { return 0, false }
		acc = acc * 10 + u64(d)
	}
	return -i64(acc) if neg else i64(acc), true
}

// Bit-exact inline parser for unheld RFC 8259 decimal numbers with <= 15 total digits and no exponent:
// both `sig` (< 10^15 < 2^53) and `10^frac_digits` (frac_digits <= 15) are exact in f64, so one hardware
// `fdiv` yields the exact IEEE-754 rounded result identical to `spell.number_strict`.
@(private, require_results)
fast_parse_f64 :: #force_inline proc "contextless" (src: []u8, t: tape.Node) -> (bits: u64, ok: bool) #no_bounds_check {
	n := int(t.n)
	if t.spelling & (tape.NUMBER_KIND | tape.SPELLING_DECODE) != 0 || n == 0 || n > 17 {
		return 0, false
	}
	p := raw_data(src)[t.lo:]
	i := 0
	neg := false
	if p[0] == '-' {
		if n < 2 { return 0, false }
		neg = true
		i = 1
	}
	d0 := p[i] - '0'
	if d0 > 9 { return 0, false }
	sig := u64(d0)
	digits := 1
	i += 1
	if d0 == 0 {
		if i == n {
			return 0, true // "0" and "-0" both come from `.Int(0)` -> +0.0
		}
		if p[i] != '.' {
			return 0, false
		}
	}
	for i < n {
		c := p[i]
		d := c - '0'
		if d <= 9 {
			sig = sig * 10 + u64(d)
			digits += 1
			i += 1
			continue
		}
		if c == '.' {
			break
		}
		return 0, false
	}
	if i == n {
		if digits > 15 { return 0, false }
		v := f64(sig)
		return transmute(u64)(-v if neg else v), true
	}
	i += 1 // skip '.'
	if i >= n { return 0, false }
	frac_digits := 0
	for i < n {
		d := p[i] - '0'
		if d > 9 { return 0, false }
		sig = sig * 10 + u64(d)
		frac_digits += 1
		i += 1
	}
	if digits + frac_digits > 15 {
		return 0, false
	}
	v := f64(sig) / FAST_POW10_F64[frac_digits]
	return transmute(u64)(-v if neg else v), true
}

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
						if t.kind != .Number { return ops_write.Refused{at, .No_Spelling} }
						v: i64
						if strict_num {
							sp := t.spelling
							if sp & (tape.NUMBER_KIND | tape.NUMBER_EXP | tape.NUMBER_POINT) == 0 {
								idig, fdig := tape.number_digits(sp)
								if fdig == 0 && idig > 0 && idig <= 18 {
									num, nok := spell.number_int(src, t.lo, t.lo + u64(t.n), idig)
									if nok && num.kind == .Int {
										v = i64(num.bits)
										if cb.null_count > 0 {
											set_bitmap_bit(&cb.validity, k, true, batch_rows) or_return
										}
										dst[k] = i64le(v)
										at += stride
										continue
									}
								}
							}
							if fv, fok := fast_parse_i64(src, t); fok {
								v = fv
							} else {
								num, nok := spell.number_strict(src, t.lo, t.lo + u64(t.n))
								if !nok || num.kind != .Int { return ops_write.Refused{at, .No_Spelling} }
								v = i64(num.bits)
							}
						} else {
							num, nok := tape.node_number(doc, at)
							if !nok || num.kind != .Int { return ops_write.Refused{at, .No_Spelling} }
							v = i64(num.bits)
						}
						if cb.null_count > 0 {
							set_bitmap_bit(&cb.validity, k, true, batch_rows) or_return
						}
						dst[k] = i64le(v)
					}
					at += stride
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
						if strict_num {
							if fv, fok := fast_parse_i64(src, t); fok {
								if fv < 0 { return ops_write.Refused{at, .No_Spelling} }
								u = u64(fv)
							} else {
								num, nok := spell.number_strict(src, t.lo, t.lo + u64(t.n))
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
							}
						} else {
							num, nok := tape.node_number(doc, at)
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
					bits: u64
					if strict_num {
						sp := t.spelling
						if sp & (tape.NUMBER_KIND | tape.NUMBER_EXP | tape.NUMBER_POINT) == 0 {
							idig, fdig := tape.number_digits(sp)
							if idig > 0 && idig < 31 && fdig > 0 && fdig < 31 {
								num := spell.number_fraction(src, t.lo, t.lo + u64(t.n), idig, fdig)
								if num.kind == .Float {
									if cb.null_count > 0 {
										set_bitmap_bit(&cb.validity, k, true, batch_rows) or_return
									}
									dst[k] = u64le(num.bits)
									at += stride
									continue
								}
							} else if fdig == 0 && idig > 0 && idig <= 18 {
								num, nok := spell.number_int(src, t.lo, t.lo + u64(t.n), idig)
								if nok && num.kind == .Int {
									if cb.null_count > 0 {
										set_bitmap_bit(&cb.validity, k, true, batch_rows) or_return
									}
									dst[k] = u64le(transmute(u64)f64(i64(num.bits)))
									at += stride
									continue
								}
							}
						}
						if fb, fok := fast_parse_f64(src, t); fok {
							bits = fb
						} else {
							num, nok := spell.number_strict(src, t.lo, t.lo + u64(t.n))
							if !nok { return ops_write.Refused{at, .No_Spelling} }
							switch num.kind {
							case .Int:   bits = transmute(u64)f64(i64(num.bits))
							case .Uint:  bits = transmute(u64)f64(num.bits)
							case .Float: bits = num.bits
							case .Wide:  return ops_write.Refused{at, .No_Spelling}
							}
						}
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
					if cb.null_count > 0 {
						set_bitmap_bit(&cb.validity, k, true, batch_rows) or_return
					}
					dst[k] = u64le(bits)
				}
				at += stride
			}
			cb.length = i64(batch_rows)
			return nil
		}

	case .Bool:
		nbytes := (batch_rows + 7) >> 3
		resize(&cb.values, nbytes) or_return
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
						if t.kind != .String && t.kind != .Plain { return ops_write.Refused{at, .No_Spelling} }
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

// Plans uncompressed `Field_Node` and 8-byte aligned `Buffer_Desc` metadata without copying payload bytes.
@(private)
plan_builder_buffers :: proc(
	cb: ^Col_Builder,
	nodes_out: ^[dynamic]Field_Node,
	bufs_out: ^[dynamic]Buffer_Desc,
	cur_off: ^i64,
) -> runtime.Allocator_Error {
	append(nodes_out, Field_Node{length = cb.length, null_count = cb.null_count}) or_return

	plan_buf :: #force_inline proc(n: int, bufs_out: ^[dynamic]Buffer_Desc, cur_off: ^i64) -> runtime.Allocator_Error {
		cur_off^ = (cur_off^ + 7) & ~i64(7)
		append(bufs_out, Buffer_Desc{offset = cur_off^, length = i64(n)}) or_return
		cur_off^ += i64(n)
		return nil
	}

	val_len := len(cb.validity) if cb.null_count > 0 else 0
	#partial switch cb.field.kind {
	case .Null:
	case .Struct:
		plan_buf(val_len, bufs_out, cur_off) or_return
		for &ch in cb.children {
			plan_builder_buffers(&ch, nodes_out, bufs_out, cur_off) or_return
		}
	case .List:
		plan_buf(val_len, bufs_out, cur_off) or_return
		plan_buf(len(cb.values), bufs_out, cur_off) or_return
		for &ch in cb.children {
			plan_builder_buffers(&ch, nodes_out, bufs_out, cur_off) or_return
		}
	case .Utf8, .Binary:
		plan_buf(val_len, bufs_out, cur_off) or_return
		plan_buf(len(cb.values), bufs_out, cur_off) or_return
		plan_buf(len(cb.data), bufs_out, cur_off) or_return
	case:
		plan_buf(val_len, bufs_out, cur_off) or_return
		plan_buf(len(cb.values), bufs_out, cur_off) or_return
	}
	return nil
}

// Streams uncompressed column buffers directly to `out` with 8-byte alignment matching `plan_builder_buffers`.
@(private)
stream_builder_buffers :: proc(out: ^ops_write.Out, cb: ^Col_Builder, cur_off: ^i64) {
	put_buf :: #force_inline proc(out: ^ops_write.Out, raw: []u8, cur_off: ^i64) {
		pad := int((-cur_off^) & 7)
		if pad > 0 {
			zeros: [8]u8
			ops_write.put(out, zeros[:pad])
			cur_off^ += i64(pad)
		}
		if len(raw) > 0 {
			ops_write.put(out, raw)
			cur_off^ += i64(len(raw))
		}
	}

	val_slice := cb.validity[:] if cb.null_count > 0 else nil
	#partial switch cb.field.kind {
	case .Null:
	case .Struct:
		put_buf(out, val_slice, cur_off)
		for &ch in cb.children {
			stream_builder_buffers(out, &ch, cur_off)
		}
	case .List:
		put_buf(out, val_slice, cur_off)
		put_buf(out, cb.values[:], cur_off)
		for &ch in cb.children {
			stream_builder_buffers(out, &ch, cur_off)
		}
	case .Utf8, .Binary:
		put_buf(out, val_slice, cur_off)
		put_buf(out, cb.values[:], cur_off)
		put_buf(out, cb.data[:], cur_off)
	case:
		put_buf(out, val_slice, cur_off)
		put_buf(out, cb.values[:], cur_off)
	}
}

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
	append(nodes_out, Field_Node{length = cb.length, null_count = cb.null_count}) or_return

	push_buf :: proc(raw: []u8, bufs_out: ^[dynamic]Buffer_Desc, body: ^[dynamic]u8, comp_buf: ^[dynamic]u8, comp: Compression_Codec, a: runtime.Allocator) -> runtime.Allocator_Error {
		// Align body offset to 8 bytes.
		pad := (-len(body^)) & 7
		if pad > 0 {
			zeros: [8]u8
			append(body, ..zeros[:pad]) or_return
		}
		off := i64(len(body^))
		if len(raw) == 0 {
			append(bufs_out, Buffer_Desc{offset = off, length = 0}) or_return
			return nil
		}
		if comp == .None {
			append(body, ..raw) or_return
			append(bufs_out, Buffer_Desc{offset = off, length = i64(len(raw))}) or_return
			return nil
		}
		// Arrow IPC compressed buffer: 8-byte i64le uncompressed length (or -1 if stored raw) + compressed payload.
		clear(comp_buf)
		comp_ok := false
		#partial switch comp {
		case .LZ4_Frame:
			if lerr := lz4.compress_frame(comp_buf, raw, allocator = a); lerr == nil {
				comp_ok = true
			} else if _, is_oom := lerr.(runtime.Allocator_Error); is_oom {
				return .Out_Of_Memory
			}
		case .Zstd:
			zerr := zstd.compress_into(comp_buf, raw, {level = 1}, a)
			if zerr == .None {
				comp_ok = true
			} else if zerr == .Out_Of_Memory {
				return .Out_Of_Memory
			}
		}
		hdr: [8]u8 = ---
		if !comp_ok || len(comp_buf^) >= len(raw) {
			// Store uncompressed with -1 header when compression does not shrink.
			intrinsics.unaligned_store((^i64le)(&hdr[0]), i64le(-1))
			append(body, ..hdr[:]) or_return
			append(body, ..raw) or_return
			append(bufs_out, Buffer_Desc{offset = off, length = i64(8 + len(raw))}) or_return
			return nil
		}
		intrinsics.unaligned_store((^i64le)(&hdr[0]), i64le(i64(len(raw))))
		append(body, ..hdr[:]) or_return
		append(body, ..comp_buf[:]) or_return
		append(bufs_out, Buffer_Desc{offset = off, length = i64(8 + len(comp_buf^))}) or_return
		return nil
	}

	val_slice := cb.validity[:] if cb.null_count > 0 else nil
	#partial switch cb.field.kind {
	case .Null:
		// 0 buffers
	case .Struct:
		push_buf(val_slice, bufs_out, body, comp_buf, compression, a) or_return
		for &ch in cb.children {
			collect_builder_buffers(&ch, nodes_out, bufs_out, body, comp_buf, compression, a) or_return
		}
	case .List:
		push_buf(val_slice, bufs_out, body, comp_buf, compression, a) or_return
		push_buf(cb.values[:], bufs_out, body, comp_buf, compression, a) or_return
		for &ch in cb.children {
			collect_builder_buffers(&ch, nodes_out, bufs_out, body, comp_buf, compression, a) or_return
		}
	case .Utf8, .Binary:
		push_buf(val_slice, bufs_out, body, comp_buf, compression, a) or_return
		push_buf(cb.values[:], bufs_out, body, comp_buf, compression, a) or_return
		push_buf(cb.data[:], bufs_out, body, comp_buf, compression, a) or_return
	case:
		push_buf(val_slice, bufs_out, body, comp_buf, compression, a) or_return
		push_buf(cb.values[:], bufs_out, body, comp_buf, compression, a) or_return
	}
	return nil
}
