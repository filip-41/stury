#+build amd64
package dsv

import "base:intrinsics"
import "core:simd"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

@(private, enable_target_feature = kernel.FEATURES[.V3])
pass_default_v3 :: #force_no_inline proc "contextless" (w: ^Pass($S, $H, $LAX, $C), src: []u8, lo: u64, regs: ^hook.Regs, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $EMIT: bool) -> hook.Walk_Result {
	hs := regs^
	defer regs^ = hs
	return pass(w, src, lo, default_options(S), &hs, on, EMIT, false, .V3)
}

@(private, enable_target_feature = kernel.FEATURES[.V3])
pass_with_v3 :: #force_no_inline proc "contextless" (w: ^Pass($S, $H, $LAX, $C), src: []u8, lo: u64, p: Pass_Options, regs: ^hook.Regs, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $EMIT: bool) -> hook.Walk_Result {
	hs := regs^
	defer regs^ = hs
	return pass(w, src, lo, p, &hs, on, EMIT, true, .V3)
}

// Inline block loops keep `.V3` SIMD instructions inside the `enable_target_feature` module under `-use-separate-modules`.
@(private, enable_target_feature = kernel.FEATURES[.V3])
line_end_v3 :: #force_no_inline proc "contextless" (src: []u8, start: int, $S: Spec, delim: u8) -> int #no_bounds_check {
	n := len(src)
	in_quote, closed: u64
	begun := u64(1)
	when S != .Csv {
		_, _, _ = in_quote, closed, begun
	}
	for pos := start; pos < n; pos += 64 {
		b := kernel.load_block(src, pos)
		when S == .Csv {
			m := kernel.pack_n([3]kernel.Block{kernel.eq(b, '"'), kernel.eq(b, delim), kernel.eq(b, '\n')})
			q, d, nl := m[0], m[1], m[2]
			instr := kernel.prefix_xor(.V3, q) ~ in_quote
			closing := q & ~instr
			seps := (d | nl) & ~instr
			bare := q & instr & ~(seps << 1 | begun | closing << 1 | closed)
			lfs := nl & ~instr
			cut := lfs & -lfs
			if cut == 0 {
				cut = ~u64(0)
			} else {
				cut = cut | (cut - 1)
			}
			if bare & cut != 0 {
				return -1
			}
			if lfs != 0 {
				return pos + int(intrinsics.count_trailing_zeros(lfs))
			}
			in_quote = u64(0) - (instr >> 63)
			begun = seps >> 63
			closed = closing >> 63
		} else {
			if lfs := kernel.pack(kernel.eq(b, '\n')); lfs != 0 {
				return pos + int(intrinsics.count_trailing_zeros(lfs))
			}
		}
	}
	return -1
}

@(private, enable_target_feature = kernel.FEATURES[.V3])
read_chunk_v3 :: #force_no_inline proc "contextless" (src: []u8, c: ^Chunk, $S: Spec, p: Pass_Options, both: bool, $COUNT: bool) #no_bounds_check {
	c.runs[.Line] = reading_from(c.lo, .Line)
	c.runs[.Quoted] = reading_from(c.lo, .Quoted)
	text := src[:c.hi]
	bare := S == .Csv && .Bare_Quote in p.tolerate
	if intrinsics.expect(p.comment != 0 || bare, false) {
		for base := c.lo; base < c.hi; base += 64 {
			b := kernel.load_block(text, base)
			m := kernel.pack_n([4]kernel.Block{kernel.eq(b, '"'), kernel.eq(b, p.delim), kernel.eq(b, '\n'), kernel.eq(b, p.comment)})
			q := m[0] if S == .Csv else 0
			marks := m[3] if p.comment != 0 else 0
			read_block(&c.runs[.Line], src, base, q, m[1], m[2], marks, bare, .V3)
			if both {
				read_block(&c.runs[.Quoted], src, base, q, m[1], m[2], marks, bare, .V3)
			}
		}
		return
	}
	r0 := c.runs[.Line]
	r1 := c.runs[.Quoted]
	for base := c.lo; base < c.hi; base += 64 {
		when !COUNT && S == .Csv {
			if r0.seam >= 0 && (!both || r1.seam >= 0) {
				W :: #simd[64]u8
				raw := raw_data(src)
				pos := base
				p0, p1: W
				for ; pos + 256 <= c.hi; pos += 256 {
					q0 := transmute(W)kernel.eq(kernel.load(raw[pos:]), '"')
					q1 := transmute(W)kernel.eq(kernel.load(raw[pos + 64:]), '"')
					q2 := transmute(W)kernel.eq(kernel.load(raw[pos + 128:]), '"')
					q3 := transmute(W)kernel.eq(kernel.load(raw[pos + 192:]), '"')
					p0 = simd.bit_xor(p0, simd.bit_xor(q0, q2))
					p1 = simd.bit_xor(p1, simd.bit_xor(q1, q3))
				}
				p0 = simd.bit_xor(p0, p1)
				for ; pos < c.hi; pos += 64 {
					p0 = simd.bit_xor(p0, transmute(W)kernel.eq(kernel.load_block(text, pos), '"'))
				}
				flip := u64(0) - (intrinsics.count_ones(kernel.pack(transmute(kernel.Block)p0)) & 1)
				r0.in_quote ~= flip
				if both {
					r1.in_quote ~= flip
				}
				break
			}
		}
		b := kernel.load_block(text, base)
		q, d, nl: u64
		when S == .Csv {
			when COUNT {
				m := kernel.pack_n([3]kernel.Block{kernel.eq(b, '"'), kernel.eq(b, p.delim), kernel.eq(b, '\n')})
				q, d, nl = m[0], m[1], m[2]
			} else {
				m := kernel.pack_n([2]kernel.Block{kernel.eq(b, '"'), kernel.eq(b, '\n')})
				q, nl = m[0], m[1]
			}
		} else {
			when COUNT {
				m := kernel.pack_n([2]kernel.Block{kernel.eq(b, p.delim), kernel.eq(b, '\n')})
				d, nl = m[0], m[1]
			} else {
				nl = kernel.pack(kernel.eq(b, '\n'))
			}
		}
		if intrinsics.expect(q == 0, true) {
			if r0.in_quote == 0 {
				read_quoted_block(&r0, src, base, 0, d, nl, COUNT, false)
			} else {
				r0.line = nl >> 63
			}
			if both {
				if r1.in_quote == 0 {
					read_quoted_block(&r1, src, base, 0, d, nl, COUNT, false)
				} else {
					r1.line = nl >> 63
				}
			}
		} else {
			px := kernel.prefix_xor(.V3, q)
			read_quoted_block(&r0, src, base, px, d, nl, COUNT, true)
			if both {
				read_quoted_block(&r1, src, base, px, d, nl, COUNT, true)
			}
		}
	}
	c.runs[.Line] = r0
	c.runs[.Quoted] = r1
}
