// `simd` is unused when `kernel.NO_SIMD` is true, where scans run byte loops.
#+vet !unused-imports
package tape

import "base:intrinsics"
import "base:runtime"
import "core:simd"
import "stury:lib/base/kernel"

// Source positions (`Place`) and a lazy block-checkpoint line table (`Line_Index`) stored on `Doc_Index`.
// Sequential lookups advance a cursor in O(1) amortized time without allocating checkpoints; out-of-order lookups build
// cumulative `\n` checkpoints once and scan within the target block (or back to the preceding `\n` on multi-block lines).

// Bytes of source covered by each checkpoint in `Line_Index.blocks` (1.56% lazy overhead, allocated only on jumps).
@(private = "file")
LINE_BLOCK :: 512
#assert(LINE_BLOCK <= 64 * 255)

// Where a document's `src[0]` stands in a larger source text (for framed records or sub-documents).
// `byte` is the 0-based byte offset of `src[0]`, `line` is the 0-based count of `\n` before `src[0]`
// (`0` means line 1), and `col` is the 0-based UTF-8 codepoint count on that line before `src[0]`.
Origin :: struct {
	byte: u64,
	line: u64,
	col:  u64,
}

// A position in a document's source: 0-based `byte` offset, 1-based `line` and UTF-8 scalar `col`.
// Binary formats (`.Binary`) and `.Held` documents without original inter-token bytes report `line = 0, col = 0`
// with their exact `byte` offset. `ok` is false when no source position exists.
Place :: struct {
	byte, line, col: u64,
	ok:              bool,
}

// Lazy line-checkpoint index and monotonic cursor for a document's source bytes.
// Zero-initialized; `destroy_line_index` frees `blocks`.
Line_Index :: struct {
	blocks:    []u64, // len == n_blocks + 1 when built; `blocks[b]` is `\n` count in `src[:min(b * LINE_BLOCK, len(src))]`
	at:        u64,   // cursor byte offset
	line:      u64,   // 0-based `\n` count before `at`
	line_lo:   u64,   // byte offset of start of `at`'s line
	col:       u64,   // 0-based UTF-8 codepoint count in `src[line_lo:at]`
	allocator: runtime.Allocator,
}
when size_of(uintptr) == 8 {
	#assert(size_of(Line_Index) == 64)
}

// Frees `lines.blocks` and leaves `lines` zero.
destroy_line_index :: proc(lines: ^Line_Index) {
	if lines == nil {
		return
	}
	if lines.blocks != nil {
		delete(lines.blocks, lines.allocator)
	}
	lines^ = {}
}

// Returns the `Place` of byte `offset` in `src`, adding `base_byte` (0-based) and `base_line` (1-based).
// When `lines` is non-nil, uses its cursor for sequential / same-line lookups and lazily builds block checkpoints
// on out-of-order jumps (using `lines.allocator` if set, else `allocator`).
// Invariant: if non-nil, `lines` belongs to `src` (`0 <= lines.line_lo <= lines.at <= len(src)`, and `len(lines.blocks) >= 2` when built).
@(require_results)
offset_place :: proc(
	src: []u8,
	lines: ^Line_Index,
	offset: u64,
	base_byte: u64 = 0,
	base_line: u64 = 1,
	allocator := context.allocator,
) -> Place #no_bounds_check {
	if offset == NO_BYTE {
		return {}
	}
	off := min(offset, u64(len(src)))
	if intrinsics.expect(lines == nil, false) {
		return place_cold(src, lines, offset, base_byte, base_line, allocator)
	}

	// Fast path 1: backward or equal lookup on the cursor's current line (zero `\n` scans, no block table needed).
	if off <= lines.at && off >= lines.line_lo {
		return place_same_line(src, lines, offset, base_byte, base_line, off)
	}

	// Fast path 2: forward sequential advance without a large jump across an already-built block table.
	if off > lines.at && (len(lines.blocks) == 0 || off - lines.at <= LINE_BLOCK) {
		span := src[lines.at:off]
		added, last_nl, tail_conts := scan_tail(span, true, true)
		if last_nl < 0 {
			lines.col += u64(len(span)) - tail_conts
		} else {
			lines.line += added
			lines.line_lo = lines.at + u64(last_nl + 1)
			lines.col = u64(len(span) - (last_nl + 1)) - tail_conts
		}
		lines.at = off
		return make_place(base_byte, offset, base_line, lines.line, lines.col)
	}

	// Out-of-order jump: build block checkpoints if missing.
	if intrinsics.expect(len(lines.blocks) == 0, false) {
		return place_cold(src, lines, offset, base_byte, base_line, allocator)
	}

	b := min(int(off / LINE_BLOCK), len(lines.blocks) - 2)
	blk_lo := u64(b) * LINE_BLOCK
	blk_hi := min(blk_lo + LINE_BLOCK, u64(len(src)))
	base_nl := lines.blocks[b]
	next_nl := lines.blocks[b + 1]
	if base_nl == next_nl {
		return place_prev_line(src, lines, offset, base_byte, base_line, off, b)
	}

	nl: u64
	last_nl: int
	tail_conts: u64
	if off - blk_lo <= blk_hi - off {
		added: u64
		added, last_nl, tail_conts = scan_tail(src[blk_lo:off], true, false)
		if last_nl < 0 {
			return place_prev_line(src, lines, offset, base_byte, base_line, off, b)
		}
		nl = base_nl + added
	} else {
		nl = next_nl - count_nl(src[off:blk_hi], true, false)
		if nl == base_nl {
			return place_prev_line(src, lines, offset, base_byte, base_line, off, b)
		}
		_, last_nl, tail_conts = scan_tail(src[blk_lo:off], false, false)
	}

	line_lo := blk_lo + u64(last_nl + 1)
	col := u64(off - line_lo) - tail_conts
	lines.at, lines.line, lines.line_lo, lines.col = off, nl, line_lo, col
	return make_place(base_byte, offset, base_line, nl, col)
}

@(private = "file")
make_place :: #force_inline proc "contextless" (base_byte, offset, base_line, nl, col: u64) -> Place {
	return {
		byte = base_byte + offset,
		line = base_line + nl,
		col  = 1 + col,
		ok   = true,
	}
}

// Invariant: `0 <= line_lo <= off <= len(src)` and `line_lo <= at <= len(src)`.
@(private = "file")
same_line_col :: #force_inline proc "contextless" (src: []u8, line_lo, at, col, off: u64) -> u64 #no_bounds_check {
	if off >= at {
		return col + u64(kernel.count_chars(src[at:off]))
	}
	if at - off < off - line_lo {
		return col - u64(kernel.count_chars(src[off:at]))
	}
	return u64(kernel.count_chars(src[line_lo:off]))
}

// Inline `\n` counter so `offset_place` avoids out-of-line `kernel.count_byte` calls and callee-saved register spills.
// `WIDE` enables the 64-byte loop (omit when `len(span) < 64`); `FLUSH` enables the outer 255-block (`16,320`-byte)
// accumulator flush loop (omit when `len(span) <= LINE_BLOCK`).
@(private = "file")
count_nl :: #force_inline proc "contextless" (span: []u8, $WIDE, $FLUSH: bool) -> (total: u64) #no_bounds_check {
	when kernel.NO_SIMD {
		for b in span {
			total += u64(b == '\n')
		}
		return
	} else {
		V :: #simd[16]u8
		p := raw_data(span)
		n := len(span)
		at := 0
		when WIDE {
			whole := n &~ 63
			for at < whole {
				acc: [4]V
				end := at + min(64 * 255, whole - at) when FLUSH else whole
				for ; at < end; at += 64 {
					b := kernel.load(p[at:])
					#unroll for k in 0 ..< 4 {
						acc[k] -= simd.lanes_eq(b[k], V('\n'))
					}
				}
				when ODIN_ARCH == .amd64 {
					#unroll for v in acc {
						total += u64(simd.reduce_add_ordered(cast(#simd[16]u16)v))
					}
				} else {
					sum := cast(#simd[16]u16)acc[0] + cast(#simd[16]u16)acc[1] + cast(#simd[16]u16)acc[2] + cast(#simd[16]u16)acc[3]
					total += u64(simd.reduce_add_ordered(sum))
				}
				when !FLUSH {
					break
				}
			}
		}
		acc16: V
		for ; at + 16 <= n; at += 16 {
			acc16 -= simd.lanes_eq(kernel.load16(p[at:]), V('\n'))
		}
		if at < n {
			if v, live, ok := kernel.head16(p[at:], n - at); ok {
				acc16 -= simd.bit_and(simd.lanes_eq(v, V('\n')), live)
			} else {
				for k in 0 ..< ((n - at) & 15) {
					total += u64(p[at + k] == '\n')
				}
			}
		}
		return total + u64(simd.reduce_add_ordered(cast(#simd[16]u16)acc16))
	}
}

when !kernel.NO_SIMD {
	// Given 16-byte `\n` and UTF-8 continuation masks (with at least one `\n`), returns the `\n` count, the last
	// `\n` lane index, and the number of continuation bytes after that lane.
	@(private = "file")
	hit_tail16 :: #force_inline proc "contextless" (eq, cont: #simd[16]u8) -> (nl, last_bit, cont_after: u64) {
		when ODIN_ARCH == .arm64 {
			eq_n := transmute(u64)cast(#simd[8]u8)simd.shr(transmute(#simd[8]u16)eq, 4)
			ct_n := transmute(u64)cast(#simd[8]u8)simd.shr(transmute(#simd[8]u16)cont, 4)
			last_bit = (63 - u64(intrinsics.count_leading_zeros(eq_n))) >> 2
			nl = u64(intrinsics.count_ones(eq_n)) >> 2
			// Two shifts avoid shifting by 64 when `last_bit == 15`; `& 15` lets LLVM drop the shift-bounds guard.
			cont_after = u64(intrinsics.count_ones((ct_n >> 4) >> ((last_bit & 15) << 2))) >> 2
			return
		} else {
			eq_m := u32(transmute(u16)simd.extract_msbs(eq))
			ct_m := u32(transmute(u16)simd.extract_msbs(cont))
			last_bit = 31 - u64(intrinsics.count_leading_zeros(eq_m))
			nl = u64(intrinsics.count_ones(eq_m))
			cont_after = u64(intrinsics.count_ones((ct_m >> 1) >> uint(last_bit)))
			return
		}
	}
}

// Backward fused scan finding the last `\n` in `span` (`-1` if none), the UTF-8 continuation byte count after
// it (or across all of `span` when none), and when `COUNT_NL` is set the total `\n` count in `span`.
// Pass `FLUSH = false` only when `len(span) <= LINE_BLOCK`.
@(private = "file")
scan_tail :: #force_inline proc "contextless" (span: []u8, $COUNT_NL, $FLUSH: bool) -> (nl: u64, last_nl: int, tail_conts: u64) #no_bounds_check {
	p := raw_data(span)
	i := len(span)
	when !kernel.NO_SIMD {
		V :: #simd[16]u8
		I :: #simd[16]i8
		for i >= 64 {
			i -= 64
			blk := kernel.load(p[i:])
			eq := kernel.eq(blk, '\n')
			cont := kernel.Block{
				simd.lanes_lt(transmute(I)blk[0], I(-64)),
				simd.lanes_lt(transmute(I)blk[1], I(-64)),
				simd.lanes_lt(transmute(I)blk[2], I(-64)),
				simd.lanes_lt(transmute(I)blk[3], I(-64)),
			}
			masks := kernel.pack_n([2]kernel.Block{eq, cont})
			nl_bits, cont_bits := masks[0], masks[1]
			if nl_bits != 0 {
				last_bit := 63 - u64(intrinsics.count_leading_zeros(nl_bits))
				tail_conts += u64(intrinsics.count_ones((cont_bits >> 1) >> last_bit))
				when COUNT_NL {
					nl = u64(intrinsics.count_ones(nl_bits)) + (count_nl(span[:i], true, FLUSH) if i > 0 else 0)
				}
				return nl, i + int(last_bit), tail_conts
			}
			tail_conts += u64(intrinsics.count_ones(cont_bits))
		}
		// At most three 16-byte chunks remain (`i < 64`), so `acc_cont` cannot overflow a byte lane.
		acc_cont: V
		for i >= 16 {
			i -= 16
			v := kernel.load16(p[i:])
			eq := simd.lanes_eq(v, V('\n'))
			cont := simd.lanes_lt(transmute(I)v, I(-64))
			if kernel.any_lane16(eq) {
				hit_nl, last_bit, cont_after := hit_tail16(eq, cont)
				tail_conts += u64(simd.reduce_add_ordered(cast(#simd[16]u16)acc_cont)) + cont_after
				when COUNT_NL {
					nl = hit_nl + (count_nl(span[:i], false, false) if i > 0 else 0)
				} else {
					_ = hit_nl
				}
				return nl, i + int(last_bit), tail_conts
			}
			acc_cont -= cont
		}
		tail_conts += u64(simd.reduce_add_ordered(cast(#simd[16]u16)acc_cont))
		if i == 0 {
			return 0, -1, tail_conts
		}
		if v, live, ok := kernel.head16(p, i); ok {
			eq := simd.bit_and(simd.lanes_eq(v, V('\n')), live)
			cont := simd.bit_and(simd.lanes_lt(transmute(I)v, I(-64)), live)
			if kernel.any_lane16(eq) {
				hit_nl, last_bit, cont_after := hit_tail16(eq, cont)
				when COUNT_NL {
					nl = hit_nl
				} else {
					_ = hit_nl
				}
				return nl, int(last_bit), tail_conts + cont_after
			}
			return 0, -1, tail_conts + u64(simd.reduce_add_ordered(cast(#simd[16]u16)(V(0) - cont)))
		}
	}
	// Single forward scalar tail (under SIMD, `i < 16` only on page-boundary `head16` fallback).
	last_nl = -1
	local_conts: u64
	limit := i when kernel.NO_SIMD else (i & 15)
	for j := 0; j < limit; j += 1 {
		b := p[j]
		if b == '\n' {
			when COUNT_NL {
				nl += 1
			}
			last_nl = j
			local_conts = 0
		} else {
			local_conts += u64(b & 0xC0 == 0x80)
		}
	}
	return nl, last_nl, tail_conts + local_conts
}

// Invariant: `lines != nil` and `0 <= lines.line_lo <= off <= lines.at <= len(src)`.
@(private = "file", cold, require_results)
place_same_line :: #force_no_inline proc "contextless" (
	src: []u8,
	lines: ^Line_Index,
	offset, base_byte, base_line, off: u64,
) -> Place #no_bounds_check {
	lines.col = same_line_col(src, lines.line_lo, lines.at, lines.col, off)
	lines.at = off
	return make_place(base_byte, offset, base_line, lines.line, lines.col)
}

// Invariant: `lines != nil`, `blocks[0] == 0`, and `0 <= b <= len(blocks) - 2`, so `nl > 0` implies `1 <= lo <= b`
// (`u64(lo) * LINE_BLOCK <= len(src)` and `src[prev_lo:u64(lo) * LINE_BLOCK]` contains at least one `\n`).
@(private = "file", cold, require_results)
place_prev_line :: #force_no_inline proc "contextless" (
	src: []u8,
	lines: ^Line_Index,
	offset, base_byte, base_line, off: u64,
	b: int,
) -> Place #no_bounds_check {
	nl := lines.blocks[b]
	line_lo: u64
	if nl == 0 {
		line_lo = 0
	} else {
		// Binary search for the first block with cumulative count == nl; the `\n` lies in the block before it.
		lo, hi := 0, b
		for lo < hi {
			mid := lo + (hi - lo) >> 1
			if lines.blocks[mid] < nl {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		prev_lo := u64(lo - 1) * LINE_BLOCK
		line_lo = prev_lo + u64(kernel.last_index_byte(src[prev_lo:u64(lo) * LINE_BLOCK], '\n') + 1)
	}
	// Reuse cursor column if we landed on the same line (avoids rescanning huge single-line inputs).
	col := same_line_col(src, line_lo, lines.at, lines.col, off) if line_lo == lines.line_lo else u64(kernel.count_chars(src[line_lo:off]))
	lines.at, lines.line, lines.line_lo, lines.col = off, nl, line_lo, col
	return make_place(base_byte, offset, base_line, nl, col)
}

@(private = "file", cold, require_results)
place_cold :: #force_no_inline proc(
	src: []u8,
	lines: ^Line_Index,
	offset: u64,
	base_byte: u64,
	base_line: u64,
	allocator: runtime.Allocator,
) -> Place {
	off := min(offset, u64(len(src)))
	if lines == nil || !build_line_blocks(src, lines, allocator) {
		return stateless_place(src, lines, off, offset, base_byte, base_line)
	}
	return offset_place(src, lines, offset, base_byte, base_line, allocator)
}

// Invariant: `off <= u64(len(src))`.
@(private = "file", cold, require_results)
stateless_place :: #force_no_inline proc "contextless" (src: []u8, lines: ^Line_Index, off, raw_offset, base_byte, base_line: u64) -> Place #no_bounds_check {
	head := src[:off]
	nl, last_nl, tail_conts := scan_tail(head, true, true)
	line_lo := u64(0) if last_nl < 0 else u64(last_nl + 1)
	col := (off - line_lo) - tail_conts
	if lines != nil {
		lines.at, lines.line, lines.line_lo, lines.col = off, nl, line_lo, col
	}
	return make_place(base_byte, raw_offset, base_line, nl, col)
}

@(private = "file", cold, require_results)
build_line_blocks :: #force_no_inline proc(src: []u8, lines: ^Line_Index, fallback: runtime.Allocator) -> bool #no_bounds_check {
	if len(src) == 0 {
		return false
	}
	alloc := lines.allocator if lines.allocator.procedure != nil else fallback
	if alloc.procedure == nil {
		return false
	}
	n_blocks := (len(src) - 1) / LINE_BLOCK + 1
	blocks, err := alloc_slice(u64, n_blocks + 1, alloc)
	if err != nil {
		return false
	}
	acc: u64
	for b in 0 ..< n_blocks {
		blocks[b] = acc
		lo := b * LINE_BLOCK
		hi := lo + min(LINE_BLOCK, len(src) - lo)
		acc += u64(kernel.count_byte(src[lo:hi], '\n'))
	}
	blocks[n_blocks] = acc
	lines.blocks, lines.allocator = blocks, alloc
	return true
}

// The starting byte offset of node `at` in `doc`'s source text (before any opening quote or CBOR item header,
// and at a CBOR tag or YAML alias when present). Returns `ok = false` for `SPELLING_PLACED` synthetic keys.
@(private = "file", require_results)
node_offset :: proc "contextless" (doc: ^Document, at: Node_Index) -> (off: u64, ok: bool) {
	if doc == nil || u64(at) >= u64(len(doc.nodes)) {
		return 0, false
	}
	t := doc.nodes[at]
	if t.kind == .String && t.spelling & SPELLING_PLACED != 0 {
		return 0, false
	}
	off = t.lo
	if t.kind < .Array && doc.format != nil && doc.format.bounds != nil {
		if src, tok := node_src(doc, t); src != nil {
			head, _ := doc.format.bounds(src, tok)
			if u64(head) <= off {
				off -= u64(head)
			}
		}
	}
	if doc.present & {.Alias, .Tag_Number} != {} {
		min_tag := NO_BYTE
		seen_alias := false
		for f in facts_of(doc, at) {
			if f.kind == .Alias && !seen_alias {
				off = f.lo
				seen_alias = true
			} else if f.kind == .Tag_Number && f.lo < min_tag {
				min_tag = f.lo
			}
		}
		if min_tag < off {
			off = min_tag
		}
	}
	return off, true
}

// Returns the `Place` of byte offset `off` in `doc`, using `idx.lines` when `idx` is non-nil.
// Binary formats (`.Binary` in `doc.format.caps`) and `.Held` documents return `line = 0, col = 0` with `byte`.
@(require_results)
place_at :: proc(doc: ^Document, idx: ^Doc_Index, off: u64) -> Place {
	if doc == nil || off == NO_BYTE {
		return {}
	}
	origin := doc.ext.origin if doc.ext != nil else {}
	if (doc.format != nil && .Binary in doc.format.caps) || .Held in doc.flags || (len(doc.src) == 0 && off > 0) {
		return {byte = origin.byte + off, line = 0, col = 0, ok = true}
	}
	lines: ^Line_Index
	alloc: runtime.Allocator
	if idx != nil {
		lines, alloc = &idx.lines, idx.allocator
	}
	p := offset_place(doc.src, lines, off, origin.byte, origin.line + 1, alloc)
	if p.ok && p.line == origin.line + 1 {
		p.col += origin.col
	}
	return p
}

// Returns the `Place` of node `at` in `doc`, using `idx.lines` when `idx` is non-nil.
// Binary formats (`.Binary` in `doc.format.caps`) and `.Held` documents return `line = 0, col = 0` with `byte`.
@(require_results)
node_place :: proc(doc: ^Document, idx: ^Doc_Index, at: Node_Index) -> Place {
	off, ok := node_offset(doc, at)
	if !ok {
		return {}
	}
	return place_at(doc, idx, off)
}
