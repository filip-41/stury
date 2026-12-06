// `simd` is unused when `kernel.NO_SIMD` is true, where `scan_row_as` runs scalar byte loops.
#+vet !unused-imports
package dsv

import "base:intrinsics"
import "core:simd"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"

// 64-byte SIMD row/cell cursor for strict delimited text (RFC 4180 CSV, TSV, Plain).
// Shared by `dsv.records_scan` (batched record materialization) and `engine`'s zero-DOM tabular fast paths.

// One cell span scanned by `Row_Cursor`: `lo..hi` are the content bytes (excluding CSV quotes),
// `quoted` marks a CSV quoted cell, and `has_esc` marks CSV `""` or TSV backslash escapes.
Cell :: struct {
	lo, hi:  int,
	quoted:  bool,
	has_esc: bool,
}

// One row returned by `row_cursor_next` / `row_cursor_next_plain`.
// `lo..hi` is the row span without its trailing LF or CRLF.
Row :: struct {
	lo, hi:     int,
	had_quoted: bool,
	plain:      bool, // set by `row_cursor_next_plain`: unquoted and free of `< 0x20`, `0x7f`, `"` and `\`
}

// Stateful 64-byte SIMD cursor scanning strict delimited rows in monotonic text order.
// Tracks ASCII and quoted-cell encounters so `row_cursor_valid_utf8` skips UTF-8 validation on pure-ASCII unquoted spans.
Row_Cursor :: struct {
	blk_pos:    int,
	blk_end:    int,
	spec:       u64,
	blk_ctrl:   bool,
	non_ascii:  bool,
	had_quoted: bool,
}

// Returns a fresh `Row_Cursor` positioned before any loaded block.
@(require_results)
row_cursor_init :: #force_inline proc "contextless" () -> Row_Cursor {
	return {blk_pos = -64, blk_end = -64}
}

// Scans the next non-empty row in `src[pos^:end]` under `spec` and `delim`, filling `cells[:len(cells)]`.
// Returns `ok = false, astray = false` at EOF, or `astray = true` on any strict syntax, quote, escape, or width fault.
@(require_results)
row_cursor_next :: #force_inline proc "contextless" (
	cur: ^Row_Cursor,
	src: []u8,
	pos: ^int,
	end: int,
	spec: Spec,
	delim: u8,
	cells: []Cell,
) -> (row: Row, ok, astray: bool) #no_bounds_check {
	switch spec {
	case .Csv:   return scan_row_as(cur, src, pos, end, .Csv, delim, cells, false)
	case .Tsv:   return scan_row_as(cur, src, pos, end, .Tsv, delim, cells, false)
	case .Plain: return scan_row_as(cur, src, pos, end, .Plain, delim, cells, false)
	}
	return {}, false, true
}

// Like `row_cursor_next`, also computing `row.plain` (true iff every cell in the row is unquoted and contains
// no control bytes `< 0x20`, `0x7f`, `"` or `\`) in the same 64-byte SIMD block load.
@(require_results)
row_cursor_next_plain :: #force_inline proc "contextless" (
	cur: ^Row_Cursor,
	src: []u8,
	pos: ^int,
	end: int,
	spec: Spec,
	delim: u8,
	cells: []Cell,
) -> (row: Row, ok, astray: bool) #no_bounds_check {
	switch spec {
	case .Csv:   return scan_row_as(cur, src, pos, end, .Csv, delim, cells, true)
	case .Tsv:   return scan_row_as(cur, src, pos, end, .Tsv, delim, cells, true)
	case .Plain: return scan_row_as(cur, src, pos, end, .Plain, delim, cells, true)
	}
	return {}, false, true
}

// Validates UTF-8 over `span` (the bytes scanned by `cur`), skipping the scan when `cur` already verified every byte
// was unquoted ASCII.
@(require_results)
row_cursor_valid_utf8 :: #force_inline proc "contextless" (cur: ^Row_Cursor, span: []u8) -> bool {
	return (!cur.non_ascii && !cur.had_quoted) || kernel.utf8_valid(span)
}

// Decodes cell `c` of `src` under `spec`. Returns a zero-copy view of `src[c.lo:c.hi]` when `!c.has_esc`;
// otherwise decodes into `buf` (which must have `len(buf) >= c.hi - c.lo`).
@(require_results)
cell_decode :: #force_inline proc "contextless" (src: []u8, spec: Spec, c: Cell, buf: []u8) -> (string, bool) {
	if !c.has_esc {
		return string(src[c.lo:c.hi]), true
	}
	t := tape.Node{
		lo       = u64(c.lo),
		n        = u32(c.hi - c.lo),
		kind     = .String,
		spelling = tape.SPELLING_DECODE | (tape.SPELLING_QUOTED if c.quoted else 0),
	}
	switch spec {
	case .Csv:   return decode_cell(src, t, buf, .Csv)
	case .Tsv:   return decode_cell(src, t, buf, .Tsv)
	case .Plain: return string(src[c.lo:c.hi]), true
	}
	return "", false
}

when !kernel.NO_SIMD {
	@(private = "file")
	and_not_block :: #force_inline proc "contextless" (a, b: kernel.Block) -> kernel.Block {
		when ODIN_ARCH == .arm64 || ODIN_ARCH == .wasm32 || ODIN_ARCH == .wasm64p32 {
			return {simd.bit_and_not(a[0], b[0]), simd.bit_and_not(a[1], b[1]), simd.bit_and_not(a[2], b[2]), simd.bit_and_not(a[3], b[3])}
		} else {
			W :: #simd[64]u8
			return transmute(kernel.Block)simd.bit_and_not(transmute(W)a, transmute(W)b)
		}
	}

	// Loads up to 64 bytes at `p` (`p < end`) into `cur`, computing structural separator mask, ASCII tracking, and
	// optional control/`"`/`\` detection. Invariant: `0 <= p < end <= len(src)`.
	@(private = "file")
	row_cur_load :: #force_inline proc "contextless" (
		cur: ^Row_Cursor,
		src: []u8,
		p, end: int,
		$S: Spec,
		delim: u8,
		$CHECK_PLAIN: bool,
	) #no_bounds_check {
		rem := end - p
		b := kernel.load_block(src[:end], p)
		if !kernel.is_ascii(b) {
			cur.non_ascii = true
		}
		sep_b := kernel.either(kernel.eq(b, delim), kernel.either(kernel.eq(b, '\n'), kernel.eq(b, '\r')))
		m := sep_b
		when S == .Csv {
			m = kernel.either(m, kernel.eq(b, '"'))
		} else when S == .Tsv {
			m = kernel.either(m, kernel.eq(b, '\\'))
		}
		spec := kernel.pack(m)
		if rem < 64 {
			spec &= (u64(1) << uint(rem)) - 1
		}
		cur.blk_pos = p
		cur.blk_end = p + min(rem, 64)
		cur.spec = spec
		when CHECK_PLAIN {
			ctrl_b := kernel.either(kernel.below(b, 0x20), kernel.eq(b, 0x7f))
			when S == .Csv {
				ctrl_b = kernel.either(ctrl_b, kernel.eq(b, '\\'))
			} else when S == .Tsv {
				ctrl_b = kernel.either(ctrl_b, kernel.eq(b, '"'))
			} else {
				ctrl_b = kernel.either(ctrl_b, kernel.either(kernel.eq(b, '"'), kernel.eq(b, '\\')))
			}
			ctrl_b = and_not_block(ctrl_b, sep_b)
			if rem < 64 {
				cur.blk_ctrl = (kernel.pack(ctrl_b) & ((u64(1) << uint(rem)) - 1)) != 0
			} else {
				cur.blk_ctrl = kernel.any_lane(ctrl_b)
			}
		}
	}
}

// Out-of-line RFC 4180 quoted CSV cell scanner so `kernel.index_byte`'s NEON loop does not spill registers in
// `scan_row_as`'s unquoted fast loop. Invariant: `0 <= quote_at < end <= len(src)` and `src[quote_at] == '"'`.
@(private = "file", cold)
scan_quoted_csv_cell :: #force_no_inline proc "contextless" (
	src: []u8, quote_at, end: int, delim: u8,
) -> (cell: Cell, row_hi, next_p: int, ended_row, ok: bool) #no_bounds_check {
	base := raw_data(src)
	content_lo := quote_at + 1
	p := content_lo
	has_esc := false
	for {
		rel := kernel.index_byte(src[p:end], '"')
		if rel < 0 {
			return {}, 0, 0, false, false
		}
		p += rel
		if p + 1 < end && base[p + 1] == '"' {
			has_esc = true
			p += 2
			continue
		}
		break
	}
	content_hi := p
	if intrinsics.expect(u64(content_hi - content_lo) > u64(max(u32)), false) {
		return {}, 0, 0, false, false
	}
	p += 1 // past closing quote
	cell = {lo = content_lo, hi = content_hi, quoted = true, has_esc = has_esc}
	if p == end {
		return cell, p, p, true, true
	}
	c := base[p]
	if c == delim {
		return cell, 0, p + 1, false, true
	}
	if c == '\n' {
		return cell, p, p + 1, true, true
	}
	if c == '\r' && p + 1 < end && base[p + 1] == '\n' {
		return cell, p, p + 2, true, true
	}
	return {}, 0, 0, false, false
}

// Compile-time specialized row scan for spec `S` and optional `CHECK_PLAIN` tracking.
// Invariant: `0 <= pos^ <= end <= len(src)`; `width > 0` dominates all `cells[col]` stores.
@(private)
scan_row_as :: #force_inline proc "contextless" (
	cur: ^Row_Cursor,
	src: []u8,
	pos: ^int,
	end: int,
	$S: Spec,
	delim: u8,
	cells: []Cell,
	$CHECK_PLAIN: bool,
) -> (row: Row, ok, astray: bool) #no_bounds_check {
	width := len(cells)
	if width <= 0 {
		return {}, false, true
	}
	base := raw_data(src)
	p := pos^
	for p < end {
		c := base[p]
		if c == '\n' {
			p += 1
			continue
		}
		if c == '\r' && p + 1 < end && base[p + 1] == '\n' {
			p += 2
			continue
		}
		break
	}
	if p >= end {
		pos^ = p
		return {}, false, false
	}

	row.lo = p
	plain := CHECK_PLAIN
	col := 0
	cell_ptr := raw_data(cells)

	when !kernel.NO_SIMD {
		blk_pos := cur.blk_pos
		blk_end := cur.blk_end
		spec := cur.spec
		mask: u64
		if p >= blk_pos && p < blk_end {
			mask = spec & (~u64(0) << (uint(p - blk_pos) & 63))
			when CHECK_PLAIN {
				if cur.blk_ctrl {
					plain = false
				}
			}
		} else {
			blk_pos = p
			blk_end = p
			spec = 0
			mask = 0
		}
		field_lo := p
		has_esc := false
		row_loop: for {
			if mask == 0 {
				if blk_end >= end {
					cell_ptr[0] = {lo = field_lo, hi = end, quoted = false, has_esc = has_esc}
					col += 1
					row.hi = end
					p = end
					break row_loop
				}
				row_cur_load(cur, src, blk_end, end, S, delim, CHECK_PLAIN)
				blk_pos = cur.blk_pos
				blk_end = cur.blk_end
				spec = cur.spec
				mask = spec
				when CHECK_PLAIN {
					if cur.blk_ctrl {
						plain = false
					}
				}
				continue
			}
			tz := int(intrinsics.count_trailing_zeros(mask))
			hit := blk_pos + tz
			mask &= mask - 1
			c := base[hit]
			if intrinsics.expect(c == delim, true) {
				cell_ptr[0] = {lo = field_lo, hi = hit, quoted = false, has_esc = has_esc}
				cell_ptr = cell_ptr[1:]
				col += 1
				if intrinsics.expect(col >= width, false) {
					return {}, false, true
				}
				field_lo = hit + 1
				has_esc = false
				continue
			}
			if c == '\n' {
				cell_ptr[0] = {lo = field_lo, hi = hit, quoted = false, has_esc = has_esc}
				col += 1
				row.hi = hit
				p = hit + 1
				break row_loop
			}
			if c == '\r' {
				if hit + 1 < end && base[hit + 1] == '\n' {
					cell_ptr[0] = {lo = field_lo, hi = hit, quoted = false, has_esc = has_esc}
					col += 1
					row.hi = hit
					p = hit + 2
					break row_loop
				}
				return {}, false, true
			}
			when S == .Csv {
				if hit != field_lo {
					return {}, false, true
				}
				qcell, qrow_hi, next_p, ended_row, qok := scan_quoted_csv_cell(src, hit, end, delim)
				if !qok {
					return {}, false, true
				}
				row.had_quoted = true
				cur.had_quoted = true
				plain = false
				cell_ptr[0] = qcell
				cell_ptr = cell_ptr[1:]
				col += 1
				if ended_row {
					row.hi = qrow_hi
					p = next_p
					if next_p >= blk_end {
						blk_pos, blk_end, spec = next_p, next_p, 0
					}
					break row_loop
				}
				if col >= width {
					return {}, false, true
				}
				field_lo = next_p
				has_esc = false
				if next_p < blk_end {
					mask = spec & (~u64(0) << (uint(next_p - blk_pos) & 63))
				} else {
					blk_pos, blk_end, spec, mask = next_p, next_p, 0, 0
				}
				continue
			} else when S == .Tsv {
				if hit + 1 >= end {
					return {}, false, true
				}
				nx := base[hit + 1]
				if nx != 't' && nx != 'n' && nx != 'r' && nx != '0' && nx != '\\' {
					return {}, false, true
				}
				has_esc = true
				plain = false
				after := hit + 2
				if after < blk_end {
					mask = spec & (~u64(0) << (uint(after - blk_pos) & 63))
				} else {
					blk_pos, blk_end, spec, mask = after, after, 0, 0
				}
				continue
			}
		}
		cur.blk_pos = blk_pos
		cur.blk_end = blk_end
		cur.spec = spec
	} else {
		cur.non_ascii = true
		scalar_loop: for {
			when S == .Csv {
				if p < end && base[p] == '"' {
					qcell, qrow_hi, next_p, ended_row, qok := scan_quoted_csv_cell(src, p, end, delim)
					if !qok {
						return {}, false, true
					}
					row.had_quoted = true
					cur.had_quoted = true
					plain = false
					cell_ptr[0] = qcell
					cell_ptr = cell_ptr[1:]
					col += 1
					if ended_row {
						row.hi = qrow_hi
						p = next_p
						break scalar_loop
					}
					if col >= width {
						return {}, false, true
					}
					p = next_p
					continue
				}
			}
			field_lo := p
			has_esc := false
			for {
				for p < end {
					ch := base[p]
					if ch == delim || ch == '\n' || ch == '\r' || (S == .Csv && ch == '"') || (S == .Tsv && ch == '\\') {
						break
					}
					when CHECK_PLAIN {
						if ch < 0x20 || ch == '"' || ch == '\\' || ch == 0x7f {
							plain = false
						}
					}
					p += 1
				}
				if p >= end {
					cell_ptr[0] = {lo = field_lo, hi = p, quoted = false, has_esc = has_esc}
					col += 1
					row.hi = p
					break scalar_loop
				}
				c := base[p]
				if c == delim {
					cell_ptr[0] = {lo = field_lo, hi = p, quoted = false, has_esc = has_esc}
					cell_ptr = cell_ptr[1:]
					col += 1
					p += 1
					if col >= width {
						return {}, false, true
					}
					continue scalar_loop
				}
				if c == '\n' {
					cell_ptr[0] = {lo = field_lo, hi = p, quoted = false, has_esc = has_esc}
					col += 1
					row.hi = p
					p += 1
					break scalar_loop
				}
				if c == '\r' {
					if p + 1 < end && base[p + 1] == '\n' {
						cell_ptr[0] = {lo = field_lo, hi = p, quoted = false, has_esc = has_esc}
						col += 1
						row.hi = p
						p += 2
						break scalar_loop
					}
					return {}, false, true
				}
				when S == .Csv {
					return {}, false, true
				} else when S == .Tsv {
					if p + 1 >= end {
						return {}, false, true
					}
					nx := base[p + 1]
					if nx != 't' && nx != 'n' && nx != 'r' && nx != '0' && nx != '\\' {
						return {}, false, true
					}
					has_esc = true
					plain = false
					p += 2
					continue
				}
			}
		}
	}
	if col != width {
		return {}, false, true
	}
	when size_of(int) > 4 {
		if intrinsics.expect(u64(row.hi - row.lo) > u64(max(u32)), false) {
			for cell in cells {
				if u64(cell.hi - cell.lo) > u64(max(u32)) {
					return {}, false, true
				}
			}
		}
	}
	row.plain = plain
	pos^ = p
	return row, true, false
}
